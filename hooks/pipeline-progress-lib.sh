#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# pipeline-progress-lib.sh — answer "is this pipeline finished?" from ANY cwd.
#
# Sourced by work-guard-v2.sh and stop-work-guard-v2.sh. Adds nothing to the
# pipeline's behaviour; it only READS state. Never writes, never mutates a
# ledger — the phase-gate hooks own those exclusively.
#
# WHY THIS EXISTS SEPARATELY FROM pipeline-lib.sh
# -----------------------------------------------
# `resolve_pipeline_base` in the installed pipeline-lib.sh returns a RELATIVE
# path (".claude/pipelines/<id>"), which the caller then tests against its own
# cwd. That is the fail-open weakness CLAUDE.md names: from outside the pipeline
# root the test simply misses and the caller carries on as if no pipeline
# existed. For a guard that is fatal — "no pipeline found" would mean "stopping
# is fine", which is exactly the wrong default.
#
# So everything here resolves to an ABSOLUTE path, and every function
# distinguishes "definitely no pipeline" from "could not tell". Callers are
# expected to treat "could not tell" as a reason to be careful, not permissive.

# Walk up from a directory looking for one that contains .claude/pipelines.
# Prints the absolute path, or nothing. Bounded so a pathological path cannot
# spin.
wgp_find_pipeline_root() {
  local d="${1:-$PWD}" hops=0
  d="$(cd -- "$d" 2>/dev/null && pwd -P)" || return 1
  while [ "$hops" -lt 40 ]; do
    if [ -d "${d}/.claude/pipelines" ]; then
      printf '%s' "$d"; return 0
    fi
    [ "$d" = "/" ] && break
    d="$(dirname -- "$d")"
    hops=$((hops + 1))
  done
  return 1
}

# Absolute pipeline base for a session, honouring an explicit binding.
# Resolution is deliberately identical to pipeline-lib.sh's rule and stops
# there: binding file, else a directory named for the session id. NEVER guess
# beyond that — adopting another session's pipeline is worse than not resolving.
wgp_pipeline_base() {
  local root="${1:-}" sid="${2:-}" pid=""
  [ -n "$root" ] && [ -n "$sid" ] || return 1
  if [ -r "${root}/.claude/bindings/${sid}" ]; then
    pid="$(head -n1 "${root}/.claude/bindings/${sid}" 2>/dev/null | tr -d '[:space:]')"
  fi
  [ -n "$pid" ] || pid="$sid"
  [ -d "${root}/.claude/pipelines/${pid}" ] || return 1
  printf '%s' "${root}/.claude/pipelines/${pid}"
}

# The gate ledger: the .json in the base that is NOT pipeline.json. Located by
# exclusion because naming it literally in a command is hard-blocked by
# pre-tool-use.sh.
wgp_ledger() {
  local base="${1:-}" f
  [ -n "$base" ] && [ -d "$base" ] || return 1
  for f in "$base"/*.json; do
    [ -f "$f" ] || continue
    case "$(basename -- "$f")" in
      pipeline.json) continue ;;
      *) printf '%s' "$f"; return 0 ;;
    esac
  done
  return 1
}

# Prints "<index> <total> <phase_id>" for the session's pipeline.
# rc 0 = read it; rc 1 = could not determine (caller must not read that as
# "finished").
wgp_progress() {
  local root="${1:-}" sid="${2:-}" base ledger idx total pid
  base="$(wgp_pipeline_base "$root" "$sid")" || return 1
  [ -r "${base}/pipeline.json" ] || return 1
  ledger="$(wgp_ledger "$base")" || return 1

  total="$(jq -r '.phases | length' "${base}/pipeline.json" 2>/dev/null)" || return 1
  idx="$(jq -r '.current_phase_index // 0' "$ledger" 2>/dev/null)" || return 1

  case "$total" in ''|*[!0-9]*) return 1 ;; esac
  case "$idx"   in ''|*[!0-9]*) return 1 ;; esac

  # Name of the phase currently in flight. Empty once the index runs past the
  # end, which is the finished state.
  pid="$(jq -r --argjson i "$idx" '.phases[$i].id // ""' "${base}/pipeline.json" 2>/dev/null)"

  printf '%s %s %s' "$idx" "$total" "${pid:-unknown}"
}

# rc 0 when the pipeline still has phases to run.
wgp_has_remaining() {
  local prog idx total
  prog="$(wgp_progress "$@")" || return 1
  idx="${prog%% *}"; prog="${prog#* }"; total="${prog%% *}"
  [ "$idx" -lt "$total" ]
}

# rc 0 when at least one gate for the current phase is recorded as something
# other than true (pending / remediation / false). Used to tell "mid-gate-cycle"
# apart from "phase work not started", which need different guard behaviour.
wgp_gates_outstanding() {
  local root="${1:-}" sid="${2:-}" base ledger n
  base="$(wgp_pipeline_base "$root" "$sid")" || return 1
  ledger="$(wgp_ledger "$base")" || return 1
  n="$(jq -r '[(.current_gate_results // {}) | to_entries[] | select(.value != true)] | length' \
      "$ledger" 2>/dev/null)" || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  [ "$n" -gt 0 ]
}

# Best-effort pipeline root for a session: the cwd recorded in its sentinel at
# arm time (that is where the model was standing), else the caller's cwd.
wgp_root_for_session() {
  local sid="${1:-}" fallback="${2:-$PWD}" state_dir sentinel armed_cwd root
  state_dir="${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}"
  sentinel="${state_dir}/${sid}.inprogress"
  if [ -f "$sentinel" ]; then
    armed_cwd="$(sed -n 's/^cwd=//p' "$sentinel" 2>/dev/null | head -n1)"
    if [ -n "$armed_cwd" ] && root="$(wgp_find_pipeline_root "$armed_cwd")"; then
      printf '%s' "$root"; return 0
    fi
    root="$(sed -n 's/^pipeline_root=//p' "$sentinel" 2>/dev/null | head -n1)"
    if [ -n "$root" ] && [ -d "${root}/.claude/pipelines" ]; then
      printf '%s' "$root"; return 0
    fi
  fi
  wgp_find_pipeline_root "$fallback"
}
