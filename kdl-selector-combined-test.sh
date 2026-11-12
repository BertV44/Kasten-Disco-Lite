#!/bin/sh
# kdl-selector-combined-test.sh -- a policy may carry matchNames AND matchExpressions
# (or matchLabels) in the same selector; Kasten ANDs them.
#
# MAINTAINER TOOLING, not part of the deliverable: kept off `main`, like the other
# kdl-*-test.sh harnesses.
#
# Three defects are covered (the reference script shows all of them):
#   1. policies.items[].selector kept ONE form: with matchExpressions present,
#      matchNames was dropped (and with matchNames, matchLabels), so the report,
#      the terminal text and the HTML read as a wider selector than the real one.
#   2. The VM-protection resolver (ns_policy_covers) tested matchNames alone:
#      a policy "matchNames [ns-a, ns-b] AND appNamespace In [ns-b, ns-c]" covered
#      the VMs of ns-a, which the policy does not select. That overstates protection.
#   3. Control: the namespace coverage (policy_target_ns) already applied the AND.
#
# A fake kubectl/oc serves a small cluster (three policies, seven namespaces, four
# VMs) and `{"items":[]}` for everything else.
#
# Usage:  sh kdl-selector-combined-test.sh [REPO_DIR] [WORK_DIR]
#         KDL_REF=/path/to/old/checkout to name the reference checkout (directory
#         holding KDL.sh and kdl-json-to-html.sh). Without it the reference run is
#         skipped.
set -eu

REPO=${1:-$(cd "$(dirname "$0")" && pwd)}
WORK=${2:-$(mktemp -d "${TMPDIR:-/tmp}/kdl-selcomb.XXXXXX")}
KDL_REF=${KDL_REF:-}
mkdir -p "$WORK/bin"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n         expected: %s\n         actual:   %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has() { if printf '%s' "$3" | grep -q -F -- "$2"; then ok "$1"; else bad "$1" "contains: $2" "$(printf '%s' "$3" | head -c 300)"; fi; }

# ---------------------------------------------------------------- fixtures --
cat > "$WORK/policies.json" <<'EOF'
{"items": [
 {"metadata": {"name": "names-and-in", "namespace": "kasten-io"}, "spec": {"frequency": "@daily", "retention": {"daily": 7},
   "selector": {"matchNames": ["ns-a", "ns-b"], "matchExpressions": [{"key": "k10.kasten.io/appNamespace", "operator": "In", "values": ["ns-b", "ns-c"]}]},
   "actions": [{"action": "backup"}]}},
 {"metadata": {"name": "names-and-labels", "namespace": "kasten-io"}, "spec": {"frequency": "@daily", "retention": {"daily": 7},
   "selector": {"matchNames": ["ns-d", "ns-e"], "matchLabels": {"env": "prod"}},
   "actions": [{"action": "backup"}]}},
 {"metadata": {"name": "names-only", "namespace": "kasten-io"}, "spec": {"frequency": "@daily", "retention": {"daily": 7},
   "selector": {"matchNames": ["ns-f"]},
   "actions": [{"action": "backup"}]}}
]}
EOF
cat > "$WORK/namespaces.json" <<'EOF'
{"items": [
 {"metadata": {"name": "kasten-io", "labels": {}}},
 {"metadata": {"name": "ns-a", "labels": {}}},
 {"metadata": {"name": "ns-b", "labels": {}}},
 {"metadata": {"name": "ns-c", "labels": {}}},
 {"metadata": {"name": "ns-d", "labels": {"env": "prod"}}},
 {"metadata": {"name": "ns-e", "labels": {"env": "dev"}}},
 {"metadata": {"name": "ns-f", "labels": {}}}
]}
EOF
cat > "$WORK/vms.json" <<'EOF'
{"items": [
 {"metadata": {"name": "vm-a", "namespace": "ns-a", "labels": {}}},
 {"metadata": {"name": "vm-b", "namespace": "ns-b", "labels": {}}},
 {"metadata": {"name": "vm-d", "namespace": "ns-d", "labels": {}}},
 {"metadata": {"name": "vm-e", "namespace": "ns-e", "labels": {}}},
 {"metadata": {"name": "vm-f", "namespace": "ns-f", "labels": {}}}
]}
EOF
for cli in kubectl oc; do
  cat > "$WORK/bin/$cli" <<'EOF'
#!/bin/sh
crd=0
for a in "$@"; do [ "$a" = customresourcedefinitions.apiextensions.k8s.io ] && crd=1; done
for a in "$@"; do
  case "$a" in
    version) printf '%s\n' '{"clientVersion":{"gitVersion":"v1.30.0"},"serverVersion":{"gitVersion":"v1.30.0"}}'; exit 0 ;;
    api-resources) exit 0 ;;
    can-i) printf 'yes\n'; exit 0 ;;
    policies.config.kio.kasten.io) if [ $crd = 0 ]; then cat "$KDL_FX/policies.json"; exit 0; fi ;;
    namespaces) cat "$KDL_FX/namespaces.json"; exit 0 ;;
    virtualmachines.kubevirt.io)
      if [ $crd = 1 ]; then printf '%s\n' '{"metadata":{"name":"virtualmachines.kubevirt.io"}}'; else cat "$KDL_FX/vms.json"; fi
      exit 0 ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$WORK/bin/$cli"
