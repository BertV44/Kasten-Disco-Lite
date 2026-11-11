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
grep -q 'Profile.status.error' "$WORK/probe-type.html" && grep -q 'served string' "$WORK/probe-type.html" \
  || fail "the HTML report does not name the field and the served type"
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

printf 'check-features: OK\n'
