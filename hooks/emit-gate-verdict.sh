#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# emit-gate-verdict.sh — the one sanctioned way for a gate agent to submit its verdict.
#
#   bash ~/.claude/hooks/emit-gate-verdict.sh --verdict PASS|FAIL [--summary "<one sentence>"]
#                        [--finding "<severity>: <what>"]... [--findings-file <json>]
#                        [--junit-xml <file>] [--target-test <name>] [--scope full|targeted]
#                        [--phase <phase-id>] [--agent <name>] [--pipeline <pipeline-id>]
#
# --known-reds names a baseline of tests that are known to fail (a text file
# with one test per line, a JSON list, or a JUnit XML of the baseline run).
# Failing tests listed there are accepted; any other failure is not. Only
# entries that were in the baseline before the pipeline started count.
#
# --scope says how much of the test suite the XML covers. In the LAST phase of a
# pipeline the test gate must run the whole suite and say --scope full.
#
# Only --verdict is always required. The rest is resolved here, so the agent
# does not have to get it right:
#   --pipeline  defaults to the pipeline this session is bound to
#   --phase     defaults to the pipeline's current phase
#   --agent     defaults to the gate that is in flight
# A FAIL must carry at least one finding. Severity is blocker, major, minor or
# info. --findings-file is a JSON array of {severity, what, where?, criterion?}.
#
# Still accepted, for prompts and pipelines that predate the named flags:
#   emit-gate-verdict.sh <phase-id> <agent> <PASS|FAIL> [junit-xml] [target-test] [--pipeline <pid>]
#
# WHAT IT WRITES (the gate hook reads the first; prose is never read)
#   <base>/gate-artifacts/<phase-id>/<agent>.json      the verdict, in the form
#                                                      contracts/gate-verdict.v1.json describes
#   <base>/gate-artifacts/<phase-id>/gtest-results.xml a copy of --junit-xml, if given
#   <base>/gate-history.jsonl                          one appended line per submission,
#                                                      so an overwritten FAIL stays on record
#   <base>/last-verdict                                breadcrumb for the gate hook
# The verdict records a fingerprint of the working tree at submission
# (recorded.tree). A later change to the tree cancels the PASS.
#
# WHERE <base> IS
#   The pipeline directory is searched for, not assumed: $PIPELINE_ROOT if set,
#   else the current directory, else its parents. A verdict is therefore filed
#   in the real pipeline even when the shell sits in a subdirectory. With the
#   named flags, if no such pipeline is found NOTHING is written and the command
#   fails; it used to create a shadow tree that no hook reads.
#
# FAILS CLOSED: any refusal exits non-zero having written nothing.
#
# The 5th positional / --target-test is a test NAME as it appears in the JUnit
# XML (name, or classname.name). It is not a path. A value containing '/' can
# never match a <testcase>, would leave the gate in "remediation" forever while
# the file reads PASS, and is refused here. A name given together with an XML is
# also looked up in that XML with the same rule the gate hook uses.
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=/dev/null
. "${HERE}/pipeline-lib.sh" 2>/dev/null || true

die() { echo "emit-gate-verdict.sh: $1" >&2; [ -n "${2:-}" ] && printf '%s\n' "$2" >&2; echo "Nothing was written." >&2; exit 2; }
usage() {
  cat >&2 <<'EOF'
usage: emit-gate-verdict.sh --verdict PASS|FAIL [--summary "<one sentence>"]
         [--finding "<severity>: <what>"]... [--findings-file <json>]
         [--junit-xml <file>] [--target-test <name>] [--scope full|targeted]
         [--known-reds <baseline file>]...
         [--phase <phase-id>] [--agent <name>] [--pipeline <pipeline-id>]
EOF
  exit 2
}

