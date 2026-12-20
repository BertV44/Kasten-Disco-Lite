#!/bin/sh
set -eu

##############################################################################
# KDL JSON -> HTML Report Generator v2.0
#
# Usage:
#   ./kdl-json-to-html.sh input.json output.html
#
# Compatible with Kasten Discovery Lite v1.8.1 through v2.0 JSON output.
# When run against pre-v2.0 JSON, the 5 new sections (ransomwareReadiness,
# policyAnalysis, k10Rbac, policyRunStats.effectiveRpo, coverage.namespacesInventory)
# silently degrade with an info-box message; the rest of the report renders
# unchanged.
#
# New (unreleased):
#   - K10 Infrastructure Volumes section + "K10 Infrastructure Volumes" Best
#     Practices row (`k10InfraVolumes`, `bestPractices.k10InfraVolumeAccessMode`).
#     Absent on older JSON: the section is skipped, the BP row omitted.
#
# New in v2.0 (5 new sections, additive only):
#   - Ransomware Readiness Score (grade A-F, 8 pillars, biggest gap)
#   - Effective RPO per Policy (median interval, drift vs theoretical)
#   - Policy Analysis (empty + redundant pairs)
#   - K10 RBAC Inventory (ClusterRoles, bindings, subjects, wildcard flags,
#     graceful degradation when cluster-wide RBAC read denied)
#   - CSS classes added for grade badges (.grade-a through .grade-f)
#   - No changes to existing v1.x sections.
#
# New in v1.8.3 (generator polish):
#   - Upfront JSON validation: malformed input now gets a clean, actionable
#     error before the large render block instead of cryptic jq parse
#     errors pointing at lines deep inside the rendering logic.
#   - Print stylesheet (@media print): removes the purple gradient
#     background, ornamental effects, and hover states for print/PDF
#     output. Controls page breaks (headings stay with content, tables
#     keep rows together, headers repeat across pages). Makes the HTML
#     report presentable as a printed or PDF-exported deliverable.
#   - Generation timestamp also shown in the footer (was already shown
#     in the header subtitle) — useful on multi-page prints so the last
#     page still carries the snapshot date.
#
# v1.8.3 and v1.8.2 introduced no JSON schema changes in the main script.
# The generator bump keeps version numbers aligned across deliverables
# (main script, HTML generator, README, sample outputs) per the project
# convention of shipping deliverables in sync.
#
# Main script changes (for reference — no generator changes were required):
#   v1.8.3:
#     - Fixed silent script exit when `component=catalog` label matches
#       zero pods on bash-as-sh (real customer bug, affects some K10
#       deployment label schemes)
#     - Temp directory cascade ($TMPDIR -> /tmp -> $HOME -> $PWD)
#       for hardened hosts
#     - New `[DEBUG] Using temp directory: ...` log line
#   v1.8.2:
#     - Fixed `_ep: command not found` when --output is supplied
#
# New in v1.8.1:
#   - Show kdlVersion in subtitle and footer
#   - Display Blueprint actions (post-export, backup, restore, etc.)
#   - Display export retention per policy (Snapshot + Export breakdown)
#   - Fix 7 incorrect tunedBadge defaults (Exports/Cluster, Restores/Cluster,
#     Executor Replicas, Worker Pod Ready, Job Wait, Block Uploads,
#     Workload Restores/Action)
#
# New in v1.8:
#   - K10 Configuration section (Helm values, security, performance tuning)
#   - Authentication method detection (OIDC, LDAP, OAuth, Token, Basic)
#   - KMS Encryption provider display (AWS KMS, Azure Key Vault, HashiCorp Vault)
#   - FIPS, Network Policies, Audit Logging status
#   - Dashboard access method and host
#   - Concurrency limiters with non-default highlighting
#   - Timeout configuration
#   - Datastore parallelism settings
#   - Persistence sizes and storage class
#   - Excluded applications list
#   - GVB sidecar injection, Garbage Collector settings
#   - Security context, SCC, VAP status
#   - 3 new Best Practices: Authentication, KMS Encryption (info), Audit Logging
#   - Best Practices severity levels (Critical/Warning/Optional)
#
# New in v1.7:
#   - Virtualization section (KubeVirt / OpenShift Virtualization)
#   - VM inventory, policies, protection coverage
#   - Guest freeze config, snapshot concurrency
#   - VM RestorePoints tracking
#   - VM Protection best practice
#
# Previous features (v1.6):
#   - License Consumption (node usage vs limit)
#   - Multi-Cluster detection (primary/secondary/standalone)
#   - Export Storage with Deduplication ratio
#   - Fixed Success Rate display (based on finished actions)
#   - Blueprint namespace display (cluster-wide detection)
#   - Policy retention consolidated display
#
# Previous features (v1.5):
#   - Policy Last Run Status with duration
#   - Unprotected Namespaces section
#   - Restore Actions History
#   - K10 Resource Limits
#   - Catalog Size
#   - Orphaned RestorePoints
#   - Average Policy Run Duration
#   - Enhanced Best Practices with new checks
##############################################################################

INPUT_JSON="${1:?Usage: $0 <input.json> <output.html>}"
OUTPUT_HTML="${2:?Usage: $0 <input.json> <output.html>}"

command -v jq >/dev/null 2>&1 || {
  echo "ERROR: jq is required" >&2
  exit 1
}

[ -f "$INPUT_JSON" ] || {
  echo "ERROR: Input JSON not found: $INPUT_JSON" >&2
  exit 1
}

# Validate input is proper JSON before running the large render block.
# Without this check, malformed input (truncated file, mixed stdout/stderr,
# non-KDL JSON) would fail mid-render with cryptic jq errors pointing at
# lines deep inside the 800-line rendering logic.
if [ ! -s "$INPUT_JSON" ] || ! jq -e . "$INPUT_JSON" >/dev/null 2>&1; then
  echo "ERROR: Input file is not valid JSON: $INPUT_JSON" >&2
  echo "  The file may be truncated, contain mixed output (e.g. logs + JSON)," >&2
  echo "  or not be a KDL output file." >&2
  echo "  To see the parse error, run: jq . \"$INPUT_JSON\"" >&2
  exit 1
fi

# Best-practices catalog (key, severity, label per check). Since 2.8.0 KDL.sh
# publishes it in the report as `bestPracticesCatalog`; a report written
# before that has no such key, so this embedded copy stands in. It is a copy of
# BP_CATALOG_TABLE in KDL.sh: .github/scripts/check-bp-catalog.sh compares the
# two by set equality, so edit them together. The render program reads the
# result as $bpCatalog (see bpSevMap).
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
BP_CATALOG_TO_JSON='[inputs | select(length > 0) | split("|") | {key: .[0], severity: (.[1] | split(":")[0])} + (if (.[1] | startswith("value-dependent:")) then {baseSeverity: (.[1] | split(":")[1])} else {} end) + {label: .[2], doc: .[3]} + (if ((.[4] // "") != "") then {rule: .[4]} else {} end)]'
BP_CATALOG_JSON=$(jq -c 'if ((.bestPracticesCatalog | type) == "array") and ((.bestPracticesCatalog | length) > 0) then .bestPracticesCatalog else empty end' "$INPUT_JSON")
if [ -z "$BP_CATALOG_JSON" ]; then
  BP_CATALOG_JSON=$(printf '%s\n' "$BP_CATALOG_TABLE" | jq -Rcn "$BP_CATALOG_TO_JSON")
fi

# The render program below is ~145 KB. Passing it as a command-line argument
# breaks on Linux: MAX_ARG_STRLEN caps a SINGLE argument at 128 KiB regardless
# of how large ARG_MAX is, so jq never runs and execve reports "Argument list
# too long". macOS has no equivalent per-argument cap, which is why this only
# ever reproduced for Linux users. Writing the program to a file and using
# `jq -f` removes the size ceiling entirely, so the report can keep growing.
_jq_tmpdir=""
for _cand in "${TMPDIR:-}" /tmp "$HOME" "$PWD"; do
  [ -n "$_cand" ] || continue
  [ -d "$_cand" ] || continue
  if _jq_tmpdir=$(mktemp -d "$_cand/kdlhtml_XXXXXX" 2>/dev/null); then
    break
  fi
  _jq_tmpdir=""
done
if [ -z "$_jq_tmpdir" ]; then
  echo "ERROR: could not create a temporary directory for the render program." >&2
  echo "  Tried: \$TMPDIR, /tmp, \$HOME, \$PWD - none was writable." >&2
  exit 1
fi
trap 'rm -rf "$_jq_tmpdir"' EXIT
trap 'rm -rf "$_jq_tmpdir"; exit 130' INT
trap 'rm -rf "$_jq_tmpdir"; exit 143' TERM
JQ_PROGRAM="$_jq_tmpdir/render.jq"

