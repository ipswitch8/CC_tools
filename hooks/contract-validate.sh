#!/usr/bin/env bash
_jqc="${BASH_SOURCE[0]%/*}"; [ "$_jqc" != "${BASH_SOURCE[0]}" ] || _jqc=.; . "$_jqc/env-compat.sh" 2>/dev/null || true   # machine differences (jq line endings on Windows, ...)
# contract-validate.sh <contract.json> <document.json>
#
# Checks a JSON document against a contract file and prints one line per
# violation ("<json path>: <problem>"). Exit 0 = valid, 1 = violations,
# 2 = could not check (missing file, unreadable JSON, jq absent).
#
# GENERIC and dependency-free beyond jq, which every hook already needs. It
# implements the subset of JSON Schema the contracts in ./contracts use:
#   type (name or list of names), enum, required, properties,
#   additionalProperties:false, items, minItems, minLength, maxLength, pattern
# A keyword outside that subset is reported as an error in the CONTRACT, so a
# contract can never claim a rule this checker silently ignores.
set -u
SCHEMA="${1:-}"; DOC="${2:-}"
[ -n "$SCHEMA" ] && [ -n "$DOC" ] || { echo "usage: contract-validate.sh <contract.json> <document.json>" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "contract-validate: jq is required" >&2; exit 2; }
[ -r "$SCHEMA" ] || { echo "contract-validate: cannot read contract $SCHEMA" >&2; exit 2; }
[ -r "$DOC" ]    || { echo "contract-validate: cannot read document $DOC" >&2; exit 2; }
jq -e . "$SCHEMA" >/dev/null 2>&1 || { echo "contract-validate: contract is not valid JSON: $SCHEMA" >&2; exit 2; }
jq -e . "$DOC" >/dev/null 2>&1 || { echo "\$: document is not valid JSON"; exit 1; }

# The jq program is read from a quoted here-document, never placed inside
# $( ), so older shells (bash 3.2) do not have to parse its parentheses.
IFS= read -r -d '' JQ_PROG <<'JQ' || true
  def tname:
    if type == "number" then (if . == floor then "integer" else "number" end) else type end;
  def typeok($t):
    tname as $n
    | ($t | if type == "array" then . else [.] end) as $ts
    | any($ts[]; . == $n or (. == "number" and $n == "integer"));
  def known: ["$id","$schema","title","description","type","enum","required","properties",
              "additionalProperties","items","minItems","minLength","maxLength","pattern"];
  def check($s; $path):
    ( ($s | keys_unsorted) - known | .[] | "\($path): contract uses unsupported keyword '\(.)'" ),
    ( if ($s | has("type")) and (typeok($s.type) | not)
      then "\($path): expected \($s.type | tostring), got \(tname)" else empty end ),
    ( if ($s | has("enum")) and (. as $v | any($s.enum[]; . == $v) | not)
      then "\($path): must be one of \($s.enum | tostring)" else empty end ),
    ( if type == "string" then
        ( if ($s | has("minLength")) and (length < $s.minLength) then "\($path): shorter than \($s.minLength) characters" else empty end ),
        ( if ($s | has("maxLength")) and (length > $s.maxLength) then "\($path): longer than \($s.maxLength) characters" else empty end ),
        ( if ($s | has("pattern")) and (test($s.pattern) | not) then "\($path): does not match \($s.pattern)" else empty end )
      else empty end ),
    ( if type == "array" then
        ( if ($s | has("minItems")) and (length < $s.minItems) then "\($path): needs at least \($s.minItems) item(s)" else empty end ),
        ( if ($s | has("items")) then (to_entries[] | . as $e | $e.value | check($s.items; "\($path)[\($e.key)]")) else empty end )
      else empty end ),
    ( if type == "object" then
        ( . as $o | ($s.required // [])[] | select(. as $k | $o | has($k) | not) | "\($path).\(.): required field is missing" ),
        ( if ($s.additionalProperties == false)
          then ( (keys_unsorted - (($s.properties // {}) | keys_unsorted))[] | "\($path).\(.): field is not part of the contract" )
          else empty end ),
        ( . as $o | ($s.properties // {}) | to_entries[] | . as $p
          | select($o | has($p.key)) | ($o[$p.key] | check($p.value; "\($path).\($p.key)")) )
      else empty end );
  check($schema[0]; "$")
JQ
OUT=$(jq -r --slurpfile schema "$SCHEMA" "$JQ_PROG" "$DOC" 2>&1) || { echo "contract-validate: check failed: $OUT" >&2; exit 2; }
[ -z "$OUT" ] && exit 0
printf '%s\n' "$OUT"
exit 1
