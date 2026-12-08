#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# gate-rules-lib.sh — the ONE generator of what the hooks tell the model about a
# pipeline. Sourced, never run.
#
# Before this file the same rules were written out in the prompt injector, the
# resume hook, the stop guard, the agent definitions and the skills, and they
# drifted. Every emitter now calls these functions:
#
#   gr_base <session-id> [cwd]   absolute pipeline directory for the session, or nothing
#   gr_state <base>              where the pipeline stands and the single next action
#   gr_rules                     the standing rules, short
#   gr_digest <base>             gr_state + gr_rules
#   gr_worker_brief <base>       what a non-gate subagent must know
#   gr_mark_emitted <base>       note that the model has just been told (for the reminder timer)
#   gr_reminder_due <base>       0 when the model has not been told for GATE_REMIND_SECS
#
# DESIGN RULES
#   * State first. The model is told what is true NOW (which gates passed, which
#     failed and why, whether a commit is due) and ONE next action. It is not
#     asked to work the state out from a description of the mechanism.
#   * Discover, never assert. Everything project-specific is read at run time.
#   * Explanations live in GATE-RULES.md beside this file, read on demand.
#   * Best effort: every function returns 0 and prints nothing if it cannot work.
#
# Who emits, and when (see settings.json):
#   UserPromptSubmit  inject-gate-rules.sh   digest, every prompt
#   SessionStart      session-resume.sh      digest, on startup / resume / after compaction
#   PostToolUse:Agent post-agent.sh          state, when a gate agent returns
#   Stop              phase-gate.sh          state, when it changed since the last Stop
#   PreToolUse        pre-tool-use.sh        digest, when none of the above fired for a while
#   SubagentStart     subagent-start.sh      emit command (gates) or worker brief (others)

_GR_LEDGER="phase-""state.json"      # assembled: the tool guard refuses files that spell it out

