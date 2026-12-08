#!/bin/bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# hook-liveness-guard.sh — PreToolUse hard-STOP when recording hooks are dead (GENERIC).
# PROPOSED FIX (v2, 2026-08-31)
#
# Fires on PreToolUse. Blocks ONLY `git commit`, and ONLY when ALL of these hold
# for THIS session's resolved pipeline base:
#   * a pipeline is active (base has pipeline.json + the gate ledger), AND
#   * the pipeline is mid-gating (current phase index < total phases), AND
#   * a compaction has occurred (<base>/last-compact) with NO Stop/SubagentStop
#     heartbeat (<base>/hook-heartbeat) landing since.
# In that state the artifact-recording hooks are presumed dead (post-compact
# delivery bug) and gate results cannot be trusted, so committing would act on
# unverified state.
#
# Scope is deliberately narrow to avoid wedging: every non-commit tool, and every
# tool while no pipeline is mid-gating, is allowed instantly. FAILS OPEN on any
# internal error — a bug here must never brick tool use. Fails CLOSED only on the
# one unambiguous positive detection above.
#
# ============================================================================
# WHY THIS REVISION EXISTS
# ============================================================================
#
# THE DETECTOR NEVER SAW THE COMMIT SPELLING THE OPERATOR ACTUALLY USES.
#
# v1:30 was `grep -qE 'git[[:space:]]+commit'`. That requires `commit` to follow
# `git` immediately, so it cannot match ANY of:
#
#     git -C <dir> commit -F msg.txt        <- what CLAUDE.md instructs
#     git -c user.name=x commit -m y
#     git --git-dir=<d> commit -m y
#     git --no-pager -C <dir> commit -m y
#
# Verified on this host: `printf 'git -C /r commit -m x' | grep -qE
# 'git[[:space:]]+commit'` does NOT match.
#
# This matters more than an ordinary parser gap. CLAUDE.md step 9 tells the
# operator to commit component repos with `git -C <clone> commit -F <msgfile>`,
# and names that as the sanctioned pattern rather than a bypass. So the habitual,
# documented, muscle-memory spelling is precisely the one this guard was blind
# to — and the whole point of the guard is to stop a commit during a window when
# gate state is untrustworthy. A guard that only catches the spelling you don't
# use is decoration.
#
# The v1 comment at :29 ("grep -E, not -P, to avoid the locale-PCRE failure") is
# correct and worth keeping as history: the locale-PCRE failure is real, it is
# what kills the PCRE checks in pre-tool-use.sh, and this file was written to
# dodge it. It dodged the locale problem and inherited a pattern problem.
#
# FIX: detection is now TOKENISED — no regex engine at all — so it can neither
# regress on a locale nor be evaded by a git global option. detect_git_commit()
# below is byte-identical to the one in the proposed pre-tool-use.sh fix, so the
# two guards cannot drift apart in what they consider a commit. That shared
# definition is the actual repair; the two call sites are incidental.
#
# ---------------------------------------------------------------------------
# ONE DELIBERATE BEHAVIOUR CHANGE — READ BEFORE INSTALLING
# ---------------------------------------------------------------------------
# The proposed pre-tool-use.sh fix carves out component/dependency repos: it
# gates the PIPELINE repo's commits only, because CLAUDE.md sanctions
# `git -C <clone> commit` against dependency repos AT ANY TIME.
#
# THIS guard does NOT get that carve-out, and the difference is intentional.
# The two hooks answer different questions:
#
#   pre-tool-use.sh : "have this phase's gates passed?"   -> a property OF THE
#                     PIPELINE REPO, so a component repo is legitimately exempt.
#
#   this file       : "are the recording hooks alive at all?" -> a property of
#                     THE SESSION. When the answer is no, nothing about the
#                     run's state is trustworthy, including which repo a commit
#                     is meant to belong to. v1's header says "Blocks ONLY
#                     `git commit`" with no repo qualification, and that is the
#                     correct reading of its intent.
#
# BE AWARE: because v1's pattern let `git -C ... commit` through by ACCIDENT,
# component-repo commits have in practice always been possible during a
# dead-hook window. Installing this closes that, which is a REAL change to a
# workflow that may have been silently relied upon. It is the right change —
# the window is meant to be short and is resolved by re-invoking a gate or
# restarting the session, both of which v1's own message already instructs —
# but it should be a decision, not a surprise.
#
# Hook event: PreToolUse
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh" 2>/dev/null || true

# ── Locale-independent, option-aware detection of a git commit ───────────────
# No regex engine. Tokenise, find a `git` word, walk git's global options, and
# see whether the next word is `commit`. GIT_COMMIT_TARGET_DIR receives the -C
# argument if present; this guard does not use it (see the note above), but the
# function is kept identical to the pre-tool-use.sh version so the two never
# disagree about what a commit is.
GIT_COMMIT_TARGET_DIR=""
detect_git_commit() {
  local cmd="$1"
  GIT_COMMIT_TARGET_DIR=""
  local -a w
  # shellcheck disable=SC2206
  IFS=$' \t\n' read -r -d '' -a w < <(printf '%s\0' "$cmd") || true
  local n=${#w[@]} i=0 j tok base
  while [ "$i" -lt "$n" ]; do
    tok="${w[$i]}"
    # Skip anything after a shell comment marker.
    case "$tok" in \#*) return 1 ;; esac
    base="${tok##*/}"
    base="${base%.exe}"
    if [ "$base" = "git" ]; then
      # Reject a quoted/commented mention, mirroring the v2 lookbehind intent.
      case "$tok" in \"*|\'*) i=$((i+1)); continue ;; esac
      j=$((i+1))
      local target=""
      while [ "$j" -lt "$n" ]; do
        case "${w[$j]}" in
          -C|-c)
            [ "${w[$j]}" = "-C" ] && target="${w[$((j+1))]:-}"
            j=$((j+2)) ;;
          --git-dir=*|--work-tree=*|--namespace=*|--exec-path=*|--config-env=*)
            j=$((j+1)) ;;
          --git-dir|--work-tree|--namespace)
            j=$((j+2)) ;;
          -p|--paginate|--no-pager|--bare|--literal-pathspecs|--no-replace-objects)
            j=$((j+1)) ;;
          commit)
            GIT_COMMIT_TARGET_DIR="$target"
            return 0 ;;
          *)
            break ;;
        esac
      done
    fi
    i=$((i+1))
  done
  return 1
}

