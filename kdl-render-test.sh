#!/bin/sh
# kdl-render-test.sh -- offline regression test of the three outputs (JSON,
# terminal, HTML) on states the lab cannot reach.
#
# MAINTAINER TOOLING, not part of the deliverable: kept off `main`, committed on
# the dev branches with `git add -f`, like the other kdl-*-test.sh harnesses.
#
# The terminal renderer is a jq program inside KDL.sh. This harness runs the
# SHIPPED tail of KDL.sh (from `RENDER_PROGRAM=` to the end) on a JSON report of
# its choosing, so the terminal text of a mutated report is the text a user sees,
# without collecting a cluster. The HTML is rendered by kdl-json-to-html.sh.
# Two cases (stdout cleanliness, --anonymize leaks) run KDL.sh itself against a
# fake CLI.
#
# Usage:  sh kdl-render-test.sh [REPO [WORKDIR [BASE.json]]]
#         REPO defaults to this directory. BASE.json is a real report to mutate
#         (default: built from an empty fake cluster, ~40 s; a replay report is better).
set -u

REPO=${1:-$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)}
WORK=${2:-}
[ -n "$WORK" ] || WORK=$(mktemp -d "${TMPDIR:-/tmp}/kdlrender.XXXXXX")
mkdir -p "$WORK"
KDL="$REPO/KDL.sh"; HTML="$REPO/kdl-json-to-html.sh"
[ -f "$KDL" ] && [ -f "$HTML" ] || { echo "KDL.sh / kdl-json-to-html.sh not found in $REPO" >&2; exit 3; }
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 3; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n         %s\n' "$1" "$2"; }
has()  { if grep -q -F -- "$3" "$2"; then ok "$1"; else bad "$1" "missing: $3"; fi; }
hasnt(){ if grep -q -F -- "$3" "$2"; then bad "$1" "must not contain: $3"; else ok "$1"; fi; }

# --- the shipped terminal renderer ------------------------------------------------
# libs: the two jq libraries the render program is prefixed with
awk '/^JQ_(PRESET|POLICY_KEY)_LIB=\047$/ {p=1} p {print} p && /^\047;?$/ {p=0}' "$KDL" > "$WORK/libs.sh"
awk '/^RENDER_PROGRAM=/ {p=1} p {print}' "$KDL" > "$WORK/tail.sh"
[ -s "$WORK/libs.sh" ] && [ -s "$WORK/tail.sh" ] || { echo "cannot extract the renderer from KDL.sh" >&2; exit 3; }

# render JSON OUT [color]   terminal text of a report (no colour unless 3rd arg)
render() {
  _rj=$1; _ro=$2; _rc=${3-}
  _rt="$WORK/rt.$$.$RANDOM"; mkdir -p "$_rt"
  {
    echo 'set -eu'
    echo 'exec 3>&1'
    printf 'TEMP_DIR=%s\nREPORT_JSON=%s\nOUTPUT_FILE=\nNAMESPACE=kasten-io\n' "$_rt" "$_rj"
    if [ -n "$_rc" ]; then
      echo "COLOR_RESET='\\033[0m'; COLOR_BOLD='\\033[1m'; COLOR_GREEN='\\033[0;32m'; COLOR_YELLOW='\\033[0;33m'; COLOR_BLUE='\\033[0;34m'; COLOR_RED='\\033[0;31m'; COLOR_CYAN='\\033[0;36m'"
    else
      echo "COLOR_RESET=; COLOR_BOLD=; COLOR_GREEN=; COLOR_YELLOW=; COLOR_BLUE=; COLOR_RED=; COLOR_CYAN="
    fi
    echo 'error() { echo "ERROR: $*" >&2; }; debug() { :; }'
    cat "$WORK/libs.sh" "$WORK/tail.sh"
  } > "$_rt/run.sh"
  sh "$_rt/run.sh" > "$_ro" 2> "$_ro.err"
  _rrc=$?
  rm -rf "$_rt"
  return $_rrc
}

# base report
BASE=${3:-${KDL_RENDER_BASE:-$WORK/base.json}}
if [ ! -s "$BASE" ]; then
  mkdir -p "$WORK/bin"
  printf '%s\n' '{"clientVersion":{"g''itVersion":"v1.30.0"},"serverVersion":{"g''itVersion":"v1.30.0"}}' > "$WORK/ver.json"
  for cli in kubectl oc; do
    cat > "$WORK/bin/$cli" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in
    version) cat "$WORK/ver.json"; exit 0 ;;
    api-resources) exit 0 ;;
    can-i) echo yes; exit 0 ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
    chmod +x "$WORK/bin/$cli"
  done
  PATH="$WORK/bin:$PATH" sh "$KDL" kasten-io --json --output "$BASE" > "$WORK/base.out" 2> "$WORK/base.err" \
    || { echo "cannot build the base report" >&2; cat "$WORK/base.err" >&2; exit 3; }