cat > "$JQ_PROGRAM" <<'KDL_RENDER_JQ'
# Every value a best-practice rollup can take needs a branch here. The final
# else prints the value rather than a verdict, so a missing one is not silent -
# but it renders neutral blue, and a crit rollup sitting in a blue badge beside
# a red "Critical" cell contradicts itself. FAILING and FAILING_INACTIVE did
# exactly that until they were added. Adding a rollup value is a change here
# too; the gate asserts the pairing.
# The time the REPORT was generated: the page shows `generatedAt` when the report
# has one, and the time of the rendering only for an older report that has none.
# (A report rendered a week later must not claim to have been generated today.)
def genstamp:
  ((.generatedAt? // null) | if type == "string" then (try fromdateiso8601 catch null) else null end) // now;
def badge(v):
  if v == true or v == "VALID" or v == "ENABLED" or v == "IN_USE" or v == "COMPLIANT" or v == "CONFIGURED" or v == "COMPLETE" or v == "OK" then 
    "<span class=\"badge ok\">\u2713 " + (v | tostring | gsub("_"; " ")) + "</span>"
  elif v == "EXPIRED" or v == "Failed" or v == "NOT_ENABLED" or v == "NOT_COMPLIANT" or v == "GAPS_DETECTED" or v == "EXCEEDED" or v == "NOT_CONFIGURED" or v == "CONFIGURED_NOT_HEALTHY" or v == "FAILING" then
    "<span class=\"badge error\">\u2717 " + (v | tostring | gsub("_"; " ")) + "</span>"
  elif v == "NOT_FOUND" or v == "NOT_USED" or v == "PARTIAL" or v == "CONFIGURED_INCOMPLETE" or v == "WARN" or v == "FAILING_INACTIVE" or v == "BLOCKED_DR_OWNERSHIP" or v == "DISABLED_BY_CONFIG" then
    "<span class=\"badge warn\">\u26a0 " + (v | tostring | gsub("_"; " ")) + "</span>"
  elif v == false then
    "<span class=\"badge warn\">\u2717 false</span>"
  elif v == "Complete" then
    "<span class=\"badge ok\">\u2713 Complete</span>"
  elif v == "Running" then
    "<span class=\"badge info\">\u27f3 Running</span>"
  elif v == "primary" or v == "PRIMARY" then
    "<span class=\"badge ok\">PRIMARY</span>"
  elif v == "secondary" or v == "SECONDARY" then
    "<span class=\"badge info\">SECONDARY</span>"
  elif v == "none" or v == "None" then
    "<span class=\"badge warn\">Standalone</span>"
  elif v == "N/A" then
    "<span class=\"badge info\">N/A</span>"
  elif v == "NOT_ASSESSED" then
    "<span class=\"badge info\">ℹ Not assessed</span>"
  else "<span class=\"badge info\">" + (v | tostring) + "</span>" end;

# A value shown as text. Every string of the report is HTML-escaped before the render
# reads it (see the escape step), so a string passes through; anything else (a number,
# an object printed as JSON) becomes text with its quotes escaped.
def h: if type == "string" then . else tostring | gsub("\""; "&quot;") end;

# The split of the unprotected namespaces reads the policy exclusions: when they could not
# be computed the figures derived from them (excludedByPolicy, deliberatelyExcluded,
# actionable) are null and the breakdown says NOT_ASSESSED.
def bdNotAssessed:
  ((.coverage.unprotectedBreakdown.status // "OK") == "NOT_ASSESSED");

def licenseNodeConsumptionNotAssessed(nc):
  ((nc.status // "") == "NOT_ASSESSED") or ((nc.assessed // true) == false);

def statusBadge(v):
  if v == "VALID" then "<span class=\"badge ok\">\u2713 Valid</span>"
  elif v == "EXPIRED" then "<span class=\"badge error\">\u2717 Expired</span>"
  elif v == "NOT_FOUND" then "<span class=\"badge warn\">\u26a0 Not Found</span>"
  else "<span class=\"badge warn\">\u26a0 Unknown</span>" end;

def boolBadge(v):
  if v == true then "<span class=\"badge ok\">\u2713 Yes</span>"
  else "<span class=\"badge warn\">\u2717 No</span>" end;

# Three-state sibling of boolBadge (#49): a plain Yes/No collapses "not
# measured" into "measured and false", which asserts a finding that was never
# established. boolBadge itself is NOT changed.
#
# On the counts: the issue said boolBadge had "eleven call sites" and it was
# RIGHT for the tree it was filed against -- main has 11. This tree has 9,
# because two moved to triBadge (disasterRecovery.localCatalogSnapshot and
# monitoring.prometheusRemoteWrite). Both numbers are correct; they describe
# different trees. Re-count before trusting either.
#
# All 9 survivors were traced to their producer in KDL.sh and every one is
# cast to a real boolean before it reaches this file, so none can arrive as
# null and boolBadge cannot misrender an unmeasured state for them:
# fipsMode, networkPolicies, scc, vap, gvbSidecarInjection,
# monitoring.prometheus, reportsPolicy.exists, VM .ready, and
# k10Configuration.security.auditLogging.enabled. (That last one was missing
# from the first version of this list, which named eight producers for nine
# sites -- an inventory that does not add up is not an audit.)
#
# Whether each of THOSE upstream shell reads itself tells "false" apart from
# "could not read" is a separate question one level up, outside what #49
# reported, and not re-audited here.
def triBadge(v):
  if v == true then "<span class=\"badge ok\">\u2713 Yes</span>"
  elif v == false then "<span class=\"badge warn\">\u2717 No</span>"
  else "<span class=\"badge info\">\u2139 Not assessed</span>" end;

# #51: one wording for "this policy is paused / its state is unknown",
# reused wherever a policy is rendered (Backup Policies, Effective RPO,
# Policy Analysis) instead of three renderers each choosing their own text.
# Input: any object carrying .pausedState ("paused" | "enabled" | "unknown").
def pausedBadge:
  if .pausedState == "paused" then
    "<br><span class=\"badge warn\">\u23f8 paused</span>"
  elif .pausedState == "unknown" then
    "<br><span class=\"badge info\">paused state unknown</span>"
  else "" end;

# #58: which policies this report could see, from policyCollection (the same
# object the terminal reads). Complete cluster-wide reads get one quiet line;
# anything partial gets a visible warning naming what was not read.
def policyCollectionNotice:
  (.policyCollection // null) as $pc |
  if $pc == null then ""
  elif ($pc.mode // "cluster") == "cluster" then
    "<p class=\"section-description\">Policy scope: cluster-wide read (all namespaces).</p>"
  else
    "<p class=\"section-description\">Policy scope: "
    + (if $pc.mode == "per-namespace"
       then "per-namespace read &mdash; " + (($pc.namespacesRead // 0) | tostring) + " of " + (($pc.namespacesAttempted // 0) | tostring) + " namespace(s) read, " + (($pc.namespacesDenied // []) | length | tostring) + " denied."
       else "K10 namespace only &mdash; the cluster-wide read was refused and no namespace list was available."
       end)
    + "</p>"
    + (if ($pc.partial // true) then
        "<div class=\"warning-box\">\u26a0 <strong>Partial policy set.</strong> Policies in namespaces that could not be read are <em>not</em> in this report. Verdicts that an unseen policy could change (namespace protection gaps, orphaned RestorePoints, residual snapshots whose policy is gone, and the best-practice checks that assert something about every policy) are reported as not assessed, not as clean."
        + (if (($pc.namespacesDenied // []) | length) > 0 then
            "<br><small>Not readable (" + (($pc.namespacesDenied | length) | tostring) + "): "
            + ([($pc.namespacesDenied // [])[:10][] | "<code>" + (. | h) + "</code>"] | join(", "))
            + (if (($pc.namespacesDenied | length) > 10) then ", and " + ((($pc.namespacesDenied | length) - 10) | tostring) + " more (see <code>policyCollection</code> in the JSON)" else "" end)
            + "</small>"
          else "" end)
        + (if (($pc.namespacesNotAttempted // 0) > 0) then "<br><small>" + (($pc.namespacesNotAttempted) | tostring) + " namespace(s) were not attempted (read cap reached).</small>" else "" end)
        + "</div>"
      else "" end)
  end;

# A policy name with its namespace when it lives outside the K10 namespace.
def polNs($k10):
  if ((.namespace // null) != null) and (.namespace != ($k10 // "kasten-io")) then
    "<br><small>namespace: <code>" + (.namespace | h) + "</code></small>"
  else "" end;

def severityBadge(sev; status):
  if status == "NOT_ASSESSED" then
    "<span class=\"badge info\">ℹ N/A</span>"
  elif sev == "critical" then
    if status == "ENABLED" or status == "CONFIGURED" or status == "COMPLETE" or status == "OK" then
      "<span class=\"badge ok\">\u2713</span>"
    else
      "<span class=\"badge error\">\u2717 CRITICAL</span>"
    end
  elif sev == "warning" then
    if status == "ENABLED" or status == "CONFIGURED" or status == "COMPLETE" or status == "IN_USE" or status == "OK" then
      "<span class=\"badge ok\">\u2713</span>"
    else
      "<span class=\"badge warn\">\u26a0</span>"
    end
  else
    if status == "ENABLED" or status == "CONFIGURED" or status == "COMPLETE" or status == "IN_USE" or status == "OK" then
      "<span class=\"badge ok\">\u2713</span>"
    else
      "<span class=\"badge info\">\u2139</span>"
    end
  end;

def card(title; value):
  "<div class=\"card\"><strong>" + title + "</strong><br><span class=\"card-value\">" + value + "</span></div>";

def progressBar(completed; total):
  if total > 0 then
    ((completed * 100 / total * 10 | floor) / 10 | tostring) + "%"
  else "N/A" end;

def formatDuration(seconds):
  if seconds == null then "N/A"
  elif seconds < 60 then (seconds | tostring) + "s"
  elif seconds < 3600 then ((seconds / 60 | floor | tostring) + "m " + ((seconds % 60) | tostring) + "s")
  else ((seconds / 3600 | floor | tostring) + "h " + (((seconds % 3600) / 60 | floor) | tostring) + "m")
  end;

def formatNamespaceSelector:
  if type == "string" then
    if . == "all" then "<span class=\"badge ok\">All Namespaces</span>"
    else . end
  elif type == "object" and .unrecognised == true then
    # Non-empty selector with none of the forms KDL understands (a key from a
    # newer Kasten): the coverage cannot resolve it, so it must never read as
    # the catch-all "All Namespaces" badge.
    "<span class=\"badge warn\">selector not recognised</span>" +
    (if ((.keys // []) | length) > 0
     then "<br><small>keys: <code>" + ((.keys // []) | map(tostring) | join("</code>, <code>")) + "</code></small>"
     else "" end)
  elif type == "object" then
    # Every form the policy carries is shown: Kasten ANDs matchNames,
    # matchExpressions and matchLabels, so printing one of them reads as a wider
    # selector than the real one.
    # Kasten selector keys (see the Policies API): appNamespace targets
    # namespaces, virtualMachineRef targets "namespace/vmName", and
    # virtualMachineNamespace (new in 9.0) targets namespaces whose VMs are
    # then filtered by matchLabels.
    (.matchExpressions // []) as $ex |
    ([$ex[]? | select(.key == "k10.kasten.io/virtualMachineRef") | (.values // [])[]?]) as $vmRefs |
    ([$ex[]? | select(.key == "k10.kasten.io/virtualMachineNamespace") | (.values // [])[]?]) as $vmNs |
    ([$ex[]? | select(.key == "k10.kasten.io/appNamespace" and .operator == "In") | (.values // [])[]?]) as $inNs |
    ([$ex[]? | select(.key == "k10.kasten.io/appNamespace" and .operator == "NotIn") | (.values // [])[]?]) as $notNs |
    (.matchLabels // {}) as $labels |
    # The virtualMachineNamespace form prints the VM labels inline.
    ((.matchExpressions != null) and ($vmRefs | length) == 0 and ($vmNs | length) > 0) as $labelsInline |
    (if .matchNames != null then (.matchNames | join(", ")) else null end) as $namesHtml |
    (if .matchExpressions == null then null
     elif ($vmRefs | length) > 0 then
       "<code>" + ($vmRefs | join("</code>, <code>")) + "</code>"
     elif ($vmNs | length) > 0 then
       "<code>" + ($vmNs | join("</code>, <code>")) + "</code>" +
       (if ($labels | length) > 0
        then "<br><small>VM labels: " + ([$labels | to_entries[] | .key + "=" + (.value | tostring)] | join(", ")) + "</small>"
        else "<br><small>all VMs in namespace</small>" end)
     elif ($inNs | length) > 0 then
       "<code>" + ($inNs | join("</code>, <code>")) + "</code>" +
       (if ($notNs | length) > 0
        then "<br><small>except <code>" + ($notNs | join("</code>, <code>")) + "</code></small>"
        else "" end)
     else "<span class=\"badge info\">Expression-based</span>" end) as $exprHtml |
    (if ($labels | length) > 0 and ($labelsInline | not) then
       "<span class=\"badge info\">Label-based</span>: <small>" +
       ([$labels | to_entries[] | .key + "=" + (.value | tostring)] | join(", ")) + "</small>"
     else null end) as $labelsHtml |
    ([$namesHtml, $exprHtml, $labelsHtml] | map(select(. != null))) as $parts |
    if ($parts | length) > 0 then $parts | join("<br><small>AND</small><br>")
    elif .namespaces then (.namespaces | join(", "))
    else "<span class=\"badge ok\">All Namespaces</span>" end
  else "<span class=\"badge ok\">All Namespaces</span>" end;

def formatRetention:
  if type == "array" and length > 0 then
    (map(
      if type == "object" then
        (to_entries | map(.key + "=" + (.value | tostring)) | join(", "))
      else
        tostring
      end
    ) | join("; "))
  elif type == "object" then
    (to_entries | map(.key + "=" + (.value | tostring)) | join(", "))
  else
    "<span class=\"badge warn\">Not defined</span>"
  end;

# staleCount replaced amberCount when AMBER was renamed STALE. has(), not //:
# a legitimate 0 is truthy in jq so // would not fire, but an ABSENT key must
# read as "not present" rather than zero for older reports.
# A rule catalogue KDL.sh published once (severityGateRules, schedulerStateRules):
# every entry is {code, kind, summary, detail}. Shown are the entries a
# repository of THIS report carries ($used: codes in use) and, beside them, the
# entries of kind principle, which state the rules no repository code stands for.
# The summary is the visible sentence; the full rule sits in a closed details
# element. A code with no entry is simply not listed, and a report without the
# catalogue renders nothing here.
def rulesCard($title; $rules; $used):
  (if ($rules | type) == "array" then [ $rules[] | select(type == "object" and ((.code // null) | type) == "string") ] else [] end) as $r
  | ([ $r[] | select((.kind // "") != "principle") | select(.code as $c | ($used | index($c)) != null) ]) as $hit
  | if ($hit | length) == 0 then ""
    else
      def row: "<div style=\"margin:0.55rem 0 0;\"><code>" + (.code | h) + "</code> " + ((.summary // "") | tostring | h)
          + (if ((.detail // "") | tostring) != "" then
               "<details style=\"margin-top:0.15rem;\"><summary style=\"cursor:pointer;color:var(--text-muted);font-size:0.78rem;\">Detail</summary>"
               + "<div style=\"color:var(--text-muted);font-size:0.78rem;margin-top:0.2rem;\">" + (.detail | tostring | h) + "</div></details>"
             else "" end)
          + "</div>";
      "<div class=\"card\" style=\"margin-top:1rem;\"><div class=\"stat-group\" style=\"margin-top:0;\">" + ($title | h) + "</div>"
      + ([ $hit[] | row ] | join(""))
      + (([ $r[] | select((.kind // "") == "principle") ]) as $pr
         | if ($pr | length) == 0 then ""
           else "<div class=\"stat-group\">General rules</div>" + ([ $pr[] | row ] | join("")) end)
      + "</div>"
    end;

def staleCountOf(sr):
  if (sr | type) != "object" then 0
  elif (sr | has("staleCount")) then (sr.staleCount // 0)
  elif (sr | has("amberCount")) then (sr.amberCount // 0)
  else 0 end;

def tunedBadge(val; dflt):
  if val != dflt then
    "<code>" + val + "</code> <span class=\"tuned-badge\">tuned</span>"
  else
    "<code>" + val + "</code>"
  end;

# v2.1 redesign: severity map + findings tally for the verdict hero.
# Severity per check, from the catalog ($bpCatalog: the report's own, or the
# embedded copy for older reports). A value-dependent check contributes its
# base severity here; bpSeverityOf below applies the value rule.
# The uncapped failed-action total (the table stops at five). A def, not a
# `+ X as $v | ...` binding: jq 1.8 binds `as` after the whole `a + b`, so that
# form silently changed meaning (and failed) between jq 1.7 and 1.8.
def faTotal: (.failedActionsTop5.total // .failedActionsTop5.count // 0);
def bpSevMap:
  $bpCatalog | map({key: .key, value: (if .severity == "value-dependent" then .baseSeverity else .severity end)}) | from_entries;
# Severity per check AND value, not per check alone. bpSevMap gives the base;
# this overrides it where the value carries the weight.
#
# storageRepositoryMaintenance earns crit only when the rollup says FAILING --
# a repository failing with no recent success, or one that never succeeded.
# "maintained 8 days ago" must not shout as loudly as an unauthenticated
# dashboard, or the crit bucket stops meaning anything.
#
# NOT_CONFIGURED is not a finding for it at all: a cluster with no repositories
# has nothing to maintain, which is why the row reads "Not applicable". Today
# bpIsOk omits NOT_CONFIGURED so it lands in the warn bucket, and the hero
# tally has been contradicting that row since v2.4. Escalating without fixing
# this would turn every snapshot-only cluster into a false CRITICAL. It cannot
# be a blanket rule, because BP_AUTH_STATUS="NOT_CONFIGURED" means an
# unauthenticated dashboard and must stay critical.
#
# It stays inside bpFindings.total, and so lands in the Passing tally: total is
# what the hero prints as "N best-practice checks", and dropping one would make
# that number disagree with the README and with bpSevMap. A check that does not
# apply is not a finding, which is the distinction that matters here.
#
# FAILING_INACTIVE is the same failures on repositories nothing has written to
# for a month -- typically a profile that was migrated away from. Maintenance
# reclaims space from deleted snapshots and compacts indexes, so where nothing
# is written nothing accumulates: cleanup, not an incident. It stays a finding
# (it is not OK), it just does not earn red. KDL.sh decides this, not the
# renderer, so the verdict and its severity cannot drift apart.
def bpSeverityOf($key; $v):
  if $key == "storageRepositoryMaintenance" then
    (if $v == "FAILING" then "crit"
     elif $v == "FAILING_INACTIVE" then "warn"
     # The DR ownership block and maintenance switched off in k10-features:
     # a warning, never a critical -- see the rollup in KDL.sh.
     elif ($v == "BLOCKED_DR_OWNERSHIP") or ($v == "DISABLED_BY_CONFIG") then "warn"
     elif $v == "NOT_CONFIGURED" then null
     else bpSevMap[$key] end)
  else bpSevMap[$key] end;

def bpIsOk(v):
  (["CONFIGURED","IN_USE","ENABLED","COMPLETE","OK","VALID","COMPLIANT"] | index(v|tostring)) != null or (v == true);
def bpFindings:
  (.bestPractices // {}) as $bp |
  reduce (bpSevMap | to_entries[]) as $e ({"total":0,"crit":0,"warn":0,"notAssessed":0};
    ($bp[$e.key]) as $v |
    if $v == null then .
    elif $v == "NOT_ASSESSED" then .total += 1 | .notAssessed += 1
    # N/A (no VM to protect, no VM restore point to judge) is not a finding: it stays in the
    # total and lands in Passing, like the repository check that does not apply, and the
    # terminal prints it [INFO], never [WARN].
    elif $v == "N/A" then .total += 1
    else .total += 1
      | (bpSeverityOf($e.key; $v)) as $sev
      | if bpIsOk($v) then .
        elif $sev == "crit" then .crit += 1
        elif $sev == "warn" then .warn += 1
        else . end
    end)
  | .pass = (.total - .crit - .warn - .notAssessed);

"<!DOCTYPE html>
<html lang=\"en\">
<head>
<meta charset=\"UTF-8\">
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">
<title>Kasten Discovery Lite Report</title>
<style>
* { box-sizing: border-box; }

/* ===== design tokens : dark (default) ===== */
:root, [data-theme=dark] {
  --brand:#00d15f; --brand-solid:#00b336; --brand-dim:#0c3a23;
  --bg:#0c100e; --surface:#141a17; --surface-2:#1b2420; --border:#29352e;
  --text:#e8efe9; --text-muted:#aab8b0;
  --ok-fg:#5dd697; --ok-bg:#10271b; --ok-bd:#235138;
  --warn-fg:#f5be4c; --warn-bg:#2f2408; --warn-bd:#6e521a;
  --crit-fg:#ff7a72; --crit-bg:#311311; --crit-bd:#73302c;
  --info-fg:#6cb6ff; --info-bg:#0e2334; --info-bd:#235a86;
  --r:10px; --shadow:0 1px 2px rgba(0,0,0,0.4);
  --mono:\"SFMono-Regular\",ui-monospace,Consolas,monospace;
}
[data-theme=light] {
  --brand:#00b14f; --brand-solid:#00a84b; --brand-dim:#e3f6ea;
  --bg:#eef2f1; --surface:#ffffff; --surface-2:#f3f7f5; --border:#dbe3de;
  --text:#15201a; --text-muted:#566860;
  --ok-fg:#0a7a3d; --ok-bg:#e7f7ee; --ok-bd:#9fdcb8;
  --warn-fg:#8a5d00; --warn-bg:#fdf3df; --warn-bd:#e7c879;
  --crit-fg:#c0271f; --crit-bg:#fdeceb; --crit-bd:#f3b4af;
  --info-fg:#1763a8; --info-bg:#e9f2fb; --info-bd:#a9cdee;
  --shadow:0 1px 2px rgba(0,0,0,0.08);
}

body {
  font-family:-apple-system,BlinkMacSystemFont,\"Segoe UI\",Roboto,\"Helvetica Neue\",Arial,sans-serif;
  background:var(--bg); color:var(--text); margin:0; line-height:1.5; font-size:0.9rem;
  font-variant-numeric:tabular-nums;
}
svg.ico { width:1em; height:1em; flex:none; stroke:currentColor; fill:none; stroke-width:1.8; stroke-linecap:round; stroke-linejoin:round; }
code { font-family:var(--mono); background:var(--surface-2); padding:0.1rem 0.35rem; border-radius:4px; font-size:0.85em; color:var(--text); }

/* ===== layout : sidebar + content ===== */
.layout { display:grid; grid-template-columns:270px 1fr; min-height:100vh; }
.sidebar { position:sticky; top:0; align-self:start; height:100vh; overflow-y:auto; background:var(--surface); border-right:1px solid var(--border); padding:1rem 0.75rem; }
.brand { display:flex; align-items:center; gap:0.75rem; padding:0 0.5rem 1rem; }
.brand .logo { width:32px; height:32px; border-radius:9px; flex:none; color:#04130b; background:linear-gradient(135deg,var(--brand),var(--brand-solid)); display:grid; place-items:center; }
.brand .name { font-weight:700; font-size:0.8rem; }
.brand .ver { font-size:0.68rem; color:var(--text-muted); }
.nav-label { font-size:0.68rem; text-transform:uppercase; letter-spacing:0.08em; color:var(--text-muted); padding:0.9rem 0.75rem 0.25rem; }
.nav a { display:flex; align-items:center; gap:0.5rem; padding:0.4rem 0.75rem; border-radius:8px; color:var(--text-muted); text-decoration:none; font-size:0.8rem; border-left:3px solid transparent; }
.nav a:hover { background:var(--surface-2); color:var(--text); }
.nav a.active { background:var(--brand-dim); color:var(--text); border-left-color:var(--brand); }
.nav a .label { flex:1; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.nav a.active .ico { color:var(--brand); }
.pill { font-size:0.68rem; font-weight:700; padding:0.05rem 0.42rem; border-radius:999px; min-width:20px; text-align:center; }
.pill.crit { background:var(--crit-bg); color:var(--crit-fg); border:1px solid var(--crit-bd); }
.pill.warn { background:var(--warn-bg); color:var(--warn-fg); border:1px solid var(--warn-bd); }

.content { padding:2rem 2.5rem 4rem; max-width:1180px; }
.topbar { display:flex; align-items:flex-start; justify-content:space-between; gap:1rem; margin-bottom:1.5rem; }
h1 { font-size:1.55rem; margin:0 0 0.25rem; letter-spacing:-0.01em; color:var(--text); display:flex; align-items:center; gap:0.5rem; }
.subtitle { color:var(--text-muted); font-size:0.8rem; margin-bottom:1.5rem; }
.controls { display:flex; gap:0.5rem; flex:none; }
.btn { cursor:pointer; font:inherit; font-size:0.8rem; display:inline-flex; align-items:center; gap:0.35rem; background:var(--surface); color:var(--text); border:1px solid var(--border); border-radius:8px; padding:0.4rem 0.65rem; }
.btn:hover { background:var(--surface-2); }
.btn[aria-pressed=true] { border-color:var(--brand); color:var(--brand); }

h2 { font-size:1.12rem; margin:2rem 0 1rem; padding-bottom:0.5rem; border-bottom:1px solid var(--border); scroll-margin-top:1rem; display:flex; align-items:center; gap:0.5rem; color:var(--text); }
h2 .ico { color:var(--text-muted); }
h3 { font-size:1rem; margin:1.5rem 0 0.5rem; color:var(--text-muted); }
.section-description { color:var(--text-muted); font-size:0.85rem; margin:-0.4rem 0 1rem; }

/* ===== badges (new + legacy names) ===== */
.new-badge, .tuned-badge { background:var(--brand-dim); color:var(--brand); font-size:0.65rem; padding:0.15rem 0.45rem; border-radius:6px; margin-left:0.5rem; font-weight:600; letter-spacing:0.3px; }
/* a header that explains itself on hover (native title tooltip) */
.hint { text-decoration:underline dotted; text-underline-offset:3px; cursor:help; }
.badge { display:inline-flex; align-items:center; gap:0.3rem; padding:0.16rem 0.55rem; border-radius:999px; font-size:0.74rem; font-weight:600; white-space:nowrap; border:1px solid; }
.badge.ok, .ok { background:var(--ok-bg); color:var(--ok-fg); border-color:var(--ok-bd); }
.badge.warn, .warn { background:var(--warn-bg); color:var(--warn-fg); border-color:var(--warn-bd); }
.badge.error, .error, .badge.crit, .crit { background:var(--crit-bg); color:var(--crit-fg); border-color:var(--crit-bd); }
.badge.info, .info { background:var(--info-bg); color:var(--info-fg); border-color:var(--info-bd); }

/* ===== cards : neutral surface, color = meaning only ===== */
.grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(150px,1fr)); gap:0.85rem; margin-bottom:2rem; }
.grid-2 { display:grid; grid-template-columns:repeat(auto-fit,minmax(300px,1fr)); gap:1rem; margin-bottom:1.5rem; }
.grid-3, .config-grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(250px,1fr)); gap:1rem; margin-bottom:1.5rem; }
.card { background:var(--surface); border:1px solid var(--border); border-radius:var(--r); padding:1rem 1.1rem; box-shadow:var(--shadow); }
.card strong { font-size:0.72rem; color:var(--text-muted); text-transform:uppercase; letter-spacing:0.05em; }
.card-value { font-size:1.6rem; font-weight:700; color:var(--text); display:block; margin-top:0.3rem; }
.health-card, .license-card, .coverage-card, .dr-card, .bp-card, .mc-card, .warning-card, .new-feature, .vm-card, .config-card, .security-card, .rbac-card, .ransomware-card { background:var(--surface); border-color:var(--border); }

/* ===== grade ===== */
.grade-display { display:inline-block; font-size:2.6rem; font-weight:800; padding:0.8rem 1.4rem; border-radius:14px; margin:0.5rem 1rem 0.5rem 0; vertical-align:middle; line-height:1; }
.grade-a, .grade-b { background:var(--ok-bg); color:var(--ok-fg); border:2px solid var(--ok-bd); }
.grade-c { background:var(--warn-bg); color:var(--warn-fg); border:2px solid var(--warn-bd); }
.grade-d, .grade-f { background:var(--crit-bg); color:var(--crit-fg); border:2px solid var(--crit-bd); }

/* ===== pillar rows ===== */
.pillar-row { display:grid; grid-template-columns:90px 1fr 90px 1fr; gap:0.75rem; align-items:center; padding:0.5rem 0.75rem; border-bottom:1px solid var(--border); }
.pillar-row:last-child { border-bottom:none; }
.pillar-score { font-weight:700; color:var(--text); }
.pillar-evidence { color:var(--text-muted); font-size:0.9rem; }
.pillar-ok { color:var(--ok-fg); font-weight:700; }
.pillar-partial { color:var(--warn-fg); font-weight:700; }
.pillar-fail { color:var(--crit-fg); font-weight:700; }
.biggest-gap { margin-top:1rem; padding:0.8rem 1rem; background:var(--warn-bg); border-left:4px solid var(--warn-fg); border-radius:6px; font-size:0.95rem; color:var(--text); }

/* ===== boxes ===== */
.info-box { background:var(--info-bg); border-left:4px solid var(--info-fg); border-radius:8px; padding:1rem; margin:1rem 0; }
.warning-box { background:var(--warn-bg); border-left:4px solid var(--warn-fg); border-radius:8px; padding:1rem; margin:1rem 0; }
.error-box { background:var(--crit-bg); border-left:4px solid var(--crit-fg); border-radius:8px; padding:1rem; margin:1rem 0; }
.success-box { background:var(--ok-bg); border-left:4px solid var(--ok-fg); border-radius:8px; padding:1rem; margin:1rem 0; }

/* ===== stat rows ===== */
.stat-row { display:flex; justify-content:space-between; margin:0.5rem 0; padding:0.5rem 0; border-bottom:1px solid var(--border); }
.stat-row:last-child { border-bottom:none; }
.stat-label { color:var(--text-muted); font-size:0.9rem; }
.stat-value { font-weight:600; color:var(--text); }
/* A card that mixes a breakdown with cross-cutting counts reads as one flat
   list, and a reader then tries to add 161 into a total of 162. stat-total
   marks the denominator, stat-group captions each block and says whether it
   sums. */
.stat-total { border-bottom:2px solid var(--border); }
.stat-total .stat-label { color:var(--text); font-weight:600; font-size:0.95rem; }
.stat-group { margin:0.9rem 0 0.1rem; font-size:0.7rem; letter-spacing:0.07em; text-transform:uppercase; color:var(--text-muted); opacity:0.8; }
/* A breakdown of the row above it, as the terminal indents it. The parts sum
   to that row, so they hang off it on a rule and an informational part has
   no badge: the badges in a card are then the only counts a reader adds. */
.stat-branch { border-bottom:1px solid var(--border); }
.stat-branch > .stat-row { border-bottom:none; margin-bottom:0; padding-bottom:0.2rem; }
.stat-parts { margin:0 0 0.55rem 0.3rem; padding-left:0.85rem; border-left:2px solid var(--border); }
.stat-row.stat-part { margin:0; padding:0.22rem 0; border-bottom:none; }
.stat-part .stat-label { font-size:0.82rem; }
.stat-part .stat-value { font-weight:500; font-size:0.85rem; color:var(--text-muted); }
.progress-bar { background:var(--border); border-radius:8px; height:8px; overflow:hidden; margin-top:0.5rem; }
.progress-fill { background:linear-gradient(90deg,var(--brand),var(--brand-solid)); height:100%; }

/* ===== tables (compact) ===== */
table { width:100%; border-collapse:collapse; margin-top:0.5rem; font-size:0.82rem; background:var(--surface); border:1px solid var(--border); border-radius:var(--r); overflow:hidden; }
th, td { padding:0.5rem 0.7rem; text-align:left; border-bottom:1px solid var(--border); }
th { background:var(--surface-2); font-weight:600; color:var(--text-muted); text-transform:uppercase; font-size:0.68rem; letter-spacing:0.05em; }
tr:last-child td { border-bottom:none; }
tbody tr:hover { background:var(--surface-2); }
.bp-table { width:100%; border-collapse:collapse; }
.bp-table th { background:var(--surface-2); text-align:left; font-size:0.68rem; }
.bp-table td { padding:0.5rem 0.7rem; }
.bp-table .sev-critical { font-weight:700; color:var(--crit-fg); }
.bp-table .sev-warning { font-weight:600; color:var(--warn-fg); }
.bp-table .sev-optional { font-weight:500; color:var(--info-fg); }
.dedup-highlight { color:var(--info-fg); font-weight:600; }

/* ===== verdict hero ===== */
.verdict { display:grid; grid-template-columns:auto 1fr; gap:1.5rem; align-items:center; background:var(--surface); border:1px solid var(--border); border-radius:var(--r); padding:1.5rem; margin-bottom:1rem; box-shadow:var(--shadow); }
.grade { font-size:2.6rem; font-weight:800; line-height:1; width:104px; height:104px; border-radius:14px; display:grid; place-items:center; }
.verdict .head strong { color:var(--text); }
.verdict .sub { color:var(--text-muted); font-size:0.8rem; margin-top:0.15rem; }
.findings { display:flex; gap:1.5rem; margin-top:1rem; flex-wrap:wrap; }
.finding { display:flex; align-items:baseline; gap:0.4rem; }
.finding .n { font-size:1.5rem; font-weight:700; }
.finding.crit .n { color:var(--crit-fg); }
.finding.warn .n { color:var(--warn-fg); }
.finding.ok .n { color:var(--ok-fg); }
.finding .l { font-size:0.8rem; color:var(--text-muted); }

/* ===== worklist (findings, no commands) ===== */
.worklist { border:1px solid var(--border); border-radius:var(--r); background:var(--surface); box-shadow:var(--shadow); margin-bottom:1rem; overflow:hidden; }
.worklist .wl-head { padding:0.7rem 1rem; font-size:0.8rem; color:var(--text-muted); background:var(--surface-2); border-bottom:1px solid var(--border); display:flex; align-items:center; gap:0.5rem; }
details.wl-item { border-bottom:1px solid var(--border); }
details.wl-item:last-child { border-bottom:none; }
details.wl-item > summary { list-style:none; cursor:pointer; padding:0.7rem 1rem; display:flex; align-items:center; gap:0.6rem; }
details.wl-item > summary::-webkit-details-marker { display:none; }
.wl-title { font-weight:600; }
.wl-count { margin-left:auto; font-size:0.68rem; color:var(--text-muted); }
.wl-body { padding:0 1rem 1rem 1.6rem; font-size:0.8rem; color:var(--text-muted); }

/* ===== KPI grid ===== */
.kpi-grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(140px,1fr)); gap:0.75rem; }
.kpi { background:var(--surface); border:1px solid var(--border); border-radius:var(--r); padding:1rem; box-shadow:var(--shadow); }
.kpi .k { font-size:0.68rem; text-transform:uppercase; letter-spacing:0.05em; color:var(--text-muted); }
.kpi .v { font-size:1.6rem; font-weight:700; margin-top:0.5rem; color:var(--text); }
.kpi .v small { font-size:0.8rem; color:var(--text-muted); font-weight:500; }
.kpi.flag-warn { border-left:3px solid var(--warn-fg); }
.kpi.flag-crit { border-left:3px solid var(--crit-fg); }

.footer { margin-top:3rem; padding-top:1.5rem; border-top:1px solid var(--border); color:var(--text-muted); font-size:0.8rem; text-align:center; }

/* ===== print : no sidebar, full width, light ===== */
@media print {
  .sidebar, .controls { display:none; }
  .layout { display:block; }
  .content { max-width:none; padding:0; }
  body { background:#ffffff; color:#000000; }
  :root { --bg:#ffffff; --surface:#ffffff; --surface-2:#f4f6f5; --border:#cccccc; --text:#000000; --text-muted:#333333; --brand-dim:#e3f6ea; --ok-fg:#0a7a3d; --ok-bg:#e7f7ee; --ok-bd:#9fdcb8; --warn-fg:#8a5d00; --warn-bg:#fdf3df; --warn-bd:#e7c879; --crit-fg:#c0271f; --crit-bg:#fdeceb; --crit-bd:#f3b4af; --info-fg:#1763a8; --info-bg:#e9f2fb; --info-bd:#a9cdee; }
  .card, table, .verdict, .worklist, .kpi { box-shadow:none; break-inside:avoid; page-break-inside:avoid; }
  h2 { page-break-after:avoid; break-after:avoid; }
  thead { display:table-header-group; }
  tr { page-break-inside:avoid; break-inside:avoid; }
  .badge { border:1px solid #888; -webkit-print-color-adjust:exact; print-color-adjust:exact; }
  /* A paginated print would silently drop rows from the deliverable.
     !important because the .tbl-hide-p rule that hides them is declared
     LATER in this stylesheet at the same specificity (0,1,2) -- a media
     query adds none -- so without it the later declaration won and printing
     still dropped every row past page 1 of a 162-row table, under a
     changelog entry saying printing is never paginated. */
  tbody tr.tbl-hide-p, tbody tr.tbl-hide-c { display:table-row !important; }
  /* The category filter never drops rows from a printout; the chip stays and
     says so, so the page names the filter that was on screen. */
  .cat-chip button { display:none; }
  .cat-print { display:inline; }
  .tbl-tools, .tbl-pager { display:none; }
}
@media (max-width:820px) {
  .layout { grid-template-columns:1fr; }
  .sidebar { position:static; height:auto; border-right:none; border-bottom:1px solid var(--border); }
  .grid, .grid-2, .grid-3, .config-grid, .kpi-grid { grid-template-columns:1fr; }
}

/* ===== v2.1 interactivity components ===== */
body.dense th, body.dense td { padding:0.3rem 0.5rem; }
th[data-sortable] { cursor:pointer; user-select:none; }
.tbl-tools { display:flex; align-items:center; gap:0.5rem; margin:0.75rem 0 0.25rem; }
.tbl-filter { flex:1; max-width:280px; background:var(--surface); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:0.35rem 0.6rem; font:inherit; font-size:0.8rem; }
.tbl-filter:focus { outline:none; border-color:var(--brand); }
.tbl-hint { font-size:0.68rem; color:var(--text-muted); }
/* Three things hide rows: the filter box, the issues-only toggle, and
   pagination. They have to COMPOSE -- the filter used to set style.display
   directly, which pagination would then stomp (and vice versa), so both now
   use classes and only-issues stays pure CSS. */
tbody tr.tbl-hide-f, tbody tr.tbl-hide-p, tbody tr.tbl-hide-c { display:none; }
/* A third class, for the category filter a click on a summary row sets
   (issue #56): it composes with the search box (tbl-hide-f), issues-only and
   pagination (tbl-hide-p) because each owns its own class. */
.stat-click { cursor:pointer; border-radius:6px; }
.stat-click:hover, .stat-click:focus-visible { background:var(--brand-dim); outline:none; }
.stat-click.cat-active { background:var(--brand-dim); box-shadow:inset 3px 0 0 var(--brand); }
.cat-bar { margin:0.5rem 0 0.25rem; }
.cat-chip { display:inline-flex; align-items:center; gap:0.4rem; background:var(--brand-dim); border:1px solid var(--brand); color:var(--text); border-radius:999px; padding:0.15rem 0.3rem 0.15rem 0.7rem; font-size:0.78rem; }
.cat-chip button { background:transparent; border:none; color:inherit; cursor:pointer; font:inherit; line-height:1; padding:0 0.3rem; }
.cat-print { display:none; }
.tbl-pager { display:flex; align-items:center; gap:0.4rem; margin-left:auto; font-size:0.75rem; color:var(--text-muted); }
.tbl-page-btn { background:var(--surface); border:1px solid var(--border); color:var(--text); border-radius:6px; padding:0.2rem 0.5rem; font:inherit; font-size:0.75rem; cursor:pointer; }
.tbl-page-btn:hover:not(:disabled) { border-color:var(--brand); }
.tbl-page-btn:disabled { opacity:0.4; cursor:default; }
.tbl-page-size { background:var(--surface); border:1px solid var(--border); color:var(--text); border-radius:6px; padding:0.2rem 0.3rem; font:inherit; font-size:0.75rem; }
.copy { cursor:pointer; border:1px solid var(--border); background:var(--surface); color:var(--text-muted); border-radius:6px; padding:0.02rem 0.35rem; font-size:0.7rem; font-family:var(--mono); margin-left:0.4rem; }
.copy:hover { color:var(--brand); border-color:var(--brand); }
details.wl-item > summary .chev { color:var(--text-muted); display:inline-block; transition:transform 0.15s; }
details.wl-item[open] > summary .chev { transform:rotate(90deg); }
.palette-scrim { position:fixed; inset:0; background:rgba(0,0,0,0.55); display:none; z-index:50; }
.palette-scrim.open { display:block; }
.palette { position:fixed; z-index:51; top:14vh; left:50%; transform:translateX(-50%); width:min(560px,92vw); background:var(--surface); border:1px solid var(--border); border-radius:12px; box-shadow:0 20px 60px rgba(0,0,0,0.5); overflow:hidden; display:none; }
.palette.open { display:block; }
.palette input { width:100%; border:none; border-bottom:1px solid var(--border); background:transparent; color:var(--text); font:inherit; font-size:1rem; padding:0.9rem 1rem; }
.palette input:focus { outline:none; }
.palette .results { max-height:52vh; overflow-y:auto; }
.palette .res { display:flex; align-items:center; gap:0.6rem; padding:0.5rem 1rem; cursor:pointer; font-size:0.8rem; }
.palette .res .rt { margin-left:auto; font-size:0.68rem; text-transform:uppercase; color:var(--text-muted); border:1px solid var(--border); border-radius:5px; padding:0.03rem 0.35rem; }
.palette .res.sel, .palette .res:hover { background:var(--brand-dim); }
.palette .empty { padding:1rem; color:var(--text-muted); font-size:0.8rem; }
.toast { position:fixed; bottom:1.2rem; left:50%; transform:translateX(-50%); background:var(--surface); border:1px solid var(--brand); color:var(--text); border-radius:8px; padding:0.5rem 0.9rem; font-size:0.8rem; box-shadow:var(--shadow); opacity:0; transition:opacity 0.2s; z-index:60; pointer-events:none; }
.toast.show { opacity:1; }
body.only-issues tbody tr:not(.has-issue) { display:none; }
.worklist .wl-head { font-weight:600; }
</style>
</head>
<body>
<div class=\"layout\">

<aside class=\"sidebar\">
  <div class=\"brand\">
    <div class=\"logo\">K</div>
    <div>
      <div class=\"name\">Kasten Discovery Lite</div>
      <div class=\"ver\">" + (if .kdlVersion then "v" + .kdlVersion + " " else "" end) + .platform + (if .cluster.kubernetesVersion then " &middot; K8s " + .cluster.kubernetesVersion else "" end) + "</div>
    </div>
  </div>
  <button class=\"btn\" id=\"paletteOpen\" style=\"width:100%;justify-content:flex-start;margin-bottom:0.5rem\">Search / jump (Ctrl-K)</button>
  <nav class=\"nav\" id=\"nav\"></nav>
</aside>

<main class=\"content\">

<div class=\"topbar\">
  <div>
    <h1>Kasten Discovery Lite Report</h1>
    <div class=\"subtitle\">Generated: " + (genstamp | strftime("%Y-%m-%d %H:%M:%S UTC")) + " | Platform: " + .platform + " | Version: " + .kastenVersion + (if .kdlVersion then " | KDL: v" + .kdlVersion else "" end) + (if .k10Configuration.source then " | Config Source: " + .k10Configuration.source else "" end) + (if .anonymized.enabled == true then " | ANONYMIZED" else "" end) + "</div>
  </div>
  <div class=\"controls\">
    <button class=\"btn\" id=\"issuesToggle\" aria-pressed=\"false\">Only issues</button>
    <button class=\"btn\" id=\"densityToggle\" aria-pressed=\"false\">Compact</button>
    <button class=\"btn\" id=\"themeToggle\">Light</button>
  </div>
</div>
" + ((.rbacLimited // {"any":false,"denied":[]}) as $rbacLimited |
    if ($rbacLimited.any // false) then
      "<div class=\"info-box\">ℹ <strong>KDL ran with reduced RBAC permissions.</strong> One or more cluster-scoped reads were denied, so the affected sections of this report could not be assessed &mdash; they are shown as <strong>empty or \"Not assessed (RBAC)\"</strong>, which is <em>not</em> the same as a genuine zero. Grant the permissions in <code>kdl-rbac.yaml</code> (Part A) for a complete report.<br><strong>Denied reads:</strong> " +
      ([$rbacLimited.denied[]? | "<code>" + (. | tostring | h) + "</code>"] | join(", ")) +
      "</div>"
    else "" end) +
((.kastenCompatibility.schemaDrift // null) as $sd |
    if $sd == null then ""
    else
      "<div class=\"" + (if $sd.status == "DRIFT" then "warning-box" else "info-box" end) + "\">"
      + (if $sd.status == "DRIFT" then "⚠ " else "ℹ " end)
      + "<strong>Kasten schema check.</strong> " + (($sd.summary // $sd.status // "NOT_ASSESSED") | tostring | h)
      + (if (($sd.typeMismatch // []) | length) > 0 then
           "<br><strong>Fields served with another type than KDL reads:</strong> "
           + ([ $sd.typeMismatch[] | "<code>" + ((.field // "?") | tostring | h) + "</code> (expected "
               + ((.expected // "?") | tostring | h) + ", served " + ((.served // "?") | tostring | h) + ")" ] | join(", "))
         else "" end)
      + "</div>"
    end) +
(if .ransomwareReadiness then
"<div class=\"verdict\">
  <div class=\"grade grade-" + (.ransomwareReadiness.grade // "na" | ascii_downcase) + "\">" + (.ransomwareReadiness.grade // "?") + "</div>
  <div>
    <div class=\"head\">Ransomware readiness: <strong>Grade " + (.ransomwareReadiness.grade // "?") + "</strong>. Critical best-practice checks failing: " + (bpFindings.crit | tostring) + ".</div>
    <div class=\"sub\">" + (bpFindings.total | tostring) + " best-practice checks | weighted ransomware score " + (.ransomwareReadiness.score // 0 | tostring) + "/" + (.ransomwareReadiness.maxScore // 100 | tostring) + "</div>
    <div class=\"findings\">
      <div class=\"finding crit\"><span class=\"n\">" + (bpFindings.crit | tostring) + "</span><span class=\"l\">Critical</span></div>
      <div class=\"finding warn\"><span class=\"n\">" + (bpFindings.warn | tostring) + "</span><span class=\"l\">Warnings</span></div>
      <div class=\"finding ok\"><span class=\"n\">" + (bpFindings.pass | tostring) + "</span><span class=\"l\">Passing</span></div>
    </div>
  </div>
</div>"
else "" end) + "

<div class=\"worklist\" id=\"worklist\" style=\"display:none\"></div>

<div class=\"grid\">"
+ card("Profiles"; (.profiles.count | tostring))
+ card("Policies"; (.policies.count | tostring))
+ card("Total Pods"; (if .health.pods.total then (.health.pods.total | tostring) else "N/A" end))
+ card("RestorePoints"; (if .health.backups.restorePoints then (.health.backups.restorePoints | tostring) else "N/A" end))
+ (if .virtualization and .virtualization.totalVMs > 0 then card("Virtual Machines"; (.virtualization.totalVMs | tostring)) else "" end)
+ "</div>

<!-- Best Practices Compliance -->
<h2>\uD83D\uDCCB Best Practices Compliance<span class=\"new-badge\">v1.8</span></h2>"
+ (if .bestPractices then
    "<table class=\"bp-table\">
    <thead><tr><th>Check</th><th>Severity</th><th>Status</th><th>Details</th></tr></thead>
    <tbody>
      <tr>
        <td><strong>Disaster Recovery</strong></td>
        <td class=\"sev-critical\">Critical</td>
        <td>" + severityBadge("critical"; .bestPractices.disasterRecovery) + "</td>
        <td>" + badge(.bestPractices.disasterRecovery) + (if .disasterRecovery.enabled then " " + (.disasterRecovery.mode | h) else "" end) + "</td>
      </tr>
      <tr>
        <td><strong>Authentication</strong></td>
        <td class=\"sev-critical\">Critical</td>
        <td>" + severityBadge("critical"; (.bestPractices.authentication // "N/A")) + "</td>
        <td>" + badge(.bestPractices.authentication // "N/A") + 
          (if .k10Configuration.security.authentication.method and .k10Configuration.security.authentication.method != "None" and .k10Configuration.security.authentication.method != "none" then 
            " " + .k10Configuration.security.authentication.method 
          else "" end) + "</td>
      </tr>
      <tr>
        <td><strong>Immutability</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.immutability) + "</td>
        <td>" + badge(.bestPractices.immutability) + (if .immutabilityDays > 0 then " (" + (.immutabilityDays | tostring) + " days)" else "" end) + "</td>
      </tr>
      <tr>
        <td><strong>KMS Encryption</strong></td>
        <td class=\"sev-optional\">Info</td>
        <td>" + severityBadge("optional"; (.bestPractices.encryption // "N/A")) + "</td>
        <td>" + badge(.bestPractices.encryption // "N/A") + 
          (if .k10Configuration.security.encryption.provider and .k10Configuration.security.encryption.provider != "None" and .k10Configuration.security.encryption.provider != "none" then 
            " " + .k10Configuration.security.encryption.provider 
          else "" end) + "</td>
      </tr>
      <tr>
        <td><strong>Namespace Protection</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; (.bestPractices.namespaceProtection // "N/A")) + "</td>
        <td>" + badge(.bestPractices.namespaceProtection // "N/A") +
          (if (.bestPractices.namespaceProtection // "N/A") != "NOT_ASSESSED" and .coverage.unprotectedNamespaces.count > 0 then
            (if bdNotAssessed then
              " (" + (.coverage.unprotectedNamespaces.count | tostring) + " total, actionable not assessed)"
            elif (.coverage.unprotectedBreakdown // null) != null then
              " (" + (.coverage.unprotectedBreakdown.actionable // 0 | tostring) + " actionable / " + (.coverage.unprotectedNamespaces.count | tostring) + " total)"
            else
              " (" + (.coverage.unprotectedNamespaces.count | tostring) + " gaps)"
            end)
          else "" end) + "</td>
      </tr>" +
      (if .bestPractices.vmProtection and .bestPractices.vmProtection != "N/A" then
      "
      <tr>
        <td><strong>VM Protection</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.vmProtection) + "</td>
        <td>" + badge(.bestPractices.vmProtection) + 
          (if .virtualization.totalVMs > 0 then " (" + (.virtualization.protection.protectedVMs | tostring) + "/" + (.virtualization.totalVMs | tostring) + " VMs)" else "" end) + "</td>
      </tr>"
      else "" end) +
      (if (.bestPractices.vmSnapshotConsistency // "N/A") != "N/A" then
      "
      <tr>
        <td><strong>VM Snapshot Consistency</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.vmSnapshotConsistency) + "</td>
        <td>" + badge(.bestPractices.vmSnapshotConsistency) +
          (if (.virtualization.vmRestorePointConsistency.crashConsistent // 0) > 0
           then " (" + ((.virtualization.vmRestorePointConsistency.crashConsistent) | tostring) + " crash-consistent VM restore point(s) - guest was not quiesced)"
           else "" end) + "</td>
      </tr>"
      else "" end) +
      "
      <tr>
        <td><strong>Resource Limits</strong></td>
        <td class=\"sev-optional\">Info</td>
        <td>" + severityBadge("optional"; (.bestPractices.resourceLimits // "N/A")) + "</td>
        <td>" + (if (.bestPractices.resourceLimits // "N/A") == "CONFIGURED" then badge("CONFIGURED") else "<span class=\"badge info\">ℹ " + (.bestPractices.resourceLimits // "N/A") + "</span>" end) + "</td>
      </tr>
      <tr>
        <td><strong>Policy Presets</strong></td>
        <td class=\"sev-optional\">Optional</td>
        <td>" + severityBadge("optional"; (.bestPractices.policyPresets // "N/A")) + "</td>
        <td>" + badge(.bestPractices.policyPresets // "N/A") + "</td>
      </tr>
      <tr>
        <td><strong>Monitoring</strong></td>
        <td class=\"sev-optional\">Optional</td>
        <td>" + severityBadge("optional"; (.bestPractices.monitoring // "N/A")) + "</td>
        <td>" + badge(.bestPractices.monitoring // "N/A") + (.monitoring.prometheusRemoteWrite.enabled | if . == true then " (Remote Write enabled)" elif . == false then " (Remote Write not configured)" else " (Remote Write not assessed)" end) + "</td>
      </tr>
      <tr>
        <td><strong>Audit Logging</strong></td>
        <td class=\"sev-optional\">Optional</td>
        <td>" + severityBadge("optional"; (.bestPractices.auditLogging // "N/A")) + "</td>
        <td>" + badge(.bestPractices.auditLogging // "N/A") + "</td>
      </tr>" +
      (if .bestPractices.snapshotRetentionHigh then
      "
      <tr>
        <td><strong>Snapshot Retention (high)</strong></td>
        <td class=\"sev-optional\">Info</td>
        <td>" + severityBadge("optional"; .bestPractices.snapshotRetentionHigh) + "</td>
        <td>" + badge(.bestPractices.snapshotRetentionHigh) +
          (if (.retentionAnalysis.snapshotRetentionHigh.count // 0) > 0 then
            " (" + (.retentionAnalysis.snapshotRetentionHigh.count | tostring) + " policy/policies with snapshot retention >7)"
          else "" end) + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.snapshotRetentionZero then
      "
      <tr>
        <td><strong>Fast Local Recovery</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.snapshotRetentionZero) + "</td>
        <td>" + badge(.bestPractices.snapshotRetentionZero) +
          (if (.retentionAnalysis.snapshotRetentionZero.count // 0) > 0 then
            " (" + (.retentionAnalysis.snapshotRetentionZero.count | tostring) + " policy/policies with zero snapshot retention)"
          else "" end) + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.exportRetentionExplicit then
      "
      <tr>
        <td><strong>Export Retention</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.exportRetentionExplicit) + "</td>
        <td>" + badge(.bestPractices.exportRetentionExplicit) +
          (if (.retentionAnalysis.exportWithoutExplicitRetention.count // 0) > 0 then
            " (" + (.retentionAnalysis.exportWithoutExplicitRetention.count | tostring) + " policy/policies with implicit export retention)"
          else "" end) + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.clusterScopedResources then
      "
      <tr>
        <td><strong>Cluster-scoped Resources</strong></td>
        <td class=\"sev-optional\">Optional</td>
        <td>" + severityBadge("optional"; .bestPractices.clusterScopedResources) + "</td>
        <td>" + badge(.bestPractices.clusterScopedResources) + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.policiesWithoutExport then
      "
      <tr>
        <td><strong>Export Coverage</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.policiesWithoutExport) + "</td>
        <td>" + badge(.bestPractices.policiesWithoutExport) +
          (if (.policiesWithoutExport.count // 0) > 0 then
            " (" + (.policiesWithoutExport.count | tostring) + " snapshot-only policy/policies)"
          else "" end) + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.k10InfraVolumeAccessMode then
      "
      <tr>
        <td><strong>K10 Infrastructure Volumes</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.k10InfraVolumeAccessMode) + "</td>
        <td>" + badge(.bestPractices.k10InfraVolumeAccessMode) +
          (if ((.k10InfraVolumes.readWriteManyCount // 0) + (.k10InfraVolumes.sharedFilesystemCount // 0)) > 0 then
            " (" + ((.k10InfraVolumes.readWriteManyCount // 0) | tostring) + " RWX, "
                 + ((.k10InfraVolumes.sharedFilesystemCount // 0) | tostring) + " on shared filesystem)"
          else "" end) + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.storageRepositoryMaintenance then
      (.bestPractices.storageRepositoryMaintenance) as $srVal
      | (bpSeverityOf("storageRepositoryMaintenance"; $srVal)) as $srSev
      | "
      <tr>
        <td><strong>Storage Repository Maintenance</strong></td>
        <td class=\"" + (if $srSev == "crit" then "sev-critical" elif $srSev == "warn" then "sev-warning" else "sev-optional" end) + "\">" +
          (if $srSev == "crit" then "Critical" elif $srSev == "warn" then "Warning" else "Not applicable" end) + "</td>
        <td>" + (if $srSev == "crit" then severityBadge("critical"; $srVal)
                 elif $srSev == "warn" then severityBadge("warning"; $srVal)
                 else severityBadge("optional"; "NOT_USED") end) + "</td>
        <td>" + (if ((.storageRepositories.verdictGloss // null) | type) == "string" then
                   # The line KDL.sh published for this verdict -- the gloss, the
                   # detail in brackets and the sentences under it -- printed
                   # verbatim, so the terminal and the HTML cannot word it
                   # differently. They did: on a live cluster the same FAILING
                   # verdict carried a gloss and one piece of advice in the
                   # terminal, and no gloss and another here. The derivation
                   # after the else is kept for reports that predate it.
                   # NOT_CONFIGURED keeps a neutral badge: badge() paints that
                   # token red, and absence is not a gap the reader should close.
                   (if $srVal == "NOT_CONFIGURED" then "<span class=\"badge info\">\u2139 NOT CONFIGURED</span>" else badge($srVal) end)
                   + (if .storageRepositories.verdictGloss != ""
                      then " \u2014 " + (.storageRepositories.verdictGloss | h) else "" end)
                   + (((.storageRepositories.verdictDetail // "") | tostring) as $vd
                      | if $vd != "" then " (" + ($vd | h) + ")" else "" end)
                   + ([ .storageRepositories.verdictNotes[]? | select(type == "string" and . != "")
                        | "<br>" + (. | h) ] | join(""))
                 else
                 (if $srVal == "NOT_CONFIGURED" then
                   # Absence stated plainly, not as a configuration gap the
                   # reader should close. The export-policy count is context,
                   # never a verdict: export can be enabled on a policy today
                   # and disabled tomorrow, and a failed export may or may not
                   # have created a repository depending on where it failed, so
                   # policies and repositories cannot be reconciled reliably.
                   "<span class=\"badge info\">No storage repositories \u2014 exports and imports not in use</span>"
                   + (((.policies.withExport // 0)) as $wx
                      | if $wx > 0 then " (" + ($wx | tostring) + " policy/policies define an export action)"
                        else " (no policy defines an export action)" end)
                 else badge($srVal) end) +
          (if (staleCountOf(.storageRepositories) + (.storageRepositories.failingCount // 0) + (.storageRepositories.failingStaleCount // 0) + (.storageRepositories.overdueCount // 0) + ((.storageRepositories.neverRanCount) // 0) + (.storageRepositories.disabledCount // 0) + (.storageRepositories.idleStrandedCount // 0)) > 0 then
            " (" +
            ([
              (if (.storageRepositories.failingStaleCount // 0) > 0 then ((.storageRepositories.failingStaleCount) | tostring) + " failing and stale" else empty end),
              (if (.storageRepositories.failingCount // 0) > 0 then ((.storageRepositories.failingCount) | tostring) + " failing" else empty end),
              (if staleCountOf(.storageRepositories) > 0 then (staleCountOf(.storageRepositories) | tostring) + " stale" else empty end),
              (if (.storageRepositories.overdueCount // 0) > 0 then ((.storageRepositories.overdueCount) | tostring) + " overdue" else empty end),
              # TWO terms. A not-due repository needs no attention but still
              # DRIVES the PARTIAL verdict, so dropping it left a row reading
              # "Warning - PARTIAL" and nothing else, while the terminal said
              # "1 never ran, not yet overdue" for the same data.
              (((if (.storageRepositories | has("neverRanDueCount"))
                 then .storageRepositories.neverRanDueCount
                 else .storageRepositories.neverRanCount end) // 0) as $nrd
               | if $nrd > 0 then ($nrd | tostring) + " never-ran" else empty end),
              (((.storageRepositories.neverRanNotDueCount) // 0) as $nrn
               | if $nrn > 0 then ($nrn | tostring) + " never ran, not yet overdue" else empty end),
              (if (.storageRepositories.disabledCount // 0) > 0 then (.storageRepositories.disabledCount | tostring) + " disabled" else empty end),
              (if (.storageRepositories.idleStrandedCount // 0) > 0 then (.storageRepositories.idleStrandedCount | tostring) + " parked with stranded content" else empty end)
            ] | join(", ")) + ")"
          else "" end)
          # Why it is a warning and not a critical, stated on the row itself.
          # A reader who sees "49 failing and stale" beside "Warning" will
          # otherwise assume the severity is wrong.
          # The reason is DERIVED, not assumed. Two independent things can
          # downgrade this -- idleness and a deleted owner -- and the first
          # wording claimed idleness always. On a cluster whose failing
          # repositories were orphaned but written to yesterday, it read "no
          # data written for 30+ days" about repositories written to 1 day
          # ago. Inspect the failing set and say which it actually is.
          # READ THE PUBLISHED COUNTS, do not re-derive them. This block used
          # to select every FAILING_STALE / NEVER_RAN item and describe that
          # set, while KDL.sh decided the downgrade over a narrower one -- so
          # the sentence covered repositories the verdict had never considered.
          # The fallbacks to the items array keep reports that predate the
          # published counts rendering.
          + (((.storageRepositories.quietFailingCount
               // ([.storageRepositories.items[]? | select(.status == "FAILING_STALE" or .status == "NEVER_RAN")] | length))) as $nBad
             | ((.storageRepositories.quietFailingIdleCount
                 // ([.storageRepositories.items[]? | select((.status == "FAILING_STALE" or .status == "NEVER_RAN") and .inactive == true)] | length))) as $bIdle
             | ((.storageRepositories.quietFailingOrphanCount
                 // ([.storageRepositories.items[]? | select((.status == "FAILING_STALE" or .status == "NEVER_RAN") and .orphaned == true)] | length))) as $bOrph
                 | (((.storageRepositories.quietFailingNeverWrittenCount)
                     // ([.storageRepositories.items[]? | select((.status == "FAILING_STALE" or .status == "NEVER_RAN") and .neverWritten == true)] | length))) as $bEmpty
             | ((.storageRepositories.inactiveThresholdDays // 30) | tostring) as $ithr
             | ($nBad | tostring) as $nBad
             | if $srVal == "FAILING_INACTIVE" then
                 # NAME THE SUBSET. $nBad is the quietened set -- exactly the
                 # repositories the downgrade was computed over -- while the
                 # counts in brackets just before this also list failing,
                 # stale, overdue and disabled ones. "none of them" read as a
                 # claim about all of those, and a repository written to
                 # yesterday could sit among them inside a sentence saying
                 # nothing had been written for a month.
                 " \u2014 of the " + $nBad + " failing without a recent success, "
                 # THREE reasons, not two. A repository that has never been written to is
                 # neither idle nor orphaned, and "no data written for 30+ days" is false
                 # about one created two days ago.
                 # The REASONS come from the severity gate -- what the
                 # record proves for each -- because idleness alone no longer
                 # quietens a failure. Reports that predate the gate counts
                 # keep the old wording.
                 + (if $bEmpty >= ($nBad | tonumber) then
                      "none has ever been written to, so nothing is accumulating there."
                    elif (.storageRepositories | has("quietCountZeroCount")) then
                      "nothing more accumulates in any: "
                      + ([ (if (.storageRepositories.quietCountZeroCount // 0) > 0 then "every restore point has retired (" + (.storageRepositories.quietCountZeroCount | tostring) + ")" else empty end),
                           (if (.storageRepositories.quietProfileUnreachableCount // 0) > 0 then "retirement cannot reach it, its profile gone or pointing elsewhere (" + (.storageRepositories.quietProfileUnreachableCount | tostring) + ")" else empty end),
                           (if (.storageRepositories.quietNoRestorePointsCount // 0) > 0 then "no restore point references its namespace (" + (.storageRepositories.quietNoRestorePointsCount | tostring) + ")" else empty end),
                           (if (.storageRepositories.quietNoRetainerCount // 0) > 0 then "no live policy retires restore points in it (" + (.storageRepositories.quietNoRetainerCount | tostring) + ")" else empty end),
                           (if $bEmpty > 0 then "never written to (" + ($bEmpty | tostring) + ")" else empty end) ] | join("; "))
                      + ". The reason is under each repository."
                    elif $bOrph == 0 and $bEmpty == 0 then
                      "none has had data written for " + $ithr + "+ days, so nothing is accumulating there."
                    elif $bIdle == 0 and $bEmpty == 0 then
                      "the profile or policy that owns each has since been deleted, so nothing is accumulating there."
                    else
                      "each is idle for " + $ithr + "+ days, has never been written to, or is owned by a deleted profile or policy, so nothing is accumulating there."
                    end)
                 # Same scoping as the terminal: the downgrade is a claim
                 # about a SET, and a repository whose /details could not be
                 # read was never in it. Say so rather than escalating - see
                 # the note beside the terminal line for why not.
                 + (((.storageRepositories.listed // 0) - (.storageRepositories.total // 0)) as $unread
                    # Reads the published flag, not a second derivation of
                    # it: "Cleanup, not an outage" is a claim about the whole
                    # estate, and a repository that answered UNKNOWN was as
                    # unexamined as one that was never read.
                    | if (.storageRepositories.fullyAssessed == false) or ($unread > 0) then
                        " A repository that was not read, or did not answer, may be failing and still written to, so that cannot be ruled out."
                      elif $bEmpty >= ($nBad | tonumber) then
                        " Its first export has written nothing \u2014 find out why; deleting the repository will not fix the export."
                      else " Cleanup rather than an outage \u2014 confirm the reason under each before deleting anything; these hold backup data." end)
               elif $srVal == "FAILING" then
                 # The mirror of the above: without it a reader cannot tell
                 # why this one is red where the other is amber.
                 # The advice must match what the reader will find, and must
                 # compare like with like: $af counts repositories still being
                 # written to, so the never-ran figure beside it has to be the
                 # never-ran subset of THAT set. Against every due never-ran
                 # repository, idle ones included, one failing active
                 # repository plus two idle never-ran ones was described as
                 # having no maintenance run ever recorded.
                 # activeFailingCount includes NEVER_RAN repositories that are
                 # past due, and those carry no failure and no error -- telling
                 # someone to check a reason shown under the status, when the
                 # status shows none, sends them looking for nothing.
                 ((.storageRepositories.activeFailingCount // 0) as $af
                  | ((if (.storageRepositories | has("activeNeverRanCount"))
                      then .storageRepositories.activeNeverRanCount
                      else 0 end) // 0) as $nrd
                  # The gate keeps some QUIET repositories critical --
                  # a live policy can retire restore points in them, or the gate could
                  # not settle it -- so "still being written to" is no longer
                  # the whole of this count. The same wordings as the
                  # terminal.
                  | ((.storageRepositories.activeRetainedCount // 0)
                     + (.storageRepositories.activeRetainedUncountedCount // 0)) as $ret
                  | ((.storageRepositories.activeUnverifiedCount // 0)) as $unv
                  # Published, not subtracted (issue #57). A JSON from before
                  # activeWrittenCount existed falls back to the remainder.
                  | (if (.storageRepositories | has("activeWrittenCount"))
                     then .storageRepositories.activeWrittenCount
                     else ($af - $ret - $unv) end) as $wr
                  | if $af > 0 then
                      # The count includes repositories whose write date could
                      # not be read -- they stay active so an unknown cannot
                      # quieten a finding on its own -- so the flat claim
                      # "still being written to" is more than this number
                      # supports. One part per reason, the same parts as the
                      # terminal advice lines.
                      " \u2014 "
                      + ([ (if $wr > 0 then ($wr | tostring) + " still being written to, or with no write date to say otherwise" else empty end),
                           (if $ret > 0 then ($ret | tostring) + " quiet, but a live policy can retire restore points in "
                                             + (if $ret == 1 then "it" else "them" end) else empty end),
                           (if $unv > 0 then ($unv | tostring) + " quiet, with nothing proving "
                                             + (if $unv == 1 then "it has" else "they have" end) + " stopped accumulating" else empty end) ]
                         | join("; "))
                      + " \u2014 "
                      + (if $nrd >= $af
                         then "no maintenance run has ever been recorded; check that maintenance is being scheduled."
                         elif $nrd > 0
                         then "check the reason shown under each status, and for those that have never run, that maintenance is being scheduled."
                         else "check the reason shown under its status and resolve the failure." end)
                    else "" end)
               else "" end)
          # A failure outranks a partial read in the rollup so that one
          # unreadable repository cannot hide the broken ones. The cost is
          # that this row then says FAILING and nothing else, and "I could
          # not see all of them" disappears from the only line most readers
          # scan. The terminal says it; so does this.
          + (((.storageRepositories.listed // 0) - (.storageRepositories.total // 0)) as $unread
             | ((.storageRepositories.ageUnknownCount // 0)) as $unassessed
             # NOT_ASSESSED belongs here too, and was the one verdict left
             # out. It is the verdict these two counts CAUSE, so the row
             # rendered the bare words "Not assessed" with neither the number
             # nor which of the two reasons applied, while the terminal named
             # both. A reader cannot act on "not assessed" alone: unread is an
             # RBAC or availability problem, an undeterminable outcome is not.
             | if ($srVal == "FAILING") or ($srVal == "FAILING_INACTIVE")
                  or ($srVal == "PARTIAL") or ($srVal == "NOT_ASSESSED") then
                 (if $unread > 0 then
                    " <span class=\"badge info\">" + ($unread | tostring) + " of "
                    + ((.storageRepositories.listed) | tostring)
                    + " listed returned no details \u2014 not assessed either way</span>"
                  else "" end)
                 + (if $unassessed > 0 then
                    " <span class=\"badge info\">" + ($unassessed | tostring)
                    + " whose outcome could not be established \u2014 not assessed</span>"
                  else "" end)
               else "" end)
                 end)
             + "</td>
      </tr>"
      else "" end) +
      (if .bestPractices.residualSnapshots then
      "
      <tr>
        <td><strong>Residual Snapshots</strong></td>
        <td class=\"sev-warning\">Warning</td>
        <td>" + severityBadge("warning"; .bestPractices.residualSnapshots) + "</td>
        <td>" + badge(.bestPractices.residualSnapshots) +
          # Detail text read from the DATA, never inferred from the verdict.
          # That inference is exactly what made the v2.4.0 Monitoring row claim
          # remote write was enabled whatever the actual state.
          (if (.residualSnapshots.unretained // 0) > 0 then
            " (" + ((.residualSnapshots.unretained) | tostring) + " unretained past "
                 + ((.residualSnapshots.thresholdDays // 7) | tostring) + "d)"
          elif ((.residualSnapshots.unknownAge // 0) + (.residualSnapshots.breakdown.policyUnverifiable // 0) + (.residualSnapshots.breakdown.policyRetentionUnknown // 0) + (.residualSnapshots.breakdown.manualExpiryUnknown // 0)) > 0 then
            " (" + (((.residualSnapshots.unknownAge // 0) + (.residualSnapshots.breakdown.policyUnverifiable // 0) + (.residualSnapshots.breakdown.policyRetentionUnknown // 0) + (.residualSnapshots.breakdown.manualExpiryUnknown // 0)) | tostring)
                 + " snapshot(s) could not be assessed)"
          else "" end) + "</td>
      </tr>"
      else "" end) +
      "
    </tbody></table>"
  else
    "<div class=\"info-box\">Best practices data not available.</div>"
  end)
+ "

<!-- Multi-Cluster Section -->
<h2>\uD83C\uDF10 Multi-Cluster Configuration</h2>"
+ (if .multiCluster then
    "<div class=\"card mc-card\">
      <div class=\"stat-row\"><span class=\"stat-label\">Role</span><span class=\"stat-value\">" + badge(.multiCluster.role) + "</span></div>" +
    (if .multiCluster.role == "primary" then
      "<div class=\"stat-row\"><span class=\"stat-label\">Managed Clusters</span><span class=\"stat-value\">" + ((.multiCluster.clusterCount // 0) | tostring) + "</span></div>"
    elif .multiCluster.role == "secondary" then
      (if .multiCluster.primaryName then "<div class=\"stat-row\"><span class=\"stat-label\">Primary Cluster</span><span class=\"stat-value\">" + .multiCluster.primaryName + "</span></div>" else "" end) +
      (if .multiCluster.clusterId then "<div class=\"stat-row\"><span class=\"stat-label\">Cluster ID</span><span class=\"stat-value\"><code>" + .multiCluster.clusterId + "</code></span></div>" else "" end)
    else
      "<div class=\"stat-row\"><span class=\"stat-label\">Note</span><span class=\"stat-value\">Not part of a multi-cluster configuration</span></div>"
    end) +
    "</div>"
  else
    "<div class=\"info-box\">Multi-cluster configuration data not available.</div>"
  end)
+ "

<!-- Disaster Recovery Section -->
<h2>\uD83D\uDEE1\uFE0F Disaster Recovery (KDR)</h2>"
+ (if .disasterRecovery then
    (if .disasterRecovery.enabled then
      "<div class=\"card dr-card\">
        <div class=\"stat-row\"><span class=\"stat-label\">Status</span><span class=\"stat-value\">" + badge(.disasterRecovery.status // "ENABLED") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Mode</span><span class=\"stat-value\">" + (.disasterRecovery.mode | h) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Frequency</span><span class=\"stat-value\"><code>" + .disasterRecovery.frequency + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Profile</span><span class=\"stat-value\">" + .disasterRecovery.profile + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Quick DR Setting (k10-config)</span><span class=\"stat-value\">" + triBadge(.disasterRecovery.quickMode) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Local Catalog Snapshot</span><span class=\"stat-value\">" + triBadge(.disasterRecovery.localCatalogSnapshot) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Exported Catalog Snapshot</span><span class=\"stat-value\">" + triBadge(.disasterRecovery.exportCatalogSnapshot) + "</span></div>"
        + (if .disasterRecovery.lastRunState then "<div class=\"stat-row\"><span class=\"stat-label\">Last Run</span><span class=\"stat-value\">" + badge(.disasterRecovery.lastRunState) + "</span></div>" else "" end)
        + (if .disasterRecovery.lastSuccessfulRun then "<div class=\"stat-row\"><span class=\"stat-label\">Last Successful Run</span><span class=\"stat-value\"><code>" + .disasterRecovery.lastSuccessfulRun + "</code></span></div>" else "" end)
      + "</div>"
    else
      "<div class=\"error-box\">\u274C <strong>Disaster Recovery is NOT CONFIGURED</strong><br>This is critical for Kasten platform resilience.</div>"
    end)
  else
    "<div class=\"info-box\">Disaster Recovery data not available.</div>"
  end)
+ "

<!-- Immutability -->
<h2>\uD83D\uDD12 Immutability</h2>"
+ (if .immutabilitySignal then
    "<div class=\"card config-card\">
      <div class=\"stat-row\"><span class=\"stat-label\">Detected</span><span class=\"stat-value\"><span class=\"badge ok\">\u2713 Yes</span></span></div>
      <div class=\"stat-row\"><span class=\"stat-label\">Max Protection Period</span><span class=\"stat-value\">" + (.immutabilityDays | tostring) + " days</span></div>
      <div class=\"stat-row\"><span class=\"stat-label\">Profiles with Immutability</span><span class=\"stat-value\">" + (.profiles.immutableCount | tostring) + "</span></div>
    </div>"
  else
    "<div class=\"warning-box\">\u26a0 Immutability not detected on any location profile.</div>"
  end)
+ "

<!-- Policy Run Stats -->
<h2>\u23F1\uFE0F Policy Run Statistics</h2>"
+ (if .policyRunStats then
    (.policyRunStats.averageDuration) as $avgD |
    "<p class=\"section-description\">App policies only (" + ($avgD.scopedPolicyCount // 0 | tostring) + " in scope over the last 14 days); system DR/reports policies are excluded from every card and table below, the same scope policyAnalysis uses. " + ($avgD.systemExcludedCount // 0 | tostring) + " system-policy run(s) and " + ($avgD.unknownAttributionCount // 0 | tostring) + " run(s) with an unresolved policy owner were excluded from the sample, not folded into it. The summary cards describe the duration <strong>distribution over a sample of recent successful runs</strong> (sample size below). The \"last run per policy\" table shows the <strong>most recent run per policy</strong>, which may fall outside that sample &mdash; so a long last run can legitimately exceed the sampled max.</p>
    <div class=\"grid\">
      <div class=\"card new-feature\"><strong>Avg Duration <small>(sampled)</small></strong><div class=\"card-value\">" + formatDuration(.policyRunStats.averageDuration.seconds) + "</div></div>
      <div class=\"card\"><strong>Min <small>(sampled)</small></strong><div class=\"card-value\">" + formatDuration(.policyRunStats.averageDuration.min) + "</div></div>
      <div class=\"card\"><strong>Max <small>(sampled)</small></strong><div class=\"card-value\">" + formatDuration(.policyRunStats.averageDuration.max) + "</div></div>
      <div class=\"card new-feature\"><strong>Sample Size</strong><div class=\"card-value\">" + (.policyRunStats.averageDuration.sampleCount | tostring) + " runs</div></div>
    </div>" +
    (if (.policyRunStats.phaseBreakdown // null) != null then
      (.policyRunStats.phaseBreakdown) as $pb |
      "<h3>Snapshot vs export phase <span class=\"new-badge\">v2.7.0</span></h3>
      <p class=\"section-description\">Same 14-day window and app-policy scope as above. The export phase is the wall-clock <strong>envelope</strong> of a run\u2019s export action(s) (latest end minus earliest start), not their sum &mdash; a policy can carry more than one export action since Kasten 9.0 (additional export). \"Unknown\" means the phase\u2019s action object could not be found in the window (evicted or otherwise unreadable) &mdash; it is never rendered as a zero. \"Not configured\" (export only) means the policy\u2019s current spec declares no export action. Snapshot + export is <strong>not</strong> expected to equal the total duration: queue time between phases belongs to neither and is not shown as a third phase.</p>
      <div class=\"grid\">
        <div class=\"card new-feature\"><strong>Snapshot avg</strong><div class=\"card-value\">" + formatDuration($pb.overall.snapshot.avg) + "</div></div>
        <div class=\"card\"><strong>Snapshot min/max</strong><div class=\"card-value\">" + formatDuration($pb.overall.snapshot.min) + " / " + formatDuration($pb.overall.snapshot.max) + "</div></div>
        <div class=\"card" + (if ($pb.overall.snapshot.unknownCount // 0) > 0 then " warning-card" else "" end) + "\"><strong>Snapshot measured</strong><div class=\"card-value\">" + ($pb.overall.snapshot.measuredCount | tostring) + " / " + (.policyRunStats.averageDuration.sampleCount | tostring) + "</div></div>
        <div class=\"card new-feature\"><strong>Export avg</strong><div class=\"card-value\">" + formatDuration($pb.overall.export.avg) + "</div></div>
        <div class=\"card\"><strong>Export min/max</strong><div class=\"card-value\">" + formatDuration($pb.overall.export.min) + " / " + formatDuration($pb.overall.export.max) + "</div></div>
        <div class=\"card" + (if ($pb.overall.export.unknownCount // 0) > 0 then " warning-card" else "" end) + "\"><strong>Export measured</strong><div class=\"card-value\">" + ($pb.overall.export.measuredCount | tostring) + " / " + (.policyRunStats.averageDuration.sampleCount | tostring) + "<small> (" + ($pb.overall.export.notConfiguredCount // 0 | tostring) + " not configured, " + ($pb.overall.export.unknownCount // 0 | tostring) + " unknown)</small></div></div>
      </div>
      <h3>Run duration by policy (14 days)</h3>
      <table>
      <thead><tr><th>Policy</th><th>Runs</th><th>Total (avg / min / max)</th><th>Snapshot (avg)</th><th>Export (avg)</th></tr></thead>
      <tbody>" +
      ([$pb.byPolicy[]? |
        "<tr>
          <td><strong>" + ((.displayName // .name) | h) + "</strong></td>
          <td>" + (.runCount | tostring) + "</td>
          <td>" + formatDuration(.total.avg) + " / " + formatDuration(.total.min) + " / " + formatDuration(.total.max) + "</td>
          <td>" + formatDuration(.snapshot.avg) + (if .snapshot.unknownCount > 0 then " <small>(" + (.snapshot.unknownCount|tostring) + " unknown)</small>" else "" end) + "</td>
          <td>" + (if .runCount > 0 and .export.notConfiguredCount == .runCount then "<em>not configured</em>"
                    else formatDuration(.export.avg) + (if .export.unknownCount > 0 then " <small>(" + (.export.unknownCount|tostring) + " unknown)</small>" else "" end)
                    end) + "</td>
        </tr>"
      ] | join("")) +
      "</tbody></table>"
    else "" end) +
    "<h3>Last run per policy</h3>
    <table>
    <thead><tr><th>Policy</th><th>Last Run</th><th>Status</th><th>Duration</th></tr></thead>
    <tbody>" +
    ([.policyRunStats.lastRuns[]? |
      "<tr>
        <td><strong>" + ((.displayName // .name) | h) + "</strong></td>
        <td>" + (if .lastRun then (.lastRun.timestamp | split("T")[0]) else "Never" end) + "</td>
        <td>" + badge(if .lastRun then .lastRun.state else "N/A" end) + "</td>
        <td>" + (if .lastRun.duration then formatDuration(.lastRun.duration) else "N/A" end) + "</td>
      </tr>"
    ] | join("")) +
    "</tbody></table>"
  else
    "<div class=\"info-box\">Policy run statistics not available.</div>"
  end)
+ "

<!-- Unprotected Namespaces -->
<h2>\uD83D\uDEE1\uFE0F Namespace Protection</h2>"
+ (if .coverage then
    "<p class=\"section-description\">Based on app policies only (excludes DR/report system policies)</p>" +
    (if ((.coverage.unprotectedNamespaces.status // "OK") == "NOT_ASSESSED") then
      "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The list of unprotected namespaces could not be computed (" + (.coverage.unprotectedNamespaces.reason | tostring) + "); this is <em>not</em> the same as &ldquo;all namespaces are protected&rdquo;.</div>"
    elif .coverage.hasCatchallPolicy then
      "<div class=\"success-box\">\u2713 <strong>Catch-all policy detected</strong> - All namespaces are protected.</div>"
    elif ((.bestPractices.namespaceProtection // "N/A") == "NOT_ASSESSED"
          and (([(.rbacLimited.denied // [])[] | select(test("^list namespaces"; "i"))] | length) > 0)) then
      "<div class=\"info-box\">\u2139 <strong>Not assessed (RBAC).</strong> Cluster-wide namespace listing was denied, so namespace coverage could not be evaluated &mdash; this is <em>not</em> the same as \"all namespaces protected\". See the RBAC notice near the top of this report.</div>"
    elif ((.coverage.protection.policySetPartial // false) == true) then
      # #58: not a gap -- the policy set is partial.
      "<div class=\"info-box\">\u2139 <strong>Not assessed (partial policy set).</strong> " + (.coverage.unprotectedNamespaces.count | tostring) + " namespace(s) are matched by no policy that was <em>read</em>, but policies in namespaces this run could not read may protect them &mdash; this is <em>not</em> a verified gap and <em>not</em> a verified all-clear. See the policy scope notice under Backup Policies. The evidence-based view below reports " + ((.namespaceProtectionStatus.neverBackedUp // 0) | tostring) + " namespace(s) with no successful backup at all, out of " + ((.namespaceProtectionStatus.total // 0) | tostring) + " analysed.</div>"
    elif ((.coverage.protection.status // "OK") == "NOT_ASSESSED") then
      # The selector analysis contradicted itself or hit a selector it does not
      # implement. Publishing a gap list here would be worse than publishing
      # nothing, so state plainly that the number is not knowable and show what
      # IS knowable: the evidence-based never-backed-up count.
      "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> Namespace protection could not be determined reliably on this cluster."
      + (if ((.coverage.unprotectedBreakdown.backedUpDespiteSelector // 0) > 0) then
          " Selector analysis flagged " + ((.coverage.unprotectedBreakdown.total // 0) | tostring) + " namespace(s) as unmatched by any policy, but <strong>" + ((.coverage.unprotectedBreakdown.backedUpDespiteSelector) | tostring) + " of them have a completed backup or export</strong> &mdash; so the selectors were not fully resolved, and the gap count derived from them is not trustworthy."
        else "" end)
      + (if ((.coverage.protection.nonStandardPatternCount // 0) > 0) then
          " " + ((.coverage.protection.nonStandardPatternCount) | tostring) + " policy selector(s) put a wildcard where Kasten documents none &mdash; "
          + ([.coverage.protection.nonStandardPatterns[]? | "<code>" + (.policy | h) + "</code>: " + ([.patterns[]? | "<code>" + (. | h) + "</code>"] | join(", "))] | join("; "))
          + ". Kasten documents <code>*</code> on its own (all applications) and a <em>trailing</em> wildcard such as <code>prod-*</code>, which matches names <em>starting with</em> that prefix. A wildcard elsewhere has no defined behaviour, and guessing one is unsafe in both directions &mdash; read strictly, <code>*-bit</code> matches <code>foo-bit</code>, while a prefix engine matches nothing, which would overstate protection and hide real gaps. Rewrite the selector as <code>*</code> or as an explicit prefix and this becomes a firm number."
        else "" end)
      + (if ((.coverage.protection.unresolvedPolicyCount // 0) > 0 and (.coverage.protection.nonStandardPatternCount // 0) == 0) then
          " " + ((.coverage.protection.unresolvedPolicyCount) | tostring) + " policy selector(s) use an operator KDL does not evaluate: " + ([.coverage.protection.unresolvedPolicies[]? | "<code>" + (. | h) + "</code>"] | join(", ")) + "."
        else "" end)
      + " <strong>What is reliable here:</strong> the evidence-based view below reports " + ((.namespaceProtectionStatus.neverBackedUp // 0) | tostring) + " namespace(s) with no successful backup at all, out of " + ((.namespaceProtectionStatus.total // 0) | tostring) + " analysed. Treat that as the protection gap, and verify the policy selectors before trusting selector-based coverage.</div>"
    elif ((.bestPractices.namespaceProtection // "N/A") == "NOT_ASSESSED") then
      "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> Namespace coverage could not be evaluated on this cluster &mdash; this is <em>not</em> the same as \"all namespaces protected\". The evidence-based view below reports " + ((.namespaceProtectionStatus.neverBackedUp // 0) | tostring) + " namespace(s) with no successful backup at all, out of " + ((.namespaceProtectionStatus.total // 0) | tostring) + " analysed.</div>"
    elif .coverage.unprotectedNamespaces.count == 0 then
      "<div class=\"success-box\">\u2713 <strong>All application namespaces are protected</strong></div>"
    else
      (if bdNotAssessed then
        "<div class=\"warning-box\">\u26a0 <strong>" + (.coverage.unprotectedNamespaces.count | tostring) + " unprotected namespace(s) detected</strong> &mdash; how many of them are deliberately excluded and how many are actionable is <strong>not assessed</strong>: " + ((.coverage.unprotectedBreakdown.reason // "the exclusions could not be computed") | h) + ". This is <em>not</em> a verified count of zero.</div>"
      elif (.coverage.unprotectedBreakdown // null) != null then
        (.coverage.unprotectedBreakdown) as $b |
        (if ($b.actionable // 0) == 0 then
          # "all deliberately excluded" is only true when no namespace landed
          # here via backup evidence; otherwise name both reasons, or the
          # summary contradicts the breakdown right below it.
          "<div class=\"success-box\">\u2713 <strong>" + ($b.total // 0 | tostring) + " unprotected namespace(s) detected, "
          + (if (($b.backedUpDespiteSelector // 0) > 0) then "all accounted for" else "all deliberately excluded" end)
          + "</strong> &mdash; " + ($b.excludedByHelm // 0 | tostring) + " via Helm exclusions, " + ($b.excludedByPolicy // 0 | tostring) + " via policy selector exceptions"
          + (if (($b.backedUpDespiteSelector // 0) > 0) then ", " + (($b.backedUpDespiteSelector) | tostring) + " with a completed backup or export despite matching no selector" else "" end)
          + ". <strong>0 actionable.</strong></div>"
        else
          "<div class=\"warning-box\">\u26a0 <strong>" + ($b.total // 0 | tostring) + " unprotected namespace(s) detected</strong> &mdash; " + ($b.deliberatelyExcluded // 0 | tostring) + " deliberately excluded (" + ($b.excludedByHelm // 0 | tostring) + " via Helm exclusions, " + ($b.excludedByPolicy // 0 | tostring) + " via policy selector exceptions), leaving <strong style=\"font-size:1.2rem;color:var(--warn-fg)\">" + ($b.actionable // 0 | tostring) + " actionable</strong>.</div>"
        end)
      else
        "<div class=\"warning-box\">\u26a0 <strong>" + (.coverage.unprotectedNamespaces.count | tostring) + " unprotected namespace(s) detected</strong></div>"
      end) +
      (if ((.coverage.protection.nonStandardPatternCount // 0) > 0) then
        "<div class=\"warning-box\">\u26a0 <strong>Selector wildcard in an undocumented position</strong> &mdash; "
        + ([.coverage.protection.nonStandardPatterns[]? | "<code>" + (.policy | h) + "</code>: " + ([.patterns[]? | "<code>" + (. | h) + "</code>"] | join(", "))] | join("; "))
        + ". Kasten documents two forms for name-based selection: <code>*</code> on its own (all applications) and a <em>trailing</em> wildcard such as <code>prod-*</code>, which matches applications whose name <em>starts with</em> that prefix. A wildcard anywhere else has no defined behaviour, so KDL will not guess one: namespace coverage for these policies is reported as <strong>not assessed</strong> rather than computed. Rewrite the selector as <code>*</code> or as an explicit prefix, and this becomes a firm number.</div>"
      else "" end) +
      (if ((.coverage.unprotectedBreakdown.backedUpDespiteSelector // 0) > 0) then
        "<div class=\"info-box\"><strong>Reconciled with backup history:</strong> " + ((.coverage.unprotectedBreakdown.backedUpDespiteSelector) | tostring) + " of the " + ((.coverage.unprotectedBreakdown.total // 0) | tostring) + " namespace(s) not matched by any policy selector do have a completed backup or export, so they are <em>not</em> gaps &mdash; they are selector-resolution misses and have been removed from the actionable count. The evidence-based view below reports " + ((.namespaceProtectionStatus.neverBackedUp // 0) | tostring) + " namespace(s) never backed up."
        + (if (((.coverage.unprotectedBreakdown.backedUpDespiteSelectorNamespaces // []) | length) > 0) then
            "<br><small>" + ([(.coverage.unprotectedBreakdown.backedUpDespiteSelectorNamespaces // [])[:15][] | "<code>" + (. | h) + "</code>"] | join(", "))
            + (if (((.coverage.unprotectedBreakdown.backedUpDespiteSelectorNamespaces // []) | length) > 15) then ", and " + ((((.coverage.unprotectedBreakdown.backedUpDespiteSelectorNamespaces // []) | length) - 15) | tostring) + " more" else "" end)
            + "</small>"
          else "" end)
        + "</div>"
      elif ((.namespaceProtectionStatus.neverBackedUp // null) != null and (.namespaceProtectionStatus.neverBackedUp != .coverage.unprotectedNamespaces.count)) then
        "<div class=\"info-box\"><strong>Note &mdash; two methods, two counts:</strong> this figure (" + (.coverage.unprotectedNamespaces.count | tostring) + ") is <em>selector-based</em> (namespaces not matched by any app policy). The Health/protection view counts <em>" + (.namespaceProtectionStatus.neverBackedUp | tostring) + " namespace(s) never actually backed up</em> &mdash; a namespace can be targeted by a policy selector yet still have no successful backup, which is why the two numbers differ.</div>"
      else "" end) +
      (if ((.coverage.unprotectedBreakdown // null) != null) and (bdNotAssessed | not) and ((.coverage.unprotectedBreakdown.actionable // 0) == 0) then
        ""
      else
        "<table>
        <thead><tr><th>" + (if ((.coverage.unprotectedBreakdown // null) != null) and (bdNotAssessed | not) then "Actionable Unprotected Namespaces" else "Unprotected Namespaces" end) + "</th></tr></thead>
        <tbody>" +
        (if ((.coverage.unprotectedBreakdown // null) != null) and (bdNotAssessed | not) then
          ((.coverage.unprotectedBreakdown.actionableNamespaces // []) as $ans |
            ([$ans[:15][]? | "<tr><td>" + . + "</td></tr>"] | join(""))
            + (if ($ans | length) > 15 then "<tr><td><em>... and " + (($ans | length) - 15 | tostring) + " more</em></td></tr>" else "" end))
        else
          ([.coverage.unprotectedNamespaces.items[:15][]? | "<tr><td>" + . + "</td></tr>"] | join(""))
          + (if .coverage.unprotectedNamespaces.count > 15 then "<tr><td><em>... and " + ((.coverage.unprotectedNamespaces.count - 15) | tostring) + " more</em></td></tr>" else "" end)
        end) +
        "</tbody></table>"
      end)
    end)
  else
    "<div class=\"info-box\">Namespace protection data not available.</div>"
  end)
+ "

<!-- Virtualization (NEW v1.7) -->
<h2>\uD83D\uDDA5\uFE0F Virtualization<span class=\"new-badge\">v1.7</span></h2>"
+ (if .virtualization and .virtualization.platform != "None" then
    "<div class=\"config-grid\">
      <div class=\"card vm-card\">
        <strong>Platform</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Type</span><span class=\"stat-value\">" + .virtualization.platform + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Version</span><span class=\"stat-value\">" + .virtualization.version + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Total VMs</span><span class=\"stat-value\">" + (.virtualization.totalVMs | tostring) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Running</span><span class=\"stat-value\"><span class=\"badge ok\">" + (.virtualization.vmsRunning | tostring) + "</span></span></div>" +
        (if .virtualization.vmsStopped > 0 then
          "<div class=\"stat-row\"><span class=\"stat-label\">Stopped</span><span class=\"stat-value\"><span class=\"badge warn\">" + (.virtualization.vmsStopped | tostring) + "</span></span></div>"
        else "" end) +
      "</div>
      <div class=\"card vm-card\">
        <strong>Protection</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">VM Policies</span><span class=\"stat-value\">" + (.virtualization.vmPolicies.count | tostring) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Protected VMs</span><span class=\"stat-value\">" +
          (if ((.virtualization.protection.status // "OK") == "NOT_ASSESSED") then
            "<span class=\"badge info\">\u2139 not assessed</span> <small>" + (.virtualization.protection.reason | tostring) + "</small>"
          elif .virtualization.protection.unprotectedVMs == 0 then
            "<span class=\"badge ok\">" + (.virtualization.protection.protectedVMs | tostring) + " / " + (.virtualization.totalVMs | tostring) + "</span>"
          elif .virtualization.protection.protectedVMs > 0 then
            "<span class=\"badge warn\">" + (.virtualization.protection.protectedVMs | tostring) + " / " + (.virtualization.totalVMs | tostring) + "</span>"
          else
            "<span class=\"badge error\">0 / " + (.virtualization.totalVMs | tostring) + "</span>"
          end) +
        "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">via VM / namespace policies</span><span class=\"stat-value\">" +
          (if ((.virtualization.protection.status // "OK") == "NOT_ASSESSED") then "not assessed"
           else ((.virtualization.protection.coveredByVmPolicies // 0) | tostring) + " / " +
                ((.virtualization.protection.coveredByNamespacePolicies // 0) | tostring) end) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">VM RestorePoints</span><span class=\"stat-value\">" + (.virtualization.vmRestorePoints | tostring) + "</span></div>" +
        # Snapshot consistency (Kasten 9.0 era): a crash-consistent VM restore
        # point means the guest was not quiesced and may need app-level recovery.
        (if ((.virtualization.vmRestorePointConsistency.total // 0) > 0) then
          "<div class=\"stat-row\"><span class=\"stat-label\">Snapshot Consistency</span><span class=\"stat-value\">" +
          (if (.virtualization.vmRestorePointConsistency.crashConsistent // 0) > 0 then
            "<span class=\"badge warn\">" + ((.virtualization.vmRestorePointConsistency.crashConsistent) | tostring) + " crash-consistent</span> "
          else "" end) +
          "<span class=\"badge ok\">" + ((.virtualization.vmRestorePointConsistency.applicationConsistent // 0) | tostring) + " app-consistent</span>" +
          "</span></div>"
        else "" end) +
        "<div class=\"stat-row\"><span class=\"stat-label\">Note</span><span class=\"stat-value\"><small>" + .virtualization.protection.note + "</small></span></div>
      </div>
    </div>" +
    (if ((.virtualization.protection.unprotectedVmList // []) | length) > 0 then
      "<div class=\"info-box\"><strong>Unprotected VMs (" +
      (((.virtualization.protection.unprotectedVmList) | length) | tostring) + "):</strong> " +
      ((.virtualization.protection.unprotectedVmList) | .[0:25] | join(", ")) +
      (if ((.virtualization.protection.unprotectedVmList) | length) > 25
       then " &hellip; and " + (((.virtualization.protection.unprotectedVmList | length) - 25) | tostring) + " more"
       else "" end) + "</div>"
    else "" end) +
    "<div class=\"config-grid\">
      <div class=\"card\">
        <strong>Freeze Configuration</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Freeze Timeout</span><span class=\"stat-value\"><code>" + .virtualization.freezeConfiguration.timeout + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">VMs with Freeze Disabled</span><span class=\"stat-value\">" +
          (if .virtualization.freezeConfiguration.vmsWithFreezeDisabled == 0 then
            "<span class=\"badge ok\">0</span>"
          else
            "<span class=\"badge warn\">" + (.virtualization.freezeConfiguration.vmsWithFreezeDisabled | tostring) + "</span>"
          end) +
        "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Snapshot Concurrency</span><span class=\"stat-value\"><code>" + .virtualization.snapshotConcurrency + "</code> VMs at a time</span></div>
      </div>
    </div>" +
    (if (.virtualization.vmPolicies.items | length) > 0 then
      "<h3>VM Policies</h3>
      <table>
      <thead><tr><th>Policy</th><th>Frequency</th><th>Selector type</th><th>Actions</th><th>Targets</th></tr></thead>
      <tbody>" +
      ([.virtualization.vmPolicies.items[]? |
        "<tr>
          <td><strong>" + .name + "</strong></td>
          <td><code>" + .frequency + "</code></td>
          <td>" + (
            # Kasten 8.5+ selects VMs by reference; 9.0 added label-based
            # selection (namespace pattern + VM labels), which has no vmRefs at
            # all — the old \"All\" fallback made those policies look unscoped.
            (.selectorKind // "byRef") as $k |
            if $k == "byLabel" then "<span class=\"badge info\">by label</span>"
            elif $k == "byRef+byLabel" then "<span class=\"badge info\">by ref + label</span>"
            elif $k == "byRef" then "<span class=\"badge info\">by reference</span>"
            else "<span class=\"badge info\">" + $k + "</span>" end
          ) + "</td>
          <td>" + (.actions | join(", ")) + "</td>
          <td>" + (
            if ((.vmRefs // []) | length) > 0 then "<code>" + ((.vmRefs) | join("</code>, <code>")) + "</code>"
            elif ((.vmNamespaces // []) | length) > 0 then
              "ns <code>" + ((.vmNamespaces) | join("</code>, <code>")) + "</code>" +
              (if ((.vmLabels // {}) | length) > 0
               then "<br><small>VM labels: " + ([(.vmLabels) | to_entries[] | .key + "=" + (.value | tostring)] | join(", ")) + "</small>"
               else "<br><small>all VMs in namespace</small>" end)
            else "<span class=\"badge info\">All</span>" end
          ) + "</td>
        </tr>"
      ] | join("")) +
      "</tbody></table>"
    else "" end) +
    (if (.virtualization.vms | length) > 0 then
      "<h3>VM Inventory</h3>
      <table>
      <thead><tr><th>Name</th><th>Namespace</th><th>Status</th><th>Ready</th><th>Freeze</th><th>Protected by</th></tr></thead>
      <tbody>" +
      ([.virtualization.vms[:20][]? |
        "<tr>
          <td><strong>" + .name + "</strong></td>
          <td>" + .namespace + "</td>
          <td>" + (if .status == "Running" then "<span class=\"badge ok\">Running</span>" elif .status == "Stopped" then "<span class=\"badge warn\">Stopped</span>" else "<span class=\"badge info\">" + .status + "</span>" end) + "</td>
          <td>" + boolBadge(.ready) + "</td>
          <td>" + (if .freezeDisabled then "<span class=\"badge warn\">Disabled</span>" else "<span class=\"badge ok\">Enabled</span>" end) + "</td>
          <td>" + (
            # Per-VM protection resolution (KDL v2.2.0). Absent on reports
            # produced by older KDL versions, hence the null guard.
            if .protected == null then "<span class=\"badge info\">n/a</span>"
            elif .protected then "<span class=\"badge ok\">" + ((.protectedBy // []) | join(", ")) + "</span>"
            else "<span class=\"badge error\">none</span>" end
          ) + "</td>
        </tr>"
      ] | join("")) +
      (if (.virtualization.vms | length) > 20 then "<tr><td colspan=\"6\"><em>... and " + ((.virtualization.vms | length) - 20 | tostring) + " more</em></td></tr>" else "" end) +
      "</tbody></table>"
    else "" end)
  elif .virtualization and .virtualization.totalVMs == 0 and .virtualization.platform != "None" then
    "<div class=\"info-box\">" + .virtualization.platform + " detected but no VMs found.</div>"
  else
    "<div class=\"info-box\">No KubeVirt / OpenShift Virtualization detected.</div>"
  end)
+ "

<!-- Restore Actions History -->
<h2>\uD83D\uDD04 Restore Actions History</h2>"
+ (if .health.backups.restoreActions then
    "<div class=\"grid\">
      <div class=\"card new-feature\"><strong>Total</strong><div class=\"card-value\">" + (.health.backups.restoreActions.total | tostring) + "</div></div>
      <div class=\"card\"><strong>Completed</strong><div class=\"card-value\" style=\"color:#059669\">" + (.health.backups.restoreActions.completed | tostring) + "</div></div>
      <div class=\"card\"><strong>Failed</strong><div class=\"card-value\" style=\"color:#dc2626\">" + (.health.backups.restoreActions.failed | tostring) + "</div></div>
      <div class=\"card\"><strong>Running</strong><div class=\"card-value\" style=\"color:#2563eb\">" + (.health.backups.restoreActions.running | tostring) + "</div></div>
      <div class=\"card\"><strong>Other <small>(e.g. cancelled)</small></strong><div class=\"card-value\" style=\"color:#6b7280\">" + ((.health.backups.restoreActions.other // (.health.backups.restoreActions.total - .health.backups.restoreActions.completed - .health.backups.restoreActions.failed - .health.backups.restoreActions.running)) | tostring) + "</div></div>
    </div>" +
    (if (.health.backups.restoreActions.recent | length) > 0 then
      "<table>
      <thead><tr><th>Date</th><th>Status</th><th>Target Namespace</th></tr></thead>
      <tbody>" +
      ([.health.backups.restoreActions.recent[]? |
        "<tr>
          <td>" + (.timestamp | if type == "string" then split("T")[0] else "unknown time" end) + "</td>
          <td>" + badge(.state) + "</td>
          <td>" + .targetNamespace + "</td>
        </tr>"
      ] | join("")) +
      "</tbody></table>"
    else "" end)
  else
    "<div class=\"info-box\">Restore actions data not available.</div>"
  end)
+ "

<!-- K10 Resources -->
<h2>\uD83D\uDCCA K10 Resource Limits</h2>"
+ (if .k10Resources then
    "<div class=\"grid\">
      <div class=\"card new-feature\"><strong>K10 Pods</strong><div class=\"card-value\">" + (.k10Resources.summary.totalPods // 0 | tostring) + "</div></div>
      <div class=\"card\"><strong>K10 Deployments</strong><div class=\"card-value\">" + (.k10Resources.summary.totalDeployments // 0 | tostring) + "</div></div>
      <div class=\"card\"><strong>Total Containers</strong><div class=\"card-value\">" + (.k10Resources.summary.totalContainers // 0 | tostring) + "</div></div>
      <div class=\"card\"><strong>With Limits</strong><div class=\"card-value\" style=\"color:#059669\">" + (.k10Resources.summary.withLimits // 0 | tostring) + "</div></div>
      <div class=\"card\"><strong>Without Limits</strong><div class=\"card-value\" style=\"color:" + (if (.k10Resources.summary.withoutLimits // 0) > 0 then "#f59e0b" else "#059669" end) + "\">" + (.k10Resources.summary.withoutLimits // 0 | tostring) + "</div></div>
      <div class=\"card\"><strong>Multi-Replica</strong><div class=\"card-value\" style=\"color:#059669\">" + (.k10Resources.summary.multiReplicaDeployments // 0 | tostring) + "</div></div>
    </div>" +
    (if (.k10Resources.deployments | length) > 0 then
      "<h3>Deployment Replicas</h3>
      <table>
      <thead><tr><th>Deployment</th><th>Replicas</th><th>Ready</th><th>Status</th></tr></thead>
      <tbody>" +
      ([.k10Resources.deployments[:20][]? |
        "<tr>
          <td><strong>" + .name + "</strong>" + (if .replicas > 1 then " \u2605" else "" end) + "</td>
          <td>" + (.replicas | tostring) + "</td>
          <td>" + (.ready | tostring) + "/" + (.replicas | tostring) + "</td>
          <td>" + (if .ready == .replicas then "<span class=\"badge ok\">Ready</span>" elif .ready > 0 then "<span class=\"badge warn\">Partial</span>" else "<span class=\"badge error\">Not Ready</span>" end) + "</td>
        </tr>"
      ] | join("")) +
      (if (.k10Resources.deployments | length) > 20 then "<tr><td colspan=\"4\"><em>... and " + ((.k10Resources.deployments | length) - 20 | tostring) + " more</em></td></tr>" else "" end) +
      "</tbody></table>"
    else "" end)
  else
    "<div class=\"info-box\">K10 resource data not available.</div>"
  end)
+ "

<!-- Catalog -->
<h2>\uD83D\uDCC1 Catalog</h2>"
+ (if .catalog then
    "<div class=\"card new-feature\">
      <div class=\"stat-row\"><span class=\"stat-label\">PVC Name</span><span class=\"stat-value\">" + .catalog.pvcName + "</span></div>
      <div class=\"stat-row\"><span class=\"stat-label\">Size</span><span class=\"stat-value\">" + .catalog.size + "</span></div>" +
      (if .catalog.freeSpacePercent != null then
        "<div class=\"stat-row\"><span class=\"stat-label\">Free Space</span><span class=\"stat-value\">" +
        (if .catalog.freeSpacePercent < 10 then
          "<span class=\"badge error\">" + (.catalog.freeSpacePercent | tostring) + "% \u26a0 Critical</span>"
        elif .catalog.freeSpacePercent < 20 then
          "<span class=\"badge warn\">" + (.catalog.freeSpacePercent | tostring) + "% \u26a0 Low</span>"
        else
          "<span class=\"badge ok\">" + (.catalog.freeSpacePercent | tostring) + "%</span>"
        end) +
        " (Used: " + (.catalog.usedPercent | tostring) + "%)</span></div>" +
        "<div class=\"progress-bar\"><div class=\"progress-fill\" style=\"width: " + ((.catalog.usedPercent // 0) | tostring) + "%; background: " + 
          (if .catalog.freeSpacePercent < 10 then "#ef4444" elif .catalog.freeSpacePercent < 20 then "#f59e0b" else "#10b981" end) + 
        "\"></div></div>"
      else
        "<div class=\"stat-row\"><span class=\"stat-label\">Free Space</span><span class=\"stat-value\"><span class=\"badge warn\">N/A</span></span></div>"
      end) +
    "</div>"
  else
    "<div class=\"info-box\">Catalog data not available.</div>"
  end)
+ (if .k10InfraVolumes then
    "<h2>\uD83D\uDCBE K10 Infrastructure Volumes</h2>
     <p class=\"section-description\">The PVCs the Kasten Helm chart creates for the K10 services \u2014 catalog, jobs, logging, metering, Prometheus. Each is mounted by a single pod, so <strong>ReadWriteOnce on a block-backed StorageClass</strong> is the recommended shape (ceph-rbd rather than ceph-fs, managed disk rather than Azure Files, EBS rather than EFS). PVCs referenced by a profile \u2014 a FileStore export target is shared on purpose and <em>needs</em> RWX \u2014 and any other PVC in the namespace are listed as out of scope and never flagged.</p>" +
    (if (.k10InfraVolumes.total // 0) == 0 then
      "<div class=\"info-box\">No Helm-created K10 PVC visible in namespace <code>" + ((.k10InfraVolumes.namespace // "kasten-io") | h) + "</code> \u2014 RBAC-limited, or the K10 services use storage KDL cannot attribute.</div>"
     else
      (if (.k10InfraVolumes.readWriteManyCount // 0) > 0 then
        "<div class=\"warning-box\">\u26a0 <strong>" + ((.k10InfraVolumes.readWriteManyCount) | tostring) + " volume(s) provisioned ReadWriteMany.</strong> These volumes are never shared between pods, so RWX adds file-locking and permission overhead with no benefit. Re-provision as ReadWriteOnce.</div>"
       else "" end) +
      (if (.k10InfraVolumes.sharedFilesystemCount // 0) > 0 then
        "<div class=\"warning-box\">\u26a0 <strong>" + ((.k10InfraVolumes.sharedFilesystemCount) | tostring) + " volume(s) on a shared-filesystem backend.</strong> The catalog is a file-backed database: on a shared filesystem it can retain a stale advisory lock across a K10 upgrade, leaving the new catalog pod unable to open the database and needing backend-side intervention to clear. Prefer a StorageClass that provisions a block device.</div>"
       else "" end) +
      (if (.k10InfraVolumes.storageClassUnresolvedCount // 0) > 0 then
        "<div class=\"info-box\">\u2139 " + ((.k10InfraVolumes.storageClassUnresolvedCount) | tostring) + " volume(s) whose StorageClass could not be read \u2014 their backend shape was not assessed.</div>"
       else "" end) +
      (if (.k10InfraVolumes.backendUnrecognisedCount // 0) > 0 then
        "<div class=\"info-box\">\u2139 <strong>" + ((.k10InfraVolumes.backendUnrecognisedCount) | tostring) + " volume(s) on a provisioner KDL does not recognise.</strong> Their backend shape was not assessed \u2014 KDL will not claim a block device it has not verified. Check whether the provisioner hands out a block device or a shared filesystem before treating these as compliant.</div>"
       else "" end) +
      "<table><thead><tr><th>PVC</th><th>Access Modes</th><th>StorageClass</th><th>Provisioner</th><th>Backend</th><th>Capacity</th></tr></thead><tbody>" +
      ([.k10InfraVolumes.items[]? |
        "<tr><td><strong>" + (.name | h) + "</strong></td><td>" +
        (if .rwx then "<span class=\"badge warn\">" + ((.accessModes | join(", ")) | h) + "</span>"
         else "<span class=\"badge ok\">" + ((if ((.accessModes // []) | length) == 0 then "unknown" else (.accessModes | join(", ")) end) | h) + "</span>" end) +
        "</td><td><code>" + ((.storageClass // "\u2014") | h) + "</code>" +
        (if .storageClassFromDefault then " <span class=\"badge info\">cluster default</span>" else "" end) +
        "</td><td>" + (if (.provisioner // null) == null then "<em>not readable</em>" else "<code>" + (.provisioner | h) + "</code>" end) +
        "</td><td>" +
        (if .sharedFilesystemBackend == true then "<span class=\"badge warn\">shared filesystem</span>"
         elif .sharedFilesystemBackend == false then "<span class=\"badge ok\">dedicated</span>"
         else "<span class=\"badge info\">unknown</span>" end) +
        "</td><td>" + ((.capacity // "N/A") | h) + "</td></tr>"
      ] | join("")) +
      "</tbody></table>" +
      (if ((.k10InfraVolumes.scope // "") | test("known-name")) then
        "<div class=\"info-box\">\u2139 Helm labels were absent on these PVCs (operator install, or labels stripped), so scoping fell back to the canonical K10 PVC name list. Verify the list matches this deployment before acting on a finding.</div>"
       else "" end)
     end) +
    (if ((.k10InfraVolumes.excludedCount // 0) > 0) then
      "<h3>Out of scope (" + ((.k10InfraVolumes.excludedCount) | tostring) + " other PVC(s) in the namespace)</h3>
       <table><thead><tr><th>PVC</th><th>Access Modes</th><th>StorageClass</th><th>Why it is not assessed</th></tr></thead><tbody>" +
      ([.k10InfraVolumes.excluded[]? |
        "<tr><td><strong>" + (.name | h) + "</strong></td><td>" + ((if ((.accessModes // []) | length) == 0 then "unknown" else (.accessModes | join(", ")) end) | h) +
        "</td><td><code>" + ((.storageClass // "\u2014") | h) + "</code></td><td>" + ((.reason // "") | h) + "</td></tr>"
      ] | join("")) +
      "</tbody></table>"
     else "" end)
  else "" end)
+ "

<!-- Storage Repository Maintenance -->
<h2"
# The sidebar counts the badges of a section, and this one shows several per
# repository: its status, the summary counts of those statuses, and the
# deleted and profile mismatch markers. Counted as badges, two critical
# repositories read as three. So the heading carries the repositories at each
# level, from the statusLevel the rows print, and the sidebar prints those.
+ (if ([.storageRepositories.items[]? | has("statusLevel")] | any) then
     # statusLevel counts each repository once, which is what the badge sweep
     # got wrong. But it counts only the STATUS. profileMismatch deliberately
     # does not feed status or severity, so an OK repository with a repointed
     # profile renders warn badges in the section while the sidebar said the
     # section had nothing amber. Cross-cutting warn-badged context rows have
     # to be added back, without double-counting a repository whose status is
     # already warn or error.
     ([.storageRepositories.items[] | select(.statusLevel == "error")] | length) as $crit
     | ([.storageRepositories.items[] | select(.statusLevel == "warn")] | length) as $warn
     | ([.storageRepositories.items[]
         | select((.profileMismatch == true)
                  and (.statusLevel != "warn") and (.statusLevel != "error"))] | length) as $ctxWarn
     | " data-crit=\"" + ($crit | tostring)
     + "\" data-warn=\"" + (($warn + $ctxWarn) | tostring) + "\""
   else "" end)
+ ">\uD83D\uDCBE Repository Maintenance</h2>
     <p class=\"section-description\">Full maintenance reclaims the space held by deleted snapshots and compacts the indexes. <strong>Nothing here means a backup has been lost</strong> &mdash; what suffers is storage cost and the speed of exports, imports and restores.</p>
     <p class=\"section-description\">Missed runs compound: a bigger backlog makes a longer run, and a run outliving the process timeout (10h unless the repository overrides it) is killed partway, leaving more behind again. Status comes from evidence a run <strong>succeeded</strong>, not from the newest timestamp &mdash; a failed run records nothing, so the last success keeps its timestamp and looks fresh.</p>
     <ul class=\"section-description\" style=\"margin-top:-0.6rem;padding-left:1.4rem;\">
       <li><strong>OK - maintained N days ago</strong> <code>OK</code> &mdash; succeeded within " + ((.storageRepositories.maintenanceThresholdDays // 7) | tostring) + " days.</li>
       <li><strong>FAILING - last run failed, last success N days ago</strong> <code>FAILING</code> &mdash; newest attempt failed, backlog still small. Read the reason under the status.</li>
       <li><strong>FAILING_STALE - run failed, no success in N days</strong> <code>FAILING_STALE</code> &mdash; no recent success. Critical while unreclaimed space can still grow; a quiet one is a warning, with the reason under its status. Usually the maintenance pod cannot start or finish, or the repository is unreachable.</li>
       <li><strong>OVERDUE - N cycles past due, no maintenance running</strong> <code>OVERDUE</code> &mdash; a cycle passed with no attempt recorded, so there is no failure to find. Check K10 is scheduling, and whether the repository is still used.</li>
       <li><strong>STALE - last success N days ago</strong> <code>STALE</code> &mdash; last success older than " + ((.storageRepositories.maintenanceThresholdDays // 7) | tostring) + " days, nothing failed. Start with whether its exports still run.</li>
       <li><strong>NEVER RAN</strong> <code>NEVER_RAN</code> &mdash; readable history with no run in it. A warning until the first run is overdue; after that it can earn a CRITICAL. Overdue means older than one full maintenance interval, or a full interval past its scheduled time, and never while a maintenance pod is running for it.</li>
       <li><strong>DISABLED</strong> <code>DISABLED</code> &mdash; off in the Kasten spec (<code>spec.disableMaintenance</code>). Space is never reclaimed while off. The Kopia full-maintenance switch does not count: K10 runs full maintenance regardless, and the row says so.</li>
       <li><strong>IDLE - parked by K10</strong> <code>IDLE</code> &mdash; after five clean cycles since the last write, K10 stops scheduling a repository until data is written to it again. Not a fault, and the lapsed schedule that follows is what parking looks like. <strong>IDLE - stranded content</strong> is the same state with unreclaimed space still held &mdash; no snapshot left, most of the store unreferenced, or content marked unused &mdash; that nothing reclaims until the next write.</li>
       <li><strong>READ ONLY - maintained by the source cluster</strong> <code>READ_ONLY</code> &mdash; Kasten excludes read-only repositories from background processing, so maintenance never runs and no history is correct. These are imports: this cluster reads another cluster&rsquo;s exports from them, and the source cluster owns the maintenance. Nothing to do.</li>
       <li><strong>NOT ASSESSED</strong> <code>UNKNOWN</code> &mdash; something needed could not be read. <strong>Not the same as healthy.</strong> Three causes: neither the run nor the task history recorded an outcome; a run succeeded but nothing can date it; or the repository is past due by a full cycle and the pod list could not be read, so whether a run is in flight is unknown. The last of those has a recent success behind it &mdash; it is the schedule that could not be checked, not the maintenance.</li>
     </ul>
     <p class=\"section-description\"><strong>Profile mismatch</strong> means the repository refers to a profile that no longer points where the repository actually sits &mdash; typically a profile repointed at a new bucket or share, leaving the older repositories behind. It will not be processed: a repository is reached only through the profile it refers to, so another profile pointing at the same target does not help. Maintenance on it can never succeed again, and it needs manual cleanup. Whether the old bucket or share still exists is <strong>not</strong> something this tool checks, so confirm nothing in it is still needed before deleting, or open a support case &mdash; these hold backup data.</p>
     <p class=\"section-description\"><strong>Stale is not the same as inactive.</strong> <em>Stale</em> means maintenance has not <strong>succeeded</strong> within " + ((.storageRepositories.maintenanceThresholdDays // 7) | tostring) + " days. <em>Inactive</em> (the Last Data Write column) means no <strong>data</strong> has been written within " + ((.storageRepositories.inactiveThresholdDays // 30) | tostring) + " days &mdash; maintenance does not touch that timestamp. A repository can be either, both or neither, and a stale repository that is <strong>still being written to</strong> is the one worth acting on.</p>
     <p class=\"section-description\"><strong>How loud is it?</strong> A failure earns a critical while unreclaimed space can still grow: the repository is still being written to, its last write cannot be dated, a live policy can retire restore points in it, or a restore point in it has an expiry date. Each retirement, by a policy run or at an expiry date, leaves space that only maintenance reclaims. One thing outranks a recent write: a storage scan after the last write that counts no snapshot left &mdash; nothing is left to retire, and the next export makes the repository active again. A quiet repository (no data written for " + ((.storageRepositories.inactiveThresholdDays // 30) | tostring) + "+ days, or whose owner is gone where the write cannot be dated) drops to a warning only when the record proves nothing more accumulates: every restore point has retired (counted after the last write), no restore point references its namespace any more, retirement cannot reach it because its profile is gone or points elsewhere, or no live policy retires restore points in it and none of its restore points has an expiry date &mdash; a deleted or paused policy retires nothing, and an on-demand policy has no retention. The reason is printed under the repository. A repository that has never been written to is quiet but not cleanup &mdash; its first export has produced nothing. Anything the record cannot establish keeps the critical.</p>
     <p class=\"section-description\">Durations exclude time spent queued.</p>"
+ (if .storageRepositories then
    # "None readable" is not "none exist". Branching on total alone rendered
    # "not using exports or imports" on a cluster whose /details subresource
    # was denied -- the exact false, confident sentence the #46 review caught
    # on a cluster that had two repositories, and it contradicted the
    # best-practice row one screen above, which says NOT ASSESSED. The
    # `listed` count has existed since v2.4; nothing was reading it here.
    # The preconditions KDL.sh published, at the top of the section whatever
    # follows -- the DR ownership block, the k10-features flag, or a read that
    # could not tell. The terminal prints the same sentences.
    ([ .storageRepositories.summary.preconditionNotes[]?
       | "<div class=\"" + (if .level == "warn" then "warning-box" else "info-box" end) + "\">" + (.text | h) + "</div>" ]
     | join(""))
    + (if ((.storageRepositories.summary.message? // null) | type) == "string" then
      # The message KDL.sh published for a section with nothing to count:
      # nothing listed, or nothing that answered. The terminal prints the same.
      "<div class=\"info-box\">" + (.storageRepositories.summary.message | h) + "</div>"
    elif ((.storageRepositories.total // 0) == 0) and ((.storageRepositories.listed // 0) > 0) then
      "<div class=\"info-box\"><strong>Not assessed.</strong> The cluster listed "
      + ((.storageRepositories.listed) | tostring)
      + " storage repository/repositories, but none of them returned its <code>/details</code> subresource, so nothing about their maintenance could be read &mdash; this is <strong>not</strong> a clean result and <strong>not</strong> an absence of repositories. Check the RBAC rule for <code>repositories.kio.kasten.io storagerepositories/details</code>, or whether this Kasten is older than the subresource.</div>"
    elif (.storageRepositories.total // 0) == 0 then
      "<div class=\"info-box\">No Storage Repositories found (not using exports or imports)</div>"
    else
      "<div class=\"grid-2\">"
      + (if ((.storageRepositories.summary // null) | type) == "object" then
          # The summary KDL.sh published: the labels, counts and notes the
          # terminal prints, in the same order. The cards after the else are
          # kept for reports that predate it.
          (.storageRepositories.summary) as $sm
          | # A row or part that carries a category key (KDL.sh publishes one per
            # row, the same key each repository row is tagged with) filters the
            # repository table when clicked. A report without keys renders as before.
            def catattr: if (.key // null) != null
                then " data-cat=\"" + (.key | h) + "\" role=\"button\" tabindex=\"0\" title=\"Click to filter the table to these repositories\""
                else "" end;
            def catcls: if (.key // null) != null then " stat-click" else "" end;
            def srow: "<div class=\"stat-row" + catcls + "\"" + catattr + "><span class=\"stat-label\">" + (.label | h)
                + "</span><span class=\"stat-value\"><span class=\"badge "
                + ((.level // "info") | if IN("error", "warn", "info", "ok") then . else "info" end)
                + "\">" + (.count | tostring) + "</span></span></div>";
            # A part is a breakdown of the row above it and the parts sum to
            # that row, so an informational part carries no badge. Any other
            # level keeps its badge: a part never loses its level.
            def prow: "<div class=\"stat-row stat-part" + catcls + "\"" + catattr + "><span class=\"stat-label\">" + (.label | h)
                + "</span><span class=\"stat-value\">"
                + (if (.level // "info") == "info" then (.count | tostring)
                   else "<span class=\"badge " + (.level | if IN("error", "warn", "ok") then . else "info" end)
                        + "\">" + (.count | tostring) + "</span>" end)
                + "</span></div>";
            "
       <div class=\"card\">
        <div class=\"stat-group\" style=\"margin-top:0;\">Maintenance status</div>
        <div class=\"stat-row stat-total\"><span class=\"stat-label\">" + (($sm.total.label // "") | h)
            + "</span><span class=\"stat-value\">" + (($sm.total.value // "") | tostring | h) + "</span></div>"
            + "<div class=\"stat-group\">" + (($sm.statusNote // "") | h) + "</div>"
            + ([ $sm.status[]? | srow ] | join(""))
            + "</div>"
            + (if (($sm.context // []) | length) > 0 then
                 "<div class=\"card\"><div class=\"stat-group\" style=\"margin-top:0;\">Repository context</div>"
                 + ([ $sm.context[]?
                      | (srow
                         + (if (.note // null) != null
                            then "<div class=\"muted\" style=\"font-size:11px;margin:2px 0 6px\">" + (.note | h) + "</div>"
                            else "" end)) as $head
                      | if ((.parts // []) | length) > 0
                        then "<div class=\"stat-branch\">" + $head
                             + "<div class=\"stat-parts\">" + ([ .parts[] | prow ] | join("")) + "</div></div>"
                        else $head end ] | join(""))
                 + "<p class=\"section-description\" style=\"margin:0.8rem 0 0;font-size:0.78rem;\">"
                 + (($sm.contextNote // "") | h) + "</p></div>"
               else "" end)
        else
      "
       <div class=\"card\">
        <div class=\"stat-group\" style=\"margin-top:0;\">Maintenance status</div>
        <div class=\"stat-row stat-total\"><span class=\"stat-label\">Total Repositories</span><span class=\"stat-value\">"
        + ((.storageRepositories.total // 0) | tostring)
        + (if ((.storageRepositories.listed // 0) > (.storageRepositories.total // 0))
           then " <span class=\"badge info\">of " + ((.storageRepositories.listed) | tostring) + " listed \u2014 " + (((.storageRepositories.listed) - (.storageRepositories.total)) | tostring) + " unreadable</span>"
           else "" end)
        + "</span></div>"
        + "<div class=\"stat-group\">Every repository counted once \u2014 adds up to the total</div>"
        + (if (.storageRepositories.failingStaleCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Run failed, no recent success</span><span class=\"stat-value\"><span class=\"badge error\">" + ((.storageRepositories.failingStaleCount) | tostring) + "</span></span></div>"
          else "" end)
        + (if (.storageRepositories.failingCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Run failed, success still recent</span><span class=\"stat-value\"><span class=\"badge warn\">" + ((.storageRepositories.failingCount) | tostring) + "</span></span></div>"
          else "" end)
        + (if staleCountOf(.storageRepositories) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Stale (> 7 days)</span><span class=\"stat-value\"><span class=\"badge warn\">" + (staleCountOf(.storageRepositories) | tostring) + "</span></span></div>"
          else "" end)
        + (if (.storageRepositories.overdueCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Past due, no maintenance running</span><span class=\"stat-value\"><span class=\"badge warn\">" + ((.storageRepositories.overdueCount) | tostring) + "</span></span></div>"
          else "" end)
        # Two rows where the counts are published, one where they are not, so
        # an older report still renders and the rows still sum to the total.
        + (if (.storageRepositories | has("neverRanDueCount")) then
            (if (.storageRepositories.neverRanDueCount // 0) > 0 then
               "<div class=\"stat-row\"><span class=\"stat-label\">Never ran</span><span class=\"stat-value\"><span class=\"badge error\">" + ((.storageRepositories.neverRanDueCount) | tostring) + "</span></span></div>"
             else "" end)
            + (if (.storageRepositories.neverRanNotDueCount // 0) > 0 then
               "<div class=\"stat-row\"><span class=\"stat-label\">Never ran \u2014 first run not yet overdue</span><span class=\"stat-value\"><span class=\"badge info\">" + ((.storageRepositories.neverRanNotDueCount) | tostring) + "</span></span></div>"
             else "" end)
           elif (.storageRepositories.neverRanCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Never ran</span><span class=\"stat-value\"><span class=\"badge error\">" + ((.storageRepositories.neverRanCount) | tostring) + "</span></span></div>"
          else "" end)
        # Two rows for IDLE where the counts are published: the stranded
        # subset is the finding, the rest are parked and fine. Together they
        # are idleCount, so the rows still sum to the total.
        + (if (.storageRepositories.idleStrandedCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Idle, stranded content</span><span class=\"stat-value\"><span class=\"badge warn\">" + ((.storageRepositories.idleStrandedCount) | tostring) + "</span></span></div>"
          else "" end)
        + ((((.storageRepositories.idleCount // 0) - (.storageRepositories.idleStrandedCount // 0))) as $plainIdle
           | if $plainIdle > 0 then
               "<div class=\"stat-row\"><span class=\"stat-label\">Idle \u2014 parked by K10</span><span class=\"stat-value\"><span class=\"badge info\">" + ($plainIdle | tostring) + "</span></span></div>"
             else "" end)
        + (if (.storageRepositories.disabledCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Disabled</span><span class=\"stat-value\"><span class=\"badge warn\">" + ((.storageRepositories.disabledCount) | tostring) + "</span></span></div>"
          else "" end)
        + (if (.storageRepositories.ageUnknownCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Not assessed</span><span class=\"stat-value\"><span class=\"badge info\">" + ((.storageRepositories.ageUnknownCount) | tostring) + "</span></span></div>"
          else "" end)
        + (if (.storageRepositories | has("okCount")) then
            "<div class=\"stat-row\"><span class=\"stat-label\">OK</span><span class=\"stat-value\"><span class=\"badge ok\">" + ((.storageRepositories.okCount) | tostring) + "</span></span></div>"
          else "" end)
        # The v2.4 "Never Ran" and "Disabled" rows used to sit here. They now
        # have rows of their own above, reading the same two counts, and
        # leaving both pairs in printed each of them TWICE - 16 badges against
        # a total of 13, directly under a caption that promises "every
        # repository counted once, adds up to the total". The summary card not
        # reconciling is one of the defects this work set out to fix, so
        # re-introducing it here was the worst possible place for it.
        + (if (.storageRepositories.readOnlyCount // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Read-only — maintained by the source cluster</span><span class=\"stat-value\"><span class=\"badge info\">" + ((.storageRepositories.readOnlyCount // 0) | tostring) + "</span></span></div>"
          else "" end)
        # The status card ends here. The cross-cutting counts get their OWN
        # card, because in one list they read as part of the breakdown and a
        # reader tries to add 161 into a total of 162. They are facts about
        # some of the repositories already counted opposite, not more of them.
        #
        # The whole second card is conditional: an empty card titled
        # "Repository context" is worse than no card. has() rather than a
        # count, so a report predating these fields says nothing rather than
        # claiming zero.
        + "</div>"
        # PAIR. This condition opens the card and an identical copy below
        # closes it, so a term added to one must be added to the other or the
        # card opens without closing. profileMismatchCount was added to the
        # rows in 2e84d89 and to neither condition, so a report whose only
        # cross-cutting fact was a mismatch rendered that row inside the
        # Maintenance status card instead -- under a caption promising the
        # rows add up to the total, which a cross-cutting count does not.
        + (if (((.storageRepositories.inactiveCount // 0) + (.storageRepositories.unusedCount // 0)
                + (.storageRepositories.orphanedCount // 0)
                + (.storageRepositories.profileMismatchCount // 0)) > 0)
           then "<div class=\"card\"><div class=\"stat-group\" style=\"margin-top:0;\">Repository context</div>"
           else "" end)
        + (if (.storageRepositories | has("inactiveCount")) and ((.storageRepositories.inactiveCount // 0) > 0) then
            "<div class=\"stat-row\"><span class=\"stat-label\">No data written in " + ((.storageRepositories.inactiveThresholdDays // 30) | tostring) + "+ days</span><span class=\"stat-value\"><span class=\"badge info\">" + ((.storageRepositories.inactiveCount) | tostring) + "</span></span></div>"
          else "" end)
        + (if (.storageRepositories | has("unusedCount")) and ((.storageRepositories.unusedCount // 0) > 0) then
            # State, NOT advice. "Safe to delete" was the first wording and it
            # was wrong: on a live cluster all four such repositories were
            # import paths whose profile AND policy still existed, so they are
            # configured imports that never received anything, not leftovers.
            # Whether a repository can be removed depends on who still points
            # at it, which the Profile and Policy columns show per row.
            # Say WHY, when the data says why. An import that has received
            # nothing is mundane; an empty export repository is not, so the
            # qualifier is derived rather than assumed.
            "<div class=\"stat-row\"><span class=\"stat-label\">Never written to since creation"
            + ((.storageRepositories.unusedReadOnlyCount // 0) as $uro
               | if $uro <= 0 then ""
                 elif $uro == (.storageRepositories.unusedCount // 0) then " \u2014 all read-only imports, nothing received yet"
                 else " (" + ($uro | tostring) + " read-only imports)" end)
            + "</span><span class=\"stat-value\"><span class=\"badge info\">" + ((.storageRepositories.unusedCount) | tostring) + "</span></span></div>"
          else "" end)
        + (if (.storageRepositories | has("profileMismatchCount")) and ((.storageRepositories.profileMismatchCount // 0) > 0) then
            "<div class=\"stat-row\"><span class=\"stat-label\">Profile no longer points here \u2014 needs manual cleanup</span><span class=\"stat-value\"><span class=\"badge warn\">" + ((.storageRepositories.profileMismatchCount) | tostring) + "</span></span></div>"
          else "" end)
        # One row per way an owner is lost, worded exactly as the terminal
        # lines are. One label for all of them read as "deleted" when most
        # were not. A report from before the split keeps the old row: then,
        # orphaned meant only a deleted profile or policy.
        + (if (.storageRepositories | has("orphanedOwnerDeletedCount")) then
            ([["Profile/policy deleted", .storageRepositories.orphanedOwnerDeletedCount],
              ["Policy no longer exports to this profile", .storageRepositories.orphanedStoppedExportingCount],
              ["Namespace deleted", .storageRepositories.orphanedNamespaceDeletedCount],
              ["Namespace deleted and recreated with the same name (UID changed)", .storageRepositories.orphanedNamespaceRecreatedCount]]
             | map(select((.[1] // 0) > 0)
                   | "<div class=\"stat-row\"><span class=\"stat-label\">" + .[0] + "</span><span class=\"stat-value\"><span class=\"badge info\">" + (.[1] | tostring) + "</span></span></div>")
             | join(""))
          elif (.storageRepositories | has("orphanedCount")) and ((.storageRepositories.orphanedCount // 0) > 0) then
            "<div class=\"stat-row\"><span class=\"stat-label\">Profile or policy since deleted</span><span class=\"stat-value\"><span class=\"badge info\">" + ((.storageRepositories.orphanedCount) | tostring) + "</span></span></div>"
          else "" end)
        # Says outright what the two cards are to each other, for a reader
        # who sees 161 beside a total of 162 and starts adding. Names the
        # other card rather than pointing at it: grid-2 collapses to one
        # column on narrow screens, where "opposite" would be wrong.
        + (if (((.storageRepositories.inactiveCount // 0) + (.storageRepositories.unusedCount // 0)
                + (.storageRepositories.orphanedCount // 0)
                + (.storageRepositories.profileMismatchCount // 0)) > 0)
           then "<p class=\"section-description\" style=\"margin:0.8rem 0 0;font-size:0.78rem;\">Already counted under Maintenance status \u2014 not extra repositories.</p></div>"
           else "" end)
        end)

      + "</div>
      <table data-cat-table=\"1\">
        <thead><tr><th>Repository Name</th><th>Application</th><th>Type</th><th>Profile</th><th>Policy</th><th>Bucket/Share</th><th>Status</th><th>Last Full Maintenance</th><th>Last Data Write</th><th>Duration</th></tr></thead>
        <tbody>" +
      # Errors first, then warnings, then the rest: what an auditor reads this
      # table for is what is failing, and on a cluster with dozens of idle or
      # read-only repositories it sat on page two. A warn-badged profile
      # mismatch ranks with the warnings, as the sidebar counts it. sort_by is
      # stable, so the collection order holds within each level.
      ([.storageRepositories.items // [] | sort_by(
          if .statusLevel == "error" then 0
          elif .statusLevel == "warn" or .profileMismatch == true then 1
          else 2 end)[] |
        "<tr data-cats=\"" + ((.categories // []) | join(" ") | h) + "\"><td><code>" + (.name | h) + "</code></td>" +
        # The repository name is a generated suffix and identifies nothing a
        # reader can act on. The application and the policy do: "this failing
        # repository belongs to the mysql backup policy" is the sentence that
        # leads somewhere. Both come from labels, both may legitimately be absent
        # (an on-demand export has no policy), so em-dash rather than a guess.
        "<td>" + (if .appName then (.appName | h) else "\u2014" end) + "</td>" +
        "<td>" + (.contentType | h) + "</td>" +
        # Profile, with the DIRECTION when it is an import: an import
        # repository is this cluster reading the exports of another, so it is
        # never maintained here and an empty history is correct, not a gap.
        # Marked "deleted" when the name no longer resolves -- that is why
        # maintenance fails with "failed to fetch K10 profile and the
        # location", and it is the difference between fix it and delete it.
        "<td>" + (if (.exportProfile // .importProfile) then
                    ((.exportProfile // .importProfile) | h)
                    + (if .repositoryRole == "import" then " <span class=\"badge info\">import</span>" else "" end)
                    + (if .profileMissing == true then " <span class=\"badge warn\">deleted</span>" else "" end)
                    # The profile exists but no longer points where this
                    # repository lives, so the name alone looks healthy.
                    + (if .profileMismatch == true then " <span class=\"badge warn\">profile mismatch</span>" else "" end)
                  elif .profile != "N/A" then (.profile | h)
                  else "\u2014" end) + "</td>" +
        # A volumedata label names only the first writer, and other policies
        # can share the repository (#66), so its deletion is no lost owner.
        "<td>" + (if .policyName then
                    (.policyName | h)
                    + (if .contentType == "volumedata" then
                         (if .policyMissing == true then " <span class=\"badge info\" title=\"The policy label names only the first policy that wrote here. Other policies can share this repository.\">first writer, deleted</span>" else "" end)
                       elif .policyMissing == true then " <span class=\"badge warn\">deleted</span>"
                       else "" end)
                  else "\u2014" end) + "</td>" +
        # cluster-supplied: escaped at the boundary (see the escape step before the render).
        # "Bucket/Share", because a FileStore repository names a PVC backing an
        # NFS or SMB share, not a bucket, and the header has to be true for
        # every row. An object store needs no qualifier -- it is the common
        # case and the header already says bucket -- so the bracket is added
        # only when the target is something else.
        #
        # The bracket names the LOCATION TYPE and the kind of name, not the
        # protocol: claimName says nothing about NFS vs SMB (that is the
        # PV/StorageClass), and the distinction does not change what a reader
        # does about it.
        #
        # Three-state on locationType: an unreadable one stays silent rather
        # than defaulting to ObjectStore.
        "<td>" + (if .target then
                    (.target | h)
                    + (if .locationType == null or .locationType == "ObjectStore" then ""
                       elif .locationType == "FileStore" then " (FileStore PVC Claim Name)"
                       else " (" + (.locationType | h) + ")"
                       end)
                  else "\u2014" end) + "</td>" +
        "<td>" + (
          # Ages carry two decimals from v2.5.1 so the 7-day threshold compares
          # exactly; one decimal is enough to read. Older reports hold whole
          # numbers and round to themselves, so this renders both.
          (if .daysSinceLastMaintenance == null then "unknown"
           else (((.daysSinceLastMaintenance * 10) | round) / 10 | tostring) end) as $ageShown |
          # successAgeDays IS the number the staleness verdict was computed
          # from, published by KDL.sh for exactly that reason; the fallback
          # keeps reports that predate it rendering.
          ((if (. | has("successAgeDays")) then .successAgeDays
            else .daysSinceLastSuccess end)) as $succAge |
          # null, not the word "never": an undatable success and one that
          # never happened are different things, and FAILING_STALE covers
          # both -- the ladder reaches it when an attempt failed and no
          # success is recorded inside the threshold, whether or not one
          # exists further back. Saying "never" asserts the stronger of the
          # two, and "no success for never" is not a sentence either. The
          # terminal already said "an unknown number of days" for the same
          # repository; the phrase below is that one, so the two outputs
          # cannot read differently.
          (if $succAge == null then null
           else ((($succAge * 10) | round) / 10 | tostring) + "d" end) as $succShown |
          (if $succShown == null then "an unknown number of days"
           else $succShown end) as $succPhrase |
          if ((.statusLabel // null) | type) == "string" then
            # The label and colour KDL.sh published (statusLabel, statusLevel):
            # the words the terminal prints in its brackets. The chain after
            # this branch renders reports that predate them.
            "<span class=\"badge " + ((.statusLevel // "info") | if IN("error", "warn", "info", "ok") then . else "info" end)
            + "\">" + (.statusLabel | h) + "</span>"
          elif .status == "DISABLED" then
            # Amber, not red. Disabled maintenance drives the section to
            # PARTIAL, which is a warning, and both the card two sections up
            # and the terminal already said amber -- this row was the only
            # place the same repository looked critical. Space not being
            # reclaimed is worth a line, not an alarm, and someone turned it
            # off deliberately.
            "<span class=\"badge warn\">Disabled</span>"
          elif .status == "NEVER_RAN" then
            # Red only once the first run was actually due. A repository
            # created an hour ago has an empty history because nothing has
            # been scheduled yet, which the legend three sections up calls
            # normal -- and this badge called it an error on the same page.
            # firstRunDue is computed once in KDL.sh against the schedule and
            # read here; deriving it again from daysSinceCreation would be the
            # second copy that drifts.
            # Three readings, not two. firstRunDue is false both when the
            # first run has not come round yet AND while it is executing --
            # the guard that stops a run in flight counting as late. Calling
            # a run that is happening right now "not due yet" is wrong in the
            # one place the reader can see which it is.
            (if .firstRunDue == false and .maintenanceRunning == true
             then "<span class=\"badge info\">Never ran \u2014 first run in progress</span>"
             elif .firstRunDue == false
             then "<span class=\"badge info\">Never ran \u2014 first run not yet overdue</span>"
             else "<span class=\"badge error\">Never Ran</span>" end)
          # "Run failed" is only true when something reported a failure. A run
          # that merely came up short of the expected task set sets
          # lastRunSucceeded false with lastRunFailedTasks EMPTY and no error
          # anywhere -- the row then said "Run failed" while the same object
          # said nothing had failed, which is #47's own caveat: Kopia does not
          # run every full sub-task every cycle. Say what the data says.
          elif .status == "FAILING_STALE" then
            # "no successful run on record" only where the record says so, the
            # same test the terminal applies.
            ((if ($succShown == null) and (.successOnRecord == false) then "no successful run on record"
              else "no success for " + $succPhrase end) as $noSucc
             | (if ((.lastRunFailedTasks // []) | length) == 0
                   and ((.procedureError // .lastRunError) == null)
                   and (.lastRunComplete == false) then
                  "<span class=\"badge error\">Run incomplete \u2014 " + $noSucc + "</span>"
                else
                  "<span class=\"badge error\">Run failed \u2014 " + $noSucc + "</span>"
                end))
          elif .status == "FAILING" then
            (if ((.lastRunFailedTasks // []) | length) == 0
                and ((.procedureError // .lastRunError) == null)
                and (.lastRunComplete == false) then
               # expectedTaskCount is a FLOOR -- the tasks present in >=90% of
               # this repository own recent runs -- and it excludes the pair
               # that alternates day by day. lastRunTaskCount counts every task
               # that ran, alternating one included. So a run missing a
               # required task can still meet or exceed the floor, and printing
               # the fraction then gives "8 of 8" or "9 of 8": a mistake to any
               # reader, and the exact shape the house rule forbids. The count
               # is only evidence while it is BELOW the floor.
               "<span class=\"badge warn\">Run incomplete"
               + (if (.lastRunTaskCount != null) and (.expectedTaskCount != null)
                     and (.lastRunTaskCount < .expectedTaskCount)
                  then " (" + (.lastRunTaskCount | tostring) + " of "
                       + (.expectedTaskCount | tostring) + " expected tasks)"
                  else " \u2014 a required task did not run" end)
               + " \u2014 last success " + $succPhrase + " ago</span>"
             else
               "<span class=\"badge warn\">Run failed \u2014 last success " + $succPhrase + " ago</span>"
             end)
          elif .status == "OVERDUE" then
            "<span class=\"badge warn\">Past due ("
            + ((((.overdueIntervals // 0) * 10 | round) / 10) | tostring)
            + " cycle" + (if (((.overdueIntervals // 0) * 10 | round) / 10) == 1 then "" else "s" end) + ")</span>"
          elif .status == "STALE" then
            # The success age, not the maintenance age. STALE is DEFINED by the
            # first and the legend above says so, but this rendered the second
            # -- and where the newest recorded run is not the newest successful
            # one the two are different numbers. AMBER, from a pre-2.6 report,
            # has no success age at all, so it keeps the only one it has.
            # Both ages can be absent at once, and "unknown" + "d" is the
            # unknownd defect the OK branch below was fixed for. Same guard,
            # applied to the siblings this time rather than only to the site
            # that was screenshotted.
            "<span class=\"badge warn\">Stale (last success "
            + (if $succAge != null then $succShown
               elif $ageShown == "unknown" then "an unknown number of days"
               else $ageShown + "d" end)
            + " ago)</span>"
          elif .status == "AMBER" then
            (if $ageShown == "unknown" then "<span class=\"badge warn\">Stale (age unknown)</span>"
             else "<span class=\"badge warn\">Stale (" + $ageShown + "d)</span>" end)
          elif .status == "READ_ONLY" then
            "<span class=\"badge info\">Read-only \u2014 source cluster maintains</span>"
          elif .status == "IDLE" then
            # Amber only for stranded content, the one part that is a finding;
            # the sentence under the badge says how much and why it stays.
            (if .idleStranded == true then "<span class=\"badge warn\">Idle \u2014 stranded content</span>"
             else "<span class=\"badge info\">Idle \u2014 parked by K10</span>" end)
          elif .status == "UNKNOWN" then
            "<span class=\"badge info\">Not assessed</span>"
          elif .status == "OK" then
            # Never "OK (unknownd)": the age is appended to a string that is
            # the word "unknown" when it could not be computed. The gate
            # asserts OK is unreachable without an age, so this is a belt on
            # top of braces -- but a nonsense label in the one column a
            # reader scans is worth the two lines.
            (if $ageShown == "unknown" then "<span class=\"badge ok\">OK</span>"
             else "<span class=\"badge ok\">OK (" + $ageShown + "d)</span>" end)
          else
            # NOT a fallback to OK. This chain used to end in the OK badge, so
            # READ_ONLY -- a status added to KDL.sh but not here -- rendered
            # every import repository as "OK (unknownd)": a state the renderer
            # had never heard of, shown as healthy. Any status this renderer
            # does not know now shows itself instead, which is ugly on purpose
            # and impossible to mistake for a pass.
            "<span class=\"badge info\">" + (.status | tostring | h) + "</span>"
          end
          # The reason, where there is one. For a launch failure this string is
          # the most actionable line in the whole report, and until now it
          # existed only in the JSON. procedureError first: it describes the
          # run K10 itself judged, where lastRunError is one task inside a run.
          # cluster-supplied text: escaped at the boundary (see the escape step before the render).
          + ((.procedureError // .lastRunError) as $err
             | if ($err != null) and (.status | IN("FAILING","FAILING_STALE","NEVER_RAN")) then
                 "<div class=\"muted\" style=\"font-size:11px;margin-top:4px\">" + ($err | h) + "</div>"
               else "" end)
          # The sentences KDL.sh published for this row, printed verbatim so the
          # three outputs cannot word them differently: the cause the error
          # names, then what the K10 scheduler will and will not do about it.
          # Reports that predate them carry neither key and print nothing.
          + ([ .rowNotes[]? | select(type == "string" and . != "")
               | "<div class=\"muted\" style=\"font-size:11px;margin-top:4px\">" + (. | h) + "</div>" ]
             | join(""))
        ) + "</td>" +
        "<td>" + (if .lastFullMaintenanceTime then (.lastFullMaintenanceTime | tostring | split("T")[0] + " " + split("T")[1] | split("Z")[0]) else "\u2014" end) + "</td>" +
        # Beside the maintenance date on purpose: the two ages are what tell
        # STALE apart from INACTIVE, and they measure different things.
        # STALE  = maintenance has not SUCCEEDED in maintenanceThresholdDays.
        # IDLE   = no DATA has been written in inactiveThresholdDays, from
        #          modifiedTime, which maintenance does not bump.
        # A repository can be any combination of the two, and "stale but
        # still being written to" is the one that earns a critical.
        "<td>" + (if .daysSinceLastWrite == null then "\u2014"
                  else (((.daysSinceLastWrite * 10) | round) / 10 | tostring) + "d"
                       + (if .inactive == true then " <span class=\"badge info\">idle</span>" else "" end)
                  end) + "</td>" +
        # The inner MaintenanceRun command window. The v2.4 field it falls back
        # to is completedTime - scheduledTime, which absorbs queue time and
        # goes negative on a hand-triggered run; kept only for reports that
        # predate the command window being collected.
        # The command window first, the task span second. Both are the
        # execution window with queue time excluded; the command window is the
        # more precise of the two but comes from a procedure record that a busy
        # repository evicts within hours, and publishing only that left this
        # column empty on most rows of a large estate. The task span is what
        # #48 asked for and exists wherever task history does.
        "<td>" + (((if has("lastRunDurationHuman") then
                      (if .lastRunDurationHuman != null then .lastRunDurationHuman
                       else .lastRunSpanHuman end)
                    else .lastFullMaintenanceDurationHuman end) // "\u2014")) + "</td></tr>"
      ] | join("")) +
      "</tbody>
      </table>"
    end)
    # The gate rules and scheduler states behind the codes in the table, from the
    # catalogues KDL.sh published. A report from an older KDL carries the prose
    # severityGateNote instead: shown whole, in a closed details element.
    + ((.storageRepositories.items // []) as $it
       | if ($it | type) != "array" then ""
         else
           rulesCard("Severity gate rules in this report"; .storageRepositories.severityGateRules;
                     [ $it[]? | (.quietReason, .activeReason) | select(type == "string") ])
           + rulesCard("K10 scheduler states in this report"; .storageRepositories.schedulerStateRules;
                       [ $it[]? | .k10SchedulerState | select(type == "string") ])
           + (if ((.storageRepositories | has("severityGateRules")) | not)
                 and ((.storageRepositories.severityGateNote // null) | type) == "string"
                 and (.storageRepositories.severityGateNote != "") and ($it | length) > 0 then
                "<div class=\"card\" style=\"margin-top:1rem;\"><details><summary style=\"cursor:pointer;\">Severity gate rules (prose, from an older report)</summary>"
                + "<div style=\"color:var(--text-muted);font-size:0.78rem;margin-top:0.4rem;\">" + (.storageRepositories.severityGateNote | h) + "</div></details></div>"
              else "" end)
         end)
  else
    "<div class=\"info-box\">Storage Repository data not available.</div>"
  end)
+ "

<!-- Orphaned RestorePoints -->
<h2>\uD83D\uDDD1\uFE0F Orphaned RestorePoints</h2>"
+ (if .orphanedRestorePoints then
    # A failed computation must never render as a verified zero (#orphan-rp):
    # status is set to NOT_ASSESSED when the jq pass errored out, in which case
    # count is a fallback 0 and carries no information.
    (if .orphanedRestorePoints.status == "NOT_ASSESSED" then
      "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The orphaned-RestorePoint computation failed, so this section could not be evaluated &mdash; this is <em>not</em> the same as \"no orphans\". Re-run with <code>--debug</code> to surface the underlying error.</div>"
    elif (.orphanedRestorePoints.status == "PARTIAL") and (.orphanedRestorePoints.count == 0) then
      "<div class=\"info-box\">\u2139 <strong>No orphan confirmed &mdash; not a clean verdict.</strong> "
      + ([ (if (.orphanedRestorePoints.unverifiable // 0) > 0 then
              "The policy set is partial (see the policy scope notice under Backup Policies), so " + ((.orphanedRestorePoints.unverifiable // 0) | tostring) + " RestorePoint(s) naming a policy in an unreadable namespace could not be checked."
            else empty end),
           (if .orphanedRestorePoints.clusterRestorePointsRead == false then
              "ClusterRestorePoints could not be listed (RBAC on <code>clusterrestorepoints</code>, or not served), so an orphan among them cannot be ruled out."
            else empty end) ] | join(" "))
      + "</div>"
    elif .orphanedRestorePoints.count == 0 then
      "<div class=\"success-box\">\u2713 <strong>No orphaned RestorePoints detected</strong></div>"
    else
      "<div class=\"warning-box\">\u26a0 <strong>" + (.orphanedRestorePoints.count | tostring) + " orphaned RestorePoint(s) found</strong></div>
      <table>
      <thead><tr><th>Name</th><th>Namespace</th><th>Created</th></tr></thead>
      <tbody>" +
      ([.orphanedRestorePoints.items[:10][]? |
        "<tr>
          <td>" + (.name // "unknown") + "</td>
          <td>" + (.namespace // "unknown") + "</td>
          <td>" + (if .created then (.created | tostring | split("T")[0]) else "\u2014" end) + "</td>
        </tr>"
      ] | join("")) +
      "</tbody></table>"
    end)
    + (if ((.orphanedRestorePoints.unverifiable // 0) > 0) and (.orphanedRestorePoints.count > 0) then
        "<div class=\"info-box\">\u2139 " + ((.orphanedRestorePoints.unverifiable) | tostring) + " more RestorePoint(s) name a policy in a namespace that could not be read: their orphan status is unknown (partial policy set), so the list above may be incomplete.</div>"
      else "" end)
    + (if (.orphanedRestorePoints.clusterRestorePointsRead == false) and (.orphanedRestorePoints.count > 0) then
        "<div class=\"info-box\">\u2139 ClusterRestorePoints could not be listed (RBAC on <code>clusterrestorepoints</code>, or not served): an orphan among them cannot be ruled out, so the list above may be incomplete.</div>"
      else "" end)
    + (if ((.orphanedRestorePoints.unattributable // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.orphanedRestorePoints.unattributable) | tostring) + " RestorePoint(s) carry no source action name and cannot be attributed to a policy &mdash; they are counted neither as orphaned nor as attached.</div>"
      else "" end)
    + (if ((.orphanedRestorePoints.importedExcluded // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.orphanedRestorePoints.importedExcluded) | tostring) + " imported RestorePoint(s) are not assessed: they are another cluster&rsquo;s exports, retired by the source cluster&rsquo;s policy, not something to clean up here.</div>"
      else "" end)
  else
    "<div class=\"info-box\">Orphaned RestorePoints data not available.</div>"
  end)
+ "

<!-- Residual Snapshots -->
<h2>\uD83E\uDDF9 Residual Snapshots</h2>"
+ (if .residualSnapshots then
    "<p class=\"section-description\">Local Kasten snapshots &mdash; <code>RestorePointContent</code> objects with no <code>k10.kasten.io/exportProfile</code> label &mdash; still present past "
      + ((.residualSnapshots.thresholdDays // 7) | tostring)
      + " days. Exported restore points are out of scope: they sit in an export repository under its own retention, covered by Storage Repository Maintenance above. So are imported ones: they sit in another cluster&rsquo;s repository, and that cluster retires them. <strong>Age alone is not a finding</strong> &mdash; a GFS policy legitimately retains monthly and yearly points, so only snapshots that no live policy retains are counted as residual. A live policy is not proof of retention either: each snapshot is ranked among those of the same application and policy, newest first, and counted as residual when its rank is at or past everything the declared retention could hold. <strong>Manual runs</strong> (<code>k10.kasten.io/isRunNow</code>) are never ranked: policy retention does not retire them, so they are judged on their <code>k10.kasten.io/expiresAt</code> label instead &mdash; none means nothing retires them, a date in the past (beyond a " + ((.residualSnapshots.expiry.graceDays // 2) | tostring) + "-day retirement grace) means Kasten should already have. Kasten&rsquo;s own disaster-recovery snapshots are exempt from the no-expiry finding only.</p>"
    + (if .residualSnapshots.status == "NOT_ASSESSED" then
        "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The <code>RestorePointContent</code> list could not be read (RBAC on <code>restorepointcontents</code>, or the aggregated API is unavailable) or the computation failed. This is <em>not</em> the same as \"no residual snapshots\". Grant <code>list</code> on <code>restorepointcontents.apps.kio.kasten.io</code> (see <code>kdl-rbac.yaml</code>) and re-run with <code>--debug</code>.</div>"
      # #67: no finding, but the ClusterRestorePoints were not read, so no
      # green box: the best practice says not assessed for this reason.
      elif ((.residualSnapshots.unretained // 0) == 0) and (.residualSnapshots.clusterRestorePointsRead == false) then
        "<div class=\"info-box\">\u2139 <strong>No residual snapshot identified among the RestorePointContents, but this is not a clean pass.</strong> ClusterRestorePoints could not be listed (RBAC on <code>clusterrestorepoints</code>, or not served), so a residual one cannot be ruled out. The best-practice check reports <em>not assessed</em> for this reason.</div>"
      elif ((.residualSnapshots.localSnapshots // 0) == 0) then
        "<div class=\"success-box\">\u2713 <strong>No local snapshots in the catalog</strong> ("
          + ((.residualSnapshots.listed // 0) | tostring) + " RestorePointContent(s) listed, all exports)</div>"
      elif ((.residualSnapshots.unretained // 0) == 0)
           and (((.residualSnapshots.unknownAge // 0)
                 + (.residualSnapshots.breakdown.policyUnverifiable // 0)
                 + (.residualSnapshots.breakdown.policyRetentionUnknown // 0) + (.residualSnapshots.breakdown.manualExpiryUnknown // 0)) > 0) then
        # No finding identified, but not a clean pass either. The green box used
        # to claim "every one past the threshold is retained by a live policy"
        # here - a positive statement the data did not support, rendered one
        # line above the warning that contradicted it.
        "<div class=\"info-box\">\u2139 <strong>No residual snapshot identified, but this is not a clean pass.</strong> "
          + (((.residualSnapshots.unknownAge // 0)
              + (.residualSnapshots.breakdown.policyUnverifiable // 0)
              + (.residualSnapshots.breakdown.policyRetentionUnknown // 0) + (.residualSnapshots.breakdown.manualExpiryUnknown // 0)) | tostring)
          + " of the " + ((.residualSnapshots.localSnapshots // 0) | tostring)
          + " local snapshot(s) could not be assessed &mdash; see the details below. The best-practice check reports <em>not assessed</em> for this reason.</div>"
      elif ((.residualSnapshots.unretained // 0) == 0) and ((.residualSnapshots.beyondThreshold // 0) == 0) then
        "<div class=\"success-box\">\u2713 <strong>No local snapshot past the threshold</strong> &mdash; "
          + ((.residualSnapshots.localSnapshots // 0) | tostring) + " local snapshot(s), none older than "
          + ((.residualSnapshots.thresholdDays // 7) | tostring) + " days</div>"
      elif ((.residualSnapshots.unretained // 0) == 0) then
        "<div class=\"success-box\">\u2713 <strong>No residual snapshots</strong> &mdash; all "
          + ((.residualSnapshots.beyondThreshold // 0) | tostring)
          + " snapshot(s) past the threshold are accounted for &mdash; retained by a live policy or an unexpired expiry date, or managed by Kasten</div>"
      else
        "<div class=\"warning-box\">\u26a0 <strong>" + ((.residualSnapshots.unretained) | tostring)
          + " residual snapshot(s)</strong> that no live policy retains, out of "
          + ((.residualSnapshots.beyondThreshold // 0) | tostring) + " past the threshold ("
          + ((.residualSnapshots.localSnapshots // 0) | tostring) + " local snapshot(s) in total)"
          + (if .residualSnapshots.clusterRestorePointsRead == false
             then " &mdash; ClusterRestorePoints could not be listed, so there may be more"
             else "" end) + "<br>"
          + ([
              (if (.residualSnapshots.breakdown.onDemand // 0) > 0 then (.residualSnapshots.breakdown.onDemand | tostring) + " taken on demand (no policy)" else empty end),
              (if (.residualSnapshots.breakdown.policyDeleted // 0) > 0 then (.residualSnapshots.breakdown.policyDeleted | tostring) + " whose policy was deleted" else empty end),
              (if (.residualSnapshots.breakdown.unbound // 0) > 0 then (.residualSnapshots.breakdown.unbound | tostring) + " whose application is gone (Unbound)" else empty end),
              (if (.residualSnapshots.breakdown.policyOverRetention // 0) > 0 then (.residualSnapshots.breakdown.policyOverRetention | tostring) + " ranked past everything their policy retention can hold" else empty end),
              (if (.residualSnapshots.breakdown.manualNoExpiry // 0) > 0 then (.residualSnapshots.breakdown.manualNoExpiry | tostring) + " manual run(s) with no expiration (nothing retires them)" else empty end),
              (if (.residualSnapshots.breakdown.manualExpired // 0) > 0 then (.residualSnapshots.breakdown.manualExpired | tostring) + " manual run(s) past their expiry date" else empty end)
            ] | join(" &middot; "))
          + "</div>
      <table>
      <thead><tr><th>RestorePointContent</th><th>Namespace</th><th>Application</th><th>Age</th><th>Why residual</th><th><span class=\"hint\" title=\"Rank: where this snapshot sits among the local snapshots of the same application and policy, newest first (1 = newest).&#10;Retained: how many snapshots the declared retention of that policy can hold at most, the sum of its counts (hourly 24 + daily 7 = 31). That overstates what is kept, since one snapshot can fill a daily and a weekly slot, so a rank past it is residual for certain.&#10;&#10;A dash is the usual case: the row is residual for a reason that does not depend on retention, so rank decides nothing. Either the snapshot was taken on demand (no policy), its policy was deleted, or it is Unbound: its RestorePoint is gone, typically with the namespace, and only the content is left. A manual run (isRunNow) is never ranked either: policy retention does not retire it, so its row is residual because it has no expiration (manual-no-expiry) or because its expiry date has passed (manual-expired). Only a past-retention row (policy-over-retention) shows a rank. The Why residual column gives the reason.\">Rank / retained</span></th><th>Physical size</th></tr></thead>
      <tbody>" +
        ([.residualSnapshots.items[:10][]? |
          "<tr>
            <td><code>" + (.name // "unknown") + "</code></td>
            <td>" + (if .kind == "ClusterRestorePoint" then "(cluster-scoped)"
                     elif (.appNamespace // "") == "" then "\u2014" else .appNamespace end) + "</td>
            <td>" + (if (.appName // "") == "" then "\u2014" else .appName end) + "</td>
            <td>" + (if .ageDays == null then "unknown"
                     else ((.ageDays * 10 | floor) / 10) as $a
                          | (if ($a | floor) == $a then ($a | floor | tostring) else ($a | tostring) end) + "d"
                     end) + "</td>
            <td>" + (.reason // "unknown")
              + (if .reason == "manual-no-expiry" then " &mdash; manual run with no <code>expiresAt</code>: nothing retires it"
                 elif .reason == "manual-expired" then " &mdash; manual run past its expiry date (" + (.expiresAt // "?") + "): Kasten should have retired it" + (if .state == "Unbound" then ". Kasten has already removed the RestorePoint (state Unbound: only the content is left behind, as observed on 9.0.6)" else "" end)
                 else "" end) + "</td>
            <td>" + (if .reason == "policy-over-retention" and .rank != null
                     then ((.rank + 1) | tostring) + " of " + ((.retentionTotal // 0) | tostring) + " retained"
                     else "\u2014" end) + "</td>
            <td>" + (if .physicalSizeBytes == null then "<span class=\"badge info\">unknown</span>"
                     else ((.physicalSizeBytes / 1073741824 * 100 | floor) / 100 | tostring) + " GiB" end) + "</td>
          </tr>"
        ] | join("")) +
        "</tbody></table>"
        + (if (.residualSnapshots.unretained // 0) > 10 then
            "<p class=\"section-description\">Showing the 10 most actionable of " + ((.residualSnapshots.unretained) | tostring) + "; the counts above are exact.</p>"
          else "" end)
      end)
    # Context lines, each printed only when the data says so.
    + (if ((.residualSnapshots.imported // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.residualSnapshots.imported) | tostring)
          + " imported restore point(s) are not counted as local snapshots: they are another cluster&rsquo;s exports, retired by the source cluster.</div>"
      else "" end)
    + (if ((.residualSnapshots.breakdown.policyRetained // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.residualSnapshots.breakdown.policyRetained) | tostring)
          + " snapshot(s) are past the threshold but retained by a live policy &mdash; expected with GFS retention, and not counted as residual.</div>"
      else "" end)
    + (if ((.residualSnapshots.breakdown.manualExpires // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.residualSnapshots.breakdown.manualExpires) | tostring)
          + " manual run(s) are past the threshold but still inside their <code>expiresAt</code> date (or within the retirement grace) &mdash; Kasten retires them, so they are not counted as residual.</div>"
      else "" end)
    + (if ((.residualSnapshots.breakdown.k10Dr // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.residualSnapshots.breakdown.k10Dr) | tostring)
          + " manual run(s) of Kasten&rsquo;s own disaster-recovery policy with no expiry are not assessed: they are managed by Kasten. A DR manual run with an expiry date is judged like any other.</div>"
      else "" end)
    + (if ((.residualSnapshots.breakdown.manualExpiryUnknown // 0) > 0) then
        "<div class=\"warning-box\">\u26a0 " + ((.residualSnapshots.breakdown.manualExpiryUnknown) | tostring)
          + " manual run(s) carry an <code>expiresAt</code> label that could not be parsed. Their expiry is unknown, so they are reported as neither retained nor residual.</div>"
      else "" end)
    + (if ((.residualSnapshots.breakdown.policyUnverifiable // 0) > 0) then
        "<div class=\"warning-box\">\u26a0 " + ((.residualSnapshots.breakdown.policyUnverifiable) | tostring)
          + " snapshot(s) name a policy that could not be checked, because the policy list came back empty or unreadable, or the policy may live in a namespace that could not be read (partial policy set). They are reported as unverifiable, never as orphaned.</div>"
      else "" end)
    + (if ((.residualSnapshots.breakdown.policyRetentionUnknown // 0) > 0) then
        "<div class=\"warning-box\">\u26a0 " + ((.residualSnapshots.breakdown.policyRetentionUnknown) | tostring)
          + " snapshot(s) belong to a live policy that declares no snapshot retention, neither at policy level nor on any action. The retention window is therefore unknown, so they are reported as neither retained nor residual.</div>"
      else "" end)
    + (if ((.residualSnapshots.unknownAge // 0) > 0) then
        "<div class=\"warning-box\">\u26a0 " + ((.residualSnapshots.unknownAge) | tostring)
          + " local snapshot(s) carry an absent or unparsable reference timestamp (a numeric UTC offset is deliberately left unparsed rather than converted by hand). Their age is unknown, so they are counted neither inside nor outside the threshold.</div>"
      else "" end)
    + (if ((.residualSnapshots.sizeUnknownCount // 0) > 0) then
        "<div class=\"info-box\">\u2139 " + ((.residualSnapshots.sizeUnknownCount) | tostring)
          + " of the snapshots past the threshold report no <code>status.physicalSizeBytes</code> &mdash; unknown, not zero. Even a complete total would not be a promise of reclaimable space: what the storage layer reports back varies by CSI driver.</div>"
      else "" end)
    # Snapshots with no expiry (issue #63): information, never a finding.
    + (if (.residualSnapshots.expiry // null) == null or (.residualSnapshots.expiry.status // "NOT_ASSESSED") != "OK" then
        ""
      else
        .residualSnapshots.expiry as $x
        | "<h3>Snapshots with no expiry</h3>
      <p class=\"section-description\">Over every <code>RestorePointContent</code>, local and exported (imports excluded), the <code>k10.kasten.io/expiresAt</code> and <code>k10.kasten.io/isRunNow</code> labels give the three states of the Kasten &ldquo;Expires at&rdquo; column: <strong>N/A</strong> (scheduled, retention carried by the policy), <strong>No expiration</strong> (manual run that nothing ever retires) or a date. This is information, not a finding: an exported restore point with no expiration sits in the export repository, not in the cluster, so it is not a residual snapshot and does not change the best-practice verdict. Label semantics were verified on Kasten 9.0.x only.</p>
      <div class=\"card\">
        <div class=\"stat-row\"><span class=\"stat-label\">Scheduled, N/A</span><span class=\"stat-value\">" + (($x.scheduledNA // 0) | tostring) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Manual runs, no expiration</span><span class=\"stat-value\">" + (($x.manualNoExpiration // 0) | tostring) + " (" + (($x.manualNoExpirationLocal // 0) | tostring) + " local, " + (($x.manualNoExpirationExported // 0) | tostring) + " exported)</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Manual runs, with an expiry date</span><span class=\"stat-value\">" + (($x.manualWithExpiry // 0) | tostring) + " (" + (($x.manualExpiryPassed // 0) | tostring) + " past it by more than " + (($x.graceDays // 2) | tostring) + " days, " + (($x.unparseable // 0) | tostring) + " unparsable)</span></div>"
        + (if ($x.drPolicy // 0) > 0 then
            "<div class=\"stat-row\"><span class=\"stat-label\">Kasten DR snapshots (excluded above)</span><span class=\"stat-value\">" + (($x.drPolicy) | tostring) + "</span></div>"
          else "" end)
        + "</div>"
        + (if ($x.items | length) > 0 then
            "<table>
      <thead><tr><th>RestorePointContent</th><th>Namespace</th><th>Application</th><th>Policy</th><th>Age</th><th>Where</th></tr></thead>
      <tbody>" +
            ([$x.items[:10][]? |
              "<tr>
            <td><code>" + (.name // "unknown") + "</code></td>
            <td>" + (if (.appNamespace // "") == "" then "\u2014" else .appNamespace end) + "</td>
            <td>" + (if (.appName // "") == "" then "\u2014" else .appName end) + "</td>
            <td>" + (if (.policy // "") == "" then "\u2014" else .policy end) + "</td>
            <td>" + (if .ageDays == null then "unknown"
                     else ((.ageDays * 10 | floor) / 10) as $a
                          | (if ($a | floor) == $a then ($a | floor | tostring) else ($a | tostring) end) + "d"
                     end) + "</td>
            <td>" + (if .exported then "exported (export repository)" else "local (in the cluster)" end) + "</td>
          </tr>"
            ] | join("")) + "</tbody></table>"
            + (if ($x.manualNoExpiration // 0) > 10 then
                "<p class=\"section-description\">Showing the 10 oldest of " + (($x.manualNoExpiration) | tostring) + "; the counts above are exact.</p>"
              else "" end)
          else "" end)
      end)
  else
    "<div class=\"info-box\">Residual snapshot data not available.</div>"
  end)
+ "

<h2>\uD83D\uDCDC License Information</h2>"
+ (if (.license == null) then
    "<div class=\"info-box\">License data not available.</div>"
  elif .license.status == "NOT_FOUND" then
    "<div class=\"warning-box\">\u26a0 <strong>No license secret detected</strong></div>"
  elif .license.status == "ERROR" then
    "<div class=\"warning-box\">\u26a0 <strong>License information could not be computed</strong> (jq error); this is NOT 'no license'.</div>"
  else
    "<div class=\"card license-card\">
      <div class=\"stat-row\"><span class=\"stat-label\">Secrets found</span><span class=\"stat-value\">" + (.license.secretCount | tostring) + " (" + (.license.parseableCount | tostring) + " parseable, " + ((.license.unparseable | length) | tostring) + " unparseable)</span></div>"
    + (if .license.nodeLimitAggregate then
        "<div class=\"stat-row\"><span class=\"stat-label\">Node Limit (secrets sum)</span><span class=\"stat-value\">" + (.license.nodeLimitAggregate.fromSecrets | tostring) + (if .license.nodeLimitAggregate.hasUnlimited then " <span class=\"badge ok\">\u221E includes unlimited</span>" else "" end) + "</span></div>"
        + "<div class=\"stat-row\"><span class=\"stat-label\">Node Limit (Report CR)</span><span class=\"stat-value\">" + ((.license.nodeLimitAggregate.fromReportCR // "n/a") | tostring) + (if .license.nodeLimitAggregate.mismatch then " <span class=\"badge warn\">\u26a0 mismatch</span>" else "" end) + "</span></div>"
      else "" end)
    + (if .license.nodeConsumption then
        (if licenseNodeConsumptionNotAssessed(.license.nodeConsumption) then
          "<div class=\"stat-row\"><span class=\"stat-label\">Node Consumption</span><span class=\"stat-value\">" + badge(.license.nodeConsumption.status // "NOT_ASSESSED") + " <small>node listing denied by RBAC — count unavailable</small></span></div>"
          + "<div class=\"stat-row\"><span class=\"stat-label\">Paid Entitlement</span><span class=\"stat-value\">" + badge("NOT_ASSESSED") + " <small>cannot be verified without node data</small></span></div>"
        else
          "<div class=\"stat-row\"><span class=\"stat-label\">Node Consumption</span><span class=\"stat-value\">" + (.license.nodeConsumption.current | tostring) + " / " + (.license.nodeConsumption.limit | tostring) + " " + badge(.license.nodeConsumption.status) + "</span></div>"
          + (if (.license.nodeConsumption.paidStatus // null) != null and (.license.nodeConsumption.paidLimit // "none") != "none" then
              "<div class=\"stat-row\"><span class=\"stat-label\">Paid Entitlement</span><span class=\"stat-value\">" + (.license.nodeConsumption.current | tostring) + " / " + (.license.nodeConsumption.paidLimit | tostring) +
              (if .license.nodeConsumption.paidStatus == "EXCEEDS_PAID" then " <span class=\"badge error\">✗ EXCEEDS PAID</span>" else " <span class=\"badge ok\">✓ OK</span>" end) + "</span></div>"
            elif (.license.nodeConsumption.paidStatus // "") == "NO_PAID_LICENSE" then
              "<div class=\"stat-row\"><span class=\"stat-label\">Paid Entitlement</span><span class=\"stat-value\"><span class=\"badge warn\">⚠ No paid (non-trial) license</span></span></div>"
            else "" end)
        end)
        + (if (.license.nodeConsumption.trialInflating // false) then
            "<div class=\"stat-row\"><span class=\"stat-label\"></span><span class=\"stat-value\"><small>⚠ A TRIAL license is inflating the effective limit — the deployment only stays within limit because of it.</small></span></div>"
          else "" end)
      else "" end)
    + "</div>"
    + ((.license.licenses // []) | to_entries | map(
        "<div class=\"card license-card\">
          <div class=\"stat-row\"><span class=\"stat-label\">License #" + ((.key + 1) | tostring) + "</span><span class=\"stat-value\"><code>" + .value.secret + "</code></span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Customer</span><span class=\"stat-value\">" + .value.customer + "</span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">License ID</span><span class=\"stat-value\"><code>" + .value.id + "</code></span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Type</span><span class=\"stat-value\">" + badge(.value.type) + "</span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Product</span><span class=\"stat-value\">" + .value.product + "</span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Status</span><span class=\"stat-value\">" + badge(.value.status) + "</span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Valid Period</span><span class=\"stat-value\">" + (.value.dateStart | sub("T.*"; "")) + " \u2192 " + (.value.dateEnd | sub("T.*"; "")) + (if .value.daysRemaining == null then "" else " (" + (.value.daysRemaining | tostring) + " days remaining)" end) + "</span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Node Limit</span><span class=\"stat-value\">" + (if .value.nodes == "unlimited" then "<span class=\"badge ok\">\u221E Unlimited</span>" else (.value.nodes + " nodes") end) + "</span></div>
          <div class=\"stat-row\"><span class=\"stat-label\">Features</span><span class=\"stat-value\">" + .value.features + "</span></div>
        </div>"
      ) | join(""))
    + (if ((.license.unparseable // []) | length) > 0 then
        "<div class=\"card\" style=\"opacity:0.75\"><div class=\"stat-row\"><span class=\"stat-label\">Unparseable secrets</span><span class=\"stat-value\"></span></div>"
        + (.license.unparseable | map("<div class=\"stat-row\"><span class=\"stat-label\"><code>" + .secret + "</code></span><span class=\"stat-value\">" + .reason + "</span></div>") | join(""))
        + "</div>"
      else "" end)
  end)
+ "

<h2>\uD83D\uDC9A Health Status</h2>"
+ (if .health then
    "<div class=\"grid-2\">
      <div class=\"card health-card\">
        <strong>Pod Health</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Total</span><span class=\"stat-value\">" + (.health.pods.total | tostring) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Running</span><span class=\"stat-value\">" + (.health.pods.running | tostring) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Ready</span><span class=\"stat-value\">" + (.health.pods.ready | tostring) + " / " + (.health.pods.total | tostring) + "</span></div>
        <div class=\"progress-bar\"><div class=\"progress-fill\" style=\"width: " + progressBar(.health.pods.ready; .health.pods.total) + "\"></div></div>
      </div>
      <div class=\"card health-card\">
        <strong>Backup Health</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Total Actions</span><span class=\"stat-value\">" + (.health.backups.totalActions | tostring) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Finished Actions</span><span class=\"stat-value\">" + ((.health.backups.finishedActions // (.health.backups.completedActions + .health.backups.failedActions)) | tostring) + " <small>(Complete + Failed)</small></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Backup Actions</span><span class=\"stat-value\">" +
          (if .health.backups.backupActions then (.health.backups.backupActions.total | tostring) + " (" + (.health.backups.backupActions.completed | tostring) + " ok, " + (.health.backups.backupActions.failed | tostring) + " failed" + ((.health.backups.backupActions.total - .health.backups.backupActions.completed - .health.backups.backupActions.failed) as $o | if $o > 0 then ", " + ($o | tostring) + " other" else "" end) + ")" else "N/A" end) +
        "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Export Actions</span><span class=\"stat-value\">" +
          (if .health.backups.exportActions then (.health.backups.exportActions.total | tostring) + " (" + (.health.backups.exportActions.completed | tostring) + " ok, " + (.health.backups.exportActions.failed | tostring) + " failed" + ((.health.backups.exportActions.total - .health.backups.exportActions.completed - .health.backups.exportActions.failed) as $o | if $o > 0 then ", " + ($o | tostring) + " other" else "" end) + ")" else "N/A" end) +
        "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Success Rate</span><span class=\"stat-value\">" + .health.backups.successRate + "% <small>(based on finished)</small></span></div>
        <div class=\"progress-bar\"><div class=\"progress-fill\" style=\"width: " + .health.backups.successRate + "%\"></div></div>
      </div>
    </div>"
  else
    "<div class=\"info-box\">Health metrics not available.</div>"
  end)
# Always rendered, so the sidebar always lists it: a section that appears only
# when something failed cannot say "nothing failed". The heading carries the
# uncapped total for the sidebar badge, since the table stops at five; JSON
# older than the total falls back to the listed count.
+ "<h2 data-crit=\"" + (faTotal | tostring) + "\" data-warn=\"0\">\u274C Failed Actions <small>(root cause)</small></h2>"
+ (if .failedActionsTop5 == null then
    "<div class=\"info-box\">Failed action data not available.</div>"
  elif (.failedActionsTop5.status // "OK") == "NOT_ASSESSED" then
    "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The failed-action list could not be built (" + (faTotal | tostring) + " failed action(s) were counted). This is <em>not</em> the same as \"no failed actions\".</div>"
  elif (.failedActionsTop5.count // 0) == 0 then
    "<div class=\"success-box\">\u2713 <strong>No failed actions</strong> among the BackupActions, ExportActions and RestoreActions K10 still holds.</div>"
  else
    "<p class=\"section-description\">Most recent failed actions and the error message reported by K10. This is the first place to look when the success rate is low.</p>
     <table>
       <thead><tr><th>Kind</th><th>Namespace</th><th>Policy</th><th>Date</th><th>Root-cause message</th></tr></thead>
       <tbody>" +
     ([.failedActionsTop5.items[]? |
       "<tr>
          <td>" + (.kind // "\u2014") + "</td>
          <td>" + (if ((.namespace // "") == "") or (.namespace == "N/A") then "<em>\u2014</em>" else (.namespace | h) end) + "</td>
          <td>" + (if (.policy // "") == "" then "<em>\u2014</em>" else (.policy | h) end) + "</td>
          <td>" + (if (.timestamp // "") == "" then "\u2014" else (.timestamp | split("T")[0]) end) + "</td>
          <td><code>" + ((.message // "") | h) + (if (.messageCut // false) then "\u2026" else "" end) + "</code></td>
        </tr>"
     ] | join("")) +
     "</tbody></table>"
     + (if faTotal > (.failedActionsTop5.count // 0) then
         "<p class=\"section-description\">Showing the " + ((.failedActionsTop5.count) | tostring) + " most recent of " + (faTotal | tostring) + " failed actions.</p>"
       else "" end)
  end)
+ "

<h2>\uD83D\uDCC8 Monitoring</h2>
<div class=\"grid-2\">
  <div class=\"card\"><div class=\"stat-row\"><span class=\"stat-label\">Prometheus</span><span class=\"stat-value\">" + boolBadge(.monitoring.prometheus) + "</span></div></div>
  <div class=\"card\"><div class=\"stat-row\"><span class=\"stat-label\">Remote Write</span><span class=\"stat-value\">" + triBadge(.monitoring.prometheusRemoteWrite.enabled) + "</span></div></div>
</div>

<!-- Data Usage -->
<h2>\uD83D\uDCBE Data Usage</h2>"
+ (if .dataUsage then
    (if ((.rbacLimited.denied // []) | any(test("persistentvolumeclaims"; "i"))) then
       "<div class=\"info-box\">ℹ <strong>Not assessed (RBAC).</strong> Cluster-wide PVC listing was denied, so PVC totals/capacity below are incomplete &mdash; not a genuine zero.</div>"
     else "" end) +
    "<div class=\"grid\">
      <div class=\"card\"><strong>Total PVCs</strong><div class=\"card-value\">" + (.dataUsage.totalPvcs | tostring) + "</div></div>
      <div class=\"card\"><strong>Total Capacity</strong><div class=\"card-value\">" + (.dataUsage.totalCapacityGi | tostring) + " GiB</div></div>
      <div class=\"card\"><strong>Snapshot Data</strong><div class=\"card-value\">~" + (.dataUsage.snapshotDataGi | tostring) + " GiB</div></div>" +
      (if .dataUsage.exportStorage then
        "<div class=\"card new-feature\"><strong>Export Storage</strong><div class=\"card-value\">" + .dataUsage.exportStorage.display + "</div></div>
        <div class=\"card new-feature\"><strong>Deduplication</strong><div class=\"card-value dedup-highlight\">" + .dataUsage.deduplication.display + "</div></div>"
      else
        "<div class=\"card\"><strong>Export Storage</strong><div class=\"card-value\">N/A</div></div>"
      end) +
    "</div>" +
    (if .dataUsage.exportStorage.dataSource == "none" then
      "<div class=\"info-box\">\u2139 Enable <code>k10-system-reports-policy</code> to collect export storage metrics.</div>"
    else "" end)
  else
    "<div class=\"info-box\">Data usage information not available.</div>"
  end)
+ "

<h2>\uD83D\uDCE6 Location Profiles</h2>"
+ (
  # profiles.count is the raw CR total across BOTH families; the table below
  # lists location profiles only, matching the Kasten UI Profiles > Location
  # page. Older reports have no profileType, so fall back to showing everything.
  if ((.profiles.infraCount // 0) > 0) then
    "<p class=\"section-description\">" + ((.profiles.locationCount // (.profiles.items | length)) | tostring) + " location profile(s). " + ((.profiles.infraCount) | tostring) + " infrastructure profile(s) exist on this cluster and are listed separately below \u2014 the Kasten UI shows them on Profiles &gt; Infrastructure, so its Location page count is " + ((.profiles.locationCount // 0) | tostring) + ", not " + ((.profiles.count // 0) | tostring) + ".</p>"
  else "" end)
+ "<table>
<thead><tr><th>Name</th><th>Backend</th><th>Region</th><th>Immutability</th></tr></thead>
<tbody>"
+ (if ([.profiles.items[]? | select((.profileType // "location") != "infrastructure")] | length) > 0 then
    ([.profiles.items[]? | select((.profileType // "location") != "infrastructure") |
      "<tr>
        <td><strong>" + .name + "</strong>" +
          # Veeam Backup & Replication repository name (Kasten 9.0 can send both
          # metadata and snapshot data to a single Veeam repository).
          (if .vbrRepoName then "<br><small>\uD83D\uDDC4\uFE0F " + .vbrRepoName + "</small>" else "" end) + "</td>
        <td>" + .backend +
          (if .vbrRepoType then " <small>(" + .vbrRepoType + ")</small>" else "" end) + "</td>
        <td>" + (.region // "N/A") + "</td>
        <td>" + (
          # Immutability comes from a protectionPeriod (object store / Veeam
          # Vault) OR from a hardened VBR repository, which never exposes one.
          if .protectionPeriod then "<span class=\"badge ok\">" + .protectionPeriod + "</span>"
          elif (.vbrImmutable // false) then "<span class=\"badge ok\">Hardened repository</span>"
          else "<span class=\"badge warn\">Not Set</span>" end
        ) + "</td>
      </tr>"
    ] | join(""))
  else
    "<tr><td colspan=\"4\" style=\"text-align:center;color:#57606a;\">No location profiles found</td></tr>"
  end)
+ "</tbody></table>"
+ (if ((.profiles.infraCount // 0) > 0) then
    "<h3>\uD83C\uDFD7\uFE0F Infrastructure Profiles</h3>
    <p class=\"section-description\">Infrastructure profiles describe how Kasten reaches the storage layer (credentials for snapshot operations). They are not export destinations, which is why the Kasten UI keeps them off the Location page.</p>
    <table><thead><tr><th>Name</th><th>Backend</th><th>Region</th></tr></thead><tbody>" +
    ([.profiles.items[]? | select((.profileType // "") == "infrastructure") |
      "<tr><td><strong>" + (.name | h) + "</strong></td><td>" + ((.backend // "\u2014") | h) + "</td><td>" + ((.region // "N/A") | h) + "</td></tr>"
    ] | join("")) +
    "</tbody></table>"
  else "" end)
+ (if ((.profiles.undeterminedCount // 0) > 0) then
    "<div class=\"info-box\">\u2139 " + ((.profiles.undeterminedCount) | tostring) + " profile(s) could not be classified as location or infrastructure and are shown in the location table above.</div>"
  else "" end)
+ "
<h2>\uD83D\uDCDC Backup Policies</h2>"
+ policyCollectionNotice
+ (if ((.policies.pausedSchemaStatus // "") != "schema_confirmed") then
    "<div class=\"info-box\">\u2139 Paused/enabled state could not be verified on this cluster (" + (.policies.pausedSchemaStatus // "unknown") + "). None of the policies below could be confirmed enabled or paused; coverage and redundant-pair checks treat them as active, exactly as they did before this was tracked.</div>"
  elif ((.policies.pausedCount // 0) > 0) then
    "<div class=\"warning-box\">\u23F8 " + (.policies.pausedCount | tostring) + " polic" + (if (.policies.pausedCount) == 1 then "y is" else "ies are" end) + " paused and excluded from coverage and from the redundant-pair checks below.</div>"
  else "" end)
+ "
<table>
<thead><tr><th>Name</th><th>Frequency</th><th>Actions</th><th>Selector</th><th>Export destinations</th><th>Retention</th></tr></thead>
<tbody>"
+ (if (.policies.items | length) > 0 then
    ((.policyCollection.k10Namespace // "kasten-io") as $pck |
     [.policies.items[]? |
      # `exports` is emitted by KDL v2.2.0+; older reports only carry the single
      # `exportRetention`. Absent (null) and empty ([]) must NOT be conflated:
      # on a legacy report `null` means "not collected", and rendering that as
      # "Snapshot only" would invent a coverage gap on every exporting policy.
      ((.exports // [])) as $exports |
      (.exports == null) as $exportsUnknown |
      ((.actions // []) | index("export")) as $hasExportAction |
      "<tr>
        <td><strong>" + .name + "</strong>" + polNs($pck) + (if .presetRef then "<br><small>\uD83D\uDCCB " + .presetRef + "</small>" else "" end) +
          (if (.scope // "namespace") == "virtualMachine" then "<br><span class=\"badge info\">VM policy</span>" else "" end) +
          pausedBadge + "</td>
        <td><code>" + .frequency + "</code></td>
        <td>" + (.actions | join(", ")) + "</td>
        <td>" + (.selector | formatNamespaceSelector) + "</td>
        <td>" + (
          if $exportsUnknown then
            (if $hasExportAction then "<span class=\"badge info\">export configured</span>"
             else "<span class=\"badge warn\">Snapshot only</span>" end)
          elif ($exports | length) == 0 then "<span class=\"badge warn\">Snapshot only</span>"
          else
            ([$exports[] |
              "<code>" + (.profile // "not set") + "</code>" +
              (if .frequency then " <small>" + .frequency + "</small>" else "" end) +
              (if .blockModeProfile then "<br><small>\u21B3 volume data \u2192 " + .blockModeProfile + " (VBR)</small>" else "" end)
            ] | join("<br>")) +
            # Kasten 9.0 additional export: two destinations on one policy.
            (if ($exports | length) > 1 then "<br><span class=\"badge info\">additional export</span>" else "" end)
          end
        ) + "</td>
        <td>" +
          (if .retention and (.retention | length) > 0 then
            "Snapshot(" + (.retention | to_entries | map(.key + "=" + (.value | tostring)) | join(", ")) + ")"
          else "" end) +
          # Per-destination export retention. Falls back to the legacy single
          # `exportRetention` field when reading a pre-v2.2.0 report.
          (([$exports[] | select(.retention != null and ((.retention | length) > 0)) |
              "Export(" + (.retention | to_entries | map(.key + "=" + (.value | tostring)) | join(", ")) + ")"
            ]) as $expRet |
           if ($expRet | length) > 0 then
             (if .retention and (.retention | length) > 0 then "<br>" else "" end) + ($expRet | join("<br>"))
           elif .exportRetention and (.exportRetention | length) > 0 then
             (if .retention and (.retention | length) > 0 then "<br>" else "" end) +
             "Export(" + (.exportRetention | to_entries | map(.key + "=" + (.value | tostring)) | join(", ")) + ")"
           else "" end) +
          (if ((.retention | length) == 0 or .retention == null)
              and (.exportRetention == null or (.exportRetention | length) == 0)
              and (([$exports[] | select(.retention != null)] | length) == 0) then
            "<span class=\"badge warn\">Not defined</span>"
          else "" end) +
        "</td>
      </tr>"
    ] | join(""))
  else
    "<tr><td colspan=\"6\" style=\"text-align:center;color:#57606a;\">No policies found</td></tr>"
  end)
+ "</tbody></table>"
# Policy presets are read separately from the policies: a preset that could not be read
# is not "no preset". Quiet when everything was read.
+ (if ((.policyPresets.status // "OK") != "OK") then
    "<div class=\"warning-box\">\u26a0 <strong>Policy presets: " + (.policyPresets.status | tostring)
    + "</strong> &mdash; "
    + (if (.policyPresets.count // null) == null then ((.policyPresets.reason // "the list of policy presets could not be read") | h) + ". "
       else ((.policyPresets.count // 0) | tostring) + " listed, " + ((.policyPresets.unreadable // 0) | tostring) + " unreadable. " end)
    + (if (.policyPresets.status == "NOT_ASSESSED") and ((.policyPresets.count // null) == null) then "This is NOT &lsquo;no presets&rsquo;."
       elif .policyPresets.status == "NOT_ASSESSED" then "The preset details could not be read; this is NOT &lsquo;no presets&rsquo;."
       else "The preset details are partial." end)
    + "</div>"
  else "" end)
+ "

<h2>\uD83D\uDD27 Kanister Blueprints</h2>"
+ (if .kanister then
    "<div class=\"grid-2\">
      <div class=\"card\"><strong>Blueprints</strong><div class=\"card-value\">" + (.kanister.blueprints.count | tostring) + "</div>" +
      (if (.kanister.blueprints.items | length) > 0 then 
        "<ul style=\"margin-top:0.5rem;padding-left:1.5rem;\">" + 
        ([.kanister.blueprints.items[]? | "<li>" + .name + (if .namespace then " <small>(ns: " + .namespace + ")</small>" else " <small>(cluster-scoped)</small>" end) + (if (.actions | length) > 0 then " — <code>" + (.actions | join(", ")) + "</code>" else "" end) + "</li>"] | join("")) + 
        "</ul>" 
      else "" end) +
      "</div>
      <div class=\"card\"><strong>Bindings</strong><div class=\"card-value\">" + (.kanister.bindings.count | tostring) + "</div>" +
      (if (.kanister.bindings.items | length) > 0 then 
        "<ul style=\"margin-top:0.5rem;padding-left:1.5rem;\">" + 
        ([.kanister.bindings.items[]? | "<li>" + .name + " \u2192 " + .blueprint + (if .namespace then " <small>(ns: " + .namespace + ")</small>" else "" end) + "</li>"] | join("")) + 
        "</ul>" 
      else "" end) +
      "</div>
    </div>"
  else
    "<div class=\"info-box\">No Blueprints configured.</div>"
  end)
+ "

<h2>\uD83D\uDD04 Transform Sets</h2>"
+ (if .transformSets and .transformSets.count > 0 then
    "<table><thead><tr><th>Name</th><th>Transforms</th></tr></thead><tbody>" +
    ([.transformSets.items[]? | "<tr><td><strong>" + .name + "</strong></td><td>" + (.transformCount | tostring) + "</td></tr>"] | join("")) +
    "</tbody></table>"
  else
    "<div class=\"info-box\">No TransformSets configured.</div>"
  end)
+ "

<!-- K10 Configuration (NEW v1.8) -->
<h2>\u2699\uFE0F K10 Configuration<span class=\"new-badge\">v1.8</span></h2>"
+ (if .k10Configuration then
    "<p class=\"section-description\">Extracted via: <code>" + .k10Configuration.source + "</code>" +
    (if .k10Configuration.nonDefaultSettings.count > 0 then
      " | <span class=\"tuned-badge\">" + (.k10Configuration.nonDefaultSettings.count | tostring) + " non-default settings</span>"
    else "" end) +
    "</p>

    <div class=\"config-grid\">
      <div class=\"card security-card\">
        <strong>\uD83D\uDD10 Security</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Authentication</span><span class=\"stat-value\">" +
          (if .k10Configuration.security.authentication.method == "None" or .k10Configuration.security.authentication.method == "none" then
            "<span class=\"badge error\">\u2717 None</span>"
          else
            "<span class=\"badge ok\">" + .k10Configuration.security.authentication.method + "</span>"
          end) +
          (if .k10Configuration.security.authentication.details then " <small>" + .k10Configuration.security.authentication.details + "</small>" else "" end) +
        "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">KMS Encryption</span><span class=\"stat-value\">" +
          (if .k10Configuration.security.encryption.provider == "None" or .k10Configuration.security.encryption.provider == "none" then
            "<span class=\"badge info\">None</span>"
          else
            "<span class=\"badge ok\">" + .k10Configuration.security.encryption.provider + "</span>"
          end) +
          (if .k10Configuration.security.encryption.details then " <small>" + .k10Configuration.security.encryption.details + "</small>" else "" end) +
        "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">FIPS Mode</span><span class=\"stat-value\">" + boolBadge(.k10Configuration.security.fipsMode) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Network Policies</span><span class=\"stat-value\">" + boolBadge(.k10Configuration.security.networkPolicies) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Audit Logging</span><span class=\"stat-value\">" + boolBadge(.k10Configuration.security.auditLogging.enabled) +
          (if .k10Configuration.security.auditLogging.targets then " <small>(" + .k10Configuration.security.auditLogging.targets + ")</small>" else "" end) +
        "</span></div>" +
        (if .k10Configuration.security.customCaCertificate then
          "<div class=\"stat-row\"><span class=\"stat-label\">Custom CA</span><span class=\"stat-value\">" + .k10Configuration.security.customCaCertificate + "</span></div>"
        else "" end) +
        "<div class=\"stat-row\"><span class=\"stat-label\">SCC</span><span class=\"stat-value\">" + boolBadge(.k10Configuration.security.scc) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">VAP</span><span class=\"stat-value\">" + boolBadge(.k10Configuration.security.vap) + "</span></div>
      </div>

      <div class=\"card config-card\">
        <strong>\uD83C\uDFE0 Dashboard Access</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Method</span><span class=\"stat-value\">" + .k10Configuration.dashboardAccess.method + "</span></div>" +
        (if .k10Configuration.dashboardAccess.host then
          "<div class=\"stat-row\"><span class=\"stat-label\">Host</span><span class=\"stat-value\"><code>" + .k10Configuration.dashboardAccess.host + "</code></span></div>"
        else "" end) +
      "</div>
    </div>

    <div class=\"config-grid\">
      <div class=\"card\">
        <strong>\u26A1 Concurrency Limiters</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">CSI Snapshots/Cluster</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.csiSnapshotsPerCluster; "10") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Exports/Cluster</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.snapshotExportsPerCluster; "10") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Exports/Action</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.snapshotExportsPerAction; "3") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Restores/Cluster</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.volumeRestoresPerCluster; "10") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Restores/Action</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.volumeRestoresPerAction; "3") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">VM Snapshots/Cluster</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.vmSnapshotsPerCluster; "1") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">GVB/Cluster</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.genericVolumeBackupsPerCluster; "10") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Executor Replicas</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.executorReplicas; "3") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Executor Threads</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.executorThreads; "8") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Workload Snapshots/Action</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.workloadSnapshotsPerAction; "5") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Workload Restores/Action</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.concurrencyLimiters.workloadRestoresPerAction; "3") + "</span></div>
      </div>

      <div class=\"card\">
        <strong>\u23F0 Timeouts</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Blueprint Backup</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.timeouts.blueprintBackup; "45") + " min</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Blueprint Restore</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.timeouts.blueprintRestore; "600") + " min</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Blueprint Hooks</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.timeouts.blueprintHooks; "20") + " min</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Blueprint Delete</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.timeouts.blueprintDelete; "45") + " min</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Worker Pod Ready</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.timeouts.workerPodReady; "15") + " min</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Job Wait</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.timeouts.jobWait; "600") + " min</span></div>
      </div>
    </div>

    <div class=\"config-grid\">
      <div class=\"card\">
        <strong>\uD83D\uDCBE Datastore Parallelism</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">File Uploads</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.datastore.parallelUploads; "8") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">File Downloads</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.datastore.parallelDownloads; "8") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Block Uploads</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.datastore.parallelBlockUploads; "8") + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Block Downloads</span><span class=\"stat-value\">" + tunedBadge(.k10Configuration.datastore.parallelBlockDownloads; "8") + "</span></div>
      </div>

      <div class=\"card\">
        <strong>\uD83D\uDCE6 Persistence</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Default Size</span><span class=\"stat-value\"><code>" + .k10Configuration.persistence.defaultSize + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Catalog</span><span class=\"stat-value\"><code>" + .k10Configuration.persistence.catalogSize + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Jobs</span><span class=\"stat-value\"><code>" + .k10Configuration.persistence.jobsSize + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Logging</span><span class=\"stat-value\"><code>" + .k10Configuration.persistence.loggingSize + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Metering</span><span class=\"stat-value\"><code>" + .k10Configuration.persistence.meteringSize + "</code></span></div>" +
        (if .k10Configuration.persistence.storageClass then
          "<div class=\"stat-row\"><span class=\"stat-label\">Storage Class</span><span class=\"stat-value\"><code>" + .k10Configuration.persistence.storageClass + "</code></span></div>"
        else "" end) +
      "</div>
    </div>

    <div class=\"config-grid\">
      <div class=\"card\">
        <strong>\u267B\uFE0F Garbage Collector</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">Keep Max Actions</span><span class=\"stat-value\"><code>" + .k10Configuration.garbageCollector.keepMaxActions + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Period</span><span class=\"stat-value\"><code>" + .k10Configuration.garbageCollector.daemonPeriod + "</code></span></div>
      </div>

      <div class=\"card\">
        <strong>\uD83D\uDD27 Features &amp; Settings</strong>
        <div class=\"stat-row\"><span class=\"stat-label\">GVB Sidecar</span><span class=\"stat-value\">" + boolBadge(.k10Configuration.features.gvbSidecarInjection) + "</span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Log Level</span><span class=\"stat-value\"><code>" + .k10Configuration.logLevel + "</code></span></div>" +
        (if .k10Configuration.clusterName then
          "<div class=\"stat-row\"><span class=\"stat-label\">Cluster Name</span><span class=\"stat-value\">" + .k10Configuration.clusterName + "</span></div>"
        else "" end) +
        "<div class=\"stat-row\"><span class=\"stat-label\">Security Context (runAsUser)</span><span class=\"stat-value\"><code>" + .k10Configuration.security.securityContext.runAsUser + "</code></span></div>
        <div class=\"stat-row\"><span class=\"stat-label\">Security Context (fsGroup)</span><span class=\"stat-value\"><code>" + .k10Configuration.security.securityContext.fsGroup + "</code></span></div>
      </div>
    </div>" +

    (if .k10Configuration.excludedApps.count > 0 then
      (.k10Configuration.excludedApps.items // []) as $exAppItems |
      "<h3>Excluded Applications (global / Helm)</h3>
      <div class=\"warning-box\">\u26a0 <strong>" + (.k10Configuration.excludedApps.count | tostring) + " application(s) excluded from backup</strong>: " +
        ([$exAppItems[:15][]? | "<code>" + . + "</code>"] | join(", ")) +
        (if ($exAppItems | length) > 15 then ", <em>... and " + (($exAppItems | length) - 15 | tostring) + " more</em>" else "" end) +
      "</div>"
    else "" end)
    + (if ((.k10Configuration.policyExclusions.status // "OK") == "NOT_ASSESSED") then
      "<h3>Policy-level Exclusions</h3>
      <div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The policy-level exclusions could not be computed (" + (.k10Configuration.policyExclusions.reason | tostring) + "); this is <em>not</em> the same as &ldquo;no exclusion&rdquo;.</div>"
    elif (.k10Configuration.policyExclusions.count // 0) > 0 then
      "<h3>Policy-level Exclusions</h3>
      <div class=\"info-box\">\u2139 <strong>" + (.k10Configuration.policyExclusions.count | tostring) + " policy(ies)</strong> exclude namespaces via a selector exception (<code>!pattern</code>, stored as <code>NotIn</code>). This is <em>not</em> the same as a globally excluded application: another policy may still protect these namespaces.</div>"
      + ([ .k10Configuration.policyExclusions.byPolicy[]? |
          (.matchedNamespaces // []) as $matchedNs |
          "<div class=\"info-box\"><strong>" + .policy + "</strong> excludes " +
          ([.patterns[]? | "<code>" + . + "</code>"] | join(", ")) +
          " &rarr; <strong>" + ($matchedNs | length | tostring) + "</strong> live namespace(s)" +
          (if ($matchedNs | length) > 0 then ": " + ([$matchedNs[:15][]? | "<code>" + . + "</code>"] | join(", ")) + (if ($matchedNs | length) > 15 then ", <em>... and " + (($matchedNs | length) - 15 | tostring) + " more</em>" else "" end) else "" end) +
          "</div>" ] | join(""))
    else "" end)
  else
    "<div class=\"info-box\">K10 configuration data not available. Requires Kasten Discovery Lite v1.8+.</div>"
  end)
+ "

<!-- ============================================ -->
<!-- v2.0 sections (additive, before footer)      -->
<!-- ============================================ -->

<!-- Ransomware Readiness Score (NEW v2.0) -->
<h2>\uD83D\uDEE1\uFE0F Ransomware Readiness Score<span class=\"new-badge\">v2.0</span></h2>"
+ (if .ransomwareReadiness then
    (.ransomwareReadiness.grade // "?") as $grade |
    "<div class=\"card ransomware-card\">
       <div class=\"grade-display grade-" + ($grade | ascii_downcase) + "\">" + $grade + "</div>
       <div style=\"display:inline-block; vertical-align:middle;\">
         <strong style=\"font-size: 1.1rem;\">Score: " + (.ransomwareReadiness.score | tostring) + " / " + (.ransomwareReadiness.maxScore | tostring) + "</strong><br>
         <span style=\"color:#57606a; font-size:0.9rem;\">Synthesis of 8 security pillars. Intended for executive / CISO communication. Pillar weighting is empirical; review against your threat model.</span>
       </div>
     </div>

     <h3>Pillar breakdown</h3>
     <div class=\"card\">" +
     ([.ransomwareReadiness.pillars | to_entries[] |
        .key as $k |
        .value as $v |
        ($v.score) as $s |
        ($v.max) as $m |
        (if ($v.assessed == false) then "<span class=\"pillar-partial\">[NOT ASSESSED]</span>"
         elif $s >= $m then "<span class=\"pillar-ok\">[OK]</span>"
         elif $s > 0 then "<span class=\"pillar-partial\">[PARTIAL]</span>"
         else "<span class=\"pillar-fail\">[FAIL]</span>" end) as $status |
        ({
          immutability: "Immutability",
          offClusterExport: "Off-cluster export",
          authentication: "Authentication",
          disasterRecovery: "Disaster Recovery",
          auditLogging: "Audit logging",
          kmsEncryption: "KMS encryption",
          networkPolicies: "Network policies",
          tlsVerification: "TLS verification"
        }[$k] // $k) as $pillarLabel |
        "<div class=\"pillar-row\">
           " + $status + "
           <span><strong>" + $pillarLabel + "</strong></span>
           <span class=\"pillar-score\">" + ($s | tostring) + "/" + ($m | tostring) + "</span>
           <span class=\"pillar-evidence\">" + (if ($v.assessed == false) then "not assessed: partial policy set, an exporting policy may be unseen" elif $v.evidence then "detected" else "not detected" end) + "</span>
         </div>"
     ] | join("")) +
     "</div>" +

     (if (.ransomwareReadiness.scoreIsLowerBound // false) then
       "<div class=\"info-box\">\u2139 <strong>Score is a lower bound.</strong> The policy set is partial (see the policy scope notice under Backup Policies), so the Off-cluster export pillar could not be assessed: no points are counted as lost for it and it is not named as the biggest gap.</div>"
     else "" end) +

     (if .ransomwareReadiness.biggestGap then
       "<div class=\"biggest-gap\"><strong>\u26a0 Biggest gap:</strong> " +
       .ransomwareReadiness.biggestGap.pillar +
       " (-" + (.ransomwareReadiness.biggestGap.pointsLost | tostring) + " points). Closing this gap is the single highest-impact action available." +
       "</div>"
     else "" end) +

     (if ((.ransomwareReadiness.pillars.tlsVerification.profilesSkippingTls // []) | length) > 0 then
       "<div class=\"warning-box\">\u26a0 <strong>Profile(s) skipping TLS verification</strong>: " +
       ([.ransomwareReadiness.pillars.tlsVerification.profilesSkippingTls[]? | "<code>" + .name + "</code>"] | join(", ")) +
       "</div>"
     else "" end)
  else
    "<div class=\"info-box\">Ransomware Readiness Score not available. Requires Kasten Discovery Lite v2.0+.</div>"
  end)
+ "

<!-- Effective RPO per Policy (NEW v2.0) -->
<h2>\u23F3 Effective RPO per Policy<span class=\"new-badge\">v2.0</span></h2>"
+ (if (.policyRunStats.effectiveRpo // null) != null then
    # effectiveRpo is an object {items:[...], summary:{...}}; iterate .items.
    # (Type guard keeps a bare array tolerated defensively.)
    (.policyRunStats.effectiveRpo) as $rpoObj |
    (if ($rpoObj | type) == "object" then ($rpoObj.items // []) else ($rpoObj // []) end) as $rpo |
    "<div class=\"grid\">
       <div class=\"card new-feature\"><strong>Policies analysed</strong><div class=\"card-value\">" + (($rpo | length) | tostring) + "</div></div>
       <div class=\"card\"><strong>With theoretical frequency</strong><div class=\"card-value\">" + ([$rpo[] | select(.frequencyTheoreticalSeconds != null)] | length | tostring) + "</div></div>
       <div class=\"card\"><strong>With samples</strong><div class=\"card-value\">" + ([$rpo[] | select(.samples > 0)] | length | tostring) + "</div></div>
       <div class=\"card warning-card\"><strong>In drift</strong><div class=\"card-value\">" + ([$rpo[] | select(.drift == true)] | length | tostring) + "</div></div>
       <div class=\"card\"><strong>Paused</strong><div class=\"card-value\">" + ([$rpo[] | select(.pausedState == "paused")] | length | tostring) + "</div></div>
     </div>
     <p class=\"section-description\">Median interval between consecutive successful (Complete) RunActions over the last 14 days. Drift = median > theoretical \u00d7 1.5.</p>" +
     # #51: 0 samples reads very differently as "paused" (a decision) vs
     # anything else (at best a corroborating signal something is wrong) --
     # this is the one place that note can be given without repeating it on
     # every row of the table below (see pausedBadge for the per-row badge).
     (if (($rpoObj.summary.pausedSchemaStatus // "") != "schema_confirmed") then
        "<div class=\"info-box\">\u2139 Paused/enabled state could not be verified (" + ($rpoObj.summary.pausedSchemaStatus // "unknown") + "): a policy with 0 samples below could be paused OR failing to run -- this report cannot tell which.</div>"
      else "" end) +
     "<table>
       <thead><tr><th>Policy</th><th>Declared</th><th>Theoretical</th><th>Samples</th><th>Median</th><th>Max</th><th>Drift</th></tr></thead>
       <tbody>" +
     ([$rpo[] |
       "<tr>
          <td><strong>" + ((.displayName // .name) | h) + "</strong>" + pausedBadge + "</td>
          <td>" + (.frequencyDeclared // "<em>manual</em>") + "</td>
          <td>" + (if .frequencyTheoreticalSeconds then formatDuration(.frequencyTheoreticalSeconds) else "<em>n/a</em>" end) + "</td>
          <td>" + (.samples | tostring) + "</td>
          <td>" + (if .median != null then formatDuration(.median | floor) else "<em>n/a</em>" end) + "</td>
          <td>" + (if .max != null then formatDuration(.max | floor) else "<em>n/a</em>" end) + "</td>
          <td>" + (if .drift == true then "<span class=\"badge error\">\u2717 drift</span>"
                   elif .drift == false then "<span class=\"badge ok\">\u2713 on schedule</span>"
                   elif .pausedState == "paused" then "<span class=\"badge info\">paused</span>"
                   else "<span class=\"badge info\">n/a</span>" end) + "</td>
        </tr>"
     ] | join("")) +
     "</tbody></table>"
  else
    "<div class=\"info-box\">Effective RPO data not available. Requires Kasten Discovery Lite v2.0+.</div>"
  end)
+ "

<!-- Policy Analysis: Empty + Redundant (NEW v2.0) -->
<h2>\uD83D\uDD0D Policy Analysis<span class=\"new-badge\">v2.0</span></h2>"
+ (if ((.policyAnalysis.status // "OK") == "NOT_ASSESSED") then
    "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The policy analysis could not be computed (" + (.policyAnalysis.reason | tostring) + "); this is <em>not</em> the same as &ldquo;no empty policy and no redundant pair&rdquo;.</div>"
  elif (.policyAnalysis.summary // null) != null then
    (.policyAnalysis.summary) as $s |
    "<p class=\"section-description\">App policies only (system DR/reports policies excluded). Selectors are resolved against the live namespace inventory to compute the effective coverage.</p>
     <div class=\"grid\">
       <div class=\"card\"><strong>Total policies analysed</strong><div class=\"card-value\">" + ($s.totalPolicies | tostring) + "</div></div>
       <div class=\"card warning-card\"><strong>Empty (coverage = 0)</strong><div class=\"card-value\">" + ($s.emptyCount | tostring) + "</div></div>
       <div class=\"card\"><strong>Unresolvable</strong><div class=\"card-value\">" + ($s.unresolvableCount | tostring) + "</div></div>
       <div class=\"card warning-card\"><strong>Refs non-existing NS</strong><div class=\"card-value\">" + ($s.withNonExistingNsCount | tostring) + "</div></div>
       <div class=\"card warning-card\"><strong>Redundant pairs (genuine)</strong><div class=\"card-value\">" + ($s.redundantPairsGenuine | tostring) + "</div></div>
       <div class=\"card\"><strong>Redundant pairs (with catch-all)</strong><div class=\"card-value\">" + ($s.redundantPairsWithCatchall | tostring) + "</div></div>
       <div class=\"card\"><strong>Paused (excluded)</strong><div class=\"card-value\">" + ($s.pausedCount // 0 | tostring) + "</div></div>
     </div>" +

     # #51: paused policies are pulled OUT of coverage and redundant-pair
     # checks before this page ever sees them (KDL.sh, not this renderer,
     # decides that) -- this box says so, or says the state could not be
     # confirmed at all, instead of a silent "0" either way.
     (if (($s.pausedSchemaStatus // "") != "schema_confirmed") then
       "<div class=\"info-box\">\u2139 Paused/enabled state could not be verified on this cluster (" + ($s.pausedSchemaStatus // "unknown") + "). Every policy below is treated as active, exactly as it was before this was tracked.</div>"
     else "" end) +

     (if ($s.pausedCount // 0) > 0 then
       "<h3>Paused policies</h3>
       <div class=\"info-box\">\u23F8 Excluded from selector-based coverage above and from the redundant-pair checks below. A namespace whose only policy is one of these is not counted as protected unless it has a successful backup on record.</div>
       <table>
         <thead><tr><th>Policy</th><th>Selector kind</th><th>Targeted namespaces</th></tr></thead>
         <tbody>" +
       ([.policyAnalysis.resolved[]? | select(.pausedState == "paused") |
         "<tr>
            <td><strong>" + ((.displayName // .name) | h) + "</strong></td>
            <td><code>" + .selectorKind + "</code></td>
            <td>" + (.targetedCount | tostring) + "</td>
          </tr>"
       ] | join("")) +
       "</tbody></table>"
     else "" end) +

     (if ($s.emptyCount // 0) > 0 then
       "<h3>Empty policies</h3>
       <div class=\"warning-box\">\u26a0 These policies target 0 effective namespaces. Either the selector matches nothing, or <code>matchNames</code> lists non-existing namespaces.</div>
       <table>
         <thead><tr><th>Policy</th><th>Selector kind</th><th>Targeted</th><th>Effective</th></tr></thead>
         <tbody>" +
       ([.policyAnalysis.emptyPolicies[]? |
         "<tr>
            <td><strong>" + ((.displayName // .name) | h) + "</strong></td>
            <td><code>" + .selectorKind + "</code></td>
            <td>" + (.targetedCount | tostring) + "</td>
            <td>" + (.effectiveCount | tostring) + "</td>
          </tr>"
       ] | join("")) +
       "</tbody></table>"
     else "" end) +

     (if ($s.redundantPairsGenuine // 0) > 0 then
       "<h3>Redundant pairs (genuine overlap)</h3>
       <div class=\"warning-box\">\u26a0 These pairs share at least one namespace and at least one action. Two policies running on the same workload waste runtime and may produce conflicting restore points.</div>
       <table>
         <thead><tr><th>Policy A</th><th>Policy B</th><th>Shared namespaces</th><th>Shared actions</th><th>Same frequency</th></tr></thead>
         <tbody>" +
       ([.policyAnalysis.redundantPairs[]? | select(.involvesCatchall | not) |
         "<tr>
            <td><strong>" + ((.policyDisplayNames[0] // .policies[0]) | h) + "</strong></td>
            <td><strong>" + ((.policyDisplayNames[1] // .policies[1]) | h) + "</strong></td>
            <td>" + (.sharedNamespaces | join(", ")) + "</td>
            <td>" + (.sharedActions | join(", ")) + "</td>
            <td>" + (if .sameFrequency then "<span class=\"badge warn\">\u26a0 yes</span>" else "<span class=\"badge info\">no</span>" end) + "</td>
          </tr>"
       ] | join("")) +
       "</tbody></table>"
     else "" end) +

     (if ($s.withNonExistingNsCount // 0) > 0 then
       "<h3>Policies referencing non-existing namespaces</h3>
       <table>
         <thead><tr><th>Policy</th><th>Non-existing references</th></tr></thead>
         <tbody>" +
       ([.policyAnalysis.policiesWithNonExistingReferences[]? |
         "<tr>
            <td><strong>" + .name + "</strong></td>
            <td>" + ([.nonExistingReferences[]? | "<code>" + . + "</code>"] | join(", ")) + "</td>
          </tr>"
       ] | join("")) +
       "</tbody></table>"
     else "" end) +

     (if ($s.emptyCount // 0) == 0 and ($s.redundantPairsGenuine // 0) == 0 and ($s.withNonExistingNsCount // 0) == 0 then
       "<div class=\"success-box\">\u2713 <strong>No empty or redundant policies detected.</strong></div>"
     else "" end)
  else
    "<div class=\"info-box\">Policy analysis data not available. Requires Kasten Discovery Lite v2.0+.</div>"
  end)
+ "

<!-- K10 RBAC Inventory (NEW v2.0) -->
<h2>\uD83D\uDD11 K10 RBAC Inventory<span class=\"new-badge\">v2.0</span></h2>"
+ (if (.k10Rbac // null) != null then
    (.k10Rbac.accessibility) as $acc |
    (.k10Rbac.subjects) as $subj |
    "<div class=\"card rbac-card\">
       <strong>Access status</strong><br>" +
       (if $acc.fullyAccessible then
         "<span class=\"badge ok\">\u2713 All RBAC resources accessible</span>"
       else
         "<span class=\"badge warn\">\u26a0 Partial access</span><br>
         <span style=\"color:#57606a; font-size:0.9rem;\">" + $acc.note + "</span><br>" +
         (if ($acc.clusterRoles | not) then "<div style=\"color:#dc2626;\">\u2717 ClusterRoles read DENIED</div>" else "" end) +
         (if ($acc.clusterRoleBindings | not) then "<div style=\"color:#dc2626;\">\u2717 ClusterRoleBindings read DENIED</div>" else "" end) +
         (if ($acc.roles | not) then "<div style=\"color:#dc2626;\">\u2717 Roles read DENIED</div>" else "" end) +
         (if ($acc.roleBindings | not) then "<div style=\"color:#dc2626;\">\u2717 RoleBindings read DENIED</div>" else "" end)
       end) +
     "</div>

     <div class=\"grid\">
       <div class=\"card\"><strong>ClusterRoles</strong><div class=\"card-value\">" + (.k10Rbac.clusterRoles.count | tostring) + "</div></div>
       <div class=\"card\"><strong>ClusterRoleBindings</strong><div class=\"card-value\">" + (.k10Rbac.clusterRoleBindings.count | tostring) + "</div></div>
       <div class=\"card\"><strong>Roles</strong><div class=\"card-value\">" + (.k10Rbac.roles.count | tostring) + "</div></div>
       <div class=\"card\"><strong>RoleBindings</strong><div class=\"card-value\">" + (.k10Rbac.roleBindings.count | tostring) + "</div></div>
     </div>

     <h3>Subjects with K10 access</h3>
     <div class=\"grid\">
       <div class=\"card new-feature\"><strong>Total subjects</strong><div class=\"card-value\">" + ($subj.total | tostring) + "</div></div>
       <div class=\"card\"><strong>Users</strong><div class=\"card-value\">" + ($subj.users | tostring) + "</div></div>
       <div class=\"card\"><strong>Groups</strong><div class=\"card-value\">" + ($subj.groups | tostring) + "</div></div>
       <div class=\"card\"><strong>ServiceAccounts</strong><div class=\"card-value\">" + ($subj.serviceAccounts | tostring) + "</div></div>
     </div>" +

     (([$subj.items[]? | select(.kind == "User" or .kind == "Group")]) as $humans |
      if ($humans | length) > 0 then
       "<h3>Users &amp; Groups (audit-relevant)</h3>
       <table>
         <thead><tr><th>Kind</th><th>Name</th><th>Namespace</th></tr></thead>
         <tbody>" +
       ([$humans | sort_by(.kind, .name) | .[] |
         "<tr>
            <td><span class=\"badge " + (if .kind == "Group" then "info" else "ok" end) + "\">" + .kind + "</span></td>
            <td><code>" + .name + "</code></td>
            <td>" + (.namespace // "<em>cluster-wide</em>") + "</td>
          </tr>"
       ] | join("")) +
       "</tbody></table>"
      else "" end) +

     (([.k10Rbac.clusterRoles.items[]? | select(.verbsAll or .resourcesAll) | .name]) as $wildcards |
      if ($wildcards | length) > 0 then
       "<div class=\"info-box\"><strong>Informational:</strong> Wildcard ClusterRole(s) detected (the K10 admin role is wildcard by design): " +
       ([$wildcards[] | "<code>" + . + "</code>"] | join(", ")) + "</div>"
      else "" end)
  else
    "<div class=\"info-box\">K10 RBAC inventory not available. Requires Kasten Discovery Lite v2.0+.</div>"
  end)
+ (if .retentionAnalysis then
    "<h2>♻️ Retention Analysis</h2>" +
    (.retentionAnalysis.snapshotRetentionZero as $z |
     if ($z.count // 0) > 0 then
       "<div class=\"warning-box\">⚠ <strong>" + ($z.count | tostring) + " policy(ies) with no/zero snapshot retention</strong> — no fast local recovery. <small>" + (($z.note // "") | h) + "</small><br>" + ([$z.items[]? | "<code>" + (. | h) + "</code>"] | join(" ")) + "</div>"
     else "" end) +
    (.retentionAnalysis.snapshotRetentionHigh as $h |
     if ($h.count // 0) > 0 then
       "<div class=\"info-box\">ℹ <strong>" + ($h.count | tostring) + " policy(ies) with high snapshot retention</strong>. <small>" + (($h.note // "") | h) + "</small><br>" + ([$h.items[]? | "<code>" + (. | h) + "</code>"] | join(" ")) + "</div>"
     else "" end) +
    (.retentionAnalysis.exportWithoutExplicitRetention as $e |
     if ($e.count // 0) > 0 then
       "<div class=\"info-box\">ℹ <strong>" + ($e.count | tostring) + " policy(ies) export without explicit retention</strong> (export inherits snapshot retention). <small>" + (($e.note // "") | h) + "</small><br>" + ([$e.items[]? | "<code>" + (. | h) + "</code>"] | join(" ")) + "</div>"
     else "" end)
  else "" end)
+ (if ((.policiesWithoutExport.count // 0) > 0) then
    "<h2>📤 Policies Without Export</h2>
     <div class=\"warning-box\">⚠ <strong>" + (.policiesWithoutExport.count | tostring) + " policy(ies) have no export action</strong> — backups stay on-cluster only (no off-site copy).<br>" +
     ([.policiesWithoutExport.items[]? | "<code>" + (. | h) + "</code>"] | join(" ")) +
     "</div>"
  else "" end)
+ (if ((.profileValidation.items // []) | length) > 0 then
    "<h2>📦 Location Profile Validation</h2>" +
    (if (.profileValidation.failedCount // 0) > 0 then
       "<div class=\"warning-box\">⚠ <strong>" + (.profileValidation.failedCount | tostring) + " profile(s) failing validation.</strong></div>"
     else
       "<div class=\"success-box\">✓ All location profiles pass validation.</div>"
     end) +
    "<table><thead><tr><th>Profile</th><th>State</th><th>Error</th></tr></thead><tbody>" +
    ([.profileValidation.items[]? |
       "<tr><td><strong>" + (.name | h) + "</strong></td><td>" + badge(.state) + "</td><td>" + (if (.error // null) == null then "<em>none</em>" else ((.error | tostring) | h) end) + "</td></tr>"
    ] | join("")) +
    "</tbody></table>"
  else "" end)
+ (if .storageClasses then
    "<h2>🗄️ Storage Classes</h2>" +
    (if (.storageClasses.rbacAccessible == false) then
       "<div class=\"info-box\">StorageClasses read access denied (RBAC).</div>"
     else
       "<table><thead><tr><th>Name</th><th>Provisioner</th><th>Default</th><th>Reclaim</th><th>Binding Mode</th><th>Expandable</th></tr></thead><tbody>" +
       ([.storageClasses.items[]? |
         "<tr><td><strong>" + (.name | h) + "</strong></td><td><code>" + (.provisioner | h) + "</code></td><td>" + (if .isDefault then "<span class=\"badge ok\">✓ default</span>" else "" end) + "</td><td>" + ((.reclaimPolicy // "—") | h) + "</td><td>" + ((.bindingMode // "—") | h) + "</td><td>" + (if .expandable then "<span class=\"badge ok\">yes</span>" else "<span class=\"badge warn\">no</span>" end) + "</td></tr>"
       ] | join("")) +
       "</tbody></table>"
     end)
  else "" end)
+ (if .volumeSnapshotClasses then
    "<h2>📸 Volume Snapshot Classes</h2>" +
    (if (.volumeSnapshotClasses.rbacAccessible == false) then
       "<div class=\"info-box\">VolumeSnapshotClasses read access denied (RBAC).</div>"
     else
       (if (((.volumeSnapshotClasses.defaultCount // 0) == 0) and ((.volumeSnapshotClasses.count // 0) > 0)) then
          "<div class=\"warning-box\">⚠ <strong>No default VolumeSnapshotClass</strong> — a common, easily-overlooked cause of snapshot/backup failures when a policy does not pin a class explicitly.</div>"
        else "" end) +
       (if ((.volumeSnapshotClasses.csiDriversWithoutVsc.count // 0) > 0) then
          "<div class=\"warning-box\">⚠ <strong>" + (.volumeSnapshotClasses.csiDriversWithoutVsc.count | tostring) + " CSI driver(s) in use by a StorageClass have NO VolumeSnapshotClass</strong>: " + ([.volumeSnapshotClasses.csiDriversWithoutVsc.drivers[]? | "<code>" + (. | h) + "</code>"] | join(", ")) + ". Kasten cannot take CSI snapshots of volumes on these drivers and will fall back to generic volume backup — slower, and it requires the workload to tolerate it. Create a VolumeSnapshotClass for each driver listed.</div>"
        else "" end) +
       (if ((.volumeSnapshotClasses.provisionerClassification.inTree.count // 0) > 0) then
          "<div class=\"info-box\">ℹ " + (.volumeSnapshotClasses.provisionerClassification.inTree.count | tostring) + " legacy in-tree provisioner(s) in use: " + ([.volumeSnapshotClasses.provisionerClassification.inTree.provisioners[]? | "<code>" + (. | h) + "</code>"] | join(", ")) + ". CSI snapshots do not apply to these — a VolumeSnapshotClass would not help; Kasten uses generic volume backup. Migrating these StorageClasses to their CSI equivalent is what unlocks snapshot-based backup.</div>"
        else "" end) +
       (if ((.volumeSnapshotClasses.provisionerClassification.unrecognised.count // 0) > 0) then
          "<div class=\"info-box\">ℹ " + (.volumeSnapshotClasses.provisionerClassification.unrecognised.count | tostring) + " provisioner(s) could not be classified as CSI or in-tree: " + ([.volumeSnapshotClasses.provisionerClassification.unrecognised.provisioners[]? | "<code>" + (. | h) + "</code>"] | join(", ")) + ". Verify their snapshot capability manually." + (if (.volumeSnapshotClasses.provisionerClassification.classificationSource == "name-heuristic") then " The CSIDriver API was not readable, so classification fell back to driver naming." else "" end) + "</div>"
        else "" end) +
       "<table><thead><tr><th>Name</th><th>Driver</th><th>Deletion Policy</th><th>Default</th></tr></thead><tbody>" +
       ([.volumeSnapshotClasses.items[]? |
         "<tr><td><strong>" + (.name | h) + "</strong></td><td><code>" + (.driver | h) + "</code></td><td>" + ((.deletionPolicy // "—") | h) + "</td><td>" + (if .isDefault then "<span class=\"badge ok\">✓</span>" else "" end) + "</td></tr>"
       ] | join("")) +
       "</tbody></table>"
     end)
  else "" end)
+ "

<!-- ============================================ -->
<!-- v1.9.x sections restored in v2.0.2 (regression) -->
<!-- These were rendered by the v1.9.2 generator but dropped when the v2.0  -->
<!-- generator forked from v1.8.3. Data was always present in the JSON.     -->
<!-- ============================================ -->

<!-- Stuck Actions -->
<h2>⏳ Stuck Actions</h2>"
+ (if .stuckActions and (.stuckActions.count // 0) > 0 then
    "<p class=\"section-description\">Actions in <code>Running</code> state for more than " + ((.stuckActions.thresholdHours // 24) | tostring) + " hours.</p>
    <div class=\"warning-box\">⚠ <strong>" + (.stuckActions.count | tostring) + " stuck action(s) detected</strong></div>
    <table>
    <thead><tr><th>Kind</th><th>Name</th><th>Namespace</th><th>Policy</th><th>Age</th></tr></thead>
    <tbody>" +
    ([.stuckActions.items[]? | "<tr>
      <td>" + (.kind // "") + "</td>
      <td><code>" + (.name // "") + "</code></td>
      <td><code>" + (.namespace // "N/A") + "</code></td>
      <td>" + (if .policy != "" then "<code>" + .policy + "</code>" else "<em>n/a</em>" end) + "</td>
      <td>" + ((.ageHours // 0) | tostring) + "h</td>
    </tr>"] | join("")) +
    "</tbody></table>"
  elif .stuckActions then
    "<div class=\"success-box\">✓ <strong>No stuck actions detected.</strong></div>"
  else "" end)
+ "

<!-- Per-Namespace Protection Status -->
<h2>📅 Per-Namespace Protection Status</h2>"
+ (if ((.namespaceProtectionStatus.status // "OK") == "NOT_ASSESSED") then
    "<div class=\"info-box\">\u2139 <strong>Not assessed.</strong> The per-namespace protection status could not be computed (" + (.namespaceProtectionStatus.reason | tostring) + "); this is <em>not</em> the same as &ldquo;every namespace has a recent backup&rdquo;.</div>"
  elif .namespaceProtectionStatus then
    "<p class=\"section-description\">Last successful backup / export / restore per application namespace. Stale = backup older than " + ((.namespaceProtectionStatus.thresholdDays // 7) | tostring) + " days.</p>
    <div class=\"grid\">
      <div class=\"card\"><strong>Namespaces Analyzed</strong><div class=\"card-value\">" + (.namespaceProtectionStatus.total | tostring) + "</div></div>
      <div class=\"card\"><strong>Stale</strong><div class=\"card-value\">" + (.namespaceProtectionStatus.stale | tostring) + "</div></div>
      <div class=\"card\"><strong>Never Backed Up</strong><div class=\"card-value\">" + (.namespaceProtectionStatus.neverBackedUp | tostring) + "</div></div>
    </div>" +
    (if (.namespaceProtectionStatus.total // 0) > 0 then
      "<table>
      <thead><tr><th>Status</th><th>Namespace</th><th>Last Backup</th><th>Age</th><th>Last Export</th><th>Last Restore</th></tr></thead>
      <tbody>" +
      ([.namespaceProtectionStatus.items
        | sort_by(if .lastBackup == null then "0000" else .lastBackup end)
        | .[0:20][]? | "<tr>
        <td>" + (
          if .lastBackup == null then "<span class=\"badge error\">NEVER</span>"
          elif .stale then "<span class=\"badge warn\">STALE</span>"
          else "<span class=\"badge ok\">OK</span>" end
        ) + "</td>
        <td><code>" + .namespace + "</code></td>
        <td>" + (if .lastBackup then (.lastBackup | split("T")[0]) else "<em>never</em>" end) + "</td>
        <td>" + (if .backupAgeDays != null then (.backupAgeDays | tostring) + "d" else "—" end) + "</td>
        <td>" + (if .lastExport then (.lastExport | split("T")[0]) else "—" end) + "</td>
        <td>" + (if .lastRestore then (.lastRestore | split("T")[0]) else "—" end) + "</td>
      </tr>"] | join("")) +
      "</tbody></table>" +
      (if (.namespaceProtectionStatus.total // 0) > 20 then
        "<p class=\"section-description\"><em>... and " + ((.namespaceProtectionStatus.total - 20) | tostring) + " more (see JSON for full list)</em></p>"
      else "" end)
    else
      "<div class=\"info-box\">No application namespaces to evaluate.</div>"
    end)
  else "" end)
+ "

<!-- RestorePoints by Namespace - Top 5 -->
<h2>📍 RestorePoints by Namespace - Top 5</h2>"
+ (if .restorePointsByNamespace and (.restorePointsByNamespace.top5 // [] | length) > 0 then
    "<p class=\"section-description\">Namespaces driving the most catalog entries — useful for capacity planning.</p>
    <table>
    <thead><tr><th>Namespace</th><th>RestorePoint Count</th></tr></thead>
    <tbody>" +
    ([.restorePointsByNamespace.top5[]? | "<tr>
      <td><code>" + .namespace + "</code></td>
      <td>" + (.count | tostring) + "</td>
    </tr>"] | join("")) +
    "</tbody></table>"
  elif .restorePointsByNamespace then
    "<div class=\"info-box\">No RestorePoints found.</div>"
  else "" end)
+ "

<!-- Import Policies -->
<h2>📥 Import Policies</h2>"
+ (if .importPolicies and (.importPolicies.count // 0) > 0 then
    "<p class=\"section-description\">Multi-cluster catalog imports. Most relevant when cluster role is <code>secondary</code>.</p>
    <table>
    <thead><tr><th>Policy</th><th>Frequency</th><th>Profile</th></tr></thead>
    <tbody>" +
    ((.policyCollection.k10Namespace // "kasten-io") as $pck | [.importPolicies.items[]? | "<tr>
      <td><code>" + .name + "</code>" + polNs($pck) + "</td>
      <td>" + (.frequency // "manual") + "</td>
      <td>" + (if .profile != "" then "<code>" + .profile + "</code>" else "<em>—</em>" end) + "</td>
    </tr>"] | join("")) +
    "</tbody></table>"
  elif .importPolicies and .multiCluster.role == "secondary" then
    "<div class=\"warning-box\">⚠ Secondary cluster but no import policy configured.</div>"
  elif .importPolicies then
    "<div class=\"info-box\">No import policies configured (used for multi-cluster catalog imports).</div>"
  else "" end)
+ "

<!-- Reports Policy State -->
<h2>📊 k10-system-reports-policy</h2>"
+ (if .reportsPolicy then
    (if .reportsPolicy.exists == false then
      "<div class=\"warning-box\">⚠ <strong>Reports policy not found.</strong> Export Storage and Deduplication metrics will be unavailable without it.</div>"
    else
      "<p class=\"section-description\">" + (.reportsPolicy.note // "") + "</p>
      <div class=\"grid\">
        <div class=\"card\"><strong>Exists</strong><div class=\"card-value\">" + boolBadge(.reportsPolicy.exists) + "</div></div>
        <div class=\"card\"><strong>Frequency</strong><div class=\"card-value\">" + (.reportsPolicy.frequency // "N/A") + "</div></div>
        <div class=\"card\"><strong>ReportActions</strong><div class=\"card-value\">" + ((.reportsPolicy.reportActionsCount // 0) | tostring) + "</div></div>
        <div class=\"card\"><strong>Last State</strong><div class=\"card-value\">" +
          (if .reportsPolicy.lastRun.state == "Complete" then "<span class=\"badge ok\">✓ Complete</span>"
           elif .reportsPolicy.lastRun.state == "Failed" then "<span class=\"badge error\">✗ Failed</span>"
           else "<span class=\"badge info\">" + (.reportsPolicy.lastRun.state // "N/A") + "</span>" end) +
          "</div></div>" +
        (if .reportsPolicy.lastRun.timestamp and .reportsPolicy.lastRun.timestamp != "N/A" then
          "<div class=\"card\"><strong>Last Run</strong><div class=\"card-value\">" + (.reportsPolicy.lastRun.timestamp | split("T")[0]) + "</div></div>"
        else "" end) +
      "</div>"
    end)
  else "" end)
+ "


<div class=\"footer\">
  <strong>Kasten Discovery Lite" + (if .kdlVersion then " v" + .kdlVersion else "" end) + "</strong><br>
  This report provides observational signals only and does not assert compliance.<br>
  Generated from JSON output of Kasten Discovery Lite script on " + (genstamp | strftime("%Y-%m-%d %H:%M:%S UTC")) + ".
</div>

</main>
</div>

<script>
(function(){
  var root = document.documentElement;
  var body = document.body;
  var content = document.querySelector(`.content`);
  var nav = document.getElementById(`nav`);
  if(!content || !nav){ return; }

  function el(tag, cls){ var e = document.createElement(tag); if(cls){ e.className = cls; } return e; }

  // ---------- 1. build sidebar nav from h2 headings ----------
  var heads = Array.prototype.slice.call(content.querySelectorAll(`h2`));
  var used = {};
  function slug(t){
    var s = (t||``).toLowerCase().replace(/[^a-z0-9]+/g, `-`).replace(/^-+/, ``).replace(/-+$/, ``);
    if(!s){ s = `section`; }
    if(used[s] !== undefined){ used[s] += 1; s = s + `-` + used[s]; } else { used[s] = 0; }
    return s;
  }
  var navLabel = el(`div`, `nav-label`); navLabel.textContent = `Sections`; nav.appendChild(navLabel);

  heads.forEach(function(h){
    var raw = (h.textContent || ``).replace(/v[0-9.]+ *$/, ``);
    var label = raw.replace(/^[^A-Za-z0-9]+/, ``).trim();
    if(!label){ label = `Section`; }
    var id = h.id || slug(label);
    h.id = id;
    // count severities between this h2 and the next -- unless the section
    // publishes its own counts on the heading, because it shows more than one
    // badge per finding
    var crit = 0, warn = 0, n = h.nextElementSibling;
    if(h.hasAttribute(`data-crit`)){
      crit = parseInt(h.getAttribute(`data-crit`), 10) || 0;
      warn = parseInt(h.getAttribute(`data-warn`), 10) || 0;
    } else {
      while(n && n.tagName !== `H2`){
        crit += n.querySelectorAll(`.badge.error, .badge.crit`).length;
        warn += n.querySelectorAll(`.badge.warn`).length;
        n = n.nextElementSibling;
      }
    }
    var a = el(`a`); a.href = `#` + id;
    var lab = el(`span`, `label`); lab.textContent = label; a.appendChild(lab);
    if(crit > 0){ var pc = el(`span`, `pill crit`); pc.textContent = crit; a.appendChild(pc); }
    else if(warn > 0){ var pw = el(`span`, `pill warn`); pw.textContent = warn; a.appendChild(pw); }
    nav.appendChild(a);
  });

  // ---------- 2. scroll-spy ----------
  var links = Array.prototype.slice.call(nav.querySelectorAll(`a`));
  var byId = {};
  links.forEach(function(a){ byId[a.getAttribute(`href`).slice(1)] = a; });
  if(`IntersectionObserver` in window){
    var io = new IntersectionObserver(function(entries){
      entries.forEach(function(e){
        if(e.isIntersecting){
          links.forEach(function(l){ l.classList.remove(`active`); });
          if(byId[e.target.id]){ byId[e.target.id].classList.add(`active`); }
        }
      });
    }, { rootMargin: `-8% 0px -80% 0px` });
    heads.forEach(function(h){ io.observe(h); });
  }

  // ---------- 3. toggles ----------
  function press(btn, on){ btn.setAttribute(`aria-pressed`, on ? `true` : `false`); }
  var themeBtn = document.getElementById(`themeToggle`);
  if(themeBtn){ themeBtn.addEventListener(`click`, function(){
    var dark = root.getAttribute(`data-theme`) !== `light`;
    root.setAttribute(`data-theme`, dark ? `light` : `dark`);
    themeBtn.textContent = dark ? `Dark` : `Light`;
  }); }
  var densBtn = document.getElementById(`densityToggle`);
  if(densBtn){ densBtn.addEventListener(`click`, function(){ press(densBtn, body.classList.toggle(`dense`)); }); }
  var issuesBtn = document.getElementById(`issuesToggle`);
  // Tables register a repaginate callback here. Issues-only hides rows in
  // CSS, which changes how many rows a page actually shows, so every pager
  // has to recount when it is toggled.
  var repagers = [];
  if(issuesBtn){ issuesBtn.addEventListener(`click`, function(){
    press(issuesBtn, body.classList.toggle(`only-issues`));
    repagers.forEach(function(f){ f(true); });
  }); }

  // ---------- 4. mark rows that carry an issue ----------
  Array.prototype.slice.call(content.querySelectorAll(`table tbody tr`)).forEach(function(tr){
    if(tr.querySelector(`.badge.error, .badge.crit, .badge.warn`)){ tr.classList.add(`has-issue`); }
  });

  // ---------- 5. sortable + filterable tables ----------
  Array.prototype.slice.call(content.querySelectorAll(`table`)).forEach(function(table){
    var tbody = table.querySelector(`tbody`); if(!tbody){ return; }
    // Assigned below only for tables that get a pager; the sort handler calls
    // it unconditionally, so it must always be callable.
    var repage = function(){};
    table.kdlRepage = function(r){ repage(r); };
    var ths = Array.prototype.slice.call(table.querySelectorAll(`thead th`));
    ths.forEach(function(th, idx){
      th.setAttribute(`data-sortable`, `1`);
      th.addEventListener(`click`, function(){
        var dir = th.getAttribute(`data-dir`) === `asc` ? `desc` : `asc`;
        ths.forEach(function(x){ x.removeAttribute(`data-dir`); });
        th.setAttribute(`data-dir`, dir);
        var rows = Array.prototype.slice.call(tbody.querySelectorAll(`tr`));
        rows.sort(function(a, b){
          var av = (a.children[idx] ? a.children[idx].textContent : ``).trim();
          var bv = (b.children[idx] ? b.children[idx].textContent : ``).trim();
          var an = parseFloat(av.replace(/[^0-9.-]/g, ``)), bn = parseFloat(bv.replace(/[^0-9.-]/g, ``));
          var num = !isNaN(an) && !isNaN(bn) && av !== `` && bv !== ``;
          var r = num ? (an - bn) : (av.toLowerCase() < bv.toLowerCase() ? -1 : av.toLowerCase() > bv.toLowerCase() ? 1 : 0);
          return r * (dir === `asc` ? 1 : -1);
        });
        rows.forEach(function(r){ tbody.appendChild(r); });
        repage(true);
      });
    });
    var total = tbody.querySelectorAll(`tr`).length;
    if(total >= 8){
      var tools = el(`div`, `tbl-tools`);
      var inp = el(`input`, `tbl-filter`); inp.type = `text`; inp.placeholder = `Filter ` + total + ` rows...`;
      var hint = el(`span`, `tbl-hint`); hint.textContent = `click a header to sort`;
      tools.appendChild(inp); tools.appendChild(hint);
      table.parentNode.insertBefore(tools, table);
      inp.addEventListener(`input`, function(){
        var q = inp.value.toLowerCase();
        Array.prototype.slice.call(tbody.querySelectorAll(`tr`)).forEach(function(tr){
          tr.classList.toggle(`tbl-hide-f`, tr.textContent.toLowerCase().indexOf(q) === -1);
        });
        repage(true);
      });

      // ---------- pagination ----------
      // Only for tables long enough to be a nuisance. A repository list grows
      // with the estate -- 162 rows on one real cluster -- and scrolling past
      // it to reach the next section is the actual complaint.
      //
      // The filter deliberately searches the WHOLE table, not the current
      // page, so pagination never hides a row from the box above it.
      if(total > 50){
        var size = 50, page = 1;
        var pager = el(`div`, `tbl-pager`);
        var prev = el(`button`, `tbl-page-btn`); prev.type = `button`; prev.textContent = `\u2039 Prev`;
        var info = el(`span`, `tbl-page-info`);
        var next = el(`button`, `tbl-page-btn`); next.type = `button`; next.textContent = `Next \u203a`;
        var sizeSel = el(`select`, `tbl-page-size`);
        [[25,`25`],[50,`50`],[100,`100`],[0,`All`]].forEach(function(o){
          var op = document.createElement(`option`); op.value = o[0]; op.textContent = o[1];
          if(o[0] === size){ op.selected = true; }
          sizeSel.appendChild(op);
        });
        pager.appendChild(sizeSel); pager.appendChild(prev);
        pager.appendChild(info); pager.appendChild(next);
        tools.appendChild(pager);

        // Eligible = everything the OTHER two mechanisms are already showing.
        // Paginating the raw row list would leave short pages once a filter
        // or issues-only is on.
        var eligible = function(){
          var oi = body.classList.contains(`only-issues`);
          return Array.prototype.slice.call(tbody.querySelectorAll(`tr`)).filter(function(tr){
            if(tr.classList.contains(`tbl-hide-f`) || tr.classList.contains(`tbl-hide-c`)){ return false; }
            if(oi && !tr.classList.contains(`has-issue`)){ return false; }
            return true;
          });
        };
        repage = function(reset){
          var rows = eligible(), all = Array.prototype.slice.call(tbody.querySelectorAll(`tr`));
          if(reset){ page = 1; }
          if(size === 0){
            all.forEach(function(tr){ tr.classList.remove(`tbl-hide-p`); });
            info.textContent = rows.length + ` rows`;
            prev.disabled = true; next.disabled = true;
            return;
          }
          var pages = Math.max(1, Math.ceil(rows.length / size));
          if(page > pages){ page = pages; }
          all.forEach(function(tr){ tr.classList.add(`tbl-hide-p`); });
          rows.slice((page - 1) * size, page * size).forEach(function(tr){ tr.classList.remove(`tbl-hide-p`); });
          info.textContent = `Page ` + page + ` of ` + pages + ` \u00b7 ` + rows.length + ` rows`;
          prev.disabled = page <= 1; next.disabled = page >= pages;
        };
        prev.addEventListener(`click`, function(){ if(page > 1){ page--; repage(false); } });
        next.addEventListener(`click`, function(){ page++; repage(false); });
        sizeSel.addEventListener(`change`, function(){ size = parseInt(sizeSel.value, 10); repage(true); });
        repagers.push(repage);
        repage(true);
      }
    }
  });

  // ---------- 5b. category filter (Repository Maintenance summary) ----------
  // A click on a summary row or part (data-cat) hides, with its own class, every
  // row of the repository table whose data-cats does not carry the key. The
  // search box, issues-only and the pager keep their own classes and the pager
  // counts only rows no mechanism hides. Click the row again or the chip x to clear.
  var catTable = content.querySelector(`table[data-cat-table]`), catKey = null, catBar = null;
  if(catTable){
    catBar = el(`div`, `cat-bar`); catBar.style.display = `none`;
    catTable.parentNode.insertBefore(catBar, catTable.previousElementSibling && catTable.previousElementSibling.classList.contains(`tbl-tools`) ? catTable.previousElementSibling : catTable);
  }
  function setCat(key, label){
    catKey = key;
    var shown = 0;
    Array.prototype.slice.call(catTable.querySelectorAll(`tbody tr`)).forEach(function(tr){
      var hit = !key || (` ` + (tr.getAttribute(`data-cats`) || ``) + ` `).indexOf(` ` + key + ` `) > -1;
      tr.classList.toggle(`tbl-hide-c`, !hit);
      if(hit){ shown++; }
    });
    Array.prototype.slice.call(content.querySelectorAll(`[data-cat]`)).forEach(function(n){
      n.classList.toggle(`cat-active`, n.getAttribute(`data-cat`) === key);
    });
    catBar.textContent = ``;
    catBar.style.display = key ? `block` : `none`;
    if(key){
      var chip = el(`span`, `cat-chip`);
      chip.appendChild(document.createTextNode(`Filtered: ` + label + ` (` + shown + `)`));
      var pn = el(`span`, `cat-print`); pn.textContent = ` - printing shows every repository`; chip.appendChild(pn);
      var x = el(`button`, ``); x.type = `button`; x.setAttribute(`aria-label`, `Clear filter`); x.textContent = `\u00d7`;
      x.addEventListener(`click`, function(){ setCat(null); });
      chip.appendChild(x); catBar.appendChild(chip);
    }
    if(catTable.kdlRepage){ catTable.kdlRepage(true); }
  }
  function catClick(n){
    var key = n.getAttribute(`data-cat`);
    if(catKey === key){ setCat(null); return; }
    var lab = n.querySelector(`.stat-label`);
    setCat(key, lab ? lab.textContent.trim() : key);
  }
  if(catTable){
    content.addEventListener(`click`, function(e){ var n = e.target.closest(`[data-cat]`); if(n){ catClick(n); } });
    content.addEventListener(`keydown`, function(e){
      if(e.key !== `Enter` && e.key !== ` `){ return; }
      var n = e.target.closest ? e.target.closest(`[data-cat]`) : null;
      if(n){ e.preventDefault(); catClick(n); }
    });
  }

  // ---------- 6. remediation worklist (findings only, no commands) ----------
  var bp = content.querySelector(`.bp-table`) || content.querySelector(`table`);
  var wl = document.getElementById(`worklist`);
  if(bp && wl){
    var items = [];
    Array.prototype.slice.call(bp.querySelectorAll(`tbody tr`)).forEach(function(tr){
      // Status column (index 2) tells pass/fail; a warn/error badge there = failing.
      var statusCell = tr.children[2];
      var sb = statusCell ? statusCell.querySelector(`.badge`) : null;
      var failing = sb && (sb.classList.contains(`error`) || sb.classList.contains(`crit`) || sb.classList.contains(`warn`));
      if(!failing){ return; }
      // Severity comes from the Severity column (index 1), NOT the badge color,
      // so the worklist stays consistent with the verdict counts. Skip Info/Optional.
      var sevText = (tr.children[1] ? tr.children[1].textContent : ``).trim().toLowerCase();
      var isCrit = sevText.indexOf(`critical`) > -1;
      var isWarn = sevText.indexOf(`warning`) > -1;
      if(!isCrit && !isWarn){ return; }
      var check = tr.children[0] ? tr.children[0].textContent.trim() : `Check`;
      var detail = tr.children[tr.children.length - 1] ? tr.children[tr.children.length - 1].textContent.trim() : ``;
      items.push({ crit: isCrit, check: check, detail: detail });
    });
    items.sort(function(a, b){ return (b.crit ? 1 : 0) - (a.crit ? 1 : 0); });
    if(items.length){
      var head = el(`div`, `wl-head`);
      head.textContent = `Remediation worklist - ` + items.length + ` item(s) need attention, ordered by severity`;
      wl.appendChild(head);
      items.forEach(function(it){
        var d = el(`details`, `wl-item`);
        var s = el(`summary`);
        var chev = el(`span`, `chev`); chev.textContent = `>`;
        var badge = el(`span`, `badge ` + (it.crit ? `crit` : `warn`)); badge.textContent = it.crit ? `Critical` : `Warning`;
        var title = el(`span`, `wl-title`); title.textContent = it.check;
        s.appendChild(chev); s.appendChild(badge); s.appendChild(title); d.appendChild(s);
        var b = el(`div`, `wl-body`); b.textContent = it.detail || `See the relevant section for details.`;
        d.appendChild(b); wl.appendChild(d);
      });
      wl.style.display = `block`;
    }
  }

  // ---------- 7. command palette (Ctrl-K) ----------
  var index = [];
  links.forEach(function(a){ index.push({ t: a.querySelector(`.label`).textContent, h: a.getAttribute(`href`), k: `section` }); });
  // add identifiers from first column of each table (namespaces, policies, profiles...)
  var seen = {};
  Array.prototype.slice.call(content.querySelectorAll(`table`)).forEach(function(table){
    var sec = table.closest(`section`);
    var target = null, p = table;
    while(p && p !== content){ if(p.previousElementSibling && p.previousElementSibling.tagName === `H2`){ target = p.previousElementSibling.id; break; } p = p.parentNode; }
    if(!target){ var pv = table.previousElementSibling; while(pv){ if(pv.tagName === `H2`){ target = pv.id; break; } pv = pv.previousElementSibling; } }
    Array.prototype.slice.call(table.querySelectorAll(`tbody tr`)).forEach(function(tr){
      var c = tr.children[0]; if(!c){ return; }
      var t = c.textContent.trim(); if(t.length < 2 || t.length > 60 || seen[t]){ return; }
      seen[t] = 1; index.push({ t: t, h: target ? (`#` + target) : `#`, k: `item` });
    });
  });

  var scrim = el(`div`, `palette-scrim`); scrim.id = `scrim`;
  var pal = el(`div`, `palette`); pal.id = `palette`;
  pal.innerHTML = `<input id=\"palInput\" placeholder=\"Jump to a section or search...\" autocomplete=\"off\"><div class=\"results\" id=\"palResults\"></div>`;
  document.body.appendChild(scrim); document.body.appendChild(pal);
  var toast = el(`div`, `toast`); document.body.appendChild(toast);
  var pin = document.getElementById(`palInput`), pres = document.getElementById(`palResults`), sel = 0, items2 = [];
  function fuzzy(q, s){ q = q.toLowerCase(); s = s.toLowerCase(); var i = 0; for(var c = 0; c < s.length && i < q.length; c++){ if(s[c] === q[i]){ i++; } } return i === q.length; }
  function renderPal(){
    var q = pin.value.trim().toLowerCase();
    items2 = index.filter(function(x){ return !q || x.t.toLowerCase().indexOf(q) > -1 || fuzzy(q, x.t); });
    if(q){ items2.sort(function(a, b){ var ai = a.t.toLowerCase().indexOf(q), bi = b.t.toLowerCase().indexOf(q); return (ai < 0 ? 999 : ai) - (bi < 0 ? 999 : bi); }); }
    items2 = items2.slice(0, 50); sel = 0;
    if(!items2.length){ pres.innerHTML = `<div class=\"empty\">No match.</div>`; return; }
    pres.innerHTML = items2.map(function(x, i){
      var t = document.createElement(`div`); t.textContent = x.t; var safe = t.innerHTML;
      return `<div class=\"res` + (i === 0 ? ` sel` : ``) + `\" data-i=\"` + i + `\"><span>` + safe + `</span><span class=\"rt\">` + x.k + `</span></div>`;
    }).join(``);
  }
  function openPal(){ scrim.classList.add(`open`); pal.classList.add(`open`); pin.value = ``; renderPal(); pin.focus(); }
  function closePal(){ scrim.classList.remove(`open`); pal.classList.remove(`open`); }
  function goPal(x){ closePal(); var t = document.querySelector(x.h); if(t){ t.scrollIntoView({ behavior: `smooth` }); } }
  var openBtn = document.getElementById(`paletteOpen`);
  if(openBtn){ openBtn.addEventListener(`click`, openPal); }
  scrim.addEventListener(`click`, closePal);
  pin.addEventListener(`input`, renderPal);
  pres.addEventListener(`click`, function(e){ var r = e.target.closest(`.res`); if(r){ goPal(items2[+r.getAttribute(`data-i`)]); } });
  document.addEventListener(`keydown`, function(e){
    if((e.ctrlKey || e.metaKey) && (e.key === `k` || e.key === `K`)){ e.preventDefault(); openPal(); return; }
    if(e.key === `/` && document.activeElement && document.activeElement.tagName !== `INPUT`){ e.preventDefault(); openPal(); return; }
    if(!pal.classList.contains(`open`)){ return; }
    var res = pres.querySelectorAll(`.res`);
    if(e.key === `Escape`){ closePal(); }
    else if(e.key === `ArrowDown` || e.key === `ArrowUp`){
      e.preventDefault(); if(!res.length){ return; }
      if(res[sel]){ res[sel].classList.remove(`sel`); }
      sel = (sel + (e.key === `ArrowDown` ? 1 : -1) + res.length) % res.length;
      res[sel].classList.add(`sel`); res[sel].scrollIntoView({ block: `nearest` });
    } else if(e.key === `Enter`){ if(items2[sel]){ goPal(items2[sel]); } }
  });
})();
</script>

</body>
</html>"
KDL_RENDER_JQ

# Escape ONCE, at the boundary. Every string of the report (values and object keys)
# is data: a customer name, an error message, a license holder can carry <, >, &,
# a quote. The render below builds markup by concatenation, so the strings are
# HTML-escaped (jq @html) before it reads them, and the markup written in this
# file is never touched. The render therefore needs no per-field escaping; a field
# added later is safe without anyone remembering to wrap it.
cat > "$_jq_tmpdir/escape.jq" <<'KDL_ESCAPE_JQ'
# A length or a cut is applied to the RAW text, before the escape: after it a quote
# is 6 characters and the cut can land inside an entity (a&l...). The failed-action
# message is cut to 400 characters here and flagged (messageCut); the render only
# prints it. Any other cut or length on a report string belongs in this step too.
def precut:
  if (type == "object") and ((.failedActionsTop5 | type) == "object") and ((.failedActionsTop5.items | type) == "array") then
    .failedActionsTop5.items |= map(
      if (type == "object") and ((.message | type) == "string") and ((.message | length) > 400)
      then .message |= .[0:400] | .messageCut = true
      else . end)
  else . end;
def esc:
  if type == "string" then @html
  elif type == "array" then map(esc)
  elif type == "object" then with_entries(.key |= @html | .value |= esc)
  else . end;
precut | esc
KDL_ESCAPE_JQ
if ! jq -c -f "$_jq_tmpdir/escape.jq" "$INPUT_JSON" > "$_jq_tmpdir/input.escaped.json"; then
  echo "ERROR: could not prepare the report for rendering (jq error)." >&2
  exit 1
fi
BP_CATALOG_JSON=$(printf '%s\n' "$BP_CATALOG_JSON" | jq -c -f "$_jq_tmpdir/escape.jq")

jq -rf "$JQ_PROGRAM" --argjson bpCatalog "$BP_CATALOG_JSON" "$_jq_tmpdir/input.escaped.json" > "$OUTPUT_HTML"

echo "[OK] HTML report generated: $OUTPUT_HTML"
echo "     Open with: open $OUTPUT_HTML (macOS) or xdg-open $OUTPUT_HTML (Linux)"
