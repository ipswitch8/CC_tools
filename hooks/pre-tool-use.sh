#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# pre-tool-use.sh -- v4
#
# Fires on PreToolUse for all tools. Three jobs:
#   A. pipeline rules   gate interlock, ledger and token tamper guard, commit guard,
#                       verdict provenance and tickets
#   B. path tripwire    which folders a tool call may name
#   C. network notice   ask before a command that reaches the network
#
# ============================================================================
# WHAT CHANGED FROM v3, AND WHY
# ============================================================================
# v3 depended on `grep -P`. That is absent on stock macOS (BSD grep) and aborts
# on msys2 unless a UTF-8 locale is set, and with it gone the path boundary and
# the executed-script scan were skipped after a one-time warning. v4 uses no
# PCRE at all: commands are split into words by a small quote-aware lexer
# (POSIX awk) and every decision is made on those words in plain bash. The
# locale probe and the "PCRE unavailable" warning are gone with it.
#
# The path check in v3 judged only paths that began with '/', and compared them
# by string prefix. v4 first brings every path to one form:
#     backslashes -> '/',  C:/x and C:\x -> /c/x,  ~ and $HOME expanded,
#     relative paths resolved against the call's cwd,  '..' collapsed,
#     lower-cased on Windows and macOS (case-insensitive file systems)
# and then compares on a DIRECTORY boundary: a path is inside <root> when it is
# <root> or starts with <root>/. `/tmpfoo` is no longer "under /tmp", and
# `<project>-other` is no longer "inside <project>".
#
# Other changes:
#   * Quoted paths, ~, $HOME, --opt=/path, VAR=/path and redirect targets in a
#     shell command are checked. Heredoc bodies are data and are not.
#   * Glob `pattern`, NotebookEdit and Monitor are covered.
#   * The toolset (~/.claude/hooks, agents, skills, settings*.json, and the
#     project's own .claude/settings*.json) may be read but not written.
#     Production already enforces this with file permissions for ~/.claude;
#     this is the same rule for machines where the permissions were not set.
#     Operator override for maintenance sessions: CLAUDE_TOOLSET_MAINTENANCE=1.
#   * FAILS CLOSED. If this script dies part-way through a call that can change
#     things (Bash, PowerShell, Monitor, Write, Edit, MultiEdit, NotebookEdit),
#     the call is refused with the reason. Before, a crash was a non-blocking
#     error and the call went ahead unchecked. Operator override:
#     GUARD_FAIL_OPEN=1.
#   * A call to emit-gate-verdict.sh is accepted only from the gate agent it
#     names (see "Verdict provenance" below), and is given a ticket that the
#     gate hook requires before it believes the artifact.
#   * Network detection looks at the command word of each command (`curl ...`,
#     `npm install ...`), not at substrings, so `echo "run npm install"` and a
#     grep for the word fetch no longer raise the question.
#
# WHAT THIS IS NOT. A hook that reads command text is a tripwire for the usual
# spelling of a mistake. It is not a security boundary for a shell: a path can
# be built at run time in ways no text scan sees (an unknown variable, an
# interpreter one-liner, a symlink). The real limit on a shell is the OS: file
# permissions, the Claude Code sandbox, a container or a VM.
#
# KEPT FROM v3, unchanged in behaviour: the gate concurrency interlock, the
# damaged-ledger block, the three-state gate enforcement, the tokenised
# `git commit` detector and the rule that only commits to the PIPELINE
# repository are gated (component repositories stay free), and the explicit
# "no gate has been invoked at all" refusal.
#
# Portability: bash 3.2 or later, jq, POSIX awk. No GNU-only options.
#
# Hook event: PreToolUse

set -euo pipefail

# ── Fail closed ──────────────────────────────────────────────────────────────
# The only intended exits are 0 (allow / ask) and 2 (block). Anything else
# means the script itself failed. For a tool that can change things that must
# not read as "allow".
TOOL_NAME=""
_guard_exit() {
  local rc="$1"
  if [ "$rc" != "0" ] && [ "$rc" != "2" ]; then
    case "$TOOL_NAME" in
      ""|Bash|PowerShell|Monitor|Write|Edit|MultiEdit|NotebookEdit)
        pl_log "$_BASE" pre-tool-use guard-crash "exit=$rc" "tool=$TOOL_NAME" "fail_open=${GUARD_FAIL_OPEN:-0}" || true
        if [ "${GUARD_FAIL_OPEN:-0}" != "1" ]; then
          echo "Tool guard: pre-tool-use.sh failed (exit ${rc}) before it finished checking this ${TOOL_NAME:-tool} call, so the call is refused rather than allowed unchecked. This is a fault in the hook or its environment, not in your command: report it to the user. (Operator override: GUARD_FAIL_OPEN=1.)" >&2
          exit 2
        fi ;;
    esac
  fi
}
trap '_guard_exit $?' EXIT

# deny <rule> <message>: refuse the call. The message goes to the caller (stderr,
# exit 2); the rule id and the call go to the pipeline log, so a finished run
# shows which rules fired, how often, and against whom.
_BASE=""; _SID=""; CALLER_ID=""; CALLER_TYPE=""; COMMAND=""; IN_FILE_PATH=""; IN_PATH=""; _SUB=""
pl_log() { return 0; }                 # replaced when pipeline-lib.sh is sourced
_log_subject() {
  if [ -n "$COMMAND" ]; then printf '%s' "${COMMAND:0:160}"; else printf '%s' "${IN_FILE_PATH:-${IN_PATH:-${_SUB:-}}}"; fi
}
deny() {
  local rule="$1"; shift
  pl_log "$_BASE" pre-tool-use deny "rule=$rule" "tool=$TOOL_NAME" "caller=${CALLER_TYPE:-main}" "agent_id=$CALLER_ID" "what=$(_log_subject)" || true
  printf '%s\n' "$*" >&2
  exit 2
}

if ! command -v jq >/dev/null 2>&1; then
  deny jq-missing "Gate enforcement requires jq -- install it and ensure it is on PATH."
fi

BLOB=$(cat)

# One jq call for every short field; each on its own line, in this order.
# `f` removes CR and LF from inside a VALUE, so each value is exactly one line.
_read_fields() {
  printf '%s' "$BLOB" | jq -r '
  def f: (. // "") | tostring | gsub("[\r\n]"; " ");
  (.tool_name | f), (.session_id | f), (.cwd | f), (.agent_id | f), (.agent_type | f),
  (.tool_input.file_path | f), (.tool_input.path | f), (.tool_input.pattern | f),
  (.tool_input.notebook_path | f), (.tool_input.subagent_type | f),
  (.tool_input.run_in_background // false | f)'
}
_fields=$(_read_fields)
# Safety net. No value can contain a CR, so a CR here is a line ending: jq is
# writing CR LF and env-compat.sh has not dealt with it (its remembered answer
# is out of date, or the file was not copied with the rest of the hooks). Every
# comparison below would fail quietly and the call would be ALLOWED, so: have
# the shim look again, and if that does not cure it, refuse.
case "$_fields" in *$'\r'*)
  if command -v jq_compat_reprobe >/dev/null 2>&1; then jq_compat_reprobe; _fields=$(_read_fields); fi
  case "$_fields" in *$'\r'*)
    TOOL_NAME="unknown"
    deny jq-crlf "Tool guard: jq on this machine writes CR LF line endings and hooks/env-compat.sh is missing or could not correct it, so the guard cannot read the tool call. Copy the complete hooks directory (env-compat.sh included), or install a jq that writes LF. Refusing." ;;
  esac ;;
esac
{
  IFS= read -r TOOL_NAME || true
  IFS= read -r _SID || true
  IFS= read -r PAYLOAD_CWD || true
  IFS= read -r CALLER_ID || true
  IFS= read -r CALLER_TYPE || true
  IFS= read -r IN_FILE_PATH || true
  IFS= read -r IN_PATH || true
  IFS= read -r IN_PATTERN || true
  IFS= read -r IN_NOTEBOOK || true
  IFS= read -r _SUB || true
  IFS= read -r _BG || true
} <<EOF
$_fields
EOF
[ -n "$TOOL_NAME" ] || { deny payload-no-tool "Tool guard: the hook payload names no tool; refusing."; }

IS_SHELL=0
case "$TOOL_NAME" in Bash|PowerShell|Monitor) IS_SHELL=1 ;; esac
COMMAND=""
if [ "$IS_SHELL" = "1" ]; then
  COMMAND=$(printf '%s' "$BLOB" | jq -r '.tool_input.command // ""')
fi

# Guarded literals, assembled at run time. This hook refuses any Write whose
# CONTENT contains these strings, so this file cannot spell them out and still
# be writable by the tool it governs.
LEDGER_NAME="phase-""state.json"
LEDGER_TOKEN="phase-""state"
UNLOCK_TOKEN="gate-""bash-unlock"
TICKET_TOKEN="gate-""ticket"
EMITTER_NAME="emit-gate-verdict.sh"

HOOK_DIR="$(dirname "${BASH_SOURCE[0]}")"
if [ -f "$HOOK_DIR/pipeline-lib.sh" ]; then
  # shellcheck source=/dev/null
  . "$HOOK_DIR/pipeline-lib.sh"
  _BASE=$(resolve_pipeline_base "$_SID" 2>/dev/null || echo ".claude")
else _BASE=".claude"; fi
command -v pl_find_root >/dev/null 2>&1 || pl_find_root() { return 0; }
command -v pl_tree_fp >/dev/null 2>&1 || pl_tree_fp() { return 0; }
command -v pl_tree_changes >/dev/null 2>&1 || pl_tree_changes() { return 0; }
# shellcheck source=/dev/null
[ -f "$HOOK_DIR/gate-rules-lib.sh" ] && . "$HOOK_DIR/gate-rules-lib.sh"
[ -n "$_BASE" ] || _BASE=".claude"
STATE_FILE="$_BASE/$LEDGER_NAME"
PIPELINE_FILE="$_BASE/pipeline.json"
AGENT_STATE_DIR="${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}/agents"

# ════════════════════════════════════════════════════════════════════════════
# Shared helpers
# ════════════════════════════════════════════════════════════════════════════

