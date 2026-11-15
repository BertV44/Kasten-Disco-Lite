#!/bin/sh
set -eu

##############################################################################
# Kasten Discovery Lite - Diff Tool v1.0
# Author: Bertrand CASTAGNET - EMEA TAM
#
# Compares two KDL JSON outputs and reports changes section by section.
# Designed for trimestrial TAM engagements (snapshot N vs N-1) and CI gates
# (exit code = number of regressions).
#
# Usage:
#   ./kdl-diff.sh <baseline.json> <current.json> [options]
#   ./kdl-diff.sh --trend <r1.json> <r2.json> ... <rN.json> [options]   (N >= 2)
#
# Options:
#   --trend       Trend over N reports: per-indicator series, first degradation,
#                 persistence, improvements. Reports are ordered by an internal
#                 timestamp when every report carries one, else by argument
#                 order (oldest first). Works with --json, --summary.
#   --json        Output as structured JSON (machine-readable)
#   --no-color    Disable ANSI colors (auto-disabled when not a TTY)
#   --summary     Human output: only show sections with changes
#   --help, -h    Show this help
#   --version, -V Show version
#
# Exit codes:
#   0     No regressions detected
#   1-99  Number of regressions (e.g. ransomware grade down, more empty policies,
#         more failed actions, KDR turned off, etc.) — capped at 99.
#         With --trend: number of indicators still degraded in the latest
#         assessed report, capped at 99.
#   100   Usage error (missing arguments, file not found, invalid JSON)
#
# Designed paired with KDL v2.0. Accepts JSON from older KDL versions: missing
# keys produce "n/a" in the diff rather than crashing.
##############################################################################

KDL_DIFF_VERSION="1.0"
MODE="human"
USE_COLOR=true
SUMMARY_ONLY=false
BASELINE=""
CURRENT=""
TREND=false
TREND_FILES=""

### -------------------------
### CLI parsing
### -------------------------
# --trend may come after the files: look for it before consuming the positionals.
for _a in "$@"; do
  if [ "$_a" = "--trend" ]; then TREND=true; fi
done
while [ $# -gt 0 ]; do
  case "$1" in
    --json) MODE="json" ;;
    --no-color) USE_COLOR=false ;;
    --trend) TREND=true ;;
    --summary) SUMMARY_ONLY=true ;;
    --help|-h)
      sed -n '/^# Usage:/,/^# Designed paired/{p;/^# Designed paired/q;}' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --version|-V)
      echo "kdl-diff v${KDL_DIFF_VERSION}"
      exit 0
      ;;
    --*)
      echo "Unknown option: $1" >&2
      echo "Use --help for usage" >&2
      exit 100
      ;;
    *)
      if [ "$TREND" = true ]; then
        TREND_FILES="${TREND_FILES}${TREND_FILES:+
}$1"
      elif [ -z "$BASELINE" ]; then
        BASELINE="$1"
      elif [ -z "$CURRENT" ]; then
        CURRENT="$1"
      else
        echo "Too many positional arguments: $1" >&2
        exit 100
      fi
      ;;
  esac
  shift
done

