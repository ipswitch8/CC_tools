#!/bin/bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
set -euo pipefail
BLOB=$(cat)
# --- per-session multi-pipeline base resolution (backward-compatible) ---
_SID=$(printf '%s' "$BLOB" | jq -r '.session_id // ""' 2>/dev/null || echo "")
if [ -f "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh" ]; then
  . "$(dirname "${BASH_SOURCE[0]}")/pipeline-lib.sh"
  _BASE=$(resolve_pipeline_base "$_SID" 2>/dev/null || echo ".claude")
else _BASE=".claude"; fi
[ -n "$_BASE" ] || _BASE=".claude"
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
command -v pl_log >/dev/null 2>&1 || pl_log() { return 0; }
command -v pl_plan_sig2 >/dev/null 2>&1 || pl_plan_sig2() { jq -c '[.phases[] | {id, name, gate_agents, acceptance_criteria}]' "$1" 2>/dev/null | pl_sha256; }
STOP_ACTIVE=$(echo "$BLOB" | jq -r '.stop_hook_active // false')
if [ "$STOP_ACTIVE" = "true" ]; then
  echo '{"continue": true, "abstain": true, "reason": "validate-pipeline: stop_hook_active"}'
  exit 0
fi
STATE_FILE="$_BASE/phase-""state.json"
PIPELINE_FILE="$_BASE/pipeline.json"
# Audit W7: share phase-gate.sh's lock dir so concurrent Stop/SubagentStop
# instances of the two hooks cannot interleave ledger writes (last-writer-wins
# clobber). Same protocol, same stale-break rule as the Audit W8 fix there.
_VLOCK="${STATE_FILE}.lock"
_vlock_acquire() {
  local attempts=0
  while ! mkdir "$_VLOCK" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 100 ]; then
      if [ -d "$_VLOCK" ] && [ $(( $(date +%s) - $(pl_mtime "$_VLOCK") )) -gt 30 ]; then
        rm -rf "$_VLOCK" 2>/dev/null
      fi
      mkdir "$_VLOCK" 2>/dev/null || true
      break
    fi
    sleep 0.1
  done
}
_vlock_release() { rm -rf "$_VLOCK" 2>/dev/null || true; }
if [ ! -f "$PIPELINE_FILE" ]; then
  echo '{"continue": true, "abstain": true, "reason": "validate-pipeline: no pipeline file"}'
  exit 0
fi
NEEDS_RESET=false
RESET_WHY=""
if [ ! -f "$STATE_FILE" ]; then
  NEEDS_RESET=true; RESET_WHY="no ledger yet"
elif ! jq -e '.phases_complete' "$STATE_FILE" >/dev/null 2>&1; then
  NEEDS_RESET=true; RESET_WHY="ledger unreadable"
