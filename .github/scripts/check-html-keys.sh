#!/bin/sh
# check-html-keys.sh -- fail when the HTML renderer reads a key the schema does not declare.
#
#   .github/scripts/check-html-keys.sh [report.json]
#
# Run by ci.sh like the other check-*.sh (the report path is unused).
#
# Why: a render program that reads `.policyAnalysis.empty[]?` while the JSON publishes
# `emptyPolicies` does not fail. jq reads null, `[]?` swallows it, and the table renders
# with no row: a silently wrong report, in the one output nobody diffs against the data
# (KDL 2.8.0 audit: `.policyAnalysis.empty` and `.policyAnalysis.withNonExistingNs`).
#
# Method (heuristic, not a jq parser):
#   1. the render program is cut out of kdl-json-to-html.sh (the KDL_RENDER_JQ heredoc);
#   2. its comments and string literals are blanked (a string is HTML, CSS or JS, never
#      a path: the program has no \( interpolation, which the check asserts);
#   3. every chain `.a.b[]?.c` that starts with a TOP-LEVEL key of the schema is a read
#      from the report root, and is walked down kdl-report.schema.json ($ref, allOf,
#      oneOf and anyOf resolved, `[...]` stepping into items). A segment the schema does
#      not declare fails. Free-form objects (no `properties`, no typed
#      additionalProperties) end the walk: below them the schema says nothing.
#
# Not checked, by design: reads through a variable (`.a.b as $x | $x.c`), and chains
# that start with a key that is not a top-level key (they are relative to an element).
# A wrong key read that way is for the render test (kdl-render-test.sh) to catch.
#
# Whitelist, KEYS_LEGACY below: keys of OLDER reports (before schemaVersion 1.0.0) that
# the renderer still reads on purpose, so that a report from an earlier KDL renders.
# The schema describes the current report only. Each entry is a dotted path from the
# root, with a comment saying which version wrote it and why it stays. Removing an entry
# is the way to retire the fallback, together with the code that reads it.
#
# Exit: 0 ok, 1 an undeclared key is read, 2 usage or missing prerequisite.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SCHEMA=${KDL_HTMLKEYS_SCHEMA:-$ROOT/kdl-report.schema.json}
HTML=${KDL_HTMLKEYS_HTML:-$ROOT/kdl-json-to-html.sh}

command -v jq >/dev/null 2>&1 || { echo "check-html-keys: jq is required" >&2; exit 2; }
[ -f "$SCHEMA" ] || { echo "check-html-keys: schema not found: $SCHEMA" >&2; exit 2; }
[ -f "$HTML" ] || { echo "check-html-keys: renderer not found: $HTML" >&2; exit 2; }

# Legacy keys the renderer reads on purpose (older reports). One dotted path per line.
KEYS_LEGACY='
storageRepositories.severityGateNote
'

WORK=$(mktemp -d "${TMPDIR:-/tmp}/kdl-htmlkeys.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

# 1. the render program
awk '/^cat > "\$JQ_PROGRAM" <<.KDL_RENDER_JQ.$/ { p = 1; next } /^KDL_RENDER_JQ$/ { p = 0 } p' "$HTML" > "$WORK/render.jq"
[ -s "$WORK/render.jq" ] || { echo "check-html-keys: cannot find the render program in $HTML" >&2; exit 2; }

# 2. comments and string literals blanked; chains extracted with their previous character
LC_ALL=C awk '
  BEGIN { st = "n" }
  {
    line = $0; n = length(line); out = ""; i = 1
    while (i <= n) {
      c = substr(line, i, 1)
      if (st == "s") {
        if (c == "\\") {
          nx = substr(line, i + 1, 1)
          if (nx == "(") { print "check-html-keys: string interpolation at line " NR " (not supported by this check)" > "/dev/stderr"; bad = 1 }
          i += 2; continue
        }
        if (c == "\"") { st = "n"; out = out "\"" }
        i++; continue
      }
      if (c == "\"") { st = "s"; out = out "\""; i++; continue }
      if (c == "#") break
      out = out c; i++
    }
    print out
  }
  END { if (st != "n") { print "check-html-keys: unterminated string at end of the program" > "/dev/stderr"; bad = 1 } exit bad }
' "$WORK/render.jq" > "$WORK/code.jq" || { echo "check-html-keys: the lexer lost sync" >&2; exit 2; }

# chains: a "." that does not follow an identifier character, a bracket, a paren, a quote or a $name
LC_ALL=C awk '
  {
    line = $0; pos = 1
    while (match(substr(line, pos), /\.[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\]\??)?(\??\.[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\]\??)?)*/)) {
      s = pos + RSTART - 1
      prev = (s > 1) ? substr(line, s - 1, 1) : " "
      chain = substr(line, s, RLENGTH)
      if (prev !~ /[A-Za-z0-9_\]\)"$.]/) print chain
      pos = s + RLENGTH
    }
  }
