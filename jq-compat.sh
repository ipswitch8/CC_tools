#!/usr/bin/env bash
# jq-compat.sh — sourced first by every hook script that calls jq (GENERIC).
#
# THE ONE PLACE where differences between machines in how jq behaves are dealt
# with. Today that is one difference: line endings on Windows.
#
# The rule for every other script: call `jq` plainly and trust its output.
# Do not strip carriage returns from jq output in a hook (`| tr -d '\r'`, or
# re-cleaning each line of a loop). That used to be done case by case, and the
# case that was missed (one jq call feeding eleven `read`s in the tool guard)
# switched the guard off without an error. The test suite fails if a hook
# strips CR from jq output itself.
# (Cleaning CR out of DATA is a different thing and stays where it is: a
# command's text, a file written by a Windows editor, the output of a native
# python.)
#
# Why line endings matter. A jq built as a native Windows program writes CR LF.
# Git Bash drops the CR at the very end of a `$(jq ...)`, so single values look
# fine, but every line before the last keeps its CR: a multi-line read gets
# "Write<CR>" for a tool name, nothing compares equal, and the guard allows the
# call. (A jq built for MSYS2 or Cygwin writes LF and is unaffected.)
#
# What this does.
#   - Linux, macOS: nothing. It returns at once.
#   - Windows (Git Bash, MSYS2, Cygwin): finds out ONCE per machine how the
#     installed jq ends its lines and remembers it in ~/.claude/state/jq-eol
#     (keyed on jq's path, so a different jq is examined again):
#       lf      nothing to do
#       binary  jq accepts --binary, which makes it write LF: every call gets it
#       tr      otherwise the output is passed through `tr -d '\r'`
#     and defines a `jq` shell function accordingly. Exit codes are preserved.
#
# Cost: one line read from a small file per hook run and no extra process,
# except in `tr` mode, which adds one short process per jq call.
#
# jq_compat_reprobe: forget the remembered answer and examine jq again, on any
# system. The tool guard calls it if it ever sees a CR in jq output anyway (the
# remembered answer was out of date), so a wrong answer corrects itself.
# By hand: delete ~/.claude/state/jq-eol.
#
# Test switches: JQ_COMPAT_FORCE=1 (act as if on Windows), JQ_COMPAT_CACHE=<file>.

[ -z "${_JQ_COMPAT_DONE:-}" ] || return 0
_JQ_COMPAT_DONE=1
_jqc_mode=""

_jqc_cache_file() { printf '%s' "${JQ_COMPAT_CACHE:-${HOME:-.}/.claude/state/jq-eol}"; }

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

_jqc_setup() {      # [fresh] : use the remembered answer unless "fresh"
  local path file p="" m=""
  path="$(type -P jq 2>/dev/null)" || return 0      # the program, never this function
  [ -n "$path" ] || return 0
  file="$(_jqc_cache_file)"
  _jqc_mode=""
  if [ "${1:-}" != "fresh" ] && [ -f "$file" ]; then
    IFS='|' read -r p m < "$file" 2>/dev/null || true
    m="${m%$'\r'}"
    if [ "$p" = "$path" ]; then
      case "$m" in lf|binary|tr) _jqc_mode="$m" ;; esac
    fi
  fi
  if [ -z "$_jqc_mode" ]; then
    _jqc_probe
    if [ -n "$_jqc_mode" ]; then
      mkdir -p "${file%/*}" 2>/dev/null || true
      printf '%s|%s\n' "$path" "$_jqc_mode" > "$file" 2>/dev/null || true
    fi
  fi
  _jqc_apply
}

jq_compat_reprobe() { _jqc_setup fresh; return 0; }

case "${JQ_COMPAT_FORCE:-}:${OSTYPE:-}" in
  1:*|*:msys*|*:cygwin*|*:win32*) _jqc_setup ;;
esac
return 0
