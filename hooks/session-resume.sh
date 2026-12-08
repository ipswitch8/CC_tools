#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# session-resume.sh
#
# Fires on SessionStart when a session starts, resumes or continues after a
# compaction (payload field `source`: startup | resume | compact). Earlier
# versions tested a field named `trigger`, which SessionStart does not send, so
# this hook never produced output.
#
# If this session has an unfinished pipeline, it re-states where the pipeline
# stands, the next action, and the standing rules. After a compaction this is
# the only thing that puts the rules back in front of the model before it acts,
# so it emits the same digest as the prompt hook (gate-rules-lib.sh), not a
# shorter private version. The pipeline is found from the current directory or
# any directory above it.
#
# Hook event: SessionStart
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0
BLOB=$(cat 2>/dev/null || true)
TRIGGER=$(printf '%s' "$BLOB" | jq -r '.source // .trigger // ""' 2>/dev/null || echo "")
case "$TRIGGER" in
  startup|resume|compact|init) ;;
  *) exit 0 ;;
esac
_SID=$(printf '%s' "$BLOB" | jq -r '.session_id // ""' 2>/dev/null || echo "")
_CWD=$(printf '%s' "$BLOB" | jq -r '.cwd // ""' 2>/dev/null || echo "")
[ -n "$_CWD" ] || _CWD="$PWD"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || exit 0
# shellcheck source=/dev/null
. "$HERE/pipeline-lib.sh" 2>/dev/null || exit 0
# shellcheck source=/dev/null
. "$HERE/gate-rules-lib.sh" 2>/dev/null || exit 0

BASE="$(gr_base "$_SID" "$_CWD")"
[ -n "$BASE" ] || exit 0
STATE="$(gr_state "$BASE")"
case "$STATE" in ''|*"phases complete."*) exit 0 ;; esac

case "$TRIGGER" in
  compact) HOW="The conversation was just compacted. What you remember of the pipeline is a summary; this is its actual state." ;;
  resume)  HOW="This session was resumed mid-pipeline." ;;
  *)       HOW="This session has an unfinished pipeline." ;;
esac
TASK=$(jq -r '.task // "unknown task"' "$BASE/pipeline.json" 2>/dev/null | head -c 400)

CONTEXT="PIPELINE RESUME. ${HOW}
Task: ${TASK}
Plan: ${BASE}/pipeline.json (read it for the phases and acceptance criteria; do not restart completed phases).

${STATE}

$(gr_rules)"
gr_mark_emitted "$BASE"
pl_log "$BASE" session-resume told-model "event=SessionStart" "source=$TRIGGER" "chars=${#CONTEXT}"
printf '%s' "$CONTEXT" | jq -Rs '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:.}}'
exit 0