' "$WORK/code.jq" | sort -u > "$WORK/chains.txt"

# 3. walk each chain down the schema
cat > "$WORK/walk.jq" <<'KDL_HTMLKEYS_JQ'
$sch[0] as $S
| ($S["$defs"] // {}) as $D
| ($legacy | split("\n") | map(select(length > 0))) as $LEG
| ($S.properties | keys) as $TOP
# resolve $ref and merge allOf / oneOf / anyOf into one node whose properties are the union
| def res($n):
    if ($n | type) != "object" then {}
    elif ($n | has("$ref")) then res(($D[($n["$ref"] | sub("^#/\\$defs/"; ""))] // {}) + ($n | del(.["$ref"])))
    else
      reduce ((($n.allOf // []) + ($n.oneOf // []) + ($n.anyOf // []))[]) as $b ($n;
        (res($b)) as $r
        | .properties = ((.properties // {}) + ($r.properties // {}))
        | (if ($r | has("items")) and (has("items") | not) then .items = $r.items else . end)
        | (if ($r | has("additionalProperties")) and (has("additionalProperties") | not) then .additionalProperties = $r.additionalProperties else . end))
    end;
  # one step down: a key. Returns {ok, node, free}: free = the schema says nothing below.
  def step($node; $k):
    res($node) as $n
    | if ($n.properties // {} | has($k)) then {ok: true, free: false, node: $n.properties[$k]}
      elif (($n.properties // null) == null) and (($n | has("items")) | not) then {ok: true, free: true, node: {}}
      elif ($n.additionalProperties | type) == "object" then {ok: true, free: false, node: $n.additionalProperties}
      elif ($n.additionalProperties == true) then {ok: true, free: true, node: {}}
      else {ok: false} end;
  def into_items($node):
    res($node) as $n | if ($n | has("items")) then $n.items else {} end;
  def walk($segs):
    reduce $segs[] as $sg ({ok: true, free: false, node: {type: "object", properties: $S.properties}, path: []};
      if (.ok | not) or .free then .
      else
        (.node) as $cur
        | step(if $sg.first then {type: "object", properties: $S.properties} else $cur end; $sg.key) as $r
        | if $r.ok | not then .ok = false | .bad = $sg.key | .at = (.path | join("."))
          else .node = (if $sg.arr then into_items($r.node) else $r.node end) | .free = $r.free | .path += [$sg.key] end
      end);
  ($chains | split("\n") | map(select(length > 0))) as $CH
| [ $CH[]
    | . as $chain
    | ([ match("\\.([A-Za-z_][A-Za-z0-9_]*)(\\[[^]]*\\])?"; "g") | {key: .captures[0].string, arr: (.captures[1].string != null)} ]) as $raw
    | select(($raw | length) > 0 and (($TOP | index($raw[0].key)) != null))
    | ($raw | to_entries | map(.value + {first: (.key == 0)})) as $segs
    | walk($segs) as $w
    | select($w.ok | not)
    | (($raw | map(.key) | join(".")) as $dotted
       | select(($LEG | index($dotted)) == null)
       | "\($chain)  -> the schema declares no `\($w.bad)` under `\($w.at)`")
  ] | unique | .[]
KDL_HTMLKEYS_JQ
jq -n -r --rawfile chains "$WORK/chains.txt" --arg legacy "$KEYS_LEGACY" --slurpfile sch "$SCHEMA" -f "$WORK/walk.jq" > "$WORK/result.txt" \
  || { echo "check-html-keys: the schema walk failed (jq error)" >&2; exit 2; }

NCH=$(wc -l < "$WORK/chains.txt" | tr -d ' ')
if [ -s "$WORK/result.txt" ]; then
  echo "check-html-keys: FAIL: the HTML renderer reads key(s) the schema does not declare:" >&2
  sed 's/^/  /' "$WORK/result.txt" >&2
  echo "  Fix the read (or the schema); an old-report fallback goes in KEYS_LEGACY with a comment." >&2
  exit 1
fi
printf 'check-html-keys: ok (%s root-anchored key chains read by %s, all declared by the schema)\n' "$NCH" "$(basename "$HTML")"
