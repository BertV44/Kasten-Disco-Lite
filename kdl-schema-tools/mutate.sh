#!/bin/sh
# Mutation proofs for .github/scripts/check-schema.sh: take a valid report, break it
# in one way at a time, and show that the check refuses each break (and accepts the
# controls).
#
#   sh kdl-schema-tools/mutate.sh REPORT.json [WORKDIR]
#
# REPORT.json is a report written by the current KDL.sh --json (so it carries
# schemaVersion). KDL_PYTHON selects the interpreter that has `jsonschema`.
# Output: one block per mutation with the exit status of check-schema.sh; a line
# "UNEXPECTED" is printed when the status is not the expected one (0 for controls,
# 1 for breaks). Exit status 1 if any mutation was unexpected.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BASE=${1:?usage: mutate.sh REPORT.json [WORKDIR]}
M=${2:-${TMPDIR:-/tmp}/kdl-mutate.$$}
mkdir -p "$M"
CHECK="$ROOT/.github/scripts/check-schema.sh"
BAD=0

run() { # name expected-rc jq-filter
  jq "$3" "$BASE" > "$M/$1.json" || { echo "jq failed on $1" >&2; BAD=1; return; }
  printf '=== %s  [%s]\n' "$1" "$3"
  sh "$CHECK" "$M/$1.json" > "$M/$1.out" 2>&1
  rc=$?
  sed 's/^/    /' "$M/$1.out"
  printf '    exit=%s (expected %s)\n' "$rc" "$2"
  if [ "$rc" != "$2" ]; then echo "    UNEXPECTED"; BAD=1; fi
}

printf '=== base (unmutated)\n'
sh "$CHECK" "$BASE" 2>&1 | sed 's/^/    /'

# breaks (expected exit 1)
run unknown-top          1 '. + {surpriseKey: 1}'
run unknown-section      1 '.health.newMetric = 3'
run missing-top          1 'del(.health)'
run missing-section-key  1 'del(.catalog.pvcName)'
run type-changed-int     1 '.health.pods.total = "twelve"'
run type-changed-top     1 '.kdlVersion = 5'
run null-not-nullable    1 '.health.pods.total = null'
run enum-bp              1 '.bestPractices.authentication = "BOGUS"'
run enum-repo-status     1 '.storageRepositories.items[0].status = "EXPLODING"'
run enum-statuslevel     1 '.storageRepositories.items[0].statusLevel = "purple"'
run enum-not-assessed    1 '.residualSnapshots.status = "MAYBE"'
run schema-version-bad   1 '.schemaVersion = "1.0.1"'
run schema-version-gone  1 'del(.schemaVersion)'
run nested-type          1 '.policies.items[0].actions = "backup"'
# 2.8.0 keys
run generated-gone       1 'del(.generatedAt)'
run generated-bad-format 1 '.generatedAt = "yesterday"'
run catalog-gone         1 'del(.bestPracticesCatalog)'
run catalog-bad-severity 1 '.bestPracticesCatalog[0].severity = "loud"'
run drift-gone           1 'del(.kastenCompatibility.schemaDrift)'
run drift-bad-status     1 '.kastenCompatibility.schemaDrift.status = "BROKEN"'
run anonymized-partial   1 '.anonymized = {enabled: false}'
# controls (expected exit 0)
run generated-null       0 '.generatedAt = null'
run drift-DRIFT          0 '.kastenCompatibility.schemaDrift = {status: "DRIFT", reason: null, summary: "DRIFT - 1 of 113", missing: ["config.kio.kasten.io/v1alpha1 Profile status.error"], groupsRead: ["config.kio.kasten.io/v1alpha1"], groupsUnreadable: [], fieldsChecked: 113}'
run drift-minimal        0 '.kastenCompatibility.schemaDrift = {status: "NOT_ASSESSED", reason: "x", summary: "NOT_ASSESSED - x", missing: [], groupsRead: [], groupsUnreadable: [], fieldsChecked: 0}'

printf '\nmutations unexpected: %s\n' "$BAD"
[ "$BAD" -eq 0 ]
