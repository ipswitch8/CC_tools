#!/usr/bin/env bash
# env-compat.sh — THE ONE PLACE for differences between machines (GENERIC).
# (It was jq-compat.sh; that file's job is section 1 here.)
#
# Sourced first by every hook script. It costs nothing on a machine that needs
# nothing: no process is started when it is sourced on Linux or macOS, and one
# small file is read on Windows.
#
# The rule for every other script: do not work around a machine difference
# where you happen to meet it. Put the handling here and call it. The test
# suite checks the two that have bitten: no hook strips CR from jq output
# itself, and every hook that calls jq sources this file.
#
# Contents
#   0. The facts store                   env_fact, env_fact_set, env_dir_ci, env_facts_refresh
#                                        ~/.claude/state/env-facts: what every hook reads
#   1. jq line endings (Windows)         the `jq` function
#   2. What kind of machine this is      env_os, env_case_insensitive (the probe),
#                                        env_long_paths, env_path_limit, env_arg_limit
#   3. Names that are safe everywhere    env_name_ok
#   4. Deleting a directory tree         env_rm_tree   (Windows long paths)
#   5. Temporary directories             env_tmpdir    (short paths)
#   6. Path-length budget                env_path_room
#   7. Doctor                            env_doctor, env_doctor_record (start of every pipeline)
#
# From a shell (agents use these):
#   bash ~/.claude/hooks/env-compat.sh doctor              what this machine is, and what to watch for
#                                                          (run for you at the start of every pipeline)
#   bash ~/.claude/hooks/env-compat.sh facts               the stored facts, as the hooks read them
#   bash ~/.claude/hooks/env-compat.sh get <key>           one stored fact
#   bash ~/.claude/hooks/env-compat.sh refresh             work the facts out again and store them
#   bash ~/.claude/hooks/env-compat.sh is-ci [dir]         does this directory ignore case in file names?
#   bash ~/.claude/hooks/env-compat.sh tmpdir [label]      make a temporary directory with a short path; prints it
#   bash ~/.claude/hooks/env-compat.sh rm-tree <dir>...    delete a directory tree, long paths included
#   bash ~/.claude/hooks/env-compat.sh check-name <name>   is this a safe file name on every system?
#   bash ~/.claude/hooks/env-compat.sh path-room <path>    characters left before the path-length limit
#
# ── 1. jq line endings ───────────────────────────────────────────────────────
# A jq built as a native Windows program writes CR LF. Git Bash drops the CR at
# the very end of a `$(jq ...)`, so single values look fine, but every line
# before the last keeps its CR: a multi-line read gets "Write<CR>" for a tool
# name, nothing compares equal, and the tool guard allows the call. (A jq built
# for MSYS2 or Cygwin writes LF and is unaffected.)
#   - Linux, macOS: nothing is done.
#   - Windows (Git Bash, MSYS2, Cygwin): finds out ONCE per machine how the
#     installed jq ends its lines and stores it as the fact jq_eol (the store is
#     tied to jq's path, so a different jq is examined again):
#       lf      nothing to do
#       binary  jq accepts --binary, which makes it write LF: every call gets it
#       tr      otherwise the output is passed through `tr -d '\r'`
#     and defines a `jq` shell function accordingly. Exit codes are preserved.
# Hooks call `jq` plainly and trust its output; they do not strip CR themselves.
# (Cleaning CR out of DATA is a different thing and stays where it is: a
# command's text, a file written by a Windows editor, the output of python.)
# jq_compat_reprobe: forget the remembered answer and examine jq again. The
# tool guard calls it if it ever sees a CR in jq output anyway.
#
# Test switches: JQ_COMPAT_FORCE=1 (treat jq as on Windows), ENV_COMPAT_FACTS=<file>
# (the store), ENV_COMPAT_OS=windows|macos|linux (pretend to be that system),
# ENV_COMPAT_LONGPATHS=0|1.

