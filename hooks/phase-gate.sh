#!/bin/bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# .claude/hooks/phase-gate.sh  (PDFE REPO-LOCAL HARDENED COPY)
#
# HARDENED per docs/audit remediation Phase 1 (Register C1, H6, M-e).
#
# WHAT CHANGED vs the legacy global hook (~/.claude/hooks/phase-gate.sh):
#   The legacy hook decided a gate PASS by GREPPING THE AGENT'S CHAT PROSE:
#     * a "VERDICT: PASS" structured line, else
#     * a bold "**PASS**" line, else
#     * a WORD-COUNT FALLBACK: any stray "PASS" word anywhere in the message
#       with no "FAIL" word flipped the gate green.
#   No test was re-run and no artifact was checked. The audit proved this
#   makes "green" meaningless: a subagent (or a summary) merely SAYING pass
#   passed the gate. See docs/audit/README.md (Register C1).
#
#   THIS HOOK NEVER READS last_assistant_message TO DECIDE A VERDICT.
#   A gate PASS requires a MACHINE-CHECKED ARTIFACT on disk:
#     <base>/gate-artifacts/<phase-id>/<agent>.json   -> {"verdict":"PASS"|"FAIL", ...}
#   (<base> is this session's resolved pipeline base, .claude/pipelines/<id>/)
#   and, for EVIDENCE gates (test-runner, perf-benchmarks), additionally a
#   JUnit XML at
#     <base>/gate-artifacts/<phase-id>/gtest-results.xml
#   that the hook parses itself (failures=0, errors=0, tests>0, >=1 testcase
#   with status=run; and if the artifact names a "target" test, that test
#   must be present with status=run). The XML is trusted, not the exit code
#   (GAP-A15). A verdict artifact claiming PASS with a red/absent XML is
#   forced to remediation.
#
#   JUDGMENT gates (karen, validator, security-audit) have no XML of their
#   own. Their artifact verdict must be exactly PASS; AND if the phase also
#   has a test-runner gate, that phase's gtest-results.xml must already be
#   green -- a judgment gate cannot sign off a phase whose tests are red.
#
#   AUTHORITATIVE OVERRIDE: because the legacy global hook may still fire on
#   the same Stop/SubagentStop event (user chose to leave it untouched for
#   other projects), THIS hook always RE-DERIVES the target/current phase's
#   gate results from artifacts and OVERWRITES state. On the end-of-turn Stop
#   event it re-derives the whole current phase, so artifact-truth is the
#   final word regardless of hook ordering. A prose-only "PASS" with no
#   artifact is reset to remediation.
#
# PRESERVED verbatim from the legacy hook: state locking, v1->v2 migration,
# the pipeline content_sig staleness guard, the multi-phase advance_loop with
# the v2.4 commit-marker PARKING checkpoint, Bash-gate unlock issuance, and
# all end-of-turn Stop messaging. Only the verdict-determination path is
# replaced.

set -euo pipefail

BLOB=$(cat)

_SID=$(printf '%s' "$BLOB" | jq -r '.session_id // ""' 2>/dev/null || echo "")
if [ -f "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh" ]; then
  . "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh"
  _BASE=$(resolve_pipeline_base "$_SID" 2>/dev/null || echo ".claude")
else _BASE=".claude"; fi
[ -n "$_BASE" ] || _BASE=".claude"
STATE_FILE="$_BASE/phase-""state.json"
PIPELINE_FILE="$_BASE/pipeline.json"
ARTIFACT_ROOT="$_BASE/gate-artifacts"

# Portable helpers. pipeline-lib.sh provides them; these fallbacks keep the hook
# working if an older copy of the library is still installed (partial sync).
command -v pl_sha256 >/dev/null 2>&1 || pl_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else "$(command -v python3 || command -v python)" -c 'import sys,hashlib; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; fi
}
command -v pl_mtime >/dev/null 2>&1 || pl_mtime() {
  local t; t="$(stat -c %Y "$1" 2>/dev/null)" || t="$(stat -f %m "$1" 2>/dev/null)" || t=""
  case "$t" in ''|*[!0-9]*) t=0 ;; esac; printf '%s' "$t"
}

DEBUG_LOG=".claude/hook-debug.log"

# Opt-in only. This appended unconditionally before, growing unbounded every
# Stop/SubagentStop. Set PHASE_GATE_DEBUG=1 in the hook env to re-enable.
if [ -n "${PHASE_GATE_DEBUG:-}" ]; then
  {
    echo "=== $(date -Iseconds) [hardened] ==="
    echo "HOOK_EVENT: $(echo "$BLOB" | jq -r '.hook_event_name // "Stop"')"
    echo "AGENT_TYPE: $(echo "$BLOB" | jq -r '.agent_type // "(null)"')"
    echo "---"
  } >> "$DEBUG_LOG" 2>&1
fi

command -v pl_log >/dev/null 2>&1 || pl_log() { return 0; }
command -v pl_tree_fp >/dev/null 2>&1 || pl_tree_fp() { return 0; }
command -v pl_head_fp >/dev/null 2>&1 || pl_head_fp() { return 0; }
command -v pl_tree_changes >/dev/null 2>&1 || pl_tree_changes() { return 0; }
command -v pl_plan_sig2 >/dev/null 2>&1 || pl_plan_sig2() { return 0; }
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/gate-rules-lib.sh" 2>/dev/null || true
LOCK_DIR="${STATE_FILE}.lock"
LOCK_HELD=0
# Returns 0 with the lock held, 1 if it could not be taken. A lock is force-
# broken only when demonstrably stale (>30s old); a live holder is never
# overridden. Callers that cannot get the lock must NOT write the ledger.
_acquire_lock() {
  [ "$LOCK_HELD" = "1" ] && return 0
  local attempts=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 100 ]; then
      if [ -d "$LOCK_DIR" ] && [ $(( $(date +%s) - $(pl_mtime "$LOCK_DIR") )) -gt 30 ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        if mkdir "$LOCK_DIR" 2>/dev/null; then LOCK_HELD=1; return 0; fi
      fi
      return 1
    fi
    sleep 0.1
  done
  LOCK_HELD=1
  return 0
}
_release_lock() {
  if [ "$LOCK_HELD" = "1" ]; then rm -rf "$LOCK_DIR" 2>/dev/null || true; LOCK_HELD=0; fi
  return 0
}
trap '_release_lock' EXIT
# The ledger is read, decided on and written inside ONE critical section (see
# _enter_critical below), so two hook instances firing on overlapping events
# cannot both advance the same phase. write_state re-uses a lock already held.
write_state() {
  local filter="$1"; shift
  local had="$LOCK_HELD"
  if ! _acquire_lock; then
    echo "phase-gate: ledger lock busy; this update was skipped and will be re-derived on the next Stop." >&2
    return 0
  fi
  chmod +w "$STATE_FILE" 2>/dev/null || true
  jq "$filter" "$@" "$STATE_FILE" > "$STATE_FILE.tmp.$$" && mv -f "$STATE_FILE.tmp.$$" "$STATE_FILE"
  chmod -w "$STATE_FILE" 2>/dev/null || true
  [ "$had" = "1" ] || _release_lock
}
# Take the lock for a whole read-decide-write sequence and refresh the phase
# index under it. If the lock cannot be taken, say so and leave the ledger alone.
_enter_critical() {
  if ! _acquire_lock; then
    pl_log "$_BASE" phase-gate ledger-busy
    echo '{"continue": true, "systemMessage": "phase-gate: the ledger is busy (another hook instance holds it). Nothing was recorded this time; the next Stop re-derives the current phase from artifacts."}'
    exit 0
  fi
  IDX=$(jq -r '.current_phase_index // 0' "$STATE_FILE")
  if [ "$IDX" -ge "$TOTAL" ]; then
    echo '{"continue": true, "abstain": true, "reason": "phase-gate: pipeline complete"}'
    exit 0
  fi
}