# ── Case folding (Windows and macOS file systems ignore case) ────────────────
# Decided from the machine facts in env-compat.sh, the same source every hook
# uses: always on Windows and macOS; on Linux too when the project directory or
# ~/.claude ignores case (a Windows drive under WSL, a network share, ext4 with
# casefold). That is asked of each directory once and then read from the store.
# Folding when it is not needed only makes two distinct paths compare equal;
# NOT folding when it is needed lets ~/.CLAUDE/hooks pass as an ordinary path.
CASE_FOLD=0
if command -v env_os_into >/dev/null 2>&1; then
  env_os_into
  case "$ENV_OS" in windows|macos) CASE_FOLD=1 ;; esac
  if [ "$CASE_FOLD" = "0" ] && [ -z "${GUARD_CASE_FOLD:-}" ]; then
    for _cd in "${CLAUDE_PROJECT_DIR:-${PAYLOAD_CWD:-$PWD}}" "${HOME:-}/.claude"; do
      [ -n "$_cd" ] && [ -d "$_cd" ] || continue
      if env_dir_ci "${_cd%/}"; then CASE_FOLD=1; break; fi
    done
  fi
else
  case "${OSTYPE:-}" in msys*|cygwin*|win32*|darwin*) CASE_FOLD=1 ;; esac   # env-compat.sh is missing
fi
[ -n "${GUARD_CASE_FOLD:-}" ] && CASE_FOLD="$GUARD_CASE_FOLD"     # test hook
if [ "${BASH_VERSINFO[0]:-3}" -ge 4 ]; then
  eval 'lc() { LC_OUT="${1,,}"; }'
else
  lc() { LC_OUT="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"; }
fi

