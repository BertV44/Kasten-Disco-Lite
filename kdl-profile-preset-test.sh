#!/bin/sh
# kdl-profile-preset-test.sh -- offline fixtures for two reads of config.kio.kasten.io
# objects whose real shape differs from what KDL used to assume.
#
# MAINTAINER TOOLING, not part of the deliverable: kept off `main`, like the other
# kdl-*-test.sh harnesses.
#
#  1. Profile.status.error is `array of string` in the OpenAPI schema served by
#     Kasten 9.0.x. KDL read `.status.error.message // .status.error.cause`: on an
#     array (or a string) jq fails, the whole profile summary fell back to [] and
#     the failed-profile count read 0 without a word.
#  2. PolicyPreset keeps its settings under spec.backup.* and spec.export(s)
#     (spec.exports[] supersedes the deprecated spec.export), not spec.frequency /
#     spec.retention.
#
# A fake kubectl/oc serves the fixtures below and `{"items":[]}` for everything
# else. The candidate KDL.sh is checked, and so is an OLD KDL.sh (KDL_OLD, default:
# the dd988da baseline copy) to prove the fixtures expose the bugs.
#
# Usage:  sh kdl-profile-preset-test.sh [REPO_DIR] [WORK_DIR]
#         KDL_OLD=/path/to/old/KDL.sh to name the old script.
set -eu

REPO=${1:-$(cd "$(dirname "$0")" && pwd)}
WORK=${2:-$(mktemp -d "${TMPDIR:-/tmp}/kdl-pp.XXXXXX")}
KDL_OLD=${KDL_OLD:-/Users/bertrand.castagnet/kdl-results/kdl-baseline-dd988da/KDL.sh}
mkdir -p "$WORK/bin"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n         expected: %s\n         actual:   %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has() { if printf '%s' "$3" | grep -q -F -- "$2"; then ok "$1"; else bad "$1" "contains: $2" "$(printf '%s' "$3" | head -c 300)"; fi; }

# ---------------------------------------------------------------- fixtures --
cat > "$WORK/profiles.json" <<'EOF'
{"items": [
 {"metadata": {"name": "p-array"}, "spec": {"type": "Location", "locationSpec": {"type": "ObjectStore", "objectStore": {"objectStoreType": "S3", "name": "b1", "region": "us-east-1"}}},
  "status": {"validation": "Failed", "error": ["bucket access denied", "secret kasten-s3 not found"]}},
 {"metadata": {"name": "p-object"}, "spec": {"type": "Location", "locationSpec": {"type": "ObjectStore", "objectStore": {"objectStoreType": "S3", "name": "b2"}}},
  "status": {"validation": "Failed", "error": {"message": "legacy failure message", "cause": "legacy cause"}}},
 {"metadata": {"name": "p-string"}, "spec": {"type": "Location", "locationSpec": {"type": "ObjectStore", "objectStore": {"objectStoreType": "S3", "name": "b3"}}},
  "status": {"validation": "Failing", "error": "plain string failure"}},
 {"metadata": {"name": "p-ok"}, "spec": {"type": "Location", "locationSpec": {"type": "ObjectStore", "objectStore": {"objectStoreType": "S3", "name": "b4"}}},
  "status": {"validation": "Success"}},
 {"metadata": {"name": "p-ok-empty-error"}, "spec": {"type": "Location", "locationSpec": {"type": "ObjectStore", "objectStore": {"objectStoreType": "S3", "name": "b5"}}},
  "status": {"validation": "Success", "error": []}}
]}
EOF
cat > "$WORK/presets.json" <<'EOF'
{"items": [
 {"metadata": {"name": "pre-new"}, "spec": {
   "backup": {"frequency": "@daily", "retention": {"daily": 7, "weekly": 4}, "profile": {"name": "p-ok"}},
   "export": {"frequency": "@weekly", "retention": {"weekly": 2}, "profile": {"name": "p-ok"}, "exportData": {"enabled": true}}}},
 {"metadata": {"name": "pre-exports"}, "spec": {
   "backup": {"frequency": "@hourly", "retention": {"hourly": 24, "table": [{"count": 2, "crontab": "0 0 * * *"}]}},
   "export": {"frequency": "@monthly", "profile": {"name": "deprecated-one"}, "exportData": {"enabled": false}},
   "exports": [
     {"frequency": "@daily", "retention": {"daily": 3}, "profile": {"name": "loc-a"}, "exportData": {"enabled": true}},
     {"frequency": "@weekly", "retention": {"weekly": 5}, "profile": {"name": "loc-b"}, "exportData": {"enabled": true}}]}},
 {"metadata": {"name": "pre-legacy"}, "spec": {"frequency": "@weekly", "retention": {"weekly": 2}}},
 {"metadata": {"name": "pre-empty"}, "spec": {}},
 {"metadata": {"name": "pre-str-profile"}, "spec": {"backup": {"frequency": "@daily"}, "exports": [{"frequency": "@weekly", "profile": "loc-str"}]}},
 {"metadata": {"name": "pre-str-backup"}, "spec": {"backup": "oops", "frequency": "@monthly"}}
]}
EOF