fi
jq -e . "$BASE" >/dev/null 2>&1 || { echo "base report is not valid JSON" >&2; exit 3; }

# mutate NAME 'jq filter'   -> $WORK/NAME.json (the base report, mutated)
mutate() { jq -c "$2" "$BASE" > "$WORK/$1.json" || { echo "bad mutation $1" >&2; exit 3; }; }
# html NAME   -> $WORK/NAME.html, exit status of kdl-json-to-html.sh in $WORK/NAME.html.rc
html() { sh "$HTML" "$WORK/$1.json" "$WORK/$1.html" > "$WORK/$1.html.out" 2> "$WORK/$1.html.err"; echo $? > "$WORK/$1.html.rc"; }
# txt NAME [color]
txt() { render "$WORK/$1.json" "$WORK/$1.txt" "${2-}"; echo $? > "$WORK/$1.txt.rc"; }

# --- a small fake cluster for the cases that run KDL.sh itself ------------------------
# The CLI serves $KDL_CL/{namespaces,policies,profiles}.json when present; every
# other list is empty.
mkdir -p "$WORK/cl" "$WORK/clbin"
printf '%s\n' '{"clientVersion":{"g''itVersion":"v1.30.0"},"serverVersion":{"g''itVersion":"v1.30.0"}}' > "$WORK/ver.json"
for cli in kubectl oc; do
  cat > "$WORK/clbin/$cli" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in
    version) cat "$WORK/ver.json"; exit 0 ;;
    api-resources) exit 0 ;;
    can-i) echo yes; exit 0 ;;
    namespaces|namespace) if [ -f "\$KDL_CL/namespaces.json" ]; then cat "\$KDL_CL/namespaces.json"; exit 0; fi ;;
    policies.config.kio.kasten.io) if [ -f "\$KDL_CL/policies.json" ]; then cat "\$KDL_CL/policies.json"; exit 0; fi ;;
    profiles.config.kio.kasten.io) if [ -f "\$KDL_CL/profiles.json" ]; then cat "\$KDL_CL/profiles.json"; exit 0; fi ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$WORK/clbin/$cli"
done
cat > "$WORK/cl/namespaces.json" <<'EOF'
{"items": [
 {"metadata": {"name": "foo-bit", "labels": {"kubernetes.io/metadata.name": "foo-bit"}}},
 {"metadata": {"name": "kasten-io", "labels": {"kubernetes.io/metadata.name": "kasten-io"}}}
]}
EOF
cat > "$WORK/cl/policies.json" <<'EOF'
{"items": [
 {"metadata": {"name": "wild-bit-policy", "namespace": "kasten-io"},
  "spec": {"frequency": "@daily", "retention": {"daily": 7},
           "selector": {"matchExpressions": [{"key": "k10.kasten.io/appNamespace", "operator": "In", "values": ["*-bit"]}]},
           "actions": [{"action": "backup"}]}}
]}
EOF
# kdl ARGS... : run KDL.sh against the fake cluster, stdout in $WORK/k.out, stderr in $WORK/k.err
kdl() { KDL_CL="$WORK/cl" PATH="$WORK/clbin:$PATH" sh "$KDL" kasten-io "$@" > "$WORK/k.out" 2> "$WORK/k.err"; echo $? > "$WORK/k.rc"; }

#### TEST item 2: stdout is the report and nothing else
# A non-standard wildcard selector warns on stderr; --json on stdout is exactly
# one JSON document (with and without --anonymize).
kdl --json
if jq -e '.kdlVersion' "$WORK/k.out" >/dev/null 2>&1; then ok "--json: stdout is one valid JSON document with a non-standard wildcard selector"
else bad "--json: stdout is not valid JSON" "$(head -c 200 "$WORK/k.out")"; fi
has "wildcard warning is on stderr" "$WORK/k.err" "wild-bit-policy: *-bit"
kdl --json --anonymize
if jq -e '.anonymized.enabled' "$WORK/k.out" >/dev/null 2>&1; then ok "--json --anonymize: stdout is valid JSON"
else bad "--json --anonymize: stdout is not valid JSON" "$(head -c 200 "$WORK/k.out")"; fi
kdl --no-color --anonymize
hasnt "--anonymize terminal report: no raw policy name on stdout" "$WORK/k.out" "wild-bit-policy"

