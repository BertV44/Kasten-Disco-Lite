#!/bin/sh
# check-features.sh -- exercise, off cluster, the jq programs the empty gate never
# reaches: the OpenAPI schema probe (typed fields, drift, free-form fields).
# Run by ci.sh like the other check-*.sh (the report path it receives is unused:
# every case below runs KDL.sh itself against a fake CLI).
#
#   .github/scripts/check-features.sh [report.json]
#
# The fake CLI serves the reduced OpenAPI documents of .github/fixtures/ (taken
# from the schema served by Kasten 9.0.6, descriptions and unrelated schemas
# removed) and answers every list with an empty one.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SH_BIN=${KDL_CI_SH:-sh}
FX="$ROOT/.github/fixtures"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kdl-features.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

fail() { printf 'check-features: FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'check-features: ok: %s\n' "$*"; }

command -v jq >/dev/null 2>&1 || fail "jq is not installed"
[ -d "$FX" ] || fail "fixtures not found: $FX"

# ---- fake cluster CLI ----------------------------------------------------------
BIN="$WORK/bin"
mkdir -p "$BIN"
for cli in kubectl oc; do
  cat > "$BIN/$cli" <<'EOF'
#!/bin/sh
# Fake cluster CLI: lists are empty, the OpenAPI documents come from $KDL_FX_DIR.
D="${KDL_FX_DIR:?}"
for a in "$@"; do
  case "$a" in
    version)
      printf '%s\n' '{"clientVersion":{"gitVersion":"v1.30.0"},"serverVersion":{"gitVersion":"v1.30.0"}}'
      exit 0 ;;
    api-resources) exit 0 ;;
    can-i) printf 'yes\n'; exit 0 ;;
    /openapi/v3) cat "$D/index.json"; exit 0 ;;
    /openapi/v3/apis/*)
      g=${a#/openapi/v3/apis/}; g=${g%%.*}
      if [ -f "$D/openapi-$g.json" ]; then cat "$D/openapi-$g.json"; exit 0; fi
      exit 1 ;;
    jsonpath=*containers*image*) printf '%s\n' 'ghcr.io/kasten-images/catalog:9.0.6'; exit 0 ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$BIN/$cli"
done

# A directory of OpenAPI documents (copied from the fixtures) and its index.
mkfx() { # $1 = dir
  mkdir -p "$1"
  cp "$FX"/openapi-*.json "$1/"
  printf '%s\n' '{"paths":{"apis/config.kio.kasten.io/v1alpha1":{},"apis/actions.kio.kasten.io/v1alpha1":{},"apis/apps.kio.kasten.io/v1alpha1":{},"apis/repositories.kio.kasten.io/v1alpha1":{},"apis/reporting.kio.kasten.io/v1alpha1":{}}}' > "$1/index.json"
}

# run_kdl DIR OUT: KDL.sh --json against the fake CLI serving DIR
run_kdl() {
  KDL_FX_DIR="$1" PATH="$BIN:$PATH" "$SH_BIN" "$ROOT/KDL.sh" kasten-io --json --output "$2" \
    > "$2.out" 2> "$2.err" || { cat "$2.err" >&2; fail "KDL.sh exited non-zero ($2)"; }
  jq -e . "$2" >/dev/null 2>&1 || fail "$2 is not valid JSON"
}
sd() { jq -r ".kastenCompatibility.schemaDrift.$2" "$1"; }

# ---- 1. schema probe: the real (reduced) schema is clean ---------------------------
mkfx "$WORK/fx-ok"
run_kdl "$WORK/fx-ok" "$WORK/probe-ok.json"
[ "$(sd "$WORK/probe-ok.json" status)" = OK ] \
  || fail "schema probe on the 9.0.6 fixtures: status $(sd "$WORK/probe-ok.json" status), expected OK: $(sd "$WORK/probe-ok.json" summary)"
[ "$(sd "$WORK/probe-ok.json" fieldsChecked)" -ge 100 ] || fail "schema probe checked fewer than 100 fields"
[ "$(sd "$WORK/probe-ok.json" fieldsTyped)" -ge 100 ] || fail "schema probe compared fewer than 100 types"
[ "$(sd "$WORK/probe-ok.json" 'typeMismatch | length')" = 0 ] || fail "schema probe reports a type mismatch on the real schema"
ok "schema probe: OK on the reduced 9.0.6 schema ($(sd "$WORK/probe-ok.json" fieldsChecked) fields, $(sd "$WORK/probe-ok.json" fieldsTyped) typed)"

# ---- 2. a type changed: Profile.status.error served as a string ---------------------
mkfx "$WORK/fx-type"
jq -c '.components.schemas |= with_entries(
         if (.key | endswith(".Profile")) then .value.properties.status.properties.error = {"type": "string"} else . end)' \
  "$FX/openapi-config.json" > "$WORK/fx-type/openapi-config.json"
run_kdl "$WORK/fx-type" "$WORK/probe-type.json"
[ "$(sd "$WORK/probe-type.json" status)" = DRIFT ] \
  || fail "a field served with another type must be DRIFT, got $(sd "$WORK/probe-type.json" status): $(sd "$WORK/probe-type.json" summary)"
[ "$(sd "$WORK/probe-type.json" 'typeMismatch[0].field')" = Profile.status.error ] || fail "typeMismatch does not name Profile.status.error"
[ "$(sd "$WORK/probe-type.json" 'typeMismatch[0].expected')" = 'array<string>' ] || fail "typeMismatch expected type is not array<string>"
[ "$(sd "$WORK/probe-type.json" 'typeMismatch[0].served')" = string ] || fail "typeMismatch served type is not string"
sd "$WORK/probe-type.json" summary | grep -q 'Profile.status.error (expected array<string>, served string)' \
  || fail "the summary does not name the type in default"
ok "schema probe: Profile.status.error served as string -> DRIFT, typeMismatch names it"

# ---- 3. a field removed -------------------------------------------------------------
mkfx "$WORK/fx-miss"
jq -c '.components.schemas |= with_entries(
         if (.key | endswith(".Policy")) then del(.value.properties.spec.properties.paused) else . end)' \
  "$FX/openapi-config.json" > "$WORK/fx-miss/openapi-config.json"
run_kdl "$WORK/fx-miss" "$WORK/probe-miss.json"
[ "$(sd "$WORK/probe-miss.json" status)" = DRIFT ] || fail "a missing field must be DRIFT"
[ "$(sd "$WORK/probe-miss.json" 'missing | index("Policy.spec.paused") != null')" = true ] || fail "missing does not name Policy.spec.paused"
ok "schema probe: Policy.spec.paused removed -> DRIFT, missing names it"

# ---- 4. most fields became free-form ------------------------------------------------
mkfx "$WORK/fx-open"
jq -c '.components.schemas |= with_entries(
         if (.key | endswith(".Policy")) or (.key | endswith(".Profile"))
         then .value.properties.spec = {"type": "object", "x-kubernetes-preserve-unknown-fields": true} else . end)' \
  "$FX/openapi-config.json" > "$WORK/fx-open/openapi-config.json"
run_kdl "$WORK/fx-open" "$WORK/probe-open.json"
[ "$(sd "$WORK/probe-open.json" status)" = NOT_ASSESSED ] \
  || fail "more than 25% free-form fields must be NOT_ASSESSED, got $(sd "$WORK/probe-open.json" status): $(sd "$WORK/probe-open.json" summary)"
sd "$WORK/probe-open.json" reason | grep -q '25%' || fail "the reason does not state the 25% rule"
ok "schema probe: free-form fields above 25% -> NOT_ASSESSED with a reason"

# ---- 5. HTML names the types in default ----------------------------------------------
"$SH_BIN" "$ROOT/kdl-json-to-html.sh" "$WORK/probe-type.json" "$WORK/probe-type.html" >/dev/null 2>&1 \
  || fail "kdl-json-to-html.sh failed on the type-drift report"
if ! grep -q 'Profile.status.error' "$WORK/probe-type.html" || ! grep -q 'served string' "$WORK/probe-type.html"; then
  fail "the HTML report does not name the field and the served type"
fi
ok "HTML: the schema check names the field, the expected and the served type"

# ---- 6. HTML shows generatedAt, not the time of the rendering -----------------------
jq -c '.generatedAt = "2020-01-02T03:04:05Z"' "$WORK/probe-ok.json" > "$WORK/gen.json"
"$SH_BIN" "$ROOT/kdl-json-to-html.sh" "$WORK/gen.json" "$WORK/gen.html" >/dev/null 2>&1 || fail "kdl-json-to-html.sh failed (generatedAt)"
grep -q 'Generated: 2020-01-02 03:04:05 UTC' "$WORK/gen.html" || fail "the HTML header does not show generatedAt"
grep -q 'on 2020-01-02 03:04:05 UTC' "$WORK/gen.html" || fail "the HTML footer does not show generatedAt"
jq -c 'del(.generatedAt)' "$WORK/probe-ok.json" > "$WORK/nogen.json"
"$SH_BIN" "$ROOT/kdl-json-to-html.sh" "$WORK/nogen.json" "$WORK/nogen.html" >/dev/null 2>&1 || fail "kdl-json-to-html.sh failed (no generatedAt)"
grep -q 'Generated: [0-9][0-9][0-9][0-9]-' "$WORK/nogen.html" || fail "an old report without generatedAt must still render a time"
ok "HTML: generatedAt shown when present, rendering time only for old reports"

# ---- 7. --anonymize through KDL.sh, kdl-diff, --trend ---------------------------------
# A small fake cluster with names that must not survive the anonymization.
mkdir -p "$WORK/cl"
cat > "$WORK/cl/namespaces.json" <<'EOF'
{"items": [
 {"metadata": {"name": "acme-prod", "labels": {"kubernetes.io/metadata.name": "acme-prod", "team": "acme-payments"}}},
 {"metadata": {"name": "acme-dev", "labels": {"kubernetes.io/metadata.name": "acme-dev"}}},
 {"metadata": {"name": "kasten-io", "labels": {"kubernetes.io/metadata.name": "kasten-io"}}}
]}
EOF
cat > "$WORK/cl/policies.json" <<'EOF'
{"items": [
 {"metadata": {"name": "acme-nightly", "namespace": "kasten-io"},
  "spec": {"frequency": "@daily", "retention": {"daily": 7},
           "selector": {"matchExpressions": [{"key": "k10.kasten.io/appNamespace", "operator": "In", "values": ["acme-dev"]}]},
           "actions": [{"action": "backup"}, {"action": "export", "exportParameters": {"profile": {"name": "acme-s3"}, "frequency": "@daily"}}]}}
]}
EOF
cat > "$WORK/cl/profiles.json" <<'EOF'
{"items": [
 {"metadata": {"name": "acme-s3"},
  "spec": {"type": "Location", "locationSpec": {"type": "ObjectStore", "objectStore": {"objectStoreType": "S3", "name": "acme-backups", "region": "acme-region-1", "endpoint": "https://[fd00:1::5]:9000"}}},
  "status": {"validation": "Success"}}
]}
EOF
for cli in kubectl oc; do
  cat > "$BIN/$cli" <<'EOF'
#!/bin/sh
# Fake cluster CLI: a small cluster ($KDL_CL), the OpenAPI documents from $KDL_FX_DIR.
D="${KDL_FX_DIR:?}"
for a in "$@"; do
  case "$a" in
    version)
      printf '%s\n' '{"clientVersion":{"gitVersion":"v1.30.0"},"serverVersion":{"gitVersion":"v1.30.0"}}'
      exit 0 ;;
    api-resources) exit 0 ;;
    can-i) printf 'yes\n'; exit 0 ;;
    /openapi/v3) cat "$D/index.json"; exit 0 ;;
    /openapi/v3/apis/*)
      g=${a#/openapi/v3/apis/}; g=${g%%.*}
      if [ -f "$D/openapi-$g.json" ]; then cat "$D/openapi-$g.json"; exit 0; fi
      exit 1 ;;
    jsonpath=*containers*image*) printf '%s\n' 'ghcr.io/kasten-images/catalog:9.0.6'; exit 0 ;;
    namespaces|namespace) if [ -n "${KDL_CL:-}" ]; then cat "$KDL_CL/namespaces.json"; exit 0; fi ;;
    policies.config.kio.kasten.io) if [ -n "${KDL_CL:-}" ]; then cat "$KDL_CL/policies.json"; exit 0; fi ;;
    profiles.config.kio.kasten.io) if [ -n "${KDL_CL:-}" ]; then cat "$KDL_CL/profiles.json"; exit 0; fi ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$BIN/$cli"
done

# three anonymized runs in parallel: salt A twice, salt B once
anon_run() { # $1 = out, $2 = salt
  KDL_CL="$WORK/cl" KDL_FX_DIR="$WORK/fx-ok" KDL_ANON_SALT="$2" PATH="$BIN:$PATH" \
    "$SH_BIN" "$ROOT/KDL.sh" kasten-io --json --anonymize --output "$1" > "$1.out" 2> "$1.err" \
    || { cat "$1.err" >&2; fail "KDL.sh --anonymize exited non-zero ($1)"; }
}
anon_run "$WORK/a1.json" salt-A-for-ci &
anon_run "$WORK/a2.json" salt-A-for-ci &
anon_run "$WORK/a3.json" salt-B-for-ci &
wait
for f in a1 a2 a3; do
  [ -s "$WORK/$f.json" ] || fail "no anonymized report ($f)"
  jq -e . "$WORK/$f.json" >/dev/null 2>&1 || fail "anonymized report $f is not valid JSON"
done

# No identifier of the fixture leaves the report.
for id in acme-prod acme-dev acme-nightly acme-s3 acme-backups acme-payments acme-region-1 'fd00:1::5'; do
  if grep -q -F -- "$id" "$WORK/a1.json"; then fail "the anonymized report still contains: $id"; fi
done
[ "$(jq -r '.anonymized.enabled' "$WORK/a1.json")" = true ] || fail "anonymized.enabled is not true"
jq -e '.coverage.unprotectedNamespaces.items | length > 0' "$WORK/a1.json" >/dev/null || fail "the fixture produced no unprotected namespace (cannot test member rows)"
ok "--anonymize: no identifier of the fixture in the report (names, IPv6, label values, region)"

# The salt fingerprint is published, never the salt, and tells the salts apart.
[ "$(jq -r '.anonymized.saltId | length' "$WORK/a1.json")" = 8 ] || fail "anonymized.saltId is not an 8-character fingerprint"
grep -q 'salt-A-for-ci' "$WORK/a1.json" && fail "the salt is written to the report"
[ "$(jq -r '.anonymized.saltId' "$WORK/a1.json")" = "$(jq -r '.anonymized.saltId' "$WORK/a2.json")" ] || fail "same salt, different saltId"
[ "$(jq -r '.anonymized.saltId' "$WORK/a1.json")" != "$(jq -r '.anonymized.saltId' "$WORK/a3.json")" ] || fail "different salts, same saltId"
[ "$(jq -c '.policies' "$WORK/a1.json")" = "$(jq -c '.policies' "$WORK/a2.json")" ] || fail "same salt, different pseudonyms"
ok "--anonymize: saltId published (8 characters), salt never, same salt same pseudonyms"

# kdl-diff, two reports
D12=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$WORK/a1.json" "$WORK/a2.json" --no-color 2>&1) || fail "kdl-diff on two identical-salt reports exited non-zero"
printf '%s\n' "$D12" | grep -q 'Anonymized reports' && fail "kdl-diff warns about anonymization for reports sharing their salt"
jq -c '.bestPractices.authentication = "NOT_CONFIGURED"' "$WORK/a2.json" > "$WORK/a2d.json"
a1good=$(jq -c '.bestPractices.authentication = "ENABLED"' "$WORK/a1.json"); printf '%s\n' "$a1good" > "$WORK/a1g.json"
rc=0; D12D=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$WORK/a1g.json" "$WORK/a2d.json" --no-color 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "kdl-diff missed an authentication regression on an anonymized pair"
printf '%s\n' "$D12D" | grep -q '\[REGRESSION\] authentication: ENABLED' || fail "kdl-diff does not name the authentication regression"
D13=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$WORK/a1.json" "$WORK/a3.json" --no-color 2>&1) || true
printf '%s\n' "$D13" | grep -q 'Anonymized reports: the two reports were anonymized with different salts' \
  || fail "kdl-diff gives no warning for reports anonymized with different salts"
printf '%s\n' "$D13" | grep -q '\[N/C\] names not comparable' || fail "kdl-diff does not mark the name lines of different salts as not comparable"
ok "kdl-diff: regression found on an anonymized pair; different salts warned and name lines marked [N/C]"

# kdl-diff --trend, three reports
T2=$("$SH_BIN" "$ROOT/kdl-diff.sh" --trend "$WORK/a1.json" "$WORK/a2.json" --no-color 2>&1) || true
printf '%s\n' "$T2" | grep -q 'Anonymized reports' && fail "--trend warns about anonymization for reports sharing their salt"
rc=0; T3=$("$SH_BIN" "$ROOT/kdl-diff.sh" --trend "$WORK/a1.json" "$WORK/a2.json" "$WORK/a3.json" --no-color 2>&1) || rc=$?
printf '%s\n' "$T3" | grep -q 'Anonymized reports: the reports were anonymized with different salts' \
  || { printf '%s\n' "$T3" | head -40 >&2; fail "--trend gives no warning for a series with different salts"; }
printf '%s\n' "$T3" | grep -q 'not comparable (pseudonyms differ' || fail "--trend does not mark the member rows as not comparable"
if printf '%s\n' "$T3" | grep -i 'unprotected' | grep -q 'DEGRADED'; then
  fail "--trend shows a degraded member row across different pseudonyms"
fi
ok "kdl-diff --trend: 3 reports run; different salts warned, member rows not comparable"

# ---- 8. kdl-diff: best practices catalogs, failed schema comparison ---------------------
P="$WORK/probe-ok.json"
jq -c '.bestPracticesCatalog += [{"key":"newCheck","severity":"info","label":"New","anchor":"x"}] | .bestPractices.newCheck = "OK"' "$P" > "$WORK/bp-extra.json"
jq -c 'del(.bestPracticesCatalog[] | select(.key == "auditLogging")) | del(.bestPractices.auditLogging)' "$P" > "$WORK/bp-less.json"
DBE=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$P" "$WORK/bp-extra.json" --no-color 2>&1) || true
printf '%s\n' "$DBE" | grep -q '\[N/C\] newCheck: not in the baseline report' || fail "a check only the current catalog knows is not reported as not comparable"
DBL=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$P" "$WORK/bp-less.json" --no-color 2>&1) || true
printf '%s\n' "$DBL" | grep -q '\[N/C\] auditLogging: not in the current report' || fail "a check only the baseline catalog knows is not reported as not comparable"
DBS=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$P" "$P" --no-color 2>&1) || true
printf '%s\n' "$DBS" | grep -q 'not in the .* report.s catalog' && fail "equal catalogs must give no catalog line"
jq -c '.schemaVersion = "2.0.0" | .bestPractices = "oops"' "$P" > "$WORK/sc-bad.json"
DSC=$("$SH_BIN" "$ROOT/kdl-diff.sh" "$WORK/sc-bad.json" "$P" --no-color 2>&1) || true
printf '%s\n' "$DSC" | grep -q 'Not assessed: the key comparison could not be computed' || fail "a failed schema key comparison is shown as clean"
printf '%s\n' "$DSC" | grep -q 'No key is present on one side only' && fail "a failed schema key comparison says no key is missing"
ok "kdl-diff: catalogs compared as a union, a check on one side only is [N/C], a failed key comparison is not assessed"

# ---- 9. a cluster that refuses every read: the report still validates against the schema -------
# The namespace probe is the one call that answers; every other read is refused the way an RBAC
# denial is (stderr "Error from server (Forbidden)", exit 1). The report keeps the states it
# cannot establish as NOT_ASSESSED, null or probe_refused, and each of them is in the schema.
RBIN="$WORK/refuse-bin"
mkdir -p "$RBIN"
for cli in kubectl oc; do
  cat > "$RBIN/$cli" <<'EOF'
#!/bin/sh
for a in "$@"; do
  case "$a" in
    can-i) echo no; exit 1 ;;
  esac
done
case " $* " in
  *" get namespace "*) printf '%s\n' '{"metadata":{"name":"kasten-io"}}'; exit 0 ;;
esac
echo 'Error from server (Forbidden): forbidden: User "kdl" cannot read this resource' >&2
exit 1
EOF
  chmod +x "$RBIN/$cli"
done
PATH="$RBIN:$PATH" "$SH_BIN" "$ROOT/KDL.sh" kasten-io --json --output "$WORK/refused.json" > "$WORK/refused.out" 2> "$WORK/refused.err" \
  || { cat "$WORK/refused.err" >&2; fail "KDL.sh exited non-zero when every read is refused"; }
jq -e . "$WORK/refused.json" >/dev/null 2>&1 || fail "the all-refused report is not valid JSON"
[ "$(jq -r '.policies.pausedSchemaStatus' "$WORK/refused.json")" = probe_refused ] \
  || fail "all reads refused: policies.pausedSchemaStatus is not probe_refused (the fixture no longer reaches that state)"
"$SH_BIN" "$HERE/check-schema.sh" "$WORK/refused.json" || fail "the report of a cluster that refuses every read does not validate against the schema"
PATH="$RBIN:$PATH" "$SH_BIN" "$ROOT/KDL.sh" kasten-io --no-color > "$WORK/refused.txt" 2> "$WORK/refused-txt.err" \
  || fail "KDL.sh (terminal) exited non-zero when every read is refused"
"$SH_BIN" "$ROOT/kdl-json-to-html.sh" "$WORK/refused.json" "$WORK/refused.html" > /dev/null 2>&1 \
  || fail "kdl-json-to-html.sh failed on the all-refused report"
ok "all reads refused: JSON validates against the schema, terminal and HTML render"

# ---- 10. a small cluster with the states the empty gate cannot reach: a pod without a phase, an empty policy ----
mkdir -p "$WORK/cl2"
cat > "$WORK/cl2/namespaces.json" <<'EOF'
{"items": [
 {"metadata": {"name": "app-one", "labels": {"kubernetes.io/metadata.name": "app-one"}}},
 {"metadata": {"name": "kasten-io", "labels": {"kubernetes.io/metadata.name": "kasten-io"}}}
]}
EOF
cat > "$WORK/cl2/policies.json" <<'EOF'
{"items": [
 {"metadata": {"name": "ghost-policy", "namespace": "kasten-io"},
  "spec": {"frequency": "@daily", "retention": {"daily": 7},
           "selector": {"matchExpressions": [{"key": "k10.kasten.io/appNamespace", "operator": "In", "values": ["no-such-namespace"]}]},
           "actions": [{"action": "backup"}]}}
]}
EOF
cat > "$WORK/cl2/pods.json" <<'EOF'
{"items": [
 {"metadata": {"name": "catalog-svc-6d9c7b5f9-abcde", "namespace": "kasten-io", "labels": {"component": "catalog"}},
  "spec": {"containers": [{"name": "catalog-svc"}]}}
]}
EOF
for cli in kubectl oc; do
  cat > "$BIN/$cli" <<'EOF'
#!/bin/sh
# Fake cluster CLI: a small cluster ($KDL_CL) and one pod without status.phase.
D="${KDL_FX_DIR:?}"
for a in "$@"; do
  case "$a" in
    version)
      printf '%s\n' '{"clientVersion":{"gitVersion":"v1.30.0"},"serverVersion":{"gitVersion":"v1.30.0"}}'
      exit 0 ;;
    api-resources) exit 0 ;;
    can-i) printf 'yes\n'; exit 0 ;;
    /openapi/v3) cat "$D/index.json"; exit 0 ;;
    /openapi/v3/apis/*)
      g=${a#/openapi/v3/apis/}; g=${g%%.*}
      if [ -f "$D/openapi-$g.json" ]; then cat "$D/openapi-$g.json"; exit 0; fi
      exit 1 ;;
    jsonpath=*containers*image*) printf '%s\n' 'ghcr.io/kasten-images/catalog:9.0.6'; exit 0 ;;
    namespaces|namespace) if [ -n "${KDL_CL:-}" ]; then cat "$KDL_CL/namespaces.json"; exit 0; fi ;;
    policies.config.kio.kasten.io) if [ -n "${KDL_CL:-}" ]; then cat "$KDL_CL/policies.json"; exit 0; fi ;;
    pods|pod) case " $* " in *" -o json "*) if [ -n "${KDL_CL:-}" ] && [ -f "$KDL_CL/pods.json" ]; then cat "$KDL_CL/pods.json"; exit 0; fi ;; esac ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$BIN/$cli"
done
KDL_CL="$WORK/cl2" KDL_FX_DIR="$WORK/fx-ok" PATH="$BIN:$PATH" "$SH_BIN" "$ROOT/KDL.sh" kasten-io --json --output "$WORK/states.json" > "$WORK/states.out" 2> "$WORK/states.err" \
  || { cat "$WORK/states.err" >&2; fail "KDL.sh exited non-zero on the small cluster"; }
"$SH_BIN" "$HERE/check-schema.sh" "$WORK/states.json" || fail "the report of the small cluster does not validate against the schema"
ok "a pod without a phase and an empty policy: the report validates against the schema"

printf 'check-features: OK\n'