# ── norm_abs <absolute-or-drive path> -> NORM ────────────────────────────────
# Lexical only: nothing is read from disk, symlinks are not followed.
_collapse() {
  local p="$1" res="" part
  local IFS=/
  set -f
  for part in $p; do
    case "$part" in
      ''|.) ;;
      ..)   res="${res%/*}" ;;
      *)    res="$res/$part" ;;
    esac
  done
  set +f
  NORM="${res:-/}"
}
_drive_form() {      # C:/x or C: -> /c/x ; sets DF
  DF="$1"
  case "$DF" in
    [A-Za-z]:|[A-Za-z]:/*)
      lc "${DF%%:*}"
      DF="/${LC_OUT}${DF#?:}" ;;
  esac
}
norm_root() {        # for the guard's own roots: always treated as a path
  local p="${1//\\//}"
  _drive_form "$p"; p="$DF"
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  _collapse "$p"
  if [ "$CASE_FOLD" = "1" ]; then lc "$NORM"; NORM="$LC_OUT"; fi
}

norm_root "${HOME:-/nonexistent-home}";            HOME_N="$NORM"
CWD_RAW="${PAYLOAD_CWD:-$PWD}"
norm_root "$CWD_RAW";                              CWD_N="$NORM"
PROJECT_ROOT="${CLAUDE_PROJECT_DIR:-}"
[ -n "$PROJECT_ROOT" ] || PROJECT_ROOT="$PAYLOAD_CWD"
if [ -z "$PROJECT_ROOT" ]; then
  PROJECT_ROOT="$PWD"
  while [ "$PROJECT_ROOT" != "/" ] && [ ! -d "$PROJECT_ROOT/.claude" ]; do
    PROJECT_ROOT=$(dirname "$PROJECT_ROOT")
  done
  [ "$PROJECT_ROOT" = "/" ] && PROJECT_ROOT="$PWD"
fi
norm_root "$PROJECT_ROOT";                         PROJECT_N="$NORM"
PIPEROOT_N=""
if [ -n "${PIPELINE_ROOT:-}" ]; then norm_root "$PIPELINE_ROOT"; PIPEROOT_N="$NORM"; fi
TMPDIR_N=""
if [ -n "${TMPDIR:-}" ]; then norm_root "$TMPDIR"; TMPDIR_N="$NORM"; fi

# ── norm_path <word> <strict|loose> -> NORM, or return 1 = "not a path" ──────
# strict: the value IS a path (a file tool's argument); always judged.
# loose : a word from a shell command; judged only when it plainly names a
#         location: absolute, home-relative, a drive path, or climbing with '..'.
#         An absolute word whose first component does not exist on this machine
#         (`/api/v1`, a regex, `--exclude-dir /build`) is treated as text.
norm_path() {
  local p="$1" mode="${2:-loose}" pre first _was_drive
  NORM=""
  [ -n "$p" ] || return 1
  case "$p" in *://*) return 1 ;; esac                    # URL
  p="${p//\\//}"
  # home
  case "$p" in
    '~')    p="$HOME_N" ;;
    '~/'*)  p="$HOME_N/${p#??}" ;;
    '~'[A-Za-z_]*)                                         # ~user/...
            pre="${p%%/*}"; p="${HOME_N%/*}/${pre#?}${p#"$pre"}" ;;
  esac
  for pre in '$HOME' '${HOME}' '$env:HOME' '$env:USERPROFILE' '$Env:USERPROFILE' '$USERPROFILE' '${USERPROFILE}' '%USERPROFILE%' '%HOME%'; do
    case "$p" in "$pre"|"$pre"/*) p="${HOME_N}${p#"$pre"}" ;; esac
  done
  for pre in '$PWD' '${PWD}'; do
    case "$p" in "$pre"|"$pre"/*) p="${CWD_N}${p#"$pre"}" ;; esac
  done
  for pre in '$CLAUDE_PROJECT_DIR' '${CLAUDE_PROJECT_DIR}'; do
    case "$p" in "$pre"|"$pre"/*) p="${PROJECT_N}${p#"$pre"}" ;; esac
  done
  case "$p" in
    '$TMPDIR'*|'${TMPDIR}'*|'$TEMP'*|'$TMP'*|'${TEMP}'*|'${TMP}'*|'$env:TEMP'*|'$env:TMP'*|'%TEMP%'*|'%TMP%'*) return 1 ;;
    '$'*|'%'*) return 1 ;;                                 # some other variable: unknowable here
  esac
  _was_drive=0
  case "$p" in [A-Za-z]:|[A-Za-z]:/*) _was_drive=1 ;; esac    # a drive path is always a path
  _drive_form "$p"; p="$DF"
  case "$p" in
    /*) ;;
    *)
      if [ "$mode" = "loose" ]; then
        case "/$p/" in */../*) ;; *) return 1 ;; esac      # relative and not climbing: stays where it is
      fi
      p="$CWD_N/$p" ;;
  esac
  _collapse "$p"
  if [ "$mode" = "loose" ] && [ "$NORM" != "/" ] && [ "$_was_drive" = "0" ]; then
    first="${NORM#/}"; first="${first%%/*}"
    [ -e "/$first" ] || return 1
  fi
  if [ "$CASE_FOLD" = "1" ]; then lc "$NORM"; NORM="$LC_OUT"; fi
  return 0
}

under() {            # under <path> <root>: path is root or inside it
  [ -n "$2" ] || return 1
  [ "$2" = "/" ] && return 0
  [ "$1" = "$2" ] && return 0
  case "$1" in "$2"/*) return 0 ;; esac
  return 1
}

# ── Toolset: readable, not writable ──────────────────────────────────────────
is_toolset_path() {
  local p="$1" d
  for d in hooks agents skills commands state/agents; do
    under "$p" "$HOME_N/.claude/$d" && return 0
  done
  # The same directories at project level, wherever the project is. A project
  # agent overrides the user-level agent of the same name, so writing one is a
  # way to replace a gate; project hooks, skills and commands load next session.
  case "$p" in
    */.claude/agents|*/.claude/agents/*|*/.claude/skills|*/.claude/skills/*|*/.claude/commands|*/.claude/commands/*|*/.claude/hooks|*/.claude/hooks/*) return 0 ;;
  esac
  case "$p" in
    "$HOME_N/.claude/settings.json"|"$HOME_N/.claude/settings.local.json"|"$HOME_N/.claude/allowed-paths.json"|"$HOME_N/.claude.json") return 0 ;;
    # The user-level instruction file. It is loaded into every session on the
    # machine, so a session that could rewrite it could rewrite its own standing
    # rules (and every other session's). Both spellings: paths are lower-cased
    # before they get here on case-insensitive file systems.
    "$HOME_N/.claude/CLAUDE.md"|"$HOME_N/.claude/claude.md") return 0 ;;
    # Project-level settings can add hooks, permissions and environment for the
    # next session (including this guard's own switches), so they count too.
    "$PROJECT_N/.claude/settings.json"|"$PROJECT_N/.claude/settings.local.json"|"$CWD_N/.claude/settings.json"|"$CWD_N/.claude/settings.local.json") return 0 ;;
  esac
  return 1
}
toolset_block() {    # <shown path> <how>
  deny toolset-write "Toolset protection: '${1}' is part of the installed toolset (hooks, agents, skills, commands and settings, under ~/.claude or under a project's .claude, and the user-level ~/.claude/CLAUDE.md) and is not changed from inside a session (${2}). Reading it is fine. If a hook is blocking legitimate work, tell the user what it blocked and why -- do not edit or disable it. To maintain the toolset, work in a separate copy and sync it in. (Operator override for a maintenance session: CLAUDE_TOOLSET_MAINTENANCE=1.)"
}

# ── The session's own pipeline: its directory and its binding ───────────────
# While the pipeline is unfinished, the binding file is not written and the
# pipeline directory (or a directory above it inside .claude) is not removed or
# renamed. Either would leave the session with no pipeline, and so no gates.
# Files INSIDE the pipeline directory are a different matter: gate agents write
# their evidence there, and the plan is protected by its signature, not by this.
PSTATE_ROOT=""; PSTATE_BASE=""; PSTATE_BIND=""
pstate_init() {
  [ "${PIPE_OPEN:-0}" = "1" ] && [ "${PIPELINE_ADMIN:-0}" != "1" ] || return 0
  norm_root "$_BASE"; PSTATE_BASE="$NORM"
  case "$PSTATE_BASE" in */.claude/pipelines/*) PSTATE_ROOT="${PSTATE_BASE%/.claude/pipelines/*}" ;; *) PSTATE_BASE=""; return 0 ;; esac
  PSTATE_BIND="$PSTATE_ROOT/.claude/bindings/$_SID"
  if [ "$CASE_FOLD" = "1" ]; then lc "$PSTATE_BIND"; PSTATE_BIND="$LC_OUT"; fi
  return 0
}
is_pipeline_dir() {  # <normalised path>: the pipeline directory or an ancestor of it inside .claude
  [ -n "$PSTATE_BASE" ] || return 1
  local p="${1%/\*}"
  case "$p" in "$PSTATE_BASE"|"$PSTATE_ROOT/.claude/pipelines"|"$PSTATE_ROOT/.claude/bindings"|"$PSTATE_ROOT/.claude") return 0 ;; esac
  return 1
}
pstate_block() {     # <shown> <how>
  deny pipeline-state "Gate enforcement: '${1}' is this session's pipeline directory or its binding (${2}). Removing, renaming or rewriting it would leave the session with no pipeline and no gates, so it is refused while the pipeline is unfinished. If the pipeline should be abandoned, that is the user's decision: they run 'bash ~/.claude/hooks/pipeline-ctl.sh abandon <session-id>' in their own terminal."
}

# ── Allowed locations ────────────────────────────────────────────────────────
_EXTRAS_LOADED=0; EXTRAS=""
_load_extras() {
  [ "$_EXTRAS_LOADED" = "1" ] && return 0
  _EXTRAS_LOADED=1
  local f
  for f in "$PROJECT_ROOT/.claude/allowed-paths.json" "${HOME:-}/.claude/allowed-paths.json"; do
    [ -f "$f" ] || continue
    EXTRAS="${EXTRAS}$(jq -r '.extra_allowed_paths[]? // empty' "$f" 2>/dev/null || true)
"
  done
}
is_allowed_path() {  # <normalised path>
  local p="$1" d e
  under "$p" "$PROJECT_N" && return 0
  [ -n "$PIPEROOT_N" ] && under "$p" "$PIPEROOT_N" && return 0
  under "$p" "$HOME_N/.claude" && return 0
  for d in /usr /bin /sbin /lib /lib64 /opt \
           /tmp /var/tmp /dev/shm /temp /private/tmp /private/var/folders /var/folders \
           /var/log /dev/fd \
           /c/windows "/c/program files" "/c/program files (x86)" /c/programdata \
           /applications /library /system \
           /Applications /Library /System; do
    under "$p" "$d" && return 0
  done
  for d in .nvm .pyenv .rbenv .cargo .rustup .go .local/bin .local/lib .local/share/logs; do
    under "$p" "$HOME_N/$d" && return 0
  done
  case "$p" in
    /dev/null|/dev/stdin|/dev/stdout|/dev/stderr|/dev/zero|/dev/random|/dev/urandom|/dev/tty) return 0 ;;
    /proc/cpuinfo|/proc/meminfo|/proc/version|/proc/loadavg|/proc/uptime|/etc/os-release) return 0 ;;
    /c/users/*/appdata|/c/users/*/appdata/*|/c/Users/*/AppData|/c/Users/*/AppData/*) return 0 ;;
  esac
  [ -n "$TMPDIR_N" ] && under "$p" "$TMPDIR_N" && return 0
  _load_extras
  if [ -n "$EXTRAS" ]; then
    while IFS= read -r e; do
      [ -n "$e" ] || continue
      case "$e" in
        *'*') norm_root "${e%\*}"; case "$p" in "$NORM"*) return 0 ;; esac ;;   # explicit prefix wildcard
        *)    norm_root "$e"; under "$p" "$NORM" && return 0 ;;
      esac
    done <<EOF
$EXTRAS
EOF
  fi
  return 1
}
boundary_block() {   # <shown> <normalised>
  deny path-outside "Filesystem boundary: access to '${1}' (resolved: ${2}) is not permitted. Allowed: the project directory (${PROJECT_N}), ~/.claude/ (read), system program and library directories, temp and log paths. If '${1}' is text and not a path (a pattern, a message), put it in a file with the Write tool and pass the file. For a genuinely new location, add it to .claude/allowed-paths.json (extra_allowed_paths) in the project, or ask the user."
}
check_file_path() {  # <raw path> <read|write> : a file tool's argument
  local raw="$1" how="$2" n
  [ -n "$raw" ] || return 0
  norm_path "$raw" strict || return 0
  n="$NORM"
  if [ "$how" = "write" ] && [ "${CLAUDE_TOOLSET_MAINTENANCE:-0}" != "1" ] && is_toolset_path "$n"; then
    toolset_block "$raw" "$TOOL_NAME"
  fi
  if [ "$how" = "write" ] && [ -n "$PSTATE_BIND" ] && [ "$n" = "$PSTATE_BIND" ]; then
    pstate_block "$raw" "$TOOL_NAME"
  fi
  is_allowed_path "$n" || boundary_block "$raw" "$n"
  return 0
}

# ── Command lexer ────────────────────────────────────────────────────────────
# Splits a shell command into words the way a shell would, without running
# anything. One output line per word:  <type><US><word>
#   C command word   W argument   A VAR=value before a command
#   R redirect target             S end of a command (; | & newline ( ) )
# Quotes are removed, backslash escapes resolved (bash) or kept (PowerShell),
# comments and heredoc bodies skipped.
US=$(printf '\037')
TOK_N=0
# The awk program is read from a quoted here-document so that no shell, old or
# new, has to parse its quotes and parentheses inside a command substitution.
IFS= read -r -d '' LEX_AWK <<'AWK' || true
function emit(t, w) { gsub(/\n/, " ", w); printf "%s%s%s\n", t, US, w }
function sep() { flush(); redir = 0; cmdpos = 1; if (!lastsep) { emit("S", ""); lastsep = 1 } }
function flush(   t) {
  if (!have) return
  have = 0
  if (word == "") return
  t = "W"
  if (redir) { t = "R"; redir = 0 }
  else if (cmdpos == 1) {
    if (!quoted && word ~ /^[A-Za-z_][A-Za-z0-9_]*=/) t = "A"
    else if (!quoted && (word == "if" || word == "then" || word == "else" || word == "elif" || word == "do" || word == "while" || word == "until" || word == "!" || word == "{" || word == "}" || word == "time")) { word = ""; quoted = 0; return }
    else { t = "C"; cmdpos = 0
      if (word == "sudo" || word == "env" || word == "nohup" || word == "nice" || word == "command" || word == "exec" || word == "xargs" || word == "timeout" || word == "builtin") cmdpos = 2 }
  } else if (cmdpos == 2) {
    if (word ~ /^-/ || word ~ /^[0-9.]+[smhd]?$/) t = "W"
    else if (word ~ /^[A-Za-z_][A-Za-z0-9_]*=/) t = "A"
    else { t = "C"; cmdpos = 0
      if (word == "sudo" || word == "env" || word == "nohup" || word == "nice" || word == "command" || word == "exec" || word == "xargs" || word == "timeout" || word == "builtin") cmdpos = 2 }
  }
  emit(t, word); lastsep = 0
  word = ""; quoted = 0
}
function add(c) { word = word c; have = 1 }
BEGIN { US = sprintf("%c", 31) }
{ s = s $0 "\n" }
END {
  gsub(/\r/, "", s)
  n = length(s); i = 1; cmdpos = 1; lastsep = 1; nhd = 0; hdone = 0
  while (i <= n) {
    c = substr(s, i, 1); d = substr(s, i + 1, 1)
    if (st == "sq") { if (c == "\047") st = ""; else add(c); i++; continue }
    if (st == "dq") {
      if (c == "\"") { st = ""; i++; continue }
      if (mode == "bash" && c == "\\") {
        if (d == "\n") { i += 2; continue }
        if (d == "$" || d == "`" || d == "\"" || d == "\\") { add(d); i += 2; continue }
        add(c); i++; continue
      }
      if (mode == "ps" && c == "`" && d != "") { add(d); i += 2; continue }
      add(c); i++; continue
    }
    if (c == "\047") { st = "sq"; have = 1; quoted = 1; i++; continue }
    if (c == "\"")   { st = "dq"; have = 1; quoted = 1; i++; continue }
    if (c == "\\" && mode == "bash") {
      if (d == "\n") { i += 2; continue }
      if (d != "") { add(d); quoted = 1 }
      i += 2; continue
    }
    if (c == "#" && !have) {                      # comment to end of line
      while (i <= n && substr(s, i, 1) != "\n") i++
      continue
    }
    if (c == " " || c == "\t") { flush(); i++; continue }
    if (c == "\n") {
      sep(); i++
      while (hdone < nhd) {                       # skip pending heredoc bodies
        hdone++
        while (i <= n) {
          j = i
          while (j <= n && substr(s, j, 1) != "\n") j++
          ln = substr(s, i, j - i); i = j + 1
          if (hdash[hdone]) sub(/^\t+/, "", ln)
          if (ln == hdel[hdone]) break
        }
      }
      continue
    }
    if (c == "$" && d == "(" && substr(s, i + 2, 1) == "(") {      # $(( arithmetic )): numbers, not words
      e = index(substr(s, i + 3), "))")
      if (e > 0) { add("0"); i += e + 4; continue }
    }
    if (c == "$" && d == "(") { flush(); i += 2; sep(); continue }
    if (c == "&" && d == ">") { i++; continue }   # &> : handled as a redirect
    if (c == ";" || c == "|" || c == "&" || c == "(" || c == ")" || c == "`") {
      if (c == "`" && mode == "ps") { if (d != "") add(d); i += 2; continue }
      sep(); i++; continue
    }
    if (c == ">" || c == "<") {
      if (have && !quoted && word ~ /^[0-9]+$/) { have = 0; word = "" } else flush()
      if (c == "<" && d == "<") {
        if (substr(s, i + 2, 1) == "<") { i += 3; continue }          # here-string
        i += 2; dash = 0
        if (substr(s, i, 1) == "-") { dash = 1; i++ }
        while (substr(s, i, 1) == " " || substr(s, i, 1) == "\t") i++
        del = ""
        while (i <= n) {
          c = substr(s, i, 1)
          if (c == " " || c == "\t" || c == "\n" || c == ";" || c == "|" || c == "&" || c == ")" || c == "<" || c == ">") break
          if (c != "\047" && c != "\"" && c != "\\") del = del c
          i++
        }
        if (del != "") { nhd++; hdel[nhd] = del; hdash[nhd] = dash }
        continue
      }
      i++
      if (c == ">" && (substr(s, i, 1) == ">" || substr(s, i, 1) == "|")) i++
      if (substr(s, i, 1) == "&") {
        i++
        if (substr(s, i, 1) ~ /[0-9-]/) { while (substr(s, i, 1) ~ /[0-9-]/) i++; continue }
      }
      redir = 1; continue
    }
    add(c); i++
  }
  flush()
}
AWK
_lex_into() {        # <text> <bash|ps> : append its words to TOK_T / TOK_W
  local line
  while IFS= read -r line; do
    TOK_T[$TOK_N]="${line%%"$US"*}"
    TOK_W[$TOK_N]="${line#*"$US"}"
    TOK_N=$((TOK_N + 1))
  done < <(printf '%s\n' "$1" | awk -v mode="$2" "$LEX_AWK" 2>/dev/null || true)
  return 0
}
# A command handed to another shell as ONE quoted argument (bash -c "...",
# eval "...", powershell -Command "...") is itself a command: read its words
# too, appended after the outer ones. Nesting is followed four levels deep.
# Not followed: text for another machine or container (ssh, docker exec), and
# interpreter one-liners (python -c), which are not shell.
_expand_inline() {
  local i=0 cmd="" prev="" n=0 t w m
  while [ "$i" -lt "$TOK_N" ] && [ "$n" -lt 4 ]; do
    t="${TOK_T[$i]}"; w="${TOK_W[$i]}"; i=$((i + 1))
    case "$t" in
      S) cmd=""; prev=""; continue ;;
      C) cmd="${w##*/}"; cmd="${cmd%.exe}"; prev=""; continue ;;
      W) ;;
      *) continue ;;
    esac
    m=""
    case "$cmd" in
      eval) m=bash ;;
      bash|sh|zsh|dash|ksh|su|wsl)
        case "$prev" in -c|-lc|-ic|-lic) m=bash ;; esac ;;
      powershell|pwsh|cmd)
        case "$prev" in -c|-Command|-command|/c|/C|/k|/K) m=ps ;; esac ;;
    esac
    if [ -n "$m" ]; then
      TOK_T[$TOK_N]="S"; TOK_W[$TOK_N]=""; TOK_N=$((TOK_N + 1))
      _lex_into "$w" "$m"; n=$((n + 1))
    fi
    prev="$w"
  done
  return 0
}
lex_command() {      # <command text> <bash|ps>
  TOK_N=0
  _lex_into "$1" "$2"
  _expand_inline
  return 0
}

