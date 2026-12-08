#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# gate-run.sh — run a long command (a test suite, a benchmark) so that a gate
# agent can hold it for as long as it takes (GENERIC).
#
# The problem it solves. A shell call from an agent is cut off after a fixed
# time (two minutes unless a longer timeout is given, ten minutes at most). A
# test run of 35 minutes, or of several hours, cannot be one call. Agents left
# to improvise started the run in the background and then ended their turn
# "waiting", or lost track of it.
#
# How it works.
#   start   launches the command detached from the calling shell, so it
#           survives the end of the tool call, and says how long it is expected
#           to take.
#   wait    blocks for one slice (under the tool's limit) and reports: FINISHED
#           with the exit code, or RUNNING with elapsed and expected time. The
#           agent repeats `wait` until FINISHED. There is no overall limit.
#   The gate hook refuses to let a gate agent stop while its run is going, and
#   a gate that is invoked again is told about a run that is already going.
#
# How long to expect. In this order:
#   --expect <minutes> given to `start`;
#   the longest of the last five recorded runs with the same --name
#       (<pipeline root>/.claude/run-times.tsv, written when a run finishes);
#   the plan: expected_run_minutes on the current phase of pipeline.json;
#   otherwise unknown, and `wait` says so.
# The expectation is information for the agent, never a limit: a run that is
# over its expected time but still alive is waited for. `wait` suggests giving
# up only when a run is well over its expected time AND has printed nothing for
# a long while.
#
#   gate-run.sh start [--name <label>] [--expect <minutes>] [--again]
#                     [--pipeline <id>] [--phase <phase-id>]
#                     ( -- <command> [args...] | --sh '<shell command line>' )
#   gate-run.sh wait   <run-id> [--for <seconds>]
#   gate-run.sh status [<run-id>]
#   gate-run.sh tail   <run-id> [<lines>]
#   gate-run.sh cancel <run-id>
#
# `wait` slices: --for, else $GATE_WAIT_SLICE, else 15 s less than
# $BASH_DEFAULT_TIMEOUT_MS when that is set, else 100 s (safe under the default
# two-minute limit). With the Bash tool's timeout set to 600000, use --for 570.
#
# Exit codes: 0 for every report (FINISHED, RUNNING, DIED are words in the
# output, not exit codes), 2 for a usage or set-up error.
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || exit 2
SELF="$HERE/gate-run.sh"
# shellcheck source=/dev/null
. "$HERE/pipeline-lib.sh" 2>/dev/null || { echo "gate-run.sh: pipeline-lib.sh is missing" >&2; exit 2; }

die() { echo "gate-run.sh: $*" >&2; exit 2; }
now() { date +%s; }

# ── internal: the detached process ───────────────────────────────────────────
# gate-run.sh __exec <run dir> <mode: argv|sh> <command...>
if [ "${1:-}" = "__exec" ]; then
  RD="$2"; MODE="$3"; shift 3
  trap '' HUP
  printf '%s\n' "$$" > "$RD/pid"
  if [ "$MODE" = "sh" ]; then bash -c "$1" > "$RD/out.log" 2>&1 < /dev/null
  else "$@" > "$RD/out.log" 2>&1 < /dev/null; fi
  rc=$?
  date +%s > "$RD/end"
  printf '%s\n' "$rc" > "$RD/rc.tmp" && mv -f "$RD/rc.tmp" "$RD/rc"
  exit 0
fi