for cli in kubectl oc; do
  cat > "$WORK/bin/$cli" <<'EOF'
#!/bin/sh
for a in "$@"; do
  case "$a" in
    version) printf '%s\n' '{"clientVersion":{"gitVersion":"v1.30.0"},"serverVersion":{"gitVersion":"v1.30.0"}}'; exit 0 ;;
    api-resources) exit 0 ;;
    can-i) printf 'yes\n'; exit 0 ;;
    profiles.config.kio.kasten.io) cat "$KDL_FX/profiles.json"; exit 0 ;;
    policypresets.config.kio.kasten.io)
      case "${KDL_PRESETS_MODE:-ok}" in
        forbidden) echo 'Error from server (Forbidden): policypresets.config.kio.kasten.io is forbidden: User "kdl" cannot list resource "policypresets"' >&2; exit 1 ;;
        garbage) echo 'upstream connect error or disconnect/reset before headers'; exit 0 ;;
      esac
      cat "$KDL_FX/presets.json"; exit 0 ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$WORK/bin/$cli"
done
KDL_FX="$WORK"; export KDL_FX

run() { # script tag
  PATH="$WORK/bin:$PATH" sh "$1" kasten-io --json --output "$WORK/$2.json" > "$WORK/$2.json.log" 2>&1 || true
  PATH="$WORK/bin:$PATH" sh "$1" kasten-io --no-color > "$WORK/$2.txt" 2> "$WORK/$2.txt.log" || true
}

# ---------------------------------------------------------------- candidate --
run "$REPO/KDL.sh" new
[ -s "$WORK/new.json" ] || { echo "candidate wrote no JSON; see $WORK/new.json.log" >&2; exit 3; }
sh "$REPO/kdl-json-to-html.sh" "$WORK/new.json" "$WORK/new.html" > "$WORK/new.html.log" 2>&1 || true
J=$WORK/new.json

echo "Profile.status.error (array of string, legacy object, string)"
eq "failedCount counts the three failing profiles" "3" "$(jq -r '.profileValidation.failedCount' "$J")"
eq "five profiles listed" "5" "$(jq -r '.profileValidation.items | length' "$J")"
eq "array error: elements joined" "bucket access denied; secret kasten-s3 not found" "$(jq -r '.profileValidation.items[] | select(.name=="p-array") | .error' "$J")"
eq "legacy object error: message" "legacy failure message" "$(jq -r '.profileValidation.items[] | select(.name=="p-object") | .error' "$J")"
eq "string error kept" "plain string failure" "$(jq -r '.profileValidation.items[] | select(.name=="p-string") | .error' "$J")"
eq "healthy profile: error null, state Success" "null Success" "$(jq -r '.profileValidation.items[] | select(.name=="p-ok") | "\(.error) \(.state)"' "$J")"
eq "empty error array stays healthy (error null)" "null Success" "$(jq -r '.profileValidation.items[] | select(.name=="p-ok-empty-error") | "\(.error) \(.state)"' "$J")"
T=$(cat "$WORK/new.txt")
has "terminal: failed count line" "3 profile(s) in Failed state" "$T"
has "terminal: array message" "p-array: [FAIL] Failed (bucket access denied; secret kasten-s3 not found)" "$T"
has "terminal: legacy message" "p-object: [FAIL] Failed (legacy failure message)" "$T"
has "terminal: healthy profile is OK" "p-ok: [OK] Success" "$T"
H=$(cat "$WORK/new.html")
has "html: failing banner" "3 profile(s) failing validation" "$H"
has "html: array message" "bucket access denied; secret kasten-s3 not found" "$H"
has "html: legacy message" "legacy failure message" "$H"

