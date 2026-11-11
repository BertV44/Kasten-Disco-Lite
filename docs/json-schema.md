# JSON report schema

[Back to the README](../README.md)

`KDL.sh --json` writes one JSON document. [`kdl-report.schema.json`](../kdl-report.schema.json) (JSON Schema draft 2020-12, at the root of the repository) is the contract for that document: every key, its type, whether `null` is a legitimate value, and the finite value sets of the status fields. Write a consumer (dashboard, ticket enrichment, diff tool) against the schema, not against a sample report.

## Two version numbers

| Key | Meaning |
|-----|---------|
| `kdlVersion` | The version of the script that wrote the report (for example `2.8.0`). |
| `schemaVersion` | The version of the JSON contract (semver string). It moves only when the shape of the report moves. |
| `generatedAt` | When the run started (UTC, RFC3339 without fraction). Not a version: it dates the report, and `kdl-diff.sh --trend` orders reports by it. |

`schemaVersion` is defined once, as `KDL_SCHEMA_VERSION` next to `KDL_VERSION` in `KDL.sh`. A report **without** `schemaVersion` was written by a KDL older than 2.8.0 and has no contract.

### Versioning rules

| Bump | When |
|------|------|
| MAJOR | A key is removed or renamed, or its type changes. |
| MINOR | A key is added, or a value is added to an enum. |
| PATCH | The schema is corrected without any change to what KDL writes (a description, a tighter or looser constraint that matches what the script always did). |

Reading rule for a consumer: the same MAJOR means every key it relied on is still there with the same type. A higher MINOR can add keys and enum values, so a consumer should treat an unknown enum value as "unknown", not as an error.

## What the schema enforces

- **Closed at the top and at the first level of every section.** The top level and the direct keys of each section (`health`, `bestPractices`, `storageRepositories`, ...) are `additionalProperties: false` and `required`. A key added to `KDL.sh` without a matching schema update fails validation. That is deliberate: the schema is the one place the report shape is written down.
- **Typed below that.** Deeper objects declare the type of each field they carry, but stay open to extra keys, and array items do not mark keys as required (many are published only in some states).
- **`null` is a state, not an omission.** A field that can be unknown says so (`["string","null"]`). `null` means "could not be determined", never "none".
- **Finite value sets are enums.** Statuses (`bestPractices.*`, `storageRepositories.items[].status`, `statusLevel`, `k10SchedulerState`, the `NOT_ASSESSED` family, ...) list every value the script can produce, taken from the code and not from the reports seen so far. A state the lab cannot reach is still in the enum.
- **`schemaVersion` is a `const`.** The schema describes exactly one contract version. A report written under another version is validated against the schema of that version (check out the matching tag).

- **One optional top-level key: `anonymized`.** It is present only in a report written with `--anonymize` and describes the transformation (never the salt). Every other top-level key is required.

Free-text fields (`note`, `verdictGloss`, `procedureError`, ...) are plain strings: their wording is not part of the contract.

## Validating a report

Any draft 2020-12 validator works. The repository ships a check that also verifies the three version declarations agree:

```bash
python3 -m pip install jsonschema        # once; a virtualenv is fine
.github/scripts/check-schema.sh discovery.json
```

It fails when the report does not validate, when `schemaVersion` differs from `KDL_SCHEMA_VERSION` in `KDL.sh`, or when `KDL_SCHEMA_VERSION` differs from the `schemaVersion` constant in the schema. With a virtualenv, point `KDL_PYTHON` at its interpreter (`KDL_PYTHON=.venv/bin/python`). The exit status is 0 (valid), 1 (check failed) or 2 (missing prerequisite or bad usage).

Any other draft 2020-12 validator can be pointed at `kdl-report.schema.json` directly; only `check-schema.sh` also checks the version declarations.

## Changing the report (maintainers)

Every change to the JSON shape is a change to the schema, in the same commit.

1. In `KDL.sh`, add the key to the jq program that builds the report.
2. In `kdl-report.schema.json`, find the section under `$defs` (`$defs/<sectionName>`; the top-level `properties` only reference them) and add the key under its `properties`, with the type, `["...","null"]` if it can be unknown, and an `enum` if the value set is finite. For a key that KDL always publishes, add it to the section's `required`.
3. A brand new top-level key also needs an entry in the root `properties` (a `$ref` to a new `$defs/<name>`, or an inline schema for a scalar) and in the root `required`.
4. Reuse the shared definitions at the top of `$defs`: `count`, `nullableString`, `nullableBoolean`, `nullableInteger`, `nullableNumber`, `stringList`, `okOrNotAssessed`.
5. Bump `KDL_SCHEMA_VERSION` in `KDL.sh` and the `const` of `properties.schemaVersion` in the schema together, following the rules above. `check-schema.sh` refuses a mismatch.
6. Run `.github/scripts/check-schema.sh` on a report from the change.