#### TEST item 12: a RestoreAction without creationTimestamp
mutate rt0 '.health.backups.restoreActions = {total: 1, completed: 1, failed: 0, running: 0, other: 0,
  recent: [{name: "restore-x", timestamp: null, state: "Complete", targetNamespace: "app"}]}'
txt rt0; html rt0
has "terminal: the restore is listed with 'unknown time'" "$WORK/rt0.txt" "unknown time | Complete | app"
hasnt "terminal: the restore section is rendered, not an error" "$WORK/rt0.txt" "could not be rendered"
if [ "$(cat "$WORK/rt0.html.rc")" = 0 ]; then ok "html: exit 0"; else bad "html: exit status" "$(cat "$WORK/rt0.html.rc"): $(head -c 200 "$WORK/rt0.html.err")"; fi
has "html: the restore row says 'unknown time'" "$WORK/rt0.html" "<td>unknown time</td>"

#### TEST item 9: data that looks like a colour marker
mutate col0 '.platform = "Open@C_RED@Shift @C_BOLD@x@C_RESET@ end"'
txt col0
has "no colour: the data prints as typed" "$WORK/col0.txt" "Platform: Open@C_RED@Shift @C_BOLD@x@C_RESET@ end"
txt col0 color
ESC=$(printf '\033')
has "colour: the data still prints as typed" "$WORK/col0.txt" "Platform: Open@C_RED@Shift @C_BOLD@x@C_RESET@ end"
# the escapes come from KDL's own markers only: the same count as the unmutated report
render "$BASE" "$WORK/base.color.txt" color
_nb=$(grep -c "$ESC" "$WORK/base.color.txt"); _nm=$(grep -c "$ESC" "$WORK/col0.txt")
if [ "$_nb" = "$_nm" ]; then ok "colour: the mutated report has the same number of coloured lines as the base ($_nb)"; else bad "colour: coloured lines" "base $_nb, mutated $_nm"; fi
hasnt "no stray SOH byte in the text" "$WORK/col0.txt" "$(printf '\001')"

#### TEST item 7: license ERROR in the HTML
mutate lic0 '.license = {status: "ERROR", secretCount: 0, parseableCount: 0, unparseable: [], licenses: []}'
txt lic0; html lic0
has "terminal: license ERROR is not 'no license'" "$WORK/lic0.txt" "License information could not be computed"
has "html: license ERROR says it could not be computed" "$WORK/lic0.html" "License information could not be computed"
hasnt "html: no 'Secrets found' zero for a failed computation" "$WORK/lic0.html" "Secrets found"

#### TEST item 10: the HTML escapes cluster data
mutate xss0 '.license = {status: "VALID", secretCount: 1, parseableCount: 1, unparseable: [], licenses: [
    {customer: "<img src=x onerror=alert(1)>", secret: "s&s", id: "i", type: "enterprise", product: "K10", status: "VALID",
     dateStart: "2026-01-01T00:00:00Z", dateEnd: "2027-01-01T00:00:00Z", daysRemaining: 100, nodes: "5", features: "f"}]}
  | .profileValidation = {total: 1, items: [{name: "<b>p&q</b>", state: "Failed", error: "Get \"https://h/\": <nil>"}]}'
html xss0
has "html: license customer escaped" "$WORK/xss0.html" "&lt;img src=x onerror=alert(1)&gt;"
hasnt "html: no raw payload tag" "$WORK/xss0.html" "<img src=x"
has "html: secret name escaped" "$WORK/xss0.html" "s&amp;s"
has "html: profile name escaped" "$WORK/xss0.html" "&lt;b&gt;p&amp;q&lt;/b&gt;"
has "html: error message escaped" "$WORK/xss0.html" "&lt;nil&gt;"
hasnt "html: no raw <nil>" "$WORK/xss0.html" "<nil>"

