# kdl-diff

`kdl-diff.sh` compares KDL JSON reports. It has two modes: the two-report
comparison (snapshot N against N-1, with an exit code that counts regressions)
and `--trend`, which reads N reports and shows how every indicator moved across
them. Both are read-only, need `sh` and `jq` only, and print pure ASCII.

```bash
./kdl-diff.sh baseline.json current.json [--summary] [--json] [--no-color]
./kdl-diff.sh --trend r1.json r2.json ... rN.json [--summary] [--json]
```

## Two-report mode

Reports changes section by section: ransomware readiness (grade and per-pillar
score), licence, backup health, catalog, policies, namespace coverage, policy
analysis, effective RPO, policy run statistics, K10 RBAC, profiles, disaster
recovery, virtualization, resource limits and best practices. Each change is
an improvement, a regression or neutral. The exit code is the number of
regressions, capped at 99; 100 is a usage error.

## Trend mode

`--trend` takes N >= 2 reports. A glob the shell has already expanded works
(`./kdl-diff.sh --trend reports/*.json`); the option may come before or after
the files. `--json` prints the structured result, `--summary` hides the
indicators that did not move. `--no-color` is accepted and has no effect: the
trend output uses no colour.

### Order of the reports

Reports are ordered by an internal timestamp when **every** report carries a
parsable one (UTC, `YYYY-MM-DDTHH:MM:SS[.fff]Z`), looked up at `generatedAt`,
`generated`, `timestamp`, `collectedAt`, `reportTime`, `scanDate`,
`metadata.generatedAt` and `metadata.timestamp`, in that order. KDL 2.8.0 and
later write `generatedAt` (UTC, taken once at the start of the run), so a series
given in any order is sorted chronologically. **KDL 2.7.x and older reports do
not carry any such field**: a series that includes one falls back to the argument
order, oldest first, and the output says so on its second line. In that case
"first degraded" and "persists" count reports, not days. Name the files so the
shell glob sorts them chronologically.

### What is trended

Each indicator is a row, one value per report, grouped like the two-report
sections: ransomware score and each pillar, success rate, failed actions, stuck
actions, catalog free space, licence presence and consumption, policies with
export, unprotected namespaces (and each namespace), empty policies (and each
one), genuine redundant pairs, policies in RPO drift (and each one), snapshot
and export phase unknown counts, residual snapshots (beyond threshold,
unretained, oldest unretained, orphaned restore points), repository counts and
the status of every repository, disaster recovery enabled, unprotected VMs,
containers without limits, immutable profiles, and every best-practice status
(the keys are read from the reports, so a check added later is picked up).
Counts that carry no judgement (policies, restore points, profiles, KDR mode,
catalog size, which policies exist) are shown as series only.

For every scored row the output gives:

| Verdict | Meaning |
|---------|---------|
| `DEGRADED @#k, persists n reports` | The value got worse at report k and has not improved since. `n` counts reports from k to the latest assessed one. |
| `recovered (degraded @#a, improved @#b)` | It got worse, then improved back to at least its best value. |
| `improved @#b` | It got better; `still worse than best (#k)` is added when it has not regained its best value. |
| `stable`, `stable (good)`, `stable (bad)` | No movement; for statuses, the level it stayed at. |
| `one assessed report only`, `not assessed in any report` | Nothing to compare. |

"Worse" is a higher value for lower-is-better counts, a lower value for
higher-is-better ones, and a move from a good to a not-good status. Good
statuses are `ENABLED`, `CONFIGURED`, `COMPLETE`, `OK`, `IN_USE` (the
two-report mode's list) plus `PRESENT` for the licence, `true` for KDR and
`OK`/`IDLE` for a repository. Any change is counted, however small, like the
two-report mode does. A trailing `first degraded @#k` appears when an earlier
degradation preceded the current one.

### Absent and not assessed are never zero

A cell reads `absent` when the report does not carry the indicator, and keeps
its own text (`NOT_ASSESSED`, `N/A`, `UNKNOWN`) when KDL could not assess it.
Counts that depend on a section that was not assessed (unprotected namespaces
when coverage is `NOT_ASSESSED`, residual snapshots, orphaned restore points,
repository counts when the maintenance check is `NOT_ASSESSED`) read
`NOT_ASSESSED` instead of the count they would otherwise show. These cells are
skipped when comparing: the next assessed value is compared with the last
assessed one, and the verdict adds `not assessed #k` or `absent #k`. A
degradation seen right after a gap is flagged `previous assessed value was
before a gap`: it may have happened inside the gap. An indicator that is absent
from every report is left out and counted in the footer.

### Exit code

The number of scored top-level indicators still degraded at the latest assessed
report, capped at 99. A repository counted in an aggregate (`FAILING_STALE`) and
as its own row counts twice. The per-namespace and per-policy rows are details
of their count and are not counted. 100 is a usage error (fewer than two
reports, unreadable file, not a JSON object).

### JSON output

`--json` prints one object: `reports` (path, KDL, Kasten and schema versions,
timestamp, argument position), `ordering`, `schema`, `indicators` and `summary`.
Each indicator has `values` (null = absent), `assessment` (`assessed`,
`not_assessed` or `absent` per report), `state`, `firstDegradation`,
`degradedSince`, `persistsReports`, `improvedAt`, `unassessedAt` and
`absentAt`. All indexes are 1-based report positions in the printed order.

### Example

```
$ ./kdl-diff.sh --trend r1.json r2.json r3.json r4.json r5.json r6.json --summary

== Backup Health ==
                  #1   | #2   | #3   | #4     | #5   | #6
success rate (%)  90.0 | 88.0 | 70.0 | absent | 80.0 | 95.0  recovered (degraded @#2, improved @#5,#6); absent #4
failed actions    10   | 12   | 40   | 40     | 25   | 5     recovered (degraded @#2, improved @#5,#6)

== Namespace Coverage ==
                               #1 | #2 | #3  | #4           | #5  | #6
unprotected namespaces         1  | 1  | 2   | NOT_ASSESSED | 2   | 2    DEGRADED @#3, persists 4 reports; not assessed #4
unprotected: k10rbac-test-ns2  no | no | yes | NOT_ASSESSED | yes | yes  DEGRADED @#3, persists 4 reports; not assessed #4

== Best Practices ==
                       #1      | #2      | #3             | #4             | #5             | #6
monitoring             ENABLED | ENABLED | NOT_CONFIGURED | NOT_CONFIGURED | NOT_CONFIGURED | NOT_CONFIGURED  DEGRADED @#3, persists 4 reports
```

## schemaVersion

From KDL 2.8.0 the JSON carries a top-level `schemaVersion`, a semver string
(`"1.0.0"`). MAJOR changes when a key is removed, renamed or changes type;
MINOR when a key is added. A report without the key predates 2.8.0.

Both modes print the versions they compare. Reports without the key add
nothing to the output, and the same version on both sides adds one line
(`Schema:   1.0.0 (same on both sides)`).

When the MAJOR versions differ, a warning says that some comparisons may be
wrong, and the comparison continues on a best-effort basis:

- Two-report mode: a `Schema compatibility` section lists every key this
  comparison reads that exists on one side only, as `[N/C]` (not comparable),
  never as removed. The deltas printed above for those keys come from a
  missing value read as 0 and carry no meaning. `--json` adds a `schema`
  object with the same list.
- Trend mode: an indicator absent from a report is `absent` in the series, and
  a degradation across a MAJOR boundary is marked `across a schema MAJOR
  change`.

A report with no `schemaVersion` next to one that has it is shown as `absent
(before 2.8.0)` and does not trigger the MAJOR warning, since its schema is
unknown.