else
  # Primary check: compare generated_at timestamps.
  # If pipeline.json has a generated_at that differs from what
  # the phase-""state.json recorded, this is a different pipeline.
  PIPELINE_GEN=$(jq -r '.generated_at // ""' "$PIPELINE_FILE" 2>/dev/null)
  STATE_GEN=$(jq -r '.pipeline_generated_at // ""' "$STATE_FILE" 2>/dev/null)
  if [ -n "$PIPELINE_GEN" ] && [ "$PIPELINE_GEN" != "$STATE_GEN" ]; then
    NEEDS_RESET=true; RESET_WHY="generated_at changed"
  fi
  # Secondary check: content hash of phase (id + name) pairs.
  # Catches regenerations that reuse the same generated_at placeholder
  # but have different phase structure (reordering, inserted phases,
  # same IDs mapped to different content).
  if [ "$NEEDS_RESET" = "false" ]; then
    PIPELINE_SIG=$(jq -r '[.phases[] | (.id + ":" + .name)] | join("|")' "$PIPELINE_FILE" 2>/dev/null | pl_sha256)
    STATE_SIG=$(jq -r '.pipeline_content_sig // ""' "$STATE_FILE" 2>/dev/null)
    if [ -n "$PIPELINE_SIG" ] && [ "$PIPELINE_SIG" != "$STATE_SIG" ]; then
      NEEDS_RESET=true; RESET_WHY="phase ids or names changed"
    fi
  fi
  # Third check: gate lists and acceptance criteria (signature version 2).
  # Removing a gate or rewriting a criterion mid-pipeline is a change of plan
  # and resets progress like any other. A ledger written before this check
  # existed has no version-2 signature: it is adopted as it stands, once, with
  # no reset, so pipelines already in flight are not disturbed by the upgrade.
  if [ "$NEEDS_RESET" = "false" ]; then
    PIPELINE_SIG2=$(pl_plan_sig2 "$PIPELINE_FILE") || PIPELINE_SIG2=""
    STATE_SIG2=$(jq -r '.pipeline_content_sig2 // ""' "$STATE_FILE" 2>/dev/null) || STATE_SIG2=""
    if [ -n "$PIPELINE_SIG2" ] && [ -z "$STATE_SIG2" ]; then
      _vlock_acquire
      chmod +w "$STATE_FILE" 2>/dev/null || true
      jq --arg s "$PIPELINE_SIG2" '.pipeline_content_sig2 = $s' "$STATE_FILE" > "$STATE_FILE.tmp.$$" 2>/dev/null && mv -f "$STATE_FILE.tmp.$$" "$STATE_FILE"
      rm -f "$STATE_FILE.tmp.$$" 2>/dev/null; chmod -w "$STATE_FILE" 2>/dev/null || true
      _vlock_release
      pl_log "$_BASE" validate-pipeline plan-signature-adopted "sig2=${PIPELINE_SIG2:0:12}"
    elif [ -n "$PIPELINE_SIG2" ] && [ "$PIPELINE_SIG2" != "$STATE_SIG2" ]; then
      NEEDS_RESET=true; RESET_WHY="gate lists or acceptance criteria changed"
    fi
  fi
  # Fallback checks (for pipelines without generated_at, or manual edits)
  if [ "$NEEDS_RESET" = "false" ]; then
    PIPELINE_TOTAL=$(jq '.phases | length' "$PIPELINE_FILE" 2>/dev/null)
    STATE_COMPLETED=$(jq -c '.phases_complete // []' "$STATE_FILE" 2>/dev/null)
    STATE_IDX=$(jq -r '.current_phase_index // 0' "$STATE_FILE" 2>/dev/null)
    STALE_PHASES=$(jq -r --argjson completed "$STATE_COMPLETED" \
      '[.phases[].id] as $valid | [$completed[] | select(. as $c | $valid | index($c) | not)] | length' \
      "$PIPELINE_FILE" 2>/dev/null || echo "0")
    if [ "$STALE_PHASES" -gt 0 ]; then
      NEEDS_RESET=true; RESET_WHY="completed phases no longer in the plan"
    fi
    if [ "$STATE_IDX" -ge "$PIPELINE_TOTAL" ] 2>/dev/null; then
      LAST_PHASE_ID=$(jq -r '.phases[-1].id // ""' "$PIPELINE_FILE" 2>/dev/null)
      HAS_LAST=$(echo "$STATE_COMPLETED" | jq --arg id "$LAST_PHASE_ID" 'index($id) // -1')
      if [ "$HAS_LAST" = "-1" ]; then
        NEEDS_RESET=true; RESET_WHY="index past the end without the last phase complete"
      fi
    fi
  fi
