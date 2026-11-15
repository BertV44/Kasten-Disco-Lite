#!/bin/sh
# kdl-anonymize-test.sh -- offline regression test for `KDL.sh --anonymize`.
#
# MAINTAINER TOOLING, not part of the deliverable: kept off `main`, pushed on
# the dev branch, like the other kdl-*-test.sh harnesses.
#
# The anonymization functions are extracted from KDL.sh itself (so the test runs
# the shipped code), then fed a synthetic report full of the cases that corrupt
# naive implementations: short common names (`app`, `test`) inside prose, names
# nested in standard names, URLs, IPs, UUIDs, label maps, RBAC subjects, globs.
#
# Usage:  sh kdl-anonymize-test.sh      (next to KDL.sh)
set -eu

SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
KDL="$SELF_DIR/KDL.sh"
[ -f "$KDL" ] || { echo "KDL.sh not found next to this script" >&2; exit 3; }
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 3; }

WORK=$(mktemp -d -t kdlanon.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0; N=0
ok()   { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n         expected: %s\n         actual:   %s\n' "$1" "$2" "$3"; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
ne()   { if [ "$2" != "$3" ]; then ok "$1"; else bad "$1" "different values" "both: $2"; fi; }
has()  { if printf '%s' "$3" | grep -q -F -- "$2"; then ok "$1"; else bad "$1" "contains: $2" "$(printf '%s' "$3" | head -c 300)"; fi; }
hasnt(){ if printf '%s' "$3" | grep -q -F -- "$2"; then bad "$1" "must NOT contain: $2" "found it"; else ok "$1"; fi; }

# --- the shipped functions, extracted from KDL.sh ---
awk '/^_anon_write_programs\(\) \{/ {p=1} p {print} /^anonymize_report\(\) \{/ {f=1} f && /^\}/ {exit}' "$KDL" > "$WORK/fns.sh"
[ -s "$WORK/fns.sh" ] || { echo "cannot extract the anonymization functions from KDL.sh" >&2; exit 3; }

# anon IN OUT [SALT] [MAP]
anon() {
  ( N=$((N+1)); TEMP_DIR="$WORK/t.$N"; mkdir -p "$TEMP_DIR"
    ANON_SALT="${3-}"; ANON_MAP="${4-}"
    warn() { echo "[WARN] $*" >&2; }
    # shellcheck disable=SC1090
    . "$WORK/fns.sh"
    anonymize_report "$1" "$2" 2>"$TEMP_DIR/err"; rc=$?
    cp "$TEMP_DIR/err" "$2.err" 2>/dev/null || true
    cp "$TEMP_DIR/anon/map.json" "$2.map" 2>/dev/null || true
    rm -rf "$TEMP_DIR"; exit $rc )
}

cat > "$WORK/fx.json" <<'EOF'
{
  "kdlVersion": "2.7.3",
  "kastenVersion": "9.0.10",
  "platform": "OpenShift",
  "policies": {
    "items": [
      {"name": "test", "namespace": "kasten-io", "selector": {"matchExpressions": [{"key": "k10.kasten.io/appNamespace", "operator": "In", "values": ["app", "prod-*", "monitoring"]}, {"key": "team", "operator": "In", "values": ["payments", "true"]}], "matchLabels": {"env": "prod", "tier": "gold", "k10.kasten.io/appName": "app"}}, "actions": ["backup", "export"]},
      {"name": "dev", "namespace": "kasten-io", "selector": "all", "actions": ["backup"]}
    ]
  },
  "coverage": {
    "unprotectedNamespaces": {"count": 3, "items": ["app", "monitoring", "openshift-monitoring"]},
    "namespacesInventory": {"items": [
      {"name": "app", "labels": {"kubernetes.io/metadata.name": "app", "team": "payments", "name": "app", "pod-security.kubernetes.io/enforce": "baseline", "olm.operatorgroup.uid/3f525019-ef15-42bc-a293-7b84b5259e78": ""}},
      {"name": "monitoring", "labels": {"kubernetes.io/metadata.name": "monitoring"}},
      {"name": "openshift-monitoring", "labels": {"kubernetes.io/metadata.name": "openshift-monitoring"}},
      {"name": "default", "labels": {}}
    ]},
    "note": "Scope: app policies only. The namespace app is not the application. Retry app. Not app-x nor x-app nor app_y nor apply/application/happy; test, a test-run, latest and prod-1. In x-monitoring-y and openshift-monitoring. See https://docs.kasten.io/latest/ and https://minio.corp.example.com:9000/bucket/k10/x?y=1 or s3://HOST/path from 10.20.30.40:6443, 10.20.30.4 and 10.20.30.40 (not 1.2.3 nor v9.0.10.1). Contact ops@acme-corp.example.com. Node worker-1.apps.lab.home failed; api.lab.home too. uuid 3f525019-ef15-42bc-a293-7b84b5259e78."
  },
  "profiles": {"items": [{"name": "s3-prod", "endpoint": "https://s3.corp.example.com", "region": "us-east-1", "bucket": "acme-backups"}, {"name": "az", "endpoint": "N/A", "region": "westeurope"}]},
  "k10Configuration": {"dashboardAccess": {"method": "Route", "host": "k10.apps.lab.home"}, "clusterName": "acme-prod-cluster", "security": {"authentication": {"details": "https://login.corp.example.com/realms/acme"}}},
  "virtualization": {"vms": [{"name": "db-vm-01", "namespace": "app", "vmLabels": {"owner": "dba-team", "backup": "daily"}}], "protection": {"unprotectedVmList": ["app/db-vm-01", "monitoring/zz"]}},
  "k10Rbac": {"subjects": {"items": [{"kind": "User", "name": "alice@acme-corp.example.com", "namespace": null}, {"kind": "Group", "name": "acme:admins"}, {"kind": "ServiceAccount", "name": "aggregatedapis-svc", "namespace": "kasten-io"}, {"kind": "ServiceAccount", "name": "ci-bot", "namespace": "app"}]}},
  "license": {"licenses": [{"customer": "ACME Corporation", "id": "acme-0b2c3d4e-0000-4000-8000-123456789abc", "secret": "my-license"}]},
  "storageRepositories": {"items": [{"name": "kopia-volumedata-repository-aaaaaaaaaa", "profile": "s3-prod", "procedureError": "unable to open repository s3://HOST/k10/UUID: NoSuchBucket for app in test"}], "note": "Kopia repositories used for exports"},
  "volumeSnapshotClasses": {"items": [{"name": "acme-fast", "driver": "ebs.csi.aws.com"}], "provisionerClassification": {"items": [{"provisioner": "ebs.csi.aws.com", "class": "csi"}]}},
  "bestPractices": {"namespaceProtection": "GAPS_DETECTED"},
  "numbers": {"count": 12, "ratio": 1.5, "flag": true, "nothing": null}
}
EOF

cat > "$WORK/equiv.jq" <<'EOF'
def lm: ["labels","matchLabels","vmLabels","annotations","nodeSelector"];
def underlabel($p): any($p[]; (type == "string") and (. as $k | (lm | index($k)) != null));
def pthsig($d): [$d | paths | select(underlabel(.) | not)];
($a[0] | del(.anonymized)) as $A | ($b[0] | del(.anonymized)) as $B
| pthsig($A) as $PA | pthsig($B) as $PB
| [ $PA[] | . as $p | {x: ($A | getpath($p)), y: ($B | getpath($p))} ] as $L
| ((($PA - $PB) | length) + (($PB - $PA) | length)
   + ([ $L[] | select((.x | type) != (.y | type)) ] | length)
   + ([ $L[] | select(((.x | type) | IN("string", "object", "array") | not) and .x != .y) ] | length))
EOF

cat > "$WORK/reverse.jq" <<'EOF'
def inv($t): reduce ($t | to_entries[]) as $e ({}; .[$e.value] = $e.key);
($m[0]) as $M | (inv($M.ids) + inv($M.labv) + inv($M.labk)) as $R
# a URL loses its path, query and credentials by design: compare without them
| def nopath: gsub("(?<u>://[^/\\s]+)[^\\s\"'<>(){},;|\\[\\]]*"; .u);
  def back: gsub("(?<p>(?<![A-Za-z0-9])([a-z]+-[0-9]{4,6}(\\.example\\.invalid|@example\\.invalid)?|10\\.[0-9]+\\.[0-9]+\\.[0-9]+|00000000-0000-4000-8000-[0-9a-f]{12})(?![A-Za-z0-9]))"; ($R[.p] // .p));
  ($a[0] | del(.anonymized)) as $A | ($b[0] | del(.anonymized)) as $B
| [ $A | paths(type == "string") ] as $P
| [ $P[] | . as $p
    | select(any($p[]; (type == "string") and (. == "labels" or . == "matchLabels" or . == "vmLabels")) | not)
    | select(($A | getpath($p) | nopath) != ($B | getpath($p) | back | nopath)) ] | length
EOF

echo "== synthetic report, random salt =="
anon "$WORK/fx.json" "$WORK/o1.json"
jq -e . "$WORK/o1.json" >/dev/null && ok "anonymized report is valid JSON" || bad "valid JSON" "ok" "invalid"
OUT=$(cat "$WORK/o1.json")
eq "structure, numbers, statuses unchanged (paths, types, non-string values)" 0 \
   "$(jq -n --slurpfile a "$WORK/fx.json" --slurpfile b "$WORK/o1.json" -f "$WORK/equiv.jq")"
eq "lossless: inverse of the map restores every string" 0 \
   "$(jq -n --slurpfile a "$WORK/fx.json" --slurpfile b "$WORK/o1.json" --slurpfile m "$WORK/o1.json.map" -f "$WORK/reverse.jq")"
for s in db-vm-01 ci-bot s3-prod acme-backups acme-prod-cluster corp.example.com lab.home \
         10.20.30.40 10.20.30.4 0b2c3d4e 3f525019 alice acme-corp ACME dba-team payments \
         my-license acme-fast kopia-volumedata-repository-aaaaaaaaaa minio acme:admins \
         realms/acme worker-1; do
  hasnt "original gone: $s" "$s" "$OUT"
done
has "standard namespace kept (default)" '"name": "default"' "$OUT"
has "standard name kept inside prose (openshift-monitoring)" "and openshift-monitoring." "$OUT"
has "standard K10 service account kept" '"aggregatedapis-svc"' "$OUT"
has "CSI driver kept" '"driver": "ebs.csi.aws.com"' "$OUT"
has "standard region kept" '"region": "us-east-1"' "$OUT"
has "custom domain URL path dropped, docs URL kept" "https://docs.kasten.io/latest/" "$OUT"
has "already-masked scheme://HOST kept" "s3://HOST/path" "$OUT"
has "infra label key kept" '"pod-security.kubernetes.io/enforce": "baseline"' "$OUT"
has "label map key kept (kubernetes.io/metadata.name)" '"kubernetes.io/metadata.name"' "$OUT"
NSP=$(jq -r '.coverage.namespacesInventory.items[0].name' "$WORK/o1.json")
has "ns pseudonym format" "ns-" "$NSP"
NOTE=$(jq -r '.coverage.note' "$WORK/o1.json")
has "short name replaced when it stands alone (the namespace NS is)" "The namespace $NSP is not the application. Retry $NSP." "$NOTE"
has "short name untouched inside app-x, x-app, app_y, apply, application, happy" \
    "Not app-x nor x-app nor app_y nor apply/application/happy;" "$NOTE"
has "short name untouched in test-run and latest" "a test-run, latest and prod-1." "$NOTE"
hasnt "no word corrupted by a name (no pseudonym glued to a letter)" "$(printf '%sply' "$NSP")" "$NOTE"
has "long name replaced when embedded (x-monitoring-y)" "In x-ns-" "$NOTE"
has "glob keeps its wildcard on the replaced literal" '-*"' "$(jq -c '.policies.items[0].selector.matchExpressions[0].values' "$WORK/o1.json")"
has "IPv4 with port" ":6443" "$NOTE"
has "host under a learned domain replaced (worker-1.apps.lab.home)" "Node host-" "$NOTE"
has "URL keeps scheme and port, drops path" ".example.invalid:9000 or" "$NOTE"
has "e-mail replaced" "@example.invalid." "$NOTE"
has "UUID replaced by a v4-shaped pseudonym" "uuid 00000000-0000-4000-8000-" "$NOTE"
has "RBAC user pseudonym" '"name": "user-' "$OUT"
has "RBAC group pseudonym" '"name": "group-' "$OUT"
has "custom label key replaced" '"label-' "$OUT"
has "custom label value replaced" '"lval-' "$OUT"
has "license id replaced" '"id": "license-' "$OUT"
has "error text: names replaced, scheme://HOST kept" "s3://HOST/k10/UUID: NoSuchBucket for " "$(jq -r '.storageRepositories.items[0].procedureError' "$WORK/o1.json")"
eq "anonymized block" "true random false" "$(jq -r '.anonymized | "\(.enabled) \(.saltMode) \(.stable)"' "$WORK/o1.json")"
hasnt "no salt in the report" "salt\"" "$(jq -c '.anonymized | keys' "$WORK/o1.json")"

echo "== salts =="
anon "$WORK/fx.json" "$WORK/s1.json" "s3cret-A" "$WORK/map1.json"
anon "$WORK/fx.json" "$WORK/s2.json" "s3cret-A"
anon "$WORK/fx.json" "$WORK/s3.json" "s3cret-B"
eq "same salt, same report" "$(cat "$WORK/s1.json")" "$(cat "$WORK/s2.json")"
ne "other salt, other pseudonyms" "$(jq -c '.coverage.namespacesInventory.items' "$WORK/s1.json")" "$(jq -c '.coverage.namespacesInventory.items' "$WORK/s3.json")"
eq "salted run flagged stable" "supplied true" "$(jq -r '.anonymized | "\(.saltMode) \(.stable)"' "$WORK/s1.json")"
hasnt "salt not written to the report" "s3cret" "$(cat "$WORK/s1.json")"
hasnt "salt not written to the map" "s3cret" "$(cat "$WORK/map1.json")"
eq "map file mode" 600 "$(stat -c '%a' "$WORK/map1.json" 2>/dev/null || stat -f '%Lp' "$WORK/map1.json")"
has "map file carries a warning" '"warning"' "$(cat "$WORK/map1.json")"
eq "map maps a name to its pseudonym" "$(jq -r '.coverage.namespacesInventory.items[0].name' "$WORK/s1.json")" "$(jq -r '.ids.app' "$WORK/map1.json")"
eq "salted pseudonyms: structure unchanged" 0 \
   "$(jq -n --slurpfile a "$WORK/fx.json" --slurpfile b "$WORK/s1.json" -f "$WORK/equiv.jq")"
eq "salted pseudonyms: lossless" 0 \
   "$(jq -n --slurpfile a "$WORK/fx.json" --slurpfile b "$WORK/s1.json" --slurpfile m "$WORK/map1.json" -f "$WORK/reverse.jq")"
# the pseudonym of a name does not depend on the other names of the report
jq '.coverage.namespacesInventory.items += [{"name":"extra-ns-xyz","labels":{}}]' "$WORK/fx.json" > "$WORK/fx2.json"
anon "$WORK/fx2.json" "$WORK/s4.json" "s3cret-A"
eq "salted pseudonym stable when the report gains an identifier" \
   "$(jq -r '.coverage.namespacesInventory.items[0].name' "$WORK/s1.json")" \
   "$(jq -r '.coverage.namespacesInventory.items[0].name' "$WORK/s4.json")"

echo "== structural positions survive a customer name equal to KDL's own words =="
cat > "$WORK/st.json" <<'EOF'
{
  "kdlVersion": "2.8.0",
  "multiCluster": {"role": "primary", "clusterName": "acme-prod"},
  "bestPracticesCatalog": [{"key": "monitoring", "severity": "info", "text": "monitoring is not configured"}, {"key": "authentication", "severity": "crit", "text": "x"}, {"key": "encryption", "severity": "info", "text": "x"}],
  "severityGateRules": [{"code": "csi", "kind": "state", "summary": "live volumedata primary"}],
  "schedulerStateRules": [{"kind": "state", "code": "monitoring", "detail": "authentication"}],
  "bestPractices": {"monitoring": "WARN", "authentication": "OK", "encryption": "OK"},
  "storageRepositories": {"items": [{"name": "kopia-volumedata-repository-abc", "appNamespaceState": "live", "kind": "volumedata", "namespace": "volumedata", "profile": "s3-prod"}]},
  "volumeSnapshotClasses": {"provisionerClassification": {"items": [{"provisioner": "ebs.csi.aws.com", "class": "csi", "storageClasses": ["csi"]}]}},
  "coverage": {"unprotectedNamespaces": {"count": 7, "items": ["monitoring", "authentication", "encryption", "primary", "live", "csi", "volumedata"]},
    "note": "monitoring is not configured; namespace monitoring has no backup. Retry in 'monitoring' or ns/monitoring."},
  "profiles": {"items": [{"name": "s3-prod", "region": "us-east-1"}]}
}
EOF
anon "$WORK/st.json" "$WORK/st.out" "salt-st"
SO=$(cat "$WORK/st.out")
for c in bestPracticesCatalog severityGateRules schedulerStateRules bestPractices; do
  eq "KDL-authored $c unchanged" "$(jq -c ".$c" "$WORK/st.json")" "$(jq -c ".$c" "$WORK/st.out")"
done
eq "multiCluster.role (enumeration) unchanged" primary "$(jq -r '.multiCluster.role' "$WORK/st.out")"
eq "appNamespaceState (enumeration) unchanged" live "$(jq -r '.storageRepositories.items[0].appNamespaceState' "$WORK/st.out")"
eq "provisionerClassification.class (enumeration) unchanged" csi "$(jq -r '.volumeSnapshotClasses.provisionerClassification.items[0].class' "$WORK/st.out")"
eq "repository kind (enumeration) unchanged" volumedata "$(jq -r '.storageRepositories.items[0].kind' "$WORK/st.out")"
eq "the customer namespaces at identifier positions are all replaced" 0 \
   "$(jq '[.coverage.unprotectedNamespaces.items[] | select(test("^ns-[0-9]{6}$") | not)] | length' "$WORK/st.out")"
eq "storageClasses list: customer name replaced" 0 \
   "$(jq '[.volumeSnapshotClasses.provisionerClassification.items[0].storageClasses[] | select(test("^(sc|ns)-[0-9]{6}$") | not)] | length' "$WORK/st.out")"
eq "namespace key at a repository: replaced" 0 \
   "$(jq '[.storageRepositories.items[0].namespace | select(test("^ns-[0-9]{6}$") | not)] | length' "$WORK/st.out")"
SNOTE=$(jq -r '.coverage.note' "$WORK/st.out")
has "bare KDL word in prose untouched (monitoring is not configured)" "monitoring is not configured;" "$SNOTE"
has "name after the word namespace replaced" "namespace ns-" "$SNOTE"
has "quoted name replaced" "in 'ns-" "$SNOTE"
has "name after ns/ replaced" "or ns/ns-" "$SNOTE"
hasnt "no 'monitoring' left after 'namespace '" "namespace monitoring" "$SNOTE"
# kdl-diff on a pair of anonymized reports (same salt) finds the same regression as on the raw pair
jq '.bestPractices.authentication = "NOT_CONFIGURED"' "$WORK/st.json" > "$WORK/st2.json"
anon "$WORK/st2.json" "$WORK/st2.out" "salt-st"
DR=$(sh "$SELF_DIR/kdl-diff.sh" "$WORK/st.json" "$WORK/st2.json" --no-color 2>&1 || true)
DA=$(sh "$SELF_DIR/kdl-diff.sh" "$WORK/st.out" "$WORK/st2.out" --no-color 2>&1 || true)
has "kdl-diff, raw pair: authentication regression" "[REGRESSION] authentication: OK" "$DR"
has "kdl-diff, anonymized pair: authentication regression" "[REGRESSION] authentication: OK" "$DA"

echo "== post-check: a changed non-identifier position is refused =="
mkdir -p "$WORK/pc"
( TEMP_DIR="$WORK/pc"; mkdir -p "$TEMP_DIR/anon"; warn() { :; }
  # shellcheck disable=SC1090
  . "$WORK/fns.sh"; _anon_write_programs "$TEMP_DIR/anon" ) 2>/dev/null || true
# vcheck RAW ANON [MAP]: the post-check (pass4.jq, written by _anon_write_programs) on a pair;
# MAP defaults to ANON.map, then to the map of st.out (the .bad files are mutations of it)
vcheck() {
  _vm=${3-"$2.map"}; [ -f "$_vm" ] || _vm="$WORK/st.out.map"
  jq -rn --slurpfile raw "$1" --slurpfile anon "$2" --slurpfile map "$_vm" --arg k10ns "" -f "$WORK/pc/anon/pass4.jq" 2>&1
}
eq "post-check: a faithful anonymization has no violation" "" "$(vcheck "$WORK/st.json" "$WORK/st.out")"
jq '.multiCluster.role = "ns-000001"' "$WORK/st.out" > "$WORK/st.bad1"
has "post-check: enumeration rewritten -> violation" ".multiCluster.role" "$(vcheck "$WORK/st.json" "$WORK/st.bad1")"
jq '.bestPracticesCatalog[0].key = "ns-000001"' "$WORK/st.out" > "$WORK/st.bad2"
has "post-check: catalog key rewritten -> violation" "bestPracticesCatalog[0].key" "$(vcheck "$WORK/st.json" "$WORK/st.bad2")"
jq '.bestPractices.monitoring = "ns-000001"' "$WORK/st.out" > "$WORK/st.bad3"
has "post-check: status rewritten -> violation" ".bestPractices.monitoring" "$(vcheck "$WORK/st.json" "$WORK/st.bad3")"
jq '.coverage.unprotectedNamespaces.count = 8' "$WORK/st.out" > "$WORK/st.bad4"
has "post-check: number changed -> violation" "unprotectedNamespaces.count" "$(vcheck "$WORK/st.json" "$WORK/st.bad4")"
jq 'del(.coverage.note)' "$WORK/st.out" > "$WORK/st.bad5"
has "post-check: a key dropped -> violation" "keys added or removed" "$(vcheck "$WORK/st.json" "$WORK/st.bad5")"

echo "== customer names equal to K10 service words are anonymized =="
cat > "$WORK/k10w.json" <<'EOF'
{
  "kdlVersion": "2.8.0",
  "coverage": {"unprotectedNamespaces": {"count": 8, "items": ["frontend", "gateway", "logging", "backup", "system", "restore", "state", "catalog-prod1"]}},
  "policies": {"items": [{"name": "frontend", "namespace": "kasten-io"}, {"name": "k10-disaster-recovery-policy", "namespace": "kasten-io"}, {"name": "gateway-bak", "namespace": "kasten-io"}]},
  "profiles": {"items": [{"name": "openshift-vault", "endpoint": "https://vault.corp.example.com", "bucket": "catalog"}]},
  "k10Resources": {"pods": [{"name": "gateway-656496dd7f-fdcxr", "component": "gateway", "containers": [{"name": "gateway"}, {"name": "catalog-svc"}, {"name": "state"}]}]},
  "k10InfraVolumes": {"items": [{"name": "prometheus-server"}, {"name": "catalog-pv-claim"}]},
  "k10Rbac": {"subjects": {"items": [{"kind": "ServiceAccount", "name": "gateway", "namespace": "kasten-io"}, {"kind": "ServiceAccount", "name": "gateway", "namespace": "app"}, {"kind": "ServiceAccount", "name": "state-svc", "namespace": "kasten-io"}]}},
  "license": {"licenses": [{"customer": "starter-license", "secret": "k10-license-k5rhn", "id": "abc-123"}]},
  "residualSnapshots": {"items": [{"name": "openshift-etcd-scheduled-7dqdn"}, {"name": "frontend-scheduled-4wswx"}]},
  "storageClasses": {"items": [{"name": "default"}, {"name": "gateway"}]}
}
EOF
anon "$WORK/k10w.json" "$WORK/k10w.out" "salt-k"
KO=$(cat "$WORK/k10w.out")
eq "each customer namespace named like a K10 word is replaced (frontend gateway logging backup system restore state catalog-prod1)" 0 \
   "$(jq '[.coverage.unprotectedNamespaces.items[] | select(test("^ns-[0-9]{6}$") | not)] | length' "$WORK/k10w.out")"
eq "policy frontend is replaced (same pseudonym as the namespace of that name)" \
   "$(jq -r '.coverage.unprotectedNamespaces.items[0]' "$WORK/k10w.out")" "$(jq -r '.policies.items[0].name' "$WORK/k10w.out")"
eq "K10 disaster-recovery policy kept" k10-disaster-recovery-policy "$(jq -r '.policies.items[1].name' "$WORK/k10w.out")"
eq "profile openshift-vault is replaced (a customer profile is not standard by prefix)" 0 \
   "$(jq '[.profiles.items[0].name | select(test("^profile-[0-9]{6}$") | not)] | length' "$WORK/k10w.out")"
eq "K10 pod name kept" gateway-656496dd7f-fdcxr "$(jq -r '.k10Resources.pods[0].name' "$WORK/k10w.out")"
eq "K10 containers kept (component words, in the K10 pods section)" "gateway catalog-svc state" \
   "$(jq -r '.k10Resources.pods[0].containers | map(.name) | join(" ")' "$WORK/k10w.out")"
eq "K10 infra volume prometheus-server kept, other volume replaced" "prometheus-server" "$(jq -r '.k10InfraVolumes.items[0].name' "$WORK/k10w.out")"
eq "customer PVC catalog-pv-claim replaced" 0 \
   "$(jq '[.k10InfraVolumes.items[1].name | select(test("^pvc-[0-9]{6}$") | not)] | length' "$WORK/k10w.out")"
eq "K10 service account gateway (namespace kasten-io) kept" gateway "$(jq -r '.k10Rbac.subjects.items[0].name' "$WORK/k10w.out")"
eq "customer service account gateway (namespace app) replaced" 0 \
   "$(jq '[.k10Rbac.subjects.items[1].name | select(test("^(sa|ns)-[0-9]{6}$") | not)] | length' "$WORK/k10w.out")"
eq "K10 service account state-svc kept" state-svc "$(jq -r '.k10Rbac.subjects.items[2].name' "$WORK/k10w.out")"
eq "K10 license names kept (starter-license, k10-license-xxxxx)" "starter-license k10-license-k5rhn" \
   "$(jq -r '.license.licenses[0] | "\(.customer) \(.secret)"' "$WORK/k10w.out")"
eq "openshift-* restore point kept, customer restore point replaced" "openshift-etcd-scheduled-7dqdn" "$(jq -r '.residualSnapshots.items[0].name' "$WORK/k10w.out")"
eq "customer restore point frontend-scheduled-4wswx replaced" 0 \
   "$(jq '[.residualSnapshots.items[1].name | select(test("frontend"))] | length' "$WORK/k10w.out")"
eq "StorageClass default kept, StorageClass gateway replaced" "default" "$(jq -r '.storageClasses.items[0].name' "$WORK/k10w.out")"
eq "customer StorageClass gateway replaced" 0 "$(jq '[.storageClasses.items[1].name | select(test("gateway"))] | length' "$WORK/k10w.out")"
# the namespace KDL was run against is standard whatever its name
cat > "$WORK/k10ns.json" <<'EOF'
{"coverage": {"unprotectedNamespaces": {"items": ["kasten", "app"]}}, "k10Resources": {"pods": [{"name": "x", "namespace": "kasten"}]}}
EOF
( NAMESPACE=kasten; export NAMESPACE; N=$((N+1)); TEMP_DIR="$WORK/t.k$N"; mkdir -p "$TEMP_DIR"; ANON_SALT=s; ANON_MAP=""
  warn() { :; }
  # shellcheck disable=SC1090
  . "$WORK/fns.sh"; anonymize_report "$WORK/k10ns.json" "$WORK/k10ns.out" 2>/dev/null )
eq "the K10 namespace is kept whatever its name" "kasten" "$(jq -r '.k10Resources.pods[0].namespace' "$WORK/k10ns.out")"

echo "== IPv6, ARN account id, custom region, unknown-TLD host =="
cat > "$WORK/v6.json" <<'EOF'
{
  "kdlVersion": "2.8.0",
  "profiles": {"items": [
    {"name": "p-v6", "endpoint": "https://[fd00:1::5]:9000", "region": "acme-prod-1", "bucket": "b1"},
    {"name": "p-aws", "endpoint": "https://s3.eu-west-3.amazonaws.com", "region": "eu-west-3"},
    {"name": "p-gcp", "region": "europe-west4"},
    {"name": "p-az", "region": "westeurope"},
    {"name": "p-custom", "region": "eu1", "endpoint": "kopia.internal.acme:9000"},
    {"name": "p-bare6", "endpoint": "fd00:2::7", "region": "word-word-1"}
  ]},
  "storageRepositories": {"items": [{"name": "r1", "procedureError": "dial tcp [fe80::1ff:fe23:4567:890a]:443: i/o timeout; peer fe80::1ff:fe23:4567:890a lost; role arn:aws:iam::123456789012:role/backup assumed; contacted kopia.internal.acme and other.internal.acme; at 10:20:30 mac aa:bb:cc:dd:ee:ff; see kdl-report.schema.json and spec.retention.daily and ::1"}]},
  "coverage": {"note": "prose-only host repo.vault.zorg failed"}
}
EOF
anon "$WORK/v6.json" "$WORK/v6.out" "salt-v6"
V6=$(cat "$WORK/v6.out")
hasnt "IPv6 endpoint host replaced" "fd00:1::5" "$V6"
hasnt "bare IPv6 endpoint replaced" "fd00:2::7" "$V6"
has "IPv6 endpoint keeps scheme, brackets and port" "https://[2001:db8::" "$(jq -r '.profiles.items[0].endpoint' "$WORK/v6.out")"
has "IPv6 endpoint port kept" "]:9000" "$(jq -r '.profiles.items[0].endpoint' "$WORK/v6.out")"
hasnt "IPv6 link-local in prose replaced" "fe80::1ff" "$V6"
PE=$(jq -r '.storageRepositories.items[0].procedureError' "$WORK/v6.out")
has "bracketed IPv6 with port in prose keeps its shape" "dial tcp [2001:db8::" "$PE"
has "same IPv6 gets the same pseudonym" "peer 2001:db8::" "$PE"
hasnt "AWS account id replaced" "123456789012" "$V6"
has "ARN keeps its shape" "arn:aws:iam::acct-" "$PE"
hasnt "FQDN under an unknown TLD, host key" "kopia.internal.acme" "$V6"
hasnt "FQDN under an unknown TLD, in prose" "other.internal.acme" "$V6"
hasnt "FQDN under an unknown TLD, only in prose" "repo.vault.zorg" "$V6"
has "a time of day is not an IPv6" "at 10:20:30 mac aa:bb:cc:dd:ee:ff;" "$PE"
has "file name and field path are not hosts" "see kdl-report.schema.json and spec.retention.daily and ::1" "$PE"
eq "custom region replaced" 0 "$(jq '[.profiles.items[0].region, .profiles.items[4].region, .profiles.items[5].region | select(test("^region-[0-9]{6}$") | not)] | length' "$WORK/v6.out")"
eq "public regions kept (AWS, GCP, Azure)" "eu-west-3 europe-west4 westeurope" \
   "$(jq -r '[.profiles.items[1].region, .profiles.items[2].region, .profiles.items[3].region] | join(" ")' "$WORK/v6.out")"
eq "the anonymized IPv6 report passes the post-check" "" "$(vcheck "$WORK/v6.json" "$WORK/v6.out")"

echo "== --anonymize-map: owner-only on an existing file, never through a link =="
printf 'old content\n' > "$WORK/map644.json"; chmod 644 "$WORK/map644.json"
anon "$WORK/fx.json" "$WORK/m9.out" "s3cret-M" "$WORK/map644.json"
eq "existing 644 map file ends up 600" 600 "$(stat -c '%a' "$WORK/map644.json" 2>/dev/null || stat -f '%Lp' "$WORK/map644.json")"
has "existing map file was replaced by the table" '"warning"' "$(cat "$WORK/map644.json")"
hasnt "the internal shape table is not part of the map file" '"shape"' "$(cat "$WORK/map644.json")"
printf 'precious\n' > "$WORK/target.txt"; ln -s "$WORK/target.txt" "$WORK/maplink.json"
rc=0; anon "$WORK/fx.json" "$WORK/m9b.out" "s3cret-M" "$WORK/maplink.json" || rc=$?
ne "symbolic link as --anonymize-map: the anonymization fails" 0 "$rc"
eq "symbolic link target untouched" "precious" "$(cat "$WORK/target.txt")"
rc=0; sh "$KDL" kasten-io --json --anonymize --anonymize-map "$WORK/maplink.json" --output "$WORK/o9.json" 2>/dev/null || rc=$?
eq "symbolic link as --anonymize-map on the command line: exit status" 2 "$rc"

echo "== degenerate inputs =="
printf '{}' > "$WORK/e1.json"; anon "$WORK/e1.json" "$WORK/e1.out" && ok "empty object" || bad "empty object" "ok" "failed"
printf '{"items":[],"n":0}' > "$WORK/e2.json"; anon "$WORK/e2.json" "$WORK/e2.out" && ok "empty list report" || bad "empty list report" "ok" "failed"
eq "no identifier on an empty report" 0 "$(jq -r '.anonymized.identifiers' "$WORK/e2.out")"

echo "== keys that carry a name and were not listed (2.8.0 audit) =="
# Every key below holds a customer name. None of them was in the key lists of lib.jq.
cat > "$WORK/unl.json" <<'EOF'
{
  "kdlVersion": "2.8.0",
  "coverage": {"protection": {"status": "NOT_ASSESSED", "unresolvedPolicies": ["leakpol-unres"],
                              "nonStandardPatterns": [{"policy": "leakpol-wild", "patterns": ["*-leakns-wild"]}]}},
  "policyAnalysis": {"unresolvablePolicies": [{"name": "leakpol-unresolvable", "displayName": "leakpol-unresolvable", "namespace": "kasten-io", "actions": ["backup"], "targetedNamespaces": ["leakns-unres"]}]},
  "policies": {"items": [{"name": "leakpol-main", "namespace": "kasten-io"}],
               "additionalExport": {"items": [{"name": "leakpol-twice", "profiles": ["leakprof-a", "leakprof-a"]}], "sameProfileTwice": ["leakpol-twice"]}},
  "storageRepositories": {"items": [{"name": "kopia-leakrepo", "retainerPolicies": ["leakpol-ret"], "retainerOnDemandPolicies": ["leakpol-od"], "retainerPausedPolicies": ["leakpol-paused"]}]},
  "policyCollection": {"namespacesDenied": ["leakns-denied"]},
  "virtualization": {"vmPolicies": {"items": [{"name": "leakpol-vm", "vmNamespaces": ["leakns-vm", "leakpfx-*"]}]},
                     "vms": [{"name": "leakvm", "namespace": "leakns-vm", "protectedBy": ["leakpol-vm"]}]},
  "k10Configuration": {"security": {"customCaCertificate": "leak-ca-configmap",
                                    "authentication": {"method": "LDAP", "details": "ldap-leakhost"}}}
}
EOF
anon "$WORK/unl.json" "$WORK/unl.out" "salt-unl"
eq "no 'leak' string survives in a report whose unlisted keys carry names" 0 "$(grep -c 'leak' "$WORK/unl.out")"
for k in '.coverage.protection.unresolvedPolicies[0]' '.policyAnalysis.unresolvablePolicies[0].name' \
         '.policies.additionalExport.sameProfileTwice[0]' '.storageRepositories.items[0].retainerOnDemandPolicies[0]' \
         '.storageRepositories.items[0].retainerPausedPolicies[0]' '.policyCollection.namespacesDenied[0]' \
         '.virtualization.vmPolicies.items[0].vmNamespaces[0]' '.virtualization.vms[0].protectedBy[0]' \
         '.k10Configuration.security.customCaCertificate' '.k10Configuration.security.authentication.details'; do
  if jq -e "$k | test(\"-[0-9]{6}\")" "$WORK/unl.out" >/dev/null 2>&1; then ok "pseudonymized: $k"; else bad "pseudonymized: $k" "a class-NNNNNN pseudonym" "$(jq -r "$k" "$WORK/unl.out")"; fi
done
eq "the same policy gets the same pseudonym in every key (leakpol-twice)" \
   "$(jq -r '.policies.additionalExport.items[0].name' "$WORK/unl.out")" "$(jq -r '.policies.additionalExport.sameProfileTwice[0]' "$WORK/unl.out")"
eq "a namespace pattern keeps its wildcard (leakpfx-*)" 1 "$(jq '[.virtualization.vmPolicies.items[0].vmNamespaces[1] | select(test("^ns-[0-9]{6}-[*]$"))] | length' "$WORK/unl.out")"

echo "== leak guard: a collected name left in the report is refused =="
cat > "$WORK/lg.json" <<'EOF'
{"kdlVersion": "2.8.0",
 "policies": {"items": [{"name": "leakguard-policy-main", "namespace": "kasten-io"}]},
 "somethingAddedLater": {"tracked": ["leakguard-policy-main"], "owner": "leakguard-policy-main"},
 "note": "leakguard-policy-main is paused"}
EOF
rc=0; anon "$WORK/lg.json" "$WORK/lg.out" "salt-lg" || rc=$?
eq "a collected name at a key nobody listed: exit status 1" 1 "$rc"
has "the message names the key" "somethingAddedLater" "$(cat "$WORK/lg.out.err")"
hasnt "the message never names the value" "leakguard-policy-main" "$(cat "$WORK/lg.out.err")"
has "the message says no report is written" "no report written" "$(cat "$WORK/lg.out.err")"
# a name inside prose at an unlisted key is a leak too, and so is a name used as an object key
cat > "$WORK/lg2.json" <<'EOF'
{"kdlVersion": "2.8.0", "policies": {"items": [{"name": "leakguard-policy-main", "namespace": "kasten-io"}]},
 "byName": {"leakguard-policy-main": 3}}
EOF
rc=0; anon "$WORK/lg2.json" "$WORK/lg2.out" "salt-lg" || rc=$?
eq "a collected name used as an object key is replaced (no refusal)" 0 "$rc"
eq "the object key is pseudonymized" 0 "$(jq -r '.byName | keys[]' "$WORK/lg2.out" | grep -c leakguard)"

echo "== names that begin or end with punctuation =="
cat > "$WORK/edge.json" <<'EOF'
{
  "kdlVersion": "2.8.0",
  "license": {"licenses": [{"customer": "Acme Inc.", "id": "lic-1", "secret": "s1"},
                           {"customer": "Acme Corp.", "id": "lic-2", "secret": "s2"},
                           {"customer": "Acme S.A.", "id": "lic-3", "secret": "s3"},
                           {"customer": "Acme (Prod)", "id": "lic-4", "secret": "s4"}]},
  "profiles": {"items": [{"name": "p1", "vbrRepoName": "Veeam Repo 1 (Prod)"}]},
  "k10Rbac": {"subjects": {"items": [{"kind": "User", "name": "+ops", "namespace": null},
                                     {"kind": "User", "name": "user (temp)", "namespace": null}]}},
  "coverage": {"note": "customer Acme Inc. has no backup; Acme (Prod) too, and Acme Corp., Acme S.A. said so. Veeam Repo 1 (Prod) is full. +ops asked; user (temp) left. Acme Incorporated is another name."}
}
EOF
anon "$WORK/edge.json" "$WORK/edge.out" "salt-edge"
EO=$(cat "$WORK/edge.out")
for n in 'Acme Inc.' 'Acme Corp.' 'Acme S.A.' 'Acme (Prod)' 'Veeam Repo 1 (Prod)' '+ops' 'user (temp)'; do
  eq "no '$n' left anywhere" 0 "$(printf '%s' "$EO" | grep -c -F -- "$n")"
done
eq "license customers are customer-NNNNNN" 4 "$(jq '[.license.licenses[].customer | select(test("^customer-[0-9]{6}$"))] | length' "$WORK/edge.out")"
has "in prose, the pseudonym replaces the name and the sentence goes on" "customer customer-" "$(jq -r '.coverage.note' "$WORK/edge.out")"
has "a longer unrelated word is left alone (Acme Incorporated)" "Acme Incorporated" "$(jq -r '.coverage.note' "$WORK/edge.out")"
eq "the vbr repository name is replaced" 1 "$(jq '[.profiles.items[0].vbrRepoName | select(test("^vbrrepo-[0-9]{6}$"))] | length' "$WORK/edge.out")"
echo "== a name equal to a value of KDL's own vocabulary (enumerations, statuses, notes) =="
# A profile called S3, Azure, GCS, NFS, error or OK is legitimate. The enumeration at a position
# that is not an identifier (backend: "S3", statusLevel: "error", status: "OK") is not a leak, and
# a constant text of KDL (labelNote: "colour: error, warn, info or ok") is not rewritten for it.
cat > "$WORK/en.json" <<'EOF'
{
  "kdlVersion": "2.8.0",
  "profiles": {"count": 6, "items": [
    {"name": "S3", "profileType": "location", "backend": "S3", "locationType": "ObjectStore", "region": "us-east-1"},
    {"name": "Azure", "profileType": "location", "backend": "Azure", "locationType": "ObjectStore"},
    {"name": "GCS", "profileType": "location", "backend": "GCS", "locationType": "ObjectStore"},
    {"name": "NFS", "profileType": "location", "backend": "NFS", "locationType": "FileStore"},
    {"name": "error", "profileType": "location", "backend": "S3", "locationType": "ObjectStore"},
    {"name": "OK", "profileType": "location", "backend": "S3", "locationType": "ObjectStore"},
    {"name": "warn", "profileType": "location", "backend": "S3", "locationType": "ObjectStore"},
    {"name": "info", "profileType": "location", "backend": "S3", "locationType": "ObjectStore"},
    {"name": "status", "profileType": "location", "backend": "S3", "locationType": "ObjectStore"}]},
  "profileValidation": {"total": 2, "items": [{"name": "error", "state": "Failed", "error": null}, {"name": "OK", "state": "Success", "error": null}]},
  "k10Configuration": {"dashboardAccess": {"method": "Route"}, "security": {"encryption": {"provider": "none"}}},
  "coverage": {"protection": {"status": "OK"}},
  "storageRepositories": {"items": [{"name": "kopia-volumedata-repository-aaaaaaaaaa", "profile": "S3", "status": "OK", "statusLevel": "error", "details": {"modifiedTime": "2026-01-01T00:00:00Z"}},
                                    {"name": "kopia-volumedata-repository-bbbbbbbbbb", "profile": "error", "status": "FAILING", "statusLevel": "warn"}],
    "labelNote": "statusLabel is the status every output prints for a repository, and statusLevel its colour: error, warn, info or ok. The kinds are S3, Azure, GCS and NFS. Read protection.status first; the time comes from status.details.modifiedTime."}
}
EOF
rc=0; anon "$WORK/en.json" "$WORK/en.out" "salt-en" || rc=$?
eq "profiles named after an enumeration value: the report is written (exit 0)" 0 "$rc"
if [ "$rc" = 0 ]; then
  eq "the profile name S3 is pseudonymized at the name position" 1 "$(jq '[.profiles.items[0].name | select(test("^profile-[0-9]{6}$"))] | length' "$WORK/en.out")"
  eq "the profile names Azure, GCS, NFS, error, OK, warn, info, status are pseudonymized" 8 "$(jq '[.profiles.items[1:][].name | select(test("^profile-[0-9]{6}$"))] | length' "$WORK/en.out")"
  eq "the backend stays S3 / Azure / GCS / NFS" "S3 Azure GCS NFS S3 S3 S3 S3 S3" "$(jq -r '[.profiles.items[].backend] | join(" ")' "$WORK/en.out")"
  eq "the status and the level stay as they were" "OK error FAILING warn" "$(jq -r '[.storageRepositories.items[] | .status, .statusLevel] | join(" ")' "$WORK/en.out")"
  eq "the validation state is untouched" "Failed Success" "$(jq -r '[.profileValidation.items[].state] | join(" ")' "$WORK/en.out")"
  eq "the constant note of KDL is not rewritten for a name equal to one of its words" \
     "$(jq -r '.storageRepositories.labelNote' "$WORK/en.json")" "$(jq -r '.storageRepositories.labelNote' "$WORK/en.out")"
  eq "a repository's profile reference follows the pseudonym" "$(jq -r '.profiles.items[0].name' "$WORK/en.out")" "$(jq -r '.storageRepositories.items[0].profile' "$WORK/en.out")"
fi
# the guard still catches a real leak
cat > "$WORK/en2.json" <<'EOF'
{"kdlVersion": "2.8.0", "profiles": {"items": [{"name": "acme-s3-prod", "backend": "S3"}]},
 "somethingAddedLater": {"tracked": "acme-s3-prod"}}
EOF
rc=0; anon "$WORK/en2.json" "$WORK/en2.out" "salt-en" || rc=$?
eq "a real leak (not an enumeration) is still refused" 1 "$rc"
# every string enumeration of the schema is in the guard's list (kept by hand in KDL.sh, between
# the ENUMV-BEGIN and ENUMV-END markers)
if [ -f "$SELF_DIR/kdl-report.schema.json" ]; then
  jq -r '.. | objects | select(has("enum")) | .enum[] | select(type == "string") | select(. != "")' "$SELF_DIR/kdl-report.schema.json" | sort -u > "$WORK/schema.enums"
  awk '/^# ENUMV-BEGIN/ {p=1; next} /^# ENUMV-END/ {p=0} p' "$KDL" > "$WORK/enumv.txt"
  _miss=""
  while IFS= read -r _e; do
    case "$_e" in class-NNNN*) continue ;; esac
    if ! grep -q -F -- "\"$_e\"" "$WORK/enumv.txt"; then _miss="$_miss $_e"; fi
  done < "$WORK/schema.enums"
  if [ -z "$_miss" ]; then ok "every string enumeration of the schema is in the leak guard's list"; else bad "enumerations missing from ENUMV" "none" "$_miss"; fi
fi


echo "== kdl-diff between two anonymizations with different salts =="
# The same report, anonymized with two salts: every name differs, no number does. Every line
# built from a list of names (namespaces, policies, subjects, profiles) must be [N/C], not a change.
cat > "$WORK/ds.json" <<'EOF'
{
  "kdlVersion": "2.8.0", "schemaVersion": "1.0.0", "generatedAt": "2026-01-01T00:00:00Z",
  "policies": {"count": 2, "appCount": 2, "items": [{"name": "acme-nightly", "namespace": "kasten-io"}, {"name": "acme-weekly", "namespace": "kasten-io"}]},
  "profiles": {"count": 1, "items": [{"name": "acme-s3"}]},
  "coverage": {"unprotectedNamespaces": {"count": 3, "items": ["acme-dev", "acme-test", "acme-qa"]}},
  "policyAnalysis": {"emptyPolicies": [{"name": "acme-empty", "displayName": "acme-empty", "namespace": "kasten-io"}],
                     "resolved": [{"name": "acme-weekly", "pausedState": "paused", "namespace": "kasten-io"}],
                     "summary": {"redundantPairsGenuine": 0}},
  "policyRunStats": {"effectiveRpo": {"items": [{"name": "acme-nightly", "drift": true, "namespace": "kasten-io"}]}},
  "k10Rbac": {"subjects": {"items": [{"kind": "User", "name": "alice@acme.example", "namespace": null}, {"kind": "User", "name": "bob@acme.example", "namespace": null}]}}
}
EOF
anon "$WORK/ds.json" "$WORK/ds1.json" "salt-ds-1"
anon "$WORK/ds.json" "$WORK/ds2.json" "salt-ds-2"
rc=0; DD=$(sh "$SELF_DIR/kdl-diff.sh" "$WORK/ds1.json" "$WORK/ds2.json" --no-color 2>&1) || rc=$?
eq "two salts: no regression, exit status 0" 0 "$rc"
hasnt "two salts: no [REGRESSION] line" "[REGRESSION]" "$DD"
hasnt "two salts: no [IMPROVED] line" "[IMPROVED]" "$DD"
has "two salts: the name lines are marked not comparable" "[N/C] names not comparable" "$DD"
for what in "unprotected namespace" "empty policy" "newly paused" "RPO drift" "human subject"; do
  if printf '%s\n' "$DD" | grep -F "$what" | grep -v -F '[N/C]' | grep -q .; then bad "two salts: '$what' line is not [N/C]" "$(printf '%s\n' "$DD" | grep -F "$what")"; else ok "two salts: every '$what' line is [N/C] or absent"; fi
done
# the same pair with the same salt: the real differences are still found
anon "$WORK/ds.json" "$WORK/ds3.json" "salt-ds-1"
jq '.coverage.unprotectedNamespaces.items += ["acme-extra"] | .coverage.unprotectedNamespaces.count = 4' "$WORK/ds.json" > "$WORK/dsx.json"
anon "$WORK/dsx.json" "$WORK/ds4.json" "salt-ds-1"
rc=0; DE=$(sh "$SELF_DIR/kdl-diff.sh" "$WORK/ds3.json" "$WORK/ds4.json" --no-color 2>&1) || rc=$?
ne "same salt: a new unprotected namespace is a regression (exit status)" 0 "$rc"
has "same salt: the regression is named" "[REGRESSION] 1 new unprotected namespace(s)" "$DE"
# --trend over the two salts: no degraded name row
rc=0; DT=$(sh "$SELF_DIR/kdl-diff.sh" --trend "$WORK/ds1.json" "$WORK/ds2.json" --no-color 2>&1) || rc=$?
hasnt "two salts, --trend: no DEGRADED row" "DEGRADED" "$DT"

echo "== command line =="
D="$WORK/clitmp"; mkdir -p "$D"
# --anonymize without --json: the terminal report is rendered from the anonymized
# JSON. A fake cluster CLI (every list empty) keeps it offline and fast.
FB="$WORK/fakebin"; mkdir -p "$FB"
printf '#!/bin/sh\necho %s\n' "'{\"items\":[]}'" > "$FB/kubectl"; chmod +x "$FB/kubectl"; cp "$FB/kubectl" "$FB/oc"
rc=0; OUTC=$(PATH="$FB:$PATH" TMPDIR="$D" sh "$KDL" kasten-io --no-color --anonymize 2>"$WORK/cli.err") || rc=$?
eq "--anonymize without --json: exit status" 0 "$rc"
has "--anonymize without --json: terminal report on stdout" "Kasten Discovery Lite" "$OUTC"
has "--anonymize without --json: says it anonymized" "identifiers pseudonymized" "$(cat "$WORK/cli.err")"
rc=0; PATH="$FB:$PATH" TMPDIR="$D" sh "$KDL" kasten-io --no-color --anonymize --output "$WORK/o.txt" 2>/dev/null || rc=$?
eq "--anonymize --output FILE.txt: exit status" 0 "$rc"
[ -s "$WORK/o.txt" ] && ok "--anonymize --output FILE.txt: file written" || bad "file written" "present" "absent"
rc=0; sh "$KDL" kasten-io --json --anonymize-map "$WORK/m.json" 2>/dev/null || rc=$?
eq "--anonymize-map without --anonymize: exit status" 2 "$rc"
rc=0; sh "$KDL" kasten-io --json --anonymize --anonymize-map "$WORK/same.json" --output "$WORK/same.json" 2>/dev/null || rc=$?
eq "--anonymize-map equal to --output: exit status" 2 "$rc"
rc=0; sh "$KDL" kasten-io --json --anonymize --anonymize-salt 2>/dev/null || rc=$?
ne "--anonymize-salt without a value fails" 0 "$rc"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
