#!/bin/bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# pipeline-lib.sh — per-session multi-pipeline state resolver + binding.
#
# GENERIC (not project-specific). Meant to live beside the hooks (project
# .claude/hooks/ or global ~/.claude/hooks/) so hooks can source it from their
# own directory:  . "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh"
#
# Universal model: a session always runs in the MAIN project folder (no git, no
# worktree). The only per-session signal a hook has to tell concurrent
# same-folder sessions apart is the payload session_id, which is STABLE across
# compaction and --resume. Each session binds to one pipeline; state is
# namespaced per pipeline. State paths are resolved relative to the CURRENT
# WORKING DIRECTORY (the project root), independent of where this file lives.
#
# UNIFORM: single and concurrent pipelines are handled the same way — every
# pipeline is namespaced, keyed by session id. The pipeline id DEFAULTS to the
# session id, so a lone pipeline needs no special handling. Legacy singular
# ".claude" is returned only as a last resort when a hook fires with no session id.
#
# Layout (relative to project cwd):
#   .claude/pipelines/<pipeline-id>/   holds pipeline.json, the gate ledger, gate-artifacts/
#                                      (<pipeline-id> defaults to <session-id>)
#   .claude/bindings/<session-id>      contents are <pipeline-id>; present only when
#                                      the id differs from the session id (reattach)

# <session-id> -> <pipeline-id> (empty string if unbound)
session_binding() {
  local sid="${1:-}"
  [ -n "$sid" ] || return 0
  local f; f="$(pl_find_root "$sid" 2>/dev/null || true).claude/bindings/${sid}"
  [ -f "$f" ] && tr -d '[:space:]' < "$f" 2>/dev/null || true
}

# <session-id> -> base dir for this session's pipeline state.
# UNIFORM: single and concurrent pipelines are namespaced identically. The
# pipeline id DEFAULTS to the session id, so a lone pipeline lives in
# .claude/pipelines/<session-id>/ — there is no separate legacy path for a
# single pipeline. An explicit binding (reattach / a named pipeline) overrides
# the default. Legacy singular ".claude" is returned only as a last resort when
# there is no session id at all.
resolve_pipeline_base() {
  local sid="${1:-}" pid
  [ -n "$sid" ] || { printf '%s' ".claude"; return 0; }
  pid="$(session_binding "$sid")"
  [ -n "$pid" ] || pid="$sid"
  printf '%s' "$(pl_find_root "$sid" 2>/dev/null || true).claude/pipelines/${pid}"
}

# bind a session to a pipeline (idempotent, overwrites any prior binding).
bind_session() {
  local sid="${1:-}" pid="${2:-}"
  [ -n "$sid" ] && [ -n "$pid" ] || { echo "bind_session: need <session-id> <pipeline-id>" >&2; return 2; }
  local pre; pre="$(pl_find_root "$sid" 2>/dev/null || true)"
  mkdir -p "${pre}.claude/bindings" 2>/dev/null || return 2
  printf '%s\n' "$pid" > "${pre}.claude/bindings/${sid}"
}

# ── Portable helpers (added for macOS/BSD support) ───────────────────────────
# Callers must tolerate an older copy of this file during a partial sync: they
# guard each use with `command -v <fn>` and carry their own fallback.

# sha256 of stdin, hex digest only. Same bytes in -> same digest on every OS,
# so ledgers written on one platform stay valid on another.
pl_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else
    local py; py="$(command -v python3 || command -v python || true)"
    [ -n "$py" ] || return 1
    "$py" -c 'import sys,hashlib; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
  fi
}

# Modification time of a path as epoch seconds; prints 0 when it cannot tell.
# GNU stat first, then BSD stat. (`stat -c` does not exist on macOS.)
pl_mtime() {
  local t
  t="$(stat -c %Y "$1" 2>/dev/null)" || t="$(stat -f %m "$1" 2>/dev/null)" || t=""
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  printf '%s' "$t"
}

# Optional absolute pipeline root. Unset everywhere today; a launcher sets it
# for sessions whose state must not depend on the current directory. When it
# is unset every path below resolves exactly as it always has (relative to cwd).
pl_root_prefix() {
  if [ -n "${PIPELINE_ROOT:-}" ]; then printf '%s/' "${PIPELINE_ROOT%/}"; fi
}