if [ -z "${_ENV_COMPAT_DONE:-}" ]; then
_ENV_COMPAT_DONE=1
_ENV_COMPAT_DIR="${BASH_SOURCE[0]%/*}"; [ "$_ENV_COMPAT_DIR" != "${BASH_SOURCE[0]}" ] || _ENV_COMPAT_DIR=.
# ── 0. The facts store ───────────────────────────────────────────────────────
# What is known about this machine is kept in ONE file, in one format, and
# every hook reads it through the same two functions. A hook does not work a
# fact out for itself, so two hooks cannot disagree about it.
#
#   ~/.claude/state/env-facts
#       #env-facts 2
#       sig=<OSTYPE>|<host>                   which machine this describes
#       checked=<time of the last full refresh>
#       <key>=<value>                         one fact per line, keys below
#       ci|<directory>|<0 or 1>               does this directory ignore case?
#       jq|<path of a jq>|<lf, binary or tr>  how that jq's line endings are handled
#
#   env_fact <key>        print a fact. Read from the file; if the file does not
#                         have it yet, worked out once, added to the file, and
#                         from then on read. No process is started for a fact
#                         that is already there.
#   env_fact_set <k> <v>  correct a fact (the tool guard does this when it finds
#                         jq_eol to be wrong).
#   env_dir_ci <dir>      returns 0 when <dir> ignores case in file names.
#                         Probed once per directory, then read.
#   env_facts_refresh     work every fact out again and rewrite the file. Run
#                         at the start of every pipeline (env_doctor_record).
#
# The file describes one machine. If it was written on another (a home
# directory shared between two systems), its `sig` does not match, it is
# ignored, and it is rebuilt as facts are asked for. jq is recorded per path,
# so a hook and a shell that find different jqs on their PATH each get the
# right answer and neither disturbs the other.
#
# Keys (values are plain: true/false, a number, a path, or a short word):
#   os             windows | macos | linux | other
#   host           the machine's name
#   bash           bash version
#   jq_path, jq_version
#   jq_eol         lf | binary | tr        how jq's line endings are handled (section 1);
#                                          env_fact answers for the jq on the caller's PATH
#   awk, python, python_version, git_version
#   sha_tool       sha256sum | shasum | python
#   detach         setsid | nohup          how gate-run.sh detaches a run
#   long_paths     true | false            Windows long paths enabled (true elsewhere)
#   git_longpaths  true | false | (empty)  git's core.longpaths
#   path_limit     longest safe path, in characters
#   arg_limit      most text for one program's command line, in characters
#   code_page      Windows console code page (empty elsewhere)
#   locale, tmp_base, bash_timeouts, claude_installed, toolset
_ENV_FACT_KEYS="toolset os host bash claude_installed jq_path jq_version jq_eol awk python python_version git_version sha_tool detach long_paths git_longpaths path_limit arg_limit code_page locale tmp_base bash_timeouts"
_EF_LOADED=0; _EF_VALID=0; _EF_CI=""; _EF_JQ=""
_env_facts_file() { printf '%s' "${ENV_COMPAT_FACTS:-${HOME:-.}/.claude/state/env-facts}"; }
# The first jq on PATH, found without starting a process (this runs at the top
# of every hook).
_env_jq_into() {         # sets _ENV_JQ ("" when there is none)
  local d IFS=:
  _ENV_JQ=""
  for d in ${PATH:-}; do
    [ -n "$d" ] || continue
    if [ -x "$d/jq" ] && [ ! -d "$d/jq" ]; then _ENV_JQ="$d/jq"; return 0; fi
    if [ -x "$d/jq.exe" ]; then _ENV_JQ="$d/jq.exe"; return 0; fi
  done
  return 0
}
_env_sig_into() { _ENV_SIG="${ENV_COMPAT_OS:-${OSTYPE:-?}}|${HOSTNAME:-?}"; }   # which machine the store describes
_env_sig() { _env_sig_into; printf '%s' "$_ENV_SIG"; }
_env_oneline() { local v="${1:-}"; v="${v//$'\r'/}"; v="${v//$'\n'/ }"; printf '%s' "$v"; }

