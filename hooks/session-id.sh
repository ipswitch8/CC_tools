#!/usr/bin/env bash
# session-id.sh — single authoritative source for "which session am I?"
#
# Sourced by work-guard.sh (and usable by any other cwd-agnostic helper).
# Provides:  wg_resolve_session   -> prints the session id, or fails (rc 1)
#
# WHY THIS FILE EXISTS
# --------------------
# The original work-guard.sh INFERRED the session id from the filesystem:
#
#     enc="$(pwd -P | sed 's#/#-#g')"
#     proj="${HOME}/.claude/projects/${enc}"
#     [ -d "$proj" ] || proj="$(ls -dt "${HOME}"/.claude/projects/*/ | head -1)"
#     newest="$(ls -t "${proj%/}"/*.jsonl | head -1)"
#
# Three independent ways that produces ANOTHER session's id:
#
#   1. It probed $CLAUDE_SESSION_ID. The variable Claude Code actually exports
#      is $CLAUDE_CODE_SESSION_ID. The name never matched, so the "fast path"
#      was dead code and EVERY call fell through to the guessing below.
#   2. The `[ -d "$proj" ] ||` fallback selects the most-recently-touched
#      project directory ANYWHERE ON THE MACHINE — i.e. whichever *other*
#      session is currently most active. It triggers on any cwd that is not
#      exactly the project root: a subdirectory, a /var/tmp worktree, a
#      symlinked path (pwd -P resolves symlinks, the encoder does not), or a
#      path containing `.` or `_` (the sed only translates `/`).
#   3. Even on a hit, "newest .jsonl in the directory" is a shared racing
#      resource. Two concurrent sessions in one folder both resolve to whoever
#      flushed last, and it flips as they alternate turns. A freshly started
#      session whose transcript has not flushed yet inherits its predecessor's
#      id outright.
#
# Worse, all of that FAILED OPEN: a wrong id exited 0 and printed a cheerful
# "ARMED for session <someone else's id>".
#
# The id is not something to deduce. It is handed to us. Resolution order:
#
#   0. $WORK_GUARD_SESSION            explicit operator override
#   1. $CLAUDE_CODE_SESSION_ID        what Claude Code actually exports
#   2. $CLAUDE_SESSION_ID             legacy/compat name
#   3. pid pointer from record-session.sh, keyed on the owning `claude` PID
#      (covers env-stripped contexts; see that hook for how it is written)
#   4. FAIL, loudly, rc 1
#
# There is deliberately NO filesystem-scanning fallback. A guard that refuses
# to arm is recoverable. A guard armed against a stranger's session is not:
# it silently overwrites their task marker and its `done` deletes their
# sentinel out from under live work.

STATE_DIR="${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}"
PIDMAP_DIR="${STATE_DIR}/session-by-pid"

# Looks like a UUID? Cheap sanity gate so a mangled value can never become a
# state-file key.
wg_valid_session() {
  case "${1:-}" in
    [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-*-*-*-*) return 0 ;;
    *) return 1 ;;
  esac
}

# Walk our own process ancestry looking for the `claude` process that owns this
# shell, and return its PID. $CLAUDE_PID is exported and is the same value, so
# this only matters when the environment has been stripped.
wg_owning_claude_pid() {
  if [ -n "${CLAUDE_PID:-}" ]; then
    printf '%s' "$CLAUDE_PID"; return 0
  fi
  local pid ppid comm hops
  pid=$$
  hops=0
  while [ "$hops" -lt 12 ]; do
    read -r ppid comm < <(ps -o ppid=,comm= -p "$pid" 2>/dev/null)
    [ -n "${ppid:-}" ] || return 1
    case "$comm" in
      claude|claude-code) printf '%s' "$pid"; return 0 ;;
    esac
    case "$ppid" in 0|1) return 1 ;; esac
    pid="$ppid"
    hops=$((hops + 1))
  done
  return 1
}

wg_resolve_session() {
  local sid cpid

  for sid in "${WORK_GUARD_SESSION:-}" "${CLAUDE_CODE_SESSION_ID:-}" "${CLAUDE_SESSION_ID:-}"; do
    if [ -n "$sid" ] && wg_valid_session "$sid"; then
      printf '%s' "$sid"; return 0
    fi
  done

  cpid="$(wg_owning_claude_pid 2>/dev/null || true)"
  if [ -n "$cpid" ] && [ -r "${PIDMAP_DIR}/${cpid}" ]; then
    sid="$(head -n1 "${PIDMAP_DIR}/${cpid}" 2>/dev/null | tr -d '[:space:]')"
    if [ -n "$sid" ] && wg_valid_session "$sid"; then
      printf '%s' "$sid"; return 0
    fi
  fi

  return 1
}

wg_resolve_session_or_die() {
  local sid
  if ! sid="$(wg_resolve_session)"; then
    {
      echo "work-guard: cannot determine this session's id — refusing to act."
      echo
      echo "  Checked, in order:"
      echo "    \$WORK_GUARD_SESSION      = '${WORK_GUARD_SESSION:-}'"
      echo "    \$CLAUDE_CODE_SESSION_ID  = '${CLAUDE_CODE_SESSION_ID:-}'"
      echo "    \$CLAUDE_SESSION_ID       = '${CLAUDE_SESSION_ID:-}'"
      echo "    pid pointer under         ${PIDMAP_DIR}/"
      echo
      echo "  Guessing from ~/.claude/projects is NOT attempted: it returns"
      echo "  another live session's id, whose guard state this would then"
      echo "  overwrite. Failing closed instead."
      echo
      echo "  Fix: install record-session.sh as a SessionStart hook, or pass"
      echo "       the id explicitly:  WORK_GUARD_SESSION=<uuid> work-guard.sh ..."
    } >&2
    return 1
  fi
  printf '%s' "$sid"
}
