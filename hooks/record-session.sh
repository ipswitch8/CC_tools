#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# record-session.sh — SessionStart hook. Pins this session's id to its PID.
#
# The Stop hook (stop-work-guard.sh) gets the session id handed to it in the
# JSON payload. A script run from the Bash tool does not get that payload, so
# the two halves of the guard have to agree by some other route.
#
# $CLAUDE_CODE_SESSION_ID covers the normal case. This hook covers the rest:
# it records  <state>/session-by-pid/<claude-pid>  -> <session id>, which any
# descendant shell can resolve by walking its own process ancestry, regardless
# of cwd, symlinks, worktrees, or how many other sessions are running.
#
# Install (settings.json):
#   "SessionStart": [
#     { "hooks": [
#         { "type": "command", "command": "~/.claude/hooks/session-resume.sh" },
#         { "type": "command", "command": "~/.claude/hooks/record-session.sh" }
#     ] } ]
#
# Never blocks, never fails a session start: every path exits 0.
set -uo pipefail

STATE_DIR="${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}"
PIDMAP_DIR="${STATE_DIR}/session-by-pid"
# Sentinels older than this are treated as abandoned and reaped.
STALE_HOURS="${WORK_GUARD_STALE_HOURS:-24}"

mkdir -p "$PIDMAP_DIR" 2>/dev/null || exit 0

payload="$(cat 2>/dev/null || true)"
session="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null || true)"
[ -n "$session" ] || session="${CLAUDE_CODE_SESSION_ID:-}"
[ -n "$session" ] || exit 0

# The `claude` process that owns this hook is our parent (hooks are spawned by
# it). $CLAUDE_PID is authoritative when present.
cpid="${CLAUDE_PID:-$PPID}"
[ -n "$cpid" ] || exit 0

tmp="${PIDMAP_DIR}/.${cpid}.$$"
printf '%s\n' "$session" > "$tmp" 2>/dev/null && mv -f "$tmp" "${PIDMAP_DIR}/${cpid}" 2>/dev/null
rm -f "$tmp" 2>/dev/null

# Reap pointers whose owning process is gone. Cheap, bounded, and keeps a
# recycled PID from ever resolving to a dead session's id.
for f in "$PIDMAP_DIR"/*; do
  [ -f "$f" ] || continue
  p="$(basename "$f")"
  case "$p" in ''|*[!0-9]*) rm -f "$f" 2>/dev/null; continue ;; esac
  kill -0 "$p" 2>/dev/null || rm -f "$f" 2>/dev/null
done

# Reap abandoned work sentinels. Without this, a crashed session leaves a
# marker that nothing will ever disarm. Age-based only — it never touches a
# sentinel belonging to a session that is still alive and recent.
if [ "$STALE_HOURS" -gt 0 ] 2>/dev/null; then
  find "$STATE_DIR" -maxdepth 1 -type f \
    \( -name '*.inprogress' -o -name '*.blockcount' \) \
    -mmin "+$((STALE_HOURS * 60))" -delete 2>/dev/null
fi

exit 0
