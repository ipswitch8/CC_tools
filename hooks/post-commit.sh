#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# post-commit.sh — PostToolUse hook for shell tools (GENERIC).
#
# When a shell command has just committed a phase whose gates had all passed,
# this advances the pipeline THERE, inside the turn, and tells the model what
# comes next.
#
# Why it exists. The gate hook advances a phase when it sees that HEAD has moved
# off the commit marker, and it only looks on Stop and SubagentStop. So after
# the commit nothing happened, and nothing was said, until the model either
# ended its turn or a later gate returned. A model that had just committed
# "phase N" therefore saw a ledger still showing phase N, concluded the phase
# was the unit of work, and ended the turn: the pause between phases. Sessions
# that had read the hook scripts knew they could carry straight on; nothing told
# the others.
#
# What it does:
#   - nothing, quickly, unless this session has an unfinished pipeline that is
#     parked on a commit marker and HEAD (in the directory the shell is standing
#     in, the same place the gate hook looks) has moved off it;
#   - then runs the gate hook's own advance check (same lock, same rules: a
#     changed tree or a pending gate still holds the phase);
#   - then gives the model the new state and the next action.
#
# It parses no command. Any command that moves HEAD while the phase is parked is
# treated the same way, however the commit was spelled.
#
# Never blocks and never fails the tool call: every path exits 0.
# Switch: GATE_POST_COMMIT=0 turns it off (the advance then waits for the next
# Stop or SubagentStop, as before).
#
# Hook event: PostToolUse (matcher: Bash|PowerShell)
set -uo pipefail

[ "${GATE_POST_COMMIT:-1}" != "0" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
command -v git >/dev/null 2>&1 || exit 0
BLOB=$(cat 2>/dev/null || true)
SID=$(printf '%s' "$BLOB" | jq -r '.session_id // ""' 2>/dev/null || echo "")
CWD=$(printf '%s' "$BLOB" | jq -r '.cwd // ""' 2>/dev/null || echo "")
AGENT=$(printf '%s' "$BLOB" | jq -r '.agent_id // ""' 2>/dev/null || echo "")
[ -n "$SID" ] || exit 0
[ -z "$AGENT" ] || exit 0          # a subagent's shell call: the orchestrator commits, not workers
[ -n "$CWD" ] && [ -d "$CWD" ] && cd "$CWD" 2>/dev/null || true
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || exit 0
# shellcheck source=/dev/null
. "$HERE/pipeline-lib.sh" 2>/dev/null || exit 0
# shellcheck source=/dev/null
. "$HERE/gate-rules-lib.sh" 2>/dev/null || exit 0

BASE="$(gr_base "$SID" "$PWD")"
[ -n "$BASE" ] || exit 0
LED="$BASE/$_GR_LEDGER"

MARKER=$(jq -r '.commit_marker_head // ""' "$LED" 2>/dev/null || echo "")
[ -n "$MARKER" ] || exit 0                                  # not parked on a commit
HEAD_NOW=$(git -C "${PIPELINE_ROOT:-.}" rev-parse HEAD 2>/dev/null || echo "")
[ -n "$HEAD_NOW" ] && [ "$HEAD_NOW" != "$MARKER" ] || exit 0   # no commit yet (or not in a repository)

snap() { jq -c '[.current_phase_index, .current_gate_results, .commit_marker_head]' "$LED" 2>/dev/null || echo ""; }
BEFORE=$(snap)
IDX_BEFORE=$(jq -r '.current_phase_index // 0' "$LED" 2>/dev/null || echo 0)

# The gate hook's Stop path is the advance check. Its own message to the model
# is switched off for this run; this hook says it instead, as tool feedback.
jq -cn --arg s "$SID" --arg c "$PWD" '{session_id:$s, hook_event_name:"Stop", cwd:$c, stop_hook_active:false}' 2>/dev/null \
  | GATE_STOP_CONTEXT=0 GATE_TRIGGER=commit bash "$HERE/phase-gate.sh" >/dev/null 2>&1 || true

AFTER=$(snap)
[ -n "$AFTER" ] && [ "$AFTER" != "$BEFORE" ] || exit 0      # held, or nothing to do: say nothing
IDX_AFTER=$(jq -r '.current_phase_index // 0' "$LED" 2>/dev/null || echo 0)

STATE="$(gr_state "$BASE")"
[ -n "$STATE" ] || exit 0
if [ "$IDX_AFTER" != "$IDX_BEFORE" ]; then
  TOTAL=$(jq -r '.phases | length' "$BASE/pipeline.json" 2>/dev/null || echo 0)
  if [ "$IDX_AFTER" -ge "$TOTAL" ] 2>/dev/null; then
    LEAD="COMMIT SEEN: the last phase is committed and the pipeline is complete."
  else
    LEAD="COMMIT SEEN: phase $((IDX_BEFORE + 1)) is committed and the pipeline has moved to the next phase. Nothing needs a turn to end: the next phase starts now, in this turn."
  fi
  pl_log "$BASE" post-commit phase-advanced-in-turn "from=$IDX_BEFORE" "to=$IDX_AFTER" "head=${HEAD_NOW:0:12}"
else
  LEAD="COMMIT SEEN, but the phase did not advance. This is what the gate hook has on record now:"
  pl_log "$BASE" post-commit advance-not-made "index=$IDX_AFTER" "head=${HEAD_NOW:0:12}"
fi
CTX="${LEAD}
${STATE}"
# The Stop hook's own "last told" key is deliberately left alone: if the model
# ends its turn straight after this, the Stop hook continues the turn once more.
gr_mark_emitted "$BASE"
pl_log "$BASE" post-commit told-model "event=PostToolUse" "chars=${#CTX}"
jq -cn --arg c "$CTX" '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$c}}' 2>/dev/null || true
exit 0