git_head() {
  # PIPELINE_ROOT is unset in ordinary sessions, so this is `git rev-parse HEAD`
  # in the current directory, exactly as before.
  git -C "${PIPELINE_ROOT:-.}" rev-parse HEAD 2>/dev/null || echo ""
}

chmod -w "$STATE_FILE" 2>/dev/null || true

if [ ! -f "$STATE_FILE" ] || [ ! -f "$PIPELINE_FILE" ]; then
  echo '{"continue": true, "abstain": true, "reason": "phase-gate: no pipeline files"}'
  exit 0
fi

PIPELINE_SIG_NOW=$(jq -r '[.phases[] | (.id + ":" + .name)] | join("|")' "$PIPELINE_FILE" 2>/dev/null | pl_sha256)
STATE_SIG_NOW=$(jq -r '.pipeline_content_sig // ""' "$STATE_FILE" 2>/dev/null)
if [ -n "$PIPELINE_SIG_NOW" ] && [ -n "$STATE_SIG_NOW" ] && [ "$PIPELINE_SIG_NOW" != "$STATE_SIG_NOW" ]; then
  echo "{\"continue\": true, \"systemMessage\": \"phase-gate: pipeline content_sig mismatch (state ${STATE_SIG_NOW:0:8}, pipeline ${PIPELINE_SIG_NOW:0:8}). State is stale; wait for pipeline-validator to reset.\"}"
  exit 0
fi
PIPELINE_SIG2_NOW=$(pl_plan_sig2 "$PIPELINE_FILE") || PIPELINE_SIG2_NOW=""
STATE_SIG2_NOW=$(jq -r '.pipeline_content_sig2 // ""' "$STATE_FILE" 2>/dev/null) || STATE_SIG2_NOW=""
if [ -n "$PIPELINE_SIG2_NOW" ] && [ -n "$STATE_SIG2_NOW" ] && [ "$PIPELINE_SIG2_NOW" != "$STATE_SIG2_NOW" ]; then
  pl_log "$_BASE" phase-gate plan-changed "what=gate lists or acceptance criteria"
  echo "{\"continue\": true, \"systemMessage\": \"phase-gate: the gate lists or acceptance criteria in pipeline.json changed since the ledger was written. Nothing is recorded or advanced until the pipeline validator has reset progress (next Stop).\"}"
  exit 0
fi

IDX=$(jq -r '.current_phase_index // 0' "$STATE_FILE")
TOTAL=$(jq '.phases | length' "$PIPELINE_FILE")

if [ "$IDX" -ge "$TOTAL" ]; then
  echo '{"continue": true, "abstain": true, "reason": "phase-gate: pipeline complete"}'
  exit 0
fi

# v1 -> v2 schema migration (idempotent)
HAS_NEW=$(jq -r 'has("gate_results_by_phase")' "$STATE_FILE")
if [ "$HAS_NEW" != "true" ]; then
  OLD_PHASE=$(jq -r '.gate_phase_id // ""' "$STATE_FILE")
  OLD_RESULTS=$(jq -c '.current_gate_results // {}' "$STATE_FILE")
  if [ -n "$OLD_PHASE" ] && [ "$OLD_RESULTS" != "{}" ]; then
    write_state '.gate_results_by_phase = {($pid): $r}' --arg pid "$OLD_PHASE" --argjson r "$OLD_RESULTS"
  else
    write_state '.gate_results_by_phase = {}'
  fi
fi

# ── Bash-gate list + nonce-issue helper (preserved) ───────────────────────────
BASH_GATES="test-runner perf-benchmarks"
# Gates that need a shell but are NOT evidence gates.
#
# These two lists must stay separate. `is_evidence_gate` / `phase_has_evidence_gate`
# read BASH_GATES, and an evidence gate makes EVERY judgment gate in the phase
# conditional on a green gtest-results.xml. Adding claim-check to BASH_GATES
# would therefore impose an XML requirement on every phase in every pipeline —
# including phases that produce no tests, which could then never pass.
# SHELL_GATES governs one thing only: who gets the 5-minute Bash unlock nonce.
SHELL_GATES="$BASH_GATES claim-check"
# Namespaced under this session's pipeline base (was singular ".claude/…", which
# let concurrent pipelines share one nonce). The reader (pre-tool-use.sh) resolves
# the same base from the payload session_id.
BASH_UNLOCK_FILE="$_BASE/gate-bash-""unlock"

issue_bash_unlock_if_needed() {
  local next_gate="$1"
  if [ -z "$next_gate" ]; then
    rm -f "$BASH_UNLOCK_FILE" 2>/dev/null || true
    return
  fi
  if echo "$SHELL_GATES" | grep -qw "$next_gate"; then
    local expires
    expires=$(( $(date +%s) + 300 ))      # plain arithmetic: date's relative-time options differ between GNU and BSD
    echo "{\"gate\":\"${next_gate}\",\"expires\":${expires}}" > "$BASH_UNLOCK_FILE"
    chmod -w "$BASH_UNLOCK_FILE" 2>/dev/null || true
  else
    rm -f "$BASH_UNLOCK_FILE" 2>/dev/null || true
  fi
}

# ── HARDENED verdict primitives ───────────────────────────────────────────────
# An "evidence gate" produces a machine-generated artifact the hook re-checks.
is_evidence_gate() {
  echo "$BASH_GATES" | grep -qw "$1"
}