# ── FIX 2 (v3): locale-independent detection of a git commit ─────────────────
# No regex engine. Tokenise, find a `git` word, walk git's global options, and
# see whether the next word is `commit`. Returns the -C argument (if any) in
# GIT_COMMIT_TARGET_DIR so the caller can tell WHICH repository is being
# committed to. Handles `git -C <dir> commit`, `git -c k=v commit`,
# `git --git-dir=<d> commit`, `git --work-tree=<d> commit`, tabs, runs of spaces.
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
      # Reject a quoted/commented mention.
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

# Resolve the repository a commit would land in, so component-repo commits
# (explicitly sanctioned by CLAUDE.md) are not caught by a pipeline-repo guard.
same_repo_as_pipeline() {
  local target_dir="$1" payload_cwd="$2"
  local dir="${target_dir:-$payload_cwd}"
  [ -n "$dir" ] || dir="$PWD"
  [ -d "$dir" ] || return 0        # cannot resolve -> assume pipeline; fail closed
  local a b
  a=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || echo "")
  b=$(git -C "$(dirname "$STATE_FILE")" rev-parse --show-toplevel 2>/dev/null \
      || git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || echo "")
  [ -n "$a" ] || return 0          # not a repo we can read -> fail closed
  [ -n "$b" ] || return 0
  [ "$a" = "$b" ]
}

# Lex the command once; every later check reads the same words.
if [ "$IS_SHELL" = "1" ]; then
  if [ "$TOOL_NAME" = "PowerShell" ]; then lex_command "$COMMAND" ps; else lex_command "$COMMAND" bash; fi
fi
# Every word of the command with its quotes removed, joined. Name checks run on
# this as well as on the raw text, so a quote placed inside a guarded name
# (ph''ase-...) no longer hides it. A wildcard or a variable still does; no
# text check can close that.
ALLW=""
_i=0
while [ "$_i" -lt "$TOK_N" ]; do ALLW="$ALLW ${TOK_W[$_i]}"; _i=$((_i + 1)); done

# ── Commit detection on the lexed words ──────────────────────────────────────
# Finds `git ... commit` wherever the lexer can see a command: after wrappers,
# inside `bash -c "..."`, with the command word quoted or backslashed, with any
# global option before the subcommand, and through a git alias that expands to
# commit. Sets GIT_COMMIT_TARGET_DIR like detect_git_commit.
detect_git_commit_tok() {
  local i=0 j w sub target a
  GIT_COMMIT_TARGET_DIR=""
  while [ "$i" -lt "$TOK_N" ]; do
    if [ "${TOK_T[$i]}" = "C" ]; then
      w="${TOK_W[$i]##*/}"; w="${w%.exe}"
      if [ "$w" = "git" ]; then
        j=$((i + 1)); target=""; sub=""
        while [ "$j" -lt "$TOK_N" ] && [ "${TOK_T[$j]}" = "W" ]; do
          case "${TOK_W[$j]}" in
            -C) target=""; [ $((j + 1)) -lt "$TOK_N" ] && target="${TOK_W[$((j + 1))]}"; j=$((j + 2)) ;;
            -c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env) j=$((j + 2)) ;;
            -*) j=$((j + 1)) ;;
            *)  sub="${TOK_W[$j]}"; break ;;
          esac
        done
        case "$sub" in
          commit) GIT_COMMIT_TARGET_DIR="$target"; return 0 ;;
          ''|add|status|diff|log|show|branch|checkout|switch|restore|fetch|pull|push|merge|rebase|reset|stash|tag|remote|rev-parse|ls-files|config|init|clone|worktree|describe|blame|grep|mv|rm|clean|cherry-pick|revert|apply|am|bisect|submodule|reflog|cat-file|for-each-ref|show-ref|symbolic-ref|update-index|ls-tree|rev-list|shortlog|format-patch|archive|gc|fsck|version|help|diff-tree|diff-index|write-tree|read-tree|check-ignore|notes|range-diff|sparse-checkout|maintenance|bundle|var|hash-object|merge-base|name-rev|verify-pack|count-objects|prune|repack|pack-refs|update-ref|commit-tree|mktree|stripspace|interpret-trailers|whatchanged|annotate|difftool|mergetool|gui|citool|instaweb|lfs) ;;
          *) a="$(git -C "${target:-${PAYLOAD_CWD:-.}}" config --get "alias.$sub" 2>/dev/null || true)"
             case " $a " in *" commit "*|*"commit "*) GIT_COMMIT_TARGET_DIR="$target"; return 0 ;; esac ;;
        esac
      fi
    fi
    i=$((i + 1))
  done
  return 1
}

