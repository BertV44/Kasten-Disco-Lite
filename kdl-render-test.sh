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
  _rn=$((${_rn:-0} + 1)); _rt="$WORK/rt.$$.$_rn"; mkdir -p "$_rt"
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
# every other warning: a cluster that refuses every read raises the RBAC, schema and fallback
# warnings; stdout must still be exactly the report
mkdir -p "$WORK/refbin"
for cli in kubectl oc; do
  cat > "$WORK/refbin/$cli" <<'EOS'
#!/bin/sh
for a in "$@"; do
  case "$a" in can-i) echo no; exit 1 ;; esac
done
case " $* " in
  *" get namespace "*) printf '%s\n' '{"metadata":{"name":"kasten-io"}}'; exit 0 ;;
esac
echo 'Error from server (Forbidden): forbidden: User "kdl" cannot read this resource' >&2
exit 1
EOS
  chmod +x "$WORK/refbin/$cli"
done
PATH="$WORK/refbin:$PATH" sh "$KDL" kasten-io --json > "$WORK/ref.out" 2> "$WORK/ref.err"
if jq -e '.kdlVersion' "$WORK/ref.out" >/dev/null 2>&1; then ok "--json on a cluster that refuses every read: stdout is one valid JSON document"; else bad "--json, all reads refused: stdout is not valid JSON" "$(head -c 200 "$WORK/ref.out")"; fi
_nw=$(grep -c '^\[WARN\]' "$WORK/ref.err")
if [ "$_nw" -gt 3 ]; then ok "the warnings of that run are on stderr ($_nw)"; else bad "warnings on stderr" "fewer than 4 warnings ($_nw)"; fi
# by construction: a stray write in a collection section lands on stderr, not in the report
sed 's/^NS_INVENTORY_COUNT=/echo STRAY-STDOUT-WRITE; printf "%s\\n" STRAY-PRINTF\
NS_INVENTORY_COUNT=/' "$KDL" > "$WORK/KDL-stray.sh"
KDL_CL="$WORK/cl" PATH="$WORK/clbin:$PATH" sh "$WORK/KDL-stray.sh" kasten-io --json > "$WORK/stray.out" 2> "$WORK/stray.err"
if jq -e '.kdlVersion' "$WORK/stray.out" >/dev/null 2>&1; then ok "a stray echo/printf in a collection section does not reach stdout"; else bad "stray write reached stdout" "$(head -c 200 "$WORK/stray.out")"; fi
has "the stray write is on stderr" "$WORK/stray.err" "STRAY-STDOUT-WRITE"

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

#### TEST item 5: a computation that fell back is NOT_ASSESSED in the three outputs
# 5a. the fallback injected in the JSON: five sections, terminal and HTML
mutate na0 '.policyAnalysis += {status: "NOT_ASSESSED", reason: "r1"}
  | .coverage.unprotectedNamespaces += {status: "NOT_ASSESSED", reason: "r2"}
  | .k10Configuration.policyExclusions += {status: "NOT_ASSESSED", reason: "r3"}
  | .namespaceProtectionStatus += {status: "NOT_ASSESSED", reason: "r4"}
  | .virtualization += {crdPresent: true, platform: "KubeVirt", version: "1.0", totalVMs: 2, vmsRunning: 1, vmsStopped: 1}
  | .virtualization.protection += {status: "NOT_ASSESSED", reason: "r5"}'