_env_facts_load() {      # read the file into memory (no process is started)
  local f line k v sig="" cur k2
  _EF_LOADED=1; _EF_VALID=0; _EF_CI=""; _EF_JQ=""
  for k2 in $_ENV_FACT_KEYS checked; do unset "_EF_$k2" 2>/dev/null || true; done
  f="$(_env_facts_file)"
  [ -f "$f" ] || return 0
  _env_sig_into; cur="$_ENV_SIG"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      sig=*) sig="${line#sig=}"; [ "$sig" = "$cur" ] || return 0; _EF_VALID=1 ;;
      '#'*|'') ;;
      'ci|'*) [ "$_EF_VALID" = 1 ] && _EF_CI="${_EF_CI}${line#ci|}"$'\n' ;;
      'jq|'*) [ "$_EF_VALID" = 1 ] && _EF_JQ="${_EF_JQ}${line#jq|}"$'\n' ;;
      *=*) [ "$_EF_VALID" = 1 ] || continue
           k="${line%%=*}"; v="${line#*=}"
           case "$k" in *[!a-z0-9_]*|'') ;; *) printf -v "_EF_$k" '%s' "$v" ;; esac ;;
    esac
  done < "$f"
  return 0
}
_env_facts_begin() {     # make sure the file exists and describes this machine
  local f; f="$(_env_facts_file)"
  # Look at the file as it is NOW before deciding it needs creating: another
  # hook may have created or refreshed it since this process read it, and
  # starting it again here would throw away what that hook stored.
  [ "$_EF_VALID" = 1 ] && [ -f "$f" ] || _env_facts_load
  if [ "$_EF_VALID" != 1 ]; then
    mkdir -p "${f%/*}" 2>/dev/null || return 1
    { printf '#env-facts 2\n'; printf 'sig=%s\n' "$(_env_sig)"; } > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null || { rm -f "$f.tmp.$$" 2>/dev/null; return 1; }
    _env_facts_load
  fi
  [ "$_EF_VALID" = 1 ]
}
env_fact_set() {         # <key> <value>
  local k="${1:-}" v f; v="$(_env_oneline "${2:-}")"
  case "$k" in *[!a-z0-9_]*|'') return 1 ;; esac
  _env_facts_begin || { printf -v "_EF_$k" '%s' "$v"; return 0; }   # no store to write to: this process only
  printf -v "_EF_$k" '%s' "$v"
  f="$(_env_facts_file)"
  if grep -q "^${k}=" "$f" 2>/dev/null; then
    { grep -v "^${k}=" "$f"; printf '%s=%s\n' "$k" "$v"; } > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null || rm -f "$f.tmp.$$" 2>/dev/null
  else
    printf '%s=%s\n' "$k" "$v" >> "$f" 2>/dev/null || true
  fi
  return 0
}
_envd_ver() { "$@" 2>/dev/null | head -n1 | tr -d '\r' | cut -c1-60; }
_env_compute() {         # <key> -> the fact, worked out from the machine now
  local p
  case "$1" in
    toolset)       head -n1 "${_ENV_COMPAT_DIR:-.}/VERSION" 2>/dev/null | tr -d '\r' ;;
    os)            env_os ;;
    host)          printf '%s' "${HOSTNAME:-$(hostname 2>/dev/null | tr -d '\r')}" ;;
    bash)          printf '%s' "${BASH_VERSION:-?}" ;;
    claude_installed)
                   p="$(type -P claude 2>/dev/null || true)"
                   if [ -z "$p" ]; then printf 'not on PATH'
                   elif command -v timeout >/dev/null 2>&1; then _envd_ver timeout 10 "$p" --version
                   else _envd_ver "$p" --version; fi ;;
    jq_path)       _env_jq_into; printf '%s' "${_ENV_JQ:-NOT FOUND}" ;;
    jq_version)    _envd_ver command jq --version ;;
    jq_eol)        _jqc_probe; printf '%s' "${_jqc_mode:-unknown}" ;;
    awk)           awk -W version 2>&1 | head -n1 | tr -d '\r' | cut -c1-50 ;;
    python)        command -v python3 || command -v python || printf 'NOT FOUND' ;;
    python_version) p="$(command -v python3 || command -v python || true)"; [ -z "$p" ] || _envd_ver "$p" --version ;;
    git_version)   _envd_ver git --version ;;
    sha_tool)      if command -v sha256sum >/dev/null 2>&1; then printf sha256sum; elif command -v shasum >/dev/null 2>&1; then printf shasum; else printf python; fi ;;
    detach)        if command -v setsid >/dev/null 2>&1; then printf setsid; else printf nohup; fi ;;
    long_paths)    if [ "$(env_os)" != "windows" ]; then printf true
                   elif command -v reg >/dev/null 2>&1 && MSYS2_ARG_CONV_EXCL='*' reg query 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem' /v LongPathsEnabled 2>/dev/null | grep -q '0x1'; then printf true
                   else printf false; fi ;;
    git_longpaths) [ "$(env_os)" != "windows" ] || git config --get core.longpaths 2>/dev/null | tr -d '\r' ;;
    path_limit)    env_path_limit ;;
    arg_limit)     env_arg_limit ;;
    code_page)     [ "$(env_os)" != "windows" ] || MSYS2_ARG_CONV_EXCL='*' chcp.com 2>/dev/null | tr -d '\r' | sed 's/^[^0-9]*//' ;;
    locale)        printf 'LANG=%s LC_ALL=%s' "${LANG:-unset}" "${LC_ALL:-unset}" ;;
    tmp_base)      printf '%s' "${CLAUDE_TMP:-${TMPDIR:-/tmp}}" ;;
    bash_timeouts) printf 'default %s, max %s' "${BASH_DEFAULT_TIMEOUT_MS:-unset (2 min)}" "${BASH_MAX_TIMEOUT_MS:-unset (10 min)}" ;;
    *) return 1 ;;
  esac
}
env_fact() {             # <key> -> prints the fact
  local k="${1:-}" n v
  case " $_ENV_FACT_KEYS checked " in *" $k "*) ;; *) return 1 ;; esac    # only the keys listed above
  [ "$_EF_LOADED" = 1 ] || _env_facts_load
  case "$k" in
    jq_path) _env_jq_into; printf '%s' "${_ENV_JQ:-NOT FOUND}"; return 0 ;;
    jq_eol)  _jqc_lookup || { _jqc_probe; _jqc_store; }; printf '%s' "${_jqc_mode:-unknown}"; return 0 ;;
  esac
  n="_EF_$k"
  if [ -z "${!n+x}" ]; then
    _env_facts_load                       # another hook may have added it since
    if [ -z "${!n+x}" ]; then
      v="$(_env_oneline "$(_env_compute "$k" 2>/dev/null)")"
      env_fact_set "$k" "$v"
    fi
  fi
  printf '%s' "${!n-}"
}
env_facts_refresh() {    # work everything out again; returns 0 when the file was written
  local f k v out
  f="$(_env_facts_file)"
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  out="#env-facts 2"$'\n'"sig=$(_env_sig)"$'\n'"checked=$(date -u +%Y-%m-%dT%H:%M:%SZ)"$'\n'
  for k in $_ENV_FACT_KEYS; do
    v="$(_env_oneline "$(_env_compute "$k" 2>/dev/null)")"
    out="${out}${k}=${v}"$'\n'
  done
  _env_jq_into; _jqc_probe
  [ -z "$_ENV_JQ" ] || [ -z "$_jqc_mode" ] || out="${out}jq|${_ENV_JQ}|${_jqc_mode}"$'\n'
  printf '%s' "$out" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null || { rm -f "$f.tmp.$$" 2>/dev/null; return 1; }
  _env_facts_load
  return 0
}
_env_ci_lookup() {       # <dir> -> 0 ignores case, 1 does not, 2 not on record
  local l
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    if [ "${l%|*}" = "$1" ]; then [ "${l##*|}" = 1 ]; return $?; fi
  done <<CI
$_EF_CI
CI
  return 2
}
env_dir_ci() {           # <dir> -> 0 when the directory ignores case
  local d="${1:-$PWD}" v rc
  [ "$_EF_LOADED" = 1 ] || _env_facts_load
  _env_ci_lookup "$d"; rc=$?
  if [ "$rc" = 2 ]; then _env_facts_load; _env_ci_lookup "$d"; rc=$?; fi   # another hook may have stored it since
  [ "$rc" = 2 ] || return "$rc"
  if env_case_insensitive "$d"; then v=1; else v=0; fi
  case "$d" in *'|'*|*$'\n'*) ;; *)
    if _env_facts_begin; then
      printf 'ci|%s|%s\n' "$d" "$v" >> "$(_env_facts_file)" 2>/dev/null || true
      _EF_CI="${_EF_CI}${d}|${v}"$'\n'
    fi ;;
  esac
  [ "$v" = 1 ]
}