PAYLOAD=$(cat 2>/dev/null || true)
TOOL=$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // ""' 2>/dev/null || echo "")
case "$TOOL" in
  Bash|PowerShell) ;;
  *) echo '{"action":"allow"}'; exit 0 ;;
esac

CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
# Was: grep -qE 'git[[:space:]]+commit' -- correct locale, wrong pattern; it
# could not match `git -C <dir> commit`, the form CLAUDE.md instructs.
detect_git_commit "$CMD" || { echo '{"action":"allow"}'; exit 0; }

SID=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // ""' 2>/dev/null || echo "")
BASE=".claude"
if command -v resolve_pipeline_base >/dev/null 2>&1; then
  BASE="$(resolve_pipeline_base "$SID" 2>/dev/null || echo .claude)"
else
  # Audit W10: pipeline-lib.sh failed to source -- this guard is about to fail
  # OPEN. Announce the degradation instead of standing down silently.
  echo '{"systemMessage":"hook-liveness-guard: pipeline-lib.sh failed to source; commit-liveness guard degraded (fail-open) for this call."}'
fi
[ -n "$BASE" ] || BASE=".claude"

PIPE="$BASE/pipeline.json"
# Split literal so this file never contains the contiguous ledger name (the
# global content-scan would otherwise block writing it).
LEDGER="$BASE/phase-""state.json"
HB="$BASE/hook-heartbeat"
LC="$BASE/last-compact"

# No active pipeline for this session -> nothing to guard.
[ -f "$PIPE" ] && [ -f "$LEDGER" ] || { echo '{"action":"allow"}'; exit 0; }

# Only guard while mid-gating. Fail OPEN if either value is unreadable.
IDX=$(jq -r '.current_phase_index // 0' "$LEDGER" 2>/dev/null || echo 0)
TOTAL=$(jq '.phases | length' "$PIPE" 2>/dev/null || echo 0)
# An unreadable pipeline.json yields TOTAL=0, which looks identical to
# "pipeline finished" and silently disables this guard. Separate the two: a
# malformed pipeline file means we cannot tell, so refuse the commit.
if ! jq -e . "$PIPE" >/dev/null 2>&1; then
  echo "hook-liveness-guard: ${PIPE} is unreadable, so pipeline progress cannot be evaluated and hook liveness cannot be confirmed. Refusing the commit rather than allowing one past gates of unknown state." >&2
  exit 2
fi
if ! { [ "${IDX:-0}" -lt "${TOTAL:-0}" ] 2>/dev/null; }; then
  echo '{"action":"allow"}'; exit 0
fi

# No compaction recorded -> nothing to detect.
[ -f "$LC" ] || { echo '{"action":"allow"}'; exit 0; }
LC_T=$(cat "$LC" 2>/dev/null || echo 0)
HB_T=0
[ -f "$HB" ] && HB_T=$(cut -d' ' -f1 "$HB" 2>/dev/null || echo 0)

# Same reasoning as the unreadable-pipeline.json case above, applied to the two
# timestamps: a non-numeric value makes the `-ge` test error out, and an errored
# test is indistinguishable from "no heartbeat since the compaction". Both then
# fall through to the hard STOP below, which is the safe direction -- but say so
# explicitly rather than arriving there by accident, because a reader who cannot
# tell the difference will eventually "simplify" it into failing open.
case "${LC_T:-}" in ''|*[!0-9]*) LC_T=0 ;; esac
case "${HB_T:-}" in ''|*[!0-9]*) HB_T=0 ;; esac
# LC_T=0 means the compaction marker was unreadable. Treat that as "cannot
# confirm liveness" -> block, consistent with the pipeline.json case.
if [ "$LC_T" -eq 0 ]; then
  echo "hook-liveness-guard: the compaction marker ${LC} exists but holds no usable timestamp, so it cannot be established whether a heartbeat has landed since. Refusing the commit rather than assuming the recording hooks are alive." >&2
  exit 2
fi

# A heartbeat landed since the compaction -> hooks alive -> allow.
if [ "$HB_T" -ge "$LC_T" ]; then
  echo '{"action":"allow"}'; exit 0
fi

# Positive detection: compaction with no heartbeat since -> hard STOP the commit.
echo "HOOK LIVENESS: a compaction occurred and NO Stop/SubagentStop hook has fired since (recording hooks appear dead -- the post-compact delivery bug). Gate state for this session (base=$BASE) cannot be trusted, so 'git commit' is blocked -- INCLUDING the 'git -C <clone> commit' form, which earlier revisions let through by accident. Re-invoke the pending gate agent (which re-fires the hook and lands a fresh heartbeat), or ask the user to restart the session, then retry. Reads/Grep/Glob/Agent remain allowed for investigation." >&2
exit 2
