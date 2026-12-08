#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# post-agent.sh — PostToolUse hook for the Agent tool (GENERIC).
#
# When a gate agent returns, tells the ORCHESTRATOR what was recorded and what
# to do next. The gate hook itself runs on SubagentStop, where anything it says
# to the model goes to the subagent that is stopping, and its `systemMessage`
# goes to the user. Until this hook existed the orchestrator learned the outcome
# of a gate only by having its next tool call refused, or by reading the ledger.
#
# Says nothing for agents that are not gates of this session's pipeline.
# Never blocks and never fails the tool call: every path exits 0.
#
# Hook event: PostToolUse (matcher: Agent|Task)
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0
BLOB=$(cat 2>/dev/null || true)
SID=$(printf '%s' "$BLOB" | jq -r '.session_id // ""' 2>/dev/null || echo "")
CWD=$(printf '%s' "$BLOB" | jq -r '.cwd // ""' 2>/dev/null || echo "")
SUB=$(printf '%s' "$BLOB" | jq -r '.tool_input.subagent_type // ""' 2>/dev/null || echo "")
[ -n "$SID" ] && [ -n "$SUB" ] || exit 0
[ -n "$CWD" ] || CWD="$PWD"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || exit 0
# shellcheck source=/dev/null
. "$HERE/pipeline-lib.sh" 2>/dev/null || exit 0
# shellcheck source=/dev/null
. "$HERE/gate-rules-lib.sh" 2>/dev/null || exit 0

BASE="$(gr_base "$SID" "$CWD")"
[ -n "$BASE" ] || exit 0
ISGATE=$(jq -r --arg a "$SUB" '[.phases[].gate_agents // [] | index($a)] | map(select(. != null)) | length' "$BASE/pipeline.json" 2>/dev/null || echo 0)
[ "$ISGATE" != "0" ] || exit 0

STATE="$(gr_state "$BASE")"
[ -n "$STATE" ] || exit 0
CTX="GATE RETURNED: '${SUB}'. This is what the gate hook has on record now (the gate's own prose is not what counts):
${STATE}"
# A gate that came back while a run it started is still going has not waited
# for it. The run goes on; say so, and say what picks it up.
if command -v pl_runs_live >/dev/null 2>&1; then
  _PH="$(jq -r --argjson i "$(jq -r '.current_phase_index // 0' "$BASE/$_GR_LEDGER" 2>/dev/null || echo 0)" '.phases[$i].id // ""' "$BASE/pipeline.json" 2>/dev/null || true)"
  _LIVE="$(pl_runs_live "$BASE" "$_PH" 2>/dev/null | head -n1)"
  if [ -n "$_LIVE" ]; then
    IFS=$'\t' read -r _id _el _ex _nm <<LIVE
$_LIVE
LIVE
    CTX="${CTX}
A RUN IS STILL GOING: ${_id} (${_nm}), $(pl_dur "$_el") so far$([ -n "$_ex" ] && printf ', about %s expected' "$(pl_dur "$_ex")"). The gate returned without waiting for it. Do not run the tests yourself and do not start anything else: invoke '${SUB}' again now. It is told about the run when it starts and waits for it."
    pl_log "$BASE" post-agent run-orphaned "agent=$SUB" "run=$_id" "elapsed_s=$_el"
  fi
fi
gr_mark_emitted "$BASE"
pl_log "$BASE" post-agent told-model "event=PostToolUse" "agent=$SUB" "chars=${#CTX}"
jq -cn --arg c "$CTX" '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$c}}' 2>/dev/null || true
exit 0