# Files this command would run or print (the command word itself, any word with
# a script extension, the arguments of an interpreter or of cat). EXEC_N entries
# in EXEC_F (path) and EXEC_W (as written).
EXEC_N=0
collect_exec_files() {
  local seg="" i=0 t w scan f
  EXEC_N=0
  while [ "$i" -lt "$TOK_N" ]; do
    t="${TOK_T[$i]}"; w="${TOK_W[$i]}"; i=$((i + 1))
    case "$t" in
      S) seg=""; continue ;;
      C) seg="${w##*/}"; seg="${seg%.exe}" ;;
      A) continue ;;
    esac
    scan=0
    if [ "$t" = "C" ]; then scan=1; fi
    case "$w" in *.sh|*.py|*.bash|*.pl|*.rb|*.js|*.ps1|*.psm1|*.bat|*.cmd|*.php|*.lua|*.tcl|*.mk|Makefile|makefile) scan=1 ;; esac
    case "$seg" in bash|sh|zsh|dash|source|.|python|python3|perl|ruby|node|pwsh|powershell|cat|type|Get-Content|gc) scan=1 ;; esac
    [ "$scan" = "1" ] || continue
    f="$w"
    case "$f" in '~/'*) f="${HOME}/${f#??}" ;; esac
    case "$f" in /*|[A-Za-z]:*) ;; *) f="${CWD_RAW%/}/$f" ;; esac
    [ -f "$f" ] || continue
    EXEC_F[$EXEC_N]="$f"; EXEC_W[$EXEC_N]="$w"; EXEC_N=$((EXEC_N + 1))
  done
  return 0
}
COMMIT_VIA=""
script_commits() {   # does a file this command runs contain a git commit?
  local i=0
  while [ "$i" -lt "$EXEC_N" ]; do
    case "${EXEC_F[$i]}" in "$HOME"/.claude/hooks/*) i=$((i + 1)); continue ;; esac
    if grep -qE '(^|[^[:alnum:]_-])git([[:space:]]+[^[:space:]|;&#]+)*[[:space:]]+commit([[:space:]]|$)' "${EXEC_F[$i]}" 2>/dev/null; then
      COMMIT_VIA="${EXEC_W[$i]}"; return 0
    fi
    i=$((i + 1))
  done
  return 1
}
is_commit() {
  [ "$IS_SHELL" = "1" ] || return 1
  if detect_git_commit_tok; then return 0; fi
  if detect_git_commit "$COMMAND"; then return 0; fi
  if script_commits; then return 0; fi
  return 1
}
if [ "$IS_SHELL" = "1" ]; then collect_exec_files; fi

# ════════════════════════════════════════════════════════════════════════════
# A. Pipeline rules
# ════════════════════════════════════════════════════════════════════════════

# Record that this Claude Code build labels tool calls made inside a subagent.
# The provenance rule below treats "no agent id" as "the main session" only
# once that has been seen, so a build that never sends the field keeps the old
# behaviour instead of refusing every verdict. With GATE_PROVENANCE=required
# no such record is consulted: an unlabelled call is the main session, always.
case "$_SID$CALLER_ID" in *[!A-Za-z0-9_.-]*) CALLER_ID="" ;; esac
if [ -n "$CALLER_ID" ] && [ -n "$_SID" ] && [ ! -f "$AGENT_STATE_DIR/$_SID/.tool-ids-seen" ]; then
  mkdir -p "$AGENT_STATE_DIR/$_SID" 2>/dev/null && : > "$AGENT_STATE_DIR/$_SID/.tool-ids-seen" 2>/dev/null || true
fi
LABELS_SEEN=0
if [ "${GATE_PROVENANCE:-auto}" = "required" ] || { [ -n "$_SID" ] && [ -f "$AGENT_STATE_DIR/$_SID/.tool-ids-seen" ]; }; then LABELS_SEEN=1; fi

# ── Where the pipeline stands ────────────────────────────────────────────────
PIPE_PRESENT=0      # this session has a pipeline (plan and ledger)
PIPE_OPEN=0         # ... and it is not finished
LEDGER_OK=0
IDX=0; TOTAL=0
if [ -f "$STATE_FILE" ] && [ -f "$PIPELINE_FILE" ]; then
  PIPE_PRESENT=1
  if jq -e . "$STATE_FILE" >/dev/null 2>&1; then
    LEDGER_OK=1
    IDX=$(jq -r '.current_phase_index // 0' "$STATE_FILE" 2>/dev/null || echo 0)
    TOTAL=$(jq '.phases | length' "$PIPELINE_FILE" 2>/dev/null || echo 0)
    # Audit W11: sanitize before arithmetic -- a non-numeric value must not be
    # able to surface as a spurious block under `set -e`.
    case "$IDX"   in ''|*[!0-9]*) IDX=0   ;; esac
    case "$TOTAL" in ''|*[!0-9]*) TOTAL=0 ;; esac
    if [ "$IDX" -lt "$TOTAL" ]; then PIPE_OPEN=1; fi
  else
    PIPE_OPEN=1     # unreadable ledger: treat as unfinished
  fi
fi

# ── Who is calling ───────────────────────────────────────────────────────────
#   main  the orchestrating session          gate  the gate agent that is in flight
#   sub   any other subagent (a worker, or a gate agent that is not the one launched)
INFLIGHT=""
if [ -f "$_BASE/gate-inflight" ]; then
  # No age limit here: a long test run is still the gate in flight. The file is
  # removed when that gate stops.
  INFLIGHT=$(cut -d' ' -f1 "$_BASE/gate-inflight" 2>/dev/null || echo "")
fi
CALLER_TYPE_R="$CALLER_TYPE"
if [ -z "$CALLER_TYPE_R" ] && [ -n "$CALLER_ID" ] && [ -f "$AGENT_STATE_DIR/$_SID/$CALLER_ID" ]; then
  CALLER_TYPE_R=$(tr -d '\r\n' < "$AGENT_STATE_DIR/$_SID/$CALLER_ID" 2>/dev/null || echo "")
fi
CALLER_KIND="main"
if [ -n "$CALLER_ID" ]; then
  if [ -n "$INFLIGHT" ] && [ "$CALLER_TYPE_R" = "$INFLIGHT" ]; then CALLER_KIND="gate"; else CALLER_KIND="sub"; fi
fi
if [ -z "$CALLER_TYPE" ]; then CALLER_TYPE="$CALLER_TYPE_R"; fi

# ── Is this a call to the verdict emitter? ───────────────────────────────────
IS_EMIT=0; E_AGENT=""; E_PHASE=""; E_PIPE=""; E_BASE="$_BASE"
if [ "$IS_SHELL" = "1" ] && [ "$TOK_N" -gt 0 ]; then
  _i=0; _emit_at=-1
  while [ "$_i" -lt "$TOK_N" ]; do
    case "${TOK_T[$_i]}" in
      C|W) case "${TOK_W[$_i]##*/}" in "$EMITTER_NAME") _emit_at=$_i; break ;; esac ;;
    esac
    _i=$((_i + 1))
  done
  if [ "$_emit_at" -ge 0 ]; then
    IS_EMIT=1; _npos=0
    _i=$((_emit_at + 1))
    while [ "$_i" -lt "$TOK_N" ]; do
      if [ "${TOK_T[$_i]}" = "S" ]; then break; fi
      if [ "${TOK_T[$_i]}" != "W" ]; then _i=$((_i + 1)); continue; fi
      _w="${TOK_W[$_i]}"; _nx=""
      if [ $((_i + 1)) -lt "$TOK_N" ] && [ "${TOK_T[$((_i + 1))]}" = "W" ]; then _nx="${TOK_W[$((_i + 1))]}"; fi
      case "$_w" in
        --agent)    E_AGENT="$_nx"; _i=$((_i + 2)); continue ;;
        --phase)    E_PHASE="$_nx"; _i=$((_i + 2)); continue ;;
        --pipeline) E_PIPE="$_nx";  _i=$((_i + 2)); continue ;;
        --verdict|--summary|--finding|--findings-file|--junit-xml|--xml|--target-test|--target|--scope) _i=$((_i + 2)); continue ;;
        --*) ;;
        *) _npos=$((_npos + 1))
           if [ "$_npos" = "1" ] && [ -z "$E_PHASE" ]; then E_PHASE="$_w"; fi
           if [ "$_npos" = "2" ] && [ -z "$E_AGENT" ]; then E_AGENT="$_w"; fi ;;
      esac
      _i=$((_i + 1))
    done
    if [ -n "$E_PIPE" ]; then
      case "$E_PIPE" in */*|*..*) E_PIPE="" ;; esac
      _pfx="$(pl_find_root "$_SID" 2>/dev/null || true)"
      if [ -n "$E_PIPE" ] && [ -d "${_pfx}.claude/pipelines/${E_PIPE}" ]; then E_BASE="${_pfx}.claude/pipelines/${E_PIPE}"; fi
    fi
    if [ -f "$E_BASE/pipeline.json" ]; then
      if [ -z "$E_AGENT" ] && [ -f "$E_BASE/gate-inflight" ]; then
        E_AGENT=$(cut -d' ' -f1 "$E_BASE/gate-inflight" 2>/dev/null || echo "")
      fi
      if [ -z "$E_PHASE" ] && [ -f "$E_BASE/$LEDGER_NAME" ]; then
        _ei=$(jq -r '.current_phase_index // 0' "$E_BASE/$LEDGER_NAME" 2>/dev/null || echo 0)
        case "$_ei" in ''|*[!0-9]*) _ei=0 ;; esac
        E_PHASE=$(jq -r --argjson i "$_ei" '.phases[$i].id // ""' "$E_BASE/pipeline.json" 2>/dev/null || echo "")
      fi
    fi
  fi
fi

# ── Gate concurrency interlock ───────────────────────────────────────────────
if [ "$TOOL_NAME" = "Agent" ] || [ "$TOOL_NAME" = "Task" ]; then
  if [ -n "$_SUB" ] && [ "$PIPE_PRESENT" = "1" ] && [ "$LEDGER_OK" = "1" ]; then
    _ISGATE=$(jq -r --arg a "$_SUB" --argjson i "$IDX" \
      '(.phases[$i].gate_agents // []) | index($a) // -1' "$PIPELINE_FILE" 2>/dev/null || echo -1)
    if [ "$_ISGATE" != "-1" ] && [ "$_ISGATE" != "null" ]; then
      if [ "$_BG" = "true" ]; then
        deny gate-background "Gate concurrency: '${_SUB}' is a gate agent for this phase and must run SYNCHRONOUSLY. Re-invoke it with run_in_background:false and wait for its verdict. A backgrounded gate races the next one on the verdict breadcrumb, and a lost verdict silently disables enforcement for this phase."
      fi
      _LOCK="$_BASE/gate-inflight"
      if [ -f "$_LOCK" ]; then
        _L_AGENT=$(cut -d' ' -f1 "$_LOCK" 2>/dev/null || echo "")
        _L_TIME=$(cut -d' ' -f2 "$_LOCK" 2>/dev/null || echo 0)
        case "$_L_TIME" in ''|*[!0-9]*) _L_TIME=0 ;; esac
        _L_AGE=$(( $(date +%s) - _L_TIME ))
        if [ "$_L_AGE" -ge 0 ] && [ "$_L_AGE" -le 1800 ] && [ "$_L_AGENT" != "$_SUB" ]; then
          deny gate-one-at-a-time "Gate concurrency: gate agent '${_L_AGENT}' was invoked ${_L_AGE}s ago and has not returned a verdict yet. Run gates ONE AT A TIME -- wait for '${_L_AGENT}' to finish before invoking '${_SUB}'. (If '${_L_AGENT}' is genuinely finished, its verdict was not recorded; re-invoke it, or remove ${_LOCK} to clear.)"
        fi
      fi
      # A gate must be the agent the toolset ships. A project-level file with
      # the same name takes priority in Claude Code, so a session could replace
      # a gate with one that always passes. Refuse to launch a shadowed gate
      # unless the user has listed the override in ~/.claude/allowed-paths.json
      # ("gate_agent_overrides": ["<path to the .md file>"]).
      _d="${CWD_RAW%/}"; _d="${_d//\\//}"; _n=0
      _OVR=""
      if [ -f "${HOME}/.claude/allowed-paths.json" ]; then
        _OVR=$(jq -r '.gate_agent_overrides[]? // empty' "${HOME}/.claude/allowed-paths.json" 2>/dev/null || true)
      fi
      while [ -n "$_d" ] && [ "$_n" -lt 40 ]; do
        if [ -d "$_d/.claude/agents" ]; then
          norm_root "$_d/.claude/agents"
          if [ "$NORM" != "$HOME_N/.claude/agents" ]; then
            _shadow=$(grep -rlE "^name:[[:space:]]*${_SUB}[[:space:]]*$" "$_d/.claude/agents" 2>/dev/null | head -1 || true)
            if [ -n "$_shadow" ]; then
              norm_root "$_shadow"; _shn="$NORM"; _ok=0
              while IFS= read -r _e; do
                [ -n "$_e" ] || continue
                norm_root "$_e"
                if [ "$NORM" = "$_shn" ]; then _ok=1; fi
              done < <(printf '%s\n' "$_OVR")
              if [ "$_ok" = "0" ]; then
                deny gate-shadowed "Gate enforcement: the gate agent '${_SUB}' is shadowed by a project-level definition at ${_shadow}, which Claude Code would run instead of the one in ~/.claude/agents. A gate defined by the project it judges is not a gate. Tell the user. (If the override is intended, the user lists that file under gate_agent_overrides in ~/.claude/allowed-paths.json.)"
              fi
            fi
          fi
        fi
        case "$_d" in */*) _d="${_d%/*}" ;; *) _d="" ;; esac
        _n=$((_n + 1))
      done
      printf '%s %s\n' "$_SUB" "$(date +%s)" > "$_LOCK" 2>/dev/null || true
      pl_log "$_BASE" pre-tool-use gate-launched "agent=$_SUB" "phase_index=$IDX"
    fi
  fi
fi

# ── Damaged ledger: never fail open in silence ───────────────────────────────
if [ "$PIPE_PRESENT" = "1" ] && [ "$LEDGER_OK" = "0" ]; then
  if is_commit; then
    deny ledger-damaged-commit "Gate enforcement: the pipeline ledger at ${STATE_FILE} is unreadable, so gate state cannot be evaluated. Refusing to commit rather than committing past gates that may not have passed. Let the Stop hook rebuild it (validate-pipeline resets on a content change), or remove the pipeline directory if it is finished."
  fi
  if [ ! -f "$_BASE/ledger-damage-warned" ]; then
    : > "$_BASE/ledger-damage-warned" 2>/dev/null || true
    deny ledger-damaged-warn "Gate enforcement: the pipeline ledger at ${STATE_FILE} is unreadable. Gate enforcement is NOT active -- tool calls are no longer being checked against gate state, and this warning is shown once. git commit stays blocked until the ledger is readable. Retry this call to proceed."
  fi
fi

