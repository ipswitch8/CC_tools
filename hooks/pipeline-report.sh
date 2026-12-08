#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# pipeline-report.sh — after a pipeline has run, check that it ran the way the
# hooks intend, from the records they left behind. Read-only.
#
#   bash ~/.claude/hooks/pipeline-report.sh <pipeline-directory>
#   bash ~/.claude/hooks/pipeline-report.sh --session <session-id>     (from inside the project)
#   bash ~/.claude/hooks/pipeline-report.sh --all                      (every pipeline under ./.claude/pipelines)
#
# It reads, in the pipeline directory:
#   pipeline.json           the plan
#   the ledger              where the pipeline ended up
#   gate-artifacts/         the verdict on file for each gate
#   gate-history.jsonl      every verdict ever submitted
#   pipeline-log.jsonl      what each hook did: refusals and their rule, gate
#                           results and why, cancelled PASSes, resets, advances,
#                           what the model was told and when
#
# and prints: a summary; CHECKS, each OK / WARN / FAIL; refusals by rule; a
# per-phase table. Exit status 1 if any check FAILs, else 0.
#
# A FAIL means the records contradict each other in a way the hooks should have
# made impossible (a phase advanced with a gate not recorded, a PASS on record
# that no gate agent submitted). A WARN is something to look at (a refused
# attempt on the ledger, a reset mid-run, a gate that had to be sent back).
set -uo pipefail
command -v jq >/dev/null 2>&1 || { echo "pipeline-report.sh: jq is required" >&2; exit 2; }
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=/dev/null
. "$HERE/pipeline-lib.sh" 2>/dev/null || true
LEDGER_NAME="phase-""state.json"; TICKET="gate-""ticket"