# ── 1. jq line endings ───────────────────────────────────────────────────────
_jqc_mode=""
_jqc_apply() {      # define (or remove) the jq function for $_jqc_mode
  unset -f jq 2>/dev/null || true
  case "$_jqc_mode" in
    binary) jq() { command jq --binary "$@"; } ;;
    tr)     jq() { command jq "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; } ;;
  esac
  return 0
}
_jqc_probe() {      # examine the real jq; sets _jqc_mode ("" if jq did not run)
  local out
  # The trailing "x" keeps $( ) from trimming what is being examined.
  out="$(command jq -n '"a"' 2>/dev/null; printf x)"
  case "$out" in
    *$'\r'*)
      out="$(command jq --binary -n '"a"' 2>/dev/null; printf x)"
      case "$out" in
        *$'\r'*) _jqc_mode=tr ;;
        '"a"'*)  _jqc_mode=binary ;;
        *)       _jqc_mode=tr ;;
      esac ;;
    '"a"'*) _jqc_mode=lf ;;
    *)      _jqc_mode="" ;;
  esac
}
_jqc_lookup() {     # the stored answer for the jq on PATH -> sets _jqc_mode; returns 1 if there is none
  local l
  _env_jq_into
  [ -n "$_ENV_JQ" ] || { _jqc_mode=""; return 1; }
  [ "$_EF_LOADED" = 1 ] || _env_facts_load
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    if [ "${l%|*}" = "$_ENV_JQ" ]; then
      case "${l##*|}" in lf|binary|tr) _jqc_mode="${l##*|}"; return 0 ;; esac
    fi
  done <<JQE
$_EF_JQ
JQE
  _jqc_mode=""; return 1
}
_jqc_store() {      # remember $_jqc_mode for the jq on PATH (replacing an earlier answer for it)
  local f
  [ -n "${_ENV_JQ:-}" ] && [ -n "$_jqc_mode" ] || return 0
  case "$_ENV_JQ" in *'|'*) return 0 ;; esac
  _env_facts_begin || return 0
  f="$(_env_facts_file)"
  if grep -qF "jq|${_ENV_JQ}|" "$f" 2>/dev/null; then
    { grep -vF "jq|${_ENV_JQ}|" "$f"; printf 'jq|%s|%s\n' "$_ENV_JQ" "$_jqc_mode"; } > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null || rm -f "$f.tmp.$$" 2>/dev/null
  else
    printf 'jq|%s|%s\n' "$_ENV_JQ" "$_jqc_mode" >> "$f" 2>/dev/null || true
  fi
  local m="$_jqc_mode"; _env_facts_load; _jqc_mode="$m"
  return 0
}
_jqc_setup() {      # [fresh] : use the stored answer for this jq unless "fresh"
  if [ "${1:-}" = "fresh" ] || ! _jqc_lookup; then
    [ -n "${_ENV_JQ:-}" ] || _env_jq_into
    [ -n "$_ENV_JQ" ] || return 0
    _jqc_probe
    _jqc_store
  fi
  _jqc_apply
}
jq_compat_reprobe() { _jqc_setup fresh; return 0; }

# ── 2. What kind of machine this is ──────────────────────────────────────────
env_os_into() {  # sets ENV_OS (windows | macos | linux | other) without starting a process
  case "${ENV_COMPAT_OS:-}" in windows|macos|linux|other) ENV_OS="$ENV_COMPAT_OS"; return 0 ;; esac
  case "${OSTYPE:-}" in
    msys*|cygwin*|win32*) ENV_OS=windows ;;
    darwin*)              ENV_OS=macos ;;
    linux*)               ENV_OS=linux ;;
    *)                    ENV_OS=other ;;
  esac
}
env_os() { env_os_into; printf '%s' "$ENV_OS"; }   # prints it
# Does this directory sit on a file system that ignores case? Asked of the
# directory itself, without writing anything: if the same path with its LAST
# component in the other case is the same directory, it does. (Only the last
# component is changed, so that a case-insensitive directory under a
# case-sensitive one is seen for what it is: /mnt/c/src under WSL, a network
# share, an ext4 directory with casefold.) A name with no letters is asked of
# its parent. If nothing can be asked, the usual answer for the system is given.
# This is the probe; hooks call env_dir_ci, which remembers the answer.
env_case_insensitive() {   # [dir] -> returns 0 (yes) or 1 (no)
  local d="${1:-$PWD}" b par alt n=0
  d="${d%/}"
  while [ -n "$d" ] && [ -d "$d" ] && [ "$n" -lt 6 ]; do
    b="${d##*/}"; par="${d%/*}"; [ "$par" != "$d" ] || break
    alt="$(printf '%s' "$b" | tr '[:lower:]' '[:upper:]')"
    [ "$alt" != "$b" ] || alt="$(printf '%s' "$b" | tr '[:upper:]' '[:lower:]')"
    if [ "$alt" != "$b" ]; then
      if [ -d "$par/$alt" ] && [ "$par/$alt" -ef "$d" ]; then return 0; fi
      return 1
    fi
    d="$par"; n=$((n + 1))
  done
  case "$(env_os)" in windows|macos) return 0 ;; *) return 1 ;; esac
}
# Windows only: are paths longer than 260 characters allowed? Needs the system
# switch (LongPathsEnabled); git needs its own (core.longpaths) as well. Read
# from the store, so the registry is asked once, not at every call.
env_long_paths() {         # -> returns 0 when long paths can be relied on
  [ "$(env_os)" = "windows" ] || return 0
  [ "${ENV_COMPAT_LONGPATHS:-}" = "1" ] && return 0
  [ "${ENV_COMPAT_LONGPATHS:-}" = "0" ] && return 1
  [ "$(env_fact long_paths)" = "true" ]
}
env_path_limit() {         # -> the longest path that is safe to create here
  case "$(env_os)" in
    windows) if env_long_paths; then printf '32000'; else printf '259'; fi ;;
    macos)   printf '1023' ;;
    *)       printf '4095' ;;
  esac
}
# The most text that can be handed to ONE program on its command line. Hooks
# pass anything that can be large (a command's text, a log, findings) on
# standard input or in a file, never as an argument; this is the number to
# stay under for the rest.
env_arg_limit() {
  case "$(env_os)" in
    windows) printf '32000' ;;                     # CreateProcess: 32,767 characters for the whole command line
    linux)   printf '131000' ;;                    # one argument: 128 KiB
    *)       getconf ARG_MAX 2>/dev/null || printf '262144' ;;
  esac
}