if [ "$PIPE_PRESENT" = "1" ]; then

  # ── File tools: the pipeline's own records are not edited by hand ──────────
  if [[ "$TOOL_NAME" == "Write" || "$TOOL_NAME" == "Edit" || "$TOOL_NAME" == "MultiEdit" || "$TOOL_NAME" == "NotebookEdit" ]]; then
    FILE_PATH="${IN_FILE_PATH:-$IN_NOTEBOOK}"
    case "$FILE_PATH" in
      *"$LEDGER_TOKEN"*)
        deny ledger-write "Gate enforcement: Cannot modify the gate ledger via ${TOOL_NAME} -- all state mutations are managed exclusively by the stop hook." ;;
      *"$UNLOCK_TOKEN"*)
        deny unlock-write "Gate enforcement: Cannot modify the shell unlock token via ${TOOL_NAME} -- only the phase-gate hook can issue them." ;;
      *"$TICKET_TOKEN"*)
        deny ticket-write "Gate enforcement: Cannot modify a verdict ticket via ${TOOL_NAME} -- tickets are issued by the tool guard when a gate agent submits its verdict." ;;
    esac
    # A verdict artifact is written by the emitter, never by hand. (A hand-written
    # one would not count anyway: it has no ticket. This says so up front.)
    _FP_N="${FILE_PATH//\\//}"
    case "$_FP_N" in
      */gate-artifacts/*/work/*) ;;
      */gate-artifacts/*/*.json|gate-artifacts/*/*.json)
        deny verdict-file-write "Gate enforcement: verdict files under gate-artifacts/ are written only by ~/.claude/hooks/${EMITTER_NAME}, run by the gate agent itself. A verdict written with ${TOOL_NAME} is not counted. If you are a gate agent, run the emitter; if you are the orchestrator, invoke the gate agent." ;;
      */pipeline-log.jsonl|*/gate-history.jsonl|*/.claude/bindings/*|.claude/bindings/*)
        deny pipeline-record-write "Gate enforcement: ${FILE_PATH} is a record kept by the hooks (log, verdict history or session binding). It is not edited from a session." ;;
    esac
    CONTENT=""
    if [ "$TOOL_NAME" = "Write" ]; then
      CONTENT=$(printf '%s' "$BLOB" | jq -r '.tool_input.content // ""')
    elif [ "$TOOL_NAME" = "Edit" ]; then
      CONTENT=$(printf '%s' "$BLOB" | jq -r '.tool_input.new_string // ""')
    elif [ "$TOOL_NAME" = "MultiEdit" ]; then
      CONTENT=$(printf '%s' "$BLOB" | jq -r '[.tool_input.edits[]?.new_string // ""] | join("\n")')
    elif [ "$TOOL_NAME" = "NotebookEdit" ]; then
      CONTENT=$(printf '%s' "$BLOB" | jq -r '.tool_input.new_source // ""')
    fi
    case "$CONTENT" in
      *"$LEDGER_TOKEN"*)
        deny ledger-in-content "Gate enforcement: File contents reference the gate ledger -- this could be used to bypass gate enforcement via script execution. All state mutations are managed exclusively by the stop hook." ;;
      *"$UNLOCK_TOKEN"*)
        deny unlock-in-content "Gate enforcement: File contents reference the shell unlock token -- this could be used to forge one. Only the phase-gate hook can issue them." ;;
      *"$TICKET_TOKEN"*)
        deny ticket-in-content "Gate enforcement: File contents reference the verdict ticket -- this could be used to forge one. Tickets are issued by the tool guard only." ;;
    esac
  fi

  # ── Which tools the gate state governs ─────────────────────────────────────
  # File-writing tools, every tool that runs shell commands (Monitor included),
  # and MCP tools unless their name says they only read. GATE_MCP_ALLOW lists
  # further MCP tool names (shell patterns, space-separated) to leave alone.
  GATED=0
  case "$TOOL_NAME" in
    Write|Edit|MultiEdit|NotebookEdit|Bash|PowerShell|Monitor) GATED=1 ;;
    mcp__*)
      GATED=1
      lc "${TOOL_NAME##*__}"
      case "$LC_OUT" in
        get*|list*|read*|search*|query*|fetch*|find*|describe*|view*|show*|status*|check*|count*|*_get|*_list|*_read|*_search|*_query|*_status|screenshot*|navigate*|snapshot*) GATED=0 ;;
      esac
      for _g in ${GATE_MCP_ALLOW:-}; do
        # shellcheck disable=SC2254
        case "$TOOL_NAME" in $_g) GATED=0 ;; esac
      done ;;
  esac

  if [ "$GATED" = "1" ] && [ "$PIPE_OPEN" = "1" ] && [ "$LEDGER_OK" = "1" ]; then
      GATE_RESULTS=$(jq -c '.current_gate_results // {}' "$STATE_FILE")
      AWAITING_COMMIT=$(jq -r '.awaiting_commit // false' "$STATE_FILE")

      if [ "$AWAITING_COMMIT" = "true" ]; then
        PHASE_NAME=$(jq -r ".phases[$IDX].name" "$PIPELINE_FILE")
        deny awaiting-commit "Gate enforcement: All gates passed for ${PHASE_NAME} but the commit has not happened yet. Commit this phase before writing new code."
      fi

      NEXT_GATE=""
      GATE_TOTAL=0
      while IFS= read -r agent; do
        [ -n "$agent" ] || continue
        GATE_TOTAL=$((GATE_TOTAL+1))
        PASSED=$(echo "$GATE_RESULTS" | jq -r --arg a "$agent" '(.[$a] // false) | if type == "object" then (.result // "FAIL") else tostring end')
        if [ "$PASSED" != "true" ] && [ "$PASSED" != "PASS" ]; then
          [ -n "$NEXT_GATE" ] || NEXT_GATE="$agent"
        fi
      done < <(jq -r ".phases[$IDX].gate_agents[]?" "$PIPELINE_FILE" 2>/dev/null)

      ANY_RAN=$(echo "$GATE_RESULTS" | jq '[to_entries[]] | length > 0')

      # Three-state gate enforcement (unchanged semantics):
      #   true          = PASS  -> block tools (no post-gate changes)
      #   "remediation" = FAIL  -> allow tools (agent fixing issues)
      #   absent        = not yet run -> allow tools (normal work)
      # Two callers pass while a gate is pending:
      #   * the emitter call itself. It is how a gate records its verdict; it
      #     used to be refused for every judgment gate after the first, which
      #     cost a second invocation of that gate.
      #   * the gate agent that is in flight, for shell commands, when Claude
      #     Code labels its calls. This replaces the timed unlock for it.
      # The timed unlock still serves builds that send no labels. Where labels
      # are sent it is not used at all: the gate in flight is recognised by its
      # label, and the unlock no longer opens the shell for the orchestrator or
      # for a worker that happens to run inside the five minutes.
      if [ -n "$NEXT_GATE" ] && [ "$ANY_RAN" = "true" ]; then
        HAS_REMEDIATION=$(echo "$GATE_RESULTS" | jq 'to_entries | any(.value == "remediation")')
        PHASE_NAME=$(jq -r ".phases[$IDX].name" "$PIPELINE_FILE")
        if [ "$HAS_REMEDIATION" = "true" ]; then
          :
        elif [ "$IS_EMIT" = "1" ]; then
          :
        elif [ "$IS_SHELL" = "1" ] && [ "$CALLER_KIND" = "gate" ]; then
          :
        elif [ "$IS_SHELL" = "1" ] && [ -f "$_BASE/$UNLOCK_TOKEN" ] && [ "$LABELS_SEEN" != "1" ]; then
          NONCE_EXPIRES=$(jq -r '.expires // 0' "$_BASE/$UNLOCK_TOKEN" 2>/dev/null || echo "0")
          case "$NONCE_EXPIRES" in ''|*[!0-9]*) NONCE_EXPIRES=0 ;; esac
          NOW=$(date +%s)
          # Audit W9: expires=0 (the date-fallback sentinel) means "already expired".
          if [ "$NONCE_EXPIRES" != "0" ] && [ "$NOW" -le "$NONCE_EXPIRES" ]; then
            :
          else
            rm -f "$_BASE/$UNLOCK_TOKEN" 2>/dev/null || true
            deny unlock-expired "Gate enforcement: shell unlock expired for ${PHASE_NAME}. Re-invoke the pending gate agent '${NEXT_GATE}'."
          fi
        elif [ "$CALLER_KIND" = "sub" ]; then
          deny gate-pending "Gate enforcement: you are a subagent (${CALLER_TYPE:-unknown type}) and gate '${NEXT_GATE}' is pending for ${PHASE_NAME}, so file changes and commands are refused until the orchestrator has run it. Do not look for another way to make the change. Stop, and say in your result that this call was refused and why."
        else
          deny gate-pending "Gate enforcement: Cannot continue -- pending gate agent '${NEXT_GATE}' has not passed for ${PHASE_NAME}. Invoke ${NEXT_GATE} before continuing."
        fi
      fi

      # ── The commit guard ───────────────────────────────────────────────────
      # Applies to every tool that runs shell commands, and to a commit however
      # it is spelled where the words can be read (see detect_git_commit_tok),
      # including a script file that contains one.
      if [ "$IS_SHELL" = "1" ] && is_commit; then
        if same_repo_as_pipeline "$GIT_COMMIT_TARGET_DIR" "$PAYLOAD_CWD"; then
          PHASE_NAME=$(jq -r ".phases[$IDX].name" "$PIPELINE_FILE")
          _via=""; if [ -n "$COMMIT_VIA" ]; then _via=" (the commit is inside ${COMMIT_VIA})"; fi
          if [ -n "$NEXT_GATE" ]; then
            if [ "$ANY_RAN" != "true" ]; then
              # The never-started case, named explicitly. Nothing else in this
              # system watches for it -- every other check reacts to a gate
              # that IS pending, and none can react to a cycle never begun.
              deny commit-no-gate-run "Gate enforcement: REFUSING TO COMMIT${_via} -- no gate agent has been invoked AT ALL for ${PHASE_NAME}. This is not a pending gate; it is an unreviewed phase. ${GATE_TOTAL} gate(s) are required and 0 have run. Invoke '${NEXT_GATE}' first, then the rest in the order listed in pipeline.json. (Committing a dependency/component repo is unaffected -- this block applies only to the pipeline repository itself.)"
            else
              deny commit-gate-pending "Gate enforcement: Cannot commit${_via} -- gate agent '${NEXT_GATE}' has not passed for ${PHASE_NAME}. Run all gate agents before committing."
            fi
          elif [ "$GATE_TOTAL" = "0" ]; then
            deny commit-no-gates-listed "Gate enforcement: Cannot commit${_via} -- pipeline.json lists no gate for ${PHASE_NAME}, so nothing has reviewed this phase. Re-invoke the planner to repair the plan."
          else
            # Every gate has passed. Is the tree still the one they passed?
            _cur=$(pl_tree_fp "$_BASE" 2>/dev/null || true)
            if [ -n "$_cur" ]; then
              _pid=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE")
              while IFS= read -r agent; do
                [ -n "$agent" ] || continue
                _vt=$(jq -r '.recorded.tree // ""' "$_BASE/gate-artifacts/$_pid/$agent.json" 2>/dev/null || echo "")
                if [ -n "$_vt" ] && [ "$_vt" != "$_cur" ]; then
                  _ch=$(pl_tree_changes "$_BASE" "$_vt" "$_cur" 2>/dev/null || true)
                  deny commit-tree-changed "Gate enforcement: Cannot commit${_via} -- the working tree changed after gate '${agent}' passed for ${PHASE_NAME} (changed: ${_ch:-unknown}). A PASS covers the tree the gate saw, and this is a different one. Run the gates again on the tree as it is now, then commit. If the changed files are build or test output, they belong in .gitignore."
                fi
              done < <(jq -r ".phases[$IDX].gate_agents[]?" "$PIPELINE_FILE" 2>/dev/null)
            fi
          fi
        fi
        # Different repository: sanctioned component-repo commit. Allowed.
      fi

      # ── Ledger / token tamper guard for shell commands ─────────────────────
      if [ "$IS_SHELL" = "1" ]; then
        case "$COMMAND$ALLW" in
          *"$LEDGER_TOKEN"*)
            deny ledger-in-command "Gate enforcement: Cannot reference the gate ledger in ${TOOL_NAME} -- use Read to inspect, Agent to invoke gates. All state mutations are managed exclusively by the stop hook." ;;
          *"$UNLOCK_TOKEN"*)
            deny unlock-in-command "Gate enforcement: Cannot reference the shell unlock token in ${TOOL_NAME} -- only the phase-gate hook can issue them." ;;
          *"$TICKET_TOKEN"*)
            deny ticket-in-command "Gate enforcement: Cannot reference the verdict ticket in ${TOOL_NAME} -- tickets are issued by the tool guard only." ;;
          *PIPELINE_ADMIN*)
            deny admin-switch-in-command "Gate enforcement: PIPELINE_ADMIN is an operator switch. It is set by the user in the environment Claude Code is started from, not inside a command." ;;
        esac

        # Files this command would run or print: refuse if they carry the tokens.
        _i=0
        while [ "$_i" -lt "$EXEC_N" ]; do
          _f="${EXEC_F[$_i]}"; _w="${EXEC_W[$_i]}"; _i=$((_i + 1))
          if grep -qF -e "$LEDGER_TOKEN" "$_f" 2>/dev/null; then
            deny ledger-in-script "Gate enforcement: File '${_w}' references the gate ledger -- execution blocked. All state mutations are managed exclusively by the stop hook."
          fi
          if grep -qF -e "$UNLOCK_TOKEN" -e "$TICKET_TOKEN" "$_f" 2>/dev/null; then
            deny token-in-script "Gate enforcement: File '${_w}' references the shell unlock token or the verdict ticket -- execution blocked. Only the hooks can issue them."
          fi
        done

        # ── The session's tie to its pipeline is not loosened from inside ────
        # Re-binding to another pipeline, or starting a nested Claude Code run
        # (a new session, with no pipeline and so no gates), would both step
        # out from under an unfinished pipeline. The user can do either from
        # their own terminal, or start Claude Code with PIPELINE_ADMIN=1.
        if [ "${PIPELINE_ADMIN:-0}" != "1" ]; then
          _i=0
          while [ "$_i" -lt "$TOK_N" ]; do
            _t="${TOK_T[$_i]}"; _w="${TOK_W[$_i]##*/}"; _nx=""
            if [ $((_i + 1)) -lt "$TOK_N" ] && [ "${TOK_T[$((_i + 1))]}" = "W" ]; then _nx="${TOK_W[$((_i + 1))]}"; fi
            _i=$((_i + 1))
            case "$_t" in C|W) ;; *) continue ;; esac
            case "$_w" in
              pipeline-ctl.sh)
                case "$_nx" in
                  accept-baseline)
                    deny baseline-accept "Gate enforcement: accepting a known-reds baseline is the user's decision, so 'pipeline-ctl.sh accept-baseline' is refused from a session. Tell the user which test is failing, why you believe it is a known red, and which baseline file it would go in; they run the command in their own terminal if they agree." ;;
                  bind|reattach|init|abandon)
                    deny pipeline-rebind "Gate enforcement: this session's pipeline is not finished (phase $((IDX + 1)) of ${TOTAL}), so 'pipeline-ctl.sh ${_nx}' is refused: it would move the session off the pipeline and its gates. Finish the pipeline. If it should be abandoned, that is the user's decision: they run 'bash ~/.claude/hooks/pipeline-ctl.sh abandon <session-id>' in their own terminal." ;;
                esac ;;
              claude|claude.exe|claude.cmd)
                if [ "$_t" = "C" ]; then
                  case "$_nx" in
                    --version|-v|--help|-h|doctor|update|mcp|config) ;;
                    *) deny nested-session "Gate enforcement: starting another Claude Code run from inside a gated pipeline is refused. A nested run is a new session with no pipeline, so nothing it does would be gated. Use the Agent tool for delegated work." ;;
                  esac
                fi ;;
            esac
          done
        fi
      fi
  fi