phase_has_evidence_gate() {
  local pid="$1" g
  while IFS= read -r g; do
    if is_evidence_gate "$g"; then return 0; fi
  done < <(jq -r --arg p "$pid" '.phases[] | select(.id==$p) | .gate_agents[]' "$PIPELINE_FILE" 2>/dev/null)
  return 1
}

# validate_junit_xml <xml-path> <optional-target-test-name> <phase-id>
# Exit 0 only if the XML is acceptable evidence: it parses, tests ran, the
# target (if given) ran, and there are no failures or errors OTHER THAN tests
# listed in a known-reds baseline that predates the pipeline. The judgement is
# junit-evidence.py, reached through pl_junit_check (pipeline-lib.sh), which the
# emitter uses too, so a gate agent is told at submission what will be decided
# here. The last result is kept beside the XML (evidence-check.json) for the
# report, and logged when it changes.
validate_junit_xml() {
  local xml="$1" target="${2:-}" pid="${3:-}" out rc keep
  [ -f "$xml" ] || return 1
  out="$(pl_junit_check "$xml" "$target" "$_BASE" "$pid")"; rc=$?
  if [ -n "$pid" ] && [ -n "$out" ]; then
    keep="${ARTIFACT_ROOT}/${pid}/evidence-check.json"
    if [ "$(cat "$keep" 2>/dev/null || true)" != "$out" ]; then
      printf '%s\n' "$out" > "$keep" 2>/dev/null || true
      if [ "$(printf '%s' "$out" | jq -r '.baselines // 0' 2>/dev/null)" != "0" ]; then
        pl_log "$_BASE" phase-gate evidence-checked "phase=$pid" "ok=$(printf '%s' "$out" | jq -r '.ok')" \
          "known_reds_accepted=$(printf '%s' "$out" | jq -r '.accepted_count // 0')" \
          "unexpected=$(printf '%s' "$out" | jq -r '.unexpected_count // 0')" \
          "fixed=$(printf '%s' "$out" | jq -r '.fixed_count // 0')" \
          "entries_ignored=$(printf '%s' "$out" | jq -r '.ignored_entries // 0')" \
          "names=$(printf '%s' "$out" | jq -r '((.accepted // []) + ((.unexpected // []) | map("!" + .))) | .[0:6] | join(",")')"
      fi
    fi
  fi
  return $rc
}

# Verdict tickets. pre-tool-use.sh issues a ticket when it lets a gate agent run
# emit-gate-verdict.sh; an artifact with no matching ticket was written some
# other way and does not count. Required only when BOTH halves are installed for
# this pipeline: the ledger was created by a ticket-aware validate-pipeline.sh
# (gate_tickets) and a ticket-aware pre-tool-use.sh has seen it (the marker).
# The literal is split so this file can still be written through the Write tool.
TICKET_TOKEN="gate-""ticket"
tickets_required() {
  # The ledger flag alone decides. (An earlier revision also required a marker
  # file beside the ledger; a session could delete that file and switch the
  # check off, so it is gone. Hooks must be synced as a set.)
  [ "$(jq -r '.gate_tickets // false' "$STATE_FILE" 2>/dev/null)" = "true" ]
}
ticket_ok() {  # <phase-id> <agent> <artifact-path>
  local tf="$_BASE/${TICKET_TOKEN}.$1.$2" te am d
  [ -f "$tf" ] || return 1
  te=$(cut -d' ' -f1 "$tf" 2>/dev/null || echo "")
  case "$te" in ''|*[!0-9]*) return 1 ;; esac
  am=$(pl_mtime "$3")
  [ "$am" -gt 0 ] || return 1
  d=$((am - te))
  [ "$d" -ge -2 ] && [ "$d" -le 900 ]
}