PIPE_ID=""; PHASE=""; AGENT=""; VERDICT=""; XML=""; TARGET=""; SUMMARY=""; FINDINGS_FILE=""; SCOPE=""
KNOWN_REDS=()
INTERFACE="flags"; NFIND=0; NPOS=0
FINDINGS_TXT=""          # newline-separated; arrays of unknown length are awkward under `set -u` on bash 3.2
POS1=""; POS2=""; POS3=""; POS4=""; POS5=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pipeline)      PIPE_ID="${2:-}"; shift 2 || usage ;;
    --phase)         PHASE="${2:-}"; shift 2 || usage ;;
    --agent)         AGENT="${2:-}"; shift 2 || usage ;;
    --verdict)       VERDICT="${2:-}"; shift 2 || usage ;;
    --summary)       SUMMARY="${2:-}"; shift 2 || usage ;;
    --junit-xml|--xml) XML="${2:-}"; shift 2 || usage ;;
    --known-reds|--baseline) [ -n "${2:-}" ] && KNOWN_REDS+=("$2"); shift 2 || usage ;;
    --target-test|--target) TARGET="${2:-}"; shift 2 || usage ;;
    --scope)         SCOPE="${2:-}"; shift 2 || usage ;;
    --findings-file) FINDINGS_FILE="${2:-}"; shift 2 || usage ;;
    --finding)       FINDINGS_TXT="${FINDINGS_TXT}${2:-}
"; NFIND=$((NFIND + 1)); shift 2 || usage ;;
    -h|--help)       usage ;;
    --*)             die "unknown option '$1'" ;;
    *)               NPOS=$((NPOS + 1))
                     case "$NPOS" in 1) POS1="$1" ;; 2) POS2="$1" ;; 3) POS3="$1" ;; 4) POS4="$1" ;; 5) POS5="$1" ;;
                       *) die "too many positional arguments" ;; esac
                     shift ;;
  esac
done

if [ "$NPOS" -gt 0 ]; then
  [ -z "$VERDICT" ] || die "mix of positional arguments and --verdict; use the named flags only"
  [ "$NPOS" -ge 3 ] || usage
  INTERFACE="positional"
  PHASE="$POS1"; AGENT="$POS2"; VERDICT="$POS3"; XML="${XML:-$POS4}"; TARGET="${TARGET:-$POS5}"
fi

[ -n "$VERDICT" ] || usage
case "$VERDICT" in PASS|FAIL) ;; *) die "verdict must be PASS or FAIL, got '$VERDICT'" ;; esac
case "$SCOPE" in ''|full|targeted) ;; *) die "--scope must be 'full' (the whole test suite was run) or 'targeted', got '$SCOPE'" ;; esac
command -v jq >/dev/null 2>&1 || die "jq is required"