fi

# ── Verdict provenance and tickets ───────────────────────────────────────────
# A call to the emitter is the ONLY way a gate verdict gets recorded. Two rules:
#   1. It must come from the gate agent it names. Claude Code labels each tool
#      call made inside a subagent with that subagent's id and type; the type
#      must equal the --agent being submitted. The main session (no label) may
#      not submit a verdict. GATE_PROVENANCE decides what "no label" means:
#        auto (default)  the main session, once this build has been seen to
#                        label subagent calls; before that, unknown: allowed
#        required        always the main session: refused. Set this in
#                        settings.json "env" once you have seen labels arrive;
#                        it removes the dependence on a state file
#        off             no provenance rule
#   2. An accepted call is given a ticket: <base>/<ticket>.<phase>.<agent>,
#      holding the time. phase-gate.sh believes an artifact only when a ticket
#      of matching age exists, so a verdict file that did not come through this
#      door is ignored.
EMIT_TICKET=""
if [ "$IS_EMIT" = "1" ] && [ -f "$E_BASE/pipeline.json" ]; then
  if [ "${GATE_PROVENANCE:-auto}" != "off" ]; then
    if [ -n "$CALLER_ID" ]; then
      if [ -n "$CALLER_TYPE_R" ] && [ -n "$E_AGENT" ] && [ "$CALLER_TYPE_R" != "$E_AGENT" ]; then
        deny verdict-wrong-agent "Gate enforcement: this verdict is for gate '${E_AGENT}', but the call comes from a '${CALLER_TYPE_R}' subagent. A gate verdict is accepted only from the gate agent it belongs to. If you are '${CALLER_TYPE_R}' and a gate for this phase, submit with --agent ${CALLER_TYPE_R}. Otherwise do not submit: report your result to the orchestrator, who will invoke '${E_AGENT}'."
      fi
    elif [ "$LABELS_SEEN" = "1" ]; then
      deny verdict-from-orchestrator "Gate enforcement: gate verdicts are submitted by the gate agent itself, not by the orchestrating session. Invoke the gate agent${E_AGENT:+ '${E_AGENT}'} with the Agent tool and let it run ${EMITTER_NAME}. A verdict submitted from here is not counted."
    fi
  fi
  case "$E_PHASE$E_AGENT" in
    *[!A-Za-z0-9_.-]*|'') ;;
    *) if [ -n "$E_PHASE" ] && [ -n "$E_AGENT" ]; then EMIT_TICKET="$E_BASE/${TICKET_TOKEN}.${E_PHASE}.${E_AGENT}"; fi ;;
  esac
fi

# ════════════════════════════════════════════════════════════════════════════
# B. Path tripwire
# ════════════════════════════════════════════════════════════════════════════
pstate_init
case "$TOOL_NAME" in
  Read)
    check_file_path "${IN_FILE_PATH:-$IN_PATH}" read ;;
  Grep)
    check_file_path "$IN_PATH" read ;;
  Glob)
    check_file_path "$IN_PATH" read
    # A pattern can carry its own location: /etc/**, C:/Users/*, ~/x/*, ../../*
    _pat="${IN_PATTERN//\\//}"
    case "$_pat" in
      /*|'~'*|[A-Za-z]:/*|*../*)
        _dir="${_pat%%[\*\?\[\{]*}"                  # the part before the first wildcard
        case "$_dir" in */) ;; *) _dir="${_dir%/*}/" ;; esac
        [ -n "$_dir" ] && check_file_path "$_dir" read ;;
    esac ;;
  Write|Edit|MultiEdit)
    check_file_path "$IN_FILE_PATH" write ;;
  NotebookEdit)
    check_file_path "${IN_NOTEBOOK:-$IN_FILE_PATH}" write ;;
esac