echo "PolicyPreset (spec.backup / spec.export / spec.exports)"
P='.policyPresets.items[]'
eq "count" "6" "$(jq -r '.policyPresets.count' "$J")"
eq "a malformed preset does not empty the list: all six listed" "6" "$(jq -r '.policyPresets.items | length' "$J")"
eq "profile given as a string is read as the profile name" "loc-str" "$(jq -r "$P | select(.name==\"pre-str-profile\") | .exports[0].profile" "$J")"
eq "backup given as a string: backup fields null, legacy field still read" "null @monthly" "$(jq -r "$P | select(.name==\"pre-str-backup\") | \"\(.retention) \(.frequency)\"" "$J")"
eq "status OK when every preset is readable" "OK 0" "$(jq -r '"\(.policyPresets.status) \(.policyPresets.unreadable)"' "$J")"
eq "new layout: backup frequency" "@daily" "$(jq -r "$P | select(.name==\"pre-new\") | .frequency" "$J")"
eq "new layout: backup retention" '{"daily":7,"weekly":4}' "$(jq -c "$P | select(.name==\"pre-new\") | .retention" "$J")"
eq "new layout: single export read from spec.export" '[{"frequency":"@weekly","retention":{"weekly":2},"profile":"p-ok"}]' "$(jq -c "$P | select(.name==\"pre-new\") | .exports" "$J")"
eq "exports[] supersedes deprecated export" '[{"frequency":"@daily","retention":{"daily":3},"profile":"loc-a"},{"frequency":"@weekly","retention":{"weekly":5},"profile":"loc-b"}]' "$(jq -c "$P | select(.name==\"pre-exports\") | .exports" "$J")"
eq "retention table is kept" "1" "$(jq -r "$P | select(.name==\"pre-exports\") | .retention.table | length" "$J")"
eq "legacy layout still read" "@weekly" "$(jq -r "$P | select(.name==\"pre-legacy\") | .frequency" "$J")"
eq "legacy layout: no export" "[]" "$(jq -c "$P | select(.name==\"pre-legacy\") | .exports" "$J")"
eq "empty preset: nulls, never a default" "null null []" "$(jq -r "$P | select(.name==\"pre-empty\") | \"\(.frequency) \(.retention) \(.exports)\"" "$J")"
has "terminal: backup frequency" "Frequency: @daily" "$T"
has "terminal: backup retention" "Retention: daily=7, weekly=4" "$T"
has "terminal: export line" "Export to p-ok: @weekly (retention weekly=2)" "$T"
has "terminal: second export" "Export to loc-b: @weekly (retention weekly=5)" "$T"
has "terminal: table retention summarised" "table=<1 entries>" "$T"
has "terminal: empty preset says not set" "Frequency: not set" "$T"

echo "PolicyPreset read refused, or not JSON: NOT_ASSESSED, never 'no presets'"
for mode in forbidden garbage; do
  KDL_PRESETS_MODE=$mode run "$REPO/KDL.sh" "pp-$mode"
  sh "$REPO/kdl-json-to-html.sh" "$WORK/pp-$mode.json" "$WORK/pp-$mode.html" > "$WORK/pp-$mode.html.log" 2>&1 || true
  J2=$WORK/pp-$mode.json; T2=$(cat "$WORK/pp-$mode.txt"); H2=$(cat "$WORK/pp-$mode.html")
  eq "$mode: policyPresets.status is NOT_ASSESSED with a reason" "NOT_ASSESSED true" "$(jq -r '"\(.policyPresets.status) \((.policyPresets.reason // "") | length > 0)"' "$J2")"
  eq "$mode: the count is null, not a zero" "null" "$(jq -c '.policyPresets.count' "$J2")"
  eq "$mode: bestPractices.policyPresets is NOT_ASSESSED, not NOT_USED" "NOT_ASSESSED" "$(jq -r '.bestPractices.policyPresets' "$J2")"
  eq "$mode: rbacLimited names the read" "true" "$(jq -r '[.rbacLimited.denied[] | select(test("policypresets"))] | length > 0' "$J2")"
  has "$mode: terminal says not assessed" "Presets: NOT ASSESSED" "$T2"
  has "$mode: terminal says it is not 'no presets'" "this is NOT 'no presets'" "$T2"
  has "$mode: terminal best practice line is not assessed" "Policy Presets:       NOT ASSESSED" "$T2"
  if printf '%s' "$T2" | grep -q -F 'Not used (optional - standardizes SLAs)'; then bad "$mode: terminal never says Not used" "no 'Not used'" "found"; else ok "$mode: terminal never says Not used"; fi
  has "$mode: html says the presets are not assessed" "Policy presets: NOT_ASSESSED" "$H2"
  has "$mode: html best practice row is not assessed" "Not assessed" "$H2"
  if jq -e . "$J2" >/dev/null 2>&1; then ok "$mode: the report is still valid JSON"; else bad "$mode: valid JSON" "valid" "invalid"; fi
done

# ---------------------------------------------------------------- old script --
echo "Old script (proves the fixtures expose the bugs)"
if [ -f "$KDL_OLD" ]; then
  run "$KDL_OLD" old
  eq "old: profile summary lost (items [])" "0 0" "$(jq -r '"\(.profileValidation.items | length) \(.profileValidation.failedCount)"' "$WORK/old.json")"
  # 2.7.3 either reads a null frequency on the new layout or drops the preset
  # list altogether (items []); both are the defect, an actual value is not.
  eq "old: preset frequency unread (null, or the preset dropped)" "null" "$(jq -r '[.policyPresets.items[]? | select(.name=="pre-new") | .frequency] | first // null' "$WORK/old.json")"
  KDL_PRESETS_MODE=forbidden run "$KDL_OLD" old-forbidden
  eq "old: a refused list reads NOT_USED with a count of 0 (no status key at all)" "null NOT_USED 0" "$(jq -r '"\(.policyPresets.status) \(.bestPractices.policyPresets) \(.policyPresets.count)"' "$WORK/old-forbidden.json")"
else
  printf '  [SKIP] old script not found (%s)\n' "$KDL_OLD"
fi

printf '\nPASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
