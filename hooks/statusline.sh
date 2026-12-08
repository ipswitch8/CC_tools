#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# statusline.sh — Claude Code status line (GENERIC).
#
# Prints:   [Model] project | 5h: 12% | 7d: 3%
#
# The two percentages are the account's subscription usage windows. They are
# kept current, and they agree across every session on this machine.
#
# Where the numbers come from. Claude Code passes `rate_limits` in the status
# line input: the values the server sent with THIS session's most recent API
# response. Two things follow from that:
#   - a session that has not had a response for a while holds old numbers;
#   - sessions running side by side each hold a different snapshot.
# So every run of this script records what its session was given, in
# ~/.claude/state/usage/<session-id>.json, and then prints the newest figure
# any session has recorded. Within one window usage only goes up, so for
# records of the same window the highest figure is the newest one; a record of
# a later window (later `resets_at`) replaces records of an earlier one.
#
# Limits of that: the figure is as fresh as the last API response of ANY
# session on this machine. Use from another machine, or from the Claude apps,
# shows up when a session here next gets a response. When the newest record is
# older than STATUSLINE_STALE_SECS the line says so: "(as of 14m ago)".
#
# No network call and no credential is read: a status line run is cancelled
# when the next update arrives, so it has to finish in a few tens of
# milliseconds, and the usage endpoint the /usage screen uses is not a
# documented interface.
#
# When it runs: on Claude Code's own triggers (a new assistant message, a
# permission-mode change, a window reaching its reset time, ...) and every
# `refreshInterval` seconds, which settings.json sets. The interval is what
# keeps the line moving while the main session waits on background agents.
#
# Switches (environment):
#   STATUSLINE_STALE_SECS   age after which "(as of Nm ago)" is shown. Default 900.
#   STATUSLINE_SHARED=0     show only this session's own figures.
#   CLAUDE_USAGE_DIR        where the records are kept.
#
# Always prints one line and exits 0: a failing status line goes blank.
set -u

INPUT=$(cat 2>/dev/null || true)
if ! command -v jq >/dev/null 2>&1; then
  printf 'claude (status line needs jq)\n'; exit 0
fi

SEP=$'\037'
NOW=$(date +%s 2>/dev/null || echo 0)
STALE="${STATUSLINE_STALE_SECS:-900}"
case "$STALE" in ''|*[!0-9]*) STALE=900 ;; esac
DIR="${CLAUDE_USAGE_DIR:-$HOME/.claude/state/usage}"