# derive_verdict <phase-id> <agent> -> echoes "true" or "remediation"
# Reads ONLY the on-disk artifact + (for evidence gates) the JUnit XML.
# NEVER reads chat prose.
derive_verdict() {
  local pid="$1" agent="$2"
  local dir="${ARTIFACT_ROOT}/${pid}"
  local art="${dir}/${agent}.json"
  local xml="${dir}/gtest-results.xml"

  # Prints "true", or "remediation:<why>". <why> is for the log and the messages;
  # the ledger stores plain "remediation" as it always has.
  [ -f "$art" ] || { echo "remediation:no-verdict"; return; }
  local verdict target vtree
  verdict=$(jq -r '.verdict // "FAIL"' "$art" 2>/dev/null | tr '[:lower:]' '[:upper:]')
  target=$(jq -r '.target // ""' "$art" 2>/dev/null)
  [ "$verdict" = "PASS" ] || { echo "remediation:fail"; return; }
  if tickets_required && ! ticket_ok "$pid" "$agent" "$art"; then
    echo "remediation:no-ticket"; return
  fi
  # A PASS is a statement about one state of the working tree. If the tree has
  # changed since the gate looked, the statement is about something else.
  vtree=$(jq -r '.recorded.tree // ""' "$art" 2>/dev/null)
  if [ -n "$vtree" ] && [ -n "${CUR_FP:-}" ] && [ "$vtree" != "$CUR_FP" ]; then
    echo "remediation:stale"; return
  fi
  if is_evidence_gate "$agent"; then
    # Final regression: in the last phase the test gate runs the whole suite,
    # because no earlier phase is ever re-tested. The verdict has to say so.
    if [ "$agent" = "test-runner" ] && [ "${GATE_FINAL_REGRESSION:-auto}" != "off" ] \
       && [ "$pid" = "$(jq -r '.phases[-1].id // ""' "$PIPELINE_FILE" 2>/dev/null)" ] \
       && [ "$(jq -r '.evidence.scope // ""' "$art" 2>/dev/null)" != "full" ]; then
      echo "remediation:scope"; return
    fi
    if validate_junit_xml "$xml" "$target" "$pid"; then echo "true"; else echo "remediation:evidence"; fi
    return
  fi
  if phase_has_evidence_gate "$pid"; then
    if validate_junit_xml "$xml" "" "$pid"; then echo "true"; else echo "remediation:evidence"; fi
  else
    echo "true"
  fi
}
# Why a gate is not counted, in words, for messages.
why_text() {
  case "$1" in
    no-verdict) echo "no verdict was submitted" ;;
    fail)       echo "it submitted FAIL" ;;
    no-ticket)  echo "the verdict file did not come from the gate agent running the emitter" ;;
    stale)      echo "the working tree changed after it passed" ;;
    evidence)   echo "the phase's test evidence (gtest-results.xml) is missing or not green (a failure outside any known-reds baseline counts as not green)" ;;
    scope)      echo "this is the final phase, where test-runner must run the FULL test suite and submit with --scope full; its verdict does not say the run was full" ;;
    *)          echo "no artifact-verified PASS" ;;
  esac
}
STALE_NOTE=""
note_stale() {       # <phase> <agent>: remember, log, and name what changed
  local art="${ARTIFACT_ROOT}/$1/$2.json" vt ch
  vt=$(jq -r '.recorded.tree // ""' "$art" 2>/dev/null)
  ch=$(pl_tree_changes "$_BASE" "$vt" "${CUR_FP:-}")
  STALE_NOTE="${STALE_NOTE}${2} (changed: ${ch:-?}) "
  pl_log "$_BASE" phase-gate verdict-stale "phase=$1" "agent=$2" "validated_tree=${vt:0:12}" "current_tree=${CUR_FP:0:12}" "changed=${ch}"
}
rederive_phase() {
  # <phase> <current phase> [present]  With "present", gates that have no
  # verdict file are left as they are (used on SubagentStop, so that a gate
  # which has simply not run yet is not turned into a "remediation", which
  # would unlock tools while earlier PASSes stand).
  local pid="$1" cpid="$2" mode="${3:-all}" agent res
  while IFS= read -r agent; do
    [ -n "$agent" ] || continue
    if [ "$mode" = "present" ] && [ ! -f "${ARTIFACT_ROOT}/${pid}/${agent}.json" ]; then continue; fi
    res=$(derive_verdict "$pid" "$agent")
    local was; was=$(jq -r --arg p "$pid" --arg a "$agent" '.gate_results_by_phase[$p][$a] // "none" | tostring' "$STATE_FILE" 2>/dev/null) || was="none"
    if [ "$res" = "remediation:stale" ] && [ "$was" = "true" ]; then note_stale "$pid" "$agent"; fi
    if [ "${res%%:*}" != "$was" ]; then pl_log "$_BASE" phase-gate gate-rederived "phase=$pid" "agent=$agent" "was=$was" "now=${res%%:*}" "why=${res#*:}"; fi
    if [ "$res" = "true" ]; then
      write_state '
        .gate_results_by_phase[$tpid][$agent] = true |
        (if $tpid == $cpid then .current_gate_results[$agent] = true | .gate_phase_id = $cpid else . end)
      ' --arg agent "$agent" --arg tpid "$pid" --arg cpid "$cpid"
    else
      write_state '
        .gate_results_by_phase[$tpid][$agent] = $r |
        (if $tpid == $cpid then .current_gate_results[$agent] = $r | .gate_phase_id = $cpid else . end)
      ' --arg agent "$agent" --arg r "remediation" --arg tpid "$pid" --arg cpid "$cpid"
    fi
  done < <(jq -r --arg p "$pid" '.phases[] | select(.id==$p) | .gate_agents[]' "$PIPELINE_FILE" 2>/dev/null)
}

# ── Multi-phase advance helper (preserved verbatim) ───────────────────────────
ADVANCED_PHASES=()
NEXT_GATE=""
COMPLETED_COUNT=0
HELD_PHASE=""