# ── 3. Names that are safe on every system ───────────────────────────────────
# Pipeline ids, phase ids and agent names become file and directory names, and
# the toolset is synced between Linux, Windows and macOS. A name is accepted
# when it would be a valid, unambiguous file name on all three: letters, digits,
# dot, underscore and hyphen; 1 to 64 characters; no leading or trailing dot;
# and not one of the names Windows reserves for devices (CON, NUL, COM1, ...),
# with or without an extension. Returns 0 when safe; otherwise prints why.
env_name_ok() {
  local n="${1:-}" stem
  [ -n "$n" ] || { printf 'it is empty'; return 1; }
  [ "${#n}" -le 64 ] || { printf 'it is longer than 64 characters'; return 1; }
  case "$n" in *[!A-Za-z0-9._-]*) printf 'it has a character other than letters, digits, dot, underscore and hyphen'; return 1 ;; esac
  case "$n" in .*|*.) printf 'it starts or ends with a dot'; return 1 ;; esac
  stem="$(printf '%s' "${n%%.*}" | tr '[:lower:]' '[:upper:]')"
  case "$stem" in
    CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]) printf 'Windows reserves the name %s' "$stem"; return 1 ;;
  esac
  return 0
}

# ── 4. Deleting a directory tree ─────────────────────────────────────────────
# `rm -rf` is enough almost everywhere. On Windows a tree can hold paths longer
# than 260 characters (a git worktree of a deep repository inside the temporary
# directory is the usual case), and then ordinary tools stop part-way and leave
# the rest behind. This tries, in order, and stops as soon as the tree is gone:
#   1. rm -rf
#   2. Windows: `rd /s /q` on the \\?\ form of the path, which lifts the limit
#   3. Windows: robocopy an empty directory over it (/MIR), which removes
#      entries whatever their length, then remove the emptied directory
#   4. find -depth -delete, deepest entries first
# It refuses targets that are never a temporary tree: /, a drive root, the home
# directory, a path with fewer than two components, and anything that is, or is
# inside, a .claude directory. Returns 0 when the tree is gone; otherwise 1,
# with a line saying how many entries are left.
env_rm_tree() {
  local d="${1:-}" abs w e left
  [ -n "$d" ] || { echo "env_rm_tree: no directory given" >&2; return 2; }
  abs="$(cd -- "$d" 2>/dev/null && pwd -P)" || abs="${d%/}"
  case "$abs" in /*|[A-Za-z]:*) ;; *) abs="$PWD/$abs" ;; esac
  case "$abs" in
    /|/[A-Za-z]|/[A-Za-z]/|[A-Za-z]:|[A-Za-z]:/|"${HOME%/}"|"")
      echo "env_rm_tree: refusing to delete '$abs'" >&2; return 2 ;;
    */.claude|*/.claude/*)
      echo "env_rm_tree: refusing to delete inside a .claude directory: '$abs'" >&2; return 2 ;;
  esac
  case "${abs#/}" in */*) ;; *) echo "env_rm_tree: refusing to delete a top-level directory: '$abs'" >&2; return 2 ;; esac
  [ -e "$abs" ] || [ -L "$abs" ] || return 0
  if [ ! -d "$abs" ] || [ -L "$abs" ]; then rm -f -- "$abs" 2>/dev/null; [ ! -e "$abs" ] && return 0; fi

  rm -rf -- "$abs" 2>/dev/null
  [ -e "$abs" ] || return 0
  if [ "$(env_os)" = "windows" ]; then
    # Read-only files (git objects) stop a delete on Windows.
    chmod -R u+w -- "$abs" 2>/dev/null || true
    if command -v cygpath >/dev/null 2>&1; then w="$(cygpath -w -- "$abs" 2>/dev/null)"; else w="$abs"; fi
    if [ -n "$w" ] && command -v cmd.exe >/dev/null 2>&1; then
      MSYS2_ARG_CONV_EXCL='*' MSYS_NO_PATHCONV=1 cmd.exe /d /c "rd /s /q \"\\\\?\\${w}\"" >/dev/null 2>&1
      [ -e "$abs" ] || return 0
    fi
    if [ -n "$w" ] && command -v robocopy >/dev/null 2>&1; then
      e="$(mktemp -d 2>/dev/null)" && {
        MSYS2_ARG_CONV_EXCL='*' MSYS_NO_PATHCONV=1 robocopy "$(cygpath -w -- "$e" 2>/dev/null || printf '%s' "$e")" "$w" /MIR /NFL /NDL /NJH /NJS /NP /R:1 /W:1 >/dev/null 2>&1
        rmdir -- "$e" 2>/dev/null; rmdir -- "$abs" 2>/dev/null
      }
      [ -e "$abs" ] || return 0
    fi
  fi
  chmod -R u+w -- "$abs" 2>/dev/null || true
  find "$abs" -depth -delete 2>/dev/null || find "$abs" -depth -exec rm -rf -- {} \; 2>/dev/null
  [ -e "$abs" ] || return 0
  left="$(find "$abs" 2>/dev/null | wc -l | tr -d ' ')"
  echo "env_rm_tree: could not delete all of '$abs': ${left:-some} entries are left." >&2
  if [ "$(env_os)" = "windows" ] && ! env_long_paths; then
    echo "  Long paths are not enabled on this system. As an administrator: reg add HKLM\\SYSTEM\\CurrentControlSet\\Control\\FileSystem /v LongPathsEnabled /t REG_DWORD /d 1 /f   and: git config --global core.longpaths true" >&2
  fi
  return 1
}

