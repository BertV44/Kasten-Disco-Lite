#!/bin/sh
# kdl-gate-rules-test.sh -- the rule catalogues of the storage-repository
# section (severityGateRules, schedulerStateRules) against the code and against
# reports. Maintainer tooling, kept off `main` like the other harnesses.
#
#   sh kdl-gate-rules-test.sh [repo-dir] [report.json ...]
#
# Static, on repo-dir/KDL.sh: every code the jq can assign to gateReason,
# quietReason, activeReason or k10SchedulerState has a catalogue entry. The
# catalogue is read from a report, so with no report one is built by running
# KDL.sh against a fake kubectl that lists nothing.
# Dynamic, on each report given (kdl-maintenance-test.sh leaves one per case in
# <scratch>/runs/*.json): every quietReason, activeReason, gateReason and
# k10SchedulerState on an item resolves, with the right kind; every entry has
# code, kind, summary (160 characters or fewer) and detail; codes are unique;
# the prose severityGateNote and schedulerNote are gone.
# Exit status is non-zero on any failure.
set -u
REPO="${1:-$(cd "$(dirname "$0")" && pwd)}"
[ $# -gt 0 ] && shift
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 2; }
[ -f "$REPO/KDL.sh" ] || { echo "no KDL.sh in $REPO" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/kdl-rules.XXXXXX")
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

if [ $# -eq 0 ]; then
  mkdir -p "$T/bin"
  printf '#!/bin/sh\necho "{\\"items\\":[]}"\n' > "$T/bin/kubectl"
  chmod +x "$T/bin/kubectl"
  PATH="$T/bin:$PATH" sh "$REPO/KDL.sh" kasten-io --json --output "$T/empty.json" >/dev/null 2>&1 \
    || { echo "KDL.sh failed against the empty fake cluster" >&2; exit 2; }
  set -- "$T/empty.json"
fi

# -- static: the codes the jq can assign -----------------------------------
# A block is read from its opening key to the next key, and every lowercase
# hyphenated string literal in it is a candidate. volumedata is the content
# type the gateReason ladder tests, not a code.
block() { # $1 start pattern, $2 end pattern
  awk -v s="$1" -v e="$2" '
    $0 ~ s { on = 1; next }
    on && $0 ~ e { on = 0 }
    on { sub(/#.*/, ""); print }' "$REPO/KDL.sh" \
  | grep -o '"[a-z][a-z-]*"' | tr -d '"' | sort -u
}
{
  block '^      gateReason: [(]' '^      k10TimerOverdueSeconds:' | grep -v '^volumedata$'
  block '^      quietReason: [(]' '^      # Why an active failure is active'
  block '^      activeReason: [(]' '^      idleStranded:'
  block '^      k10SchedulerState: [(]' '^      k10SchedulerPodType:'
} | sort -u > "$T/codes"
[ -s "$T/codes" ] || bad "static scan found no codes in KDL.sh"
REF="$1"
for c in $(cat "$T/codes"); do
  if jq -e --arg c "$c" '[.storageRepositories.severityGateRules[]?.code, .storageRepositories.schedulerStateRules[]?.code] | index($c) != null' "$REF" >/dev/null 2>&1
  then ok; else bad "code '$c' assigned in KDL.sh has no catalogue entry"; fi
done
echo "static: $(wc -l < "$T/codes" | tr -d ' ') codes read from KDL.sh"

# -- dynamic: each report ---------------------------------------------------
n=0
for J in "$@"; do
  jq -e '.storageRepositories' "$J" >/dev/null 2>&1 || { bad "$J has no storageRepositories"; continue; }
  n=$((n + 1))
  # shape of the catalogues
  jq -e '.storageRepositories as $s
    | [ ($s.severityGateRules, $s.schedulerStateRules) | arrays | .[] ]
    | length > 0 and all(.[];
        ((.code | type) == "string") and ((.kind | type) == "string")
        and ((.summary | type) == "string") and ((.summary | length) <= 160) and ((.summary | length) > 0)
        and ((.detail | type) == "string") and ((.detail | length) > 0)
        and (.code | test("^[a-z]+(-[a-z0-9]+)*$")))' "$J" >/dev/null 2>&1 \
    && ok || bad "$J: a catalogue entry is malformed (code, kind, summary <= 160, detail)"
  jq -e '.storageRepositories | [ (.severityGateRules[]?.code), (.schedulerStateRules[]?.code) ] | (length == (unique | length))' "$J" >/dev/null 2>&1 \
    && ok || bad "$J: duplicate catalogue code"
  jq -e '.storageRepositories | (has("severityGateNote") or has("schedulerNote")) | not' "$J" >/dev/null 2>&1 \
    && ok || bad "$J: prose severityGateNote or schedulerNote still published"
  # every code on an item resolves, with the kind that field expects
  jq -r '.storageRepositories as $s
    | ([ $s.severityGateRules[]? | {(.code): .kind} ] | add // {}) as $g
    | ([ $s.schedulerStateRules[]? | {(.code): .kind} ] | add // {}) as $k
    | $s.items[]? | .name as $n
    | ( (if .quietReason != null then ["quietReason", .quietReason, "quiet", $g] else empty end),
        (if .activeReason != null then ["activeReason", .activeReason, "active", $g] else empty end),
        (if .gateReason != null then ["gateReason", .gateReason, "quiet", $g] else empty end),
        (if .k10SchedulerState != null then ["k10SchedulerState", .k10SchedulerState, "state", $k] else empty end) )
    | select(.[3][.[1]] != .[2])
    | "\($n): \(.[0]) = \(.[1]) resolves to kind \(.[3][.[1]] // "nothing"), expected \(.[2])"' "$J" > "$T/unres" 2>"$T/unres.err"
  if [ -s "$T/unres.err" ]; then bad "$J: jq error in the resolution check"; fi
  if [ -s "$T/unres" ]; then
    while IFS= read -r l; do bad "$J: $l"; done < "$T/unres"
  else ok; fi
done
echo "reports checked: $n"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