# One pass over the input. Missing fields come out empty.
PARSED=$(printf '%s' "$INPUT" | jq -r '
  def n: if type == "number" then tostring else "" end;
  [ (.session_id // "" | tostring),
    (.model.display_name // .model.id // "claude" | tostring),
    ((.workspace.project_dir // .workspace.current_dir // .cwd // "") | tostring
       | gsub("\\\\"; "/") | sub("/+$"; "") | split("/") | last // ""),
    (.rate_limits.five_hour.used_percentage | n),
    (.rate_limits.five_hour.resets_at | n),
    (.rate_limits.seven_day.used_percentage | n),
    (.rate_limits.seven_day.resets_at | n),
    (.cost.total_api_duration_ms | n)
  ] | join("\u001f")' 2>/dev/null) || PARSED=""

SID="" MODEL="claude" PROJ="" FP="" FR="" WP="" WR="" API=""
[ -n "$PARSED" ] && IFS="$SEP" read -r SID MODEL PROJ FP FR WP WR API <<EOF
$PARSED
EOF
[ -n "$MODEL" ] || MODEL="claude"
HEAD_TXT="[$MODEL]"
[ -n "$PROJ" ] && HEAD_TXT="$HEAD_TXT $PROJ"

# The session id becomes a file name: keep only what is safe in one.
SID_SAFE=$(printf '%s' "$SID" | tr -c 'A-Za-z0-9_.-' '_' | cut -c1-80)
case "$SID_SAFE" in ''|.*) SID_SAFE="" ;; esac
SHARED=1
[ "${STATUSLINE_SHARED:-1}" = "0" ] && SHARED=0
[ -n "$SID_SAFE" ] || SHARED=0
[ "$SHARED" = 1 ] && { mkdir -p "$DIR" 2>/dev/null && chmod 700 "$DIR" 2>/dev/null; [ -d "$DIR" ] || SHARED=0; }

# Merge. Input: every record (one JSON object per file). Output, two lines:
#   1. this session's record as it should now be stored ("null" = leave it)
#   2. p5 <sep> p7 <sep> age-in-seconds   (each empty when unknown)
read -r -d '' MERGE <<'JQ' || true
def tn: if . == "" then null else tonumber end;
($fp | tn) as $fp | ($fr | tn) as $fr | ($wp | tn) as $wp | ($wr | tn) as $wr
| ($now | tonumber) as $now
| [ .[] | select(type == "object" and (.sid | type) == "string") ] as $all
| ([ $all[] | select(.sid == $sid) ] | .[0]) as $old
| ($fp != null or $wp != null) as $has
| (if $has then
     { sid: $sid, api: $api, five: {p: $fp, r: $fr}, week: {p: $wp, r: $wr} } as $new
     # "seen" moves only when the session has had another API response or the
     # figures changed; a timer re-run with the same input keeps the old time.
     | $new + { t: (if $old != null and $old.api == $new.api and $old.five == $new.five and $old.week == $new.week
                    then ($old.t // $now) else $now end) }
   else $old end) as $mine
| ([ $all[] | select(.sid != $sid) ] + (if $mine != null then [$mine] else [] end)) as $recs
| def win(k):
    [ $recs[] | select((.[k].p | type) == "number") | {p: .[k].p, r: (.[k].r // 0), t: (.t // 0)} ] as $w
    | [ $w[] | select(.r == 0 or .r > $now) ] as $live
    | if ($live | length) > 0 then
        ($live | map(.r) | max) as $r
        | [ $live[] | select(.r >= $r - 600) ] as $g
        | {p: ($g | map(.p) | max), t: ($g | map(.t) | max)}
      elif ($w | length) > 0 then {p: 0, t: $now}      # every window on record has ended
      else null end;
win("five") as $f | win("week") as $s
| (if $has then ($mine | tojson) else "null" end),
  ( [ (if $f then ($f.p | round | tostring) else "" end),
      (if $s then ($s.p | round | tostring) else "" end),
      ([ $f, $s ] | map(select(. != null) | .t) | if length > 0 then ($now - max | if . < 0 then 0 else . end | tostring) else "" end)
    ] | join("\u001f") )
JQ

run_merge() {   # stdin: records
  jq -rs --arg sid "$SID_SAFE" --arg api "$API" --arg now "$NOW" \
        --arg fp "$FP" --arg fr "$FR" --arg wp "$WP" --arg wr "$WR" "$MERGE" 2>/dev/null
}

OUT=""
if [ "$SHARED" = 1 ]; then
  OUT=$(cat "$DIR"/*.json 2>/dev/null | run_merge) || OUT=""
fi
# No shared store, or a damaged record in it: this session's own figures only.
[ -n "$OUT" ] || OUT=$(printf '' | run_merge) || OUT=""

REC=$(printf '%s\n' "$OUT" | sed -n '1p')
P5="" P7="" AGE=""
IFS="$SEP" read -r P5 P7 AGE <<EOF
$(printf '%s\n' "$OUT" | sed -n '2p')
EOF

# Store this session's record, only when it changed, and atomically.
if [ "$SHARED" = 1 ] && [ -n "$REC" ] && [ "$REC" != "null" ]; then
  F="$DIR/$SID_SAFE.json"
  if [ ! -f "$F" ]; then
    # A new session: also clear out records nobody has touched for over a week.
    find "$DIR" -name '*.json' -mtime +8 -exec rm -f {} + 2>/dev/null || true
  fi
  if [ ! -f "$F" ] || [ "$(cat "$F" 2>/dev/null)" != "$REC" ]; then
    T="$DIR/.$SID_SAFE.$$.tmp"
    { printf '%s\n' "$REC" > "$T" && mv -f "$T" "$F"; } 2>/dev/null || rm -f "$T" 2>/dev/null
  fi
fi

LINE="$HEAD_TXT"
[ -n "$P5" ] && LINE="$LINE | 5h: ${P5}%"
[ -n "$P7" ] && LINE="$LINE | 7d: ${P7}%"
case "$AGE" in
  ''|*[!0-9]*) : ;;
  *) if [ "$AGE" -gt "$STALE" ] && { [ -n "$P5" ] || [ -n "$P7" ]; }; then
       if [ "$AGE" -ge 7200 ]; then LINE="$LINE (as of $((AGE / 3600))h ago)"
       else LINE="$LINE (as of $((AGE / 60))m ago)"; fi
     fi ;;
esac
printf '%s\n' "$LINE"
exit 0
