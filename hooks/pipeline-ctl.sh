#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# pipeline-ctl.sh — manage per-session multi-pipeline state (GENERIC).
#
#   init <session-id> [pipeline-id]      create the namespaced state dir + bind session
#   bind|reattach <session-id> <pipeline-id>   (re)bind a session to a pipeline
#   abandon <session-id>                 USER ONLY: retire the session's unfinished pipeline
#   accept-baseline <session-id> <file>  USER ONLY: sanction a known-reds baseline as it stands now
#   resolve <session-id>                 print the base dir this session resolves to
#   status <session-id>                  show binding + base + whether state exists
#   list                                 list all pipelines and their session bindings
#   git-guard install|remove|status      optional: make the repository itself refuse
#                                        branch updates while gates are pending
#
# The agent knows its own pipeline-id (from context) and reads its session-id
# from $CLAUDE_CODE_SESSION_ID. The pipeline is found from the current directory
# or any directory above it (see pl_find_root in pipeline-lib.sh).
#
# A session is not moved off an UNFINISHED pipeline from inside the session:
# init, bind and reattach refuse when the session already has one, and abandon
# refuses unless the user asks for it (PIPELINE_ADMIN=1, or run from a terminal
# that is not a Claude Code tool call). The tool guard refuses these commands
# as well; this is the second lock on the same door.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh"

LEDGER="phase-""state.json"

# 0 when <session-id> resolves to a pipeline that exists and is not finished.
_unfinished() {
  local base idx total
  base="$(resolve_pipeline_base "${1:-}")"
  [ -f "$base/pipeline.json" ] || return 1
  [ -f "$base/$LEDGER" ] || return 0            # a plan with no ledger yet: unfinished
  idx="$(jq -r '.current_phase_index // 0' "$base/$LEDGER" 2>/dev/null || echo 0)"
  total="$(jq -r '.phases | length' "$base/pipeline.json" 2>/dev/null || echo 0)"
  case "$idx" in ''|*[!0-9]*) return 0 ;; esac
  case "$total" in ''|*[!0-9]*) return 0 ;; esac
  [ "$idx" -lt "$total" ]
}
_refuse_if_unfinished() {   # <session-id> <target pipeline-id> <verb>
  local sid="$1" target="$2" verb="$3" cur
  [ "${PIPELINE_ADMIN:-0}" = "1" ] && return 0
  cur="$(basename "$(resolve_pipeline_base "$sid")")"
  [ "$cur" = "$target" ] && return 0
  if _unfinished "$sid"; then
    pl_log "$(resolve_pipeline_base "$sid")" pipeline-ctl refused "verb=$verb" "session=$sid" "target=$target"
    echo "pipeline-ctl.sh: refusing to ${verb}: session ${sid} is on pipeline '${cur}', which is not finished." >&2
    echo "  Finish it, or have the user retire it from their own terminal:" >&2
    echo "    bash ~/.claude/hooks/pipeline-ctl.sh abandon ${sid}" >&2
    exit 2
  fi
}