# ── where runs live ──────────────────────────────────────────────────────────
PIPE_ID=""; PHASE=""
find_ctx() {   # sets BASE (pipeline dir or ""), ROOT, RUNS
  local sid="${CLAUDE_CODE_SESSION_ID:-}" d hops=0 led idx
  BASE=""; ROOT="$PWD"
  d="$(pwd -P)"
  while [ "$hops" -lt 40 ]; do
    if [ -z "$PIPE_ID" ] && [ -n "$sid" ]; then
      if [ -f "$d/.claude/bindings/$sid" ]; then PIPE_ID="$(tr -d '[:space:]' < "$d/.claude/bindings/$sid" 2>/dev/null || true)"
      elif [ -d "$d/.claude/pipelines/$sid" ]; then PIPE_ID="$sid"; fi
    fi
    if [ -n "$PIPE_ID" ] && [ -f "$d/.claude/pipelines/$PIPE_ID/pipeline.json" ]; then
      BASE="$d/.claude/pipelines/$PIPE_ID"; ROOT="$d"; break
    fi
    [ "$d" = "/" ] && break
    d="$(dirname -- "$d")"; hops=$((hops + 1))
  done
  if [ -n "$BASE" ]; then
    if [ -z "$PHASE" ]; then
      led="$BASE/phase-""state.json"
      idx="$(jq -r '.current_phase_index // 0' "$led" 2>/dev/null || echo 0)"
      PHASE="$(jq -r --argjson i "${idx:-0}" '.phases[$i].id // .phases[-1].id // "phase"' "$BASE/pipeline.json" 2>/dev/null || echo phase)"
    fi
    RUNS="$BASE/gate-artifacts/$PHASE/work/runs"
  else
    RUNS="$PWD/.claude/runs"       # no pipeline: still usable, kept under the current directory
  fi
}
run_dir() {    # <run-id> -> directory, searching every phase of the pipeline
  local id="$1" d
  case "$id" in ''|*/*|*..*) return 1 ;; esac
  if [ -d "$RUNS/$id" ]; then printf '%s' "$RUNS/$id"; return 0; fi
  if [ -n "$BASE" ]; then
    for d in "$BASE"/gate-artifacts/*/work/runs/"$id"; do [ -d "$d" ] && { printf '%s' "$d"; return 0; }; done
  fi
  return 1
}
history_file() { printf '%s' "$ROOT/.claude/run-times.tsv"; }
expected_from_history() {   # <name> -> "<seconds>\t<count>" or nothing
  local f; f="$(history_file)"; [ -f "$f" ] || return 0
  awk -F'\t' -v n="$1" '$1 == n && $2 ~ /^[0-9]+$/ { a[++c] = $2 }
    END { if (c == 0) exit; s = (c > 5) ? c - 4 : 1; m = 0; for (i = s; i <= c; i++) if (a[i] + 0 > m) m = a[i] + 0; printf "%d\t%d\n", m, (c > 5 ? 5 : c) }' "$f" 2>/dev/null
}
record_once() {  # <run dir>: append the finished run to the history, once
  local d="$1" st en rc name
  [ -f "$d/rc" ] && [ ! -f "$d/recorded" ] || return 0
  st="$(pl_run_get "$d" start)"; en="$(cat "$d/end" 2>/dev/null || now)"; rc="$(cat "$d/rc" 2>/dev/null || echo "?")"
  name="$(pl_run_get "$d" name)"
  case "$st$en" in *[!0-9]*) return 0 ;; esac
  mkdir -p "$ROOT/.claude" 2>/dev/null || true
  printf '%s\t%s\t%s\t%s\n' "$name" "$((en - st))" "$rc" "$en" >> "$(history_file)" 2>/dev/null || true
  : > "$d/recorded" 2>/dev/null || true
}
last_lines() {   # <run dir> <n>
  tail -n "${2:-3}" "$1/out.log" 2>/dev/null | cut -c1-200 | sed 's/^/    | /'
}
expect_text() {  # <expect seconds or ""> <source>
  if [ -n "${1:-}" ]; then printf 'expected about %s (%s)' "$(pl_dur "$1")" "${2:-given}"
  else printf 'expected time unknown (no earlier run of this name is on record; give --expect <minutes> if the plan or the project states one)'; fi
}