# ── Where the pipeline lives ─────────────────────────────────────────────────
# pl_find_root <session-id> -> "<dir>/" or nothing.
#
# Hooks run in the session's current directory, and that directory follows every
# `cd` the session makes. State paths used to be relative to it, so from any
# subdirectory every hook found "no pipeline" and stood aside: gates, commit
# guard and all. The root is now searched for: $PIPELINE_ROOT if set, else the
# nearest directory at or above the current one that holds this session's
# binding or a pipeline named for the session. Strictly session-scoped: another
# session's pipeline is never adopted.
#
# Prints nothing when the root IS the current directory (paths stay relative,
# exactly as before) or when the session has no pipeline anywhere above.
pl_find_root() {
  local sid="${1:-}" d="$PWD" n=0
  if [ -n "${PIPELINE_ROOT:-}" ]; then printf '%s/' "${PIPELINE_ROOT%/}"; return 0; fi
  [ -n "$sid" ] || return 0
  case "$sid" in */*|*..*) return 0 ;; esac
  while [ "$n" -lt 40 ]; do
    if [ -f "$d/.claude/bindings/$sid" ] || [ -d "$d/.claude/pipelines/$sid" ]; then
      [ "$d" = "$PWD" ] || printf '%s/' "${d%/}"
      return 0
    fi
    case "$d" in /|'') break ;; esac
    d="${d%/*}"; [ -n "$d" ] || d="/"
    n=$((n + 1))
  done
  return 0
}

# ── Per-pipeline log ─────────────────────────────────────────────────────────
# pl_log <base> <hook> <event> [key=value]...
# Appends one JSON line to <base>/pipeline-log.jsonl. Every hook writes here:
# refusals with the rule that fired, gate results, stale verdicts, resets,
# advances, what was injected. pipeline-report.sh reads it after a run.
# No external command on bash 5; never fails the caller. GATE_LOG=off disables.
pl_log() {
  [ "${GATE_LOG:-on}" != "off" ] || return 0
  local base="${1:-}" hook="${2:-}" ev="${3:-}"
  [ -n "$base" ] && [ -f "$base/pipeline.json" ] || return 0
  shift 3
  local line kv k v
  line="{\"t\":${EPOCHSECONDS:-$(date +%s)},\"hook\":\"$hook\",\"ev\":\"$ev\""
  for kv in "$@"; do
    k="${kv%%=*}"; v="${kv#*=}"
    [ "${#v}" -le 300 ] || v="${v:0:300}"
    v="${v//[[:cntrl:]]/ }"; v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
    line="$line,\"$k\":\"$v\""
  done
  printf '%s}\n' "$line" >> "$base/pipeline-log.jsonl" 2>/dev/null || true
  return 0
}

# ── What the gates validated ─────────────────────────────────────────────────
# pl_tree_repo <base> -> top-level directory of the repository whose working
# tree the gates judge: the pipeline root ($PIPELINE_ROOT, or the directory that
# holds .claude/pipelines) when that is inside a git work tree. Nothing when it
# is not (a multi-repository workspace): then verdicts cannot be tied to a tree.
pl_tree_repo() {
  local base="${1:-}" root
  if [ -n "${PIPELINE_ROOT:-}" ]; then root="$PIPELINE_ROOT"
  else
    case "$base" in
      */.claude/pipelines/*) root="${base%/.claude/pipelines/*}" ;;
      .claude/pipelines/*)   root="." ;;
      *) return 0 ;;
    esac
  fi
  git -C "$root" rev-parse --show-toplevel 2>/dev/null || true
}
# pl_tree_fp <base> -> a fingerprint of the working tree's CONTENT: tracked and
# untracked files, ignored files and .claude/ left out. It is a git tree id, so
# it does not change when that same content is committed, and it does change
# with any edit, new file or deletion. Built in a throwaway index; the real
# index and the working tree are not touched. GATE_TREE_CHECK=off disables.
_pl_fp_from() {      # <top> <seed: index|HEAD>
  local top="$1" gd idx fp=""
  gd="$(git -C "$top" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
  idx="$gd/claude-gate-index.$$"
  if [ "$2" = "HEAD" ]; then
    GIT_INDEX_FILE="$idx" git -C "$top" read-tree HEAD >/dev/null 2>&1 || { rm -f "$idx"; return 0; }
  else
    cp "$gd/index" "$idx" 2>/dev/null || true
    # plain `add -A`, then drop .claude from the throwaway index below: naming an
    # ignored directory in an exclude pathspec makes `git add` fail
    GIT_INDEX_FILE="$idx" git -C "$top" add -A >/dev/null 2>&1 || { rm -f "$idx" "$idx.lock"; return 0; }
  fi
  GIT_INDEX_FILE="$idx" git -C "$top" rm -r -q --cached --ignore-unmatch -- .claude >/dev/null 2>&1 || true
  fp="$(GIT_INDEX_FILE="$idx" git -C "$top" write-tree 2>/dev/null || true)"
  rm -f "$idx" "$idx.lock" 2>/dev/null
  printf '%s' "$fp"
}
pl_tree_fp() {
  [ "${GATE_TREE_CHECK:-on}" != "off" ] || return 0
  local top; top="$(pl_tree_repo "${1:-}")"; [ -n "$top" ] || return 0
  _pl_fp_from "$top" index
}
pl_head_fp() {       # the same fingerprint for what is committed at HEAD
  [ "${GATE_TREE_CHECK:-on}" != "off" ] || return 0
  local top; top="$(pl_tree_repo "${1:-}")"; [ -n "$top" ] || return 0
  _pl_fp_from "$top" HEAD
}
pl_tree_changes() {  # <base> <old fp> <new fp> -> up to 6 changed paths on one line
  local top; top="$(pl_tree_repo "${1:-}")"; [ -n "$top" ] || return 0
  git -C "$top" diff-tree -r --name-only "$2" "$3" 2>/dev/null | head -6 | tr '\n' ' ' || true
}

# ── Plan signature, version 2 ────────────────────────────────────────────────
# The original signature covers phase ids and names. This one also covers each
# phase's gate list and acceptance criteria, so removing a gate or rewriting a
# criterion mid-pipeline is a change of plan like any other: it resets progress.
pl_plan_sig2() {
  # known_reds is part of the plan's substance (it decides which failing tests
  # are accepted), but it enters the signature only when present, so a plan
  # without it signs exactly as it did before the field existed.
  jq -c '[.phases[] | ({id, name, gate_agents, acceptance_criteria} + (if has("known_reds") then {known_reds} else {} end))]
         + (if has("known_reds") then [{plan_known_reds: .known_reds}] else [] end)' "$1" 2>/dev/null | pl_sha256
}

# ── Test evidence, with known-reds baselines ─────────────────────────────────
# pl_junit_check <xml> <target> <pipeline-base> <phase-id> [baseline-path...]
# Prints the one-line JSON from junit-evidence.py; returns 0 when the XML is
# acceptable evidence, non-zero otherwise.
#
# Baselines come from the plan (pipeline.json: known_reds at the top level
# and/or on the phase; a path or a list of paths, relative to the pipeline
# root), from the test gate's verdict on file (evidence.known_reds), and from
# the extra arguments (the emitter passes what the gate agent named).
#
# A baseline entry counts only if it was already there before the pipeline
# started. "Before" is, in order:
#   1. the user accepted this exact file content (pipeline-ctl.sh
#      accept-baseline), recorded in the ledger by its SHA-256;
#   2. the file as committed at the ledger's base_head (the HEAD when the
#      ledger was created), when the file is in the pipeline's repository;
#   3. the file as committed at HEAD of whichever repository holds it.
# A baseline that is not in git and was not accepted contributes nothing.
# GATE_KNOWN_REDS=off ignores baselines; =worktree trusts the working tree.
pl_known_reds_paths() {   # <pipeline-base> <phase-id> -> one path per line
  local base="$1" pid="$2"
  jq -r --arg p "$pid" '
    def l: if type == "array" then .[] elif type == "string" then . else empty end;
    (.known_reds | l), (.phases[]? | select(.id == $p) | .known_reds | l)' "$base/pipeline.json" 2>/dev/null
  jq -r '.evidence.known_reds[]? | .path // empty' "$base/gate-artifacts/$pid/test-runner.json" 2>/dev/null
  return 0
}
pl_junit_check() {
  local xml="$1" target="${2:-}" base="${3:-}" pid="${4:-}"
  shift 4 2>/dev/null || shift $#
  local py here root led mode tmpd="" p abs top rel rev sha cur_ok n=0 seen="|" rc list
  local args=()
  py="$(command -v python3 || command -v python || true)"
  [ -n "$py" ] || { printf '{"ok":false,"why":"python is not installed"}\n'; return 1; }
  here="${BASH_SOURCE[0]%/*}"; [ "$here" != "${BASH_SOURCE[0]}" ] || here=.
  mode="${GATE_KNOWN_REDS:-base}"
  [ -n "$target" ] && args+=(--target "$target")
  if [ "$mode" != "off" ] && [ -n "$base" ]; then
    case "$base" in
      */.claude/pipelines/*) root="${base%/.claude/pipelines/*}" ;;
      *) root="${PIPELINE_ROOT:-.}" ;;
    esac
    led="$base/phase-""state.json"
    list="$(pl_known_reds_paths "$base" "$pid"; for p in "$@"; do printf '%s\n' "$p"; done)"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      case "$seen" in *"|$p|"*) continue ;; esac
      seen="${seen}${p}|"
      case "$p" in
        /*|[A-Za-z]:*) abs="$p" ;;
        *) abs="$root/$p" ;;
      esac
      [ -f "$abs" ] || continue
      n=$((n + 1))
      cur_ok=0
      if [ "$mode" = "worktree" ]; then cur_ok=1
      else
        sha="$(pl_sha256 < "$abs" 2>/dev/null || true)"
        if [ -n "$sha" ] && [ "$(jq -r --arg s "$sha" '[.known_reds_accepted[]? | select(.sha256 == $s)] | length' "$led" 2>/dev/null || echo 0)" != "0" ]; then cur_ok=1; fi
      fi
      if [ "$cur_ok" = 1 ]; then args+=(--baseline "$abs" "$abs"); continue; fi
      top="$(git -C "$(dirname "$abs")" rev-parse --show-toplevel 2>/dev/null || true)"
      if [ -z "$top" ]; then args+=(--baseline "$abs" "-"); continue; fi
      rel="$(git -C "$(dirname "$abs")" ls-files --full-name -- "$(basename "$abs")" 2>/dev/null | head -n1)"
      rev="HEAD"
      if [ "$top" = "$(pl_tree_repo "$base")" ]; then
        rev="$(jq -r '.base_head // ""' "$led" 2>/dev/null || true)"; [ -n "$rev" ] || rev="HEAD"
      fi
      if [ -z "$tmpd" ]; then tmpd="$(mktemp -d 2>/dev/null || true)"; fi
      if [ -n "$rel" ] && [ -n "$tmpd" ] && git -C "$top" show "$rev:$rel" > "$tmpd/b$n.${abs##*.}" 2>/dev/null; then
        args+=(--baseline "$abs" "$tmpd/b$n.${abs##*.}")
      else
        args+=(--baseline "$abs" "-")
      fi
    done <<LIST
$list
LIST
  fi
  "$py" "$here/junit-evidence.py" "$xml" ${args[@]+"${args[@]}"} 2>/dev/null; rc=$?
  [ -z "$tmpd" ] || rm -rf "$tmpd" 2>/dev/null
  return $rc
}


# ── Long runs (gate-run.sh) ──────────────────────────────────────────────────
# A run is a directory <base>/gate-artifacts/<phase>/work/runs/<id>/ holding
#   meta     key=value lines (name, start, expect, cwd, tree, cmd)
#   pid      the process that is running the command
#   out.log  its output
#   rc, end  written when it finishes: exit code, and the time
# These helpers are shared by gate-run.sh and by the hooks that must not let a
# gate stop while its run is still going.
pl_dur() {   # <seconds> -> 1h02m, 34m10s, 45s
  local s="${1:-0}"; case "$s" in ''|*[!0-9]*) s=0 ;; esac
  if [ "$s" -ge 3600 ]; then printf '%dh%02dm' $((s / 3600)) $(((s % 3600) / 60))
  elif [ "$s" -ge 60 ]; then printf '%dm%02ds' $((s / 60)) $((s % 60))
  else printf '%ds' "$s"; fi
}
pl_run_get() {   # <run dir> <key>
  local line
  while IFS= read -r line; do
    case "$line" in "$2="*) printf '%s' "${line#*=}"; return 0 ;; esac
  done < "$1/meta" 2>/dev/null
  return 0
}
pl_run_state() { # <run dir> -> finished | running | died
  local d="$1" pid
  if [ -f "$d/rc" ]; then echo finished; return 0; fi
  pid="$(cat "$d/pid" 2>/dev/null || true)"
  case "$pid" in ''|*[!0-9]*) ;; *) if kill -0 "$pid" 2>/dev/null; then echo running; return 0; fi ;; esac
  # Not started yet? The pid file appears a moment after the directory.
  if [ ! -f "$d/pid" ]; then
    local st now; st="$(pl_run_get "$d" start)"; now="$(date +%s)"
    case "$st" in ''|*[!0-9]*) st=0 ;; esac
    if [ $((now - st)) -lt 20 ]; then echo running; return 0; fi
  fi
  [ -f "$d/rc" ] && { echo finished; return 0; }
  echo died
}
pl_runs_live() { # <base> <phase> -> "<id>\t<elapsed s>\t<expected s or empty>\t<name>" per live run
  local d st now
  now="$(date +%s)"
  for d in "$1/gate-artifacts/$2/work/runs"/*/; do
    [ -f "${d}meta" ] || continue
    d="${d%/}"
    [ "$(pl_run_state "$d")" = "running" ] || continue
    st="$(pl_run_get "$d" start)"; case "$st" in ''|*[!0-9]*) st="$now" ;; esac
    printf '%s\t%s\t%s\t%s\n' "${d##*/}" "$((now - st))" "$(pl_run_get "$d" expect)" "$(pl_run_get "$d" name)"
  done
  return 0
}
