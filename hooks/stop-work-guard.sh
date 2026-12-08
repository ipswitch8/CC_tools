#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# stop-work-guard-v2.sh — stop-work-guard.sh plus an independent pipeline check.
#
# PROPOSED REPLACEMENT for ~/.claude/hooks/stop-work-guard.sh. Not installed by
# this file; see hooks-proposed/README.md.
#
# WHAT v1 DOES, AND THE HOLE IN IT
# --------------------------------
# v1 blocks a Stop iff a sentinel file exists. That makes the whole mechanism
# conditional on the model having (a) armed the guard and (b) not yet disarmed
# it. Both are the model's own judgement, and on 2026-08-16 both failed: the
# guard was armed per PHASE and `done` was run at each phase boundary, so the
# three illegitimate stops met an unarmed guard and sailed through.
#
# v2 keeps v1's behaviour exactly and adds a SECOND, independent trigger that
# does not care about the sentinel at all:
#
#   BLOCK when the session's pipeline still has phases remaining,
#   regardless of whether any sentinel was ever armed.
#
# The ledger is ground truth written by phase-gate.sh. It cannot be forgotten,
# and clearing it is not something the model can do casually — pre-tool-use.sh
# hard-blocks editing it. So the check rests on state the model does not
# control, which is the property v1 lacked.
#
# WHY IT WILL NOT WEDGE A SESSION (this matters more than the feature)
# --------------------------------------------------------------------
#   1. stop_hook_active            -> allow (prevents re-entry loops)
#   2. explicit pause marker       -> allow ('work-guard.sh pause "<reason>"'),
#                                     so a user-directed hold always works
#   3. MAX_PIPELINE_BLOCKS reached -> go quiet until the phase advances
#   4. ledger unreadable/absent    -> allow. "Could not tell" must never mean
#                                     "blocked" for a hook on the Stop path.
#   5. any internal error          -> allow
#
# Valves 3 and 4 are the important ones. This hook fails OPEN on every
# uncertainty; the worst case is a stop that should have been blocked, never a
# session that cannot end.
#
# There is deliberately NO "gates outstanding -> allow" valve. An earlier draft
# had one and it would have made this whole check inert -- see the NOTE beside
# the check itself, further down, for the evidence. If you are adding a valve,
# read that NOTE first: the failure mode is a guard that passes its tests and
# does nothing in production.
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=/dev/null
. "${HERE}/pipeline-progress-lib.sh" 2>/dev/null || true

STATE_DIR="${WORK_GUARD_STATE_DIR:-${HOME}/.claude/state}"
MAX_BLOCKS="${WORK_GUARD_MAX_BLOCKS:-4}"
MAX_PIPELINE_BLOCKS="${WORK_GUARD_MAX_PIPELINE_BLOCKS:-3}"

allow() { exit 0; }
note()  { jq -nc --arg m "$1" '{systemMessage:$m}' 2>/dev/null; exit 0; }
block() { jq -nc --arg r "$1" '{decision:"block", reason:$r}' 2>/dev/null || allow; exit 0; }

payload="$(cat 2>/dev/null || true)"

# Valve 1
if printf '%s' "$payload" | jq -e '.stop_hook_active == true' >/dev/null 2>&1; then
  allow
fi

session="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null || true)"
[ -n "$session" ] || allow

payload_cwd="$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null || true)"

sentinel="${STATE_DIR}/${session}.inprogress"
counter="${STATE_DIR}/${session}.blockcount"
pcounter="${STATE_DIR}/${session}.pipelineblockcount"
pausemark="${STATE_DIR}/${session}.pipelinepause"

bump() {  # bump <counterfile> -> prints new value
  local f="$1" n=0
  [ -f "$f" ] && n="$(cat "$f" 2>/dev/null || echo 0)"
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  printf '%s' "$n" > "$f" 2>/dev/null
  printf '%s' "$n"
}

# ─────────────────────────────────────────────────────────────────────────
# Valve 2 applies to BOTH paths — an explicit user-directed hold.
#
# This check sat inside PATH B in the first version, which made `pause` a lie:
# the block message offers it as escape (d) "the user told you to hold", but a
# sentinel-armed session hit PATH A and was blocked anyway, with no way out
# except force-disarming. Found the hard way — `pause` was run, and the very
# next turn-end was still refused.
#
# A hold is a hold regardless of which path would otherwise fire.
# ─────────────────────────────────────────────────────────────────────────
[ -f "$pausemark" ] && allow

# ─────────────────────────────────────────────────────────────────────────
# PATH A — v1 behaviour, unchanged: a sentinel is armed.
# ─────────────────────────────────────────────────────────────────────────
if [ -f "$sentinel" ]; then
  owner="$(sed -n 's/^session=//p' "$sentinel" 2>/dev/null | head -n1)"
  if [ -n "$owner" ] && [ "$owner" != "$session" ]; then
    note "work-guard: sentinel at ${sentinel} is owned by session ${owner}, not ${session}. Not blocking. Check 'work-guard.sh list'."
  fi

  task="$(sed -n 's/^desc=//p' "$sentinel" 2>/dev/null | head -n1)"
  if [ -z "$task" ] && ! grep -q '^session=' "$sentinel" 2>/dev/null; then
    task="$(head -c 400 "$sentinel" 2>/dev/null)"
  fi
  [ -n "$task" ] || task="(no description recorded)"

  n="$(bump "$counter")"
  if [ "$n" -gt "$MAX_BLOCKS" ]; then
    rm -f "$sentinel" "$counter" 2>/dev/null
    note "work-guard: auto-released after ${MAX_BLOCKS} blocks; sentinel cleared (likely stale). If work IS still outstanding, re-arm: work-guard.sh begin"
  fi

  block "STOP=FAIL — you are ending the turn while multi-step work is still marked IN PROGRESS.