# ── 5. Temporary directories ─────────────────────────────────────────────────
# Makes a directory with as short a path as the machine offers and prints it.
# Base: $CLAUDE_TMP if set, else $TMPDIR, else /tmp. Name: c<label>.XXXXXX.
# On Windows without long paths, a base longer than 40 characters is reported
# on standard error with the remedy (set CLAUDE_TMP to something short, such as
# /c/t), because a worktree or a build tree under it will not fit in 260.
env_tmpdir() {
  local label base d
  label="$(printf '%s' "${1:-}" | tr -c 'A-Za-z0-9' '_' | cut -c1-8)"
  base="${CLAUDE_TMP:-${TMPDIR:-/tmp}}"; base="${base%/}"
  mkdir -p "$base" 2>/dev/null || true
  d="$(mktemp -d "$base/c${label}.XXXXXX" 2>/dev/null)" || d="$(mktemp -d 2>/dev/null)" || return 1
  if [ "$(env_os)" = "windows" ] && ! env_long_paths; then
    local wl; wl="$( (cygpath -w -- "$d" 2>/dev/null || printf '%s' "$d") | wc -c | tr -d ' ')"
    if [ "${wl:-0}" -gt 48 ]; then
      echo "env_tmpdir: '$d' is ${wl} characters long and this system limits paths to 260. Deep trees (a git worktree, a build) may not fit. Set CLAUDE_TMP to a short directory such as /c/t." >&2
    fi
  fi
  printf '%s\n' "$d"
}

# ── 6. Path-length budget ────────────────────────────────────────────────────
env_path_room() {          # <path> -> characters left before the limit (may be negative)
  local p="${1:-$PWD}" n
  if [ "$(env_os)" = "windows" ] && command -v cygpath >/dev/null 2>&1; then p="$(cygpath -w -- "$p" 2>/dev/null || printf '%s' "$p")"; fi
  n="${#p}"
  printf '%s\n' "$(( $(env_path_limit) - n ))"
}

# ── 7. Doctor ────────────────────────────────────────────────────────────────
# env_doctor_facts     every fact, worked out from the machine NOW (not read
#                      from the store), one "key=value" per line.
# env_doctor_problems  one line per thing that will get in the way here (none
#                      on a machine that is in order).
# env_doctor           the report a person reads: the facts, this directory,
#                      the problems, and any fact for which the store (what the
#                      hooks are using) no longer matches the machine.
# env_doctor_record    run at the START OF EVERY PIPELINE (pipeline-ctl.sh init,
#                      and again by validate-pipeline.sh when it creates a
#                      ledger for a pipeline that has no record). It refreshes
#                      the store, so from then on every hook reads the current
#                      facts; reports what changed since the previous refresh
#                      and what to watch for; and leaves in the pipeline
#                      directory the report (env-doctor.txt) and a copy of the
#                      store as it was when the pipeline started (env-facts).
_envd_label() {
  case "$1" in
    toolset) printf 'toolset' ;;             os) printf 'system' ;;
    host) printf 'host' ;;                   bash) printf 'bash' ;;
    claude_installed) printf 'claude code (installed)' ;;
    jq_path) printf 'jq' ;;                  jq_version) printf 'jq version' ;;
    jq_eol) printf 'jq line endings' ;;      awk) printf 'awk' ;;
    python) printf 'python' ;;               python_version) printf 'python version' ;;
    git_version) printf 'git' ;;             sha_tool) printf 'hashing' ;;
    detach) printf 'detached runs' ;;        long_paths) printf 'long paths' ;;
    git_longpaths) printf 'git core.longpaths' ;;
    path_limit) printf 'path-length limit' ;; arg_limit) printf 'argument limit' ;;
    code_page) printf 'code page' ;;         locale) printf 'locale' ;;
    tmp_base) printf 'temporary base' ;;     bash_timeouts) printf 'shell call limits' ;;
    *) printf '%s' "$1" ;;
  esac
}
_envd_get() {   # <facts text> <key> -> value
  local l
  while IFS= read -r l; do case "$l" in "$2="*) printf '%s' "${l#*=}"; return 0 ;; esac; done <<F