txt na0; html na0; render "$BASE" "$WORK/na-base.txt"
has "terminal: policy analysis not assessed" "$WORK/na0.txt" "Not assessed: the policy analysis could not be computed (r1)"
hasnt "terminal: no 'Empty policies: 0' for a failed analysis" "$WORK/na0.txt" "Empty policies:"
has "terminal: unprotected namespaces not assessed" "$WORK/na0.txt" "Not assessed: the list of unprotected namespaces could not be computed (r2)"
hasnt "terminal: no 'all application namespaces are protected'" "$WORK/na0.txt" "All application namespaces are protected"
has "terminal: policy exclusions not assessed" "$WORK/na0.txt" "Policy-level Exclusions (selector NotIn): not assessed (r3)"
has "terminal: namespace status not assessed" "$WORK/na0.txt" "Not assessed: the per-namespace protection status could not be computed (r4)"
hasnt "terminal: no namespace count for a failed status" "$WORK/na0.txt" "Application namespaces analyzed"
has "terminal: VM protection not assessed" "$WORK/na0.txt" "Protected VMs:      not assessed (r5)"
has "html: policy analysis not assessed" "$WORK/na0.html" "The policy analysis could not be computed (r1)"
hasnt "html: no analysis cards for a failed analysis" "$WORK/na0.html" "Total policies analysed"
has "html: unprotected namespaces not assessed" "$WORK/na0.html" "The list of unprotected namespaces could not be computed (r2)"
has "html: policy exclusions not assessed" "$WORK/na0.html" "The policy-level exclusions could not be computed (r3)"
has "html: namespace status not assessed" "$WORK/na0.html" "The per-namespace protection status could not be computed (r4)"
hasnt "html: no namespace cards for a failed status" "$WORK/na0.html" "Namespaces Analyzed"
has "html: VM protection not assessed" "$WORK/na0.html" "not assessed</span> <small>r5</small>"
hasnt "terminal, status OK: no 'Not assessed: the policy analysis'" "$WORK/na-base.txt" "Not assessed: the policy analysis"
# 5b. the failure provoked: a jq that fails on the call that computes the section
mkdir -p "$WORK/jqfail"
_realjq=$(command -v jq)
cat > "$WORK/jqfail/jq" <<EOS
#!/bin/sh
for a in "\$@"; do
  case "\$a" in *"\${KDL_JQ_FAIL:-@@never@@}"*) echo "jq: injected failure" >&2; exit 5 ;; esac
