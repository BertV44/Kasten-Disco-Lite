# kdl-schema-tools

Maintainer tooling for `kdl-report.schema.json`. Not shipped: kept off `main`
(listed in `.gitignore`, committed with `git add -f` on the dev branches, like the
`kdl-*-test.sh` harnesses). Every script finds the repository from its own location
and takes its inputs as arguments; run them from the repository root.

The committed schema is **hand-maintained** (procedure: `docs/json-schema.md`,
"Changing the report"). These tools help to draft it, to prove it, and to keep
proving it. They need `python3` with `jsonschema` 4+ (a virtualenv is fine):

```sh
python3 -m venv .scratch/venv && .scratch/venv/bin/pip install jsonschema
export KDL_PYTHON=.scratch/venv/bin/python
```

| Tool | Use |
|------|-----|
| `build_schema.py OUT.json REPORT.json...` | Drafts a schema from many real reports (types, `null`, array items, dynamic keys) and overlays what the code says and the reports cannot (status enums, the 2.8.0 keys, which keys are required). The first report fixes the key order and must come from the current `KDL.sh`; feed it as many varied reports as you have (replay of the lab corpus, the cases of `kdl-maintenance-test.sh`, an `--anonymize` report). `schemaVersion` is read from `KDL.sh`. |
| `infer.py` | The type-inference engine `build_schema.py` imports. Not run on its own. |
| `valall.py SCHEMA REPORT... [--inject]` | Validates many reports at once and aggregates the errors by path (`--inject` sets `schemaVersion` first, for reports written before 2.8.0). Use it after a change on every report you can produce. |
| `mutate.sh REPORT.json [WORKDIR]` | Breaks a valid report one way at a time (unknown key, missing key, wrong type, wrong enum, bad `generatedAt`, ...) and checks that `.github/scripts/check-schema.sh` refuses each, and accepts the controls. Prints `UNEXPECTED` and exits 1 otherwise. |

## Typical session

1. Change `KDL.sh`, then the schema by hand (or draft it: `python3 kdl-schema-tools/build_schema.py .scratch/draft.json REPORT...` and diff against the committed file; expect cosmetic differences, `$ref` against an inline type and descriptions, and port what is intended).
2. `python3 kdl-schema-tools/valall.py kdl-report.schema.json REPORT...` on every report available: replay (`kdl-replay.sh run`), `--anonymize` (`kdl-replay.sh run CORPUS REPO OUT ns --anonymize`), maintenance cases (`.scratch/m/runs/*.json`).
3. `sh kdl-schema-tools/mutate.sh REPORT.json` and `sh .github/scripts/ci.sh`.
