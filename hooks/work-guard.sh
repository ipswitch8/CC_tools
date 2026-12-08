#!/usr/bin/env bash
# work-guard-v2.sh — work-guard.sh plus two mechanical changes.
#
# PROPOSED REPLACEMENT for ~/.claude/hooks/work-guard.sh. Not installed by this
# file; see hooks-proposed/README.md for install and rollback.
#
# WHY: THE GUARD WORKED. IT WAS DEFEATED BY ITS OWN `done`.
# --------------------------------------------------------
# On 2026-08-16 the model stopped three times mid-pipeline with authorised work
# outstanding. stop-work-guard.sh is built to prevent exactly that, and it did
# not fire — because `done` had already been run. In v1 `done` deletes the
# sentinel unconditionally; the ONLY check is session ownership. Nothing asks
# whether stopping is legitimate.
#
# The model had armed the guard per PHASE and cleared it when the PHASE ended.
# But STOP=FAIL is scoped to the PIPELINE. So at each phase boundary the guard
# was disarmed by design, the summary-and-yield met no resistance, and the rule
# the guard exists to enforce was silently skipped.
#
# That is not something more emphatic wording can fix. The UserPromptSubmit
# reminder already states the rule, in capitals, every single turn, and it was
# skipped three times anyway. The lever has to move off the model's judgement.
#
# CHANGE 1 (Fix 1) — `done` REFUSES while the pipeline has phases remaining.
#   Stopping becomes a predicate the machine evaluates instead of a claim the
#   model makes. WORK_GUARD_FORCE=1 remains for genuine dead-ends and for a
#   user-directed halt, so a real blocker is never trapped — but it makes
#   stopping an explicit, visible act rather than the silent default.
#
# CHANGE 2 (Fix 3) — the sentinel is PIPELINE-SCOPED, not phase-scoped.
#   `begin` records the pipeline id/root, and `status`/`progress` render live
#   "phase N/TOTAL" from the ledger. v1's description was whatever the model
#   typed, and the reminder echoed `desc=phase 9: land ...` back every turn,
#   actively reinforcing the per-phase framing that caused the bug. Use
#   `begin-pipeline` and the description names the whole run.
#
# Everything else — session resolution via session-id.sh, fail-closed arming,
# owner-checked disarm, `list` — is unchanged from v1 and deliberately so.
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=/dev/null
. "${HERE}/session-id.sh"
# shellcheck source=/dev/null
. "${HERE}/pipeline-progress-lib.sh"

STATE_DIR="${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}"
mkdir -p "$STATE_DIR" 2>/dev/null

sentinel_field() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -n1
}

sentinel_desc() {
  local file="$1" d
  d="$(sentinel_field "$file" desc)"
  if [ -z "$d" ] && [ -f "$file" ] && ! grep -q '^session=' "$file" 2>/dev/null; then
    d="$(head -n1 "$file" 2>/dev/null)"
  fi
  printf '%s' "${d:-(no description recorded)}"
}

# "phase 9/16 — land-kylos-installer-stub-22-windows-e2e", or empty.
render_progress() {
  local root="$1" sid="$2" prog idx total pid
  prog="$(wgp_progress "$root" "$sid" 2>/dev/null)" || return 1
  idx="${prog%% *}"; prog="${prog#* }"
  total="${prog%% *}"; pid="${prog#* }"
  if [ "$idx" -ge "$total" ]; then
    printf 'all %s phases complete' "$total"
  else
    printf 'phase %s/%s — %s' "$((idx + 1))" "$total" "$pid"
  fi
}

cmd="${1:-}"