### -------------------------
### Trend mode (--trend r1.json ... rN.json)
### -------------------------
# Self-contained: reads N reports, prints a per-indicator series and exits
# before any two-report code runs, so the two-report output is untouched.
# The jq programs go through files (heredoc), never through arguments, and the
# reports themselves are only ever given to jq as files (MAX_ARG_STRLEN).
kdl_trend_run() {
  _nl='
'
  _oifs=$IFS
  IFS=$_nl
  set -f
  # shellcheck disable=SC2086
  set -- $TREND_FILES
  set +f
  IFS=$_oifs

  if [ $# -lt 2 ]; then
    echo "Error: --trend needs at least 2 reports (got $#)" >&2
    echo "Usage: $0 --trend <r1.json> <r2.json> ... <rN.json> [--json|--summary]" >&2
    exit 100
  fi
  for _f in "$@"; do
    if [ ! -r "$_f" ]; then
      echo "Error: report not readable: $_f" >&2
      exit 100
    fi
    if [ ! -s "$_f" ] || ! jq -e 'type == "object"' "$_f" >/dev/null 2>&1; then
      echo "Error: report is not a JSON object: $_f" >&2
      exit 100
    fi
  done

  _tdir=$(mktemp -d "${TMPDIR:-/tmp}/kdl-trend.XXXXXX") || {
    echo "Error: cannot create a temporary directory" >&2
    exit 100
  }
  trap 'rm -rf "$_tdir"' EXIT
  trap 'rm -rf "$_tdir"; exit 100' INT TERM

  cat > "$_tdir/build.jq" <<'KDL_TREND_BUILD_JQ'
# kdl-diff --trend, step 1. Input: every report, slurped (jq -s), in argument order.
# Args: $names (paths, same order), $diffver.
# Output: one JSON document (reports, ordering, schema, indicators, summary).
# jq 1.6 compatible: no pick/abs/toarray/getpath/2, every `if` has an `else`.

def tryv(f): try f catch null;
def isna: type == "string" and (. == "NOT_ASSESSED" or . == "N/A" or . == "UNKNOWN");
def asnum: if type == "number" then .
           elif type == "string" then (. as $x | try tonumber catch $x)
           else . end;
def scalar: if type == "object" or type == "array" then null else . end;
def alen: if type == "array" then length else null end;
def gate($st; $v): if $st == "NOT_ASSESSED" then "NOT_ASSESSED" else $v end;
def strv: if type == "boolean" or type == "number" then tostring else scalar end;

def num($id; $g; $l; $dir; $v):
  {id: $id, group: $g, label: $l, kind: "num", dir: $dir, v: ($v | asnum)};
def info($id; $g; $l; $v):
  {id: $id, group: $g, label: $l, kind: "info", v: ($v | scalar)};
def sta($id; $g; $l; $good; $v):
  {id: $id, group: $g, label: $l, kind: "status", good: $good, v: ($v | strv)};
def sta($id; $g; $l; $good; $neutral; $v):
  {id: $id, group: $g, label: $l, kind: "status", good: $good, neutral: $neutral, v: ($v | strv)};
def setrow($id; $g; $l; $bad; $v):
  {id: $id, group: $g, label: $l, kind: "set", bad: $bad, v: $v};

# Every indicator of one report. A value is null when the report does not carry
# it ("absent"), a string in NOT_ASSESSED / N/A / UNKNOWN when KDL could not
# assess it; never a zero stand-in.
def rows:
  . as $r
  | tryv($r.coverage.protection.status) as $covSt
  | tryv($r.residualSnapshots.status) as $resSt
  | tryv($r.orphanedRestorePoints.status) as $orpSt
  | tryv($r.bestPractices.storageRepositoryMaintenance) as $repSt
  | ("Ransomware Readiness") as $G1
  | [
    num("rr.score"; $G1; "score (/100)"; "up"; tryv($r.ransomwareReadiness.score)),
    info("rr.grade"; $G1; "grade"; tryv($r.ransomwareReadiness.grade)),
    ((tryv($r.ransomwareReadiness.pillars | to_entries) // [])[]
       | num("rr.pillar." + .key; $G1; "pillar " + .key; "up"; tryv(.value.score))),

    num("hb.rate"; "Backup Health"; "success rate (%)"; "up"; tryv($r.health.backups.successRate)),
    num("hb.failed"; "Backup Health"; "failed actions"; "down"; tryv($r.health.backups.failedActions)),
    info("hb.completed"; "Backup Health"; "completed actions"; tryv($r.health.backups.completedActions)),
    info("hb.rp"; "Backup Health"; "restore points"; tryv($r.health.backups.restorePoints)),
    num("stuck.count"; "Backup Health"; "stuck actions"; "down"; tryv($r.stuckActions.count)),

    num("cat.free"; "Catalog"; "free space (%)"; "up"; tryv($r.catalog.freeSpacePercent)),
    info("cat.size"; "Catalog"; "size"; tryv($r.catalog.size)),

    sta("lic.status"; "Licence"; "licence presence"; ["PRESENT"]; tryv($r.license.status)),
    sta("lic.cons"; "Licence"; "node consumption"; ["OK"]; tryv($r.license.nodeConsumption.status)),

    info("pol.count"; "Policies"; "policies"; tryv($r.policies.count)),
    num("pol.export"; "Policies"; "with export"; "up"; tryv($r.policies.withExport)),
    info("pol.paused"; "Policies"; "paused"; tryv($r.policies.pausedCount)),
    setrow("pol.names"; "Policies"; "policy "; false;
           (tryv($r.policies.items | map(.name)))),

    num("cov.unprot"; "Namespace Coverage"; "unprotected namespaces"; "down";
        gate($covSt; (tryv($r.coverage.unprotectedNamespaces.items | alen)))),
    setrow("cov.unprot.ns"; "Namespace Coverage"; "unprotected: "; true;
        gate($covSt; (tryv($r.coverage.unprotectedNamespaces.items | if type == "array" then . else null end)))),

    num("pa.empty"; "Policy Analysis"; "empty policies"; "down";
        tryv($r.policyAnalysis.emptyPolicies | map(.name) | alen)),
    setrow("pa.empty.names"; "Policy Analysis"; "empty: "; true;
        tryv($r.policyAnalysis.emptyPolicies | map(.name))),
    num("pa.redundant"; "Policy Analysis"; "genuine redundant pairs"; "down";
        tryv($r.policyAnalysis.summary.redundantPairsGenuine)),
    setrow("pa.paused.names"; "Policy Analysis"; "paused: "; false;
        tryv($r.policyAnalysis.resolved | map(select(.pausedState == "paused") | .name))),

    num("rpo.drift"; "Effective RPO"; "policies in RPO drift"; "down";
        tryv($r.policyRunStats.effectiveRpo.items | map(select(.drift == true) | .name) | alen)),
    setrow("rpo.drift.names"; "Effective RPO"; "drift: "; true;
        tryv($r.policyRunStats.effectiveRpo.items | map(select(.drift == true) | .name))),

    num("rs.snapunk"; "Policy Run Statistics"; "snapshot-phase unknown"; "down";
        tryv($r.policyRunStats.phaseBreakdown.overall.snapshot.unknownCount)),
    num("rs.expunk"; "Policy Run Statistics"; "export-phase unknown"; "down";
        tryv($r.policyRunStats.phaseBreakdown.overall.export.unknownCount)),
    info("rs.sample"; "Policy Run Statistics"; "run sample size";
        (if tryv($r.policyRunStats.averageDuration.scope) == "app-policies"
         then tryv($r.policyRunStats.averageDuration.sampleCount) else null end)),

    num("res.beyond"; "Residual Snapshots"; "beyond threshold"; "down";
        gate($resSt; tryv($r.residualSnapshots.beyondThreshold))),
    num("res.unretained"; "Residual Snapshots"; "unretained"; "down";
        gate($resSt; tryv($r.residualSnapshots.unretained))),
    num("res.oldest"; "Residual Snapshots"; "oldest unretained (days)"; "down";
        gate($resSt; tryv($r.residualSnapshots.oldestUnretainedDays))),
    num("orph.count"; "Residual Snapshots"; "orphaned restore points"; "down";
        gate($orpSt; tryv($r.orphanedRestorePoints.count))),

    num("sr.failing"; "Storage Repositories"; "FAILING"; "down";
        gate($repSt; tryv($r.storageRepositories.failingCount))),
    num("sr.failstale"; "Storage Repositories"; "FAILING_STALE"; "down";
        gate($repSt; tryv($r.storageRepositories.failingStaleCount))),
    num("sr.stale"; "Storage Repositories"; "STALE"; "down";
        gate($repSt; tryv($r.storageRepositories.staleCount))),
    num("sr.overdue"; "Storage Repositories"; "OVERDUE"; "down";
        gate($repSt; tryv($r.storageRepositories.overdueCount))),
    ((tryv($r.storageRepositories.items | if type == "array" then . else [] end) // [])[]
       | sta("sr.repo." + (.name // "?"); "Storage Repositories"; "repo " + (.name // "?");
             ["OK", "IDLE"]; ["DISABLED", "READ_ONLY"]; tryv(.status))),

    sta("dr.enabled"; "Disaster Recovery"; "KDR enabled"; ["true"]; tryv($r.disasterRecovery.enabled)),
    info("dr.mode"; "Disaster Recovery"; "KDR mode"; tryv($r.disasterRecovery.mode)),

    info("vm.total"; "Virtualization"; "total VMs"; tryv($r.virtualization.totalVMs)),
    num("vm.unprot"; "Virtualization"; "unprotected VMs"; "down"; tryv($r.virtualization.protection.unprotectedVMs)),

    num("rl.nolimit"; "K10 Resource Limits"; "containers without limits"; "down";
        tryv($r.k10Resources.summary.withoutLimits)),

    num("prof.immut"; "Profiles"; "immutable profiles"; "up"; tryv($r.profiles.immutableCount)),
    info("prof.count"; "Profiles"; "profiles"; tryv($r.profiles.items | alen)),

    info("rbac.human"; "K10 RBAC"; "human subjects";
         tryv($r.k10Rbac.subjects.items | map(select(.kind == "User" or .kind == "Group")) | length)),

    ((tryv($r.bestPractices | to_entries) // [])[]
       | select((.value | type) == "string")
       | sta("bp." + .key; "Best Practices"; .key;
             ["ENABLED", "CONFIGURED", "COMPLETE", "OK", "IN_USE"]; .value))
  ];

# ---- classification of one value against its indicator -----------------------
def cls($row):
  . as $v
  | if $v == null then "absent"
    elif ($v | isna) then "na"
    elif $row.kind == "info" then "val"
    elif $row.kind == "num" then (if ($v | type) == "number" then "val" else "na" end)
    else (if any(($row.neutral // [])[]; . == $v) then "na" else "val" end) end;
def rank($row):
  . as $v
  | if $row.kind == "num" then (if $row.dir == "up" then $v else (0 - $v) end)
    else (if any($row.good[]; . == $v) then 1 else 0 end) end;

# ---- trend analysis of one series -------------------------------------------
# Positions are 0-based inside; every published index is 1-based.
def analyse($row; $majors):
  $row.series as $vs
  | ($vs | length) as $n
  | [range(0; $n) | select(($vs[.] | cls($row)) == "val")] as $A
  | [range(0; $n) | select(($vs[.] | cls($row)) == "na")] as $NA
  | [range(0; $n) | select($vs[.] == null)] as $ABS
  | ($row | del(.series)) as $meta
  | if $row.kind == "info" then
      {state: "info", unassessedAt: ($NA | map(. + 1)), absentAt: ($ABS | map(. + 1))}
    else
      [range(1; ($A | length)) as $k
        | $A[$k - 1] as $p | $A[$k] as $i
        | (($vs[$i] | rank($row)) - ($vs[$p] | rank($row))) as $d
        | {p: $p, i: $i, s: (if $d > 0 then 1 elif $d < 0 then -1 else 0 end)}] as $steps
      | ([$steps[] | select(.s < 0)] | .[0]) as $firstWorse
      | [$steps[] | select(.s > 0) | .i] as $imps
      | ([range(0; ($steps | length)) | select($steps[.].s > 0)] | last) as $lb
      | (if $lb == null then $steps else $steps[($lb + 1):] end) as $suffix
      | ([$suffix[] | select(.s < 0)] | .[0]) as $ep
      | ($A | last) as $lastA
      | ([$A[] | $vs[.] | rank($row)] | max) as $bestRank
      | (if $lastA == null then null else ($vs[$lastA] | rank($row)) end) as $latestRank
      | ([$A[] | select(($vs[.] | rank($row)) == $bestRank)] | .[0]) as $bestIdx
      | (if ($A | length) == 0 then "unassessed"
         elif ($A | length) == 1 then "single"
         elif $ep != null then "degraded"
         elif ($imps | length) > 0 then
           (if $firstWorse != null and $latestRank >= $bestRank then "recovered" else "improved" end)
         else "stable" end) as $state
      | def crosses($a; $b):
          ($majors[$a] != null and $majors[$b] != null and $majors[$a] != $majors[$b]);
      {
        state: $state,
        firstDegradation: (if $firstWorse == null then null else ($firstWorse.i + 1) end),
        degradedSince: (if $ep == null then null else ($ep.i + 1) end),
        persistsReports: (if $ep == null then null else ($lastA - $ep.i + 1) end),
        afterGap: (if $ep == null then false else ($ep.p != ($ep.i - 1)) end),
        acrossSchemaMajor: (if $ep == null then false else crosses($ep.p; $ep.i) end),
        improvedAt: ($imps | map(. + 1)),
        belowBest: ($state == "improved" and $latestRank < $bestRank),
        bestAt: (if $state == "improved" and $latestRank < $bestRank then ($bestIdx + 1) else null end),
        stableLevel: (if $state == "stable" and $row.kind == "status"
                      then (if $latestRank == 1 then "good" else "bad" end) else null end),
        latestAssessed: (if $lastA == null then null else ($lastA + 1) end),
        unassessedAt: ($NA | map(. + 1)),
        absentAt: ($ABS | map(. + 1))
      }
    end;

# =============================== main =========================================
. as $reports
| ($reports | length) as $n
# -- ordering: internal timestamp when EVERY report has a parsable one ---------
| ([["generatedAt"], ["generated"], ["timestamp"], ["collectedAt"], ["reportTime"],
    ["scanDate"], ["metadata", "generatedAt"], ["metadata", "timestamp"]]
   | map(select(. as $p
         | all($reports[];
             (try getpath($p) catch null) as $t
             | ($t | type) == "string"
               and ($t | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$")))))
   | .[0]) as $tsPath
| (if $tsPath == null
   then [range(0; $n)]
   else ([range(0; $n)] | sort_by($reports[.] | getpath($tsPath) | sub("\\.[0-9]+"; ""))) end) as $order
| [$order[] | $reports[.]] as $rs
| [$order[] | $names[.]] as $ns
| [$rs[] | rows] as $rr
# -- per-report metadata + schema ---------------------------------------------
| [$rs[] | tryv(.schemaVersion | if type == "string" then . else null end)] as $schemas
| [$schemas[] | if . == null then null
                 elif test("^[0-9]+\\.[0-9]+\\.[0-9]+") then split(".")[0]
                 else null end] as $majors
| ([$majors[] | select(. != null)] | unique) as $distinctMajors
| [range(0; $n) as $i | {
    index: ($i + 1),
    argumentPosition: ($order[$i] + 1),
    path: $ns[$i],
    kdlVersion: tryv($rs[$i].kdlVersion),
    kastenVersion: tryv($rs[$i].kastenVersion),
    schemaVersion: $schemas[$i],
    timestamp: (if $tsPath == null then null else ($rs[$i] | getpath($tsPath)) end)
  }] as $meta
# -- anonymized reports: are the pseudonyms of the series the same? ---------------
| [$rs[] | tryv(.anonymized | if type == "object" and .enabled == true then . else null end)] as $an
| ([$an[] | select(. != null)]) as $anon
| (if ($anon | length) == 0 then null
   elif ($anon | length) < $n then "only some of the reports are anonymized"
   elif any($anon[]; .stable != true) then "a report was anonymized without a salt (random pseudonyms)"
   elif ([$anon[] | .saltId // "?"] | unique | length) > 1 then "the reports were anonymized with different salts"
   else null end) as $ncReason
# -- rows by id, first-appearance order ---------------------------------------
| (reduce ($rr[][]) as $d ({ids: [], defs: {}};
     if .defs[$d.id] != null then . else (.defs[$d.id] = ($d | del(.v))) | (.ids += [$d.id]) end)) as $reg
| [$rr[] | (map({key: .id, value: .v}) | from_entries)] as $vm
| [$reg.ids[] | . as $id | $reg.defs[$id] as $rowdef
   | $rowdef + {series: [range(0; $n) as $i | $vm[$i][$id]]}] as $raw
# -- expand sets into one row per member (cap 40 per set) ---------------------
| [$raw[] | if .kind != "set" then .
    else . as $s
      | (reduce (.series[] | select(type == "array") | .[]) as $m ([]; if index([$m]) == null then . + [$m] else . end)) as $members
      | ($members[0:40]) as $shown
      | ($shown[] | . as $m
          | {id: ($s.id + ":" + $m), group: $s.group, label: ($s.label + $m), member: true,
             kind: (if $s.bad then "status" else "info" end), good: ["no"],
             series: [$s.series[] | . as $x
                      | if $x == null then null
                        elif ($x | type) == "string" then $x
                        else (if any($x[]; . == $m) then "yes" else "no" end) end]})
    end] as $expanded
| ([$raw[] | select(.kind == "set")
    | (reduce (.series[] | select(type == "array") | .[]) as $m ([]; if index([$m]) == null then . + [$m] else . end) | length) as $t
    | select($t > 40) | $t - 40] | add // 0) as $membersOmitted
# drop indicators absent from every report (nothing to trend)
| ([$expanded[] | select(all(.series[]; . == null))] | length) as $droppedAbsent
| [$expanded[] | select(all(.series[]; . == null) | not)] as $kept
| [$kept[] | . as $row | (analyse($row; $majors)) as $a
   | {id, group, label: .label, kind, direction: (.dir // null), member: (.member // false),
      values: .series,
      assessment: [.series[] | cls($row) | if . == "val" then "assessed" elif . == "na" then "not_assessed" else "absent" end]}
     + $a
   | if (.member and ($ncReason != null)) then .state = "not_comparable" else . end] as $inds
| ($inds | map(select(.member | not))) as $top
| ($top | map(select(.state == "degraded"))) as $deg
| (($deg | length) | if . > 99 then 99 else . end) as $exit
| {
    mode: "trend",
    diffVersion: $diffver,
    reportCount: $n,
    ordering: (if $tsPath == null
      then {by: "argument-order", field: null,
            note: "no internal timestamp found in every report: reports kept in argument order (oldest first assumed)"}
      else {by: "timestamp", field: ($tsPath | join(".")),
            note: "reports ordered by their internal timestamp"} end),
    reports: $meta,
    schema: {
      versions: $schemas,
      distinctMajors: $distinctMajors,
      absentIn: [range(0; $n) | select($schemas[.] == null) | . + 1],
      majorMismatch: (($distinctMajors | length) > 1),
      note: (if ($distinctMajors | length) > 1
             then "schemaVersion MAJOR differs between reports: some comparisons may be wrong; an indicator absent on one side is not comparable, not removed"
             else null end)
    },
    indicators: $inds,
    omittedAbsentEverywhere: $droppedAbsent,
    memberRowsOmitted: $membersOmitted,
    summary: {
      indicators: ($top | length),
      degraded: ($deg | length),
      degradedIds: ($deg | map(.id)),
      recovered: ($top | map(select(.state == "recovered")) | length),
      improved: ($top | map(select(.state == "improved")) | length),
      stable: ($top | map(select(.state == "stable")) | length),
      singleAssessed: ($top | map(select(.state == "single")) | length),
      neverAssessed: ($top | map(select(.state == "unassessed")) | length),
      notAssessedInLatest: ($top | map(select(.kind != "info" and (.assessment | last) != "assessed")) | length),
      exitCode: $exit
    }
  } + (if $ncReason != null then {anonymization: {notComparable: true, reason: $ncReason}} else {} end)
KDL_TREND_BUILD_JQ

  cat > "$_tdir/render.jq" <<'KDL_TREND_RENDER_JQ'
# kdl-diff --trend, step 2. Input: the JSON built by step 1. Output: aligned ASCII text.
# Args: $summaryOnly (bool).

def pad($w): . + (if $w > length then (" " * ($w - length)) else "" end);
def cell: if . == null then "absent" elif type == "string" then . elif type == "number" then tostring else tojson end;
def rn: "#" + tostring;
def rnlist: map(rn) | join(",");
def maxlen: (map(length) | max) // 0;

def verdict:
  (if .state == "degraded" then
     "DEGRADED @" + (.degradedSince | rn) + ", persists " + (.persistsReports | tostring)
     + (if .persistsReports == 1 then " report" else " reports" end)
     + (if .firstDegradation != .degradedSince then " (first degraded @" + (.firstDegradation | rn) + ")" else "" end)
     + (if .afterGap then " (previous assessed value was before a gap)" else "" end)
     + (if .acrossSchemaMajor then " (across a schema MAJOR change)" else "" end)
     + (if .latestAssessed != null and (.assessment | last) != "assessed"
        then " (last assessed " + (.latestAssessed | rn) + ")" else "" end)
   elif .state == "recovered" then
     "recovered (degraded @" + (.firstDegradation | rn) + ", improved @" + (.improvedAt | rnlist) + ")"
   elif .state == "improved" then
     "improved @" + (.improvedAt | rnlist)
     + (if .belowBest then ", still worse than best (" + (.bestAt | rn) + ")" else "" end)
   elif .state == "stable" then
     "stable" + (if .stableLevel != null then " (" + .stableLevel + ")" else "" end)
   elif .state == "single" then "one assessed report only"
   elif .state == "unassessed" then "not assessed in any report"
   elif .state == "not_comparable" then "not comparable (pseudonyms differ between the reports)"
   else "" end)
  + (if (.unassessedAt | length) > 0 and .state != "info" and .state != "unassessed" then "; not assessed " + (.unassessedAt | rnlist) else "" end)
  + (if (.absentAt | length) > 0 and .state != "info" then "; absent " + (.absentAt | rnlist) else "" end);

. as $d
| ($d.reportCount) as $n
| ([$d.indicators[] | .group] | reduce .[] as $g ([]; if index([$g]) == null then . + [$g] else . end)) as $groups
| (
  "Kasten Discovery Lite - Diff Trend (kdl-diff v" + $d.diffVersion + ")",
  "====================================================",
  "Reports: \($n)   ordering: \($d.ordering.by)"
    + (if $d.ordering.field != null then " (field " + $d.ordering.field + ")" else "" end),
  (if $d.ordering.by == "argument-order"
   then "[NOTE] " + $d.ordering.note + "; \"first degraded\" and \"persists\" count reports, not days."
   else empty end),
  ($d.reports[] | "  " + (.index | rn) + "  " + .path
     + "  (KDL v" + (.kdlVersion // "?") + ", Kasten " + (.kastenVersion // "?")
     + ", schema " + (.schemaVersion // "absent") + ")"
     + (if .timestamp != null then "  " + .timestamp else "" end)
     + (if .argumentPosition != .index then "  [argument " + (.argumentPosition | tostring) + "]" else "" end)),
  (if $d.anonymization.notComparable
   then "[WARN] Anonymized reports: " + $d.anonymization.reason + ". Names are pseudonyms that differ, so every per-member row is marked not comparable (no degraded/improved judgement); the counts are comparable. Anonymize every report with the same KDL_ANON_SALT."
   else empty end),
  (if ($d.schema.absentIn | length) > 0 and ($d.schema.absentIn | length) < $n
   then "[INFO] schemaVersion absent in " + ($d.schema.absentIn | rnlist) + " (reports before 2.8.0), present in the others."
   else empty end),
  (if $d.schema.majorMismatch
   then "[WARN] " + $d.schema.note + ". Schema MAJOR versions seen: " + ($d.schema.distinctMajors | join(", ")) + "."
   else empty end),
  (
    $groups[] as $g
    | [$d.indicators[] | select(.group == $g)
       | select(($summaryOnly | not) or (.state != "stable" and .state != "info"))] as $rows
    | select(($rows | length) > 0)
    | ($rows | map(.label) | maxlen) as $lw
    | [range(0; $n) as $j | ($rows | map(.values[$j] | cell) | maxlen) as $m
       | (if $m < (($j + 1) | rn | length) then (($j + 1) | rn | length) else $m end)] as $cw
    | "",
      "== " + $g + " ==",
      ("" | pad($lw)) + "  " + ([range(0; $n) as $j | (($j + 1) | rn) | pad($cw[$j])] | join(" | ")),
      ($rows[] | . as $r
        | ($r.label | pad($lw)) + "  "
          + ([range(0; $n) as $j | ($r.values[$j] | cell) | pad($cw[$j])] | join(" | "))
          + (($r | verdict) as $v | if $v == "" then "" else "  " + $v end))
  ),
  "",
  "== Trend summary ==",
  "  Indicators trended:        \($d.summary.indicators) (info-only series included, not scored)",
  "  Degraded, still current:   \($d.summary.degraded)",
  ($d.indicators[] | select((.member | not) and .state == "degraded")
     | "      - " + .label + " (" + .group + "): since " + (.degradedSince | rn) + ", " + (.persistsReports | tostring) + " report(s)"),
  "  Recovered:                 \($d.summary.recovered)",
  "  Improved:                  \($d.summary.improved)",
  "  Stable:                    \($d.summary.stable)",
  "  Single assessed report:    \($d.summary.singleAssessed)",
  "  Never assessed:            \($d.summary.neverAssessed)",
  "  Not assessed in latest:    \($d.summary.notAssessedInLatest)",
  (if $d.memberRowsOmitted > 0 then "  [INFO] \($d.memberRowsOmitted) member row(s) not listed (cap 40 per list); see --json." else empty end),
  (if $d.omittedAbsentEverywhere > 0 then "  [INFO] \($d.omittedAbsentEverywhere) indicator(s) absent from every report omitted." else empty end),
  "",
  "  Exit code: \($d.summary.exitCode)"
)
KDL_TREND_RENDER_JQ

  _names=$(jq -cn '$ARGS.positional' --args "$@")
  if ! jq -s -f "$_tdir/build.jq" --argjson names "$_names" \
       --arg diffver "$KDL_DIFF_VERSION" "$@" > "$_tdir/out.json"; then
    echo "Error: trend computation failed" >&2
    exit 100
  fi
  _tcode=$(jq -r '.summary.exitCode' "$_tdir/out.json")

  if [ "$MODE" = "json" ]; then
    jq '.' "$_tdir/out.json"
  else
    _so=false
    if [ "$SUMMARY_ONLY" = true ]; then _so=true; fi
    jq -r -f "$_tdir/render.jq" --argjson summaryOnly "$_so" "$_tdir/out.json"
  fi
  exit "$_tcode"
}

if [ "$TREND" = true ]; then
  kdl_trend_run
fi

if [ -z "$BASELINE" ] || [ -z "$CURRENT" ]; then
  echo "Usage: $0 <baseline.json> <current.json> [--json|--no-color|--summary]" >&2
  exit 100
fi

if [ ! -r "$BASELINE" ]; then
  echo "Error: baseline file not readable: $BASELINE" >&2
  exit 100
fi
if [ ! -r "$CURRENT" ]; then
  echo "Error: current file not readable: $CURRENT" >&2
  exit 100
fi

# Validate JSON
if [ ! -s "$BASELINE" ] || ! jq -e '.' "$BASELINE" >/dev/null 2>&1; then
  echo "Error: baseline is not valid JSON: $BASELINE" >&2
  exit 100
fi
if [ ! -s "$CURRENT" ] || ! jq -e '.' "$CURRENT" >/dev/null 2>&1; then
  echo "Error: current is not valid JSON: $CURRENT" >&2
  exit 100
fi

### -------------------------
### Color support
### -------------------------
if [ "$USE_COLOR" = true ] && [ -t 1 ]; then
  COLOR_RESET='\033[0m'
  COLOR_BOLD='\033[1m'
  COLOR_GREEN='\033[0;32m'
  COLOR_YELLOW='\033[0;33m'
  COLOR_RED='\033[0;31m'
  COLOR_CYAN='\033[0;36m'
  COLOR_BLUE='\033[0;34m'
else
  COLOR_RESET=''
  COLOR_BOLD=''
  COLOR_GREEN=''
  COLOR_YELLOW=''
  COLOR_RED=''
  COLOR_CYAN=''
  COLOR_BLUE=''
fi

### -------------------------
### Helpers
### -------------------------
# Safe getter: returns the value at the path or "" if missing/null
get_baseline() {
  jq -r "$1 // empty" "$BASELINE" 2>/dev/null || echo ""
}
get_current() {
  jq -r "$1 // empty" "$CURRENT" 2>/dev/null || echo ""
}
# Get as compact JSON (for arrays/objects) — empty array if missing
get_baseline_json() {
  jq -c "$1 // []" "$BASELINE" 2>/dev/null || echo "[]"
}
get_current_json() {
  jq -c "$1 // []" "$CURRENT" 2>/dev/null || echo "[]"
}

# Compute set diff: items in A but not in B
# Usage: set_diff '[1,2,3]' '[2,3,4]' -> [1]
set_diff() {
  jq -c -n --argjson a "$1" --argjson b "$2" '
    ($a // []) | map(. as $x | select(($b // []) | index($x) | not))
  '
}

### -------------------------
### Regression tracker
### -------------------------
REGRESSIONS=0
IMPROVEMENTS=0
NEUTRAL_CHANGES=0

mark_regression() { if [ "${LAST_NC:-false}" = true ]; then LAST_NC=false; else REGRESSIONS=$((REGRESSIONS + 1)); fi; }
mark_improvement() { if [ "${LAST_NC:-false}" = true ]; then LAST_NC=false; else IMPROVEMENTS=$((IMPROVEMENTS + 1)); fi; }
mark_neutral() { if [ "${LAST_NC:-false}" = true ]; then LAST_NC=false; else NEUTRAL_CHANGES=$((NEUTRAL_CHANGES + 1)); fi; }

# Collect section-level findings for JSON output
DIFF_JSON_FRAGMENTS=""
add_section_json() {
  # $1=section name, $2=compact JSON
  if [ -z "$DIFF_JSON_FRAGMENTS" ]; then
    DIFF_JSON_FRAGMENTS="\"$1\": $2"
  else
    DIFF_JSON_FRAGMENTS="$DIFF_JSON_FRAGMENTS, \"$1\": $2"
  fi
}

# Print a section header (human mode only)
print_section() {
  if [ "$MODE" = "human" ]; then
    printf "\n${COLOR_BOLD}${COLOR_BLUE}== %s ==${COLOR_RESET}\n" "$1"
  fi
}

# Anonymized reports: the names in them are pseudonyms. Two reports made with
# different salts (or a random one) do not share pseudonyms, so every line that
# compares names (added/removed policies, profiles, subjects, licenses...) would
# be a false change. NONCOMP_REASON is empty when the reports are comparable.
NONCOMP_REASON=$(jq -rn --slurpfile b "$BASELINE" --slurpfile c "$CURRENT" '
  ($b[0].anonymized // null) as $x | ($c[0].anonymized // null) as $y
  | ((($x | type) == "object") and ($x.enabled == true)) as $ax
  | ((($y | type) == "object") and ($y.enabled == true)) as $ay
  | if ($ax | not) and ($ay | not) then ""
    elif $ax != $ay then "only one of the two reports is anonymized"
    elif ($x.stable != true) or ($y.stable != true) then "an anonymized report was made without a salt (random pseudonyms)"
    elif (($x.saltId // "?") != ($y.saltId // "?")) then "the two reports were anonymized with different salts"
    else "" end' 2>/dev/null) || NONCOMP_REASON=""
LAST_NC=false
NC_NAMES=false

# Print a change line (human mode only). Under NONCOMP_REASON a line that
# compares names is shown as not comparable and is not counted. A line is a
# comparison of names when its caller says so (print_names) or, for the older
# call sites, when its wording is "... added: ..." / "... removed: ...".
print_change() {
  # $1=icon, $2=color, $3=text
  LAST_NC=false
  if [ -n "$NONCOMP_REASON" ]; then
    if [ "$NC_NAMES" = true ]; then
      LAST_NC=true
      set -- "[N/C]" "$COLOR_YELLOW" "names not comparable (pseudonyms differ): $3"
    else
      case "$3" in
        *" added: "*|*" removed: "*|*" added)"*|*" removed)"*)
          LAST_NC=true
          set -- "[N/C]" "$COLOR_YELLOW" "names not comparable (pseudonyms differ): $3" ;;
      esac
    fi
  fi
  if [ "$MODE" = "human" ]; then
    printf "  %b%s%b %s\n" "$2" "$1" "$COLOR_RESET" "$3"
  fi
}

# A change line whose text is a list of names (namespaces, policies, subjects, ...):
# a pseudonym is not comparable across two salts, whatever the wording. Use it for
# EVERY line built from a set difference of names, then mark_* as usual.
print_names() {
  NC_NAMES=true
  print_change "$@"
  NC_NAMES=false
}

# Section gate (human only): when --summary, skip a section if no change was recorded
# (Not used to skip in current impl — sections always print headers; --summary suppresses "No change" lines)

### -------------------------
### Metadata section
### -------------------------
B_KDL=$(get_baseline '.kdlVersion')
C_KDL=$(get_current '.kdlVersion')
B_KASTEN=$(get_baseline '.kastenVersion')
C_KASTEN=$(get_current '.kastenVersion')
[ -z "$B_KDL" ] && B_KDL="(missing)"
[ -z "$C_KDL" ] && C_KDL="(missing)"
[ -z "$B_KASTEN" ] && B_KASTEN="(unknown)"
[ -z "$C_KASTEN" ] && C_KASTEN="(unknown)"

# Comparing reports produced by different KDL versions can surface deltas that
# are measurement corrections rather than cluster changes. KDL v2.2.0 in
# particular corrected `policies.withExport` (previously counted once per export
# action) and VM protection counts (previously an estimate that treated any
# wildcard as full coverage), so a 2.1.x -> 2.2.0 diff legitimately moves those
# numbers on an unchanged cluster.
KDL_VERSION_MISMATCH="false"
[ "$B_KDL" != "$C_KDL" ] && KDL_VERSION_MISMATCH="true"

if [ "$MODE" = "human" ]; then
  printf "${COLOR_BOLD}${COLOR_BLUE}[SEARCH] Kasten Discovery Lite - Diff v%s${COLOR_RESET}\n" "$KDL_DIFF_VERSION"
  printf "================================\n"
  printf "Baseline: %s (KDL v%s, Kasten %s)\n" "$BASELINE" "$B_KDL" "$B_KASTEN"
  printf "Current:  %s (KDL v%s, Kasten %s)\n" "$CURRENT" "$C_KDL" "$C_KASTEN"
  if [ "$KDL_VERSION_MISMATCH" = "true" ]; then
    printf "%s[NOTE] Reports come from different KDL versions - some deltas may be\n" "$COLOR_YELLOW"
    printf "       measurement corrections rather than cluster changes.%s\n" "$COLOR_RESET"
  fi
fi

### -------------------------
### schemaVersion (KDL 2.8.0+: top-level semver string; absent = older report)
### -------------------------
# Nothing is printed or published when neither report carries the key, so the
# output for pre-2.8.0 reports is unchanged. MAJOR = a key was removed, renamed
# or retyped; a MAJOR difference means a missing key is "not comparable", not
# "gone".
B_SCHEMA=$(get_baseline '.schemaVersion')
C_SCHEMA=$(get_current '.schemaVersion')
SCHEMA_PRESENT=false
SCHEMA_MAJOR_MISMATCH=false
if [ -n "$B_SCHEMA" ] || [ -n "$C_SCHEMA" ]; then
  SCHEMA_PRESENT=true
  _bmaj=${B_SCHEMA%%.*}
  _cmaj=${C_SCHEMA%%.*}
  case "$_bmaj" in ''|*[!0-9]*) _bmaj="" ;; esac
  case "$_cmaj" in ''|*[!0-9]*) _cmaj="" ;; esac
  if [ -n "$_bmaj" ] && [ -n "$_cmaj" ] && [ "$_bmaj" != "$_cmaj" ]; then
    SCHEMA_MAJOR_MISMATCH=true
  fi
  if [ "$MODE" = "human" ]; then
    _bshow=${B_SCHEMA:-absent (before 2.8.0)}
    _cshow=${C_SCHEMA:-absent (before 2.8.0)}
    if [ "$B_SCHEMA" = "$C_SCHEMA" ]; then
      printf "Schema:   %s (same on both sides)\n" "$_bshow"
    else
      printf "Schema:   baseline %s, current %s\n" "$_bshow" "$_cshow"
    fi
    if [ "$SCHEMA_MAJOR_MISMATCH" = "true" ]; then
      printf "%b[WARN] schemaVersion MAJOR differs (baseline %s.x, current %s.x): some\n" "$COLOR_YELLOW" "$_bmaj" "$_cmaj"
      printf "       comparisons below may be wrong. A value missing on one side is read as 0 by\n"
      printf "       this comparison; see \"Schema compatibility\" below for what is not\n"
      printf "       comparable. Continuing on a best-effort basis.%b\n" "$COLOR_RESET"
    fi
  fi
fi

META_JSON=$(jq -c -n \
  --arg bKdl "$B_KDL" --arg cKdl "$C_KDL" \
  --arg bKasten "$B_KASTEN" --arg cKasten "$C_KASTEN" \
  --arg baselinePath "$BASELINE" --arg currentPath "$CURRENT" \
  --arg kdlMismatch "$KDL_VERSION_MISMATCH" '
  {baselinePath: $baselinePath, currentPath: $currentPath, baselineKdl: $bKdl, currentKdl: $cKdl, baselineKasten: $bKasten, currentKasten: $cKasten,
   kdlVersionMismatch: ($kdlMismatch == "true")}
')
add_section_json "metadata" "$META_JSON"
if [ -n "$NONCOMP_REASON" ]; then
  if [ "$MODE" = "human" ]; then
    printf "%b[WARN] Anonymized reports: %s.%b\n" "$COLOR_YELLOW" "$NONCOMP_REASON" "$COLOR_RESET"
    printf "%b       Counts and statuses are comparable; names are pseudonyms that differ, so the added/removed\n       lists below are marked [N/C] and not counted. Anonymize every report with the same\n       KDL_ANON_SALT to compare names.%b\n" "$COLOR_YELLOW" "$COLOR_RESET"
  fi
  add_section_json "anonymization" "$(jq -cn --arg r "$NONCOMP_REASON" '{notComparable: true, reason: $r}')"
fi

### -------------------------
### Ransomware Readiness (v2.0)
### -------------------------
print_section "Ransomware Readiness"
B_GRADE=$(get_baseline '.ransomwareReadiness.grade')
C_GRADE=$(get_current '.ransomwareReadiness.grade')
B_SCORE=$(get_baseline '.ransomwareReadiness.score')
C_SCORE=$(get_current '.ransomwareReadiness.score')

if [ -z "$B_GRADE" ] && [ -z "$C_GRADE" ]; then
  [ "$MODE" = "human" ] && [ "$SUMMARY_ONLY" = false ] && \
    printf "  %s[INFO]%s Not available in either snapshot (pre-v2.0 KDL?)\n" "$COLOR_CYAN" "$COLOR_RESET"
  RANSOM_JSON='{"available": false}'
elif [ -z "$B_GRADE" ] && [ "$SCHEMA_MAJOR_MISMATCH" = "true" ]; then
  [ "$MODE" = "human" ] && \
    printf "  %b[N/C]%b Score absent from baseline (schema MAJOR differs): not comparable\n" "$COLOR_YELLOW" "$COLOR_RESET"
  mark_neutral
  RANSOM_JSON='{"notComparable": true}'
elif [ -z "$C_GRADE" ] && [ "$SCHEMA_MAJOR_MISMATCH" = "true" ]; then
  [ "$MODE" = "human" ] && \
    printf "  %b[N/C]%b Score absent from current (schema MAJOR differs): not comparable, not a removal\n" "$COLOR_YELLOW" "$COLOR_RESET"
  mark_neutral
  RANSOM_JSON='{"notComparable": true}'
elif [ -z "$B_GRADE" ]; then
  [ "$MODE" = "human" ] && \
    printf "  ${COLOR_CYAN}[NEW]${COLOR_RESET} Score now available: ${COLOR_BOLD}%s (%s/100)${COLOR_RESET}\n" "$C_GRADE" "$C_SCORE"
  mark_neutral
  RANSOM_JSON=$(jq -c -n --arg g "$C_GRADE" --arg s "$C_SCORE" '{added: true, grade: $g, score: ($s | tonumber? // 0)}')
elif [ -z "$C_GRADE" ]; then
  [ "$MODE" = "human" ] && \
    printf "  %s[LOST]%s Score no longer in current snapshot\n" "$COLOR_YELLOW" "$COLOR_RESET"
  mark_neutral
  RANSOM_JSON='{"removed": true}'
else
  # Both present — compare scores numerically
  _delta=$((C_SCORE - B_SCORE))
  _bg_pillar=$(get_baseline '.ransomwareReadiness.biggestGap.pillar')
  _cg_pillar=$(get_current '.ransomwareReadiness.biggestGap.pillar')

  if [ "$B_GRADE" = "$C_GRADE" ] && [ "$_delta" -eq 0 ]; then
    if [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
      print_change "[OK]" "$COLOR_GREEN" "No change — Grade ${C_GRADE} (${C_SCORE}/100)"
    fi
  elif [ "$_delta" -gt 0 ]; then
    print_change "[IMPROVED]" "$COLOR_GREEN" "Grade ${B_GRADE} → ${C_GRADE} (${B_SCORE} → ${C_SCORE}, +${_delta} pts)"
    mark_improvement
  else
    _abs_delta=$((0 - _delta))
    print_change "[REGRESSION]" "$COLOR_RED" "Grade ${B_GRADE} → ${C_GRADE} (${B_SCORE} → ${C_SCORE}, -${_abs_delta} pts)"
    mark_regression
  fi

  # Per-pillar delta (only show pillars that changed)
  if [ "$MODE" = "human" ]; then
    for _p in immutability offClusterExport authentication disasterRecovery auditLogging kmsEncryption networkPolicies tlsVerification; do
      _bp=$(get_baseline ".ransomwareReadiness.pillars.${_p}.score")
      _cp=$(get_current ".ransomwareReadiness.pillars.${_p}.score")
      [ -z "$_bp" ] && _bp=0
      [ -z "$_cp" ] && _cp=0
      if [ "$_bp" != "$_cp" ]; then
        _pdelta=$((_cp - _bp))
        if [ "$_pdelta" -gt 0 ]; then
          printf "    ${COLOR_GREEN}+%d${COLOR_RESET}  %s (%s → %s)\n" "$_pdelta" "$_p" "$_bp" "$_cp"
        else
          printf "    ${COLOR_RED}%d${COLOR_RESET}   %s (%s → %s)\n" "$_pdelta" "$_p" "$_bp" "$_cp"
        fi
      fi
    done
    # Biggest gap shift
    if [ -n "$_bg_pillar" ] && [ -n "$_cg_pillar" ] && [ "$_bg_pillar" != "$_cg_pillar" ]; then
      printf "    ${COLOR_CYAN}[GAP-SHIFT]${COLOR_RESET} biggest gap moved: %s → %s\n" "$_bg_pillar" "$_cg_pillar"
    fi
  fi

  RANSOM_JSON=$(jq -c -n \
    --arg bg "$B_GRADE" --arg cg "$C_GRADE" \
    --argjson bs "${B_SCORE:-0}" --argjson cs "${C_SCORE:-0}" \
    --argjson d "$_delta" \
    --arg bgPillar "${_bg_pillar:-}" --arg cgPillar "${_cg_pillar:-}" '
    {baselineGrade: $bg, currentGrade: $cg, baselineScore: $bs, currentScore: $cs, delta: $d,
     baselineBiggestGap: (if $bgPillar != "" then $bgPillar else null end),
     currentBiggestGap: (if $cgPillar != "" then $cgPillar else null end)}
  ')
fi
add_section_json "ransomwareReadiness" "$RANSOM_JSON"

### -------------------------
### Licence
### -------------------------
print_section "Licence"
# v1.9.2 license schema: multi-secret. Diff per-license by stable id rather
# than by array index, plus the overall presence + node-consumption verdicts.
B_LIC_STATUS=$(get_baseline '.license.status')
C_LIC_STATUS=$(get_current '.license.status')
B_LIC_CONS=$(get_baseline '.license.nodeConsumption.status')
C_LIC_CONS=$(get_current '.license.nodeConsumption.status')
C_LIC_NODES_CUR=$(get_current '.license.nodeConsumption.current')
C_LIC_END=$(get_current '.license.nearestExpiry.dateEnd')

B_LIC_IDS=$(get_baseline_json '[.license.licenses[]?.id]')
C_LIC_IDS=$(get_current_json '[.license.licenses[]?.id]')
ADDED_LICS=$(set_diff "$C_LIC_IDS" "$B_LIC_IDS")
REMOVED_LICS=$(set_diff "$B_LIC_IDS" "$C_LIC_IDS")

# Per-license status transitions for ids present in both snapshots.
LIC_TRANSITIONS=$(jq -c -n \
  --argjson b "$(get_baseline_json '.license.licenses')" \
  --argjson c "$(get_current_json '.license.licenses')" '
  ($b // []) as $bl | ($c // []) as $cl |
  [ $cl[]? | . as $ci | ($bl[]? | select(.id == $ci.id)) as $bi
    | select($bi != null and $bi.status != $ci.status)
    | {id: $ci.id, from: $bi.status, to: $ci.status} ]
' 2>/dev/null || echo '[]')

LIC_CHANGED=false
if [ "$B_LIC_STATUS" != "$C_LIC_STATUS" ]; then
  print_change "[CHANGE]" "$COLOR_YELLOW" "License presence: ${B_LIC_STATUS} → ${C_LIC_STATUS}"
  mark_neutral; LIC_CHANGED=true
fi
if [ "$ADDED_LICS" != "[]" ]; then
  print_change "[CHANGE]" "$COLOR_YELLOW" "License(s) added: $(printf '%s' "$ADDED_LICS" | jq -r 'join(", ")')"
  mark_neutral; LIC_CHANGED=true
fi
if [ "$REMOVED_LICS" != "[]" ]; then
  print_change "[REGRESSION]" "$COLOR_RED" "License(s) removed: $(printf '%s' "$REMOVED_LICS" | jq -r 'join(", ")')"
  mark_regression; LIC_CHANGED=true
fi
LIC_EXPIRED=$(printf '%s' "$LIC_TRANSITIONS" | jq -r '[.[] | select(.to == "EXPIRED")] | length' 2>/dev/null || echo 0)
LIC_RENEWED=$(printf '%s' "$LIC_TRANSITIONS" | jq -r '[.[] | select(.from == "EXPIRED" and .to == "VALID")] | length' 2>/dev/null || echo 0)
if [ "${LIC_EXPIRED:-0}" -gt 0 ] 2>/dev/null; then
  print_change "[REGRESSION]" "$COLOR_RED" "License expired: $(printf '%s' "$LIC_TRANSITIONS" | jq -r '[.[]|select(.to=="EXPIRED")|.id]|join(", ")')"
  mark_regression; LIC_CHANGED=true
fi
if [ "${LIC_RENEWED:-0}" -gt 0 ] 2>/dev/null; then
  print_change "[IMPROVED]" "$COLOR_GREEN" "License renewed: $(printf '%s' "$LIC_TRANSITIONS" | jq -r '[.[]|select(.from=="EXPIRED" and .to=="VALID")|.id]|join(", ")')"
  mark_improvement; LIC_CHANGED=true
fi
if [ "$B_LIC_CONS" != "$C_LIC_CONS" ]; then
  if [ "$C_LIC_CONS" = "EXCEEDED" ]; then
    print_change "[REGRESSION]" "$COLOR_RED" "License consumption: ${B_LIC_CONS} → ${C_LIC_CONS} (${C_LIC_NODES_CUR} nodes)"
    mark_regression
  else
    print_change "[IMPROVED]" "$COLOR_GREEN" "License consumption: ${B_LIC_CONS} → ${C_LIC_CONS}"
    mark_improvement
  fi
  LIC_CHANGED=true
fi
if [ "$LIC_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (status: ${C_LIC_STATUS}, nearest expiry: ${C_LIC_END})"
fi

LIC_JSON=$(jq -c -n \
  --arg bs "$B_LIC_STATUS" --arg cs "$C_LIC_STATUS" \
  --arg cend "$C_LIC_END" \
  --arg bcons "$B_LIC_CONS" --arg ccons "$C_LIC_CONS" \
  --argjson added "$ADDED_LICS" --argjson removed "$REMOVED_LICS" \
  --argjson transitions "$LIC_TRANSITIONS" '
  {baselineStatus: $bs, currentStatus: $cs, currentNearestExpiry: $cend,
   baselineConsumption: $bcons, currentConsumption: $ccons,
   licensesAdded: $added, licensesRemoved: $removed, statusTransitions: $transitions,
   statusChanged: ($bs != $cs), consumptionChanged: ($bcons != $ccons)}
')
add_section_json "license" "$LIC_JSON"

### -------------------------
### Backup health
### -------------------------
print_section "Backup Health"
B_SR=$(get_baseline '.health.backups.successRate')
C_SR=$(get_current '.health.backups.successRate')
B_FAILED=$(get_baseline '.health.backups.failedActions')
C_FAILED=$(get_current '.health.backups.failedActions')
B_COMPLETED=$(get_baseline '.health.backups.completedActions')
C_COMPLETED=$(get_current '.health.backups.completedActions')
B_RP=$(get_baseline '.health.backups.restorePoints')
C_RP=$(get_current '.health.backups.restorePoints')

HEALTH_CHANGED=false
# Success rate comparison (numeric, but "N/A" possible)
if [ "$B_SR" != "$C_SR" ] && [ "$B_SR" != "N/A" ] && [ "$C_SR" != "N/A" ]; then
  _sr_cmp=$(awk -v a="$B_SR" -v b="$C_SR" 'BEGIN { if (b > a) print "up"; else if (b < a) print "down"; else print "eq" }')
  if [ "$_sr_cmp" = "down" ]; then
    print_change "[REGRESSION]" "$COLOR_RED" "Success rate: ${B_SR}% → ${C_SR}%"
    mark_regression
    HEALTH_CHANGED=true
  elif [ "$_sr_cmp" = "up" ]; then
    print_change "[IMPROVED]" "$COLOR_GREEN" "Success rate: ${B_SR}% → ${C_SR}%"
    mark_improvement
    HEALTH_CHANGED=true
  fi
fi

# Failed actions (more is worse)
[ -z "$B_FAILED" ] && B_FAILED=0
[ -z "$C_FAILED" ] && C_FAILED=0
if [ "$B_FAILED" != "$C_FAILED" ]; then
  _fdelta=$((C_FAILED - B_FAILED))
  if [ "$_fdelta" -gt 0 ]; then
    print_change "[REGRESSION]" "$COLOR_RED" "Failed actions: ${B_FAILED} → ${C_FAILED} (+${_fdelta})"
    mark_regression
  else
    _abs=$((0 - _fdelta))
    print_change "[IMPROVED]" "$COLOR_GREEN" "Failed actions: ${B_FAILED} → ${C_FAILED} (-${_abs})"
    mark_improvement
  fi
  HEALTH_CHANGED=true
fi

# Restore points (more = better, generally)
[ -z "$B_RP" ] && B_RP=0
[ -z "$C_RP" ] && C_RP=0
if [ "$B_RP" != "$C_RP" ]; then
  _rpdelta=$((C_RP - B_RP))
  if [ "$_rpdelta" -gt 0 ]; then
    print_change "[INFO]" "$COLOR_CYAN" "Restore points: ${B_RP} → ${C_RP} (+${_rpdelta})"
    mark_neutral
  else
    _abs=$((0 - _rpdelta))
    print_change "[INFO]" "$COLOR_CYAN" "Restore points: ${B_RP} → ${C_RP} (-${_abs})"
    mark_neutral
  fi
  HEALTH_CHANGED=true
fi

if [ "$HEALTH_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (success rate: ${C_SR}%, failed: ${C_FAILED}, RPs: ${C_RP})"
fi

HEALTH_JSON=$(jq -c -n \
  --arg bsr "$B_SR" --arg csr "$C_SR" \
  --argjson bf "${B_FAILED:-0}" --argjson cf "${C_FAILED:-0}" \
  --argjson bc "${B_COMPLETED:-0}" --argjson cc "${C_COMPLETED:-0}" \
  --argjson brp "${B_RP:-0}" --argjson crp "${C_RP:-0}" '
  {baselineSuccessRate: $bsr, currentSuccessRate: $csr,
   baselineFailed: $bf, currentFailed: $cf, failedDelta: ($cf - $bf),
   baselineCompleted: $bc, currentCompleted: $cc, completedDelta: ($cc - $bc),
   baselineRestorePoints: $brp, currentRestorePoints: $crp, restorePointsDelta: ($crp - $brp)}
')
add_section_json "backupHealth" "$HEALTH_JSON"

### -------------------------
### Catalog
### -------------------------
print_section "Catalog"
B_CAT_FREE=$(get_baseline '.catalog.freeSpacePercent')
C_CAT_FREE=$(get_current '.catalog.freeSpacePercent')
B_CAT_SIZE=$(get_baseline '.catalog.size')
C_CAT_SIZE=$(get_current '.catalog.size')

CAT_CHANGED=false
if [ "$B_CAT_FREE" != "$C_CAT_FREE" ] && [ -n "$B_CAT_FREE" ] && [ -n "$C_CAT_FREE" ]; then
  _cdelta=$((C_CAT_FREE - B_CAT_FREE))
  if [ "$_cdelta" -lt 0 ]; then
    _abs=$((0 - _cdelta))
    if [ "$C_CAT_FREE" -lt 10 ] 2>/dev/null; then
      print_change "[REGRESSION]" "$COLOR_RED" "Catalog free space: ${B_CAT_FREE}% → ${C_CAT_FREE}% (-${_abs} pts) — CRITICAL"
      mark_regression
    elif [ "$C_CAT_FREE" -lt 20 ] 2>/dev/null; then
      print_change "[REGRESSION]" "$COLOR_YELLOW" "Catalog free space: ${B_CAT_FREE}% → ${C_CAT_FREE}% (-${_abs} pts)"
      mark_regression
    else
      print_change "[INFO]" "$COLOR_CYAN" "Catalog free space: ${B_CAT_FREE}% → ${C_CAT_FREE}% (-${_abs} pts)"
      mark_neutral
    fi
  else
    print_change "[IMPROVED]" "$COLOR_GREEN" "Catalog free space: ${B_CAT_FREE}% → ${C_CAT_FREE}% (+${_cdelta} pts)"
    mark_improvement
  fi
  CAT_CHANGED=true
fi
if [ "$B_CAT_SIZE" != "$C_CAT_SIZE" ]; then
  print_change "[INFO]" "$COLOR_CYAN" "Catalog size: ${B_CAT_SIZE} → ${C_CAT_SIZE}"
  mark_neutral
  CAT_CHANGED=true
fi
if [ "$CAT_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (free: ${C_CAT_FREE}%, size: ${C_CAT_SIZE})"
fi

CAT_JSON=$(jq -c -n \
  --arg bfree "$B_CAT_FREE" --arg cfree "$C_CAT_FREE" \
  --arg bsize "$B_CAT_SIZE" --arg csize "$C_CAT_SIZE" '
  {baselineFreePercent: (if $bfree == "" then null else ($bfree | tonumber?) end),
   currentFreePercent: (if $cfree == "" then null else ($cfree | tonumber?) end),
   baselineSize: $bsize, currentSize: $csize}
')
add_section_json "catalog" "$CAT_JSON"

### -------------------------
### Policies
### -------------------------
print_section "Policies"
B_POL_COUNT=$(get_baseline '.policies.count')
C_POL_COUNT=$(get_current '.policies.count')
B_POL_EXPORT=$(get_baseline '.policies.withExport')
C_POL_EXPORT=$(get_current '.policies.withExport')
B_POL_PRESET=$(get_baseline '.policies.withPresets')
C_POL_PRESET=$(get_current '.policies.withPresets')

# Diff: added/removed policy names
B_POL_NAMES=$(get_baseline_json '[.policies.items[]?.name]')
C_POL_NAMES=$(get_current_json '[.policies.items[]?.name]')
ADDED_POLICIES=$(set_diff "$C_POL_NAMES" "$B_POL_NAMES")
REMOVED_POLICIES=$(set_diff "$B_POL_NAMES" "$C_POL_NAMES")
ADDED_COUNT=$(echo "$ADDED_POLICIES" | jq 'length')
REMOVED_COUNT=$(echo "$REMOVED_POLICIES" | jq 'length')

POL_CHANGED=false
if [ "$ADDED_COUNT" -gt 0 ]; then
  print_change "[ADDED]" "$COLOR_GREEN" "${ADDED_COUNT} policy/policies added: $(echo "$ADDED_POLICIES" | jq -r 'join(", ")')"
  mark_neutral
  POL_CHANGED=true
fi
if [ "$REMOVED_COUNT" -gt 0 ]; then
  print_change "[REMOVED]" "$COLOR_YELLOW" "${REMOVED_COUNT} policy/policies removed: $(echo "$REMOVED_POLICIES" | jq -r 'join(", ")')"
  mark_neutral
  POL_CHANGED=true
fi
if [ "$B_POL_EXPORT" != "$C_POL_EXPORT" ]; then
  _edelta=$((C_POL_EXPORT - B_POL_EXPORT))
  if [ "$_edelta" -gt 0 ]; then
    print_change "[IMPROVED]" "$COLOR_GREEN" "Policies with export: ${B_POL_EXPORT} → ${C_POL_EXPORT} (+${_edelta})"
    mark_improvement
  else
    _abs=$((0 - _edelta))
    print_change "[REGRESSION]" "$COLOR_RED" "Policies with export: ${B_POL_EXPORT} → ${C_POL_EXPORT} (-${_abs})"
    mark_regression
  fi
  POL_CHANGED=true
fi

if [ "$POL_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (${C_POL_COUNT} policies, ${C_POL_EXPORT} with export)"
fi

POL_JSON=$(jq -c -n \
  --argjson bc "${B_POL_COUNT:-0}" --argjson cc "${C_POL_COUNT:-0}" \
  --argjson be "${B_POL_EXPORT:-0}" --argjson ce "${C_POL_EXPORT:-0}" \
  --argjson bp "${B_POL_PRESET:-0}" --argjson cp "${C_POL_PRESET:-0}" \
  --argjson added "$ADDED_POLICIES" --argjson removed "$REMOVED_POLICIES" '
  {baselineCount: $bc, currentCount: $cc, countDelta: ($cc - $bc),
   baselineWithExport: $be, currentWithExport: $ce, withExportDelta: ($ce - $be),
   baselineWithPresets: $bp, currentWithPresets: $cp,
   added: $added, removed: $removed}
')
add_section_json "policies" "$POL_JSON"

### -------------------------
### Coverage (unprotected namespaces)
### -------------------------
print_section "Namespace Coverage"
B_UNPROTECTED=$(get_baseline_json '.coverage.unprotectedNamespaces.items')
C_UNPROTECTED=$(get_current_json '.coverage.unprotectedNamespaces.items')
NEW_UNPROTECTED=$(set_diff "$C_UNPROTECTED" "$B_UNPROTECTED")
RECOVERED=$(set_diff "$B_UNPROTECTED" "$C_UNPROTECTED")
NEW_UNPROT_COUNT=$(echo "$NEW_UNPROTECTED" | jq 'length')
RECOVERED_COUNT=$(echo "$RECOVERED" | jq 'length')

COV_CHANGED=false
if [ "$NEW_UNPROT_COUNT" -gt 0 ]; then
  print_names "[REGRESSION]" "$COLOR_RED" "${NEW_UNPROT_COUNT} new unprotected namespace(s): $(echo "$NEW_UNPROTECTED" | jq -r 'join(", ")')"
  mark_regression
  COV_CHANGED=true
fi
if [ "$RECOVERED_COUNT" -gt 0 ]; then
  print_names "[IMPROVED]" "$COLOR_GREEN" "${RECOVERED_COUNT} namespace(s) now protected: $(echo "$RECOVERED" | jq -r 'join(", ")')"
  mark_improvement
  COV_CHANGED=true
fi
if [ "$COV_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  _c=$(echo "$C_UNPROTECTED" | jq 'length')
  print_change "[OK]" "$COLOR_GREEN" "No change (${_c} unprotected namespace(s))"
fi

COV_JSON=$(jq -c -n \
  --argjson b "$B_UNPROTECTED" --argjson c "$C_UNPROTECTED" \
  --argjson newU "$NEW_UNPROTECTED" --argjson rec "$RECOVERED" '
  {baselineUnprotected: $b, currentUnprotected: $c, newlyUnprotected: $newU, newlyProtected: $rec}
')
add_section_json "namespaceCoverage" "$COV_JSON"

### -------------------------
### Policy Analysis (v2.0)
### -------------------------
print_section "Policy Analysis"
B_EMPTY=$(get_baseline_json '[.policyAnalysis.emptyPolicies[]?.name]')
C_EMPTY=$(get_current_json '[.policyAnalysis.emptyPolicies[]?.name]')
NEW_EMPTY=$(set_diff "$C_EMPTY" "$B_EMPTY")
FIXED_EMPTY=$(set_diff "$B_EMPTY" "$C_EMPTY")
NEW_EMPTY_COUNT=$(echo "$NEW_EMPTY" | jq 'length')
FIXED_EMPTY_COUNT=$(echo "$FIXED_EMPTY" | jq 'length')

B_REDUNDANT=$(get_baseline '.policyAnalysis.summary.redundantPairsGenuine')
C_REDUNDANT=$(get_current '.policyAnalysis.summary.redundantPairsGenuine')

# #51: paused is an operator DECISION, not a regression or an improvement --
# neither mark_regression nor mark_improvement fires for it, same as the
# other neutral [INFO] changes in this script (KDR mode, VM count, ...).
B_PAUSED=$(get_baseline_json '[.policyAnalysis.resolved[]? | select(.pausedState == "paused") | .name]')
C_PAUSED=$(get_current_json '[.policyAnalysis.resolved[]? | select(.pausedState == "paused") | .name]')
NEWLY_PAUSED=$(set_diff "$C_PAUSED" "$B_PAUSED")
RESUMED_PAUSED=$(set_diff "$B_PAUSED" "$C_PAUSED")
NEWLY_PAUSED_COUNT=$(echo "$NEWLY_PAUSED" | jq 'length')
RESUMED_PAUSED_COUNT=$(echo "$RESUMED_PAUSED" | jq 'length')

PA_CHANGED=false
if [ "$NEW_EMPTY_COUNT" -gt 0 ]; then
  print_names "[REGRESSION]" "$COLOR_RED" "${NEW_EMPTY_COUNT} new empty policy/policies: $(echo "$NEW_EMPTY" | jq -r 'join(", ")')"
  mark_regression
  PA_CHANGED=true
fi
if [ "$FIXED_EMPTY_COUNT" -gt 0 ]; then
  print_names "[IMPROVED]" "$COLOR_GREEN" "${FIXED_EMPTY_COUNT} empty policy/policies resolved: $(echo "$FIXED_EMPTY" | jq -r 'join(", ")')"
  mark_improvement
  PA_CHANGED=true
fi
if [ -n "$B_REDUNDANT" ] && [ -n "$C_REDUNDANT" ] && [ "$B_REDUNDANT" != "$C_REDUNDANT" ]; then
  _rdelta=$((C_REDUNDANT - B_REDUNDANT))
  if [ "$_rdelta" -gt 0 ]; then
    print_change "[REGRESSION]" "$COLOR_RED" "Genuine redundant pairs: ${B_REDUNDANT} → ${C_REDUNDANT} (+${_rdelta})"
    mark_regression
  else
    _abs=$((0 - _rdelta))
    print_change "[IMPROVED]" "$COLOR_GREEN" "Genuine redundant pairs: ${B_REDUNDANT} → ${C_REDUNDANT} (-${_abs})"
    mark_improvement
  fi
  PA_CHANGED=true
fi
if [ "$NEWLY_PAUSED_COUNT" -gt 0 ]; then
  print_names "[INFO]" "$COLOR_CYAN" "${NEWLY_PAUSED_COUNT} polic(y/ies) newly paused: $(echo "$NEWLY_PAUSED" | jq -r 'join(", ")') (now excluded from coverage and redundant-pair checks)"
  mark_neutral
  PA_CHANGED=true
fi
if [ "$RESUMED_PAUSED_COUNT" -gt 0 ]; then
  print_names "[INFO]" "$COLOR_CYAN" "${RESUMED_PAUSED_COUNT} polic(y/ies) resumed (no longer paused): $(echo "$RESUMED_PAUSED" | jq -r 'join(", ")')"
  mark_neutral
  PA_CHANGED=true
fi
if [ "$PA_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  _e=$(echo "$C_EMPTY" | jq 'length')
  print_change "[OK]" "$COLOR_GREEN" "No change (${_e} empty, ${C_REDUNDANT:-0} redundant pairs)"
fi

PA_JSON=$(jq -c -n \
  --argjson newE "$NEW_EMPTY" --argjson fixedE "$FIXED_EMPTY" \
  --argjson br "${B_REDUNDANT:-0}" --argjson cr "${C_REDUNDANT:-0}" \
  --argjson newP "$NEWLY_PAUSED" --argjson resumedP "$RESUMED_PAUSED" '
  {newlyEmpty: $newE, resolvedEmpty: $fixedE,
   baselineRedundantGenuine: $br, currentRedundantGenuine: $cr, redundantDelta: ($cr - $br),
   newlyPaused: $newP, resumedFromPaused: $resumedP}
')
add_section_json "policyAnalysis" "$PA_JSON"

### -------------------------
### Effective RPO (v2.0)
### -------------------------
print_section "Effective RPO"
B_RPO_DRIFT=$(get_baseline_json '[.policyRunStats.effectiveRpo.items[]? | select(.drift == true) | .name]')
C_RPO_DRIFT=$(get_current_json '[.policyRunStats.effectiveRpo.items[]? | select(.drift == true) | .name]')
NEW_DRIFT=$(set_diff "$C_RPO_DRIFT" "$B_RPO_DRIFT")
RECOVERED_DRIFT=$(set_diff "$B_RPO_DRIFT" "$C_RPO_DRIFT")
NEW_DRIFT_COUNT=$(echo "$NEW_DRIFT" | jq 'length')
RECOVERED_DRIFT_COUNT=$(echo "$RECOVERED_DRIFT" | jq 'length')

RPO_CHANGED=false
if [ "$NEW_DRIFT_COUNT" -gt 0 ]; then
  print_names "[REGRESSION]" "$COLOR_RED" "${NEW_DRIFT_COUNT} policy/policies now in RPO drift: $(echo "$NEW_DRIFT" | jq -r 'join(", ")')"
  mark_regression
  RPO_CHANGED=true
fi
if [ "$RECOVERED_DRIFT_COUNT" -gt 0 ]; then
  print_names "[IMPROVED]" "$COLOR_GREEN" "${RECOVERED_DRIFT_COUNT} policy/policies recovered from drift: $(echo "$RECOVERED_DRIFT" | jq -r 'join(", ")')"
  mark_improvement
  RPO_CHANGED=true
fi
if [ "$RPO_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  _d=$(echo "$C_RPO_DRIFT" | jq 'length')
  print_change "[OK]" "$COLOR_GREEN" "No change (${_d} policy/policies in drift)"
fi

RPO_JSON=$(jq -c -n \
  --argjson newD "$NEW_DRIFT" --argjson recD "$RECOVERED_DRIFT" '
  {newlyInDrift: $newD, recoveredFromDrift: $recD}
')
add_section_json "effectiveRpo" "$RPO_JSON"

### -------------------------
### Policy Run Statistics: scope & phase breakdown (v2.7.0, #54)
### -------------------------
# averageDuration.{seconds,min,max,sampleCount} are pre-existing keys, not
# renamed: their MEANING changed (app-policy scope instead of every policy),
# so a baseline taken before v2.7.0 and a current report taken after it will
# show a population shift here that is not a real trend -- expected, same
# discontinuity as the v2.6.0 amberCount -> staleCount rename. Only compare
# them when both sides already report a scope (i.e. both are v2.7.0+).
print_section "Policy Run Statistics (scope & phases)"
B_RUNSTATS_SCOPE=$(get_baseline '.policyRunStats.averageDuration.scope')
C_RUNSTATS_SCOPE=$(get_current '.policyRunStats.averageDuration.scope')
B_SAMPLE=$(get_baseline '.policyRunStats.averageDuration.sampleCount')
C_SAMPLE=$(get_current '.policyRunStats.averageDuration.sampleCount')
# Phase-breakdown unknown counts: only present from v2.7.0 on. A growing
# unknown count means more snapshot/export actions are being evicted before
# KDL can read them -- worth surfacing as a trend, not just a number.
B_SNAP_UNKNOWN=$(get_baseline '.policyRunStats.phaseBreakdown.overall.snapshot.unknownCount')
C_SNAP_UNKNOWN=$(get_current '.policyRunStats.phaseBreakdown.overall.snapshot.unknownCount')
B_EXP_UNKNOWN=$(get_baseline '.policyRunStats.phaseBreakdown.overall.export.unknownCount')
C_EXP_UNKNOWN=$(get_current '.policyRunStats.phaseBreakdown.overall.export.unknownCount')

RUNSTATS_CHANGED=false
if [ "$B_RUNSTATS_SCOPE" != "app-policies" ] || [ "$C_RUNSTATS_SCOPE" = "null" ] || [ -z "$C_RUNSTATS_SCOPE" ]; then
  print_change "[INFO]" "$COLOR_CYAN" "Baseline predates the v2.7.0 app-policy scope fix (#54) -- sample size/min/max/avg are not comparable across this boundary; not diffed."
  RUNSTATS_CHANGED=true
else
  if [ -n "$B_SAMPLE" ] && [ -n "$C_SAMPLE" ] && [ "$B_SAMPLE" != "$C_SAMPLE" ] && [ "$B_SAMPLE" != "null" ] && [ "$C_SAMPLE" != "null" ]; then
    print_change "[INFO]" "$COLOR_CYAN" "App-policy run sample size: ${B_SAMPLE} -> ${C_SAMPLE} runs (14d window; size alone is not a regression or an improvement)"
    RUNSTATS_CHANGED=true
  fi
  if [ -n "$B_SNAP_UNKNOWN" ] && [ -n "$C_SNAP_UNKNOWN" ] && [ "$B_SNAP_UNKNOWN" != "null" ] && [ "$C_SNAP_UNKNOWN" != "null" ] && [ "$B_SNAP_UNKNOWN" != "$C_SNAP_UNKNOWN" ]; then
    if [ "$C_SNAP_UNKNOWN" -gt "$B_SNAP_UNKNOWN" ] 2>/dev/null; then
      print_change "[REGRESSION]" "$COLOR_RED" "Snapshot-phase unknown count: ${B_SNAP_UNKNOWN} -> ${C_SNAP_UNKNOWN} (more runs whose snapshot action could not be found in the window)"
      mark_regression
    else
      print_change "[IMPROVED]" "$COLOR_GREEN" "Snapshot-phase unknown count: ${B_SNAP_UNKNOWN} -> ${C_SNAP_UNKNOWN}"
      mark_improvement
    fi
    RUNSTATS_CHANGED=true
  fi
  if [ -n "$B_EXP_UNKNOWN" ] && [ -n "$C_EXP_UNKNOWN" ] && [ "$B_EXP_UNKNOWN" != "null" ] && [ "$C_EXP_UNKNOWN" != "null" ] && [ "$B_EXP_UNKNOWN" != "$C_EXP_UNKNOWN" ]; then
    if [ "$C_EXP_UNKNOWN" -gt "$B_EXP_UNKNOWN" ] 2>/dev/null; then
      print_change "[REGRESSION]" "$COLOR_RED" "Export-phase unknown count: ${B_EXP_UNKNOWN} -> ${C_EXP_UNKNOWN} (more runs whose export action could not be found in the window)"
      mark_regression
    else
      print_change "[IMPROVED]" "$COLOR_GREEN" "Export-phase unknown count: ${B_EXP_UNKNOWN} -> ${C_EXP_UNKNOWN}"
      mark_improvement
    fi
    RUNSTATS_CHANGED=true
  fi
fi
if [ "$RUNSTATS_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (sample size ${C_SAMPLE:-n/a}, snapshot unknown ${C_SNAP_UNKNOWN:-n/a}, export unknown ${C_EXP_UNKNOWN:-n/a})"
fi

RUNSTATS_JSON=$(jq -c -n \
  --arg bSample "${B_SAMPLE:-null}" --arg cSample "${C_SAMPLE:-null}" \
  --arg bSnapUnknown "${B_SNAP_UNKNOWN:-null}" --arg cSnapUnknown "${C_SNAP_UNKNOWN:-null}" \
  --arg bExpUnknown "${B_EXP_UNKNOWN:-null}" --arg cExpUnknown "${C_EXP_UNKNOWN:-null}" '
  def numOrNull: if . == "null" or . == "" then null else tonumber end;
  {
    baselineSampleCount: ($bSample | numOrNull), currentSampleCount: ($cSample | numOrNull),
    baselineSnapshotUnknown: ($bSnapUnknown | numOrNull), currentSnapshotUnknown: ($cSnapUnknown | numOrNull),
    baselineExportUnknown: ($bExpUnknown | numOrNull), currentExportUnknown: ($cExpUnknown | numOrNull)
  }
')
add_section_json "policyRunStats" "$RUNSTATS_JSON"

### -------------------------
### K10 RBAC (v2.0)
### -------------------------
print_section "K10 RBAC"
# Subject identity = "kind/name" (ignore namespace for cross-snapshot comparison —
# a SA's namespace doesn't really shift)
B_SUBJECTS=$(get_baseline_json '[.k10Rbac.subjects.items[]? | "\(.kind)/\(.name)"]')
C_SUBJECTS=$(get_current_json '[.k10Rbac.subjects.items[]? | "\(.kind)/\(.name)"]')
ADDED_SUBJ=$(set_diff "$C_SUBJECTS" "$B_SUBJECTS")
REMOVED_SUBJ=$(set_diff "$B_SUBJECTS" "$C_SUBJECTS")
ADDED_SUBJ_COUNT=$(echo "$ADDED_SUBJ" | jq 'length')
REMOVED_SUBJ_COUNT=$(echo "$REMOVED_SUBJ" | jq 'length')

# Human-only: focus on Users/Groups (SAs are usually noise)
ADDED_HUMAN=$(echo "$ADDED_SUBJ" | jq -c '[.[]|select(startswith("User/") or startswith("Group/"))]')
REMOVED_HUMAN=$(echo "$REMOVED_SUBJ" | jq -c '[.[]|select(startswith("User/") or startswith("Group/"))]')
ADDED_HUMAN_COUNT=$(echo "$ADDED_HUMAN" | jq 'length')
REMOVED_HUMAN_COUNT=$(echo "$REMOVED_HUMAN" | jq 'length')

RBAC_CHANGED=false
if [ "$ADDED_HUMAN_COUNT" -gt 0 ]; then
  print_names "[CHANGE]" "$COLOR_YELLOW" "${ADDED_HUMAN_COUNT} human subject(s) gained K10 access: $(echo "$ADDED_HUMAN" | jq -r 'join(", ")')"
  mark_neutral
  RBAC_CHANGED=true
fi
if [ "$REMOVED_HUMAN_COUNT" -gt 0 ]; then
  print_names "[CHANGE]" "$COLOR_CYAN" "${REMOVED_HUMAN_COUNT} human subject(s) lost K10 access: $(echo "$REMOVED_HUMAN" | jq -r 'join(", ")')"
  mark_neutral
  RBAC_CHANGED=true
fi
# SA changes: counts only (less interesting)
SA_ADDED=$((ADDED_SUBJ_COUNT - ADDED_HUMAN_COUNT))
SA_REMOVED=$((REMOVED_SUBJ_COUNT - REMOVED_HUMAN_COUNT))
if [ "$SA_ADDED" -gt 0 ] || [ "$SA_REMOVED" -gt 0 ]; then
  if [ "$MODE" = "human" ]; then
    printf "  ${COLOR_CYAN}[INFO]${COLOR_RESET} ServiceAccount changes: +%d / -%d\n" "$SA_ADDED" "$SA_REMOVED"
  fi
  RBAC_CHANGED=true
fi

if [ "$RBAC_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  _s=$(echo "$C_SUBJECTS" | jq 'length')
  print_change "[OK]" "$COLOR_GREEN" "No subject changes (${_s} total)"
fi

RBAC_JSON=$(jq -c -n \
  --argjson addedAll "$ADDED_SUBJ" --argjson removedAll "$REMOVED_SUBJ" \
  --argjson addedHuman "$ADDED_HUMAN" --argjson removedHuman "$REMOVED_HUMAN" '
  {addedSubjects: $addedAll, removedSubjects: $removedAll,
   addedHumanSubjects: $addedHuman, removedHumanSubjects: $removedHuman}
')
add_section_json "k10Rbac" "$RBAC_JSON"

### -------------------------
### Profiles
### -------------------------
print_section "Profiles"
B_PROFILES=$(get_baseline_json '[.profiles.items[]?.name]')
C_PROFILES=$(get_current_json '[.profiles.items[]?.name]')
ADDED_PROF=$(set_diff "$C_PROFILES" "$B_PROFILES")
REMOVED_PROF=$(set_diff "$B_PROFILES" "$C_PROFILES")
ADDED_PROF_COUNT=$(echo "$ADDED_PROF" | jq 'length')
REMOVED_PROF_COUNT=$(echo "$REMOVED_PROF" | jq 'length')

B_IMMUT=$(get_baseline '.profiles.immutableCount')
C_IMMUT=$(get_current '.profiles.immutableCount')
[ -z "$B_IMMUT" ] && B_IMMUT=0
[ -z "$C_IMMUT" ] && C_IMMUT=0

PROF_CHANGED=false
if [ "$ADDED_PROF_COUNT" -gt 0 ]; then
  print_change "[ADDED]" "$COLOR_GREEN" "${ADDED_PROF_COUNT} profile(s) added: $(echo "$ADDED_PROF" | jq -r 'join(", ")')"
  mark_neutral
  PROF_CHANGED=true
fi
if [ "$REMOVED_PROF_COUNT" -gt 0 ]; then
  print_change "[REMOVED]" "$COLOR_YELLOW" "${REMOVED_PROF_COUNT} profile(s) removed: $(echo "$REMOVED_PROF" | jq -r 'join(", ")')"
  mark_neutral
  PROF_CHANGED=true
fi
if [ "$B_IMMUT" != "$C_IMMUT" ]; then
  _idelta=$((C_IMMUT - B_IMMUT))
  if [ "$_idelta" -gt 0 ]; then
    print_change "[IMPROVED]" "$COLOR_GREEN" "Immutable profiles: ${B_IMMUT} → ${C_IMMUT} (+${_idelta})"
    mark_improvement
  else
    _abs=$((0 - _idelta))
    print_change "[REGRESSION]" "$COLOR_RED" "Immutable profiles: ${B_IMMUT} → ${C_IMMUT} (-${_abs})"
    mark_regression
  fi
  PROF_CHANGED=true
fi
if [ "$PROF_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  _c=$(echo "$C_PROFILES" | jq 'length')
  print_change "[OK]" "$COLOR_GREEN" "No change (${_c} profiles, ${C_IMMUT} immutable)"
fi

PROF_JSON=$(jq -c -n \
  --argjson added "$ADDED_PROF" --argjson removed "$REMOVED_PROF" \
  --argjson bi "${B_IMMUT:-0}" --argjson ci "${C_IMMUT:-0}" '
  {added: $added, removed: $removed, baselineImmutable: $bi, currentImmutable: $ci, immutableDelta: ($ci - $bi)}
')
add_section_json "profiles" "$PROF_JSON"

### -------------------------
### Disaster Recovery
### -------------------------
print_section "Disaster Recovery"
B_KDR=$(get_baseline '.disasterRecovery.enabled')
C_KDR=$(get_current '.disasterRecovery.enabled')
B_KDR_MODE=$(get_baseline '.disasterRecovery.mode')
C_KDR_MODE=$(get_current '.disasterRecovery.mode')
B_KDR_FREQ=$(get_baseline '.disasterRecovery.frequency')
C_KDR_FREQ=$(get_current '.disasterRecovery.frequency')

DR_CHANGED=false
if [ "$B_KDR" != "$C_KDR" ]; then
  if [ "$C_KDR" = "true" ]; then
    print_change "[IMPROVED]" "$COLOR_GREEN" "KDR enabled: ${B_KDR} → ${C_KDR}"
    mark_improvement
  else
    print_change "[REGRESSION]" "$COLOR_RED" "KDR disabled: ${B_KDR} → ${C_KDR}"
    mark_regression
  fi
  DR_CHANGED=true
fi
if [ "$B_KDR_MODE" != "$C_KDR_MODE" ] && [ -n "$B_KDR_MODE" ] && [ -n "$C_KDR_MODE" ]; then
  print_change "[INFO]" "$COLOR_CYAN" "KDR mode: ${B_KDR_MODE} → ${C_KDR_MODE}"
  mark_neutral
  DR_CHANGED=true
fi
if [ "$B_KDR_FREQ" != "$C_KDR_FREQ" ] && [ -n "$B_KDR_FREQ" ] && [ -n "$C_KDR_FREQ" ]; then
  print_change "[INFO]" "$COLOR_CYAN" "KDR frequency: ${B_KDR_FREQ} → ${C_KDR_FREQ}"
  mark_neutral
  DR_CHANGED=true
fi
if [ "$DR_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (enabled: ${C_KDR}, mode: ${C_KDR_MODE})"
fi

DR_JSON=$(jq -c -n \
  --arg be "$B_KDR" --arg ce "$C_KDR" \
  --arg bm "$B_KDR_MODE" --arg cm "$C_KDR_MODE" \
  --arg bf "$B_KDR_FREQ" --arg cf "$C_KDR_FREQ" '
  {baselineEnabled: $be, currentEnabled: $ce, baselineMode: $bm, currentMode: $cm, baselineFrequency: $bf, currentFrequency: $cf}
')
add_section_json "disasterRecovery" "$DR_JSON"

### -------------------------
### Virtualization
### -------------------------
print_section "Virtualization"
B_VMS=$(get_baseline '.virtualization.totalVMs')
C_VMS=$(get_current '.virtualization.totalVMs')
B_VM_PROT=$(get_baseline '.virtualization.protection.protectedVMs')
C_VM_PROT=$(get_current '.virtualization.protection.protectedVMs')
B_VM_UNPROT=$(get_baseline '.virtualization.protection.unprotectedVMs')
C_VM_UNPROT=$(get_current '.virtualization.protection.unprotectedVMs')
[ -z "$B_VMS" ] && B_VMS=0
[ -z "$C_VMS" ] && C_VMS=0
[ -z "$B_VM_PROT" ] && B_VM_PROT=0
[ -z "$C_VM_PROT" ] && C_VM_PROT=0
[ -z "$B_VM_UNPROT" ] && B_VM_UNPROT=0
[ -z "$C_VM_UNPROT" ] && C_VM_UNPROT=0

VM_CHANGED=false
if [ "$B_VMS" != "$C_VMS" ]; then
  _vdelta=$((C_VMS - B_VMS))
  if [ "$_vdelta" -gt 0 ]; then
    print_change "[INFO]" "$COLOR_CYAN" "Total VMs: ${B_VMS} → ${C_VMS} (+${_vdelta})"
  else
    _abs=$((0 - _vdelta))
    print_change "[INFO]" "$COLOR_CYAN" "Total VMs: ${B_VMS} → ${C_VMS} (-${_abs})"
  fi
  mark_neutral
  VM_CHANGED=true
fi
if [ "$B_VM_UNPROT" != "$C_VM_UNPROT" ]; then
  _udelta=$((C_VM_UNPROT - B_VM_UNPROT))
  if [ "$_udelta" -gt 0 ]; then
    print_change "[REGRESSION]" "$COLOR_RED" "Unprotected VMs: ${B_VM_UNPROT} → ${C_VM_UNPROT} (+${_udelta})"
    mark_regression
  else
    _abs=$((0 - _udelta))
    print_change "[IMPROVED]" "$COLOR_GREEN" "Unprotected VMs: ${B_VM_UNPROT} → ${C_VM_UNPROT} (-${_abs})"
    mark_improvement
  fi
  VM_CHANGED=true
fi
if [ "$VM_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  if [ "$C_VMS" -gt 0 ] 2>/dev/null; then
    print_change "[OK]" "$COLOR_GREEN" "No change (${C_VMS} VMs, ${C_VM_PROT} protected)"
  else
    print_change "[OK]" "$COLOR_GREEN" "No VMs (skipping)"
  fi
fi

VM_JSON=$(jq -c -n \
  --argjson bv "$B_VMS" --argjson cv "$C_VMS" \
  --argjson bp "$B_VM_PROT" --argjson cp "$C_VM_PROT" \
  --argjson bu "$B_VM_UNPROT" --argjson cu "$C_VM_UNPROT" '
  {baselineTotalVMs: $bv, currentTotalVMs: $cv, totalVMsDelta: ($cv - $bv),
   baselineProtected: $bp, currentProtected: $cp,
   baselineUnprotected: $bu, currentUnprotected: $cu, unprotectedDelta: ($cu - $bu)}
')
add_section_json "virtualization" "$VM_JSON"

### -------------------------
### Resource Limits
### -------------------------
print_section "K10 Resource Limits"
B_NO_LIM=$(get_baseline '.k10Resources.summary.withoutLimits')
C_NO_LIM=$(get_current '.k10Resources.summary.withoutLimits')
[ -z "$B_NO_LIM" ] && B_NO_LIM=0
[ -z "$C_NO_LIM" ] && C_NO_LIM=0

RL_CHANGED=false
if [ "$B_NO_LIM" != "$C_NO_LIM" ]; then
  _ldelta=$((C_NO_LIM - B_NO_LIM))
  if [ "$_ldelta" -gt 0 ]; then
    print_change "[REGRESSION]" "$COLOR_YELLOW" "Containers without limits: ${B_NO_LIM} → ${C_NO_LIM} (+${_ldelta})"
    mark_regression
  else
    _abs=$((0 - _ldelta))
    print_change "[IMPROVED]" "$COLOR_GREEN" "Containers without limits: ${B_NO_LIM} → ${C_NO_LIM} (-${_abs})"
    mark_improvement
  fi
  RL_CHANGED=true
fi
if [ "$RL_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No change (${C_NO_LIM} container(s) without limits)"
fi

RL_JSON=$(jq -c -n --argjson b "$B_NO_LIM" --argjson c "$C_NO_LIM" '
  {baselineWithoutLimits: $b, currentWithoutLimits: $c, delta: ($c - $b)}
')
add_section_json "resourceLimits" "$RL_JSON"

### -------------------------
### Best Practices
### -------------------------
print_section "Best Practices"
# The checks a diff can report on. Five were missing until v2.7.0 --
# clusterScopedResources, exportRetentionExplicit, policiesWithoutExport,
# snapshotRetentionHigh and snapshotRetentionZero -- so a regression in any of
# them was silently invisible to the tool whose whole job is catching drift.
# Since 2.8.0 the list comes from the report's own `bestPracticesCatalog`
# (declared once in KDL.sh). A report older than that has none, so the embedded
# copy below stands in; it is a copy of BP_CATALOG_TABLE in KDL.sh, compared by
# .github/scripts/check-bp-catalog.sh by set equality, so edit them together.
# A check absent from an older baseline is skipped by the "-n both values"
# guard below, so listing one here is always safe.
BP_CATALOG_TABLE=$(cat <<'KDL_BP_CATALOG'
disasterRecovery|crit|Disaster Recovery|best-practices.md|
immutability|warn|Immutability|best-practices.md|
policyPresets|info|Policy Presets|best-practices.md|
monitoring|info|Monitoring|best-practices.md|
resourceLimits|info|Resource Limits|best-practices.md|
namespaceProtection|warn|Namespace Protection|best-practices.md|
vmProtection|warn|VM Protection|best-practices.md|
vmSnapshotConsistency|warn|VM snapshot consistency|best-practices.md|
authentication|crit|Authentication|best-practices.md|
encryption|info|KMS Encryption|best-practices.md|
auditLogging|info|Audit Logging|best-practices.md|
k10InfraVolumeAccessMode|warn|K10 infra volumes|best-practices.md|
storageRepositoryMaintenance|value-dependent:warn|Repository maintenance|best-practices.md|crit when the rollup is FAILING; warn for FAILING_INACTIVE, BLOCKED_DR_OWNERSHIP, DISABLED_BY_CONFIG and any other non-OK value; not a finding when NOT_CONFIGURED
residualSnapshots|warn|Residual snapshots|best-practices.md|
clusterScopedResources|info|Cluster-scoped|best-practices.md|
exportRetentionExplicit|warn|Export retention|best-practices.md|
policiesWithoutExport|warn|Export coverage|best-practices.md|
snapshotRetentionHigh|info|Snapshot retention high|best-practices.md|
snapshotRetentionZero|warn|Fast local recovery|best-practices.md|
KDL_BP_CATALOG
)
# The catalog of EACH report (the embedded copy stands in for a report that has
# none), then their union: a check only the baseline knows (removed since) is
# compared as well as one only the current report knows. A check that is in one
# catalog and not in the other cannot be compared: it is reported, not ignored.
_bp_embedded=$(printf '%s\n' "$BP_CATALOG_TABLE" | cut -d'|' -f1)
_bp_cat() { # $1 = report
  _bpc=$(jq -r 'if ((.bestPracticesCatalog | type) == "array") and ((.bestPracticesCatalog | length) > 0) then .bestPracticesCatalog[].key else empty end' "$1" 2>/dev/null || true)
  if [ -z "$_bpc" ]; then _bpc=$_bp_embedded; fi
  printf '%s\n' "$_bpc"
}
BP_CAT_B=$(_bp_cat "$BASELINE")
BP_CAT_C=$(_bp_cat "$CURRENT")
BP_LIST=$(printf '%s\n%s\n' "$BP_CAT_C" "$BP_CAT_B" | awk 'NF && !seen[$0]++')
BP_NC=$(printf '%s\n%s\n' "$BP_CAT_C" "$BP_CAT_B" | awk 'NF { n[$0]++ } END { for (k in n) if (n[k] == 1) print k }' | sort)
BP_CHANGES_JSON="["
BP_FIRST=true
BP_CHANGED=false
for _bp in $BP_LIST; do
  _b=$(get_baseline ".bestPractices.${_bp}")
  _c=$(get_current ".bestPractices.${_bp}")
  if [ -n "$_b" ] && [ -n "$_c" ] && [ "$_b" != "$_c" ]; then
    # Classify: ENABLED/CONFIGURED/COMPLETE/OK = good; everything else = not good
    _is_good() {
      case "$1" in
        ENABLED|CONFIGURED|COMPLETE|OK|IN_USE) return 0 ;;
        *) return 1 ;;
      esac
    }
    if _is_good "$_c" && ! _is_good "$_b"; then
      print_change "[IMPROVED]" "$COLOR_GREEN" "${_bp}: ${_b} → ${_c}"
      mark_improvement
    elif ! _is_good "$_c" && _is_good "$_b"; then
      print_change "[REGRESSION]" "$COLOR_RED" "${_bp}: ${_b} → ${_c}"
      mark_regression
    else
      print_change "[CHANGE]" "$COLOR_YELLOW" "${_bp}: ${_b} → ${_c}"
      mark_neutral
    fi
    BP_CHANGED=true
    if [ "$BP_FIRST" = true ]; then
      BP_FIRST=false
    else
      BP_CHANGES_JSON="${BP_CHANGES_JSON},"
    fi
    BP_CHANGES_JSON="${BP_CHANGES_JSON}{\"pillar\":\"${_bp}\",\"baseline\":\"${_b}\",\"current\":\"${_c}\"}"
  fi
done
BP_CHANGES_JSON="${BP_CHANGES_JSON}]"

if [ "$BP_CHANGED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$MODE" = "human" ]; then
  print_change "[OK]" "$COLOR_GREEN" "No changes across tracked best practices"
fi
add_section_json "bestPractices" "$BP_CHANGES_JSON"
if [ -n "$BP_NC" ]; then
  BP_NC_JSON="["
  _bp_first=true
  for _bp in $BP_NC; do
    if printf '%s\n' "$BP_CAT_B" | grep -qx "$_bp"; then _bp_side=current; else _bp_side=baseline; fi
    print_change "[N/C]" "$COLOR_YELLOW" "${_bp}: not in the ${_bp_side} report's catalog - not comparable, not removed"
    if [ "$_bp_first" = true ]; then _bp_first=false; else BP_NC_JSON="${BP_NC_JSON},"; fi
    BP_NC_JSON="${BP_NC_JSON}{\"pillar\":\"${_bp}\",\"absentIn\":\"${_bp_side}\"}"
  done
  BP_NC_JSON="${BP_NC_JSON}]"
  add_section_json "bestPracticesNotComparable" "$BP_NC_JSON"
fi

### -------------------------
### Schema compatibility (only when a schemaVersion is present)
### -------------------------
# Every key this comparison reads, checked on both sides. Under a MAJOR
# difference, a key present on one side only is not comparable: the deltas
# printed above for it come from a missing value read as 0 and mean nothing.
# Best-practice keys are taken from the reports, so this does not depend on
# BP_LIST.
if [ "$SCHEMA_PRESENT" = "true" ]; then
  SCHEMA_NC='[]'
  SCHEMA_NC_FAILED=false
  if [ "$SCHEMA_MAJOR_MISMATCH" = "true" ]; then
    SCHEMA_NC=$(jq -n -c --slurpfile b "$BASELINE" --slurpfile c "$CURRENT" '
      def has_path($d; $p): ((try ($d | getpath($p)) catch null) != null);
      ([["ransomwareReadiness","grade"], ["ransomwareReadiness","score"],
        ["license","status"], ["license","nodeConsumption","status"], ["license","licenses"],
        ["health","backups","successRate"], ["health","backups","failedActions"],
        ["health","backups","completedActions"], ["health","backups","restorePoints"],
        ["catalog","freeSpacePercent"], ["catalog","size"],
        ["policies","count"], ["policies","withExport"], ["policies","withPresets"], ["policies","items"],
        ["coverage","unprotectedNamespaces","items"],
        ["policyAnalysis","emptyPolicies"], ["policyAnalysis","summary","redundantPairsGenuine"],
        ["policyAnalysis","resolved"],
        ["policyRunStats","effectiveRpo","items"], ["policyRunStats","averageDuration","scope"],
        ["policyRunStats","phaseBreakdown","overall","snapshot","unknownCount"],
        ["policyRunStats","phaseBreakdown","overall","export","unknownCount"],
        ["k10Rbac","subjects","items"], ["profiles","items"], ["profiles","immutableCount"],
        ["disasterRecovery","enabled"], ["disasterRecovery","mode"], ["disasterRecovery","frequency"],
        ["virtualization","totalVMs"], ["virtualization","protection","protectedVMs"],
        ["virtualization","protection","unprotectedVMs"], ["k10Resources","summary","withoutLimits"]]
       + ([($b[0].bestPractices // {} | keys[]), ($c[0].bestPractices // {} | keys[])]
          | unique | map(["bestPractices", .]))) as $paths
      | [$paths[]
         | . as $p
         | (has_path($b[0]; $p)) as $inB | (has_path($c[0]; $p)) as $inC
         | select($inB != $inC)
         | {key: ($p | join(".")), absentIn: (if $inB then "current" else "baseline" end)}]
    ' 2>/dev/null) || { SCHEMA_NC='[]'; SCHEMA_NC_FAILED=true; }
    print_section "Schema compatibility"
    _nc_count=$(printf '%s' "$SCHEMA_NC" | jq 'length')
    if [ "$SCHEMA_NC_FAILED" = true ]; then
      print_change "[N/A]" "$COLOR_YELLOW" "Not assessed: the key comparison could not be computed (jq error); do not read this section as 'no key is missing'"
    elif [ "$_nc_count" -eq 0 ]; then
      print_change "[OK]" "$COLOR_GREEN" "No key is present on one side only"
    else
      printf '%s' "$SCHEMA_NC" | jq -r '.[] | "\(.key) \(.absentIn)"' | while read -r _k _side; do
        print_change "[N/C]" "$COLOR_YELLOW" "${_k}: absent in ${_side} - not comparable, not removed"
      done
    fi
  fi
  SCHEMA_JSON=$(jq -c -n \
    --arg b "$B_SCHEMA" --arg c "$C_SCHEMA" \
    --argjson mm "$SCHEMA_MAJOR_MISMATCH" --argjson nc "$SCHEMA_NC" --argjson failed "$SCHEMA_NC_FAILED" '
    {baselineSchemaVersion: (if $b == "" then null else $b end),
     currentSchemaVersion: (if $c == "" then null else $c end),
     majorMismatch: $mm, notComparable: $nc}
    + (if $failed then {notAssessed: true} else {} end)
  ')
  add_section_json "schema" "$SCHEMA_JSON"
fi

### -------------------------
### Final summary
### -------------------------
# Cap regression count at 99 for exit code
EXIT_CODE="$REGRESSIONS"
if [ "$EXIT_CODE" -gt 99 ]; then
  EXIT_CODE=99
fi

if [ "$MODE" = "human" ]; then
  printf "\n%s%s== Summary ==%s\n" "$COLOR_BOLD" "$COLOR_BLUE" "$COLOR_RESET"
  if [ "$REGRESSIONS" -eq 0 ]; then
    printf "  %s[OK]%s        Regressions:  0\n" "$COLOR_GREEN" "$COLOR_RESET"
  else
    printf "  ${COLOR_RED}[FAIL]${COLOR_RESET}      Regressions:  %d\n" "$REGRESSIONS"
  fi
  printf "  ${COLOR_GREEN}[OK]${COLOR_RESET}        Improvements: %d\n" "$IMPROVEMENTS"
  printf "  ${COLOR_CYAN}[INFO]${COLOR_RESET}      Neutral:      %d\n" "$NEUTRAL_CHANGES"
  printf "\n  Exit code: %d\n" "$EXIT_CODE"
else
  # JSON mode: emit full structured output
  printf '{ %s, "summary": {"regressions": %d, "improvements": %d, "neutralChanges": %d, "exitCode": %d} }\n' \
    "$DIFF_JSON_FRAGMENTS" "$REGRESSIONS" "$IMPROVEMENTS" "$NEUTRAL_CHANGES" "$EXIT_CODE" | jq '.'
fi

exit "$EXIT_CODE"