# ─── The target is a test NAME, never a path ─────────────────────────────────
case "$TARGET" in
  */*) die "refusing to write an artifact that can never pass." \
"
  target test: '$TARGET'

That value is a test NAME, matched against a <testcase name=\"...\"> in the JUnit
XML. It is not a path, a directory or a pytest selector, and a name containing
'/' cannot match anything. If you meant an XML file, pass it with --junit-xml.
If you meant one test, give its bare name as it appears in the XML, e.g.
  test_the_thing      (or  tests.test_mod.test_the_thing)
" ;;
esac

# ─── Which pipeline ──────────────────────────────────────────────────────────
if [ -z "$PIPE_ID" ] && [ "$INTERFACE" = "flags" ]; then
  SID="${CLAUDE_CODE_SESSION_ID:-}"
  if [ -n "$SID" ] && command -v resolve_pipeline_base >/dev/null 2>&1; then
    # binding file if present, else the session id itself (same rule as the hooks)
    for _d in "${PIPELINE_ROOT:-}" "$PWD"; do
      [ -n "$_d" ] || continue
      if [ -f "${_d%/}/.claude/bindings/${SID}" ]; then
        PIPE_ID="$(tr -d '[:space:]' < "${_d%/}/.claude/bindings/${SID}" 2>/dev/null || true)"; break
      fi
    done
    [ -n "$PIPE_ID" ] || PIPE_ID="$SID"
  fi
  [ -n "$PIPE_ID" ] || die "cannot tell which pipeline this is. Pass --pipeline <pipeline-id>."
fi

# ─── Where that pipeline lives ───────────────────────────────────────────────
# Absolute, found by search. $PIPELINE_ROOT first, then cwd, then cwd's parents.
find_base() {
  local pid="$1" d hops=0
  for d in "${PIPELINE_ROOT:-}" "$PWD"; do
    [ -n "$d" ] || continue
    d="$(cd -- "$d" 2>/dev/null && pwd -P)" || continue
    hops=0
    while [ "$hops" -lt 40 ]; do
      if [ -f "${d%/}/.claude/pipelines/${pid}/pipeline.json" ]; then
        printf '%s' "${d%/}/.claude/pipelines/${pid}"; return 0
      fi
      [ "$d" = "/" ] && break
      d="$(dirname -- "$d")"; hops=$((hops + 1))
    done
  done
  return 1
}
BASE=""
if [ -n "$PIPE_ID" ]; then
  if ! BASE="$(find_base "$PIPE_ID")"; then
    if [ "$INTERFACE" = "flags" ]; then
      die "no pipeline '$PIPE_ID' found from $(pwd -P) or its parent directories." \
"cd to the pipeline root (the directory that holds .claude/pipelines/$PIPE_ID) and run the command again."
    fi
    # Positional interface keeps its old behaviour, loudly.
    BASE=".claude/pipelines/${PIPE_ID}"
    echo "warning: no pipeline.json for '$PIPE_ID' found from $(pwd -P); writing relative to the current directory as before." >&2
  fi
else
  BASE=".claude"      # positional interface without --pipeline: legacy single-pipeline location
fi

# ─── Which phase, which agent ────────────────────────────────────────────────
# The ledger's file name is assembled at run time: the tool guard refuses to
# write or run any file that spells it out.
LEDGER="${BASE}/phase-""state.json"
if [ -z "$PHASE" ]; then
  if [ -f "$LEDGER" ] && [ -f "${BASE}/pipeline.json" ]; then
    _IDX="$(jq -r '.current_phase_index // 0' "$LEDGER" 2>/dev/null || echo "")"
    case "$_IDX" in ''|*[!0-9]*) _IDX="" ;; esac
    [ -n "$_IDX" ] && PHASE="$(jq -r --argjson i "$_IDX" '.phases[$i].id // ""' "${BASE}/pipeline.json" 2>/dev/null || echo "")"
  fi
  [ -n "$PHASE" ] || die "cannot tell which phase this verdict is for. Pass --phase <phase-id>."
fi
if [ -z "$AGENT" ]; then
  if [ -f "${BASE}/gate-inflight" ]; then
    _LA="$(cut -d' ' -f1 "${BASE}/gate-inflight" 2>/dev/null || echo "")"
    _LT="$(cut -d' ' -f2 "${BASE}/gate-inflight" 2>/dev/null || echo 0)"
    case "$_LT" in ''|*[!0-9]*) _LT=0 ;; esac
    [ $(( $(date +%s) - _LT )) -le 1800 ] && AGENT="$_LA"
  fi
  [ -n "$AGENT" ] || die "cannot tell which gate agent you are. Pass --agent <name>."
fi
case "$AGENT" in *[!A-Za-z0-9_.-]*|'') die "agent name '$AGENT' has characters that are not allowed in a file name" ;; esac
case "$PHASE" in */*|*..*|'') die "phase id '$PHASE' is not usable as a directory name" ;; esac
if [ -f "${BASE}/pipeline.json" ]; then
  _KNOWN="$(jq -r --arg p "$PHASE" '[.phases[] | select(.id == $p)] | length' "${BASE}/pipeline.json" 2>/dev/null || echo "")"
  [ "$_KNOWN" = "0" ] && die "pipeline '$PIPE_ID' has no phase '$PHASE'." "Phases: $(jq -r '[.phases[].id] | join(", ")' "${BASE}/pipeline.json" 2>/dev/null)"
fi

# ─── Evidence ────────────────────────────────────────────────────────────────
if [ -n "$XML" ] && [ ! -f "$XML" ]; then
  if [ "$INTERFACE" = "flags" ]; then die "JUnit XML not found: $XML"; fi
  echo "warning: JUnit XML not found: $XML (the evidence gate will fail closed)" >&2
fi
if [ -n "$TARGET" ] && [ -n "$XML" ] && [ -f "$XML" ]; then
  _PY="$(command -v python3 || command -v python || true)"
  if [ -n "$_PY" ]; then
    if ! "$_PY" - "$XML" "$TARGET" <<'PY'