if [ "$cmd" = "list" ]; then
  found=0
  for f in "$STATE_DIR"/*.inprogress; do
    [ -f "$f" ] || continue
    found=1
    id="$(basename "$f" .inprogress)"
    echo "ARMED  ${id}"
    echo "    task    : $(sentinel_desc "$f")"
    echo "    cwd     : $(sentinel_field "$f" cwd)"
    echo "    pipeline: $(sentinel_field "$f" pipeline_root)"
    echo "    started : $(sentinel_field "$f" started)"
    echo "    blocks  : $(cat "${STATE_DIR}/${id}.blockcount" 2>/dev/null || echo 0)"
  done
  [ "$found" = 1 ] || echo "no sentinels armed"
  exit 0
fi

sid="$(wg_resolve_session_or_die)" || exit 2

sentinel="${STATE_DIR}/${sid}.inprogress"
counter="${STATE_DIR}/${sid}.blockcount"
pausemark="${STATE_DIR}/${sid}.pipelinepause"

case "$cmd" in
  begin|begin-pipeline)
    mode="$cmd"; shift
    desc="${*:-multi-step work}"
    desc="$(printf '%s' "$desc" | tr '\n\r' '  ')"

    prev_owner="$(sentinel_field "$sentinel" session)"
    if [ -n "$prev_owner" ] && [ "$prev_owner" != "$sid" ]; then
      echo "work-guard: REFUSING to overwrite a sentinel owned by another session" >&2
      echo "  file  : $sentinel" >&2
      echo "  owner : $prev_owner (this session is $sid)" >&2
      exit 3
    fi

    root="$(wgp_find_pipeline_root "$PWD" 2>/dev/null || true)"

    # Fix 3: for a pipeline run, the description names the WHOLE run, so the
    # per-turn reminder stops advertising a single phase as the unit of work.
    if [ "$mode" = "begin-pipeline" ] && [ -n "$root" ]; then
      prog="$(render_progress "$root" "$sid" 2>/dev/null || true)"
      if [ -n "$prog" ]; then
        desc="${desc} [PIPELINE RUN — currently ${prog}; NOT done until every phase is complete]"
      fi
    fi

    tmp="${sentinel}.$$"
    {
      printf 'session=%s\n' "$sid"
      printf 'cwd=%s\n'     "$(pwd -P)"
      printf 'pid=%s\n'     "${CLAUDE_PID:-unknown}"
      printf 'started=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      [ -n "$root" ] && printf 'pipeline_root=%s\n' "$root"
      [ "$mode" = "begin-pipeline" ] && printf 'scope=pipeline\n'
      printf 'desc=%s\n'    "$desc"
    } > "$tmp" 2>/dev/null && mv -f "$tmp" "$sentinel"
    rm -f "$tmp" "$counter" "$pausemark" 2>/dev/null

    echo "work-guard: ARMED for session ${sid}"
    echo "  in progress: ${desc}"
    if [ -n "$root" ]; then
      echo "  pipeline   : ${root}"
      echo "               $(render_progress "$root" "$sid" 2>/dev/null || echo 'progress unreadable')"
    fi
    echo "  the Stop hook will now block turn-ends until 'work-guard.sh done'"
    ;;

  done|end|clear)
    if [ ! -f "$sentinel" ]; then
      echo "work-guard: already disarmed"
      exit 0
    fi
    owner="$(sentinel_field "$sentinel" session)"
    if [ -n "$owner" ] && [ "$owner" != "$sid" ]; then
      echo "work-guard: REFUSING to disarm — sentinel belongs to session ${owner}," >&2
      echo "  not this one (${sid})." >&2
      exit 3
    fi

    # ── Fix 1 ────────────────────────────────────────────────────────────
    # Refuse while the pipeline still has phases. This is the whole point of
    # v2: `done` at a phase boundary is what silently un-guarded the three
    # stops this file exists to prevent.
    if [ "${WORK_GUARD_FORCE:-}" != "1" ]; then
      root="$(wgp_root_for_session "$sid" "$PWD" 2>/dev/null || true)"
      if [ -n "$root" ] && wgp_has_remaining "$root" "$sid" 2>/dev/null; then
        prog="$(render_progress "$root" "$sid" 2>/dev/null || echo 'phases remaining')"
        {
          echo "work-guard: REFUSING to disarm — the PIPELINE is not finished."
          echo
          echo "  ${prog}"
          echo "  pipeline root: ${root}"
          echo
          echo "  A finished PHASE is not a finished pipeline. STOP=FAIL is scoped to"
          echo "  the whole run: roll straight into the next phase instead of"
          echo "  disarming and summarising. A prose summary ends the turn, which IS"
          echo "  stopping."
          echo
          echo "  If this genuinely is a legitimate stop — an unauthorised destructive"
          echo "  action, a real fork with material trade-offs, a hard dead-end, or the"
          echo "  user told you to halt — say so explicitly and force it:"
          echo
          echo "      WORK_GUARD_FORCE=1 $(basename "$0") done"
          echo
          echo "  Forcing is not forbidden. It is meant to be a deliberate, visible act"
          echo "  rather than the silent default it was in v1."
        } >&2
        exit 4
      fi
    else
      echo "work-guard: FORCED disarm (WORK_GUARD_FORCE=1) — recording the override." >&2
    fi

    echo "work-guard: DISARMED (was: $(sentinel_desc "$sentinel"))"
    rm -f "$sentinel" "$counter" 2>/dev/null
    ;;

  # Explicit, auditable "the user told me to hold". Honoured by
  # stop-work-guard-v2.sh so its independent check cannot trap a session whose
  # operator has asked it to wait.
  pause)
    shift
    reason="${*:-user-directed hold}"
    printf 'session=%s\nreason=%s\nat=%s\n' \
      "$sid" "$(printf '%s' "$reason" | tr '\n\r' '  ')" \
      "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$pausemark" 2>/dev/null
    echo "work-guard: PIPELINE PAUSED — ${reason}"
    echo "  stop-work-guard will not block turn-ends until 'work-guard.sh resume'"
    ;;

  resume)
    rm -f "$pausemark" 2>/dev/null
    echo "work-guard: pipeline hold cleared"
    ;;

  progress)
    root="$(wgp_root_for_session "$sid" "$PWD" 2>/dev/null || true)"
    if [ -z "$root" ]; then
      echo "no pipeline resolvable from here (session ${sid})"
      exit 0
    fi
    echo "pipeline root: ${root}"
    echo "progress     : $(render_progress "$root" "$sid" 2>/dev/null || echo 'unreadable')"
    if wgp_gates_outstanding "$root" "$sid" 2>/dev/null; then
      echo "gates        : OUTSTANDING for the current phase"
    else
      echo "gates        : none outstanding"
    fi
    ;;

  status)
    if [ -f "$sentinel" ]; then
      echo "ARMED   session=${sid}"
      echo "  task   : $(sentinel_desc "$sentinel")"
      echo "  cwd    : $(sentinel_field "$sentinel" cwd)"
      echo "  scope  : $(sentinel_field "$sentinel" scope || echo task)"
      echo "  started: $(sentinel_field "$sentinel" started)"
      echo "  blocks so far: $(cat "$counter" 2>/dev/null || echo 0)"
    else
      echo "disarmed  session=${sid}"
    fi
    root="$(wgp_root_for_session "$sid" "$PWD" 2>/dev/null || true)"
    [ -n "$root" ] && echo "  pipeline: $(render_progress "$root" "$sid" 2>/dev/null || echo unreadable)"
    [ -f "$pausemark" ] && echo "  PAUSED : $(sentinel_field "$pausemark" reason)"
    ;;

  *)
    echo "usage: $(basename "$0") {begin \"desc\"|begin-pipeline \"desc\"|done|pause [reason]|resume|progress|status|list}" >&2
    exit 2
    ;;
esac