fi
if [ "$NEEDS_RESET" = "true" ]; then
  # Clean-reset policy: any pipeline content change (generated_at mismatch,
  # content-sig mismatch, invalid phase IDs) invalidates ALL prior completions.
  # Rationale: downstream phases implicitly depend on upstream invariants.
  # Even phases with identical name+id may depend on behavior that changed
  # elsewhere in the pipeline. Preserving completions across revisions is
  # unsafe; re-running gates on unchanged phases is the correct default.
  PIPELINE_GEN=$(jq -r '.generated_at // ""' "$PIPELINE_FILE" 2>/dev/null)
  PIPELINE_ID=$(jq -r '.pipeline_id // ""' "$PIPELINE_FILE" 2>/dev/null)
  PIPELINE_SIG=$(jq -r '[.phases[] | (.id + ":" + .name)] | join("|")' "$PIPELINE_FILE" 2>/dev/null | pl_sha256)
  PIPELINE_SIG2=$(pl_plan_sig2 "$PIPELINE_FILE") || PIPELINE_SIG2=""
  _WAS_IDX=$(jq -r '.current_phase_index // 0' "$STATE_FILE" 2>/dev/null || echo 0)
  _WAS_DONE=$(jq -r '(.phases_complete // []) | join(",")' "$STATE_FILE" 2>/dev/null || echo "")
  _vlock_acquire
  chmod +w "$STATE_FILE" 2>/dev/null || true
  # The commit the pipeline starts from. A known-reds baseline counts as it was
  # at this commit, so entries added while the pipeline runs do not.
  _BASE_HEAD=""
  _TOP="$(pl_tree_repo "$_BASE" 2>/dev/null || true)"
  # A reset (the plan changed) keeps the original starting commit: otherwise
  # editing the plan would be a way to move the baseline's reference forward.
  [ ! -f "$STATE_FILE" ] || _BASE_HEAD="$(jq -r '.base_head // ""' "$STATE_FILE" 2>/dev/null || true)"
  if [ -z "$_BASE_HEAD" ] && [ -n "$_TOP" ]; then _BASE_HEAD="$(git -C "$_TOP" rev-parse HEAD 2>/dev/null || true)"; fi
  jq -n --arg gen "$PIPELINE_GEN" --arg sig "$PIPELINE_SIG" --arg sig2 "$PIPELINE_SIG2" --arg pid "$PIPELINE_ID" --arg pf "$PIPELINE_FILE" --arg bh "$_BASE_HEAD" '{
    pipeline: $pf,
    pipeline_id: $pid,
    pipeline_generated_at: $gen,
    pipeline_content_sig: $sig,
    pipeline_content_sig2: $sig2,
    current_phase_index: 0,
    phases_complete: [],
    current_gate_results: {},
    awaiting_commit: false,
    gate_phase_id: "",
    gate_results_by_phase: {},
    gate_tickets: true
  } + (if $bh == "" then {} else {base_head: $bh} end)' > "$STATE_FILE.tmp.$$" && mv -f "$STATE_FILE.tmp.$$" "$STATE_FILE"
  chmod -w "$STATE_FILE" 2>/dev/null || true
  # A pipeline whose directory was not made by `pipeline-ctl.sh init` (made by
  # hand, or copied from another machine) has no environment check on record.
  # Do it now, so that every pipeline has one from its start.
  if [ ! -f "$_BASE/env-doctor.txt" ] && command -v env_doctor_record >/dev/null 2>&1; then
    env_doctor_record "$_BASE" >/dev/null 2>&1 || true
  fi
  # The check made at `init` could not be logged then (no plan, no log yet).
  command -v env_doctor_log >/dev/null 2>&1 && env_doctor_log "$_BASE"
  # "All completions invalidated" has to include the verdict files, or the next
  # Stop re-derives the old PASSes from disk and nothing was invalidated at all.
  # They are moved aside, not deleted, and the tickets that vouched for them go.
  _ARCH=""
  if [ -d "$_BASE/gate-artifacts" ] && [ -n "$(ls -A "$_BASE/gate-artifacts" 2>/dev/null)" ]; then
    _ARCH="gate-artifacts.reset-$(date +%Y%m%d-%H%M%S)-$$"
    mv "$_BASE/gate-artifacts" "$_BASE/$_ARCH" 2>/dev/null && mkdir -p "$_BASE/gate-artifacts" 2>/dev/null || _ARCH="(could not be moved)"
  fi
  rm -f "$_BASE"/gate-"ticket".* "$_BASE/gate-inflight" "$_BASE/last-verdict" "$_BASE/stop-context-key" 2>/dev/null || true
  _vlock_release
  pl_log "$_BASE" validate-pipeline ledger-reset "why=${RESET_WHY}" "index_was=${_WAS_IDX}" "complete_was=${_WAS_DONE}" "verdicts_moved_to=${_ARCH}"
  PHASE_COUNT=$(jq '.phases | length' "$PIPELINE_FILE")
  echo "{\"continue\": true, \"systemMessage\": \"Pipeline content changed. All completions invalidated; restart at index 0 (${PHASE_COUNT} phases). Downstream phases can depend on upstream invariants — re-gating is required.\"}"
  exit 0
fi
IDX=$(jq -r '.current_phase_index // -1' "$STATE_FILE" 2>/dev/null)
COMPLETED=$(jq -r '.phases_complete | length' "$STATE_FILE" 2>/dev/null || echo "1")
if [ "$IDX" != "0" ] || [ "$COMPLETED" != "0" ]; then
  echo '{"continue": true, "abstain": true, "reason": "validate-pipeline: past initial phase"}'
  exit 0