advance_loop() {
  ADVANCED_PHASES=()
  NEXT_GATE=""
  COMPLETED_COUNT=0
  HELD_PHASE=""
  HELD_WHY=""
  MALFORMED_PHASE=""
  IDX=$(jq -r '.current_phase_index // 0' "$STATE_FILE")
  while [ "$IDX" -lt "$TOTAL" ]; do
    local phase_id phase_results all_pass=true next_gate="" completed=0 ngates=0
    phase_id=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE")
    phase_results=$(jq -c --arg p "$phase_id" '.gate_results_by_phase[$p] // {}' "$STATE_FILE")

    while IFS= read -r agent; do
      [ -n "$agent" ] || continue
      ngates=$((ngates + 1))
      local passed
      passed=$(echo "$phase_results" | jq -r --arg a "$agent" \
        '(.[$a] // false) | if type == "object" then (.result // "FAIL") else tostring end')
      if [ "$passed" = "true" ] || [ "$passed" = "PASS" ]; then
        completed=$((completed + 1))
      else
        all_pass=false
        [ -z "$next_gate" ] && next_gate="$agent"
      fi
    done < <(jq -r ".phases[$IDX].gate_agents[]?" "$PIPELINE_FILE" 2>/dev/null)

    # A phase with no gate listed has not passed anything. It used to count as
    # "all gates passed" and advance on the next commit.
    if [ "$ngates" = "0" ]; then
      all_pass=false; next_gate=""; MALFORMED_PHASE="$phase_id"
      pl_log "$_BASE" phase-gate phase-has-no-gates "phase=$phase_id"
    fi

    if [ "$all_pass" = "true" ]; then
      local next_idx next_phase_id marker head
      next_idx=$((IDX + 1))
      next_phase_id=$(jq -r ".phases[$next_idx].id // \"\"" "$PIPELINE_FILE" 2>/dev/null)
      marker=$(jq -r '.commit_marker_head // ""' "$STATE_FILE")
      head=$(git_head)

      _advance_now() {
        # Advance only from the index this instance read, and never record a
        # phase twice (the ledger used to gain duplicate entries under a race).
        write_state '
          if (.current_phase_index // 0) == ($next - 1) then
            .current_phase_index = $next |
            .phases_complete = (if ((.phases_complete // []) | index($pid)) then .phases_complete else ((.phases_complete // []) + [$pid]) end) |
            .awaiting_commit = false |
            .commit_marker_head = "" |
            .gate_phase_id = $npid |
            .current_gate_results = (.gate_results_by_phase[$npid] // {})
          else . end
        ' --argjson next "$next_idx" --arg pid "$phase_id" --arg npid "$next_phase_id"
        ADVANCED_PHASES+=("$phase_id")
        pl_log "$_BASE" phase-gate phase-advanced "phase=$phase_id" "to_index=$next_idx" "head=${head:0:12}" "marker=${marker:0:12}" "tree=${CUR_FP:0:12}"
        rm -f "$BASH_UNLOCK_FILE" 2>/dev/null || true
        IDX="$next_idx"
      }

      if [ -z "$head" ]; then
        _advance_now
        continue
      elif [ -z "$marker" ]; then
        write_state '
          .commit_marker_head = $h |
          .gate_phase_id = $pid |
          .current_gate_results = (.gate_results_by_phase[$pid] // {})
        ' --arg h "$head" --arg pid "$phase_id"
        HELD_PHASE="$phase_id"
        pl_log "$_BASE" phase-gate phase-parked "phase=$phase_id" "head=${head:0:12}" "tree=${CUR_FP:0:12}"
        break
      elif [ "$head" != "$marker" ]; then
        # Optional stricter rule (GATE_STRICT_ADVANCE=1; meant for lanes): HEAD
        # moved, but advance only if what is committed IS what the gates saw.
        if [ "${GATE_STRICT_ADVANCE:-0}" = "1" ] && [ -n "${CUR_FP:-}" ]; then
          local hfp; hfp=$(pl_head_fp "$_BASE") || hfp=""
          if [ -n "$hfp" ] && [ "$hfp" != "$CUR_FP" ]; then
            HELD_PHASE="$phase_id"; HELD_WHY="uncommitted"
            pl_log "$_BASE" phase-gate advance-held "phase=$phase_id" "why=HEAD moved but validated work is not all committed" "head_tree=${hfp:0:12}" "tree=${CUR_FP:0:12}"
            break
          fi
        fi
        _advance_now
        continue
      else
        HELD_PHASE="$phase_id"
        break
      fi
    else
      NEXT_GATE="$next_gate"
      COMPLETED_COUNT="$completed"
      break
    fi
  done
}

build_advance_message() {
  if [ "${#ADVANCED_PHASES[@]}" -eq 0 ]; then echo ""; return; fi
  local advanced_list
  advanced_list=$(printf '%s, ' "${ADVANCED_PHASES[@]}")
  advanced_list="${advanced_list%, }"
  if [ "$IDX" -ge "$TOTAL" ]; then
    echo "OK Gates passed and commit detected for: ${advanced_list}. Pipeline complete."
  else
    local next_name
    next_name=$(jq -r ".phases[$IDX].name" "$PIPELINE_FILE")
    echo "OK Commit detected; advanced to phase $((IDX + 1))/${TOTAL}: ${next_name} (completed: ${advanced_list})."
  fi
}

held_message() {
  if [ -z "$HELD_PHASE" ]; then echo ""; return; fi
  local nm
  nm=$(jq -r --arg p "$HELD_PHASE" '.phases[] | select(.id == $p) | .name' "$PIPELINE_FILE" 2>/dev/null)
  if [ "${HELD_WHY:-}" = "uncommitted" ]; then
    echo "HELD All gates passed for ${nm} (${HELD_PHASE}) and HEAD has moved, but the commit does not contain everything the gates validated. Commit the rest of the validated work; the phase advances once HEAD holds it."
    return
  fi
  echo "OK All gates passed for ${nm} (${HELD_PHASE}). Commit the verified work now (e.g. run /g); the pipeline advances automatically on the next check once the commit lands."
}

combined_message() {
  local a b out
  a=$(build_advance_message)
  b=$(held_message)
  out=$(printf '%s %s' "$a" "$b")
  out="${out#"${out%%[![:space:]]*}"}"
  out="${out%"${out##*[![:space:]]}"}"
  echo "$out"
}

HOOK_EVENT=$(echo "$BLOB" | jq -r '.hook_event_name // "Stop"')

# ── SubagentStop ──────────────────────────────────────────────────────────────
if [ "$HOOK_EVENT" = "SubagentStop" ]; then
  AGENT_TYPE=$(echo "$BLOB" | jq -r '.agent_type // ""')

  # ── A gate may not stop while a run it is waiting for is still going ───────
  # gate-run.sh starts long test runs detached; the gate agent then calls
  # `gate-run.sh wait` in slices. An agent that ends its turn "to wait" has in
  # fact stopped, and the run is orphaned. So: while a run of the current phase
  # is alive, the gate in flight is sent back, every time, with the elapsed and
  # expected time. There is no limit on the total: only the run finishing (or
  # dying, or being cancelled) releases the gate. This applies when
  # stop_hook_active is true as well; the agent's next `wait` is a tool call,
  # so the hold cannot spin. Disable with GATE_RUN_HOLD=0.
  if [ "${GATE_RUN_HOLD:-1}" != "0" ] && [ -n "$AGENT_TYPE" ] && [ -f "$_BASE/gate-inflight" ] \
     && [ "$AGENT_TYPE" = "$(cut -d' ' -f1 "$_BASE/gate-inflight" 2>/dev/null || echo "")" ] && command -v pl_runs_live >/dev/null 2>&1; then
    _HPH=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE" 2>/dev/null || echo "")
    _LIVE="$(pl_runs_live "$_BASE" "$_HPH" 2>/dev/null | head -n1)"
    if [ -n "$_LIVE" ]; then
      IFS=$'\t' read -r _LID _LEL _LEX _LNM <<LIVE
$_LIVE
LIVE
      if [ -n "$_LEX" ]; then _LET="about $(pl_dur "$_LEX") is expected"; else _LET="how long it takes is not on record"; fi
      pl_log "$_BASE" phase-gate gate-held "agent=$AGENT_TYPE" "why=run in flight" "run=$_LID" "elapsed_s=$_LEL" "expect_s=$_LEX"
      jq -cn --arg id "$_LID" --arg nm "$_LNM" --arg el "$(pl_dur "$_LEL")" --arg et "$_LET" \
        '{decision:"block", reason:("Your run " + $id + " (" + $nm + ") is still going: " + $el + " so far; " + $et + ". You cannot stop while it runs, and ending your turn does not wait for it. Call:  bash ~/.claude/hooks/gate-run.sh wait " + $id + " --for 570   with the Bash tool timeout set to 600000, and repeat until it reports FINISHED. Then read the results and submit your verdict. However long it takes is fine.")}'
      exit 0
    fi
  fi

  # ── Finish-time check: a gate agent may not stop without submitting ────────
  # If the gate that is in flight is the agent stopping now, and it has not run
  # emit-gate-verdict.sh during this invocation, send it back ONCE with the
  # exact instruction. `decision: block` on SubagentStop keeps the subagent
  # running and hands it the reason. Only when the identity is certain
  # (agent_type present and equal to the in-flight gate); otherwise the original
  # behaviour below applies. Disable with GATE_FINISH_CHECK=0.
  if [ "${GATE_FINISH_CHECK:-1}" != "0" ] && [ -n "$AGENT_TYPE" ] && [ -f "$_BASE/gate-inflight" ]; then
    _FK=$(cut -d' ' -f1 "$_BASE/gate-inflight" 2>/dev/null || echo "")
    _FT=$(cut -d' ' -f2 "$_BASE/gate-inflight" 2>/dev/null || echo 0)
    case "$_FT" in ''|*[!0-9]*) _FT=0 ;; esac
    if [ "$AGENT_TYPE" = "$_FK" ] && [ "$(echo "$BLOB" | jq -r '.stop_hook_active // false')" != "true" ]; then
      _SUBMITTED=0
      if [ -f "$_BASE/last-verdict" ]; then
        _CA=$(cut -d' ' -f2 "$_BASE/last-verdict" 2>/dev/null || echo "")
        _CTS=$(cut -d' ' -f3 "$_BASE/last-verdict" 2>/dev/null || echo 0)
        case "$_CTS" in ''|*[!0-9]*) _CTS=0 ;; esac
        [ "$_CA" = "$_FK" ] && [ "$_CTS" -ge "$_FT" ] && _SUBMITTED=1
      fi
      _RETRY_MARK="$_FK $_FT"
      if [ "$_SUBMITTED" = "0" ] && [ "$(cat "$_BASE/gate-finish-retry" 2>/dev/null || true)" != "$_RETRY_MARK" ]; then
        printf '%s' "$_RETRY_MARK" > "$_BASE/gate-finish-retry" 2>/dev/null || true
        pl_log "$_BASE" phase-gate gate-sent-back "agent=$_FK" "why=stopped without submitting a verdict"
        _FPH=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE" 2>/dev/null || echo "<phase-id>")
        _FPL=$(basename "$_BASE")
        jq -cn --arg a "$_FK" --arg ph "$_FPH" --arg pl "$_FPL" '{decision:"block", reason:("You are the gate agent \u0027" + $a + "\u0027 and you have not submitted your verdict, so nothing was recorded. Submit it now as your final action, then stop:\n  bash ~/.claude/hooks/emit-gate-verdict.sh --pipeline " + $pl + " --phase " + $ph + " --agent " + $a + " --verdict PASS|FAIL --summary \"<one sentence>\" [--finding \"<blocker|major|minor|info>: <what and where>\"]... [--junit-xml <xml>]\nA FAIL needs at least one --finding. Prose is not read.")}'
        exit 0
      fi
    fi
  fi

  # ── Release the gate-concurrency lock, but ONLY for the gate that holds it ──
  # Releasing on ANY SubagentStop was wrong: an unrelated subagent (a quick
  # Explore alongside a slow test-runner) finishes first, clears the lock, and a
  # second gate is then admitted while the first is still running -- the exact
  # concurrency the lock exists to prevent.
  #
  # `agent_type` is unreliable here, so a second signal is accepted: a FRESH
  # breadcrumb naming the lock holder means that gate has just emitted its
  # verdict, i.e. it is the one finishing. Anything else leaves the lock alone
  # and the TTL in pre-tool-use.sh remains the backstop against a gate that dies
  # without ever emitting.
  if [ -f "$_BASE/gate-inflight" ]; then
    _LK=$(cut -d' ' -f1 "$_BASE/gate-inflight" 2>/dev/null || echo "")
    _RELEASE=0
    [ -n "$AGENT_TYPE" ] && [ "$AGENT_TYPE" = "$_LK" ] && _RELEASE=1
    if [ "$_RELEASE" = "0" ] && [ -n "$_LK" ] && [ -f "$_BASE/last-verdict" ]; then
      _CA=$(cut -d' ' -f2 "$_BASE/last-verdict" 2>/dev/null || echo "")
      _CT=$(( $(date +%s) - $(cut -d' ' -f3 "$_BASE/last-verdict" 2>/dev/null || echo 0) ))
      [ "$_CA" = "$_LK" ] && [ "$_CT" -ge 0 ] && [ "$_CT" -le 300 ] && _RELEASE=1
    fi
    [ "$_RELEASE" = "1" ] && rm -f "$_BASE/gate-inflight" 2>/dev/null || true
  fi
  LAST_MSG=$(echo "$BLOB" | jq -r '.last_assistant_message // ""')

  # Some Claude Code builds do not populate `agent_type` on SubagentStop. When
  # that happens the IS_GATE test below cannot recognise a gate agent and the
  # hook abstains -- SILENTLY, since an abstain returns continue:true and never
  # surfaces. Every gate verdict is then invisible to the ledger, and the only
  # thing still writing it is the Stop path's rederive_phase (current phase
  # only). Observed: 21 gate verdicts, ledger frozen at phase-1, no diagnostics.
  #
  # The breadcrumb the emitter just wrote names the agent. Trust it only when it
  # is FRESH, so an old crumb cannot attribute some unrelated subagent's stop to
  # a gate.
  if [ -z "$AGENT_TYPE" ] && [ -f "$_BASE/last-verdict" ]; then
    CRUMB_AGE=$(( $(date +%s) - $(cut -d' ' -f3 "$_BASE/last-verdict" 2>/dev/null || echo 0) ))
    if [ "$CRUMB_AGE" -ge 0 ] && [ "$CRUMB_AGE" -le 120 ]; then
      AGENT_TYPE=$(cut -d' ' -f2 "$_BASE/last-verdict" 2>/dev/null || echo "")
    fi
  fi

  # ── Resolve which phase this verdict belongs to ─────────────────────────
  # ROUTING ONLY. None of this determines PASS/FAIL -- that still comes
  # solely from the artifact + XML, via derive_verdict below.
  # Order of authority, strongest first. Prose is LAST because a gate's phase
  # is a fact the emitter already knows; grepping the agent's message for it
  # made routing depend on wording, and a missed tag silently files the verdict
  # against whatever phase the (possibly stale) ledger index points at.
  #
  #   1. breadcrumb   - written by emit-gate-verdict.sh from its <phase-id> arg
  #   2. prose tag    - legacy; asterisks now optional
  #   3. ledger index - original behaviour, correct whenever the index is sane
  PARSED_PHASE=""

  # 1. Breadcrumb, if it names THIS agent (guards against a stale crumb).
  if [ -z "$PARSED_PHASE" ] && [ -f "$_BASE/last-verdict" ]; then
    CRUMB_PHASE=$(cut -d' ' -f1 "$_BASE/last-verdict" 2>/dev/null || echo "")
    CRUMB_AGENT=$(cut -d' ' -f2 "$_BASE/last-verdict" 2>/dev/null || echo "")
    if [ -n "$CRUMB_PHASE" ] && [ "$CRUMB_AGENT" = "$AGENT_TYPE" ]; then
      if [ -f "$ARTIFACT_ROOT/$CRUMB_PHASE/$AGENT_TYPE.json" ]; then
        PARSED_PHASE="$CRUMB_PHASE"
      fi
    fi
  fi

  # 2. Legacy prose tag. `\*{0,2}` so a plain "PHASE: phase-3" also matches;
  #    the old pattern required at least one asterisk and silently ignored it.
  if [ -z "$PARSED_PHASE" ]; then
    PHASE_TAG_LINE=$(echo "$LAST_MSG" | grep -oiE '\*{0,2}[[:space:]]*(PHASE|TARGET[ _]?PHASE|GATE[ _]?PHASE)[: ]+\*?\*?[[:space:]]*phase-[0-9]+' | tail -1 || true)
    if [ -n "$PHASE_TAG_LINE" ]; then
      PARSED_PHASE=$(echo "$PHASE_TAG_LINE" | grep -oE 'phase-[0-9]+' | head -1)
      EXISTS=$(jq -r --arg p "$PARSED_PHASE" '.phases[] | select(.id == $p) | .id' "$PIPELINE_FILE" 2>/dev/null || true)
      [ -z "$EXISTS" ] && PARSED_PHASE=""
    fi
  fi

  # 3. Ledger index.
  TARGET_PHASE_ID="${PARSED_PHASE:-$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE")}"

  IS_GATE=$(jq -r --arg a "$AGENT_TYPE" --arg p "$TARGET_PHASE_ID" \
    '.phases[] | select(.id == $p) | .gate_agents | index($a) // -1' \
    "$PIPELINE_FILE" 2>/dev/null || echo "-1")

  if [ "$IS_GATE" != "-1" ] && [ -n "$AGENT_TYPE" ]; then
    _enter_critical
    CURR_PHASE_ID=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE")
    rm -f "$BASH_UNLOCK_FILE" 2>/dev/null || true

    # HARDENED: verdict comes ONLY from the artifact + XML, never from prose.
    CUR_FP=$(pl_tree_fp "$_BASE") || CUR_FP=""
    RESULT=$(derive_verdict "$TARGET_PHASE_ID" "$AGENT_TYPE")
    WHY="${RESULT#*:}"; [ "$RESULT" = "true" ] && WHY=""
    pl_log "$_BASE" phase-gate gate-recorded "phase=$TARGET_PHASE_ID" "agent=$AGENT_TYPE" "result=${RESULT%%:*}" "why=$WHY" "tree=${CUR_FP:0:12}" "agent_id=$(echo "$BLOB" | jq -r '.agent_id // ""' 2>/dev/null)"

    if [ "$RESULT" = "true" ]; then
      write_state '
        .gate_results_by_phase[$tpid][$agent] = true |
        (if $tpid == $cpid then .current_gate_results[$agent] = true | .gate_phase_id = $cpid else . end)
      ' --arg agent "$AGENT_TYPE" --arg tpid "$TARGET_PHASE_ID" --arg cpid "$CURR_PHASE_ID"

      rm -f "$_BASE/last-verdict" 2>/dev/null || true   # attributed; nothing to warn about
      # Re-check the other verdicts of this phase before deciding to advance:
      # an earlier PASS may be stale (the tree changed since), and a judgment
      # gate that passed before the test evidence existed counts from now on.
      [ "$TARGET_PHASE_ID" = "$CURR_PHASE_ID" ] && rederive_phase "$CURR_PHASE_ID" "$CURR_PHASE_ID" present
      advance_loop
      MSG=$(combined_message)
      if [ -n "$MSG" ]; then
        echo "{\"continue\": false, \"systemMessage\": \"${MSG}\"}"
      else
        issue_bash_unlock_if_needed "$NEXT_GATE"
        echo "{\"continue\": false, \"systemMessage\": \"OK Gate '${AGENT_TYPE}' recorded PASS for ${TARGET_PHASE_ID} (artifact-verified).\"}"
      fi
    else
      write_state '
        .gate_results_by_phase[$tpid][$agent] = $result |
        (if $tpid == $cpid then .current_gate_results[$agent] = $result | .gate_phase_id = $cpid else . end)
      ' --arg agent "$AGENT_TYPE" --arg result "remediation" \
        --arg tpid "$TARGET_PHASE_ID" --arg cpid "$CURR_PHASE_ID"
      rm -f "$_BASE/last-verdict" 2>/dev/null || true   # attributed; nothing to warn about
      echo "{\"continue\": true, \"systemMessage\": \"FAIL Gate '${AGENT_TYPE}' for ${TARGET_PHASE_ID}: $(why_text "$WHY"). No artifact-verified PASS at ${ARTIFACT_ROOT}/${TARGET_PHASE_ID}/${AGENT_TYPE}.json (evidence gates also require a green gtest-results.xml). Prose alone cannot pass a gate, and a verdict file written by anything other than the gate agent running emit-gate-verdict.sh does not count. Re-invoke ${AGENT_TYPE} and have it emit its verdict.\"}"
    fi
    exit 0
  fi

  # ── Not attributable to a gate ────────────────────────────────────────────
  # Most subagents are not gates, so this must stay quiet by default or it
  # becomes noise everyone learns to ignore.
  #
  # It must NOT stay quiet in one case: a verdict was emitted (breadcrumb
  # present and fresh) and no gate consumed it. That is a verdict the ledger
  # never learned about, and it previously failed OPEN and SILENT -- an abstain
  # returns continue:true with no systemMessage, so nothing surfaced. Twenty-one
  # gate verdicts went missing that way, taking gate enforcement with them.
  if [ -f "$_BASE/last-verdict" ]; then
    ORPHAN_AGE=$(( $(date +%s) - $(cut -d' ' -f3 "$_BASE/last-verdict" 2>/dev/null || echo 0) ))
    ORPHAN_PHASE=$(cut -d' ' -f1 "$_BASE/last-verdict" 2>/dev/null || echo "?")
    ORPHAN_AGENT=$(cut -d' ' -f2 "$_BASE/last-verdict" 2>/dev/null || echo "?")
    if [ "$ORPHAN_AGE" -ge 0 ] && [ "$ORPHAN_AGE" -le 300 ]; then
      WHY="agent_type was empty"
      [ -n "$AGENT_TYPE" ] && WHY="agent_type '${AGENT_TYPE}' is not a gate agent of ${TARGET_PHASE_ID}"
      rm -f "$_BASE/last-verdict" 2>/dev/null || true   # warn once, not every stop
      echo "{\"continue\": true, \"systemMessage\": \"WARNING phase-gate: a gate verdict was emitted (${ORPHAN_AGENT} -> ${ORPHAN_PHASE}) but could not be attributed on SubagentStop (${WHY}), so the ledger did NOT record it. Gate enforcement for this phase is therefore NOT active. Re-invoke the gate, or verify the ledger with pipeline-ctl.sh status.\"}"
      exit 0
    fi
  fi

  echo "{\"continue\": true, \"abstain\": true, \"reason\": \"phase-gate: SubagentStop not a gate agent (agent_type='${AGENT_TYPE}', phase=${TARGET_PHASE_ID})\"}"
  exit 0
fi

# ── Stop event: stop_hook_active ──────────────────────────────────────────────
# This hook used to abstain whenever stop_hook_active was true. Claude Code sets
# that flag on the first Stop-hook continuation of a turn and keeps it for the
# REST of the turn, tool calls included (2.1.332: the flag is in the loop state
# that every next step copies; only the user's next prompt clears it). So in one
# long turn the first phase boundary was handled and every later one was not:
# no commit detection, no advance, nothing said to the model, and the turn
# ended. That is the "pauses between phases" fault.
# The bookkeeping below is safe to run any number of times, and stop_out says
# something to the model only when the pipeline state has CHANGED since it was
# last told, which is the loop guard: no change, no continuation.
STOP_ACTIVE=$(echo "$BLOB" | jq -r '.stop_hook_active // false' 2>/dev/null) || STOP_ACTIVE=false

# ── Stop event: AUTHORITATIVE re-derivation of the current phase from artifacts.
# This is the final word each turn: any prose-based flip written by a legacy
# hook is corrected to artifact-truth before advancement is considered.
_enter_critical
CUR_PID=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE")
CUR_FP=$(pl_tree_fp "$_BASE") || CUR_FP=""
rederive_phase "$CUR_PID" "$CUR_PID"

# ── Stop event: run advance loop ──────────────────────────────────────────────
advance_loop
pl_log "$_BASE" phase-gate stop-check "trigger=${GATE_TRIGGER:-stop}" "stop_hook_active=${STOP_ACTIVE}" "index=$IDX" "results=$(jq -c '.current_gate_results // {}' "$STATE_FILE" 2>/dev/null)" "marker=$(jq -r '.commit_marker_head // "" | .[0:12]' "$STATE_FILE" 2>/dev/null)" "tree=${CUR_FP:0:12}"

# stop_out <message for the user>
# The user gets the message as before. The MODEL gets the state and the next
# action as hook feedback, once per change of state: `systemMessage` is shown to
# the user only, so until now the model never saw what this hook concluded.
# Feedback on Stop keeps the turn going, which is the intent (a gate is pending
# or a commit is due). It is not repeated for an unchanged state, not sent when
# the user has paused the pipeline, and never when stop_hook_active is set (this
# code is not reached then). GATE_STOP_CONTEXT=0 disables.
stop_out() {
  local msg="$1" ctx="" key old="" kf="$_BASE/stop-context-key" sid ci nver
  if [ "${GATE_STOP_CONTEXT:-1}" != "0" ] && command -v gr_state >/dev/null 2>&1; then
    sid=$(echo "$BLOB" | jq -r '.session_id // ""' 2>/dev/null) || sid=""
    ci=$(jq -r '.current_phase_index // 0' "$STATE_FILE" 2>/dev/null) || ci=0; case "$ci" in ''|*[!0-9]*) ci=0 ;; esac
    if [ ! -f "${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}/${sid}.pipelinepause" ] && [ "$ci" -lt "$TOTAL" ]; then
      # The key is everything that can have moved: the ledger, and the working
      # tree (so work done since the model was last told counts as a change).
      # Gate results enter as "which gates count as passed" plus the number of
      # verdicts ever submitted: the ledger also moves between "no entry" and
      # "not passed" on its own (the first check in a new phase fills entries
      # in), and that is not a change the model needs to hear about.
      nver=$(wc -l < "$_BASE/gate-history.jsonl" 2>/dev/null | tr -d ' ') || nver=0
      key=$(jq -c --arg t "${CUR_FP:-}" --arg n "${nver:-0}" '[.current_phase_index, ((.current_gate_results // {}) | to_entries | map(select(.value == true) | .key) | sort), (.commit_marker_head // ""), $t, $n]' "$STATE_FILE" 2>/dev/null) || key=""
      [ -f "$kf" ] && old=$(cat "$kf" 2>/dev/null)
      if [ -n "$key" ] && [ "$key" != "$old" ]; then
        ctx=$(gr_state "$_BASE" 2>/dev/null) || ctx=""
        [ -n "${STALE_NOTE:-}" ] && ctx="${ctx}
A PASS was cancelled because the working tree changed after it: ${STALE_NOTE}"
        [ -n "$ctx" ] && ctx="The turn was ending with the pipeline unfinished, so it continues. This is the pipeline as the gate hook has it now:
${ctx}
A turn that ends for a decision only the user can make, or for a real blocker, is fine: say which it is and end the turn. This notice is not repeated until the pipeline or the working tree changes."
        printf '%s' "$key" > "$kf" 2>/dev/null || true
      fi
    fi
  fi
  if [ -n "$ctx" ]; then
    gr_mark_emitted "$_BASE"
    pl_log "$_BASE" phase-gate told-model "event=Stop" "stop_hook_active=${STOP_ACTIVE:-false}" "chars=${#ctx}"
    jq -cn --arg m "$msg" --arg c "$ctx" '{continue:true, systemMessage:$m, hookSpecificOutput:{hookEventName:"Stop", additionalContext:$c}}'
  else
    jq -cn --arg m "$msg" '{continue:true, systemMessage:$m}'
  fi
}

MSG=$(combined_message)

if [ -n "$MSG" ]; then
  stop_out "$MSG"
  exit 0
fi

PHASE_NAME=$(jq -r ".phases[$IDX].name" "$PIPELINE_FILE")
PHASE_ID=$(jq -r ".phases[$IDX].id" "$PIPELINE_FILE")
TOTAL_GATES=$(jq ".phases[$IDX].gate_agents | length" "$PIPELINE_FILE")

issue_bash_unlock_if_needed "$NEXT_GATE"

if [ -n "${MALFORMED_PHASE:-}" ]; then
  stop_out "PLAN ERROR ${PHASE_NAME} (phase $((IDX + 1))/${TOTAL}): pipeline.json lists no gate for ${MALFORMED_PHASE}. A phase without gates cannot pass. Re-invoke the planner to repair the plan."
  exit 0
fi
STALE_MSG=""
[ -n "${STALE_NOTE:-}" ] && STALE_MSG=" A PASS was cancelled because the working tree changed after it: ${STALE_NOTE}"
stop_out "GATE ${PHASE_NAME} (phase $((IDX + 1))/${TOTAL}) - gate ${COMPLETED_COUNT}/${TOTAL_GATES}: invoke '${NEXT_GATE}'. The gate must WRITE ${ARTIFACT_ROOT}/${PHASE_ID}/${NEXT_GATE}.json (verdict PASS|FAIL); evidence gates must also write gtest-results.xml. Prose is not read.${STALE_MSG}"