if [ "$IS_SHELL" = "1" ] && [ "$TOK_N" -gt 0 ]; then
  _seg_cmd=""; _cp_last=""; _seg_inplace=0; _i=0
  _maint="${CLAUDE_TOOLSET_MAINTENANCE:-0}"
  _judge() {         # <word> <type>
    local w="$1" t="$2" n rel=0
    if ! norm_path "$w" loose; then
      # Relative and not climbing: it stays inside the project, so there is no
      # boundary question. It can still name a protected file (the project's
      # .claude/settings.local.json, the session's binding, the pipeline
      # directory), so it is resolved for those checks only.
      case "$w$CWD_N" in *.claude*) ;; *) return 0 ;; esac
      case "$w" in -*|*://*) return 0 ;; esac
      norm_path "$w" strict || return 0
      rel=1
    fi
    n="$NORM"
    if [ "$n" = "/" ] && [ "$t" != "R" ]; then
      # A lone "/" is far more often division or a separator than the root
      # directory; judge it only for commands that take a path there.
      case "$_seg_cmd" in
        cd|pushd|ls|dir|find|fd|tree|du|rm|rmdir|cp|mv|cat|chmod|chown|chgrp|tar|zip|grep|rg|ag|touch|ln|stat|Get-ChildItem|gci|Set-Location|sl|Remove-Item|ri) ;;
        *) return 0 ;;
      esac
    fi
    if [ "$_maint" != "1" ] && is_toolset_path "$n"; then
      if [ "$t" = "R" ]; then toolset_block "$w" "redirect in ${TOOL_NAME}"; fi
      case "$_seg_cmd" in
        sed|perl|ruby)
          # reading with sed -n is fine; only an in-place edit is a write
          if [ "$_seg_inplace" = "1" ]; then toolset_block "$w" "${_seg_cmd} in-place edit in ${TOOL_NAME}"; fi ;;
        rm|rmdir|mv|chmod|chown|chgrp|ln|tee|truncate|dd|touch|mkdir|patch|unlink|shred|\
        Remove-Item|Move-Item|Rename-Item|Set-Content|Add-Content|Out-File|New-Item|Clear-Content|ri|mi|del|erase|ren|rd)
          toolset_block "$w" "${_seg_cmd} in ${TOOL_NAME}" ;;
        cp|install|rsync|Copy-Item|copy|xcopy|robocopy|cpi)
          _cp_last="$w" ;;                           # only the destination (last word) is a write
      esac
    fi
    if [ -n "$PSTATE_BASE" ]; then
      if [ "$n" = "$PSTATE_BIND" ]; then
        if [ "$t" = "R" ]; then pstate_block "$w" "redirect in ${TOOL_NAME}"; fi
        case "$_seg_cmd" in
          rm|mv|tee|truncate|dd|touch|ln|unlink|shred|cp|install|sed|perl|Remove-Item|Move-Item|Rename-Item|Set-Content|Add-Content|Out-File|New-Item|Clear-Content|Copy-Item|ri|mi|del|erase|ren)
            pstate_block "$w" "${_seg_cmd} in ${TOOL_NAME}" ;;
        esac
      elif is_pipeline_dir "$n"; then
        case "$_seg_cmd" in
          rm|rmdir|mv|Remove-Item|Move-Item|Rename-Item|ri|mi|del|erase|ren|rd)
            pstate_block "$w" "${_seg_cmd} in ${TOOL_NAME}" ;;
        esac
      fi
    fi
    if [ "$rel" = "1" ]; then return 0; fi
    is_allowed_path "$n" || boundary_block "$w" "$n"
    return 0
  }
  _seg_end() {
    if [ -n "$_cp_last" ]; then toolset_block "$_cp_last" "${_seg_cmd} destination in ${TOOL_NAME}"; fi
    _seg_cmd=""; _cp_last=""; _seg_inplace=0
  }
  while [ "$_i" -lt "$TOK_N" ]; do
    _t="${TOK_T[$_i]}"; _w="${TOK_W[$_i]}"; _i=$((_i + 1))
    case "$_t" in
      S) _seg_end; continue ;;
      C) if [ -z "$_seg_cmd" ] || [ "$_seg_cmd" = "sudo" ] || [ "$_seg_cmd" = "env" ] || [ "$_seg_cmd" = "command" ] || [ "$_seg_cmd" = "exec" ] || [ "$_seg_cmd" = "xargs" ] || [ "$_seg_cmd" = "nohup" ] || [ "$_seg_cmd" = "nice" ] || [ "$_seg_cmd" = "timeout" ] || [ "$_seg_cmd" = "builtin" ]; then
           _seg_cmd="${_w##*/}"; _seg_cmd="${_seg_cmd%.exe}"
         fi
         _judge "$_w" C ;;
      A) case "${_w%%=*}" in
           *PATH|*PATHS|*DIRS) ;;                    # colon-separated search lists (PATH, PYTHONPATH, ...)
           *) _judge "${_w#*=}" A ;;
         esac ;;
      R) _judge "$_w" R ;;
      W) case "$_w" in
           --*=*) _judge "${_w#*=}" W ;;
           -i*|--in-place*|-pi*) _seg_inplace=1 ;;
           -*)    ;;
           *)     case "$_seg_cmd" in cp|install|rsync|Copy-Item|copy|xcopy|robocopy|cpi) _cp_last="" ;; esac
                  # `env-compat.sh rm-tree <dir>` deletes a tree: judge its paths as rm's.
                  if [ "$_w" = "rm-tree" ] && [ "$_i" -ge 2 ]; then
                    case "${TOK_W[$((_i - 2))]##*/}" in env-compat.sh) _seg_cmd="rm" ;; esac
                  fi
                  _judge "$_w" W
                  case "$_seg_cmd" in
                    cd|pushd|Set-Location|sl|chdir)       # later relative words are relative to here
                      if norm_path "$_w" strict; then CWD_N="$NORM"; fi ;;
                  esac ;;
         esac ;;
    esac
  done
  _seg_end
fi

# ── Leaving with "allow" ─────────────────────────────────────────────────────
# Logs the call (tools that change things, not reads), and, for the main
# session, re-emits the pipeline state and rules when nothing else has told the
# model for GATE_REMIND_SECS (default 25 minutes). In a long unattended turn no
# prompt is submitted, so this is the only emitter that fires on its own.
finish_allow() {
  if [ "${GATE_LOG:-on}" = "on" ]; then
    case "$TOOL_NAME" in
      Bash|PowerShell|Monitor|Write|Edit|MultiEdit|NotebookEdit|Agent|Task|mcp__*)
        pl_log "$_BASE" pre-tool-use allow "tool=$TOOL_NAME" "caller=${CALLER_TYPE:-main}" "agent_id=$CALLER_ID" "what=$(_log_subject)" || true ;;
    esac
  fi
  if [ "${1:-}" != "quiet" ] && [ "$CALLER_KIND" = "main" ] && [ "$PIPE_OPEN" = "1" ] && [ "$LEDGER_OK" = "1" ] \
     && command -v gr_reminder_due >/dev/null 2>&1 && gr_reminder_due "$_BASE"; then
    _ctx="$(gr_digest "$_BASE" 2>/dev/null || true)"
    if [ -n "$_ctx" ]; then
      gr_mark_emitted "$_BASE"
      pl_log "$_BASE" pre-tool-use told-model "event=PreToolUse reminder" "chars=${#_ctx}" || true
      jq -cn --arg c "REMINDER (no prompt has been submitted for a while; this is where the pipeline stands).
$_ctx" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}' 2>/dev/null || true
    fi
  fi
  return 0
}

# The call has passed every blocking check: issue the verdict ticket.
if [ -n "$EMIT_TICKET" ]; then
  printf '%s %s\n' "$(date +%s)" "${CALLER_ID:-unlabelled}" > "$EMIT_TICKET" 2>/dev/null || true
  pl_log "$_BASE" pre-tool-use ticket-issued "phase=$E_PHASE" "agent=$E_AGENT" "caller=${CALLER_TYPE:-unlabelled}" "agent_id=$CALLER_ID" || true
  finish_allow quiet
  exit 0             # the emitter is local; no network question
fi

# ════════════════════════════════════════════════════════════════════════════
# C. Network notice
# ════════════════════════════════════════════════════════════════════════════
case "$TOOL_NAME" in
  WebFetch|WebSearch|mcp__puppeteer__puppeteer_navigate|mcp__puppeteer__puppeteer_screenshot|mcp__brave__search)
    pl_log "$_BASE" pre-tool-use ask "rule=network-tool" "tool=$TOOL_NAME" "caller=${CALLER_TYPE:-main}" || true
    jq -cn '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:"Internet access required -- approval needed."}}'
    exit 0 ;;
esac

if [ "$IS_SHELL" = "1" ]; then
  # Same list as v3, matched on the command word (and its first argument where
  # v3 named one) instead of anywhere in the text. _netw is the word that
  # matched: the notice names it, because the command shown beside it is only
  # the first 80 characters and the match is often further along (after a
  # "cd <dir> &&", or on a later line).
  _net=0; _netw=""; _i=0
  while [ "$_i" -lt "$TOK_N" ] && [ "$_net" = "0" ]; do
    if [ "${TOK_T[$_i]}" = "C" ]; then
      _c="${TOK_W[$_i]##*/}"; _c="${_c%.exe}"
      _a=""; _j=$((_i + 1))
      while [ "$_j" -lt "$TOK_N" ] && [ "${TOK_T[$_j]}" = "W" ]; do      # first argument that is not an option
        case "${TOK_W[$_j]}" in -*) _j=$((_j + 1)) ;; *) _a="${TOK_W[$_j]}"; break ;; esac
      done
      case "$_c" in
        curl|wget|fetch|ssh|scp|Invoke-WebRequest|Invoke-RestMethod) _net=1; _netw="$_c" ;;
        git)        _j=$((_i + 1))                                       # skip git's own options
                    while [ "$_j" -lt "$TOK_N" ] && [ "${TOK_T[$_j]}" = "W" ]; do
                      case "${TOK_W[$_j]}" in -C|-c) _j=$((_j + 2)) ;; -*) _j=$((_j + 1)) ;; *) break ;; esac
                    done
                    if [ "$_j" -lt "$TOK_N" ] && [ "${TOK_T[$_j]}" = "W" ] && [ "${TOK_W[$_j]}" = "fetch" ]; then _net=1; _netw="git fetch"; fi ;;
        npm)        case "$_a" in install|i|ci|update) _net=1; _netw="$_c $_a" ;; esac ;;
        pip|pip3)   case "$_a" in install|upgrade) _net=1; _netw="$_c $_a" ;; esac ;;
        brew)       case "$_a" in install|upgrade) _net=1; _netw="$_c $_a" ;; esac ;;
        apt|apt-get) case "$_a" in install|upgrade) _net=1; _netw="$_c $_a" ;; esac ;;
        yarn|pnpm)  case "$_a" in add|install) _net=1; _netw="$_c $_a" ;; esac ;;
        cargo)      case "$_a" in add|install) _net=1; _netw="$_c $_a" ;; esac ;;
        go)         case "$_a" in get|install) _net=1; _netw="$_c $_a" ;; esac ;;
        gem|bundle) if [ "$_a" = "install" ]; then _net=1; _netw="$_c $_a"; fi ;;
        docker)     case "$_a" in pull|push) _net=1; _netw="$_c $_a" ;; esac ;;
      esac
    fi
    _i=$((_i + 1))
  done
  if [ "$_net" = "1" ]; then
    pl_log "$_BASE" pre-tool-use ask "rule=network-command" "match=$_netw" "tool=$TOOL_NAME" "caller=${CALLER_TYPE:-main}" "what=$(_log_subject)" || true
    # One line: a multi-line command would otherwise show only its first line.
    _shown="$(printf '%s' "${COMMAND:0:160}" | tr '\r\n\t' '   ')"
    [ "${#COMMAND}" -gt 160 ] && _shown="${_shown}..."
    jq -cn --arg r "Network operation detected: '${_netw}' in: ${_shown} -- approval needed." \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
    exit 0
  fi
fi

finish_allow
exit 0