#### TEST item 8: a preset that could not be read is shown
mutate pre1 '.policyPresets = {count: 3, status: "PARTIAL", unreadable: 1, items: [{name: "gold", frequency: "@daily"}, {name: "silver", frequency: "@weekly"}]}'
mutate pre2 '.policyPresets = {count: 3, status: "NOT_ASSESSED", unreadable: 3, items: []}'
mutate pre3 '.policyPresets = {count: 2, status: "OK", unreadable: 0, items: [{name: "gold", frequency: "@daily"}, {name: "silver", frequency: "@weekly"}]}'
txt pre1; txt pre2; txt pre3; html pre1; html pre2; html pre3
has "terminal PARTIAL: the unreadable count is shown" "$WORK/pre1.txt" "1 of 3 preset(s) unreadable"
has "terminal NOT_ASSESSED: says so" "$WORK/pre2.txt" "NOT ASSESSED (3 listed"
hasnt "terminal NOT_ASSESSED: no 'Presets: 3' as if read" "$WORK/pre2.txt" "Presets: 3"
hasnt "terminal OK: no warning" "$WORK/pre3.txt" "unreadable"
has "html PARTIAL: the status and count are shown" "$WORK/pre1.html" "Policy presets: PARTIAL"
has "html NOT_ASSESSED: the status is shown" "$WORK/pre2.html" "Policy presets: NOT_ASSESSED"
hasnt "html OK: no presets box" "$WORK/pre3.html" "Policy presets:"

#### TEST item 11: the terminal best practices are the HTML's (catalog, levels)
mutate bp0 '.bestPractices = {disasterRecovery: "CONFIGURED_NOT_HEALTHY", immutability: "NOT_CONFIGURED", policyPresets: "NOT_USED",
  monitoring: "NOT_ENABLED", resourceLimits: "PARTIAL", namespaceProtection: "GAPS_DETECTED", vmProtection: "N/A",
  vmSnapshotConsistency: "WARN", authentication: "NOT_CONFIGURED", encryption: "NOT_CONFIGURED", auditLogging: "NOT_ENABLED",
  k10InfraVolumeAccessMode: "WARN", storageRepositoryMaintenance: "FAILING_INACTIVE", residualSnapshots: "PARTIAL",
  clusterScopedResources: "NOT_CONFIGURED", exportRetentionExplicit: "WARN", policiesWithoutExport: "WARN",
  snapshotRetentionHigh: "WARN", snapshotRetentionZero: "WARN"}'
txt bp0
_n=$(grep -cE '^  \[(OK|WARN|FAIL|INFO)\] +(Disaster Recovery|Immutability|Policy Presets|Monitoring|Resource Limits|Namespace Protection|VM Protection|VM snapshot consistency|Authentication|KMS Encryption|Audit Logging|K10 infra volumes|Repository maintenance|Residual snapshots|Cluster-scoped|Export retention|Export coverage|Snapshot retention|Fast local recovery):' "$WORK/bp0.txt")
if [ "$_n" = "$(jq '.bestPracticesCatalog | length' "$WORK/bp0.json")" ]; then ok "every check of the catalog has its line ($_n)"; else bad "best practice lines" "$_n lines for $(jq '.bestPracticesCatalog | length' "$WORK/bp0.json") catalog checks"; fi
for pair in 'FAIL:Disaster Recovery' 'WARN:Immutability' 'INFO:Policy Presets' 'INFO:Monitoring' 'INFO:Resource Limits' \
            'WARN:Namespace Protection' 'INFO:VM Protection' 'WARN:VM snapshot consistency' 'FAIL:Authentication' \
            'INFO:KMS Encryption' 'INFO:Audit Logging' 'WARN:K10 infra volumes' 'WARN:Repository maintenance' \
            'WARN:Residual snapshots' 'INFO:Cluster-scoped' 'WARN:Export retention' 'WARN:Export coverage' \
            'INFO:Snapshot retention' 'WARN:Fast local recovery'; do
  _lv=${pair%%:*}; _lb=${pair#*:}
  if grep -qE "^  \\[$_lv\\] +$_lb:" "$WORK/bp0.txt"; then ok "level of '$_lb' is $_lv (the catalog's)"; else bad "level of '$_lb'" "expected [$_lv]: $(grep -E "^  \\[[A-Z]+\\] +$_lb:" "$WORK/bp0.txt")"; fi
done
# the value rule of the repository maintenance check, as in the HTML
for pair in FAILING:FAIL FAILING_INACTIVE:WARN BLOCKED_DR_OWNERSHIP:WARN DISABLED_BY_CONFIG:WARN NOT_CONFIGURED:INFO NOT_ASSESSED:INFO OK:OK; do
  _v=${pair%%:*}; _lv=${pair#*:}
  mutate "srm-$_v" ".bestPractices.storageRepositoryMaintenance = \"$_v\""
  txt "srm-$_v"
  if grep -qE "^  \\[$_lv\\] +Repository maintenance:" "$WORK/srm-$_v.txt"; then ok "Repository maintenance $_v is [$_lv]"; else bad "Repository maintenance $_v" "expected [$_lv]: $(grep 'Repository maintenance:' "$WORK/srm-$_v.txt")"; fi
done

printf '\nPASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