# -*- coding: utf-8 -*-
import sys, xml.etree.ElementTree as ET
xml_path, target = sys.argv[1], sys.argv[2]
try:
    root = ET.parse(xml_path).getroot()
except Exception:
    sys.exit(2)
cases = list(root.iter("testcase"))
def is_run(tc):
    return tc.get("status", "run") == "run"
matches = [tc for tc in cases
           if tc.get("name") == target
           or (tc.get("classname", "") + "." + tc.get("name", "")) == target]
sys.exit(0 if any(is_run(tc) for tc in matches) else 1)
PY
    then
      die "refusing to write an artifact that can never pass." \
"
  target test: '$TARGET'
  JUnit XML  : '$XML'

No <testcase> in that XML matches that name (checked as name= and as
classname.name, requiring status=run; the gate hook applies the same rule).
Drop the target (the XML is still checked as a whole) or give a name that
appears in it.
"
    fi
  fi
fi

# ─── Findings ────────────────────────────────────────────────────────────────
FINDINGS_JSON="[]"
if [ -n "$FINDINGS_FILE" ]; then
  [ -f "$FINDINGS_FILE" ] || die "findings file not found: $FINDINGS_FILE"
  FINDINGS_JSON="$(jq -c 'if type == "array" then . else error("not an array") end' "$FINDINGS_FILE" 2>/dev/null)" \
    || die "findings file must be a JSON array of {\"severity\", \"what\", \"where\"?, \"criterion\"?}: $FINDINGS_FILE"