GUARD_MARK="claude-gate-guard v1"
_git_guard_script() {
  cat <<'HOOK'
#!/bin/sh
# claude-gate-guard v1 -- installed by ~/.claude/hooks/pipeline-ctl.sh git-guard install
#
# Refuses to move the checked-out branch while a pipeline in this checkout has
# gates pending. Git runs this for EVERY command that updates a ref (commit,
# merge, cherry-pick, reset, rebase, update-ref), and --no-verify does not skip
# it, so it does not depend on recognising how a commit was spelled.
# It applies to everyone using this checkout, including you at a terminal.
# To move the branch anyway, deliberately:   GATE_GIT_ADMIN=1 git ...
[ "$1" = "prepared" ] || exit 0
[ "${GATE_GIT_ADMIN:-0}" = "1" ] && exit 0
top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -d "$top/.claude/pipelines" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
cur=$(git symbolic-ref -q HEAD 2>/dev/null) || cur=""
now=$(git rev-parse -q --verify HEAD 2>/dev/null) || now=""
hit=0
while read -r _old new ref; do
  # only a real move of the checked-out branch counts; `git reset` to the same
  # commit, or a new branch, touches refs without moving it
  if { [ "$ref" = "$cur" ] || [ "$ref" = "HEAD" ]; } && [ "$new" != "$now" ]; then hit=1; fi
done
[ "$hit" = "1" ] || exit 0
for d in "$top"/.claude/pipelines/*/; do
  l="${d}phase-""state.json"; p="${d}pipeline.json"
  [ -f "$l" ] && [ -f "$p" ] || continue
  out=$(jq -rn --slurpfile L "$l" --slurpfile P "$p" '
      ($L[0].current_phase_index // 0) as $i | ($P[0].phases | length) as $n
      | if $i >= $n then empty else
          ($P[0].phases[$i]) as $ph | ($L[0].gate_results_by_phase[$ph.id] // {}) as $r
          | [ ($ph.gate_agents // [])[] | select(($r[.] // false) != true) ] as $pending
          | if (($ph.gate_agents // []) | length) == 0 then "\($ph.id): no gate listed"
            elif ($pending | length) > 0 then "\($ph.id): \($pending | join(", "))"
            else empty end
        end' 2>/dev/null)
  if [ -n "$out" ]; then
    echo "claude gate guard: branch ${cur#refs/heads/} may not move: pipeline '$(basename "$d")' has gates pending (${out})." >&2
    echo "  Run the gates first. To override deliberately (user only): GATE_GIT_ADMIN=1 git ..." >&2
    exit 1
  fi
done
exit 0
HOOK
}

cmd="${1:-}"; shift || true
case "$cmd" in
  init)
    sid="${1:-}"; pid="${2:-$sid}"
    [ -n "$sid" ] || { echo "usage: pipeline-ctl.sh init <session-id> [pipeline-id]  (pipeline-id defaults to session-id)" >&2; exit 2; }
    _refuse_if_unfinished "$sid" "$pid" init
    # The id becomes a directory name, on whichever system the pipeline runs.
    if command -v env_name_ok >/dev/null 2>&1; then
      _why="$(env_name_ok "$pid")" || { echo "pipeline-ctl.sh: '$pid' cannot be a pipeline id: $_why. Use letters, digits, dot, underscore and hyphen (up to 64 characters)." >&2; exit 2; }
      # An id that differs from an existing one only in case is the SAME directory on Windows and macOS.
      _lc="$(printf '%s' "$pid" | tr '[:upper:]' '[:lower:]')"
      for _e in .claude/pipelines/*/; do
        [ -d "$_e" ] || continue
        _e="${_e%/}"; _e="${_e##*/}"
        if [ "$_e" != "$pid" ] && [ "$(printf '%s' "$_e" | tr '[:upper:]' '[:lower:]')" = "$_lc" ]; then
          echo "pipeline-ctl.sh: '$pid' differs from the existing pipeline '$_e' only in case. On Windows and macOS those are one directory. Choose another id." >&2; exit 2
        fi
      done
    fi
    mkdir -p ".claude/pipelines/${pid}/gate-artifacts" || exit 2
    # A binding is only needed when the pipeline id differs from the session id;
    # by default the resolver maps <session-id> -> .claude/pipelines/<session-id>/.
    if [ "$pid" != "$sid" ]; then
      mkdir -p .claude/bindings 2>/dev/null || exit 2
      printf '%s\n' "$pid" > ".claude/bindings/${sid}" || exit 2
    fi
    echo "initialized .claude/pipelines/${pid}  (session ${sid}$([ "$pid" = "$sid" ] && echo ', default id' || echo ', bound'))"
    echo "next: have planner write pipeline.json + the ledger INTO .claude/pipelines/${pid}/"
    if [ "${GATE_GIT_GUARD:-0}" = "1" ]; then "$0" git-guard install || true; fi
    # Every pipeline starts with a check of the machine it is starting on: what
    # it is, what has changed since the last pipeline started here, and what
    # will get in the way. Printed here so the session reads it before planning;
    # kept in the pipeline directory and in the log.
    if command -v env_doctor_record >/dev/null 2>&1; then
      env_doctor_record "$(pwd -P)/.claude/pipelines/${pid}" || true
    fi
    ;;
  bind|reattach)
    [ -n "${1:-}" ] && [ -n "${2:-}" ] || { echo "usage: pipeline-ctl.sh bind <session-id> <pipeline-id>" >&2; exit 2; }
    _refuse_if_unfinished "$1" "$2" "$cmd"
    bind_session "$1" "$2" && echo "bound $1 -> $2"
    ;;
  abandon)
    sid="${1:-}"
    [ -n "$sid" ] || { echo "usage: pipeline-ctl.sh abandon <session-id>" >&2; exit 2; }
    if [ "${PIPELINE_ADMIN:-0}" != "1" ] && [ -n "${CLAUDECODE:-}${CLAUDE_CODE_SESSION_ID:-}" ]; then
      echo "pipeline-ctl.sh: abandon is the user's decision. Run it from your own terminal, or start Claude Code with PIPELINE_ADMIN=1." >&2
      exit 2
    fi
    base="$(resolve_pipeline_base "$sid")"
    [ -f "$base/pipeline.json" ] || { echo "no pipeline found for session ${sid} from $(pwd)" >&2; exit 2; }
    pl_log "$base" pipeline-ctl abandoned "session=$sid" "by=user"
    dest="${base%/}.abandoned-$(date +%Y%m%d-%H%M%S)"
    mv "$base" "$dest" || exit 2
    rm -f "$(dirname "$(dirname "$base")")/bindings/${sid}" 2>/dev/null || true
    echo "abandoned: $(basename "$base") -> $(basename "$dest") (kept for the record; delete it when you no longer need it)"
    ;;
  accept-baseline)
    # The user's sanction of a known-reds baseline as it stands NOW (for a
    # baseline that is not committed, or that gained entries after the pipeline
    # started). Recorded by content: if the file changes again, it needs
    # accepting again.
    sid="${1:-}"; kf="${2:-}"
    [ -n "$sid" ] && [ -n "$kf" ] || { echo "usage: pipeline-ctl.sh accept-baseline <session-id> <baseline file>" >&2; exit 2; }
    if [ "${PIPELINE_ADMIN:-0}" != "1" ] && [ -n "${CLAUDECODE:-}${CLAUDE_CODE_SESSION_ID:-}" ]; then
      echo "pipeline-ctl.sh: accepting a known-reds baseline is the user's decision. Run it from your own terminal, or start Claude Code with PIPELINE_ADMIN=1." >&2
      exit 2
    fi
    [ -f "$kf" ] || { echo "no such file: $kf" >&2; exit 2; }
    base="$(resolve_pipeline_base "$sid")"
    led="$base/phase-""state.json"
    [ -f "$led" ] || { echo "no pipeline ledger found for session ${sid} from $(pwd)" >&2; exit 2; }
    sha="$(pl_sha256 < "$kf")" || exit 2
    n="$(grep -c . "$kf" 2>/dev/null || echo 0)"
    chmod +w "$led" 2>/dev/null || true
    jq --arg p "$kf" --arg s "$sha" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
       '.known_reds_accepted = ((.known_reds_accepted // []) | map(select(.sha256 != $s)) + [{path: $p, sha256: $s, at: $at}])' \
       "$led" > "$led.tmp.$$" && mv -f "$led.tmp.$$" "$led" || { rm -f "$led.tmp.$$"; echo "could not update the ledger" >&2; exit 2; }
    chmod -w "$led" 2>/dev/null || true
    pl_log "$base" pipeline-ctl baseline-accepted "file=$kf" "sha256=${sha:0:12}" "lines=$n" "by=user"
    echo "accepted: $kf as it stands now ($n lines, sha256 ${sha:0:12}). Its entries count as known reds for pipeline $(basename "$base")."
    ;;
  resolve)
    resolve_pipeline_base "${1:-}"; echo
    ;;
  status)
    sid="${1:-}"; b="$(session_binding "$sid")"; base="$(resolve_pipeline_base "$sid")"
    echo "session:  ${sid:-<none>}"
    echo "binding:  ${b:-<none> (legacy)}"
    echo "base:     ${base}"
    echo "pipeline.json present: $([ -f "$base/pipeline.json" ] && echo yes || echo no)"
    if [ -f "$base/pipeline.json" ]; then echo "finished: $(_unfinished "$sid" && echo no || echo yes)"; fi
    ;;
  list)
    echo "pipelines:"
    ls -1 .claude/pipelines 2>/dev/null | sed 's/^/  /' || echo "  (none)"
    echo "bindings:"
    if [ -d .claude/bindings ]; then
      for f in .claude/bindings/*; do [ -f "$f" ] && echo "  $(basename "$f") -> $(tr -d '[:space:]' < "$f")"; done
    else echo "  (none)"; fi
    ;;
  git-guard)
    sub="${1:-status}"
    hd="$(git rev-parse --git-path hooks 2>/dev/null)" || { echo "git-guard: not inside a git repository" >&2; exit 2; }
    hf="$hd/reference-transaction"
    case "$sub" in
      install)
        if [ -f "$hf" ] && ! grep -qF "$GUARD_MARK" "$hf" 2>/dev/null; then
          echo "git-guard: $hf already exists and is not this guard. Not overwriting. Call the guard from your own hook, or move yours aside." >&2
          exit 2
        fi
        mkdir -p "$hd" && _git_guard_script > "$hf" && chmod +x "$hf" || { echo "git-guard: could not write $hf" >&2; exit 2; }
        echo "git-guard: installed $hf"
        echo "  While a pipeline in this checkout has gates pending, git refuses to move the checked-out branch,"
        echo "  for every user of the checkout. Deliberate override: GATE_GIT_ADMIN=1 git ..."
        ;;
      remove)
        if [ -f "$hf" ] && grep -qF "$GUARD_MARK" "$hf" 2>/dev/null; then rm -f "$hf" && echo "git-guard: removed $hf"
        else echo "git-guard: not installed here"; fi
        ;;
      status)
        if [ -f "$hf" ] && grep -qF "$GUARD_MARK" "$hf" 2>/dev/null; then echo "git-guard: installed ($hf)"; else echo "git-guard: not installed"; fi
        ;;
      *) echo "usage: pipeline-ctl.sh git-guard install|remove|status" >&2; exit 2 ;;
    esac
    ;;
  *)
    echo "usage: pipeline-ctl.sh {init|bind|reattach|abandon|accept-baseline|resolve|status|list|git-guard} ..." >&2; exit 2
    ;;
esac