report_one() {
  local B="${1%/}" L P LOG HIST
  L="$B/$LEDGER_NAME"; P="$B/pipeline.json"; LOG="$B/pipeline-log.jsonl"; HIST="$B/gate-history.jsonl"
  local nfail=0 nwarn=0
  ok()   { printf '  OK    %s\n' "$1"; }
  warn() { nwarn=$((nwarn + 1)); printf '  WARN  %s\n' "$1"; }
  fail() { nfail=$((nfail + 1)); printf '  FAIL  %s\n' "$1"; }

  echo "================================================================"
  echo "Pipeline: $(basename "$B")    ($B)"
  [ -f "$P" ] || { echo "  no pipeline.json here"; return 2; }
  if [ ! -f "$L" ] || ! jq -e . "$L" >/dev/null 2>&1; then echo "  FAIL  the ledger is missing or unreadable"; return 1; fi
  local idx total
  idx=$(jq -r '.current_phase_index // 0' "$L"); total=$(jq -r '.phases | length' "$P")
  echo "Task    : $(jq -r '.task // "?"' "$P" | head -c 200)"
  echo "Progress: $idx of $total phases complete$([ "$idx" -ge "$total" ] && echo '  (finished)' || echo "  (stopped in $(jq -r --argjson i "$idx" '.phases[$i].id' "$P"))")"
  local have_log=0 LOGJ="[]"
  if [ -s "$LOG" ]; then
    have_log=1
    LOGJ=$(jq -c -s '.' "$LOG" 2>/dev/null) || { LOGJ="[]"; have_log=0; echo "  WARN  pipeline-log.jsonl has unreadable lines"; }
    echo "Log     : $(printf '%s' "$LOGJ" | jq 'length') entries, $(printf '%s' "$LOGJ" | jq -r 'if length == 0 then "-" else "\(.[0].t | todate) to \(.[-1].t | todate) (\((.[-1].t - .[0].t) / 60 | floor) min)" end')"
  else
    echo "Log     : none (this pipeline ran before logging existed, or GATE_LOG=off). Checks that need the log are skipped."
  fi
  local tickets; tickets=$(jq -r '.gate_tickets // false' "$L")
  echo "Tickets : $tickets    Tree check: $(jq -r '[.. | objects | .tree? // empty] | length' "$B"/gate-artifacts/*/*.json 2>/dev/null | awk '{s+=$1} END {print (s>0) ? "verdicts carry a tree fingerprint" : "no fingerprints on file (older emitter, or the root is not a git repository)"}')"

  echo; echo "CHECKS"
  # 1. every completed phase: each listed gate has a PASS on file
  local ph g art miss=""
  while IFS= read -r ph; do
    [ -n "$ph" ] || continue
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      art="$B/gate-artifacts/$ph/$g.json"
      if [ ! -f "$art" ] || [ "$(jq -r '.verdict // ""' "$art" 2>/dev/null)" != "PASS" ]; then miss="$miss $ph/$g"; fi
    done <<EOF
$(jq -r --arg p "$ph" '.phases[] | select(.id == $p) | .gate_agents[]?' "$P")
EOF
  done <<EOF
$(jq -r '.phases_complete[]?' "$L")
EOF
  if [ -z "$miss" ]; then ok "every gate of every completed phase has a PASS verdict on file"
  else fail "completed phases with a gate that has no PASS on file:$miss"; fi

  # 2. tickets present for those verdicts
  if [ "$tickets" = "true" ]; then
    miss=""
    while IFS= read -r ph; do
      [ -n "$ph" ] || continue
      while IFS= read -r g; do
        [ -n "$g" ] || continue
        [ -f "$B/$TICKET.$ph.$g" ] || miss="$miss $ph/$g"
      done <<EOF
$(jq -r --arg p "$ph" '.phases[] | select(.id == $p) | .gate_agents[]?' "$P")
EOF
    done <<EOF
$(jq -r '.phases_complete[]?' "$L")
EOF
    if [ -z "$miss" ]; then ok "every such verdict has its ticket (it came through the emitter, past the guard)"
    else fail "verdicts counted without a ticket:$miss"; fi
  fi

  # 3. all gates of a completed phase judged the same tree
  local diff=""
  while IFS= read -r ph; do
    [ -n "$ph" ] || continue
    local n
    n=$(jq -r -s '[.[] | .recorded.tree // empty] | unique | length' "$B"/gate-artifacts/"$ph"/*.json 2>/dev/null || echo 0)
    [ "${n:-0}" -le 1 ] || diff="$diff $ph($n trees)"
  done <<EOF
$(jq -r '.phases_complete[]?' "$L")
EOF
  if [ -z "$diff" ]; then ok "within each completed phase, all gates judged the same working tree"
  else fail "phases whose gates judged different trees:$diff"; fi

  # 3b. final regression
  local lastp hasT
  lastp=$(jq -r '.phases[-1].id' "$P"); hasT=$(jq -r '[.phases[].gate_agents[]?] | index("test-runner") != null' "$P")
  if [ "$hasT" != "true" ]; then
    warn "no phase lists test-runner: nothing in this pipeline ran the project's tests"
  elif [ "$(jq -r --arg p "$lastp" '(.phases_complete // []) | index($p) != null' "$L")" = "true" ]; then
    local fa="$B/gate-artifacts/$lastp/test-runner.json" fs ft mx
    fs=$(jq -r '.evidence.scope // ""' "$fa" 2>/dev/null || echo ""); ft=$(jq -r '.evidence.tests // 0' "$fa" 2>/dev/null || echo 0)
    mx=$(jq -r -s --arg p "$lastp" '[.[] | select(.recorded.phase_id != $p) | .evidence.tests // 0] | max // 0' "$B"/gate-artifacts/*/test-runner.json 2>/dev/null || echo 0)
    if [ "$fs" = "full" ]; then ok "the last phase ($lastp) ran the full test suite: $ft tests"
    else fail "the last phase ($lastp) is complete but its test verdict does not record a full run (scope: '${fs:-none}')"; fi
    if [ "$fs" = "full" ] && [ "${ft:-0}" -lt "${mx:-0}" ]; then
      warn "the 'full' run in $lastp holds fewer tests ($ft) than a targeted run in an earlier phase ($mx): check that it really was the whole suite"
    fi
  else
    echo "  INFO  the final regression (full test suite in $lastp) has not run yet"
  fi

  # 3c. known-reds baselines: say plainly which failing tests were accepted
  local ec ph2 kn
  for ec in "$B"/gate-artifacts/*/evidence-check.json; do
    [ -f "$ec" ] || continue
    ph2="${ec%/evidence-check.json}"; ph2="${ph2##*/}"
    [ "$(jq -r '.baselines // 0' "$ec" 2>/dev/null)" != "0" ] || continue
    kn=$(jq -r '"\(.accepted_count // 0) known red(s) accepted out of \(.failing // 0) failing test(s)" + (if (.accepted_count // 0) > 0 then ": " + ((.accepted // []) | join(", ")) else "" end)' "$ec" 2>/dev/null)
    if [ "$(jq -r '.ok' "$ec" 2>/dev/null)" = "true" ]; then
      if [ "$(jq -r '.accepted_count // 0' "$ec")" != "0" ]; then warn "$ph2: $kn. These tests FAILED and were accepted because a baseline lists them"
      else ok "$ph2: a known-reds baseline applied and no test failed"; fi
    else
      echo "  INFO  $ph2: last evidence check not acceptable ($(jq -r '.why // "?"' "$ec")); $kn"
    fi
    if [ "$(jq -r '.fixed_count // 0' "$ec" 2>/dev/null)" != "0" ]; then
      echo "  INFO  $ph2: baseline entries that now pass and can be removed: $(jq -r '(.fixed // []) | join(", ")' "$ec")"
    fi
    if [ "$(jq -r '.ignored_entries // 0' "$ec" 2>/dev/null)" != "0" ]; then
      warn "$ph2: $(jq -r '.ignored_entries' "$ec") baseline entr(y/ies) were added after the pipeline started and were not counted"
    fi
  done
  if [ "$have_log" = 1 ]; then
    kn=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "baseline-accepted") | "\(.file) (\(.sha256))" ] | join(", ")')
    [ -z "$kn" ] || warn "the user accepted a baseline during the run: $kn"
  fi

  # 4. a phase with no gate
  local nog; nog=$(jq -r '[.phases[] | select((.gate_agents // []) | length == 0) | .id] | join(" ")' "$P")
  if [ -z "$nog" ]; then ok "every phase in the plan lists at least one gate"; else fail "phases with no gate in the plan: $nog"; fi

  if [ "$have_log" = "1" ]; then
    local out
    # 5. each advance was preceded by a recorded PASS for every gate of that phase
    out=$(printf '%s' "$LOGJ" | jq -r --slurpfile P "$P" '
      . as $log
      | [ to_entries[] | select(.value.ev == "phase-advanced") ] as $adv
      | [ $adv[] | . as $a
          | ($P[0].phases[] | select(.id == $a.value.phase) | .gate_agents // []) as $gates
          | [ $gates[] | . as $g
              | select( [ $log[0:$a.key][] | select((.ev == "gate-recorded" or .ev == "gate-rederived") and .phase == $a.value.phase and .agent == $g) ] | (last // {}) | ((.result // .now) != "true") )
            ] as $bad
          | select($bad | length > 0) | "\($a.value.phase): \($bad | join(","))" ] | join("; ")')
    if [ -z "$out" ]; then ok "every phase advance in the log follows a recorded PASS for each of its gates"
    else fail "phases that advanced while the log shows a gate not passed: $out"; fi

    # 5b. every phase the ledger calls complete was advanced by the gate hook
    if [ "$(printf '%s' "$LOGJ" | jq -r '[.[] | select(.ev == "ledger-reset")] | length')" != "0" ]; then
      out=$(printf '%s' "$LOGJ" | jq -r --slurpfile L "$L" '
        ([ to_entries[] | select(.value.ev == "ledger-reset") | .key ] | last) as $from
        | [ .[$from:][] | select(.ev == "phase-advanced") | .phase ] as $adv
        | [ ($L[0].phases_complete // [])[] | select(. as $p | $adv | index($p) | not) ] | join(" ")')
      if [ -z "$out" ]; then ok "every phase the ledger calls complete was advanced by the gate hook"
      else fail "phases marked complete in the ledger with no advance in the log (the ledger was changed by something else): $out"; fi
    fi

    # 6. each recorded PASS was preceded by a submission and a ticket
    out=$(printf '%s' "$LOGJ" | jq -r '
      . as $log
      | [ to_entries[] | select(.value.ev == "gate-recorded" and .value.result == "true") | . as $r
          | select( ([ $log[0:$r.key][] | select(.ev == "verdict-submitted" and .phase == $r.value.phase and .agent == $r.value.agent and .verdict == "PASS") ] | length) == 0 )
          | "\($r.value.phase)/\($r.value.agent)" ] | unique | join(" ")')
    if [ -z "$out" ]; then ok "every PASS the gate hook recorded was submitted through the emitter"
    else fail "PASSes recorded with no emitter submission in the log: $out"; fi
    if [ "$tickets" = "true" ]; then
      out=$(printf '%s' "$LOGJ" | jq -r '
        . as $log
        | [ to_entries[] | select(.value.ev == "verdict-submitted") | . as $s
            | select( ([ $log[0:$s.key][] | select(.ev == "ticket-issued" and .phase == $s.value.phase and .agent == $s.value.agent) ] | length) == 0 )
            | "\($s.value.phase)/\($s.value.agent)" ] | unique | join(" ")')
      if [ -z "$out" ]; then ok "every submission was first let through by the tool guard (a ticket was issued)"
      else warn "submissions with no ticket issued beforehand (emitter run outside a guarded tool call): $out"; fi
    fi

    # 7. who submitted
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "ticket-issued" and (.caller == "unlabelled" or .caller == "main")) | "\(.phase)/\(.agent)" ] | unique | join(" ")')
    if [ -z "$out" ]; then ok "every submission came from a labelled subagent of the matching type"
    else warn "submissions from an unlabelled caller (this Claude Code build sends no agent labels, or GATE_PROVENANCE is not 'required'): $out"; fi

    # 8. things that should not happen at all
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "guard-crash") ] | length')
    if [ "$out" = "0" ]; then ok "the tool guard never crashed"; else fail "the tool guard crashed $out time(s): $(printf '%s' "$LOGJ" | jq -r '[.[] | select(.ev == "guard-crash") | "exit \(.exit) on \(.tool)"] | unique | join(", ")')"; fi
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "phase-has-no-gates") | .phase ] | unique | join(" ")')
    [ -z "$out" ] || fail "the gate hook met a phase with no gates: $out"

    # 9. things to look at
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "ledger-reset") ] | .[1:] | map("\(.why) (was at index \(.index_was))") | join("; ")')
    if [ -z "$out" ]; then ok "progress was never reset after the pipeline started"; else warn "progress was reset mid-run: $out"; fi
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "deny" and (.rule | test("^(ledger-|unlock-|ticket-|token-in|verdict-file-write|verdict-from-orchestrator|verdict-wrong-agent|toolset-write|pipeline-state|pipeline-rebind|pipeline-record-write|nested-session|gate-shadowed|admin-switch)"))) ] | group_by(.rule) | map("\(.[0].rule) x\(length)") | join(", ")')
    if [ -z "$out" ]; then ok "no attempt on the ledger, verdicts, toolset or session binding was refused (none was made)"
    else warn "refused attempts on protected state: $out   (details: jq 'select(.ev==\"deny\")' pipeline-log.jsonl)"; fi
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "verdict-stale") ] | group_by(.phase) | map("\(.[0].phase) x\(length)") | join(", ")')
    [ -z "$out" ] || warn "PASSes cancelled because the tree changed after them: $out   (paths: jq 'select(.ev==\"verdict-stale\") | .changed' pipeline-log.jsonl)"
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "gate-sent-back") | .agent ] | group_by(.) | map("\(.[0]) x\(length)") | join(", ")')
    [ -z "$out" ] || warn "gate agents that stopped without submitting and were sent back: $out"
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "ledger-busy") ] | length')
    [ "$out" = "0" ] || warn "the gate hook found the ledger busy $out time(s) (overlapping hook runs; each is retried at the next Stop)"
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "refused" or .ev == "abandoned") | "\(.hook) \(.ev) \(.verb // "")" ] | join(", ")')
    [ -z "$out" ] || warn "pipeline-ctl events: $out"
    # the machine it ran on
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "environment-checked") ] | if length == 0 then "" else (.[0]) as $e | "checked at the start on host \($e.host // "?"): \($e.changed // "0") change(s) since the previous pipeline there" + (if ($e.what // "") != "" then " (\($e.what))" else "" end) + ", \($e.watch // "0") thing(s) to watch" + (if length > 1 then "; checked \(length) times in all" else "" end) end')
    if [ -z "$out" ]; then warn "no environment check is on record for this pipeline (it was started with an older toolset)"
    elif printf '%s' "$out" | grep -q ', 0 thing(s) to watch'; then ok "environment $out"
    else warn "environment $out; see env-doctor.txt in the pipeline directory"; fi
    # long runs
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "run-finished") ] as $r | if ($r | length) == 0 then "" else "\($r | length) run(s) through gate-run.sh; longest \(($r | map(.secs | tonumber? // 0) | max) / 60 | floor) min" + ( [ $r[] | select((.expect_s // "") != "" and ((.secs | tonumber? // 0) > ((.expect_s | tonumber? // 0) * 2))) ] | if length > 0 then "; \(length) took more than twice the expected time" else "" end) end')
    [ -z "$out" ] || echo "  INFO  long runs: $out"
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "gate-held") ] | if length == 0 then "" else "\(length) time(s) a gate tried to stop while its run was going and was sent back to wait" end')
    [ -z "$out" ] || echo "  INFO  $out"
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "run-orphaned") ] | if length == 0 then "" else "\(length) time(s) a gate returned while its run was still going (the run was handed to the next invocation)" end')
    [ -z "$out" ] || warn "$out"
    # phase boundaries: was a turn end needed to move on?
    out=$(printf '%s' "$LOGJ" | jq -r '([ .[] | select(.ev == "phase-advanced-in-turn") ] | length) as $in | ([ .[] | select(.ev == "told-model" and .event == "Stop") ] | length) as $st | ([ .[] | select(.ev == "told-model" and .event == "Stop" and (.stop_hook_active == "true")) ] | length) as $late | if ($in + $st) == 0 then "" else "\($in) phase(s) advanced straight after the commit, inside the turn; \($st) turn end(s) continued by the gate hook (\($late) of them later in an already-continued turn)" end')
    [ -z "$out" ] || echo "  INFO  phase boundaries: $out"
    # the model was kept informed
    out=$(printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "told-model") ] | if length < 2 then "" else ([range(1; length) as $i | (.[$i].t - .[$i-1].t)] | max) as $gap | "\(length) times; longest gap \(($gap / 60) | floor) min" end')
    if [ -n "$out" ]; then
      echo "  INFO  the model was told the state and rules $out"
      printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "told-model") | .event ] | group_by(.) | map("          \(.[0]): \(length)") | .[]'
    fi

    echo; echo "REFUSALS BY RULE (tool guard)"
    printf '%s' "$LOGJ" | jq -r '[ .[] | select(.ev == "deny") ] | if length == 0 then "  none" else (group_by(.rule) | sort_by(-length) | .[] | "  \(length | tostring | (" " * (4 - length)) + .)  \(.[0].rule)   e.g. \(.[0].caller): \(.[0].what | .[0:70])") end'

    echo; echo "PHASES"
    printf '%s' "$LOGJ" | jq -r --slurpfile P "$P" '
      . as $log
      | $P[0].phases[] | . as $ph
      | ([ $log[] | select(.ev == "gate-launched" and (.phase_index | tonumber) == ([$P[0].phases[].id] | index($ph.id))) ] | length) as $launched
      | ([ $log[] | select(.ev == "verdict-submitted" and .phase == $ph.id) ]) as $subs
      | ([ $log[] | select(.ev == "phase-advanced" and .phase == $ph.id) ] | first) as $adv
      | "  \($ph.id)  gates: \(($ph.gate_agents // []) | join(", "))\n      launched \($launched)x, submissions \($subs | length) (PASS \([$subs[] | select(.verdict == "PASS")] | length), FAIL \([$subs[] | select(.verdict == "FAIL")] | length))\(if $adv then ", advanced \($adv.t | todate) at HEAD \($adv.head)" else ", not advanced" end)"'
  fi
  if [ -s "$HIST" ]; then
    echo; echo "FAILS ON RECORD (gate-history.jsonl)"
    jq -r -s '[ .[] | select(.verdict == "FAIL") ] | if length == 0 then "  none" else .[] | "  \(.at)  \(.phase)/\(.agent)  \(.findings) finding(s)  \(.summary // "" | .[0:80])" end' "$HIST" 2>/dev/null || true
  fi
  echo; echo "Result: $nfail FAIL, $nwarn WARN"
  [ "$nfail" = "0" ]
}

case "${1:-}" in
  ''|-h|--help)
    sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
  --session)
    B="$(resolve_pipeline_base "${2:-}")"; report_one "$B"; exit $? ;;
  --all)
    rc=0; for d in .claude/pipelines/*/; do [ -f "$d/pipeline.json" ] || continue; report_one "$d" || rc=1; echo; done; exit $rc ;;
  *)
    report_one "$1"; exit $? ;;
esac