In progress: ${task}

A prose summary ENDS THE TURN, which IS stopping. Do not summarise mid-work.
Chain straight into the next tool call and keep going until the work is done.

Legitimate stops are ONLY:
  (a) an unauthorised destructive/irreversible action,
  (b) a genuine fork with material trade-offs,
  (c) a hard technical dead-end,
  (d) the user told you to hold — record it: work-guard.sh pause \"<reason>\"
A completed phase, gate, PR, test run, report or milestone is NOT one of them.

If the work IS genuinely finished:
    work-guard.sh done
then end the turn. (Block ${n}/${MAX_BLOCKS} — auto-releases after that.)"
fi

# ─────────────────────────────────────────────────────────────────────────
# PATH B — Fix 2. No sentinel, but the pipeline is unfinished.
# This is the case v1 could not see: the guard was disarmed at a phase
# boundary and the stop went unopposed.
# ─────────────────────────────────────────────────────────────────────────
rm -f "$counter" 2>/dev/null

# (Valve 2, the user-directed hold, is checked ABOVE — before PATH A — so it
# releases either path. It used to live here, which made it useless to a
# sentinel-armed session.)

# Need the library to say anything at all. Valve 5/6.
command -v wgp_progress >/dev/null 2>&1 || allow
command -v jq >/dev/null 2>&1 || allow

root=""
if command -v wgp_root_for_session >/dev/null 2>&1; then
  root="$(wgp_root_for_session "$session" "${payload_cwd:-$PWD}" 2>/dev/null || true)"
fi
[ -n "$root" ] || allow          # Valve 5: could not tell -> allow

wgp_has_remaining "$root" "$session" 2>/dev/null || allow   # finished -> allow

# NOTE — there is deliberately NO "gates outstanding -> allow" valve here.
#
# An earlier draft had one, on the theory that gate agents are invoked one per
# TURN so turn-ends mid-cycle are load-bearing. Two things killed it:
#
#   1. It is false. phase-gate.sh advances on SubagentStop, INSIDE the turn —
#      the injected rules say so in terms: "'I ended the turn so the phase could
#      advance' is FALSE." Invoking a gate agent does not require ending a turn.
#   2. It would have made this whole check inert. A live ledger checked while
#      writing this (backlog-2026-08-16, phase 9) already held three
#      "remediation" entries before a single gate had been invoked. Under that
#      valve the guard would have allowed every stop for the entire duration of
#      the phase — precisely the window in which the three stops happened.
#
# So a stop during the gate cycle is blocked like any other. Valve 4 (nag at
# most MAX_PIPELINE_BLOCKS times per phase) is what keeps that from wedging.

prog="$(wgp_progress "$root" "$session" 2>/dev/null || true)"
[ -n "$prog" ] || allow
idx="${prog%% *}"; rest="${prog#* }"; total="${rest%% *}"; phase="${rest#* }"

# Valve 4 — nag at most MAX_PIPELINE_BLOCKS times PER PHASE, then go quiet
# until the phase actually advances.
#
# The counter is keyed to the phase index, and is NOT deleted on release. An
# earlier draft reset it, which produced block→block→block→release→block…
# forever: technically "auto-releasing" while making it impossible to end a
# turn more than once in a row. That is a wedge wearing a safety valve's
# clothing. Resetting only when the index moves means real progress re-arms the
# nag and a stuck phase stops nagging.
seen_idx=""
[ -f "$pcounter" ] && seen_idx="$(sed -n 's/^idx=//p' "$pcounter" 2>/dev/null | head -n1)"
if [ "$seen_idx" != "$idx" ]; then
  pn=1
else
  pn="$(sed -n 's/^n=//p' "$pcounter" 2>/dev/null | head -n1)"
  case "$pn" in ''|*[!0-9]*) pn=0 ;; esac
  pn=$((pn + 1))
fi
printf 'idx=%s\nn=%s\n' "$idx" "$pn" > "$pcounter" 2>/dev/null

if [ "$pn" -gt "$MAX_PIPELINE_BLOCKS" ]; then
  if [ "$pn" -eq $((MAX_PIPELINE_BLOCKS + 1)) ]; then
    note "work-guard: pipeline-progress check has nagged ${MAX_PIPELINE_BLOCKS} times on phase $((idx + 1))/${total} and is now quiet until the phase advances. If you are genuinely holding, record it: work-guard.sh pause \"<reason>\""
  fi
  allow
fi

block "STOP=FAIL — the pipeline is not finished and no gate is pending.

Pipeline : ${root}
Progress : phase $((idx + 1)) of ${total} — ${phase}

No work-guard sentinel is armed, so nothing else was going to stop this. That
is precisely the hole this check exists to close: on 2026-08-16 the guard was
armed per PHASE and cleared at each phase boundary, so three illegitimate
stops met an unarmed guard.

A finished phase is NOT a finished pipeline. A prose summary ENDS THE TURN,
which IS stopping. Roll straight into phase $((idx + 1))'s work.

If this is a legitimate stop:
  - user told you to hold      -> work-guard.sh pause \"<reason>\", then stop
  - dead-end / fork / unsafe   -> say which, explicitly, then pause as above
Otherwise: arm the guard for the WHOLE run and continue —
    work-guard.sh begin-pipeline \"phases $((idx + 1))-${total} through all gates\"

(Block ${pn}/${MAX_PIPELINE_BLOCKS} — auto-releases after that.)"