done
KDL_FX="$WORK"; export KDL_FX

run() { # checkout tag
  PATH="$WORK/bin:$PATH" sh "$1/KDL.sh" kasten-io --json --output "$WORK/$2.json" > "$WORK/$2.json.log" 2>&1 || true
  PATH="$WORK/bin:$PATH" sh "$1/KDL.sh" kasten-io --no-color > "$WORK/$2.txt" 2> "$WORK/$2.txt.log" || true
  sh "$1/kdl-json-to-html.sh" "$WORK/$2.json" "$WORK/$2.html" > "$WORK/$2.html.log" 2>&1 || true
}

# ---------------------------------------------------------------- candidate --
run "$REPO" new
[ -s "$WORK/new.json" ] || { echo "candidate wrote no JSON; see $WORK/new.json.log" >&2; exit 3; }
J=$WORK/new.json
T=$(cat "$WORK/new.txt")
H=$(cat "$WORK/new.html")
sel() { jq -c ".policies.items[] | select(.name==\"$1\") | .selector" "$2"; }

echo "Published selector keeps every form"
eq "matchNames + matchExpressions: both published" \
  '{"matchNames":["ns-a","ns-b"],"matchExpressions":[{"key":"k10.kasten.io/appNamespace","operator":"In","values":["ns-b","ns-c"]}]}' "$(sel names-and-in "$J")"
eq "matchNames + matchLabels: both published" \
  '{"matchNames":["ns-d","ns-e"],"matchLabels":{"env":"prod"}}' "$(sel names-and-labels "$J")"
eq "matchNames alone unchanged" '{"matchNames":["ns-f"]}' "$(sel names-only "$J")"

echo "Terminal text shows every form"
has "terminal: matchNames and the expression, ANDed" "matchNames: ns-a, ns-b AND namespaces: ns-b, ns-c" "$T"
has "terminal: matchNames and matchLabels, ANDed" "matchNames: ns-d, ns-e AND matchLabels: env=prod" "$T"
has "terminal: matchNames alone unchanged" "matchNames: ns-f" "$T"

echo "HTML shows every form"
has "html: names of the combined policy" "ns-a, ns-b" "$H"
has "html: expression part of the combined policy" "<code>ns-b</code>, <code>ns-c</code>" "$H"
has "html: AND separator" "<small>AND</small>" "$H"
has "html: label part of the second policy" "env=prod" "$H"

echo "Coverage applies the AND (control)"
tg() { jq -c "[.policyAnalysis.resolved[]? | select(.name==\"$1\") | .targetedNamespaces] | first" "$J"; }
eq "names AND In: only ns-b is targeted" '["ns-b"]' "$(tg names-and-in)"
eq "names AND labels: only the prod-labelled namespace is targeted" '["ns-d"]' "$(tg names-and-labels)"

echo "VM protection applies the AND"
vmp() { jq -c "[.virtualization.vms[]? | select(.name==\"$1\") | .protectedBy] | first" "$J"; }
eq "vm-b (ns-b: in names AND in the expression) is protected by names-and-in" '["names-and-in"]' "$(vmp vm-b)"
eq "vm-a (ns-a: in names, NOT in the expression) is not protected by names-and-in" '[]' "$(vmp vm-a)"
eq "vm-d (labelled prod, but the labels cannot be evaluated here) is not claimed" '[]' "$(vmp vm-d)"
eq "vm-f protected by the names-only policy" '["names-only"]' "$(vmp vm-f)"

# ---------------------------------------------------------------- reference --
echo "Reference checkout (proves the fixtures expose the defects)"
if [ -n "$KDL_REF" ] && [ -f "$KDL_REF/KDL.sh" ]; then
  run "$KDL_REF" ref
  eq "ref: matchNames lost next to matchExpressions" \
    '{"matchExpressions":[{"key":"k10.kasten.io/appNamespace","operator":"In","values":["ns-b","ns-c"]}]}' "$(sel names-and-in "$WORK/ref.json")"
  eq "ref: matchLabels lost next to matchNames" '{"matchNames":["ns-d","ns-e"]}' "$(sel names-and-labels "$WORK/ref.json")"
  eq "ref: vm-a wrongly protected by names-and-in" '["names-and-in"]' \
    "$(jq -c '[.virtualization.vms[]? | select(.name=="vm-a") | .protectedBy] | first' "$WORK/ref.json")"
else
  printf '  [SKIP] reference checkout not given (KDL_REF)\n'
fi

printf '\nPASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