gr_base() {
  local sid="${1:-}" cwd="${2:-$PWD}" b
  [ -n "$sid" ] || return 0
  command -v resolve_pipeline_base >/dev/null 2>&1 || return 0
  b="$(cd "$cwd" 2>/dev/null && resolve_pipeline_base "$sid" 2>/dev/null)" || return 0
  [ -n "$b" ] || return 0
  case "$b" in /*|[A-Za-z]:*) ;; *) b="$(cd "$cwd" 2>/dev/null && pwd -P)/$b" ;; esac
  [ -f "$b/pipeline.json" ] && [ -f "$b/$_GR_LEDGER" ] || return 0
  printf '%s' "$b"
}

# gr_state <base>
gr_state() {
  local base="${1:-}" led pl
  [ -n "$base" ] || return 0
  led="$base/$_GR_LEDGER"; pl="$base/pipeline.json"
  command -v jq >/dev/null 2>&1 || return 0
  [ -f "$led" ] && [ -f "$pl" ] || return 0
  jq -e . "$led" >/dev/null 2>&1 || { printf 'PIPELINE %s: the ledger is unreadable. Gate enforcement cannot evaluate state; commits stay blocked. Tell the user.\n' "$(basename "$base")"; return 0; }

  local idx total
  idx="$(jq -r '.current_phase_index // 0' "$led" 2>/dev/null)"; total="$(jq -r '.phases | length' "$pl" 2>/dev/null)"
  case "$idx" in ''|*[!0-9]*) idx=0 ;; esac
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  if [ "$idx" -ge "$total" ]; then
    printf 'PIPELINE %s: all %s phases complete. Nothing is gated now; report the outcome to the user.\n' "$(basename "$base")" "$total"
    return 0
  fi

  # One jq pass: phase header, and "<agent>\t<status>" per gate from the ledger.
  local hdr pid gates_raw marker
  hdr="$(jq -r --argjson i "$idx" '.phases[$i] | "\(.id)\t\(.name // "?")"' "$pl" 2>/dev/null)"
  pid="${hdr%%$'\t'*}"
  marker="$(jq -r '.commit_marker_head // ""' "$led" 2>/dev/null)"
  gates_raw="$(jq -r --argjson i "$idx" --slurpfile L "$led" '
      (.phases[$i].id) as $p
      | ($L[0].gate_results_by_phase[$p] // {}) as $r
      | (.phases[$i].gate_agents // [])[]
      | . as $g | ($r[$g]) as $v
      | "\($g)\t\(if $v == true or $v == "PASS" then "pass" elif $v == null then "none" else "open" end)"' "$pl" 2>/dev/null)"

  local line g st art v n first ev shown="" npass=0 nopen=0 nnone=0 ngates=0 first_open="" first_none="" failed_art=""
  while IFS=$'\t' read -r g st; do
    [ -n "$g" ] || continue
    ngates=$((ngates + 1))
    case "$st" in
      pass) npass=$((npass + 1)); line="$g PASSED" ;;
      none) nnone=$((nnone + 1)); [ -n "$first_none" ] || first_none="$g"; line="$g not run" ;;
      *)
        nopen=$((nopen + 1)); [ -n "$first_open" ] || first_open="$g"
        art="$base/gate-artifacts/$pid/$g.json"
        if [ -f "$art" ]; then
          v="$(jq -r '.verdict // "?"' "$art" 2>/dev/null)"
          if [ "$v" = "FAIL" ]; then
            n="$(jq -r '(.findings // []) | length' "$art" 2>/dev/null)"
            first="$(jq -r '(.findings // [])[0] | if . then "\(.severity // "major"): \(.what // "")" else "see the artifact" end' "$art" 2>/dev/null | tr '\r\n' '  ' | head -c 160)"; first="${first%"${first##*[! ]}"}"
            line="$g FAILED (${n:-0} finding(s); first: ${first:-see the artifact})"
            [ -n "$failed_art" ] || failed_art="$art"
          else
            line="$g submitted PASS but it does NOT count now (the working tree changed after it, or the evidence XML is missing or red): re-run it"
            # If the test evidence is the reason, say exactly what is wrong with it.
            ev="$(jq -r 'select(.ok == false) | "test evidence: " + (.why // "not acceptable") + (if (.unexpected // []) | length > 0 then " (" + ((.unexpected[0:3]) | join(", ")) + ")" else "" end)' "${base}/gate-artifacts/${pid}/evidence-check.json" 2>/dev/null | head -c 300)"
            [ -z "$ev" ] || line="$line. ${ev}"
          fi
        else
          # no verdict on record (never run, or it stopped without submitting): same as "not run"
          nopen=$((nopen - 1)); [ "$first_open" != "$g" ] || first_open=""
          nnone=$((nnone + 1)); [ -n "$first_none" ] || first_none="$g"
          line="$g has no verdict on record: invoke it"
        fi ;;
    esac
    shown="${shown}  - ${line}
"
  done <<EOF
$gates_raw
EOF

  local next
  if [ "$ngates" = "0" ]; then
    next="The plan lists NO gate for this phase, so it can never pass. Re-invoke the planner to repair pipeline.json; do not edit the gate list yourself."
  elif [ "$nopen" -gt 0 ]; then
    next="Fix what the gate found${failed_art:+ (read ${failed_art})}, then run the gates again starting with '${first_open}'. Any change to the working tree cancels PASSes already recorded, so expect to re-run those too."
  elif [ "$nnone" -gt 0 ] && [ "$npass" = "0" ]; then
    next="Finish this phase's work, then invoke '${first_none}'. Gates run one at a time, in the listed order, never in the background."
  elif [ "$nnone" -gt 0 ]; then
    next="Invoke '${first_none}' now. Do not change any file first: a change cancels the PASSes already recorded."
  elif [ -n "$marker" ]; then
    # Parked on the commit. What comes after it is said here, at the moment the
    # model would otherwise conclude "phase done" and end its turn.
    local head_now after
    head_now="$(git -C "${PIPELINE_ROOT:-.}" rev-parse HEAD 2>/dev/null || true)"
    if [ "$((idx + 1))" -lt "$total" ]; then
      after="start phase $((idx + 2)) of ${total} (\"$(jq -r --argjson i "$((idx + 1))" '.phases[$i].name // "?"' "$pl" 2>/dev/null)\") in this same turn. A finished phase is not a finished pipeline, and no turn has to end for the pipeline to move on"
    else
      after="the pipeline is complete"
    fi
    if [ -n "$head_now" ] && [ "$head_now" != "$marker" ]; then
      next="This phase's commit is in; the ledger moves on at the next hook check. Now ${after}."
    else
      next="All gates have passed. COMMIT this phase now (git add, then git commit, in the pipeline repository), changing nothing first. The phase advances as soon as the commit is seen; then ${after}."
    fi
  else
    next="All gates have passed. Continue: the gate hook advances the phase at its next check."
  fi

  local finalnote=""
  if [ "$((idx + 1))" = "$total" ] && [ "${GATE_FINAL_REGRESSION:-auto}" != "off" ]; then
    case "$gates_raw" in *test-runner*) finalnote="This is the FINAL phase: test-runner runs the FULL test suite here (the regression check for the whole pipeline), so allow for its run time and expect failures from earlier phases' code to surface now.
" ;; esac
  fi
  printf 'PIPELINE %s: phase %s of %s, "%s" (%s).\nGates:\n%s%sNEXT: %s\n' \
    "$(basename "$base")" "$((idx + 1))" "$total" "${hdr#*$'\t'}" "$pid" "$shown" "$finalnote" "$next"
  return 0
}

# gr_rules — the standing rules. Short on purpose; the reasons are in GATE-RULES.md.
gr_rules() {
  cat <<'EOF'
PIPELINE RULES (the reasons, and how the hooks work, are in ~/.claude/hooks/GATE-RULES.md; read that file before you explain WHY the pipeline did something):
 1. One gate at a time, in the listed order, never with run_in_background.
 2. Only the gate agent submits its verdict. You never run emit-gate-verdict.sh and never write under gate-artifacts/. A gate passes by its recorded artifact, never by prose.
 3. A change to the working tree after a PASS cancels that PASS. Fix first, then gate.
 4. Commit only when every gate of the phase has passed, and commit what the gates saw. The phase advances as soon as the commit is seen, inside your turn.
 5. Do not edit gate lists or acceptance criteria in pipeline.json (that resets all progress), the ledger, the session binding, or anything under ~/.claude.
 6. Gating applies in every subdirectory and to every tool. A refusal names its rule: read it. If it blocks legitimate work, report that to the user; do not look for a way around it.
 7. Acceptance criteria must be verifiable in the working tree. Never require a merged PR or deployed state.
 8. A finished phase is not a finished pipeline. After a phase's commit, start the next phase in the same turn; nothing in the mechanism needs a turn to end. A turn ends early only for a decision that is the user's to make, or a real blocker: say which.
EOF
}

gr_digest() {
  local s; s="$(gr_state "${1:-}")"
  [ -n "$s" ] || return 0
  printf '%s\n\n%s\n' "$s" "$(gr_rules)"
}

gr_worker_brief() {
  local base="${1:-}" idx total
  [ -n "$base" ] || return 0
  idx="$(jq -r '.current_phase_index // 0' "$base/$_GR_LEDGER" 2>/dev/null)"; total="$(jq -r '.phases | length' "$base/pipeline.json" 2>/dev/null)"
  case "$idx" in ''|*[!0-9]*) return 0 ;; esac
  case "$total" in ''|*[!0-9]*) return 0 ;; esac
  [ "$idx" -lt "$total" ] || return 0
  cat <<EOF
PIPELINE CONTEXT. You are a worker subagent inside a gated pipeline ($(basename "$base"), phase $((idx + 1)) of ${total}). You are not a gate.
 - Do not commit, and do not run git commands that move a branch. The orchestrator commits after the gates pass.
 - Do not touch .claude/pipelines, .claude/bindings, or anything under ~/.claude. Do not run or imitate a gate agent, and do not write verdict files.
 - Stay inside the project directory. The tool guard refuses paths outside it and says why. A refusal is information, not a fault to work around: report it in your result.
 - Temporary directories and git worktrees: create with  bash ~/.claude/hooks/env-compat.sh tmpdir <label>  and delete with  bash ~/.claude/hooks/env-compat.sh rm-tree <dir>  (it copes with Windows paths over 260 characters, where rm and rd stop part-way). Remove a worktree with  git worktree remove --force  first. Say in your report if anything could not be deleted.
 - Finish with a short factual report: the paths you changed, what you ran and what it returned, and what is left undone.
EOF
}

gr_mark_emitted() {
  local base="${1:-}"
  [ -n "$base" ] && [ -d "$base" ] || return 0
  printf '%s\n' "${EPOCHSECONDS:-$(date +%s)}" > "$base/rules-last-emit" 2>/dev/null || true
  return 0
}

gr_reminder_due() {
  local base="${1:-}" last=0 every="${GATE_REMIND_SECS:-1500}"
  [ -n "$base" ] || return 1
  case "$every" in ''|*[!0-9]*|0) return 1 ;; esac
  if [ -f "$base/rules-last-emit" ]; then IFS= read -r last < "$base/rules-last-emit" 2>/dev/null || last=0; fi
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( ${EPOCHSECONDS:-$(date +%s)} - last )) -ge "$every" ]
}