done
exec "$_realjq" "\$@"
EOS
chmod +x "$WORK/jqfail/jq"
kdl_fail() { # $1 = a string that only the failing call carries; $2 = output name
  KDL_JQ_FAIL="$1" KDL_CL="$WORK/cl" PATH="$WORK/jqfail:$WORK/clbin:$PATH" sh "$KDL" kasten-io --json --output "$WORK/$2.json" > "$WORK/$2.out" 2> "$WORK/$2.err"
}
kdl_fail pa_nslabeled.json fl-pa
kdl_fail pe_nslist.json fl-pe
kdl_fail unp_protected.json fl-unp
kdl_fail nsps_appns.json fl-nsp
for spec in 'fl-pa:.policyAnalysis' 'fl-pe:.k10Configuration.policyExclusions' 'fl-unp:.coverage.unprotectedNamespaces' 'fl-nsp:.namespaceProtectionStatus'; do
  _f=${spec%%:*}; _p=${spec#*:}
  if [ "$(jq -r "$_p.status" "$WORK/$_f.json" 2>/dev/null)" = NOT_ASSESSED ] && [ "$(jq -r "$_p.reason | length > 0" "$WORK/$_f.json" 2>/dev/null)" = true ]; then
    ok "json: a failed computation publishes $_p.status NOT_ASSESSED with a reason"
  else bad "json: $_p after a failed computation" "status $(jq -r "$_p.status" "$WORK/$_f.json" 2>&1 | head -c 80)"; fi
  txt "$_f"; html "$_f"
done
has "failed analysis, terminal" "$WORK/fl-pa.txt" "Not assessed: the policy analysis could not be computed"
has "failed analysis, html" "$WORK/fl-pa.html" "The policy analysis could not be computed"
has "failed exclusions, terminal" "$WORK/fl-pe.txt" "Policy-level Exclusions (selector NotIn): not assessed"
has "failed exclusions, html" "$WORK/fl-pe.html" "The policy-level exclusions could not be computed"
has "failed unprotected list, terminal" "$WORK/fl-unp.txt" "Not assessed: the list of unprotected namespaces could not be computed"
has "failed unprotected list, html" "$WORK/fl-unp.html" "The list of unprotected namespaces could not be computed"
if [ "$(jq -r '.bestPractices.namespaceProtection' "$WORK/fl-unp.json")" = NOT_ASSESSED ]; then ok "failed unprotected list: bestPractices.namespaceProtection is NOT_ASSESSED, not COMPLETE"; else bad "namespaceProtection after a failed list" "$(jq -r '.bestPractices.namespaceProtection' "$WORK/fl-unp.json")"; fi
if [ "$(jq -r '.coverage.protection.status' "$WORK/fl-unp.json")" = NOT_ASSESSED ]; then ok "failed unprotected list: coverage.protection.status is NOT_ASSESSED"; else bad "coverage.protection.status after a failed list" "$(jq -r '.coverage.protection.status' "$WORK/fl-unp.json")"; fi
has "failed namespace status, terminal" "$WORK/fl-nsp.txt" "Not assessed: the per-namespace protection status could not be computed"
has "failed namespace status, html" "$WORK/fl-nsp.html" "The per-namespace protection status could not be computed"
# the other sections of a failed run keep status OK
if [ "$(jq -r '.policyAnalysis.status + .namespaceProtectionStatus.status' "$WORK/fl-pe.json")" = OKOK ]; then ok "a failure in one computation does not mark the others"; else bad "isolation of the statuses" "$(jq -c '[.policyAnalysis.status, .namespaceProtectionStatus.status]' "$WORK/fl-pe.json")"; fi

#### D1: a failed-action message is cut on the raw text, never on the escaped one
rep() { awk -v n="$2" -v s="$1" 'BEGIN { for (i = 0; i < n; i++) printf "%s", s }'; }
_m301=$(rep '"' 301)
_m500=$(rep 'a"' 250)
for _fa in "fa1:$_m301" "fa2:$_m500"; do
  jq -c --arg m "${_fa#*:}" '.failedActionsTop5 = {count: 1, items: [{kind: "BackupAction", namespace: "app", policy: "p", timestamp: "2026-01-01T00:00:00Z", message: $m}]}' "$BASE" > "$WORK/${_fa%%:*}.json"
  html "${_fa%%:*}"
done
_q301=$(rep '&quot;' 301)
has "html: a 301-character message of quotes is shown whole" "$WORK/fa1.html" "<code>${_q301}</code>"
_a200=$(rep 'a&quot;' 200)
has "html: a 500-character message is cut at 400 visible characters" "$WORK/fa2.html" "<code>${_a200}$(printf '\342\200\246')</code>"
# no entity cut in the middle: every '&' of the cell opens a complete entity
_cell=$(grep -o '<code>a&quot;[^<]*</code>' "$WORK/fa2.html" | head -n 1)
_stray=$(printf '%s' "$_cell" | sed 's/&quot;//g' | grep -c '&')
if [ "$_stray" = 0 ]; then ok "html: no entity cut in the middle (500-character message)"; else bad "html: a cut entity" "$_cell"; fi
_cellv=$(printf '%s' "$_cell" | sed 's/<code>//; s/<\/code>//; s/&quot;/"/g')
if [ "$(printf '%s' "$_cellv" | wc -c | tr -d ' ')" = 403 ]; then ok "html: 400 visible characters plus the 3-byte ellipsis"; else bad "html: visible length" "$(printf '%s' "$_cellv" | wc -c) bytes"; fi

#### D4: the exclusions could not be computed: the figures derived from them are null, not a result
# A NotIn value that is not a valid regular expression makes the exclusion computation fail; the
# breakdown of the unprotected namespaces reads its result and must not print "0 excluded".
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected $2, got $3"; fi; }
mkdir -p "$WORK/cl-d4"
jq '.items += [{"metadata": {"name": "bar-x", "labels": {"kubernetes.io/metadata.name": "bar-x"}}}]' "$WORK/cl/namespaces.json" > "$WORK/cl-d4/namespaces.json"
cat > "$WORK/cl-d4/policies.json" <<'EOF'
{"items": [
 {"metadata": {"name": "p-excl", "namespace": "kasten-io"},
  "spec": {"frequency": "@daily", "retention": {"daily": 7},
           "selector": {"matchExpressions": [{"key": "k10.kasten.io/appNamespace", "operator": "In", "values": ["bar-*"]},
                                             {"key": "k10.kasten.io/appNamespace", "operator": "NotIn", "values": ["("]}]},
           "actions": [{"action": "backup"}]}}
]}
EOF
KDL_CL="$WORK/cl-d4" PATH="$WORK/clbin:$PATH" sh "$KDL" kasten-io --json --output "$WORK/d4.json" > "$WORK/d4.out" 2> "$WORK/d4.err"
if [ "$(jq -r '.k10Configuration.policyExclusions.status' "$WORK/d4.json" 2>/dev/null)" = NOT_ASSESSED ]; then
  ok "D4: the invalid NotIn pattern makes the policy exclusions NOT_ASSESSED"
  eq "D4: unprotectedBreakdown.status is NOT_ASSESSED" NOT_ASSESSED "$(jq -r '.coverage.unprotectedBreakdown.status' "$WORK/d4.json")"
  eq "D4: excludedByPolicy, deliberatelyExcluded, actionable, actionableNamespaces are null" "null null null null" \
     "$(jq -r '.coverage.unprotectedBreakdown | [.excludedByPolicy, .deliberatelyExcluded, .actionable, .actionableNamespaces] | map(tostring) | join(" ")' "$WORK/d4.json")"
  eq "D4: the unprotected count itself is still published" "1" "$(jq -r '.coverage.unprotectedNamespaces.count' "$WORK/d4.json")"
  txt d4; html d4
  hasnt "D4: terminal never says 'N actionable of'" "$WORK/d4.txt" "actionable of"
  hasnt "D4: terminal never prints a null actionable count" "$WORK/d4.txt" "Actionable: null"
  has "D4: terminal says the split is not assessed" "$WORK/d4.txt" "Excluded and actionable: not assessed"
  has "D4: terminal best practice line says actionable not assessed" "$WORK/d4.txt" "GAPS DETECTED (1 total, actionable not assessed)"
  hasnt "D4: html never says 0 deliberately excluded" "$WORK/d4.html" "0 deliberately excluded"
  hasnt "D4: html never says 0 actionable" "$WORK/d4.html" "0 actionable"
  has "D4: html says the split is not assessed" "$WORK/d4.html" "is <strong>not assessed</strong>"
  has "D4: html table row says actionable not assessed" "$WORK/d4.html" "actionable not assessed"
else
  bad "D4: the invalid NotIn pattern did not make the exclusions NOT_ASSESSED" "$(jq -r '.k10Configuration.policyExclusions.status' "$WORK/d4.json" 2>&1 | head -c 100); see $WORK/d4.err"
fi

#### D5: the HTML tables read the keys the JSON publishes
mutate d5 '.policyAnalysis.emptyPolicies = [{name: "pol-empty-x", displayName: "pol-empty-x", namespace: "kasten-io", selectorKind: "matchNames", targetedCount: 1, effectiveCount: 0, nonExistingReferences: ["gone-ns"]}]
  | .policyAnalysis.policiesWithNonExistingReferences = [{name: "pol-dead-y", nonExistingReferences: ["gone-ns-2"]}]
  | .policyAnalysis.summary.emptyCount = 1 | .policyAnalysis.summary.withNonExistingNsCount = 1'
html d5
has "D5: the empty-policies table has its row" "$WORK/d5.html" "<td><strong>pol-empty-x</strong></td>"
has "D5: the non-existing-references table has its row" "$WORK/d5.html" "<td><strong>pol-dead-y</strong></td>"
has "D5: ... with the reference" "$WORK/d5.html" "<code>gone-ns-2</code>"

#### D6: the hero counts what the terminal prints; N/A is not a finding
bpcount() { # NAME -> "heroWarn heroCrit terminalWarn terminalFail"
  _hw=$(sed -n 's/.*<div class="finding warn"><span class="n">\([0-9]*\)<\/span>.*/\1/p' "$WORK/$1.html" | head -n 1)
  _hc=$(sed -n 's/.*<div class="finding crit"><span class="n">\([0-9]*\)<\/span>.*/\1/p' "$WORK/$1.html" | head -n 1)
  _tw=$(awk '/Best Practices Compliance/ {p=1} /Discovery completed/ {p=0} p && /^  \[WARN\]/' "$WORK/$1.txt" | wc -l | tr -d ' ')
  _tc=$(awk '/Best Practices Compliance/ {p=1} /Discovery completed/ {p=0} p && /^  \[FAIL\]/' "$WORK/$1.txt" | wc -l | tr -d ' ')
  echo "$_hw $_hc $_tw $_tc"
}
html bp0
_bc=$(bpcount bp0)
if [ "$(echo "$_bc" | awk '{ print ($1 == $3 && $2 == $4) ? "same" : "differ" }')" = same ]; then ok "D6: hero Warnings and Critical equal the [WARN] and [FAIL] lines ($_bc)"; else bad "D6: hero and terminal count differently" "hero warn/crit, terminal warn/fail: $_bc"; fi
mutate d6 '.bestPractices.vmProtection = "N/A" | .bestPractices.vmSnapshotConsistency = "N/A"'
html d6; txt d6
_bc=$(bpcount d6)
if [ "$(echo "$_bc" | awk '{ print ($1 == $3 && $2 == $4) ? "same" : "differ" }')" = same ]; then ok "D6: two N/A checks: hero and terminal agree ($_bc)"; else bad "D6: two N/A checks counted as warnings" "hero warn/crit, terminal warn/fail: $_bc"; fi
_nvm=$(awk '/Best Practices Compliance/ {p=1} p && /^  \[INFO\] +VM/ {n++} END {print n+0}' "$WORK/d6.txt")
if [ "$_nvm" = 2 ]; then ok "D6: the terminal prints the two N/A VM checks as [INFO]"; else bad "D6: terminal level of the N/A VM checks" "$_nvm [INFO] lines"; fi

#### D8: an unreadable preset has no name, and the report says null
mutate d8 '.policyPresets = {count: 1, status: "PARTIAL", unreadable: 1, reason: null, items: [{name: null, frequency: null, retention: null, exports: [], unreadable: true}]}'
txt d8; html d8
has "D8: the terminal says the preset has no name, not null" "$WORK/d8.txt" "(unreadable preset, no name)"
hasnt "D8: the terminal never prints '- null'" "$WORK/d8.txt" "- null"

#### D9: a pod without a phase
mutate d9 '.k10Resources.pods = [{name: "pod-nophase", status: null, containers: []}] | .k10Resources.summary.totalPods = 1'
txt d9
has "D9: a pod with no phase prints [unknown]" "$WORK/d9.txt" "- pod-nophase [unknown]"
hasnt "D9: never [null]" "$WORK/d9.txt" "[null]"
# the NOT_ASSESSED reason the shared fallback publishes carries no nested parentheses
mutate d9b '.policyAnalysis += {status: "NOT_ASSESSED", reason: "the computation failed with a jq error; the values published here are placeholders, not a measurement"}'
txt d9b
if grep -q 'could not be computed (.*(.*)' "$WORK/d9b.txt"; then bad "D9: nested parentheses in the NOT_ASSESSED line" "$(grep 'could not be computed' "$WORK/d9b.txt")"; else ok "D9: no nested parentheses in the NOT_ASSESSED line"; fi

#### D10: no text of a best-practice line contradicts its level
# 'optional' is only ever written on an [INFO] line, in the terminal; the severity cell of the
# HTML row is the catalog's level for every check
txt bp0
_opt=$(awk '/Best Practices Compliance/ {p=1} /Discovery completed/ {p=0} p && /optional/ && !/^  \[INFO\]/' "$WORK/bp0.txt" | head -n 3)
if [ -z "$_opt" ]; then ok "D10: 'optional' appears only on [INFO] lines"; else bad "D10: 'optional' on a [WARN] or [FAIL] line" "$_opt"; fi
has "D10: the Namespace Protection line carries the HTML's wording" "$WORK/bp0.txt" "GAPS DETECTED ("
_sevbad=""
for pair in 'Disaster Recovery:disasterRecovery' 'Authentication:authentication' 'Immutability:immutability' 'KMS Encryption:encryption' \
            'Namespace Protection:namespaceProtection' 'Resource Limits:resourceLimits' 'Policy Presets:policyPresets' 'Monitoring:monitoring' \
            'Audit Logging:auditLogging' 'Snapshot Retention (high):snapshotRetentionHigh' 'Fast Local Recovery:snapshotRetentionZero' \
            'Export Retention:exportRetentionExplicit' 'Cluster-scoped Resources:clusterScopedResources' 'Export Coverage:policiesWithoutExport' \
            'K10 Infrastructure Volumes:k10InfraVolumeAccessMode' 'Residual Snapshots:residualSnapshots'; do
  _row=${pair%%:*}; _key=${pair#*:}
  _want=$(jq -r --arg k "$_key" '.bestPracticesCatalog[] | select(.key == $k) | .severity' "$WORK/bp0.json")
  case "$_want" in crit) _cls=sev-critical ;; warn) _cls=sev-warning ;; *) _cls=sev-optional ;; esac
  _got=$(grep -F -A1 "<td><strong>$_row</strong></td>" "$WORK/bp0.html" | sed -n 's/.*<td class="\(sev-[a-z]*\)">.*/\1/p' | head -n 1)
  if [ "$_got" != "$_cls" ]; then _sevbad="$_sevbad [$_row: $_got, catalog $_want]"; fi
done
if [ -z "$_sevbad" ]; then ok "D10: the severity cell of every HTML row is the catalog's level"; else bad "D10: severity cell differs from the catalog" "$_sevbad"; fi

printf '\nPASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
