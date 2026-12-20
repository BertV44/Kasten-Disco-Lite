#!/bin/sh
# check-schema.sh -- validate a KDL JSON report against kdl-report.schema.json.
#
#   .github/scripts/check-schema.sh <report.json>
#
# Three checks, all must hold:
#   1. the report validates against the schema (JSON Schema 2020-12). The
#      schema is closed (additionalProperties false) at the top level and at
#      the first level of every section, so a key added to KDL.sh without a
#      schema update fails here;
#   2. report.schemaVersion == KDL_SCHEMA_VERSION in KDL.sh;
#   3. KDL_SCHEMA_VERSION == properties.schemaVersion.const in the schema.
#
# Needs python3 and the `jsonschema` package, version 4 or later (pip install jsonschema; in CI,
# `python3 -m pip install jsonschema`). KDL_PYTHON overrides the interpreter,
# e.g. KDL_PYTHON=.scratch/venv/bin/python for a virtualenv.
# Exit: 0 ok, 1 check failed, 2 usage or missing prerequisite.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SCHEMA="$ROOT/kdl-report.schema.json"
KDL="$ROOT/KDL.sh"
PY="${KDL_PYTHON:-python3}"

[ $# -eq 1 ] || { echo "usage: check-schema.sh <report.json>" >&2; exit 2; }
REPORT="$1"
[ -f "$REPORT" ] || { echo "check-schema: no such report: $REPORT" >&2; exit 2; }
[ -f "$SCHEMA" ] || { echo "check-schema: schema not found: $SCHEMA" >&2; exit 2; }
[ -f "$KDL" ] || { echo "check-schema: KDL.sh not found: $KDL" >&2; exit 2; }

if ! command -v "$PY" >/dev/null 2>&1; then
  echo "check-schema: $PY not found. Install python3, then: $PY -m pip install jsonschema" >&2
  exit 2
fi
if ! "$PY" -c 'import jsonschema' >/dev/null 2>&1; then
  echo "check-schema: the python 'jsonschema' package is missing." >&2
  echo "  install it with:  $PY -m pip install jsonschema" >&2
  echo "  (or in a virtualenv: $PY -m venv .venv && .venv/bin/pip install jsonschema," >&2
  echo "   then run with KDL_PYTHON=.venv/bin/python)" >&2
  exit 2
fi

# The one definition of the schema version lives in KDL.sh.
KDL_SV=$(sed -n 's/^KDL_SCHEMA_VERSION="\([^"]*\)".*$/\1/p' "$KDL" | head -n 1)
[ -n "$KDL_SV" ] || { echo "check-schema: KDL_SCHEMA_VERSION not found in KDL.sh" >&2; exit 1; }

"$PY" - "$REPORT" "$SCHEMA" "$KDL_SV" <<'PY'
import json, sys
try:
    from jsonschema import Draft202012Validator
except ImportError:
    print("check-schema: jsonschema is too old for draft 2020-12 (need >= 4): python3 -m pip install -U jsonschema")
    sys.exit(2)

report_path, schema_path, kdl_sv = sys.argv[1:4]
try:
    report = json.load(open(report_path))
except Exception as e:
    print("check-schema: FAIL: %s is not valid JSON: %s" % (report_path, e)); sys.exit(1)
schema = json.load(open(schema_path))
Draft202012Validator.check_schema(schema)

bad = 0
schema_sv = schema.get("properties", {}).get("schemaVersion", {}).get("const")
report_sv = report.get("schemaVersion") if isinstance(report, dict) else None
print("check-schema: report schemaVersion=%r  KDL.sh KDL_SCHEMA_VERSION=%r  schema const=%r"
      % (report_sv, kdl_sv, schema_sv))
if kdl_sv != schema_sv:
    print("check-schema: FAIL: KDL_SCHEMA_VERSION (%s) != schema const (%s): bump both together"
          % (kdl_sv, schema_sv)); bad += 1
if report_sv != kdl_sv:
    print("check-schema: FAIL: report schemaVersion (%r) != KDL_SCHEMA_VERSION (%s)"
          % (report_sv, kdl_sv)); bad += 1

errs = sorted(Draft202012Validator(schema).iter_errors(report), key=lambda e: [str(p) for p in e.absolute_path])
for e in errs[:40]:
    loc = "/" + "/".join(str(p) for p in e.absolute_path)
    print("check-schema: FAIL: %s: %s" % (loc if loc != "/" else "(root)", e.message[:300]))
if len(errs) > 40:
    print("check-schema: ... %d more schema errors" % (len(errs) - 40))
if errs:
    bad += 1
if bad:
    sys.exit(1)
print("check-schema: OK")
PY