$1
F
  return 1
}
env_doctor_facts() {
  local k
  for k in $_ENV_FACT_KEYS; do printf '%s=%s\n' "$k" "$(_env_oneline "$(_env_compute "$k" 2>/dev/null)")"; done
}
env_doctor_problems() {   # [directory the pipeline lives in] [facts]
  local dir="${1:-$PWD}" facts="${2:-}" room
  [ -n "$facts" ] || facts="$(env_doctor_facts)"
  [ "$(_envd_get "$facts" jq_path)" != "NOT FOUND" ] || echo "jq is not installed: no hook can read a tool call, so gate enforcement cannot work. Install jq."
  [ "$(_envd_get "$facts" python)" != "NOT FOUND" ] || echo "python is not installed: test evidence (JUnit XML) cannot be checked, so no phase with a test gate can pass. Install python 3."
  [ -n "$(_envd_get "$facts" git_version)" ] || echo "git is not installed or not on PATH: commits cannot be gated and a changed tree cannot be detected."
  case "$(_envd_get "$facts" jq_eol)" in
    tr)      echo "jq writes CR LF and does not accept --binary: it is corrected, at the cost of one extra process per jq call. A jq that writes LF (the MSYS2 build, or a current native build) is faster." ;;
    unknown) [ "$(_envd_get "$facts" jq_path)" = "NOT FOUND" ] || echo "jq could not be run to see how it ends its lines." ;;
  esac
  if [ "$(_envd_get "$facts" os)" = "windows" ]; then
    if [ "$(_envd_get "$facts" long_paths)" != "true" ] && [ "${ENV_COMPAT_LONGPATHS:-}" != "1" ] || [ "${ENV_COMPAT_LONGPATHS:-}" = "0" ]; then
      echo "Windows long paths are not enabled: any path over 260 characters fails (deep build trees, git worktrees in the temporary directory). Enable LongPathsEnabled in the registry and run: git config --global core.longpaths true. Until then, set CLAUDE_TMP to a short directory such as /c/t."
    elif [ "$(_envd_get "$facts" git_longpaths)" != "true" ]; then
      echo "Windows long paths are enabled but git is not told to use them: run git config --global core.longpaths true."
    fi
  fi
  room="$(env_path_room "$dir" 2>/dev/null || echo 9999)"
  if [ "${room:-9999}" -lt 120 ] 2>/dev/null; then
    echo "Only ${room} characters of path length are left below ${dir}; a pipeline's own files need about 110. Use a shorter project path or pipeline id."
  fi
  return 0
}
_envd_print() {  # <facts text> : the facts with their labels
  local l k
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    k="${l%%=*}"; printf '%-24s: %s\n' "$(_envd_label "$k")" "${l#*=}"
  done <<F
$1
F
}
env_doctor() {
  local dir="${1:-$PWD}" facts probs k n stale=""
  facts="$(env_doctor_facts)"
  _envd_print "$facts"
  printf '%-24s: %s\n' "directory" "$dir"
  if env_case_insensitive "$dir"; then printf '%-24s: %s\n' "file-name case" "IGNORED here: names that differ only in case are the same file"
  else printf '%-24s: %s\n' "file-name case" "significant here"; fi
  printf '%-24s: %s characters left before the limit\n' "path room" "$(env_path_room "$dir")"
  printf '%-24s: %s\n' "long runs" "through gate-run.sh, whatever the shell call limits are"
  printf '%-24s: %s\n' "facts store" "$(_env_facts_file)"
  probs="$(env_doctor_problems "$dir" "$facts")"
  echo
  if [ -n "$probs" ]; then echo "WATCH FOR:"; printf '%s\n' "$probs" | sed 's/^/  - /'
  else echo "Nothing to watch for on this machine."; fi
  # What the hooks are using, against what the machine says now.
  [ "$_EF_LOADED" = 1 ] || _env_facts_load
  for k in $_ENV_FACT_KEYS; do
    n="_EF_$k"
    [ -n "${!n+x}" ] || continue
    [ "${!n}" = "$(_envd_get "$facts" "$k")" ] || stale="${stale}  $(_envd_label "$k"): the hooks are using '${!n}', the machine now says '$(_envd_get "$facts" "$k")'"$'\n'
  done
  if [ -n "$stale" ]; then
    echo; echo "THE STORED FACTS ARE OUT OF DATE (they are refreshed at the start of every pipeline):"
    printf '%s' "$stale"
    echo "  Refresh them now: bash ~/.claude/hooks/env-compat.sh refresh"
  fi
}
env_doctor_record() {      # <pipeline directory> -> prints a short summary; always returns 0
  local pd="${1:-}" f old="" when="" facts probs k ov nv changes="" n_ch=0 n_pr=0 first=0
  [ -n "$pd" ] && [ -d "$pd" ] || return 0
  f="$(_env_facts_file)"
  # "Before" is the last FULL check. A store that hooks have only added single
  # facts to (no `checked` line) is not something to compare against.
  if [ -f "$f" ] && [ "$(head -n1 "$f" 2>/dev/null | tr -d '\r')" = "#env-facts 2" ]; then
    old="$(cat "$f" 2>/dev/null || true)"; when="$(_envd_get "$old" checked || true)"
  fi
  [ -n "$when" ] || first=1
  env_facts_refresh || true                 # from here on every hook reads the current facts
  facts="$(grep -v '^#\|^sig=\|^checked=\|^ci|' "$f" 2>/dev/null || env_doctor_facts)"
  probs="$(env_doctor_problems "$pd" "$facts")"
  if [ "$first" = 0 ]; then
    for k in $_ENV_FACT_KEYS; do
      ov="$(_envd_get "$old" "$k")" || continue          # not on record before: not a change
      nv="$(_envd_get "$facts" "$k" || true)"
      if [ "$ov" != "$nv" ]; then changes="${changes}  $(_envd_label "$k"): ${ov:-(empty)} -> ${nv:-(empty)}"$'\n'; n_ch=$((n_ch + 1)); fi
    done
  fi
  { echo "Environment check at the start of pipeline $(basename "$pd"), $(date -u +%Y-%m-%dT%H:%M:%SZ)"; echo
    _envd_print "$facts"
    printf '%-24s: %s\n' "directory" "$pd"
    if env_case_insensitive "$pd"; then printf '%-24s: %s\n' "file-name case" "IGNORED here: names that differ only in case are the same file"
    else printf '%-24s: %s\n' "file-name case" "significant here"; fi
    printf '%-24s: %s characters left before the limit\n' "path room" "$(env_path_room "$pd")"
    echo
    if [ -n "$probs" ]; then echo "WATCH FOR:"; printf '%s\n' "$probs" | sed 's/^/  - /'; else echo "Nothing to watch for on this machine."; fi
    [ -z "$changes" ] || { echo; echo "Changed since the previous check on this machine (${when}):"; printf '%s' "$changes"; }
  } > "$pd/env-doctor.txt" 2>/dev/null || true
  cp -f "$f" "$pd/env-facts" 2>/dev/null || true        # the facts the hooks had when this pipeline started

  if [ "$first" = 1 ]; then echo "environment: first check on this machine; recorded."
  elif [ "$n_ch" -gt 0 ]; then
    echo "environment: CHANGED since the last check on this machine (${when}):"; printf '%s' "$changes"
  else echo "environment: checked; nothing has changed since the last check on this machine (${when})."; fi
  if [ -n "$probs" ]; then
    n_pr="$(printf '%s\n' "$probs" | grep -c . || true)"
    echo "environment: WATCH FOR:"; printf '%s\n' "$probs" | sed 's/^/  - /'
  fi
  echo "environment: full report in ${pd}/env-doctor.txt"
  # For the pipeline log. At `init` the plan does not exist yet and the log is
  # not open, so the entry waits in a small file; env_doctor_log writes it as
  # soon as there is a log (validate-pipeline.sh calls it when it creates the
  # ledger).
  { printf 'host=%s\n' "$(_envd_get "$facts" host || true)"; printf 'changed=%s\n' "$n_ch"; printf 'watch=%s\n' "$n_pr"
    printf 'what=%s\n' "$(printf '%s' "$changes" | sed 's/^  //' | tr '\n' ';' | cut -c1-300)"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > "$pd/env-doctor.pending" 2>/dev/null || true
  env_doctor_log "$pd"
  return 0
}
env_doctor_log() {         # <pipeline directory>: move a waiting entry into the pipeline log
  local pd="${1:-}" f k v host="" changed="" watch="" what="" at=""
  f="$pd/env-doctor.pending"
  [ -f "$f" ] && [ -f "$pd/pipeline.json" ] && command -v pl_log >/dev/null 2>&1 || return 0
  while IFS= read -r _l; do
    k="${_l%%=*}"; v="${_l#*=}"
    case "$k" in host) host="$v" ;; changed) changed="$v" ;; watch) watch="$v" ;; what) what="$v" ;; at) at="$v" ;; esac
  done < "$f"
  pl_log "$pd" env-compat environment-checked "host=$host" "changed=$changed" "watch=$watch" "what=$what" "checked_at=$at" || true
  rm -f "$f" 2>/dev/null || true
  return 0
}