fi
VALID=$(jq 'type == "object" and has("phases") and (.phases | type == "array") and (.phases | length > 0) and
(.phases | all(has("id") and has("name") and has("gate_agents") and (.gate_agents | type == "array") and
(.gate_agents | length > 0)))' "$PIPELINE_FILE" 2>/dev/null || echo "false")
if [ "$VALID" != "true" ]; then
  pl_log "$_BASE" validate-pipeline plan-malformed "why=a phase lacks id, name or a non-empty gate_agents list"
  echo '{"continue": true, "systemMessage": "pipeline.json is malformed: every phase needs an id, a name and at least one gate agent. Re-invoke the planner agent."}'
  exit 0
fi
# ── Names that become file names must be safe on every system ───────────────
# Phase ids and gate agent names are used as directory and file names
# (gate-artifacts/<phase-id>/<agent>.json), and the same pipeline may be
# continued on Linux, Windows or macOS. A name that one of them cannot store
# (a colon, a trailing dot, "aux"), or two phase ids that differ only in case,
# would fail later and far from the cause. Checked here, once, at the start.
if command -v env_name_ok >/dev/null 2>&1; then
  _BADNAME=""
  while IFS= read -r _nm; do
    [ -n "$_nm" ] || continue
    if ! _why="$(env_name_ok "$_nm")"; then _BADNAME="'${_nm}': ${_why}"; break; fi
  done <<NAMES
$(jq -r '(.phases[].id), (.phases[].gate_agents[]?)' "$PIPELINE_FILE" 2>/dev/null | sort -u)
NAMES
  if [ -z "$_BADNAME" ]; then
    _DUP="$(jq -r '.phases[].id' "$PIPELINE_FILE" 2>/dev/null | tr '[:upper:]' '[:lower:]' | sort | uniq -d | head -n1)"
    [ -z "$_DUP" ] || _BADNAME="'${_DUP}': two phase ids are the same when case is ignored, which is one directory on Windows and macOS"
  fi
  if [ -n "$_BADNAME" ]; then
    pl_log "$_BASE" validate-pipeline plan-malformed "why=unsafe name ${_BADNAME}"
    _MSG="pipeline.json uses a name that is not safe as a file name on every system: ${_BADNAME}. Phase ids and gate agent names may use letters, digits, dot, underscore and hyphen, up to 64 characters. Re-invoke the planner agent to rename it."
    if [ "$(printf '%s' "$BLOB" | jq -r '.hook_event_name // ""' 2>/dev/null)" = "Stop" ]; then
      jq -cn --arg m "$_MSG" '{continue:true, systemMessage:$m, hookSpecificOutput:{hookEventName:"Stop", additionalContext:$m}}'
    else
      jq -cn --arg m "$_MSG" '{continue:true, systemMessage:$m}'
    fi
    exit 0
  fi
fi
# ── Append the mechanism gate to every phase ─────────────────────────────────
#
# WHY THIS IS IN THE HOOK AND NOT IN planner.md
# ---------------------------------------------
# planner.md already lists which gate agents to select. That is a rule written
# in a document, and a rule written in a document is not a control (MF-M53):
# it holds exactly as long as the next planner run happens to comply. The
# estate has the measurement — a documented instruction that nothing enforced
# is the same shape as #A75 (a checkbox nobody re-ticked, four months, 7 of 11
# repos) and as the 20 dead role defaults. So the gate is APPENDED here, by the
# hook that already reads pipeline.json, rather than requested of an agent.
#
# It is appended rather than rejected-back-to-the-planner on purpose: a
# rejection needs a second round trip and can be argued with; an append cannot.
#
# SAFETY
# ------
# * Only runs at current_phase_index 0 with zero completions (guarded above),
#   so an in-flight pipeline is never retro-gated into a stall.
# * `pipeline_content_sig` is sha256 over `id + ":" + name` per phase, so
#   editing gate_agents does NOT invalidate completions. Verified against the
#   sig expression earlier in this same file — do not widen that sig without
#   revisiting this.
# * Idempotent: only appends where claim-check is not already last.
# * claim-check is appended LAST because the mechanism question is only
#   answerable once the phase's other gates have established that the work is
#   actually done. It needs a shell, so phase-gate.sh must also grant it the
#   Bash unlock nonce — see phase-gate.sh.SHELL_GATES.patch. Without that patch
#   this hook installs a gate that cannot run.
MECH_GATE="claim-check"
# GATE_REQUIRED (optional, set by the user in settings.json "env"): gate agents
# every phase must have, space-separated, e.g. "karen validator". Missing ones
# are put back the same way claim-check is. Without it a session could rewrite
# its own plan in phase 1 down to claim-check alone and pay nothing for it.
REQ_JSON=$(jq -n -c --arg r "${GATE_REQUIRED:-}" '$r | split(" ") | map(select(length > 0))' 2>/dev/null || echo '[]')
[ -n "$REQ_JSON" ] || REQ_JSON='[]'
# FINAL REGRESSION. Gates judge one phase, and the test gate runs scoped to what
# that phase touched. Nothing re-tests earlier phases, so a late change can break
# early work unseen. The LAST phase therefore carries the test gate, and there it
# runs the whole suite (test-runner.md; phase-gate.sh checks the verdict says so).
# GATE_FINAL_REGRESSION:
#   auto (default)  when any phase of the plan lists test-runner, the last phase
#                   must list it too. A plan with no test gate anywhere (a project
#                   without tests) is left alone.
#   required        the last phase always lists it
#   off             no rule
FINAL_GATE=""
case "${GATE_FINAL_REGRESSION:-auto}" in
  off) ;;
  required) FINAL_GATE="test-runner" ;;
  *) if jq -e '[.phases[].gate_agents[]?] | index("test-runner") != null' "$PIPELINE_FILE" >/dev/null 2>&1; then FINAL_GATE="test-runner"; fi ;;