report() {       # <run dir> -> one report, always exit 0
  local d="$1" id st en rc el ex src state quiet mt n
  id="${d##*/}"; st="$(pl_run_get "$d" start)"; ex="$(pl_run_get "$d" expect)"; src="$(pl_run_get "$d" expect_src)"
  case "$st" in ''|*[!0-9]*) st="$(now)" ;; esac
  state="$(pl_run_state "$d")"
  case "$state" in
    finished)
      record_once "$d"
      rc="$(cat "$d/rc" 2>/dev/null || echo "?")"; en="$(cat "$d/end" 2>/dev/null || now)"
      case "$en" in ''|*[!0-9]*) en="$(now)" ;; esac
      if [ "$rc" = "cancelled" ]; then echo "CANCELLED $id after $(pl_dur $((en - st))). It produced no result."; return 0; fi
      echo "FINISHED $id: exit code $rc after $(pl_dur $((en - st))); $(expect_text "$ex" "$src")."
      echo "  output: $d/out.log"
      last_lines "$d" 5
      echo "  Now read the results and submit your verdict."
      ;;
    died)
      echo "DIED $id: the process is gone and left no exit code, $(pl_dur $(( $(now) - st ))) after it started (it was killed, or the machine restarted)."
      last_lines "$d" 5
      echo "  Start the run again with the same command. If it dies again, submit FAIL with a finding that says so."
      ;;
    *)
      el=$(( $(now) - st ))
      mt="$(pl_mtime "$d/out.log" 2>/dev/null || echo 0)"; case "$mt" in ''|*[!0-9]*|0) mt="$st" ;; esac
      quiet=$(( $(now) - mt )); [ "$quiet" -ge 0 ] || quiet=0
      echo "RUNNING $id ($(pl_run_get "$d" name)): $(pl_dur "$el") so far; $(expect_text "$ex" "$src"). Output last changed $(pl_dur "$quiet") ago."
      last_lines "$d" 3
      if [ -n "$ex" ] && [ "$el" -gt $((ex * 2)) ] && [ "$quiet" -gt $(( ex / 2 > 600 ? ex / 2 : 600 )) ]; then
        echo "  This is $(( el / (ex > 0 ? ex : 1) ))x the expected time and it has printed nothing for $(pl_dur "$quiet"). Look at it: bash ~/.claude/hooks/gate-run.sh tail $id 40"
        echo "  If it is stuck, cancel it (gate-run.sh cancel $id) and submit FAIL with a finding that the run hung. If it is working, keep waiting."
      elif [ -n "$ex" ] && [ "$el" -gt "$ex" ]; then
        echo "  It is past its expected time and still running. That is not a failure: keep waiting."
      fi
      echo "  Keep waiting: bash ~/.claude/hooks/gate-run.sh wait $id --for 570   (set the Bash tool's timeout to 600000)"
      echo "  Do not end your turn, and do not start the run again."
      ;;
  esac
  return 0
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  start)
    NAME=""; EXPECT=""; AGAIN=0; MODE=""; SHCMD=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name)     NAME="${2:-}"; shift 2 || die "--name needs a value" ;;
        --expect)   EXPECT="${2:-}"; shift 2 || die "--expect needs minutes" ;;
        --again)    AGAIN=1; shift ;;
        --pipeline) PIPE_ID="${2:-}"; shift 2 || die "--pipeline needs a value" ;;
        --phase)    PHASE="${2:-}"; shift 2 || die "--phase needs a value" ;;
        --sh)       MODE=sh; SHCMD="${2:-}"; shift 2 || die "--sh needs a command line" ;;
        --)         shift; MODE=argv; break ;;
        *)          die "unknown option '$1' (the command goes after --)" ;;
      esac
    done
    [ -n "$MODE" ] || die "no command. Usage: gate-run.sh start [--name N] [--expect MIN] -- <command> [args...]"
    if [ "$MODE" = "argv" ]; then [ $# -gt 0 ] || die "no command after --"; CMDLINE="$*"
    else [ -n "$SHCMD" ] || die "--sh needs a command line"; CMDLINE="$SHCMD"; fi
    case "$EXPECT" in ''|*[!0-9]*) [ -z "$EXPECT" ] || die "--expect takes whole minutes" ;; esac
    find_ctx
    if [ -z "$NAME" ]; then
      # A stable label for "the same command": its first word and a short hash.
      _w="${CMDLINE%% *}"; _w="${_w##*/}"
      NAME="$(printf '%s' "$_w" | tr -c 'A-Za-z0-9_.-' '_' | cut -c1-24)-$(printf '%s' "$CMDLINE" | pl_sha256 | cut -c1-8)"
    fi
    NAME="$(printf '%s' "$NAME" | tr -c 'A-Za-z0-9_.-' '_' | cut -c1-48)"
    TREE="$(pl_tree_fp "$BASE" 2>/dev/null || true)"

    # Is this command already running, or already finished on this exact tree?
    if [ "$AGAIN" = 0 ]; then
      for d in "$RUNS"/*/; do
        [ -f "${d}meta" ] || continue
        d="${d%/}"
        [ "$(pl_run_get "$d" name)" = "$NAME" ] || continue
        case "$(pl_run_state "$d")" in
          running)
            echo "ALREADY RUNNING as ${d##*/}: this command was started earlier (by you, or by an earlier invocation of this gate) and is still going. It was not started again."
            report "$d"; exit 0 ;;
          finished)
            if [ -n "$TREE" ] && [ "$(pl_run_get "$d" tree)" = "$TREE" ]; then
              echo "ALREADY DONE as ${d##*/}: this command finished on exactly this working tree, so it was not run again. Use these results. (To run it anyway: add --again.)"
              report "$d"; exit 0
            fi ;;
        esac
      done
    fi

    # How long to expect.
    EX=""; SRC=""
    if [ -n "$EXPECT" ]; then EX=$((EXPECT * 60)); SRC="given with --expect"
    else
      _h="$(expected_from_history "$NAME")"
      if [ -n "$_h" ]; then EX="${_h%%$'\t'*}"; SRC="longest of the last ${_h##*$'\t'} recorded run(s)"
      elif [ -n "$BASE" ]; then
        _pm="$(jq -r --arg p "$PHASE" '.phases[] | select(.id == $p) | .expected_run_minutes // empty' "$BASE/pipeline.json" 2>/dev/null | head -n1)"
        case "$_pm" in ''|*[!0-9]*) ;; *) EX=$((_pm * 60)); SRC="from the plan" ;; esac
      fi
    fi

    mkdir -p "$RUNS" || die "cannot create $RUNS"
    n=1; while [ -e "$RUNS/r$n" ]; do n=$((n + 1)); done
    RD="$RUNS/r$n"; mkdir "$RD" || die "cannot create $RD"
    { printf 'name=%s\n' "$NAME"; printf 'start=%s\n' "$(now)"; printf 'expect=%s\n' "$EX"; printf 'expect_src=%s\n' "$SRC"
      printf 'cwd=%s\n' "$PWD"; printf 'tree=%s\n' "$TREE"; printf 'cmd=%s\n' "$(printf '%s' "$CMDLINE" | tr '\r\n' '  ')"; } > "$RD/meta"
    : > "$RD/out.log"

    # Detach: a new session where the system has setsid, otherwise nohup. Either
    # way nothing is left attached to the calling shell, so the tool call ends
    # at once and the run goes on.
    if [ "$MODE" = "sh" ]; then set -- "$SHCMD"; fi
    if command -v setsid >/dev/null 2>&1; then
      setsid bash "$SELF" __exec "$RD" "$MODE" "$@" < /dev/null > /dev/null 2>&1 &
    else
      nohup bash "$SELF" __exec "$RD" "$MODE" "$@" < /dev/null > /dev/null 2>&1 &
    fi
    disown 2>/dev/null || true
    # Give it a moment to write its pid, so the first status is not "died".
    i=0; while [ ! -f "$RD/pid" ] && [ "$i" -lt 30 ]; do sleep 0.1 2>/dev/null || sleep 1; i=$((i + 1)); done
    [ -z "$BASE" ] || pl_log "$BASE" gate-run run-started "run=r$n" "name=$NAME" "expect_s=$EX" "phase=$PHASE"
    echo "STARTED r$n ($NAME): $(expect_text "$EX" "$SRC")."
    echo "  output: $RD/out.log"
    echo "  Wait for it: bash ~/.claude/hooks/gate-run.sh wait r$n --for 570   (set the Bash tool's timeout to 600000)"
    echo "  Repeat that until it says FINISHED, however long it takes. Do not end your turn while it runs; you will not be allowed to."
    ;;

  wait)
    ID="${1:-}"; [ -n "$ID" ] || die "usage: gate-run.sh wait <run-id> [--for <seconds>]"; shift
    SLICE="${GATE_WAIT_SLICE:-}"
    while [ $# -gt 0 ]; do case "$1" in --for) SLICE="${2:-}"; shift 2 || die "--for needs seconds" ;; *) die "unknown option '$1'" ;; esac; done
    if [ -z "$SLICE" ]; then
      _dt="${BASH_DEFAULT_TIMEOUT_MS:-}"
      case "$_dt" in ''|*[!0-9]*) SLICE=100 ;; *) SLICE=$(( _dt / 1000 - 15 )); [ "$SLICE" -ge 10 ] || SLICE=10 ;; esac
    fi
    case "$SLICE" in ''|*[!0-9]*) die "--for takes whole seconds" ;; esac
    find_ctx
    RD="$(run_dir "$ID")" || die "no run '$ID' here. List them: gate-run.sh status"
    t0="$(now)"
    while [ "$(pl_run_state "$RD")" = "running" ] && [ $(( $(now) - t0 )) -lt "$SLICE" ]; do sleep 2; done
    report "$RD"
    if [ -n "$BASE" ] && [ -f "$RD/rc" ] && [ ! -f "$RD/logged" ]; then
      : > "$RD/logged" 2>/dev/null || true
      pl_log "$BASE" gate-run run-finished "run=$ID" "name=$(pl_run_get "$RD" name)" "rc=$(cat "$RD/rc" 2>/dev/null)" \
        "secs=$(( $(cat "$RD/end" 2>/dev/null || now) - $(pl_run_get "$RD" start) ))" "expect_s=$(pl_run_get "$RD" expect)"
    fi
    ;;

  status)
    find_ctx
    if [ -n "${1:-}" ]; then
      RD="$(run_dir "$1")" || die "no run '$1' here"
      report "$RD"
    else
      any=0
      for d in "$RUNS"/*/; do [ -f "${d}meta" ] || continue; any=1; report "${d%/}"; done
      [ "$any" = 1 ] || echo "no runs in $RUNS"
    fi
    ;;

  tail)
    ID="${1:-}"; [ -n "$ID" ] || die "usage: gate-run.sh tail <run-id> [<lines>]"
    find_ctx
    RD="$(run_dir "$ID")" || die "no run '$ID' here"
    tail -n "${2:-40}" "$RD/out.log" 2>/dev/null
    ;;

  cancel)
    ID="${1:-}"; [ -n "$ID" ] || die "usage: gate-run.sh cancel <run-id>"
    find_ctx
    RD="$(run_dir "$ID")" || die "no run '$ID' here"
    if [ "$(pl_run_state "$RD")" != "running" ]; then report "$RD"; exit 0; fi
    PID="$(cat "$RD/pid" 2>/dev/null || true)"
    case "$PID" in ''|*[!0-9]*) die "run $ID has no process id on record" ;; esac
    # The whole group when it has its own (setsid), then the process and its children.
    kill -TERM -- "-$PID" 2>/dev/null || true
    pkill -TERM -P "$PID" 2>/dev/null || true
    kill -TERM "$PID" 2>/dev/null || true
    i=0; while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 10 ]; do sleep 1; i=$((i + 1)); done
    kill -KILL -- "-$PID" 2>/dev/null || true; kill -KILL "$PID" 2>/dev/null || true
    [ -f "$RD/rc" ] || { date +%s > "$RD/end"; echo "cancelled" > "$RD/rc"; }
    : > "$RD/recorded"                  # a cancelled run says nothing about how long the command takes
    [ -z "$BASE" ] || pl_log "$BASE" gate-run run-cancelled "run=$ID" "name=$(pl_run_get "$RD" name)"
    echo "CANCELLED $ID."
    ;;

  ''|-h|--help|help)
    sed -n '3,45p' "$SELF" | sed 's/^# \{0,1\}//'
    ;;
  *) die "unknown command '$cmd' (start, wait, status, tail, cancel)" ;;
esac
exit 0