# Read the store once (a small file, no process), then, on Windows (or in a
# test that says so), make jq write LF.
_env_facts_load
env_os_into
case "${JQ_COMPAT_FORCE:-}:${ENV_OS}" in
  1:*|*:windows) _jqc_setup ;;
esac
fi   # _ENV_COMPAT_DONE

# ── Run directly: the commands listed at the top ─────────────────────────────
if ! (return 0 2>/dev/null); then          # executed, not sourced
  _cmd="${1:-doctor}"; [ $# -gt 0 ] && shift
  case "$_cmd" in
    get)        [ -n "${1:-}" ] || { echo "usage: env-compat.sh get <key>   (keys: $_ENV_FACT_KEYS)" >&2; exit 2; }
                env_fact "$1" || { echo "env-compat.sh: no such fact '$1' (keys: $_ENV_FACT_KEYS)" >&2; exit 2; }; echo ;;
    facts)      for _k in $_ENV_FACT_KEYS; do printf '%s=%s\n' "$_k" "$(env_fact "$_k")"; done ;;
    refresh)    env_facts_refresh && echo "refreshed: $(_env_facts_file)" ;;
    is-ci)      if env_dir_ci "${1:-$PWD}"; then echo "yes: ${1:-$PWD} ignores case in file names"; else echo "no: case is significant in ${1:-$PWD}"; exit 1; fi ;;
    doctor)     if [ "${1:-}" = "--record" ]; then
                  . "$_ENV_COMPAT_DIR/pipeline-lib.sh" 2>/dev/null || true
                  env_doctor_record "${2:-}"
                else env_doctor "${1:-$PWD}"; fi ;;
    tmpdir)     env_tmpdir "${1:-}" ;;
    rm-tree)    [ $# -gt 0 ] || { echo "usage: env-compat.sh rm-tree <dir>..." >&2; exit 2; }
                _rc=0; for _d in "$@"; do env_rm_tree "$_d" || _rc=1; done
                [ "$_rc" = 0 ] && echo "deleted: $*"; exit "$_rc" ;;
    check-name) if _why="$(env_name_ok "${1:-}")"; then echo "ok: '${1:-}' is a safe name on every system"; else echo "not safe: '${1:-}': $_why"; exit 1; fi ;;
    path-room)  env_path_room "${1:-$PWD}" ;;
    *)          echo "usage: env-compat.sh doctor | facts | get <key> | refresh | is-ci [dir] | tmpdir [label] | rm-tree <dir>... | check-name <name> | path-room <path>" >&2; exit 2 ;;
  esac
fi