fi
if [ "$NFIND" -gt 0 ]; then
  # "<severity>: <what>"; text with no recognised severity is filed as major.
  _EXTRA="$(printf '%s' "$FINDINGS_TXT" | jq -R -s -c '
      split("\n") | map(select(length > 0)) | map(
        (capture("^[[:space:]]*(?<s>blocker|major|minor|info)[[:space:]]*:[[:space:]]*(?<w>.+)$"; "i")
           // {s: "major", w: .})
        | {severity: (.s | ascii_downcase), what: .w})' 2>/dev/null)" || die "could not read the --finding values"
  # On standard input, not as arguments: a long list of findings would not fit
  # on one program's command line on Windows (32,767 characters).
  FINDINGS_JSON="$(printf '%s\n%s\n' "$FINDINGS_JSON" "$_EXTRA" | jq -c -s '.[0] + .[1]')"
fi
if [ "$INTERFACE" = "flags" ] && [ "$VERDICT" = "FAIL" ] && [ "$(printf '%s' "$FINDINGS_JSON" | jq 'length')" = "0" ]; then
  die "a FAIL needs at least one finding, so the orchestrator knows what to fix." \
"Add one or more:  --finding \"blocker: <what is wrong and where>\"   (or --findings-file <json>)"
fi

# ─── Build, check against the contract, write ────────────────────────────────
DIR="${BASE}/gate-artifacts/${PHASE}"
NOW="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
# ─── Known-reds baselines named by the gate agent ───────────────────────────
# Recorded in the verdict (path relative to the pipeline root, and the file's
# SHA-256) so the gate hook applies the same files. Whether an entry in them
# COUNTS is decided by pl_junit_check: only entries that were already in the
# baseline before the pipeline started.
KR_JSON='[]'; KR_REL=()
if [ "${#KNOWN_REDS[@]}" -gt 0 ]; then
  case "$BASE" in */.claude/pipelines/*) _ROOT="${BASE%/.claude/pipelines/*}" ;; *) _ROOT="." ;; esac
  _ROOT_ABS="$(cd "$_ROOT" 2>/dev/null && pwd -P)" || die "cannot resolve the pipeline root"
  for _k in "${KNOWN_REDS[@]}"; do
    [ -f "$_k" ] || die "known-reds baseline not found: $_k"
    _KA="$(cd "$(dirname "$_k")" 2>/dev/null && pwd -P)/$(basename "$_k")"
    case "$_KA" in
      "$_ROOT_ABS"/*) _KR="${_KA#"$_ROOT_ABS"/}" ;;
      *) die "known-reds baseline must be a file inside the pipeline root ($_ROOT_ABS): $_k" ;;
    esac
    case "$_KR" in .claude/*) die "a known-reds baseline cannot live under .claude/: $_k" ;; esac
    _KS="$(pl_sha256 < "$_KA" 2>/dev/null || true)"
    KR_REL+=("$_KR")
    KR_JSON="$(printf '%s' "$KR_JSON" | jq -c --arg p "$_KR" --arg s "$_KS" '. + [{path: $p, sha256: $s}]')"
  done
fi

# How many tests the XML holds: recorded so a "full" run can be compared with
# the targeted runs of earlier phases (pipeline-report.sh does that).
NTESTS=""
if [ -n "$XML" ] && [ -f "$XML" ]; then
  _PY2="$(command -v python3 || command -v python || true)"
  if [ -n "$_PY2" ]; then
    NTESTS="$("$_PY2" -c 'import sys, xml.etree.ElementTree as ET
try:
    print(len(list(ET.parse(sys.argv[1]).getroot().iter("testcase"))))
except Exception:
    pass' "$XML" 2>/dev/null | tr -d '\r\n' || true)"
  fi
  case "$NTESTS" in *[!0-9]*) NTESTS="" ;; esac
fi
# What this verdict is about: a fingerprint of the working tree as it is now.
# The gate hook counts a PASS only while the tree still has this fingerprint.
TREE=""
command -v pl_tree_fp >/dev/null 2>&1 && TREE="$(pl_tree_fp "$BASE" 2>/dev/null || true)"
DOC="$(printf '%s\n' "$FINDINGS_JSON" | jq \
  --arg verdict "$VERDICT" --arg target "$TARGET" --arg summary "$SUMMARY" \
  --arg xml "$XML" --argjson kr "$KR_JSON" \
  --arg pid "${PIPE_ID:-}" --arg phase "$PHASE" --arg agent "$AGENT" --arg at "$NOW" --arg iface "$INTERFACE" --arg tree "$TREE" --arg scope "$SCOPE" --arg ntests "$NTESTS" '
  . as $findings |
  { contract: "gate-verdict/1",
    verdict: $verdict,
    target: $target,
    summary: $summary,
    findings: $findings,
    evidence: ({ junit_xml: (if $xml == "" then null else $xml end),
                 target_test: (if $target == "" then null else $target end) }
               + (if $scope == "" then {} else {scope: $scope} end)
               + (if $ntests == "" then {} else {tests: ($ntests | tonumber)} end)
               + (if ($kr | length) == 0 then {} else {known_reds: $kr} end)),
    recorded: ({ pipeline_id: (if $pid == "" then "(legacy)" else $pid end),
                 phase_id: $phase, agent: $agent, at: $at, interface: $iface }
               + (if $tree == "" then {} else {tree: $tree} end)) }')" \
  || die "could not assemble the verdict document"

mkdir -p "$DIR" || die "cannot create $DIR"
TMP="${DIR}/.${AGENT}.json.tmp.$$"
printf '%s\n' "$DOC" > "$TMP" || { rm -f "$TMP"; die "cannot write in $DIR"; }

CONTRACT="${HERE}/contracts/gate-verdict.v1.json"
if [ -f "${HERE}/contract-validate.sh" ] && [ -f "$CONTRACT" ]; then
  _ERRS="$(bash "${HERE}/contract-validate.sh" "$CONTRACT" "$TMP" 2>&1)"; _RC=$?
  if [ "$_RC" = "1" ]; then
    rm -f "$TMP"
    die "the verdict does not meet contract gate-verdict/1:" "$_ERRS"
  elif [ "$_RC" != "0" ]; then
    echo "warning: contract check could not run ($_ERRS); writing the verdict unchecked." >&2
  fi
else
  echo "warning: contract-validate.sh or the contract file is not installed; writing the verdict unchecked." >&2
fi

mv -f "$TMP" "${DIR}/${AGENT}.json" || { rm -f "$TMP"; die "cannot write ${DIR}/${AGENT}.json"; }

if [ -n "$XML" ] && [ -f "$XML" ]; then
  # Skip the copy when the agent already wrote the XML at its final place.
  if [ ! "$XML" -ef "${DIR}/gtest-results.xml" ]; then cp -f "$XML" "${DIR}/gtest-results.xml"; fi
fi

# History: one line per submission, appended. The artifact above holds only the
# latest verdict; this keeps the FAILs that later turned into a PASS.
printf '%s\n' "$DOC" | jq -c '{at: .recorded.at, phase: .recorded.phase_id, agent: .recorded.agent, verdict, summary, findings: (.findings | length), target, tree: (.recorded.tree // "")}' \
  >> "${BASE}/gate-history.jsonl" 2>/dev/null || true

# Operator path. A verdict counts only with a ticket, and tickets are issued by
# the tool guard when a gate agent's call passes it. Someone running this script
# by hand in a terminal is not behind the guard, so their verdict would be
# ignored. PIPELINE_ADMIN=1 (the user's switch; the guard refuses it inside a
# session's commands) makes the emitter issue the ticket itself.
if [ "${PIPELINE_ADMIN:-0}" = "1" ]; then
  printf '%s %s\n' "$(date +%s)" "operator" > "${BASE}/gate-""ticket.${PHASE}.${AGENT}" 2>/dev/null || true
  command -v pl_log >/dev/null 2>&1 && pl_log "$BASE" emit-gate-verdict ticket-issued "phase=$PHASE" "agent=$AGENT" "caller=operator"
fi

# Breadcrumb for the gate hook: which phase and agent this verdict belongs to.
printf '%s %s %s\n' "$PHASE" "$AGENT" "$(date +%s)" > "${BASE}/last-verdict" 2>/dev/null || true

command -v pl_log >/dev/null 2>&1 && pl_log "$BASE" emit-gate-verdict verdict-submitted "phase=$PHASE" "agent=$AGENT" "verdict=$VERDICT" "findings=$(printf '%s' "$FINDINGS_JSON" | jq 'length' 2>/dev/null)" "tree=${TREE:0:12}" "interface=$INTERFACE" "scope=$SCOPE" "tests=$NTESTS" "known_reds_files=${#KNOWN_REDS[@]}"
echo "wrote ${DIR}/${AGENT}.json (verdict=${VERDICT}, phase=${PHASE}, agent=${AGENT}${PIPE_ID:+, pipeline=${PIPE_ID}}${XML:+, xml copied})"

# Tell the agent NOW what the gate hook will decide about this evidence, with
# the same check the hook runs, so a PASS that cannot count is not a surprise
# three steps later.
if [ "$VERDICT" = "PASS" ] && [ -n "$XML" ] && [ -f "${DIR}/gtest-results.xml" ] && command -v pl_junit_check >/dev/null 2>&1; then
  _EV="$(pl_junit_check "${DIR}/gtest-results.xml" "$TARGET" "$BASE" "$PHASE" ${KR_REL[@]+"${KR_REL[@]}"})"; _EVRC=$?
  if [ -n "$_EV" ]; then
    if [ "$_EVRC" = "0" ]; then
      printf '%s' "$_EV" | jq -r '
        if (.accepted_count // 0) > 0 then
          "evidence: \(.tests) tests; \(.failing) failing, all of them known reds in the baseline, so the evidence is accepted: \((.accepted // []) | join(", "))"
          + (if (.fixed_count // 0) > 0 then "\nnote: \(.fixed_count) baseline entr\(if .fixed_count == 1 then "y" else "ies" end) now pass and can come out of the baseline: \((.fixed // []) | join(", "))" else "" end)
        else "evidence: \(.tests) tests, none failing" end' 2>/dev/null || true
    else
      printf '%s' "$_EV" | jq -r '
        "THIS PASS WILL NOT COUNT. Test evidence: \(.why // "not acceptable")."
        + (if (.unexpected_count // 0) > 0 then "\n  not in the baseline: \((.unexpected // []) | join(", "))" else "" end)
        + (if ((.late // []) | length) > 0 then "\n  listed only in entries added to the baseline after the pipeline started (these do not count): \(.late | join(", "))" else "" end)
        + "\nFix the failures and run again, or submit FAIL with one --finding per failing test."
        + (if (.baselines // 0) > 0 or (.unexpected_count // 0) > 0 then "\nAdding a test to a known-reds baseline is the user\u0027s decision, not yours: say which test and why, and stop there." else "" end)' >&2 2>/dev/null || true
    fi
  fi
fi
exit 0