esac
# shellcheck disable=SC2016
WANT_DEF='def want($i; $n): $req + (if $final != "" and $i == ($n - 1) then [$final] else [] end);'
NEEDS_MECH=$(jq -r --arg g "$MECH_GATE" --arg final "$FINAL_GATE" --argjson req "$REQ_JSON" \
  "$WANT_DEF"' (.phases | length) as $n | [.phases | to_entries[] | select(((.value.gate_agents | last) != $g) or ((want(.key; $n) - .value.gate_agents) | length > 0))] | length' "$PIPELINE_FILE" 2>/dev/null || echo "0")
FINAL_ADDED=$(jq -r --arg final "$FINAL_GATE" 'if $final != "" and ((.phases[-1].gate_agents // []) | index($final) | not) then .phases[-1].id else "" end' "$PIPELINE_FILE" 2>/dev/null || echo "")
MECH_NOTE=""
if [ "$NEEDS_MECH" != "0" ] && [ "$NEEDS_MECH" != "null" ]; then
  # Temp file beside the target so the final rename stays on one filesystem.
  TMP_PL="${PIPELINE_FILE}.tmp.$$"; : > "$TMP_PL" 2>/dev/null || TMP_PL=""
  if [ -n "$TMP_PL" ]; then
    if jq --arg g "$MECH_GATE" --arg final "$FINAL_GATE" --argjson req "$REQ_JSON" \
        "$WANT_DEF"' (.phases | length) as $n | .phases |= (to_entries | map(.key as $i | .value | .gate_agents |= (. as $cur | (($cur - [$g]) + ((want($i; $n) - $cur) - [$g]) + [$g]))))' \
        "$PIPELINE_FILE" > "$TMP_PL" 2>/dev/null \
       && [ -s "$TMP_PL" ] \
       && jq -e '.phases | length > 0' "$TMP_PL" >/dev/null 2>&1; then
      # The gate lists just changed, so the version-2 signature in the ledger
      # is refreshed in the same locked step; otherwise the next run would read
      # this hook's own edit as a change of plan.
      _vlock_acquire
      mv -f "$TMP_PL" "$PIPELINE_FILE"
      _NS2=$(pl_plan_sig2 "$PIPELINE_FILE") || _NS2=""
      chmod +w "$STATE_FILE" 2>/dev/null || true
      jq --arg s "$_NS2" '.pipeline_content_sig2 = $s' "$STATE_FILE" > "$STATE_FILE.tmp.$$" 2>/dev/null && mv -f "$STATE_FILE.tmp.$$" "$STATE_FILE"
      rm -f "$STATE_FILE.tmp.$$" 2>/dev/null; chmod -w "$STATE_FILE" 2>/dev/null || true
      _vlock_release
      pl_log "$_BASE" validate-pipeline mechanism-gate-appended "gate=${MECH_GATE}" "phases=${NEEDS_MECH}" "required=${GATE_REQUIRED:-}" "final_regression_added_to=${FINAL_ADDED}"
      MECH_NOTE=" ${MECH_GATE} appended as the final gate${GATE_REQUIRED:+ (and required gates ${GATE_REQUIRED} restored)} in ${NEEDS_MECH} phase(s): every human-readable claim the phase makes must name the mechanism that fails when it stops being true."
    fi
    rm -f "$TMP_PL" 2>/dev/null || true
  fi
fi

PHASE_COUNT=$(jq '.phases | length' "$PIPELINE_FILE")
PHASE_NAMES=$(jq -r '[.phases[].name] | join(" -> ")' "$PIPELINE_FILE")
TASK=$(jq -r '.task // "unspecified"' "$PIPELINE_FILE")
echo "{\"continue\": false, \"systemMessage\": \"Pipeline validated: ${PHASE_COUNT} phases. Sequence:
${PHASE_NAMES}.${MECH_NOTE} Begin Phase 1.\"}"
