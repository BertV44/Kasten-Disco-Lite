#!/bin/sh
set -eu
trap '' PIPE 2>/dev/null || true

##############################################################################
# Kasten Discovery Lite v2.0
# Author: Bertrand CASTAGNET - EMEA TAM
#
# Changes in v2.0:
# - INFRASTRUCTURE (patch 1/7): Enriched namespace inventory.
#   New variable ALL_NAMESPACES_LABELED produces [{name, labels, isSystem}]
#   from the already-fetched namespaces_raw.json (no new kubectl call, no new
#   RBAC). Exposed in JSON under coverage.namespacesInventory. Foundation
#   for upcoming policy-orphan / empty-selector detection (B3, patch 4).
#   No behaviour change on any existing field; strictly additive.
# - FEATURE (patch 2/7): K10 RBAC inventory (C2). Collects ClusterRoles,
#   ClusterRoleBindings, Roles, RoleBindings related to K10 (name prefix
#   `k10-`/`kasten-` or matching label app.kubernetes.io/name=k10).
#   Aggregates unique subjects (Users, Groups, ServiceAccounts) across all
#   bindings. RBAC requirement note: cluster-wide CRB/CR read is NOT in K10
#   standard ClusterRole — graceful degradation per-resource via
#   *_RBAC_ACCESSIBLE flags exposed under k10Rbac.accessibility, so consumers
#   can distinguish "no bindings" from "could not read". 4 new parallel
#   kubectl fetches; new top-level JSON key `k10Rbac` (does not affect any
#   existing field). Human output flags wildcard ClusterRoles (informational
#   — K10's admin role is wildcard by design).
# - FEATURE (patch 3/7): Effective RPO per policy (A1). For each policy,
#   measures the MEDIAN interval between consecutive successful (Complete)
#   RunActions over the same 14-day window already used for average duration.
#   Failed/Cancelled/Running runs are excluded — RPO measures time between
#   two SUCCESSFUL backups. Maps K10 frequency aliases (@hourly, @daily,
#   @weekly, @monthly=30d, @yearly) to theoretical seconds; custom cron
#   expressions and manual policies are reported without drift judgement.
#   Drift threshold: median > theoretical × 1.5 (empirical, 50% retard).
#   Pure derivation from RUNACTIONS_JSON — no new fetch, no new RBAC. New
#   JSON sub-key `policyRunStats.effectiveRpo` with summary stats + per-
#   policy items {name, frequencyDeclared, frequencyTheoreticalSeconds,
#   samples, median, max, drift}. Human output shows drift policies in red
#   with duration formatted as h/m/s.
# - FEATURE (patch 4/7): Redundant + empty policies detection (B2, B3).
#   For each app policy, resolves its selector to the set of EXISTING
#   namespaces it actually targets by cross-referencing ALL_NAMESPACES_LABELED
#   (patch 1). Selector kinds handled: catchall, matchNames, matchLabels,
#   matchExpressions with appNamespace In and label In. Complex operators
#   (NotIn, Exists, etc.) are flagged as `resolvable=false` and excluded
#   from the "empty" verdict to avoid false-positives.
#   B3 (empty): policies whose effective namespace set is 0 — either selector
#   matches nothing or matchNames lists only non-existing namespaces. Also
#   reports policies that *partially* reference non-existing namespaces
#   (matchNames includes some live + some dead refs).
#   B2 (redundant): all pairs (i,j) with i<j where i and j share >=1
#   namespace AND >=1 action. Pairs are split into "genuine" (two
#   non-catchall policies overlap — actionable) and "with catchall"
#   (by-design redundancy that exists whenever a catch-all policy is used).
#   System policies (DR/reports) are excluded from the analysis. New JSON
#   top-level key `policyAnalysis` exposes summary + resolved per-policy
#   view + empty list + unresolvable list + redundantPairs.
# - FEATURE (patch 5/7): Ransomware readiness score (F1). Synthesises 8
#   security pillars into a 0-100 score and a letter grade (A/B/C/D/F):
#   Immutability(20), Off-cluster export(15), Authentication(15), Disaster
#   Recovery(15), Audit logging(15), KMS encryption(10), Network policies(10),
#   TLS verification(5). Grade thresholds: A>=85, B 70-84, C 55-69, D 40-54,
#   F<40. Identifies the "biggest gap" (largest unscored pillar) as
#   actionable advice for the operator. Adds a small upstream collection:
#   profiles with skipTLSVerify=true (PROFILE_TLS_SKIPPED) which deducts the
#   TLS pillar. No new fetch, no new RBAC — pure synthesis of already-
#   collected inputs. New JSON top-level key `ransomwareReadiness` with
#   per-pillar breakdown including the evidence boolean. Human output uses
#   green/yellow/red grade colouring and per-pillar OK/PARTIAL/FAIL lines
#   with a short rationale.
# - NEW DELIVERABLE (patch 6/7): kdl-diff.sh standalone JSON comparator (D1).
#   Separate POSIX sh script that takes two KDL JSON outputs and reports
#   changes across 16 sections: metadata, ransomware readiness (delta grade
#   + per-pillar), licence, backup health, catalog, policies (added/
#   removed), namespace coverage, policy analysis, effective RPO, K10 RBAC
#   subjects, profiles, disaster recovery, virtualization, resource limits,
#   best practices. Classifies each change as improvement/regression/
#   neutral. Exit code = number of regressions (cap 99), 100 = usage error.
#   Three output modes: --human (default), --json (structured), --summary
#   (suppress no-change lines). Backwards-compatible: missing keys in the
#   baseline are reported as "newly available" rather than crashing — works
#   even when comparing pre-v2.0 KDL output to v2.0. Designed for TAM
#   trimestrial reviews and CI gates.
# - DOCS (patch 7/7): README v2.0 + PPT generator schema upgrade
#
# Changes in v1.9.1:
# - BUGFIX: Locale-sensitive numeric formatting in awk printf calls produced
#   French-style output (e.g. "73,0%" instead of "73.0") on systems with
#   LC_NUMERIC set to fr_FR.UTF-8. The decimal comma was being emitted into
#   the JSON `successRate` and `dedupRatio` string fields and into the
#   human-readable export storage display, breaking downstream consumers
#   (HTML/PPTX generators, dashboards) that expect parseable numbers.
#   Fix: prepend `LC_ALL=C` to all 5 affected awk invocations (2 explicit
#   ratios + 3 GiB/MiB/KiB sizing branches). LC_ALL=C forces POSIX numeric
#   format with `.` decimal separator regardless of user locale.
#   Verified by reproducing the bug on a test system with `locale-gen
#   fr_FR.UTF-8 && LC_ALL=fr_FR.UTF-8 awk "BEGIN{printf %.1f, 73}"` -> 73,0
#   and confirming `LC_ALL=C awk ...` -> 73.0.
# - BUGFIX: Per-Namespace Protection Status (NEW v1.9) excluded namespaces
#   matching SYSTEM_NS_PATTERNS even when they were the explicit target of a
#   user policy. On the reporter's cluster, `openshift-etcd` was the
#   matchNames target of `smoke-test1` policy but did not appear in
#   namespaceProtectionStatus.items because `openshift-` matches the system
#   patterns. The Per-NS analysis now unions APP_NAMESPACES (non-system) with
#   PROTECTED_NAMESPACES (explicitly listed in any user policy), without
#   modifying APP_NAMESPACES itself (preserves Namespace Protection v1.5
#   semantics). Result: explicitly-protected system namespaces now show their
#   true backup/export/restore status instead of being silently dropped.
# - CALIBRATION: BP-RET-HIGH threshold raised from `> 2` to `> 7`. The
#   previous threshold flagged any policy with retention > 2 (i.e. nearly
#   every standard DAILY=7 setup) as WARN. The new threshold targets the
#   actual concern — excessive simultaneous snapshots impacting source
#   storage I/O — without false-positive on standard weekly retention.
#   Note: this is an empirical threshold; consult Kasten K10 documentation
#   for production sizing guidance specific to your storage backend.
# - UX: Disaster Recovery section shows an informative "N/A" for the export
#   profile in Quick DR (No Catalog Snapshot) mode, since the DR export target
#   is configured outside the policy rather than being a missing/broken value.
#
# Changes in v1.9:
# - FEATURES: Failed Actions Top 5 (dedicated section, recursive cause-chain
#   extraction up to 5 levels via reusable JQ_DEEPEST_MSG helper)
# - FEATURES: Per-Namespace Protection Status section (last successful
#   backup/export/restore per app namespace + stale flag, threshold = 7 days)
# - FEATURES: Stuck Actions detection (state=Running > 24h, top 5)
# - FEATURES: Profile validation status (.status.validation / .status.error)
# - FEATURES: k10-system-reports-policy state surfacing + last ReportAction
#   (KDL silently depends on this policy for Export Storage / Dedup metrics —
#   now made explicit so users know whether the data source is healthy)
# - FEATURES: RestorePoints distribution by namespace (top 5) — uses the
#   k10.kasten.io/appNamespace label (RestorePoint.spec.subject is null in
#   modern K10 versions, the namespace lives on the metadata.labels)
# - FEATURES: StorageClasses + VolumeSnapshotClasses inventory with CSI/VSC
#   cross-check (graceful RBAC degradation if cluster-scoped read denied)
# - FEATURES: Kubernetes server version + distribution detection
#   (K3s, RKE/Rancher, AKS, EKS, GKE, Harvester, OpenShift)
# - FEATURES: Import policies tracking (multi-cluster import workflow
#   visibility, particularly relevant when MC_ROLE=secondary)
# - FEATURES: 5 new Best Practices — snapshot retention >2, snapshot
#   retention =0, export action without explicit .retention,
#   cluster-scoped resources backup, list of policies without export
# - FEATURES: POLICY_LAST_RUN enriched with deepest cause-chain error
#   message (when state=Failed)
# - CLI: --no-helm flag (skip Helm release secret read for security-
#   sensitive environments; k10-config ConfigMap fallback still used)
# - ROBUSTNESS: New collections (ReportActions, StorageClasses,
#   VolumeSnapshotClasses) added to the parallel CRD fetch block
# - ROBUSTNESS: All new --argjson values blinded by _safe_arg
# - CODE QUALITY: Reusable JQ_DEEPEST_MSG helper with bounded recursion
#   and try/catch on fromjson — defensive against malformed cause strings
#
# Changes in v1.8.3:
# - BUGFIX: Silent script exit on clusters where the catalog pod is not
#   labelled `component=catalog`. On bash-as-/bin/sh with `set -e`, the
#   pattern `var=$(kubectl ... -o jsonpath='{.items[0]...}' 2>/dev/null)`
#   triggers errexit when the label selector matches zero pods, because
#   kubectl returns non-zero on JSONPath array-out-of-range errors even
#   with stderr suppressed. The script would die silently at line 919
#   without printing any output past the collection phase, leaving the
#   user with only truncated "Collecting..." progress messages on screen.
#   Added `|| echo ""` guard so the command substitution always succeeds
#   and the existing fallback (name-pattern match via jq) can execute.
#   Reported on an OpenShift cluster running K10 8.0.15 with oc client
#   4.10.21 and /bin/sh symlinked to bash. The customer's catalog pod
#   did not match the `component=catalog` selector (K10 deployments
#   may use different label schemes depending on chart version, Helm
#   overrides, or deployment method). The underlying shell-semantics
#   bug is independent of the exact label scheme: any environment
#   where the selector returns zero pods would hit the same failure.
# - ROBUSTNESS: Temp directory cascade (TMPDIR -> /tmp -> $HOME -> $PWD)
#   Defensive hardening for hardened hosts where /tmp may be under
#   quota, noexec, SELinux-restricted, or read-only. The previous
#   fallback (`echo "/tmp/kdl_$$"`) created a path string without
#   verifying writability, letting subsequent parallel kubectl
#   redirects fail silently. The cascade tries $TMPDIR first (POSIX
#   override), then /tmp, then $HOME/.kdl-tmp, then $PWD/.kdl-tmp.
#   If none is writable, the script now exits with a clear, actionable
#   error instructing the user to set TMPDIR.
# - Added debug log entry "Using temp directory: ..." (visible with --debug)
#
# Changes in v1.8.2:
# - BUGFIX: "_ep: command not found" on any run with --output
#   The --output auto-detect block called the _ep() helper before it
#   was defined later in the script. Replaced the _ep|grep pipeline
#   with a POSIX `case` statement on the filename extension, which
#   also removes an unnecessary subprocess. Only triggered when
#   --output was supplied (empty $OUTPUT_FILE short-circuits via &&).
#
# Changes in v1.8.1:
# - Fixed export retention display (was reading wrong JSON path)
# - Deterministic retention key ordering (daily/weekly/monthly/yearly)
# - Export frequency and profile displayed per-policy
# - Added --help, --version, --output FILE flags
# - Execution timer (completion time display)
# - Progress indicators during data collection
# - Parallel kubectl CRD fetches (~13 resources fetched simultaneously)
# - Shared pod/deployment data (eliminates 4+ redundant kubectl calls)
# - Replaced bc dependency with awk (works on Alpine/BusyBox)
# - Portable date fallback (GNU/BSD/awk for 14-day calculation)
# - Temp file cleanup via trap (EXIT/INT/TERM)
# - safe_json() / safe_int() helpers replace ~30 duplicate validation blocks
# - --argjson safety validation before JSON output (prevents silent failures)
# - KDL version field added to JSON output
#
# Changes in v1.8:
# - K10 Helm Configuration extraction (from Helm release secret)
# - Authentication method detection (OIDC, LDAP, OpenShift, basic, token)
# - Encryption configuration (AWS KMS, Azure Key Vault, HashiCorp Vault)
# - FIPS mode detection
# - Network Policy status
# - SIEM / Audit Logging configuration
# - Dashboard access method (Ingress, Route, External Gateway)
# - Concurrency limiters & executor sizing
# - Timeout configuration (blueprints, workers, jobs)
# - Datastore parallelism settings
# - Excluded applications list
# - GVB sidecar injection status
# - Security context configuration
# - Custom CA certificate detection
# - 3 new Best Practices: Authentication, KMS Encryption (info), Audit Logging
#
# Previous features (v1.7):
# - KubeVirt / OpenShift Virtualization VM detection (Kasten 8.5+)
# - VM-based policy detection (virtualMachineRef selector)
# - Protected vs unprotected VM analysis
# - VM RestorePoints tracking (appType=virtualMachine)
# - Guest filesystem freeze configuration detection
# - VM snapshot concurrency settings
# - Virtualization platform detection (OpenShift Virt, SUSE/Harvester)
# - VM protection added to Best Practices compliance
#
# Previous features (v1.6):
# - Fixed Success Rate calculation (based on finished actions only)
# - Fixed Blueprints detection (cluster-wide check)
# - Fixed Policy retention display (consolidated on single line)
# - Added License Consumption (node usage vs limit)
# - Added Export Storage usage metric with Deduplication ratio
# - Added Multi-Cluster detection (primary/secondary/none)
# - Added Catalog Free Space percentage (via pod exec)
#
# Previous features (v1.5):
# - Policy Last Run Status (date, status, duration)
# - Unprotected Namespaces detection
# - Restore Actions History
# - K10 Resource Limits (CPU/RAM) with Deployment Replicas
# - Catalog Size
# - Orphaned RestorePoints detection
# - Average Policy Run Duration
# - Grafana removed (deprecated in recent K10)
# - Improved immutability detection (168h0m0s format)
#
# Previous features (v1.4):
# - Disaster Recovery (KDR) status detection
# - PolicyPresets inventory
# - Blueprints & BlueprintBindings detection
# - TransformSets inventory
# - Prometheus monitoring status
# - Best Practices compliance summary
##############################################################################

### -------------------------
### Args & flags
### -------------------------
KDL_VERSION="2.8.0"

# Version of the JSON report contract (kdl-report.schema.json), independent of
# KDL_VERSION. MAJOR: a key removed or renamed, or a type changed. MINOR: a key
# added, or an enum value added. PATCH: description-only schema correction.
# Defined here once: the JSON, .github/scripts/check-schema.sh and the schema
# file must all carry this same value. A report without schemaVersion predates
# KDL 2.8.0. See docs/json-schema.md.
KDL_SCHEMA_VERSION="1.0.0"

# Highest Kasten release this build was validated against (#kasten-v9).
# Surfaced in the report so a newer cluster is flagged as "not yet validated"
# instead of silently analysed with stale assumptions.
KDL_KASTEN_TESTED_MAX="9.0"

# Best-practices catalog: the ONE place a check is declared. One line per
# check, in report order:   key | severity | label | doc | rule
#   key       the key published under `bestPractices` in the JSON
#   severity  crit | warn | info, or  value-dependent:<base>  when the severity
#             follows the VALUE (rule says how; <base> is the fallback)
#   label     the row name in docs/best-practices.md, verbatim
#   doc       the doc page that carries that row
#   rule      only for value-dependent: how the value moves the severity
# Published as `bestPracticesCatalog` in the JSON. kdl-json-to-html.sh and
# kdl-diff.sh read it from the report and keep an embedded copy of this table
# for reports older than 2.8.0; .github/scripts/check-bp-catalog.sh compares
# all copies by set equality. The text must contain no `|` other than the
# column separators.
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

# ----------------------------------------------------------------------------
# Kasten schema drift probe (kastenCompatibility.schemaDrift).
#
# The Kasten fields this tool reads and whose absence would change a verdict,
# checked against the OpenAPI v3 schema the cluster itself serves
# (/openapi/v3/apis/<group>/<version>). One line per field:
#
#   <group>/<version>  <Kind>  <field path>  [first Kasten version that has it]
#
# `[]` after a name steps into an array, `*` into a map. Method: read from the
# jq filters of this script, resource by resource, then confirmed against the
# 9.0.6 schema (every line below resolves there). The version column is the
# field's own floor; without it the floor is the 9.0 baseline (a cluster older
# than the baseline is not assessed at all, see the aggregation).
#
# A path may end in ":type" (string, integer, number, boolean, object, array,
# array<T>): the type KDL's reading depends on. A field served with another type
# is reported as DRIFT in typeMismatch, exactly like a missing one (Profile
# status.error is a list of strings: read as one string it breaks silently). The
# types were taken from the schema served by Kasten 9.0.6. An untyped served node
# is not judged.
#
# Deliberately NOT listed, because the schema cannot answer for them:
#   - metadata.* and every label or annotation (k10.kasten.io/appNamespace,
#     policyName, exportProfile, ...): free-form maps, not schema fields;
#   - free-form objects (Report.results.licensing / .storage, the whole of a
#     Kanister Blueprint, kanister artifact values): only their parent is listed;
#   - ConfigMaps, Secrets, Deployments, Helm values (k10-config, k10-features,
#     the DR ownership block): not part of the Kasten API schema;
#   - fields read defensively that 9.0.6 does not declare: Policy
#     spec.selector.matchNames and spec.actions[].snapshotRetention, the legacy
#     RestorePoint spec.source, Profile spec.infraSpec, StorageRepository
#     status.location and spec.overrideLocation (served but undeclared),
#     RestorePointContent status.physicalSizeBytes. A probe line for them would
#     report drift on every healthy 9.0.6 cluster.
# ----------------------------------------------------------------------------
KDL_SCHEMA_INVENTORY=$(cat <<'KDL_SCHEMA_EOF'
config.kio.kasten.io/v1alpha1 Policy spec.paused:boolean
config.kio.kasten.io/v1alpha1 Policy spec.frequency:string
config.kio.kasten.io/v1alpha1 Policy spec.subFrequency.minutes[]:integer
config.kio.kasten.io/v1alpha1 Policy spec.subFrequency.hours[]:integer
config.kio.kasten.io/v1alpha1 Policy spec.subFrequency.weekdays[]:integer
config.kio.kasten.io/v1alpha1 Policy spec.subFrequency.days[]:integer
config.kio.kasten.io/v1alpha1 Policy spec.subFrequency.months[]:integer
config.kio.kasten.io/v1alpha1 Policy spec.retention.hourly:integer
config.kio.kasten.io/v1alpha1 Policy spec.retention.daily:integer
config.kio.kasten.io/v1alpha1 Policy spec.retention.weekly:integer
config.kio.kasten.io/v1alpha1 Policy spec.retention.monthly:integer
config.kio.kasten.io/v1alpha1 Policy spec.retention.yearly:integer
config.kio.kasten.io/v1alpha1 Policy spec.selector.matchExpressions[].key:string
config.kio.kasten.io/v1alpha1 Policy spec.selector.matchExpressions[].operator:string
config.kio.kasten.io/v1alpha1 Policy spec.selector.matchExpressions[].values[]:string
config.kio.kasten.io/v1alpha1 Policy spec.selector.matchLabels:object
config.kio.kasten.io/v1alpha1 Policy spec.presetRef.name:string
config.kio.kasten.io/v1alpha1 Policy spec.actions[].action:string
config.kio.kasten.io/v1alpha1 Policy spec.actions[].retention:object
config.kio.kasten.io/v1alpha1 Policy spec.actions[].backupParameters.profile.name:string
config.kio.kasten.io/v1alpha1 Policy spec.actions[].exportParameters.profile.name:string
config.kio.kasten.io/v1alpha1 Policy spec.actions[].exportParameters.blockModeProfile.name:string
config.kio.kasten.io/v1alpha1 Policy spec.actions[].exportParameters.exportData.enabled:boolean
config.kio.kasten.io/v1alpha1 Policy spec.actions[].exportParameters.frequency:string
config.kio.kasten.io/v1alpha1 Policy spec.actions[].importParameters.profile.name:string
config.kio.kasten.io/v1alpha1 Policy spec.kdrSnapshotConfiguration.takeLocalCatalogSnapshot:boolean
config.kio.kasten.io/v1alpha1 Policy spec.kdrSnapshotConfiguration.exportCatalogSnapshot:boolean
config.kio.kasten.io/v1alpha1 Profile spec.type:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.type:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.objectStore.name:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.objectStore.objectStoreType:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.objectStore.region:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.objectStore.endpoint:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.objectStore.protectionPeriod:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.objectStore.skipSSLVerify:boolean
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.vbr.repoName:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.vbr.repoType:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.vbr.skipSSLVerify:boolean
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.imageRepo.skipSSLVerify:boolean
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.fileStore.claimName:string
config.kio.kasten.io/v1alpha1 Profile spec.locationSpec.fileStore.path:string
config.kio.kasten.io/v1alpha1 Profile status.validation:string
config.kio.kasten.io/v1alpha1 Profile status.error:array<string>
config.kio.kasten.io/v1alpha1 BlueprintBinding spec.blueprintRef.name:string
config.kio.kasten.io/v1alpha1 TransformSet spec.transforms[]:object
actions.kio.kasten.io/v1alpha1 RunAction spec.subject.name:string
actions.kio.kasten.io/v1alpha1 RunAction spec.subject.namespace:string
actions.kio.kasten.io/v1alpha1 RunAction status.state:string
actions.kio.kasten.io/v1alpha1 RunAction status.startTime:string
actions.kio.kasten.io/v1alpha1 RunAction status.endTime:string
actions.kio.kasten.io/v1alpha1 RunAction status.error.message:string
actions.kio.kasten.io/v1alpha1 RunAction status.error.cause:string
actions.kio.kasten.io/v1alpha1 BackupAction spec.subject.namespace:string
actions.kio.kasten.io/v1alpha1 BackupAction status.state:string
actions.kio.kasten.io/v1alpha1 BackupAction status.startTime:string
actions.kio.kasten.io/v1alpha1 BackupAction status.endTime:string
actions.kio.kasten.io/v1alpha1 BackupAction status.error.message:string
actions.kio.kasten.io/v1alpha1 BackupAction status.error.cause:string
actions.kio.kasten.io/v1alpha1 ExportAction spec.subject.namespace:string
actions.kio.kasten.io/v1alpha1 ExportAction status.state:string
actions.kio.kasten.io/v1alpha1 ExportAction status.startTime:string
actions.kio.kasten.io/v1alpha1 ExportAction status.endTime:string
actions.kio.kasten.io/v1alpha1 ExportAction status.error.message:string
actions.kio.kasten.io/v1alpha1 ExportAction status.error.cause:string
actions.kio.kasten.io/v1alpha1 RestoreAction spec.subject.namespace:string
actions.kio.kasten.io/v1alpha1 RestoreAction status.state:string
actions.kio.kasten.io/v1alpha1 RestoreAction status.startTime:string
actions.kio.kasten.io/v1alpha1 RestoreAction status.endTime:string
actions.kio.kasten.io/v1alpha1 RestoreAction status.error.message:string
actions.kio.kasten.io/v1alpha1 RestoreAction status.error.cause:string
actions.kio.kasten.io/v1alpha1 ReportAction status.state:string
apps.kio.kasten.io/v1alpha1 RestorePoint status.vmInfo.snapshotConsistency:string
apps.kio.kasten.io/v1alpha1 RestorePointContent status.state:string
apps.kio.kasten.io/v1alpha1 RestorePointContent status.actionTime:string
apps.kio.kasten.io/v1alpha1 RestorePointContent status.scheduledTime:string
apps.kio.kasten.io/v1alpha1 RestorePointContent status.restorePointRef.namespace:string
apps.kio.kasten.io/v1alpha1 RestorePointContent status.restorePointContentDetails.artifacts[].meta.kanister.meta.profileRef.name:string
apps.kio.kasten.io/v1alpha1 RestorePointContent status.restorePointContentDetails.artifacts[].meta.snapshot:object
apps.kio.kasten.io/v1alpha1 RestorePointContent status.restorePointContentDetails.artifacts[].meta.spec:object
apps.kio.kasten.io/v1alpha1 ClusterRestorePoint status.actionTime:string
apps.kio.kasten.io/v1alpha1 ClusterRestorePoint status.scheduledTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository spec.disableMaintenance:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository spec.backgroundProcessTimeout:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.contentType:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.readOnly:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.processCount:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.recentResults[].procedure:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.recentResults[].procedureError:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.recentResults[].succeeded:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.recentResults[].startTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.recentResults[].commandResults[].desc:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.processResults.recentResults[].commandResults[].succeeded:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.modifiedTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.nextProessTime:string 9.0.5
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceRun.recentResults[].completedTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceRun.recentResults[].scheduledTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceRun.recentResults[].stats.inUseContents.sizeB:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceRun.recentResults[].stats.inUseSysContents.sizeB:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceRun.recentResults[].stats.unusedContents.sizeB:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.nextFullMaintenanceTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.full.enabled:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.full.interval:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.quick.enabled:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.quick.interval:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.runs.*[].start:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.runs.*[].end:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.runs.*[].success:boolean
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.maintenanceInfo.runs.*[].error:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.storageUsage.snapshotStats.sizeStat.count:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.storageUsage.snapshotStats.completedTime:string
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.storageUsage.blobStats.sizeStat.sizeB:integer
repositories.kio.kasten.io/v1alpha1 StorageRepository status.details.kopiaMeta.storageUsage.blobStats.completedTime:string
reporting.kio.kasten.io/v1alpha1 Report results:object
KDL_SCHEMA_EOF
)
OUTPUT_FILE=""
SKIP_HELM=false

# Stale threshold for Per-Namespace Protection Status (NEW v1.9): a
# protected namespace whose last successful backup is older than this many
# days is flagged as "stale" — distinct from "unprotected" (no policy).
STALE_DAYS_THRESHOLD=7

# Stuck threshold for Stuck Actions detection (NEW v1.9): an action in
# state=Running for more than this many hours is reported as stuck (almost
# always a hung Kanister job or a kubectl exec call that never returned).
STUCK_HOURS_THRESHOLD=24

show_help() {
  cat <<EOF
Kasten Discovery Lite v${KDL_VERSION}
Usage: $0 <namespace> [options]

Options:
  --json        Output in JSON format
  --debug       Enable debug messages
  --no-color    Disable colored output
  --no-helm     Skip Helm release secret read (k10-config ConfigMap fallback
                still used) - use in security-sensitive environments
  --output FILE Write output to FILE (auto-detects .json)
  --anonymize   Replace names, hosts, IPs, UUIDs and other identifiers with stable
                pseudonyms in the report. Works with the terminal report (rendered
                from the anonymized JSON) and with --json (see docs/anonymization.md)
  --anonymize-salt VALUE
                Secret salt: the same salt gives the same pseudonyms at every run, so
                two anonymized reports can be compared with kdl-diff.sh. Prefer the
                KDL_ANON_SALT environment variable (VALUE is visible in ps). Without a
                salt, a random one is used for each run
  --anonymize-map FILE
                Also write the real name -> pseudonym table to FILE (mode 600). Keep it
                at the customer; it undoes the anonymization
  --version     Show version and exit
  --help        Show this help message

Examples:
  $0 kasten-io
  $0 kasten-io --json --output discovery.json
  $0 kasten-io --debug --no-color
  $0 kasten-io --no-helm --json --output secure-discovery.json
  KDL_ANON_SALT=my-secret $0 kasten-io --json --anonymize --output report-anon.json
EOF
  exit 0
}

# Handle --help and --version before requiring namespace
case "${1:-}" in
  --help|-h) show_help ;;
  --version|-V) echo "Kasten Discovery Lite v${KDL_VERSION}"; exit 0 ;;
esac

NAMESPACE="${1:?Usage: $0 <namespace> [--debug|--json|--no-color|--no-helm|--output FILE|--anonymize|--anonymize-salt VALUE|--anonymize-map FILE|--help|--version]}"
MODE="human"
DEBUG=false
USE_COLOR=true
ANONYMIZE=false
ANON_SALT="${KDL_ANON_SALT-}"
ANON_MAP=""
ANON_SALT_OPT=false

shift
while [ $# -gt 0 ]; do
  case "$1" in
    --json) MODE="json" ;;
    --anonymize) ANONYMIZE=true ;;
    --anonymize-salt) ANON_SALT="${2:?--anonymize-salt requires a value}"; ANON_SALT_OPT=true; shift ;;
    --anonymize-map) ANON_MAP="${2:?--anonymize-map requires a filename}"; shift ;;
    --debug) DEBUG=true ;;
    --no-color) USE_COLOR=false ;;
    --no-helm) SKIP_HELM=true ;;
    --output) OUTPUT_FILE="${2:?--output requires a filename}"; shift ;;
    --version|-V) echo "Kasten Discovery Lite v${KDL_VERSION}"; exit 0 ;;
    --help|-h) show_help ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

# Auto-detect JSON mode from output file extension
# NOTE: Using `case` instead of `_ep | grep` because helper functions
# (including _ep) aren't defined until later in the script. A shell glob
# match also avoids a needless subprocess here.
case "${OUTPUT_FILE:-}" in
  *.json) MODE="json" ;;
esac

# --anonymize works on the final JSON. The terminal report is rendered from that
# anonymized JSON, so both outputs carry the same pseudonyms.
if [ "$ANONYMIZE" != true ] && { [ -n "$ANON_MAP" ] || [ "$ANON_SALT_OPT" = true ]; }; then
  echo "ERROR: --anonymize-salt and --anonymize-map only apply together with --anonymize." >&2
  exit 2
fi
if [ "$ANONYMIZE" = true ] && [ -n "$ANON_MAP" ]; then
  if [ "$ANON_MAP" = "${OUTPUT_FILE:-}" ]; then
    echo "ERROR: --anonymize-map must not be the same file as --output." >&2
    exit 2
  fi
  if [ -L "$ANON_MAP" ]; then
    echo "ERROR: the --anonymize-map file is a symbolic link: $ANON_MAP (it holds the real names; give a regular file path)." >&2
    exit 2
  fi
  # The table undoes the anonymization: owner-only whatever the file was before.
  if ! ( umask 077; : >> "$ANON_MAP" && chmod 600 "$ANON_MAP" ) 2>/dev/null; then
    echo "ERROR: cannot write the --anonymize-map file: $ANON_MAP" >&2
    exit 2
  fi
fi

# Disable colors when writing to file
if [ -n "$OUTPUT_FILE" ]; then
  USE_COLOR=false
fi

# Start execution timer
START_TIME=$(date +%s)
# Wall-clock instant of this run, taken once (UTC, RFC3339, no fraction). Published
# as generatedAt so kdl-diff.sh --trend can order reports chronologically.
GENERATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || GENERATED_AT=""

### -------------------------
### Color support
### -------------------------
if [ "$USE_COLOR" = true ] && [ -t 1 ]; then
  COLOR_RESET='\033[0m'
  COLOR_BOLD='\033[1m'
  COLOR_GREEN='\033[0;32m'
  COLOR_YELLOW='\033[0;33m'
  COLOR_BLUE='\033[0;34m'
  COLOR_RED='\033[0;31m'
  COLOR_CYAN='\033[0;36m'
else
  COLOR_RESET=''
  COLOR_BOLD=''
  COLOR_GREEN=''
  COLOR_YELLOW=''
  COLOR_BLUE=''
  COLOR_RED=''
  COLOR_CYAN=''
fi

### -------------------------
### Standard output is the report, and only the report
### -------------------------
# From here on, every write to stdout goes to stderr (fd 1 is the old fd 2); the
# real stdout is kept on fd 3 and used ONLY by the final emission of the report
# (--json, or the terminal text). A stray echo, printf or jq -r in a collection
# section can no longer corrupt `--json > report.json`, or print a raw name in
# front of an --anonymize report.
exec 3>&1 1>&2

### -------------------------
### Helper functions
### -------------------------
debug() {
  if [ "$DEBUG" = true ]; then
    echo "${COLOR_YELLOW}[DEBUG] $*${COLOR_RESET}" >&2
  fi
}

error() {
  echo "${COLOR_RED}[FAIL] ERROR: $*${COLOR_RESET}" >&2
}

warn() {
  echo "${COLOR_YELLOW}[WARN] $*${COLOR_RESET}" >&2
}

progress() {
  if [ "$MODE" = "human" ] && [ -z "$OUTPUT_FILE" ]; then
    printf "${COLOR_CYAN}  Collecting %s...${COLOR_RESET}\r" "$1" >&2
  fi
}

# Sanitize raw kubectl JSON: strip control chars, validate, fallback
EMPTY_ITEMS='{"items":[]}'

# Safe echo for pipes — suppresses EPIPE/broken pipe errors on large payloads
# When jq closes stdin before echo/printf finishes writing, SIGPIPE triggers
# a "write error: Broken pipe" message. This is cosmetic (data is fine) but
# noisy with set -eu. Redirecting stderr + || true silences it.
_ep() { printf '%s\n' "$@" 2>/dev/null || true; }
# `jq -e` that fails on an empty input, as jq 1.7 and later do. jq 1.6 exits 0
# when it reads nothing, so a refused read (an empty file, an empty command
# output) passed every `jq -e` validity test and was taken for a successful,
# empty list -- "nothing to see" instead of "could not see". Same arguments as
# `jq -e`; a last argument naming an existing file is read as the input.
jqe() {
  _jqe_last=""
  for _jqe_a in "$@"; do _jqe_last=$_jqe_a; done
  if [ -f "$_jqe_last" ]; then
    [ -s "$_jqe_last" ] || return 4
    jq -e "$@"
  else
    _jqe_in=$(cat)
    [ -n "$_jqe_in" ] || return 4
    printf '%s\n' "$_jqe_in" | jq -e "$@"
  fi
}

# Signal that a jq invocation failed and its section fell back to an
# empty/zero placeholder. Without this, a failed jq call (e.g. E2BIG from an
# oversized --argjson on the command line) is indistinguishable from a
# genuine "nothing to report" result. ASCII-only, stderr (keeps stdout JSON
# clean), used only at the specific fallback sites that were converted to
# --slurpfile for large payloads.
_jq_fail() { warn "Section '$1' could not be computed (jq error); it is reported as empty/zero - this is NOT necessarily a real zero."; }
safe_json() {
  _raw="$1"
  _default="${2:-$EMPTY_ITEMS}"
  _result=$(printf '%s' "$_raw" | tr -d '\000-\011\013-\037' | jq -c '.' 2>/dev/null) || _result=""
  if [ -n "$_result" ]; then
    printf '%s\n' "$_result"
  else
    printf '%s\n' "$_default"
  fi
}

# Safe integer extraction: returns 0 on empty/null/non-numeric
safe_int() {
  _val="$1"
  _val=$(echo "$_val" | tr -d '[:space:]')
  case "$_val" in
    ''|null|N/A) echo "0" ;;
    *[!0-9-]*) echo "0" ;;
    *) echo "$_val" ;;
  esac
}

# Compare numbers with awk (replaces bc dependency)
num_gt() {
  awk "BEGIN {exit ($1 > $2) ? 0 : 1}" 2>/dev/null
}

# Reusable jq function: deepest_msg (NEW v1.9)
# Kasten action errors carry a nested cause chain where each level's `cause`
# field is itself a JSON-encoded STRING. This recursively unwraps up to 5
# levels and returns the deepest non-empty message — falling back to the
# top-level message if unwrapping fails. Designed to be prepended to any
# jq query via:  jq "$JQ_DEEPEST_MSG"' <your filter>'
#
# Defensive design:
# - Bounded recursion (depth param) — no risk of infinite loops on malformed data
# - try/catch around fromjson — strings that aren't valid JSON return null cleanly
# - All accessors null-safe (// "")
# - Returns "" (never null) so callers can chain string ops safely
# shellcheck disable=SC2016  # jq program: $vars are jq variables, single quotes are intended
JQ_DEEPEST_MSG='
def deepest_msg($depth):
  # A string (or other odd) .status.error must not abort the whole list: only an
  # object has a .message to read.
  if (type == "string") then .
  elif $depth <= 0 or (type != "object") then (if type == "object" then ((.message // "") | tostring) else "" end)
  else
    ((.message // "") | tostring) as $m |
    (.cause // null) as $c |
    if ($c == null) or ($c == "") then $m
    else
      ( $c
        | if type == "string" then (try fromjson catch null)
          elif type == "object" then .
          else null
          end
      ) as $next |
      if $next == null then $m
      else
        ($next | deepest_msg($depth - 1)) as $deeper |
        if $deeper == "" then $m else $deeper end
      end
    end
  end;
def deepest_msg: deepest_msg(5);
'

# PolicyPreset normaliser (v2.8.0). The served schema (config.kio.kasten.io/v1alpha1
# PolicyPreset) keeps the settings under spec.backup.{frequency,retention,profile}
# and spec.export.{frequency,retention,profile}; spec.exports[] (a list, one entry
# per export location) supersedes the deprecated single spec.export when both are
# set. The pre-9.0 layout (spec.frequency / spec.retention) is kept as a fallback
# for older catalogs. A value the preset does not set is null, never a default.
# shellcheck disable=SC2016  # jq program: $vars are jq variables, single quotes are intended
JQ_PRESET_LIB='
# Tolerant reads: a preset whose fields have an unexpected shape (a profile given
# as a string, a backup block that is not an object) must not take the whole list
# down with it.
def pobj: if type == "object" then . else {} end;
def pname: if type == "object" then (.name // null) elif type == "string" then . else null end;
def preset_exports:
  ((.spec | pobj) as $s
   | (if (($s.exports | type) == "array") and (($s.exports | length) > 0) then $s.exports
      elif ($s.export | type) == "object" then [$s.export]
      else [] end)
   | map(pobj | {frequency: (.frequency // null), retention: (.retention // null),
                 profile: (.profile | pname)}));
def preset_norm_raw:
  ((.spec | pobj) as $s
   | ($s.backup | pobj) as $b
   | {name: (.metadata | pobj | .name),
      frequency: ($b.frequency // $s.frequency // null),
      retention: ($b.retention // $s.retention // null),
      exports: preset_exports,
      unreadable: false});
# A preset that still cannot be read stays in the list, fields null, flagged.
def preset_norm:
  . as $p
  | (try preset_norm_raw
     catch {name: (try ($p.metadata.name) catch null), frequency: null, retention: null,
            exports: [], unreadable: true});
def ret_str:
  if type == "object" then
    (to_entries | map(select(.value != null)
       | "\(.key)=" + (if (.value | type) == "array" then "<\(.value | length) entries>" else (.value | tostring) end))
     | join(", "))
  else tostring end;
'

# --- Shared selector helpers (v2.2.0, #kasten-v9) -------------------------
# Kasten 9.0 added a second VM selector shape. A policy now targets either
# namespaces or VMs, via one of three mutually-exclusive matchExpression keys
# (Policies API: "Mutually Exclusive Selectors"):
#
#   k10.kasten.io/appNamespace          -> namespace-scoped policy
#   k10.kasten.io/virtualMachineRef     -> VM policy, values "namespace/vmName"
#   k10.kasten.io/virtualMachineNamespace -> VM policy (NEW 9.0), values are
#                                          namespaces; spec.selector.matchLabels
#                                          then filters on *VM* labels
#
# The third shape is why matchLabels can no longer be assumed to be namespace
# labels: on a VM policy they are VM labels and must never be resolved against
# the namespace inventory. `policy_scope` gives every consumer one answer.
#
# Kasten accepts shell-style globs in selector values ("prod-*"); `glob_match`
# implements the same semantics via jq test() on an anchored, escaped pattern.
# Prepend to any jq query via:  jq "$JQ_SELECTOR_LIB"' <your filter>'
# shellcheck disable=SC2016  # jq program: $vars are jq variables, single quotes are intended
JQ_SELECTOR_LIB='
def vm_ref_key: "k10.kasten.io/virtualMachineRef";
def vm_ns_key:  "k10.kasten.io/virtualMachineNamespace";
def app_ns_key: "k10.kasten.io/appNamespace";

# Anchored glob match. Escapes regex metacharacters, then maps "*" -> ".*"
# and "?" -> ".". Non-string input never matches.
def glob_match($pattern):
  if (type != "string") or ($pattern | type) != "string" then false
  elif $pattern == "*" then true
  else
    . as $s |
    ("^" + ($pattern
             | gsub("(?<c>[.+^$(){}\\[\\]|\\\\])"; "\\" + .c)
             | gsub("\\*"; ".*")
             | gsub("\\?"; ".")) + "$") as $re |
    (try ($s | test($re)) catch ($s == $pattern))
  end;

# Does any pattern in the list match the string?
def glob_any($patterns): . as $s | ($patterns // []) | any(. as $p | $s | glob_match($p));

# Namespace-name patterns this policy references, from either In or NotIn on a
# namespace-bearing key. Used only to validate the wildcard shape.
def ns_name_patterns:
  ((.spec.selector.matchNames // [])
   + [ ((.spec.selector.matchExpressions // [])[]?
      | select((.operator // "") == "In" or (.operator // "") == "NotIn")
      | if   (.key // "") == app_ns_key then (.values // [])[]?
        elif (.key // "") == vm_ns_key  then (.values // [])[]?
        elif (.key // "") == vm_ref_key then ((.values // [])[]? | tostring | split("/")[0])
        else empty end) ])
  | map(select(type == "string" and . != "")) | unique;

# Is this wildcard pattern one of the shapes Kasten actually documents?
#
# The Kasten docs define exactly two forms for name-based application selection:
# `*` alone ("select all applications with a `*` wildcard") and a trailing
# wildcard, which "will match all application that start with the wildcard
# specified" — i.e. PREFIX matching. Our anchored glob agrees with both:
# `prod-*` -> `^prod-.*$` is precisely "starts with prod-".
#
# Anything else (`*-bit`, `*mid*`, `pro?-*`) is undocumented, and KDL must not
# invent an interpretation for it — in either direction:
#   * reading `*-bit` as a strict glob matches `foo-bit`, whereas a prefix engine
#     matches nothing -> KDL would OVERSTATE protection and hide real gaps;
#   * reading it as "contains" overstates even further.
# So such patterns mark the policy unresolvable and the coverage NOT_ASSESSED,
# which is the only answer that is not a guess (#glob-shape).
def glob_is_documented($p):
  ($p == "*") or ($p | test("^[^*?]+\\*$"));

# Namespace-name patterns of this policy that carry a wildcard in an
# undocumented position.
def nonstandard_ns_patterns:
  [ ns_name_patterns[]
    | select(test("[*?]"))
    | select(glob_is_documented(.) | not) ];

# Selector scope of a policy object: "virtualMachine" | "namespace".
# A policy is VM-scoped as soon as it carries either VM selector key.
def policy_scope:
  [(.spec.selector.matchExpressions // [])[]?.key] as $keys |
  if ($keys | any(. == vm_ref_key or . == vm_ns_key)) then "virtualMachine"
  else "namespace" end;

# Policy paused/enabled/unknown three-state (#51).
#
# spec.paused is a BOOLEAN (confirmed live: `oc explain
# policies.config.kio.kasten.io.spec` on a 9.0.5 cluster lists `paused
# <boolean>`, no default, not in spec.required). A boolean field is exactly
# the `a // b` trap CLAUDE.md warns about -- `.spec.paused // false` cannot
# tell an explicit `false` from an absent key -- so every branch below is an
# explicit `==` comparison, never `//`.
#
# Whether the field exists AT ALL depends on the CRD of the installed Kasten
# version, which is a CLUSTER-WIDE fact, not a per-policy one -- so it is
# passed in ($schemaStatus, one of "schema_confirmed" / "schema_absent" /
# "probe_refused", computed once by the CRD probe below) rather than guessed
# from whether any single policy happens to carry the key. The Kasten Go
# marshalling drops `false` (`omitempty`), so on a schema that DOES declare
# the field, an absent key means "not paused". On a schema that does not (an
# older Kasten), or a CRD read that was refused, that same absence cannot be
# told apart from "the concept does not apply here" -- reporting it as
# "enabled" would silently overstate protection, the forbidden direction of
# error. So both of those cases stay `unknown`, but pausedReason keeps them
# distinguishable (it is exactly $schemaStatus).
# Order matters: an EXPLICIT true/false on the instance is direct evidence and
# is read the same way regardless of $schemaStatus -- direct evidence always
# outranks an indirect signal, never the other way around (CLAUDE.md). The
# schema probe is a cluster-wide, indirect signal; it only gets a vote once
# the instance itself is silent (absent). A confirmed `true` still surfaces the caveat via
# pausedReason when the schema could not vouch for the field, but the STATE
# itself -- and therefore the coverage exclusion below, which reads the raw
# value directly and never consults schema status -- agrees.
def paused_state($schemaStatus):
  (.spec.paused) as $p |
  if ($p == true) then
    { paused: true, pausedState: "paused",
      pausedReason: (if $schemaStatus == "schema_confirmed" then null else $schemaStatus end) }
  elif ($p == false) then
    { paused: false, pausedState: "enabled", pausedReason: null }
  elif ($p != null) then
    # Present, but neither true nor false. Schema says boolean, so a live
    # cluster should never put anything else there -- never guess which way
    # a malformed value leans.
    { paused: null, pausedState: "unknown", pausedReason: "unexpected_value" }
  elif ($schemaStatus != "schema_confirmed") then
    # Absent, AND the schema does not confirm the field exists at all:
    # omitempty-dropped-false and does-not-apply-here are indistinguishable.
    { paused: null, pausedState: "unknown", pausedReason: $schemaStatus }
  else
    # Absent, but the schema IS confirmed to declare the field: omitempty
    # dropped a `false`, not an unknown value.
    { paused: false, pausedState: "enabled", pausedReason: null }
  end;

# Namespace patterns a policy explicitly EXCLUDES (operator NotIn on a
# namespace-bearing key). Must be subtracted from the included set: the
# common catch-all-with-exceptions shape is `appNamespace In ["*"]` plus
# `appNamespace NotIn [...]`, and expanding the "*" without honouring the NotIn
# would silently mark deliberately-excluded namespaces as protected.
def selector_ns_exclusion_patterns:
  [ ((.spec.selector.matchExpressions // [])[]?
      | select(.operator == "NotIn")
      | if   .key == app_ns_key then (.values // [])[]?
        elif .key == vm_ns_key  then (.values // [])[]?
        elif .key == vm_ref_key then ((.values // [])[]? | split("/")[0])
        else empty end) ]
  | map(select(type == "string" and . != "")) | unique;

# ---------------------------------------------------------------------------
# Full selector evaluation against the labelled namespace inventory
# (v2.2.0, #selector-labels).
#
# This replaces a value-only resolver (`resolved_ns`, removed in v2.2.0) that
# read selector VALUES and nothing else. It could answer "appNamespace In [a,b]"
# but was structurally blind to a selector picking namespaces by an arbitrary
# label ("env In [prod]"): those keys hit its `else empty` branch and
# contributed nothing. A policy selecting its targets by a custom label
# therefore resolved to ZERO protected namespaces, and every namespace it
# actually protects was reported as an unprotected gap. Observed on a production
# cluster where all three app policies were expression-based: KDL reported 788
# unprotected namespaces while 787 of them had a successful backup from the day
# before.
#
# Two further corrections over the value-only path:
#
#   * AND semantics. matchExpressions entries and matchLabels pairs are ANDed,
#     as in any Kubernetes LabelSelector. Unioning them (the previous
#     behaviour in POLICY_ANALYSIS) OVERSTATES coverage, which is the dangerous
#     direction: it hides real gaps.
#   * Explicit unresolvability. An operator we do not implement yields
#     resolvable=false so the caller can report NOT_ASSESSED instead of
#     publishing a confident count built on a selector it did not understand.
#
# Input is ALL_NAMESPACES_LABELED: [{name, labels, isSystem}].

# Evaluate one matchExpressions entry against one namespace object.
# Returns true/false, or null when the operator is not implemented.
# Literal (glob-free) namespace values a policy references that do NOT exist on
# the cluster. `policy_target_ns` iterates real namespaces only, so it can never
# surface a dangling reference — this value-level pass is what can, and it is the
# reason the two views are deliberately kept separate rather than collapsed.
def dangling_ns_refs($allNames):
  ( ns_name_patterns ) as $lits |
  ( selector_ns_exclusion_patterns ) as $excl |
  [ $lits[]
    | select(test("[*?]") | not)
    # NOTE (jq trap): bind before indexing — after `$allNames |` a bare `.`
    # would be $allNames itself, not the literal under test.
    | . as $l
    | select(($allNames | index($l)) == null) ]
  | map(select(glob_any($excl) | not)) | unique;

def expr_matches_ns($e):
  . as $ns |
  ($ns.name // "") as $n |
  (($ns.labels // {})) as $l |
  ($e.key // "") as $k |
  ($e.operator // "") as $op |
  ($e.values // []) as $vals |
  if ($k == app_ns_key or $k == vm_ns_key) then
    # Values ARE namespace names (globs allowed).
    if   $op == "In"           then ($n | glob_any($vals))
    elif $op == "NotIn"        then ($n | glob_any($vals) | not)
    elif $op == "Exists"       then true
    elif $op == "DoesNotExist" then false
    else null end
  elif $k == vm_ref_key then
    # Values are "namespace/vmName"; the namespace is the part before the "/".
    ([$vals[]? | tostring | split("/")[0]]) as $nsv |
    if   $op == "In"           then ($n | glob_any($nsv))
    elif $op == "NotIn"        then ($n | glob_any($nsv) | not)
    elif $op == "Exists"       then true
    elif $op == "DoesNotExist" then false
    else null end
  else
    # Arbitrary label key, matched against the namespace labels. Label values
    # are compared exactly: Kasten glob syntax applies to namespace-name
    # values, not to label values.
    ($l[$k] // null) as $v |
    if   $op == "In"           then ($v != null and (($vals | index($v)) != null))
    # Kubernetes NotIn semantics: an absent label also satisfies NotIn.
    elif $op == "NotIn"        then ($v == null or (($vals | index($v)) == null))
    elif $op == "Exists"       then ($l | has($k))
    elif $op == "DoesNotExist" then (($l | has($k)) | not)
    else null end
  end;

# Namespaces a policy effectively targets, evaluated against the live labelled
# inventory. Returns {namespaces, resolvable, kind}.
def policy_target_ns($allNs):
  (.spec.selector // null) as $sel |
  (policy_scope) as $scope |
  (nonstandard_ns_patterns) as $oddPatterns |
  # For a VM-scoped policy, matchLabels/label expressions select VIRTUAL
  # MACHINES, not namespaces, so they must not filter the namespace set here —
  # only the namespace-bearing Kasten keys do. VM-level coverage is assessed in
  # its own section.
  ( if $scope == "virtualMachine"
    then [ ($sel.matchExpressions // [])[]?
           | select((.key // "") == app_ns_key or (.key // "") == vm_ns_key or (.key // "") == vm_ref_key) ]
    else (($sel.matchExpressions // [])) end ) as $exprs |
  ( if $scope == "virtualMachine" then {} else (($sel.matchLabels // {})) end ) as $mlabels |
  # matchNames is a first-class selector form. Omitting it here made a
  # matchNames-only policy fall through to the catch-all branch below and mark
  # EVERY namespace protected — the dangerous direction, since it hides gaps.
  ( ($sel.matchNames // []) ) as $mnames |
  # NOTE (jq trap): `["In",...] | index(.)` searches the array for ITSELF and
  # always yields 0, so the operator under test must be bound to a variable
  # first. Same family as the parenthesisation trap noted in CLAUDE.md.
  ( [ $exprs[]? | (.operator // "") ]
    | map(select(. as $o | (["In","NotIn","Exists","DoesNotExist"] | index($o)) == null))
    | length ) as $badOps |
  if (.kdlAppScoped == true) then
    # App-scoped policy (lives outside the K10 namespace): it protects ONLY its
    # own namespace, never a catch-all, never another namespace its selector
    # names (docs.kasten.io usage/app_scoped_policies).
    (.metadata.namespace // "") as $own |
    { namespaces: [ $allNs[]? | select((.name // "") == $own) | .name ], resolvable: true, kind: "appScoped", nonStandardPatterns: [] }
  elif ($sel == null) or ($sel == {})
     or (($sel | keys | length) == 0) then
    # Genuinely empty selector: catch-all over non-system namespaces.
    { namespaces: [ $allNs[]? | select(.isSystem | not) | .name ], resolvable: true, kind: "catchall", nonStandardPatterns: [] }
  elif (($exprs | length) == 0) and (($mlabels | length) == 0) and (($mnames | length) == 0) then
    # Non-empty selector carrying none of the three forms we understand. Reading
    # it as a catch-all would mark EVERY namespace protected off the back of a
    # shape we did not parse — the direction that hides gaps. Report it as
    # unresolvable instead.
    { namespaces: [], resolvable: false, kind: "unrecognised", nonStandardPatterns: [] }
  else
    { namespaces: [ $allNs[]?
                    | . as $ns
                    # NOTE (jq trap): the argument of expr_matches_ns is
                    # evaluated against the input at the call site. After
                    # `$ns |` that input is $ns, so passing `.` would hand the
                    # namespace in as the expression — bind $e explicitly.
                    | select( all($exprs[]?; . as $e | ($ns | expr_matches_ns($e)) == true) )
                    | select( all($mlabels | to_entries[]?; (($ns.labels // {})[.key]) == .value) )
                    | select( ($mnames | length) == 0 or (($ns.name // "") | glob_any($mnames)) )
                    | .name ],
      # An undocumented wildcard shape makes the namespace set a guess, so the
      # policy counts as unresolvable exactly like an unimplemented operator.
      resolvable: (($badOps == 0) and (($oddPatterns | length) == 0)),
      kind: ([ (if ($mnames | length) > 0 then "matchNames" else empty end),
               (if ($mlabels | length) > 0 then "matchLabels" else empty end),
               (if ($exprs  | length) > 0 then "matchExpressions" else empty end) ] | join("+")),
      # Wildcards in a position Kasten does not document (#glob-shape).
      nonStandardPatterns: $oddPatterns }
  end;
'

# ----------------------------------------------------------------------------
# Profile kind classification (v2.2.0, #profile-kind)
#
# `profiles.config.kio.kasten.io` holds BOTH families the Kasten UI presents on
# separate pages: Profiles > Location and Profiles > Infrastructure. KDL counted
# the raw CR total and labelled it "Location Profiles", so a cluster with 3
# location + 1 infrastructure profile reported 4 where the UI shows 3 — the
# count was right, the label was not.
#
# No single field classifies reliably across versions: on an 8.x cluster an
# infrastructure profile fell through every backend probe and reported
# "Unknown", while a 9.0 cluster reports spec.type = "Infra". Hence the ordered
# multi-signal test, most authoritative first. "undetermined" is counted as a
# location profile so totals never silently shrink, but stays visible as its own
# value rather than being quietly folded in.
# shellcheck disable=SC2016  # jq program: $vars are jq variables, single quotes are intended
JQ_PROFILE_LIB='
def profile_kind:
  ((.spec.type // "") | tostring) as $t |
  if   ($t | test("^infra"; "i"))    then "infrastructure"
  elif ($t | test("^location"; "i")) then "location"
  elif (.spec.infraSpec != null)     then "infrastructure"
  elif (.spec.locationSpec != null)  then "location"
  else "undetermined" end;
'

# ----------------------------------------------------------------------------
# Policy identity (#58)
#
# A Kasten policy is identified by (namespace, name), not by name: policies live
# in the K10 namespace AND in application namespaces, and two namespaces may
# each hold a policy called "daily". Keying by bare name collapsed them -- one
# took the other's runs, retention and orphan verdicts. RunActions carry the
# owner in spec.subject.{name,namespace}; RestorePoints, RestorePointContents,
# BackupActions, ExportActions and StorageRepositories carry
# k10.kasten.io/policyName AND k10.kasten.io/policyNamespace. The namespace is
# used where the object carries it and ignored only where it is absent (older
# catalogs), so a name-only object still attributes rather than vanishing.
# shellcheck disable=SC2016  # jq program: $vars are jq variables, single quotes are intended
JQ_POLICY_KEY_LIB='
def pkey($ns; $n): (($ns // "") | tostring) + "/" + (($n // "") | tostring);
def pol_key: pkey(.metadata.namespace; .metadata.name);
# The DR and reporting policies are SYSTEM policies only in the K10 namespace.
# A user policy that happens to carry one of those names in an application
# namespace is an application policy.
def is_system_policy($k10ns; $patterns):
  ((.metadata.namespace // $k10ns) == $k10ns) and ((.metadata.name // "") | test($patterns));
def lbl_pns: ((.metadata.labels // {})["k10.kasten.io/policyNamespace"] // null);
def lbl_pname: ((.metadata.labels // {})["k10.kasten.io/policyName"] // null);
# Owner namespace of a RunAction (the subject, then the label, then its own).
def run_pns: (.spec.subject.namespace // lbl_pns // .metadata.namespace // null);
# Is this RunAction a run of policy $p? Namespace compared when both sides
# carry one.
def run_of($p):
  (.spec.subject.name == $p.metadata.name)
  and ( (run_pns) as $r | ($r == null) or (($p.metadata.namespace // null) == null) or ($r == $p.metadata.namespace) );
# Is this object (Backup/Export action, RestorePoint, ...) labelled as owned by
# policy $p?
def lbl_of($p):
  (lbl_pname == $p.metadata.name)
  and ( (lbl_pns) as $r | ($r == null) or (($p.metadata.namespace // null) == null) or ($r == $p.metadata.namespace) );
# How a policy is NAMED in a report line: bare in the K10 namespace, with its
# namespace elsewhere. Takes an object carrying .name and .namespace.
# pdn is THE rule (published once as displayName by the producers below; the
# terminal and the HTML both print it): the namespace is shown only outside the
# K10 namespace.
def pdn($k10ns; $ns; $name): $name + (if (($ns // $k10ns) != $k10ns) then " (ns: " + $ns + ")" else "" end);
def pdisp($k10ns): pdn($k10ns; .namespace; .name);
# $pols is [{ns,name}]; $scope is {complete, read:[ns]} (policyCollection).
def pol_exists($pols; $ns; $name):
  any($pols[]?; .name == $name and ((($ns // "") == "") or .ns == $ns));
# Three states, never two: a policy that is not in the set is only DELETED when
# the set provably contains every policy of that namespace. Otherwise it may
# live in a namespace that could not be read, which is unknown.
def pol_state($pols; $scope; $ns; $name):
  if pol_exists($pols; $ns; $name) then "active"
  elif ($scope.complete == true) then "deleted"
  elif (($ns // "") != "") and ((($scope.read // []) | index($ns)) != null) then "deleted"
  else "unknown" end;
';

### -------------------------
### Temp file management
### -------------------------
# Cascade of candidate locations for temp files (v1.8.3):
#   1. $TMPDIR    — POSIX-standard override (user/env preference)
#   2. /tmp       — traditional default
#   3. $HOME      — fallback for hardened envs where /tmp is noexec,
#                   under quota, or restricted by SELinux/AppArmor
#   4. $PWD       — last resort (useful in containers without $HOME)
# If all four fail we exit with a clear error rather than crashing
# silently further down when the background kubectl redirects fail.
TEMP_DIR=""
for _candidate in "${TMPDIR:-}" /tmp "${HOME:-}/.kdl-tmp" "$PWD/.kdl-tmp"; do
  [ -z "$_candidate" ] && continue
  # Ensure parent exists (for $HOME/.kdl-tmp style paths)
  mkdir -p "$_candidate" 2>/dev/null || continue
  if TEMP_DIR=$(mktemp -d "$_candidate/kdl_XXXXXX" 2>/dev/null); then
    break
  fi
  TEMP_DIR=""
done

if [ -z "$TEMP_DIR" ] || [ ! -d "$TEMP_DIR" ] || [ ! -w "$TEMP_DIR" ]; then
  error "Cannot create a writable temp directory."
  error "Tried: \$TMPDIR, /tmp, \$HOME/.kdl-tmp, \$PWD/.kdl-tmp"
  error "Set TMPDIR to a writable location and retry:"
  error "  TMPDIR=/some/writable/path $0 $NAMESPACE"
  exit 1
fi

debug "Using temp directory: $TEMP_DIR"

cleanup() { rm -rf "$TEMP_DIR"; }
trap cleanup EXIT INT TERM

### -------------------------
### Cluster CLI selection + platform detection
### -------------------------
# Detect OpenShift once, then choose the cluster CLI: prefer `oc` on OpenShift
# when the binary is present, otherwise `kubectl`. Every cluster call below runs
# through "$CLI". The detection probe uses whichever client is installed, so the
# script also works in oc-only environments. kubectl works on OpenShift too, so
# this is a convenience/consistency choice rather than a hard requirement.
_probe="kubectl"; command -v kubectl >/dev/null 2>&1 || _probe="oc"
if "$_probe" api-resources 2>/dev/null | grep -q "route.*openshift"; then
  PLATFORM="OpenShift"
else
  PLATFORM="Kubernetes"
fi
if [ "$PLATFORM" = "OpenShift" ] && command -v oc >/dev/null 2>&1; then
  CLI="oc"
else
  CLI="kubectl"
fi
debug "Platform: $PLATFORM | cluster CLI: $CLI"

### -------------------------
### Dependency preflight (P2a)
### -------------------------
# KDL leans on `jq` heavily (first real use is well downstream), so a box
# without it in PATH would otherwise crash mid-run with a raw
# "jq: command not found" instead of a clear diagnostic. Same idea for the
# chosen cluster CLI ($CLI). Fail fast, with actionable hints, before any
# real work starts. Runs unconditionally for json/text/html modes.
if ! command -v jq >/dev/null 2>&1; then
  error "Required dependency 'jq' was not found on PATH."
  error "Linux/macOS: install it with your package manager, e.g. 'apt install jq', 'dnf install jq', or 'brew install jq'."
  error "Git-Bash/Windows: download jq-windows-amd64.exe from the jq releases page, rename it to jq.exe, and place it on your PATH."
  exit 1
fi

if ! command -v "$CLI" >/dev/null 2>&1; then
  error "Required cluster CLI '$CLI' was not found on PATH."
  error "Install $CLI and ensure it is on PATH, then re-run this script."
  exit 1
fi

### -------------------------
### Namespace validation
### -------------------------
if ! $CLI get namespace "$NAMESPACE" >/dev/null 2>&1; then
  error "Namespace '$NAMESPACE' does not exist"
  exit 1
fi

debug "Namespace '$NAMESPACE' validated"

### -------------------------
### RBAC pre-flight check (#17)
### -------------------------
# KDL needs a handful of cluster-scoped reads. With a K10-admin-only kubeconfig
# these silently return empty (namespace inventory, PVCs, nodes, StorageClasses,
# VolumeSnapshotClasses) and the report looks wrong rather than
# under-permissioned. Probe up front with `kubectl auth can-i` and emit one
# actionable warning. Non-fatal: KDL still runs and reports what it can.
# Warnings go to stderr so JSON output (stdout) stays clean.
RBAC_MISSING=""
RBAC_NS_DENIED=false
$CLI auth can-i list namespaces                                   >/dev/null 2>&1 || { RBAC_MISSING="$RBAC_MISSING;list namespaces (cluster-wide)"; RBAC_NS_DENIED=true; }
$CLI auth can-i list persistentvolumeclaims --all-namespaces      >/dev/null 2>&1 || RBAC_MISSING="$RBAC_MISSING;list persistentvolumeclaims --all-namespaces"
$CLI auth can-i list nodes                                        >/dev/null 2>&1 || RBAC_MISSING="$RBAC_MISSING;list nodes"
$CLI auth can-i list storageclasses.storage.k8s.io                >/dev/null 2>&1 || RBAC_MISSING="$RBAC_MISSING;list storageclasses"
$CLI auth can-i list volumesnapshotclasses.snapshot.storage.k8s.io >/dev/null 2>&1 || RBAC_MISSING="$RBAC_MISSING;list volumesnapshotclasses"
$CLI auth can-i list restorepointcontents.apps.kio.kasten.io    >/dev/null 2>&1 || RBAC_MISSING="$RBAC_MISSING;list restorepointcontents (residual snapshots)"
$CLI auth can-i list clusterrestorepoints.apps.kio.kasten.io    >/dev/null 2>&1 || RBAC_MISSING="$RBAC_MISSING;list clusterrestorepoints (cluster-scoped restore points)"
# Policies live in the K10 namespace AND in application namespaces (#58). The
# probe is advisory only: it can lie (aggregated RBAC, impersonation, a custom
# authorizer), so the verdict -- and the RBAC_MISSING entry -- comes from the
# exit status of the cluster-wide list itself, after the parallel fetch below.
if $CLI auth can-i list policies.config.kio.kasten.io --all-namespaces >/dev/null 2>&1; then
  POLICY_LIST_PROBE="allowed"
else
  POLICY_LIST_PROBE="denied"
fi

# Bounded (max 5 entries) RBAC-limitation summary, safe to pass via --argjson.
RBAC_LIMITED_JSON=$(printf '%s' "$RBAC_MISSING" | jq -R -c 'split(";") | map(select(length>0)) | {any: (length>0), denied: .}' 2>/dev/null) || RBAC_LIMITED_JSON='{"any":false,"denied":[]}'
[ -n "$RBAC_LIMITED_JSON" ] || RBAC_LIMITED_JSON='{"any":false,"denied":[]}'

if [ -n "$RBAC_MISSING" ]; then
  warn "Insufficient cluster-scoped RBAC: the following reads are denied, so related sections will be EMPTY (not necessarily zero):"
  # Three things had to be right here, and two of them were wrong.
  #
  # `if`, not `cmd && cmd`: as the LAST statement of a while body that is the
  # last stage of a pipeline, a false test makes the pipeline fail and `set -e`
  # kills the script. With EXACTLY ONE denied read that is what happened, before
  # a single line of report was written -- and one denied read is the normal
  # state for anyone who updates KDL.sh without reapplying the ClusterRole. Two
  # or more denials happened to survive, which is why it lay dormant.
  #
  # `printf '%s\n'`, not `printf '%s'`: without a trailing newline the final
  # `read` hits EOF, returns non-zero and the body never runs for the last
  # field, so the entry silently vanished from the warning.
  #
  # `${RBAC_MISSING#;}` drops the leading empty field, so no iteration is
  # wasted on it. Each guard stands alone; none depends on the others.
  printf '%s\n' "${RBAC_MISSING#;}" | tr ';' '\n' | while IFS= read -r _rbac_item; do
    if [ -n "$_rbac_item" ]; then
      printf '%s    - %s%s\n' "$COLOR_YELLOW" "$_rbac_item" "$COLOR_RESET" >&2
    fi
  done
  warn "Fix: the cluster-scoped part of kdl-rbac.yaml (ClusterRole/ClusterRoleBinding) must be applied ONCE by a cluster-admin; a k10-admin can only apply the namespaced part. See README, section 'RBAC Requirements'."
  warn "KDL will still complete; affected sections are marked as not assessed in the report rather than showing misleading zeros."
fi

# (Platform detection moved above, alongside CLI selection.)

### -------------------------
### Kubernetes Server Version + Distribution (NEW v1.9)
### -------------------------
# Probe `kubectl version` for the server gitVersion, then refine the
# distribution by inspecting the first node's providerID and well-known
# namespaces. Reads only one node's spec — already part of the existing
# RBAC footprint (KDL already lists nodes for license consumption).

K8S_SERVER_VERSION=$($CLI version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // "unknown"' 2>/dev/null || echo "unknown")
[ -z "$K8S_SERVER_VERSION" ] && K8S_SERVER_VERSION="unknown"

# Default distribution from PLATFORM detection above
if [ "$PLATFORM" = "OpenShift" ]; then
  K8S_DISTRIBUTION="OpenShift"
else
  K8S_DISTRIBUTION="Kubernetes"
fi

# Refine via providerID on the first node (cloud-managed offerings)
NODE0_PROVIDER_ID=$($CLI get nodes -o json 2>/dev/null | jq -r '.items[0].spec.providerID // ""' 2>/dev/null || echo "")
case "$NODE0_PROVIDER_ID" in
  azure*|*://azure*) [ "$K8S_DISTRIBUTION" = "Kubernetes" ] && K8S_DISTRIBUTION="AKS" ;;
  aws*|*://aws*)    [ "$K8S_DISTRIBUTION" = "Kubernetes" ] && K8S_DISTRIBUTION="EKS" ;;
  gce*|*://gce*)    [ "$K8S_DISTRIBUTION" = "Kubernetes" ] && K8S_DISTRIBUTION="GKE" ;;
  harvester*)       K8S_DISTRIBUTION="Harvester" ;;
esac

# Refine via well-known namespaces (vendor-specific signals)
if [ "$K8S_DISTRIBUTION" = "Kubernetes" ]; then
  if $CLI get namespace cattle-system >/dev/null 2>&1; then
    K8S_DISTRIBUTION="Rancher/RKE"
  elif $CLI get namespace k3s-upgrader >/dev/null 2>&1; then
    K8S_DISTRIBUTION="K3s"
  fi
fi

# Final string-match fallback on the version itself
case "$K8S_SERVER_VERSION" in
  *k3s*) K8S_DISTRIBUTION="K3s" ;;
  *eks*) [ "$K8S_DISTRIBUTION" = "Kubernetes" ] && K8S_DISTRIBUTION="EKS" ;;
  *gke*) [ "$K8S_DISTRIBUTION" = "Kubernetes" ] && K8S_DISTRIBUTION="GKE" ;;
esac

debug "K8s: version=$K8S_SERVER_VERSION distribution=$K8S_DISTRIBUTION"

### -------------------------
### Multi-Cluster Detection (NEW v1.6)
### -------------------------
# Check if this is a multi-cluster setup
# - Primary: namespace kasten-io-mc exists
# - Secondary: configmap mc-join-config exists in kasten namespace
# - None: not part of any multi-cluster setup

MC_ROLE="none"
MC_PRIMARY_NAME=""
MC_CLUSTER_ID=""

if $CLI get namespace kasten-io-mc >/dev/null 2>&1; then
  MC_ROLE="primary"
  # Try to get cluster info from mc namespace
  MC_CLUSTER_COUNT=$($CLI -n kasten-io-mc get clusters.dist.kio.kasten.io --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
  [ -z "$MC_CLUSTER_COUNT" ] && MC_CLUSTER_COUNT=0
elif $CLI -n "$NAMESPACE" get configmap mc-join-config >/dev/null 2>&1; then
  MC_ROLE="secondary"
  # Try to extract primary info from join config
  MC_JOIN_CONFIG=$($CLI -n "$NAMESPACE" get configmap mc-join-config -o json 2>/dev/null || echo '{}')
  MC_PRIMARY_NAME=$(_ep "$MC_JOIN_CONFIG" | jq -r '.data.primaryClusterName // .data.primary // empty' 2>/dev/null)
  MC_CLUSTER_ID=$(_ep "$MC_JOIN_CONFIG" | jq -r '.data.clusterId // .data.clusterID // empty' 2>/dev/null)
  MC_CLUSTER_COUNT=0
else
  MC_ROLE="none"
  MC_CLUSTER_COUNT=0
fi

debug "Multi-Cluster: Role=$MC_ROLE, Clusters=$MC_CLUSTER_COUNT"

### -------------------------
### Kasten version
### -------------------------
KASTEN_IMAGE=$($CLI -n "$NAMESPACE" get deployment -l component=catalog -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null || echo "unknown")
# Extract version - handle both tag format (gcr.io/image:7.5.3) and digest format (gcr.io/image@sha256:...)
if _ep "$KASTEN_IMAGE" | grep -q '@sha256:'; then
  # Digest format - try to get version from labels
  KASTEN_VERSION=$($CLI -n "$NAMESPACE" get deployment -l component=catalog -o jsonpath='{.items[0].metadata.labels.app\.kubernetes\.io/version}' 2>/dev/null || echo "unknown")
  [ -z "$KASTEN_VERSION" ] && KASTEN_VERSION="digest-based"
else
  KASTEN_VERSION=$(_ep "$KASTEN_IMAGE" | sed 's/.*://')
fi
[ -z "$KASTEN_VERSION" ] && KASTEN_VERSION="unknown"
# A read that returned something other than an image reference (an error page,
# a JSON body) used to surface verbatim, e.g. "Kasten Version: []}". An image
# tag or label value only ever holds these characters; anything else is unknown.
case "$KASTEN_VERSION" in
  *[!A-Za-z0-9._+-]*) KASTEN_VERSION="unknown" ;;
esac
debug "Kasten version: $KASTEN_VERSION"

# Kasten major.minor, and whether it is newer than what this KDL build was
# validated against (v2.2.0, #kasten-v9). A discovery tool that silently
# analyses an unknown release is worse than one that says so: CRD fields move
# between releases (Kasten 9.0 removed `instantRecovery` and
# `targetVsphereStorage` from the Policy CRD and added a second VM selector),
# and a "0 policies" section reads identically whether it is accurate or the
# result of a schema change.
KASTEN_MAJOR_MINOR=$(_ep "$KASTEN_VERSION" | sed -n 's/^v\{0,1\}\([0-9]\{1,\}\.[0-9]\{1,\}\).*/\1/p')
KASTEN_NEWER_THAN_TESTED="false"
if [ -n "$KASTEN_MAJOR_MINOR" ]; then
  _k_maj=${KASTEN_MAJOR_MINOR%%.*}
  _k_min=${KASTEN_MAJOR_MINOR#*.}
  _t_maj=${KDL_KASTEN_TESTED_MAX%%.*}
  _t_min=${KDL_KASTEN_TESTED_MAX#*.}
  if [ "$_k_maj" -gt "$_t_maj" ] 2>/dev/null; then
    KASTEN_NEWER_THAN_TESTED="true"
  elif [ "$_k_maj" -eq "$_t_maj" ] 2>/dev/null && [ "$_k_min" -gt "$_t_min" ] 2>/dev/null; then
    KASTEN_NEWER_THAN_TESTED="true"
  fi
fi
debug "Kasten major.minor: ${KASTEN_MAJOR_MINOR:-unparsed} (tested up to $KDL_KASTEN_TESTED_MAX, newer=$KASTEN_NEWER_THAN_TESTED)"

### -------------------------
### Shared data collection (fetch once, reuse everywhere)
### -------------------------
progress "pods & deployments"
$CLI -n "$NAMESPACE" get pods -o json > "$TEMP_DIR/pods.json" 2>/dev/null || echo '{"items":[]}' > "$TEMP_DIR/pods.json"
$CLI -n "$NAMESPACE" get deployments -o json > "$TEMP_DIR/deploys.json" 2>/dev/null || echo '{"items":[]}' > "$TEMP_DIR/deploys.json"

# Validate shared data
jqe '.items' "$TEMP_DIR/pods.json" >/dev/null 2>&1 || echo '{"items":[]}' > "$TEMP_DIR/pods.json"
jqe '.items' "$TEMP_DIR/deploys.json" >/dev/null 2>&1 || echo '{"items":[]}' > "$TEMP_DIR/deploys.json"

### -------------------------
### Parallel CRD resource collection
### -------------------------
progress "K10 resources"

$CLI -n "$NAMESPACE" get profiles.config.kio.kasten.io -o json > "$TEMP_DIR/profiles_raw.json" 2>/dev/null &
# Policies (#58): cluster-wide first. The exit status is recorded in a marker
# file because a refused list and an empty one are otherwise both an empty
# file. When the list is refused, the per-namespace fallback below rebuilds
# policies_raw.json from the namespaces the caller can read.
( $CLI get policies.config.kio.kasten.io -A -o json > "$TEMP_DIR/policies_all_raw.json" 2>/dev/null \
    && : > "$TEMP_DIR/policies_all.ok" ) &
# Action CRs and RestorePoints are cluster-wide (#10/#15): on K10 8.x,
# policy-driven actions and RP CRs live in the source application namespace,
# not the K10 namespace. Fetch with -A. Downstream jq resolves the namespace
# from the k10.kasten.io/appNamespace label // .metadata.namespace.
$CLI get runactions.actions.kio.kasten.io -A -o json > "$TEMP_DIR/runactions_raw.json" 2>/dev/null &
$CLI get restoreactions.actions.kio.kasten.io -A -o json > "$TEMP_DIR/restoreactions_raw.json" 2>/dev/null &
$CLI get backupactions.actions.kio.kasten.io -A -o json > "$TEMP_DIR/backupactions_raw.json" 2>/dev/null &
$CLI get exportactions.actions.kio.kasten.io -A -o json > "$TEMP_DIR/exportactions_raw.json" 2>/dev/null &
$CLI get restorepoints.apps.kio.kasten.io -A -o json > "$TEMP_DIR/restorepoints_raw.json" 2>/dev/null &
# RestorePointContents: cluster-scoped, and served by the AGGREGATED APIService
# (v1alpha1.apps.kio.kasten.io), not by a CRD. The exit status is recorded in a
# marker file because the residual-snapshot section must tell "no snapshots"
# apart from "could not list them" - an empty file alone cannot.
( $CLI get restorepointcontents.apps.kio.kasten.io -o json > "$TEMP_DIR/rpc_raw.json" 2>/dev/null \
    && : > "$TEMP_DIR/rpc_read.ok" ) &
# ClusterRestorePoints (#67): the restore points of the cluster-scoped
# resources a policy selects. Cluster-scoped and served by the same aggregated
# APIService, with the same labels as a RestorePointContent except the
# application ones. Same marker-file rule: a refused read is not an empty one.
( $CLI get clusterrestorepoints.apps.kio.kasten.io -o json > "$TEMP_DIR/crp_raw.json" 2>/dev/null \
    && : > "$TEMP_DIR/crp_read.ok" ) &
# Policy presets: the exit status is recorded in a marker file, like the policy and
# RestorePointContent reads. A refused list and an empty one are otherwise both an
# empty file, and "no presets" would be reported for a read that never happened.
( $CLI -n "$NAMESPACE" get policypresets.config.kio.kasten.io -o json > "$TEMP_DIR/presets_raw.json" 2>/dev/null \
    && : > "$TEMP_DIR/presets_read.ok" ) &
$CLI -n "$NAMESPACE" get transformsets.config.kio.kasten.io -o json > "$TEMP_DIR/transformsets_raw.json" 2>/dev/null &
$CLI -n "$NAMESPACE" get reports.reporting.kio.kasten.io -o json > "$TEMP_DIR/reports_raw.json" 2>/dev/null &
$CLI get namespaces -o json > "$TEMP_DIR/namespaces_raw.json" 2>/dev/null &
$CLI get pvc --all-namespaces -o json > "$TEMP_DIR/pvcs_raw.json" 2>/dev/null &
$CLI get volumesnapshots --all-namespaces -o json > "$TEMP_DIR/volsnaps_raw.json" 2>/dev/null &
# Blueprints & bindings: cluster-wide first, namespace-scoped as fallback
$CLI get blueprints.cr.kanister.io -A -o json > "$TEMP_DIR/blueprints_all_raw.json" 2>/dev/null &
$CLI -n "$NAMESPACE" get blueprints.cr.kanister.io -o json > "$TEMP_DIR/blueprints_ns_raw.json" 2>/dev/null &
$CLI get blueprintbindings.config.kio.kasten.io -A -o json > "$TEMP_DIR/bindings_all_raw.json" 2>/dev/null &
$CLI -n "$NAMESPACE" get blueprintbindings.config.kio.kasten.io -o json > "$TEMP_DIR/bindings_ns_raw.json" 2>/dev/null &
# v1.9 additions: ReportActions (for k10-system-reports-policy state),
# StorageClasses + VolumeSnapshotClasses (for SC/VSC inventory & cross-check)
$CLI -n "$NAMESPACE" get reportactions.actions.kio.kasten.io -o json > "$TEMP_DIR/reportactions_raw.json" 2>/dev/null &
$CLI get storageclass -o json > "$TEMP_DIR/sc_raw.json" 2>/dev/null &
$CLI get volumesnapshotclass -o json > "$TEMP_DIR/vsc_raw.json" 2>/dev/null &
# CSIDriver objects are the authoritative answer to "is this provisioner CSI?".
# Optional read: on denial the classification below degrades to a naming
# heuristic rather than failing (#csi-detect).
$CLI get csidrivers.storage.k8s.io -o json > "$TEMP_DIR/csidrivers_raw.json" 2>/dev/null &
# v2.0 additions: RBAC inventory for K10 ClusterRoles + Roles.
# ClusterRoleBindings/RoleBindings cluster-wide are NOT in the K10 standard
# ClusterRole — graceful degradation if read denied (handled at extraction).
# k10-namespaced RoleBindings are usually readable via K10's own ClusterRole.
$CLI get clusterroles -o json > "$TEMP_DIR/clusterroles_raw.json" 2>/dev/null &
$CLI get clusterrolebindings -o json > "$TEMP_DIR/clusterrolebindings_raw.json" 2>/dev/null &
$CLI -n "$NAMESPACE" get roles -o json > "$TEMP_DIR/roles_raw.json" 2>/dev/null &
$CLI -n "$NAMESPACE" get rolebindings -o json > "$TEMP_DIR/rolebindings_raw.json" 2>/dev/null &
# v2.4 additions: StorageRepository maintenance status (Kasten exports/imports)
$CLI get storagerepositories.repositories.kio.kasten.io -n "$NAMESPACE" -o json > "$TEMP_DIR/storagerepositories_raw.json" 2>/dev/null &
# Schema drift probe (kastenCompatibility.schemaDrift): the OpenAPI index, then
# one document per group/version of the field inventory. Raw GETs of
# /openapi/v3, covered by the default system:discovery role, so no RBAC rule of
# its own. A marker file per call records the exit status: a refused read must
# not look like "nothing to report" (same rule as the policy and RPC reads).
# The group list comes from the inventory, so a new line there is collected
# without touching this block. $SCHEMA_GROUPS holds no whitespace inside an
# entry, hence the deliberate word splitting.
SCHEMA_GROUPS=$(printf '%s\n' "$KDL_SCHEMA_INVENTORY" | awk '!/^#/ && NF >= 3 { print $1 }' | sort -u)
( $CLI get --raw /openapi/v3 > "$TEMP_DIR/oa_index.json" 2>/dev/null \
    && : > "$TEMP_DIR/oa_index.ok" ) &
# shellcheck disable=SC2086
for _sd_g in $SCHEMA_GROUPS; do
  _sd_f=$(printf '%s' "$_sd_g" | tr '/' '_')
  ( $CLI get --raw "/openapi/v3/apis/$_sd_g" > "$TEMP_DIR/oa_$_sd_f.json" 2>/dev/null \
      && : > "$TEMP_DIR/oa_$_sd_f.ok" ) &
done
wait

debug "Parallel fetch complete"

### -------------------------
### Kasten schema drift probe (kastenCompatibility.schemaDrift)
### -------------------------
# One judgement, published once: the JSON, the terminal and the HTML all read
# SCHEMA_DRIFT_JSON (status + summary). The inventory is KDL_SCHEMA_INVENTORY,
# near the top of this file; the documents were fetched in the parallel block.
#
# Three outcomes, never a clean one by default:
#   OK            every inventoried field resolves in the served schema;
#   DRIFT         at least one is absent (named in `missing`);
#   NOT_ASSESSED  a document could not be read or is not an OpenAPI document, the
#                 Kasten version is unreadable, or it predates the 9.0 baseline
#                 of the inventory (older releases are handled by KDL's own
#                 fallbacks, so a field that did not exist yet is not drift).
# A path below a free-form object (x-kubernetes-preserve-unknown-fields, an
# object with no declared properties) is "opaque": counted apart, never "ok".
cat > "$TEMP_DIR/schema_probe.jq" <<'KDL_JQ_EOF'
# Resolve one schema node to its effective shape: follow $ref, merge allOf.
def eff($d):
  if type != "object" then {}
  elif has("$ref") then
    (($d.components.schemas[(."$ref" | sub("^#/components/schemas/"; ""))] // {}) | eff($d))
  elif has("allOf") then
    (reduce (.allOf[] | eff($d)) as $m (del(.allOf);
       .properties = ((.properties // {}) + ($m.properties // {}))
       | .items = (.items // $m.items)
       | .additionalProperties = (.additionalProperties // $m.additionalProperties)
       | .type = (.type // $m.type)
       | ."x-kubernetes-preserve-unknown-fields" =
           ((."x-kubernetes-preserve-unknown-fields" // false)
            or ($m."x-kubernetes-preserve-unknown-fields" // false))))
  else . end;
# A node that accepts keys the schema does not name: a path below it cannot be
# checked, which is "opaque" -- never "missing", never "ok".
def isopen:
  (."x-kubernetes-preserve-unknown-fields" == true)
  or (.additionalProperties == true)
  or ((.additionalProperties | type) == "object")
  or ((((.properties // {}) | length) == 0) and ((.type // "object") == "object"));
# Served type of a resolved node (OpenAPI 3.0 "type", or the first non-null of a
# 3.1 type list); a node with properties is an object, one with items an array.
def ntype:
  (.type | if type == "array" then (map(select(. != "null")) | first) else . end)
  // (if ((.properties // {}) | length) > 0 then "object"
      elif .items != null then "array" else null end);
# Does the served node satisfy the expected type of the inventory ("string",
# "integer", "number", "boolean", "object", "array", "array<T>")? A node that
# declares no type cannot be judged and is not a mismatch; "number" takes an
# integer; "array<T>" also judges the items.
def typeok($et; $st; $it):
  if $et == null then true
  elif ($et | startswith("array<")) then
    ($st == null or $st == "array")
    and ($st == null or $it == null or $it == ($et | sub("^array<"; "") | sub(">$"; "")))
  elif $st == null then true
  elif $et == $st then true
  elif $et == "number" and $st == "integer" then true
  else false end;
def probe($d; $s; $segs):
  if ($segs | length) == 0 then {r: "ok", n: ($s | eff($d))}
  else
    ($s | eff($d)) as $e
    | $segs[0] as $seg
    | ($seg | endswith("[]")) as $arr
    | ($seg | sub("\\[\\]$"; "")) as $name
    | (if $name == "*"
       then (if ($e.additionalProperties | type) == "object" then $e.additionalProperties else null end)
       else ($e.properties[$name]? // null) end) as $nx
    | if $nx == null then (if ($e | isopen) then {r: "opaque"} else {r: "missing"} end)
      elif $arr then
        ($nx | eff($d)) as $ne
        | if $ne.items != null then probe($d; $ne.items; $segs[1:])
          elif (($ne.type // "array") == "array") and ((($ne.properties // {}) | length) == 0) then {r: "opaque"}
          else {r: "missing"} end
      else probe($d; $nx; $segs[1:]) end
  end;
. as $d
| ($g | split(".")[0]) as $gs
| ($inv | split("\n")
   | map(select((length > 0) and (startswith("#") | not)) | split(" ") | map(select(length > 0)))
   | map(select((length >= 3) and (.[0] == $g)))) as $rows
| { g: $g,
    rows: [ $rows[] | . as $r | $r[1] as $kind
            # The component name differs per group (io.kasten.kio.config...,
            # io.kasten.k10.api.apis.actions...): match on the Kind suffix and
            # prefer the component of the group itself.
            | ([ $d.components.schemas | keys[] | select(endswith("." + $kind)) ]) as $c
            | ((([ $c[] | select(contains("." + $gs + ".")) ] | first)) // ($c | first)) as $key
            # the path may carry the type the verdict depends on: path:type
            | ($r[2] | split(":")) as $pt
            | (if $key == null then {r: "kind_missing"}
               else probe($d; {"$ref": ("#/components/schemas/" + $key)}; ($pt[0] | split("."))) end) as $p
            | ($p.n // null) as $n
            | ($n | if . == null then null else ntype end) as $st
            | ($n | if . == null or $st != "array" then null else (.items // {} | eff($d) | ntype) end) as $it
            | { g: $g, kind: $kind, path: $pt[0], since: ($r[3] // null),
                expected: ($pt[1] // null), served: $st,
                r: (if ($p.r == "ok") and (typeok(($pt[1] // null); $st; $it) | not) then "typemismatch"
                    else $p.r end) } ] }
KDL_JQ_EOF
cat > "$TEMP_DIR/schema_agg.jq" <<'KDL_JQ_EOF'
# Version as one comparable number. capture() on a non-matching string emits
# NOTHING and `try` does not catch that, so it is collected into an array.
def vnum($s):
  ([ ($s // "") | capture("^v?(?<a>[0-9]+)\\.(?<b>[0-9]+)(\\.(?<c>[0-9]+))?") ] | first) as $m
  | if $m == null then null
    else (($m.a | tonumber) * 1000000) + (($m.b | tonumber) * 1000) + (($m.c // "0") | tonumber) end;
def plural($n; $w): ($n | tostring) + " " + $w + (if $n == 1 then "" else "s" end);
( [ .[].rows[] ] ) as $rows
| vnum($kver) as $kv
| vnum($tested + ".0") as $base
| (($kv != null) and ($kv >= $base)) as $assessable
| ($unread | split("\n")
   | map(select(length > 0) | split("\t") | { groupVersion: .[0], reason: (.[1] // "unknown") })) as $unreadable
| (if $assessable
   then [ $rows[] | select((.since == null) or ($kv >= vnum(.since))) ]
   else [] end) as $active
| ($active | map(select((.r == "ok") or (.r == "typemismatch"))) | length) as $ok
| ($active | map(select((.r == "missing") or (.r == "kind_missing")))) as $missRows
| ($active | map(select(.r == "typemismatch"))) as $tmRows
| ($active | map(select(.r == "opaque")) | length) as $opaque
| ($missRows | map(.kind + "." + .path)) as $missing
| ($tmRows | map({field: (.kind + "." + .path), expected: .expected, served: (.served // "untyped")})) as $typeMismatch
| ($ok + ($missRows | length)) as $checked
# More than a quarter of the fields turning free-form means the probe no longer
# sees what it was written to see: not a clean result.
| ((($checked + $opaque) > 0) and (($opaque * 4) > ($checked + $opaque))) as $mostlyOpaque
| (if $assessable then (($rows | length) - ($active | length)) else 0 end) as $skipped
| (if $kv == null
   then { s: "NOT_ASSESSED", why: ("the Kasten version is not readable (" + $kver + "), so the schema baseline cannot be chosen") }
   elif ($assessable | not)
   then { s: "NOT_ASSESSED", why: ("Kasten " + $kver + " predates the " + $tested + " baseline of the field inventory; older releases are not compared") }
   elif (($missing | length) > 0) or (($typeMismatch | length) > 0) then { s: "DRIFT", why: null }
   elif ($unreadable | length) > 0
   then { s: "NOT_ASSESSED", why: ("the OpenAPI document could not be read for " + ($unreadable | map(.groupVersion + " (" + .reason + ")") | join("; "))) }
   elif $checked == 0 then { s: "NOT_ASSESSED", why: "no OpenAPI document could be checked" }
   elif $mostlyOpaque then
     { s: "NOT_ASSESSED", why: ("more than 25% of the fields read by KDL (" + ($opaque | tostring) + " of " + (($checked + $opaque) | tostring) + ") are now free-form in the served schema and cannot be verified") }
   else { s: "OK", why: null } end) as $v
| ( if $v.s == "OK" then
      "OK - " + plural($checked; "field") + " read by KDL present in the OpenAPI schema served by Kasten " + $kver
      + (if $opaque > 0 then "; " + plural($opaque; "free-form field") + " not verifiable" else "" end)
    elif $v.s == "DRIFT" then
      "DRIFT - "
      + (if ($missing | length) > 0 then
           ($missing | length | tostring) + " of " + ($checked | tostring) + " fields read by KDL are absent from the OpenAPI schema served by Kasten " + $kver
           + ": " + ($missing[0:8] | join(", ")) + (if ($missing | length) > 8 then " and " + (($missing | length) - 8 | tostring) + " more" else "" end)
         else "" end)
      + (if (($missing | length) > 0) and (($typeMismatch | length) > 0) then "; " else "" end)
      + (if ($typeMismatch | length) > 0 then
           ($typeMismatch | length | tostring) + " field" + (if ($typeMismatch | length) == 1 then "" else "s" end) + " served with another type than KDL reads: "
           + ($typeMismatch[0:8] | map(.field + " (expected " + .expected + ", served " + .served + ")") | join(", "))
           + (if ($typeMismatch | length) > 8 then " and " + (($typeMismatch | length) - 8 | tostring) + " more" else "" end)
         else "" end)
      + "; the sections that read them may be incomplete or wrong"
      + (if ($unreadable | length) > 0 then "; not readable: " + ($unreadable | map(.groupVersion) | join(", ")) else "" end)
    else "NOT_ASSESSED - " + $v.why end ) as $summary
| { status: $v.s,
    reason: $v.why,
    summary: $summary,
    kastenVersion: $kver,
    validatedUpTo: $tested,
    generatedAt: $now,
    inventoryFields: $invTotal,
    fieldsChecked: $checked,
    fieldsPresent: $ok,
    fieldsOpaque: $opaque,
    fieldsSkippedByVersion: $skipped,
    missing: $missing,
    typeMismatch: $typeMismatch,
    fieldsTyped: ($active | map(select(.expected != null)) | length),
    groupsRead: [ .[].g ],
    groupsUnreadable: $unreadable,
    indexReadable: $idxOk }
KDL_JQ_EOF
printf '%s\n' "$KDL_SCHEMA_INVENTORY" > "$TEMP_DIR/schema_inventory.txt"
: > "$TEMP_DIR/oa_unreadable.txt"
_sd_idx_ok=false
if [ -f "$TEMP_DIR/oa_index.ok" ]; then
  if jqe '.paths | type == "object"' "$TEMP_DIR/oa_index.json" >/dev/null 2>&1; then
    _sd_idx_ok=true
  fi
fi
# shellcheck disable=SC2086
for _sd_g in $SCHEMA_GROUPS; do
  _sd_f=$(printf '%s' "$_sd_g" | tr '/' '_')
  _sd_why=""
  if [ ! -f "$TEMP_DIR/oa_$_sd_f.ok" ]; then
    _sd_why="read failed or refused"
    # The index tells "refused" from "this group/version is not served": a
    # version bump (v1alpha1 -> v1beta1) is the most likely drift of all.
    if [ "$_sd_idx_ok" = true ]; then
      # shellcheck disable=SC2016 # jq program in single quotes (jqe wraps jq -e)
      if ! jqe --arg p "apis/$_sd_g" '.paths[$p] != null' "$TEMP_DIR/oa_index.json" >/dev/null 2>&1; then
        _sd_served=$(jq -r --arg p "apis/${_sd_g%%/*}/" '[.paths | keys[] | select(startswith($p))] | join(",")' "$TEMP_DIR/oa_index.json" 2>/dev/null) || _sd_served=""
        _sd_why="not served, the index lists ${_sd_served:-nothing for this group}"
      fi
    fi
  elif ! jqe '(.components.schemas | type == "object") and ((.components.schemas | length) > 0)' "$TEMP_DIR/oa_$_sd_f.json" >/dev/null 2>&1; then
    _sd_why="not an OpenAPI document"
  elif ! jq -c --arg g "$_sd_g" --rawfile inv "$TEMP_DIR/schema_inventory.txt" -f "$TEMP_DIR/schema_probe.jq" \
         "$TEMP_DIR/oa_$_sd_f.json" > "$TEMP_DIR/oa_probe_$_sd_f.json" 2>/dev/null; then
    rm -f "$TEMP_DIR/oa_probe_$_sd_f.json"
    _sd_why="document could not be checked"
  fi
  if [ -n "$_sd_why" ]; then
    printf '%s\t%s\n' "$_sd_g" "$_sd_why" >> "$TEMP_DIR/oa_unreadable.txt"
  fi
done
_sd_total=$(printf '%s\n' "$KDL_SCHEMA_INVENTORY" | awk '!/^#/ && NF >= 3 { n++ } END { print n + 0 }')
_sd_now=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || _sd_now=""
SCHEMA_DRIFT_JSON=$(cat "$TEMP_DIR"/oa_probe_*.json 2>/dev/null | jq -s -c \
    --arg kver "$KASTEN_VERSION" --arg tested "$KDL_KASTEN_TESTED_MAX" --arg now "$_sd_now" \
    --argjson invTotal "${_sd_total:-0}" --argjson idxOk "$_sd_idx_ok" \
    --rawfile unread "$TEMP_DIR/oa_unreadable.txt" -f "$TEMP_DIR/schema_agg.jq" 2>/dev/null) || SCHEMA_DRIFT_JSON=""
if ! printf '%s\n' "$SCHEMA_DRIFT_JSON" | jqe '.status' >/dev/null 2>&1; then
  warn "Kasten schema drift probe could not be computed (jq error); it is reported as NOT_ASSESSED."
  SCHEMA_DRIFT_JSON='{"status":"NOT_ASSESSED","reason":"the schema probe could not be computed","summary":"NOT_ASSESSED - the schema probe could not be computed","missing":[],"typeMismatch":[],"groupsRead":[],"groupsUnreadable":[],"fieldsChecked":0}'
fi
debug "Kasten schema drift: $(printf '%s\n' "$SCHEMA_DRIFT_JSON" | jq -r '.summary')"

# One list of restore-point contents for the three sections that read it --
# orphaned restore points, residual snapshots and the repository expiry count
# (#67). A ClusterRestorePoint is both the catalog entry and the content for
# the cluster-scoped resources of a run: it carries policyName,
# policyNamespace, runActionName, and when exported exportProfile and
# exportType appConfigOnly (no volume data), but never appName or
# appNamespace. Each is tagged kdlKind so a section can tell it apart. CRP_READ
# says whether the list was READ: when it was not, every section that would
# have counted one says so, and none reports a clean zero (seen as "none").
CRP_READ=false
if [ -f "$TEMP_DIR/crp_read.ok" ] && [ -s "$TEMP_DIR/crp_raw.json" ] \
   && jqe 'has("items")' "$TEMP_DIR/crp_raw.json" >/dev/null 2>&1; then
  CRP_READ=true
fi
if [ "$CRP_READ" = true ]; then
  jq -c '{items: [ (.items // [])[]? | . + {kdlKind: "ClusterRestorePoint"} ]}' "$TEMP_DIR/crp_raw.json" \
    > "$TEMP_DIR/crp_items.json" 2>/dev/null || CRP_READ=false
fi
[ "$CRP_READ" = true ] || printf '{"items":[]}\n' > "$TEMP_DIR/crp_items.json"
CRP_LISTED=$(jq '.items | length' "$TEMP_DIR/crp_items.json" 2>/dev/null || echo 0)
case "$CRP_LISTED" in ''|*[!0-9]*) CRP_LISTED=0 ;; esac
# The union, only where the RestorePointContents list itself was read: a
# section with no RPC list is NOT_ASSESSED whatever the CRP list says.
if [ -f "$TEMP_DIR/rpc_read.ok" ]; then
  jq -c -s '{items: ((.[0].items // []) + (.[1].items // []))}' \
    "$TEMP_DIR/rpc_raw.json" "$TEMP_DIR/crp_items.json" > "$TEMP_DIR/rpc_all.json" 2>/dev/null \
    || { cp "$TEMP_DIR/rpc_raw.json" "$TEMP_DIR/rpc_all.json" 2>/dev/null || :; CRP_READ=false; }
fi
debug "ClusterRestorePoints: read=$CRP_READ listed=$CRP_LISTED"

### -------------------------
### Policy collection scope (#58)
### -------------------------
# Kasten policies live in the K10 namespace AND in application namespaces
# (non-admin users manage the policies of their own namespaces). Reading only
# $NAMESPACE silently computed every policy-derived verdict on an incomplete
# set. Three modes, published as policyCollection and read by all three
# renderers:
#   cluster          the cluster-wide list succeeded: the set is complete.
#   per-namespace    refused; each namespace the caller can enumerate was read
#                    on its own, with its OWN exit status.
#   k10-only         refused and no namespace list is available (neither
#                    `get namespaces` nor, on OpenShift, `get projects`): only
#                    the K10 namespace could be read.
# The exit status of the list is the truth, not `auth can-i` (a probe can lie).
# POLICY_COLLECTION_PARTIAL is true unless every policy that exists was
# necessarily seen; the policy-derived verdicts that an unseen policy could
# flip in the dangerous direction (a gap or an orphan that is not one) go to
# NOT_ASSESSED when it is.
POLICY_COLLECTION_DIR="$TEMP_DIR/pcoll"
mkdir -p "$POLICY_COLLECTION_DIR"
POLICY_COLLECTION_MODE="cluster"
POLICY_COLLECTION_PARTIAL=false
POLICY_COLLECTION_SOURCE="all-namespaces"
POLICY_COLLECTION_ATTEMPTED=0
POLICY_COLLECTION_READ=0
POLICY_COLLECTION_DENIED_COUNT=0
POLICY_COLLECTION_NOT_ATTEMPTED=0
: > "$POLICY_COLLECTION_DIR/read.txt"
: > "$POLICY_COLLECTION_DIR/denied.txt"

if [ -f "$TEMP_DIR/policies_all.ok" ] && jqe '(.items | type) == "array"' "$TEMP_DIR/policies_all_raw.json" >/dev/null 2>&1; then
  cp "$TEMP_DIR/policies_all_raw.json" "$TEMP_DIR/policies_raw.json"
  if [ "$POLICY_LIST_PROBE" = "denied" ]; then
    debug "Policies: auth can-i said denied but the cluster-wide list succeeded; the list is the truth"
  fi
else
  # The list is the truth: record the denial now (the pre-flight above only
  # probed). The leading ';' is the documented RBAC_MISSING format.
  RBAC_MISSING="$RBAC_MISSING;list policies --all-namespaces (policies outside the K10 namespace)"
  RBAC_LIMITED_JSON=$(printf '%s' "$RBAC_MISSING" | jq -R -c 'split(";") | map(select(length>0)) | {any: (length>0), denied: .}' 2>/dev/null) || RBAC_LIMITED_JSON='{"any":false,"denied":[]}'
  [ -n "$RBAC_LIMITED_JSON" ] || RBAC_LIMITED_JSON='{"any":false,"denied":[]}'
  warn "Policies: the cluster-wide list was refused (probe: $POLICY_LIST_PROBE). Reading policies namespace by namespace; policies in namespaces this user cannot read are missing from the report."

  # Candidate namespaces: the K10 namespace first, then whatever the caller can
  # enumerate -- `get namespaces`, or on OpenShift `get projects` (a restricted
  # user usually cannot list namespaces but can list their projects).
  POLICY_COLLECTION_SOURCE="none"
  printf '%s\n' "$NAMESPACE" > "$POLICY_COLLECTION_DIR/cand.txt"
  if jqe '(.items | type) == "array"' "$TEMP_DIR/namespaces_raw.json" >/dev/null 2>&1; then
    POLICY_COLLECTION_SOURCE="namespaces"
    jq -r '.items[]?.metadata.name | select(type == "string" and length > 0)' "$TEMP_DIR/namespaces_raw.json" >> "$POLICY_COLLECTION_DIR/cand.txt" 2>/dev/null || true
  elif [ "$PLATFORM" = "OpenShift" ]; then
    if $CLI get projects -o json > "$POLICY_COLLECTION_DIR/projects.json" 2>/dev/null \
       && jqe '(.items | type) == "array"' "$POLICY_COLLECTION_DIR/projects.json" >/dev/null 2>&1; then
      POLICY_COLLECTION_SOURCE="projects"
      jq -r '.items[]?.metadata.name | select(type == "string" and length > 0)' "$POLICY_COLLECTION_DIR/projects.json" >> "$POLICY_COLLECTION_DIR/cand.txt" 2>/dev/null || true
    fi
  fi
  awk '!seen[$0]++' "$POLICY_COLLECTION_DIR/cand.txt" > "$POLICY_COLLECTION_DIR/cand_all.txt"
  # Cap the fan-out. Anything past the cap is NOT attempted, counted, and keeps
  # the collection partial: unattempted is not the same as read.
  POLICY_COLLECTION_MAX="${KDL_POLICY_NS_MAX:-500}"
  case "$POLICY_COLLECTION_MAX" in ''|*[!0-9]*|??????????*) POLICY_COLLECTION_MAX=500 ;; esac
  if [ "$POLICY_COLLECTION_MAX" -lt 1 ]; then POLICY_COLLECTION_MAX=1; fi
  POLICY_COLLECTION_TOTAL_CAND=$(wc -l < "$POLICY_COLLECTION_DIR/cand_all.txt" | tr -d ' ')
  head -n "$POLICY_COLLECTION_MAX" "$POLICY_COLLECTION_DIR/cand_all.txt" > "$POLICY_COLLECTION_DIR/ns.txt"
  POLICY_COLLECTION_ATTEMPTED=$(wc -l < "$POLICY_COLLECTION_DIR/ns.txt" | tr -d ' ')
  POLICY_COLLECTION_NOT_ATTEMPTED=$((POLICY_COLLECTION_TOTAL_CAND - POLICY_COLLECTION_ATTEMPTED))
  if [ "$POLICY_COLLECTION_NOT_ATTEMPTED" -lt 0 ]; then POLICY_COLLECTION_NOT_ATTEMPTED=0; fi

  # Same batch-barrier fan-out as the storage repositories (`wait -n` is not
  # POSIX). One marker file per namespace, named by index, carries that
  # namespace's OWN exit status: a refused read must not look like an empty one.
  POLICY_COLLECTION_PARALLEL=10
  _pc_i=0
  while IFS= read -r _pc_ns; do
    if [ -n "$_pc_ns" ]; then
      _pc_i=$((_pc_i + 1))
      ( $CLI -n "$_pc_ns" get policies.config.kio.kasten.io -o json > "$POLICY_COLLECTION_DIR/$_pc_i.json" 2>/dev/null \
          && : > "$POLICY_COLLECTION_DIR/$_pc_i.ok" ) &
      if [ $((_pc_i % POLICY_COLLECTION_PARALLEL)) -eq 0 ]; then wait; fi
    fi
  done < "$POLICY_COLLECTION_DIR/ns.txt"
  wait

  : > "$POLICY_COLLECTION_DIR/merged.stream"
  _pc_i=0
  while IFS= read -r _pc_ns; do
    if [ -n "$_pc_ns" ]; then
      _pc_i=$((_pc_i + 1))
      if [ -f "$POLICY_COLLECTION_DIR/$_pc_i.ok" ] \
         && jqe '(.items | type) == "array"' "$POLICY_COLLECTION_DIR/$_pc_i.json" >/dev/null 2>&1; then
        printf '%s\n' "$_pc_ns" >> "$POLICY_COLLECTION_DIR/read.txt"
        cat "$POLICY_COLLECTION_DIR/$_pc_i.json" >> "$POLICY_COLLECTION_DIR/merged.stream"
      else
        printf '%s\n' "$_pc_ns" >> "$POLICY_COLLECTION_DIR/denied.txt"
      fi
    fi
  done < "$POLICY_COLLECTION_DIR/ns.txt"
  POLICY_COLLECTION_READ=$(wc -l < "$POLICY_COLLECTION_DIR/read.txt" | tr -d ' ')
  POLICY_COLLECTION_DENIED_COUNT=$(wc -l < "$POLICY_COLLECTION_DIR/denied.txt" | tr -d ' ')
  if [ "$POLICY_COLLECTION_READ" -gt 0 ]; then
    jq -c -s '{items: (map(.items // []) | add // [])}' "$POLICY_COLLECTION_DIR/merged.stream" > "$TEMP_DIR/policies_raw.json" 2>/dev/null \
      || printf '%s\n' '{"items":[]}' > "$TEMP_DIR/policies_raw.json"
  else
    printf '%s\n' '{"items":[]}' > "$TEMP_DIR/policies_raw.json"
  fi

  if [ "$POLICY_COLLECTION_SOURCE" = "none" ]; then
    POLICY_COLLECTION_MODE="k10-only"
  else
    POLICY_COLLECTION_MODE="per-namespace"
  fi
  # Complete only when the namespace list is the real cluster inventory
  # (`get namespaces`, not the caller's own projects: a restricted user cannot
  # see namespaces that hold policies they cannot read), every namespace was
  # attempted and every attempt succeeded.
  if [ "$POLICY_COLLECTION_SOURCE" = "namespaces" ] \
     && [ "$POLICY_COLLECTION_DENIED_COUNT" -eq 0 ] \
     && [ "$POLICY_COLLECTION_NOT_ATTEMPTED" -eq 0 ] \
     && [ "$POLICY_COLLECTION_READ" -gt 0 ]; then
    POLICY_COLLECTION_PARTIAL=false
  else
    POLICY_COLLECTION_PARTIAL=true
  fi
fi

if [ "$POLICY_COLLECTION_MODE" = "cluster" ]; then
  POLICY_COLLECTION_JSON='{"mode":"cluster","partial":false,"namespaceSource":"all-namespaces","namespacesAttempted":null,"namespacesRead":null,"namespacesDenied":[],"namespacesNotAttempted":0}'
  printf '%s\n' '{"complete":true,"read":[]}' > "$TEMP_DIR/pc_scope.json"
else
  jq -R -s -c 'split("\n") | map(select(length > 0))' "$POLICY_COLLECTION_DIR/denied.txt" > "$POLICY_COLLECTION_DIR/denied.json" 2>/dev/null || printf '[]\n' > "$POLICY_COLLECTION_DIR/denied.json"
  jq -R -s -c 'split("\n") | map(select(length > 0))' "$POLICY_COLLECTION_DIR/read.txt" > "$POLICY_COLLECTION_DIR/read.json" 2>/dev/null || printf '[]\n' > "$POLICY_COLLECTION_DIR/read.json"
  POLICY_COLLECTION_JSON=$(jq -c -n \
    --arg mode "$POLICY_COLLECTION_MODE" --arg src "$POLICY_COLLECTION_SOURCE" \
    --argjson partial "$POLICY_COLLECTION_PARTIAL" \
    --argjson att "$POLICY_COLLECTION_ATTEMPTED" --argjson rd "$POLICY_COLLECTION_READ" \
    --argjson na "$POLICY_COLLECTION_NOT_ATTEMPTED" \
    --slurpfile den "$POLICY_COLLECTION_DIR/denied.json" '
    {mode: $mode, partial: $partial, namespaceSource: $src, namespacesAttempted: $att, namespacesRead: $rd,
     namespacesDenied: ($den[0] // []), namespacesNotAttempted: $na}' 2>/dev/null) \
    || POLICY_COLLECTION_JSON='{"mode":"k10-only","partial":true,"namespaceSource":"none","namespacesAttempted":1,"namespacesRead":0,"namespacesDenied":[],"namespacesNotAttempted":0}'
  # The scope file the policy lookups read: `complete` says whether a policy
  # that is not in the set provably does not exist; `read` says which
  # namespaces' policy lists were seen in full.
  jq -c -n --argjson complete "$POLICY_COLLECTION_PARTIAL" --slurpfile rd "$POLICY_COLLECTION_DIR/read.json" \
    '{complete: ($complete | not), read: ($rd[0] // [])}' > "$TEMP_DIR/pc_scope.json" 2>/dev/null \
    || printf '%s\n' '{"complete":false,"read":[]}' > "$TEMP_DIR/pc_scope.json"
  if [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
    warn "Policy collection is PARTIAL (mode: $POLICY_COLLECTION_MODE, read $POLICY_COLLECTION_READ of $POLICY_COLLECTION_ATTEMPTED namespace(s)); policy-derived verdicts that depend on unseen policies are reported as not assessed."
  fi
fi
POLICY_COLLECTION_JSON=$(printf '%s' "$POLICY_COLLECTION_JSON" | jq -c --arg k "$NAMESPACE" '. + {k10Namespace: $k}' 2>/dev/null) \
  || POLICY_COLLECTION_JSON='{"mode":"k10-only","partial":true,"namespaceSource":"none","namespacesAttempted":1,"namespacesRead":0,"namespacesDenied":[],"namespacesNotAttempted":0}'
debug "Policy collection: mode=$POLICY_COLLECTION_MODE partial=$POLICY_COLLECTION_PARTIAL source=$POLICY_COLLECTION_SOURCE attempted=$POLICY_COLLECTION_ATTEMPTED read=$POLICY_COLLECTION_READ"

# k10-config ConfigMap: read ONCE here and shared by the Helm release-name
# lookup below, the Disaster Recovery quickDisasterRecoveryEnabled tri-state
# read (#53), and every other k10-config-derived setting further down (VM
# freeze timeout, snapshot concurrency, Prometheus remote write, --no-helm
# fallback config, ...) -- those each used to re-fetch the same ConfigMap
# (was: also at :3861, :3867, :4012). Kept independent of SKIP_HELM/--no-helm
# on purpose: the whole point of falling back to this ConfigMap is that it
# still works when the Helm release read is skipped.
#
# `if VAR=$(cmd); then ... else ... fi` (not a bare `VAR=$(cmd)`) is
# deliberate: verified empirically that a bare assignment from a failing
# command substitution trips `set -eu` in bash, macOS /bin/sh AND dash alike
# (the pipeline-into-jq idiom used elsewhere in this file only survives
# because jq exits 0 on empty stdin -- it does NOT survive non-empty invalid
# input). Only the guarded form lets us tell "ConfigMap unreadable" apart
# from "read fine, key absent" without risking the script dying on exactly
# one denied read (the same class of defect as the `RBAC_MISSING` bug this
# file documents elsewhere).
if K10_CM_RAW=$($CLI -n "$NAMESPACE" get configmap k10-config -o json 2>/dev/null); then
  K10_CM_READABLE=true
else
  K10_CM_READABLE=false
  K10_CM_RAW='{}'
fi
K10_CM_RAW=$(safe_json "$K10_CM_RAW" '{}')

# Extract K10 Helm release name from k10-config ConfigMap labels (defaults to "k10" if not found)
K10_RELEASE=$(_ep "$K10_CM_RAW" | jq -r '.metadata.labels["app.kubernetes.io/instance"] // "k10"' 2>/dev/null || echo "k10")
[ -z "$K10_RELEASE" ] && K10_RELEASE="k10"
K10_CM_JSON=$(_ep "$K10_CM_RAW" | jq -c '.data // {}' 2>/dev/null || echo '{}')
debug "K10 Helm release name: $K10_RELEASE"
debug "k10-config ConfigMap readable: $K10_CM_READABLE"

### -------------------------
### Quick vs Legacy DR setting (#53)
### -------------------------
# quickDisasterRecoveryEnabled in k10-config is the authoritative source: it
# is the Helm value kastenDisasterRecovery.quickMode.enabled (default true)
# AS RENDERED, so it carries the chart default even when the operator never
# set it -- unlike the Helm values KDL collects separately (.config, user
# overrides only). Reading it here, from the ConfigMap, also means it is
# available under --no-helm, which skips the Helm release secret entirely.
#
# ConfigMap `.data` values are always strings, so "true"/"false" survive jq
# `//` unharmed -- but they are compared explicitly below anyway, so that an
# unreadable ConfigMap, an absent key, or any other value all land on
# "not determined" rather than silently defaulting to Quick or Legacy.
# Never `// "true"` / `// "false"` here: that is the exact `a // b` trap
# this file's jq comments warn about elsewhere -- it fires on a legitimate
# `false` exactly as hard as on `null`/missing, which would make an
# unreadable ConfigMap read as a confident Legacy DR.
if [ "$K10_CM_READABLE" = true ]; then
  QUICK_DR_ENABLED_RAW=$(_ep "$K10_CM_JSON" | jq -r 'if has("quickDisasterRecoveryEnabled") then (.quickDisasterRecoveryEnabled | tostring) else "" end' 2>/dev/null || echo "")
else
  QUICK_DR_ENABLED_RAW=""
fi
case "$QUICK_DR_ENABLED_RAW" in
  true)  KDR_QUICK_MODE="true" ;;
  false) KDR_QUICK_MODE="false" ;;
  *)     KDR_QUICK_MODE="null" ;;
esac
debug "Quick DR setting: raw='$QUICK_DR_ENABLED_RAW' (configmap readable=$K10_CM_READABLE) -> quickMode=$KDR_QUICK_MODE"

### -------------------------
### License info — multi-secret, type, duration, node reconciliation (#14)
### -------------------------
# Real clusters can carry several k10-license* secrets (renewals, additive
# licenses, vendor upgrades). Enumerate them all by name prefix (no consistent
# labeling exists), parse each defensively, and tolerate unparseable ones rather
# than aborting. Field names are matched case-insensitively: observed payloads
# vary between camelCase (dateStart/dateEnd/customerName) and lowercase
# (datestart/dateend) depending on the issuing tooling.
progress "license"

# Extract a top-level scalar field, case-insensitive on the key, quotes stripped.
# Top-level keys only (no leading indent), so nested keys such as
# restrictions.nodes never collide with a same-named top-level lookup. The value
# is everything after the FIRST ':' — ISO timestamps embed their own ':' and
# must not be truncated. Tolerates camelCase and lowercase keys, single or
# double quotes.
_lic_field() { # $1 = raw payload, $2 = lowercased field name
  printf '%s' "$1" | awk -v f="$2" '
    /^[^[:space:]]/ {
      key = $0; sub(/:.*/, "", key); gsub(/[ \t]+$/, "", key)
      if (tolower(key) == f) {
        v = $0; sub(/^[^:]*:/, "", v)
        gsub(/^[ \t]+|[ \t]+$/, "", v); gsub(/^["'\'']|["'\'']$/, "", v)
        print v; exit
      }
    }'
}

# Enumerate every secret whose name contains "license" (case-insensitive). The
# narrower "k10-license" prefix missed renamed variants such as
# "k10-trial-license"; the payload signature check below (customerName + id +
# product) is the real guard against swallowing non-license secrets.
LICENSE_SECRET_NAMES=$($CLI -n "$NAMESPACE" get secrets -o json 2>/dev/null \
  | jq -r '[.items[]? | select(.metadata.name | ascii_downcase | test("license")) | .metadata.name] | .[]' 2>/dev/null || echo "")
LICENSE_SECRET_COUNT=$(printf '%s\n' "$LICENSE_SECRET_NAMES" | awk 'NF{c++} END{print c+0}')

LICENSES_PARSED='[]'
LICENSES_UNPARSEABLE='[]'

for _lic_name in $LICENSE_SECRET_NAMES; do
  RAW=$($CLI -n "$NAMESPACE" get secret "$_lic_name" -o jsonpath='{.data.license}' 2>/dev/null | base64 -d 2>/dev/null)

  if [ -z "$RAW" ]; then
    LICENSES_UNPARSEABLE=$(_ep "$LICENSES_UNPARSEABLE" | jq -c --arg s "$_lic_name" --arg r "no .data.license field" '. + [{secret: $s, reason: $r}]')
    continue
  fi

  CUSTOMER=$(_lic_field "$RAW" "customername")
  ID=$(_lic_field "$RAW" "id")
  PRODUCT=$(_lic_field "$RAW" "product")

  # Minimum viable license signature. Now that enumeration matches any secret
  # named *license*, require customerName + id + product together so unrelated
  # secrets are recorded and skipped rather than mis-parsed as licenses.
  if [ -z "$CUSTOMER" ] || [ -z "$ID" ] || [ -z "$PRODUCT" ]; then
    LICENSES_UNPARSEABLE=$(_ep "$LICENSES_UNPARSEABLE" | jq -c --arg s "$_lic_name" --arg r "missing customerName/id/product signature" '. + [{secret: $s, reason: $r}]')
    continue
  fi

  START_DATE=$(_lic_field "$RAW" "datestart")
  END_DATE=$(_lic_field "$RAW" "dateend")
  # restrictions.nodes is nested (indented); match the indented key only, but
  # case-insensitively and tolerant of quoted ("5") or bare (500) values. Value
  # is taken after the first ':' for consistency with _lic_field.
  NODES=$(printf '%s' "$RAW" | awk '
    tolower($0) ~ /^[[:space:]]+nodes:[[:space:]]*/ {
      v=$0; sub(/^[^:]*:/,"",v); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/^["'\'']|["'\'']$/,"",v); print v; exit
    }')
  FEATURES_RAW=$(printf '%s' "$RAW" | awk 'tolower($0) ~ /^features:/ {v=$0; sub(/^[^:]*:/,"",v); print v; exit}')

  [ -z "$START_DATE" ] && START_DATE="N/A"
  [ -z "$END_DATE" ] && END_DATE="N/A"
  [ -z "$NODES" ] && NODES="unlimited"

  # Type derivation (ORDER MATTERS). TRIAL is tested first, on two independent
  # signals (id "trial-" prefix OR "trial" anywhere in the customer name), so a
  # trial whose customer name also contains "starter" can never fall through to
  # STARTER. STARTER uses an EXACT customer-name match (or an explicit "starter-"
  # id prefix) — never a substring test on "starter". A valid license that is
  # neither trial nor starter is commercial: its id is a bare UUID with no
  # type-bearing prefix, so it is classified ENTERPRISE instead of UNKNOWN.
  _cust_lc=$(printf '%s' "$CUSTOMER" | tr '[:upper:]' '[:lower:]')
  if printf '%s' "$ID" | grep -q '^trial-' || printf '%s' "$_cust_lc" | grep -q 'trial'; then
    TYPE="TRIAL"
  elif [ "$_cust_lc" = "starter-license" ] || printf '%s' "$ID" | grep -q '^starter-'; then
    TYPE="STARTER"
  else
    TYPE="ENTERPRISE"
  fi

  # Features: null -> "-"; otherwise pass through trimmed (further parsing TBD
  # once a non-null sample exists).
  if [ -z "$FEATURES_RAW" ] || [ "$(printf '%s' "$FEATURES_RAW" | tr -d '[:space:]')" = "null" ]; then
    FEATURES="-"
  else
    FEATURES=$(printf '%s' "$FEATURES_RAW" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  fi

  LICENSES_PARSED=$(_ep "$LICENSES_PARSED" | jq -c \
    --arg s "$_lic_name" --arg c "$CUSTOMER" --arg i "$ID" --arg p "$PRODUCT" \
    --arg sd "$START_DATE" --arg ed "$END_DATE" --arg n "$NODES" \
    --arg f "$FEATURES" --arg t "$TYPE" \
    '. + [{secret: $s, customer: $c, id: $i, type: $t, product: $p,
           dateStart: $sd, dateEnd: $ed, nodes: $n, features: $f}]')
done

# Enrich each license with daysRemaining + per-license status, computed
# cluster-side via jq now/fromdateiso8601 (portable; tolerates the ".000Z"
# fractional-seconds suffix that fromdateiso8601 cannot parse directly).
LICENSES_PARSED=$(_ep "$LICENSES_PARSED" | jq -c '
  [ .[] | . + (
      (.dateEnd // "N/A") as $ed
      | if ($ed == "N/A" or $ed == "null" or $ed == "") then {daysRemaining: null, status: "UNKNOWN"}
        else
          (((($ed | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) - now) / 86400) | floor) as $d
          | {daysRemaining: $d, status: (if $d < 0 then "EXPIRED" else "VALID" end)}
        end
    ) ]
' 2>/dev/null || echo "$LICENSES_PARSED")

LICENSES_COUNT=$(_ep "$LICENSES_PARSED" | jq 'length // 0')

# Nearest upcoming expiry across all parseable licenses (quick-read top level).
NEAREST_EXPIRY=$(_ep "$LICENSES_PARSED" | jq -c '
  [ .[] | select(.daysRemaining != null) ] | sort_by(.daysRemaining) | first
  | if . == null then null else {secret: .secret, dateEnd: .dateEnd, daysRemaining: .daysRemaining} end
' 2>/dev/null || echo 'null')

### -------------------------
### License node reconciliation + consumption (#14)
### -------------------------
SECRETS_NODE_TOTAL=$(_ep "$LICENSES_PARSED" | jq '[.[] | (.nodes | if . == "unlimited" then 0 else (tonumber? // 0) end)] | add // 0')
HAS_UNLIMITED=$(_ep "$LICENSES_PARSED" | jq 'any(.nodes == "unlimited") // false')

# Paid (non-trial) entitlement (#38). A long-lived/perpetual TRIAL license must
# not inflate the headline node limit: summing trial + paid limits produces a
# figure the deployment is not actually entitled to. We track the paid total
# separately and flag when consumption only fits because of a trial license.
PAID_LICENSE_COUNT=$(_ep "$LICENSES_PARSED" | jq '[.[] | select(.type != "TRIAL")] | length')
PAID_NODE_TOTAL=$(_ep "$LICENSES_PARSED" | jq '[.[] | select(.type != "TRIAL") | (.nodes | if . == "unlimited" then 0 else (tonumber? // 0) end)] | add // 0')
PAID_HAS_UNLIMITED=$(_ep "$LICENSES_PARSED" | jq 'any(.type != "TRIAL" and .nodes == "unlimited") // false')
TRIAL_PRESENT=$(_ep "$LICENSES_PARSED" | jq 'any(.type == "TRIAL") // false')

REPORT_LICENSE=$($CLI -n "$NAMESPACE" get reports.reporting.kio.kasten.io -o json 2>/dev/null | jq '
  [.items[] | select(.results.licensing != null)] | sort_by(.metadata.creationTimestamp) | last | .results.licensing // {}
' 2>/dev/null || echo '{}')
REPORT_NODE_LIMIT=$(_ep "$REPORT_LICENSE" | jq -r '.nodeLimit // empty')
REPORT_NODE_COUNT=$(_ep "$REPORT_LICENSE" | jq '.nodeCount // 0')

if [ "${REPORT_NODE_COUNT:-0}" -gt 0 ] 2>/dev/null; then
  CLUSTER_NODE_COUNT="$REPORT_NODE_COUNT"
  NODE_COUNT_SOURCE="report"
else
  CLUSTER_NODE_COUNT=$($CLI get nodes --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
  NODE_COUNT_SOURCE="live"
fi
[ -z "$CLUSTER_NODE_COUNT" ] && CLUSTER_NODE_COUNT=0

# Node-count trustworthiness (P1 report-accuracy fix). The Report-CR source
# (REPORT_NODE_COUNT) is legitimate even without `list nodes` RBAC — K10
# itself computed it. Only the live `get nodes` fallback is compromised when
# that specific read was denied: in that case CLUSTER_NODE_COUNT is silently
# 0 not because the cluster has no nodes, but because RBAC hid them, and that
# must not be allowed to read as a clean "0 / limit OK" license verdict.
NODES_ASSESSED="true"
if [ "$NODE_COUNT_SOURCE" = "live" ]; then
  case ";${RBAC_MISSING};" in
    *";list nodes;"*) NODES_ASSESSED="false" ;;
  esac
fi

NODE_LIMIT_MISMATCH="false"
if [ -n "$REPORT_NODE_LIMIT" ] && [ "$REPORT_NODE_LIMIT" != "null" ] && [ "$HAS_UNLIMITED" = "false" ]; then
  [ "$REPORT_NODE_LIMIT" != "$SECRETS_NODE_TOTAL" ] && NODE_LIMIT_MISMATCH="true"
fi

if [ "$HAS_UNLIMITED" = "true" ]; then
  EFFECTIVE_LIMIT="unlimited"
elif [ -n "$REPORT_NODE_LIMIT" ] && [ "$REPORT_NODE_LIMIT" != "null" ]; then
  EFFECTIVE_LIMIT="$REPORT_NODE_LIMIT"
elif [ "${LICENSES_COUNT:-0}" -gt 0 ] 2>/dev/null; then
  EFFECTIVE_LIMIT="$SECRETS_NODE_TOTAL"
else
  EFFECTIVE_LIMIT="unlimited"
fi

CONSUMPTION_STATUS="OK"
if [ "$NODES_ASSESSED" = "false" ]; then
  # RBAC-denied `get nodes` fallback: 0 is not a real reading, it's a gap in
  # visibility. Reporting OK/EXCEEDED here would be a verdict on data we
  # never actually saw.
  CONSUMPTION_STATUS="NOT_ASSESSED"
elif [ "$EFFECTIVE_LIMIT" != "unlimited" ] && [ "$EFFECTIVE_LIMIT" != "0" ]; then
  [ "$CLUSTER_NODE_COUNT" -gt "$EFFECTIVE_LIMIT" ] 2>/dev/null && CONSUMPTION_STATUS="EXCEEDED"
fi

# Paid-entitlement view (#38): is consumption actually covered by paid licenses,
# or only by a trial? PAID_LIMIT is the entitlement excluding trial licenses.
if [ "$PAID_HAS_UNLIMITED" = "true" ]; then
  PAID_LIMIT="unlimited"
elif [ "${PAID_LICENSE_COUNT:-0}" -gt 0 ] 2>/dev/null; then
  PAID_LIMIT="$PAID_NODE_TOTAL"
else
  PAID_LIMIT="none"
fi

PAID_STATUS="OK"
TRIAL_INFLATING="false"
if [ "$PAID_HAS_UNLIMITED" != "true" ]; then
  if [ "$NODES_ASSESSED" = "false" ]; then
    # Same RBAC gap as CONSUMPTION_STATUS above: an unlimited paid license
    # still legitimately reads OK (any count fits), but "none"/"exceeds"
    # verdicts below would be built on a fabricated 0 — neutralise instead.
    PAID_STATUS="NOT_ASSESSED"
  elif [ "$PAID_LIMIT" = "none" ]; then
    # No paid license at all — any consumption relies on a trial license.
    PAID_STATUS="NO_PAID_LICENSE"
    [ "$TRIAL_PRESENT" = "true" ] && [ "${CLUSTER_NODE_COUNT:-0}" -gt 0 ] && TRIAL_INFLATING="true"
  elif [ "$PAID_LIMIT" != "0" ] && [ "${CLUSTER_NODE_COUNT:-0}" -gt "$PAID_LIMIT" ] 2>/dev/null; then
    PAID_STATUS="EXCEEDS_PAID"
    # Only flagged as "inflating" when a trial license is what keeps it green.
    [ "$TRIAL_PRESENT" = "true" ] && TRIAL_INFLATING="true"
  fi
fi

if [ "${LICENSE_SECRET_COUNT:-0}" -eq 0 ] && [ "${LICENSES_COUNT:-0}" -eq 0 ]; then
  LICENSE_STATUS="NOT_FOUND"
elif [ "${LICENSES_COUNT:-0}" -eq 0 ]; then
  LICENSE_STATUS="UNPARSEABLE"
else
  LICENSE_STATUS="PRESENT"
fi

# Single structured object — the source of truth for JSON + text + HTML.
# LICENSES_UNPARSEABLE / LICENSES_PARSED / NEAREST_EXPIRY are routed through
# temp files + --slurpfile instead of --argjson: on clusters with many license
# secrets these can grow past the command-line length limit (Windows
# CreateProcess ~32KB; ARG_MAX elsewhere), which silently triggers the
# fallback below and reports an empty/zero license block.
printf '%s' "${LICENSES_UNPARSEABLE:-[]}" > "$TEMP_DIR/lic_unparseable.json"
printf '%s' "${LICENSES_PARSED:-[]}" > "$TEMP_DIR/lic_parsed.json"
printf '%s' "${NEAREST_EXPIRY:-null}" > "$TEMP_DIR/lic_nearestexpiry.json"
LICENSE_JSON=$(jq -cn \
  --arg overall "$LICENSE_STATUS" \
  --argjson secretCount "${LICENSE_SECRET_COUNT:-0}" \
  --argjson parseableCount "${LICENSES_COUNT:-0}" \
  --slurpfile unparseable "$TEMP_DIR/lic_unparseable.json" \
  --slurpfile licenses "$TEMP_DIR/lic_parsed.json" \
  --argjson fromSecrets "${SECRETS_NODE_TOTAL:-0}" \
  --arg fromReportCR "${REPORT_NODE_LIMIT:-}" \
  --argjson mismatch "${NODE_LIMIT_MISMATCH:-false}" \
  --argjson hasUnlimited "${HAS_UNLIMITED:-false}" \
  --argjson current "${CLUSTER_NODE_COUNT:-0}" \
  --arg limit "$EFFECTIVE_LIMIT" \
  --arg consStatus "$CONSUMPTION_STATUS" \
  --arg paidLimit "$PAID_LIMIT" \
  --arg paidStatus "$PAID_STATUS" \
  --argjson paidHasUnlimited "${PAID_HAS_UNLIMITED:-false}" \
  --argjson trialPresent "${TRIAL_PRESENT:-false}" \
  --argjson trialInflating "${TRIAL_INFLATING:-false}" \
  --argjson nodesAssessed "${NODES_ASSESSED:-true}" \
  --slurpfile nearestExpiry "$TEMP_DIR/lic_nearestexpiry.json" \
  '( $unparseable[0] ) as $unparseable |
   ( $licenses[0] ) as $licenses |
   ( $nearestExpiry[0] ) as $nearestExpiry |
   {
    status: $overall,
    secretCount: $secretCount,
    parseableCount: $parseableCount,
    unparseable: $unparseable,
    licenses: $licenses,
    nodeLimitAggregate: {
      fromSecrets: $fromSecrets,
      fromPaidSecrets: ($paidLimit | tonumber? // $paidLimit),
      fromReportCR: (if $fromReportCR == "" then null else ($fromReportCR | tonumber? // $fromReportCR) end),
      mismatch: $mismatch,
      hasUnlimited: $hasUnlimited
    },
    nodeConsumption: {
      current: $current,
      limit: ($limit | tonumber? // $limit),
      status: $consStatus,
      assessed: $nodesAssessed,
      paidLimit: ($paidLimit | tonumber? // $paidLimit),
      paidStatus: $paidStatus,
      trialPresent: $trialPresent,
      trialInflating: $trialInflating
    },
    nearestExpiry: $nearestExpiry
  }' 2>/dev/null) || { _jq_fail "license"; LICENSE_JSON='{"status":"ERROR","secretCount":0,"parseableCount":0,"unparseable":[],"licenses":[]}'; }

debug "License: secrets=$LICENSE_SECRET_COUNT parseable=$LICENSES_COUNT status=$LICENSE_STATUS consumption=$CLUSTER_NODE_COUNT/$EFFECTIVE_LIMIT ($CONSUMPTION_STATUS) paid=$CLUSTER_NODE_COUNT/$PAID_LIMIT ($PAID_STATUS) trialInflating=$TRIAL_INFLATING mismatch=$NODE_LIMIT_MISMATCH"

### -------------------------
### Profiles
### -------------------------
progress "profiles"
PROFILES_JSON=$(safe_json "$(cat "$TEMP_DIR/profiles_raw.json" 2>/dev/null)")
PROFILE_COUNT=$(_ep "$PROFILES_JSON" | jq '.items | length // 0')
PROFILE_COUNT=$(safe_int "$PROFILE_COUNT")

# Detect immutability - search for protectionPeriod anywhere in spec
# Use recursive descent to find it regardless of exact path
PROTECTION_PERIOD_RAW=$(_ep "$PROFILES_JSON" | jq -r '
  [.items[]? | .. | .protectionPeriod? // empty | select(. != null and . != "")] | first // empty
')

if [ -n "$PROTECTION_PERIOD_RAW" ]; then
  IMMUTABILITY="true"
  # Extract hours from format like "168h0m0s" or "168h" or "14d"
  if _ep "$PROTECTION_PERIOD_RAW" | grep -q 'd'; then
    IMMUTABILITY_DAYS=$(_ep "$PROTECTION_PERIOD_RAW" | sed 's/d.*//' | grep -o '[0-9]*')
  elif _ep "$PROTECTION_PERIOD_RAW" | grep -q 'h'; then
    PROTECTION_HOURS=$(_ep "$PROTECTION_PERIOD_RAW" | sed 's/h.*//' | grep -o '[0-9]*')
    IMMUTABILITY_DAYS=$((PROTECTION_HOURS / 24))
  else
    IMMUTABILITY_DAYS=0
  fi
else
  IMMUTABILITY="false"
  IMMUTABILITY_DAYS=0
fi
[ -z "$IMMUTABILITY_DAYS" ] && IMMUTABILITY_DAYS=0

# Count profiles with protection period
IMMUTABLE_PROFILES=$(_ep "$PROFILES_JSON" | jq '
  [.items[]? | select(.. | .protectionPeriod? // empty | . != null and . != "")] | length // 0
')
[ -z "$IMMUTABLE_PROFILES" ] && IMMUTABLE_PROFILES=0

# Profile backend inventory (v2.2.0, #kasten-v9).
# Kasten 9.0 makes two backends far more prominent, and neither is described by
# a `protectionPeriod`:
#   * Veeam Vault (objectStoreType VeeamVaultAzure / VeeamVaultAWS) — the AWS
#     variant gained Registration authentication in 9.0.
#   * Veeam Backup & Replication repositories (locationType VBR) — as of 9.0 a
#     single VBR profile can receive BOTH Kubernetes metadata and snapshot data,
#     so VBR is now a complete export target rather than a data-only sidecar.
# `repoType` values such as LinuxHardened / ObjectLock carry the immutability
# guarantee on a VBR repository, which no `protectionPeriod` field reflects.
# Paths are resolved with a bounded deep scan because the exact nesting differs
# between the documented schema and what live clusters return.
PROFILE_BACKENDS=$(_ep "$PROFILES_JSON" | jq -c '
  def deep_first(f): [ .. | objects | (f // empty) | select(. != null and . != "") ] | first;
  [.items[]? | {
    name: .metadata.name,
    locationType: ((.spec.locationSpec | deep_first(.locationType?)) // .spec.locationSpec.type // null),
    storeType: (.spec | deep_first(.objectStoreType?)),
    repoType: (.spec | deep_first(.repoType?)),
    repoName: (.spec | deep_first(.repoName?)),
    protectionPeriod: (.spec | deep_first(.protectionPeriod?))
  }]
' 2>/dev/null || echo '[]')

VBR_PROFILE_COUNT=$(safe_int "$(_ep "$PROFILE_BACKENDS" | jq '
  [.[] | select((.locationType // "") == "VBR" or (.repoName // null) != null)] | length // 0')")
VEEAM_VAULT_PROFILE_COUNT=$(safe_int "$(_ep "$PROFILE_BACKENDS" | jq '
  [.[] | select((.storeType // "") | test("VeeamVault"; "i"))] | length // 0')")
# VBR repositories whose type conveys immutability (hardened repo / object lock)
VBR_HARDENED_COUNT=$(safe_int "$(_ep "$PROFILE_BACKENDS" | jq '
  [.[] | select((.repoType // "") | test("hardened|objectlock|immutab"; "i"))] | length // 0')")

debug "Profile backends: VBR=$VBR_PROFILE_COUNT (hardened: $VBR_HARDENED_COUNT), VeeamVault=$VEEAM_VAULT_PROFILE_COUNT"

# Location vs Infrastructure split (#profile-kind). PROFILE_COUNT stays the raw
# CR total for backward compatibility; the two sub-counts are what match the
# Kasten UI's separate Location / Infrastructure pages.
PROFILE_INFRA_COUNT=$(safe_int "$(_ep "$PROFILES_JSON" | jq "$JQ_PROFILE_LIB"'
  [.items[]? | select(profile_kind == "infrastructure")] | length // 0' 2>/dev/null || echo 0)")
PROFILE_UNDETERMINED_COUNT=$(safe_int "$(_ep "$PROFILES_JSON" | jq "$JQ_PROFILE_LIB"'
  [.items[]? | select(profile_kind == "undetermined")] | length // 0' 2>/dev/null || echo 0)")
PROFILE_LOCATION_COUNT=$((PROFILE_COUNT - PROFILE_INFRA_COUNT))
[ "$PROFILE_LOCATION_COUNT" -lt 0 ] 2>/dev/null && PROFILE_LOCATION_COUNT=0

debug "Profiles: $PROFILE_COUNT total = $PROFILE_LOCATION_COUNT location + $PROFILE_INFRA_COUNT infrastructure (undetermined: $PROFILE_UNDETERMINED_COUNT)"

# Immutability signal is satisfied by EITHER a protectionPeriod (object store /
# Veeam Vault) or a hardened VBR repository.
IMMUTABLE_PROFILES_TOTAL=$((IMMUTABLE_PROFILES + VBR_HARDENED_COUNT))
if [ "$IMMUTABLE_PROFILES_TOTAL" -gt 0 ] && [ "$IMMUTABILITY" != "true" ]; then
  IMMUTABILITY="true"
  debug "Immutability signal from hardened VBR repository (no protectionPeriod present)"
fi

debug "Profiles: $PROFILE_COUNT (Immutable: $IMMUTABLE_PROFILES, Days: $IMMUTABILITY_DAYS, Raw: $PROTECTION_PERIOD_RAW)"

# Profile validation status (NEW v1.9)
# Profiles in state Failed/Pending have credential or connectivity issues that
# silently break exports. We extract per-profile status to surface this early.
PROFILE_VALIDATION=$(_ep "$PROFILES_JSON" | jq -c '
  [.items[]? | {
    name: .metadata.name,
    state: (.status.validation // .status.state // "Unknown"),
    error: ( .status.error as $e
      # Profile.status.error is `array of string` in the served 9.0.x OpenAPI schema;
      # older releases wrote an object {message, cause}, and a bare string is
      # tolerated. Reading `.status.error.message` on an array or a string makes jq
      # fail, which dropped the WHOLE summary to [] and read 0 failed profiles.
      | ( if ($e | type) == "array" then
            ([$e[] | if type == "string" then .
                     elif type == "object" then ((.message // .cause // "") | tostring)
                     elif type == "null" then ""
                     else tostring end
              | select(length > 0)] | join("; "))
          elif ($e | type) == "object" then (($e.message // $e.cause // "") | tostring)
          elif ($e | type) == "string" then $e
          else "" end )
      | if . == "" then null else . end )
  }]
' 2>/dev/null || echo '[]')

PROFILE_FAILED_COUNT=$(safe_int "$(_ep "$PROFILE_VALIDATION" | jq '
  [.[] | select(.state == "Failed" or .state == "Failing")] | length // 0
')")

debug "Profile validation: $PROFILE_FAILED_COUNT failed/failing"

# v2.0 patch 5: detect profiles with skipTLSVerify=true (used in ransomware
# readiness scoring). K10 profile schema uses skipSSLVerify (legacy) or
# skipCertVerification (newer).
#
# v2.2.0 (#kasten-v9): replaced the fixed path list with a bounded deep scan.
# The previous version only looked under `locationSpec.objectStore` and
# `infrastoreBlobStore`, so a Veeam Backup & Replication profile — where the
# flag lives under `locationSpec.vbr.skipSSLVerify`, and which Kasten 9.0 turns
# into a first-class single-profile export target — always reported TLS
# verification as enabled. That handed a free 5/5 on the ransomware TLS pillar
# to clusters exporting to VBR over unverified TLS.
PROFILE_TLS_SKIPPED=$(_ep "$PROFILES_JSON" | jq -c '
  [.items[]? |
    . as $p |
    ( [ $p.spec | .. | objects
        | (.skipSSLVerify? // .skipCertVerification? // empty)
        | select(. == true) ] | length > 0
    ) as $skip |
    if $skip then {name: $p.metadata.name} else empty end
  ]
' 2>/dev/null || echo '[]')
if ! _ep "$PROFILE_TLS_SKIPPED" | jqe '.' >/dev/null 2>&1; then
  PROFILE_TLS_SKIPPED='[]'
fi
PROFILE_TLS_SKIPPED_COUNT=$(_ep "$PROFILE_TLS_SKIPPED" | jq 'length // 0')
[ -z "$PROFILE_TLS_SKIPPED_COUNT" ] && PROFILE_TLS_SKIPPED_COUNT=0

debug "Profiles with TLS verification skipped: $PROFILE_TLS_SKIPPED_COUNT"

### -------------------------
### Policies
### -------------------------
progress "policies"
# Sanitize: strip control chars and remove sensitive fields from export params
# kdlAppScoped: a policy that lives OUTSIDE the K10 namespace is an app-scoped
# policy. Kasten documents (docs.kasten.io, usage/app_scoped_policies) that such
# a policy protects ONLY the namespace it lives in, whatever its selector says:
# an empty selector is NOT a cluster-wide catch-all and a selector naming other
# namespaces credits none of them. Every selector consumer reads this marker
# (policy_target_ns, the catch-all counters, the VM coverage matcher), so the
# rule is stated once, here.
POLICIES_JSON=$(cat "$TEMP_DIR/policies_raw.json" 2>/dev/null | tr -d '\000-\011\013-\037' | jq -c --arg k10ns "$NAMESPACE" '
  .items |= (. // [] | map(
    (. + {kdlAppScoped: ((.metadata.namespace // $k10ns) != $k10ns)}) |
    .spec.actions |= (. // [] | map(
      if .exportParameters then
        .exportParameters |= (del(.receiveString) | del(.migrationToken))
      else . end
    ))
  ))
' 2>/dev/null || echo '{"items":[]}')

if ! _ep "$POLICIES_JSON" | jqe '.' >/dev/null 2>&1; then
  debug "Invalid policies JSON, using empty"
  POLICIES_JSON='{"items":[]}'
fi

POLICY_COUNT=$(_ep "$POLICIES_JSON" | jq '.items | length // 0')
POLICY_COUNT=$(safe_int "$POLICY_COUNT")

# Filter out system policies (DR and reporting) for app coverage analysis
# Be specific to avoid excluding user policies with "report" in name
SYSTEM_POLICY_PATTERNS="^k10-disaster-recovery-policy$|^k10-system-reports-policy$|^k10-system-reports$"
# #58: system only in the K10 namespace; a same-named policy elsewhere is an app policy.
APP_POLICIES_JSON="$(_ep "$POLICIES_JSON" | jq -c --arg patterns "$SYSTEM_POLICY_PATTERNS" --arg k10ns "$NAMESPACE" "$JQ_POLICY_KEY_LIB"'
  .items |= (. // [] | map(select(is_system_policy($k10ns; $patterns) | not)))
' 2>/dev/null || echo '{"items":[]}')"
APP_POLICY_COUNT=$(_ep "$APP_POLICIES_JSON" | jq '.items | length // 0')
[ -z "$APP_POLICY_COUNT" ] && APP_POLICY_COUNT=0
SYSTEM_POLICY_COUNT=$((POLICY_COUNT - APP_POLICY_COUNT))

debug "Policies detected: $POLICY_COUNT (App: $APP_POLICY_COUNT, System: $SYSTEM_POLICY_COUNT)"
debug "App policy names: $(_ep "$APP_POLICIES_JSON" | jq -r '[.items[]?.metadata.name] | join(", ")')"

# Count app policies targeting all namespaces (excluding system policies).
# Only BACKUP policies count as coverage: an import/restore-only catch-all
# (e.g. multi-cluster import policies, which have no selector) does not protect
# anything and must not be reported as covering all namespaces.
ALL_NS_POLICIES="$(_ep "$APP_POLICIES_JSON" | jq '[
  .items[]? |
  select(
    # Catch-all = a genuinely EMPTY selector (absent or {}), exactly the test
    # policy_target_ns applies. A non-empty selector carrying none of the known
    # forms (an unknown key from a newer Kasten) is "unrecognised", never a
    # catch-all: counting it here reads it as protecting everything.
    (
      .spec.selector == null or .spec.selector == {}
    )
    and ([.spec.actions[]?.action] | index("backup"))
    # An app-scoped policy (outside the K10 namespace) is never a catch-all.
    and (.kdlAppScoped != true)
    # #51: a PAUSED catch-all confers no protection. `!= true` (not `//`) so
    # `false` and absent both still count as active, only a confirmed pause
    # is excluded.
    and (.spec.paused != true)
  )
] | length // 0')"
[ -z "$ALL_NS_POLICIES" ] && ALL_NS_POLICIES=0

# Count policies with export action.
# v2.2.0 (#kasten-v9): `select(.spec.actions[]?.action == "export")` is a
# generator inside select, so it emitted the policy ONCE PER matching action.
# That was invisible while Kasten allowed a single export action per policy;
# with 9.0 additional export it inflated the count (a cluster with 3 exporting
# policies, two of them dual-export, reported 5). Counted via index() instead.
POLICIES_WITH_EXPORT=$(_ep "$POLICIES_JSON" | jq '[.items[]? | select([.spec.actions[]?.action] | index("export"))] | length // 0')
[ -z "$POLICIES_WITH_EXPORT" ] && POLICIES_WITH_EXPORT=0
# #51: the ransomware export pillar is about off-cluster copies being MADE.
# A paused policy makes none, so it earns no points. POLICIES_WITH_EXPORT stays
# the spec inventory count; only the pillar reads the active count. `!= true`
# (not `//`) so `false` and absent both count as active.
POLICIES_WITH_ACTIVE_EXPORT=$(_ep "$POLICIES_JSON" | jq '[.items[]? | select([.spec.actions[]?.action] | index("export")) | select(.spec.paused != true)] | length // 0')
[ -z "$POLICIES_WITH_ACTIVE_EXPORT" ] && POLICIES_WITH_ACTIVE_EXPORT=0

# Additional / dual export (Kasten 9.0 Technical Preview, #kasten-v9).
# A policy may now carry MORE THAN ONE export action, each with its own
# profile, frequency and retention, to replicate restore points to two
# location profiles. Everything downstream that used `first` on the export
# action list therefore reported only half the picture; these variables expose
# the full set. Kasten currently caps this at two export locations.
MULTI_EXPORT_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -c '
  [.items[]?
    | . as $p
    | ([.spec.actions[]? | select(.action == "export")]) as $exports
    | select(($exports | length) > 1)
    | {
        name: $p.metadata.name,
        exportCount: ($exports | length),
        profiles: [$exports[] | .exportParameters.profile.name // "unnamed"]
      }
  ]
' 2>/dev/null || echo '[]')
MULTI_EXPORT_COUNT=$(safe_int "$(_ep "$MULTI_EXPORT_POLICIES" | jq 'length // 0')")

# Policies whose two export actions point at the SAME profile: a copy-paste
# mistake that doubles export cost and RPO pressure without adding redundancy.
MULTI_EXPORT_SAME_PROFILE=$(_ep "$MULTI_EXPORT_POLICIES" | jq -c '
  [.[] | select((.profiles | unique | length) < (.profiles | length)) | .name]
' 2>/dev/null || echo '[]')
MULTI_EXPORT_SAME_PROFILE_COUNT=$(safe_int "$(_ep "$MULTI_EXPORT_SAME_PROFILE" | jq 'length // 0')")

debug "Multi-export policies: $MULTI_EXPORT_COUNT (same profile twice: $MULTI_EXPORT_SAME_PROFILE_COUNT)"

# Count policies using presets
POLICIES_WITH_PRESETS=$(_ep "$POLICIES_JSON" | jq '[.items[]? | select(.spec.presetRef != null)] | length // 0')
[ -z "$POLICIES_WITH_PRESETS" ] && POLICIES_WITH_PRESETS=0

# Import policies tracking (NEW v1.9)
# Import policies are used in multi-cluster setups (cluster B imports the
# catalog of cluster A). Tracking them separately makes multi-cluster
# import workflows visible — particularly relevant when MC_ROLE=secondary.
IMPORT_POLICY_COUNT=$(safe_int "$(_ep "$POLICIES_JSON" | jq '
  [.items[]? | select([.spec.actions[]?.action] | index("import"))] | length // 0
')")

IMPORT_POLICIES_JSON=$(_ep "$POLICIES_JSON" | jq -c '
  [.items[]? | select([.spec.actions[]?.action] | index("import")) | {
    name: .metadata.name,
    namespace: (.metadata.namespace // null),
    frequency: (.spec.frequency // "manual"),
    profile: (
      [.spec.actions[]? | select(.action == "import") | .importParameters.profile.name // empty] | first // ""
    )
  }]
' 2>/dev/null || echo '[]')

# List of app policies WITHOUT an export action (NEW v1.9)
# Distinct from POLICIES_WITH_EXPORT counter — exposes the names so users
# can immediately see which workloads are snapshot-only.
POLICIES_NO_EXPORT_LIST=$(_ep "$APP_POLICIES_JSON" | jq -c '
  [.items[]? | select((.spec.actions | map(.action) | contains(["export"])) | not) | .metadata.name]
' 2>/dev/null || echo '[]')

POLICIES_NO_EXPORT_COUNT=$(safe_int "$(_ep "$POLICIES_NO_EXPORT_LIST" | jq 'length // 0')")

debug "App policies targeting all namespaces: $ALL_NS_POLICIES"
debug "Policies with export: $POLICIES_WITH_EXPORT (no-export: $POLICIES_NO_EXPORT_COUNT)"
debug "Policies using presets: $POLICIES_WITH_PRESETS"
debug "Import policies: $IMPORT_POLICY_COUNT"

### -------------------------
### Policy paused/enabled state -- CRD schema probe (#51)
### -------------------------
# See paused_state() in JQ_SELECTOR_LIB for why this has to be a schema probe
# rather than an instance-level guess. policies.config.kio.kasten.io is a REAL
# CRD -- served by the v1alpha1.config.kio.kasten.io APIService, not the
# aggregated apiserver that serves restorepointcontents -- so `get crd` is a
# valid presence probe here, unlike restorepointcontents (see CLAUDE.md). Same
# pattern as VM_CRD_EXISTS further down (#virt-detect); kdl-rbac.yaml already
# grants get/list on customresourcedefinitions cluster-wide (Part A), so no
# RBAC change is needed.
#
# The assignment sits INSIDE the `if` condition on purpose: a bare
# `VAR=$(cmd)` whose command exits non-zero would otherwise be killed by
# `set -eu` before POLICY_PAUSED_SCHEMA_STATUS could be given its safe
# default -- an `if` condition is one of the recognised `set -e` exemptions
# (same reasoning as RBAC_MISSING and every other fallible call in this file).
POLICY_PAUSED_SCHEMA_STATUS="probe_refused"   # schema_confirmed | schema_absent | probe_refused
if POLICY_CRD_JSON=$($CLI get customresourcedefinitions.apiextensions.k8s.io policies.config.kio.kasten.io -o json 2>/dev/null); then
  if _ep "$POLICY_CRD_JSON" | jqe '.' >/dev/null 2>&1; then
    if _ep "$POLICY_CRD_JSON" | jqe '
      [.spec.versions[]?.schema.openAPIV3Schema.properties.spec.properties.paused]
      | any(. != null)
    ' >/dev/null 2>&1; then
      POLICY_PAUSED_SCHEMA_STATUS="schema_confirmed"
    else
      POLICY_PAUSED_SCHEMA_STATUS="schema_absent"
    fi
  fi
fi
debug "Policy paused/enabled schema probe: $POLICY_PAUSED_SCHEMA_STATUS"

### -------------------------
### k10-system-reports-policy state + ReportActions (NEW v1.9)
### -------------------------
# KDL silently depends on this policy for Export Storage / Dedup ratio
# (computed from Reports CR). We surface its state explicitly here so users
# know whether the policy exists, is enabled, and has run successfully.

REPORTS_POLICY_EXISTS="false"
REPORTS_POLICY_FREQUENCY="N/A"
REPORTS_POLICY_LAST_RUN_STATE="N/A"
REPORTS_POLICY_LAST_RUN_TS="N/A"

# Look up the policy from the already-loaded POLICIES_JSON (no extra call)
REPORTS_POLICY=$(_ep "$POLICIES_JSON" | jq -c --arg k10ns "$NAMESPACE" '
  [.items[]? | select(.metadata.name == "k10-system-reports-policy" and (.metadata.namespace // $k10ns) == $k10ns)] | first // null
' 2>/dev/null || echo 'null')

if [ "$REPORTS_POLICY" != "null" ] && [ -n "$REPORTS_POLICY" ]; then
  REPORTS_POLICY_EXISTS="true"
  REPORTS_POLICY_FREQUENCY=$(_ep "$REPORTS_POLICY" | jq -r '.spec.frequency // "manual"')
fi

# Read ReportActions from the parallel-fetched temp file
REPORT_ACTIONS_JSON=$(safe_json "$(cat "$TEMP_DIR/reportactions_raw.json" 2>/dev/null)")
REPORT_ACTIONS_COUNT=$(safe_int "$(_ep "$REPORT_ACTIONS_JSON" | jq '.items | length // 0')")

if [ "$REPORT_ACTIONS_COUNT" -gt 0 ]; then
  LAST_REPORT=$(_ep "$REPORT_ACTIONS_JSON" | jq -c '
    [.items[]?] | sort_by(.metadata.creationTimestamp) | last // null
  ' 2>/dev/null || echo 'null')
  if [ "$LAST_REPORT" != "null" ] && [ -n "$LAST_REPORT" ]; then
    REPORTS_POLICY_LAST_RUN_STATE=$(_ep "$LAST_REPORT" | jq -r '.status.state // "Unknown"')
    REPORTS_POLICY_LAST_RUN_TS=$(_ep "$LAST_REPORT" | jq -r '.metadata.creationTimestamp // "N/A"')
  fi
fi

debug "Reports policy: exists=$REPORTS_POLICY_EXISTS state=$REPORTS_POLICY_LAST_RUN_STATE last=$REPORTS_POLICY_LAST_RUN_TS"

### -------------------------
### Disaster Recovery (KDR)
### -------------------------
# Read the KDR policy from the already-fetched POLICIES_JSON instead of an extra
# `kubectl get policy` call (#13).
KDR_POLICY_JSON=$(_ep "$POLICIES_JSON" | jq -c --arg k10ns "$NAMESPACE" 'first(.items[]? | select(.metadata.name == "k10-disaster-recovery-policy" and (.metadata.namespace // $k10ns) == $k10ns)) // {}' 2>/dev/null || echo '{}')
[ -z "$KDR_POLICY_JSON" ] && KDR_POLICY_JSON='{}'
if _ep "$KDR_POLICY_JSON" | jqe '.metadata.name' >/dev/null 2>&1; then
  KDR_ENABLED=true
  KDR_FREQUENCY=$(_ep "$KDR_POLICY_JSON" | jq -r '.spec.frequency // "N/A"')
  # Resolve the DR location profile from whichever action carries it: modern DR
  # backs the catalog up via a backup action (backupParameters.profile), while
  # other shapes use an export action (exportParameters.profile). Scan all
  # actions and take the first profile found, so a configured DR isn't shown as
  # "N/A" just because the profile isn't under exportParameters.
  KDR_PROFILE=$(_ep "$KDR_POLICY_JSON" | jq -r '
    ( [ .spec.actions[]? | .exportParameters.profile.name | select(. != null and . != "") ] | first )
    // ( [ .spec.actions[]? | .backupParameters.profile.name | select(. != null and . != "") ] | first )
    // "N/A"')

  # Detect KDR mode (#53). Quick vs Legacy is decided by KDR_QUICK_MODE
  # (quickDisasterRecoveryEnabled in k10-config, hoisted above), NOT by
  # whether the policy happens to carry kdrSnapshotConfiguration -- Legacy DR
  # is the default, and a Quick DR policy with no catalog snapshot may carry
  # no kdrSnapshotConfiguration at all, so its mere absence proves nothing.
  #
  # Within Quick DR, the real field names are takeLocalCatalogSnapshot /
  # exportCatalogSnapshot -- `enabled` / `exportData.enabled` do not exist
  # under kdrSnapshotConfiguration (exportData.enabled exists, but on the
  # export ACTION's exportParameters, a different object entirely). Wrong
  # names plus `// false` used to turn "key absent" into a confident `false`
  # for every cluster, so almost every Quick DR cluster read as "No Catalog
  # Snapshot" regardless of its real configuration. Export REQUIRES local
  # (Kasten docs, operating/dr), so local must be tested before export, not
  # after. Any other shape present under kdrSnapshotConfiguration -- including
  # export=true without local=true, which is not a valid configuration -- is
  # reported as "not recognised" with its settings listed, rather than
  # guessed into one of the three real modes.
  KDR_CLASSIFICATION=$(_ep "$KDR_POLICY_JSON" | jq -c --arg quick "$KDR_QUICK_MODE" '
    .spec as $s |
    (if $quick == "false" then
      {mode: "Legacy DR (Full Catalog Exports)", local: false, export: false}
    elif $quick != "true" then
      {mode: "Not determined (Quick DR setting not readable)", local: null, export: null}
    else
      ($s.kdrSnapshotConfiguration // {}) as $c |
      ($c.takeLocalCatalogSnapshot == true) as $l |
      ($c.exportCatalogSnapshot == true) as $e |
      ([$c | keys[] | select(. != "takeLocalCatalogSnapshot" and . != "exportCatalogSnapshot")] | length) as $other |
      if $l and $e then
        {mode: "Quick DR (Exported Catalog Snapshot)", local: true, export: true}
      elif $l then
        {mode: "Quick DR (Local Catalog Snapshot)", local: true, export: false}
      elif ($e | not) and $other == 0 then
        {mode: "Quick DR (No Catalog Snapshot)", local: false, export: false}
      else
        {mode: ("Quick DR (catalog snapshot settings not recognised: "
                + ($c | to_entries | map(.key + "=" + (.value | tostring)) | join(", ")) + ")"),
         local: null, export: null}
      end
    end)
  ' 2>/dev/null || echo '{}')
  if ! _ep "$KDR_CLASSIFICATION" | jqe '.mode' >/dev/null 2>&1; then
    _jq_fail "Disaster Recovery mode classification"
    KDR_CLASSIFICATION='{"mode":"Not determined (Quick DR setting not readable)","local":null,"export":null}'
  fi

  KDR_MODE=$(_ep "$KDR_CLASSIFICATION" | jq -r '.mode')
  KDR_LOCAL_SNAPSHOT=$(_ep "$KDR_CLASSIFICATION" | jq -r '.local')
  KDR_EXPORT_CATALOG=$(_ep "$KDR_CLASSIFICATION" | jq -r '.export')

  # The KDR export target is not exposed inline as exportParameters.profile.name
  # (it is configured outside the policy, via the DR secret/config), so it reads
  # as "N/A" even for a healthy DR that does export. Make the N/A informative so
  # operators don't mistake it for a missing/broken value. Keyed on Quick DR as
  # a whole (any catalog-snapshot sub-mode), not on one specific mode string:
  # before the fix, misclassification meant every Quick DR cluster fell into
  # "No Catalog Snapshot", so keying on that one string happened to cover all
  # of them; keying on KDR_QUICK_MODE instead keeps that coverage now that the
  # sub-modes are told apart correctly.
  if [ "$KDR_PROFILE" = "N/A" ] && [ "$KDR_QUICK_MODE" = "true" ]; then
    KDR_PROFILE="N/A (export target set outside policy)"
  fi
else
  KDR_ENABLED=false
  KDR_MODE="Not Configured"
  KDR_FREQUENCY="N/A"
  KDR_PROFILE="N/A"
  # No DR policy exists, so there is nothing to have a catalog-snapshot
  # setting. "false" would assert a measurement of a policy that is not there;
  # these are three-state since #53, and the honest value is null. Not
  # rendered (the DR card is gated on .enabled), but the JSON is consumed
  # directly by kdl-diff.sh and by downstream readers.
  KDR_LOCAL_SNAPSHOT="null"
  KDR_EXPORT_CATALOG="null"
fi

debug "KDR enabled: $KDR_ENABLED, mode: $KDR_MODE, quickMode: $KDR_QUICK_MODE, local: $KDR_LOCAL_SNAPSHOT, export: $KDR_EXPORT_CATALOG"

### -------------------------
### Policy Last Run Status (NEW v1.5)
### -------------------------
# Use pre-fetched RunActions data
RUNACTIONS_JSON=$(safe_json "$(cat "$TEMP_DIR/runactions_raw.json" 2>/dev/null)")
# Sanitized copy on disk for jq --slurpfile: the action sets are cluster-wide
# (-A) and can be large; passing them via --argjson on the command line risks
# E2BIG (Argument list too long). --slurpfile reads from a file, no arg limit.
printf '%s' "$RUNACTIONS_JSON" > "$TEMP_DIR/runactions_clean.json"

# v2.7.0 (#54): BackupActions/ExportActions sanitised here (moved up from the
# "Backup/Export Actions" section below, #backupexport-early) because the
# scoped policyRunStats phase breakdown -- computed further down in THIS
# section -- needs them: it joins each in-window RunAction to the snapshot
# and export child actions that share its k10.kasten.io/policyName label and
# fall inside its [startTime,endTime] window. BACKUP_ACTIONS_JSON/
# EXPORT_ACTIONS_JSON stay set for the rest of the script (shell vars are not
# block-scoped); the original section below only reads them now.
BACKUP_ACTIONS_JSON=$(safe_json "$(cat "$TEMP_DIR/backupactions_raw.json" 2>/dev/null)")
EXPORT_ACTIONS_JSON=$(safe_json "$(cat "$TEMP_DIR/exportactions_raw.json" 2>/dev/null)")
printf '%s' "$BACKUP_ACTIONS_JSON" > "$TEMP_DIR/backupactions_clean.json"  # for jq --slurpfile (see runactions note)
printf '%s' "$EXPORT_ACTIONS_JSON" > "$TEMP_DIR/exportactions_clean.json"  # for jq --slurpfile (see runactions note)

# Build policy last run info
# v1.9: enriched with `error` field (deepest cause-chain message via the
# JQ_DEEPEST_MSG helper, only populated when state=Failed)
# v2.7.0 (#54): source is APP_POLICIES_JSON, not POLICIES_JSON -- this is the
# per-policy table policyRunStats renders, and it must use the same app-only
# scope policyAnalysis already states ("App policies only (system DR/reports
# policies excluded)"). k10-disaster-recovery-policy and
# k10-system-reports-policy have their own dedicated status elsewhere
# (KDR_STATUS / REPORTS_POLICY_LAST_RUN_STATE below), so nothing is lost.
POLICY_LAST_RUN=$(_ep "$APP_POLICIES_JSON" | jq -c --arg k10ns "$NAMESPACE" --slurpfile runsArr "$TEMP_DIR/runactions_clean.json" "$JQ_DEEPEST_MSG""$JQ_POLICY_KEY_LIB"'
  # v2.7.0 (#54): found via the runstats RFC3339Nano test fixture -- a raw
  # fromdateiso8601 on a timestamp with a non-zero fractional second throws,
  # which is uncaught here, so the WHOLE jq call fails and the shell-level
  # empty-array fallback silently emptied this ENTIRE table (not just one
  # policy row) whenever the latest run of ANY app policy had one. Same fix
  # as the rest of the file: strip the fraction before parsing.
  def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else . end;
  def ts_epoch: (try (ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch null);
  ($runsArr[0] // {"items":[]}) as $runs |
  [.items[]? | . as $policy | {
    name: .metadata.name,
    namespace: (.metadata.namespace // null),
    displayName: pdn($k10ns; .metadata.namespace; .metadata.name),
    lastRun: (
      ($runs.items // [])
      | map(select(run_of($policy)))
      | sort_by(.metadata.creationTimestamp)
      | last
      | if . then {
          timestamp: .metadata.creationTimestamp,
          state: (.status.state // "Unknown"),
          duration: (
            if .status.endTime and .status.startTime then
              ( ((.status.endTime | ts_epoch) as $e | (.status.startTime | ts_epoch) as $s |
                 if $e != null and $s != null then ($e - $s) else null end) )
            else null end
          ),
          error: (
            if (.status.state // "") == "Failed" then
              ((.status.error // {}) | deepest_msg)
            else null end
          )
        }
        else null
      end
    )
  }]
' 2>/dev/null || echo '[]')

# Validate result
if ! _ep "$POLICY_LAST_RUN" | jqe '.' >/dev/null 2>&1; then
  POLICY_LAST_RUN='[]'
fi

debug "Policy last run info collected (enriched with error messages)"

### -------------------------
### KDR effective-health verdict (#13)
### -------------------------
# Policy presence alone does not mean DR actually protects anything. Derive the
# verdict from the last KDR RunAction, instead of the bare KDR_ENABLED boolean
# (kept above for backward compat).
#   ENABLED                 enabled, last run Complete, success not stale
#   CONFIGURED_NOT_HEALTHY  enabled but last run Failed / never succeeded / stale
#   NOT_ENABLED             no KDR policy
#
# The DR verdict is NOT gated on the DR mode or on resolving an inline export
# profile. Unlike application policies, the KDR export target is configured
# outside the policy (DR secret/config), and the policy's OWN backup/export
# actions run and are graded below from RunAction history, regardless of
# catalog-snapshot mode. Reading .spec.actions[0].exportParameters.profile.name
# returns "N/A" for a perfectly healthy DR (see the N/A hint above instead).
#
# kdrSnapshotConfiguration and quickDisasterRecoveryEnabled (#53) answer a
# DIFFERENT question: whether and how the K10 CATALOG itself gets a
# continuity snapshot. That is orthogonal to whether the policy's actions
# succeed, so Legacy DR, every Quick DR catalog-snapshot mode (including "No
# Catalog Snapshot"), and even a "not determined" / "not recognised" mode are
# all compatible with a healthy DR verdict here. Gating completeness on those
# signals wrongly reported working clusters as CONFIGURED_INCOMPLETE, so an
# enabled DR whose last run succeeds is healthy.
if [ "$KDR_ENABLED" = true ]; then
  KDR_CONFIG_COMPLETE=true

  KDR_RUN_FACTS=$(_ep "$RUNACTIONS_JSON" | jq -c \
    --arg pol "k10-disaster-recovery-policy" \
    --arg k10ns "$NAMESPACE" \
    --argjson thr "$STALE_DAYS_THRESHOLD" "$JQ_POLICY_KEY_LIB"'
    # #58: the DR policy is the one in the K10 namespace.
    ([.items[]? | select(.spec.subject.name == $pol and ((run_pns // $k10ns) == $k10ns))]) as $r |
    ($r | sort_by(.metadata.creationTimestamp) | last) as $last |
    ($r | map(select((.status.state // "") == "Complete"))
       | sort_by(.metadata.creationTimestamp) | last) as $ok |
    {
      lastState: (if $last then ($last.status.state // "Unknown") else "None" end),
      hasSuccess: ($ok != null),
      lastSuccessTs: (if $ok then ($ok.metadata.creationTimestamp // "") else "" end),
      successStale: (
        if ($ok != null) and ($ok.metadata.creationTimestamp != null)
        then ((now - ($ok.metadata.creationTimestamp | fromdateiso8601)) > ($thr * 86400))
        else true end
      )
    }
  ' 2>/dev/null || echo '{}')
  [ -z "$KDR_RUN_FACTS" ] && KDR_RUN_FACTS='{}'

  KDR_LAST_RUN_STATE=$(_ep "$KDR_RUN_FACTS" | jq -r '.lastState // "None"')
  KDR_HAS_SUCCESS=$(_ep "$KDR_RUN_FACTS" | jq -r '.hasSuccess // false')
  # NB: do not use `.successStale // true` — jq's // treats a healthy `false`
  # as absent and flips it to true, wrongly marking every non-stale DR as stale.
  KDR_SUCCESS_STALE=$(_ep "$KDR_RUN_FACTS" | jq -r 'if .successStale == null then true else .successStale end')
  KDR_LAST_SUCCESS_TS=$(_ep "$KDR_RUN_FACTS" | jq -r '.lastSuccessTs // ""')

  if [ "$KDR_CONFIG_COMPLETE" != true ]; then
    KDR_STATUS="CONFIGURED_INCOMPLETE"
  elif [ "$KDR_LAST_RUN_STATE" = "Failed" ]; then
    KDR_STATUS="CONFIGURED_NOT_HEALTHY"
  elif [ "$KDR_HAS_SUCCESS" != "true" ]; then
    KDR_STATUS="CONFIGURED_NOT_HEALTHY"
  elif [ "$KDR_SUCCESS_STALE" = "true" ]; then
    KDR_STATUS="CONFIGURED_NOT_HEALTHY"
  else
    KDR_STATUS="ENABLED"
  fi
else
  KDR_STATUS="NOT_ENABLED"
  KDR_CONFIG_COMPLETE="false"
  KDR_LAST_RUN_STATE="None"
  KDR_HAS_SUCCESS="false"
  KDR_SUCCESS_STALE="true"
  KDR_LAST_SUCCESS_TS=""
fi

debug "KDR status: $KDR_STATUS (config_complete=$KDR_CONFIG_COMPLETE lastRun=$KDR_LAST_RUN_STATE hasSuccess=$KDR_HAS_SUCCESS successStale=$KDR_SUCCESS_STALE)"

### -------------------------
### Average Policy Run Duration (NEW v1.5)
### -------------------------
# Calculate average duration from completed RunActions (last 14 days)
FOURTEEN_DAYS_AGO=$(date -d '14 days ago' -Iseconds 2>/dev/null || date -v-14d -Iseconds 2>/dev/null || awk 'BEGIN {print strftime("%Y-%m-%dT%H:%M:%S%z", systime() - 14*86400)}' 2>/dev/null || echo "")

# v2.7.0 (#54, Part 1+2): this used to scan EVERY RunAction regardless of the
# owning policy, so k10-disaster-recovery-policy and k10-system-reports-policy
# runs sat in the same distribution as application backups -- on a real
# cluster this produced "Avg 2h 26m, Min 2s, Max 14h 1m over 70 runs" where
# Min was the reporting policy's 7s run and the actual 14h backup read as an
# outlier against a mean it helped drag down. Fixed by resolving each
# RunAction to its policy via .spec.subject.name and excluding names matching
# SYSTEM_POLICY_PATTERNS -- the exact predicate APP_POLICIES_JSON already
# applies, so this sample and policyAnalysis's cannot drift apart again.
# A null/missing subject.name cannot be classified either way and is never
# silently folded into the app sample: it is counted separately as
# unknownAttributionCount (never treated as "app").
#
# Same computation also produces the Part 2 phase breakdown: for each
# in-window, app-scoped, Complete RunAction, the snapshot and export phases
# are resolved by matching BackupAction/ExportAction objects that (a) carry
# the same k10.kasten.io/policyName label as the run's resolved policy and
# (b) have their own startTime/endTime fall inside the run's
# [startTime,endTime] window (the run's own total span already requires both
# to be present). This is a heuristic, not an owner-reference join -- Kasten
# does not expose one that KDL has found -- so it fails toward "unknown"
# (never toward a wrong number) whenever a child action's timestamps do not
# nest inside its run's window; document this if a real cluster ever shows
# child timestamps escaping their run's own span.
#
# "The export phase of a run" is the WALL-CLOCK ENVELOPE of that run's export
# action(s) (latest end minus earliest start), not their summed duration:
# Kasten 9.0 additional-export lets one policy run two exports, and if they
# run concurrently, summing would let the export phase read as longer than
# the run itself. Never `first` the export actions (may silently drop the
# second one) and never `// 0` an absent export into a fake zero-duration
# measurement (has-vs-truthiness, #54) -- absent (not_configured / unknown)
# and "measured, 0 seconds" are carried as distinct states throughout.
#
# Three-state export applicability, same shape as every other name-derived
# classification in this file: "not_configured" only when the CURRENT policy
# spec is readable and declares no export action (a normal, common case, not
# a defect); "unknown" when an export is declared (or the policy has since
# been deleted, so declaration cannot be confirmed) but no matching
# ExportAction survives in the window -- actions are evicted on a busy
# cluster, and that is unknown, never a silent zero; "measured" only when at
# least one matching action was actually found. The snapshot phase is
# two-state (measured/unknown): every RunAction implies an attempted backup,
# so there is no "not configured" case for it.
if [ -n "$FOURTEEN_DAYS_AGO" ]; then
  POLICY_RUN_PHASE_STATS=$(_ep "$APP_POLICIES_JSON" | jq -c \
    --slurpfile runsArr "$TEMP_DIR/runactions_clean.json" \
    --slurpfile backupArr "$TEMP_DIR/backupactions_clean.json" \
    --slurpfile exportArr "$TEMP_DIR/exportactions_clean.json" \
    --arg patterns "$SYSTEM_POLICY_PATTERNS" \
    --arg k10ns "$NAMESPACE" \
    --arg cutoff "$FOURTEEN_DAYS_AGO" "$JQ_POLICY_KEY_LIB"'
    def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else . end;
    def ts_epoch: (try (ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch null);

    # app/system/unknown ownership of a RunAction, by its subject.name string
    # -- deliberately independent of whether that policy object still
    # exists, matching how APP_POLICIES_JSON itself is filtered.
    # #58: a system policy is one in the K10 namespace -- a same-named policy
    # in an application namespace is an app policy.
    def run_owner_scope($name; $pns; $patterns):
      if $name == null then "unknown"
      elif (($name | test($patterns)) and (($pns // $k10ns) == $k10ns)) then "system"
      else "app"
      end;

    def duration_stats:
      . as $arr | ($arr | length) as $n |
      if $n == 0 then {count:0, avg:null, min:null, max:null}
      else {count:$n, avg: (($arr|add)/$n | floor), min:($arr|min), max:($arr|max)}
      end;

    # Stats over one phase (snapshot or export) across a set of already
    # per-run-resolved rows. $naState (e.g. "not_configured") is optional --
    # pass null to omit that key entirely (the snapshot phase has no such
    # state).
    def agg_phase($rows; $field; $stateField; $naState):
      ( [$rows[] | select(.[$stateField] == "measured") | .[$field]] ) as $m |
      {
        measuredCount: ($m | length),
        avg: (if ($m|length) == 0 then null else ($m|add)/($m|length) | floor end),
        min: (if ($m|length) == 0 then null else ($m|min) end),
        max: (if ($m|length) == 0 then null else ($m|max) end),
        unknownCount: ([$rows[] | select(.[$stateField] == "unknown")] | length)
      } + ( if $naState != null then
              { notConfiguredCount: ([$rows[] | select(.[$stateField] == $naState)] | length) }
            else {} end);

    ( $runsArr[0].items // [] ) as $allRuns |
    ( $backupArr[0].items // [] ) as $allBackups |
    ( $exportArr[0].items // [] ) as $allExports |

    # name -> "does this app policy declare an export action" (never `first`:
    # this only tests presence in the array, so a 2nd/3rd export action is
    # never at risk of being dropped by this lookup).
    ( [ .items[]? | { key: pol_key,
                      value: ( [ .spec.actions[]? | select(.action == "export") ] | length > 0 ) } ]
      | from_entries ) as $exportDeclaredByPolicy |
    ( [ .items[]? | {ns: (.metadata.namespace // null), name: .metadata.name} ] ) as $appPolicyNames |

    ( [
        $allRuns[]
        | select(.metadata.creationTimestamp >= $cutoff)
        | select(.status.state == "Complete")
        | select(.status.startTime and .status.endTime)
        | . as $run
        | ($run.spec.subject.name) as $pname
        | ($run | run_pns) as $pns
        | (run_owner_scope($pname; $pns; $patterns)) as $scope
        | {
            policyName: $pname,
            policyNs: $pns,
            scope: $scope,
            totalSeconds: ( ($run.status.endTime|ts_epoch) - ($run.status.startTime|ts_epoch) ),
            runStart: ($run.status.startTime | ts_epoch),
            runEnd:   ($run.status.endTime   | ts_epoch)
          }
      ] ) as $prepared |
    # A run whose own span could not be parsed (ts_epoch -> null on either
    # bound) cannot be measured at all; excluded here exactly as the old,
    # unscoped AVG_DURATION_STATS already required both timestamps present.
    ( [ $prepared[] | select(.totalSeconds != null and .runStart != null and .runEnd != null) ] ) as $usable |
    ( [ $usable[] | select(.scope == "system") ] | length ) as $systemExcluded |
    ( [ $usable[] | select(.scope == "unknown") ] | length ) as $unknownAttribution |
    ( [ $usable[] | select(.scope == "app") ] ) as $appRuns |

    ( [
        $appRuns[] | . as $r |
        ( [ $allBackups[]
            | select( lbl_pname == $r.policyName )
            | select( (lbl_pns == null) or ($r.policyNs == null) or (lbl_pns == $r.policyNs) )
            | select(.status.startTime and .status.endTime)
            | { s: (.status.startTime | ts_epoch), e: (.status.endTime | ts_epoch) }
            | select(.s != null and .e != null)
            | select(.s >= $r.runStart and .e <= $r.runEnd)
          ] ) as $snapMatches |
        ( [ $allExports[]
            | select( lbl_pname == $r.policyName )
            | select( (lbl_pns == null) or ($r.policyNs == null) or (lbl_pns == $r.policyNs) )
            | select(.status.startTime and .status.endTime)
            | { s: (.status.startTime | ts_epoch), e: (.status.endTime | ts_epoch) }
            | select(.s != null and .e != null)
            | select(.s >= $r.runStart and .e <= $r.runEnd)
          ] ) as $expMatches |
        # A policy object with no namespace (older fixtures) keys as "/name".
        ( if ($exportDeclaredByPolicy | has(pkey($r.policyNs; $r.policyName))) then pkey($r.policyNs; $r.policyName)
          else pkey(null; $r.policyName) end ) as $rkey |
        ( $exportDeclaredByPolicy | has($rkey) ) as $policyKnown |
        ( if $policyKnown then $exportDeclaredByPolicy[$rkey] else null end ) as $declaresExport |
        $r + {
          snapshotSeconds: ( if ($snapMatches|length) == 0 then null
                             else ( ([$snapMatches[].e] | max) - ([$snapMatches[].s] | min) )
                             end ),
          snapshotState: ( if ($snapMatches|length) == 0 then "unknown" else "measured" end ),
          exportSeconds: ( if ($expMatches|length) == 0 then null
                           else ( ([$expMatches[].e] | max) - ([$expMatches[].s] | min) )
                           end ),
          exportState: ( if ($expMatches|length) > 0 then "measured"
                         elif $declaresExport == false then "not_configured"
                         else "unknown"
                         end )
        }
      ] ) as $phased |

    {
      scope: "app-policies",
      window: "14 days",
      durationMethod: "envelope",
      systemExcludedCount: $systemExcluded,
      unknownAttributionCount: $unknownAttribution,
      scopedPolicyCount: ($appPolicyNames | length),
      overall: {
        total: ([$phased[].totalSeconds] | duration_stats),
        snapshot: (agg_phase($phased; "snapshotSeconds"; "snapshotState"; null)),
        export: (agg_phase($phased; "exportSeconds"; "exportState"; "not_configured"))
      },
      byPolicy: [
        $appPolicyNames[] as $pol |
        ( [$phased[] | select(.policyName == $pol.name and ((.policyNs == null) or ($pol.ns == null) or (.policyNs == $pol.ns)))] ) as $rows |
        {
          name: $pol.name,
          namespace: $pol.ns,
          displayName: pdn($k10ns; $pol.ns; $pol.name),
          runCount: ($rows | length),
          total: ([$rows[].totalSeconds] | duration_stats),
          snapshot: (agg_phase($rows; "snapshotSeconds"; "snapshotState"; null)),
          export: (agg_phase($rows; "exportSeconds"; "exportState"; "not_configured"))
        }
      ]
    }
  ' 2>/dev/null || echo '')
  if ! _ep "$POLICY_RUN_PHASE_STATS" | jqe '.' >/dev/null 2>&1; then
    _jq_fail "policyRunStats duration/phase breakdown"
    POLICY_RUN_PHASE_STATS=""
  fi
fi
if [ -z "${POLICY_RUN_PHASE_STATS:-}" ]; then
  POLICY_RUN_PHASE_STATS='{"scope":"app-policies","window":"14 days","durationMethod":"envelope","systemExcludedCount":0,"unknownAttributionCount":0,"scopedPolicyCount":0,"overall":{"total":{"count":0,"avg":null,"min":null,"max":null},"snapshot":{"measuredCount":0,"avg":null,"min":null,"max":null,"unknownCount":0},"export":{"measuredCount":0,"avg":null,"min":null,"max":null,"unknownCount":0,"notConfiguredCount":0}},"byPolicy":[]}'
fi
printf '%s' "$POLICY_RUN_PHASE_STATS" > "$TEMP_DIR/policyRunPhaseStats.json"

# Extract values with defaults -- same shell variable names as before v2.7.0,
# now sourced from the app-policy-scoped computation above so the JSON
# (averageDuration) and the terminal print exactly this value, not a
# recomputation of their own (#54 three-chains-must-agree).
AVG_DURATION=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.overall.total.avg // 0')
MIN_DURATION=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.overall.total.min // 0')
MAX_DURATION=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.overall.total.max // 0')
DURATION_SAMPLE_COUNT=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.overall.total.count // 0')
RUNSTATS_SYSTEM_EXCLUDED=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.systemExcludedCount // 0')
RUNSTATS_UNKNOWN_ATTRIBUTION=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.unknownAttributionCount // 0')
RUNSTATS_SCOPED_POLICY_COUNT=$(_ep "$POLICY_RUN_PHASE_STATS" | jq '.scopedPolicyCount // 0')

# Sanitize values
[ -z "$AVG_DURATION" ] && AVG_DURATION=0
[ -z "$MIN_DURATION" ] && MIN_DURATION=0
[ -z "$MAX_DURATION" ] && MAX_DURATION=0
[ -z "$DURATION_SAMPLE_COUNT" ] && DURATION_SAMPLE_COUNT=0
[ -z "$RUNSTATS_SYSTEM_EXCLUDED" ] && RUNSTATS_SYSTEM_EXCLUDED=0
[ -z "$RUNSTATS_UNKNOWN_ATTRIBUTION" ] && RUNSTATS_UNKNOWN_ATTRIBUTION=0
[ -z "$RUNSTATS_SCOPED_POLICY_COUNT" ] && RUNSTATS_SCOPED_POLICY_COUNT=0

debug "Average policy duration: ${AVG_DURATION}s (from $DURATION_SAMPLE_COUNT app-policy runs; excluded $RUNSTATS_SYSTEM_EXCLUDED system-policy runs, $RUNSTATS_UNKNOWN_ATTRIBUTION unresolved-owner runs)"

### -------------------------
### Effective RPO per policy (NEW v2.0 - patch 3/7) - A1
### -------------------------
# Computes the effective RPO of each policy by measuring intervals between
# CONSECUTIVE COMPLETED RunActions on the same 14-day window already used by
# average duration above. Skipped runs (Failed, Cancelled, Running) are
# excluded — what matters for RPO is the time between two SUCCESSFUL backups.
#
# Median (not mean) is the reported central tendency: it is robust to outlier
# runs (e.g. a single 12h backup after a maintenance window doesn't blow up
# the metric). Max is also exposed for SLA worst-case visibility.
#
# Drift detection: median > (theoretical frequency × 1.5). Threshold chosen
# empirically — 50% retard is a clear signal of scheduler/executor pressure
# without false-positive on natural jitter. Only flagged for policies with a
# K10 frequency alias (@hourly/@daily/@weekly/@monthly/@yearly); custom cron
# expressions and manual policies report stats without drift judgement.
#
# samples == intervals count == max(0, completedRuns - 1). 0 samples → all
# numeric fields null and drift null (cannot conclude).
#
# v2.7.0 (#54): source is APP_POLICIES_JSON, not POLICIES_JSON -- same app-only
# scope as POLICY_LAST_RUN above and policyAnalysis, so the report cannot again
# show two different definitions of "policy" in the same section.
if [ -n "$FOURTEEN_DAYS_AGO" ]; then
  EFFECTIVE_RPO=$(_ep "$APP_POLICIES_JSON" | jq -c --slurpfile runsArr "$TEMP_DIR/runactions_clean.json" --arg cutoff "$FOURTEEN_DAYS_AGO" --arg k10ns "$NAMESPACE" --arg schemaStatus "$POLICY_PAUSED_SCHEMA_STATUS" "$JQ_SELECTOR_LIB""$JQ_POLICY_KEY_LIB"'
    ($runsArr[0] // {"items":[]}) as $runs |
    # Map K10 frequency alias to theoretical interval in seconds.
    # 30-day month is the K10 documented convention for @monthly.
    def freq_secs(f):
      if f == "@hourly"  then 3600
      elif f == "@daily"   then 86400
      elif f == "@weekly"  then 604800
      elif f == "@monthly" then 2592000
      elif f == "@yearly"  then 31536000
      else null end;

    # Median of a number array (returns null on empty)
    def median:
      sort as $s | length as $n |
      if $n == 0 then null
      elif $n % 2 == 1 then $s[($n - 1) / 2]
      else (($s[$n/2 - 1] + $s[$n/2]) / 2)
      end;

    # v2.7.0 (#54): same RFC3339Nano defence as POLICY_LAST_RUN above -- a raw
    # fromdateiso8601 throws on a non-zero fractional second, which would
    # abort this whole jq call (empty-array fallback) rather than cost one
    # policy its interval sample. ts_epoch never throws; a run whose
    # timestamp still fails to parse is dropped from $ts (one fewer sample),
    # not allowed to turn the rest of the interval math into null/an error.
    def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else . end;
    def ts_epoch: (try (ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch null);

    [.items[]? | . as $policy |
      ($policy.spec.frequency // null) as $freq |
      freq_secs($freq) as $theoretical |
      (
        ($runs.items // [])
        | map(select(
            run_of($policy) and
            .status.state == "Complete" and
            .metadata.creationTimestamp >= $cutoff
          ))
        | sort_by(.metadata.creationTimestamp)
        | [.[] | .metadata.creationTimestamp | ts_epoch] | map(select(. != null))
      ) as $ts |
      (
        if ($ts | length) < 2 then []
        else [range(1; $ts | length) as $i | $ts[$i] - $ts[$i-1]]
        end
      ) as $intervals |
      {
        name: $policy.metadata.name,
        namespace: ($policy.metadata.namespace // null),
        displayName: pdn($k10ns; $policy.metadata.namespace; $policy.metadata.name),
        frequencyDeclared: $freq,
        frequencyTheoreticalSeconds: $theoretical,
        samples: ($intervals | length),
        median: ($intervals | median),
        max: (if ($intervals | length) == 0 then null else ($intervals | max) end),
        drift: (
          if $theoretical == null or ($intervals | length) < 2 then null
          else ($intervals | median) > ($theoretical * 1.5)
          end
        )
      # #51: "no recent completed runs" is a decision when the policy is
      # paused and (at best) a corroborating signal of trouble when it is
      # not -- opposite verdicts that used to render identically. Publishing
      # pausedState here, once, is what lets every renderer say which one it
      # is instead of guessing from the absence of runs alone.
      } + ($policy | paused_state($schemaStatus))
    ]
  ' 2>/dev/null || echo '[]')
else
  EFFECTIVE_RPO='[]'
fi

# Validate
if ! _ep "$EFFECTIVE_RPO" | jqe '.' >/dev/null 2>&1; then
  EFFECTIVE_RPO='[]'
fi

# Aggregate stats (used in human output + best practices)
RPO_TOTAL=$(_ep "$EFFECTIVE_RPO" | jq 'length // 0')
[ -z "$RPO_TOTAL" ] && RPO_TOTAL=0
RPO_WITH_FREQ=$(_ep "$EFFECTIVE_RPO" | jq '[.[] | select(.frequencyTheoreticalSeconds != null)] | length // 0')
[ -z "$RPO_WITH_FREQ" ] && RPO_WITH_FREQ=0
RPO_WITH_SAMPLES=$(_ep "$EFFECTIVE_RPO" | jq '[.[] | select(.samples > 0)] | length // 0')
[ -z "$RPO_WITH_SAMPLES" ] && RPO_WITH_SAMPLES=0
RPO_IN_DRIFT=$(_ep "$EFFECTIVE_RPO" | jq '[.[] | select(.drift == true)] | length // 0')
# #51: same field the terminal, JSON summary and HTML all read (see
# paused_state() in JQ_SELECTOR_LIB) -- so "0 samples" never has to be
# silently re-interpreted three different ways.
RPO_PAUSED_COUNT=$(safe_int "$(_ep "$EFFECTIVE_RPO" | jq '[.[] | select(.pausedState == "paused")] | length // 0')")
[ -z "$RPO_IN_DRIFT" ] && RPO_IN_DRIFT=0

debug "Effective RPO: $RPO_TOTAL policies analysed, $RPO_WITH_SAMPLES with samples, $RPO_IN_DRIFT in drift"

### -------------------------
### Unprotected Namespaces (NEW v1.5)
### -------------------------
# Use pre-fetched namespace data
ALL_NAMESPACES=$(cat "$TEMP_DIR/namespaces_raw.json" 2>/dev/null | jq -r '[.items[].metadata.name] // []' 2>/dev/null || echo '[]')

# Validate JSON
if ! _ep "$ALL_NAMESPACES" | jqe '.' >/dev/null 2>&1; then
  ALL_NAMESPACES='[]'
fi

### -------------------------
### Policy-level application exclusions (NotIn appNamespace) - NEW v2.1.1
### -------------------------
# K10 "By Name" application selection with a "!pattern" exception is stored as a
# matchExpressions entry (key=k10.kasten.io/appNamespace, operator=NotIn,
# values=[glob,...]). These are DISTINCT from the global Helm excludedApps
# (which make an application entirely unmanaged): a policy-level exclusion only
# means *that* policy skips the matching namespaces; another policy may still
# protect them. Resolve the glob patterns against the live namespace inventory
# and surface them per policy, kept separate from the Helm exclusions. Scope:
# APP_POLICIES_JSON only (system DR/reports policies excluded).
printf '%s' "${ALL_NAMESPACES:-[]}" > "$TEMP_DIR/pe_nslist.json"
POLICY_EXCLUSIONS_JSON=$(_ep "$APP_POLICIES_JSON" | jq -c --slurpfile nsList "$TEMP_DIR/pe_nslist.json" '
  ( $nsList[0] ) as $nsList |
  [ .items[]?
    # An app-scoped policy (outside the K10 namespace) protects only its own
    # namespace and cannot "deliberately exclude" any other one: its NotIn is
    # not a K10-wide exception (docs.kasten.io usage/app_scoped_policies).
    | select(.kdlAppScoped != true)
    | { policy: .metadata.name,
        namespace: (.metadata.namespace // null),
        patterns: [ .spec.selector.matchExpressions[]?
                    | select(.key == "k10.kasten.io/appNamespace" and .operator == "NotIn")
                    | .values[]? ] }
    | select((.patterns | length) > 0)
    | .patterns as $pats
    | . + { matchedNamespaces:
              [ $nsList[] | . as $ns
                | select( any($pats[]; . as $p
                    | $ns | test("^" + ($p | gsub("\\."; "\\\\.") | gsub("\\*"; ".*") | gsub("\\?"; ".")) + "$") ) ) ] }
  ]' 2>/dev/null) || { _jq_fail "policy exclusions"; POLICY_EXCLUSIONS_JSON='[]'; PEX_STATUS=NOT_ASSESSED; }
if ! _ep "$POLICY_EXCLUSIONS_JSON" | jqe '.' >/dev/null 2>&1; then
  POLICY_EXCLUSIONS_JSON='[]'
  PEX_STATUS=NOT_ASSESSED
fi
POLICY_EXCLUSIONS_COUNT=$(_ep "$POLICY_EXCLUSIONS_JSON" | jq 'length' 2>/dev/null || echo 0)
[ -z "$POLICY_EXCLUSIONS_COUNT" ] || [ "$POLICY_EXCLUSIONS_COUNT" = "null" ] && POLICY_EXCLUSIONS_COUNT=0
debug "Policy-level exclusions: $POLICY_EXCLUSIONS_COUNT policy(ies) with NotIn patterns"

# System namespaces to exclude from analysis (extended for OpenShift)
SYSTEM_NS_PATTERNS="kube-system|kube-public|kube-node-lease|openshift-|openshift$|default|kasten-io|calico-|tigera-|cattle-|fleet-|rancher-|ingress-|cert-manager|istio-|linkerd|gatekeeper-|falco|velero|longhorn-|rook-|portworx|metallb|nvidia-|gpu-operator|local-storage|assisted-installer|multicluster-|hive|rhacs-|stackrox|acs-|sso|keycloak|vault|external-secrets|argocd|gitops|tekton-|pipelines|cicd|monitoring|logging|tracing|jaeger|elastic|splunk|datadog|dynatrace|newrelic|prometheus|grafana|alertmanager|thanos"

# v2.0 (patch 1): enriched namespace inventory with labels.
# Reads the namespaces_raw.json already fetched in the parallel block — no
# extra kubectl call, no new RBAC. Produces [{name, labels, isSystem}] where
# isSystem is true when the namespace name matches SYSTEM_NS_PATTERNS.
# Consumed in JSON output under coverage.namespacesInventory. Foundation
# for B3 (policy empty-selector detection) and useful in its own right for
# debugging label-based policy selector mismatches.
ALL_NAMESPACES_LABELED=$(jq -c --arg patterns "$SYSTEM_NS_PATTERNS" '
  [(.items // [])[]? | {
    name: (.metadata.name // ""),
    labels: (.metadata.labels // {}),
    isSystem: ((.metadata.name // "") | test($patterns; "i"))
  }] // []
' "$TEMP_DIR/namespaces_raw.json" 2>/dev/null || echo '[]')

# Validate
if ! _ep "$ALL_NAMESPACES_LABELED" | jqe '.' >/dev/null 2>&1; then
  ALL_NAMESPACES_LABELED='[]'
fi

debug "Namespace inventory with labels: $(_ep "$ALL_NAMESPACES_LABELED" | jq 'length') namespaces ($(_ep "$ALL_NAMESPACES_LABELED" | jq '[.[]|select(.isSystem)]|length') system)"

debug "Analyzing namespace protection using APP policies only (excluding DR/report system policies)"
debug "App policies count for analysis: $APP_POLICY_COUNT"
debug "App policies JSON items count: $(_ep "$APP_POLICIES_JSON" | jq '.items | length')"

# Check if there's a catch-all policy in APP policies (not system policies)
# A catch-all is a policy with no selector or empty selector
HAS_CATCHALL_POLICY="false"
CATCHALL_POLICIES=""
HAS_COMPLEX_SELECTOR="false"
COMPLEX_SELECTOR_POLICIES=""

if [ "$APP_POLICY_COUNT" -gt 0 ]; then
  # Find catch-all policies (no selector)
  # A catch-all that confers protection must include a backup action. Import-
  # and restore-only catch-all policies are excluded so they do not mask genuine
  # coverage gaps (which made `unprotectedNamespaces` report 0 while the
  # per-namespace protection status showed namespaces never backed up).
  # #51: a PAUSED policy -- catch-all or not -- confers no protection. `!=
  # true` (never `//`) so only a CONFIRMED pause drops out; `false` and absent
  # both still count as active, exactly like before this field was read.
  CATCHALL_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -r '
    [.items[]? | select(
      (
        .spec.selector == null or
        .spec.selector == {}
      )
      and ([.spec.actions[]?.action] | index("backup"))
      and (.kdlAppScoped != true)
      and (.spec.paused != true)
    ) | .metadata.name] | join(", ")
  ')
  CATCHALL_COUNT=$(_ep "$APP_POLICIES_JSON" | jq '
    [.items[]? | select(
      (
        .spec.selector == null or
        .spec.selector == {}
      )
      and ([.spec.actions[]?.action] | index("backup"))
      and (.kdlAppScoped != true)
      and (.spec.paused != true)
    )] | length
  ')
  
  # Find policies with complex selectors (matchLabels that select target
  # NAMESPACES by label, and so must be resolved against the API server).
  #
  # v2.2.0 (#kasten-v9): VM-scoped policies are excluded here. On a Kasten 9.0
  # label-based VM policy, matchLabels filters *VirtualMachines*, not
  # namespaces — feeding those labels to `get namespaces -l ...` below either
  # resolves nothing or, worse, matches unrelated namespaces that happen to
  # carry the same label. VM label selectors are resolved in the
  # virtualization section instead, against the VM inventory.
  # #51: excludes confirmed-paused policies too -- a label selector on a
  # switched-off policy must not produce "cannot determine coverage" noise.
  COMPLEX_SELECTOR_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -r "$JQ_SELECTOR_LIB"'
    [.items[]? | select(
      .spec.selector != null and
      (.spec.selector.matchLabels != null and (.spec.selector.matchLabels | length) > 0) and
      (policy_scope == "namespace") and
      (.kdlAppScoped != true) and
      (.spec.paused != true)
    ) | .metadata.name] | join(", ")
  ' 2>/dev/null || echo "")
  COMPLEX_COUNT=$(_ep "$APP_POLICIES_JSON" | jq "$JQ_SELECTOR_LIB"'
    [.items[]? | select(
      .spec.selector != null and
      (.spec.selector.matchLabels != null and (.spec.selector.matchLabels | length) > 0) and
      (policy_scope == "namespace") and
      (.kdlAppScoped != true) and
      (.spec.paused != true)
    )] | length
  ' 2>/dev/null || echo "0")
  
  debug "Catch-all policies count: $CATCHALL_COUNT"
  debug "Catch-all policy names: $CATCHALL_POLICIES"
  debug "Complex selector policies count: $COMPLEX_COUNT"
  debug "Complex selector policy names: $COMPLEX_SELECTOR_POLICIES"
  
  if [ "$CATCHALL_COUNT" -gt 0 ] 2>/dev/null; then
    HAS_CATCHALL_POLICY="true"
  fi
  if [ "$COMPLEX_COUNT" -gt 0 ] 2>/dev/null; then
    HAS_COMPLEX_SELECTOR="true"
  fi
fi

debug "Has catch-all app policy: $HAS_CATCHALL_POLICY"
debug "Has complex selector: $HAS_COMPLEX_SELECTOR"

# Get namespaces explicitly targeted by app policies (matchNames or
# matchExpressions with namespace values).
#
# v2.2.0 (#kasten-v9): two changes, both required by Kasten 9.0 selectors.
#   1. `k10.kasten.io/virtualMachineNamespace` (new in 9.0) is now recognised
#      alongside `virtualMachineRef` — its values ARE namespaces. Without it,
#      every namespace protected by a label-based VM policy was reported as an
#      unprotected gap.
#   2. Selector values are glob-expanded against the real namespace inventory.
#      Kasten accepts `prod-*` in appNamespace, virtualMachineRef and
#      virtualMachineNamespace values (the 9.0 VM docs use exactly that form),
#      but the previous exact-match `index($ns)` downstream could never match a
#      pattern, so wildcard-protected namespaces read as gaps. Literal values
#      are still kept as-is so a reference to a non-existing namespace stays
#      visible to the policy-analysis section.
# Resolve, per app policy, the namespaces it effectively targets — evaluated
# against the LABELLED namespace inventory so label-based selectors resolve too.
#
# v2.2.0 (#kasten-v9): `k10.kasten.io/virtualMachineNamespace` (new in 9.0) is
# recognised alongside `virtualMachineRef` (its values ARE namespaces), and
# selector values are glob-expanded against the real inventory, since Kasten
# accepts `prod-*` in appNamespace / virtualMachineRef / virtualMachineNamespace.
#
# v2.2.0 (#selector-labels): this used to call `resolved_ns`, which reads
# selector VALUES only and so could not see a policy that selects namespaces by
# an arbitrary label — those policies resolved to zero protected namespaces and
# every namespace they protect was published as an unprotected gap. The kubectl
# `get namespaces -l ...` round-trip that partially compensated for matchLabels
# is gone with it: the labels are already in ALL_NAMESPACES_LABELED, so this is
# one fewer API call AND it now covers matchExpressions, not just matchLabels.
#
# Resolution is per policy, then unioned, so a NotIn exception on one policy
# cannot cancel another policy that genuinely does protect that namespace.
printf '%s' "${ALL_NAMESPACES_LABELED:-[]}" > "$TEMP_DIR/pn_allns.json"
# Two filters, both learned from a real 9.0.1 cluster where their absence
# produced a false all-clear (#protect-scope):
#
#   1. A policy must BACK UP to protect. An import/restore-only policy with an
#      empty selector (multi-cluster import policies look exactly like this)
#      went through the catch-all branch and marked every application namespace
#      protected. The cluster reported "All application namespaces are
#      protected" while its own evidence view showed 100 namespaces never
#      backed up. CATCHALL_POLICIES already required a backup action; this call
#      site did not.
#   2. Only NAMESPACE-scoped policies count here. A VM policy protects virtual
#      machines, not the namespace around them, and a 9.0 label-based VM policy
#      with `virtualMachineNamespace: *` legitimately resolves to every
#      namespace on the cluster — which read as cluster-wide namespace
#      protection and pushed the count above the number of namespaces that
#      exist. VM coverage has its own section, and a namespace whose VMs really
#      are backed up is rescued by the backup-evidence reconciliation rather
#      than by inference from a selector.
PROTECTED_NAMESPACES=$(_ep "$APP_POLICIES_JSON" | jq -c --slurpfile allNs "$TEMP_DIR/pn_allns.json" "$JQ_SELECTOR_LIB"'
  ( $allNs[0] // [] ) as $allNs |
  [ .items[]?
    | select([.spec.actions[]?.action] | index("backup"))
    | select(policy_scope == "namespace")
    # #51: a CONFIRMED-paused policy protects nothing. This is the core
    # coverage fix -- a namespace whose only policy is paused now has to fall
    # through to the evidence view (namespaceProtectionStatus /
    # backedUpDespiteSelector) to still read as protected, instead of being
    # assumed protected from the selector alone.
    | select(.spec.paused != true)
    | policy_target_ns($allNs).namespaces[]? ]
  | map(select(type == "string" and . != "")) | unique
' 2>/dev/null || echo '[]')

# Validate
if ! _ep "$PROTECTED_NAMESPACES" | jqe '.' >/dev/null 2>&1; then
  PROTECTED_NAMESPACES='[]'
fi

# Did every app policy selector actually resolve? A selector using an operator
# we do not implement, or an empty namespace inventory (RBAC denial), means the
# protection gap count is not knowable — it must be reported as NOT_ASSESSED
# rather than as a confident number derived from a selector we did not
# understand (#selector-labels).
PROTECTION_UNRESOLVED_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -c --slurpfile allNs "$TEMP_DIR/pn_allns.json" "$JQ_SELECTOR_LIB"'
  ( $allNs[0] // [] ) as $allNs |
  [ .items[]?
    | select([.spec.actions[]?.action] | index("backup"))
    | select(policy_scope == "namespace")
    # #51: a paused policy is excluded from coverage entirely (see
    # PROTECTED_NAMESPACES above), so an unresolvable selector on it must not
    # force the whole coverage verdict to NOT_ASSESSED -- it no longer matters.
    | select(.spec.paused != true)
    | select((policy_target_ns($allNs)).resolvable | not)
    | .metadata.name ]
' 2>/dev/null || echo '[]')
if ! _ep "$PROTECTION_UNRESOLVED_POLICIES" | jqe '.' >/dev/null 2>&1; then
  PROTECTION_UNRESOLVED_POLICIES='[]'
fi
PROTECTION_UNRESOLVED_COUNT=$(safe_int "$(_ep "$PROTECTION_UNRESOLVED_POLICIES" | jq 'length // 0')")

# Namespace patterns whose wildcard sits in a position Kasten does not document
# (#glob-shape). These make the policy's namespace set unknowable rather than
# wrong-in-a-known-direction, so they force PROTECTION_STATUS to NOT_ASSESSED via
# the resolvable flag above, and are reported so the policy can be fixed.
PROTECTION_NONSTANDARD_PATTERNS=$(_ep "$APP_POLICIES_JSON" | jq -c --slurpfile allNs "$TEMP_DIR/pn_allns.json" "$JQ_SELECTOR_LIB"'
  ( $allNs[0] // [] ) as $allNs |
  [ .items[]?
    | select([.spec.actions[]?.action] | index("backup"))
    # #51: same reasoning as PROTECTION_UNRESOLVED_POLICIES -- a paused
    # policy is out of the coverage computation, so its wildcard shape can no
    # longer force NOT_ASSESSED.
    | select(.spec.paused != true)
    | . as $p
    | (policy_target_ns($allNs)).nonStandardPatterns as $np
    | select(($np | length) > 0)
    | { policy: ($p.metadata.name // "unknown"), patterns: $np } ]
' 2>/dev/null || echo '[]')
if ! _ep "$PROTECTION_NONSTANDARD_PATTERNS" | jqe '.' >/dev/null 2>&1; then
  PROTECTION_NONSTANDARD_PATTERNS='[]'
fi
PROTECTION_NONSTANDARD_COUNT=$(safe_int "$(_ep "$PROTECTION_NONSTANDARD_PATTERNS" | jq 'length // 0')")
if [ "$PROTECTION_NONSTANDARD_COUNT" -gt 0 ] 2>/dev/null; then
  warn "$PROTECTION_NONSTANDARD_COUNT policy selector(s) put a wildcard where Kasten documents none:"
  # stderr: this is a warning, not report output (stdout carries the report only).
  _ep "$PROTECTION_NONSTANDARD_PATTERNS" | jq -r '.[] | "    - \(.policy): \(.patterns | join(", "))"' >&2 2>/dev/null
  warn "Kasten documents only \"*\" (all applications) and a trailing wildcard (prefix match)."
  warn "Namespace coverage for these policies is reported as NOT ASSESSED rather than guessed."
fi

NS_INVENTORY_COUNT=$(safe_int "$(_ep "${ALL_NAMESPACES_LABELED:-[]}" | jq 'length // 0')")
# An empty inventory only makes coverage unknowable when there were selectors to
# resolve against it. With no app policies at all the protected set is trivially
# empty and correctly so — flagging NOT_ASSESSED there would contradict the
# COMPLETE verdict the same run reports.
if [ "$PROTECTION_UNRESOLVED_COUNT" -gt 0 ] 2>/dev/null; then
  PROTECTION_STATUS="NOT_ASSESSED"
elif [ "$NS_INVENTORY_COUNT" -eq 0 ] 2>/dev/null && [ "${APP_POLICY_COUNT:-0}" -gt 0 ] 2>/dev/null; then
  PROTECTION_STATUS="NOT_ASSESSED"
else
  PROTECTION_STATUS="OK"
fi
debug "Protection resolution status: $PROTECTION_STATUS (unresolved policies: $PROTECTION_UNRESOLVED_COUNT, nonstandard patterns: $PROTECTION_NONSTANDARD_COUNT, ns inventory: $NS_INVENTORY_COUNT)"

PROTECTED_NS_COUNT=$(_ep "$PROTECTED_NAMESPACES" | jq 'length // 0')
[ -z "$PROTECTED_NS_COUNT" ] || [ "$PROTECTED_NS_COUNT" = "null" ] && PROTECTED_NS_COUNT=0
debug "Protected namespaces list ($PROTECTED_NS_COUNT): $PROTECTED_NAMESPACES"

# Get all non-system namespaces
APP_NAMESPACES=$(_ep "$ALL_NAMESPACES" | jq -c --arg patterns "$SYSTEM_NS_PATTERNS" '
  [.[]? | select(. | test($patterns; "i") | not)] // []
' 2>/dev/null || echo '[]')
APP_NS_COUNT=$(_ep "$APP_NAMESPACES" | jq 'length // 0')
[ -z "$APP_NS_COUNT" ] || [ "$APP_NS_COUNT" = "null" ] && APP_NS_COUNT=0
debug "Application namespaces (excluding system): $APP_NS_COUNT"
debug "Application namespaces: $APP_NAMESPACES"

# Calculate unprotected namespaces (only if no catch-all policy)
if [ "$HAS_CATCHALL_POLICY" = "true" ]; then
  UNPROTECTED_NS_JSON='[]'
  UNPROTECTED_COUNT=0
else
  printf '%s' "${PROTECTED_NAMESPACES:-[]}" > "$TEMP_DIR/unp_protected.json"
  UNPROTECTED_NS_JSON=$(_ep "$APP_NAMESPACES" | jq -c --slurpfile protected "$TEMP_DIR/unp_protected.json" '
    ( $protected[0] ) as $protected |
    [.[]? | select(. as $ns |
      (($protected // []) | index($ns) | not)
    )] // []
  ' 2>/dev/null) || { _jq_fail "unprotected namespaces"; UNPROTECTED_NS_JSON='[]'; UNP_STATUS=NOT_ASSESSED; PROTECTION_STATUS="NOT_ASSESSED"; }
  UNPROTECTED_COUNT=$(_ep "$UNPROTECTED_NS_JSON" | jq 'length // 0')
  [ -z "$UNPROTECTED_COUNT" ] && UNPROTECTED_COUNT=0
fi

debug "Unprotected namespaces: $UNPROTECTED_COUNT"
debug "Unprotected list: $UNPROTECTED_NS_JSON"

### -------------------------
### Policy Analysis: empty + redundant detection (NEW v2.0 - patch 4/7)
### -------------------------
# B2: detects pairs of policies that target overlapping namespaces with at
# least one shared action — flag for the operator to verify intent.
# B3: detects "empty" policies whose effective namespace set is 0 — either
# the selector matches nothing or matchNames points to namespaces that do
# not exist on the cluster.
#
# Both rely on resolving each policy's selector to a set of REAL namespace
# names by cross-referencing ALL_NAMESPACES_LABELED (from patch 1).
#
# Selector kinds handled:
#   - catchall (no selector / empty selector) -> all non-system NS
#   - matchNames -> direct list
#   - matchExpressions with appNamespace In -> values
#   - matchExpressions with label In -> resolved against namespace labels
#   - matchLabels -> intersection of NS matching ALL label key=value pairs
#   - matchExpressions with NotIn/Exists/etc -> marked unresolvable
#     (resolvable=false; isEmpty stays false to avoid false-positive)
#
# Scope: APP_POLICIES_JSON only (system DR/reports policies excluded). On
# clusters without ALL_NAMESPACES_LABELED data, the analysis runs but
# matchLabels resolution returns []; matchNames still flag empty correctly.

printf '%s' "${ALL_NAMESPACES_LABELED:-[]}" > "$TEMP_DIR/pa_nslabeled.json"
POLICY_ANALYSIS=$(_ep "$APP_POLICIES_JSON" | jq -c --arg k10ns "$NAMESPACE" --slurpfile nsLabeled "$TEMP_DIR/pa_nslabeled.json" --arg schemaStatus "$POLICY_PAUSED_SCHEMA_STATUS" "$JQ_SELECTOR_LIB""$JQ_POLICY_KEY_LIB"'
  # Resolve targeted namespaces for a single policy.
  # Returns {namespaces: [...], resolvable: bool, kind: "catchall"|"matchNames"|...}
  # v2.2.0 (#one-resolver): this used to be a second, independent selector
  # resolver that UNIONED matchExpressions where policy_target_ns intersects
  # them. The two disagreed inside the same report — coverage could call a
  # namespace unprotected while this section listed a policy as targeting it —
  # and, worse, the union made a policy that effectively protects NOTHING report
  # isEmpty:false, suppressing the B3 empty-policy warning. There is now one
  # resolver for "which namespaces does this policy cover".
  #
  # The value-level pass survives, deliberately: policy_target_ns iterates real
  # namespaces, so only dangling_ns_refs can see a reference to a namespace that
  # does not exist. Both are merged into `namespaces` so the callers below still
  # split them into existing / non-existing.
  def resolve_ns(policy; allNs):
    ([allNs[]? | .name // ""]) as $allNames |
    (policy | policy_target_ns(allNs)) as $t |
    # "<k10 namespace>-cluster" is the Kasten pseudo-application for the
    # cluster-scoped resources, not a namespace: never a dangling reference.
    ((policy | dangling_ns_refs($allNames)) | map(select(. != ($k10ns + "-cluster")))) as $dangling |
    { namespaces: (($t.namespaces + $dangling) | unique),
      resolvable: $t.resolvable,
      kind: $t.kind };

  ( $nsLabeled[0] ) as $nsLabeled |

  # Build list of existing namespace names for cross-reference
  ([$nsLabeled[]?.name]) as $existingNs |

  # Per-policy resolved view
  ([.items[]? | . as $p |
    resolve_ns($p; $nsLabeled) as $r |
    ([$r.namespaces[]? | select(. as $n | $existingNs | index($n))] | unique) as $existing |
    ([$r.namespaces[]? | select(. as $n | $existingNs | index($n) | not)] | unique) as $nonExisting |
    {
      name: $p.metadata.name,
      namespace: ($p.metadata.namespace // null),
      displayName: pdn($k10ns; $p.metadata.namespace; $p.metadata.name),
      actions: ([$p.spec.actions[]?.action] | unique),
      frequency: ($p.spec.frequency // null),
      # scope distinguishes namespace-scoped from VM-scoped policies (Kasten
      # 9.0 label-based VM policies, #kasten-v9). For a VM-scoped policy the
      # namespaces below are the CANDIDATE namespaces; spec.selector.matchLabels
      # further filters which VMs inside them are protected, so "not empty"
      # here means "the namespaces exist", not "at least one VM matches".
      scope: ($p | policy_scope),
      selectorKind: $r.kind,
      resolvable: $r.resolvable,
      targetedNamespaces: $r.namespaces,
      existingNamespaces: $existing,
      nonExistingReferences: $nonExisting,
      targetedCount: ($r.namespaces | length),
      effectiveCount: ($existing | length),
      isEmpty: ($r.resolvable and ($existing | length) == 0)
    } + ($p | paused_state($schemaStatus))
  ]) as $resolved |

  # Generate all pairs (i,j) with i<j, keep those with intersect NS and intersect actions
  ([range(0; ($resolved | length) - 1) as $i |
    range($i + 1; $resolved | length) as $j |
    $resolved[$i] as $p1 |
    $resolved[$j] as $p2 |
    ($p1.existingNamespaces | map(. as $n | select($p2.existingNamespaces | index($n)))) as $sharedNs |
    ($p1.actions | map(. as $a | select($p2.actions | index($a)))) as $sharedActions |
    # v2.2.0 (#kasten-v9): only compare policies of the same scope. A VM policy
    # and a namespace policy sharing a namespace are not redundant — they
    # protect different Kasten application types (appType=virtualMachine vs the
    # namespace app), so pairing them produced noise on every 9.0 cluster that
    # mixes VM and namespace protection.
    # #51: neither side of a redundant pair may be a CONFIRMED-paused policy.
    # An operator who parked one policy instead of deleting it does not need a
    # "these two overlap" finding against the one still running -- that trains
    # people to ignore the card. (A pair where BOTH sides are paused is
    # dropped too: neither is live, so there is no overlap to act on.)
    if ($sharedNs | length) > 0 and ($sharedActions | length) > 0
       and ($p1.scope == $p2.scope)
       and ($p1.pausedState != "paused") and ($p2.pausedState != "paused") then
      {
        policies: [$p1.name, $p2.name],
        # #58: same-named policies in two namespaces are different policies.
        policyNamespaces: [$p1.namespace, $p2.namespace],
        policyDisplayNames: [$p1.displayName, $p2.displayName],
        scope: $p1.scope,
        sharedNamespaces: $sharedNs,
        sharedActions: $sharedActions,
        sameFrequency: ($p1.frequency == $p2.frequency),
        involvesCatchall: ($p1.selectorKind == "catchall" or $p2.selectorKind == "catchall")
      }
    else empty end
  ]) as $pairs |

  # Output trimming (keeps the JSON lean — see issue on dev-2.0 payload bloat).
  # existingNamespaces is fully derivable (targeted minus nonExisting) and is not
  # consumed downstream, so it is dropped from the per-policy output. Counts and
  # nonExistingReferences are preserved. The pair computation above already used
  # the full $resolved, so trimming here is output-only.
  def trim_policy: del(.existingNamespaces);

  # Catch-all pairs overlap every namespace by design and are not rendered; drop
  # their (large, repeated) sharedNamespaces list but keep a count. Genuine pairs
  # keep the list (it is small and shown in the report).
  ($pairs | map(
    . + {sharedNamespaceCount: (.sharedNamespaces | length)}
    | if .involvesCatchall then del(.sharedNamespaces) else . end
  )) as $pairsOut |

  {
    resolved: [$resolved[] | trim_policy],
    empty: [$resolved[] | select(.isEmpty) | trim_policy],
    unresolvable: [$resolved[] | select(.resolvable | not) | trim_policy],
    withNonExistingNs: [$resolved[] | select(.nonExistingReferences | length > 0) | trim_policy],
    redundantPairs: $pairsOut,
    summary: {
      totalPolicies: ($resolved | length),
      emptyCount: ([$resolved[] | select(.isEmpty)] | length),
      unresolvableCount: ([$resolved[] | select(.resolvable | not)] | length),
      withNonExistingNsCount: ([$resolved[] | select(.nonExistingReferences | length > 0)] | length),
      redundantPairCount: ($pairs | length),
      redundantPairsGenuine: ([$pairs[] | select(.involvesCatchall | not)] | length),
      redundantPairsWithCatchall: ([$pairs[] | select(.involvesCatchall)] | length),
      # #51: published so the terminal, HTML and any future caller all read
      # the SAME count rather than each re-deriving it from .resolved.
      pausedCount: ([$resolved[] | select(.pausedState == "paused")] | length),
      enabledCount: ([$resolved[] | select(.pausedState == "enabled")] | length),
      pausedStateUnknownCount: ([$resolved[] | select(.pausedState == "unknown")] | length),
      pausedSchemaStatus: $schemaStatus
    }
  }
' 2>/dev/null) || { _jq_fail "policy analysis"; POLICY_ANALYSIS='{"resolved":[],"empty":[],"unresolvable":[],"withNonExistingNs":[],"redundantPairs":[],"summary":{"totalPolicies":0,"emptyCount":0,"unresolvableCount":0,"withNonExistingNsCount":0,"redundantPairCount":0,"redundantPairsGenuine":0,"redundantPairsWithCatchall":0,"pausedCount":0,"enabledCount":0,"pausedStateUnknownCount":0,"pausedSchemaStatus":"probe_refused"}}'; PA_STATUS=NOT_ASSESSED; }

# Validate
if ! _ep "$POLICY_ANALYSIS" | jqe '.summary' >/dev/null 2>&1; then
  PA_STATUS=NOT_ASSESSED
  POLICY_ANALYSIS='{"resolved":[],"empty":[],"unresolvable":[],"withNonExistingNs":[],"redundantPairs":[],"summary":{"totalPolicies":0,"emptyCount":0,"unresolvableCount":0,"withNonExistingNsCount":0,"redundantPairCount":0,"redundantPairsGenuine":0,"redundantPairsWithCatchall":0,"pausedCount":0,"enabledCount":0,"pausedStateUnknownCount":0,"pausedSchemaStatus":"probe_refused"}}'
fi

# Extract summary stats for human output
POLICY_EMPTY_COUNT=$(_ep "$POLICY_ANALYSIS" | jq '.summary.emptyCount // 0')
POLICY_UNRESOLVABLE_COUNT=$(_ep "$POLICY_ANALYSIS" | jq '.summary.unresolvableCount // 0')
POLICY_NONEXISTING_COUNT=$(_ep "$POLICY_ANALYSIS" | jq '.summary.withNonExistingNsCount // 0')
POLICY_REDUNDANT_GENUINE=$(_ep "$POLICY_ANALYSIS" | jq '.summary.redundantPairsGenuine // 0')
POLICY_REDUNDANT_CATCHALL=$(_ep "$POLICY_ANALYSIS" | jq '.summary.redundantPairsWithCatchall // 0')
# #51: same counter the JSON and HTML read -- see policyAnalysis.summary.
POLICY_PAUSED_COUNT=$(safe_int "$(_ep "$POLICY_ANALYSIS" | jq '.summary.pausedCount // 0')")
POLICY_PAUSED_UNKNOWN_COUNT=$(safe_int "$(_ep "$POLICY_ANALYSIS" | jq '.summary.pausedStateUnknownCount // 0')")
debug "Policy paused state: paused=$POLICY_PAUSED_COUNT unknown=$POLICY_PAUSED_UNKNOWN_COUNT (schema: $POLICY_PAUSED_SCHEMA_STATUS)"
[ -z "$POLICY_EMPTY_COUNT" ] && POLICY_EMPTY_COUNT=0
[ -z "$POLICY_UNRESOLVABLE_COUNT" ] && POLICY_UNRESOLVABLE_COUNT=0
[ -z "$POLICY_NONEXISTING_COUNT" ] && POLICY_NONEXISTING_COUNT=0
[ -z "$POLICY_REDUNDANT_GENUINE" ] && POLICY_REDUNDANT_GENUINE=0
[ -z "$POLICY_REDUNDANT_CATCHALL" ] && POLICY_REDUNDANT_CATCHALL=0

debug "Policy analysis: empty=$POLICY_EMPTY_COUNT unresolvable=$POLICY_UNRESOLVABLE_COUNT nonExistingRef=$POLICY_NONEXISTING_COUNT redundant(genuine)=$POLICY_REDUNDANT_GENUINE redundant(catchall)=$POLICY_REDUNDANT_CATCHALL"

### -------------------------
### Restore Actions History (NEW v1.5)
### -------------------------
RESTORE_ACTIONS_JSON=$(safe_json "$(cat "$TEMP_DIR/restoreactions_raw.json" 2>/dev/null)")
printf '%s' "$RESTORE_ACTIONS_JSON" > "$TEMP_DIR/restoreactions_clean.json"  # for jq --slurpfile (see runactions note)

RESTORE_ACTIONS_TOTAL=$(safe_int "$(_ep "$RESTORE_ACTIONS_JSON" | jq '.items | length // 0')")
RESTORE_ACTIONS_COMPLETED=$(safe_int "$(_ep "$RESTORE_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Complete")] | length // 0')")
RESTORE_ACTIONS_FAILED=$(safe_int "$(_ep "$RESTORE_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Failed")] | length // 0')")
RESTORE_ACTIONS_RUNNING=$(safe_int "$(_ep "$RESTORE_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Running")] | length // 0')")
# Remaining states (Pending/Cancelled/Skipped/empty) so the buckets reconcile
# with total: completed + failed + running + other == total.
RESTORE_ACTIONS_OTHER=$((RESTORE_ACTIONS_TOTAL - RESTORE_ACTIONS_COMPLETED - RESTORE_ACTIONS_FAILED - RESTORE_ACTIONS_RUNNING))
[ "$RESTORE_ACTIONS_OTHER" -lt 0 ] 2>/dev/null && RESTORE_ACTIONS_OTHER=0

# Get last 5 restore actions summary
RESTORE_ACTIONS_RECENT=$(_ep "$RESTORE_ACTIONS_JSON" | jq -c '
  [(.items // []) | sort_by(.metadata.creationTimestamp) | reverse | .[:5][]? | {
    name: .metadata.name,
    timestamp: .metadata.creationTimestamp,
    state: (.status.state // "Unknown"),
    # Same resolution chain as Failed Actions Top 5 so a given restore action
    # reports the same namespace in both sections (was subject.namespace only,
    # which yielded "N/A" while Top 5 resolved a real namespace).
    targetNamespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .spec.subject.namespace // .metadata.namespace // "N/A")
  }] // []
' 2>/dev/null || echo '[]')

debug "Restore actions: $RESTORE_ACTIONS_TOTAL (Completed: $RESTORE_ACTIONS_COMPLETED, Failed: $RESTORE_ACTIONS_FAILED)"

### -------------------------
### K10 Resource Limits (NEW v1.5)
### -------------------------
# Reuse shared pod/deploy data (no extra kubectl calls)
K10_PODS_TOTAL=$(safe_int "$(jq '.items | length' "$TEMP_DIR/pods.json" 2>/dev/null)")

debug "K10 pods count: $K10_PODS_TOTAL"

K10_CONTAINERS_TOTAL=$(safe_int "$(jq '[.items[]? | .spec.containers[]?] | length // 0' "$TEMP_DIR/pods.json" 2>/dev/null)")

debug "K10 containers count: $K10_CONTAINERS_TOTAL"

K10_CONTAINERS_WITH_LIMITS=$(safe_int "$(jq '
  [.items[]? | .spec.containers[]? | 
    select(.resources.limits != null and .resources.limits != {} and 
           (.resources.limits.cpu != null or .resources.limits.memory != null))
  ] | length // 0
' "$TEMP_DIR/pods.json" 2>/dev/null)")

K10_CONTAINERS_WITHOUT_LIMITS=$((K10_CONTAINERS_TOTAL - K10_CONTAINERS_WITH_LIMITS))
[ "$K10_CONTAINERS_WITHOUT_LIMITS" -lt 0 ] && K10_CONTAINERS_WITHOUT_LIMITS=0

debug "K10 containers with limits: $K10_CONTAINERS_WITH_LIMITS, without: $K10_CONTAINERS_WITHOUT_LIMITS"

# Build detailed summary for display
K10_RESOURCES_SUMMARY=$(jq -c '
  {
    pods: [.items[]? | {
      name: .metadata.name,
      component: (.metadata.labels.component // .metadata.labels."app.kubernetes.io/component" // .metadata.labels.app // "unknown"),
      status: .status.phase,
      containers: [.spec.containers[]? | {
        name: .name,
        requests_cpu: (.resources.requests.cpu // "not set"),
        requests_mem: (.resources.requests.memory // "not set"),
        limits_cpu: (.resources.limits.cpu // "not set"),
        limits_mem: (.resources.limits.memory // "not set")
      }]
    }]
  }
' "$TEMP_DIR/pods.json" 2>/dev/null || echo '{"pods":[]}')

debug "K10 summary built successfully"

# Reuse shared deployment data
K10_DEPLOYMENTS_SUMMARY=$(jq -c '
  {
    total: (.items | length),
    deployments: [.items[]? | {
      name: .metadata.name,
      replicas: (.spec.replicas // 1),
      ready: (.status.readyReplicas // 0),
      available: (.status.availableReplicas // 0)
    }] | sort_by(.name)
  }
' "$TEMP_DIR/deploys.json" 2>/dev/null || echo '{"total":0,"deployments":[]}')

K10_DEPLOYMENTS_TOTAL=$(safe_int "$(echo "$K10_DEPLOYMENTS_SUMMARY" | jq '.total // 0' 2>/dev/null)")
K10_MULTI_REPLICA=$(safe_int "$(echo "$K10_DEPLOYMENTS_SUMMARY" | jq '[.deployments[]? | select(.replicas > 1)] | length // 0' 2>/dev/null)")

debug "K10 deployments: $K10_DEPLOYMENTS_TOTAL (multi-replica: $K10_MULTI_REPLICA)"

### -------------------------
### Catalog Size (NEW v1.5) + Free Space (NEW v1.6)
### -------------------------
# Try multiple methods to find catalog PVC
CATALOG_PVC=$($CLI -n "$NAMESPACE" get pvc -l component=catalog -o json 2>/dev/null || echo '{"items":[]}')
if [ "$(_ep "$CATALOG_PVC" | jq '.items | length')" -eq 0 ]; then
  # Try by name pattern
  CATALOG_PVC=$($CLI -n "$NAMESPACE" get pvc -o json 2>/dev/null | jq '{items: [.items[]? | select(.metadata.name | test("catalog"; "i"))]}' 2>/dev/null || echo '{"items":[]}')
fi
CATALOG_SIZE=$(_ep "$CATALOG_PVC" | jq -r '.items[0].status.capacity.storage // .items[0].spec.resources.requests.storage // "N/A"')
CATALOG_PVC_NAME=$(_ep "$CATALOG_PVC" | jq -r '.items[0].metadata.name // "N/A"')

# Get catalog free space percentage by exec-ing into catalog pod (NEW v1.6)
CATALOG_FREE_PERCENT="N/A"
CATALOG_USED_PERCENT="N/A"
CATALOG_POD=""

# Find catalog pod (try multiple selectors)
# NOTE: The `|| echo ""` is critical — on bash-as-sh with `set -e`,
# a simple assignment `var=$(cmd 2>/dev/null)` triggers errexit when
# cmd exits non-zero. kubectl with `-o jsonpath='{.items[0]...}'` exits
# non-zero when the selector returns zero items (array index out of
# range error). Without this guard, the script silently exits whenever
# the `component=catalog` label doesn't match any pod (label scheme
# varies across K10 chart versions and deployment methods), never
# reaching the fallback or any subsequent section.
CATALOG_POD=$($CLI -n "$NAMESPACE" get pods -l component=catalog -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -z "$CATALOG_POD" ]; then
  CATALOG_POD=$($CLI -n "$NAMESPACE" get pods -o json 2>/dev/null | jq -r '[.items[]? | select(.metadata.name | test("catalog"; "i")) | .metadata.name][0] // empty' 2>/dev/null)
fi

if [ -n "$CATALOG_POD" ]; then
  # Exec into catalog pod and get disk usage for /kasten-io (or /mnt/data common mount points)
  # Try common mount points for catalog data
  DF_OUTPUT=$($CLI -n "$NAMESPACE" exec "$CATALOG_POD" -- df -h 2>/dev/null | grep -E '/kasten|/mnt|/data|/var/lib' | head -1)
  
  if [ -n "$DF_OUTPUT" ]; then
    # Parse df output: Filesystem Size Used Avail Use% Mounted
    CATALOG_USED_PERCENT=$(_ep "$DF_OUTPUT" | awk '{gsub(/%/,"",$5); print $5}')
    if [ -n "$CATALOG_USED_PERCENT" ] && [ "$CATALOG_USED_PERCENT" -eq "$CATALOG_USED_PERCENT" ] 2>/dev/null; then
      CATALOG_FREE_PERCENT=$((100 - CATALOG_USED_PERCENT))
    else
      CATALOG_USED_PERCENT="N/A"
      CATALOG_FREE_PERCENT="N/A"
    fi
  fi
fi

debug "Catalog PVC: $CATALOG_PVC_NAME, Size: $CATALOG_SIZE, Free: ${CATALOG_FREE_PERCENT}%, Used: ${CATALOG_USED_PERCENT}%"

### -------------------------
### Orphaned RestorePoints (NEW v1.5)
### -------------------------
RESTORE_POINTS_JSON=$(safe_json "$(cat "$TEMP_DIR/restorepoints_raw.json" 2>/dev/null)")

RESTORE_POINTS_COUNT=$(safe_int "$(_ep "$RESTORE_POINTS_JSON" | jq '.items | length // 0')")

# Policy identities for comparison (#58): [{ns,name}], never bare names. Two
# namespaces may each hold a policy of the same name, and a RestorePoint says
# which one it belongs to through k10.kasten.io/policyNamespace.
POLICY_NAMES=$(_ep "$POLICIES_JSON" | jq -c '[.items[]? | {ns: (.metadata.namespace // ""), name: .metadata.name}] // []' 2>/dev/null || echo '[]')
if ! _ep "$POLICY_NAMES" | jqe '.' >/dev/null 2>&1; then
  POLICY_NAMES='[]'
fi

# Imported RestorePoints are this cluster's view of another cluster's exports:
# the source cluster's policy retires them, so neither the orphan check nor the
# residual-snapshot check below can call them leftovers to clean up here. One
# is recognised by either of two signals. The k10.kasten.io/importProfile label
# is exact, but older Kasten imports do not carry it; a policyName naming a
# live import policy covers those, since an import policy creates no snapshot
# of its own. An unlabelled import whose policy has been deleted matches
# neither and is still assessed -- nothing on the object tells it apart.
IMPORT_POLICY_NAMES=$(_ep "$POLICIES_JSON" | jq -c '[.items[]? | select(any(.spec.actions[]?; .action == "import")) | {ns: (.metadata.namespace // ""), name: .metadata.name}] // []' 2>/dev/null || echo '[]')
if ! _ep "$IMPORT_POLICY_NAMES" | jqe '.' >/dev/null 2>&1; then
  IMPORT_POLICY_NAMES='[]'
fi
printf '%s' "$IMPORT_POLICY_NAMES" > "$TEMP_DIR/import_policies.json"

# Find RestorePoints where the source policy no longer exists.
#
# Three defects fixed in v2.2.0 (#orphan-rp), all observed on a 31k-RestorePoint
# production cluster where this section silently reported a clean zero:
#
#   1. CRASH. `.spec.source.actionName` was assumed present. It is not: on a live
#      Kasten 9.0.3 cluster `.spec.source` is null on EVERY RestorePoint, and the
#      same failure was observed on 8.5. `null | split("-")` aborts the whole jq
#      program with "split input and separator must be strings", so the section
#      collapsed to [] on every such cluster — not an edge case, the normal case.
#      Attribution therefore reads the `k10.kasten.io/policyName` LABEL, which
#      Kasten does populate (verified on 9.0.3 alongside appName, appNamespace,
#      appType, policyNamespace, runActionName). The action-name path below is
#      kept only for older catalogs that may still carry it.
#   2. WRONG MATCHING. The policy name was derived by dropping the last 3
#      dash-separated segments of the action name. The suffix count Kasten
#      appends is not contractual, and policy names legitimately contain dashes
#      ("infra-prd-2-backup-policy"), so this mis-derived the name and would
#      flag every RestorePoint as orphaned (or none). Match by PREFIX against
#      real policy names instead: no segment arithmetic, dash-safe.
#   3. FALSE GREEN. On jq failure the count fell back to 0 and the report
#      rendered "No orphaned RestorePoints detected" — a failed computation
#      presented as a verified result. Now tracked via ORPHANED_RP_STATUS and
#      surfaced as NOT_ASSESSED, matching the license/coverage convention.
#
# RestorePoints with no actionName cannot be attributed to any policy: they are
# counted separately rather than being dropped (understating) or called orphaned
# (overstating).
ORPHANED_RP_STATUS="OK"
printf '%s' "${POLICY_NAMES:-[]}" > "$TEMP_DIR/orp_policies.json"
#
# #58 -- (namespace, name), and three states. A RestorePoint names its policy
# AND the policy namespace. It is an orphan only when that policy is PROVABLY
# gone: the policy set is complete, or the policy namespace was read in full
# and holds no such policy. When the set is partial and the policy could live in
# a namespace nobody read, the RestorePoint is UNVERIFIABLE -- counted apart,
# never called an orphan (a false alarm) and never called attached.
ORPHANED_RP_UNVERIFIABLE_COUNT=0
# #67: ClusterRestorePoints are restore points too -- the catalog entry AND the
# content of the cluster-scoped resources a run captured -- and one whose
# policy is gone is just as orphaned. They are judged by the same rule, shown
# with "(cluster-scoped)" for a namespace, and when their list could not be
# read the section is PARTIAL: a zero is then not a clean verdict.
ORPHANED_RP_RESULT=$(_ep "$RESTORE_POINTS_JSON" | jq -c --slurpfile policies "$TEMP_DIR/orp_policies.json" \
    --slurpfile importPolicies "$TEMP_DIR/import_policies.json" \
    --slurpfile crps "$TEMP_DIR/crp_items.json" \
    --slurpfile scope "$TEMP_DIR/pc_scope.json" "$JQ_POLICY_KEY_LIB"'
  ( $policies[0] // [] ) as $policies |
  ( $importPolicies[0] // [] ) as $importPolicies |
  ( $scope[0] // {complete: true, read: []} ) as $scope |
  [((.items // []) + (($crps[0] // {}).items // []))[]? |
    . as $rp |
    # Imported: owned by the source cluster, never an orphan here.
    select(
      ((($rp.metadata.labels // {}) | has("k10.kasten.io/importProfile")) | not)
      and ((pol_exists($importPolicies; ($rp | lbl_pns); (($rp | lbl_pname) // ""))) | not)
    ) |
    ((.spec.source.actionName // "") | tostring) as $action |
    # Kasten labels the owning policy on the RestorePoint. Prefer it: it is
    # exact, whereas deriving the policy from the action name cannot be.
    (($rp.metadata.labels // {})["k10.kasten.io/policyName"] // "" | tostring) as $labelPolicy |
    select($action != "" or $labelPolicy != "") |
    (
      if $labelPolicy != "" then
        # "deleted" -> orphan, "unknown" -> unverifiable, "active" -> neither.
        pol_state($policies; $scope; ($rp | lbl_pns); $labelPolicy)
      else
        # Fallback: longest existing policy name that prefixes the action name.
        # RESIDUAL AMBIGUITY, unavoidable without the label: if a live policy is
        # a dash-prefix of a DELETED one (live "backup", deleted "backup-daily"),
        # the deleted policy RestorePoints read as belonging to the live one and
        # their orphan status is missed. Longest-match narrows this but cannot
        # remove it — the action name simply does not carry the distinction.
        # No namespace on the action name: with a partial set, no match proves
        # nothing.
        ( [ $policies[]?
            | select((.name | type) == "string" and .name != "")
            | . as $p
            | select($action == $p.name or ($action | startswith($p.name + "-")))
          ] | length ) as $m
        | if $m > 0 then "active"
          elif ($scope.complete == true) then "deleted"
          else "unknown" end
      end
    ) as $state |
    select($state != "active") |
    {
      name: ($rp.metadata.name // "unknown"),
      namespace: (if $rp.kdlKind == "ClusterRestorePoint" then "(cluster-scoped)"
                  else (($rp.metadata.labels // {})["k10.kasten.io/appNamespace"] // $rp.metadata.namespace // "unknown") end),
      kind: (if $rp.kdlKind == "ClusterRestorePoint" then "ClusterRestorePoint" else "RestorePoint" end),
      created: ($rp.metadata.creationTimestamp // null),
      actions: [$action],
      # "label" is exact; "actionName" is the heuristic fallback above.
      attributedBy: (if $labelPolicy != "" then "label" else "actionName" end),
      state: $state
    }
  ] as $cand |
  # Keyed by kind as well as name: a ClusterRestorePoint and a RestorePoint can
  # share a name. For RestorePoints alone this is the old name key.
  { orphans: ([ $cand[] | select(.state == "deleted") | del(.state) ] | unique_by([.kind, .name])),
    unverifiable: ([ $cand[] | select(.state == "unknown") ] | unique_by([.kind, .name]) | length) }
' 2>/dev/null) || { _jq_fail "orphaned restore points"; ORPHANED_RP_RESULT=""; ORPHANED_RP_STATUS="NOT_ASSESSED"; }
if [ -n "$ORPHANED_RP_RESULT" ] && _ep "$ORPHANED_RP_RESULT" | jqe '.orphans' >/dev/null 2>&1; then
  ORPHANED_RP=$(_ep "$ORPHANED_RP_RESULT" | jq -c '.orphans // []')
  ORPHANED_RP_UNVERIFIABLE_COUNT=$(safe_int "$(_ep "$ORPHANED_RP_RESULT" | jq '.unverifiable // 0')")
else
  ORPHANED_RP='[]'
fi

# Validate result
if ! _ep "$ORPHANED_RP" | jqe '.' >/dev/null 2>&1; then
  ORPHANED_RP='[]'
  ORPHANED_RP_STATUS="NOT_ASSESSED"
fi

ORPHANED_RP_COUNT=$(_ep "$ORPHANED_RP" | jq 'length // 0')
[ -z "$ORPHANED_RP_COUNT" ] && ORPHANED_RP_COUNT=0

# Imported RestorePoints the orphan check left out, counted so the report can
# say so rather than shrink silently.
RP_IMPORTED_COUNT=$(safe_int "$(_ep "$RESTORE_POINTS_JSON" | jq --slurpfile importPolicies "$TEMP_DIR/import_policies.json" \
    --slurpfile crps "$TEMP_DIR/crp_items.json" "$JQ_POLICY_KEY_LIB"'
  ( $importPolicies[0] // [] ) as $importPolicies |
  [((.items // []) + (($crps[0] // {}).items // []))[]?
   | . as $rp
   | (.metadata.labels // {}) as $l
   | select(($l | has("k10.kasten.io/importProfile"))
            or pol_exists($importPolicies; ($rp | lbl_pns); ($l["k10.kasten.io/policyName"] // "")))]
  | length // 0
' 2>/dev/null || echo 0)")

# RestorePoints that carry no actionName at all — not orphaned, not attributable.
RP_UNATTRIBUTABLE_COUNT=$(safe_int "$(_ep "$RESTORE_POINTS_JSON" | jq '
  [(.items // [])[]?
   | select((((.spec.source.actionName // "") | tostring) == "")
            and ((((.metadata.labels // {})["k10.kasten.io/policyName"] // "") | tostring) == ""))]
  | length // 0
' 2>/dev/null || echo 0)")

# When NOTHING can be attributed — neither the policy label nor an action name
# on any RestorePoint — orphan detection is not possible and a count of 0 is
# meaningless. Report it as unassessed rather than as a clean zero, which is the
# same rule applied to a jq failure above.
if [ "${RESTORE_POINTS_COUNT:-0}" -gt 0 ] 2>/dev/null \
   && [ "${RP_UNATTRIBUTABLE_COUNT:-0}" -ge "${RESTORE_POINTS_COUNT:-0}" ] 2>/dev/null; then
  ORPHANED_RP_STATUS="NOT_ASSESSED"
  warn "None of the $RESTORE_POINTS_COUNT RestorePoint(s) carry a policy label or a source action name."
  warn "Orphan detection is not possible on this catalog; the count is reported as not assessed."
fi

# #58: unverifiable RestorePoints make the "no orphans" answer unknowable. PARTIAL
# is the middle state: the confirmed orphans stay listed, but a zero or a short
# list must not read as a clean verdict.
if [ "$ORPHANED_RP_STATUS" = "OK" ] && [ "$ORPHANED_RP_UNVERIFIABLE_COUNT" -gt 0 ] 2>/dev/null; then
  ORPHANED_RP_STATUS="PARTIAL"
fi
# #67: the ClusterRestorePoints could not be read, so an orphan among them
# cannot be ruled out. Same middle state.
if [ "$ORPHANED_RP_STATUS" = "OK" ] && [ "$CRP_READ" != true ]; then
  ORPHANED_RP_STATUS="PARTIAL"
fi

debug "Orphaned RestorePoints: $ORPHANED_RP_COUNT (status: $ORPHANED_RP_STATUS, unverifiable: $ORPHANED_RP_UNVERIFIABLE_COUNT, unattributable: $RP_UNATTRIBUTABLE_COUNT, imported excluded: $RP_IMPORTED_COUNT)"

### -------------------------
### Residual Snapshots (NEW v2.5)
### -------------------------
# Local Kasten snapshots still sitting in the cluster past an age threshold.
#
# SOURCE IS RestorePointContent, NOT RestorePoint. The RPC carries the actual
# snapshot artifacts; a RestorePoint is only the catalog entry pointing at one,
# and removing it releases nothing. The resource is CLUSTER-SCOPED and served
# by the aggregated APIService (v1alpha1.apps.kio.kasten.io ->
# kasten-io/aggregatedapis-svc), NOT by a CRD: `get crd
# restorepointcontents.apps.kio.kasten.io` fails on a perfectly healthy install,
# so it must never be used as a presence probe. The only valid probe is the list
# itself, whose exit status the parallel fetch records in rpc_read.ok.
#
# LOCAL vs EXPORT: the discriminator is the PRESENCE of the
# k10.kasten.io/exportProfile label, never its value. Kubernetes allows an empty
# label value and an export is still an export; in jq only null and false are
# falsy, so `// ""` would let an empty value through as a local snapshot. Hence
# has(). Exports are deliberately out of scope here: they live in an export
# repository under its own retention, and their hygiene is already what
# storageRepositoryMaintenance reports on.
#
# AGE PAST THE THRESHOLD IS NOT, BY ITSELF, A FINDING. A GFS policy legitimately
# retains monthly and yearly points, so "older than 7 days" describes plenty of
# correctly-managed snapshots. Only snapshots that no live policy retains are
# residue, and the verdict keys on that subset rather than on the raw age count.
#
# "The policy still exists" is NOT the same as "the policy retains this
# snapshot", which is the trap a mere existence check falls into: on the
# validation cluster, three 22-day-old local snapshots belonged to a live policy
# declaring retention {daily: 2} while two newer points existed, so nothing in
# that window could be keeping them -- and an existence check filed them under
# "expected with GFS retention". Each snapshot is therefore RANKED among the
# local snapshots of the same application AND policy, newest first, and counted
# as residue only when its rank is at or beyond everything the declared
# retention could possibly hold. The retention total is the SUM of the numeric
# retention values, which OVERSTATES what is kept (one restore point can serve
# as both the daily and the weekly), so the test under-flags rather than over-
# flags. Snapshot retention is read from .spec.retention, falling back to the
# largest .spec.actions[].snapshotRetention -- the largest, not the first, since
# a policy can carry several actions and the widest window retains the most.
# A policy that declares NO snapshot retention at all yields an unknown window,
# never a finding and never a clean pass: whether Kasten then keeps nothing or
# keeps everything is not something this script can establish, so it reports
# NOT_ASSESSED.
#
# Field model, timestamp handling and the export discriminator are taken from
# k10-snapshot-janitor (github.com/BertV44/k10-snapshot-janitor), lab-validated
# on Kasten 9.0.3. That tool retires these objects; KDL only counts them.
RESIDUAL_SNAPSHOT_THRESHOLD_DAYS=7

# MANUAL RUNS (isRunNow) AND EXPIRY (issue #63). A manual run carries the label
# k10.kasten.io/isRunNow=true AND a policyName label, but policy retention does
# not govern it: the Kasten UI shows "No expiration" when it has no
# k10.kasten.io/expiresAt label and a date when it has one. Ranking it among its
# policy's scheduled snapshots was wrong in both directions -- a no-expiry run
# nothing ever retires could be called "policy-retained", and it shifted the
# rank of every scheduled snapshot behind it, so a legitimately retained one
# could be called "policy-over-retention". Manual runs are therefore left out of
# the rank groups and judged on their own label:
#   no expiresAt                         -> manual-no-expiry (finding)
#   expiresAt unparsable                 -> manual-expiry-unknown (NOT_ASSESSED)
#   expiresAt ahead, or past by <= grace -> manual-expires (context)
#   expiresAt past by more than grace    -> manual-expired (finding)
# The grace covers retirement lag: Kasten retires through its own scheduled
# cycle (at best once per policy run, daily on most policies) and the label is
# hour-granular, so an expiry that has just passed is not yet an anomaly. Two
# days is one full daily cycle plus slack. A shorter grace would raise false
# findings at every retire cycle; a longer one would hide a genuinely stuck
# retire. Label semantics (expiresAt with hyphenated time, isRunNow) were
# verified on Kasten 9.0.x only and are not documented by Kasten.
RESIDUAL_EXPIRY_GRACE_DAYS=2
# Kasten's own DR snapshots are managed by Kasten, never reported as anomalies.
K10_DR_POLICY_NAME="k10-disaster-recovery-policy"

RESIDUAL_SNAP_STATUS="OK"
RESIDUAL_SNAPSHOTS='[]'
RESIDUAL_SNAP_LISTED=0
RESIDUAL_SNAP_LOCAL_COUNT=0
RESIDUAL_SNAP_IMPORTED_COUNT=0
RESIDUAL_SNAP_COUNT=0
RESIDUAL_SNAP_UNRETAINED_COUNT=0
RESIDUAL_SNAP_ONDEMAND_COUNT=0
RESIDUAL_SNAP_POLICY_DELETED_COUNT=0
RESIDUAL_SNAP_UNBOUND_COUNT=0
RESIDUAL_SNAP_OVER_RETENTION_COUNT=0
RESIDUAL_SNAP_RETAINED_COUNT=0
RESIDUAL_SNAP_UNVERIFIABLE_COUNT=0
RESIDUAL_SNAP_RETENTION_UNKNOWN_COUNT=0
RESIDUAL_SNAP_UNKNOWN_AGE_COUNT=0
RESIDUAL_SNAP_OLDEST_UNRET_DAYS=-1
RESIDUAL_SNAP_BYTES=0
RESIDUAL_SNAP_SIZE_UNKNOWN_COUNT=0
RESIDUAL_SNAP_MANUAL_NOEXP_COUNT=0
RESIDUAL_SNAP_MANUAL_EXPIRED_COUNT=0
RESIDUAL_SNAP_MANUAL_EXPIRES_COUNT=0
RESIDUAL_SNAP_MANUAL_UNKNOWN_COUNT=0
RESIDUAL_SNAP_K10_DR_COUNT=0
# Expiry overview over ALL non-imported RestorePointContents (local and
# exported). NOT_ASSESSED until the list has been read and parsed.
RESIDUAL_EXPIRY='{"status":"NOT_ASSESSED"}'

if [ ! -f "$TEMP_DIR/rpc_read.ok" ]; then
  # The list itself failed: RBAC denial on restorepointcontents, aggregated
  # APIService unavailable, or a Kasten build without the resource. Reporting
  # zero here would answer "nothing to see" to a question we could not see.
  RESIDUAL_SNAP_STATUS="NOT_ASSESSED"
  warn "RestorePointContents could not be listed (RBAC on 'restorepointcontents' or aggregated API unavailable)."
  warn "Residual snapshots are reported as not assessed, not as zero. See kdl-rbac.yaml."
else
  # policyName -> how many local snapshots its declared retention could hold.
  # `declared` is carried separately from `total`, because a total of 0 from an
  # explicit {daily: 0} means "keeps none" while a total of 0 from an absent
  # retention block means "we do not know" - opposite conclusions.
  _ep "$POLICIES_JSON" | jq -c '
    [ (.items // [])[]?
      | . as $p
      | ( ($p.spec.retention // {}) | to_entries | map(.value) | map(select(type == "number")) ) as $top
      | ( [ ($p.spec.actions // [])[]?
            | (.snapshotRetention // {}) | to_entries | map(.value) | map(select(type == "number"))
            | select(length > 0) | add ] ) as $actionSums
      | {
          # #58: keyed by (namespace, name) -- a list, not an object keyed by
          # bare name, so two same-named policies keep their own retention.
          ns: (($p.metadata.namespace // "") | tostring),
          name: (($p.metadata.name // "") | tostring)
        } + (
            if ($top | length) > 0 then { declared: true, total: ($top | add) }
            elif ($actionSums | length) > 0 then { declared: true, total: ($actionSums | max) }
            else { declared: false, total: 0 }
            end
          )
    ]
  ' > "$TEMP_DIR/residual_retention.json" 2>/dev/null || printf '%s' '[]' > "$TEMP_DIR/residual_retention.json"
  [ -s "$TEMP_DIR/residual_retention.json" ] || printf '%s' '[]' > "$TEMP_DIR/residual_retention.json"

  # One pass over the inventory: it can hold tens of thousands of objects, so
  # every counter comes out of a single jq run and `items` is capped below.
  # #67: the union with the ClusterRestorePoints when it was built. A local
  # ClusterRestorePoint is a local restore point like any other, ranked among
  # those of its own policy (it has no application labels).
  _rs_src="$TEMP_DIR/rpc_all.json"
  [ -s "$_rs_src" ] || _rs_src="$TEMP_DIR/rpc_raw.json"
  RESIDUAL_SNAP_SUMMARY=$(cat "$_rs_src" 2>/dev/null | jq -c \
    --slurpfile policies "$TEMP_DIR/orp_policies.json" \
    --slurpfile retention "$TEMP_DIR/residual_retention.json" \
    --slurpfile importPolicies "$TEMP_DIR/import_policies.json" \
    --argjson grace "$RESIDUAL_EXPIRY_GRACE_DAYS" \
    --arg drPolicy "$K10_DR_POLICY_NAME" \
    --arg k10ns "$NAMESPACE" \
    --slurpfile scope "$TEMP_DIR/pc_scope.json" \
    --argjson threshold "$RESIDUAL_SNAPSHOT_THRESHOLD_DAYS" "$JQ_POLICY_KEY_LIB"'
    def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else null end;
    # Strips fractional seconds before a Z and nothing else, so a numeric offset
    # (+02:00) stays unparsable and lands in "unknown age" instead of being
    # converted by hand -- a wrong conversion would age an object past the
    # threshold and manufacture a finding. The type guard matters as much as the
    # try: sub() on a non-string raises where try cannot always catch it.
    def ts_epoch: (try (ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch null);

    ( $policies[0] // [] ) as $policyNames |
    ( $retention[0] // [] ) as $retentionList |
    ( $importPolicies[0] // [] ) as $importPolicies |
    ( $scope[0] // {complete: true, read: []} ) as $scope |
    # Retention of the policy a snapshot belongs to: (namespace, name) where the
    # snapshot carries the namespace label, name only where it does not. A name
    # that two namespaces share and the snapshot cannot disambiguate is
    # undeclared when either is -- the window is unknown, never a guess.
    def ret_of($ns; $name):
      [ $retentionList[] | select(.name == $name and ((($ns // "") == "") or .ns == $ns)) ] as $m
      | if ($m | length) == 0 then null
        elif any($m[]; .declared | not) then {declared: false, total: 0}
        else {declared: true, total: ([ $m[].total ] | max)} end;
    ( now ) as $now |
    ( .items // [] ) as $all |
    # Imported content is not a local snapshot either: it carries no
    # exportProfile label, but it sits in the repository of the source cluster,
    # which retires it. Same two signals as the orphan check.
    def imported: ((.metadata.labels // {})) as $l
      | ($l | has("k10.kasten.io/importProfile"))
        or pol_exists($importPolicies; lbl_pns; ($l["k10.kasten.io/policyName"] // ""));
    # expiresAt is a LABEL value, so it cannot hold colons: Kasten writes
    # 2026-09-30T07-56-00Z. Convert the three time hyphens back, then parse like
    # any other timestamp. A value that is neither form (numeric offset, empty,
    # garbage) is null = unparsable, never a pass.
    def exp_epoch: if type == "string" then
        (if test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z$")
         then (.[0:13] + ":" + .[14:16] + ":" + .[17:19] + "Z") else . end) | ts_epoch
      else null end;
    # One judgement per RestorePointContent, read by the residual reasons AND by
    # the expiry overview so the two cannot disagree. Presence is tested with
    # has(): a present-but-empty label is an unparsable expiry, not an absent one.
    def expiry_state:
      ((.metadata.labels // {})) as $l
      | (($l | has("k10.kasten.io/isRunNow")) and (($l["k10.kasten.io/isRunNow"] // "") == "true")) as $manual
      | ($l | has("k10.kasten.io/expiresAt")) as $hasExp
      | ( if $hasExp then ($l["k10.kasten.io/expiresAt"] | exp_epoch) else null end ) as $expEpoch
      | ( ($l["k10.kasten.io/policyName"] // "") | tostring ) as $pol
      | {
          manual: $manual,
          hasExpiry: $hasExp,
          expiresAt: (if $hasExp then ($l["k10.kasten.io/expiresAt"] | tostring) else null end),
          expiryUnparsable: ($hasExp and ($expEpoch == null)),
          expiryState: (
            # The DR exemption covers ONLY the "no expiry" anomaly: Kasten own
            # DR snapshots are managed by Kasten, so a DR manual run without
            # expiresAt, and every scheduled DR snapshot, are not reported.
            # A DR manual run WITH an expiresAt is judged like any other: on
            # the lab Kasten removed the RestorePoint at expiry but left the
            # content Unbound for days, and exempting it hid that leftover.
            # System policy only in the K10 namespace (#58): a tenant policy
            # carrying the same name is an application policy.
            if $pol == $drPolicy and ((($l["k10.kasten.io/policyNamespace"] // $k10ns) | tostring) == $k10ns) and (($manual | not) or ($hasExp | not)) then "k10-dr"
            elif $manual then
              ( if ($hasExp | not) then "manual-no-expiry"
                elif $expEpoch == null then "manual-expiry-unknown"
                elif ($expEpoch + ($grace * 86400)) < $now then "manual-expired"
                else "manual-expires" end )
            elif $hasExp then "scheduled-expiry"
            else "scheduled-na" end )
        };
    [ $all[]?
      | ((.metadata.labels // {})) as $l
      | select(($l | has("k10.kasten.io/exportProfile")) | not)
      | select(imported | not)
      | ( .status.actionTime // .status.scheduledTime // .metadata.creationTimestamp ) as $refTime
      | ( $refTime | ts_epoch ) as $refEpoch
      | ( ($l["k10.kasten.io/policyName"] // "") | tostring ) as $policyName
      | ( lbl_pns ) as $policyNs
      | ( .status.physicalSizeBytes ) as $sz
      | expiry_state as $ex
      | {
          name: (.metadata.name // "unknown"),
          state: (.status.state // "Unknown"),
          manual: $ex.manual,
          expiresAt: $ex.expiresAt,
          expiryState: $ex.expiryState,
          appName: (($l["k10.kasten.io/appName"] // "") | tostring),
          appNamespace: (($l["k10.kasten.io/appNamespace"] // .status.restorePointRef.namespace // "") | tostring),
          appType: (if .kdlKind == "ClusterRestorePoint" then "cluster"
                    else (($l["k10.kasten.io/appType"] // "namespace") | tostring) end),
          kind: (if .kdlKind == "ClusterRestorePoint" then "ClusterRestorePoint" else "RestorePointContent" end),
          policyName: $policyName,
          policyNamespace: $policyNs,
          refTime: ($refTime | ts_clean),
          # Kept for the per-application ranking below, stripped from `items`.
          refEpoch: $refEpoch,
          # Two decimals, like the janitor: flooring to whole days made the
          # effective threshold EIGHT days, so everything in ]7d, 8d[ went
          # unreported while four texts promised "past 7 days". That error
          # under-declares residue, which is the direction that hides the gap
          # the section exists to find.
          ageDays: (if $refEpoch == null then null else ((($now - $refEpoch) / 86400 * 100) | floor) / 100 end),
          # Absent, null, non-numeric and negative are all UNKNOWN, never a real
          # zero: physicalSizeBytes was absent from every object of the janitor
          # validation cluster. A string in the sum would also make jq add
          # concatenate instead of failing.
          physicalSizeBytes: (if ($sz | type) == "number" and $sz >= 0 then $sz else null end),
          # Three states, not two. "" = taken on demand; a name absent from a
          # NON-EMPTY policy list = deleted policy; an empty/unreadable policy
          # list = cannot tell, which must never render as "deleted".
          # #58: "deleted" additionally requires that the policy set provably
          # holds every policy of the snapshot namespace; a policy that may live
          # in a namespace that could not be read is "unknown", which is the
          # existing policy-unverifiable path, not a deletion.
          policyState: (
            if $policyName == "" then "none"
            elif ($policyNames | length) == 0 then "unknown"
            else pol_state($policyNames; $scope; $policyNs; $policyName)
            end
          ),
          # Bound explicitly rather than with `//`: `declared` is a BOOLEAN, and
          # `a // b` fires on false exactly as it does on null, so `// false`
          # would make "declared: false" and "policy absent" indistinguishable.
          retentionDeclared: (
            ( if $policyName == "" then null else ret_of($policyNs; $policyName) end ) as $ret |
            if $ret == null then false else $ret.declared end
          ),
          retentionTotal: (
            ( if $policyName == "" then null else ret_of($policyNs; $policyName) end ) as $ret |
            if $ret == null then 0 else $ret.total end
          )
        }
    ] as $snaps0 |
    # Rank each snapshot among the local snapshots of the SAME application and
    # policy, newest first. Per application AND policy, not per application
    # alone: one namespace can be covered by two policies, each with its own
    # retention window. Only snapshots with a known age are ranked; an unknown
    # age already forces NOT_ASSESSED, so it cannot silently shift a rank into
    # a finding.
    # Manual runs (isRunNow) are left out of the groups: policy retention does not
    # govern them, so ranking them would both credit a no-expiry run with a
    # retention it does not have and push every scheduled snapshot behind it one
    # slot closer to "over retention". They keep rank -1.
    ( [ $snaps0[] | select(.refEpoch != null and (.manual | not)) ]
      | group_by([.appNamespace, .appName, .policyName, (.policyNamespace // $k10ns)])
      | map( sort_by(.refEpoch) | reverse | to_entries | map(.value + {rank: .key}) )
      | flatten
      | map({key: (.kind + "|" + .name), value: .rank})
      | from_entries ) as $rankMap |
    [ $snaps0[]
      | . as $s
      | . + { rank: (if ($rankMap[$s.kind + "|" + $s.name]) == null then -1 else $rankMap[$s.kind + "|" + $s.name] end) }
      | .beyond = (.ageDays != null and .ageDays > $threshold)
      | .reason = (
          if .ageDays == null then "unknown-age"
          elif (.beyond | not) then "within-threshold"
          # Kasten own DR manual runs WITHOUT an expiry: managed by Kasten, not
          # reported. A DR manual run with an expiry falls through to the
          # manual-* reasons below, like any other.
          elif .expiryState == "k10-dr" and .manual then "k10-dr"
          # Manual runs are judged on their expiry label, before any policy
          # reasoning: the policy name they carry does not retire them.
          elif .manual then .expiryState
          elif .policyState == "none" then "on-demand"
          elif .policyState == "deleted" then "policy-deleted"
          elif .state == "Unbound" then "unbound"
          elif .policyState == "unknown" then "policy-unverifiable"
          # No declared snapshot retention: the window is unknown, so this is
          # neither a finding nor a pass.
          elif (.retentionDeclared | not) then "policy-retention-unknown"
          # Ranked at or past everything the declared retention could hold:
          # newer points have taken every slot, so nothing retains this one.
          elif (.rank >= 0 and .rank >= .retentionTotal) then "policy-over-retention"
          else "policy-retained"
          end
        )
    ] as $snaps |
    ( [ $snaps[] | select(.beyond) ] ) as $residual |
    # The actionable subset: nothing alive retains these.
    ( ["on-demand","policy-deleted","unbound","policy-over-retention","manual-no-expiry","manual-expired"] ) as $unretainedReasons |
    ( [ $residual[] | select(.reason as $r | $unretainedReasons | index($r) != null) ] ) as $unretained |
    {
      # RestorePointContents only, as before; ClusterRestorePoints apart.
      listed: ([ $all[]? | select(.kdlKind != "ClusterRestorePoint") ] | length),
      localSnapshots: ($snaps | length),
      imported: ([ $all[]? | select(((.metadata.labels // {}) | has("k10.kasten.io/exportProfile")) | not) | select(imported) ] | length),
      residual: ($residual | length),
      unretained: ($unretained | length),
      onDemand: ([ $residual[] | select(.reason == "on-demand") ] | length),
      policyDeleted: ([ $residual[] | select(.reason == "policy-deleted") ] | length),
      unbound: ([ $residual[] | select(.reason == "unbound") ] | length),
      # Ranked past everything the declared retention could hold: residue.
      policyOverRetention: ([ $residual[] | select(.reason == "policy-over-retention") ] | length),
      # Manual runs: nothing retires them (no expiry), or Kasten should have
      # retired them already (expiry past by more than the grace). The next two
      # are context (still within their expiry) and NOT_ASSESSED (the expiry
      # label could not be parsed); k10Dr is Kasten own DR snapshots.
      manualNoExpiry: ([ $residual[] | select(.reason == "manual-no-expiry") ] | length),
      manualExpired: ([ $residual[] | select(.reason == "manual-expired") ] | length),
      manualExpires: ([ $residual[] | select(.reason == "manual-expires") ] | length),
      manualExpiryUnknown: ([ $residual[] | select(.reason == "manual-expiry-unknown") ] | length),
      k10Dr: ([ $residual[] | select(.reason == "k10-dr") ] | length),
      policyRetained: ([ $residual[] | select(.reason == "policy-retained") ] | length),
      policyUnverifiable: ([ $residual[] | select(.reason == "policy-unverifiable") ] | length),
      # Policy alive but declaring no snapshot retention: window unknown.
      policyRetentionUnknown: ([ $residual[] | select(.reason == "policy-retention-unknown") ] | length),
      unknownAge: ([ $snaps[] | select(.reason == "unknown-age") ] | length),
      # The oldest FINDING, not the oldest snapshot past the threshold: the
      # latter read as a finding under a warning headline while being a
      # legitimately retained GFS point. Floored to whole days, since it is a
      # summary figure; items[].ageDays keeps the two decimals.
      oldestUnretainedDays: (if ($unretained | length) == 0 then -1 else ([ $unretained[].ageDays ] | max | floor) end),
      # Sum of the sizes that ARE known, with the unknowns counted beside it. A
      # sum with unknowns folded in would not be a size, and even a complete one
      # is not a promise of reclaimable space: what the storage layer reports
      # back varies by CSI driver.
      bytes: ([ $residual[] | .physicalSizeBytes | select(. != null) ] | add // 0),
      sizeUnknown: ([ $residual[] | select(.physicalSizeBytes == null) ] | length),
      # ONLY the actionable subset, oldest first. A mixed array made both
      # renderers slice context rows into the findings table: under a headline
      # of "2 residual snapshots" the table listed eight rows the section had
      # just described as legitimately retained. The context is fully carried
      # by the counters above. Capped, since the full list is a liability on a
      # 30k-object catalog while the counters stay exact.
      items: ( $unretained | sort_by(.ageDays) | reverse )
             # rank and retentionTotal are kept: together they are the evidence
             # for a policy-over-retention verdict, so the report can show it.
             | map(del(.beyond, .policyState, .refEpoch, .retentionDeclared, .manual, .expiryState))
             | .[0:25],
      # Expiry overview over EVERY non-imported RestorePointContent, local and
      # exported (issue #63): N/A (scheduled, retention carried by the policy),
      # No expiration (manual run nothing ever retires) or a date. Information,
      # not a finding: an export with no expiration sits in the export
      # repository, not in the cluster, so it is never a "residual snapshot".
      expiry: (
        [ $all[]?
          | select(imported | not)
          | ((.metadata.labels // {})) as $l
          | ( (.status.actionTime // .status.scheduledTime // .metadata.creationTimestamp) | ts_epoch ) as $e
          | expiry_state
          + {
              name: (.metadata.name // "unknown"),
              appNamespace: (($l["k10.kasten.io/appNamespace"] // .status.restorePointRef.namespace // "") | tostring),
              appName: (($l["k10.kasten.io/appName"] // "") | tostring),
              policy: (($l["k10.kasten.io/policyName"] // "") | tostring),
              ageDays: (if $e == null then null else ((($now - $e) / 86400 * 100) | floor) / 100 end),
              exported: ($l | has("k10.kasten.io/exportProfile")),
              kind: (if .kdlKind == "ClusterRestorePoint" then "ClusterRestorePoint" else "RestorePointContent" end)
            }
        ] as $ex |
        {
          status: "OK",
          graceDays: $grace,
          total: ($ex | length),
          scheduledNA: ([ $ex[] | select(.expiryState == "scheduled-na") ] | length),
          scheduledWithExpiry: ([ $ex[] | select(.expiryState == "scheduled-expiry") ] | length),
          manualNoExpiration: ([ $ex[] | select(.expiryState == "manual-no-expiry") ] | length),
          manualNoExpirationLocal: ([ $ex[] | select(.expiryState == "manual-no-expiry" and (.exported | not)) ] | length),
          manualNoExpirationExported: ([ $ex[] | select(.expiryState == "manual-no-expiry" and .exported) ] | length),
          manualWithExpiry: ([ $ex[] | select(.expiryState | IN("manual-expires","manual-expired","manual-expiry-unknown")) ] | length),
          manualExpiryPassed: ([ $ex[] | select(.expiryState == "manual-expired") ] | length),
          unparseable: ([ $ex[] | select(.expiryUnparsable and (.expiryState != "k10-dr")) ] | length),
          drPolicy: ([ $ex[] | select(.expiryState == "k10-dr") ] | length),
          items: ( [ $ex[] | select(.expiryState == "manual-no-expiry")
                     | {name, appNamespace, appName, policy, ageDays, exported, kind} ]
                   | sort_by(.ageDays) | reverse | .[0:25] )
        } )
    }
  ' 2>/dev/null) || RESIDUAL_SNAP_SUMMARY=""

  if [ -n "$RESIDUAL_SNAP_SUMMARY" ] && _ep "$RESIDUAL_SNAP_SUMMARY" | jqe '.' >/dev/null 2>&1; then
    RESIDUAL_SNAP_LISTED=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.listed // 0')")
    RESIDUAL_SNAP_LOCAL_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.localSnapshots // 0')")
    RESIDUAL_SNAP_IMPORTED_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.imported // 0')")
    RESIDUAL_SNAP_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.residual // 0')")
    RESIDUAL_SNAP_UNRETAINED_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.unretained // 0')")
    RESIDUAL_SNAP_ONDEMAND_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.onDemand // 0')")
    RESIDUAL_SNAP_POLICY_DELETED_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.policyDeleted // 0')")
    RESIDUAL_SNAP_UNBOUND_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.unbound // 0')")
    RESIDUAL_SNAP_OVER_RETENTION_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.policyOverRetention // 0')")
    RESIDUAL_SNAP_RETAINED_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.policyRetained // 0')")
    RESIDUAL_SNAP_UNVERIFIABLE_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.policyUnverifiable // 0')")
    RESIDUAL_SNAP_RETENTION_UNKNOWN_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.policyRetentionUnknown // 0')")
    RESIDUAL_SNAP_UNKNOWN_AGE_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.unknownAge // 0')")
    RESIDUAL_SNAP_MANUAL_NOEXP_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.manualNoExpiry // 0')")
    RESIDUAL_SNAP_MANUAL_EXPIRED_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.manualExpired // 0')")
    RESIDUAL_SNAP_MANUAL_EXPIRES_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.manualExpires // 0')")
    RESIDUAL_SNAP_MANUAL_UNKNOWN_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.manualExpiryUnknown // 0')")
    RESIDUAL_SNAP_K10_DR_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.k10Dr // 0')")
    RESIDUAL_EXPIRY=$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq -c '.expiry // {"status":"NOT_ASSESSED"}')
    [ -z "$RESIDUAL_EXPIRY" ] && RESIDUAL_EXPIRY='{"status":"NOT_ASSESSED"}'
    RESIDUAL_SNAP_SIZE_UNKNOWN_COUNT=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.sizeUnknown // 0')")
    RESIDUAL_SNAP_BYTES=$(safe_int "$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.bytes // 0')")
    RESIDUAL_SNAP_OLDEST_UNRET_DAYS=$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq '.oldestUnretainedDays // -1')
    [ -z "$RESIDUAL_SNAP_OLDEST_UNRET_DAYS" ] && RESIDUAL_SNAP_OLDEST_UNRET_DAYS=-1
    RESIDUAL_SNAPSHOTS=$(_ep "$RESIDUAL_SNAP_SUMMARY" | jq -c '.items // []')
    [ -z "$RESIDUAL_SNAPSHOTS" ] && RESIDUAL_SNAPSHOTS='[]'
  else
    _jq_fail "residual snapshots"
    RESIDUAL_SNAP_STATUS="NOT_ASSESSED"
  fi
fi

debug "Residual snapshots: $RESIDUAL_SNAP_LISTED RPC listed, $RESIDUAL_SNAP_LOCAL_COUNT local, $RESIDUAL_SNAP_COUNT beyond ${RESIDUAL_SNAPSHOT_THRESHOLD_DAYS}d ($RESIDUAL_SNAP_UNRETAINED_COUNT unretained: $RESIDUAL_SNAP_ONDEMAND_COUNT on-demand, $RESIDUAL_SNAP_POLICY_DELETED_COUNT policy-deleted, $RESIDUAL_SNAP_UNBOUND_COUNT unbound, $RESIDUAL_SNAP_OVER_RETENTION_COUNT over-retention), $RESIDUAL_SNAP_RETAINED_COUNT policy-retained, $RESIDUAL_SNAP_UNVERIFIABLE_COUNT unverifiable, $RESIDUAL_SNAP_RETENTION_UNKNOWN_COUNT retention-unknown, $RESIDUAL_SNAP_UNKNOWN_AGE_COUNT unknown-age, manual: $RESIDUAL_SNAP_MANUAL_NOEXP_COUNT no-expiry / $RESIDUAL_SNAP_MANUAL_EXPIRED_COUNT expired / $RESIDUAL_SNAP_MANUAL_EXPIRES_COUNT expiring / $RESIDUAL_SNAP_MANUAL_UNKNOWN_COUNT expiry-unknown, $RESIDUAL_SNAP_K10_DR_COUNT k10-dr, status: $RESIDUAL_SNAP_STATUS"

# Residual Snapshots Best Practice Assessment.
# Order matters: a real finding outranks an incomplete read, and an incomplete
# read outranks a clean OK. Zero local snapshots after a SUCCESSFUL list is a
# genuine OK -- there is no residue on a cluster that holds no local snapshot.
if [ "$RESIDUAL_SNAP_STATUS" = "NOT_ASSESSED" ]; then
  BP_RESIDUAL_SNAPSHOTS_STATUS="NOT_ASSESSED"
elif [ "$RESIDUAL_SNAP_UNRETAINED_COUNT" -gt 0 ]; then
  BP_RESIDUAL_SNAPSHOTS_STATUS="PARTIAL"
elif [ "$CRP_READ" != true ]; then
  # #67: the ClusterRestorePoints could not be read, so a residual one cannot
  # be ruled out. A finding above still outranks it.
  BP_RESIDUAL_SNAPSHOTS_STATUS="NOT_ASSESSED"
elif [ "$RESIDUAL_SNAP_UNKNOWN_AGE_COUNT" -gt 0 ] || [ "$RESIDUAL_SNAP_UNVERIFIABLE_COUNT" -gt 0 ] \
     || [ "$RESIDUAL_SNAP_RETENTION_UNKNOWN_COUNT" -gt 0 ] || [ "$RESIDUAL_SNAP_MANUAL_UNKNOWN_COUNT" -gt 0 ]; then
  # At least one snapshot whose age, whose owning policy, or whose retention
  # window we could not establish. Unknown is not the same as clean, so each
  # counter gates the verdict instead of only being printed next to it.
  BP_RESIDUAL_SNAPSHOTS_STATUS="NOT_ASSESSED"
else
  BP_RESIDUAL_SNAPSHOTS_STATUS="OK"
fi

### -------------------------
### RestorePoints distribution by namespace - Top 5 (NEW v1.9)
### -------------------------
# Useful for capacity planning: catalog entries scale with RP count, so this
# helps identify namespaces driving catalog growth and policies with
# misconfigured retention.
#
# IMPORTANT: In modern K10 versions (verified on 8.5.8), RestorePoint
# .spec.subject is null — the namespace lives in metadata.labels under
# k10.kasten.io/appNamespace. Now that RestorePoints are fetched cluster-wide
# (-A, #10), .metadata.namespace is the CR's own namespace (the source app
# namespace) and is a reliable fallback when the label is absent.

RP_BY_NAMESPACE_TOP5=$(_ep "$RESTORE_POINTS_JSON" | jq -c '
  [(.items // [])[]?
    | (.metadata.labels["k10.kasten.io/appNamespace"]
       // .metadata.namespace
       // "unknown")
  ]
  | group_by(.)
  | map({namespace: .[0], count: length})
  | sort_by(.count) | reverse | .[0:5]
' 2>/dev/null || echo '[]')

if ! _ep "$RP_BY_NAMESPACE_TOP5" | jqe '.' >/dev/null 2>&1; then
  RP_BY_NAMESPACE_TOP5='[]'
fi

debug "RestorePoints top 5 namespaces collected"

### -------------------------
### PolicyPresets
### -------------------------
PRESETS_JSON=$(safe_json "$(cat "$TEMP_DIR/presets_raw.json" 2>/dev/null)")
PRESET_COUNT=$(safe_int "$(_ep "$PRESETS_JSON" | jq '.items | length // 0')")
# A list that was refused, or that did not return a JSON list, is not "no presets":
# the section and the best practice are NOT_ASSESSED with a reason, and the denied
# read joins rbacLimited (the leading ';' is the documented RBAC_MISSING format).
PRESETS_READ_OK=true
PRESETS_READ_REASON=""
if [ ! -f "$TEMP_DIR/presets_read.ok" ]; then
  PRESETS_READ_OK=false
  PRESETS_READ_REASON="the list of policy presets was refused or failed, so the presets in use are unknown"
elif ! jqe '(.items | type) == "array"' "$TEMP_DIR/presets_raw.json" >/dev/null 2>&1; then
  PRESETS_READ_OK=false
  PRESETS_READ_REASON="the list of policy presets did not return a JSON list, so the presets in use are unknown"
fi
if [ "$PRESETS_READ_OK" = false ]; then
  PRESET_COUNT=0
  RBAC_MISSING="$RBAC_MISSING;list policypresets (policy presets)"
  RBAC_LIMITED_JSON=$(printf '%s' "$RBAC_MISSING" | jq -R -c 'split(";") | map(select(length>0)) | {any: (length>0), denied: .}' 2>/dev/null) || RBAC_LIMITED_JSON='{"any":false,"denied":[]}'
  [ -n "$RBAC_LIMITED_JSON" ] || RBAC_LIMITED_JSON='{"any":false,"denied":[]}'
  warn "Policy presets: $PRESETS_READ_REASON. The presets and their best practice are not assessed."
fi

debug "PolicyPresets: $PRESET_COUNT"

### -------------------------
### Blueprints & Bindings
### FIX v1.6: Check cluster-wide first, then namespace
### FIX v1.8.1: Use pre-fetched temp files — jq reads files directly,
###   avoids echo|jq pipe truncation on data with embedded scripts
### -------------------------
# Sanitize raw files in-place (control chars from Kanister Blueprint commands)
tr -d '\000-\011\013-\037' < "$TEMP_DIR/blueprints_all_raw.json" > "$TEMP_DIR/blueprints_all.json" 2>/dev/null || echo "$EMPTY_ITEMS" > "$TEMP_DIR/blueprints_all.json"
tr -d '\000-\011\013-\037' < "$TEMP_DIR/blueprints_ns_raw.json" > "$TEMP_DIR/blueprints_ns.json" 2>/dev/null || echo "$EMPTY_ITEMS" > "$TEMP_DIR/blueprints_ns.json"
tr -d '\000-\011\013-\037' < "$TEMP_DIR/bindings_all_raw.json" > "$TEMP_DIR/bindings_all.json" 2>/dev/null || echo "$EMPTY_ITEMS" > "$TEMP_DIR/bindings_all.json"
tr -d '\000-\011\013-\037' < "$TEMP_DIR/bindings_ns_raw.json" > "$TEMP_DIR/bindings_ns.json" 2>/dev/null || echo "$EMPTY_ITEMS" > "$TEMP_DIR/bindings_ns.json"

# Try cluster-wide first
BLUEPRINT_COUNT=$(safe_int "$(jq '.items | length // 0' "$TEMP_DIR/blueprints_all.json" 2>/dev/null)")
if [ "$BLUEPRINT_COUNT" -gt 0 ] 2>/dev/null; then
  BLUEPRINTS_FILE="$TEMP_DIR/blueprints_all.json"
else
  # Fallback to namespace-scoped
  BLUEPRINT_COUNT=$(safe_int "$(jq '.items | length // 0' "$TEMP_DIR/blueprints_ns.json" 2>/dev/null)")
  BLUEPRINTS_FILE="$TEMP_DIR/blueprints_ns.json"
fi

BINDING_COUNT=$(safe_int "$(jq '.items | length // 0' "$TEMP_DIR/bindings_all.json" 2>/dev/null)")
if [ "$BINDING_COUNT" -gt 0 ] 2>/dev/null; then
  BINDINGS_FILE="$TEMP_DIR/bindings_all.json"
else
  BINDING_COUNT=$(safe_int "$(jq '.items | length // 0' "$TEMP_DIR/bindings_ns.json" 2>/dev/null)")
  BINDINGS_FILE="$TEMP_DIR/bindings_ns.json"
fi

debug "Blueprints: $BLUEPRINT_COUNT (from $BLUEPRINTS_FILE), Bindings: $BINDING_COUNT"

### -------------------------
### TransformSets
### -------------------------
TRANSFORMSETS_JSON=$(safe_json "$(cat "$TEMP_DIR/transformsets_raw.json" 2>/dev/null)")
TRANSFORMSET_COUNT=$(safe_int "$(_ep "$TRANSFORMSETS_JSON" | jq '.items | length // 0')")

debug "TransformSets: $TRANSFORMSET_COUNT"

### -------------------------
### Prometheus Monitoring
### -------------------------
# Detect the K10-bundled Prometheus ONLY (#16). A cluster-wide search matches
# any Prometheus (cluster/user-workload monitoring, app instances) — on
# OpenShift it is true 100% of the time regardless of K10 monitoring state.
# Scope to the K10 namespace and use the K10 chart pod labels.
PROMETHEUS_RUNNING=$($CLI -n "$NAMESPACE" get pods -l "app=prometheus" --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
[ -z "$PROMETHEUS_RUNNING" ] && PROMETHEUS_RUNNING=0
if [ "$PROMETHEUS_RUNNING" -eq 0 ]; then
  PROMETHEUS_RUNNING=$($CLI -n "$NAMESPACE" get pods -l "app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=$K10_RELEASE" --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
  [ -z "$PROMETHEUS_RUNNING" ] && PROMETHEUS_RUNNING=0
fi

# Sanitize
PROMETHEUS_RUNNING=$(echo "${PROMETHEUS_RUNNING:-0}" | tr -d '[:space:]')
[ -z "$PROMETHEUS_RUNNING" ] && PROMETHEUS_RUNNING=0

if [ "$PROMETHEUS_RUNNING" -gt 0 ] 2>/dev/null; then
  PROMETHEUS_ENABLED="true"
else
  PROMETHEUS_ENABLED="false"
fi

debug "Prometheus: $PROMETHEUS_ENABLED ($PROMETHEUS_RUNNING pods)"

### -------------------------
### Health metrics
### -------------------------
# Reuse shared pod data (no extra kubectl calls)
PODS=$(safe_int "$(jq '.items | length' "$TEMP_DIR/pods.json" 2>/dev/null)")
PODS_RUNNING=$(safe_int "$(jq '[.items[]? | select(.status.phase == "Running")] | length' "$TEMP_DIR/pods.json" 2>/dev/null)")
PODS_READY=$(safe_int "$(jq '[.items[]? | select(.status.conditions[]? | select(.type=="Ready" and .status=="True"))] | length // 0' "$TEMP_DIR/pods.json" 2>/dev/null)")

debug "Pods: $PODS (Running: $PODS_RUNNING, Ready: $PODS_READY)"

### -------------------------
### Backup/Export Actions
### -------------------------
# BACKUP_ACTIONS_JSON / EXPORT_ACTIONS_JSON are sanitised earlier now (v2.7.0,
# #54, see the comment above RUNACTIONS_JSON in the Policy Run Statistics
# section) so the phase-breakdown computation there can reach them too; the
# shell variables and the _clean.json temp files are still valid here.
BACKUP_ACTIONS_TOTAL=$(_ep "$BACKUP_ACTIONS_JSON" | jq '.items | length // 0')
[ -z "$BACKUP_ACTIONS_TOTAL" ] && BACKUP_ACTIONS_TOTAL=0
BACKUP_ACTIONS_COMPLETED=$(_ep "$BACKUP_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Complete")] | length // 0')
[ -z "$BACKUP_ACTIONS_COMPLETED" ] && BACKUP_ACTIONS_COMPLETED=0
BACKUP_ACTIONS_FAILED=$(_ep "$BACKUP_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Failed")] | length // 0')
[ -z "$BACKUP_ACTIONS_FAILED" ] && BACKUP_ACTIONS_FAILED=0

EXPORT_ACTIONS_TOTAL=$(_ep "$EXPORT_ACTIONS_JSON" | jq '.items | length // 0')
[ -z "$EXPORT_ACTIONS_TOTAL" ] && EXPORT_ACTIONS_TOTAL=0
EXPORT_ACTIONS_COMPLETED=$(_ep "$EXPORT_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Complete")] | length // 0')
[ -z "$EXPORT_ACTIONS_COMPLETED" ] && EXPORT_ACTIONS_COMPLETED=0
EXPORT_ACTIONS_FAILED=$(_ep "$EXPORT_ACTIONS_JSON" | jq '[.items[]? | select(.status.state == "Failed")] | length // 0')
[ -z "$EXPORT_ACTIONS_FAILED" ] && EXPORT_ACTIONS_FAILED=0

TOTAL_ACTIONS=$((BACKUP_ACTIONS_TOTAL + EXPORT_ACTIONS_TOTAL))
COMPLETED_ACTIONS=$((BACKUP_ACTIONS_COMPLETED + EXPORT_ACTIONS_COMPLETED))
FAILED_ACTIONS=$((BACKUP_ACTIONS_FAILED + EXPORT_ACTIONS_FAILED))

# FIX v1.6: Calculate success rate based on FINISHED actions only (Complete + Failed)
# This excludes Running/Pending/Cancelled from the calculation
FINISHED_ACTIONS=$((COMPLETED_ACTIONS + FAILED_ACTIONS))
if [ "$FINISHED_ACTIONS" -gt 0 ]; then
  SUCCESS_RATE=$(LC_ALL=C awk "BEGIN {printf \"%.1f\", ($COMPLETED_ACTIONS / $FINISHED_ACTIONS) * 100}")
else
  SUCCESS_RATE="N/A"
fi

debug "Actions - Total: $TOTAL_ACTIONS, Finished: $FINISHED_ACTIONS, Completed: $COMPLETED_ACTIONS, Failed: $FAILED_ACTIONS, Success: $SUCCESS_RATE%"

### -------------------------
### Failed Actions Top 5 (NEW v1.9)
### -------------------------
# Unified top 5 across BackupActions, ExportActions, RestoreActions where
# state=Failed, sorted by creationTimestamp desc. Uses the deepest_msg jq
# helper to recursively unwrap status.error.cause (which is itself a
# JSON-encoded string) up to 5 levels.
#
# All sources already loaded above — no extra kubectl calls.
#
# The namespace of a Backup/ExportAction is the application's, from the label or
# the subject. Never the action's own metadata.namespace: a metadata export of a
# multi-namespace policy is created in the K10 namespace with a Manifest as its
# subject, and reporting it as "kasten-io" names a namespace that did not fail.

FAILED_ACTIONS_TOP5_STATUS="OK"
FAILED_ACTIONS_TOP5=$(jq -cn "$JQ_DEEPEST_MSG"'
  ($backupArr[0] // {"items":[]}) as $backup |
  ($exportArr[0] // {"items":[]}) as $export |
  ($restoreArr[0] // {"items":[]}) as $restore |
  [
    ($backup.items // []) | .[] | select((.status.state // "") == "Failed") | {
      kind: "BackupAction",
      name: (.metadata.name // ""),
      namespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .spec.subject.namespace // "N/A"),
      policy: (.metadata.labels["k10.kasten.io/policyName"] // ""),
      timestamp: (.metadata.creationTimestamp // ""),
      message: ((.status.error // {}) | deepest_msg)
    }
  ] +
  [
    ($export.items // []) | .[] | select((.status.state // "") == "Failed") | {
      kind: "ExportAction",
      name: (.metadata.name // ""),
      namespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .spec.subject.namespace // "N/A"),
      policy: (.metadata.labels["k10.kasten.io/policyName"] // ""),
      timestamp: (.metadata.creationTimestamp // ""),
      message: ((.status.error // {}) | deepest_msg)
    }
  ] +
  [
    ($restore.items // []) | .[] | select((.status.state // "") == "Failed") | {
      kind: "RestoreAction",
      name: (.metadata.name // ""),
      namespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .spec.subject.namespace // .metadata.namespace // "N/A"),
      policy: "",
      timestamp: (.metadata.creationTimestamp // ""),
      message: ((.status.error // {}) | deepest_msg)
    }
  ]
  | sort_by(.timestamp) | reverse | .[0:5]
  | map(.message |= (if length > 180 then .[0:180] + "..." else . end))
' \
  --slurpfile backupArr "$TEMP_DIR/backupactions_clean.json" \
  --slurpfile exportArr "$TEMP_DIR/exportactions_clean.json" \
  --slurpfile restoreArr "$TEMP_DIR/restoreactions_clean.json" \
  2>/dev/null) || { _jq_fail "failed actions"; FAILED_ACTIONS_TOP5='[]'; FAILED_ACTIONS_TOP5_STATUS="NOT_ASSESSED"; }

if ! _ep "$FAILED_ACTIONS_TOP5" | jqe 'type == "array"' >/dev/null 2>&1; then
  FAILED_ACTIONS_TOP5='[]'
  FAILED_ACTIONS_TOP5_STATUS="NOT_ASSESSED"
fi

FAILED_ACTIONS_TOP5_COUNT=$(safe_int "$(_ep "$FAILED_ACTIONS_TOP5" | jq 'length // 0')")
# The same population as the list above, uncapped: the list stops at five, and
# a sidebar badge reading "5" on a cluster with forty failures understates it.
FAILED_ACTIONS_ALL_COUNT=$(safe_int "$((FAILED_ACTIONS + RESTORE_ACTIONS_FAILED))")
# An empty list beside a non-zero total is a failed computation, not "no failed
# actions": never render it as a green all-clear.
if [ "$FAILED_ACTIONS_TOP5_COUNT" -eq 0 ] && [ "$FAILED_ACTIONS_ALL_COUNT" -gt 0 ]; then
  FAILED_ACTIONS_TOP5_STATUS="NOT_ASSESSED"
fi

debug "Failed actions top 5 collected: $FAILED_ACTIONS_TOP5_COUNT entries"

### -------------------------
### Stuck Actions (state=Running > threshold) (NEW v1.9)
### -------------------------
# An action with state=Running for more than STUCK_HOURS_THRESHOLD hours is
# almost always a stuck Kanister job or a kubectl-exec call that never returns.
# Computed cluster-side via jq using `now` (epoch seconds) — portable across
# GNU/BSD without invoking date(1).

STUCK_ACTIONS=$(jq -cn --argjson threshold "$STUCK_HOURS_THRESHOLD" '
  ($backupArr[0] // {"items":[]}) as $backup |
  ($exportArr[0] // {"items":[]}) as $export |
  ($restoreArr[0] // {"items":[]}) as $restore |
  [
    ($backup.items // []) | .[] | select((.status.state // "") == "Running") | {
      kind: "BackupAction",
      name: (.metadata.name // ""),
      namespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .metadata.namespace // "N/A"),
      policy: (.metadata.labels["k10.kasten.io/policyName"] // ""),
      timestamp: (.metadata.creationTimestamp // ""),
      ageHours: (
        if .metadata.creationTimestamp then
          ((now - (.metadata.creationTimestamp | fromdateiso8601)) / 3600 | floor)
        else 0 end
      )
    }
  ] +
  [
    ($export.items // []) | .[] | select((.status.state // "") == "Running") | {
      kind: "ExportAction",
      name: (.metadata.name // ""),
      namespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .metadata.namespace // "N/A"),
      policy: (.metadata.labels["k10.kasten.io/policyName"] // ""),
      timestamp: (.metadata.creationTimestamp // ""),
      ageHours: (
        if .metadata.creationTimestamp then
          ((now - (.metadata.creationTimestamp | fromdateiso8601)) / 3600 | floor)
        else 0 end
      )
    }
  ] +
  [
    ($restore.items // []) | .[] | select((.status.state // "") == "Running") | {
      kind: "RestoreAction",
      name: (.metadata.name // ""),
      namespace: (.metadata.labels["k10.kasten.io/appNamespace"] // .spec.subject.namespace // .metadata.namespace // "N/A"),
      policy: "",
      timestamp: (.metadata.creationTimestamp // ""),
      ageHours: (
        if .metadata.creationTimestamp then
          ((now - (.metadata.creationTimestamp | fromdateiso8601)) / 3600 | floor)
        else 0 end
      )
    }
  ]
  | map(select(.ageHours >= $threshold))
  | sort_by(.ageHours) | reverse | .[0:5]
' \
  --slurpfile backupArr "$TEMP_DIR/backupactions_clean.json" \
  --slurpfile exportArr "$TEMP_DIR/exportactions_clean.json" \
  --slurpfile restoreArr "$TEMP_DIR/restoreactions_clean.json" \
  2>/dev/null || echo '[]')

if ! _ep "$STUCK_ACTIONS" | jqe '.' >/dev/null 2>&1; then
  STUCK_ACTIONS='[]'
fi

STUCK_ACTIONS_COUNT=$(safe_int "$(_ep "$STUCK_ACTIONS" | jq 'length // 0')")

debug "Stuck actions (>${STUCK_HOURS_THRESHOLD}h Running): $STUCK_ACTIONS_COUNT"

### -------------------------
### Per-Namespace Protection Status (NEW v1.9)
### -------------------------
# For each application namespace already identified by KDL (APP_NAMESPACES,
# excluding system patterns), determine:
#   - Last successful backup timestamp (RunActions covers all policy types)
#   - Last successful export timestamp (filtered by appNamespace label)
#   - Last successful restore timestamp (label first, subject.namespace fallback)
#   - Stale flag (last backup older than STALE_DAYS_THRESHOLD days)
#
# A namespace can be "protected" (covered by a policy) but "stale" if its
# last successful backup is too old. This is a different failure mode than
# "unprotected" and warrants its own visibility.
#
# v1.9.1 BUGFIX: extend the namespace set with PROTECTED_NAMESPACES so that
# system-pattern namespaces explicitly listed by a user policy (e.g.
# openshift-etcd targeted by matchNames) are not silently dropped from the
# Per-NS analysis. APP_NAMESPACES itself is left untouched to preserve v1.5
# "Namespace Protection" section semantics. Union + unique gives the right
# input set for this section's purpose.
#
# All inputs already in memory — no kubectl calls.

# Keep only namespaces that actually exist on the cluster. PROTECTED_NAMESPACES
# may include policy targets that do not exist (e.g. a multi-cluster appNamespace
# value); listing them here would contradict policyAnalysis, which flags the same
# names as non-existing references. Intersecting with ALL_NAMESPACES makes both
# sections agree on which namespaces exist.
printf '%s' "${APP_NAMESPACES:-[]}" > "$TEMP_DIR/nspi_app.json"
printf '%s' "${PROTECTED_NAMESPACES:-[]}" > "$TEMP_DIR/nspi_protected.json"
printf '%s' "${ALL_NAMESPACES:-[]}" > "$TEMP_DIR/nspi_all.json"
NS_PROTECTION_INPUT=$(jq -cn '
  ( $app[0] ) as $app |
  ( $protected[0] ) as $protected |
  ( $all[0] ) as $all |
  (($app // []) + ($protected // [])) | unique
  | map(select(. as $n | ($all // []) | index($n)))
' \
  --slurpfile app "$TEMP_DIR/nspi_app.json" \
  --slurpfile protected "$TEMP_DIR/nspi_protected.json" \
  --slurpfile all "$TEMP_DIR/nspi_all.json" \
  2>/dev/null) || { _jq_fail "namespace protection input"; NS_PROTECTION_INPUT='[]'; }

if ! _ep "$NS_PROTECTION_INPUT" | jqe '.' >/dev/null 2>&1; then
  NS_PROTECTION_INPUT="$APP_NAMESPACES"
fi

printf '%s' "${NS_PROTECTION_INPUT:-[]}" > "$TEMP_DIR/nsps_appns.json"
NS_PROTECTION_STATUS=$(jq -cn --argjson threshold "$STALE_DAYS_THRESHOLD" '
  ( $appNamespaces[0] ) as $appNamespaces |
  ($backupArr[0] // {"items":[]}) as $backup |
  ($exportArr[0] // {"items":[]}) as $export |
  ($restoreArr[0] // {"items":[]}) as $restore |
  ($appNamespaces // []) as $ns_list |
  ($backup.items // []) as $backup_items |
  ($export.items // []) as $export_items |
  ($restore.items // []) as $restore_items |

  # Last successful backup PER APP NAMESPACE. Derived from BackupActions keyed
  # by the k10.kasten.io/appNamespace label (same pattern as exports below). The
  # previous implementation grouped RunActions by .metadata.namespace, which is
  # always the K10 namespace (e.g. kasten-io) and therefore never matched an app
  # namespace — every namespace looked "never backed up".
  ($backup_items | map(select((.status.state // "") == "Complete")) |
    map({ns: (.metadata.labels["k10.kasten.io/appNamespace"] // ""), ts: (.metadata.creationTimestamp // "")}) |
    map(select(.ns != "")) |
    group_by(.ns) |
    map({key: .[0].ns, value: (map(.ts) | sort | last)}) |
    from_entries) as $last_backup |

  ($export_items | map(select((.status.state // "") == "Complete")) |
    map({ns: (.metadata.labels["k10.kasten.io/appNamespace"] // ""), ts: (.metadata.creationTimestamp // "")}) |
    map(select(.ns != "")) |
    group_by(.ns) |
    map({key: .[0].ns, value: (map(.ts) | sort | last)}) |
    from_entries) as $last_export |

  ($restore_items | map(select((.status.state // "") == "Complete")) |
    map({ns: (.metadata.labels["k10.kasten.io/appNamespace"] // .spec.subject.namespace // ""), ts: (.metadata.creationTimestamp // "")}) |
    map(select(.ns != "")) |
    group_by(.ns) |
    map({key: .[0].ns, value: (map(.ts) | sort | last)}) |
    from_entries) as $last_restore |

  $ns_list
  | map(. as $ns | {
      namespace: $ns,
      lastBackup: ($last_backup[$ns] // null),
      lastExport: ($last_export[$ns] // null),
      lastRestore: ($last_restore[$ns] // null),
      backupAgeDays: (
        if $last_backup[$ns] then
          ((now - ($last_backup[$ns] | fromdateiso8601)) / 86400 | floor)
        else null end
      ),
      stale: (
        if $last_backup[$ns] then
          (((now - ($last_backup[$ns] | fromdateiso8601)) / 86400 | floor) > $threshold)
        else false end
      ),
      neverBackedUp: ($last_backup[$ns] == null)
    })
' \
  --slurpfile appNamespaces "$TEMP_DIR/nsps_appns.json" \
  --slurpfile backupArr "$TEMP_DIR/backupactions_clean.json" \
  --slurpfile exportArr "$TEMP_DIR/exportactions_clean.json" \
  --slurpfile restoreArr "$TEMP_DIR/restoreactions_clean.json" \
  2>/dev/null) || { _jq_fail "namespace protection status"; NS_PROTECTION_STATUS='[]'; NSP_STATUS=NOT_ASSESSED; }

if ! _ep "$NS_PROTECTION_STATUS" | jqe '.' >/dev/null 2>&1; then
  NS_PROTECTION_STATUS='[]'
  NSP_STATUS=NOT_ASSESSED
fi

NS_PROTECTION_TOTAL=$(safe_int "$(_ep "$NS_PROTECTION_STATUS" | jq 'length // 0')")
NS_STALE_COUNT=$(safe_int "$(_ep "$NS_PROTECTION_STATUS" | jq '
  [.[] | select(.stale == true and .lastBackup != null)] | length // 0
')")
NS_NEVER_BACKED_UP=$(safe_int "$(_ep "$NS_PROTECTION_STATUS" | jq '
  [.[] | select(.lastBackup == null)] | length // 0
')")

debug "Per-NS protection: total=$NS_PROTECTION_TOTAL stale=$NS_STALE_COUNT never=$NS_NEVER_BACKED_UP"

### -------------------------
### Data usage
### -------------------------
# Reuse pre-fetched PVC and volume snapshot data
TOTAL_PVCS=$(safe_int "$(cat "$TEMP_DIR/pvcs_raw.json" 2>/dev/null | jq '.items | length // 0' 2>/dev/null)")
# Normalize a Kubernetes quantity to GiB. Handles binary (Ki/Mi/Gi/Ti/Pi),
# decimal (K/M/G/T/P) and unit-less raw bytes — the old gsub approach mis-summed
# byte-valued PVCs as GiB (e.g. a 900 GiB volume reported in bytes showed as
# ~9.7e11 "GiB") and errored on Mi/Ki suffixes.
# shellcheck disable=SC2016  # jq program: $vars are jq variables, single quotes are intended
JQ_TO_GIB='def to_gib:
  (. // "" | tostring | gsub("\\s";"")) as $s
  | if ($s == "" or $s == "0") then 0
    else ( ($s | capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$")) as $m
           | ($m.n | tonumber) as $v
           | { "Ki":($v/1048576), "Mi":($v/1024), "Gi":$v, "Ti":($v*1024), "Pi":($v*1048576),
               "K":($v*1e3/1073741824), "M":($v*1e6/1073741824), "G":($v*1e9/1073741824),
               "T":($v*1e12/1073741824), "P":($v*1e15/1073741824), "":($v/1073741824) }[$m.u] // $v )
    end;'
TOTAL_CAPACITY_GB=$(cat "$TEMP_DIR/pvcs_raw.json" 2>/dev/null | jq "$JQ_TO_GIB"' [.items[]?.spec.resources.requests.storage | select(. != null) | (try to_gib catch 0)] | add // 0 | floor' 2>/dev/null || echo "0")
[ -z "$TOTAL_CAPACITY_GB" ] && TOTAL_CAPACITY_GB=0
SNAPSHOT_DATA=$(cat "$TEMP_DIR/volsnaps_raw.json" 2>/dev/null | jq "$JQ_TO_GIB"' [.items[]?.status.restoreSize | select(. != null) | (try to_gib catch 0)] | add // 0 | floor' 2>/dev/null || echo "0")
[ -z "$SNAPSHOT_DATA" ] && SNAPSHOT_DATA=0

### -------------------------
### StorageClasses + VolumeSnapshotClasses Inventory (NEW v1.9)
### -------------------------
# Cluster-scoped read; gracefully degrades to empty inventory on RBAC denial
# (fetched in parallel block, falls back to {"items":[]} if kubectl failed).
# Strongly relevant to Kasten support: backups depend on CSI snapshot capability,
# and a missing/misconfigured VolumeSnapshotClass for a given driver is one of
# the most frequent root causes of backup failures.

if [ -s "$TEMP_DIR/sc_raw.json" ] && jqe '.items' "$TEMP_DIR/sc_raw.json" >/dev/null 2>&1; then
  SC_RBAC_OK="true"
else
  SC_RBAC_OK="false"
fi
SC_JSON=$(safe_json "$(cat "$TEMP_DIR/sc_raw.json" 2>/dev/null)")
SC_COUNT=$(safe_int "$(_ep "$SC_JSON" | jq '.items | length // 0')")

# Build per-StorageClass summary with default flag, expansion support, and
# binding/reclaim modes — these are the fields that materially affect Kasten
# backup/restore behavior.
SC_SUMMARY=$(_ep "$SC_JSON" | jq -c '
  [.items[]? | {
    name: .metadata.name,
    provisioner: (.provisioner // "unknown"),
    isDefault: (
      (.metadata.annotations["storageclass.kubernetes.io/is-default-class"] // "false") == "true"
    ),
    expandable: (.allowVolumeExpansion // false),
    reclaimPolicy: (.reclaimPolicy // "Delete"),
    bindingMode: (.volumeBindingMode // "Immediate")
  }] | sort_by(.name)
' 2>/dev/null || echo '[]')

SC_DEFAULT_COUNT=$(safe_int "$(_ep "$SC_SUMMARY" | jq '[.[] | select(.isDefault)] | length // 0')")

if [ -s "$TEMP_DIR/vsc_raw.json" ] && jqe '.items' "$TEMP_DIR/vsc_raw.json" >/dev/null 2>&1; then
  VSC_RBAC_OK="true"
else
  VSC_RBAC_OK="false"
fi
VSC_JSON=$(safe_json "$(cat "$TEMP_DIR/vsc_raw.json" 2>/dev/null)")
VSC_COUNT=$(safe_int "$(_ep "$VSC_JSON" | jq '.items | length // 0')")

VSC_SUMMARY=$(_ep "$VSC_JSON" | jq -c '
  [.items[]? | {
    name: .metadata.name,
    driver: (.driver // "unknown"),
    deletionPolicy: (.deletionPolicy // "Delete"),
    isDefault: (
      (.metadata.annotations["snapshot.storage.kubernetes.io/is-default-class"] // "false") == "true"
    )
  }] | sort_by(.name)
' 2>/dev/null || echo '[]')

VSC_DEFAULT_COUNT=$(safe_int "$(_ep "$VSC_SUMMARY" | jq '[.[] | select(.isDefault)] | length // 0')")

# Cross-check: which StorageClass provisioners have NO matching
# VolumeSnapshotClass? Without a VSC, Kasten cannot take a CSI snapshot of
# those volumes and silently falls back to generic volume backup — one of the
# most frequent root causes of unexpected backup behaviour.
#
# v2.2.0 (#csi-detect): the previous detection was `test("\.csi\.|csi\.")`,
# i.e. it required the literal string "csi." inside the provisioner name. Real
# CSI drivers whose names do not contain it — pxd.portworx.com, topolvm.io,
# driver.longhorn.io — were never classified as CSI, so the cross-check
# returned 0 and the warning never fired. Observed on a Portworx production
# cluster: 8 StorageClasses on pxd.portworx.com with zero VolumeSnapshotClass,
# reported as no finding at all.
#
# Provisioners are now classified three ways, because "no VSC" means something
# different in each case:
#   csi     -> needs a VSC; missing one is a real defect
#   inTree  -> legacy kubernetes.io/* provisioner. CSI snapshots do not apply;
#              a VSC would not help. Informational, not a defect.
#   unknown -> external non-CSI provisioner (or an unrecognised name). Cannot
#              be judged automatically; surfaced for manual verification rather
#              than silently counted as fine.
# NOTE: `jq -e '.items'` succeeds on an empty array, so testing presence alone
# reported "csidriver-api" as the classification source on clusters where the
# read worked but returned nothing — while the verdict actually came from the
# name fallback. Require at least one driver before claiming that provenance.
if [ -s "$TEMP_DIR/csidrivers_raw.json" ] && jqe '(.items | length) > 0' "$TEMP_DIR/csidrivers_raw.json" >/dev/null 2>&1; then
  CSIDRIVER_RBAC_OK="true"
else
  CSIDRIVER_RBAC_OK="false"
fi
CSIDRIVER_NAMES=$(jq -c '[(.items // [])[]?.metadata.name] | map(select(type == "string")) | unique' \
  "$TEMP_DIR/csidrivers_raw.json" 2>/dev/null || echo '[]')
if ! _ep "$CSIDRIVER_NAMES" | jqe '.' >/dev/null 2>&1; then
  CSIDRIVER_NAMES='[]'
fi

VSC_DRIVERS=$(_ep "$VSC_JSON" | jq -c '[.items[]?.driver] | map(select(type == "string")) | unique' 2>/dev/null || echo '[]')
if ! _ep "$VSC_DRIVERS" | jqe '.' >/dev/null 2>&1; then
  VSC_DRIVERS='[]'
fi

printf '%s' "${VSC_DRIVERS:-[]}" > "$TEMP_DIR/csi_vscd.json"
printf '%s' "${CSIDRIVER_NAMES:-[]}" > "$TEMP_DIR/csi_drivers.json"

PROVISIONER_CLASSES=$(_ep "$SC_JSON" | jq -c \
  --slurpfile vscd "$TEMP_DIR/csi_vscd.json" \
  --slurpfile csid "$TEMP_DIR/csi_drivers.json" '
  ( $vscd[0] // [] ) as $vscd |
  ( $csid[0] // [] ) as $csid |
  ( [ (.items // [])[]? ] ) as $sc |
  # Fallback only, used when the CSIDriver API is unreadable: well-known CSI
  # driver names that do not contain "csi".
  ["pxd.portworx.com", "topolvm.io", "driver.longhorn.io"] as $knownCsi |
  [ (.items // [])[]? | (.provisioner // "unknown") ] | unique
  | map(. as $prov | {
      provisioner: $prov,
      class: (
        if ($prov | startswith("kubernetes.io/")) then "inTree"
        elif ($csid | index($prov)) then "csi"
        elif ($prov | test("csi"; "i")) then "csi"
        elif ($vscd | index($prov)) then "csi"
        elif ($knownCsi | index($prov)) then "csi"
        else "unknown" end
      ),
      hasVsc: (($vscd | index($prov)) != null),
      # Real StorageClass names using this provisioner (the field previously
      # echoed the provisioner back, promising data it did not carry).
      storageClasses: [ $sc[]? | select((.provisioner // "unknown") == $prov) | .metadata.name ]
    })
' 2>/dev/null) || { _jq_fail "provisioner classification"; PROVISIONER_CLASSES='[]'; }
if ! _ep "$PROVISIONER_CLASSES" | jqe '.' >/dev/null 2>&1; then
  PROVISIONER_CLASSES='[]'
fi

CSI_DRIVERS_WITHOUT_VSC=$(_ep "$PROVISIONER_CLASSES" | jq -c '
  [.[] | select(.class == "csi" and (.hasVsc | not)) | .provisioner]
' 2>/dev/null) || { _jq_fail "CSI drivers without VSC"; CSI_DRIVERS_WITHOUT_VSC='[]'; }
CSI_DRIVERS_WITHOUT_VSC_COUNT=$(safe_int "$(_ep "$CSI_DRIVERS_WITHOUT_VSC" | jq 'length // 0')")

IN_TREE_PROVISIONERS=$(_ep "$PROVISIONER_CLASSES" | jq -c '[.[] | select(.class == "inTree") | .provisioner]' 2>/dev/null || echo '[]')
IN_TREE_PROVISIONER_COUNT=$(safe_int "$(_ep "$IN_TREE_PROVISIONERS" | jq 'length // 0')")
UNKNOWN_PROVISIONERS=$(_ep "$PROVISIONER_CLASSES" | jq -c '[.[] | select(.class == "unknown") | .provisioner]' 2>/dev/null || echo '[]')
UNKNOWN_PROVISIONER_COUNT=$(safe_int "$(_ep "$UNKNOWN_PROVISIONERS" | jq 'length // 0')")

debug "StorageClasses: $SC_COUNT (default: $SC_DEFAULT_COUNT, RBAC: $SC_RBAC_OK)"
debug "VolumeSnapshotClasses: $VSC_COUNT (default: $VSC_DEFAULT_COUNT, RBAC: $VSC_RBAC_OK)"
debug "CSIDriver API readable: $CSIDRIVER_RBAC_OK ($(_ep "$CSIDRIVER_NAMES" | jq 'length') drivers)"
debug "CSI drivers without matching VSC: $CSI_DRIVERS_WITHOUT_VSC_COUNT ($CSI_DRIVERS_WITHOUT_VSC)"
debug "In-tree provisioners: $IN_TREE_PROVISIONER_COUNT / unknown: $UNKNOWN_PROVISIONER_COUNT"

### -------------------------
### Export Storage & Deduplication (NEW v1.6)
### -------------------------
# Use pre-fetched reports data
# Reports contain storage.objectStorage with physicalBytes and logicalBytes
# NOTE: Requires k10-system-reports-policy to be enabled

REPORTS_JSON=$(safe_json "$(cat "$TEMP_DIR/reports_raw.json" 2>/dev/null)")

REPORTS_COUNT=$(_ep "$REPORTS_JSON" | jq '.items | length')

# Get the most recent report's storage stats
if [ "$REPORTS_COUNT" -gt 0 ]; then
  STORAGE_STATS=$(_ep "$REPORTS_JSON" | jq '
    [.items[] | select(.results.storage.objectStorage != null)] |
    sort_by(.metadata.creationTimestamp) |
    last |
    .results.storage.objectStorage // {physicalBytes: 0, logicalBytes: 0, count: 0}
  ' 2>/dev/null || echo '{"physicalBytes":0,"logicalBytes":0,"count":0}')
  
  EXPORT_PHYSICAL_BYTES=$(_ep "$STORAGE_STATS" | jq '.physicalBytes // 0')
  EXPORT_LOGICAL_BYTES=$(_ep "$STORAGE_STATS" | jq '.logicalBytes // 0')
  EXPORT_OBJECT_COUNT=$(_ep "$STORAGE_STATS" | jq '.count // 0')
  EXPORT_DATA_SOURCE="reports"
else
  EXPORT_PHYSICAL_BYTES=0
  EXPORT_LOGICAL_BYTES=0
  EXPORT_OBJECT_COUNT=0
  EXPORT_DATA_SOURCE="none"
fi

# Sanitize values
[ -z "$EXPORT_PHYSICAL_BYTES" ] || [ "$EXPORT_PHYSICAL_BYTES" = "null" ] && EXPORT_PHYSICAL_BYTES=0
[ -z "$EXPORT_LOGICAL_BYTES" ] || [ "$EXPORT_LOGICAL_BYTES" = "null" ] && EXPORT_LOGICAL_BYTES=0
[ -z "$EXPORT_OBJECT_COUNT" ] || [ "$EXPORT_OBJECT_COUNT" = "null" ] && EXPORT_OBJECT_COUNT=0

# Calculate deduplication ratio (logical / physical)
# < 1.0 means data grew (encryption/compression overhead)
# > 1.0 means dedup/compression saved space
if [ "$EXPORT_PHYSICAL_BYTES" -gt 0 ] 2>/dev/null && [ "$EXPORT_LOGICAL_BYTES" -gt 0 ] 2>/dev/null; then
  DEDUP_RATIO=$(LC_ALL=C awk "BEGIN {printf \"%.1f\", $EXPORT_LOGICAL_BYTES / $EXPORT_PHYSICAL_BYTES}")
else
  DEDUP_RATIO="N/A"
fi

# Format export storage for display (physical = actual storage used)
if [ "$EXPORT_PHYSICAL_BYTES" -gt 0 ] 2>/dev/null; then
  if [ "$EXPORT_PHYSICAL_BYTES" -ge 1073741824 ]; then
    EXPORT_STORAGE_DISPLAY=$(LC_ALL=C awk "BEGIN {printf \"%.1f GiB\", $EXPORT_PHYSICAL_BYTES / 1073741824}")
  elif [ "$EXPORT_PHYSICAL_BYTES" -ge 1048576 ]; then
    EXPORT_STORAGE_DISPLAY=$(LC_ALL=C awk "BEGIN {printf \"%.1f MiB\", $EXPORT_PHYSICAL_BYTES / 1048576}")
  elif [ "$EXPORT_PHYSICAL_BYTES" -ge 1024 ]; then
    EXPORT_STORAGE_DISPLAY=$(LC_ALL=C awk "BEGIN {printf \"%.1f KiB\", $EXPORT_PHYSICAL_BYTES / 1024}")
  else
    EXPORT_STORAGE_DISPLAY="${EXPORT_PHYSICAL_BYTES} B"
  fi
elif [ "$EXPORT_DATA_SOURCE" = "none" ]; then
  EXPORT_STORAGE_DISPLAY="N/A (enable k10-system-reports-policy)"
else
  EXPORT_STORAGE_DISPLAY="0 B"
fi

# Format dedup ratio for display
if [ "$DEDUP_RATIO" != "N/A" ]; then
  DEDUP_DISPLAY="${DEDUP_RATIO}x"
else
  DEDUP_DISPLAY="N/A"
fi

debug "Export Storage: $EXPORT_STORAGE_DISPLAY (Physical: $EXPORT_PHYSICAL_BYTES, Logical: $EXPORT_LOGICAL_BYTES, Objects: $EXPORT_OBJECT_COUNT)"
debug "Deduplication: $DEDUP_DISPLAY (Source: $EXPORT_DATA_SOURCE)"

debug "PVCs: $TOTAL_PVCS, Capacity: ${TOTAL_CAPACITY_GB}Gi"

### -------------------------
### Virtualization Detection (NEW v1.7)
### -------------------------

# Check if VirtualMachine CRD exists (KubeVirt / OpenShift Virtualization)
VM_CRD_EXISTS="false"
if $CLI get customresourcedefinitions.apiextensions.k8s.io virtualmachines.kubevirt.io >/dev/null 2>&1; then
  VM_CRD_EXISTS="true"
fi

debug "VirtualMachine CRD exists: $VM_CRD_EXISTS"

if [ "$VM_CRD_EXISTS" = "true" ]; then

  # Detect virtualization platform
  VIRT_PLATFORM="KubeVirt"
  VIRT_VERSION="unknown"

  # Check for OpenShift Virtualization (CNV)
  if [ "$PLATFORM" = "OpenShift" ]; then
    OCP_VIRT_CSV="$($CLI get clusterserviceversions.operators.coreos.com -n openshift-cnv -o json 2>/dev/null | jq -r '[.items[] | select(.metadata.name | test("kubevirt-hyperconverged"))] | sort_by(.metadata.creationTimestamp) | last | .spec.version // empty' 2>/dev/null || echo '')"
    if [ -n "$OCP_VIRT_CSV" ]; then
      VIRT_PLATFORM="OpenShift Virtualization"
      VIRT_VERSION="$OCP_VIRT_CSV"
    fi
  fi

  # Check for SUSE Virtualization (Harvester)
  if $CLI get namespace harvester-system >/dev/null 2>&1; then
    VIRT_PLATFORM="SUSE Virtualization (Harvester)"
    HARVESTER_VER="$($CLI get settings.harvesterhci.io server-version -o jsonpath='{.value}' 2>/dev/null || echo 'unknown')"
    if [ -n "$HARVESTER_VER" ] && [ "$HARVESTER_VER" != "unknown" ]; then
      VIRT_VERSION="$HARVESTER_VER"
    fi
  fi

  # If still unknown, try KubeVirt operator version
  if [ "$VIRT_VERSION" = "unknown" ]; then
    VIRT_VERSION="$($CLI get kubevirts.kubevirt.io -A -o jsonpath='{.items[0].status.observedKubeVirtVersion}' 2>/dev/null || echo 'unknown')"
  fi

  debug "Virtualization platform: $VIRT_PLATFORM $VIRT_VERSION"

  # Get all VMs cluster-wide
  VMS_JSON="$($CLI get virtualmachines.kubevirt.io -A -o json 2>/dev/null | jq -c '.' || echo '{"items":[]}')"
  TOTAL_VMS=$(_ep "$VMS_JSON" | jq '.items | length')

  # VM running status
  VMS_RUNNING=$(_ep "$VMS_JSON" | jq '[.items[] | select(.status.printableStatus == "Running" or .status.ready == true)] | length')
  VMS_STOPPED=$(_ep "$VMS_JSON" | jq '[.items[] | select(.status.printableStatus == "Stopped" or (.status.ready == false and (.status.printableStatus == "Stopped" or .status.printableStatus == null)))] | length')

  debug "Total VMs: $TOTAL_VMS (Running: $VMS_RUNNING, Stopped: $VMS_STOPPED)"

  # Detect VM-based policies. Two selector shapes exist (#kasten-v9):
  #   - k10.kasten.io/virtualMachineRef        (Kasten 8.5+)  values "ns/vmName"
  #   - k10.kasten.io/virtualMachineNamespace  (Kasten 9.0+)  values are
  #     namespaces, and spec.selector.matchLabels filters on VM labels
  # An app-scoped VM policy (outside the K10 namespace) reaches only VMs in its
  # own namespace (docs.kasten.io usage/app_scoped_policies): one whose selector
  # names no VM there can reach none, and is not counted as a VM policy.
  VM_POLICIES_JSON="$(_ep "$POLICIES_JSON" | jq -c "$JQ_SELECTOR_LIB"'
    def vm_reach:
      if (.kdlAppScoped != true) then true
      else (.metadata.namespace // "") as $own
        | any((.spec.selector.matchExpressions // [])[]?;
              ((.operator // "In") == "In") and
              ( (.key == vm_ref_key and any((.values // [])[]?; . as $v | ($v | tostring | split("/")[0]) as $n | ($own | glob_match($n))))
                or (.key == vm_ns_key and ($own | glob_any(.values // []))) ))
      end;
    [.items[]? | select(policy_scope == "virtualMachine") | select(vm_reach)]
  ' 2>/dev/null || echo '[]')"
  VM_POLICY_COUNT=$(safe_int "$(_ep "$VM_POLICIES_JSON" | jq 'length // 0')")

  # Split by selector shape so the report can show which mechanism is in use.
  VM_POLICY_REF_COUNT=$(safe_int "$(_ep "$VM_POLICIES_JSON" | jq "$JQ_SELECTOR_LIB"'
    [.[] | select([(.spec.selector.matchExpressions // [])[]?.key] | any(. == vm_ref_key))] | length // 0
  ' 2>/dev/null || echo 0)")
  VM_POLICY_LABEL_COUNT=$(safe_int "$(_ep "$VM_POLICIES_JSON" | jq "$JQ_SELECTOR_LIB"'
    [.[] | select([(.spec.selector.matchExpressions // [])[]?.key] | any(. == vm_ns_key))] | length // 0
  ' 2>/dev/null || echo 0)")

  debug "VM-based policies: $VM_POLICY_COUNT (byRef: $VM_POLICY_REF_COUNT, byLabel: $VM_POLICY_LABEL_COUNT)"

  # Extract explicitly protected VM references from VM policies
  PROTECTED_VM_REFS="$(_ep "$VM_POLICIES_JSON" | jq -c "$JQ_SELECTOR_LIB"'
    [.[] | . as $p | (.metadata.namespace // "") as $own | (.spec.selector.matchExpressions // [])[]? |
     select(.key == vm_ref_key) | (.values // [])[]?
     | . as $v | ($v | tostring | split("/")[0]) as $n
     | select(($p.kdlAppScoped != true) or ($own | glob_match($n)))
     | $v] | unique
  ' 2>/dev/null || echo '[]')"

  # Count explicitly protected VMs (via virtualMachineRef)
  PROTECTED_VM_COUNT_EXPLICIT=$(safe_int "$(_ep "$PROTECTED_VM_REFS" | jq 'length // 0')")

  # Check for wildcard patterns in VM policies
  VM_HAS_WILDCARDS="false"
  WILDCARD_COUNT=$(safe_int "$(_ep "$PROTECTED_VM_REFS" | jq '[.[] | select(test("[*?]"))] | length // 0')")
  if [ "$WILDCARD_COUNT" -gt 0 ] 2>/dev/null; then
    VM_HAS_WILDCARDS="true"
  fi

  # --- Per-VM protection resolution (v2.2.0, #kasten-v9) -------------------
  # Replaces the previous estimate (explicitRefs + nsCovered, capped at total,
  # with "wildcards present" short-circuiting to 100% protected). That estimate
  # could not express Kasten 9.0 label-based VM policies at all, double-counted
  # a VM protected by both a VM policy and a namespace policy, and reported
  # every VM as protected as soon as a single wildcard ref existed.
  #
  # Each VM is now matched individually against every candidate policy:
  #   * VM policy by ref    -> glob match on "namespace/name"
  #   * VM policy by label  -> namespace glob match AND all matchLabels present
  #                            on the VM with the same value (subset semantics,
  #                            as Kasten re-evaluates the selector each run)
  #   * namespace policy    -> catch-all, matchNames, or appNamespace In,
  #                            minus any appNamespace NotIn exclusion
  # Only policies carrying a backup action confer protection.
  printf '%s' "$VMS_JSON" > "$TEMP_DIR/vms_raw_for_cov.json"
  printf '%s' "$APP_POLICIES_JSON" > "$TEMP_DIR/apppol_for_vmcov.json"
  VM_COVERAGE_JSON="$(jq -nc \
      --slurpfile vms "$TEMP_DIR/vms_raw_for_cov.json" \
      --slurpfile pols "$TEMP_DIR/apppol_for_vmcov.json" \
      "$JQ_SELECTOR_LIB"'
    (($vms[0] // {"items":[]}).items // []) as $vms |
    (($pols[0] // {"items":[]}).items // []) as $pols |

    # Namespaces explicitly excluded by a policy-level NotIn on appNamespace.
    def ns_exclusions:
      [ (.spec.selector.matchExpressions // [])[]?
        | select(.key == app_ns_key and .operator == "NotIn")
        | (.values // [])[]? ];

    # Does this namespace-scoped policy cover $ns?
    def ns_policy_covers($ns):
      (.spec.selector // null) as $sel |
      (ns_exclusions) as $excl |
      # App-scoped policy (outside the K10 namespace): its own namespace only
      # (docs.kasten.io usage/app_scoped_policies).
      if (.kdlAppScoped == true) then ($ns == (.metadata.namespace // ""))
      elif ($ns | glob_any($excl)) then false
      elif $sel == null or $sel == {} then true
      # A non-empty selector with none of the three known forms is
      # unrecognised: it can never count as covering the namespace.
      elif ($sel.matchNames == null and $sel.matchExpressions == null and $sel.matchLabels == null)
        then false
      else
        # matchNames, matchExpressions and matchLabels are ANDed. Only the name
        # based parts can be evaluated here (no namespace labels in this view):
        # a label expression or a matchLabels leaves the namespace set unknown,
        # and an unknown set never counts as covered (the direction that hides
        # gaps). matchNames was once tested alone, which made a policy carrying
        # matchNames AND an appNamespace expression cover by name only.
        [ ($sel.matchExpressions // [])[]?
          | select(.key == app_ns_key and .operator == "In")
          | (.values // [])[]? ] as $pats |
        ( [ ($sel.matchExpressions // [])[]?
            | select((.key == app_ns_key and (.operator == "In" or .operator == "NotIn")) | not) ] | length ) as $unevaluable |
        ( ($sel.matchNames // []) | length > 0 ) as $hasNames |
        ( ($sel.matchLabels // {}) | length ) as $nLabels |
        (($hasNames or ($pats | length) > 0)
          and ($unevaluable == 0) and ($nLabels == 0)
          and ((($hasNames | not)) or ($ns | glob_any($sel.matchNames)))
          and ((($pats | length) == 0) or ($ns | glob_any($pats))))
      end;

    # Does this VM policy cover the given VM?
    def vm_policy_covers($ns; $name; $labels):
      (.spec.selector // {}) as $sel |
      ([ ($sel.matchExpressions // [])[]? | select(.key == vm_ref_key and .operator == "In")
         | (.values // [])[]? ]) as $refPats |
      ([ ($sel.matchExpressions // [])[]? | select(.key == vm_ns_key and .operator == "In")
         | (.values // [])[]? ]) as $nsPats |
      ( (.kdlAppScoped != true) or ($ns == (.metadata.namespace // "")) ) and
      (
        (($refPats | length) > 0 and (($ns + "/" + $name) | glob_any($refPats)))
        or
        (($nsPats | length) > 0
          and ($ns | glob_any($nsPats))
          and (
            ($sel.matchLabels // {}) as $ml |
            (($ml | length) == 0) or all(($ml | to_entries)[]; ($labels[.key] // null) == .value)
          ))
      );

    [ $vms[] | . as $vm |
      (.metadata.namespace // "") as $ns |
      (.metadata.name // "") as $name |
      (.metadata.labels // {}) as $labels |
      ([ $pols[]
         | select([.spec.actions[]?.action] | index("backup"))
         | . as $p
         | if ($p | policy_scope) == "virtualMachine"
           then (if ($p | vm_policy_covers($ns; $name; $labels)) then {n: $p.metadata.name, k: "vm"} else empty end)
           else (if ($p | ns_policy_covers($ns))               then {n: $p.metadata.name, k: "namespace"} else empty end)
           end ]) as $matches |
      {
        name: $name,
        namespace: $ns,
        protectedBy: ([$matches[].n] | unique),
        protectedByVmPolicy: (([$matches[] | select(.k == "vm")] | length) > 0),
        protectedByNsPolicy: (([$matches[] | select(.k == "namespace")] | length) > 0)
      }
    ]
  ' 2>/dev/null)" || { _jq_fail "VM protection coverage"; VM_COVERAGE_JSON='[]'; VMC_STATUS=NOT_ASSESSED; }
  if ! _ep "$VM_COVERAGE_JSON" | jqe 'type == "array"' >/dev/null 2>&1; then
    _jq_fail "VM protection coverage"
    VM_COVERAGE_JSON='[]'
    VMC_STATUS=NOT_ASSESSED
  fi

  PROTECTED_VM_COUNT=$(safe_int "$(_ep "$VM_COVERAGE_JSON" | jq '[.[] | select((.protectedBy | length) > 0)] | length // 0')")
  VM_PROTECTED_BY_VM_POLICY=$(safe_int "$(_ep "$VM_COVERAGE_JSON" | jq '[.[] | select(.protectedByVmPolicy)] | length // 0')")
  VM_COVERED_BY_NS_POLICY=$(safe_int "$(_ep "$VM_COVERAGE_JSON" | jq '[.[] | select(.protectedByNsPolicy)] | length // 0')")
  UNPROTECTED_VM_LIST=$(_ep "$VM_COVERAGE_JSON" | jq -c '[.[] | select((.protectedBy | length) == 0) | (.namespace + "/" + .name)]' 2>/dev/null || echo '[]')

  UNPROTECTED_VM_COUNT=$((TOTAL_VMS - PROTECTED_VM_COUNT))
  if [ "$UNPROTECTED_VM_COUNT" -lt 0 ]; then
    UNPROTECTED_VM_COUNT=0
  fi

  # Human-readable summary of *how* coverage is achieved.
  if [ "$TOTAL_VMS" -eq 0 ]; then
    VM_PROTECTION_NOTE="no VMs on this cluster"
  elif [ "$PROTECTED_VM_COUNT" -eq 0 ]; then
    VM_PROTECTION_NOTE="no VM-specific or namespace coverage detected"
  elif [ "$VM_PROTECTED_BY_VM_POLICY" -gt 0 ] && [ "$VM_COVERED_BY_NS_POLICY" -gt 0 ]; then
    VM_PROTECTION_NOTE="via VM policies and namespace policies"
  elif [ "$VM_PROTECTED_BY_VM_POLICY" -gt 0 ]; then
    VM_PROTECTION_NOTE="via VM-based policies"
  else
    VM_PROTECTION_NOTE="covered by namespace-level policies"
  fi

  debug "Protected VMs: $PROTECTED_VM_COUNT / $TOTAL_VMS (unprotected: $UNPROTECTED_VM_COUNT)"
  debug "VM coverage: byVmPolicy=$VM_PROTECTED_BY_VM_POLICY byNsPolicy=$VM_COVERED_BY_NS_POLICY"
  debug "VM protection note: $VM_PROTECTION_NOTE"

  # VM-based RestorePoints (appType=virtualMachine label)
  VM_RESTORE_POINTS=$($CLI get restorepoints.apps.kio.kasten.io -A -l "k10.kasten.io/appType=virtualMachine" --no-headers 2>/dev/null | wc -l | tr -d ' ' || echo "0")

  debug "VM RestorePoints: $VM_RESTORE_POINTS"

  # Snapshot consistency of VM RestorePoints (v2.2.0, #kasten-v9).
  # Kasten records status.vmInfo.snapshotConsistency per VM RestorePoint:
  # ApplicationConsistent (guest quiesced via the QEMU guest agent) or
  # CrashConsistent (freeze unavailable or timed out). A silent fallback to
  # crash-consistent is the single most common cause of "the restore worked but
  # the database needed recovery" support cases, so it is surfaced explicitly.
  # Derived from the already-fetched restorepoints_raw.json: no extra call.
  VM_RP_CONSISTENCY=$(jq -c '
    [ (.items // [])[]
      | select((.metadata.labels["k10.kasten.io/appType"] // "") == "virtualMachine")
      | (.status.vmInfo.snapshotConsistency // "Unknown") ]
    | {
        applicationConsistent: ([.[] | select(. == "ApplicationConsistent")] | length),
        crashConsistent:       ([.[] | select(. == "CrashConsistent")] | length),
        unknown:               ([.[] | select(. != "ApplicationConsistent" and . != "CrashConsistent")] | length),
        total:                 length
      }
  ' "$TEMP_DIR/restorepoints_raw.json" 2>/dev/null) \
    || { _jq_fail "VM snapshot consistency"; VM_RP_CONSISTENCY='{"applicationConsistent":0,"crashConsistent":0,"unknown":0,"total":0}'; }
  if ! _ep "$VM_RP_CONSISTENCY" | jqe '.total' >/dev/null 2>&1; then
    VM_RP_CONSISTENCY='{"applicationConsistent":0,"crashConsistent":0,"unknown":0,"total":0}'
  fi
  VM_RP_CRASH_CONSISTENT=$(safe_int "$(_ep "$VM_RP_CONSISTENCY" | jq '.crashConsistent // 0')")

  debug "VM RestorePoint consistency: $VM_RP_CONSISTENCY"

  # Guest filesystem freeze detection
  VMS_FREEZE_DISABLED=$(_ep "$VMS_JSON" | jq '[.items[] | select(.metadata.annotations["k10.kasten.io/freezeVM"] == "false")] | length')
  VMS_FREEZE_ENABLED=$((TOTAL_VMS - VMS_FREEZE_DISABLED))

  # Freeze timeout from K10 config (shares the hoisted K10_CM_JSON -- #53)
  FREEZE_TIMEOUT="$(_ep "$K10_CM_JSON" | jq -r '.["kubeVirtVMs.snapshot.unfreezeTimeout"] // empty' 2>/dev/null || echo '')"
  if [ -z "$FREEZE_TIMEOUT" ]; then
    FREEZE_TIMEOUT="5m0s"
  fi

  # VM snapshot concurrency setting (shares the hoisted K10_CM_JSON -- #53)
  VM_SNAPSHOT_CONCURRENCY="$(_ep "$K10_CM_JSON" | jq -r '.["limiter.vmSnapshotsPerCluster"] // empty' 2>/dev/null || echo '')"
  if [ -z "$VM_SNAPSHOT_CONCURRENCY" ]; then
    VM_SNAPSHOT_CONCURRENCY="1"
  fi

  debug "VM Freeze: $VMS_FREEZE_ENABLED enabled, $VMS_FREEZE_DISABLED disabled (timeout: $FREEZE_TIMEOUT)"
  debug "VM Snapshot Concurrency: $VM_SNAPSHOT_CONCURRENCY"

  # Build VM details JSON for output. Per-VM protection (from VM_COVERAGE_JSON)
  # is merged in so the report can name the unprotected VMs instead of only
  # printing a count (#kasten-v9).
  printf '%s' "$VM_COVERAGE_JSON" > "$TEMP_DIR/vm_coverage.json"
  VM_DETAILS_JSON="$(_ep "$VMS_JSON" | jq -c --slurpfile cov "$TEMP_DIR/vm_coverage.json" '
    (($cov[0] // []) | map({key: (.namespace + "/" + .name), value: .}) | from_entries) as $cov |
    [.items[] |
      (($cov[(.metadata.namespace + "/" + .metadata.name)]) // {protectedBy: [], protectedByVmPolicy: false, protectedByNsPolicy: false}) as $c |
      {
        name: .metadata.name,
        namespace: .metadata.namespace,
        status: (.status.printableStatus // "Unknown"),
        ready: (.status.ready // false),
        freezeDisabled: (.metadata.annotations["k10.kasten.io/freezeVM"] == "false"),
        protected: (($c.protectedBy | length) > 0),
        protectedBy: $c.protectedBy,
        protectionSource: (
          if $c.protectedByVmPolicy and $c.protectedByNsPolicy then "vm+namespace"
          elif $c.protectedByVmPolicy then "vm"
          elif $c.protectedByNsPolicy then "namespace"
          else "none" end
        )
      }
    ]' 2>/dev/null || echo '[]')"

  # VM policy details. selectorKind tells the reader which Kasten mechanism the
  # policy uses: byRef (8.5+), byLabel (9.0+), or both.
  VM_POLICY_DETAILS_JSON="$(_ep "$VM_POLICIES_JSON" | jq -c "$JQ_SELECTOR_LIB"'[.[] |
    ([(.spec.selector.matchExpressions // [])[]? | select(.key == vm_ref_key) | (.values // [])[]?]) as $refs |
    ([(.spec.selector.matchExpressions // [])[]? | select(.key == vm_ns_key)  | (.values // [])[]?]) as $nsPats |
    {
      name: .metadata.name,
      frequency: (.spec.frequency // "manual"),
      actions: [.spec.actions[]?.action],
      vmRefs: $refs,
      vmNamespaces: $nsPats,
      vmLabels: (.spec.selector.matchLabels // {}),
      selectorKind: (
        if (($refs | length) > 0) and (($nsPats | length) > 0) then "byRef+byLabel"
        elif ($nsPats | length) > 0 then "byLabel"
        elif ($refs | length) > 0 then "byRef"
        else "unknown" end
      )
    }]' 2>/dev/null || echo '[]')"

else
  # No VM CRD - virtualization not present
  VIRT_PLATFORM="None"
  VIRT_VERSION="N/A"
  TOTAL_VMS=0
  VMS_RUNNING=0
  VMS_STOPPED=0
  VM_POLICY_COUNT=0
  VM_POLICY_REF_COUNT=0
  VM_POLICY_LABEL_COUNT=0
  PROTECTED_VM_COUNT=0
  UNPROTECTED_VM_COUNT=0
  PROTECTED_VM_COUNT_EXPLICIT=0
  VM_PROTECTED_BY_VM_POLICY=0
  VM_COVERED_BY_NS_POLICY=0
  VM_HAS_WILDCARDS="false"
  VM_PROTECTION_NOTE="N/A"
  VM_RESTORE_POINTS=0
  VM_RP_CONSISTENCY='{"applicationConsistent":0,"crashConsistent":0,"unknown":0,"total":0}'
  VM_RP_CRASH_CONSISTENT=0
  VMS_FREEZE_DISABLED=0
  VMS_FREEZE_ENABLED=0
  FREEZE_TIMEOUT="N/A"
  VM_SNAPSHOT_CONCURRENCY="N/A"
  VM_DETAILS_JSON="[]"
  VM_POLICY_DETAILS_JSON="[]"
  VM_COVERAGE_JSON="[]"
  UNPROTECTED_VM_LIST="[]"
fi

debug "Virtualization summary: platform=$VIRT_PLATFORM, VMs=$TOTAL_VMS, policies=$VM_POLICY_COUNT"

### -------------------------
### K10 Configuration & Security (NEW v1.8)
### -------------------------
# Primary: Helm release secret (user-supplied values)
# Fallback: k10-config ConfigMap + resource inspection
#
# v1.9: --no-helm flag bypasses the Helm release secret read for security-
# sensitive environments. The k10-config ConfigMap fallback path is still
# used downstream, so security/perf settings are still surfaced when the
# operator uses ConfigMap-based overrides instead of Helm values.

debug "Extracting K10 Helm configuration..."

HELM_VALUES='{}'
HELM_VALUES_SOURCE="none"

if [ "$SKIP_HELM" = true ]; then
  HELM_VALUES_SOURCE="skipped"
  debug "Helm values extraction skipped (--no-helm)"
else
  # Helm 3 stores release data in secrets labelled owner=helm
  HELM_SECRET_NAME=$($CLI -n "$NAMESPACE" get secrets -l "name=k10,owner=helm" -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || echo "")

  if [ -n "$HELM_SECRET_NAME" ]; then
    HELM_RELEASE_RAW=$($CLI -n "$NAMESPACE" get secret "$HELM_SECRET_NAME" -o jsonpath='{.data.release}' 2>/dev/null || echo "")
    if [ -n "$HELM_RELEASE_RAW" ]; then
      # Helm release encoding: base64 -> base64 -> gzip -> JSON
      HELM_VALUES=$(_ep "$HELM_RELEASE_RAW" | base64 -d 2>/dev/null | base64 -d 2>/dev/null | gunzip 2>/dev/null | jq -c '.config // {}' 2>/dev/null || echo '{}')
      if _ep "$HELM_VALUES" | jqe 'keys | length > 0' >/dev/null 2>&1; then
        HELM_VALUES_SOURCE="helm-secret"
      else
        HELM_VALUES='{}'
      fi
    fi
  fi

  # Fallback: helm CLI
  if [ "$HELM_VALUES_SOURCE" = "none" ] && command -v helm >/dev/null 2>&1; then
    HELM_VALUES=$(helm get values k10 -n "$NAMESPACE" -o json 2>/dev/null || echo '{}')
    if _ep "$HELM_VALUES" | jqe 'keys | length > 0' >/dev/null 2>&1; then
      HELM_VALUES_SOURCE="helm-cli"
    else
      HELM_VALUES='{}'
    fi
  fi
fi

debug "Helm values source: $HELM_VALUES_SOURCE"

# Helpers to read Helm values safely
helm_val() {
  _v=$(_ep "$HELM_VALUES" | jq -r ".$1 // empty" 2>/dev/null)
  if [ -n "$_v" ] && [ "$_v" != "null" ]; then echo "$_v"; else echo "${2:-}"; fi
}
helm_bool() {
  _v=$(_ep "$HELM_VALUES" | jq -r ".$1 // false" 2>/dev/null)
  [ "$_v" = "true" ] && echo "true" || echo "false"
}

# k10-config ConfigMap (shared fallback source) -- fetched once, hoisted to
# just above the Disaster Recovery block (#53); K10_CM_JSON is already
# populated from there, reused here rather than re-fetched.

# --- Prometheus Remote Write Configuration (NEW v2.4) ---
# Three states, not two: enabled / not-configured / unknown. "We could not read
# the config" and "the config has no remote_write" are different answers, and
# collapsing them asserts a finding KDL never established.
#
# Finding the ConfigMap by name or by label is guesswork - K10 9.0.5 templates
# the Prometheus config from the k10 chart itself (k10-k10-prometheus-config,
# labelled app.kubernetes.io/name=k10), while the prometheus subchart labels its
# own objects name=prometheus. Rather than bet on either, collect candidates
# from both label shapes plus the name, and keep the first that actually carries
# a prometheus.yml key. The data key is the real test.
PROM_CM_NAME=""
PROM_YAML=""
for _cm in $(
  {
    $CLI -n "$NAMESPACE" get configmaps -l "app.kubernetes.io/instance=$K10_RELEASE,app.kubernetes.io/name=k10" -o name 2>/dev/null
    $CLI -n "$NAMESPACE" get configmaps -l "app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=$K10_RELEASE" -o name 2>/dev/null
    $CLI -n "$NAMESPACE" get configmaps -l "app=prometheus" -o name 2>/dev/null
    $CLI -n "$NAMESPACE" get configmaps -o name 2>/dev/null
  } | sed 's|.*/||' | grep -i prometheus | awk '!seen[$0]++'
); do
  case "$_cm" in ""|*[!a-zA-Z0-9.-]*) continue ;; esac
  _yaml=$($CLI -n "$NAMESPACE" get configmap "$_cm" -o jsonpath='{.data.prometheus\.yml}' 2>/dev/null)
  if [ -n "$_yaml" ]; then
    PROM_CM_NAME="$_cm"
    PROM_YAML="$_yaml"
    break
  fi
done

if [ -z "$PROM_CM_NAME" ]; then
  PROM_REMOTE_WRITE_ENABLED="unknown"
  debug "Prometheus remote write: UNKNOWN (no ConfigMap carrying prometheus.yml)"
elif _ep "$PROM_YAML" | grep -v '^[[:space:]]*#' | grep -q '^[[:space:]]*remote_write:' &&
     _ep "$PROM_YAML" | grep -v '^[[:space:]]*#' | sed -n '/^[[:space:]]*remote_write:/,/^[[:alpha:]]/p' | grep -q '[[:space:]]url:'; then
  PROM_REMOTE_WRITE_ENABLED="true"
  debug "Prometheus remote write: ENABLED (from ConfigMap: $PROM_CM_NAME)"
else
  PROM_REMOTE_WRITE_ENABLED="false"
  debug "Prometheus remote write: NOT CONFIGURED (from ConfigMap: $PROM_CM_NAME)"
fi
# --- Authentication ---
AUTH_METHOD="none"
AUTH_DETAILS=""

AUTH_OIDC=$(helm_bool "auth.oidcAuth.enabled")
AUTH_LDAP=$(helm_bool "auth.ldap.enabled")
AUTH_OPENSHIFT=$(helm_bool "auth.openshift.enabled")
AUTH_BASIC=$(helm_bool "auth.basicAuth.enabled")
AUTH_TOKEN=$(helm_bool "auth.tokenAuth.enabled")

if [ "$AUTH_OIDC" = "true" ]; then
  AUTH_METHOD="OIDC"
  AUTH_DETAILS=$(helm_val "auth.oidcAuth.providerURL" "")
elif [ "$AUTH_LDAP" = "true" ]; then
  AUTH_METHOD="LDAP"
  AUTH_DETAILS=$(helm_val "auth.ldap.host" "")
elif [ "$AUTH_OPENSHIFT" = "true" ]; then
  AUTH_METHOD="OpenShift OAuth"
elif [ "$AUTH_BASIC" = "true" ]; then
  AUTH_METHOD="Basic Auth"
elif [ "$AUTH_TOKEN" = "true" ]; then
  AUTH_METHOD="Token"
fi

# Fallback detection from secrets/configmap
if [ "$AUTH_METHOD" = "none" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
  if $CLI -n "$NAMESPACE" get secret k10-oidc-auth >/dev/null 2>&1; then
    AUTH_METHOD="OIDC"; AUTH_DETAILS="detected from secret"
  elif $CLI -n "$NAMESPACE" get secret k10-htpasswd >/dev/null 2>&1; then
    AUTH_METHOD="Basic Auth"; AUTH_DETAILS="detected from secret"
  fi
  if [ "$AUTH_METHOD" = "none" ] && [ "$PLATFORM" = "OpenShift" ]; then
    _ocp=$(echo "$K10_CM_JSON" | jq -r '.["auth.openshift.enabled"] // empty' 2>/dev/null)
    [ "$_ocp" = "true" ] && AUTH_METHOD="OpenShift OAuth"
  fi
fi

debug "Authentication: $AUTH_METHOD ($AUTH_DETAILS)"

# --- KMS Encryption ---
ENCRYPTION_PROVIDER="none"
ENCRYPTION_DETAILS=""

_enc_aws=$(helm_val "encryption.primaryKey.awsCmkKeyId" "")
_enc_az_url=$(helm_val "encryption.primaryKey.azureKeyVaultURL" "")
_enc_az_key=$(helm_val "encryption.primaryKey.azureKeyVaultKeyName" "")
_enc_vault_path=$(helm_val "encryption.primaryKey.vaultTransitPath" "")

if [ -n "$_enc_aws" ]; then
  ENCRYPTION_PROVIDER="AWS KMS"; ENCRYPTION_DETAILS="CMK configured"
elif [ -n "$_enc_az_url" ]; then
  ENCRYPTION_PROVIDER="Azure Key Vault"; ENCRYPTION_DETAILS="${_enc_az_key:-configured}"
elif [ -n "$_enc_vault_path" ]; then
  ENCRYPTION_PROVIDER="HashiCorp Vault"; ENCRYPTION_DETAILS="transit: $_enc_vault_path"
fi

# Fallback: vault address in configmap
if [ "$ENCRYPTION_PROVIDER" = "none" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
  _vault=$(echo "$K10_CM_JSON" | jq -r '.["vault.address"] // empty' 2>/dev/null)
  [ -n "$_vault" ] && ENCRYPTION_PROVIDER="HashiCorp Vault" && ENCRYPTION_DETAILS="detected"
fi

debug "Encryption: $ENCRYPTION_PROVIDER ($ENCRYPTION_DETAILS)"

# --- FIPS Mode ---
FIPS_ENABLED=$(helm_bool "fips.enabled")
if [ "$FIPS_ENABLED" = "false" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
  _fips=$($CLI -n "$NAMESPACE" get deployment -l component=catalog -o json 2>/dev/null \
    | jq -r '.items[0].spec.template.spec.containers[0].env[]? | select(.name=="K10_FIPS_ENABLED") | .value // empty' 2>/dev/null)
  [ "$_fips" = "true" ] && FIPS_ENABLED="true"
fi
debug "FIPS: $FIPS_ENABLED"

# --- Network Policies ---
NETPOL_ENABLED="false"
_np_helm=$(helm_val "networkPolicy.create" "")
if [ "$_np_helm" = "true" ] || [ "$_np_helm" = "false" ]; then
  NETPOL_ENABLED="$_np_helm"
else
  _np_count=$($CLI -n "$NAMESPACE" get networkpolicies.networking.k8s.io -l "app.kubernetes.io/name=k10" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
  [ -z "$_np_count" ] && _np_count=0
  [ "$_np_count" -gt 0 ] 2>/dev/null && NETPOL_ENABLED="true"
fi
debug "Network Policies: $NETPOL_ENABLED"

# --- SIEM / Audit Logging ---
SIEM_CLUSTER=$(helm_bool "siem.logging.cluster.enabled")
SIEM_S3=$(helm_bool "siem.logging.cloud.awsS3.enabled")

AUDIT_ENABLED="false"
AUDIT_TARGETS=""
if [ "$SIEM_CLUSTER" = "true" ]; then AUDIT_ENABLED="true"; AUDIT_TARGETS="stdout"; fi
if [ "$SIEM_S3" = "true" ]; then
  AUDIT_ENABLED="true"
  [ -n "$AUDIT_TARGETS" ] && AUDIT_TARGETS="${AUDIT_TARGETS}, S3" || AUDIT_TARGETS="S3"
fi

# Fallback: check configmap for siem keys
if [ "$AUDIT_ENABLED" = "false" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
  _siem_check=$(echo "$K10_CM_JSON" | jq -r 'to_entries[] | select(.key | test("siem.*enabled"; "i")) | .value' 2>/dev/null | grep -c "true" || echo "0")
  [ "$_siem_check" -gt 0 ] 2>/dev/null && AUDIT_ENABLED="true" && AUDIT_TARGETS="detected"
fi
debug "Audit Logging: $AUDIT_ENABLED ($AUDIT_TARGETS)"

# --- Custom CA Certificate ---
CUSTOM_CA=$(helm_val "cacertconfigmap.name" "")
if [ -z "$CUSTOM_CA" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
  CUSTOM_CA=$($CLI -n "$NAMESPACE" get deployment -l component=catalog -o json 2>/dev/null \
    | jq -r '.items[0].spec.template.spec.volumes[]? | select(.configMap.name | test("ca|cert|ssl"; "i")) | .configMap.name // empty' 2>/dev/null | head -1)
fi
debug "Custom CA: ${CUSTOM_CA:-none}"

# --- Dashboard Access ---
DASHBOARD_ACCESS="ClusterIP"
DASHBOARD_HOST=""

_ing_count=$($CLI -n "$NAMESPACE" get ingresses.networking.k8s.io --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
[ -z "$_ing_count" ] && _ing_count=0
_route_count=0
[ "$PLATFORM" = "OpenShift" ] && _route_count=$($CLI -n "$NAMESPACE" get routes --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
[ -z "$_route_count" ] && _route_count=0
_extgw=$($CLI -n "$NAMESPACE" get services gateway-ext --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
[ -z "$_extgw" ] && _extgw=0

if [ "$_ing_count" -gt 0 ] 2>/dev/null; then
  DASHBOARD_ACCESS="Ingress"
  DASHBOARD_HOST=$($CLI -n "$NAMESPACE" get ingresses.networking.k8s.io -o jsonpath='{.items[0].spec.rules[0].host}' 2>/dev/null || echo "")
elif [ "$_route_count" -gt 0 ] 2>/dev/null; then
  DASHBOARD_ACCESS="Route"
  DASHBOARD_HOST=$($CLI -n "$NAMESPACE" get routes -o jsonpath='{.items[0].spec.host}' 2>/dev/null || echo "")
elif [ "$_extgw" -gt 0 ] 2>/dev/null; then
  DASHBOARD_ACCESS="External Gateway"
  DASHBOARD_HOST=$(helm_val "externalGateway.fqdn.name" "LoadBalancer")
fi
debug "Dashboard: $DASHBOARD_ACCESS ($DASHBOARD_HOST)"

# --- Concurrency Limiters ---
get_limiter() {
  _h=$(helm_val "limiter.$1" "")
  [ -n "$_h" ] && echo "$_h" && return
  _c=$(echo "$K10_CM_JSON" | jq -r ".\"limiter.$1\" // empty" 2>/dev/null)
  [ -n "$_c" ] && echo "$_c" && return
  echo "$2"
}
LIM_CSI_SNAP=$(get_limiter "csiSnapshotsPerCluster" "10")
LIM_EXPORTS=$(get_limiter "snapshotExportsPerCluster" "10")
LIM_EXPORTS_ACT=$(get_limiter "snapshotExportsPerAction" "3")
LIM_RESTORES=$(get_limiter "volumeRestoresPerCluster" "10")
LIM_RESTORES_ACT=$(get_limiter "volumeRestoresPerAction" "3")
LIM_VM_SNAP=$(get_limiter "vmSnapshotsPerCluster" "1")
LIM_GVB=$(get_limiter "genericVolumeBackupsPerCluster" "10")
LIM_EXEC_REPLICAS=$(get_limiter "executorReplicas" "3")
LIM_EXEC_THREADS=$(get_limiter "executorThreads" "8")
LIM_WL_SNAP=$(get_limiter "workloadSnapshotsPerAction" "5")
LIM_WL_RESTORE=$(get_limiter "workloadRestoresPerAction" "3")
# New in Kasten 9.0.2 (#kasten-v9): caps concurrent volume retirement, which
# competes with backup/export work on the same executor pool.
LIM_VOL_RETIRES=$(get_limiter "volumeRetiresPerCluster" "10")

debug "Limiters: CSI=$LIM_CSI_SNAP Exports=$LIM_EXPORTS VM=$LIM_VM_SNAP Exec=${LIM_EXEC_REPLICAS}x${LIM_EXEC_THREADS} VolRetires=$LIM_VOL_RETIRES"

# --- Timeouts ---
get_timeout() {
  _h=$(helm_val "timeout.$1" "")
  [ -n "$_h" ] && echo "$_h" && return
  _c=$(echo "$K10_CM_JSON" | jq -r ".\"timeout.$1\" // empty" 2>/dev/null)
  [ -n "$_c" ] && echo "$_c" && return
  echo "$2"
}
TO_BP_BACKUP=$(get_timeout "blueprintBackup" "45")
TO_BP_RESTORE=$(get_timeout "blueprintRestore" "600")
TO_BP_HOOKS=$(get_timeout "blueprintHooks" "20")
TO_BP_DELETE=$(get_timeout "blueprintDelete" "45")
TO_WORKER=$(get_timeout "workerPodReady" "15")
TO_JOB=$(get_timeout "jobWait" "600")

# CSI snapshot timeouts, new Helm values in Kasten 9.0 (#kasten-v9). They live
# under `executor.` rather than `timeout.`, so they need their own lookup.
# Surfacing them matters on slow storage backends, where the default 10m/30m is
# the difference between a backup that completes and one that times out.
get_exec_cfg() {
  _h=$(helm_val "executor.$1" "")
  [ -n "$_h" ] && echo "$_h" && return
  _c=$(echo "$K10_CM_JSON" | jq -r ".\"executor.$1\" // empty" 2>/dev/null)
  [ -n "$_c" ] && echo "$_c" && return
  echo "$2"
}
TO_CSI_SNAP_CREATE=$(get_exec_cfg "csiSnapshotCreationTimeout" "10m")
TO_CSI_SNAP_READY=$(get_exec_cfg "csiSnapshotReadyTimeout" "30m")

debug "Timeouts: BP-backup=${TO_BP_BACKUP}m BP-restore=${TO_BP_RESTORE}m worker=${TO_WORKER}m job=${TO_JOB}m csiCreate=${TO_CSI_SNAP_CREATE} csiReady=${TO_CSI_SNAP_READY}"

# --- Datastore Parallelism ---
get_ds() {
  _h=$(helm_val "datastore.$1" "")
  [ -n "$_h" ] && echo "$_h" && return
  _c=$(echo "$K10_CM_JSON" | jq -r ".\"datastore.$1\" // empty" 2>/dev/null)
  [ -n "$_c" ] && echo "$_c" && return
  echo "$2"
}
DS_UPLOADS=$(get_ds "parallelUploads" "8")
DS_DOWNLOADS=$(get_ds "parallelDownloads" "8")
DS_BLK_UPLOADS=$(get_ds "parallelBlockUploads" "8")
DS_BLK_DOWNLOADS=$(get_ds "parallelBlockDownloads" "8")
# Datastore cache sizing, new Helm values in Kasten 9.0.2 (#kasten-v9). Empty
# when unset — reported as "default" rather than inventing a number, since the
# release notes do not document the built-in defaults.
DS_CONTENT_CACHE=$(get_ds "contentCacheSizeMB" "")
DS_METADATA_CACHE=$(get_ds "metadataCacheSizeMB" "")

debug "Datastore: up=$DS_UPLOADS down=$DS_DOWNLOADS blk-up=$DS_BLK_UPLOADS blk-down=$DS_BLK_DOWNLOADS contentCache=${DS_CONTENT_CACHE:-default} metadataCache=${DS_METADATA_CACHE:-default}"

# --- Excluded Applications ---
EXCLUDED_APPS_JSON='[]'
_ea=$(helm_val "excludedApps" "")
if [ -z "$_ea" ]; then
  _ea=$(echo "$K10_CM_JSON" | jq -r '.excludedApps // empty' 2>/dev/null)
fi
if [ -n "$_ea" ]; then
  if echo "$_ea" | jqe 'type == "array"' >/dev/null 2>&1; then
    EXCLUDED_APPS_JSON="$_ea"
  else
    EXCLUDED_APPS_JSON=$(echo "$_ea" | jq -Rc 'split(",") | map(gsub("^ +| +$";""))' 2>/dev/null || echo '[]')
  fi
fi
EXCLUDED_APPS_COUNT=$(_ep "$EXCLUDED_APPS_JSON" | jq 'length' 2>/dev/null || echo "0")
[ -z "$EXCLUDED_APPS_COUNT" ] || [ "$EXCLUDED_APPS_COUNT" = "null" ] && EXCLUDED_APPS_COUNT=0
debug "Excluded apps: $EXCLUDED_APPS_COUNT"

### -------------------------
### Unprotected namespace breakdown: deliberate exclusions vs actionable (P2)
### -------------------------
# "Unprotected" already means "not matched by ANY app policy" (see
# UNPROTECTED_NS_JSON above). On clusters that deliberately opt namespaces
# out of protection — globally via Helm excludedApps, or per-policy via a
# selector NotIn exception (POLICY_EXCLUSIONS_JSON) — most of that count is
# by design, not a gap. Split it so the headline figure is actionable:
#   deliberatelyExcluded = unprotected ns in excludedApps OR any policy's
#                           matchedNamespaces (union, no double-count)
#   actionable            = unprotected minus deliberatelyExcluded
# Computed here because it needs all three inputs: UNPROTECTED_NS_JSON
# (~L1754), POLICY_EXCLUSIONS_JSON (~L1552), and EXCLUDED_APPS_JSON (just
# above) — this is the first point after all three exist.
printf '%s' "${UNPROTECTED_NS_JSON:-[]}" > "$TEMP_DIR/unpbd_unprotected.json"
printf '%s' "${EXCLUDED_APPS_JSON:-[]}" > "$TEMP_DIR/unpbd_excludedapps.json"
printf '%s' "${POLICY_EXCLUSIONS_JSON:-[]}" > "$TEMP_DIR/unpbd_policyexclusions.json"
printf '%s' "${NS_PROTECTION_STATUS:-[]}" > "$TEMP_DIR/unpbd_nsprotection.json"
UNPROTECTED_BREAKDOWN_JSON=$(jq -cn \
  --slurpfile unprotected "$TEMP_DIR/unpbd_unprotected.json" \
  --slurpfile excludedApps "$TEMP_DIR/unpbd_excludedapps.json" \
  --slurpfile policyExclusions "$TEMP_DIR/unpbd_policyexclusions.json" \
  --slurpfile nsProtection "$TEMP_DIR/unpbd_nsprotection.json" \
  '
  ( $unprotected[0] ) as $u |
  ( $excludedApps[0] ) as $ea |
  ( $policyExclusions[0] ) as $pe |
  ( $nsProtection[0] // [] ) as $nsp |
  ( [ $pe[]?.matchedNamespaces[]? ] | unique ) as $polNs |
  # Namespaces with hard evidence of protection: a completed backup or export
  # exists for them. Selector resolution can be wrong; a successful backup
  # cannot (#selector-evidence).
  ( [ $nsp[]? | select((.lastBackup != null) or (.lastExport != null)) | .namespace ] | unique ) as $backedUp |
  {
    total: ($u | length),
    excludedByHelm: ([ $u[] | select(IN($ea[])) ] | length),
    excludedByPolicy: ([ $u[] | select(IN($polNs[])) ] | length),
    deliberatelyExcluded: ([ $u[] | select(IN($ea[]) or IN($polNs[])) ] | length),
    # Reported as unprotected by selector analysis, yet demonstrably backed up.
    # Every entry here is a selector-resolution miss, not a protection gap.
    #
    # Deliberately excluded namespaces are subtracted first, so the three buckets
    # PARTITION $u and the breakdown always reconciles. Counting a namespace that
    # is both Helm-excluded and backed up in both buckets made
    # excluded + backedUp + actionable exceed total (#partition).
    backedUpDespiteSelector: ([ $u[] | select(IN($backedUp[]) and ((IN($ea[]) or IN($polNs[])) | not)) ] | length),
    backedUpDespiteSelectorNamespaces: ([ $u[] | select(IN($backedUp[]) and ((IN($ea[]) or IN($polNs[])) | not)) ] | sort),
    actionable: ([ $u[] | select(((IN($ea[]) or IN($polNs[])) or IN($backedUp[])) | not) ] | length),
    actionableNamespaces: [ $u[] | select(((IN($ea[]) or IN($polNs[])) or IN($backedUp[])) | not) ]
  }
  ' 2>/dev/null) || {
    _jq_fail "unprotected breakdown"
    BRK_STATUS=NOT_ASSESSED
    # Fail safe toward "everything actionable" (pre-fix behaviour) rather than
    # toward "everything excluded" — an error here must never hide real gaps.
    UNPROTECTED_BREAKDOWN_JSON="{\"total\":${UNPROTECTED_COUNT:-0},\"excludedByHelm\":0,\"excludedByPolicy\":0,\"deliberatelyExcluded\":0,\"backedUpDespiteSelector\":0,\"backedUpDespiteSelectorNamespaces\":[],\"actionable\":${UNPROTECTED_COUNT:-0},\"actionableNamespaces\":${UNPROTECTED_NS_JSON:-[]}}"
  }
if ! _ep "$UNPROTECTED_BREAKDOWN_JSON" | jqe '.' >/dev/null 2>&1; then
  BRK_STATUS=NOT_ASSESSED
  UNPROTECTED_BREAKDOWN_JSON="{\"total\":${UNPROTECTED_COUNT:-0},\"excludedByHelm\":0,\"excludedByPolicy\":0,\"deliberatelyExcluded\":0,\"backedUpDespiteSelector\":0,\"backedUpDespiteSelectorNamespaces\":[],\"actionable\":${UNPROTECTED_COUNT:-0},\"actionableNamespaces\":${UNPROTECTED_NS_JSON:-[]}}"
fi

BACKED_UP_DESPITE_SELECTOR_COUNT=$(safe_int "$(_ep "$UNPROTECTED_BREAKDOWN_JSON" | jq '.backedUpDespiteSelector // 0' 2>/dev/null || echo 0)")
# A mismatch here is NOT the same as an unknowable verdict, and the two must not
# be collapsed. Backup evidence RESOLVES the disagreement: those namespaces are
# demonstrably protected, so they leave the actionable count and the verdict can
# still stand on the remainder. PROTECTION_STATUS stays reserved for the cases
# where protection is genuinely not knowable — a selector operator KDL does not
# evaluate, or no namespace inventory at all. The mismatch is still surfaced,
# because a selector that misses hundreds of namespaces is a real finding about
# the ANALYSIS even when the cluster itself is fine.
if [ "$BACKED_UP_DESPITE_SELECTOR_COUNT" -gt 0 ] 2>/dev/null; then
  warn "$BACKED_UP_DESPITE_SELECTOR_COUNT namespace(s) matched no policy selector yet have a completed backup or export."
  warn "They are counted as protected (evidence beats selector inference), not as gaps."
  warn "The policy selectors are worth checking: KDL could not derive this coverage from them."
fi

UNPROTECTED_ACTIONABLE_COUNT=$(_ep "$UNPROTECTED_BREAKDOWN_JSON" | jq '.actionable // 0' 2>/dev/null)
[ -z "$UNPROTECTED_ACTIONABLE_COUNT" ] || [ "$UNPROTECTED_ACTIONABLE_COUNT" = "null" ] && UNPROTECTED_ACTIONABLE_COUNT="${UNPROTECTED_COUNT:-0}"
DELIBERATELY_EXCLUDED_COUNT=$(_ep "$UNPROTECTED_BREAKDOWN_JSON" | jq '.deliberatelyExcluded // 0' 2>/dev/null)
[ -z "$DELIBERATELY_EXCLUDED_COUNT" ] || [ "$DELIBERATELY_EXCLUDED_COUNT" = "null" ] && DELIBERATELY_EXCLUDED_COUNT=0

debug "Unprotected breakdown: total=$UNPROTECTED_COUNT deliberatelyExcluded=$DELIBERATELY_EXCLUDED_COUNT actionable=$UNPROTECTED_ACTIONABLE_COUNT"

# --- GVB Sidecar Injection ---
GVB_SIDECAR=$(helm_bool "injectGenericVolumeBackupSidecar.enabled")
if [ "$GVB_SIDECAR" = "false" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
  _gvb_wh=$($CLI get mutatingwebhookconfigurations.admissionregistration.k8s.io -l "app=k10" -o json 2>/dev/null \
    | jq '[.items[]? | select(.metadata.name | test("generic-volume";"i"))] | length' 2>/dev/null || echo "0")
  [ "$_gvb_wh" -gt 0 ] 2>/dev/null && GVB_SIDECAR="true"
fi
debug "GVB sidecar: $GVB_SIDECAR"

# --- Security Context ---
SC_RUN_AS_USER=$(helm_val "services.securityContext.runAsUser" "")
SC_FS_GROUP=$(helm_val "services.securityContext.fsGroup" "")
if [ -z "$SC_RUN_AS_USER" ]; then
  _sc=$($CLI -n "$NAMESPACE" get deployment -l component=catalog -o json 2>/dev/null \
    | jq '.items[0].spec.template.spec.securityContext // {}' 2>/dev/null || echo '{}')
  SC_RUN_AS_USER=$(echo "$_sc" | jq -r '.runAsUser // "1000"')
  SC_FS_GROUP=$(echo "$_sc" | jq -r '.fsGroup // "1000"')
fi
[ -z "$SC_RUN_AS_USER" ] && SC_RUN_AS_USER="1000"
[ -z "$SC_FS_GROUP" ] && SC_FS_GROUP="1000"
debug "Security context: runAsUser=$SC_RUN_AS_USER fsGroup=$SC_FS_GROUP"

# --- Persistence Sizes ---
PERSIST_SIZE=$(helm_val "global.persistence.size" "20Gi")
PERSIST_CATALOG=$(helm_val "global.persistence.catalog.size" "$PERSIST_SIZE")
PERSIST_JOBS=$(helm_val "global.persistence.jobs.size" "$PERSIST_SIZE")
PERSIST_LOGGING=$(helm_val "global.persistence.logging.size" "$PERSIST_SIZE")
PERSIST_METERING=$(helm_val "global.persistence.metering.size" "2Gi")
PERSIST_SC=$(helm_val "global.persistence.storageClass" "")
debug "Persistence: default=$PERSIST_SIZE catalog=$PERSIST_CATALOG SC=$PERSIST_SC"

# --- Garbage Collector ---
GC_KEEP_MAX=$(helm_val "garbagecollector.keepMaxActions" "1000")
GC_PERIOD=$(helm_val "garbagecollector.daemonPeriod" "21600")
debug "GC: keepMax=$GC_KEEP_MAX period=${GC_PERIOD}s"

# --- Misc Settings ---
CLUSTER_NAME=$(helm_val "clusterName" "")
LOG_LEVEL=$(helm_val "logLevel" "info")
SCC_CREATED="false"
if [ "$PLATFORM" = "OpenShift" ]; then
  SCC_CREATED=$(helm_bool "scc.create")
  if [ "$SCC_CREATED" = "false" ] && [ "$HELM_VALUES_SOURCE" = "none" ]; then
    _scc=$($CLI get securitycontextconstraints.security.openshift.io -o json 2>/dev/null | jq '[.items[]? | select(.metadata.name | test("k10|kasten";"i"))] | length' 2>/dev/null || echo "0")
    [ "$_scc" -gt 0 ] 2>/dev/null && SCC_CREATED="true"
  fi
fi
VAP_ENABLED=$(helm_bool "vap.kastenPolicyPermissions.enabled")

debug "Misc: cluster=$CLUSTER_NAME log=$LOG_LEVEL SCC=$SCC_CREATED VAP=$VAP_ENABLED"

# --- Non-default settings counter ---
NON_DEFAULT_COUNT=0
NON_DEFAULT_ITEMS=""
_nd() {
  [ "$2" != "$3" ] || return 0
  NON_DEFAULT_COUNT=$((NON_DEFAULT_COUNT + 1))
  [ -n "$NON_DEFAULT_ITEMS" ] && NON_DEFAULT_ITEMS="${NON_DEFAULT_ITEMS}, $1" || NON_DEFAULT_ITEMS="$1"
}
_nd "csiSnapshots" "$LIM_CSI_SNAP" "10"
_nd "exports" "$LIM_EXPORTS" "10"
_nd "restores" "$LIM_RESTORES" "10"
_nd "vmSnapshots" "$LIM_VM_SNAP" "1"
_nd "executorReplicas" "$LIM_EXEC_REPLICAS" "3"
_nd "executorThreads" "$LIM_EXEC_THREADS" "8"
_nd "bpBackup" "$TO_BP_BACKUP" "45"
_nd "bpRestore" "$TO_BP_RESTORE" "600"
_nd "workerPod" "$TO_WORKER" "15"
_nd "jobWait" "$TO_JOB" "600"
_nd "uploads" "$DS_UPLOADS" "8"
_nd "downloads" "$DS_DOWNLOADS" "8"
_nd "logLevel" "$LOG_LEVEL" "info"

debug "Non-default settings: $NON_DEFAULT_COUNT ($NON_DEFAULT_ITEMS)"

### -------------------------
### K10 RBAC Inventory (NEW v2.0 - patch 2/7)
### -------------------------
# Inventories ClusterRoles, Roles, ClusterRoleBindings, RoleBindings related
# to K10. Matching: name starts with "k10-" OR label
# `app.kubernetes.io/name`/`helm.sh/chart` references k10/kasten. This is
# what the K10 Helm chart produces.
#
# RBAC requirement note: reading ClusterRoleBindings cluster-wide is NOT
# part of K10's standard ClusterRole. If denied, the corresponding
# *_RBAC_ACCESSIBLE flag is set to "false" and the section degrades
# gracefully — the JSON exposes the access status so consumers can
# distinguish "no bindings" from "could not read bindings".

K10_RBAC_PATTERN="^k10-|^kasten-"

# --- ClusterRoles ---
CR_RAW_VALID=true
if ! jqe '.items' "$TEMP_DIR/clusterroles_raw.json" >/dev/null 2>&1; then
  CR_RAW_VALID=false
fi
if [ "$CR_RAW_VALID" = "true" ]; then
  K10_CLUSTERROLES_JSON=$(jq -c --arg pat "$K10_RBAC_PATTERN" '
    [(.items // [])[]? |
      select(
        (.metadata.name // "" | test($pat)) or
        ((.metadata.labels // {})["app.kubernetes.io/name"] // "" | test("k10|kasten"; "i")) or
        ((.metadata.labels // {})["helm.sh/chart"] // "" | test("k10|kasten"; "i"))
      ) |
      {
        name: .metadata.name,
        # Dumping the full Helm label set per role was pure payload bloat (the
        # same ~8 boilerplate labels on every object). Keep only the one useful
        # signal: whether this is a default K10-managed RBAC object.
        defaultRbacObject: (((.metadata.labels // {})["k10.kasten.io/default-rbac-object"]) == "true"),
        rulesCount: ((.rules // []) | length),
        verbsAll: ([(.rules // [])[]? | select((.verbs // []) | index("*"))] | length > 0),
        resourcesAll: ([(.rules // [])[]? | select((.resources // []) | index("*"))] | length > 0)
      }
    ] // []
  ' "$TEMP_DIR/clusterroles_raw.json" 2>/dev/null || echo '[]')
  CLUSTERROLES_RBAC_ACCESSIBLE="true"
else
  K10_CLUSTERROLES_JSON='[]'
  CLUSTERROLES_RBAC_ACCESSIBLE="false"
fi
if ! _ep "$K10_CLUSTERROLES_JSON" | jqe '.' >/dev/null 2>&1; then
  K10_CLUSTERROLES_JSON='[]'
fi
K10_CLUSTERROLES_COUNT=$(_ep "$K10_CLUSTERROLES_JSON" | jq 'length // 0')
[ -z "$K10_CLUSTERROLES_COUNT" ] && K10_CLUSTERROLES_COUNT=0

debug "K10 ClusterRoles: $K10_CLUSTERROLES_COUNT (RBAC accessible: $CLUSTERROLES_RBAC_ACCESSIBLE)"

# --- ClusterRoleBindings ---
# A binding is "K10-related" if EITHER:
#   (a) its name matches the k10-/kasten- pattern, OR
#   (b) its roleRef.name matches a K10 ClusterRole we just inventoried
CRB_RAW_VALID=true
if ! jqe '.items' "$TEMP_DIR/clusterrolebindings_raw.json" >/dev/null 2>&1; then
  CRB_RAW_VALID=false
fi

# Build the list of K10 ClusterRole names for cross-reference
K10_CR_NAMES=$(_ep "$K10_CLUSTERROLES_JSON" | jq -c '[.[].name] // []')
if ! _ep "$K10_CR_NAMES" | jqe '.' >/dev/null 2>&1; then
  K10_CR_NAMES='[]'
fi

if [ "$CRB_RAW_VALID" = "true" ]; then
  K10_CRB_JSON=$(jq -c --arg pat "$K10_RBAC_PATTERN" --argjson k10cr "$K10_CR_NAMES" '
    [(.items // [])[]? |
      . as $item |
      (($item.metadata.name // "") | test($pat)) as $nameMatch |
      ($item.roleRef.name // "") as $rn |
      select($nameMatch or ($k10cr | index($rn))) |
      {
        name: $item.metadata.name,
        roleRef: (($item.roleRef.kind // "") + "/" + (($item.roleRef.name // ""))),
        subjects: [($item.subjects // [])[]? | {
          kind: (.kind // ""),
          name: (.name // ""),
          namespace: (.namespace // null)
        }]
      }
    ] // []
  ' "$TEMP_DIR/clusterrolebindings_raw.json" 2>/dev/null || echo '[]')
  CRB_RBAC_ACCESSIBLE="true"
else
  K10_CRB_JSON='[]'
  CRB_RBAC_ACCESSIBLE="false"
fi
if ! _ep "$K10_CRB_JSON" | jqe '.' >/dev/null 2>&1; then
  K10_CRB_JSON='[]'
fi
K10_CRB_COUNT=$(_ep "$K10_CRB_JSON" | jq 'length // 0')
[ -z "$K10_CRB_COUNT" ] && K10_CRB_COUNT=0

debug "K10 ClusterRoleBindings: $K10_CRB_COUNT (RBAC accessible: $CRB_RBAC_ACCESSIBLE)"

# --- Roles (namespace-scoped) ---
ROLES_RAW_VALID=true
if ! jqe '.items' "$TEMP_DIR/roles_raw.json" >/dev/null 2>&1; then
  ROLES_RAW_VALID=false
fi
if [ "$ROLES_RAW_VALID" = "true" ]; then
  K10_ROLES_JSON=$(jq -c --arg pat "$K10_RBAC_PATTERN" '
    [(.items // [])[]? |
      select(
        (.metadata.name // "" | test($pat)) or
        ((.metadata.labels // {})["app.kubernetes.io/name"] // "" | test("k10|kasten"; "i")) or
        ((.metadata.labels // {})["helm.sh/chart"] // "" | test("k10|kasten"; "i"))
      ) |
      {
        name: .metadata.name,
        namespace: .metadata.namespace,
        rulesCount: ((.rules // []) | length)
      }
    ] // []
  ' "$TEMP_DIR/roles_raw.json" 2>/dev/null || echo '[]')
  ROLES_RBAC_ACCESSIBLE="true"
else
  K10_ROLES_JSON='[]'
  ROLES_RBAC_ACCESSIBLE="false"
fi
if ! _ep "$K10_ROLES_JSON" | jqe '.' >/dev/null 2>&1; then
  K10_ROLES_JSON='[]'
fi
K10_ROLES_COUNT=$(_ep "$K10_ROLES_JSON" | jq 'length // 0')
[ -z "$K10_ROLES_COUNT" ] && K10_ROLES_COUNT=0

# --- RoleBindings (namespace-scoped) ---
RB_RAW_VALID=true
if ! jqe '.items' "$TEMP_DIR/rolebindings_raw.json" >/dev/null 2>&1; then
  RB_RAW_VALID=false
fi

K10_ROLE_NAMES=$(_ep "$K10_ROLES_JSON" | jq -c '[.[].name] // []')
if ! _ep "$K10_ROLE_NAMES" | jqe '.' >/dev/null 2>&1; then
  K10_ROLE_NAMES='[]'
fi

if [ "$RB_RAW_VALID" = "true" ]; then
  K10_RB_JSON=$(jq -c --arg pat "$K10_RBAC_PATTERN" \
    --argjson k10cr "$K10_CR_NAMES" \
    --argjson k10r "$K10_ROLE_NAMES" '
    [(.items // [])[]? |
      . as $item |
      (($item.metadata.name // "") | test($pat)) as $nameMatch |
      ($item.roleRef.name // "") as $rn |
      select($nameMatch or ($k10cr | index($rn)) or ($k10r | index($rn))) |
      {
        name: $item.metadata.name,
        namespace: $item.metadata.namespace,
        roleRef: (($item.roleRef.kind // "") + "/" + (($item.roleRef.name // ""))),
        subjects: [($item.subjects // [])[]? | {
          kind: (.kind // ""),
          name: (.name // ""),
          namespace: (.namespace // null)
        }]
      }
    ] // []
  ' "$TEMP_DIR/rolebindings_raw.json" 2>/dev/null || echo '[]')
  RB_RBAC_ACCESSIBLE="true"
else
  K10_RB_JSON='[]'
  RB_RBAC_ACCESSIBLE="false"
fi
if ! _ep "$K10_RB_JSON" | jqe '.' >/dev/null 2>&1; then
  K10_RB_JSON='[]'
fi
K10_RB_COUNT=$(_ep "$K10_RB_JSON" | jq 'length // 0')
[ -z "$K10_RB_COUNT" ] && K10_RB_COUNT=0

debug "K10 Roles: $K10_ROLES_COUNT | RoleBindings: $K10_RB_COUNT"

# --- Aggregate: unique subjects across CRB + RB ---
# Deduplicate by kind/name/namespace tuple. Counts by kind for quick reading.
printf '%s' "${K10_CRB_JSON:-[]}" > "$TEMP_DIR/rbac_k10crb.json"
printf '%s' "${K10_RB_JSON:-[]}" > "$TEMP_DIR/rbac_k10rb.json"
ALL_RBAC_SUBJECTS=$(jq -c -n \
  --slurpfile crb "$TEMP_DIR/rbac_k10crb.json" \
  --slurpfile rb "$TEMP_DIR/rbac_k10rb.json" '
  ( $crb[0] ) as $crb |
  ( $rb[0] ) as $rb |
  ([($crb // [])[].subjects[]?] + [($rb // [])[].subjects[]?])
  | unique_by([.kind, .name, (.namespace // "")])
' 2>/dev/null) || { _jq_fail "K10 RBAC subjects"; ALL_RBAC_SUBJECTS='[]'; }

if ! _ep "$ALL_RBAC_SUBJECTS" | jqe '.' >/dev/null 2>&1; then
  ALL_RBAC_SUBJECTS='[]'
fi

RBAC_SUBJECTS_TOTAL=$(_ep "$ALL_RBAC_SUBJECTS" | jq 'length // 0')
[ -z "$RBAC_SUBJECTS_TOTAL" ] && RBAC_SUBJECTS_TOTAL=0
RBAC_USERS=$(_ep "$ALL_RBAC_SUBJECTS" | jq '[.[] | select(.kind == "User")] | length // 0')
[ -z "$RBAC_USERS" ] && RBAC_USERS=0
RBAC_GROUPS=$(_ep "$ALL_RBAC_SUBJECTS" | jq '[.[] | select(.kind == "Group")] | length // 0')
[ -z "$RBAC_GROUPS" ] && RBAC_GROUPS=0
RBAC_SAS=$(_ep "$ALL_RBAC_SUBJECTS" | jq '[.[] | select(.kind == "ServiceAccount")] | length // 0')
[ -z "$RBAC_SAS" ] && RBAC_SAS=0

debug "K10 RBAC subjects: $RBAC_SUBJECTS_TOTAL total ($RBAC_USERS users, $RBAC_GROUPS groups, $RBAC_SAS SAs)"

# --- Overall RBAC accessibility flag ---
# Used for human output to tell user what was reachable
if [ "$CLUSTERROLES_RBAC_ACCESSIBLE" = "true" ] && \
   [ "$CRB_RBAC_ACCESSIBLE" = "true" ] && \
   [ "$ROLES_RBAC_ACCESSIBLE" = "true" ] && \
   [ "$RB_RBAC_ACCESSIBLE" = "true" ]; then
  RBAC_FULLY_ACCESSIBLE="true"
else
  RBAC_FULLY_ACCESSIBLE="false"
fi

debug "RBAC fully accessible: $RBAC_FULLY_ACCESSIBLE"

### -------------------------
### Best Practices Assessment
### -------------------------
# DR Assessment — carry the effective KDR verdict (#13) so JSON/HTML/text agree.
# Only ENABLED passes; CONFIGURED_INCOMPLETE / CONFIGURED_NOT_HEALTHY /
# NOT_ENABLED each fail the (critical) check with an accurate label.
BP_DR_STATUS="$KDR_STATUS"

# Immutability Assessment
# Counts protectionPeriod-based profiles (object store / Veeam Vault) AND
# hardened VBR repositories (#kasten-v9) — the latter carry immutability
# without ever exposing a protectionPeriod field.
if [ "$IMMUTABLE_PROFILES_TOTAL" -gt 0 ]; then
  BP_IMMUTABILITY_STATUS="ENABLED"
else
  BP_IMMUTABILITY_STATUS="NOT_CONFIGURED"
fi

# PolicyPresets Assessment
if [ "$PRESETS_READ_OK" = false ]; then
  BP_PRESETS_STATUS="NOT_ASSESSED"
elif [ "$PRESET_COUNT" -gt 0 ]; then
  BP_PRESETS_STATUS="IN_USE"
else
  BP_PRESETS_STATUS="NOT_USED"
fi

# Monitoring Assessment
# Remote write is reported alongside this (monitoring.prometheusRemoteWrite) but
# deliberately does NOT change the verdict: it is an optional centralised-
# monitoring integration, not a requirement for K10 monitoring to be working.
# Folding it in downgraded every existing install from ENABLED to PARTIAL with
# nothing changed on the cluster, which kdl-diff.sh scores as a regression.
if [ "$PROMETHEUS_ENABLED" = "true" ]; then
  BP_MONITORING_STATUS="ENABLED"
else
  BP_MONITORING_STATUS="NOT_ENABLED"
fi

# Resource Limits Assessment (NEW v1.5)
if [ "$K10_CONTAINERS_WITHOUT_LIMITS" -eq 0 ] 2>/dev/null && [ "$K10_CONTAINERS_WITH_LIMITS" -gt 0 ] 2>/dev/null; then
  BP_RESOURCES_STATUS="CONFIGURED"
else
  BP_RESOURCES_STATUS="PARTIAL"
fi

# Namespace Protection Assessment (NEW v1.5)
# P2b: if the cluster-wide "list namespaces" RBAC probe was denied, the
# namespace inventory is empty, so UNPROTECTED_COUNT is 0 for the wrong
# reason (no visibility, not full coverage). Report NOT_ASSESSED instead of
# the misleading COMPLETE false positive.
# P2 (report-accuracy): the third branch drives off UNPROTECTED_ACTIONABLE_COUNT
# rather than the raw UNPROTECTED_COUNT, so namespaces deliberately excluded
# via Helm excludedApps or a policy-level selector exception no longer read
# as "gaps". UNPROTECTED_COUNT itself is untouched and still reported as the
# raw total elsewhere.
# v2.2.0 (#selector-labels): a fourth input. When a policy selector uses an
# operator KDL does not evaluate, coverage is unknowable and must not be
# published as GAPS_DETECTED — that would invent gaps out of a selector KDL
# simply failed to read. It ranks below COMPLETE, because a COMPLETE verdict
# here is backed by positive evidence (every unmatched namespace is either
# deliberately excluded or has a completed backup), which no unresolved
# selector can contradict.
# #58: with a PARTIAL policy set, a gap may be a namespace that a policy we
# could not read protects. GAPS_DETECTED is the dangerous direction (a false
# alarm), so it goes to NOT_ASSESSED. COMPLETE stays: it rests on the policies
# and backups that WERE seen, and an unseen policy can only add protection.
PROTECTION_POLICY_SET_PARTIAL=false
if [ "$POLICY_COLLECTION_PARTIAL" = "true" ] && [ "$HAS_CATCHALL_POLICY" != "true" ] \
   && [ "${UNPROTECTED_ACTIONABLE_COUNT:-$UNPROTECTED_COUNT}" -gt 0 ] 2>/dev/null; then
  PROTECTION_POLICY_SET_PARTIAL=true
  PROTECTION_STATUS="NOT_ASSESSED"
fi
# A failed unprotected-namespace computation leaves the list empty, which is not
# COMPLETE: UNP_STATUS says so.
if [ "$RBAC_NS_DENIED" = "true" ] || [ "${UNP_STATUS:-OK}" = "NOT_ASSESSED" ]; then
  BP_COVERAGE_STATUS="NOT_ASSESSED"
elif [ "$HAS_CATCHALL_POLICY" = "true" ] || [ "${UNPROTECTED_ACTIONABLE_COUNT:-$UNPROTECTED_COUNT}" -eq 0 ]; then
  BP_COVERAGE_STATUS="COMPLETE"
elif [ "${PROTECTION_STATUS:-OK}" = "NOT_ASSESSED" ]; then
  BP_COVERAGE_STATUS="NOT_ASSESSED"
else
  BP_COVERAGE_STATUS="GAPS_DETECTED"
fi

# VM Protection Assessment (NEW v1.7)
if [ "$TOTAL_VMS" -gt 0 ]; then
  if [ "$UNPROTECTED_VM_COUNT" -eq 0 ]; then
    BP_VM_PROTECTION_STATUS="COMPLETE"
  elif [ "$VM_POLICY_COUNT" -gt 0 ] || [ "$VM_COVERED_BY_NS_POLICY" -gt 0 ] 2>/dev/null; then
    BP_VM_PROTECTION_STATUS="PARTIAL"
  else
    BP_VM_PROTECTION_STATUS="NOT_CONFIGURED"
  fi
else
  BP_VM_PROTECTION_STATUS="N/A"
fi
# A failed coverage computation leaves every VM "unprotected", which is not a finding
# about the cluster.
if [ "${VMC_STATUS:-OK}" = "NOT_ASSESSED" ] && [ "$TOTAL_VMS" -gt 0 ] 2>/dev/null; then
  BP_VM_PROTECTION_STATUS="NOT_ASSESSED"
fi
# #58: PARTIAL / NOT_CONFIGURED claim that VMs lack a policy; with a partial
# policy set the policy may be one we could not read.
if [ "$POLICY_COLLECTION_PARTIAL" = "true" ] \
   && { [ "$BP_VM_PROTECTION_STATUS" = "PARTIAL" ] || [ "$BP_VM_PROTECTION_STATUS" = "NOT_CONFIGURED" ]; }; then
  BP_VM_PROTECTION_STATUS="NOT_ASSESSED"
fi

# BP-VM-CONSISTENCY (NEW v2.2.0, #kasten-v9): VM RestorePoints captured
# crash-consistent rather than application-consistent. Kasten quiesces the
# guest via the QEMU guest agent and falls back to a crash-consistent snapshot
# when the freeze is unavailable or times out — silently. A crash-consistent
# copy still restores, but the application inside the guest may need its own
# recovery, which is why this belongs in the report rather than in a log.
if [ "$(_ep "$VM_RP_CONSISTENCY" | jq '.total // 0')" -eq 0 ] 2>/dev/null; then
  BP_VM_CONSISTENCY_STATUS="N/A"
elif [ "$VM_RP_CRASH_CONSISTENT" -gt 0 ] 2>/dev/null; then
  BP_VM_CONSISTENCY_STATUS="WARN"
else
  BP_VM_CONSISTENCY_STATUS="OK"
fi

debug "Best Practices - DR: $BP_DR_STATUS, Immutability: $BP_IMMUTABILITY_STATUS, Resources: $BP_RESOURCES_STATUS, VM: $BP_VM_PROTECTION_STATUS"

# Authentication Assessment (NEW v1.8)
if [ "$AUTH_METHOD" != "none" ]; then
  BP_AUTH_STATUS="CONFIGURED"
else
  BP_AUTH_STATUS="NOT_CONFIGURED"
fi

# KMS Encryption Assessment (NEW v1.8) - informational/optional
if [ "$ENCRYPTION_PROVIDER" != "none" ]; then
  BP_ENCRYPTION_STATUS="CONFIGURED"
else
  BP_ENCRYPTION_STATUS="NOT_CONFIGURED"
fi

# Audit Logging Assessment (NEW v1.8)
if [ "$AUDIT_ENABLED" = "true" ]; then
  BP_AUDIT_STATUS="ENABLED"
else
  BP_AUDIT_STATUS="NOT_ENABLED"
fi

debug "Best Practices v1.8 - Auth: $BP_AUTH_STATUS, KMS Encryption: $BP_ENCRYPTION_STATUS, Audit: $BP_AUDIT_STATUS"

### -------------------------
### Additional Best Practices (NEW v1.9)
### -------------------------
# Excludes system policies (DR + reports) by reusing APP_POLICIES_JSON.

# BP-RET-HIGH: snapshot retention > 7 (excessive simultaneous snapshots
# impact source storage I/O and capacity)
# v1.9.1: threshold raised from > 2 (which was too sensitive — flagged
# every standard DAILY=7 setup) to > 7 (matches the typical maximum
# weekly retention for legitimate daily-policy use). Empirical threshold;
# consult Kasten K10 documentation for backend-specific sizing guidance.
HIGH_SNAP_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -c '
  [.items[]?
    | select([.spec.actions[]?.action] | index("backup"))
    | . as $p
    | (.spec.retention // {} | to_entries | map(.value) | map(select(type == "number")))
    | select((. | length) > 0 and (max > 7))
    | {name: $p.metadata.name, max: max}
  ]
' 2>/dev/null || echo '[]')
HIGH_SNAP_COUNT=$(safe_int "$(_ep "$HIGH_SNAP_POLICIES" | jq 'length // 0')")

# BP-RET-ZERO: snapshot retention == 0 on all keys (no fast local recovery)
ZERO_SNAP_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -c '
  [.items[]?
    | select([.spec.actions[]?.action] | index("backup"))
    | . as $p
    | (.spec.retention // {} | to_entries | map(.value) | map(select(type == "number")))
    | select((. | length) == 0 or (all(. == 0)))
    | $p.metadata.name
  ]
' 2>/dev/null || echo '[]')
ZERO_SNAP_COUNT=$(safe_int "$(_ep "$ZERO_SNAP_POLICIES" | jq 'length // 0')")

# BP-EXPORT-NORET: export action without explicit .retention (silently inherits
# snapshot retention, often involuntary).
# v2.2.0 (#kasten-v9): `all` -> `any`. With Kasten 9.0 additional export, a
# policy can carry two export actions; if only one declares retention the
# other still silently inherits the snapshot retention. The `all` form passed
# such a policy as compliant, hiding exactly the case the check exists for.
EXPORT_NO_RETENTION_POLICIES=$(_ep "$APP_POLICIES_JSON" | jq -c '
  [.items[]?
    | select([.spec.actions[]?.action] | index("export"))
    | . as $p
    | select(
        ([.spec.actions[] | select(.action == "export") | .retention // null] | any(. == null))
      )
    | $p.metadata.name
  ]
' 2>/dev/null || echo '[]')
EXPORT_NO_RETENTION_COUNT=$(safe_int "$(_ep "$EXPORT_NO_RETENTION_POLICIES" | jq 'length // 0')")

# #58: for the four "no policy does X" checks, a finding on the policies that
# were read stays a finding; a clean OK, though, claims something about every
# policy and is only true on a complete set -- so with a partial set it is
# NOT_ASSESSED, never OK.
if [ "$HIGH_SNAP_COUNT" -gt 0 ]; then
  BP_SNAP_RETENTION_HIGH_STATUS="WARN"
elif [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
  BP_SNAP_RETENTION_HIGH_STATUS="NOT_ASSESSED"
else
  BP_SNAP_RETENTION_HIGH_STATUS="OK"
fi

if [ "$ZERO_SNAP_COUNT" -gt 0 ]; then
  BP_SNAP_RETENTION_ZERO_STATUS="WARN"
elif [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
  BP_SNAP_RETENTION_ZERO_STATUS="NOT_ASSESSED"
else
  BP_SNAP_RETENTION_ZERO_STATUS="OK"
fi

if [ "$EXPORT_NO_RETENTION_COUNT" -gt 0 ]; then
  BP_EXPORT_RETENTION_STATUS="WARN"
elif [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
  BP_EXPORT_RETENTION_STATUS="NOT_ASSESSED"
else
  BP_EXPORT_RETENTION_STATUS="OK"
fi

# BP-CLUSTER-SCOPED: at least one policy backing up cluster-scoped resources
# Kasten exposes the cluster-scoped resources as a pseudo-application whose
# appNamespace is "<k10 namespace>-cluster" (not a real namespace). A policy
# selecting it (matchNames, matchExpressions In, or matchLabels) backs them up.
HAS_CLUSTER_SCOPED_POLICY=$(_ep "$APP_POLICIES_JSON" | jq -r --arg clns "${NAMESPACE}-cluster" '
  [.items[]?
    # App-scoped policies (outside the K10 namespace) protect their own
    # namespace only, never cluster-scoped resources.
    | select(.kdlAppScoped != true)
    | select(
        (.spec.selector.matchLabels["k10.kasten.io/appType"] // "") == "cluster"
        or
        ([.spec.actions[]? | (.backupParameters.includeClusterResources // false)] | any)
        or
        ((.spec.selector.matchNames // []) | index($clns) != null)
        or
        (.spec.selector.matchLabels["k10.kasten.io/appNamespace"] // "") == $clns
        or
        ([.spec.selector.matchExpressions[]?
          | select(.key == "k10.kasten.io/appNamespace" and .operator == "In")
          | (.values // [])[]] | index($clns) != null)
      )
    | .metadata.name
  ] | length > 0
' 2>/dev/null || echo "false")

if [ "$HAS_CLUSTER_SCOPED_POLICY" = "true" ]; then
  BP_CLUSTER_SCOPED_STATUS="CONFIGURED"
elif [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
  # #58: "no policy backs up cluster-scoped resources" is unknowable on a
  # partial set.
  BP_CLUSTER_SCOPED_STATUS="NOT_ASSESSED"
else
  BP_CLUSTER_SCOPED_STATUS="NOT_CONFIGURED"
fi

# BP-NO-EXPORT-LIST: status reflects presence of policies-without-export
if [ "$POLICIES_NO_EXPORT_COUNT" -gt 0 ]; then
  BP_NO_EXPORT_STATUS="WARN"
elif [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
  BP_NO_EXPORT_STATUS="NOT_ASSESSED"
else
  BP_NO_EXPORT_STATUS="OK"
fi

debug "Best Practices v1.9 - SnapHigh: $BP_SNAP_RETENTION_HIGH_STATUS ($HIGH_SNAP_COUNT), SnapZero: $BP_SNAP_RETENTION_ZERO_STATUS ($ZERO_SNAP_COUNT), ExportNoRet: $BP_EXPORT_RETENTION_STATUS ($EXPORT_NO_RETENTION_COUNT), ClusterScoped: $BP_CLUSTER_SCOPED_STATUS, NoExport: $BP_NO_EXPORT_STATUS ($POLICIES_NO_EXPORT_COUNT)"

# BP-K10-PVC-RWO (NEW): access mode + backend shape of the PVCs the Kasten Helm
# chart creates for K10's own services (catalog, jobs, logging, metering,
# prometheus).
#
# Every one of those volumes is mounted by exactly one pod. Kubernetes happily
# binds them ReadWriteMany, and it "works", so RWX is a common accident when a
# shared-filesystem class is the cluster default. It buys nothing and costs
# something:
#   - none of these services is designed to share a volume, so the extra POSIX
#     permission and file-locking semantics of a shared filesystem are pure
#     overhead;
#   - the catalog is a file-backed database. On CephFS it has been observed to
#     keep a stale advisory lock across a K10 upgrade: the new catalog pod
#     cannot open the database, and clearing the lock needs backend-side
#     intervention that is not discoverable from Kubernetes.
# Recommendation: ReadWriteOnce, on a StorageClass that provisions a block
# device (ceph-rbd rather than ceph-fs, managed disk rather than Azure Files,
# EBS rather than EFS).
#
# SCOPE - this is the whole difficulty of the check. Other PVCs live in the K10
# namespace and some of them REQUIRE RWX: a FileStore location profile is a
# shared export target, mounted by every worker pod at once. Flagging those
# would be a false positive on a correct configuration. Two guards:
#   1. only PVCs created by the Kasten Helm chart are assessed - identified by
#      Helm ownership of the K10 release (the release name is learned from the
#      chart labels, not hardcoded), with the canonical K10 PVC names as a
#      fallback for installs whose labels were stripped (operator/OLM);
#   2. any PVC referenced by a profile CR is excluded outright, even if it
#      somehow matched guard 1.
# Everything skipped is still reported, with the reason, under `excluded` -
# scoping down silently would hide the very PVCs a reader would ask about.
#
# No new RBAC: reuses the cluster-wide PVC list already fetched, and falls back
# to the namespace-scoped read the catalog-PVC lookup already performs.
K10_PVC_SOURCE="cluster-wide"
K10_PVCS_RAW=$(jq -c --arg ns "$NAMESPACE" \
  '{items: [((.items // [])[]? | select(.metadata.namespace == $ns))]}' \
  "$TEMP_DIR/pvcs_raw.json" 2>/dev/null || echo '{"items":[]}')
if ! _ep "$K10_PVCS_RAW" | jqe '.items' >/dev/null 2>&1; then
  K10_PVCS_RAW='{"items":[]}'
fi
if [ "$(_ep "$K10_PVCS_RAW" | jq '.items | length')" -eq 0 ]; then
  K10_PVCS_RAW=$(safe_json "$($CLI -n "$NAMESPACE" get pvc -o json 2>/dev/null)")
  K10_PVC_SOURCE="namespace-scoped"
fi

# PVCs a profile points at. A FileStore location profile names its claim here;
# it is a shared export target and RWX on it is correct, not a finding. Deep
# scan rather than a fixed path: the nesting of the FileStore block differs
# between versions, and any claim a profile references is a data target
# whatever the field is called.
K10_PROFILE_PVC_NAMES=$(_ep "$PROFILES_JSON" | jq -c '
  [ .items[]?
    | (.spec // {})
    | .. | objects
    | (.claimName? // .persistentVolumeClaimName? // .pvcName? // empty)
    | select(type == "string" and . != "")
  ] | unique
' 2>/dev/null) || { _jq_fail "profile-referenced PVC names"; K10_PROFILE_PVC_NAMES='[]'; }
if ! _ep "$K10_PROFILE_PVC_NAMES" | jqe '.' >/dev/null 2>&1; then
  K10_PROFILE_PVC_NAMES='[]'
fi

# Backend shape is a THREE-state answer, because name-based classification can
# only ever recognise what it has been told about (the same caveat kdl-rbac.yaml
# already records for csidrivers). A provisioner in neither list is reported as
# unknown - never as "dedicated", which would assert a block device KDL never
# verified and hand a green pass to WekaFS, FSx, Dell Isilon or NetApp ontap-nas.
K10_PVC_SHARED_RE='cephfs|ceph-fs|nfs|azurefile|file\.csi\.azure|efs\.csi|elasticfilesystem|glusterfs|quobyte|filestore|smb\.csi|juicefs|manila|weka|beegfs|lustre|gpfs|spectrumscale|vast|isilon|powerscale|oci-fss|ontap-nas'
# Provisioners positively known to hand out a block device. Deliberately narrow:
# anything absent is "unknown", not "fine". csi.trident.netapp.io is absent on
# purpose - the same driver serves NAS and SAN, so the name cannot decide.
K10_PVC_BLOCK_RE='ebs\.csi\.aws|disk\.csi\.azure|pd\.csi\.storage\.gke|rbd|cinder|vsphere|longhorn|linstor|topolvm|openebs|local-path|no-provisioner|pxd\.portworx|powerstore|powermax|vxflexos|pure-csi|hpe|zfs'

K10_PVC_CLASSIFIED=$(_ep "$K10_PVCS_RAW" | jq -c \
  --slurpfile sc "$TEMP_DIR/sc_raw.json" \
  --arg sharedRe "$K10_PVC_SHARED_RE" \
  --arg blockRe "$K10_PVC_BLOCK_RE" \
  --argjson profilePvcs "$K10_PROFILE_PVC_NAMES" '
  ( ($sc[0].items) // [] ) as $scs |
  ( [ $scs[]
      | select((.metadata.annotations["storageclass.kubernetes.io/is-default-class"] // "false") == "true")
    ] | first ) as $defaultSc |
  ( [ "catalog-pv-claim", "jobs-pv-claim", "logging-pv-claim",
      "metering-pv-claim", "prometheus-server" ] ) as $canonical |
  ( [ (.items // [])[]? ] ) as $pvcs |
  # Helm release that owns the K10 chart, learned from whichever PVC still
  # carries the chart identity. Not hardcoded to "k10": the release name is a
  # user choice at install time.
  ( [ $pvcs[]
      | select(
          (((.metadata.labels // {})["helm.sh/chart"] // "") | test("^k10-"))
          or (((.metadata.labels // {}).app // "") == "k10")
          or (((.metadata.labels // {})["app.kubernetes.io/name"] // "") == "k10")
        )
      | ( (.metadata.labels // {}).release
          // (.metadata.labels // {})["app.kubernetes.io/instance"]
          // (.metadata.annotations // {})["meta.helm.sh/release-name"] )
      | select(type == "string" and . != "")
    ] | first ) as $release |
  [ $pvcs[]
    | . as $pvc
    | ( $pvc.metadata.labels // {} ) as $l
    | ( $pvc.metadata.annotations // {} ) as $a
    | ( $l.release // $l["app.kubernetes.io/instance"] // $a["meta.helm.sh/release-name"] // null ) as $pvcRelease
    | ( ($l.heritage // "") == "Helm"
        or ($l["app.kubernetes.io/managed-by"] // "") == "Helm"
        or ($a["meta.helm.sh/release-name"] // "") != "" ) as $isHelm
    | ( $pvc.spec.storageClassName
        // $a["volume.beta.kubernetes.io/storage-class"] ) as $scName
    | ( if $scName == null then $defaultSc
        else ( [ $scs[] | select(.metadata.name == $scName) ] | first )
        end ) as $scObj
    | ( $scObj.provisioner // null ) as $prov
    | {
        name: $pvc.metadata.name,
        accessModes: ($pvc.spec.accessModes // []),
        volumeMode: ($pvc.spec.volumeMode // "Filesystem"),
        capacity: ($pvc.status.capacity.storage // $pvc.spec.resources.requests.storage // "N/A"),
        phase: ($pvc.status.phase // "Unknown"),
        storageClass: ($scName // ($defaultSc.metadata.name // null)),
        storageClassFromDefault: ($scName == null),
        provisioner: $prov,
        rwx: ((($pvc.spec.accessModes // []) | index("ReadWriteMany")) != null),
        # true / false / null, where null means "not determined" - either the
        # StorageClass could not be read, or its provisioner is in neither list.
        # Asserting false on an unrecognised name would overstate compliance.
        sharedFilesystemBackend: (
          if $prov == null then null
          else ( ($prov | ascii_downcase) as $p
                 | if ($p | test($sharedRe))
                      or (($scObj.parameters.sharedv4 // "") == "true") then true
                   elif ($p | test($blockRe)) then false
                   else null end )
          end
        ),
        origin: (
          if ($release != null and $isHelm and $pvcRelease == $release) then "helm"
          # Fallback ONLY when Helm ownership could not be established at all.
          # Reached while $release resolves, the name list would pull in a PVC
          # Kasten does not own - a standalone Prometheus release in this
          # namespace owns a "prometheus-server" PVC too.
          elif ($release == null and ($canonical | index($pvc.metadata.name))) then "known-name"
          else "other" end
        ),
        profileReferenced: (($profilePvcs | index($pvc.metadata.name)) != null)
      }
    | .assessed = ((.origin != "other") and (.profileReferenced | not))
    | .excludedReason = (
        if .assessed then null
        elif .profileReferenced then "referenced by a location profile (FileStore export targets are shared on purpose - RWX is expected)"
        else "not created by the Kasten Helm chart - out of scope for this check"
        end
      )
  ] | sort_by(.name)
' 2>/dev/null) || { _jq_fail "K10 infrastructure volumes"; K10_PVC_CLASSIFIED='[]'; }
if ! _ep "$K10_PVC_CLASSIFIED" | jqe '.' >/dev/null 2>&1; then
  K10_PVC_CLASSIFIED='[]'
fi

K10_INFRA_VOLUMES=$(_ep "$K10_PVC_CLASSIFIED" | jq -c '
  [ .[] | select(.assessed)
    | del(.assessed, .excludedReason, .profileReferenced) ]' 2>/dev/null || echo '[]')
K10_PVC_EXCLUDED=$(_ep "$K10_PVC_CLASSIFIED" | jq -c '
  [ .[] | select(.assessed | not)
    | {name, accessModes, storageClass, origin, reason: .excludedReason} ]' 2>/dev/null || echo '[]')

K10_PVC_TOTAL=$(safe_int "$(_ep "$K10_INFRA_VOLUMES" | jq 'length // 0')")
K10_PVC_EXCLUDED_COUNT=$(safe_int "$(_ep "$K10_PVC_EXCLUDED" | jq 'length // 0')")
K10_PVC_RWX_COUNT=$(safe_int "$(_ep "$K10_INFRA_VOLUMES" | jq '[.[] | select(.rwx)] | length // 0')")
K10_PVC_SHARED_FS_COUNT=$(safe_int "$(_ep "$K10_INFRA_VOLUMES" | jq '[.[] | select(.sharedFilesystemBackend == true)] | length // 0')")
K10_PVC_UNKNOWN_SC_COUNT=$(safe_int "$(_ep "$K10_INFRA_VOLUMES" | jq '[.[] | select(.provisioner == null)] | length // 0')")
# Provisioner readable but in neither list. Disjoint from the count above; the
# two together are every volume whose backend shape KDL did not determine.
K10_PVC_UNKNOWN_BACKEND_COUNT=$(safe_int "$(_ep "$K10_INFRA_VOLUMES" | jq '[.[] | select(.provisioner != null and .sharedFilesystemBackend == null)] | length // 0')")
K10_PVC_BACKEND_UNASSESSED=$((K10_PVC_UNKNOWN_SC_COUNT + K10_PVC_UNKNOWN_BACKEND_COUNT))
# How the assessed set was identified - "known-name" means the Helm labels were
# absent and the canonical name list carried the scoping, which is weaker.
K10_PVC_SCOPE=$(_ep "$K10_INFRA_VOLUMES" | jq -r '
  if length == 0 then "none"
  elif ([.[].origin] | index("helm")) then
    (if ([.[].origin] | index("known-name")) then "helm-release+known-name" else "helm-release" end)
  else "known-name" end' 2>/dev/null || echo "none")

K10_PVC_FINDINGS=$(_ep "$K10_INFRA_VOLUMES" | jq -c '
  [ .[]
    | select(.rwx or (.sharedFilesystemBackend == true))
    | {
        name, accessModes, storageClass, provisioner, rwx, sharedFilesystemBackend,
        reasons: (
          [ (if .rwx then "ReadWriteMany on a single-writer volume - ReadWriteOnce is sufficient" else empty end),
            (if .sharedFilesystemBackend == true then "shared-filesystem backend - prefer a StorageClass backed by a block device" else empty end)
          ]
        )
      }
  ]
' 2>/dev/null) || { _jq_fail "K10 infrastructure volume findings"; K10_PVC_FINDINGS='[]'; }
if ! _ep "$K10_PVC_FINDINGS" | jqe '.' >/dev/null 2>&1; then
  K10_PVC_FINDINGS='[]'
fi

if [ "$K10_PVC_TOTAL" -eq 0 ]; then
  # No Helm-created PVC visible in the K10 namespace: RBAC denied both reads,
  # or the K10 services use storage KDL cannot attribute. Not a pass.
  BP_K10_PVC_ACCESS_STATUS="NOT_ASSESSED"
elif [ "$K10_PVC_RWX_COUNT" -gt 0 ] || [ "$K10_PVC_SHARED_FS_COUNT" -gt 0 ]; then
  BP_K10_PVC_ACCESS_STATUS="WARN"
elif [ "$K10_PVC_BACKEND_UNASSESSED" -gt 0 ]; then
  # Access mode is clean, but the backend shape - the signal that matters most
  # in practice - was not determined for every volume. Reporting OK here would
  # assert block-backed storage KDL never saw. NOT_ASSESSED, per the convention.
  BP_K10_PVC_ACCESS_STATUS="NOT_ASSESSED"
else
  BP_K10_PVC_ACCESS_STATUS="OK"
fi

debug "K10 infra volumes ($K10_PVC_SOURCE, scope: $K10_PVC_SCOPE): $K10_PVC_TOTAL assessed, $K10_PVC_EXCLUDED_COUNT excluded, RWX: $K10_PVC_RWX_COUNT, shared-fs: $K10_PVC_SHARED_FS_COUNT, unknown SC: $K10_PVC_UNKNOWN_SC_COUNT, unknown backend: $K10_PVC_UNKNOWN_BACKEND_COUNT -> $BP_K10_PVC_ACCESS_STATUS"

### -------------------------
### Storage Repository Maintenance Status (NEW v2.4)
### -------------------------
# Query StorageRepository /details endpoint to get full maintenance info (not quick).
# Reports the last run we have evidence SUCCEEDED, its real execution window,
# and the configured interval. Days without a SUCCESSFUL full maintenance after
# which a repository is stale -- not days since the newest recorded timestamp,
# which a failed run leaves behind too.
STORAGE_REPO_MAINTENANCE_THRESHOLD_DAYS=7
# Days without a data write after which a repository is treated as inactive.
# Deliberately NOT the staleness threshold: 7 days is a plausible backup
# cadence, so a weekly-protected application would read as abandoned. 30 is
# past any normal schedule, which is the point -- this only ever DOWNGRADES a
# finding, so the cost of being wrong is a warning where a critical was
# earned, and the threshold is set where that is unlikely.
STORAGE_REPO_INACTIVE_THRESHOLD_DAYS=30

# The stranded-content floor for a repository K10 has parked: 1 GB, or a
# quarter of the physical total across every repository, whichever is
# smaller. Below it, garbage left in a parked repository is not worth a line
# -- without a floor, 43 of 44 warnings on a 162-repository cluster were under
# 100 MB. Decimal gigabytes, as the report prints them.
STORAGE_REPO_STRANDED_FLOOR_BYTES=1000000000
STORAGE_REPO_STRANDED_ESTATE_FRACTION=0.25

# ---- K10 maintenance preconditions ------------------------------------------
# Two cluster-wide switches sit above every per-repository decision below, and
# neither is visible on a StorageRepository:
#   k10-dr-remove-to-get-ownership  every Kasten DR restore places it before the
#       restored catalog comes up. While it exists the repositories service
#       processes NO repository: no maintenance, no storage scan, nothing
#       written to processResults -- whose history on a restored cluster is the
#       SOURCE cluster, and can look fresh -- and no timer. Policies keep
#       running, so exports keep adding data nobody maintains.
#   k10-features backgroundMaintenanceRun  mounted as a file, and the KEY is
#       the switch: its presence enables background maintenance whatever its
#       value; only its absence leaves every repository on storage scans.
# Read once, here, whether or not any repository exists.
#
# Presence is proven by the object, never by an exit status: the fixture shim
# answers any read with an empty list and exit 0, and a proxy can do the same,
# so exit 0 alone would put every cluster under the block. NotFound is the only
# proof of absence. Anything else -- Forbidden, a timeout, an unexpected body --
# is "not checked", with the reason, and is never read as absent. The reason is
# the server status word only: the full message names the caller identity.
_sr_cm_reason() {  # $1 = the stderr of the read
  if grep -q '^Error from server (' "$1" 2>/dev/null; then
    sed -n 's/^Error from server (\([A-Za-z]*\)).*/\1/p' "$1" | head -1
  elif grep -qi 'unable to connect\|connection refused\|no such host' "$1" 2>/dev/null; then
    printf 'the API server could not be reached'
  elif grep -qi 'timeout\|timed out\|deadline exceeded' "$1" 2>/dev/null; then
    printf 'the read timed out'
  else
    printf 'the read failed'
  fi
}
# Sets _cm_state (found, absent or unknown), _cm_json and _cm_reason.
_sr_read_cm() {
  _cm_json=""; _cm_reason=""; _cm_state="unknown"
  _cm_err="$TEMP_DIR/sr_cm_$1.err"
  if _cm_json=$($CLI -n "$NAMESPACE" get configmap "$1" -o json 2>"$_cm_err"); then
    # shellcheck disable=SC2016 # jq program in single quotes (jqe wraps jq -e)
    if _ep "$_cm_json" | jqe --arg n "$1" '(.kind == "ConfigMap") and (.metadata.name == $n)' >/dev/null 2>&1; then
      _cm_state="found"
    else
      _cm_json=""; _cm_reason="the read returned something other than the ConfigMap"
    fi
  elif grep -q 'NotFound' "$_cm_err" 2>/dev/null; then
    _cm_json=""; _cm_state="absent"
  else
    _cm_json=""; _cm_reason=$(_sr_cm_reason "$_cm_err")
  fi
}
_sr_read_cm k10-dr-remove-to-get-ownership
case "$_cm_state" in
  found)  SR_DRBLOCK_PRESENT=true; SR_DRBLOCK_REASON=""
          SR_DRBLOCK_CREATED=$(_ep "$_cm_json" | jq -r '.metadata.creationTimestamp // empty' 2>/dev/null) ;;
  absent) SR_DRBLOCK_PRESENT=false; SR_DRBLOCK_CREATED=""; SR_DRBLOCK_REASON="" ;;
  *)      SR_DRBLOCK_PRESENT=null; SR_DRBLOCK_CREATED=""; SR_DRBLOCK_REASON="$_cm_reason" ;;
esac
# NotFound is NOT "disabled" here: Helm always creates k10-features, so its
# absence means an unusual install, and reading it as "maintenance off" would
# quieten every failure on a cluster whose maintenance may be running.
_sr_read_cm k10-features
case "$_cm_state" in
  found)  SR_FEAT_CM_FOUND=true; SR_FEAT_REASON=""
          SR_FEAT_PRESENT=$(_ep "$_cm_json" | jq -r 'if ((.data // {}) | has("backgroundMaintenanceRun")) then "true" else "false" end' 2>/dev/null)
          SR_FEAT_VALUE=$(_ep "$_cm_json" | jq -r '.data.backgroundMaintenanceRun // empty' 2>/dev/null) ;;
  absent) SR_FEAT_CM_FOUND=false; SR_FEAT_PRESENT=null; SR_FEAT_VALUE=""; SR_FEAT_REASON="ConfigMap k10-features not found" ;;
  *)      SR_FEAT_CM_FOUND=null; SR_FEAT_PRESENT=null; SR_FEAT_VALUE=""; SR_FEAT_REASON="$_cm_reason" ;;
esac
case "$SR_FEAT_PRESENT" in true|false) ;; *) SR_FEAT_PRESENT=null ;; esac
debug "Storage repository: DR ownership block=$SR_DRBLOCK_PRESENT, backgroundMaintenanceRun key=$SR_FEAT_PRESENT"

# Read raw StorageRepository list
STORAGE_REPO_MAINTENANCE_RAW=$(cat "$TEMP_DIR/storagerepositories_raw.json" 2>/dev/null)

# Extract repository names from raw list
REPO_NAMES=$(_ep "$STORAGE_REPO_MAINTENANCE_RAW" | jq -r '.items[]?.metadata.name' 2>/dev/null)
REPO_NAMES_COUNT=$(_ep "$REPO_NAMES" | grep -c . 2>/dev/null || true)
[ -z "$REPO_NAMES_COUNT" ] && REPO_NAMES_COUNT=0
debug "Storage repository: Found $REPO_NAMES_COUNT repositories"
[ -n "$REPO_NAMES" ] && debug "First repo: $(echo "$REPO_NAMES" | head -1)"

_sr_list_readable() {
  [ -s "$1" ] || return 1
  jqe 'has("items")' < "$1" >/dev/null 2>&1
}
# Where each profile points NOW, so a repository can be compared against it.
# A profile name surviving is not the same as that profile still pointing at
# the repository: repointing a profile at a new bucket (or a new FileStore
# path) strands every repository created against the old one, and maintenance
# on those can never succeed again. Name-only matching answers "yes, the
# profile exists" for all of them.
#
# Measured on a 162-repository cluster: 5 repositories differ from their
# profile, and all 5 are FAILING_STALE -- no healthy repository differs. Two
# profiles, two different fields: one was moved to a different object-store
# bucket, the other kept its FileStore claim and moved only its path prefix.
# Both had to be compared to catch both.
#
# The path is READ for comparison and never published: it carries the K10
# cluster UUID. Only a boolean leaves the tool.
if _sr_list_readable "$TEMP_DIR/profiles_raw.json"; then
  STORAGE_REPO_PROFILE_LOCS=$(_ep "$PROFILES_JSON" | jq -c '[.items[]?
    | select(.metadata.name != null)
    | {key: .metadata.name,
       value: ((.spec.locationSpec // {}) as $l
               | {type:   ($l.type // null),
                  bucket: ($l.objectStore.name // null),
                  claim:  ($l.fileStore.claimName // null),
                  path:   ($l.fileStore.path // null)})}]
    | from_entries' 2>/dev/null) || STORAGE_REPO_PROFILE_LOCS=null
else
  STORAGE_REPO_PROFILE_LOCS=null
fi
[ -n "$STORAGE_REPO_PROFILE_LOCS" ] || STORAGE_REPO_PROFILE_LOCS=null

# The live UID of every namespace, so a volumedata repository can be checked
# against the namespace it was created for. A volumedata repository is keyed by
# namespace UID and profile -- its path ends in repo/<namespace UID>/ -- so
# deleting a namespace and recreating it under the same name strands the old
# repository behind an identical appName label. The label cannot see that; the
# UID can.
#
# From the namespace list already fetched for the coverage sections: no new
# call and no new RBAC. Readability is decided at the raw file, as for the
# profile list, so a denied read stays null instead of becoming "no namespaces",
# which would call every volumedata repository orphaned.
#
# Handed to the per-repository filter as a FILE, not an argument: one entry per
# namespace, and a single argument over 128KB (MAX_ARG_STRLEN) would make every
# /details call fail and every repository vanish from the report (P8).
if _sr_list_readable "$TEMP_DIR/namespaces_raw.json"; then
  jq -c '[.items[]?
    | select((.metadata.name | type) == "string" and (.metadata.uid | type) == "string")
    | {key: .metadata.name, value: .metadata.uid}] | from_entries' \
    "$TEMP_DIR/namespaces_raw.json" > "$TEMP_DIR/sr_ns_uids.json" 2>/dev/null \
    || printf 'null\n' > "$TEMP_DIR/sr_ns_uids.json"
else
  printf 'null\n' > "$TEMP_DIR/sr_ns_uids.json"
fi
jqe 'type == "object" or type == "null"' "$TEMP_DIR/sr_ns_uids.json" >/dev/null 2>&1 \
  || printf 'null\n' > "$TEMP_DIR/sr_ns_uids.json"


# The /details program is ~65 KB: it goes to a file and is read with `jq -f`, never passed as an
# argument (Linux caps ONE argument at 131072 bytes, macOS does not, so the failure would
# only ever show on a user's Linux host; check-argsize.sh measures what is left). The
# file exists before the first call, so the background subshells below read it like any
# other path of $TEMP_DIR.
cat > "$TEMP_DIR/sr_details.jq" <<'KDL_SR_DETAILS_JQ'
        # RFC3339Nano tolerance: status.details.kopiaMeta is Kopia's own struct
        # passed through, not a metav1.Time, so Go emits fractional seconds
        # whenever they are non-zero - per cluster, not per edge case. Without
        # this, strptime errors inside the object constructor and jq emits
        # NOTHING for the repo: it vanishes from the report with no warning.
        def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else . end;
        def ts_epoch: ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime;
        # Per-value, never per-object. A single bad timestamp must cost one
        # entry, not the whole array and not the repository.
        def ts_try: (try ts_epoch catch null);
        # Go duration string -> seconds, for metav1.Duration fields. Returns
        # null on anything it cannot parse rather than a partial number: a
        # fabricated timeout is worse than an absent one.
        #
        # capture() on a non-matching string emits NOTHING, and `try` does not
        # catch that - `try` catches errors, and a non-match is not an error. A
        # key whose value emits nothing makes the entire object emit nothing
        # (`jq -n "{a:1, b:empty}"` prints nothing at all), so an unexpected
        # timeout format would have dropped the whole repository from the
        # report. Collecting into an array turns "no match" into [] and keeps
        # the object intact. Third occurrence of this shape in this section -
        # the others were max-of-all-null reaching todate.
        def go_duration:
          if type != "string" then null
          else
            ([ capture("^(?<h>[0-9]+(\\.[0-9]+)?h)?(?<m>[0-9]+(\\.[0-9]+)?m)?(?<s>[0-9]+(\\.[0-9]+)?s)?$") ]) as $m
            | if ($m | length) == 0 then null
              else ($m[0]) as $c
                | if ($c.h == null) and ($c.m == null) and ($c.s == null) then null
                  else (try (
                          ((($c.h // "0h") | rtrimstr("h") | tonumber) * 3600)
                          + ((($c.m // "0m") | rtrimstr("m") | tonumber) * 60)
                          + ((($c.s // "0s") | rtrimstr("s") | tonumber))
                        ) catch null)
                  end
              end
          end;
        # Cluster-supplied text, published in the JSON and rendered in the
        # HTML. The report states outright that endpoints and paths are not
        # collected, because a path is k10/<cluster-uuid>/... and an endpoint
        # names the provider -- and these strings carry both: Kopia reports
        # "unable to open repository s3://bucket/k10/<uuid>/... : NoSuchBucket".
        # Collecting the bucket NAME while publishing the same bucket URL
        # inside an error message is the claim and its counterexample in one
        # object. The host and the UUID go; the rest of the message stays,
        # because for a launch failure it is the most actionable line in the
        # report.
        def redact_err:
          if type == "string" then
            (gsub("(?<s>[a-zA-Z][a-zA-Z0-9+.-]*)://(?<h>[^/[:space:]]+)"; "\(.s)://HOST")
             | gsub("(?<u>[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})"; "UUID")
             | gsub("(?<a>[0-9]{1,3}(\\.[0-9]{1,3}){3})(:[0-9]+)?"; "IP")
             | if (length > 300) then (.[0:300] + "...") else . end)
          else . end;

        (if ($nsUidsF | length) > 0 then $nsUidsF[0] else null end) as $nsUids |

        # The aggregate results of full maintenance, capped at 5. Sorted by
        # completedTime rather than trusted by position (P7): newest-first was
        # observed, and nothing in the payload states it. null when the list is
        # absent, which is a different answer from present and empty.
        (.status.details.kopiaMeta.maintenanceRun.recentResults) as $mrRaw |
        (if ($mrRaw | type) != "array" then null
         else [ $mrRaw[] | select(type == "object")
                | . + { _c: (.completedTime | ts_try), _sch: (.scheduledTime | ts_try) } ]
              | sort_by(._c)
         end) as $mrResults |
        # Newest by completedTime. Where no completedTime parses at all, the
        # first entry, which is what this read before it was sorted.
        (if ($mrResults == null) or (($mrResults | length) == 0) then null
         elif ([ $mrResults[] | select(._c != null) ] | length) == 0 then $mrResults[0]
         else $mrResults[-1] end) as $lastFullRun |
        (.status.details.kopiaMeta.maintenanceInfo) as $mi |

        # "runs absent" and "runs present but empty" are different answers. The
        # first means we could not see the task history; the second means no
        # task ever ran. Collapsing them would let an unreadable repository
        # render as one that has never been maintained.
        (($mi | type) == "object" and ($mi | has("runs"))) as $hasRuns |
        (($mi.runs // {}) | to_entries) as $runEntries |

        # ok is THREE-state: absent success must not read as failure, the same
        # rule this section applies to taskHistoryAvailable and
        # lastRunComplete.
        #
        # This is a DEFENSIVE guard, not a live feature. Watched against a real
        # maintenance run on Kasten 9.0.5: the StorageRepository object is
        # written atomically at completion. Throughout a six-minute run the
        # object did not change at all - no procedure record, no task records,
        # and never a task entry carrying a start without an end. So no partial
        # record exists to observe today, and lastRunInProgress below cannot
        # fire on this version. It stays because a future version writing
        # progress incrementally must not be read as a failure.
        #
        # The authoritative in-progress signal is the owner pod
        # (<storageRepoName>-owner, deleted on completion), not this field.
        [ $runEntries[] as $t | $t.value[]? |
          { task: $t.key, s: (.start | ts_try), e: ((.end // .start) | ts_try),
            ok: (if (.success == true) then true
                 elif (.success == false) then false
                 else null end),
            err: .error }
        ] as $allExecs |
        ([ $allExecs[] | select(.s == null) ] | length) as $tsUnparsed |
        ([ $allExecs[] | select(.s != null) ] | sort_by(.s)) as $execs |

        # Group task executions into maintenance runs by their own timestamps.
        # Never against K10 timestamps: those come from a different writer, and
        # on a cluster with node clock skew the two disagreed by ~7 minutes
        # while the tasks within a run stayed consistent with each other.
        #
        # The gap is measured from the previous task ENDING to the next task
        # STARTING, not start-to-start. Maintenance can run for days on a large
        # repository, and a single task carries that duration: a start-to-start
        # rule would exceed any threshold mid-run and shred one long run into
        # several partial ones, each missing most of its tasks, each scoring
        # incomplete - a false failure on exactly the repositories where
        # maintenance is slowest. End-to-start is indifferent to task duration.
        # Measured over 209 executions: end-to-start within a run has a median
        # of 1s while the gap between runs is 88047s, so the two scales are
        # four orders of magnitude apart and the threshold is not delicate.
        #
        # A repeated task name is the second boundary. When a run takes longer
        # than the maintenance interval, runs follow each other with no idle
        # time and no gap to find - but each task appears at most once per run
        # (verified: zero duplicates across all 24 runs of the DR repository),
        # so seeing a task again means a new run has started.
        (reduce $execs[] as $r ([];
           if (length == 0) then [[$r]]
           else
             (.[-1]) as $cur
             | ([ $cur[] | (.e // .s) ] | max) as $curEnd
             | (if (($r.s - $curEnd) > 900)
                     or (([ $cur[].task ] | index($r.task)) != null)
                then . + [[$r]]
                else (.[0:-1] + [($cur + [$r])])
                end)
           end)) as $allRuns |
        # A QUICK maintenance cycle is not a full run. On an epoch repository
        # it is compact-single-epoch and advance-epoch and nothing else, and
        # Kopia names its other quick tasks quick-*. K10 runs only full
        # maintenance (maintenance run --full), so a quick cycle means another
        # client ran maintenance here -- and judged as a full run it would
        # score short every time, a failure invented out of a task shape. Held
        # apart from every full-run judgement below, and reported on its own.
        # A full run always starts with snapshot-gc, so no abort can take
        # this shape.
        def quick_cycle($cl):
          ([ $cl[].task ] | unique) as $t
          | (($t | length) > 0)
            and ((($t | map(select(startswith("quick-"))) | length) > 0)
                 or ($t | all(. == "compact-single-epoch" or . == "advance-epoch")));
        ([ $allRuns[] | select(quick_cycle(.)) ]) as $quickRuns |
        ([ $allRuns[] | select(quick_cycle(.) | not) ]) as $observedRuns |
        ($observedRuns | length) as $nObserved |

        # Derive the expected task shape from the repository own history rather
        # than a hard-coded list: task sets vary with the Kopia index format,
        # and full-delete-blobs / full-rewrite-contents alternate day by day, so
        # any fixed list marks half the healthy runs incomplete. Tasks present
        # in >=90% of observed runs are expected; the alternating pair sits near
        # 50% and drops out on its own.
        #
        # BOTH ends are excluded from the calibration window.
        #
        # The OLDEST is a repository first full maintenance, which legitimately
        # carries a smaller task set: full-drop-deleted-content does not run
        # then, because nothing has been marked deleted yet. Verified on all 5
        # repositories of the live cluster - each oldest run starts within
        # minutes of metadata.creationTimestamp, has 8 tasks instead of 9, and
        # is the only run in its repository missing that task. Including it
        # would drag the task below the threshold on a 6-run repository
        # (5/6 = 83%) and quietly weaken the floor from 8 tasks to 7.
        #
        # The NEWEST is the run under test: leaving it in lets a failing run
        # lower the bar for itself. Measured on the abort fixture, the floor
        # collapsed from 8 tasks to 2 and a 3-task aborted run scored
        # "complete" - and a repository failing every night would erode the bar
        # to nothing, which is exactly the case this check exists to catch.
        (if $nObserved >= 3 then $observedRuns[1:-1] else [] end) as $calib |
        (if ($calib | length) >= 2 then
           ($calib | length) as $n |
           ([ $calib[] | ([ .[].task ] | unique) ] | flatten | group_by(.)
            | map(select((length / $n) >= 0.9) | .[0])) as $set |
           # An empty floor is not a floor: complete() would find nothing
           # missing and pass every run, including a one-task abort. Two
           # calibration runs sharing no task names put every task at 50% and
           # produce exactly that. No floor means no claim, same as too little
           # history.
           (if ($set | length) > 0 then $set else null end)
         else null end) as $expected |

        (if $nObserved > 0 then $observedRuns[-1] else null end) as $newest |
        # The oldest run was held out of the calibration window because its
        # task set is legitimately smaller (see above), so judging it against a
        # floor derived without it marks a healthy first maintenance
        # incomplete. On a young repository that is the only success it has:
        # the run drops out of $goodRuns, daysSinceLastSuccess goes null, and a
        # warning becomes FAILING_STALE - a CRITICAL earned by arithmetic
        # rather than by anything the repository did. It also holds whether or
        # not the map is truly untruncated, since a short oldest cluster is a
        # history boundary either way. Exempt it from the test for the same
        # reason it was exempt from the floor. Identity comparison rather than
        # an index: every call site gets it, and two runs cannot be equal when
        # each task carries its own timestamps.
        (if $nObserved >= 3 then $observedRuns[0] else null end) as $oldest |
        # null, not false: with too little history to calibrate we do not know
        # whether a run was complete, and guessing false would invent a failure.
        def complete($cl):
          if ($expected == null) or ($cl == null) then null
          elif ($oldest != null) and ($cl == $oldest) then null
          else (([ $cl[].task ] | unique) as $have
                | ([ $expected[] | select(. as $t | $have | index($t) | not) ] | length) == 0)
          end;
        # Latest instant in a run. Prefers task end times but falls back to
        # start times, because .e is allowed to be null - an `end` that fails
        # to parse while `start` parses fine - whereas .s is guaranteed
        # non-null, unparseable starts having been filtered out before
        # grouping. Without the fallback, a run whose end timestamps are all
        # unparseable makes max return null, todate then raises, and since the
        # per-repo call is `jq -c ... 2>/dev/null` the repository is dropped
        # from the report with no warning at all. That is f15f962 exactly,
        # through a different timestamp.
        def run_end($cl):
          ([ $cl[].e | select(. != null) ]) as $ends |
          if ($ends | length) > 0 then ($ends | max) else ([ $cl[].s ] | max) end;

        (if $newest == null then [] else ([ $newest[] | select(.ok == false) | .task ] | unique) end) as $failedTasks |
        (if $newest == null then 0 else ([ $newest[] | select(.ok == null) ] | length) end) as $unfinished |

        # --- the exit-0 record: the runs Kopia itself called a success --------
        #
        # maintenanceRun.recentResults gains an entry ONLY after an exit-0
        # `kopia maintenance run --full` (maintenance_run.go:54-59). A failure
        # appends nothing, so the previous success keeps its timestamp -- which
        # is why the newest timestamp was never proof of anything. The five
        # retained entries are not shared with StorageScan and are never
        # evicted by it.
        #
        # Each entry is matched to the full run it describes: the one whose end
        # is nearest its completedTime, within half an hour. Two writers, so the
        # match carries slack -- they sat seven minutes apart on a live cluster
        # with node clock skew -- and runs a day apart cannot reach each other
        # through it.
        ([ ($mrResults // [])[] | select(._c != null) ]) as $exit0 |
        def nearest_run($c):
          ([ $observedRuns[] | . as $cl
             | ((run_end($cl) - $c) | if . < 0 then -. else . end) as $d
             | select($d <= 1800) | {cl: $cl, d: $d} ]
           | sort_by(.d)) as $near
          | if ($near | length) > 0 then $near[0].cl else null end;
        ([ $exit0[] | { c: ._c, run: nearest_run(._c) } ]) as $exit0Matched |
        ([ $exit0Matched[] | .run | select(. != null) ]) as $exit0Runs |
        def exit0_matched($cl): ($cl != null) and (([ $exit0Runs[] | select(. == $cl) ] | length) > 0);
        # A run Kopia exited 0 on with no task in it reporting failure. It can
        # still be SHORT of the task floor, and that is not an abort: Kopia
        # propagates any task failure as a non-zero exit, so a short exit-0
        # run is a conditional task Kopia chose to skip -- full-rewrite-contents
        # and full-delete-blobs alternate, full-drop-deleted-content waits for
        # two GC runs far enough apart -- or a floor derived from too little
        # history. Neither changes what a reader should do.
        def exit0_ok($cl):
          exit0_matched($cl) and (([ $cl[] | select(.ok != true) ] | length) == 0);
        # An exit-0 entry the task history does not support: no run in its
        # window, or the run in it carries a failed task. Kopia exits 0 on
        # neither, so the record and the tasks describe different things. Only
        # judged where the task history is readable and reaches back to the
        # entry; null where it cannot be judged.
        (if ($hasRuns | not) or ($tsUnparsed > 0) or (($exit0 | length) == 0) then null
         else ([ $exit0Matched[]
                 | select(((.run == null)
                           and (($nObserved == 0) or (.c >= ($observedRuns[0][0].s - 1800))))
                          or ((.run != null) and (([ .run[] | select(.ok == false) ] | length) > 0))) ]
               | length)
         end) as $exit0Unsupported |

        # A run counts as a success when nothing in it failed, nothing is still
        # running, and it is either complete or one Kopia exited 0 on. A run
        # that is short and was NOT exited 0 on is an abort: Kopia was stopped
        # partway -- a timeout, an OOM kill -- before it could exit at all.
        # completedTime alone never implies success, and a fresh one on an
        # aborted run is the impossible shape the cross-check above rejects.
        ([ $observedRuns[] | select((([ .[] | select(.ok != true) ] | length) == 0)
                                and ((complete(.) != false) or exit0_ok(.))) ]) as $goodRuns |
        (if ($goodRuns | length) > 0 then run_end($goodRuns[-1]) else null end) as $lastGoodEpoch |

        # Consecutive bad runs, counted newest-first. Reported as a floor rather
        # than a total: on this cluster maintenanceInfo.runs held each
        # repository complete history (oldest run within minutes of
        # creationTimestamp on all 5), but the deepest sample was only 24 runs,
        # so a cap above that would not have shown. Do not promise exactness
        # from evidence that cannot rule it out.
        # Only an explicit failure or a short run Kopia did not exit 0 on counts
        # as bad. A run still in flight is not a failure and must not extend
        # the streak, and neither is a short run Kopia called a success.
        ([ ($observedRuns | reverse)[] | ((([ .[] | select(.ok == false) ] | length) > 0)
                                      or ((complete(.) == false) and (exit0_ok(.) | not))) ]) as $badFlags |
        (($badFlags | length) - ($badFlags | until((length == 0) or (.[0] != true); .[1:]) | length)) as $consecFail |

        # Sort by startTime; do not trust position. recentResults was observed
        # newest-first, but nothing in the payload states it and the list is
        # shared with StorageScan.
        ([ (.status.processResults.recentResults // [])[]
           | select(.procedure == "MaintenanceRun")
           | . + { _s: (.startTime | ts_try) } | select(._s != null) ] | sort_by(._s)) as $mruns |
        (if ($mruns | length) > 0 then $mruns[-1] else null end) as $mrun |
        # The newest procedure that SUCCEEDED, which is not the newest
        # procedure. A repository whose last attempt failed last night but
        # succeeded the night before has a success 1 day old; keying the
        # success clock off $mrun alone cannot see it, because $mrun failed.
        # That is the whole of the FAILING vs FAILING_STALE distinction for
        # a repository with no task history, and getting it wrong earns a
        # CRITICAL where a warning is due.
        ([ $mruns[] | select(.succeeded == true) ]
         | if length > 0 then .[-1] else null end) as $mrunOk |
        # Select the inner command by desc, never by index: the command list
        # varies between runs and MaintenanceInfo can appear twice.
        (if $mrun == null then null
         else ([ $mrun.commandResults[]? | select(.desc == "MaintenanceRun") ]
               | if length > 0 then .[-1] else null end) end) as $mcmd |

        # The observed run that the newest procedure record describes, which is
        # NOT necessarily the newest run: on a busy repository the surviving
        # MaintenanceRun record can be hours older than the latest task
        # activity, so comparing the procedure verdict against the newest
        # cluster would compare two different runs.
        #
        # The window carries deliberate slack. Procedure timestamps and task
        # timestamps come from different writers, and on a cluster with node
        # NTP drift the two sat several minutes apart for the same run. Runs
        # are a day apart, so slack far exceeding the skew still cannot reach
        # a neighbouring run.
        (if ($mrun == null) or (($mrun.endTime | ts_try) == null) then null
         else
           ($mrun._s) as $ps
           | ($mrun.endTime | ts_try) as $pe
           | ([ $observedRuns[]
                | select(((.[0].s) <= ($pe + 1800)) and ((run_end(.)) >= ($ps - 1800))) ]
              | if length > 0 then .[-1] else null end)
         end) as $procRun |

        # Consecutive failed MaintenanceRun procedures, newest first. The
        # task-derived count cannot see these at all: a launch failure runs no
        # task, so a repository that has failed ten times in a row reports zero
        # failures from task evidence. A floor, not a total - the list is capped
        # and shared with StorageScan.
        ([ ($mruns | reverse)[] | (.succeeded != true) ]) as $procBadFlags |
        (($procBadFlags | length)
         - ($procBadFlags | until((length == 0) or (.[0] != true); .[1:]) | length)) as $procConsecFail |

        # --- the K10 scheduler rules, mirrored ------------------------------
        #
        # Two rules in the K10 repositories service decide whether a repository
        # gets a maintenance timer at all, and both read only what this payload
        # carries. Reproduced here as the service computes them, including the
        # comparisons across writers it makes, because the question is what
        # K10 decided -- not whether its decision was wise.
        #
        # This payload IS the view the service decides from. So a list that is
        # absent is what the service sees as empty, and is evaluated as empty,
        # and an absent timestamp is a zero time to it, which is never after a
        # write. null only where this filter cannot see what the service sees:
        # the write cannot be dated, or a timestamp that is present will not
        # parse. A rule we could not evaluate must never read as one that did
        # not fire.
        ((.status.details.modifiedTime // null) | ts_try) as $writeEpoch |
        def unparsed($v): ($v != null) and (($v | ts_try) == null);

        # PARK (helpers.go:124-179). Five aggregate results scheduled at or
        # after the last write, and every task execution since the earliest of
        # them succeeded: the service stops scheduling the repository until it
        # is written to again. Healthy by design, not a stall. all() over no
        # executions is true, as it is in the service.
        (if $writeEpoch == null then null
         elif ([ ($mrResults // [])[] | select(unparsed(.scheduledTime)) ] | length) > 0 then null
         else ([ ($mrResults // [])[] | select((._sch != null) and (._sch >= $writeEpoch)) ] | length)
         end) as $resultsSinceWrite |
        (if $resultsSinceWrite == null then null
         elif $resultsSinceWrite < 5 then false
         elif ([ $runEntries[] | .value[]? | select(unparsed(.start)) ] | length) > 0 then null
         else ([ ($mrResults // [])[] | select((._sch != null) and (._sch >= $writeEpoch)) | ._sch ] | min) as $from
              | ([ $allExecs[] | select((.s != null) and (.s >= $from)) | (.ok == true) ] | all)
         end) as $k10Parked |

        # START-UP SKIP (helpers.go:181-203, read by repoHasBeenErroring at
        # repository_manager_init.go:118-121). When the ten retained process
        # results are all failures started at or after the last write, a
        # restart of the service skips the repository -- whether or not it
        # holds a timer. At or after: the service compares with !Before, so a
        # result started in the same second as the write counts.
        # One give-up episode fills exactly ten entries. Every procedure counts,
        # StorageScan included, and an absent succeeded is a failure, as a Go
        # bool is. Fewer than ten retained results cannot meet it.
        ([ (.status.processResults.recentResults // [])[]? ]) as $prAll |
        (if $writeEpoch == null then null
         elif ([ $prAll[] | select(unparsed(.startTime)) ] | length) > 0 then null
         elif ($prAll | length) < 10 then false
         else ([ ($prAll | map({ ok: (.succeeded == true), s: (.startTime | ts_try) }) | sort_by(.s))[-10:][]
                 | ((.ok | not) and (.s != null) and (.s >= $writeEpoch)) ] | all)
         end) as $tenFailures |

        # Is the namespace this volumedata repository was created for still
        # the one that carries its name? The UID is taken from the repository
        # path, which is read here for the comparison and never published: it
        # carries the K10 cluster UUID. Only the verdict leaves the tool.
        #   live      - a namespace of that name exists with the same UID
        #   recreated - a namespace of that name exists with a different UID
        #   absent    - no namespace of that name exists
        #   null      - not volumedata, no appName label, no UID in the path,
        #               or the namespace list could not be read
        (if (.status.contentType // null) != "volumedata" then null
         else ((.metadata.labels // {})["k10.kasten.io/appName"] // null) as $app
              | ([ (.status.location // {}) | .. | objects | .path? | select(type == "string")
                   | capture("(^|/)repo/(?<u>[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})/*$")
                   | .u | ascii_downcase ] | unique) as $pathUids
              | if ($nsUids == null) or ($app == null) or (($pathUids | length) != 1) then null
                elif (($nsUids | has($app)) | not) then "absent"
                elif ((($nsUids[$app] // "") | ascii_downcase) == $pathUids[0]) then "live"
                else "recreated" end
         end) as $appNsState |

        {
          name: .metadata.name,
          namespace: .metadata.namespace,
          # How long this repository has existed. A repository that has never
          # been maintained is only a finding once enough time has passed for
          # a run to have been due: "never ran" an hour after creation is the
          # normal state, and the section says so.
          creationTimestamp: ((.metadata.creationTimestamp // null) | ts_clean),
          profile: ((.metadata.labels // {})["k10.kasten.io/exportProfile"] // (.metadata.labels // {})["k10.kasten.io/policyName"] // "N/A"),
          # The labels kept SEPARATE, because `profile` above falls back from
          # exportProfile to policyName and so cannot be matched against
          # anything: a join against the profile list silently compares a
          # POLICY name to profile names and reports every repository fine.
          # That is how a first attempt at "is this profile still there"
          # returned a confident and meaningless zero.
          #
          # These are also what a reader needs in order to act. "Repository
          # kopia-metadata-repository-<random suffix> is failing" is not
          # actionable; the application and the policy that own it are.
          # Kasten states this outright, so it does not have to be inferred:
          # the repository manager EXCLUDES a read-only repository from
          # background processing -- initRepo skips it, processArtifact
          # ignores it, and the maintenance and storage-scan procedures
          # reject it. Maintenance will never run, so there is nothing to
          # assess and no history to miss. Import repositories are the case
          # that carries it in practice.
          #
          # Three-state rather than `// false`: the key is omitempty, so
          # absent means "this Kasten does not say", and `//` on a boolean is
          # the trap this file opens with. Absent is assessed normally, which
          # is the safe direction -- mistaking a normal repository for a
          # read-only one would HIDE a finding.
          readOnly: (
            if (.status.readOnly == true) then true
            elif (.status.readOnly == false) then false
            else null
            end
          ),
          exportProfile:   ((.metadata.labels // {})["k10.kasten.io/exportProfile"] // null),
          importProfile:   ((.metadata.labels // {})["k10.kasten.io/importProfile"] // null),
          policyName:      ((.metadata.labels // {})["k10.kasten.io/policyName"] // null),
          policyNamespace: ((.metadata.labels // {})["k10.kasten.io/policyNamespace"] // null),
          appName:         ((.metadata.labels // {})["k10.kasten.io/appName"] // null),
          # An IMPORT repository is this cluster READING the exports of
          # another cluster. Nothing here writes to it, nothing here maintains it,
          # so an absent maintenance history is correct rather than a gap.
          # Verified on a 162-repository cluster: the four repositories that
          # reported UNKNOWN were exactly the four carrying importProfile,
          # each with maintenanceInfo absent, processCount 0 and an empty
          # storageUsage.
          # Does the profile still point where this repository actually lives?
          #
          # A surviving profile NAME is not a surviving target. Repointing a
          # profile at a new bucket, or at a new FileStore path, strands every
          # repository created against the old one, and maintenance on those
          # can never succeed again -- they fail with "failed to fetch K10
          # profile and the location", where it is the LOCATION half that is
          # true. Name-only matching answers "the profile exists" for all of
          # them, which is how this was missed.
          #
          # Measured on a 162-repository cluster: 5 repositories differ from
          # their profile and all 5 are FAILING_STALE; no healthy repository
          # differs. Two profiles, two different fields -- one moved to a
          # different object-store bucket, the other kept its FileStore claim
          # and moved only its path prefix -- so both must be compared.
          #
          # Computed HERE rather than in the status stage because the
          # FileStore path is only in scope here, and the path carries the
          # K10 cluster UUID. It is read for the comparison and never
          # published: only this boolean leaves the tool.
          #
          # COMPARE AGAINST ITS OWN PROFILE, NOT AGAINST ALL OF THEM.
          # A rewrite to "does any profile in the cluster still point here"
          # was started and stopped, on the reasoning that two profiles can
          # share a target -- the measured cluster does have pairs of
          # profiles pointing at one bucket -- so a sibling would appear to
          # cover a repointed profile and the flag would look like a false
          # positive. That reasoning is WRONG. Per Jaiganesh: the repository
          # refers to its own profile and is processed through that one.
          # Another profile happening to point at the same bucket does not
          # help, because the repository does not refer to it. It is still a
          # mismatch and it still will not be processed.
          #
          # Three-state. null whenever there is nothing to compare -- no
          # profile list, no profile named, no locationSpec, or two sides
          # describing different kinds of target. A comparison that could not
          # be made must never render as a match.
          #
          # REPORTED, NOT ACTED ON: it does not feed orphaned, does not reach
          # the rollup and changes no severity.
          # spec.overrideLocation FIRST. When the location of a profile changes
          # after a repository exists, K10 does not make a new repository: it
          # sets spec.overrideLocation to that profile and resolves the
          # location through it at run time (kio/repository/utils.go:780-790),
          # while status.location keeps the ORIGINAL location. Comparing
          # status.location against the profile then flags a repository that
          # processes fine -- and the severity gate reads this flag as
          # "retirement cannot reach it", so the false mismatch became a false
          # downgrade. With an override the question is only whether the
          # profile it names still exists. The reference is read by name,
          # whichever key carries it; a shape not recognised is null.
          profileMismatch: (
            ((.metadata.labels // {}) as $l
             | ($l["k10.kasten.io/exportProfile"] // $l["k10.kasten.io/importProfile"] // null)) as $pn
            | (if ($profileLocs == null) or ($pn == null) then null else $profileLocs[$pn] end) as $pl
            | (.status.location // {}) as $loc
            | (.spec.overrideLocation // null) as $ov
            | (if ($ov | type) == "string" then $ov
               elif ($ov | type) == "object" then ($ov.name // $ov.profile.name? // $ov.profileRef.name? // null)
               else null end) as $ovName
            | if $ov != null then
                (if ($ovName == null) or ($profileLocs == null) then null
                 else (($profileLocs | has($ovName)) | not) end)
              elif $pl == null then null
              elif ($loc.type // null) == "ObjectStore" then
                (if ($pl.bucket == null) or (($loc.objectStore.name // null) == null) then null
                 else (($loc.objectStore.name) != $pl.bucket) end)
              elif ($loc.type // null) == "FileStore" then
                (($loc.fileStore.claimName // null) as $rc
                 | ($loc.fileStore.path // null) as $rp
                 | if ($pl.claim != null) and ($rc != null) and ($rc != $pl.claim) then true
                   elif ($pl.path == null) or ($rp == null) then null
                   else (($pl.path | sub("^/+"; "") | sub("/+$"; "")) as $pp
                         | ($rp | sub("^/+"; "") | sub("/+$"; "")) as $rr
                         # LEADING slashes are stripped as well as trailing.
                         # Stripping only the trailing end left a profile path
                         # of "" or "/" normalising to "", so the prefix became
                         # "/" - and a repository path is relative, verified on
                         # a live cluster on both sides, so NOTHING matched and
                         # every repository on that profile was flagged. Same
                         # for a profile path written "/backups" against a
                         # relative repository path.
                         #
                         # An empty prefix is the ROOT: every path is under it,
                         # so nothing can be outside it. Reachable - a FileStore
                         # profile with no explicit path is what produces the
                         # default k10/<cluster-uuid>/... layout, and a cluster
                         # was observed carrying both that layout and an
                         # explicit-prefix one on the SAME profile.
                         #
                         # Equal counts as a match. Testing only for a strict
                         # child called a repository sitting exactly ON the
                         # profile prefix a mismatch, and the accompanying text
                         # is an absolute claim -- "maintenance through that
                         # profile cannot succeed" - printed next to an OK row.
                         | if $pp == "" then false
                           elif $rr == $pp then false
                           else (($rr | startswith($pp + "/")) | not)
                           end)
                   end)
              else null
              end
          ),
          # Published so a reader knows the profile location changed and K10
          # follows it: the location beside this repository is the original.
          overrideLocationProfile: (
            (.spec.overrideLocation // null) as $ov
            | if ($ov | type) == "string" then $ov
              elif ($ov | type) == "object" then ($ov.name // $ov.profile.name? // $ov.profileRef.name? // null)
              else null end
          ),
          repositoryRole: (
            (.metadata.labels // {}) as $l
            | if ($l["k10.kasten.io/importProfile"] // null) != null then "import"
              elif ($l["k10.kasten.io/exportProfile"] // null) != null then "export"
              else null
              end
          ),
          contentType: (.status.contentType // "unknown"),
          # NAME only. Not the endpoint, region or path: the endpoint names the
          # provider, the path carries the K10 cluster UUID, and these reports
          # get shared -- v2.4.0 drew the same line by declining to collect
          # remote-write endpoint URLs. The name identifies WHICH target a
          # stale repository points at, which is the question being asked, and
          # nothing more. This holds for FileStore too: `fileStore.path` is
          # `k10/<cluster-uuid>/...`, so only the claim name is taken.
          locationType: (.status.location.type // null),
          # A repository is not always an object store. FileStore (NFS/SMB
          # backed by a PVC) names a claim instead of a bucket, and both answer
          # the same question, so they share one field -- locationType says
          # which kind of name it is. Reading only objectStore.name published
          # an empty cell for every FileStore repository, which reads as "no
          # target" rather than "a target this code did not look for".
          #
          # Deep scan for the claim, for the reason the profile PVC collection
          # gives at KDL.sh:4929: the nesting of the FileStore block has
          # differed between versions, and guessing a path is P4. Scoped to
          # .status.location and to the claim key, so it cannot reach the path.
          target: (
            (.status.location // {}) as $loc
            | [ ($loc.objectStore.name? // empty),
                ($loc.fileStore.claimName? // empty),
                ($loc | .. | objects | (.claimName? // empty)) ]
            | map(select(type == "string" and . != ""))
            | .[0] // null
          ),
          # --- is anything still being written here? ---------------------
          #
          # Maintenance reclaims the space that deleted snapshots hold and
          # compacts the indexes. A repository nobody writes to accumulates
          # neither, so its maintenance failing is a cleanup task, not an
          # incident - and on a cluster that has migrated to a new profile,
          # the old repositories are SUPPOSED to sit idle.
          #
          # modifiedTime is not bumped by maintenance: a run at 07:35 left a
          # repository reading 02:13 the same morning. Its writers, from the
          # K10 9.0.6 source: exports, imports, Kanister-artifact retirement,
          # Generic Volume Snapshot deletion and a repository format upgrade.
          # NOT data-mover snapshot retirement and NOT collection retirement,
          # and never maintenance or a storage scan. So a repository whose
          # restore points retire through the data mover can read as idle
          # while its garbage grows -- which is why the severity gate reads the
          # snapshot count as well as this.
          lastWriteTime: ((.status.details.modifiedTime // null) | ts_clean),
          # NEVER WRITTEN, which is not the same as repositoryEmpty. modifiedTime
          # advances only on the writers listed above and is NOT touched by a
          # storage scan, so equal-to-creation means nothing has ever been
          # written. storageUsage, by contrast, is populated BY the scan: on a
          # 547-repository estate all 364 repositories with storageUsage {} had
          # simply never been processed, and 191 of them had been written to --
          # 205 within the last 30 days. Quietening a failure on storageUsage
          # would have silenced repositories receiving data daily.
          # Within a minute, not to the second: the two are written by
          # different writers at creation, and a string comparison called a
          # repository written when the second timestamp simply landed one
          # tick later. Real writes come minutes or days after creation. A
          # value that will not parse is null -- unknown, never "written".
          neverWritten: (
            ((.status.details.modifiedTime // null) | ts_try) as $w
            | ((.metadata.creationTimestamp // null) | ts_try) as $c
            | if ($w == null) or ($c == null) then null
              else ((($w - $c) | if . < 0 then -. else . end) <= 60) end
          ),
          # storageUsage PRESENT and EMPTY means NO STORAGE SCAN HAS MEASURED
          # IT -- not that it holds nothing. The scan is what populates the
          # field, so a repository nothing has processed reads empty whatever
          # is in it: on a 547-repository estate all 364 with storageUsage {}
          # had never been processed, and 191 of them had been written to, 205
          # within the last 30 days. Use neverWritten, from modifiedTime, for
          # "has anything ever been put here". ABSENT still means we could not
          # tell, and `// {}` would collapse that into a false answer.
          repositoryEmpty: (
            (.status.details.kopiaMeta // null) as $km
            | if (.status.readOnly == true) then null
              elif ($km | type) != "object" then null
              elif ($km | has("storageUsage") | not) then null
              else (($km.storageUsage // {}) | length) == 0
              end
          ),
          disableMaintenance: (.spec.disableMaintenance // false),
          # The newest exit-0 full maintenance. Kasten appends a result only
          # after `kopia maintenance run --full` exits 0, so this IS a success
          # -- but a failure appends nothing, so it stays on the PREVIOUS
          # success and reads fresh for a week while every run fails. That is
          # why it never drives staleness on its own: the success clock reads
          # the exit-0 record through the task-window cross-check
          # (exitZeroSuccessTime), never this field alone.
          lastFullMaintenanceTime: (($lastFullRun.completedTime // null) | ts_clean),
          # scheduled -> completed, so it includes time queued, not just run time.
          lastFullMaintenanceDurationSeconds: (
            if (($lastFullRun.completedTime // null) != null) and (($lastFullRun.scheduledTime // null) != null) then
              (try (($lastFullRun.completedTime | ts_epoch) - ($lastFullRun.scheduledTime | ts_epoch)) catch null)
            else
              null
            end
          ),
          nextFullMaintenanceTime: ($mi.nextFullMaintenanceTime // null),
          # The timer the K10 repositories service holds for this repository,
          # returned by it on every /details read. MISSPELLED in the Kasten
          # source -- json:"nextProessTime,omitempty" -- so a search for the
          # correct spelling finds nothing; both spellings are read so that a
          # corrected name is not silently lost. omitempty: absent means the
          # service holds no timer, never that this version lacks the field.
          nextProcessTime: ((.status.details.nextProessTime // .status.details.nextProcessTime // null) | ts_clean),
          # An absent timer only means "no timer" when the block it lives in
          # was there to read.
          detailsAvailable: ((.status.details | type) == "object"),

          # --- what the repository holds -----------------------------------
          # From the newest storage scan (storageUsage) and the newest full
          # maintenance result (stats). Each is refreshed only when that runs,
          # so on a parked or failing repository they can be days old, which is
          # why the scan time is published beside them. storedBytes is PHYSICAL,
          # the blob bytes in the store. inUseBytes and unusedBytes are
          # index-level content sizes, and content can be marked unused after
          # its blobs are already deleted, so an unused figure is never on its
          # own a claim about bytes on disk.
          snapshotCount: ((try (.status.details.kopiaMeta.storageUsage.snapshotStats.sizeStat.count) catch null)
                          | if type == "number" then . else null end),
          # When the scan that took snapshotCount ended; countZeroAfterWrite
          # compares it with the last write.
          snapshotCountTime: ((try (.status.details.kopiaMeta.storageUsage.snapshotStats.completedTime) catch null)
                              | if type == "string" then ts_clean else null end),
          storedBytes: ((try (.status.details.kopiaMeta.storageUsage.blobStats.sizeStat.sizeB) catch null)
                        | if type == "number" then . else null end),
          storageUsageTime: ((try (.status.details.kopiaMeta.storageUsage.blobStats.completedTime
                                   // .status.details.kopiaMeta.storageUsage.snapshotStats.completedTime) catch null)
                             | if type == "string" then ts_clean else null end),
          inUseBytes: ((try ($lastFullRun.stats.inUseContents.sizeB) catch null) as $a
                       | (try ($lastFullRun.stats.inUseSysContents.sizeB) catch null) as $s
                       | if (($a | type) == "number") and (($s | type) == "number") then ($a + $s) else null end),
          unusedBytes: ((try ($lastFullRun.stats.unusedContents.sizeB) catch null)
                        | if type == "number" then . else null end),
          maintenanceRunResultCount: (if $mrResults == null then null else ($mrResults | length) end),

          # Inputs to the scheduler state, computed above as the service does.
          # Collected here; no verdict reads them yet.
          resultsSinceWrite: $resultsSinceWrite,
          k10Parked: $k10Parked,
          tenFailuresSinceWrite: $tenFailures,
          appNamespaceState: $appNsState,

          # Span of the newest run, from its first task starting to its last
          # task ending. Task-derived, so it is available whenever there is any
          # task history - unlike lastRunDurationSeconds, which comes from the
          # procedure record and is absent roughly 80% of the time on a busy
          # repository. A run that outlasts its own configured interval means
          # maintenance cannot keep up with its schedule, which is a backlog
          # symptom rather than mere slowness. Collected here; the verdict is
          # not this commit.
          lastRunSpanSeconds: (if $newest == null then null
                               else (run_end($newest) - $newest[0].s) end),
          # Nanoseconds in the payload (86400000000000 = 24h).
          fullIntervalSeconds: (if ($mi.full.interval | type) == "number"
                                then ($mi.full.interval / 1000000000) else null end),
          quickIntervalSeconds: (if ($mi.quick.interval | type) == "number"
                                 then ($mi.quick.interval / 1000000000) else null end),
          # A SECOND switch, independent of spec.disableMaintenance: Kopia can
          # have full maintenance disabled at the repository level while the
          # Kasten spec field reads false. The v2.4 DISABLED status consults
          # only spec.disableMaintenance, so this state is currently invisible.
          # Three-state, and deliberately not via `//`.
          fullMaintenanceEnabled: (if ($mi.full.enabled == true) then true
                                   elif ($mi.full.enabled == false) then false
                                   else null end),
          quickMaintenanceEnabled: (if ($mi.quick.enabled == true) then true
                                    elif ($mi.quick.enabled == false) then false
                                    else null end),
          # spec.backgroundProcessTimeout is a metav1.Duration per the served
          # schema, so it is a Go duration STRING ("10h0m0s"), not a number.
          # Watch the trap: full.interval and quick.interval above are in
          # NANOSECONDS. Two duration fields in one payload, two encodings.
          #   kubectl get --raw /openapi/v3/apis/repositories.kio.kasten.io/v1alpha1
          # It is in the schema required list, which is why the key is always
          # present, and it was null on every repository observed - null means
          # "use the default". `// 0` here would read as "no timeout".
          backgroundProcessTimeout: (.spec.backgroundProcessTimeout),
          backgroundProcessTimeoutSeconds: (.spec.backgroundProcessTimeout | go_duration),
          # 10h default per Jaiganesh. NOT in the schema - it declares a default
          # only for disableMaintenance - so this is domain knowledge, recorded
          # as such and kept separate from the measured value above.
          effectiveProcessTimeoutSeconds: (
            (.spec.backgroundProcessTimeout | go_duration) as $t
            | if $t != null then $t else 36000 end
          ),
          processTimeoutIsDefault: (.spec.backgroundProcessTimeout == null),

          taskHistoryAvailable: $hasRuns,
          observedRunCount: $nObserved,
          timestampParseFailures: $tsUnparsed,
          expectedTaskCount: (if $expected == null then null else ($expected | length) end),
          lastRunTime: (if $newest == null then null else ($newest[0].s | todate) end),
          lastRunEndTime: (if $newest == null then null else (run_end($newest) | todate) end),
          lastRunTaskCount: (if $newest == null then null else ($newest | length) end),
          lastRunComplete: complete($newest),
          lastRunFailedTasks: $failedTasks,
          lastRunUnfinishedTasks: $unfinished,
          lastRunInProgress: (($newest != null) and ($unfinished > 0)),
          lastRunError: (if $newest == null then null
                         else ([ $newest[] | select(.ok == false) | .err | select(. != null) ] | first // null | redact_err) end),
          # Three states. null when the run is still in flight: we do not yet
          # know, and saying false would flag a healthy repository mid-run.
          # Short, with no failed task, and exited 0 on: a success, with the
          # shortRuns qualifier below. Short and NOT exited 0 on: an abort.
          lastRunSucceeded: (
            if $newest == null then null
            elif ($failedTasks | length) > 0 then false
            elif (complete($newest) == false) and (exit0_ok($newest) | not) then false
            elif $unfinished > 0 then null
            else true end
          ),
          # Did Kopia exit 0 on the newest run? null when there is no newest
          # run or no exit-0 history to consult.
          lastRunExitZero: (if ($newest == null) or ($mrResults == null) then null
                            else exit0_matched($newest) end),
          # The tasks the floor expects that the newest run did not run. Names,
          # not a count: "9 of 8" reads as a mistake, a task name reads as a
          # fact. null with no floor to compare against.
          missingTasks: (
            if ($expected == null) or ($newest == null) then null
            else ([ $newest[].task ] | unique) as $have
                 | [ $expected[] | select(. as $t | $have | index($t) | not) ]
            end
          ),
          # Every retained exit-0 run is short of the floor. A QUALIFIER, never
          # a status: the verdict comes from the success age like any other,
          # and this adds one sentence. The floor cannot carry severity -- it
          # only notices a task that usually runs and did not; a task that
          # never runs is absent from it and invisible here. If it persists for
          # weeks the floor recalibrates on its own: the task falls below the
          # 90% threshold as short runs fill the calibration window, and
          # nothing escalates meanwhile. null with nothing to judge.
          shortRuns: (
            ([ $exit0Runs | unique[] | complete(.) | select(. != null) ]) as $cs
            | if ($cs | length) == 0 then null
              elif ($cs | all(. == false)) then true
              else false end
          ),
          lastSuccessfulMaintenanceTime: (if $lastGoodEpoch == null then null else ($lastGoodEpoch | todate) end),
          # The newest exit-0 success that counts: one the task history
          # supports where the history is readable, and simply the newest where
          # it is not -- the record is then on Kasten contract alone, and still
          # stronger than a procedure record that StorageScan evicts within
          # hours. Read only where the task history cannot answer.
          exitZeroSuccessTime: (
            if ($exit0 | length) == 0 then null
            elif $hasRuns and ($tsUnparsed == 0) then
              ([ $exit0Matched[] | select((.run != null) and exit0_ok(.run)) | .c ] | max) as $m
              | (if $m == null then null else ($m | todate) end)
            else (([ $exit0[]._c ] | max) | todate)
            end
          ),
          exitZeroUnsupportedCount: $exit0Unsupported,
          # Is there ANY record of a successful run? false only where the
          # record says none: K10 has processed the repository (kopiaMeta is
          # there), no exit-0 result was ever appended, and neither the task
          # history nor a retained procedure shows a success. That is what "no
          # successful run on record" prints from; an undatable success is
          # null and says it cannot be dated instead.
          successOnRecord: (
            if ($lastGoodEpoch != null) or (($exit0 | length) > 0) or ($mrunOk != null) then true
            elif ((.status.details.kopiaMeta | type) == "object")
                 and ((($mrResults // []) | length) == 0) then false
            else null end
          ),
          # Quick cycles, held out of every full-run field above.
          quickCycleRunCount: ($quickRuns | length),
          nonK10Maintenance: (if ($quickRuns | length) > 0 then true
                              elif $hasRuns and ($tsUnparsed == 0) then false
                              else null end),
          # Corroboration only, and only for quick cycles newer than the oldest
          # retained procedure: K10 windows older than that may simply have
          # been evicted, and absence of a window proves nothing there. The
          # task shape is the evidence; this says whether the K10 records agree.
          nonK10MaintenanceCorroborated: (
            if (($quickRuns | length) == 0) or (($mruns | length) == 0) then null
            else ($mruns[0]._s) as $oldestProc
                 | ([ $quickRuns[] | select(.[0].s >= $oldestProc) ]) as $recent
                 | if ($recent | length) == 0 then null
                   else ([ $recent[] | . as $q
                           | ([ $mruns[] | select(($q[0].s >= (._s - 300))
                                                  and ($q[0].s <= (((.endTime | ts_try) // ._s) + 300))) ]
                              | length) == 0 ] | any)
                   end
            end
          ),
          consecutiveFailures: (if $nObserved == 0 then null else $consecFail end),

          # Why the maintenance history is missing, where the record can say.
          # maintenanceInfo ABSENT:
          #   never-processed  - no procedure of any kind on record
          #   scans-only       - storage scans on record and no maintenance
          #                      attempt. With maintenanceInfo absent K10
          #                      always needs a run, so scans without one mean
          #                      maintenance is switched off cluster-wide.
          #                      Whatever the scheduler state: a timer usually
          #                      sits beside it, but the service clears the
          #                      timer while any procedure runs, so requiring
          #                      one dropped the sentence for every scan.
          # maintenanceInfo PRESENT with no task ever run and a scans-only
          # retained history:
          #   attempts-evicted - maintenance was attempted (its maintenance info
          #                      was recorded) and never ran a task, and the
          #                      failed attempts have been evicted by scans.
          #                      Never "not attempted".
          # null otherwise, and always for a read-only repository, which is
          # excluded from processing by design.
          maintenanceInfoCause: (
            ([ (.status.processResults.recentResults // [])[]? | .procedure ]) as $procs
            | (.status.processResults.processCount // 0) as $pc
            | ((($procs | length) > 0) and ($procs | all(. == "StorageScan"))) as $scansOnly
            | if (.status.readOnly == true) then null
              elif ($mi | type) != "object" then
                (if (($procs | length) == 0) and ($pc == 0) then "never-processed"
                 elif $scansOnly then "scans-only"
                 else null end)
              elif $hasRuns and ($nObserved == 0) and ($tsUnparsed == 0) and $scansOnly then "attempts-evicted"
              else null end
          ),
          procedureAvailable: (($mruns | length) > 0),
          procedureConsecutiveFailures: (if ($mruns | length) == 0 then null else $procConsecFail end),
          procedureSucceeded: (if $mrun == null then null else ($mrun.succeeded == true) end),
          procedureError: (if $mrun == null then null else ($mrun.procedureError // null | redact_err) end),
          # Start AND end. The age of the procedure end is what "is this run
          # recent" should key on where a procedure record exists, and naming
          # the start alone `procedureTime` invited reading it as either.
          procedureStartTime: (if $mrun == null then null else ($mrun.startTime | ts_clean) end),
          procedureEndTime: (if $mrun == null then null else ($mrun.endTime // null | ts_clean) end),
          # Sibling of procedureEndTime, and they must stay a pair: one is
          # the newest run, this is the newest SUCCESSFUL run.
          procedureSuccessTime: (if $mrunOk == null then null else ($mrunOk.endTime // null | ts_clean) end),
          # The inner MaintenanceRun command window. Its endTime is the exact
          # join key against kopiaMeta.maintenanceRun.recentResults[].completedTime.
          maintenanceCommandStartTime: (if $mcmd == null then null else ($mcmd.startTime // null | ts_clean) end),
          maintenanceCommandEndTime: (if $mcmd == null then null else ($mcmd.endTime // null | ts_clean) end),
          # endTime - startTime of the inner MaintenanceRun command: one writer,
          # one record, so it is immune to the clock skew that inflates
          # completedTime - scheduledTime. Not yet the published duration.
          lastRunDurationSeconds: (
            if $mcmd == null then null
            else (try (($mcmd.endTime | ts_epoch) - ($mcmd.startTime | ts_epoch)) catch null) end
          ),
          maintenanceCommandSucceeded: (if $mcmd == null then null else ($mcmd.succeeded == true) end),
          # The cause the failing MaintenanceRun command names, where it is one
          # this report knows. One today: clock skew between the node the
          # command ran on and the repository, which Kopia refuses to work
          # across. Best effort -- Kasten truncates the command error at 512
          # characters, and a cut that lands before the phrase leaves this null
          # and the generic wording in place. Never read from a partial phrase.
          maintenanceFailureCause: (
            (if $mcmd == null then null else $mcmd.error end) as $e
            | if ($e | type) != "string" then null
              elif ($e | test("clock skew detected")) then "clock-skew"
              else null end
          ),
          # Does the aggregate result belong to the run the procedure describes?
          # Equality, not proximity: the two are written by the same process in
          # the same instant, so they match to the second or they are different
          # runs. When they differ, the statistics in recentResults[0] describe
          # a run this procedure record says nothing about, and attaching them
          # to its verdict would be wrong.
          resultCorrelated: (
            (($lastFullRun.completedTime // null) | ts_clean) as $ct
            | (if $mcmd == null then null
               else (($mcmd.endTime // null) | ts_clean) end) as $ce
            | (if ($ct == null) or ($ce == null) then null else ($ct == $ce) end)
          ),
          # The K10 verdict and the task records disagreeing about the SAME run:
          # succeeded with a failed task inside it (degraded but green), or
          # failed with a clean complete run (the failure was outside the
          # maintenance itself). Computed rather than left for a reader to
          # spot, and null when there is nothing to compare.
          # Two kinds, published by name in evidenceConflicts:
          #   procedure-verdict      - the procedure verdict disagrees with the
          #                            task records of the same run
          #   exit-zero-unsupported  - an exit-0 record with no run in its
          #                            window, or a failed task in its run
          # evidenceConflict is either. null when neither could be judged.
          evidenceConflict: (
            (if ($mrun == null) or ($procRun == null) then null
             else
               ($mrun.succeeded == true) as $pOk
               | (([ $procRun[] | select(.ok == false) ] | length) == 0) as $tClean
               | (if ($pOk == true) and ($tClean == false) then true
                  elif ($pOk == false) and ($tClean == true) and (complete($procRun) != false) then true
                  else false end)
             end) as $pc
            | (if $exit0Unsupported == null then null else ($exit0Unsupported > 0) end) as $xc
            | if ($pc == true) or ($xc == true) then true
              elif ($pc == false) or ($xc == false) then false
              else null end
          ),
          evidenceConflicts: (
            (if ($mrun == null) or ($procRun == null) then false
             else
               ($mrun.succeeded == true) as $pOk
               | (([ $procRun[] | select(.ok == false) ] | length) == 0) as $tClean
               | ((($pOk == true) and ($tClean == false))
                  or (($pOk == false) and ($tClean == true) and (complete($procRun) != false)))
             end) as $pc
            | [ (if $pc then "procedure-verdict" else empty end),
                (if ($exit0Unsupported != null) and ($exit0Unsupported > 0) then "exit-zero-unsupported" else empty end) ]
          ),
          # processResults is capped at 10 entries and shared with StorageScan,
          # which on a busy repository evicts every MaintenanceRun within hours.
          procedureHistoryTruncated: (((.status.processResults.processCount // 0)
                                       > ((.status.processResults.recentResults // []) | length))),
          successEvidence: (
            if ($mrun != null) and ($newest != null) then "both"
            elif $mrun != null then "procedure"
            elif $newest != null then "tasks"
            else "none" end
          )
        }
KDL_SR_DETAILS_JQ

# Query details endpoint for each repository and build maintenance info.
#
# One repository per call -- /details is a subresource, so there is no list
# form to batch. At ~1.3s per call this was the single most expensive thing
# KDL does: 210s of a 386s run on a 162-repository cluster, and it grows
# linearly, so the biggest estates wait the longest. The calls are independent
# and read-only, so they fan out.
#
# A shell FUNCTION rather than a worker script piped through `xargs -P`: the
# function and the program file ($TEMP_DIR/sr_details.jq) are inherited by the
# background subshells, and `xargs -P` is not POSIX (it is a widely-implemented
# extension, but this script is strict POSIX by house rule).
_sr_fetch_details() {
      $CLI get --raw "/apis/repositories.kio.kasten.io/v1alpha1/namespaces/${NAMESPACE}/storagerepositories/${1}/details" 2>/dev/null \
        | jq -c --argjson profileLocs "$STORAGE_REPO_PROFILE_LOCS" \
                --slurpfile nsUidsF "$TEMP_DIR/sr_ns_uids.json" \
                -f "$TEMP_DIR/sr_details.jq" 2>/dev/null
}

# Fan-out width. Measured on a 162-repository cluster: 210s sequential, 21s at
# 10 -- a 10x cut on the dominant cost. Ten concurrent reads of an aggregated
# API is modest load, but the K10 repositories service is what ultimately
# answers, so it is tunable for anyone who wants to be gentler (or who is
# behind a rate-limited API gateway). Anything unparseable falls back to the
# default rather than failing the run: this is a performance knob, and a
# typo in it must not cost someone their report.
STORAGE_REPO_PARALLEL="${KDL_PARALLEL:-10}"
# All digits is not the same as usable, and both of the remaining shapes broke
# the promise above rather than falling back.
#
# A value longer than any real width is a typo, and it reached [ -lt ], which
# rejected it with "integer expression expected" - an error about a comparison
# the reader never made. Unparseable, so it takes the same route as letters do.
case "$STORAGE_REPO_PARALLEL" in
  ''|*[!0-9]*|??????????*) STORAGE_REPO_PARALLEL=10 ;;
esac
# A leading zero makes it an OCTAL literal to $(( )), and 08 is not a valid
# one: KDL_PARALLEL=08 ended the run with "value too great for base (error
# token is 08)", naming neither the variable nor the cause, on a knob whose
# whole point is that getting it wrong is cheap. 010 was worse - a valid octal,
# so it ran quietly at width 8. Strip the zeros and the value means what it
# looks like.
while :; do
  case "$STORAGE_REPO_PARALLEL" in
    0?*) STORAGE_REPO_PARALLEL="${STORAGE_REPO_PARALLEL#0}" ;;
    *) break ;;
  esac
done
[ "$STORAGE_REPO_PARALLEL" -lt 1 ] && STORAGE_REPO_PARALLEL=1
debug "Storage repository: fetching /details with parallelism $STORAGE_REPO_PARALLEL"

# One output file per repository, named by its index, so the array keeps the
# order the API returned. Concatenating whatever the jobs raced to write would
# reorder the table between runs for no reason and make report diffs noisy.
SR_DETAILS_DIR="$TEMP_DIR/sr-details"
mkdir -p "$SR_DETAILS_DIR"
# Read from a file rather than a pipe: a `while read` on the right of a pipe
# runs in a subshell, and the final `wait` has to be in the same shell as the
# jobs it is waiting for or the last batch is read while still being written.
printf '%s\n' "$REPO_NAMES" > "$TEMP_DIR/sr-names.txt"
_sr_i=0
while read -r REPO; do
  [ -z "$REPO" ] && continue
  _sr_fetch_details "$REPO" > "$SR_DETAILS_DIR/$(printf '%05d' "$_sr_i").json" &
  _sr_i=$((_sr_i + 1))
  # Batch barrier rather than a rolling slot: `wait -n` is not POSIX. A slow
  # repository holds up its batch, so this is a little short of a perfect
  # 10x -- still the difference between 3.5 minutes and 20 seconds.
  if [ $((_sr_i % STORAGE_REPO_PARALLEL)) -eq 0 ]; then wait; fi
done < "$TEMP_DIR/sr-names.txt"
wait

# An empty or denied read leaves an EMPTY file, which contributes nothing to
# the slurp -- exactly as the sequential version contributed nothing to the
# pipe. So `total < listed` still detects it and the section still reports
# NOT_ASSESSED rather than a clean result (f15f962).
STORAGE_REPO_MAINTENANCE=$(cat "$SR_DETAILS_DIR"/*.json 2>/dev/null | jq -s '.' 2>/dev/null) \
  || STORAGE_REPO_MAINTENANCE='[]'

# Maintenance owner pods. Watching a real run showed the StorageRepository
# object does not change at all while maintenance executes - it is written
# atomically at completion - so the pod is the ONLY signal that a run is in
# flight, and its age the only measure of how long it has been going. That
# matters most where it matters most: maintenance can run for days on a large
# repository, and a run overdue because it is still working is not a stall.
#
# Selected by the annotation and the -owner suffix, then the suffix is stripped
# to recover the repository. Gathering what exists and deriving the owner beats
# constructing "<repo>-owner" per repository and probing for it (891f7d4: a
# guessed name that did not exist reported the state as unknown). The pod
# carries no label naming its repository and its ownerReference points at
# crypto-svc, so the name is the only linkage there is.
#
# restartPolicy is Never and there is no controller, so the pod cannot
# CrashLoopBackOff and restartCount is always 0 - not collected. A failed
# container terminates the pod and Kasten removes it quickly, so the phases
# worth seeing are Pending (cannot start) and Running; the reason a pod is not
# running can come from the PodScheduled condition, a container waiting state
# or a container terminated state, so all three are consulted.
#
# THREE KINDS of pod act on a repository, and only one of them is full
# maintenance:
#   maintenance - <repo>-owner, actionPodType repository-operations. The only
#                 pod that runs full maintenance.
#   upgrade     - <repo>-owner as well, actionPodType upgrade-repository. A
#                 repository format upgrade. It holds the owner name, so
#                 maintenance cannot run beside it.
#   scan        - repo-access-<repo>. Storage scans and quick operations only,
#                 NEVER full maintenance.
# An owner pod carrying the kanister label but neither annotation is kept as
# "other", its annotation verbatim. It holds the owner name, so it excuses an
# overdue run like the other two, but it is never reported as full maintenance.
# The selection before these were told apart counted every one of these, and an
# upgrade pod carrying the kanister label, as maintenance running.
STORAGE_REPO_MAINT_PODS=$(cat "$TEMP_DIR/pods.json" 2>/dev/null | jq -c '
  [ .items[]?
    | (.metadata.name // "") as $n
    | ((.metadata.annotations // {})["k10.kasten.io/actionPodType"]) as $apt
    | (((.metadata.labels // {}).createdBy) == "kanister") as $kan
    | (if ($n | endswith("-owner"))
          and (($apt == "repository-operations") or ($apt == "upgrade-repository") or $kan) then
         { repo: ($n | sub("-owner$"; "")),
           type: (if $apt == "repository-operations" then "maintenance"
                  elif $apt == "upgrade-repository" then "upgrade"
                  else "other" end) }
       elif ($n | startswith("repo-access-")) then
         { repo: ($n | ltrimstr("repo-access-")), type: "scan" }
       else empty end) as $k
    | $k + {
        # Verbatim, so an owner pod of a kind not listed above shows what it
        # says it is instead of being bucketed as "other" and forgotten.
        annotation: $apt,
        phase: (.status.phase // null),
        startTime: (.status.startTime // null),
        blockedReason: (
          ([ .status.conditions[]? | select(.type == "PodScheduled" and .status != "True")
             | ((.reason // "NotScheduled") + (if .message then ": " + .message else "" end)) ]
           + [ .status.containerStatuses[]? | select(.state.waiting)
               | ("Waiting: " + (.state.waiting.reason // "unknown")) ]
           + [ .status.containerStatuses[]? | select(.state.terminated)
               | ("Terminated: " + (.state.terminated.reason // "unknown")
                  + " (exit " + ((.state.terminated.exitCode // 0) | tostring) + ")") ]
          ) | if length > 0 then .[0] else null end
        )
      } ]' 2>/dev/null) || STORAGE_REPO_MAINT_PODS='[]'
_ep "$STORAGE_REPO_MAINT_PODS" | jqe 'type == "array"' >/dev/null 2>&1 || STORAGE_REPO_MAINT_PODS='[]'

# KDL writes {"items":[]} when the pod list cannot be read, so an empty list is
# ambiguous on its own. A K10 namespace always runs pods, so seeing ANY pod
# proves the read worked and the absence of an owner pod is real rather than
# denied. Without this, a denied read would render as "not running".
STORAGE_REPO_PODS_READABLE=$(cat "$TEMP_DIR/pods.json" 2>/dev/null | jq -r '((.items // []) | length) > 0' 2>/dev/null)
[ "$STORAGE_REPO_PODS_READABLE" = "true" ] || STORAGE_REPO_PODS_READABLE=false
debug "Repository pods: $(_ep "$STORAGE_REPO_MAINT_PODS" | jq -r 'group_by(.type) | map("\(.[0].type)=\(length)") | join(" ") | if . == "" then "none" else . end') (pod list readable: $STORAGE_REPO_PODS_READABLE)"

# Names a repository can be matched against, to tell "idle but still owned by
# a live policy" from "the owner is gone".
#
# An EMPTY list is a real answer and must stay one. A profile is routinely
# deleted long after the repositories it created, and those repositories then
# fail forever with "failed to fetch K10 profile and the location" -- 5 of
# them on a live cluster. Delete every profile and zero profiles beside live
# repositories is simply the end state, not a contradiction.
#
# So readability is decided at the SOURCE, never from the parsed value:
# safe_json substitutes {"items":[]} when a read fails, so by the time
# PROFILES_JSON exists a denied read and an empty cluster are the same three
# bytes. That is the failure path wearing the clothes of a result, which is
# the defect class this whole section keeps turning up. The raw file tells
# them apart -- a failed `$CLI get` leaves it empty, a successful one always
# writes an items key.
if _sr_list_readable "$TEMP_DIR/profiles_raw.json"; then
  STORAGE_REPO_PROFILE_NAMES=$(_ep "$PROFILES_JSON" | jq -c '[.items[]?.metadata.name | select(type == "string")]' 2>/dev/null) || STORAGE_REPO_PROFILE_NAMES=null
else
  STORAGE_REPO_PROFILE_NAMES=null
fi
if _sr_list_readable "$TEMP_DIR/policies_raw.json"; then
  STORAGE_REPO_POLICY_NAMES=$(_ep "$POLICIES_JSON" | jq -c '[.items[]?.metadata.name | select(type == "string")]' 2>/dev/null) || STORAGE_REPO_POLICY_NAMES=null
else
  STORAGE_REPO_POLICY_NAMES=null
fi
[ -n "$STORAGE_REPO_PROFILE_NAMES" ] || STORAGE_REPO_PROFILE_NAMES=null
[ -n "$STORAGE_REPO_POLICY_NAMES" ]  || STORAGE_REPO_POLICY_NAMES=null
debug "Storage repository: profile names $(_ep "$STORAGE_REPO_PROFILE_NAMES" | jq -r 'if . == null then "unreadable" else (length | tostring) end'), policy names $(_ep "$STORAGE_REPO_POLICY_NAMES" | jq -r 'if . == null then "unreadable" else (length | tostring) end')"

# What each policy is doing NOW, for the repositories it owns. A surviving
# policy NAME says the owner exists. It does not say the owner is running, still
# exports here, or can retire restore points in it:
#
#   paused          - spec.paused. A paused policy neither writes nor retires.
#                     Three-state: absent on a policy that WAS read is false,
#                     the Kasten default, and a value that is not a boolean is
#                     null rather than a guess.
#   exportProfiles  - the profile of EVERY export action. Since 9.0 a policy can
#                     carry an additional export, and each export profile has
#                     its own metadata repository, so `first` is never safe.
#   backupProfiles  - backupParameters.profile of every backup action. Quick DR
#                     backs up to this profile with no export action at all.
#   covers          - the volumedata namespaces this policy selects, through the
#                     shared resolver (JQ_SELECTOR_LIB), with whether the
#                     selector could be resolved at all. Limited to namespaces a
#                     volumedata repository is labelled with: nothing else is
#                     ever asked, and a catch-all selector on a large cluster
#                     would otherwise list every namespace once per policy. The
#                     DR and reporting policies protect no application
#                     namespace, so they cover none.
#
# Read by no verdict yet. A file rather than an argument, for the same
# MAX_ARG_STRLEN reason as the namespace UIDs.
printf '%s' "${ALL_NAMESPACES_LABELED:-[]}" > "$TEMP_DIR/sr_nslabeled.json"
_ep "$STORAGE_REPO_MAINTENANCE_RAW" | jq -c '[.items[]?
  | select((.status.contentType // null) == "volumedata")
  | (.metadata.labels // {})["k10.kasten.io/appName"]
  | select(type == "string")] | unique' > "$TEMP_DIR/sr_vd_apps.json" 2>/dev/null \
  || printf '[]\n' > "$TEMP_DIR/sr_vd_apps.json"
if _sr_list_readable "$TEMP_DIR/namespaces_raw.json"; then _sr_ns_ok=true; else _sr_ns_ok=false; fi
if _sr_list_readable "$TEMP_DIR/policies_raw.json"; then
  _ep "$POLICIES_JSON" | jq -c \
    --slurpfile allNsF "$TEMP_DIR/sr_nslabeled.json" \
    --slurpfile vdAppsF "$TEMP_DIR/sr_vd_apps.json" \
    --argjson nsReadable "$_sr_ns_ok" \
    --arg k10ns "$NAMESPACE" \
    --arg sysPat "$SYSTEM_POLICY_PATTERNS" "$JQ_SELECTOR_LIB""$JQ_POLICY_KEY_LIB"'
    (if ($allNsF | length) > 0 then $allNsF[0] else [] end) as $allNs |
    (if ($vdAppsF | length) > 0 then $vdAppsF[0] else [] end) as $vd |
    [ .items[]? | select((.metadata.name | type) == "string")
      | is_system_policy($k10ns; $sysPat) as $sys
      | (if $sys then {namespaces: [], resolvable: true} else policy_target_ns($allNs) end) as $t
      # #58: keyed by (namespace, name); the name is carried in the value.
      | { key: pol_key,
          value: {
            name: .metadata.name,
            paused: (if (.spec.paused == true) then true
                     elif (.spec.paused == false) then false
                     elif (((.spec // {}) | has("paused")) | not) then false
                     else null end),
            # #64: an on-demand policy has no retention, so it retires nothing.
            # An absent frequency counts as scheduled, on purpose: it keeps
            # the critical. Other sections show such a policy as manual.
            onDemand: (.spec.frequency? == "@onDemand"),
            exportProfiles: ([ .spec.actions[]? | select(.action == "export")
                               | .exportParameters.profile.name? | select(type == "string") ] | unique),
            backupProfiles: ([ .spec.actions[]? | select(.action == "backup")
                               | .backupParameters.profile.name? | select(type == "string") ] | unique),
            # Whether the lists above are COMPLETE. "No longer exports to this
            # profile" is a positive claim and may only be made from a full
            # read: actions present, and every export action naming its
            # profile. A policy whose actions could not be read, or with an
            # export whose profile is not named, makes that claim unknown.
            #
            # An EMPTY action list counts as unread. The sanitiser that strips
            # export credentials above rewrites an absent spec.actions to [],
            # so by here "no actions field" and "no actions" are the same
            # value -- and a K10 policy always carries at least one action, so
            # an empty list is never an intent to read.
            actionsReadable: (((.spec.actions | type) == "array") and ((.spec.actions | length) > 0)),
            exportProfilesComplete: ([ .spec.actions[]? | select(.action == "export")
                                       | (.exportParameters.profile.name? | type) == "string" ] | all),
            backupProfilesComplete: ([ .spec.actions[]? | select(.action == "backup")
                                       | (.backupParameters.profile.name? | type) == "string" ] | all),
            # Every backup action that sets a profile names it. A backup
            # action with no profile is a full answer: it backs up nowhere.
            backupProfilesNamed: ([ .spec.actions[]? | select(.action == "backup")
                                    | select((.backupParameters.profile? // null) != null)
                                    | (.backupParameters.profile.name? | type) == "string" ] | all),
            coverageResolvable: ($nsReadable and ($t.resolvable == true)),
            covers: ([ $t.namespaces[]? | . as $n | select(($vd | index($n)) != null) ] | unique)
          } } ]
    | from_entries' > "$TEMP_DIR/sr_policy_owners.json" 2>/dev/null \
    || printf 'null\n' > "$TEMP_DIR/sr_policy_owners.json"
else
  printf 'null\n' > "$TEMP_DIR/sr_policy_owners.json"
fi
jqe 'type == "object" or type == "null"' "$TEMP_DIR/sr_policy_owners.json" >/dev/null 2>&1 \
  || printf 'null\n' > "$TEMP_DIR/sr_policy_owners.json"
debug "Storage repository: policy owners $(jq -r 'if . == null then "unreadable" else "\(length) (paused \([.[] | select(.paused == true)] | length))" end' "$TEMP_DIR/sr_policy_owners.json" 2>/dev/null)"

# Restore points that still reference each volumedata namespace, for the
# severity gate. A quiet volumedata failure is kept critical because something
# can retire restore points in it -- and retirement acts on restore points, which
# live in RestorePointContents. They are cluster-scoped and survive the
# namespace, so a deleted namespace can still have them, and then the critical
# is earned. When NONE references the namespace, nothing is left for any policy
# to retire into the repository, whatever an old snapshot count says: on a
# 162-repository cluster 30 repositories were kept critical by a count last
# measured 35 days earlier, for namespaces with no restore point left.
#
# From the list the residual-snapshots section already fetches: no new call,
# no new RBAC. Readable only when that read succeeded (rpc_read.ok) and the
# file parses; anything else is null and keeps the critical. Per namespace, the
# entries naming no export profile are counted apart from those naming one,
# because a restore point exported through ANOTHER profile retires into
# another repository -- and one naming none may be anywhere.
#
# BOTH profile labels count. A block-mode export to an ObjectStore or
# FileStore profile swaps the copier onto the block-mode profile, so its volume
# data lands in the volumedata repository labelled with THAT profile, while
# the entry exportProfile names the metadata profile (export.go:922-924,
# exportlabels.go:157-158). Matching exportProfile alone would call such a
# repository unreferenced and downgrade it. A block-mode profile naming VBR
# has no repository counterpart -- VBR data takes a separate path and no
# StorageRepository is ever made for it -- so it simply never matches. Only
# vSphere estates carry a non-VBR block-mode profile.
if [ -f "$TEMP_DIR/rpc_read.ok" ] && _sr_list_readable "$TEMP_DIR/rpc_raw.json"; then
  jq -c --slurpfile vdAppsF "$TEMP_DIR/sr_vd_apps.json" \
      --slurpfile crpF "$TEMP_DIR/crp_items.json" --argjson crpRead "$CRP_READ" '
    (if ($vdAppsF | length) > 0 then $vdAppsF[0] else [] end) as $vd
    | { total: ((.items // []) | length),
        # #67: whether the ClusterRestorePoints were read. They feed only the
        # metadata expiry count, which is unknown (null) when they were not.
        crpRead: $crpRead,
        # #64: entries with an expiry date, for every namespace and policy.
        # The garbage collector retires an expired restore point with no
        # policy run, whatever the state of its policy. An imported entry
        # belongs to another cluster, and its retirement is catalog-only.
        # key joins the local entry of a run and its exported twin, so one
        # restore point is counted once. A manual restore point has no
        # runActionName, and the user sets its expiry, so two of them can
        # share every other label: its key is its own name.
        expiring: ([ (.items // [])[]? | (.metadata.labels // {}) as $l
                     | select($l | has("k10.kasten.io/expiresAt"))
                     | select($l | has("k10.kasten.io/importProfile") | not)
                     | { name: (.metadata.name // null),
                         ns: ($l["k10.kasten.io/appNamespace"] // null),
                         pname: ($l["k10.kasten.io/policyName"] // null),
                         pns: ($l["k10.kasten.io/policyNamespace"] // null),
                         ep: ($l["k10.kasten.io/exportProfile"] // null),
                         bp: ($l["k10.kasten.io/blockModeExportProfile"] // null),
                         type: ($l["k10.kasten.io/exportType"] // null),
                         exp: ($l["k10.kasten.io/expiresAt"] // null),
                         key: (if $l["k10.kasten.io/runActionName"] == null
                               then "name|" + (.metadata.name | tostring)
                               else ([ $l["k10.kasten.io/runActionName"], $l["k10.kasten.io/appNamespace"],
                                       $l["k10.kasten.io/appName"], $l["k10.kasten.io/expiresAt"] ] | map(tostring) | join("|")) end) } ]
                   # #67: an exported ClusterRestorePoint (appConfigOnly, the
                   # cluster-scoped resources of a run) writes to the metadata
                   # repository of its policy and exportProfile, never to a
                   # volumedata one, even with a blockModeExportProfile. A
                   # local one writes to no repository. crp marks them.
                   + [ ((($crpF[0] // {}).items // [])[]?) | (.metadata.labels // {}) as $l
                       | select($l | has("k10.kasten.io/expiresAt"))
                       | select($l | has("k10.kasten.io/importProfile") | not)
                       | select($l | has("k10.kasten.io/exportProfile"))
                       | { crp: true, ns: null,
                           pname: ($l["k10.kasten.io/policyName"] // null),
                           pns: ($l["k10.kasten.io/policyNamespace"] // null),
                           ep: ($l["k10.kasten.io/exportProfile"] // null),
                           bp: null,
                           type: ($l["k10.kasten.io/exportType"] // null),
                           exp: ($l["k10.kasten.io/expiresAt"] // null),
                           key: ("crp|" + (if $l["k10.kasten.io/runActionName"] == null
                                           then "name|" + (.metadata.name | tostring)
                                           else ([ $l["k10.kasten.io/runActionName"], $l["k10.kasten.io/expiresAt"] ] | map(tostring) | join("|")) end)) } ]),
        byNamespace: ([ (.items // [])[]? | (.metadata.labels // {}) as $l
                        | ($l["k10.kasten.io/appNamespace"] // null) as $ns
                        | select(($ns | type) == "string")
                        | select(($vd | index($ns)) != null)
                        | { ns: $ns,
                            profiles: ([ $l["k10.kasten.io/exportProfile"], $l["k10.kasten.io/blockModeExportProfile"] ]
                                       | map(select(type == "string")) | unique) } ]
                      | group_by(.ns)
                      | map({ key: .[0].ns,
                              value: { all: length,
                                       unlabelled: ([ .[] | select((.profiles | length) == 0) ] | length),
                                       byProfile: ([ .[] | .profiles[] ] | group_by(.)
                                                   | map({key: .[0], value: length}) | from_entries) } })
                      | from_entries) }' "$TEMP_DIR/rpc_raw.json" > "$TEMP_DIR/sr_rpc_index.json" 2>/dev/null \
    || printf 'null\n' > "$TEMP_DIR/sr_rpc_index.json"
else
  printf 'null\n' > "$TEMP_DIR/sr_rpc_index.json"
fi
jqe 'type == "object" or type == "null"' "$TEMP_DIR/sr_rpc_index.json" >/dev/null 2>&1 \
  || printf 'null\n' > "$TEMP_DIR/sr_rpc_index.json"
debug "Storage repository: restore point index $(jq -r 'if . == null then "unreadable" else "\(.total) listed, \(.byNamespace | length) volumedata namespace(s) referenced" end' "$TEMP_DIR/sr_rpc_index.json" 2>/dev/null)"

# The clock every maintenance age is measured against. KDL_NOW is a test hook:
# the fixtures are built relative to the instant they were generated, and read
# against the wall clock they aged a day at a time until `healthy` reported
# every repository OVERDUE. Honoured only when set, and only as an RFC3339 UTC
# instant -- anything else is ignored with a warning rather than failing the
# run, the same rule KDL_PARALLEL follows.
STORAGE_REPO_NOW=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
if [ -n "${KDL_NOW:-}" ]; then
  case "$KDL_NOW" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z)
      STORAGE_REPO_NOW=$KDL_NOW ;;
    *) warn "KDL_NOW ignored: '$KDL_NOW' is not an RFC3339 UTC instant (YYYY-MM-DDTHH:MM:SSZ)" ;;
  esac
fi

# #69: WHERE A LOCAL RESTORE POINT WITH AN EXPIRY DATE ACTUALLY WROTE. Its
# labels name no profile, so the expiry count could only infer the
# repository from the backup profile of its policy, which is wrong both ways:
# a policy can set that profile and write nothing through it (a configuration-
# only restore point: a critical with nothing to retire), and a profile can
# change after the run (on the oc11 lab the Quick DR restore points carry
# profileRef "storj" while the policy now backs up to "storj-new": the
# repository that holds the data was not counted -- the direction that hides a
# finding). The artifacts on the /details subresource say it: a Kanister
# artifact names its profile at meta.kanister.meta.profileRef.name (Quick DR,
# Kanister blueprints). Read on 9.0.6: a CSI snapshot is a "snapshot" artifact
# (type CSI) and the resource specs are "spec" artifacts; neither writes to a
# repository. Any other artifact kind -- GVS included, for which no sample has
# been seen -- or a Kanister artifact with no profile name is unknown and keeps
# the old rule. Only the local expiring entries are read (about 30-500 KB
# each), with the /details fan-out width, and each is reduced on arrival to
# what the count needs. A denied or failed read leaves no summary, and that
# entry keeps the old rule: an unknown never quietens a finding.
SR_RPC_ART_DIR="$TEMP_DIR/sr-rpc-art"
mkdir -p "$SR_RPC_ART_DIR"
# Candidates are only the entries that can change a count: local, an expiry
# not yet past the grace, and in the namespace of a volumedata repository or
# of the policy of a dr repository. A metadata repository never takes a local
# entry, and scheduled runs carry no expiry, so this stays a handful.
# STORAGE_REPO_MAINTENANCE holds the per-repository summaries here
# (contentType, policyName), not the StorageRepository objects.
_ep "$STORAGE_REPO_MAINTENANCE" | jq -c '[ .[]? | select(type == "object") | select(.contentType == "dr")
    | .policyName | select(type == "string") ] | unique' \
  > "$TEMP_DIR/sr_dr_pols.json" 2>/dev/null || printf '[]\n' > "$TEMP_DIR/sr_dr_pols.json"
jqe 'type == "array"' "$TEMP_DIR/sr_dr_pols.json" >/dev/null 2>&1 || printf '[]\n' > "$TEMP_DIR/sr_dr_pols.json"
jq -r --slurpfile vdF "$TEMP_DIR/sr_vd_apps.json" --slurpfile drF "$TEMP_DIR/sr_dr_pols.json" \
    --arg now "$STORAGE_REPO_NOW" --argjson grace "$RESIDUAL_EXPIRY_GRACE_DAYS" '
  def iso_epoch: try (strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch null;
  ($now | iso_epoch) as $n
  | ($vdF[0] // []) as $vd | ($drF[0] // []) as $dr
  | if . == null then empty else (.expiring // [])[]
    | select(.ep == null and (.crp != true) and (.name | type) == "string")
    | . as $c
    | select((($c.ns | type) == "string" and (($vd | index($c.ns)) != null))
             or (($c.pname | type) == "string" and (($dr | index($c.pname)) != null)))
    | ((.exp // null) | if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z$")
                        then (.[0:13] + ":" + .[14:16] + ":" + .[17:19] + "Z") | iso_epoch
                        elif type == "string" then iso_epoch else null end) as $x
    | select(($x == null) or ($n == null) or ($x + ($grace * 86400) >= $n))
    | .name end' "$TEMP_DIR/sr_rpc_index.json" 2>/dev/null \
  | sort -u > "$TEMP_DIR/sr-rpc-art-names.txt" || : > "$TEMP_DIR/sr-rpc-art-names.txt"
_art_i=0
while read -r _art_n; do
  [ -z "$_art_n" ] && continue
  ( $CLI get --raw "/apis/apps.kio.kasten.io/v1alpha1/restorepointcontents/$_art_n/details" 2>/dev/null \
      | jq -c --arg n "$_art_n" '
          [ (.status.restorePointContentDetails.artifacts // [])[]? | (if type == "object" then .meta else null end) ] as $m
          | { name: $n,
              artifacts: ($m | length),
              kinds: ([ $m[] | select(type == "object") | keys[] ] | unique),
              profiles: ([ $m[] | select(type == "object") | .kanister.meta.profileRef.name? | select(type == "string") ] | unique),
              unnamedKanister: ([ $m[] | select(type == "object") | select(has("kanister"))
                                  | select((.kanister.meta.profileRef.name? | type) != "string") ] | length),
              # An artifact with no meta, an empty one, or none of the known
              # kinds is not evidence that it wrote nowhere.
              unrecognised: ([ $m[] | select((type != "object")
                                 or (([ keys[] | select(. == "snapshot" or . == "spec" or . == "kanister") ] | length) == 0)) ]
                             | length) }' \
      > "$SR_RPC_ART_DIR/$(printf '%05d' "$_art_i").json" 2>/dev/null ) &
  _art_i=$((_art_i + 1))
  if [ $((_art_i % STORAGE_REPO_PARALLEL)) -eq 0 ]; then wait; fi
done < "$TEMP_DIR/sr-rpc-art-names.txt"
wait
cat "$SR_RPC_ART_DIR"/*.json 2>/dev/null \
  | jq -s -c 'map(select(type == "object" and (.name | type) == "string")) | map({key: .name, value: .}) | from_entries' \
    > "$TEMP_DIR/sr_rpc_art.json" 2>/dev/null || printf '{}\n' > "$TEMP_DIR/sr_rpc_art.json"
jqe 'type == "object"' "$TEMP_DIR/sr_rpc_art.json" >/dev/null 2>&1 || printf '{}\n' > "$TEMP_DIR/sr_rpc_art.json"
SR_RPC_ART_REQUESTED=$_art_i
SR_RPC_ART_READ=$(jq 'length' "$TEMP_DIR/sr_rpc_art.json" 2>/dev/null || echo 0)
case "$SR_RPC_ART_READ" in ''|*[!0-9]*) SR_RPC_ART_READ=0 ;; esac
debug "Storage repository: local expiring restore point artifacts read $SR_RPC_ART_READ of $SR_RPC_ART_REQUESTED"

# The two preconditions as published, measured on the same clock as every
# other age here.
SR_PRECONDITIONS_JSON=$(jq -cn \
  --argjson blk "$SR_DRBLOCK_PRESENT" --arg created "$SR_DRBLOCK_CREATED" --arg blkReason "$SR_DRBLOCK_REASON" \
  --argjson feat "$SR_FEAT_PRESENT" --argjson featCm "$SR_FEAT_CM_FOUND" \
  --arg featValue "$SR_FEAT_VALUE" --arg featReason "$SR_FEAT_REASON" --arg now "$STORAGE_REPO_NOW" '
  def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else . end;
  def epoch: try (ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch null;
  { drOwnershipBlock: {
      present: $blk,
      createdAt: (if ($blk == true) and ($created != "") then $created else null end),
      ageDays: (if ($blk == true) and ($created != "") then
                  (($now | epoch) as $n | ($created | epoch) as $c
                   | if ($n == null) or ($c == null) then null
                     elif $n < $c then 0 else ((($n - $c) / 86400) | floor) end)
                else null end),
      checked: ($blk != null),
      notCheckedReason: (if $blk == null then (if $blkReason == "" then "the read failed" else $blkReason end) else null end) },
    backgroundMaintenanceFeature: {
      present: $feat,
      value: (if $feat == true then $featValue else null end),
      configMapFound: $featCm,
      checked: ($feat != null),
      notCheckedReason: (if $feat == null then (if $featReason == "" then "the read failed" else $featReason end) else null end) } }' 2>/dev/null)
[ -n "$SR_PRECONDITIONS_JSON" ] || SR_PRECONDITIONS_JSON='null'
SR_DRBLOCK_AGE=$(_ep "$SR_PRECONDITIONS_JSON" | jq -c '.drOwnershipBlock.ageDays' 2>/dev/null)
case "$SR_DRBLOCK_AGE" in ''|*[!0-9]*) SR_DRBLOCK_AGE=null ;; esac

# The physical total across every repository, and the floor derived from it.
# Here, once, from the stored bytes each repository reported, so every
# repository is judged against the same number and the JSON can publish it.
STORAGE_REPO_ESTATE_BYTES=$(_ep "$STORAGE_REPO_MAINTENANCE" \
  | jq '[.[]?.storedBytes | select(type == "number")] | add // 0 | floor' 2>/dev/null)
case "$STORAGE_REPO_ESTATE_BYTES" in ''|*[!0-9]*) STORAGE_REPO_ESTATE_BYTES=0 ;; esac
STORAGE_REPO_STRANDED_FLOOR=$(jq -n --argjson e "$STORAGE_REPO_ESTATE_BYTES" \
  --argjson cap "$STORAGE_REPO_STRANDED_FLOOR_BYTES" --argjson f "$STORAGE_REPO_STRANDED_ESTATE_FRACTION" \
  '[$cap, ($e * $f)] | min | floor' 2>/dev/null)
case "$STORAGE_REPO_STRANDED_FLOOR" in ''|*[!0-9]*) STORAGE_REPO_STRANDED_FLOOR=$STORAGE_REPO_STRANDED_FLOOR_BYTES ;; esac

# ~96 KB of jq: a heredoc file read with -f, never an argument (Linux caps one
# argument at 131072 bytes; see REPORT_PROGRAM).
SR_MAINT_PROGRAM="$TEMP_DIR/kdl-sr-maint.jq"
{
  printf '%s\n' "$JQ_POLICY_KEY_LIB"
  cat <<'KDL_SR_MAINT_EOF'
  # Same RFC3339Nano tolerance as the per-repo filter, and wrapped in try so a
  # single unparseable timestamp degrades that one repo to "unknown age"
  # instead of erroring out and emptying the entire array.
  def ts_clean: if type == "string" then sub("\\.[0-9]+Z$"; "Z") else . end;
  # TWO DECIMALS, not floored. Flooring before comparing against the threshold
  # made the effective threshold 8 days while the README, the JSON note and the
  # HTML section text all promise 7: an age of 7.9 floored to 7, and 7 > 7 is
  # false, so everything in ]7d, 8d[ went unreported. The error under-declares
  # staleness, which is the direction that hides the very thing this check
  # exists to find.
  #
  # Identical defect to de65a80 item 3 in the residual-snapshots section, found
  # there by an independent audit and never grepped for elsewhere. Behaviour at
  # exactly 7 days is unchanged (not past it). Display rounds to one decimal.
  # Seconds -> "1h 2m 3s". null for anything that is not a non-negative number,
  # so a meaningless value is absent rather than mis-rendered.
  def human_duration:
    if (type != "number") or (. < 0) then null
    else
      (. / 3600 | floor) as $h
      | ((. % 3600) / 60 | floor) as $m
      | (. % 60) as $s
      | if $h > 0 then "\($h)h \($m)m \($s)s"
        elif $m > 0 then "\($m)m \($s)s"
        else "\($s)s" end
    end;
  def days_ago($now_iso; $then_iso):
    (try (
      ($now_iso | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) as $now_ts |
      ($then_iso | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) as $then_ts |
      ((($now_ts - $then_ts) / 86400) * 100 | round) / 100
    ) catch null);

  (if ($ownersF | length) > 0 then $ownersF[0] else null end) as $owners |
  (if ($rpcIndexF | length) > 0 then $rpcIndexF[0] else null end) as $rpcIndex |
  (if ($rpcArtF | length) > 0 then $rpcArtF[0] else {} end) as $rpcArt |
  # An expiry date already past by more than the grace of the residual-snapshots
  # section has had its retirement: on 9.0.6 Kasten deletes the RestorePoint and
  # leaves the RestorePointContent Unbound, still labelled, for weeks (three on
  # the lab, 30 days after expiry). Counting those kept a repository with no
  # live policy critical for a retirement that is already behind it. Same
  # hyphenated-time parse as exp_epoch there; an unparsable value is not past,
  # so it still counts (an unknown keeps the critical).
  def expiry_passed($e):
    ($e.exp | if type == "string"
              then (if test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z$")
                    then (.[0:13] + ":" + .[14:16] + ":" + .[17:19] + "Z") else . end)
              else null end) as $iso
    | if $iso == null then false
      else (days_ago($now; $iso)) as $d
           | ($d != null) and ($d > $expiryGrace) end;
  (if ($pcScopeF | length) > 0 then $pcScopeF[0] else {complete: true, read: []} end) as $pcScope |

  # #58: find the policy a repository names. Owners are keyed (namespace/name)
  # and the repository carries policyName AND policyNamespace. found = the
  # policy is in the set; missing = it provably is not (the set is complete, or
  # that namespace was read in full); unknown = it may live in a namespace that
  # could not be read, or the bare name matches several namespaces. Unknown
  # never reads as deleted: a deleted-owner verdict is the loud one.
  def owner_find($lp; $lns):
    if $owners == null or $lp == null then {st: "none"}
    elif $lns != null then
      (pkey($lns; $lp)) as $k
      | if ($owners | has($k)) then {st: "found", k: $k}
        elif ($owners | has(pkey(null; $lp))) then {st: "found", k: pkey(null; $lp)}
        elif ($pcScope.complete == true) or ((($pcScope.read // []) | index($lns)) != null) then {st: "missing"}
        else {st: "unknown"} end
    else
      [ $owners | keys[] | select(endswith("/" + $lp)) ] as $c
      | if ($c | length) == 1 then {st: "found", k: $c[0]}
        elif ($c | length) > 1 then {st: "unknown"}
        elif ($pcScope.complete == true) then {st: "missing"}
        else {st: "unknown"} end
    end;

  # WHO STILL RETIRES RESTORE POINTS INTO A REPOSITORY. Retirement is a phase
  # of a policy run (retire_policy.go:78-140): the policy retires its OWN
  # expired runs, so no run means no retirement -- a deleted policy has no
  # runs and a paused one does not run. An on-demand policy runs, but it has
  # no retention, so it retires nothing either (#64). Keyed by content type, because the
  # three are owned differently:
  #   metadata   - one per (policy, profile). The label names the owner, and
  #                it retains only while it still exports to THIS profile.
  #                Every export action is read -- a 9.0 policy can carry a
  #                second, additional export -- never the first alone.
  #   dr         - the same, except Quick DR backs up to backupParameters
  #                .profile with no export action; only the Exported Catalog
  #                Snapshot variant adds one, and the repository object cannot
  #                tell the two apart, so either profile counts.
  #   volumedata - one per (namespace UID, profile), SHARED by every policy
  #                protecting that namespace with that profile. A live policy
  #                exporting to the profile retains into it when its selector
  #                covers the namespace -- through the shared resolver -- or
  #                when it is the labelled first writer, whose own expired runs
  #                still retire here whatever its selector says today.
  #                NOT SEEN: any OTHER policy that exported here while its
  #                selector covered the namespace, and no longer covers it.
  #                Its own expired runs still retire here, exactly as the first
  #                writer does, and nothing in its current spec shows it. So
  #                state can read false where a retainer exists: a warning
  #                where a critical was earned, the direction a downgrade errs
  #                in, and never worse than 2.6, where idleness alone
  #                downgraded. Rare, and not closed here.
  # state is three-state; an unresolvable selector on an exporter that might
  # cover the namespace is null, and null never quietens a finding.
  def retention($r):
    ($r.exportProfile // null) as $prof
    | ($r.policyName // null) as $lp
    | if $owners == null then {state: null, live: [], paused: [], stopped: null}
      elif ($r.contentType == "metadata") or ($r.contentType == "dr") then
        (owner_find($lp; $r.policyNamespace)) as $f
        | (if ($lp == null) or ($prof == null) then {state: null, live: [], paused: [], stopped: null}
         elif $f.st == "missing" then {state: false, live: [], paused: [], stopped: "deleted"}
         elif $f.st != "found" then {state: null, live: [], paused: [], stopped: null}
         else ($owners[$f.k]) as $o
              | (if $r.contentType == "dr" then (($o.exportProfiles // []) + ($o.backupProfiles // []))
                 else ($o.exportProfiles // []) end) as $ps
              | (($o.actionsReadable == true) and ($o.exportProfilesComplete == true)
                 and (($r.contentType != "dr") or ($o.backupProfilesComplete == true))) as $complete
              | if (($ps | index($prof)) == null) and ($complete | not) then {state: null, live: [], paused: [], stopped: null}
                elif ($ps | index($prof)) == null then {state: false, live: [], paused: [], stopped: "no-longer-exports"}
                elif $o.paused == true then {state: false, live: [], paused: [$lp], stopped: null}
                elif ($o.paused == false) and ($o.onDemand == true)
                  then {state: false, live: [], paused: [], onDemand: [$lp], stopped: null}
                elif $o.paused == false then {state: true, live: [$lp], paused: [], stopped: null}
                else {state: null, live: [], paused: [], stopped: null} end
         end)
      elif $r.contentType == "volumedata" then
        (if ($prof == null) or ($r.appName == null) then {state: null, live: [], paused: [], stopped: null}
         else [ $owners | to_entries[] | select(((.value.exportProfiles // []) | index($prof)) != null) ] as $exp
              | (owner_find($lp; $r.policyNamespace)) as $f
              | ($f.k // null) as $lk
              # The first writer counts whatever its selector says now: retirement
              # acts on past runs. A former exporter would too, and is NOT SEEN (above).
              | [ $exp[] | select((((.value.covers // []) | index($r.appName)) != null) or (.key == $lk)) ] as $cov
              | [ $cov[] | select((.value.paused == false) and (.value.onDemand != true)) | .value.name ] as $live
              | [ $cov[] | select(.value.paused == true) | .value.name ] as $pz
              | [ $cov[] | select((.value.paused == false) and (.value.onDemand == true)) | .value.name ] as $od
              | if ($live | length) > 0 then {state: true, live: $live, paused: $pz, onDemand: $od, stopped: null}
                elif ([ $cov[] | select(.value.paused == null) ] | length) > 0 then {state: null, live: [], paused: $pz, onDemand: $od, stopped: null}
                elif ([ $exp[] | select((.value.coverageResolvable != true) and (.key != $lk)) ] | length) > 0
                  then {state: null, live: [], paused: $pz, onDemand: $od, stopped: null}
                # #58: the policy set is partial, so a retainer may live in a
                # namespace that was not read -- no retainer cannot be claimed.
                elif ($pcScope.complete != true) then {state: null, live: [], paused: $pz, onDemand: $od, stopped: null}
                # A policy whose export profiles could not be read in full
                # might export here, so no retainer cannot be claimed past it
                # -- but only past one that could cover this namespace: its
                # selector covers it or cannot be resolved, or it is the
                # labelled first writer. Unscoped, one half-written policy
                # anywhere voided the answer for every volumedata repository.
                # Not scoped to the exporters of this profile ($exp) as the
                # coverage guard above is: an incomplete read is exactly what
                # keeps a policy off that list.
                elif ([ $owners | to_entries[]
                        | select((.value.actionsReadable != true) or (.value.exportProfilesComplete != true))
                        | select((((.value.covers // []) | index($r.appName)) != null)
                                 or (.value.coverageResolvable != true) or (.key == $lk)) ] | length) > 0
                  then {state: null, live: [], paused: $pz, onDemand: $od, stopped: null}
                else {state: false, live: [], paused: $pz, onDemand: $od, stopped: null} end
         end)
      else {state: null, live: [], paused: [], stopped: null} end;

  map(
    retention(.) as $ret
    | . + {
      # null, not -1. The sentinel meant "never ran" and collided with a
      # clock-skewed future timestamp, which a live cluster produced: a
      # repository 29 days ahead of the operator floored to a negative age and
      # rendered as "OK (-29d)". A number cannot carry "no answer".
      # Clamped at 0 for the same reason as daysSinceLastSuccess below: a node
      # clock ahead of the operator must read as "just now", never as a
      # negative age. The clamp was originally written on the sibling field
      # only, so this one went on rendering "OK (-29.9d)" on the ts-future
      # fixture -- the same one-of-two-sites miss as b45ed9d.
      daysSinceLastMaintenance: (
        if .lastFullMaintenanceTime != null then
          (days_ago($now; .lastFullMaintenanceTime)
           | if . == null then null elif . < 0 then 0 else . end)
        else
          null
        end
      ),
      # Age of the repository itself, clamped like its siblings. null when the
      # creation date is absent or unparseable -- and an unknown age is treated
      # as old, the loud direction, so a read failure cannot quieten a
      # never-maintained repository.
      daysSinceCreation: (
        if .creationTimestamp != null then
          (days_ago($now; .creationTimestamp)
           | if . == null then null elif . < 0 then 0 else . end)
        else
          null
        end
      ),
      # Clamped like its siblings: a node clock ahead of the operator reads as
      # "written just now", never as a negative age that would then compare
      # below the inactivity threshold and call an idle repository active.
      daysSinceLastWrite: (
        if .lastWriteTime != null then
          (days_ago($now; .lastWriteTime)
           | if . == null then null elif . < 0 then 0 else . end)
        else
          null
        end
      ),
      # Does the thing that owns this repository still exist? Three-state
      # throughout: null when the list could not be read OR when the
      # repository carries no such label, because "no answer" and "the owner
      # is gone" lead a reader to opposite actions.
      #
      # Bind the name BEFORE index(): `$list | index(.)` searches the array
      # inside itself and always returns 0, silently, which is a trap this
      # repo has hit before.
      profileMissing: (
        (.exportProfile // .importProfile) as $p
        | if ($profileNames == null) or ($p == null) then null
          else (($profileNames | index($p)) == null)
          end
      ),
      policyMissing: (
        (.policyName) as $p
        | if ($policyNames == null) or ($p == null) then null
          else (owner_find($p; .policyNamespace)) as $f
               | if $f.st == "missing" then true
                 elif $f.st == "found" then false
                 else null end
          end
      ),
      # spec.paused of the policy that owns this repository. null when the
      # policy list could not be read, when the repository names no policy, or
      # when that policy is gone -- a deleted owner is policyMissing, and must
      # not read as an owner that is merely not paused.
      # volumedata only. The restore points that still reference this
      # repository namespace: those exported through its profile, plus those
      # naming no profile at all -- the conservative direction, since one may
      # sit anywhere. null when the list could not be read, when it is empty
      # cluster-wide (more likely a partial read than a true zero on a cluster
      # with exports), or when the namespace is not known. appName is the
      # label; status.appName was equal on all 97 volumedata repositories of
      # a live cluster.
      restorePointRefs: (
        if .contentType != "volumedata" then null
        elif $rpcIndex == null then null
        elif (($rpcIndex.total // 0) == 0) then null
        elif .appName == null then null
        # Counted as ENTRIES. With no profile label on the repository every
        # entry for the namespace counts, and summing the per-profile counts
        # would count an entry carrying both profile labels twice.
        else ($rpcIndex.byNamespace[.appName] // {all: 0, unlabelled: 0, byProfile: {}}) as $e
             | if .exportProfile == null then ($e.all // 0)
               else ($e.unlabelled // 0) + (($e.byProfile // {})[.exportProfile] // 0) end
        end
      ),
      # #64: restore points that write to this repository and carry an
      # expiry date. K10 retires each one when it expires, with no policy
      # run, so unreclaimed space can still grow whatever the policy state.
      # Where an entry writes:
      #   exported (exportProfile set) - metadata and dr: the repository of
      #     its policy and that profile. volumedata: the repository of its
      #     namespace and its exportProfile or blockModeExportProfile, unless
      #     it is appConfigOnly (configuration, no volume data).
      #   local (no profile label) - only through backupParameters.profile
      #     of its policy: Kanister, GVS and Quick DR write there. A policy
      #     can set that profile and write nothing through it; such an entry
      #     still counts, which can keep a repository critical with nothing
      #     to retire. Accepted: it never hides a finding. Never metadata.
      #     An entry with no policy, such as a manual snapshot, writes
      #     through a profile that the list does not name, so it counts for
      #     every volumedata repository of its namespace.
      # An expiry past by more than the grace is a retirement already made
      # and does not count (expiry_passed).
      # A restore point is counted once, though its local entry and its
      # exported twin can both match. 0 when the list was read and nothing
      # matches; null when it was not, or this repository cannot be matched.
      # An empty list that was read counts as 0, unlike restorePointRefs: no
      # expiry date means nothing to retire on its own.
      expiringRestorePoints: (
        . as $r
        | def same_policy($e):
            ($e.pname == $r.policyName)
            and (($e.pns == null) or ($r.policyNamespace == null) or ($e.pns == $r.policyNamespace));
          # Unknown counts: a policy not found, or with a backup profile it
          # does not name, may back up here.
          def backs_up_here($e):
            owner_find($e.pname; $e.pns) as $f
            | if $f.st != "found" then true
              else $owners[$f.k] as $o
                   | if ($o.actionsReadable == true) and ($o.backupProfilesNamed == true)
                     then (($o.backupProfiles // []) | index($r.exportProfile)) != null
                     else true end
              end;
          # #69: a local entry whose artifacts were read writes here only when
          # a Kanister artifact names this profile. An artifact kind other than
          # snapshot (CSI), spec and a named Kanister one is unknown and counts.
          # Not read: the policy rule above.
          def local_writes_here($e):
            ($rpcArt[$e.name // ""] // null) as $a
            # No artifact at all is no evidence of where it wrote: old rule.
            | if ($a == null) or (($a.artifacts // 0) == 0) then backs_up_here($e)
              elif (($a.profiles // []) | index($r.exportProfile)) != null then true
              elif (($a.unnamedKanister // 0) > 0) then true
              elif (($a.unrecognised // 0) > 0) then true
              elif ([ ($a.kinds // [])[] | select(. != "snapshot" and . != "spec" and . != "kanister") ] | length) > 0 then true
              else false end;
          if $rpcIndex == null then null
          elif $r.exportProfile == null then null
          elif $r.contentType == "volumedata" then
            (if $r.appName == null then null
             else [ ($rpcIndex.expiring // [])[] as $e
                    | select($e.crp != true)
                    | select($e.ns == $r.appName)
                    | select(expiry_passed($e) | not)
                    | select(if $e.ep != null
                             then ($e.type != "appConfigOnly")
                                  and (($e.ep == $r.exportProfile) or ($e.bp == $r.exportProfile))
                             else local_writes_here($e) end)
                    | $e.key ] | unique | length end)
          elif ($r.contentType == "metadata") or ($r.contentType == "dr") then
            (if $r.policyName == null then null
             else [ ($rpcIndex.expiring // [])[] as $e
                    | select(($e.crp != true) or ($r.contentType == "metadata"))
                    | select(same_policy($e))
                    | select(expiry_passed($e) | not)
                    | select(if $e.ep != null then $e.ep == $r.exportProfile
                             elif $r.contentType == "dr" then local_writes_here($e)
                             else false end)
                    | $e.key ] | unique | length
                  # #67: a metadata repository also receives exported
                  # ClusterRestorePoints. While they are unread a zero is
                  # unknown; a count found in the RestorePointContents stands.
                  | if (. == 0) and ($r.contentType == "metadata") and ($rpcIndex.crpRead != true) then null else . end
             end)
          else null end
      ),
      # Age of the storage scan the snapshot count and sizes came from. Same
      # null-not-sentinel and future-clamp rules as its siblings.
      daysSinceStorageScan: (
        if .storageUsageTime == null then null
        else (days_ago($now; .storageUsageTime)
              | if . == null then null elif . < 0 then 0 else . end)
        end
      ),
      # Was the zero counted AFTER the last write? The snapshot count is
      # refreshed only by a successful storage scan, so it can be stale both
      # ways: high when restore points retired after the scan, and LOW when an
      # export after the scan added snapshots it never counted. A zero proves
      # every restore point retired only when its scan ended at least an hour
      # after the last write. The hour absorbs clock skew between the writer
      # of modifiedTime and the scan, two different components; about seven
      # minutes was seen on a lab cluster. Then the zero is the newest
      # evidence, and nothing is left to retire. false when the count is not
      # zero or came too early, null when the count or either time is unknown.
      countZeroAfterWrite: (
        if (.snapshotCount | type) != "number" then null
        elif .snapshotCount != 0 then false
        else (try (((.snapshotCountTime | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime)
                    - (.lastWriteTime | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime)) >= 3600)
              catch null)
        end
      ),
      retainer: $ret.state,
      retainerPolicies: $ret.live,
      retainerPausedPolicies: $ret.paused,
      retainerOnDemandPolicies: ($ret.onDemand // []),
      # metadata and dr only: the labelled owner is gone (deleted), or exists
      # and no longer backs up or exports to this profile (no-longer-exports).
      ownerStopped: $ret.stopped,
      ownerPolicyPaused: (
        (.policyName) as $p
        | if ($owners == null) or ($p == null) then null
          else (owner_find($p; .policyNamespace)) as $f
               | if $f.st != "found" then null else $owners[$f.k].paused end
          end
      ),
      # true when a maintenance time exists but its age could not be computed.
      maintenanceAgeUnknown: (
        (.lastFullMaintenanceTime != null) and (days_ago($now; .lastFullMaintenanceTime) == null)
      ),
      # Age of the last run we have evidence SUCCEEDED, as opposed to the last
      # run that left a timestamp behind. null means not determinable - never a
      # sentinel number: daysSinceLastMaintenance overloads -1 for "never ran",
      # which a future timestamp under clock skew collides with (observed on a
      # live cluster with node NTP drift, rendering "OK (-29d)"). Clamped at 0
      # so a clock ahead of the operator reads as "just now" rather than
      # negative.
      daysSinceLastSuccess: (
        if .lastSuccessfulMaintenanceTime == null then null
        else (days_ago($now; .lastSuccessfulMaintenanceTime)
              | if . == null then null elif . < 0 then 0 else . end)
        end
      ),
      lastSuccessAgeUnknown: (
        (.lastSuccessfulMaintenanceTime != null)
        and (days_ago($now; .lastSuccessfulMaintenanceTime) == null)
      ),
      # --- owner pod: the only live signal ---------------------------------
      # Three-state throughout. null when the pod list could not be read,
      # because "we cannot see" must not render as "not running".
      #
      # PRESENT and RUNNING are deliberately separate. A pod stuck Pending is
      # not executing maintenance, it is failing to start - and it is precisely
      # the stall worth reporting, so it must not satisfy the gate that
      # suppresses an overdue finding. Collapsing the two would have hidden the
      # case this fixture was written for.
      maintenancePodPresent: (
        . as $r
        | if $podsReadable != true then null
          else (([ $maintPods[] | select(.type == "maintenance") | select(.repo == $r.name) ] | length) > 0) end
      ),
      maintenanceRunning: (
        . as $r
        | if $podsReadable != true then null
          else (([ $maintPods[] | select(.type == "maintenance") | select(.repo == $r.name) | select(.phase == "Running") ] | length) > 0) end
      ),
      # Phase recorded VERBATIM, not mapped onto states I predicted, so an
      # unexpected phase is visible instead of silently bucketed.
      maintenancePodPhase: (
        . as $r | ([ $maintPods[] | select(.type == "maintenance") | select(.repo == $r.name) | .phase ] | first // null)
      ),
      maintenancePodBlockedReason: (
        . as $r | ([ $maintPods[] | select(.type == "maintenance") | select(.repo == $r.name) | .blockedReason | select(. != null) ] | first // null)
      ),
      maintenanceRunningSince: (
        . as $r | ([ $maintPods[] | select(.type == "maintenance") | select(.repo == $r.name) | .startTime | select(. != null) ] | first // null)
      ),
      maintenanceRunningSeconds: (
        . as $r
        | ([ $maintPods[] | select(.type == "maintenance") | select(.repo == $r.name) | .startTime | select(. != null) ] | first // null) as $st
        | if $st == null then null
          else (try (((($now | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
                      - ($st | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
                     | if . < 0 then 0 else . end) catch null)
          end
      ),
      # Every pod acting on this repository, by kind: maintenance, upgrade,
      # scan, or other (an owner pod whose annotation is none of these, shown
      # verbatim). null when the pod list could not be read. The maintenance*
      # fields above read maintenance pods only: an upgrade or a scan is not
      # full maintenance, and an upgrade pod carrying the kanister label used
      # to read as maintenance in progress.
      #
      # A scan pod is matched on its name or on its name plus a suffix: the
      # observed shape is repo-access-<repo>, and a generated suffix would
      # otherwise hide a scan in flight. Repository names end in a random
      # suffix of their own, so no repository name is another plus "-".
      repositoryPods: (
        . as $r
        | if $podsReadable != true then null
          else [ $maintPods[]
                 | select((.repo == $r.name)
                          or ((.type == "scan") and (.repo | startswith($r.name + "-"))))
                 | {type, phase, annotation} ]
          end
      ),
      # Is the repository HELD right now -- an owner pod of any kind running?
      # This is the gate on OVERDUE and on a first run falling due, not
      # maintenanceRunning. An upgrade holds the same <repo>-owner name, so
      # maintenance cannot run beside it and the repository is legitimately
      # unmaintained while it runs; a scan pod holds nothing. Running phase
      # only, as before: a Pending pod is not working, it is failing to start,
      # and that is the stall worth seeing. null when the pods are unreadable.
      ownerPodRunning: (
        . as $r
        | if $podsReadable != true then null
          else (([ $maintPods[] | select(.type != "scan") | select(.repo == $r.name)
                   | select(.phase == "Running") ] | length) > 0) end
      ),

      # --- schedule adherence ----------------------------------------------
      # nextFullMaintenanceTime is anchored to the last COMPLETED run, verified
      # on every repository of a live cluster, so it does not advance while a
      # run executes. A repository mid-run therefore looks overdue by however
      # long the run has taken - which is why any verdict built on this must be
      # gated on maintenanceRunning. Collected as a signed number: negative
      # simply means not yet overdue, and that is information, not an error.
      # "Not due yet" would be a stronger claim than the data supports: a
      # first run an hour past its schedule but inside one interval of grace
      # IS due, it is just not late enough to report.
      overdueSeconds: (
        if .nextFullMaintenanceTime == null then null
        else (try ((($now | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
                   - (.nextFullMaintenanceTime | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
              catch null)
        end
      ),
      # Overdue expressed in units of the repository OWN full interval, read
      # from maintenanceInfo.full.interval rather than assumed. Full maintenance
      # is scheduled daily -- it is quick maintenance and storage scans that
      # cycle more often -- so 1.0 means one daily run was skipped. Kept
      # relative rather than hard-coded to 24h so the threshold still holds if
      # a repository is configured differently, without pretending that is
      # common.
      overdueIntervals: (
        (if .nextFullMaintenanceTime == null then null
         else (try ((($now | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
                    - (.nextFullMaintenanceTime | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
               catch null)
         end) as $od
        | if ($od == null) or ((.fullIntervalSeconds // 0) <= 0) then null
          else (($od / .fullIntervalSeconds) * 100 | round) / 100
          end
      ),

      # Age of the K10 procedure record itself, where one survives. This is the
      # authoritative clock for "was this run recent" - daysSinceLastSuccess is
      # task-derived and available far more often, but it is the weaker source.
      # Same null-not-sentinel and future-clamp rules as above.
      daysSinceProcedure: (
        if .procedureEndTime == null then null
        else (days_ago($now; .procedureEndTime)
              | if . == null then null elif . < 0 then 0 else . end)
        end
      ),
      # Age of the newest exit-0 success that counts. Same rules as its
      # siblings.
      daysSinceExitZeroSuccess: (
        if .exitZeroSuccessTime == null then null
        else (days_ago($now; .exitZeroSuccessTime)
              | if . == null then null elif . < 0 then 0 else . end)
        end
      ),
      # Age of the newest SUCCESSFUL procedure. Same null-not-sentinel and
      # future-clamp rules as its sibling above, because a skewed clock
      # produces a negative here just as readily.
      daysSinceProcedureSuccess: (
        if .procedureSuccessTime == null then null
        else (days_ago($now; .procedureSuccessTime)
              | if . == null then null elif . < 0 then 0 else . end)
        end
      ),
      # A duration below zero is not a duration. It arises from
      # completedTime - scheduledTime when a run was triggered by hand:
      # scheduledTime then holds the slot the run did not wait for, and a live
      # cluster produced -12283s that way.
      #
      # The old formatter made it worse. Its `if h > 0 ... elif m > 0 ... else`
      # chain drops the hours and minutes entirely when they are negative, so
      # -12283s (-3h24m43s) rendered as "-43s": a wrong display of a wrong
      # number. Refuse it instead of decomposing it.
      lastRunDurationHuman: (.lastRunDurationSeconds | human_duration),
      # The task span: first task start to last task end of the newest observed
      # run. This is literally what #48 asked for, and unlike the command
      # window it exists whenever there is any task history -- the procedure
      # record it comes from is evicted within hours on a busy repository, so
      # publishing only that left the Duration column empty on most rows of a
      # large estate. Both measure the execution window and both exclude queue
      # time, which is the promise the section makes; they differ only in which
      # record supplied the number.
      lastRunSpanHuman: (.lastRunSpanSeconds | human_duration),
      lastFullMaintenanceDurationHuman: (.lastFullMaintenanceDurationSeconds | human_duration),
    }
  )
  # SECOND stage: the two judgements the status ladder rests on, PUBLISHED
  # rather than computed inline in the ladder. They were inline, and the
  # renderers then had to guess which age the verdict had used -- printing
  # daysSinceLastMaintenance beside the word "success" in three places, and
  # "unknown days" for a repository whose staleness had just been decided from
  # a number sitting in the same object. One expression, one answer, read by
  # the ladder and by all three renderers.
  | map(
    . + {
      # THREE-DEEP PRECEDENCE, most specific first.
      #
      # The inner MaintenanceRun command is the run itself. The procedure
      # wraps four more commands - RepoStatus, MaintenanceInfo, SnapshotList,
      # BlobStats - and reports failure if ANY of them fails, so keying on the
      # procedure alone would call it a maintenance failure when only post-run
      # bookkeeping broke. Task evidence comes last because it cannot see a
      # launch failure at all: nothing ran, so nothing was recorded, and the
      # newest task cluster is the previous good run.
      #
      # Not an OR across the three. Each is blind in a way the others are not,
      # and ORing lets the blind one vote. null means none of them answered.
      runFailed: (
        if .maintenanceCommandSucceeded != null then (.maintenanceCommandSucceeded == false)
        elif .procedureSucceeded != null        then (.procedureSucceeded == false)
        elif .lastRunSucceeded != null          then (.lastRunSucceeded == false)
        else null end
      ),
      # The age of the last run we have evidence SUCCEEDED. Task-derived where
      # there is task history; otherwise the procedure record, which is the
      # only source for a repository whose task history is present and empty -
      # daysSinceProcedure was computed, called "the authoritative clock" in
      # its own comment, and read by nothing, so such a repository reported
      # "no evidence either way" with 60 days of evidence in the object.
      #
      # The procedure fallback reads the newest SUCCESSFUL procedure, not the
      # newest procedure gated on it having succeeded. Those differ in exactly
      # the case that matters: last night failed, the night before succeeded.
      # Gating on $mrun made the success undatable there, so the repository
      # scored FAILING_STALE -- a CRITICAL -- when a success one day old means
      # FAILING, a warning. Where the newest run did succeed the two sources
      # are the same record, so nothing changes for the case that already
      # worked.
      #
      # Still null when no success survives the window: recentResults holds 10
      # entries and is SHARED with StorageScan, so a success can age out. Null
      # keeps the critical, which is the safe direction -- an undatable success
      # is precisely the unknown that must not quieten a finding.
      #
      # PRECEDENCE, and it is deliberately NOT the order the failure ladder
      # uses. Do not "make these consistent" - it has been proposed once
      # already, and it turns a finding into a pass.
      #
      # runFailed ranks the procedure ABOVE the task history, because a
      # failure reported by any source is a failure. The success DATE ranks
      # them the other way round, because the two sources answer different
      # questions:
      #
      #   task clock      - when did a run last finish with no failed task AND
      #                     its full expected task set?
      #   procedure clock - when did K10 last record the procedure as
      #                     succeeded?
      #
      # A procedure success means the run completed without erroring. It does
      # NOT mean every task ran; only the task history can say that. So the
      # task history is the stronger evidence for a success and the weaker
      # evidence for a failure. Believe any source about failure, require the
      # better source about success.
      #
      # The case that makes it concrete, and it is reachable: a run executes 8
      # of its 9 tasks, fails nothing, and K10 records it as succeeded.
      # complete() is false, so it is not a task success, and the task clock
      # falls back to the last complete run - 12 days earlier when this was
      # measured. Taking the NEWER of the two clocks there reported the
      # repository OK while it had skipped a required task every night for 12
      # days, with lastRunComplete=false sitting in the JSON driving nothing.
      # That is this branch defect rebuilt out of the two clocks.
      #
      # The procedure clock is a FALLBACK, for a repository whose task history
      # cannot be read at all. It never overrides a task-derived answer.
      # GATED ON taskHistoryAvailable, which is what the paragraph above
      # always said and the code did not do. Readable history holding no good
      # run is not a gap to fill in -- it is evidence that nothing succeeded,
      # and stronger evidence than an absent history. Letting the procedure
      # clock answer there inverted the severity: a repository whose every
      # recorded run carried a failed task reported OK, while the same
      # repository with one good run twelve days ago reported FAILING_STALE.
      # THE EXIT-0 RECORD sits beside the procedure record. Where the task
      # history is readable, every exit-0 success it supports is already a
      # task success above -- short or not -- so the record adds nothing
      # there. Where the history cannot be read, both are K10 records of Kopia
      # exiting 0 on a full run, so the NEWER of the two is the success age:
      # the procedure record is gone within hours on a busy repository, the
      # exit-0 record is retained five deep and never evicted. They agree on a
      # healthy cluster; taking the newer means neither can make a success
      # look older than it is.
      successAgeDays: (
        if .daysSinceLastSuccess != null then .daysSinceLastSuccess
        elif (.taskHistoryAvailable != true)
             and ((.daysSinceExitZeroSuccess != null) or (.daysSinceProcedureSuccess != null))
          then ([ .daysSinceExitZeroSuccess, .daysSinceProcedureSuccess ] | map(select(. != null)) | min)
        # "Readable history with no good run" is only evidence when there ARE
        # runs to judge. runs:{} is present-and-empty -- taskHistoryAvailable
        # is true and observedRunCount is 0 -- and the task history then says
        # nothing at all, so the procedure record must answer. Gating on
        # readability alone lost the success date there: a repository whose
        # newest procedure succeeded reported UNKNOWN, and one whose newest
        # failed after an older success went back to FAILING_STALE, the false
        # critical this branch removed. The state is not hypothetical; a live
        # cluster carries runs:{} beside nine procedure records.
        elif ((.taskHistoryAvailable != true) or (.observedRunCount == 0))
             and (.daysSinceProcedureSuccess != null)
          then .daysSinceProcedureSuccess
        else null end
      ),
      # What the K10 repositories service is doing with this repository, first
      # match wins. Here, from inputs the stages above have already added --
      # never beside them in one constructor.
      #   read-only - status.readOnly: excluded from background processing.
      #               First: a read-only repository is never processed here,
      #               whatever else holds.
      #   blocked   - the Kasten DR ownership block is in place: the service
      #               processes no repository until it is removed. Above
      #               running and scheduled on purpose: it is cluster-wide and
      #               authoritative -- a timer, if one is still visible, only
      #               fires into the blocked loop, and a blocked process cannot
      #               start a pod, so one that is present is a leftover from
      #               before the restore.
      #   running   - an owner or repo-access pod is present, Pending included.
      #               The service clears the timer while a procedure runs, so
      #               without this a scan in flight would read as dropped.
      #               k10SchedulerPodType says which: a scan pod is never full
      #               maintenance, and nothing that asks whether FULL
      #               maintenance is running reads this state.
      #   scheduled - the service holds a timer (nextProcessTime).
      #   parked    - no timer, and the service own idle rule holds. After
      #               scheduled on purpose: a timer beats the computation.
      #   dropped   - no timer, not parked, and the pod list was readable.
      #   null      - not determinable: the pod list could not be read, or the
      #               idle rule could not be evaluated, so parked cannot be
      #               told from dropped. Deliberately not dropped: a timestamp
      #               this filter fails to parse says nothing about what the
      #               service decided, and the dropped sentence would tell the
      #               reader a restart retries a repository the service may
      #               have parked. The status is still judged from the
      #               evidence, so null hides no finding.
      k10SchedulerState: (
        if .readOnly == true then "read-only"
        elif $drBlocked == true then "blocked"
        elif (.repositoryPods != null) and ((.repositoryPods | length) > 0) then "running"
        # Background maintenance switched off in k10-features. Below "running"
        # and not above it, unlike the DR block: the block stops K10 touching
        # the repository at all, while this leaves storage scans running, so a
        # pod may legitimately be acting on it. Above the three rungs that
        # follow, for the reason the block is: "scheduled", "parked" and
        # "dropped" all describe a service that is deciding when to maintain
        # this repository, and a service with maintenance switched off is not.
        # Without this rung a parked repository read IDLE - "Not a fault" -
        # under a section note saying no repository is maintained, and a
        # dropped one promised a retry that no write and no crypto-svc restart
        # can deliver.
        elif $featPresent == false then "maintenance-off"
        elif .nextProcessTime != null then "scheduled"
        elif .k10Parked == true then "parked"
        elif (.detailsAvailable == true) and (.repositoryPods != null) and (.k10Parked == false) then "dropped"
        else null end
      ),
      k10SchedulerPodType: (
        if (.readOnly == true) or (.repositoryPods == null) or ((.repositoryPods | length) == 0) then null
        else ([ .repositoryPods[].type ]) as $t
             | if ($t | index("maintenance")) != null then "maintenance"
               elif ($t | index("upgrade")) != null then "upgrade"
               elif ($t | index("other")) != null then "other"
               else "scan" end
        end
      ),
      # The start-up skip holds, so a restart will not retry this repository.
      # true or null, never false: the rule NOT holding does not make a
      # restart the remedy.
      k10RestartWontHelp: (if .tenFailuresSinceWrite == true then true else null end)
    }
  )
  # THIRD stage. status must not live in the same object construction as the
  # fields it reads: inside `. + {...}` the `.` is the INPUT, so sibling keys
  # being added alongside are invisible. daysSinceLastSuccess,
  # maintenanceRunning and overdueIntervals are all added above, so referring
  # to them from a sibling status silently saw null and every repository came
  # out UNKNOWN. Staging the pass is the fix that cannot regress, where
  # hand-inlining each recomputation would drift.
  | map(
    # firstRunDue is computed HERE, before the constructor, and bound. Inside
    # `. + {...}` the `.` is the INPUT, so a sibling key added alongside is
    # invisible -- the exact trap this stage exists to avoid, which caught the
    # scheduler-note guard below once already (it read `.firstRunDue`, got
    # null, and never fired). Both the published key and every reader inside
    # the constructor now read $firstRunDue, so they cannot disagree.
    (
      (if .fullIntervalSeconds == null then 86400 else .fullIntervalSeconds end) as $iv
      | if .ownerPodRunning == true then false
        elif .daysSinceCreation == null then true
        else (((.daysSinceCreation * 86400) > $iv) or ((.overdueSeconds // 0) > $iv))
        end
    ) as $firstRunDue
    | . + {
      # Has the FIRST full maintenance fallen due? Only meaningful for a
      # repository with no run in its history, and it decides whether an empty
      # history is a finding or simply a new repository.
      #
      # IN THE THIRD STAGE ON PURPOSE. It was first written beside
      # daysSinceCreation in the second, where that field is a sibling being
      # added by the same constructor and therefore invisible -- so it read
      # null, took the "creation time cannot be dated" branch, and returned
      # true for a repository two hours old. The comment directly above
      # describes exactly this trap, and it still caught the next field added.
      #
      # Measured against the SCHEDULE, not the staleness threshold. Keying it
      # off maintenanceThresholdDays called anything under that threshold "not due"
      # while full maintenance runs DAILY, so a 3-day-old repository that had
      # never run -- two cycles missed -- read as normal, while the HTML
      # legend said "normal under a day old". The legend now states this rule
      # instead of a fixed day, so the two cannot drift apart again.
      #
      # fullIntervalSeconds is the authority where it exists; where it does
      # not, the fallback is the daily interval Kasten schedules, which is
      # what the legend already promises.
      #
      # Never null itself: an undatable creation time cannot excuse an empty
      # history, so it counts as DUE -- the same direction as an undated write
      # counting as active.
      # GUARDED THE SAME WAY AS OVERDUE, which keys off the same signal. The
      # first cut treated any overdueSeconds > 0 as due, with no grace and no
      # check for a run in flight -- but nextFullMaintenanceTime only advances
      # when a run COMPLETES, and the first run starts minutes after the
      # repository is created. So every new repository became a never-ran
      # FAILURE, and the section went CRITICAL, from the moment its first run
      # was scheduled until that run finished. Reproduced: created 2 hours
      # ago, first run due 1 hour ago, reported FAILING.
      #
      #   * a run in flight is never late -- ownerPodRunning == true only,
      #     so an unreadable pod list (null) does not suppress the finding;
      #   * one full interval of grace before lateness counts, the same
      #     allowance the OVERDUE branch gives.
      firstRunDue: $firstRunDue,
      # THREE-STATE, and the third state is load-bearing. null means we could
      # not date the last write, and a repository we cannot date must never be
      # treated as inactive: inactivity downgrades severity, so defaulting the
      # unknown case to "inactive" would silently demote a real critical. Same
      # shape as the `//` trap, one level up in the logic.
      #
      # A sibling of status, not an input to it. The ladder is untouched: a
      # failing repository is still FAILING_STALE whether or not anyone writes
      # to it. This only decides how loudly the SECTION reports it, so every
      # row, count and status stays true even if modifiedTime is misread.
      inactive: (
        ($inactiveThreshold | tonumber) as $ithr
        | if .daysSinceLastWrite == null then null
          else (.daysSinceLastWrite > $ithr)
          end
      ),
      # The owner is gone: the profile this repository exports to, or the
      # policy that created it, is no longer on the cluster. Stronger
      # evidence than idleness, and a POSITIVE reading rather than an
      # absence -- we enumerated the profiles and the policies and the name
      # is not among them. So unlike a null write date, this is allowed to
      # downgrade a finding.
      #
      # Real failure texts on a live cluster back this up: 8 repositories
      # failed with "failed to get repository path and password" and 5 with
      # "failed to fetch K10 profile and the location". Maintenance cannot
      # succeed on those and never will again; deleting them is the fix.
      # Two more ways to lose an owner, both positive readings:
      #   metadata/dr - the labelled policy exists but no longer backs up or
      #                 exports to this profile, so it will never write here
      #                 again.
      #   volumedata  - the namespace the repository was keyed to is gone, or
      #                 was recreated under the same name: a new namespace UID
      #                 gets a new repository, and an identical appName label
      #                 hides that. For volumedata the policy label is only the
      #                 FIRST writer; retainerPolicies lists who retains now.
      #                 So a deleted first writer is not a lost owner: other
      #                 policies can share the repository (#66). policyMissing
      #                 stays published as a fact about the label.
      orphaned: (
        if (.profileMissing == true) or ((.policyMissing == true) and (.contentType != "volumedata")) then true
        elif ((.contentType == "metadata") or (.contentType == "dr")) and (.ownerStopped == "no-longer-exports") then true
        elif (.contentType == "volumedata") and ((.appNamespaceState == "recreated") or (.appNamespaceState == "absent")) then true
        # The namespace is the owner of a volumedata repository (#66), so only
        # a live namespace and a present profile prove the owner is there. An
        # unknown namespace state is no answer, never an owner.
        elif .contentType == "volumedata" then
          (if (.profileMissing == false) and (.appNamespaceState == "live") then false else null end)
        elif (.profileMissing == false) or (.policyMissing == false) then false
        else null
        end
      ),
      orphanReason: (
        if .profileMissing == true then "profile-deleted"
        elif (.policyMissing == true) and (.contentType != "volumedata") then "policy-deleted"
        elif ((.contentType == "metadata") or (.contentType == "dr")) and (.ownerStopped == "no-longer-exports") then "policy-stopped-exporting"
        elif (.contentType == "volumedata") and (.appNamespaceState == "recreated") then "namespace-recreated"
        elif (.contentType == "volumedata") and (.appNamespaceState == "absent") then "namespace-deleted"
        else null end
      ),
      # What would let a quiet failure drop to a warning: the record proving
      # nothing more accumulates. First match wins, in the order the remedies
      # differ. null means nothing is proven -- including every case where an
      # input is unknown -- and null KEEPS the critical.
      #   count-zero          - every restore point has retired: a zero
      #                         count, taken after the last write
      #                         (countZeroAfterWrite)
      #   profile-unreachable - the profile is gone or points elsewhere, so
      #                         retirement cannot reach the repository
      #   no-retainer         - no live policy retires restore points in it,
      #                         and none of its restore points has an expiry
      #                         date (an unknown count keeps the critical)
      # The snapshot count is refreshed only by a successful scan, so on a
      # failing repository it can be stale-HIGH, which only ever keeps a
      # critical -- and stale-LOW when an export after the scan added
      # snapshots it never counted, which is why a zero counts only when the
      # scan came after the last write.
      #   no-restore-points   - volumedata: the restore-point list was read and
      #                         none references the namespace. Ahead of the
      #                         profile and the retainer on purpose: it is the
      #                         direct evidence, where a retainer is inferred
      #                         from a selector or a first writer, and an old
      #                         snapshot count cannot outweigh it.
      gateReason: (
        if (.snapshotCount == 0) and (.countZeroAfterWrite == true) then "count-zero"
        elif (.contentType == "volumedata") and (.restorePointRefs == 0) then "no-restore-points"
        elif (.profileMissing == true) or (.profileMismatch == true) then "profile-unreachable"
        elif (.retainer == false) and (.expiringRestorePoints == 0) then "no-retainer"
        else null end
      ),
      # A held timer more than five minutes in the past with no pod. Not seen
      # in normal operation, where the service re-arms as a run ends: the
      # service may be wedged. Set only then, null otherwise.
      k10TimerOverdueSeconds: (
        if .k10SchedulerState != "scheduled" then null
        else (try ((($now | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
                   - (.nextProcessTime | ts_clean | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime))
              catch null)
             | if (. != null) and (. > 300) then . else null end
        end
      ),
      # What the scheduler state means for the reader, written ONCE here and
      # printed verbatim by all three outputs, so they cannot word it three
      # ways.
      #
      # dropped: nothing retries it on its own, and when the start-up skip
      # holds a restart does not either. scheduled with the start-up skip:
      # the daily retries continue, and a restart is the one thing that would
      # stop them.
      #
      # When the profile is gone or points elsewhere both retry triggers are
      # wrong -- a new export goes to the new location, and a restart skips
      # the repository -- so the row keeps the fact and nothing more. What to
      # do about the profile is its own remedy, profileNote, printed beside it
      # on every such row and never a second, contradictory one. A parked
      # repository gets none of this: parking is by design.
      k10SchedulerNote: (
        ((.profileMissing == true) or (.profileMismatch == true)) as $profileGone
        # Under the DR ownership block this is the only scheduler sentence:
        # the parked, dropped and restart wording all describe a service that
        # is processing, and this one is not.
        | if .k10SchedulerState == "blocked" then
            "K10 is not processing this repository: the Kasten DR ownership block is in place (ConfigMap k10-dr-remove-to-get-ownership"
            + (if $drBlockDays == null then ""
               elif $drBlockDays == 0 then ", less than a day"
               elif $drBlockDays == 1 then ", 1 day"
               else ", " + ($drBlockDays | tostring) + " days" end)
            + "). See the section note."
          elif .k10SchedulerState == "maintenance-off" then
            "K10 is not maintaining this repository: background maintenance is switched off in ConfigMap k10-features. Neither a new write nor a crypto-svc restart retries it. See the section note."
          # A repository whose first maintenance is not due yet has nothing
          # to have been dropped: no timer is what "too new" looks like, not
          # what "given up on" looks like. Saying K10 has stopped scheduling
          # it contradicted the status printed two columns over, which reads
          # "NEVER RAN - first run not yet overdue".
          elif (.k10SchedulerState == "dropped") and ($firstRunDue == false) then null
          elif .k10SchedulerState == "dropped" then
            "K10 is not scheduling this repository."
            + (if $profileGone then ""
               else " It retries only when data is next written to it or when crypto-svc restarts."
                    + (if .k10RestartWontHelp == true
                       then " A restart will not retry it either. Only a new export to this repository will."
                       else "" end)
               end)
          elif (.k10SchedulerState == "scheduled") and (.k10RestartWontHelp == true) and ($profileGone | not) then
            "Do not restart crypto-svc for this repository. After a restart K10 skips it until it is next written to. The daily retries will continue on their own; fix the underlying error."
          else null end
      ),
      # --- stranded content, for a repository K10 has parked --------------
      # Parking stops maintenance until the next write, so whatever garbage
      # the repository holds when it is parked stays there. Three signals,
      # first match wins, and EVERY one is bounded by physical bytes -- the
      # blob total -- because content can be marked unused after its blobs
      # are already deleted: one real repository showed 2.8 GB of index
      # garbage while storing almost nothing.
      #   pure-garbage   - no snapshot left, blobs above the floor
      #   mostly-garbage - stored more than three times what is in use, and
      #                    the difference above the floor
      #   index-garbage  - the smaller of unused content and stored minus in
      #                    use above the floor
      # "none" only when all four inputs were read and nothing fired; null
      # when any is missing and nothing fired, which is not a clean answer.
      strandedSignal: (
        (.storedBytes) as $st | (.snapshotCount) as $sc
        | (.inUseBytes) as $iu | (.unusedBytes) as $un
        | if ($st != null) and ($sc != null) and ($sc == 0) and ($st > $strandedFloor) then "pure-garbage"
          elif ($st != null) and ($iu != null) and ($st > (3 * $iu)) and (($st - $iu) > $strandedFloor) then "mostly-garbage"
          elif ($st != null) and ($iu != null) and ($un != null)
               and (([ $un, ($st - $iu) ] | min) > $strandedFloor) then "index-garbage"
          elif ($st != null) and ($sc != null) and ($iu != null) and ($un != null) then "none"
          else null end
      ),
      strandedBytes: (
        (.storedBytes) as $st | (.snapshotCount) as $sc
        | (.inUseBytes) as $iu | (.unusedBytes) as $un
        | if ($st != null) and ($sc != null) and ($sc == 0) and ($st > $strandedFloor) then $st
          elif ($st != null) and ($iu != null) and ($st > (3 * $iu)) and (($st - $iu) > $strandedFloor) then ($st - $iu)
          elif ($st != null) and ($iu != null) and ($un != null)
               and (([ $un, ($st - $iu) ] | min) > $strandedFloor) then ([ $un, ($st - $iu) ] | min)
          else null end
      ),
      failureCauseNote: (
        if .maintenanceFailureCause == "clock-skew"
        then "Clock skew between the K10 node and the repository; check NTP."
        else null end
      ),
      shortRunsNote: (
        if .shortRuns == true then
          "Fewer tasks than this repository normally runs, on every retained run. Kopia exited 0, so this is a skipped conditional task or a floor calibrated on too little history, not an abort."
          + (if ((.missingTasks // []) | length) > 0
             then " Not run: " + (.missingTasks | join(", ")) + "."
             else "" end)
        else null end
      ),
      # Under the DR ownership block nothing here applies: the history is
      # frozen, and the scheduler sentence says why. Elsewhere the advice names
      # only the preconditions that were NOT read and cleared: telling the
      # reader to check a flag the report shows is set contradicts the report.
      maintenanceInfoNote: (
        if .k10SchedulerState == "blocked" then null
        elif .maintenanceInfoCause == "never-processed" then
          ([ (if $featPresent == null then "the k10-features flags" else empty end),
             (if $drBlocked == false then empty else "a disaster-recovery ownership block" end),
             "that the repositories service in crypto-svc is running" ]) as $chk
          | "K10 has never processed this repository: no maintenance and no storage scan is on record. Check "
            + (if ($chk | length) > 1 then "the preconditions for background processing: " else "" end)
            + (if ($chk | length) > 2 then ($chk[0:-1] | join(", ")) + ", and " + $chk[-1]
               elif ($chk | length) == 2 then $chk[0] + " and " + $chk[1]
               else $chk[0] end) + "."
        elif .maintenanceInfoCause == "scans-only" then
          (if $featPresent == false then
             "Background maintenance is disabled by configuration: the backgroundMaintenanceRun key is absent from ConfigMap k10-features. Storage scans run; no repository is maintained and unreferenced data is never reclaimed. Re-enable it by setting the Helm value features.backgroundMaintenanceRun on the K10 release (any value enables it; only the absence of the key disables it)."
           elif $featPresent == true then
             "Storage scans run here but no maintenance attempt is on record. The backgroundMaintenanceRun key is present in k10-features, so the feature flag is not the cause; check the crypto-svc logs for the repositories service."
           else
             "Storage scans run here but maintenance is never attempted. Check the backgroundMaintenanceRun key in the k10-features ConfigMap."
           end)
        elif .maintenanceInfoCause == "attempts-evicted" then
          "Maintenance has been attempted here and has never run a task. The failed attempts have been evicted from the retained history by storage scans, so their errors are no longer on record."
        else null end
      ),
      # Kopia full maintenance switched off in the repository own parameters.
      # Not DISABLED: K10 runs it regardless.
      fullMaintenanceNote: (
        if (.fullMaintenanceEnabled == false) and (.readOnly != true) then
          "Full maintenance is switched off in the Kopia parameters of this repository, a change made outside K10. K10 runs full maintenance regardless, so the repository is still maintained."
        else null end
      ),
      # The owner was changed or a manual kopia session touched the
      # repository, and the next K10 read-write connect resets the owner
      # without saying so.
      nonK10MaintenanceNote: (
        if .nonK10Maintenance == true then
          "Maintenance was run here by a client other than K10: a quick cycle, which K10 never runs. The repository owner was changed or a manual kopia session touched it, and the next K10 read-write connect will reset the owner without notice."
        else null end
      ),
      status: (
        ($threshold | tonumber) as $thr

        # Both judgements are read from the stage above, never recomputed here.
        | (.runFailed) as $failed

        # Staleness is measured from the last run we have evidence SUCCEEDED,
        # never from the newest recorded timestamp: a failed run records
        # nothing, so the previous success keeps its timestamp and reads as
        # fresh, which is what made v2.4 call a failing repository OK.
        | (if .successAgeDays == null then null
           else (.successAgeDays > $thr) end) as $successStale

        | if .disableMaintenance == true then
            # spec.disableMaintenance, and only that. maintenanceInfo.full.enabled
            # is NOT a switch K10 honours: K10 runs `kopia maintenance run
            # --full`, and --full bypasses the enabled check, which exists only
            # in auto mode -- K10 even logs that the repository has maintenance
            # disabled and runs it anyway (maintenance_run.go:67-69). So a
            # repository with it false IS maintained nightly, and reading it as
            # DISABLED hid its real status and said space was not being
            # reclaimed when it was. That is a note now (fullMaintenanceNote).
            #
            # spec.disableMaintenance does not stop the first run either -- K10
            # needs it to learn the owner -- so one MaintenanceRun in a DISABLED
            # history is expected, and storage scans keep running.
            "DISABLED"
          elif .readOnly == true then
            # Kasten excludes read-only repositories from background
            # processing entirely: initRepo skips them, processArtifact
            # ignores them, and the maintenance and storage-scan procedures
            # reject them. Maintenance will never run, so an absent history
            # is the correct state and there is nothing to assess.
            #
            # Beside DISABLED because it is the same kind of answer -- "no
            # maintenance will happen here" -- and for the same reason it is
            # not a finding. Reporting these as UNKNOWN put them in the same
            # bucket as a denied RBAC read, so the section said "not
            # assessed" about the one thing it understood completely.
            #
            # Read from status.readOnly rather than inferred from the import
            # label: the field states the mechanism, the label only
            # correlates with it. In practice imports are what carry it.
            "READ_ONLY"
          elif (.taskHistoryAvailable == true) and (.observedRunCount == 0)
               and (.procedureAvailable != true)
               and (.timestampParseFailures == 0) then
            # History readable and genuinely empty. Distinct from UNKNOWN,
            # which is history we could not read - reporting that as "never
            # maintained" would be a critical finding about a repository we
            # never saw.
            #
            # timestampParseFailures is part of that distinction, not decoration:
            # runs present whose every `start` failed to parse also leave
            # observedRunCount at 0, because unparseable starts are filtered out
            # before grouping. Without this clause a repository we could not
            # read reported "readable history with no run in it" - a definite
            # finding invented out of a read failure, and a counter written to
            # the JSON that reached no verdict.
            "NEVER_RAN"
          elif $failed == null then
            "UNKNOWN"
          elif ($failed == true) and (($successStale == null) or ($successStale == true)) then
            "FAILING_STALE"
          elif $failed == true then
            "FAILING"
          elif (.k10SchedulerState == "parked") and (.procedureSucceeded != false) then
            # K10 parked it on purpose (helpers.go:124-179): five clean cycles
            # since the last write, so the service stopped scheduling it until
            # the next write. Not a stall and not a fault. The staleness and
            # the lapsed schedule that follow are what parking looks like,
            # which is why this rung sits ABOVE both STALE and OVERDUE.
            #
            # Stricter than the K10 rule in one way: the newest procedure must
            # not have failed. K10 ignores processResults, so a refusal that
            # leaves no task entry can still be parked. That repository
            # reaches FAILING above when the maintenance command failed, and
            # the ladder below otherwise -- never IDLE. Its scheduler state
            # still says parked, and it gets none of the dropped sentences.
            "IDLE"
          elif $successStale == true then
            "STALE"
          elif $successStale == null then
            # It succeeded, but we cannot date it. Unknown is not fresh.
            "UNKNOWN"
          elif (.ownerPodRunning == false) and ((.overdueIntervals // 0) > 1) then
            # A whole cycle skipped with no maintenance running and nothing recorded -
            # no attempt, no failure, no task. Neither a failure check nor
            # staleness can see this, and staleness would not for a week.
            # Requires ownerPodRunning == false explicitly: null means the
            # pod list was unreadable, and a run may well be in flight.
            "OVERDUE"
          elif (.ownerPodRunning == null) and ((.overdueIntervals // 0) > 1) then
            # Past due by a full cycle, and the one signal that could excuse it
            # -- an owner pod still working -- could not be read. Falling
            # through to OK here rendered a repository three cycles past due as
            # green, with overdueIntervals sitting in the JSON reaching no
            # verdict and no rendered text. "I could not check" is UNKNOWN,
            # which forces NOT_ASSESSED on the section; it is not OK.
            "UNKNOWN"
          else
            "OK"
          end
      )
    }
  )
  # FOURTH stage: what IDLE means for the row, and where a failing row sits
  # in the severity partition -- both read from the status above.
  | map(. + {
      # A failure is ELIGIBLE for the section critical when it is
      # FAILING_STALE, or NEVER_RAN once its first run is due. Eligible ones
      # split in two, published here so the counts, the rollup, the renderers
      # and the gate all read one answer:
      #   active - unreclaimed space can still grow. Written recently; or
      #            the write cannot be dated and no owner is known to be gone;
      #            or quiet, but the gate proves nothing that would quieten it.
      #   quiet  - never written to; or idle or orphaned AND the record proves
      #            nothing more accumulates (gateReason); or every restore
      #            point retired, counted after the last write however recent
      #            that write (count-zero); or, for every
      #            eligible row, a cluster-wide cause the section verdict names
      #            -- the Kasten DR ownership block (nothing is processed until
      #            it is removed) or background maintenance switched off in
      #            k10-features. The block first: it outranks the flag.
      # The write date still wins where it is recent: a repository written
      # yesterday is active whatever its profile or policy say. Only a zero
      # snapshot count taken after that write outranks it: nothing is left to
      # retire, and the next export moves the write past the scan again.
      severityGate: (
        ((.status == "FAILING_STALE") or ((.status == "NEVER_RAN") and (.firstRunDue != false))) as $eligible
        | ((.inactive == true) or ((.inactive == null) and (.orphaned == true)) or (.gateReason == "count-zero")) as $candidate
        | if ($eligible | not) then null
          elif $drBlocked == true then "quiet"
          elif $featPresent == false then "quiet"
          elif .neverWritten == true then "quiet"
          elif ($candidate | not) then "active"
          elif .gateReason != null then "quiet"
          else "active" end
      ),
      quietReason: (
        ((.status == "FAILING_STALE") or ((.status == "NEVER_RAN") and (.firstRunDue != false))) as $eligible
        | ((.inactive == true) or ((.inactive == null) and (.orphaned == true)) or (.gateReason == "count-zero")) as $candidate
        | if ($eligible | not) then null
          elif $drBlocked == true then "dr-ownership-block"
          elif $featPresent == false then "maintenance-feature-off"
          elif .neverWritten == true then "never-written"
          elif ($candidate | not) then null
          else .gateReason end
      ),
      # Why an active failure is active:
      #   written    - data written inside the inactivity threshold, and no
      #                zero snapshot count taken since
      #   undated    - the last write cannot be dated, and no owner is gone
      #   retained   - quiet, but a live policy can retire restore points in it
      #   expiring   - quiet, no live policy, but restore points in it have an
      #                expiry date, and K10 retires each one when it expires
      #   unverified - quiet, and the gate could not establish either way
      activeReason: (
        ((.status == "FAILING_STALE") or ((.status == "NEVER_RAN") and (.firstRunDue != false))) as $eligible
        | ((.inactive == true) or ((.inactive == null) and (.orphaned == true)) or (.gateReason == "count-zero")) as $candidate
        | if ($eligible | not) or (.neverWritten == true) or ($drBlocked == true) or ($featPresent == false) then null
          elif ($candidate | not) then (if .inactive == false then "written" else "undated" end)
          elif .gateReason != null then null
          # `(.snapshotCount // 0) > 0` collapsed "not counted" into "zero".
          # snapshotCount is null until a storage scan populates storageUsage,
          # which on a failing repository may never have happened -- so a
          # repository a live policy can retire restore points in fell
          # through to "unverified", which this code defines as "the gate could
          # not establish either way". The severity was right either way, but
          # the row lost its only explanation while the best-practices line
          # told the reader to check the reason under each status.
          elif (.retainer == true) and (.snapshotCount != null) and (.snapshotCount > 0) then "retained"
          elif (.retainer == true) and (.snapshotCount == null) then "retained-uncounted"
          elif (.expiringRestorePoints // 0) > 0 then "expiring"
          else "unverified" end
      ),
      # A parked repository holding stranded content. null for any other
      # status, and for an IDLE whose storage usage could not be read.
      # Keyed on k10Parked, the EVIDENCE that K10 parked this repository, not
      # on status == "IDLE". A cluster-wide rung -- the DR ownership block, or
      # background maintenance switched off -- pre-empts the "parked"
      # scheduler state, which used to make IDLE unreachable and take the
      # whole stranded-content finding with it: strandedSignal and
      # strandedBytes are read NOWHERE else, so a parked repository holding
      # 5 GB of unreferenced blobs reported that as nothing at all, and could
      # render green OK under a section note saying unreferenced data is never
      # reclaimed. Parking is what k10Parked measures; whether the service is
      # currently scheduling is a separate fact, and only the first decides
      # whether content is stranded.
      idleStranded: (if .k10Parked != true then null
                     elif .strandedSignal == null then null
                     else (.strandedSignal != "none") end),
      # Stranded content is reported as STATE and a product limitation, never
      # as a failing maintenance: maintenance succeeded, and K10 does not
      # maintain a repository it has parked.
      idleNote: (
        def size: if . >= 1000000000 then ((. / 1000000000 * 100 | round) / 100 | tostring) + " GB"
                  elif . >= 1000000 then ((. / 1000000 * 10 | round) / 10 | tostring) + " MB"
                  else (((. / 1000) | round) | tostring) + " KB" end;
        (" Nothing will reclaim it until data is written to the repository again: K10 does not maintain a parked repository.") as $tail
        | if .k10Parked != true then null
          elif .strandedSignal == "pure-garbage" then
            "Parked by K10 after five clean cycles since the last write. " + (.strandedBytes | size)
            + " of blobs remain and no snapshot references them." + $tail
          elif .strandedSignal == "mostly-garbage" then
            "Parked by K10 after five clean cycles since the last write. " + (.strandedBytes | size)
            + " of the " + (.storedBytes | size) + " stored is not referenced by any snapshot." + $tail
          elif .strandedSignal == "index-garbage" then
            "Parked by K10 after five clean cycles since the last write. " + (.strandedBytes | size)
            + " is marked unused and has not been reclaimed." + $tail
          elif .strandedSignal == "none" then
            # "Not a fault" only where the repository really is IDLE. Where a
            # cluster-wide precondition pre-empted the parked state, the
            # section note already says nothing is being maintained, and a row
            # calling that healthy would contradict it.
            (if .status == "IDLE"
             then "Parked by K10 after five clean maintenance cycles since the last write. Not a fault."
             else null end)
          else
            "Parked by K10 after five clean maintenance cycles since the last write. Not a fault. Stranded content was not assessed: its storage usage has not been measured."
          end
      )
    })
  # FIFTH stage: what the partition means for the row.
  | map(. + {
      # The remedy when the profile is gone or points elsewhere, on every row
      # it applies to -- not only where the gate quietens one. The scheduler
      # sentence drops its retry advice there, and a repository still being
      # written to gets no gate sentence, so such a row read only "K10 is not
      # scheduling this repository." with nothing to act on. Wherever
      # maintenance is expected and not succeeding: not OK or IDLE, where it
      # succeeds, nor READ_ONLY or DISABLED, where none is expected; and not where
      # the gate prints the stronger reason -- every restore point retired,
      # or none left in the namespace -- because retirement resuming is moot.
      profileNote: (
        .status as $st
        | if (((.profileMissing == true) or (.profileMismatch == true)) | not) then null
          elif ([ "OK", "IDLE", "READ_ONLY", "DISABLED" ] | index($st)) != null then null
          elif (.severityGate == "quiet")
               and ((.quietReason == "count-zero") or (.quietReason == "no-restore-points")) then null
          else
            "Retirement cannot reach this repository. Recreating a profile at its old location lets retirement resume on the schedule of its policy; "
            + (if .contentType == "volumedata"
               then "maintenance resumes only after the next export through that profile to this application, or the repository can be left for cleanup."
               else "maintenance resumes only if its policy exports through the recreated profile again, or the repository can be left for cleanup." end)
          end
      ),
      gateNote: (
        if .severityGate == "quiet" then
          (if .quietReason == "count-zero" then
             "Every restore point has retired: a storage scan after the last write counted none. Nothing further accumulates."
           elif .quietReason == "no-restore-points" then
             # The count is the stale half, so say how old it is; the size is
             # how someone orders the cleanup.
             (def size: if . >= 1000000000 then ((. / 1000000000 * 100 | round) / 100 | tostring) + " GB"
                        elif . >= 1000000 then ((. / 1000000 * 10 | round) / 10 | tostring) + " MB"
                        else (((. / 1000) | round) | tostring) + " KB" end;
              "No restore points reference this namespace, so nothing further is retired in this repository."
              + (if .snapshotCount != null then
                   " The snapshot count (" + (.snapshotCount | tostring) + ")"
                   + (if .daysSinceStorageScan != null
                      then " was last measured " + ((.daysSinceStorageScan | floor) | tostring) + " days ago and"
                      else "" end)
                   + " may include snapshots already deleted or orphaned."
                 else "" end)
              + (if .storedBytes != null then " The last scan measured " + (.storedBytes | size) + " stored." else "" end))
           # profile-unreachable prints nothing here: its sentence is
           # profileNote, which every row whose profile is gone carries,
           # quiet or not.
           elif .quietReason == "no-retainer" then
             "Restore points remain but nothing retires them automatically; the repository is frozen until they are retired by hand."
             + (if ((.retainerPausedPolicies // []) | length) > 0
                then " Paused: " + (.retainerPausedPolicies | join(", ")) + ". Unpausing re-arms the accumulation."
                else "" end)
             + (if ((.retainerOnDemandPolicies // []) | length) > 0
                then " On demand: " + (.retainerOnDemandPolicies | join(", ")) + ". An on-demand policy has no retention, so it retires nothing."
                else "" end)
           # Every quiet row says why under the repository. The flag sentence
           # already rides on a scans-only row; any other row quiet for the flag
           # names it here, or it would sit quiet with no reason under it. Under
           # the DR ownership block the scheduler sentence is the reason, and
           # the only one.
           # Never written to: nothing accumulates, and the finding is the
           # export that wrote nothing -- so the row says what to look into.
           elif .quietReason == "never-written" then
             "Never written to since creation, so nothing accumulates here. Find out why its first export wrote nothing - deleting the repository will not fix the export."
           elif .quietReason == "maintenance-feature-off" then
             (if .maintenanceInfoCause == "scans-only" then null
              else "Background maintenance is disabled by configuration: the backgroundMaintenanceRun key is absent from ConfigMap k10-features, so K10 runs storage scans only. See the section note." end)
           else null end)
        # #65: KDL sees what a policy CAN do, never a retirement, so the
        # sentence says what was checked: the same checks as retention().
        elif (.severityGate == "active") and ((.activeReason == "retained") or (.activeReason == "retained-uncounted")) then
          (((.retainerPolicies // []) | length) > 1) as $pl
          | (if .daysSinceLastWrite != null
             then "No data written for " + (((.daysSinceLastWrite * 10) | round) / 10 | tostring) + " days. "
             else "The last write cannot be dated. " end)
          + (if $pl then "Scheduled policies that are not paused " else "A scheduled policy that is not paused " end)
          + (if .contentType == "dr" then (if $pl then "back up or export" else "backs up or exports" end) + " to this profile"
             elif .contentType == "volumedata" then (if $pl then "export to this profile and cover" else "exports to this profile and covers" end)
                  + " this namespace or wrote here first"
             else (if $pl then "export" else "exports" end) + " to this profile" end)
          + ": " + ((.retainerPolicies // []) | join(", ")) + ". "
          + (if $pl then "They" else "It" end)
          + " can retire restore points here, and each retirement leaves space that only maintenance reclaims."
          + (if .activeReason == "retained-uncounted"
             then " How many restore points remain is not known: no storage scan has reported a snapshot count for this repository."
             else "" end)
        elif (.severityGate == "active") and (.activeReason == "expiring") then
          (if .daysSinceLastWrite != null
           then "No data written for " + (((.daysSinceLastWrite * 10) | round) / 10 | tostring) + " days, but "
           else "The last write cannot be dated, but " end)
          + (if .expiringRestorePoints == 1 then "1 restore point that uses this repository has an expiry date"
             else (.expiringRestorePoints | tostring) + " restore points that use this repository have an expiry date" end)
          + ". K10 retires each one when it expires, with no policy run. Each retirement leaves space that only maintenance reclaims."
        # The gate could not settle it. Say which input was missing, so the
        # reader knows why it is critical.
        elif (.severityGate == "active") and (.activeReason == "unverified") then
          (if (.retainer == false) and ($rpcIndex == null)
           then "No live policy retires restore points in it, but KDL could not read the RestorePointContents list, so it cannot tell if a restore point with an expiry date remains. The failure stays critical until that is known."
           elif (.retainer == false) and (.contentType == "metadata") and ($rpcIndex.crpRead != true)
           then "No live policy retires restore points in it, but KDL could not read the ClusterRestorePoints list, so it cannot tell if an exported one with an expiry date remains. The failure stays critical until that is known."
           else "KDL could not tell if anything will retire restore points in this repository, so the failure stays critical until that is known." end)
        else null end
      )
    })
  # SIXTH stage: every sentence published for the row, in the order all three
  # outputs print them. One list, so a new sentence reaches the terminal, the
  # HTML and the gate the moment it is added here -- the renderers never name
  # the individual fields.
  | map(. + {
      rowNotes: ([ .failureCauseNote, .k10SchedulerNote, .profileNote, .gateNote, .idleNote, .maintenanceInfoNote,
                   .fullMaintenanceNote, .shortRunsNote, .nonK10MaintenanceNote ]
                 | map(select(type == "string" and . != "")))
    })
  # SEVENTH stage: the status label and its colour, written once like the
  # sentences above. The terminal and the HTML each built their own and
  # worded every status differently -- FAILING_STALE even printed as FAILING
  # in the terminal, told apart from FAILING only by a colour that saved
  # output does not carry. statusLevel is error, warn, info or ok, and a
  # failure is red only where it earns the section critical: an active
  # FAILING_STALE, or NEVER_RAN once its first run is overdue. A quiet one is
  # a warning, as the HTML legend says, so no colour contradicts the verdict.
  # Ages carry the rounding both renderers used, so no number moves. The
  # success age is successAgeDays, never daysSinceLastMaintenance: FAILING,
  # FAILING_STALE and STALE are DEFINED by the age of the last success, and
  # on a failing repository the maintenance age is the age of the run that
  # FAILED -- the v2.4 defect, reading the newest timestamp as success.
  | map(
      # "1 days" read as a mistake in both outputs; one day is singular.
      def days(x): x + (if x == "1" then " day" else " days" end);
      (if .daysSinceLastMaintenance == null then null
       else (((.daysSinceLastMaintenance * 10) | round) / 10 | tostring) end) as $age
      | (if .successAgeDays == null then null
         else (((.successAgeDays * 10) | round) / 10 | tostring) end) as $succ
      # "failed" only where something reported a failure: a run that came up
      # short of the expected task set carries no failed task and no error.
      | ((((.lastRunFailedTasks // []) | length) == 0)
         and ((.procedureError // .lastRunError) == null)
         and (.lastRunComplete == false)) as $incomplete
      | ((((.overdueIntervals // 0) * 10) | round) / 10) as $cycles
      | . + {
          # Every branch starts with the display token, so the fixture check
          # that each status has its own branch can find it. An age that
          # cannot be dated is said in words, never printed as the word
          # unknown ("OK - unknown days ago" was the unknownd defect), and
          # "no successful run on record" only where successOnRecord says so.
          statusLabel: (
            if .status == "FAILING_STALE" then "FAILING_STALE - "
                 + (if $incomplete then "run incomplete" else "run failed" end)
                 + (if ($succ == null) and (.successOnRecord == false) then ", no successful run on record"
                    else ", no success in " + days($succ // "an unknown number of") end)
            elif .status == "FAILING" then "FAILING - "
                 + (if $incomplete then
                      (if (.lastRunTaskCount != null) and (.expectedTaskCount != null)
                          and (.lastRunTaskCount < .expectedTaskCount)
                       then "last run incomplete (" + (.lastRunTaskCount | tostring) + " of "
                            + (.expectedTaskCount | tostring) + " expected tasks)"
                       else "last run incomplete - a required task did not run" end)
                    else "last run failed" end)
                 + ", last success " + days($succ // "an unknown number of") + " ago"
            elif .status == "OVERDUE" then "OVERDUE - " + ($cycles | tostring) + " cycle"
                 + (if $cycles == 1 then "" else "s" end) + " past due, no maintenance running"
            elif .status == "STALE" then "STALE - last success " + days($succ // $age // "an unknown number of") + " ago"
            # The age printed must be the age that DECIDED the verdict. OK is
            # reached from $successStale == false, which is computed from
            # $succ (successAgeDays) -- never from $age
            # (daysSinceLastMaintenance), which is the newest exit-0 record and
            # can be newer than the newest run that counts as a success. STALE
            # above already prefers $succ for exactly this reason; OK did not,
            # so a verdict taken from a 6-day-old success could print
            # "maintained 1 day ago".
            elif .status == "OK" then "OK" + (if $succ == null then "" else " - maintained " + days($succ) + " ago" end)
            # Three renderings: firstRunDue is false both before the first run
            # comes round and while it is executing, and one red NEVER RAN for
            # all three called a repository a failure when the report said
            # the opposite two columns over.
            elif .status == "NEVER_RAN" then "NEVER RAN"
                 + (if (.firstRunDue == false) and (.maintenanceRunning == true) then " - first run in progress"
                    elif .firstRunDue == false then " - first run not yet overdue" else "" end)
            elif .status == "IDLE" then "IDLE - " + (if .idleStranded == true then "stranded content" else "parked by K10" end)
            elif .status == "READ_ONLY" then "READ ONLY - maintained by the source cluster"
            elif .status == "DISABLED" then "DISABLED"
            elif .status == "UNKNOWN" then "NOT ASSESSED"
            else (.status | tostring) end),
          statusLevel: (
            # A repository holding stranded content is never green, whatever
            # its status: where a cluster-wide rung pre-empts IDLE the status
            # can fall through to OK, and an OK row would bury the finding.
            (if .status == "FAILING_STALE" then (if .severityGate == "quiet" then "warn" else "error" end)
            elif .status == "NEVER_RAN" then
              (if .firstRunDue == false then "info" elif .severityGate == "quiet" then "warn" else "error" end)
            elif (.status == "FAILING") or (.status == "OVERDUE") or (.status == "STALE") or (.status == "DISABLED") then "warn"
            elif .status == "IDLE" then (if .idleStranded == true then "warn" else "info" end)
            elif .status == "OK" then "ok"
            else "info" end) as $lvl
            | if (.idleStranded == true) and ($lvl == "ok") then "warn" else $lvl end)
        })
  # EIGHTH stage: the summary categories each repository falls under, the ONE
  # definition of every row and part of the section summary (issue #56). The
  # summary counts are COUNTED from these keys (SR_CAT_COUNTS below) and the
  # HTML tags each table row with them, so a count and the rows behind it
  # cannot drift. Status keys partition the repositories (each in exactly one);
  # context keys overlap them and each other (an inactive repository can also
  # have lost its owner). "orphaned" is the parent of the four orphan-* parts.
  # Predicates are the ones the summary counters always used; they are
  # evaluated on the finished item, so no sibling-key trap applies.
  | map(. + {categories: [
      (if (.status == "FAILING_STALE") and (.severityGate != "quiet") then "failing-stale-active" else empty end),
      (if (.status == "FAILING_STALE") and (.severityGate == "quiet") then "failing-stale-quiet" else empty end),
      (if .status == "FAILING" then "failing-recent" else empty end),
      (if .status == "STALE" then "stale" else empty end),
      (if .status == "OVERDUE" then "overdue" else empty end),
      (if (.status == "NEVER_RAN") and (.firstRunDue != false) and (.severityGate != "quiet") then "never-ran-active" else empty end),
      (if (.status == "NEVER_RAN") and (.firstRunDue != false) and (.severityGate == "quiet") then "never-ran-quiet" else empty end),
      (if (.status == "NEVER_RAN") and (.firstRunDue == false) then "never-ran-not-due" else empty end),
      (if .status == "DISABLED" then "disabled" else empty end),
      (if (.status == "IDLE") and (.idleStranded == true) then "idle-stranded" else empty end),
      (if (.status == "IDLE") and (.idleStranded != true) then "idle-parked" else empty end),
      (if .status == "UNKNOWN" then "not-assessed" else empty end),
      (if .status == "OK" then "ok" else empty end),
      (if .status == "READ_ONLY" then "read-only" else empty end),
      (if .inactive == true then "inactive" else empty end),
      (if .neverWritten == true then "never-written" else empty end),
      (if .profileMismatch == true then "profile-mismatch" else empty end),
      (if .orphaned == true then "orphaned" else empty end),
      (if (.orphaned == true) and ((.orphanReason == "profile-deleted") or (.orphanReason == "policy-deleted")) then "orphan-owner-deleted" else empty end),
      (if (.orphaned == true) and (.orphanReason == "policy-stopped-exporting") then "orphan-policy-stopped" else empty end),
      (if (.orphaned == true) and (.orphanReason == "namespace-deleted") then "orphan-namespace-deleted" else empty end),
      (if (.orphaned == true) and (.orphanReason == "namespace-recreated") then "orphan-namespace-recreated" else empty end)
    ]})
KDL_SR_MAINT_EOF
} > "$SR_MAINT_PROGRAM"
# Now add status field based on days since last maintenance
STORAGE_REPO_MAINTENANCE=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq -c \
  --argjson drBlocked "$SR_DRBLOCK_PRESENT" \
  --argjson drBlockDays "$SR_DRBLOCK_AGE" \
  --argjson featPresent "$SR_FEAT_PRESENT" \
  --argjson profileNames "$STORAGE_REPO_PROFILE_NAMES" \
  --argjson policyNames "$STORAGE_REPO_POLICY_NAMES" \
  --argjson maintPods "$STORAGE_REPO_MAINT_PODS" \
  --argjson podsReadable "$STORAGE_REPO_PODS_READABLE" \
  --slurpfile ownersF "$TEMP_DIR/sr_policy_owners.json" \
  --slurpfile pcScopeF "$TEMP_DIR/pc_scope.json" \
  --slurpfile rpcIndexF "$TEMP_DIR/sr_rpc_index.json" \
  --slurpfile rpcArtF "$TEMP_DIR/sr_rpc_art.json" \
  --argjson expiryGrace "$RESIDUAL_EXPIRY_GRACE_DAYS" \
  --argjson strandedFloor "$STORAGE_REPO_STRANDED_FLOOR" \
  --arg threshold "$STORAGE_REPO_MAINTENANCE_THRESHOLD_DAYS" \
  --arg inactiveThreshold "$STORAGE_REPO_INACTIVE_THRESHOLD_DAYS" \
  --arg now "$STORAGE_REPO_NOW" -f "$SR_MAINT_PROGRAM" 2>/dev/null) || { _jq_fail "storage repository maintenance"; STORAGE_REPO_MAINTENANCE='[]'; }

if ! _ep "$STORAGE_REPO_MAINTENANCE" | jqe '.' >/dev/null 2>&1; then
  STORAGE_REPO_MAINTENANCE='[]'
fi

STORAGE_REPO_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq 'length // 0')
# Category -> repository count, counted from the per-repository keys; the
# summary rows read these, so a summary count IS the number of rows carrying
# its key. Small object, safe as an argument.
SR_CAT_COUNTS=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq -c '[.[].categories[]?] | group_by(.) | map({key: .[0], value: length}) | from_entries' 2>/dev/null)
_ep "$SR_CAT_COUNTS" | jqe 'type == "object"' >/dev/null 2>&1 || SR_CAT_COUNTS='{}'
STORAGE_REPO_UNKNOWN_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "UNKNOWN")] | length // 0')
STORAGE_REPO_STALE_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "STALE")] | length // 0')
STORAGE_REPO_FAILING_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "FAILING")] | length // 0')
STORAGE_REPO_FAILING_STALE_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "FAILING_STALE")] | length // 0')
STORAGE_REPO_OVERDUE_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "OVERDUE")] | length // 0')
STORAGE_REPO_OK_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "OK")] | length // 0')
# Parked by K10, and the subset holding stranded content. Only the subset is a
# finding: a stranded IDLE rolls up to PARTIAL, a plain one contributes nothing.
STORAGE_REPO_IDLE_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "IDLE")] | length // 0')
STORAGE_REPO_IDLE_STRANDED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "IDLE" and .idleStranded == true)] | length // 0')
STORAGE_REPO_INACTIVE_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.inactive == true)] | length // 0')
# COUNTS neverWritten, not repositoryEmpty. The scan populates storageUsage,
# so "empty" only ever meant "nothing has measured it" -- and read-only
# repositories are never scanned at all, so every one of them read empty and
# was reported as having "never held any data since creation" even when it had
# been written to the day before.
STORAGE_REPO_UNUSED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.neverWritten == true)] | length // 0')
# How many of the never-written ones are read-only imports. "Never written to"
# on its own reads as alarming when the explanation is mundane -- an import
# that has not pulled anything yet -- but it must be DERIVED, not assumed: a
# freshly created export repository has also never been written to and is not
# an import.
STORAGE_REPO_UNUSED_READONLY_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[]
  | select((.neverWritten == true) and (.status == "READ_ONLY"))] | length // 0')
# The repositories that earn a critical: failing AND not shown to be idle.
# "Written to" is the common case but not the whole set -- a repository whose
# write date cannot be read is in here too, deliberately, because an unknown
# must never quieten a finding on its own. Any sentence that prints THIS COUNT
# therefore has to allow for it; only the definition of the verdict may say
# "still being written to" flatly.
#
# THE EXCEPTION: a repository never written to is never "still being
# written to", whatever its write date says. inactive needs 30 days of
# silence, so a young empty repository passed this test and went critical.
#
# THE WRITE DATE WINS WHERE WE HAVE IT. Three states, and each decides:
#   inactive == true   -> idle, quiet. Nothing accumulates.
#   inactive == false  -> written to recently, LOUD -- with ONE exception,
#                         below. A deleted profile or policy used to override
#                         this and quieten a repository written to an hour ago,
#                         under a sentence saying nothing had been written for
#                         a month -- a claim the Last Data Write column on the
#                         same page contradicted.
#   inactive == null   -> the write date is unknown, so orphanhood is the only
#                         evidence left: a deleted owner quietens, and an
#                         unknown on its own never does.
#
# A NEVER_RAN repository only counts once firstRunDue says so - older than
# one full maintenance interval, or a full interval past
# nextFullMaintenanceTime, and not while a pod is running for it. Measured
# against the SCHEDULE, not the staleness threshold, which is seven times
# more lenient. One created an hour ago has not missed anything yet -- the
# section said so outright ("normal under a day old") while the rollup called
# it critical and the terminal told the reader to "check the failure" on a
# repository that has no failure. An unknown creation date counts, the safe
# direction.
#
# ONE computation, read by all three renderers. The rollup, the terminal
# sentence and the HTML sentence each used to re-derive "which repositories
# is this about" from the items array, and they drifted: the HTML said "each
# of them" about a set three times larger than the one the downgrade was
# computed over. Publishing the counts and having every renderer read them is
# the only shape that cannot drift.
STORAGE_REPO_FAILSET=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq -c '
  # The partition is decided per repository in the status stages
  # (severityGate, quietReason, activeReason) and only COUNTED here. It used
  # to be re-derived here from inactive and orphaned, and a rule written in two
  # places is a rule that drifts -- firstRunDue already cost this branch that
  # lesson once.
  [ .[] | select(.severityGate != null) ] as $eligible
  | ([ $eligible[] | select(.severityGate == "active") ]) as $active
  | ([ $eligible[] | select(.severityGate == "quiet") ]) as $quiet
  | { eligible: ($eligible | length),
      active:   ($active | length),
      # The NEVER_RAN subset of the ACTIVE set, so the advice after a FAILING
      # verdict compares like with like.
      activeNeverRan:   ([ $active[] | select(.status == "NEVER_RAN") ] | length),
      activeRetained:   ([ $active[] | select(.activeReason == "retained") ] | length),
      activeRetainedUncounted: ([ $active[] | select(.activeReason == "retained-uncounted") ] | length),
      activeUnverified: ([ $active[] | select(.activeReason == "unverified") ] | length),
      activeExpiring:   ([ $active[] | select(.activeReason == "expiring") ] | length),
      # The remainder, COUNTED rather than subtracted: every active repository
      # whose reason is none of the four above (written, undated, or a reason
      # added later that falls through). Published so no renderer has to
      # compute active - retained - unverified, which is how a fourth reason
      # silently landed in "still being written to" (issue #57). By
      # construction written + retained + retainedUncounted + unverified
      # + expiring == active.
      activeWritten: ([ $active[] | select((.activeReason != "retained")
                                           and (.activeReason != "retained-uncounted")
                                           and (.activeReason != "unverified")
                                           and (.activeReason != "expiring")) ] | length),
      quiet:    ($quiet | length),
      quietNeverWritten:       ([ $quiet[] | select(.quietReason == "never-written") ] | length),
      quietCountZero:          ([ $quiet[] | select(.quietReason == "count-zero") ] | length),
      quietProfileUnreachable: ([ $quiet[] | select(.quietReason == "profile-unreachable") ] | length),
      quietNoRetainer:         ([ $quiet[] | select(.quietReason == "no-retainer") ] | length),
      quietNoRestorePoints:    ([ $quiet[] | select(.quietReason == "no-restore-points") ] | length),
      quietDrOwnershipBlock:   ([ $quiet[] | select(.quietReason == "dr-ownership-block") ] | length),
      quietMaintenanceFeatureOff: ([ $quiet[] | select(.quietReason == "maintenance-feature-off") ] | length),
      quietIdle:   ([ $quiet[] | select(.inactive == true) ] | length),
      quietOrphan: ([ $quiet[] | select(.orphaned == true) ] | length) }' 2>/dev/null) \
  || STORAGE_REPO_FAILSET='{"eligible":0,"active":0,"activeNeverRan":0,"activeRetained":0,"activeRetainedUncounted":0,"activeUnverified":0,"activeExpiring":0,"activeWritten":0,"quiet":0,"quietNeverWritten":0,"quietCountZero":0,"quietProfileUnreachable":0,"quietNoRetainer":0,"quietNoRestorePoints":0,"quietDrOwnershipBlock":0,"quietMaintenanceFeatureOff":0,"quietIdle":0,"quietOrphan":0}'
_ep "$STORAGE_REPO_FAILSET" | jqe 'type == "object"' >/dev/null 2>&1 \
  || STORAGE_REPO_FAILSET='{"eligible":0,"active":0,"activeNeverRan":0,"activeRetained":0,"activeRetainedUncounted":0,"activeUnverified":0,"activeExpiring":0,"activeWritten":0,"quiet":0,"quietNeverWritten":0,"quietCountZero":0,"quietProfileUnreachable":0,"quietNoRetainer":0,"quietNoRestorePoints":0,"quietDrOwnershipBlock":0,"quietMaintenanceFeatureOff":0,"quietIdle":0,"quietOrphan":0}'
STORAGE_REPO_ACTIVE_FAILING_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.active')
STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.activeNeverRan // 0')
STORAGE_REPO_ACTIVE_RETAINED_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.activeRetained // 0')
STORAGE_REPO_ACTIVE_RETAINED_UNCOUNTED_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.activeRetainedUncounted // 0')
STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.activeUnverified // 0')
STORAGE_REPO_ACTIVE_EXPIRING_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.activeExpiring // 0')
STORAGE_REPO_ACTIVE_WRITTEN_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.activeWritten // 0')
STORAGE_REPO_QUIET_COUNT_ZERO_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietCountZero // 0')
STORAGE_REPO_QUIET_UNREACHABLE_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietProfileUnreachable // 0')
STORAGE_REPO_QUIET_NO_RETAINER_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietNoRetainer // 0')
STORAGE_REPO_QUIET_NO_RPS_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietNoRestorePoints // 0')
STORAGE_REPO_QUIET_DR_BLOCK_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietDrOwnershipBlock // 0')
STORAGE_REPO_QUIET_FEATURE_OFF_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietMaintenanceFeatureOff // 0')
# The same failures, every one of them quietened by idleness or a deleted
# owner. Together with the active count this partitions the eligible set
# exactly, so a repository can never fall between the two.
STORAGE_REPO_QUIET_FAILING_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quiet')
STORAGE_REPO_ORPHANED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.orphaned == true)] | length // 0')
# The same set split by orphanReason, so every output lists the ways an owner
# is lost apart. One label for all of them read as "deleted" when most were
# not, and a namespace recreated under the same name looks fine to anyone who
# looks the name up: the UID is what changed.
STORAGE_REPO_ORPHANED_OWNER_DELETED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.orphaned == true and ((.orphanReason == "profile-deleted") or (.orphanReason == "policy-deleted")))] | length // 0')
STORAGE_REPO_ORPHANED_STOPPED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.orphaned == true and .orphanReason == "policy-stopped-exporting")] | length // 0')
STORAGE_REPO_ORPHANED_NS_DELETED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.orphaned == true and .orphanReason == "namespace-deleted")] | length // 0')
STORAGE_REPO_ORPHANED_NS_RECREATED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.orphaned == true and .orphanReason == "namespace-recreated")] | length // 0')
STORAGE_REPO_PROFILE_MISMATCH_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.profileMismatch == true)] | length // 0')
# Restricted to the QUIETENED set, not the cluster and not every failure. The
# downgrade has two independent causes and the summary has to name the one
# that actually applies: a cluster whose failing repositories are orphaned but
# written to yesterday must not be told "nothing has been written for 30+ days".
STORAGE_REPO_FAILING_NEVERWRITTEN_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietNeverWritten // 0')
STORAGE_REPO_FAILING_IDLE_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietIdle')
STORAGE_REPO_FAILING_ORPHAN_COUNT=$(_ep "$STORAGE_REPO_FAILSET" | jq -r '.quietOrphan')
# Status-based, so it belongs in the tally: these repositories are NOT in
# ageUnknown any more. An import that does carry maintenance evidence is
# assessed normally and is deliberately not counted here.
STORAGE_REPO_READONLY_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "READ_ONLY")] | length // 0')
STORAGE_REPO_NEVER_RAN_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "NEVER_RAN")] | length // 0')
# NEVER_RAN splits in two and only one half is a finding. A repository whose
# first full maintenance is not yet overdue has an empty history because nothing
# has been scheduled, which the HTML legend calls normal in as many words --
# so a red [FAIL] for it contradicted the legend on the same page. Same grace
# the rollup already applies through STORAGE_REPO_FAILSET, derived the same
# way so the two cannot drift. The rollup itself stays PARTIAL for these on
# purpose: not yet overdue is still not OK, and is worth a line.
STORAGE_REPO_NEVER_RAN_DUE_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" \
  | jq '[.[] | select(.status == "NEVER_RAN" and (.firstRunDue != false))] | length // 0')
STORAGE_REPO_NEVER_RAN_NEW_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" \
  | jq '[.[] | select(.status == "NEVER_RAN" and (.firstRunDue == false))] | length // 0')
STORAGE_REPO_DISABLED_COUNT=$(_ep "$STORAGE_REPO_MAINTENANCE" | jq '[.[] | select(.status == "DISABLED")] | length // 0')

[ -z "$STORAGE_REPO_COUNT" ] && STORAGE_REPO_COUNT=0
[ -z "$STORAGE_REPO_UNKNOWN_COUNT" ] && STORAGE_REPO_UNKNOWN_COUNT=0
# Repositories the cluster listed, before /details was queried. The gap between
# this and STORAGE_REPO_COUNT is what distinguishes "no repositories exist" from
# "we could not read their details" - RBAC denial, missing subresource, older
# Kasten. Without it every failure renders as the confident, wrong statement
# "not using exports or imports".
STORAGE_REPO_LISTED=$(safe_int "$REPO_NAMES_COUNT")
[ -z "$STORAGE_REPO_STALE_COUNT" ] && STORAGE_REPO_STALE_COUNT=0
[ -z "$STORAGE_REPO_FAILING_COUNT" ] && STORAGE_REPO_FAILING_COUNT=0
[ -z "$STORAGE_REPO_FAILING_STALE_COUNT" ] && STORAGE_REPO_FAILING_STALE_COUNT=0
[ -z "$STORAGE_REPO_OVERDUE_COUNT" ] && STORAGE_REPO_OVERDUE_COUNT=0
[ -z "$STORAGE_REPO_OK_COUNT" ] && STORAGE_REPO_OK_COUNT=0
[ -z "$STORAGE_REPO_IDLE_COUNT" ] && STORAGE_REPO_IDLE_COUNT=0
[ -z "$STORAGE_REPO_IDLE_STRANDED_COUNT" ] && STORAGE_REPO_IDLE_STRANDED_COUNT=0
[ -z "$STORAGE_REPO_INACTIVE_COUNT" ] && STORAGE_REPO_INACTIVE_COUNT=0
[ -z "$STORAGE_REPO_UNUSED_COUNT" ] && STORAGE_REPO_UNUSED_COUNT=0
[ -z "$STORAGE_REPO_UNUSED_READONLY_COUNT" ] && STORAGE_REPO_UNUSED_READONLY_COUNT=0
[ -z "$STORAGE_REPO_ACTIVE_FAILING_COUNT" ] && STORAGE_REPO_ACTIVE_FAILING_COUNT=0
[ -z "$STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT" ] && STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT=0
case "$STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT" in ''|*[!0-9]*) STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT=0 ;; esac
case "$STORAGE_REPO_ACTIVE_RETAINED_COUNT" in ''|*[!0-9]*) STORAGE_REPO_ACTIVE_RETAINED_COUNT=0 ;; esac
case "$STORAGE_REPO_ACTIVE_RETAINED_UNCOUNTED_COUNT" in ''|*[!0-9]*) STORAGE_REPO_ACTIVE_RETAINED_UNCOUNTED_COUNT=0 ;; esac
case "$STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT" in ''|*[!0-9]*) STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT=0 ;; esac
case "$STORAGE_REPO_ACTIVE_EXPIRING_COUNT" in ''|*[!0-9]*) STORAGE_REPO_ACTIVE_EXPIRING_COUNT=0 ;; esac
case "$STORAGE_REPO_ACTIVE_WRITTEN_COUNT" in ''|*[!0-9]*) STORAGE_REPO_ACTIVE_WRITTEN_COUNT=0 ;; esac
case "$STORAGE_REPO_QUIET_COUNT_ZERO_COUNT" in ''|*[!0-9]*) STORAGE_REPO_QUIET_COUNT_ZERO_COUNT=0 ;; esac
case "$STORAGE_REPO_QUIET_UNREACHABLE_COUNT" in ''|*[!0-9]*) STORAGE_REPO_QUIET_UNREACHABLE_COUNT=0 ;; esac
case "$STORAGE_REPO_QUIET_NO_RETAINER_COUNT" in ''|*[!0-9]*) STORAGE_REPO_QUIET_NO_RETAINER_COUNT=0 ;; esac
case "$STORAGE_REPO_QUIET_NO_RPS_COUNT" in ''|*[!0-9]*) STORAGE_REPO_QUIET_NO_RPS_COUNT=0 ;; esac
[ -z "$STORAGE_REPO_QUIET_FAILING_COUNT" ] && STORAGE_REPO_QUIET_FAILING_COUNT=0
[ -z "$STORAGE_REPO_ORPHANED_COUNT" ] && STORAGE_REPO_ORPHANED_COUNT=0
[ -z "$STORAGE_REPO_ORPHANED_OWNER_DELETED_COUNT" ] && STORAGE_REPO_ORPHANED_OWNER_DELETED_COUNT=0
[ -z "$STORAGE_REPO_ORPHANED_STOPPED_COUNT" ] && STORAGE_REPO_ORPHANED_STOPPED_COUNT=0
[ -z "$STORAGE_REPO_ORPHANED_NS_DELETED_COUNT" ] && STORAGE_REPO_ORPHANED_NS_DELETED_COUNT=0
[ -z "$STORAGE_REPO_ORPHANED_NS_RECREATED_COUNT" ] && STORAGE_REPO_ORPHANED_NS_RECREATED_COUNT=0
[ -z "$STORAGE_REPO_PROFILE_MISMATCH_COUNT" ] && STORAGE_REPO_PROFILE_MISMATCH_COUNT=0
[ -z "$STORAGE_REPO_FAILING_IDLE_COUNT" ] && STORAGE_REPO_FAILING_IDLE_COUNT=0
[ -z "$STORAGE_REPO_FAILING_ORPHAN_COUNT" ] && STORAGE_REPO_FAILING_ORPHAN_COUNT=0
[ -z "$STORAGE_REPO_READONLY_COUNT" ] && STORAGE_REPO_READONLY_COUNT=0
[ -z "$STORAGE_REPO_NEVER_RAN_COUNT" ] && STORAGE_REPO_NEVER_RAN_COUNT=0
[ -z "$STORAGE_REPO_NEVER_RAN_DUE_COUNT" ] && STORAGE_REPO_NEVER_RAN_DUE_COUNT=0
[ -z "$STORAGE_REPO_NEVER_RAN_NEW_COUNT" ] && STORAGE_REPO_NEVER_RAN_NEW_COUNT=0
[ -z "$STORAGE_REPO_DISABLED_COUNT" ] && STORAGE_REPO_DISABLED_COUNT=0

debug "Storage repositories: $STORAGE_REPO_LISTED listed, $STORAGE_REPO_COUNT with details, $STORAGE_REPO_UNKNOWN_COUNT unknown, $STORAGE_REPO_FAILING_STALE_COUNT failing-stale, $STORAGE_REPO_FAILING_COUNT failing, $STORAGE_REPO_STALE_COUNT stale (>$STORAGE_REPO_MAINTENANCE_THRESHOLD_DAYS days), $STORAGE_REPO_OVERDUE_COUNT overdue, $STORAGE_REPO_NEVER_RAN_COUNT never ran, $STORAGE_REPO_DISABLED_COUNT disabled"

# ONE notion of "we saw everything", read by every reassuring sentence.
# "Cleanup, not an outage", "nothing critical" and "Not critical for that
# reason" are all claims about the whole estate, and PARTIAL is decided BEFORE
# the partial-read branch, so a cluster can be PARTIAL while repositories were
# never read or never answered. Four separate conditions would be four copies
# of one rule, which is the mistake firstRunDue already cost this branch.
if [ "$STORAGE_REPO_COUNT" -lt "$STORAGE_REPO_LISTED" ] 2>/dev/null \
   || [ "$STORAGE_REPO_UNKNOWN_COUNT" -gt 0 ] 2>/dev/null; then
  STORAGE_REPO_FULLY_ASSESSED=false
else
  STORAGE_REPO_FULLY_ASSESSED=true
fi

# Storage Repository Best Practice Assessment
if [ "$STORAGE_REPO_COUNT" -eq 0 ] && [ "$STORAGE_REPO_LISTED" -gt 0 ]; then
  # The cluster listed repositories but none of their details came back.
  BP_STORAGE_REPO_STATUS="NOT_ASSESSED"
elif [ "$STORAGE_REPO_COUNT" -eq 0 ]; then
  BP_STORAGE_REPO_STATUS="NOT_CONFIGURED"
elif [ "$SR_DRBLOCK_PRESENT" = "true" ]; then
  # The Kasten DR ownership block is the finding. While it exists every
  # failing row is inherited history that cannot change until it goes, and
  # every other row describes maintenance this cluster is not doing. Above
  # FAILING for that reason; a warning and never a critical at any age,
  # because a critical pushes the reader toward deleting the ConfigMap, and
  # deleting it while another instance still owns these repositories can
  # corrupt backup data. The age in the section sentence carries the urgency.
  BP_STORAGE_REPO_STATUS="BLOCKED_DR_OWNERSHIP"
elif [ "$SR_FEAT_PRESENT" = "false" ]; then
  # Background maintenance switched off in k10-features: storage scans only,
  # on every repository, for as long as the key is absent. The same reasoning
  # puts it above FAILING: the cause is one setting, and it explains every row.
  BP_STORAGE_REPO_STATUS="DISABLED_BY_CONFIG"
elif [ "$STORAGE_REPO_ACTIVE_FAILING_COUNT" -gt 0 ]; then
  # New worst verdict. A repository whose maintenance keeps failing and has not
  # succeeded inside the threshold, or has never succeeded at all, is not a
  # "partial" result - nothing about it is working.
  BP_STORAGE_REPO_STATUS="FAILING"
elif [ "$STORAGE_REPO_QUIET_FAILING_COUNT" -gt 0 ]; then
  # Same failures, but every one of them is on a repository nothing has
  # written to in a month. Maintenance reclaims space from deleted snapshots
  # and compacts indexes; where nothing is written, nothing accumulates, so
  # this is cleanup rather than an incident - typically a profile that was
  # migrated away from and left behind.
  #
  # Keyed on the QUIETENED count, not on "any failing-and-stale or never-ran
  # repository exists". A never-ran repository created an hour ago is neither
  # active-failing nor quietened -- it has missed nothing yet -- and keying
  # on the raw status counts landed it here, under a sentence claiming
  # nothing had been written to it for a month. It belongs in PARTIAL.
  #
  # A SEPARATE VERDICT, not a suppression. The repositories keep their real
  # statuses and their counts, and this value still is not "OK" - only the
  # severity drops. If the inactivity signal is ever wrong, the cost is a
  # warning where a critical was earned, which is visible and countable
  # rather than silent.
  BP_STORAGE_REPO_STATUS="FAILING_INACTIVE"
elif [ "$STORAGE_REPO_FAILING_COUNT" -gt 0 ] || [ "$STORAGE_REPO_STALE_COUNT" -gt 0 ] \
     || [ "$STORAGE_REPO_OVERDUE_COUNT" -gt 0 ] || [ "$STORAGE_REPO_DISABLED_COUNT" -gt 0 ] \
     || [ "$STORAGE_REPO_NEVER_RAN_COUNT" -gt 0 ] || [ "$STORAGE_REPO_FAILING_STALE_COUNT" -gt 0 ] \
     || [ "$STORAGE_REPO_IDLE_STRANDED_COUNT" -gt 0 ]; then
  # A parked repository holding stranded content is a finding worth a line and
  # never more: maintenance succeeded, and the space comes back on the next
  # write. A plain IDLE is not a finding at all.
  # never-ran and failing-and-stale are listed here too, for the repositories
  # the two branches above declined: a never-ran repository too young to have
  # missed a run is still worth a line, and must not fall through to OK.
  BP_STORAGE_REPO_STATUS="PARTIAL"
elif [ "$STORAGE_REPO_COUNT" -lt "$STORAGE_REPO_LISTED" ] || [ "$STORAGE_REPO_UNKNOWN_COUNT" -gt 0 ]; then
  # A partial read is not a clean result -- but it is checked AFTER the failure
  # states, not before. On a 162-repository cluster ONE unreadable repository
  # downgraded the section to NOT_ASSESSED and hid 49 that were definitively
  # failing. f15f962 was right that "we could not see them" must never render
  # as healthy; it must not suppress "the ones we did see are broken" either.
  BP_STORAGE_REPO_STATUS="NOT_ASSESSED"
else
  BP_STORAGE_REPO_STATUS="OK"
fi
debug "Storage repository best practice: $BP_STORAGE_REPO_STATUS"

# The best-practices line for this section, written ONCE, here, beside the
# verdict it describes. The terminal and the HTML used to build it separately
# and said different things about the same verdict: on a live cluster the
# terminal glossed FAILING and advised "check the failure and work on
# resolving it", while the HTML printed no gloss and advised "check the reason
# shown under its status" about two repositories; the counts were worded
# differently too ("never ran" / "never-ran"). The gloss, the detail in
# brackets and the sentences under it are built here, published as
# verdictGloss / verdictDetail / verdictNotes, and printed verbatim by the
# terminal and the HTML -- the rule rowNotes already follows. Pure ASCII: the
# terminal prints them as they are.
#
# Every output prints the verdict TOKEN first (the terminal as text, the HTML
# as a badge), then this gloss. Four of the five verdicts once printed a
# friendly word instead -- HEALTHY, CLEANUP, NEEDS ATTENTION, NOT ASSESSED --
# and a live run reported CLEANUP in the terminal and FAILING_INACTIVE in the
# other two for the same cluster. Grepping a support bundle for the verdict
# has to find it.
# The two precondition sentences, written once: the best-practices line and
# the section summary both print them, and the rows point at them.
case "$SR_DRBLOCK_AGE" in
  null) _srv_age="" ;;
  0)    _srv_age=", present for less than a day" ;;
  1)    _srv_age=", present for 1 day" ;;
  *)    _srv_age=", present for $SR_DRBLOCK_AGE days" ;;
esac
SR_BLOCK_SENTENCE="Kasten DR ownership block is in place: ConfigMap k10-dr-remove-to-get-ownership in $NAMESPACE$_srv_age. This cluster was restored from a Kasten DR backup and is deliberately not running repository maintenance or storage scans on any repository. Backups and exports continue, so the repositories grow unmaintained. Expected right after a DR restore or during a DR test. If the original Kasten instance, and any other instance restored from the same catalog, is permanently gone, hand ownership to this cluster by removing that ConfigMap; the Kasten dashboard exposes the same action. Maintenance resumes within an hour per repository, or immediately after a crypto-svc restart. Do not delete it while another instance may still maintain these repositories: two owners can corrupt backup data."
SR_FEAT_SENTENCE="Background maintenance is disabled by configuration: the backgroundMaintenanceRun key is absent from ConfigMap k10-features. Storage scans run; no repository is maintained and unreferenced data is never reclaimed. Re-enable it by setting the Helm value features.backgroundMaintenanceRun on the K10 release (any value enables it; only the absence of the key disables it)."
SR_VERDICT_GLOSS=""
SR_VERDICT_DETAIL=""
SR_VERDICT_NOTES=""
_srv_parts=""
_srv_detail() {
  if [ -n "$SR_VERDICT_DETAIL" ]; then SR_VERDICT_DETAIL="$SR_VERDICT_DETAIL, "; fi
  SR_VERDICT_DETAIL="$SR_VERDICT_DETAIL$1"
}
_srv_note() {
  SR_VERDICT_NOTES="$SR_VERDICT_NOTES$1
"
}
_srv_part() {
  if [ -n "$_srv_parts" ]; then _srv_parts="$_srv_parts; "; fi
  _srv_parts="$_srv_parts$1"
}

# The counts, for every verdict that has any to show.
case "$BP_STORAGE_REPO_STATUS" in
  FAILING|FAILING_INACTIVE|PARTIAL|BLOCKED_DR_OWNERSHIP|DISABLED_BY_CONFIG)
    if [ "$STORAGE_REPO_FAILING_STALE_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_FAILING_STALE_COUNT failing and stale"
    fi
    if [ "$STORAGE_REPO_FAILING_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_FAILING_COUNT failing"
    fi
    if [ "$STORAGE_REPO_STALE_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_STALE_COUNT stale"
    fi
    if [ "$STORAGE_REPO_OVERDUE_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_OVERDUE_COUNT overdue"
    fi
    # Split into the overdue and the merely new. Lumped together, "2 never
    # ran" sat beside an HTML row that told the overdue one from the one that
    # is simply young.
    if [ "$STORAGE_REPO_NEVER_RAN_COUNT" -gt 0 ] 2>/dev/null; then
      if [ "$STORAGE_REPO_NEVER_RAN_DUE_COUNT" -eq 0 ] 2>/dev/null; then
        _srv_detail "$STORAGE_REPO_NEVER_RAN_COUNT never ran, not yet overdue"
      elif [ "$STORAGE_REPO_NEVER_RAN_NEW_COUNT" -eq 0 ] 2>/dev/null; then
        _srv_detail "$STORAGE_REPO_NEVER_RAN_DUE_COUNT never ran"
      else
        _srv_detail "$STORAGE_REPO_NEVER_RAN_DUE_COUNT never ran, $STORAGE_REPO_NEVER_RAN_NEW_COUNT not yet overdue"
      fi
    fi
    if [ "$STORAGE_REPO_DISABLED_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_DISABLED_COUNT disabled"
    fi
    if [ "$STORAGE_REPO_IDLE_STRANDED_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_IDLE_STRANDED_COUNT parked with stranded content"
    fi
    ;;
esac

case "$BP_STORAGE_REPO_STATUS" in
  OK)
    # The OK count, not the total: the total includes read-only repositories,
    # which Kasten never maintains, so "2 repo(s) maintained within 7 days" was
    # printed about a cluster where one is maintained somewhere else entirely.
    # An import-only cluster reaches OK with NOTHING maintained here: READ_ONLY
    # is the one status that does not block the verdict, so okCount 0 under an
    # OK rollup means every repository is read-only, and "maintenance is
    # succeeding (0 of 4 ...)" was a success claim and a zero in one breath.
    if [ "$STORAGE_REPO_OK_COUNT" -eq 0 ] 2>/dev/null && [ "$STORAGE_REPO_READONLY_COUNT" -gt 0 ] 2>/dev/null; then
      SR_VERDICT_GLOSS="no maintenance runs on this cluster"
      _srv_detail "all $STORAGE_REPO_READONLY_COUNT repo(s) read-only - maintained by the cluster that owns them"
    else
      SR_VERDICT_GLOSS="maintenance is succeeding"
      _srv_detail "$STORAGE_REPO_OK_COUNT of $STORAGE_REPO_COUNT repo(s) maintained within $STORAGE_REPO_MAINTENANCE_THRESHOLD_DAYS days"
      # Parked repositories are not "maintained within 7 days" and are not a
      # finding either; left out, the count reads as repositories missing.
      if [ "$STORAGE_REPO_IDLE_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_detail "$STORAGE_REPO_IDLE_COUNT parked by K10 after five clean cycles"
      fi
      if [ "$STORAGE_REPO_READONLY_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_detail "$STORAGE_REPO_READONLY_COUNT read-only - maintained by the cluster that owns them"
      fi
    fi
    ;;
  FAILING)
    # "Is not being maintained" is true of a repository that keeps failing
    # and of one that has never run; "keeps failing" was said of both. The
    # subject is what makes it critical: space only maintenance reclaims is
    # still growing there.
    SR_VERDICT_GLOSS="a repository still gaining unreclaimed space is not being maintained"
    if [ "$STORAGE_REPO_ACTIVE_FAILING_COUNT" -gt 0 ] 2>/dev/null; then
      # WHY they are critical, from the published partition, one part per
      # reason so each count is described by what is true of it. "Still being
      # written to" is not the whole of it: the count includes repositories
      # whose last write cannot be dated (an unknown must not quieten a
      # finding on its own), and quiet ones the gate keeps -- a live policy
      # can retire restore points in them, or nothing proves they stopped.
      # Read from the published counts, never subtracted. The retained clause
      # covers both retained and retained-uncounted (a live policy can retire
      # restore points in it either way; whether the snapshot count is known is
      # said on the row).
      _srv_w=$STORAGE_REPO_ACTIVE_WRITTEN_COUNT
      _srv_ret=$((STORAGE_REPO_ACTIVE_RETAINED_COUNT + STORAGE_REPO_ACTIVE_RETAINED_UNCOUNTED_COUNT))
      _srv_why=""
      if [ "$_srv_w" -gt 0 ] 2>/dev/null; then
        _srv_why="$_srv_w still being written to, or with no write date to say otherwise"
      fi
      if [ "$_srv_ret" -gt 0 ] 2>/dev/null; then
        if [ -n "$_srv_why" ]; then _srv_why="$_srv_why; "; fi
        if [ "$_srv_ret" -eq 1 ]; then
          _srv_why="${_srv_why}1 quiet, but a live policy can retire restore points in it"
        else
          _srv_why="${_srv_why}$_srv_ret quiet, but a live policy can retire restore points in them"
        fi
      fi
      if [ "$STORAGE_REPO_ACTIVE_EXPIRING_COUNT" -gt 0 ] 2>/dev/null; then
        if [ -n "$_srv_why" ]; then _srv_why="$_srv_why; "; fi
        if [ "$STORAGE_REPO_ACTIVE_EXPIRING_COUNT" -eq 1 ]; then
          _srv_why="${_srv_why}1 quiet, but restore points in it have an expiry date"
        else
          _srv_why="${_srv_why}$STORAGE_REPO_ACTIVE_EXPIRING_COUNT quiet, but restore points in them have an expiry date"
        fi
      fi
      if [ "$STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT" -gt 0 ] 2>/dev/null; then
        if [ -n "$_srv_why" ]; then _srv_why="$_srv_why; "; fi
        if [ "$STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT" -eq 1 ]; then
          _srv_why="${_srv_why}1 quiet, with nothing proving it has stopped accumulating"
        else
          _srv_why="${_srv_why}$STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT quiet, with nothing proving they have stopped accumulating"
        fi
      fi
      if [ -z "$_srv_why" ]; then
        _srv_why="$STORAGE_REPO_ACTIVE_FAILING_COUNT without a recent success"
      fi
      # The advice must match what the reader will find. A NEVER_RAN
      # repository carries no failure and no error, so "resolve the failure"
      # sends them after something the row does not show. Compared against the
      # never-ran subset of the ACTIVE set, not every due never-ran repository,
      # or a cluster with idle never-ran ones would be told nothing had ever
      # run about a repository that ran and failed.
      if [ "$STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT" -ge "$STORAGE_REPO_ACTIVE_FAILING_COUNT" ] 2>/dev/null; then
        _srv_note "$_srv_why - no maintenance run has ever been recorded; check that maintenance is being scheduled."
      elif [ "$STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_note "$_srv_why - check the reason shown under each status, and for the $STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT that never ran, that maintenance is being scheduled."
      elif [ "$STORAGE_REPO_ACTIVE_FAILING_COUNT" -eq 1 ]; then
        _srv_note "$_srv_why - check the reason shown under its status and resolve the failure."
      else
        _srv_note "$_srv_why - check the reason shown under each status and resolve the failures."
      fi
    fi
    ;;
  FAILING_INACTIVE)
    # Same failures, every one on a repository where nothing more
    # accumulates. Without the reason this reads as a wrong severity beside
    # "49 failing and stale".
    # NAME THE SUBSET, from the count the rollup was decided on. The
    # downgrade is computed over the quietened failures only, while the detail
    # also lists failing, stale, overdue and disabled ones, so "each of them"
    # was a claim about a set it had not been computed over, and a repository
    # written to yesterday sat inside a sentence saying nothing had been
    # written for a month.
    # The REASONS come from the gate -- what the record proves for each. A
    # repository never written to is one of them and is not an idle one: "no
    # data written for 30+ days" about one created two days ago is false.
    # When emptiness is the whole reason, the advice changes: a repository
    # whose profile and policy both still exist and that was never written to
    # is not cleanup -- its first export wrote nothing. "Safe to delete" was
    # disproved once on a live cluster where every empty repository turned out
    # to be a live import path.
    _srv_q="$STORAGE_REPO_QUIET_FAILING_COUNT"
    _srv_nw="$STORAGE_REPO_FAILING_NEVERWRITTEN_COUNT"
    if [ "$_srv_nw" -ge "$_srv_q" ] 2>/dev/null; then
      if [ "$_srv_q" -eq 1 ]; then
        SR_VERDICT_GLOSS="the 1 without a recent success has never been written to"
        _srv_note "The 1 failing without a recent success has never been written to, so nothing is accumulating there."
      else
        SR_VERDICT_GLOSS="the $_srv_q without a recent success have never been written to"
        _srv_note "None of the $_srv_q failing without a recent success has ever been written to, so nothing is accumulating there."
      fi
    else
      SR_VERDICT_GLOSS="manual cleanup may be required"
      if [ "$STORAGE_REPO_QUIET_COUNT_ZERO_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_part "every restore point has retired ($STORAGE_REPO_QUIET_COUNT_ZERO_COUNT)"
      fi
      if [ "$STORAGE_REPO_QUIET_UNREACHABLE_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_part "retirement cannot reach it, its profile gone or pointing elsewhere ($STORAGE_REPO_QUIET_UNREACHABLE_COUNT)"
      fi
      if [ "$STORAGE_REPO_QUIET_NO_RPS_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_part "no restore point references its namespace ($STORAGE_REPO_QUIET_NO_RPS_COUNT)"
      fi
      if [ "$STORAGE_REPO_QUIET_NO_RETAINER_COUNT" -gt 0 ] 2>/dev/null; then
        _srv_part "no live policy retires restore points in it ($STORAGE_REPO_QUIET_NO_RETAINER_COUNT)"
      fi
      if [ "$_srv_nw" -gt 0 ] 2>/dev/null; then
        _srv_part "never written to ($_srv_nw)"
      fi
      if [ "$_srv_q" -eq 1 ] 2>/dev/null; then
        _srv_note "Nothing more accumulates in the 1 failing without a recent success: $_srv_parts. The reason is under the repository."
      else
        _srv_note "Nothing more accumulates in any of the $_srv_q failing without a recent success: $_srv_parts. The reason is under each repository."
      fi
    fi
    # The downgrade is a claim about a SET, and a repository that was not read
    # or did not answer was never in it. Escalating to critical instead was
    # considered and rejected: on the estates measured almost everything is
    # idle, /details is fanned out so a transient read failure is ordinary, and
    # the verdict would flap between critical and warning with nothing changing
    # in the cluster -- which kdl-diff scores as a regression each time. The
    # honest fix is to stop the sentence claiming more than was looked at.
    # Never advise deletion without naming what to check first: these hold
    # backup data, the rule the profileMismatch guidance follows too.
    if [ "$STORAGE_REPO_FULLY_ASSESSED" = "false" ]; then
      _srv_note "Not critical on the evidence available - but a repository that was not read, or did not answer, may be failing and still written to. Confirm those before deleting any."
    elif [ "$_srv_nw" -ge "$_srv_q" ] 2>/dev/null; then
      _srv_note "Not critical for that reason. Find out why the first export wrote nothing - deleting the repository will not fix the export."
    else
      _srv_note "Not critical for that reason. Confirm the reason under each before deleting anything; these hold backup data."
    fi
    ;;
  BLOCKED_DR_OWNERSHIP)
    SR_VERDICT_GLOSS="the Kasten DR ownership block stops maintenance on every repository"
    _srv_note "$SR_BLOCK_SENTENCE"
    ;;
  DISABLED_BY_CONFIG)
    SR_VERDICT_GLOSS="background maintenance is disabled by configuration"
    _srv_note "$SR_FEAT_SENTENCE"
    ;;
  PARTIAL)
    # "Nothing critical" is a claim about the whole estate; fullyAssessed
    # scopes it to what was looked at.
    if [ "$STORAGE_REPO_FULLY_ASSESSED" = "false" ]; then
      SR_VERDICT_GLOSS="needs attention, nothing critical among those that could be assessed"
    else
      SR_VERDICT_GLOSS="needs attention, nothing critical"
    fi
    ;;
  NOT_ASSESSED)
    SR_VERDICT_GLOSS="could not be determined"
    # UNKNOWN means the outcome could not be established -- the maintenance
    # command, the procedure record and the task history all abstain, a run
    # succeeded and its date cannot be recovered, or the repository is past
    # due with the pod list unreadable. v2.4 counted an unreadable timestamp
    # here, and describing it so sent the reader to the wrong field (P1/P5).
    # The third cause is reached ONLY by repositories that DO have a recent
    # success: the schedule could not be checked, not the maintenance.
    if [ "$STORAGE_REPO_UNKNOWN_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_detail "$STORAGE_REPO_UNKNOWN_COUNT repo(s) whose outcome could not be established - no recorded success or failure, a success that cannot be dated, or past due with the pod list unreadable"
    else
      _srv_detail "$STORAGE_REPO_COUNT of $STORAGE_REPO_LISTED listed repo(s) returned details - check RBAC for storagerepositories/details"
    fi
    ;;
  NOT_CONFIGURED)
    # Absence stated plainly, not as a gap to close. The export-policy count
    # is context, never a verdict: export can be enabled on a policy today and
    # disabled tomorrow, and a failed export may or may not have created a
    # repository, so policies and repositories cannot be reconciled reliably.
    SR_VERDICT_GLOSS="not using exports or imports"
    if [ "$POLICIES_WITH_EXPORT" -gt 0 ] 2>/dev/null; then
      _srv_detail "no storage repositories; $POLICIES_WITH_EXPORT policy/policies define an export action"
    else
      _srv_detail "no storage repositories; no policy defines an export action"
    fi
    ;;
esac

# A failure outranks a partial read in the rollup, deliberately -- one
# unreadable repository must not hide 49 broken ones -- but the verdict line is
# then the only one most readers see, and dropping the partial read turns "I
# could not see all of them" into silence. The detail describes the
# repositories that answered; say how many did not, and how many answered
# without an outcome. TWO causes reach NOT_ASSESSED and they are not
# exclusive: its detail names the undeterminable ones, so only the unread
# count follows it, and only when the detail is not already that count.
case "$BP_STORAGE_REPO_STATUS" in
  FAILING|FAILING_INACTIVE|PARTIAL|NOT_ASSESSED|BLOCKED_DR_OWNERSHIP|DISABLED_BY_CONFIG)
    if [ "$STORAGE_REPO_COUNT" -lt "$STORAGE_REPO_LISTED" ] 2>/dev/null \
       && { [ "$BP_STORAGE_REPO_STATUS" != "NOT_ASSESSED" ] || [ "$STORAGE_REPO_UNKNOWN_COUNT" -gt 0 ] 2>/dev/null; }; then
      _srv_note "$((STORAGE_REPO_LISTED - STORAGE_REPO_COUNT)) of $STORAGE_REPO_LISTED listed repo(s) returned no details and are not assessed either way."
    fi
    if [ "$BP_STORAGE_REPO_STATUS" != "NOT_ASSESSED" ] && [ "$STORAGE_REPO_UNKNOWN_COUNT" -gt 0 ] 2>/dev/null; then
      _srv_note "$STORAGE_REPO_UNKNOWN_COUNT repo(s) answered but their outcome could not be established - no recorded success or failure, a success that cannot be dated, or past due with the pod list unreadable."
    fi
    ;;
esac

# The section summary, written once as well: the total, the status rows (every
# repository counted once) and the context rows (already counted by status),
# with the labels both outputs print. They had labelled 13 of 16 rows
# differently, and the repointed-profile row read "needs manual cleanup" in the
# HTML where the terminal said to check the old target first, because these
# hold backup data. Rows at zero are left out of both.
SR_SUMMARY_JSON=$(jq -cn \
  --argjson listed "${STORAGE_REPO_LISTED:-0}" --argjson total "${STORAGE_REPO_COUNT:-0}" \
  --argjson thr "${STORAGE_REPO_MAINTENANCE_THRESHOLD_DAYS:-7}" --argjson ithr "${STORAGE_REPO_INACTIVE_THRESHOLD_DAYS:-30}" \
  --argjson cat "$SR_CAT_COUNTS" \
  --argjson unusedro "${STORAGE_REPO_UNUSED_READONLY_COUNT:-0}" \
  --argjson blk "$SR_DRBLOCK_PRESENT" --arg blkReason "$SR_DRBLOCK_REASON" --arg blkSentence "$SR_BLOCK_SENTENCE" \
  --argjson feat "$SR_FEAT_PRESENT" --argjson featCm "$SR_FEAT_CM_FOUND" --arg featValue "$SR_FEAT_VALUE" \
  --arg featReason "$SR_FEAT_REASON" --arg featSentence "$SR_FEAT_SENTENCE" '
  # Every row names its category key and takes its count from $cat -- the
  # per-repository categories counted once (SR_CAT_COUNTS) -- so the number a
  # row prints is, by construction, the number of repositories carrying the
  # key the HTML filters on (issue #56). Rows at zero are left out.
  def c(k): ($cat[k] // 0);
  def row(k; l; lv): c(k) as $n | if $n > 0 then [{key: k, label: l, count: $n, level: lv}] else [] end;
  ($cat["never-written"] // 0) as $unused
  |
  # The preconditions, printed at the top of the section by both outputs,
  # whatever the verdict and whether or not any repository exists. A value in
  # k10-features that reads as off is called out because K10 does not read
  # it: the key alone enables maintenance.
  ([ (if $blk == true then {level: "warn", text: $blkSentence} else empty end),
     (if $blk == null then {level: "info", text: ("DR ownership block not checked"
        + (if ($blkReason | length) == 0 then "" else " (" + $blkReason + ")" end) + ".")} else empty end),
     (if $feat == false then {level: "warn", text: $featSentence} else empty end),
     (if ($feat == true) and ($featValue | test("^(false|0|no|off)$"; "i")) then
        {level: "info", text: ("k10-features carries backgroundMaintenanceRun set to " + $featValue + "; K10 reads whether the key is present, not its value, so background maintenance is enabled.")}
      else empty end),
     (if ($feat == null) and ($featCm != false) then
        {level: "info", text: ("Background maintenance flag not checked"
           + (if ($featReason | length) == 0 then "" else " (" + $featReason + ")" end) + ".")}
      else empty end),
     # ConfigMap k10-features genuinely absent. Until now no branch matched
     # this at all: the JSON carried checked=false with a reason and BOTH
     # rendered outputs printed nothing, so an unknown reached the data and
     # neither reader. The verdict deliberately stays loud -- an absent
     # ConfigMap is not read as "maintenance disabled" -- but the reader has
     # to be told the flag could not be established.
     (if ($feat == null) and ($featCm == false) then
        {level: "info", text: "Background maintenance flag not checked: ConfigMap k10-features not found. Whether background maintenance is enabled could not be established, so it is not reported either way."}
      else empty end) ]) as $pre
  | ($thr | tostring) as $t
  | if ($total == 0) and ($listed > 0) then
      {message: ("Not assessed: the cluster listed \($listed) repository/repositories, but none returned its /details subresource, so nothing about their maintenance could be read - not a clean result, and not an absence of repositories. Check the RBAC rule for repositories.kio.kasten.io storagerepositories/details, or whether this Kasten is older than the subresource."),
       preconditionNotes: $pre}
    elif $total == 0 then
      {message: "No Storage Repositories found (not using exports or imports)", preconditionNotes: $pre}
    else
      {message: null,
       preconditionNotes: $pre,
       total: {label: "Total repositories",
               value: (if $listed > $total then "\($total) of \($listed) listed - \($listed - $total) unreadable"
                       else ($total | tostring) end)},
       statusNote: "Every repository counted once - adds up to the total.",
       status: (row("failing-stale-active"; "Run failed, no success in \($t)+ days"; "error")
                + row("failing-stale-quiet"; "Run failed, no success in \($t)+ days, not critical - the reason is under each repository"; "warn")
                + row("failing-recent"; "Last run failed, success still recent"; "warn")
                + row("stale"; "Stale, last success over \($t) days ago"; "warn")
                + row("overdue"; "Past due by a full cycle, no maintenance running"; "warn")
                + row("never-ran-active"; "Never ran, first run overdue"; "error")
                + row("never-ran-quiet"; "Never ran, first run overdue, not critical - the reason is under each repository"; "warn")
                + row("never-ran-not-due"; "Never ran, first run not yet overdue"; "info")
                + row("disabled"; "Maintenance disabled"; "warn")
                + row("idle-stranded"; "Idle, stranded content - nothing reclaims it until the next write"; "warn")
                + row("idle-parked"; "Idle, parked by K10 after five clean cycles - not a fault"; "info")
                + row("not-assessed"; "Not assessed"; "info")
                + row("ok"; "OK, maintained within \($t) days"; "ok")
                + row("read-only"; "Read-only (import), maintained by the source cluster"; "info")),
       contextNote: "Already counted by status - not extra repositories.",
       context: (row("inactive"; "No data written for \($ithr)+ days"; "info")
                 + row("never-written"; "Never written to since creation"
                       + (if $unusedro <= 0 then ""
                          elif $unusedro == $unused then " (all read-only imports, nothing received yet)"
                          else " (\($unusedro) read-only imports)" end); "info")
                 + (row("profile-mismatch"; "Profile no longer points here (repointed, older repositories left behind)"; "warn")
                    | map(. + {note: "Maintenance through that profile cannot succeed. Check whether the old target is still needed before deleting them, or open a support case - these hold backup data."}))
                 + (row("orphaned"; "Lost their owner"; "info")
                    | map(. + {parts: (row("orphan-owner-deleted"; "Profile/policy deleted"; "info")
                                       + row("orphan-policy-stopped"; "Policy no longer exports to this profile"; "info")
                                       + row("orphan-namespace-deleted"; "Namespace deleted"; "info")
                                       + row("orphan-namespace-recreated"; "Namespace deleted and recreated with the same name (UID changed)"; "info"))})))}
    end' 2>/dev/null)
[ -n "$SR_SUMMARY_JSON" ] || SR_SUMMARY_JSON='null'

### -------------------------
### Ransomware Readiness Score (NEW v2.0 - patch 5/7) - F1
### -------------------------
# Synthesises 8 security pillars into a 0-100 score and a letter grade.
# Pondération validated with TAM team. All pillars are derived from data
# already collected upstream (no new fetch, no new RBAC).
#
# Pillars (max points):
#   Immutability       20  — protects against malicious deletion
#   Off-cluster export 15  — required to survive cluster destruction
#   Authentication     15  — gate to the dashboard / API
#   Disaster Recovery  15  — restore the K10 catalog itself
#   Audit logging      10  — forensic / detect-time visibility
#   KMS Encryption     10  — data-at-rest protection
#   Network Policies   10  — east-west isolation
#   TLS Verification    5  — prevent MITM on profile endpoints (deduct if
#                            ANY profile has skipTLSVerify=true)
#   Total              100
#
# Letter grade thresholds (empirical, aligned with CISO communication):
#   A: >= 85     (excellent posture)
#   B: 70 - 84   (good posture, minor gaps)
#   C: 55 - 69   (acceptable, several improvements needed)
#   D: 40 - 54   (significant gaps)
#   F: <  40     (critical exposure)

# Score each pillar (0 = absent, max = configured)
RANSOM_IMMUT=0
RANSOM_IMMUT_MAX=20
if [ "$IMMUTABILITY" = "true" ] && [ "$IMMUTABLE_PROFILES_TOTAL" -gt 0 ] 2>/dev/null; then
  RANSOM_IMMUT=$RANSOM_IMMUT_MAX
fi

RANSOM_EXPORT=0
RANSOM_EXPORT_MAX=15
RANSOM_EXPORT_ASSESSED=true
if [ "$POLICIES_WITH_ACTIVE_EXPORT" -gt 0 ] 2>/dev/null; then
  RANSOM_EXPORT=$RANSOM_EXPORT_MAX
elif [ "$POLICY_COLLECTION_PARTIAL" = "true" ]; then
  # #58: "no policy exports" is a claim about EVERY policy. On a partial set
  # the exporting policy may live in a namespace that was not read, so the
  # pillar is not assessed: no points are claimed lost and it is never named
  # the biggest gap. The score is then a lower bound, and says so. (The other
  # pillars read the K10 configuration, profiles and DR policy of the K10
  # namespace, not the application policy set.)
  RANSOM_EXPORT_ASSESSED=false
fi

RANSOM_AUTH=0
RANSOM_AUTH_MAX=15
if [ "$AUTH_METHOD" != "none" ] && [ -n "$AUTH_METHOD" ]; then
  RANSOM_AUTH=$RANSOM_AUTH_MAX
fi

# Award DR points only when KDR is *effectively healthy* (#13), not merely
# present. A configured-but-incomplete or unhealthy KDR cannot protect data, so
# it earns no ransomware-readiness credit (avoids a misleading 15/15 next to a
# CONFIGURED_INCOMPLETE verdict).
RANSOM_DR=0
RANSOM_DR_MAX=15
if [ "$KDR_STATUS" = "ENABLED" ]; then
  RANSOM_DR=$RANSOM_DR_MAX
fi

RANSOM_AUDIT=0
RANSOM_AUDIT_MAX=10
if [ "$AUDIT_ENABLED" = "true" ]; then
  RANSOM_AUDIT=$RANSOM_AUDIT_MAX
fi

RANSOM_KMS=0
RANSOM_KMS_MAX=10
if [ "$ENCRYPTION_PROVIDER" != "none" ] && [ -n "$ENCRYPTION_PROVIDER" ]; then
  RANSOM_KMS=$RANSOM_KMS_MAX
fi

RANSOM_NETPOL=0
RANSOM_NETPOL_MAX=10
if [ "$NETPOL_ENABLED" = "true" ]; then
  RANSOM_NETPOL=$RANSOM_NETPOL_MAX
fi

# TLS: deduct if ANY profile skips TLS verification
RANSOM_TLS_MAX=5
if [ "$PROFILE_TLS_SKIPPED_COUNT" -gt 0 ] 2>/dev/null; then
  RANSOM_TLS=0
else
  RANSOM_TLS=$RANSOM_TLS_MAX
fi

RANSOM_TOTAL=$((RANSOM_IMMUT + RANSOM_EXPORT + RANSOM_AUTH + RANSOM_DR + RANSOM_AUDIT + RANSOM_KMS + RANSOM_NETPOL + RANSOM_TLS))
RANSOM_MAX_TOTAL=$((RANSOM_IMMUT_MAX + RANSOM_EXPORT_MAX + RANSOM_AUTH_MAX + RANSOM_DR_MAX + RANSOM_AUDIT_MAX + RANSOM_KMS_MAX + RANSOM_NETPOL_MAX + RANSOM_TLS_MAX))

# Letter grade
if [ "$RANSOM_TOTAL" -ge 85 ]; then
  RANSOM_GRADE="A"
elif [ "$RANSOM_TOTAL" -ge 70 ]; then
  RANSOM_GRADE="B"
elif [ "$RANSOM_TOTAL" -ge 55 ]; then
  RANSOM_GRADE="C"
elif [ "$RANSOM_TOTAL" -ge 40 ]; then
  RANSOM_GRADE="D"
else
  RANSOM_GRADE="F"
fi

# Find the biggest gap (largest unscored pillar) — actionable advice
RANSOM_BIGGEST_GAP=""
RANSOM_BIGGEST_GAP_POINTS=0
_track_gap() {
  _gap_pts=$(($2 - $1))
  if [ "$_gap_pts" -gt "$RANSOM_BIGGEST_GAP_POINTS" ]; then
    RANSOM_BIGGEST_GAP_POINTS=$_gap_pts
    RANSOM_BIGGEST_GAP="$3"
  fi
}
_track_gap "$RANSOM_IMMUT" "$RANSOM_IMMUT_MAX" "Immutability"
if [ "$RANSOM_EXPORT_ASSESSED" = "true" ]; then
  _track_gap "$RANSOM_EXPORT" "$RANSOM_EXPORT_MAX" "Off-cluster export"
fi
_track_gap "$RANSOM_AUTH" "$RANSOM_AUTH_MAX" "Authentication"
_track_gap "$RANSOM_DR" "$RANSOM_DR_MAX" "Disaster Recovery"
_track_gap "$RANSOM_AUDIT" "$RANSOM_AUDIT_MAX" "Audit logging"
_track_gap "$RANSOM_KMS" "$RANSOM_KMS_MAX" "KMS encryption"
_track_gap "$RANSOM_NETPOL" "$RANSOM_NETPOL_MAX" "Network policies"
_track_gap "$RANSOM_TLS" "$RANSOM_TLS_MAX" "TLS verification"

debug "Ransomware readiness: ${RANSOM_TOTAL}/${RANSOM_MAX_TOTAL} (${RANSOM_GRADE}) | biggest gap: $RANSOM_BIGGEST_GAP (-${RANSOM_BIGGEST_GAP_POINTS} pts)"

##############################################################################
# ANONYMIZATION (--anonymize) -- rules and limits: docs/anonymization.md
#
# A transformation of the FINAL JSON, in three jq passes, never a change to a
# collection section:
#   1. collect: list the identifiers found in the report (names read at known
#      keys, plus anything shaped like a URL, host, IP, UUID or e-mail);
#   2. assign: give each one a pseudonym (the original -> pseudonym table lives
#      only in $TEMP_DIR, or in the --anonymize-map file when asked for);
#   3. apply: rewrite every string value and every label key with them.
# The raw report is written to $TEMP_DIR; nothing but the anonymized report is
# ever sent to the output file or to stdout.
##############################################################################
_anon_write_programs() { # $1 = directory
  cat > "$1/lib.jq" <<'KDL_ANON_LIB_EOF'
# KDL --anonymize: shared library, pure jq (jq 1.6 compatible).
# Concatenated in front of the collect, assign and apply programs.
def set($a): reduce $a[] as $x ({}; .[$x] = true);

# Standard Kasten names that cannot be mistaken for a customer name: prefixed
# literals, licenses, "-svc" services. Kept at the object classes that K10 owns
# (secret, ConfigMap, license, role, binding, service account, object) and, for
# the two disaster-recovery / reports policies, at the policy class.
set(["default","k10-disaster-recovery-policy","k10-system-reports-policy",
     "k10-license","k10-trial-license","starter-license","trialstarter-license",
     "k10-k10-prometheus-config","k10-config","k10-features","k10-dr-secret",
     "k10-admin","k10-basic","k10-ns-admin","k10-config-view","k10-config-edit",
     "k10-mc-admin","k10-virtualmachines-admin","k10-prometheus-server",
     "k10-id-provider","k10-kasten-operator-rhmp-controller-manager",
     "aggregatedapis-svc","auth-svc","bloblifecyclemanager-svc","catalog-svc",
     "console-plugin-proxy","controllermanager-svc","crypto-svc","dashboardbff-svc",
     "events-svc","executor-svc","frontend-svc","garbagecollector-svc","jobs-svc",
     "kanister-svc","logging-svc","metering-svc","repositories-svc","state-svc",
     "vbrintegrationapi-svc","mc-svc","k10-grafana"]) as $K10LIT |

# Bare component words of K10 (container and component names). They are also
# ordinary words a customer picks for a namespace, a policy or a bucket
# (frontend, gateway, logging, state, catalog...): standard ONLY for the pods and
# containers of K10 (section k10Resources), never by resemblance elsewhere.
set(["aggregatedapis","auth","catalog","console-plugin","controllermanager","crypto",
     "dashboardbff","executor","frontend","gateway","jobs","kanister","kanister-sidecar",
     "logging","manager","metering","nginx","prometheus-server",
     "prometheus-server-configmap-reload","server","state","grafana"]) as $K10COMP |

# Values that stand for "no identifier": never collected, never rewritten at an
# identifier position.
set(["all","none","null","true","false","N/A","n/a","unknown","HOST","UUID","IP",
     "enabled","disabled","paused","active"]) as $SENT |

# Domains that carry no customer information: never masked, never collected.
set(["kasten.io","kubernetes.io","k8s.io","openshift.io","openshift.com","coreos.com",
     "veeam.com","redhat.com","golang.org","example.invalid","localhost","svc",
     "cluster.local"]) as $STDDOM |

# Top-level domains that mark a dotted token in prose as a host name.
set(["com","net","org","io","edu","gov","local","lan","home","internal","intranet",
     "corp","localdomain","cloud","dev","info","biz","eu","uk","de","fr","nl","ch",
     "us","fi","se","no","dk","be","at","it","es","pl","cz"]) as $TLD |

# Keys whose string value is a customer identifier (single valued).
{ "namespace":"ns","appNamespace":"ns","targetNamespace":"ns","policyNamespace":"ns",
  "k10Namespace":"ns","sourceNamespace":"ns","app":"ns","appName":"ns",
  "policy":"policy","policyName":"policy","displayName":"policy",
  "profile":"profile","exportProfile":"profile","importProfile":"profile",
  "blockModeProfile":"profile","overrideLocationProfile":"profile",
  "secret":"secret","customer":"customer","licenseId":"license",
  "pvcName":"pvc","pvc":"pvc","volumeName":"pv","pv":"pv",
  "vbrRepoName":"vbrrepo","clusterName":"cluster","primaryName":"cluster",
  "clusterId":"cluster","vm":"vm","vmName":"vm","vmRef":"vmref",
  "storageClass":"sc","storageClassName":"sc",
  "bucket":"bucket","bucketName":"bucket","container":"bucket","containerName":"bucket",
  "target":"target","region":"region",
  "host":"hosty","hostname":"hosty","fqdn":"hosty","server":"hosty","issuer":"hosty",
  "providerURL":"hosty","endpoint":"hosty","url":"hosty",
  "node":"node","nodeName":"node","user":"user","group":"group","owner":"owner",
  "release":"release","repository":"repo","repoName":"repo",
  "configSource":"cm","configMap":"cm","customCaCertificate":"cm","presetRef":"preset",
  "blueprint":"blueprint","blueprintName":"blueprint","runActionName":"action",
  "actionName":"action","roleRef":"roleref" } as $IDKEYS |

# Keys whose value is an array of identifiers, or whose parent names the kind of
# the string items below it ("items" arrays).
{ "targetedNamespaces":"ns","matchedNamespaces":"ns","sharedNamespaces":"ns",
  "nonExistingReferences":"ns","actionableNamespaces":"ns",
  "backedUpDespiteSelectorNamespaces":"ns","namespaces":"ns","policyNamespaces":"ns",
  "matchNames":"ns","unprotectedNamespaces":"ns","excludedApps":"ns",
  "protectedNamespaces":"ns","catchallPolicies":"policy","labelSelectorPolicies":"policy",
  "policies":"policy","policyDisplayNames":"policy","retainerPolicies":"policy",
  "policiesWithoutExport":"policy","snapshotRetentionZero":"policy",
  "exportWithoutExplicitRetention":"policy","profiles":"profile",
  "unprotectedVmList":"vmref","patterns":"ns","storageClasses":"sc","vmRefs":"vmref",
  "unresolvedPolicies":"policy","unresolvablePolicies":"policy","sameProfileTwice":"policy",
  "retainerOnDemandPolicies":"policy","retainerPausedPolicies":"policy","protectedBy":"policy",
  "namespacesDenied":"ns","vmNamespaces":"ns" } as $LISTKEYS |

# Keys whose string value is read by the report logic or is a version: left as is.
set(["kdlVersion","kastenVersion","kubernetesVersion","version","detectedMajorMinor",
     "validatedUpTo","provisioner","driver","drivers","provisioners","timestamp",
     "lastBackup","lastExport","lastRestore","creationTimestamp","dateStart","dateEnd"]) as $KEEPKEYS |

# KDL-authored subtrees: constant texts, codes and rule tables, never customer
# data. Nothing in them is collected or rewritten (a customer namespace called
# "monitoring" must not turn the check key "monitoring" into a pseudonym).
set(["bestPracticesCatalog","severityGateRules","schedulerStateRules"]) as $STRUCTKEYS |

# The values KDL publishes at positions that are not identifiers: every string of an
# enumeration of kdl-report.schema.json, plus the values it passes through from the
# cluster at a free-string key (backend, locationType, an action state). A profile
# called S3, Azure, NFS, error or OK is legitimate; the enumeration at its own key
# (backend: "S3", statusLevel: "error") is not a leak, and a constant text of KDL
# ("colour: error, warn, info or ok") is not rewritten for such a name. Kept by hand:
# kdl-anonymize-test.sh fails when the schema has an enumeration this list lacks.
# ENUMV-BEGIN
set([
    "A", "absent", "actionName", "active", "AKS", "all-namespaces", "appScoped",
    "attempts-evicted", "AWS KMS", "Azure", "Azure Key Vault", "B", "BackupAction",
    "Basic Auth", "blocked", "BLOCKED_DR_OWNERSHIP", "both", "Bound", "byLabel", "byRef",
    "byRef+byLabel", "C", "Cancelled", "catchall", "cksum", "clock-skew", "cluster",
    "cluster-wide", "ClusterIP", "ClusterRestorePoint", "COMPLETE", "Complete", "CONFIGURED",
    "CONFIGURED_INCOMPLETE", "CONFIGURED_NOT_HEALTHY", "count-zero", "crit", "csi",
    "csidriver-api", "D", "deleted", "DISABLED", "DISABLED_BY_CONFIG", "dr-ownership-block",
    "DRIFT", "dropped", "EKS", "ENABLED", "enabled", "ENTERPRISE", "ERROR", "error",
    "EXCEEDED", "EXCEEDS_PAID", "EXPIRED", "expiring", "export", "ExportAction",
    "External Gateway", "F", "Failed", "FAILING", "Failing", "FAILING_INACTIVE",
    "FAILING_STALE", "FileStore", "GAPS_DETECTED", "GCS", "GKE", "Harvester",
    "HashiCorp Vault", "Healthy", "helm", "helm-cli", "helm-release",
    "helm-release+known-name", "helm-secret", "IDLE", "import", "IN_USE", "index-garbage",
    "info", "infrastructure", "Ingress", "inTree", "k10-only", "K3s", "known-name",
    "Kubernetes", "KubeVirt", "label", "LDAP", "live", "location", "maintenance",
    "maintenance-feature-off", "maintenance-off", "matchExpressions", "matchLabels",
    "matchLabels+matchExpressions", "matchNames", "matchNames+matchExpressions",
    "matchNames+matchLabels", "matchNames+matchLabels+matchExpressions", "mostly-garbage",
    "N/A", "name-heuristic", "namespace", "namespace-deleted", "namespace-recreated",
    "namespace-scoped", "namespaces", "never-processed", "never-written", "NEVER_RAN", "NFS",
    "no-longer-exports", "no-restore-points", "no-retainer", "NO_PAID_LICENSE", "None", "none",
    "NOT_ASSESSED", "NOT_CONFIGURED", "NOT_ENABLED", "NOT_FOUND", "NOT_USED", "ObjectStore",
    "OIDC", "OK", "ok", "OpenShift", "OpenShift OAuth", "OpenShift Virtualization", "openssl",
    "other", "OVERDUE", "parked", "PARTIAL", "paused", "Pending", "per-namespace",
    "policy-deleted", "policy-stopped-exporting", "PRESENT", "primary", "principle",
    "probe_refused", "procedure", "profile-deleted", "profile-unreachable", "projects",
    "pure-garbage", "quiet", "Rancher/RKE", "random", "read-only", "READ_ONLY", "Ready",
    "recreated", "reports", "RestoreAction", "RestorePoint", "RestorePointContent", "retained",
    "retained-uncounted", "Route", "Running", "running", "S3", "scan", "scans-only",
    "scheduled", "schema_absent", "schema_confirmed", "secondary", "sha256sum", "shasum",
    "Skipped", "skipped", "SMB", "STALE", "STARTER", "state", "Success", "supplied",
    "SUSE Virtualization (Harvester)", "tasks", "Token", "TRIAL", "Unbound", "undated",
    "Undetermined", "undetermined", "Unhealthy", "UNKNOWN", "unknown", "UNPARSEABLE",
    "unrecognised", "unverified", "upgrade", "VALID", "value-dependent", "VBR", "Veeam",
    "VeeamVault", "VeeamVaultAWS", "VeeamVaultAzure", "virtualMachine", "vm", "vm+namespace",
    "WARN", "warn", "written"
]) as $ENUMV |
# ENUMV-END

# Words KDL itself writes in its fixed texts and enumerations. In free text, a
# customer name equal to one of them is replaced only where it is used as a name
# (inside a dashed token, quoted, around a "/", or after namespace/policy/profile/...), never as a bare
# word ("monitoring is not configured"). The keys of the report are added at run
# time. Not used at identifier positions: there the value IS the identifier.
(set(["all","none","null","true","false","N/A","n/a","unknown","namespace","namespaces",
     "cluster","backup","backups","export","exports","import","imports","restore",
     "snapshot","snapshots","local","enabled","disabled","paused","active","system",
     "default","policy","policies","profile","profiles","status","state","name","items",
     "primary","secondary","live","deleted","csi","volumedata","monitoring",
     "authentication","encryption","logging","storage","repository","repositories",
     "retention","schedule","license","immutable","catalog","kanister","blueprint",
     "blueprints","restorepoint","restorepoints","action","actions","error","errors",
     "warning","healthy","unhealthy","ready","failed","success","completed","running",
     "pending","stale","orphaned","residual","expired","expiring","bound","unbound",
     "manual","protected","unprotected","scheduler","maintenance","disaster","recovery",
     "frontend","gateway","server","manager","auth","jobs","executor","metering",
     "Route","Ingress","LoadBalancer","NodePort","ClusterIP","HOST","UUID","IP"]) + $ENUMV) as $VOC |

# Built-in Kubernetes / OpenShift cluster roles: never customer names.
set(["cluster-admin","admin","edit","view","basic-user","cluster-reader","cluster-status",
     "self-provisioner","registry-admin","registry-editor","registry-viewer",
     "system:authenticated","system:unauthenticated"]) as $K8SROLES |

# Words that, before a name in free text, mark it as the name of an object.
set(["namespace","namespaces","ns","policy","policies","profile","profiles",
     "application","applications","app","apps","repository","repositories",
     "repo","cluster","vm","bucket","storageclass"]) as $KINDW |

# Public cloud regions, an explicit closed list (AWS, Azure, GCP). Any other value
# at a region key is a customer's (a custom S3 region, "acme-prod-1"): a pattern
# such as word-word-N would keep it, and the shape of a name proves nothing.
set(["us-east-1","us-east-2","us-west-1","us-west-2","af-south-1","ap-east-1","ap-south-1",
     "ap-south-2","ap-southeast-1","ap-southeast-2","ap-southeast-3","ap-southeast-4",
     "ap-southeast-5","ap-northeast-1","ap-northeast-2","ap-northeast-3","ca-central-1",
     "ca-west-1","eu-central-1","eu-central-2","eu-west-1","eu-west-2","eu-west-3",
     "eu-south-1","eu-south-2","eu-north-1","il-central-1","me-south-1","me-central-1",
     "sa-east-1","mx-central-1","us-gov-east-1","us-gov-west-1","cn-north-1","cn-northwest-1",
     "eastus","eastus2","westus","westus2","westus3","centralus","southcentralus",
     "northcentralus","westcentralus","canadacentral","canadaeast","brazilsouth",
     "northeurope","westeurope","uksouth","ukwest","francecentral","francesouth",
     "germanywestcentral","germanynorth","switzerlandnorth","switzerlandwest",
     "swedencentral","norwayeast","norwaywest","polandcentral","italynorth","spaincentral",
     "eastasia","southeastasia","japaneast","japanwest","koreacentral","koreasouth",
     "australiaeast","australiasoutheast","australiacentral","centralindia","southindia",
     "westindia","uaenorth","uaecentral","southafricanorth","southafricawest","qatarcentral",
     "israelcentral","mexicocentral","newzealandnorth",
     "us-central1","us-east1","us-east4","us-east5","us-south1","us-west1","us-west2",
     "us-west3","us-west4","northamerica-northeast1","northamerica-northeast2",
     "southamerica-east1","southamerica-west1","europe-central2","europe-north1",
     "europe-southwest1","europe-west1","europe-west2","europe-west3","europe-west4",
     "europe-west6","europe-west8","europe-west9","europe-west10","europe-west12",
     "asia-east1","asia-east2","asia-northeast1","asia-northeast2","asia-northeast3",
     "asia-south1","asia-south2","asia-southeast1","asia-southeast2","australia-southeast1",
     "australia-southeast2","me-central2","me-west1","africa-south1","auto"]) as $PUBREGION |

# A dotted lowercase token of three labels or more is taken for a host name in a
# sentence even under an unknown top-level domain (kopia.internal.acme), unless it
# starts like a field path of the report (spec.retention.daily) or ends like a file
# name (kdl-report.schema.json).
set(["spec","status","metadata","data","items","labels","annotations","policy","policies",
     "profile","profiles","report","kind","k10","kasten","namespace","namespaces","summary",
     "actions","retention","selector","exports","backup","export","bestpractices"]) as $PATHROOT |
set(["json","yaml","yml","html","htm","txt","sh","md","jq","conf","cfg","log","csv","xml",
     "go","py","js","css","toml","ini","lock","tar","gz","zip"]) as $FILEEXT |

# Maps whose KEYS are label keys chosen by the customer.
set(["labels","matchLabels","vmLabels","annotations","nodeSelector"]) as $LABMAPS |

# When one value is met in several roles, the first role of this list wins.
["ns","policy","profile","repo","vm","vmref","pvc","pv","secret","cm","user","group",
 "sa","role","rbinding","blueprint","kbinding","transformset","preset","sc","vsc",
 "cluster","customer","license","target","bucket","region","vbrrepo","node","owner",
 "release","action","rp","obj","hosty","host","domain","email","ip","ip6","uuid","acct",
 "label","lval"] as $PRIO |

def isstr: type == "string";

# Role of the value stored under key $k: "id" (the string IS an identifier of the
# customer), "keep" (read by the report logic: never touched), "plain" (anything
# else: an enumeration, a status, a code, a sentence). $prole is the role of the
# container ("keep" is inherited by the whole subtree), $pk the key of the
# container, $top the top-level section. Shared by the apply pass and by the
# post-check, so that both agree on what may change.
def role_for($k; $prole; $pk; $top):
  if $prole == "keep" then "keep"
  elif ($STRUCTKEYS[$k] == true) or ($KEEPKEYS[$k] == true) then "keep"
  elif ($IDKEYS[$k] != null) or ($LISTKEYS[$k] != null) or ($k == "name") then "id"
  elif ($k == "id") and ($top == "license") then "id"
  elif ($k == "details") and ($pk == "authentication") then "id"
  elif ($k == "items") and ($pk | isstr) and ($LISTKEYS[$pk] != null) then "id"
  else "plain" end;

def lex:
  [ match("([A-Za-z0-9]+)|([^A-Za-z0-9]+)"; "g")
    | [(.captures[0].string != null), .string] ];

# Namespaces that are never customer namespaces: the standard ones, the K10
# namespace itself ($k10ns, the namespace KDL was run against), kube-* and
# openshift-* (a customer namespace created under those prefixes is kept too).
def is_std_ns($v):
  ($v == "default") or ($v == "openshift") or ($v == "kasten-io") or ($v == "kasten-io-mc")
  or (($k10ns | length) > 0 and $v == $k10ns)
  or ($v | test("^(kube|openshift)-"));
# Standard Kasten names that carry a prefix or a "-svc" suffix.
def is_std_lit($v):
  ($K10LIT[$v] == true)
  or ($v | test("^k10-kasten-operator-"))
  or ($v | test("^kasten-io-k10-"))
  or ($v | test("^kasten-[a-z]+-svc$"))
  or ($v | test("^k10-license-[a-z0-9]{5}$"));
# A K10 pod name: <deployment>-<replicaset hash>-<id> for any K10 component, or
# <daemonset>-<id> for the "-svc" ones only (catalog-prod1 is not a pod).
def is_pod_k10($v):
  ([$v | capture("^(?<b>.+)-[a-z0-9]{6,10}-[a-z0-9]{5}$")] | .[0].b) as $b1
  | ([$v | capture("^(?<b>.+)-[a-z0-9]{5}$")] | .[0].b) as $b2
  | (($b1 != null) and (($K10LIT[$b1] == true) or ($K10COMP[$b1] == true)))
    or (($b2 != null) and ($K10LIT[$b2] == true));
# What the sentence scanner copies whole, so that a name inside it is never
# rewritten (openshift-monitoring): no class is known there.
def is_std($v): is_std_ns($v) or is_std_lit($v) or is_pod_k10($v);
# A name met in the K10 pods section: the component words count too.
def is_std_k10obj($v): is_std($v) or ($K10COMP[$v] == true);
# Is $v, read as a name of class $c, a standard name? The class decides: a
# customer's profile, PVC, bucket or policy is never standard because it looks
# like one. $k10: the name sits in the K10 pods section.
def std_for($c; $v; $k10):
  if $v == "default" then true
  elif $k10 then is_std_k10obj($v)
  elif $c == "ns" then is_std_ns($v)
  elif ($c == "policy") then ($v == "k10-disaster-recovery-policy" or $v == "k10-system-reports-policy")
  elif $c == "rp" then ($v | test("^(kube-|openshift-|kasten-io-)"))
  elif ($c == "profile" or $c == "pvc" or $c == "pv" or $c == "bucket" or $c == "repo"
        or $c == "vm" or $c == "vmref" or $c == "sc" or $c == "vsc" or $c == "cluster"
        or $c == "target" or $c == "region" or $c == "vbrrepo"
        or $c == "preset" or $c == "transformset" or $c == "action"
        or $c == "node" or $c == "owner" or $c == "release" or $c == "blueprint"
        or $c == "label" or $c == "lval") then false
  else is_std_lit($v) end;
def is_junk($v):
  ($v | length) < 2 or ($v | length) > 253 or ($v | test("^[0-9.:_-]*$"))
  or ($SENT[$v] == true) or ($v | test("[[:cntrl:]]"));
def infra_key($k):
  ($k | test("(^|[.])(kubernetes|k8s|openshift|kasten|coreos|cncf|istio|knative|tekton|operatorframework)[.](io|com)(/|$)"))
  or ($k | test("^olm[.]"));
def generic_key($k):
  $k | test("^(name|app|component|release|version|tier|managed-by|part-of|instance)$");
def std_dom($h):
  ($h | ascii_downcase) as $x
  | ([ $STDDOM | keys[] | . as $d | select($x == $d or ($x | endswith("." + $d))) ] | length) > 0;
def isip($h):
  ($h | test("^([0-9]{1,3}[.]){3}[0-9]{1,3}$"))
  and ([$h | split(".")[] | tonumber] | all(. <= 255))
  and ($h != "0.0.0.0") and ($h | test("^127[.]") | not);

# An IPv6 literal, bare or without its brackets: hex groups of at most four digits,
# "::" at most once, or exactly eight groups. A time (10:20:30) or a MAC address
# (aa:bb:cc:dd:ee:ff) has neither and is not one. ::1 stays (loopback).
def isip6($h):
  ($h | test("^[0-9A-Fa-f:]{2,45}$"))
  and ($h | test(":::") | not)
  and ([$h | match("::"; "g")] | length) <= 1
  and ($h | split(":") | map(length <= 4) | all)
  and ($h != "::") and ($h != "::1")
  and (if ($h | test("::")) then (($h | split(":") | map(select(length > 0)) | length) <= 7)
       else (($h | split(":") | length) == 8) end);
def IP6_RE: "(?<![0-9A-Za-z:])[0-9A-Fa-f:]{2,45}(?![0-9A-Za-z:])";

# Replace every regex match of a string; f gets the match object.
def rewrite($re; f):
  . as $s
  | [match($re; "g")] as $ms
  | if ($ms | length) == 0 then $s
    else (reduce $ms[] as $m ({out: "", pos: 0};
            .out += ($s[.pos:$m.offset] + ($m | f)) | .pos = ($m.offset + $m.length))
          | .out + $s[.pos:])
    end;

# URLs, shared by the collect and apply passes.
def URL_RE: "[A-Za-z][A-Za-z0-9+.-]*://(\\[[0-9A-Fa-f:.]+\\])?[^\\s\"'<>(){},;|\\[\\]]*";
def url_parts:
  . as $u
  | ($u | index("://")) as $i
  | ($u[0:$i]) as $scheme
  | ($u[($i + 3):]) as $rest
  | ($rest | sub("[/?#].*$"; "") | sub("^.*@"; "")) as $hp
  | ($hp | sub(":[0-9]+$"; "") | sub("^\\["; "") | sub("\\]$"; "")) as $host
  | ([$hp | capture(":(?<p>[0-9]+)$")] | .[0].p) as $port
  | {scheme: $scheme, host: $host, port: $port};
def url_keep($p):
  ($p.host | length) == 0 or $p.host == "HOST" or $p.host == "host" or ($p.host | test("^[<]"))
  or std_dom($p.host);

# Host part of a value read at a host-bearing key (URL, host, host:port, IP).
def host_of:
  if index("://") != null then url_parts.host
  elif startswith("[") then (sub("^\\["; "") | sub("\\].*$"; ""))
  elif isip6(.) then .
  else sub("[/?#].*$"; "") | sub(":[0-9]+$"; "") end;
KDL_ANON_LIB_EOF
  cat > "$1/collect.jq" <<'KDL_ANON_COLLECT_EOF'
# KDL --anonymize, pass 1: list the identifiers found in the final report.
# Input: the report. Output: [{c: class, o: original, s: scan}] (sorted).
# s=false entries (label keys / label values) are replaced as whole keys or
# values, never searched for inside prose.
. as $R
| { "policies":"policy","policyAnalysis":"policy","policyRunStats":"policy",
    "importPolicies":"policy","policiesWithoutExport":"policy",
    "retentionAnalysis":"policy","profiles":"profile","profileValidation":"profile",
    "ransomwareReadiness":"profile","storageRepositories":"repo",
    "policyPresets":"preset","transformSets":"transformset","k10InfraVolumes":"pvc",
    "storageClasses":"sc","volumeSnapshotClasses":"vsc","virtualization":"vm",
    "coverage":"ns","namespaceProtectionStatus":"ns","restorePointsByNamespace":"ns",
    "failedActionsTop5":"action","stuckActions":"action","residualSnapshots":"rp",
    "orphanedRestorePoints":"rp","health":"action" } as $SEC

| def prio($c): ($PRIO | index($c)) // 999;
  def mk($c; $o; $s): {c: $c, o: $o, s: $s};
  # kobj, ksa, kpvc: the same classes, read in K10's own sections (component
  # words are standard there).
  def emit($c; $v):
    (if $c == "kobj" then "obj" elif $c == "ksa" then "sa" elif $c == "kpvc" then "pvc" else $c end) as $cc
    | if ($v | isstr) and (is_junk($v) | not)
         and (std_for($cc; $v; ($c == "kobj" or $c == "ksa" or $c == "kpvc")) | not)
      then mk($cc; $v; true) else empty end;
  # A namespace value may be a glob such as "prod-*": the literal parts are the
  # identifier, the wildcard is kept by the replacement pass.
  def emit_ns($v):
    if ($v | isstr | not) then empty
    elif ($v | index("*")) != null then
      ($v | split("*")[] | . as $lit
       | ($lit | sub("[-_.]+$"; "") | sub("^[-_.]+"; "")) as $st
       | select((is_std_ns($lit) | not) and (is_std_ns($st) | not))
       | emit("ns"; $st))
    else emit("ns"; $v) end;
  def emit_host($v):
    if ($v | isstr | not) or ($SENT[$v] == true) then empty else
      ($v | host_of) as $h
      | if ($h | length) < 2 or ($h | test("^[<]")) or ($SENT[$h] == true)
           or (($h | test("^[A-Za-z0-9._-]+$") | not) and (isip6($h) | not)) then empty
        elif isip6($h) then mk("ip6"; $h; true)
        elif isip($h) then mk("ip"; $h; true)
        elif std_dom($h) then empty
        else mk("host"; $h; true) end
    end;
  def emit_vmref($v):
    if ($v | isstr | not) then empty else
      ($v | split("/")) as $a
      | if ($a | length) >= 2 then emit("ns"; $a[0]), emit("vm"; ($a[1:] | join("/")))
        else emit("vm"; $v) end
    end;
  # roleRef: "ClusterRole/name" or "Role/name"
  def emit_roleref($v):
    if ($v | isstr | not) then empty else
      ($v | split("/")) as $a
      | ((if ($a | length) >= 2 then ($a[1:] | join("/")) else $v end)) as $r
      | if ($K8SROLES[$r] == true) or ($r | test("^system:")) then empty else emit("role"; $r) end
    end;
  def by_class($c; $v):
    if $c == "ns" then emit_ns($v)
    elif $c == "roleref" then emit_roleref($v)
    elif $c == "hosty" then emit_host($v)
    elif $c == "vmref" then emit_vmref($v)
    elif $c == "region" then (if ($v | isstr) and ($PUBREGION[$v] != true) then emit("region"; $v) else empty end)
    else emit($c; $v) end;
  def nameclass($p):
    ($R | getpath($p[0:-1])) as $o
    | ($o | if type == "object" then (.kind // null) else null end) as $kind
    | if $kind == "User" then "user"
      elif $kind == "Group" then "group"
      elif $kind == "ServiceAccount" then
        (if ($o.namespace | isstr) and is_std_ns($o.namespace) then "ksa" else "sa" end)
      elif $p[0] == "k10Rbac" then
        (if ($p[1] == "clusterRoleBindings" or $p[1] == "roleBindings") then "rbinding" else "role" end)
      elif $p[0] == "kanister" then (if $p[1] == "blueprints" then "blueprint" else "kbinding" end)
      elif $p[0] == "k10Resources" then "kobj"
      elif $p[0] == "k10InfraVolumes" then "kpvc"
      elif ($p[0] | isstr) and ($SEC[$p[0]] != null) then $SEC[$p[0]]
      else "obj" end;
  def label_entry($k; $v):
    (if (infra_key($k) or generic_key($k)) then empty else mk("label"; $k; false) end),
    (if ($v | isstr | not) then empty
     elif ($k == "kubernetes.io/metadata.name" or $k == "k10.kasten.io/appName"
           or $k == "k10.kasten.io/appNamespace" or $k == "k10.kasten.io/policyNamespace")
       then emit("ns"; $v)
     elif $k == "k10.kasten.io/policyName" then emit("policy"; $v)
     elif $k == "k10.kasten.io/exportProfile" then emit("profile"; $v)
     elif $k == "k10.kasten.io/runActionName" then emit("action"; $v)
     elif infra_key($k) then empty
     elif is_junk($v) or is_std_ns($v) or is_std_lit($v) then empty
     else mk("lval"; $v; false) end);

  # ---- identifiers named by their key or by their place in the report ---------
  def key_seeds:
    ($R | paths) as $p
    | ($R | getpath($p)) as $v
    | ($p[-1]) as $k
    | ($p | if length >= 2 then .[-2] else null end) as $pk
    | ([$p[] | select(isstr)]) as $ks
    | ($ks | last) as $nk
    | ($ks | if length >= 2 then .[-2] else null end) as $nk2
    | if ($v | isstr | not) then empty
      elif ($ks | any($STRUCTKEYS[.] == true)) then empty
      elif ($k | isstr) then
        if ($pk | isstr) and ($LABMAPS[$pk] == true) then label_entry($k; $v)
        elif $KEEPKEYS[$k] == true then empty
        elif $IDKEYS[$k] != null then by_class($IDKEYS[$k]; $v)
        elif $k == "name" then by_class(nameclass($p); $v)
        elif $k == "id" and $p[0] == "license" then emit("license"; $v)
        elif $k == "details" and $pk == "authentication" then by_class("hosty"; $v)
        else empty end
      else
        if $nk == "values" then
          ($R | getpath($p[0:-2] + ["key"])) as $sk
          | if ($sk | isstr) and $sk == "k10.kasten.io/appNamespace" then emit_ns($v)
            elif ($sk | isstr) and (infra_key($sk) or generic_key($sk)) then empty
            elif is_junk($v) or is_std_ns($v) or is_std_lit($v) then empty
            else mk("lval"; $v; false) end
        elif $KEEPKEYS[$nk] == true then empty
        elif $LISTKEYS[$nk] != null then by_class($LISTKEYS[$nk]; $v)
        elif $nk == "items" and $LISTKEYS[$nk2] != null then by_class($LISTKEYS[$nk2]; $v)
        else empty end
      end;

  # ---- identifiers recognised by their shape, in any string --------------------
  def pat_seeds:
    . as $s
    | if ($s | length) < 5 then empty else
        ( match(URL_RE; "g") | .string | url_parts as $p
          | select(url_keep($p) | not) | $p.host
          | if isip6(.) then mk("ip6"; .; true) elif isip(.) then mk("ip"; .; true) else mk("host"; .; true) end ),
        ( match(IP6_RE; "g") | .string | select(isip6(.)) | mk("ip6"; .; true) ),
        ( match("arn:[A-Za-z0-9-]+:[A-Za-z0-9-]*:[A-Za-z0-9-]*:([0-9]{12})(?![0-9])"; "g")
          | .captures[0].string | mk("acct"; .; true) ),
        ( match("[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+([.][A-Za-z0-9-]+)+"; "g") | .string
          | mk("email"; .; true) ),
        ( match("(?<![0-9A-Za-z.])([0-9]{1,3}[.]){3}[0-9]{1,3}(?![0-9A-Za-z]|[.][0-9A-Za-z])"; "g")
          | .string | select(isip(.)) | mk("ip"; .; true) ),
        ( match("(?<![0-9A-Za-z])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(?![0-9A-Za-z])"; "g")
          | .string | mk("uuid"; .; true) )
      end;
  # $c3: the string is a value (a sentence), where an unknown-TLD FQDN can be
  # recognised; object keys (label keys such as olm.operatorgroup.uid) never are.
  def tok_seeds($DOM; $KEEPVAL; $c3):
    if (test("[A-Za-z0-9][.][A-Za-z0-9]") | not) then empty else
      . as $str
      | ( match("[A-Za-z0-9_*.-]+"; "g") as $m | $m.string
        | sub("^[*.]+"; "") | sub("[.-]+$"; "")
        | select(index(".") != null)
        | . as $t | ($t | split(".")) as $L
        | select(($L | length) >= 2 and ($L | all(test("^[A-Za-z0-9_-]+$"))))
        | select(std_dom($t) | not)
        | select($KEEPVAL[$t] != true)
        | select(isip($t) | not)
        | select(([range(0; ($L | length) - 1) | ($L[.:] | join("."))]
                  | map(select($DOM[.] == true)) | length) > 0
                 or ($TLD[($L | last | ascii_downcase)] == true)
                 or ($c3 and ($L | length) >= 3
                     and ($str[($m.offset + $m.length):($m.offset + $m.length + 1)] != "/")
                     and ($L | all(test("^[a-z][a-z0-9-]*$")))
                     and ($L | last | test("^[a-z]{2,24}$"))
                     and ($PATHROOT[$L[0]] != true) and ($FILEEXT[($L | last)] != true)))
        | mk("host"; $t; true) )
    end;

  # Strings to scan, with the keys: a leaf under a read-by-the-logic key is skipped.
  [ $R | paths(isstr) | select(any(.[]; isstr and ($STRUCTKEYS[.] == true)) | not) ] as $SP
  | [ $SP[] | . as $p
      | ([$p[] | select(isstr)] | last) as $nk
      | select(($KEEPKEYS[$nk] != true))
      | ($R | getpath($p)) ] as $STRS
  | (set([ $SP[] | . as $p
           | ([$p[] | select(isstr)] | last) as $nk
           | select($KEEPKEYS[$nk] == true) | ($R | getpath($p)) ])) as $KEEPVAL
  | [ $R | paths | select(.[-1] | isstr)
      | select(any(.[]; isstr and ($STRUCTKEYS[.] == true)) | not) | .[-1] ] | unique as $KEYS
  | [ key_seeds ] as $S1
  | [ ($STRS[] , $KEYS[]) | pat_seeds ] as $S2
  | ( $S1 + $S2 | map(select(.c == "host") | .o) | unique ) as $HOSTS
  | ( [ $HOSTS[] | split(".") as $L
        | range(1; ($L | length) - 1) as $i | ($L[$i:] | join("."))
        | select(std_dom(.) | not) ] | unique ) as $DOMS
  | (set($DOMS)) as $DOM
  | [ $DOMS[] | mk("domain"; .; true) ] as $S3
  | ([ $STRS[] | tok_seeds($DOM; $KEEPVAL; true) ] + [ $KEYS[] | tok_seeds($DOM; $KEEPVAL; false) ]) as $S4
  | ($S1 + $S2 + $S3 + $S4) as $ALL
  | ( [ $ALL[] | select(.s) ] | group_by(.o) | map(min_by(prio(.c))) ) as $A
  | (set([ $A[] | .o ])) as $AS
  | ( [ $ALL[] | select(.s | not) ] | group_by([.c, .o]) | map(.[0])
      | map(select(.c == "label" or ($AS[.o] != true))) ) as $B
  | ($A + $B) | map(select(.o | test("[[:cntrl:]]") | not)) | sort_by([.c, .o])
KDL_ANON_COLLECT_EOF
  cat > "$1/assign.jq" <<'KDL_ANON_ASSIGN_EOF'
# KDL --anonymize, pass 2: give every identifier its pseudonym.
# Input: none (jq -n). Args: --slurpfile ids FILE (output of pass 1),
# --rawfile hashes FILE (one line per identifier, same order: "x<hex>" from a
# SHA-256 tool or "d<decimal>" from cksum; empty when no salt was supplied),
# --arg salted true|false, --arg salt S.
# Output: {ids, labk, labv, counts}: original -> pseudonym, never put in the report.
($ids[0]) as $I
| ($salted == "true") as $SAL
| ($hashes | split("\n")) as $HL
| def oh($s): reduce ($s | explode[]) as $c (5381; (. * 33 + $c) % 2147483629);
  def hexval:
    explode | reduce .[] as $c (0;
      . * 16 + (if $c >= 97 then $c - 87 elif $c >= 65 then $c - 55 else $c - 48 end));
  def zeros($n): if $n > 0 then ([range($n) | "0"] | join("")) else "" end;
  def pad($n; $w): ($n | tostring) as $s | zeros($w - ($s | length)) + $s;
  def hx($v; $k):
    def dig: if . < 10 then ([48 + .] | implode) else ([87 + .] | implode) end;
    if $k == 0 then "" else hx(($v / 16 | floor); $k - 1) + (($v % 16) | dig) end;
  def hex12($n): hx($n; 12);
  def hex4($n): hx($n; 4);
  def space($c):
    if $c == "ip" then 16777214 elif $c == "uuid" then 17592186044416
    elif $c == "ip6" then 4294967295 else 999999 end;
  # first n of an entry from its hash line
  def n0($h; $c):
    ($h[0:1]) as $t
    | (if $t == "x" then ($h[1:12] | hexval) else (($h[1:] | tonumber? // 0) * 1031 + 7) end) as $v
    | ($v % space($c)) + 1;
  def fmt($c; $n; $w):
    if $c == "ip" then
      "10.\(($n / 65536 | floor) % 256).\(($n / 256 | floor) % 256).\($n % 256)"
    elif $c == "uuid" then "00000000-0000-4000-8000-" + hex12($n)
    elif $c == "ip6" then "2001:db8::" + hex4(($n / 65536 | floor)) + ":" + hex4($n % 65536)
    elif $c == "host" then "host-" + pad($n; $w) + ".example.invalid"
    elif $c == "domain" then "domain-" + pad($n; $w) + ".example.invalid"
    elif $c == "email" then "mail-" + pad($n; $w) + "@example.invalid"
    else $c + "-" + pad($n; $w) end;
  ( [ range(0; ($I | length)) as $i | $I[$i] + {h: ($HL[$i] // "")} ] ) as $E
  | (if $SAL then
       reduce ($E | sort_by([.h, .o])[]) as $e ({used: {}, out: []};
         ($e.c) as $c
         | ({n: n0($e.h; $c), used: .used}
            | until(.used["\($c):\(.n)"] | not; .n = ((.n % space($c)) + 1))) as $r
         | .used = ($r.used + {"\($c):\($r.n)": true})
         | .out += [{c: $c, o: $e.o, s: $e.s, p: fmt($c; $r.n; 6)}])
       | .out
     else
       reduce ($E | sort_by([oh($salt + "\n" + .o), .o])[]) as $e ({cnt: {}, out: []};
         ($e.c) as $c
         | ((.cnt[$c] // 0) + 1) as $n
         | .cnt[$c] = $n
         | .out += [{c: $c, o: $e.o, s: $e.s, p: fmt($c; $n; 4)}])
       | .out
     end) as $OUT
  | { ids: (reduce ($OUT[] | select(.s)) as $e ({}; .[$e.o] = $e.p)),
      shape: (reduce ($OUT[] | select(.s and (.c == "host" or .c == "domain" or .c == "email"
                                              or .c == "ip" or .c == "ip6" or .c == "uuid"
                                              or .c == "acct"))) as $e ({}; .[$e.o] = $e.p)),
      labk: (reduce ($OUT[] | select(.c == "label")) as $e ({}; .[$e.o] = $e.p)),
      labv: (reduce ($OUT[] | select(.c == "lval")) as $e ({}; .[$e.o] = $e.p)),
      counts: ($OUT | group_by(.c) | map({key: .[0].c, value: length}) | from_entries) }
KDL_ANON_ASSIGN_EOF
  cat > "$1/scan.jq" <<'KDL_ANON_SCAN_EOF'
# KDL --anonymize: the replacement machinery, shared by pass 3 (rewrite) and the
# post-check (which re-applies it to the anonymized report and must find nothing
# left to replace). Input: the RAW report. Args: --slurpfile map FILE (output of
# pass 2). Defines xs, xprose, xshape, xk, labv, xf; leaves the pipeline open.
($map[0]) as $M
| ($M.ids) as $IDS
| ($M.shape) as $SH
| ($M.labk) as $LABK
| ($M.labv) as $LABV
# Words of the report itself (its field names, label maps excluded): see $VOC.
| (set([ paths | select(.[-1] | isstr)
         | select(any(.[:-1][]; isstr and ($LABMAPS[.] == true)) | not) | .[-1] ])) as $RK
# First run of each identifier -> the run counts it can span (longest first), so
# that most positions of a string cost one lookup.
| def bfirst($T):
    reduce ($T | keys[]) as $o ({};
      ($o | lex) as $L
      | ($L | length) as $n
      | if $L[0][0] and $L[$n - 1][0] then .[$L[0][1]] += [$n] else . end)
    | map_values(unique | reverse);
  bfirst($IDS) as $BYFIRST
| bfirst($SH) as $BFSH
# Identifiers that begin or end with a character that is not a letter or a digit
# ("Acme Inc.", "Acme (Prod)", "+ops"): the run scanner indexes an identifier by
# its first run and requires it to start and end on one, so these are replaced
# first, by literal match, longest first. The side that is a letter or a digit
# must sit on a word boundary.
| ( [ $IDS | keys[] | . as $o | ($o | lex) as $L
      | select(($L | length) > 0 and (($L[0][0] | not) or ($L[($L | length) - 1][0] | not))) | $o ]
    | sort_by(-length) ) as $EDGE

# Replace identifiers inside a string with the table $T (original -> pseudonym,
# $BF = bfirst($T)): leftmost-longest match over whole runs of letters and digits.
# A short single-word identifier (4 characters or fewer, e.g. "app" or "test")
# matches only when it stands alone: a name that continues through "-", "_" or "."
# (kdrill-app-x, app.example) is a different token. With $vc, an identifier that
# is also a word of KDL's own texts ($VOC, the field names) is replaced only where
# it is used as a name (inside a dashed token, quoted, next to a "/", after namespace/policy/profile/...).
| def idscan($T; $BF; $vc):
    . as $s
    | if ($s | test("[A-Za-z0-9]") | not) then $s else
        (lex) as $L
        | ($L | length) as $n
        | def jb($i): ($i >= 2) and ($L[$i - 1][1] | test("^[-_.]$"));
          def ja($j): ($j + 1 < $n) and ($L[$j][1] | test("^[-_.]$"));
          # Last run of the name-like token that starts at run $j (runs joined by a
          # single "-", "_" or "."); a standard name is copied whole so that an
          # identifier inside it (openshift-monitoring) is never rewritten.
          def tend($j):
            if ($j + 2 < $n) and ($L[$j + 1][1] | test("^[-_.]$")) then tend($j + 2) else $j end;
          def tstart($j):
            if ($j >= 2) and ($L[$j - 1][1] | test("^[-_.]$")) and $L[$j - 2][0] then tstart($j - 2) else $j end;
          # A dotted path of the report's own field names (status.details.modifiedTime,
          # protection.status) is KDL's text, not a use of a name: a customer called
          # "status" does not rename the field.
          def fpath($i; $k):
            ([range(tstart($i); tend($i + $k - 1) + 1) | $L[.]]) as $rs
            | (($rs | length) > 1)
              and ($rs | map(select(.[0] | not) | .[1]) | all(. == "."))
              and ($rs | map(select(.[0]) | .[1]) | all(($RK[.] == true) or ($VOC[.] == true)));
          def vname($i; $k):
            ((jb($i) or ja($i + $k)) and (fpath($i; $k) | not))
            or (($i >= 1) and ($L[$i - 1][0] | not) and ($L[$i - 1][1] | test("[\"'`/]$")))
            or ((($i + $k) < $n) and ($L[$i + $k][0] | not) and ($L[$i + $k][1] | test("^[\"'`/]")))
            or (($i >= 2) and ($L[$i - 1][1] == " ") and $L[$i - 2][0]
                and ($KINDW[($L[$i - 2][1] | ascii_downcase)] == true));
          def vok($i; $k; $t):
            if $vc and (($VOC[$t] == true) or ($RK[$t] == true)) then vname($i; $k) else true end;
          def go($i; $acc):
            if $i >= $n then $acc
            elif ($L[$i][0] | not) then go($i + 1; $acc + $L[$i][1])
            elif ((jb($i) | not)
                  and (tend($i) as $te | ($te > $i)
                       and (($L[$i:($te + 1)] | map(.[1]) | join("")) as $tok
                            | ($T[$tok] == null) and is_std($tok)))) then
              (tend($i)) as $te
              | go($te + 1; $acc + ($L[$i:($te + 1)] | map(.[1]) | join("")))
            else
              ( first( ($BF[$L[$i][1]] // [])[] | select($i + . <= $n)
                       | . as $k
                       | ($L[$i:($i + $k)] | map(.[1]) | join("")) as $t
                       | select($T[$t] != null)
                       | select(($k > 1) or (($t | length) > 4)
                                or ((jb($i) | not) and (ja($i + 1) | not)))
                       | select(vok($i; $k; $t))
                       | {k: $k, t: $t} ) // null ) as $m
              | if $m == null then go($i + 1; $acc + $L[$i][1])
                else go($i + $m.k; $acc + $T[$m.t]) end
            end;
          go(0; "")
      end;
  def url_sub:
    rewrite(URL_RE;
      .string as $u
      | ($u | url_parts) as $p
      | if url_keep($p) then $u
        elif $IDS[$p.host] == null then $u
        else $p.scheme + "://" + (if isip6($p.host) then "[" + $IDS[$p.host] + "]" else $IDS[$p.host] end)
             + (if $p.port != null then ":" + $p.port else "" end) end);
  # IPv6 literals: "::"-forms end on a separator, which the run scanner cannot
  # match, so they are replaced here
  def ip6_sub:
    rewrite(IP6_RE; .string as $a | if isip6($a) and ($IDS[$a] != null) then $IDS[$a] else $a end);
  def reesc: gsub("(?<c>[\\[\\]\\\\.^$|?*+(){}-])"; "\\" + .c);
  def edge_sub($E; $T):
    reduce $E[] as $o (.;
      if index($o) == null then .
      else ($o | explode) as $cp
           | (if ($cp[0] >= 48 and $cp[0] <= 57) or ($cp[0] >= 65 and $cp[0] <= 90) or ($cp[0] >= 97 and $cp[0] <= 122)
              then "(?<![A-Za-z0-9])" else "" end) as $pre
           | (if ($cp[-1] >= 48 and $cp[-1] <= 57) or ($cp[-1] >= 65 and $cp[-1] <= 90) or ($cp[-1] >= 97 and $cp[-1] <= 122)
              then "(?![A-Za-z0-9])" else "" end) as $post
           | rewrite($pre + ($o | reesc) + $post; $T[$o]) end);
  def sub_all($T; $BF; $vc; $E):
    if isstr then (url_sub | ip6_sub | edge_sub($E; $T) | idscan($T; $BF; $vc)) else . end;
  # identifier position: the value is the identifier (or contains it). The exact
  # value is tried first: it is the identifier whatever its first and last character.
  def xs: if isstr and ($IDS[.] != null) then $IDS[.] else sub_all($IDS; $BYFIRST; false; $EDGE) end;
  # sentence of the report: every identifier, with the vocabulary guard
  def xprose: sub_all($IDS; $BYFIRST; true; $EDGE);
  # one bare word at a non-identifier key (a status, a code): only what is
  # recognised by its SHAPE (URL, host, IP, UUID, e-mail), never a name
  def xshape: sub_all($SH; $BFSH; false; []);
  def xplain: if test("\\s") then xprose else xshape end;
  def xk: if test("[-./: ]") then idscan($IDS; $BYFIRST; false) else . end;
  def lkey($k):
    if infra_key($k) or generic_key($k) then ($k | idscan($IDS; $BYFIRST; false)) else ($LABK[$k] // $k) end;
  def labv($k; $v):
    if ($v | isstr | not) then $v
    elif is_junk($v) or is_std_ns($v) or is_std_lit($v) then $v
    elif $IDS[$v] != null then ($v | xs)
    elif infra_key($k) then ($v | xs)
    else ($LABV[$v] // $v) end;
  def xf($pk; $role; $top):
    if isstr then
      (if $role == "keep" then .
       elif $role == "id" then
         (if (($top == "k10Resources") or ($top == "k10InfraVolumes")) and is_std_k10obj(.) then . else xs end)
       else xplain end)
    elif type == "array" then map(xf($pk; $role; $top))
    elif type == "object" then
      . as $o
      | $top as $t0
      | if ($pk | isstr) and ($LABMAPS[$pk] == true) and ($role != "keep") then
          reduce ($o | keys_unsorted[]) as $k ({}; .[lkey($k)] = labv($k; $o[$k]))
        elif ($o | has("key")) and ($o | has("values"))
             and (($o.key | isstr)) and (($o.values | type) == "array") and ($role != "keep") then
          ($o.key) as $sk
          | reduce ($o | keys_unsorted[]) as $k ({};
              .[$k | xk] =
                (if $k == "key" then lkey($sk)
                 elif $k == "values" then
                   (if $sk == "k10.kasten.io/appNamespace" then ($o[$k] | map(xs))
                    else ($o[$k] | map(labv($sk; .))) end)
                 else ($o[$k] | xf($k; role_for($k; $role; $pk; $t0); ($t0 // $k))) end))
        else
          (($o.kind == "ServiceAccount") and ($o.namespace | isstr) and is_std_ns($o.namespace)) as $ksa
          | reduce ($o | keys_unsorted[]) as $k ({};
            .[(if $role == "keep" then $k else ($k | xk) end)] =
              (if $ksa and ($k == "name") and ($o[$k] | isstr) and is_std_k10obj($o[$k]) then $o[$k]
               else ($o[$k] | xf($k; role_for($k; $role; $pk; $t0); ($t0 // $k))) end))
        end
    else . end;

KDL_ANON_SCAN_EOF
  cat > "$1/apply.jq" <<'KDL_ANON_APPLY_EOF'
# KDL --anonymize, pass 3: rewrite the report with the pseudonyms.
# Input: the report. Args: --slurpfile map FILE (output of pass 2),
# --arg saltmode supplied|random, --arg hashalg NAME. Concatenated after scan.jq.
  xf(null; "plain"; null)
  | .anonymized = {
      enabled: true,
      schema: 1,
      saltMode: $saltmode,
      stable: ($saltmode == "supplied"),
      hash: $hashalg,
      saltId: (if $saltid == "" then null else $saltid end),
      pseudonymFormat: (if $saltmode == "supplied" then "class-NNNNNN" else "class-NNNN" end),
      identifiers: ($M.counts | [.[]] | add // 0),
      byClass: $M.counts,
      rules: "docs/anonymization.md",
      notAnonymized: ["standard Kubernetes, OpenShift and Kasten names",
                      "CSI provisioners and drivers", "versions, dates, numbers, statuses"]
    }
KDL_ANON_APPLY_EOF
  cat > "$1/verify.jq" <<'KDL_ANON_VERIFY_EOF'
# KDL --anonymize, post-check, concatenated after scan.jq (verify_head.jq makes the
# RAW report the input of that pipeline).
# Input: none (jq -n). Args: --slurpfile raw FILE, --slurpfile anon FILE,
# --slurpfile map FILE (output of pass 2).
# Output: one line per violation. Two kinds, both named by KEY PATH, never by value:
#  - a position that holds an enumeration, a status, a code, a number or KDL's own
#    text and that the anonymization changed;
#  - a LEAK: a collected identifier that is still in the anonymized report, found by
#    re-applying the replacement to it (anything left to replace is a name that no
#    rule of pass 3 reached, typically a key that is not in the lists of lib.jq).
($raw[0]) as $A
| ($anon[0] | del(.anonymized)) as $B
| def shaped:
    test("://|[0-9]{1,3}[.][0-9]{1,3}[.][0-9]{1,3}[.][0-9]{1,3}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-|@|[A-Za-z0-9][.][A-Za-z0-9]|[0-9A-Fa-f]{0,4}:[0-9A-Fa-f]{0,4}:|[0-9]{12}");
  def w($a; $b; $role; $pk; $top; $p):
    if ($a | type) != ($b | type) then "\($p): type changed"
    elif ($a | type) == "object" then
      if ($a | length) != ($b | length) then "\($p): keys added or removed"
      else
        ($a | keys_unsorted) as $ka
        | ($b | keys_unsorted) as $kb
        | ((($pk | isstr) and ($LABMAPS[$pk] == true)) and ($role != "keep")) as $lm
        | ((($a | has("key")) and ($a | has("values")) and (($a.key | isstr)) and ($role != "keep"))) as $sel
        | range(0; ($ka | length)) as $i
        | $ka[$i] as $x
        | $kb[$i] as $y
        | (if $x != $y and ($lm | not) and (($role == "keep") or (($x | test("[-./: ]")) | not))
           then "\($p).\($x): key rewritten" else empty end),
          (if $lm then empty
           elif $sel and ($x == "key" or $x == "values") then empty
           else w($a[$x]; $b[$y]; role_for($x; $role; $pk; $top); $x; ($top // $x); "\($p).\($x)") end)
      end
    elif ($a | type) == "array" then
      if ($a | length) != ($b | length) then "\($p): array length changed"
      else range(0; ($a | length)) as $i | w($a[$i]; $b[$i]; $role; $pk; $top; "\($p)[\($i)]") end
    elif ($a | type) == "string" then
      if $a == $b then empty
      elif $role == "id" then empty
      elif $role == "keep" then "\($p): value changed"
      elif ($a | test("\\s")) or ($a | shaped) then empty
      else "\($p): value changed" end
    elif $a == $b then empty
    else "\($p): value changed" end;
  # A bare word at a non-identifier key is an enumeration, a status or a code, never
  # a name (see docs/anonymization.md). It is a leak only when it is a collected
  # identifier that cannot be one of KDL's words: it carries a separator or a digit
  # and is neither KDL vocabulary nor a value of one of its enumerations ($ENUMV:
  # a profile called S3 next to backend "S3").
  def bare_leak($s):
    ($IDS[$s] != null) and ($VOC[$s] != true) and ($RK[$s] != true) and ($SENT[$s] != true)
    and ($ENUMV[$s] != true)
    and ($s | test("[-./:@0-9]"));
  def lk($b; $role; $pk; $top; $p):
    if $role == "keep" then empty
    elif ($b | type) == "object" then
      ((($pk | isstr) and ($LABMAPS[$pk] == true))) as $lm
      | ((($b | has("key")) and ($b | has("values")) and ($b.key | isstr)
          and (($b.values | type) == "array"))) as $sel
      | (($b.kind == "ServiceAccount") and ($b.namespace | isstr) and is_std_ns($b.namespace)) as $ksa
      | $b | to_entries[] | .key as $k | .value as $v
      | if $lm then
          (if ($LABK[$k] != null) then "\($p): a label key of the customer is left" else empty end),
          (if ($v | isstr) and (($LABV[$v] != null) or ($IDS[$v] != null))
           then "\($p).[label]: a label value of the customer is left" else empty end)
        elif $sel and ($k == "key" or $k == "values") then
          (if $k == "key" and ($LABK[$v] != null) then "\($p).key: a label key of the customer is left"
           elif $k == "values" and ($v | type) == "array"
                and ([$v[] | select(isstr and (($LABV[.] != null) or ($IDS[.] != null)))] | length) > 0
           then "\($p).values: a label value of the customer is left" else empty end)
        else
          (if ($k | test("[-./: ]")) and (($k | idscan($IDS; $BYFIRST; false)) != $k)
           then "\($p).[key]: a collected identifier is left in an object key" else empty end),
          (if $ksa and $k == "name" and ($v | isstr) and is_std_k10obj($v) then empty
           else lk($v; role_for($k; $role; $pk; $top); $k; ($top // $k); "\($p).\($k)") end)
        end
    elif ($b | type) == "array" then
      range(0; ($b | length)) as $i | lk($b[$i]; $role; $pk; $top; "\($p)[\($i)]")
    elif ($b | isstr) then
      if $role == "id" then
        (if (($top == "k10Resources") or ($top == "k10InfraVolumes")) and is_std_k10obj($b) then empty
         elif ($b | xs) != $b then "\($p): a collected identifier is left in the report" else empty end)
      elif ($b | test("\\s")) then
        (if ($b | xprose) != $b then "\($p): a collected identifier is left in the report" else empty end)
      elif (($b | xshape) != $b) or bare_leak($b) then "\($p): a collected identifier is left in the report"
      else empty end
    else empty end;
  w($A; $B; "plain"; null; null; ""), lk($B; "plain"; null; null; "")
KDL_ANON_VERIFY_EOF
  # verify_head.jq: the post-check runs the scan machinery over the RAW report, as pass 3 does
  cat > "$1/verify_head.jq" <<'KDL_ANON_VHEAD_EOF'
$raw[0] |
KDL_ANON_VHEAD_EOF
  cat "$1/lib.jq" "$1/collect.jq" > "$1/pass1.jq"
  cat "$1/lib.jq" "$1/scan.jq" "$1/apply.jq" > "$1/pass3.jq"
  cat "$1/lib.jq" "$1/verify_head.jq" "$1/scan.jq" "$1/verify.jq" > "$1/pass4.jq"
}

# Strongest hash available. sha256sum, shasum and openssl are not guaranteed on a
# minimal host; cksum (POSIX) is the last resort and is NOT dictionary-resistant.
_anon_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1; then echo sha256sum
  elif command -v shasum >/dev/null 2>&1; then echo shasum
  elif command -v openssl >/dev/null 2>&1; then echo openssl
  else echo cksum; fi
}

# stdin -> "x<hex>" (SHA-256) or "d<decimal>" (cksum)
_anon_hash() {
  case "$1" in
    sha256sum) sha256sum | cut -c1-64 | sed 's/^/x/' ;;
    shasum) shasum -a 256 | cut -c1-64 | sed 's/^/x/' ;;
    openssl) openssl dgst -sha256 | sed 's/^.*= *//' | sed 's/^/x/' ;;
    *) cksum | cut -d' ' -f1 | sed 's/^/d/' ;;
  esac
}

_anon_random() {
  _ar_s=""
  if [ -r /dev/urandom ]; then
    _ar_s=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  fi
  if [ -z "$_ar_s" ]; then
    _ar_s=$(awk 'BEGIN { srand(); for (i = 0; i < 4; i++) printf "%08x", int(rand() * 4294967296) }')$(date +%s)$$
  fi
  printf '%s' "$_ar_s"
}

# $1 = raw report, $2 = destination of the anonymized report
anonymize_report() {
  _an_dir="$TEMP_DIR/anon"
  mkdir -p "$_an_dir" || return 1
  _anon_write_programs "$_an_dir"
  jq --arg k10ns "${NAMESPACE-}" -f "$_an_dir/pass1.jq" "$1" > "$_an_dir/ids.json" || return 1
  if [ -n "$ANON_SALT" ]; then
    _an_tool=$(_anon_hash_tool)
    if [ "$_an_tool" = cksum ]; then
      warn "No SHA-256 tool (sha256sum, shasum, openssl): the salt is mixed with cksum, which does not resist a dictionary attack on the pseudonyms."
    fi
    jq -r '.[] | .o' "$_an_dir/ids.json" | while IFS= read -r _an_v; do
      printf '%s\n' "$(printf '%s\n%s' "$ANON_SALT" "$_an_v" | _anon_hash "$_an_tool")"
    done > "$_an_dir/hashes.txt"
    # A short one-way fingerprint of the salt (never the salt): lets kdl-diff tell
    # that two anonymized reports do not share their pseudonyms.
    _an_sid=$(printf '%s\nkdl-salt-id' "$ANON_SALT" | _anon_hash "$_an_tool" | cut -c2-9)
    _an_salted=true; _an_mode=supplied; _an_salt=""
  else
    _an_tool=none
    _an_sid=""
    : > "$_an_dir/hashes.txt"
    _an_salted=false; _an_mode=random; _an_salt=$(_anon_random)
  fi
  jq -n --slurpfile ids "$_an_dir/ids.json" --rawfile hashes "$_an_dir/hashes.txt" \
    --arg salted "$_an_salted" --arg salt "$_an_salt" -f "$_an_dir/assign.jq" \
    > "$_an_dir/map.json" || return 1
  jq --slurpfile map "$_an_dir/map.json" --arg saltmode "$_an_mode" --arg hashalg "$_an_tool" \
    --arg k10ns "${NAMESPACE-}" --arg saltid "$_an_sid" \
    -f "$_an_dir/pass3.jq" "$1" > "$2" || return 1
  jqe . "$2" >/dev/null 2>&1 || return 1
  # Post-check: nothing but identifier positions may differ from the raw report.
  # A violation is a defect of the anonymizer, never something to ship: no report.
  if ! jq -rn --slurpfile raw "$1" --slurpfile anon "$2" --slurpfile map "$_an_dir/map.json" --arg k10ns "${NAMESPACE-}" -f "$_an_dir/pass4.jq" \
       > "$_an_dir/violations.txt" 2>"$_an_dir/verify.err"; then
    echo "ERROR: --anonymize post-check could not run; no report written." >&2
    return 1
  fi
  if [ -s "$_an_dir/violations.txt" ]; then
    echo "ERROR: --anonymize check failed ($(wc -l < "$_an_dir/violations.txt" | tr -d ' ') position(s)): a position that is not an identifier was changed, or a collected identifier is still in the report; no report written. First ones (key paths, never values):" >&2
    head -n 5 "$_an_dir/violations.txt" >&2
    return 1
  fi
  if [ -n "$ANON_MAP" ]; then
    # original -> pseudonym: the one file that can undo the anonymization.
    # A symbolic link would send the real names wherever it points; an existing
    # file keeps its old (possibly world-readable) mode when it is only
    # truncated. So: refuse a link, replace the file, and fall back to chmod 600
    # BEFORE the first byte is written when it cannot be removed.
    if [ -L "$ANON_MAP" ]; then
      echo "ERROR: the --anonymize-map file is a symbolic link: $ANON_MAP" >&2
      return 1
    fi
    ( umask 077
      rm -f "$ANON_MAP" 2>/dev/null || chmod 600 "$ANON_MAP" || exit 1
      jq --arg w "Maps pseudonyms back to the real names. Keep it on the customer side; never send it with the report." \
        'del(.shape) | . + {warning: $w}' \
        "$_an_dir/map.json" > "$ANON_MAP" ) || return 1
  fi
  _an_count=$(jq -r '.anonymized.identifiers' "$2" 2>/dev/null || echo "?")
  echo "Anonymized report: $_an_count identifiers pseudonymized (salt: $_an_mode)." >&2
  if [ "$_an_mode" = random ]; then
    echo "No salt supplied: pseudonyms change at every run. Use --anonymize-salt or KDL_ANON_SALT to compare two anonymized reports with kdl-diff.sh." >&2
  fi
  return 0
}

##############################################################################
# OUTPUT
##############################################################################
# The report is always built as JSON first (below), then either emitted as is
# (--json) or rendered as the terminal text from that JSON. Nothing is written
# to stdout or to --output before the final emission.
##############################################################################
# VALIDATE JSON ARGUMENTS (prevent silent failures in the big jq call)
##############################################################################
_safe_arg() { printf '%s' "$1" | jq -c '.' 2>/dev/null || printf '%s' "$2"; }
PROFILES_JSON=$(_safe_arg "$PROFILES_JSON" '{"items":[]}')
POLICIES_JSON=$(_safe_arg "$POLICIES_JSON" '{"items":[]}')
# The full raw profiles/policies JSON can be large (many CRs with annotations /
# managedFields). Hand them to the main jq via --slurpfile (file-based) instead
# of --argjson on the command line: avoids E2BIG (ARG_MAX) on big clusters and
# any shell echo/quoting round-trip. (#policies-empty fix)
printf '%s' "$PROFILES_JSON" > "$TEMP_DIR/profiles_clean.json"
printf '%s' "$POLICIES_JSON" > "$TEMP_DIR/policies_clean.json"
POLICY_LAST_RUN=$(_safe_arg "$POLICY_LAST_RUN" '[]')
UNPROTECTED_NS_JSON=$(_safe_arg "$UNPROTECTED_NS_JSON" '[]')
UNPROTECTED_BREAKDOWN_JSON=$(_safe_arg "$UNPROTECTED_BREAKDOWN_JSON" '{}')
K10_RESOURCES_SUMMARY=$(_safe_arg "$K10_RESOURCES_SUMMARY" '{"pods":[]}')
K10_DEPLOYMENTS_SUMMARY=$(_safe_arg "$K10_DEPLOYMENTS_SUMMARY" '{"total":0,"deployments":[]}')
ORPHANED_RP=$(_safe_arg "$ORPHANED_RP" '[]')
RESIDUAL_SNAPSHOTS=$(_safe_arg "$RESIDUAL_SNAPSHOTS" '[]')
RESIDUAL_EXPIRY=$(_safe_arg "$RESIDUAL_EXPIRY" '{"status":"NOT_ASSESSED"}')
RESTORE_ACTIONS_RECENT=$(_safe_arg "$RESTORE_ACTIONS_RECENT" '[]')
VM_DETAILS_JSON=$(_safe_arg "$VM_DETAILS_JSON" '[]')
VM_POLICY_DETAILS_JSON=$(_safe_arg "$VM_POLICY_DETAILS_JSON" '[]')
VM_RP_CONSISTENCY=$(_safe_arg "$VM_RP_CONSISTENCY" '{"applicationConsistent":0,"crashConsistent":0,"unknown":0,"total":0}')
UNPROTECTED_VM_LIST=$(_safe_arg "${UNPROTECTED_VM_LIST:-[]}" '[]')
EXCLUDED_APPS_JSON=$(_safe_arg "$EXCLUDED_APPS_JSON" '[]')
POLICY_EXCLUSIONS_JSON=$(_safe_arg "${POLICY_EXCLUSIONS_JSON:-[]}" '[]')
# v1.9 additions
FAILED_ACTIONS_TOP5=$(_safe_arg "$FAILED_ACTIONS_TOP5" '[]')
STUCK_ACTIONS=$(_safe_arg "$STUCK_ACTIONS" '[]')
NS_PROTECTION_STATUS=$(_safe_arg "$NS_PROTECTION_STATUS" '[]')
RP_BY_NAMESPACE_TOP5=$(_safe_arg "$RP_BY_NAMESPACE_TOP5" '[]')
PROFILE_VALIDATION=$(_safe_arg "$PROFILE_VALIDATION" '[]')
SC_SUMMARY=$(_safe_arg "$SC_SUMMARY" '[]')
VSC_SUMMARY=$(_safe_arg "$VSC_SUMMARY" '[]')
CSI_DRIVERS_WITHOUT_VSC=$(_safe_arg "$CSI_DRIVERS_WITHOUT_VSC" '[]')
IN_TREE_PROVISIONERS=$(_safe_arg "$IN_TREE_PROVISIONERS" '[]')
UNKNOWN_PROVISIONERS=$(_safe_arg "$UNKNOWN_PROVISIONERS" '[]')
PROVISIONER_CLASSES=$(_safe_arg "$PROVISIONER_CLASSES" '[]')
IMPORT_POLICIES_JSON=$(_safe_arg "$IMPORT_POLICIES_JSON" '[]')
POLICIES_NO_EXPORT_LIST=$(_safe_arg "$POLICIES_NO_EXPORT_LIST" '[]')
HIGH_SNAP_POLICIES=$(_safe_arg "$HIGH_SNAP_POLICIES" '[]')
ZERO_SNAP_POLICIES=$(_safe_arg "$ZERO_SNAP_POLICIES" '[]')
EXPORT_NO_RETENTION_POLICIES=$(_safe_arg "$EXPORT_NO_RETENTION_POLICIES" '[]')
MULTI_EXPORT_POLICIES=$(_safe_arg "${MULTI_EXPORT_POLICIES:-[]}" '[]')
MULTI_EXPORT_SAME_PROFILE=$(_safe_arg "${MULTI_EXPORT_SAME_PROFILE:-[]}" '[]')
# v2.0 additions
ALL_NAMESPACES_LABELED=$(_safe_arg "$ALL_NAMESPACES_LABELED" '[]')
# v2.0 patch 2 - RBAC inventory
K10_CLUSTERROLES_JSON=$(_safe_arg "$K10_CLUSTERROLES_JSON" '[]')
K10_CRB_JSON=$(_safe_arg "$K10_CRB_JSON" '[]')
K10_ROLES_JSON=$(_safe_arg "$K10_ROLES_JSON" '[]')
K10_RB_JSON=$(_safe_arg "$K10_RB_JSON" '[]')
ALL_RBAC_SUBJECTS=$(_safe_arg "$ALL_RBAC_SUBJECTS" '[]')
# v2.0 patch 3 - Effective RPO
EFFECTIVE_RPO=$(_safe_arg "$EFFECTIVE_RPO" '[]')
# v2.0 patch 4 - Policy analysis (empty + redundant)
POLICY_ANALYSIS=$(_safe_arg "$POLICY_ANALYSIS" '{"resolved":[],"empty":[],"unresolvable":[],"withNonExistingNs":[],"redundantPairs":[],"summary":{"totalPolicies":0,"emptyCount":0,"unresolvableCount":0,"withNonExistingNsCount":0,"redundantPairCount":0,"redundantPairsGenuine":0,"redundantPairsWithCatchall":0}}')
# v2.0 patch 5 - Ransomware readiness inputs
PROFILE_TLS_SKIPPED=$(_safe_arg "$PROFILE_TLS_SKIPPED" '[]')

# Route remaining large/variable-size --argjson values through temp files too
# (same E2BIG/ARG_MAX rationale as profiles/policies above, #argv-limit fix).
printf '%s' "$IMMUTABLE_PROFILES" > "$TEMP_DIR/immutableProfiles.json"
printf '%s' "$RESTORE_ACTIONS_RECENT" > "$TEMP_DIR/restoreActionsRecent.json"
printf '%s' "$SNAPSHOT_DATA" > "$TEMP_DIR/snapshotData.json"
printf '%s' "$LICENSE_JSON" > "$TEMP_DIR/licenseBlock.json"
printf '%s' "$POLICY_LAST_RUN" > "$TEMP_DIR/policyLastRun.json"
printf '%s' "$UNPROTECTED_NS_JSON" > "$TEMP_DIR/unprotectedNs.json"
printf '%s' "$UNPROTECTED_BREAKDOWN_JSON" > "$TEMP_DIR/unprotectedBreakdown.json"
printf '%s' "$PROTECTION_UNRESOLVED_POLICIES" > "$TEMP_DIR/protectionUnresolved.json"
printf '%s' "$(_safe_arg "$PROTECTION_NONSTANDARD_PATTERNS" '[]')" > "$TEMP_DIR/protectionNonStandard.json"
printf '%s' "$ALL_NAMESPACES_LABELED" > "$TEMP_DIR/nsInventory.json"
printf '%s' "$K10_CLUSTERROLES_JSON" > "$TEMP_DIR/k10ClusterRoles.json"
printf '%s' "$K10_CRB_JSON" > "$TEMP_DIR/k10ClusterRoleBindings.json"
printf '%s' "$K10_ROLES_JSON" > "$TEMP_DIR/k10Roles.json"
printf '%s' "$K10_RB_JSON" > "$TEMP_DIR/k10RoleBindings.json"
printf '%s' "$ALL_RBAC_SUBJECTS" > "$TEMP_DIR/k10RbacSubjects.json"
printf '%s' "$EFFECTIVE_RPO" > "$TEMP_DIR/effectiveRpo.json"
printf '%s' "$POLICY_ANALYSIS" > "$TEMP_DIR/policyAnalysis.json"
printf '%s' "$PROFILE_TLS_SKIPPED" > "$TEMP_DIR/profileTlsSkipped.json"
printf '%s' "$K10_RESOURCES_SUMMARY" > "$TEMP_DIR/k10Resources.json"
printf '%s' "$K10_DEPLOYMENTS_SUMMARY" > "$TEMP_DIR/k10Deployments.json"
printf '%s' "$ORPHANED_RP" > "$TEMP_DIR/orphanedRp.json"
printf '%s' "$RESIDUAL_SNAPSHOTS" > "$TEMP_DIR/residualSnapshots.json"
printf '%s' "$RESIDUAL_EXPIRY" > "$TEMP_DIR/residualExpiry.json"
printf '%s' "$VM_DETAILS_JSON" > "$TEMP_DIR/vmDetails.json"
printf '%s' "$VM_POLICY_DETAILS_JSON" > "$TEMP_DIR/vmPolicyDetails.json"
printf '%s' "$VM_RP_CONSISTENCY" > "$TEMP_DIR/vmRpConsistency.json"
printf '%s' "$UNPROTECTED_VM_LIST" > "$TEMP_DIR/unprotectedVmList.json"
printf '%s' "$EXCLUDED_APPS_JSON" > "$TEMP_DIR/excludedApps.json"
printf '%s' "$POLICY_EXCLUSIONS_JSON" > "$TEMP_DIR/policyExclusions.json"
printf '%s' "$FAILED_ACTIONS_TOP5" > "$TEMP_DIR/failedActionsTop5.json"
printf '%s' "$STUCK_ACTIONS" > "$TEMP_DIR/stuckActions.json"
printf '%s' "$NS_PROTECTION_STATUS" > "$TEMP_DIR/nsProtectionStatus.json"
printf '%s' "$RP_BY_NAMESPACE_TOP5" > "$TEMP_DIR/rpByNamespaceTop5.json"
printf '%s' "$PROFILE_VALIDATION" > "$TEMP_DIR/profileValidation.json"
printf '%s' "$SC_SUMMARY" > "$TEMP_DIR/scSummary.json"
printf '%s' "$VSC_SUMMARY" > "$TEMP_DIR/vscSummary.json"
printf '%s' "$CSI_DRIVERS_WITHOUT_VSC" > "$TEMP_DIR/csiDriversWithoutVsc.json"
printf '%s' "$IN_TREE_PROVISIONERS" > "$TEMP_DIR/inTreeProvisioners.json"
printf '%s' "$UNKNOWN_PROVISIONERS" > "$TEMP_DIR/unknownProvisioners.json"
printf '%s' "$PROVISIONER_CLASSES" > "$TEMP_DIR/provisionerClasses.json"
printf '%s' "$IMPORT_POLICIES_JSON" > "$TEMP_DIR/importPolicies.json"
printf '%s' "$POLICIES_NO_EXPORT_LIST" > "$TEMP_DIR/policiesNoExportList.json"
printf '%s' "$HIGH_SNAP_POLICIES" > "$TEMP_DIR/highSnapPolicies.json"
printf '%s' "$ZERO_SNAP_POLICIES" > "$TEMP_DIR/zeroSnapPolicies.json"
printf '%s' "$EXPORT_NO_RETENTION_POLICIES" > "$TEMP_DIR/exportNoRetentionPolicies.json"
printf '%s' "$MULTI_EXPORT_POLICIES" > "$TEMP_DIR/multiExportPolicies.json"
printf '%s' "$MULTI_EXPORT_SAME_PROFILE" > "$TEMP_DIR/multiExportSameProfile.json"
printf '%s' "$K10_INFRA_VOLUMES" > "$TEMP_DIR/k10InfraVolumes.json"
printf '%s' "$K10_PVC_FINDINGS" > "$TEMP_DIR/k10InfraVolumeFindings.json"
printf '%s' "$K10_PVC_EXCLUDED" > "$TEMP_DIR/k10InfraVolumesExcluded.json"
printf '%s' "$STORAGE_REPO_MAINTENANCE" > "$TEMP_DIR/storageRepoMaintenance.json"
# A failing computation is NOT_ASSESSED, never a silent empty list next to a count
# of N: presets.json is checked against the count, and per-preset failures are counted.
PRESETS_STATUS=OK
PRESETS_REASON=""
if [ "$PRESETS_READ_OK" = false ]; then
  echo '[]' > "$TEMP_DIR/presets.json"
  PRESETS_STATUS=NOT_ASSESSED
  PRESETS_REASON="$PRESETS_READ_REASON"
elif ! _ep "$PRESETS_JSON" | jq -c "$JQ_PRESET_LIB"'(.items // []) | map(preset_norm)' > "$TEMP_DIR/presets.json" 2>/dev/null; then
  echo '[]' > "$TEMP_DIR/presets.json"
  PRESETS_STATUS=NOT_ASSESSED
  PRESETS_REASON="the policy presets could not be parsed"
elif [ "$(jq 'length' "$TEMP_DIR/presets.json" 2>/dev/null || echo -1)" != "$PRESET_COUNT" ]; then
  PRESETS_STATUS=NOT_ASSESSED
  PRESETS_REASON="the policy presets read do not match the number listed"
fi
PRESETS_UNREADABLE=$(jq '[.[] | select(.unreadable == true)] | length' "$TEMP_DIR/presets.json" 2>/dev/null || echo 0)
case "$PRESETS_UNREADABLE" in ''|*[!0-9]*) PRESETS_UNREADABLE=0 ;; esac
if [ "$PRESETS_STATUS" = OK ] && [ "$PRESETS_UNREADABLE" -gt 0 ]; then PRESETS_STATUS=PARTIAL; fi
if [ "$PRESETS_STATUS" != OK ] && [ "$PRESETS_READ_OK" = true ]; then
  warn "Policy presets: $PRESET_COUNT listed, $PRESETS_UNREADABLE unreadable; the preset details are $PRESETS_STATUS."
fi
# count is null when the list could not be read: a zero would be a fallback, not a result
if [ "$PRESETS_READ_OK" = true ]; then PRESETS_COUNT_JSON=$PRESET_COUNT; else PRESETS_COUNT_JSON=null; fi
jq -c '.items | map({name: .metadata.name, namespace: .metadata.namespace, actions: ((.actions // .spec.actions // {}) | keys)})' "$BLUEPRINTS_FILE" > "$TEMP_DIR/blueprints.json" 2>/dev/null || echo '[]' > "$TEMP_DIR/blueprints.json"
jq -c '.items | map({name: .metadata.name, namespace: .metadata.namespace, blueprint: (.spec.blueprintRef.name // "N/A")})' "$BINDINGS_FILE" > "$TEMP_DIR/bindings.json" 2>/dev/null || echo '[]' > "$TEMP_DIR/bindings.json"
_ep "$TRANSFORMSETS_JSON" | jq -c '.items | map({name: .metadata.name, transformCount: ((.spec.transforms // []) | length)})' > "$TEMP_DIR/transformsets.json" 2>/dev/null || echo '[]' > "$TEMP_DIR/transformsets.json"

##############################################################################
# JSON OUTPUT
##############################################################################
# Seconds the discovery took, taken once, published as discoveryDurationSeconds.
DISCOVERY_ELAPSED=$(($(date +%s) - START_TIME))
printf '%s' "$(_safe_arg "$PROTECTED_NAMESPACES" '[]')" > "$TEMP_DIR/protectedNamespaces.json"
# The report program is ~91 KB. It goes to a file and is read with `jq -n -f`,
# never as an argument: Linux caps a single argument at 131072 bytes
# (MAX_ARG_STRLEN), and macOS does not, so an overflow would break KDL only for
# Linux users and never in local testing.
REPORT_PROGRAM="$TEMP_DIR/kdl-report.jq"
{
  printf '%s\n' "$JQ_SELECTOR_LIB" "$JQ_PROFILE_LIB"
  cat <<'KDL_REPORT_EOF'
    ( $immutableProfiles[0] ) as $immutableProfiles |
    ( $restoreActionsRecent[0] ) as $restoreActionsRecent |
    ( $snapshotData[0] ) as $snapshotData |
    ( $licenseBlock[0] ) as $licenseBlock |
    ( $policyLastRun[0] ) as $policyLastRun |
    ( $policyRunPhaseStats[0] ) as $policyRunPhaseStats |
    ( $unprotectedNs[0] ) as $unprotectedNs |
    ( $unprotectedBreakdown[0] ) as $unprotectedBreakdown |
    ( $protectionUnresolvedPolicies[0] // [] ) as $protectionUnresolvedPolicies |
    ( $protectionNonStandard[0] // [] ) as $protectionNonStandard |
    ( $nsInventory[0] ) as $nsInventory |
    ( $k10ClusterRoles[0] ) as $k10ClusterRoles |
    ( $k10ClusterRoleBindings[0] ) as $k10ClusterRoleBindings |
    ( $k10Roles[0] ) as $k10Roles |
    ( $k10RoleBindings[0] ) as $k10RoleBindings |
    ( $k10RbacSubjects[0] ) as $k10RbacSubjects |
    ( $effectiveRpo[0] ) as $effectiveRpo |
    ( $policyAnalysis[0] ) as $policyAnalysis |
    ( $profileTlsSkipped[0] ) as $profileTlsSkipped |
    ( $k10Resources[0] ) as $k10Resources |
    ( $k10Deployments[0] ) as $k10Deployments |
    ( $orphanedRp[0] ) as $orphanedRp |
    ( $residualSnapshots[0] ) as $residualSnapshots |
    ( $residualExpiry[0] ) as $residualExpiry |
    ( $vmDetails[0] ) as $vmDetails |
    ( $vmPolicyDetails[0] ) as $vmPolicyDetails |
    ( $vmRpConsistency[0] ) as $vmRpConsistency |
    ( $unprotectedVmList[0] ) as $unprotectedVmList |
    ( $multiExportPolicies[0] ) as $multiExportPolicies |
    ( $multiExportSameProfile[0] ) as $multiExportSameProfile |
    ( $excludedApps[0] ) as $excludedApps |
    ( $policyExclusions[0] ) as $policyExclusions |
    ( $failedActionsTop5[0] ) as $failedActionsTop5 |
    ( $stuckActions[0] ) as $stuckActions |
    ( $nsProtectionStatus[0] ) as $nsProtectionStatus |
    ( $rpByNamespaceTop5[0] ) as $rpByNamespaceTop5 |
    ( $profileValidation[0] ) as $profileValidation |
    ( $scSummary[0] ) as $scSummary |
    ( $vscSummary[0] ) as $vscSummary |
    ( $csiDriversWithoutVsc[0] ) as $csiDriversWithoutVsc |
    ( $inTreeProvisioners[0] ) as $inTreeProvisioners |
    ( $unknownProvisioners[0] ) as $unknownProvisioners |
    ( $provisionerClasses[0] ) as $provisionerClasses |
    ( $importPolicies[0] ) as $importPolicies |
    ( $policiesNoExportList[0] ) as $policiesNoExportList |
    ( $highSnapPolicies[0] ) as $highSnapPolicies |
    ( $zeroSnapPolicies[0] ) as $zeroSnapPolicies |
    ( $exportNoRetentionPolicies[0] ) as $exportNoRetentionPolicies |
    ( $k10InfraVolumes[0] // [] ) as $k10InfraVolumes |
    ( $k10InfraVolumeFindings[0] // [] ) as $k10InfraVolumeFindings |
    ( $k10InfraVolumesExcluded[0] // [] ) as $k10InfraVolumesExcluded |
    ( $storageRepoMaintenance[0] // [] ) as $storageRepoMaintenance |
    ( $presets[0] ) as $presets |
    ( $blueprints[0] ) as $blueprints |
    ( $bindings[0] ) as $bindings |
    ( $transformsets[0] ) as $transformsets |
    ($policiesArr[0] // {"items":[]}) as $policies |
    ($profilesArr[0] // {"items":[]}) as $profiles |
    {
      kdlVersion: $kdlVersion,
      schemaVersion: $schemaVersion,
      generatedAt: (if $generatedAt == "" then null else $generatedAt end),
      # Seconds the discovery took (time-dependent, like generatedAt).
      discoveryDurationSeconds: $discoveryDuration,
      platform: $platform,
      kastenVersion: $version,
      # Compatibility signal (#kasten-v9): highest Kasten release this KDL
      # build was validated against, and whether the cluster is newer.
      kastenCompatibility: {
        detectedMajorMinor: (if $kastenMajorMinor == "" then null else $kastenMajorMinor end),
        validatedUpTo: $kdlKastenTestedMax,
        newerThanValidated: ($kastenNewerThanTested == "true"),
        # Fields this tool reads vs the OpenAPI schema the cluster serves; one
        # judgement, read by the terminal and the HTML (docs/report-sections.md).
        schemaDrift: $schemaDrift
      },
      rbacLimited: $rbacLimited,

      # #58: which policies this report could see. mode cluster = the
      # cluster-wide list worked and the set is complete; per-namespace /
      # k10-only = it was refused and `partial` says whether anything may be
      # missing. Terminal and HTML read this same object.
      policyCollection: $policyCollection,

      license: $licenseBlock,

      health: {
        pods: {
          total: $pods,
          running: $podsRunning,
          ready: $podsReady
        },
        backups: {
          totalActions: $totalActions,
          finishedActions: $finishedActions,
          completedActions: $completedActions,
          failedActions: $failedActions,
          backupActions: {
            total: $backupActionsTotal,
            completed: $backupActionsCompleted,
            failed: $backupActionsFailed
          },
          exportActions: {
            total: $exportActionsTotal,
            completed: $exportActionsCompleted,
            failed: $exportActionsFailed
          },
          restoreActions: {
            total: $restoreActionsTotal,
            completed: $restoreActionsCompleted,
            failed: $restoreActionsFailed,
            running: $restoreActionsRunning,
            other: $restoreActionsOther,
            recent: $restoreActionsRecent
          },
          restorePoints: $restorePoints,
          successRate: $successRate,
          successRateNote: "Covers Backup + Export finished actions only (Complete + Failed). Restore actions are reported separately under restoreActions and are excluded from this rate and from totalActions/completedActions/failedActions."
        }
      },

      multiCluster: {
        role: $mcRole,
        clusterCount: (if $mcRole == "primary" then $mcClusterCount else null end),
        primaryName: (if $mcRole == "secondary" and $mcPrimaryName != "" then $mcPrimaryName else null end),
        clusterId: (if $mcRole == "secondary" and $mcClusterId != "" then $mcClusterId else null end)
      },

      disasterRecovery: {
        enabled: $kdrEnabled,
        status: $kdrStatus,
        mode: $kdrMode,
        frequency: $kdrFrequency,
        profile: $kdrProfile,
        # Three-state (true/false/null), not `// false`: the shell side hands
        # these through as the literal strings "true"/"false"/"null" (#53),
        # and a missing/unrecognised reading must reach the JSON as a real
        # `null`, never as the string "null" or "" (see the quick-mode and
        # KDR classification comments in the Disaster Recovery block above).
        quickMode: (if $kdrQuickMode == "true" then true elif $kdrQuickMode == "false" then false else null end),
        localCatalogSnapshot: (if $kdrLocalSnapshot == "true" then true elif $kdrLocalSnapshot == "false" then false else null end),
        exportCatalogSnapshot: (if $kdrExportCatalog == "true" then true elif $kdrExportCatalog == "false" then false else null end),
        lastRunState: $kdrLastRunState,
        lastSuccessfulRun: (if $kdrLastSuccessfulRun == "" then null else $kdrLastSuccessfulRun end)
      },

      policyPresets: {
        count: $presetCount,
        status: $presetsStatus,
        reason: (if $presetsReason == "" then null else $presetsReason end),
        unreadable: $presetsUnreadable,
        items: $presets
      },

      kanister: {
        blueprints: {
          count: $blueprintCount,
          items: $blueprints
        },
        bindings: {
          count: $bindingCount,
          items: $bindings
        }
      },

      transformSets: {
        count: $transformsetCount,
        items: $transformsets
      },

      monitoring: {
        prometheus: ($prometheusEnabled == "true"),
        prometheusPodsRunning: $prometheusPodsRunning,
        prometheusRemoteWrite: {
          # null when the Prometheus config could not be read at all - that is
          # not the same answer as "configured without remote_write".
          enabled: (if $promRemoteWriteEnabled == "unknown" then null
                    else ($promRemoteWriteEnabled == "true") end),
          configSource: (if $promRemoteWriteSource == "" then null else $promRemoteWriteSource end)
        }
      },

      virtualization: {
        crdPresent: ($vmCrdExists == "true"),
        platform: $virtPlatform,
        version: $virtVersion,
        totalVMs: $totalVms,
        vmsRunning: $vmsRunning,
        vmsStopped: $vmsStopped,
        vmPolicies: {
          count: $vmPolicyCount,
          byRefSelector: $vmPolicyRefCount,
          byLabelSelector: $vmPolicyLabelCount,
          items: $vmPolicyDetails
        },
        protection: {
          protectedVMs: $protectedVmCount,
          unprotectedVMs: $unprotectedVmCount,
          explicitVmRefs: $protectedVmExplicit,
          coveredByVmPolicies: $vmProtectedByVmPolicy,
          coveredByNamespacePolicies: $vmCoveredByNsPolicy,
          hasWildcardPatterns: ($vmHasWildcards == "true"),
          unprotectedVmList: $unprotectedVmList,
          note: $vmProtectionNote
        },
        vmRestorePoints: $vmRestorePoints,
        vmRestorePointConsistency: $vmRpConsistency,
        freezeConfiguration: {
          timeout: $freezeTimeout,
          vmsWithFreezeDisabled: $vmsFreezeDisabled
        },
        snapshotConcurrency: $vmSnapshotConcurrency,
        vms: $vmDetails
      },

      coverage: {
        policiesTargetingAllNamespaces: $allNs,
        protectedNamespaces: $protectedNamespaces[0],
        catchallPolicies: (if $catchallPolicies == "" then [] else ($catchallPolicies | split(", ")) end),
        labelSelectorPolicies: (if $labelSelectorPolicies == "" then [] else ($labelSelectorPolicies | split(", ")) end),
        hasCatchallPolicy: ($hasCatchallPolicy == "true"),
        unprotectedNamespaces: {
          count: $unprotectedCount,
          items: $unprotectedNs
        },
        unprotectedBreakdown: {
          total: ($unprotectedBreakdown.total // $unprotectedCount),
          excludedByHelm: ($unprotectedBreakdown.excludedByHelm // 0),
          excludedByPolicy: ($unprotectedBreakdown.excludedByPolicy // 0),
          deliberatelyExcluded: ($unprotectedBreakdown.deliberatelyExcluded // 0),
          # Namespaces the selector analysis called unprotected that nonetheless
          # have a completed backup or export. Each one is a selector-resolution
          # miss, not a protection gap, and is excluded from actionable
          # (#selector-evidence).
          backedUpDespiteSelector: ($unprotectedBreakdown.backedUpDespiteSelector // 0),
          backedUpDespiteSelectorNamespaces: ($unprotectedBreakdown.backedUpDespiteSelectorNamespaces // []),
          actionable: ($unprotectedBreakdown.actionable // $unprotectedCount),
          actionableNamespaces: ($unprotectedBreakdown.actionableNamespaces // $unprotectedNs)
        },
        # OK | NOT_ASSESSED. NOT_ASSESSED means the selector analysis could not
        # be trusted on this cluster — an unimplemented selector operator, an
        # empty namespace inventory, or a disagreement with the backup history
        # of the cluster itself. The gap counts must not be read as verified.
        protection: {
          status: $protectionStatus,
          # #58: true when NOT_ASSESSED is because policies outside the read
          # set could be protecting the namespaces reported as gaps.
          policySetPartial: $protectionPolicySetPartial,
          unresolvedPolicyCount: $protectionUnresolvedCount,
          unresolvedPolicies: $protectionUnresolvedPolicies,
          # Selectors placing a wildcard where Kasten documents none
          # (#glob-shape). Kasten documents "*" (all applications) and a
          # trailing wildcard (prefix match); anything else has no defined
          # meaning, so coverage for those policies is NOT_ASSESSED rather than
          # guessed in either direction.
          nonStandardPatternCount: $protectionNonStandardCount,
          nonStandardPatterns: $protectionNonStandard
        },
        namespacesInventory: {
          total: ($nsInventory | length),
          system: [$nsInventory[] | select(.isSystem)] | length,
          application: [$nsInventory[] | select(.isSystem | not)] | length,
          items: $nsInventory
        },
        note: "Excludes system policies (DR, reporting) and system namespaces. unprotectedBreakdown.deliberatelyExcluded = unprotected namespaces matched by Helm excludedApps or a policy-level selector exception (see k10Configuration.excludedApps / k10Configuration.policyExclusions). backedUpDespiteSelector = reported unprotected by selector analysis yet demonstrably backed up, i.e. a selector-resolution miss rather than a gap. actionable = the remainder, and is 0 when every reported gap is explained. Read protection.status first: NOT_ASSESSED means these counts are not verified."
      },

      policyAnalysis: {
        summary: $policyAnalysis.summary,
        emptyPolicies: $policyAnalysis.empty,
        unresolvablePolicies: $policyAnalysis.unresolvable,
        policiesWithNonExistingReferences: $policyAnalysis.withNonExistingNs,
        redundantPairs: $policyAnalysis.redundantPairs,
        resolved: $policyAnalysis.resolved,
        note: "Scope: app policies only (system DR/reports excluded). Empty = selector resolves to 0 existing namespaces. Redundant = pair of policies sharing >=1 namespace AND >=1 action. Pairs flagged involvesCatchall=true are by-design when a catch-all policy exists; genuine pairs are the actionable subset."
      },

      policyRunStats: {
        lastRuns: $policyLastRun,
        averageDuration: {
          seconds: $avgDuration,
          min: $minDuration,
          max: $maxDuration,
          sampleCount: $durationSampleCount,
          scope: "app-policies",
          systemExcludedCount: $runstatsSystemExcluded,
          unknownAttributionCount: $runstatsUnknownAttribution,
          scopedPolicyCount: $runstatsScopedPolicyCount,
          note: ("App policies only (system DR/reports policies excluded), same scope as policyAnalysis and lastRuns above. " + ($runstatsScopedPolicyCount | tostring) + " app polic" + (if $runstatsScopedPolicyCount == 1 then "y" else "ies" end) + " in scope over the last 14 days. " + ($runstatsSystemExcluded | tostring) + " system-policy run(s) and " + ($runstatsUnknownAttribution | tostring) + " run(s) with an unresolved policy owner were excluded from this sample, not folded into it.")
        },
        phaseBreakdown: (
          ($policyRunPhaseStats // {scope:"app-policies",window:"14 days",durationMethod:"envelope",systemExcludedCount:0,unknownAttributionCount:0,scopedPolicyCount:0,overall:{total:{count:0,avg:null,min:null,max:null},snapshot:{measuredCount:0,avg:null,min:null,max:null,unknownCount:0},export:{measuredCount:0,avg:null,min:null,max:null,unknownCount:0,notConfiguredCount:0}},byPolicy:[]})
          | . + {
              note: "Snapshot and export phase durations, same 14-day window and app-policy scope as averageDuration above. The export phase duration is the WALL-CLOCK ENVELOPE of a run export action set (latest end minus earliest start), not their sum -- a policy can carry more than one export action since Kasten 9.0 (additional export), and summing overlapping/parallel exports would let the reported export phase exceed the total duration of the run itself. snapshotSeconds/exportSeconds are only meaningful where the matching phase state is \"measured\": \"unknown\" means the phase action object could not be found in the window (evicted or otherwise unreadable), not a zero-duration measurement; \"not_configured\" (export only) means the current policy spec declares no export action at all. snapshotPhase plus exportPhase is NOT expected to equal the total duration of the run: queue time between phases belongs to neither and is not reported as a third phase."
            }
        ),
        effectiveRpo: {
          summary: {
            totalPolicies: $rpoTotal,
            withKnownFrequency: $rpoWithFreq,
            withEnoughSamples: $rpoWithSamples,
            inDrift: $rpoInDrift,
            # #51: 0 samples reads very differently depending on this -- a
            # paused policy earns no alarm, anything else is worth a look.
            paused: $rpoPausedCount,
            pausedSchemaStatus: $policyPausedSchemaStatus,
            driftThreshold: "median > theoretical x 1.5",
            window: "14 days",
            note: "Median interval between consecutive successful (Complete) RunActions per policy. Custom cron expressions are reported with stats but no drift judgement. Paused policies stay in totalPolicies/items (see pausedState on each item) -- a policy with 0 samples because it is paused is a decision, not an incident."
          },
          items: $effectiveRpo
        }
      },

      k10Resources: {
        summary: {
          totalPods: ($k10Resources.pods | length),
          totalContainers: $k10ContainersTotal,
          withLimits: $k10ContainersWithLimits,
          withoutLimits: $k10ContainersWithoutLimits,
          totalDeployments: $k10Deployments.total,
          multiReplicaDeployments: ([$k10Deployments.deployments[]? | select(.replicas > 1)] | length)
        },
        deployments: $k10Deployments.deployments,
        pods: $k10Resources.pods
      },

      catalog: {
        pvcName: $catalogPvcName,
        size: $catalogSize,
        freeSpacePercent: (if $catalogFreePercent == "N/A" then null else ($catalogFreePercent | tonumber) end),
        usedPercent: (if $catalogUsedPercent == "N/A" then null else ($catalogUsedPercent | tonumber) end)
      },

      orphanedRestorePoints: {
        count: $orphanedRpCount,
        items: $orphanedRp,
        # OK | NOT_ASSESSED. NOT_ASSESSED means the computation failed (jq
        # error) and count MUST NOT be read as a verified zero (#orphan-rp).
        status: $orphanedRpStatus,
        # RestorePoints with no spec.source.actionName: cannot be attributed to
        # any policy, so neither orphaned nor confirmed-attached.
        unattributable: $rpUnattributableCount,
        # Imported RestorePoints, left out of the check: the policy of the
        # source cluster retires them.
        importedExcluded: $rpImportedCount,
        # #58: RestorePoints naming a policy that may live in a namespace this
        # run could not read: neither orphaned nor confirmed attached. status
        # is PARTIAL when this is non-zero (a zero count is then not a clean
        # verdict).
        unverifiable: $rpUnverifiableCount,
        # #67: ClusterRestorePoints are judged with the RestorePoints (items
        # carry kind). false = their list could not be read: status is then
        # PARTIAL at best, and a zero is not a clean verdict.
        clusterRestorePointsRead: $crpRead,
        clusterRestorePointsListed: $crpListed
      },

      # Local Kasten snapshots (RestorePointContents with NO exportProfile
      # label) still present past thresholdDays. Exported restore points are
      # out of scope: they sit in an export repository under its own retention.
      residualSnapshots: {
        thresholdDays: $residualThresholdDays,
        # OK | NOT_ASSESSED. NOT_ASSESSED means the RestorePointContent list
        # itself failed (RBAC, aggregated API) or the computation errored, and
        # every count below MUST NOT be read as a verified zero.
        status: $residualSnapStatus,
        # RestorePointContents the cluster returned, exports included. The gap
        # with localSnapshots is how many were exports or imports.
        listed: $residualSnapListed,
        # #67: ClusterRestorePoints listed, judged with the RestorePointContents
        # (items carry kind). false = their list could not be read: the best
        # practice is then NOT_ASSESSED unless a finding outranks it.
        clusterRestorePointsRead: $crpRead,
        clusterRestorePointsListed: $crpListed,
        localSnapshots: $residualSnapLocal,
        # Imported content left out of localSnapshots: it lives in the
        # repository of the source cluster, which retires it.
        imported: $residualSnapImported,
        # Past the threshold. Not a finding on its own: a GFS policy
        # legitimately retains monthly and yearly points.
        beyondThreshold: $residualSnapCount,
        # The actionable subset, and what the best practice keys on: nothing
        # alive retains these.
        unretained: $residualSnapUnretained,
        breakdown: {
          onDemand: $residualSnapOnDemand,
          policyDeleted: $residualSnapPolicyDeleted,
          unbound: $residualSnapUnbound,
          # Ranked at or past everything the declared snapshot
          # retention could hold, while newer points exist for the same
          # application: nothing retains these.
          policyOverRetention: $residualSnapOverRetention,
          # Manual runs (isRunNow), judged on their expiresAt label and never
          # ranked against the policy retention: no expiry = nothing retires
          # them; expired = past the label by more than the grace.
          manualNoExpiry: $residualSnapManualNoExpiry,
          manualExpired: $residualSnapManualExpired,
          # Context, not findings: a manual run still inside its expiry window
          # (retired by Kasten at the date), and Kasten own DR snapshots.
          manualExpires: $residualSnapManualExpires,
          k10Dr: $residualSnapK10Dr,
          # expiresAt present but unparsable: unknown, which gates the verdict
          # to not-assessed rather than passing.
          manualExpiryUnknown: $residualSnapManualUnknown,
          policyRetained: $residualSnapRetained,
          # Carry a policy name that could NOT be checked, because the policy
          # list came back empty or unreadable. Never reported as deleted.
          policyUnverifiable: $residualSnapUnverifiable,
          # Live policy that declares no snapshot retention at all: the window
          # is unknown, so these are neither a finding nor a pass.
          policyRetentionUnknown: $residualSnapRetentionUnknown
        },
        # Local snapshots whose reference timestamp is absent or unparsable (a
        # numeric UTC offset is deliberately left unparsed rather than
        # converted by hand): age unknown, so they are counted neither inside
        # nor outside the threshold.
        unknownAge: $residualSnapUnknownAge,
        # The oldest snapshot among the findings, in whole days, or null when
        # there are none. Not the oldest past the threshold: that one can be a
        # legitimately retained GFS point and read as a finding.
        oldestUnretainedDays: (if $residualSnapOldestUnret < 0 then null else $residualSnapOldestUnret end),
        # Sum of the status.physicalSizeBytes that ARE numeric, with the rest
        # counted in sizeUnknownCount rather than folded in as zero. Never a
        # promise of reclaimable space: what the storage layer reports back
        # varies by CSI driver.
        physicalSizeBytes: $residualSnapBytes,
        sizeUnknownCount: $residualSnapSizeUnknown,
        # Capped at the 25 most actionable (unretained first, then oldest); the
        # counters above stay exact.
        items: $residualSnapshots,
        # Expiry overview over ALL non-imported RestorePointContents, local and
        # exported (issue #63). Information, not a finding: exports with no
        # expiration are not residual snapshots (they sit in the export
        # repository) and never move the residualSnapshots best practice.
        # Label semantics verified on Kasten 9.0.x only.
        expiry: $residualExpiry
      },

      dataUsage: {
        totalPvcs: $totalPvcs,
        totalCapacityGi: ($totalCapacity | tonumber? // 0),
        snapshotDataGi: $snapshotData,
        exportStorage: {
          display: $exportStorage,
          physicalBytes: $exportStorageBytes,
          logicalBytes: $exportLogicalBytes,
          dataSource: $exportDataSource
        },
        deduplication: {
          ratio: $dedupRatio,
          display: $dedupDisplay
        }
      },

      k10Configuration: {
        source: $helmValuesSource,
        security: {
          authentication: {
            method: $authMethod,
            details: (if $authDetails != "" then $authDetails else null end)
          },
          encryption: {
            provider: $encryptionProvider,
            details: (if $encryptionDetails != "" then $encryptionDetails else null end)
          },
          fipsMode: ($fipsEnabled == "true"),
          networkPolicies: ($netpolEnabled == "true"),
          auditLogging: {
            enabled: ($auditEnabled == "true"),
            targets: (if $auditTargets != "" then $auditTargets else null end)
          },
          customCaCertificate: (if $customCa != "" then $customCa else null end),
          securityContext: {
            runAsUser: $scRunAsUser,
            fsGroup: $scFsGroup
          },
          scc: ($sccCreated == "true"),
          vap: ($vapEnabled == "true")
        },
        dashboardAccess: {
          method: $dashboardAccess,
          host: (if $dashboardHost != "" then $dashboardHost else null end)
        },
        concurrencyLimiters: {
          csiSnapshotsPerCluster: $limCsiSnap,
          snapshotExportsPerCluster: $limExports,
          snapshotExportsPerAction: $limExportsAct,
          volumeRestoresPerCluster: $limRestores,
          volumeRestoresPerAction: $limRestoresAct,
          vmSnapshotsPerCluster: $limVmSnap,
          genericVolumeBackupsPerCluster: $limGvb,
          executorReplicas: $limExecReplicas,
          executorThreads: $limExecThreads,
          workloadSnapshotsPerAction: $limWlSnap,
          workloadRestoresPerAction: $limWlRestore,
          volumeRetiresPerCluster: $limVolRetires
        },
        timeouts: {
          blueprintBackup: $toBpBackup,
          blueprintRestore: $toBpRestore,
          blueprintHooks: $toBpHooks,
          blueprintDelete: $toBpDelete,
          workerPodReady: $toWorker,
          jobWait: $toJob,
          csiSnapshotCreation: $toCsiSnapCreate,
          csiSnapshotReady: $toCsiSnapReady
        },
        datastore: {
          parallelUploads: $dsUploads,
          parallelDownloads: $dsDownloads,
          parallelBlockUploads: $dsBlkUploads,
          parallelBlockDownloads: $dsBlkDownloads,
          contentCacheSizeMB: (if $dsContentCache == "" then null else $dsContentCache end),
          metadataCacheSizeMB: (if $dsMetadataCache == "" then null else $dsMetadataCache end)
        },
        persistence: {
          defaultSize: $persistSize,
          catalogSize: $persistCatalog,
          jobsSize: $persistJobs,
          loggingSize: $persistLogging,
          meteringSize: $persistMetering,
          storageClass: (if $persistSc != "" then $persistSc else null end)
        },
        excludedApps: {
          count: $excludedAppsCount,
          items: $excludedApps
        },
        policyExclusions: {
          count: $policyExclusionsCount,
          byPolicy: $policyExclusions
        },
        features: {
          gvbSidecarInjection: ($gvbSidecar == "true")
        },
        garbageCollector: {
          keepMaxActions: $gcKeepMax,
          daemonPeriod: $gcPeriod
        },
        logLevel: $logLevelSetting,
        clusterName: (if $clusterNameSetting != "" then $clusterNameSetting else null end),
        nonDefaultSettings: {
          count: $nonDefaultCount,
          items: (if $nonDefaultItems != "" then $nonDefaultItems else null end)
        }
      },

      k10Rbac: {
        accessibility: {
          fullyAccessible: ($rbacFullyAccessible == "true"),
          clusterRoles: ($clusterRolesAccessible == "true"),
          clusterRoleBindings: ($crbAccessible == "true"),
          roles: ($rolesAccessible == "true"),
          roleBindings: ($rbAccessible == "true"),
          note: "ClusterRoleBindings cluster-wide read is not in K10 standard ClusterRole. If false, re-run with a kubeconfig holding cluster-wide RBAC view permissions."
        },
        clusterRoles: {
          count: ($k10ClusterRoles | length),
          items: $k10ClusterRoles
        },
        clusterRoleBindings: {
          count: ($k10ClusterRoleBindings | length),
          items: $k10ClusterRoleBindings
        },
        roles: {
          count: ($k10Roles | length),
          items: $k10Roles
        },
        roleBindings: {
          count: ($k10RoleBindings | length),
          items: $k10RoleBindings
        },
        subjects: {
          total: $rbacSubjectsTotal,
          users: $rbacUsers,
          groups: $rbacGroups,
          serviceAccounts: $rbacSAs,
          items: $k10RbacSubjects
        }
      },

      ransomwareReadiness: {
        grade: $ransomGrade,
        score: $ransomTotal,
        maxScore: $ransomMaxTotal,
        scoreIsLowerBound: ($ransomExportAssessed | not),
        biggestGap: (if $ransomBiggestGap != "" then {pillar: $ransomBiggestGap, pointsLost: $ransomBiggestGapPoints} else null end),
        pillars: {
          immutability:     {score: $ransomImmut,   max: $ransomImmutMax,   evidence: ($immutability == "true" and $immutableProfiles > 0)},
          # assessed:false = the policy set was partial and no exporting policy
          # was visible: score 0 here means "not seen", not "absent" (#58).
          offClusterExport: {score: $ransomExport,  max: $ransomExportMax,  evidence: ($policiesWithActiveExport > 0), assessed: $ransomExportAssessed, activeExportPolicies: $policiesWithActiveExport},
          authentication:   {score: $ransomAuth,    max: $ransomAuthMax,    evidence: ($authMethod != "none" and $authMethod != "")},
          disasterRecovery: {score: $ransomDr,      max: $ransomDrMax,      evidence: ($kdrStatus == "ENABLED")},
          auditLogging:     {score: $ransomAudit,   max: $ransomAuditMax,   evidence: ($auditEnabled == "true")},
          kmsEncryption:    {score: $ransomKms,     max: $ransomKmsMax,     evidence: ($encryptionProvider != "none" and $encryptionProvider != "")},
          networkPolicies:  {score: $ransomNetpol, max: $ransomNetpolMax, evidence: ($netpolEnabled == "true")},
          tlsVerification:  {score: $ransomTls,    max: $ransomTlsMax,    evidence: ($profileTlsSkippedCount == 0), profilesSkippingTls: $profileTlsSkipped}
        },
        gradeThresholds: {
          A: ">=85",
          B: "70-84",
          C: "55-69",
          D: "40-54",
          F: "<40"
        },
        note: "Synthesis of 8 security pillars. Score and grade are intended for executive/CISO communication. Pillar weighting validated empirically; review against your org threat model."
      },

      # Declared once in BP_CATALOG_TABLE; `bestPractices` below must hold
      # exactly these keys (checked by .github/scripts/check-bp-catalog.sh).
      bestPracticesCatalog: $bpCatalog,

      bestPractices: {
        disasterRecovery: $bpDr,
        immutability: $bpImmutability,
        policyPresets: $bpPresets,
        monitoring: $bpMonitoring,
        resourceLimits: $bpResources,
        namespaceProtection: $bpCoverage,
        vmProtection: $bpVmProtection,
        vmSnapshotConsistency: $bpVmConsistency,
        authentication: $bpAuth,
        encryption: $bpEncryption,
        auditLogging: $bpAudit,
        snapshotRetentionHigh: $bpSnapRetentionHigh,
        snapshotRetentionZero: $bpSnapRetentionZero,
        exportRetentionExplicit: $bpExportRetention,
        clusterScopedResources: $bpClusterScoped,
        policiesWithoutExport: $bpNoExport,
        k10InfraVolumeAccessMode: $bpK10PvcAccess,
        storageRepositoryMaintenance: $bpStorageRepo,
        residualSnapshots: $bpResidualSnapshots
      },

      cluster: {
        kubernetesVersion: $k8sServerVersion,
        distribution: $k8sDistribution
      },

      failedActionsTop5: {
        # OK | NOT_ASSESSED. NOT_ASSESSED: the list could not be built (or came
        # back empty beside a non-zero total), so count 0 is NOT "no failures".
        status: $failedActionsStatus,
        count: $failedActionsTop5Count,
        total: $failedActionsTotal,
        items: $failedActionsTop5
      },

      stuckActions: {
        thresholdHours: $stuckHoursThreshold,
        count: $stuckActionsCount,
        items: $stuckActions
      },

      namespaceProtectionStatus: {
        thresholdDays: $staleDaysThreshold,
        total: $nsProtectionTotal,
        stale: $nsStaleCount,
        neverBackedUp: $nsNeverBackedUp,
        items: $nsProtectionStatus,
        note: "Stale = last successful backup older than thresholdDays"
      },

      restorePointsByNamespace: {
        top5: $rpByNamespaceTop5
      },

      profileValidation: {
        failedCount: $profileFailedCount,
        items: $profileValidation
      },

      reportsPolicy: {
        exists: ($reportsPolicyExists == "true"),
        frequency: $reportsPolicyFrequency,
        lastRun: {
          state: $reportsPolicyLastState,
          timestamp: $reportsPolicyLastTs
        },
        reportActionsCount: $reportActionsCount,
        note: "k10-system-reports-policy is required for Export Storage / Dedup metrics"
      },

      storageClasses: {
        rbacAccessible: ($scRbacOk == "true"),
        count: $scCount,
        defaultCount: $scDefaultCount,
        items: $scSummary
      },

      volumeSnapshotClasses: {
        rbacAccessible: ($vscRbacOk == "true"),
        count: $vscCount,
        defaultCount: $vscDefaultCount,
        items: $vscSummary,
        csiDriversWithoutVsc: {
          count: $csiDriversWithoutVscCount,
          drivers: $csiDriversWithoutVsc
        },
        # Provisioner classification (#csi-detect). classificationSource tells
        # whether the CSI verdict came from the authoritative CSIDriver API or
        # from the name-based fallback.
        provisionerClassification: {
          classificationSource: (if ($csiDriverRbacOk == "true") then "csidriver-api" else "name-heuristic" end),
          items: $provisionerClasses,
          # Legacy kubernetes.io/* provisioners: CSI snapshots do not apply, so
          # Kasten falls back to generic volume backup for these volumes.
          inTree: {
            count: $inTreeProvisionerCount,
            provisioners: $inTreeProvisioners
          },
          # Neither CSI nor in-tree: requires manual verification.
          unrecognised: {
            count: $unknownProvisionerCount,
            provisioners: $unknownProvisioners
          }
        }
      },

      importPolicies: {
        count: $importPolicyCount,
        items: $importPolicies
      },

      policiesWithoutExport: {
        count: $policiesNoExportCount,
        items: $policiesNoExportList
      },

      k10InfraVolumes: {
        namespace: $k10Namespace,
        source: $k10PvcSource,
        scope: $k10PvcScope,
        total: $k10PvcTotal,
        readWriteManyCount: $k10PvcRwxCount,
        sharedFilesystemCount: $k10PvcSharedFsCount,
        storageClassUnresolvedCount: $k10PvcUnknownScCount,
        backendUnrecognisedCount: $k10PvcUnknownBackendCount,
        items: $k10InfraVolumes,
        findings: $k10InfraVolumeFindings,
        excludedCount: $k10PvcExcludedCount,
        excluded: $k10InfraVolumesExcluded,
        note: "Scoped to the PVCs the Kasten Helm chart creates for the K10 services (catalog, jobs, logging, metering, prometheus). Each is mounted by a single pod, so ReadWriteOnce on a block-backed StorageClass is recommended; ReadWriteMany and shared-filesystem backends add locking/permission overhead with no benefit, and have caused stale advisory locks on the catalog database across upgrades. PVCs referenced by a profile (FileStore export targets, which are shared on purpose) and any other PVC in the namespace are listed under excluded and are never flagged.",
        scopeNote: "scope=helm-release: identified by Helm ownership of the K10 release. scope=known-name: Helm labels were absent (operator install or stripped labels) and the canonical K10 PVC name list carried the scoping, which is weaker - verify the list against this deployment."
      },

      storageRepositories: {
        listed: $storageRepoListed,
        total: $storageRepoCount,
        staleCount: $storageRepoStaleCount,
        failingCount: $storageRepoFailingCount,
        failingStaleCount: $storageRepoFailingStaleCount,
        overdueCount: $storageRepoOverdueCount,
        okCount: $storageRepoOkCount,
        idleCount: $storageRepoIdleCount,
        idleStrandedCount: $storageRepoIdleStrandedCount,
        strandedFloorBytes: $storageRepoStrandedFloor,
        estateStoredBytes: $storageRepoEstateBytes,
        neverRanCount: $storageRepoNeverRanCount,
        # The split, published rather than left for each renderer to derive.
        # The terminal had it and the HTML did not, so the same repository was
        # an [INFO] "not due" in one output and a red "Never Ran" in the other
        # -- and the HTML could not have done better, because only the total
        # reached it. neverRanCount stays the sum so the status tally still
        # reconciles.
        neverRanDueCount: $storageRepoNeverRanDueCount,
        # The never-ran subset of activeFailingCount, so the advice after a
        # FAILING verdict compares like with like.
        activeNeverRanCount: $storageRepoActiveNeverRanCount,
        neverRanNotDueCount: $storageRepoNeverRanNotDueCount,
        disabledCount: $storageRepoDisabledCount,
        ageUnknownCount: $storageRepoUnknownCount,
        inactiveCount: $storageRepoInactiveCount,
        unusedCount: $storageRepoUnusedCount,
        unusedReadOnlyCount: $storageRepoUnusedReadOnlyCount,
        activeFailingCount: $storageRepoActiveFailingCount,
        # The quietened failures and why. Published rather than left for a
        # renderer to re-derive from items: the HTML did re-derive it, with a
        # looser predicate, and told the reader "each of them is idle" about a
        # set three times larger than the one the downgrade was computed over.
        quietFailingCount: $storageRepoQuietFailingCount,
        # The partition of activeFailingCount, by reason, and it sums to it by
        # construction: activeWrittenCount + activeRetainedCount +
        # activeRetainedUncountedCount + activeUnverifiedCount +
        # activeExpiringCount.
        # activeWrittenCount: written inside the threshold, or last write
        # undated (the remainder, counted, never derived by a renderer).
        # activeRetainedCount: quiet repositories kept critical because a live
        # policy can retire restore points in them, snapshot count known.
        # activeRetainedUncountedCount: the same, but no storage scan has
        # reported a snapshot count; the verdict folds it into the retained
        # clause, the row says the count is unknown.
        # activeUnverifiedCount: quiet ones the gate could not settle.
        # activeExpiringCount: quiet ones with no live policy, kept critical
        # because restore points in them have an expiry date (#64).
        activeWrittenCount: $storageRepoActiveWrittenCount,
        activeRetainedCount: $storageRepoActiveRetainedCount,
        activeRetainedUncountedCount: $storageRepoActiveRetainedUncountedCount,
        activeUnverifiedCount: $storageRepoActiveUnverifiedCount,
        activeExpiringCount: $storageRepoActiveExpiringCount,
        # #69: local restore points with an expiry date whose /details
        # artifacts were requested, and how many answered. An unread one is
        # matched by its policy backup profile, as before.
        expiryArtifactsRequested: $srRpcArtRequested,
        expiryArtifactsRead: $srRpcArtRead,
        quietCountZeroCount: $storageRepoQuietCountZeroCount,
        quietProfileUnreachableCount: $storageRepoQuietUnreachableCount,
        quietNoRetainerCount: $storageRepoQuietNoRetainerCount,
        quietNoRestorePointsCount: $storageRepoQuietNoRestorePointsCount,
        # Whether every listed repository was read AND answered. The
        # reassuring sentences are claims about the whole estate and must not
        # be made when part of it was not seen.
        fullyAssessed: $storageRepoFullyAssessed,
        quietFailingNeverWrittenCount: $storageRepoQuietNeverWrittenCount,
        quietFailingIdleCount: $storageRepoQuietIdleCount,
        quietFailingOrphanCount: $storageRepoQuietOrphanCount,
        orphanedCount: $storageRepoOrphanedCount,
        orphanedOwnerDeletedCount: $storageRepoOrphanedOwnerDeletedCount,
        orphanedStoppedExportingCount: $storageRepoOrphanedStoppedCount,
        orphanedNamespaceDeletedCount: $storageRepoOrphanedNsDeletedCount,
        orphanedNamespaceRecreatedCount: $storageRepoOrphanedNsRecreatedCount,
        profileMismatchCount: $storageRepoProfileMismatchCount,
        readOnlyCount: $storageRepoReadOnlyCount,
        maintenanceThresholdDays: 7,
        inactiveThresholdDays: $storageRepoInactiveThresholdDays,
        # The best-practices line, written once beside the verdict and printed
        # verbatim by the terminal and the HTML (verdictNote).
        verdictGloss: $storageRepoVerdictGloss,
        verdictDetail: $storageRepoVerdictDetail,
        verdictNotes: ($storageRepoVerdictNotes | split("\n") | map(select(. != ""))),
        summary: $storageRepoSummary,
        # The two cluster-wide preconditions above every row (preconditionsNote).
        k10MaintenancePreconditions: $storageRepoPreconditions,
        quietDrOwnershipBlockCount: $storageRepoQuietDrBlockCount,
        quietMaintenanceFeatureOffCount: $storageRepoQuietFeatureOffCount,
        items: $storageRepoMaintenance,
        note: "Kopia repositories used for exports and imports. Maintenance should run regularly to keep the repository compact and avoid performance degradation. Status is derived from evidence that a run SUCCEEDED, not from the newest recorded timestamp: a failed run records nothing, so the previous success keeps its timestamp and reads as fresh. FAILING_STALE means the last run failed and none has succeeded within the threshold; FAILING means it failed but a success is still recent; STALE means the last success is older than the threshold; OVERDUE means a whole cycle passed with no maintenance running and nothing recorded (a storage scan does not count); NEVER_RAN means readable history with no run in it; UNKNOWN means the outcome could not be established: neither the procedure record nor the task history answered, or a success cannot be dated, or the repository is past due and the pod list could not be read so whether a run is in flight is unknown - that last case DOES have a recent success behind it. None of them is the same as healthy.",
        profileMismatchNote: "profileMismatch = the profile named by the repository label still exists, but its current locationSpec no longer points where the repository sits: a different objectStore bucket, or a FileStore path outside the current prefix. Compared against ITS OWN profile, deliberately, not against every profile: a repository is reached only through the profile it refers to, so another profile pointing at the same bucket does not make it reachable. It will not be processed and maintenance on it can never succeed again. Measured on a 162-repository cluster: 5 mismatched, all FAILING_STALE, no healthy repository mismatched. Confirmed on FileStore separately: 3 of 5 repositories sat outside their profile current path prefix, all three FAILING_STALE and all three reporting a failure to fetch the profile and the location, while the two inside the prefix reported none. It feeds the severity gate for a quiet failure only: retirement cannot reach a repository whose profile points elsewhere, which is one of the proofs that nothing more accumulates there. It does not set orphaned, never quietens a repository written to recently, and the row prints the profile remedy (profileNote). Whether the old bucket or share still exists is NOT checked, so this is not authority to delete: confirm nothing in it is needed, or open a support case. The FileStore path is read for the comparison and never published, because it carries the K10 cluster UUID.",
        inactivityNote: "inactive = no data written for longer than inactiveThresholdDays, from status.details.modifiedTime, which neither maintenance nor a storage scan advances. Inactivity NEVER changes a repository status or a count. It only makes a failure a candidate for a warning instead of a critical, and severityGateRules says when the downgrade is made. A failing repository is quiet for one of FOUR reasons - idle past the threshold, never written to at all, ONLY where the last write date is unknown - orphaned, or, however recent the write, every restore point retired since it (countZeroAfterWrite). orphaned = the owner is gone: the profile was deleted; for metadata and dr, the labelled policy was deleted or no longer exports or backs up to the profile; for volumedata, the namespace the repository was created for was deleted, or deleted and recreated with the same name (compared by UID). The policy label of a volumedata repository names only its first writer, and other policies can share the repository, so policyMissing alone does not make it orphaned, and orphaned is null while the namespace state is not known. orphanReason names which, and orphanedOwnerDeletedCount, orphanedStoppedExportingCount, orphanedNamespaceDeletedCount and orphanedNamespaceRecreatedCount split orphanedCount by it. A known write date always wins over a lost owner: a repository written to yesterday is never quietened by one. Idle and orphaned are typically cleanup after a profile migration; never-written is not, because its first export has produced nothing and that is worth investigating. No repository is ever deleted or acted on by this tool, and none of these is authority to delete one. A repository whose last write cannot be dated counts as active, so an unknown ON ITS OWN never downgrades a finding - it takes a lost owner alongside it, which is the third reason above. unusedCount counts repositories that have NEVER BEEN WRITTEN TO - neverWritten, which compares modifiedTime against creationTimestamp. It used to count storageUsage present-and-empty, which only means no storage scan has measured the repository: the scan populates that field, so an unprocessed repository reads empty whatever it holds, and on a 547-repository estate 191 of the 364 reading empty had been written to. repositoryEmpty still reports the scan-derived value and is null for a read-only repository, which Kasten never scans at all.",
        readNote: "listed = repositories the cluster returned; total = those whose /details subresource could be read. When total is lower than listed the difference was not assessed (RBAC on storagerepositories/details, or an older Kasten). The best practice then reports NOT_ASSESSED - UNLESS a verdict from the repositories that WERE read outranks it - any of FAILING, FAILING_INACTIVE or PARTIAL - in which case that verdict stands and the unread count is printed beside it. Ordering it that way is deliberate: one unreadable repository must not hide repositories that are definitively failing, and a partial read must never render as clean.",
        durationNote: "lastRunDurationSeconds is the inner MaintenanceRun command window (endTime - startTime of one record, so immune to clock skew between writers); lastRunSpanSeconds is the first task start to the last task end of the newest observed run. BOTH exclude time spent queued, and the renderers prefer the first and fall back to the second, because the procedure record the first comes from is evicted within hours on a busy repository. lastFullMaintenanceDurationSeconds is the legacy completedTime - scheduledTime figure: it ABSORBS queue time, overstated by 4-5x on measured clusters, and goes negative on a hand-triggered run. It is retained for continuity and is not what the reports show.",
        redactionNote: "procedureError and lastRunError are cluster-supplied text, published verbatim except that scheme://host, UUIDs and IPv4 addresses are masked and the string is truncated at 300 characters. Collected FIELDS carry names only - an object-store bucket or a FileStore claim - never an endpoint, region or path, because a repository path is k10/<cluster-uuid>/... .",
        # The severity gate rules, published once (replaces the prose severityGateNote). Every code a repository carries in quietReason or activeReason resolves here; an entry of kind principle states a rule no repository code stands for. summary is one short sentence, detail the full rule.
        severityGateRules: [
          {"code":"eligible-failure","kind":"principle","summary":"Only FAILING_STALE, or NEVER_RAN once its first run is due, can be critical. The gate then sorts it active or quiet.","detail":"An eligible failure (FAILING_STALE, or NEVER_RAN once due) is active - the section critical - while unreclaimed space can still grow: written inside inactiveThresholdDays (written), a last write that cannot be dated with no owner known to be gone (undated), or quiet but kept by the gate (retained, retained-uncounted, expiring, unverified). Every other status is outside the gate: severityGate, quietReason and activeReason are null."},
          {"code":"decision-fields","kind":"principle","summary":"severityGate, quietReason and activeReason carry the decision on each eligible repository. Their values are the codes of this catalogue.","detail":"severityGate, quietReason and activeReason carry the decision per repository. severityGate is active or quiet; quietReason holds a code of kind quiet and activeReason a code of kind active."},
          {"code":"quiet-needs-proof","kind":"principle","summary":"A quiet failure (idle, or orphaned with no datable write) drops to a warning only when the record proves nothing more accumulates.","detail":"A quiet one (idle, or orphaned with no datable write) drops to a warning only when the record proves nothing more accumulates: every restore point has retired (count-zero), retirement cannot reach it (profile-unreachable), or no live policy retires restore points in it and none of its restore points has an expiry date (no-retainer). Otherwise it stays active, quiet but kept by the gate (retained, retained-uncounted, expiring or unverified)."},
          {"code":"unknown-keeps-critical","kind":"principle","summary":"Anything the record cannot establish keeps the failure critical.","detail":"Anything unknown keeps the critical."},
          {"code":"cluster-wide-cause","kind":"principle","summary":"A cluster-wide cause (the DR ownership block, or background maintenance switched off) quiets every eligible failure; the section verdict names it.","detail":"A never-written repository is quiet, and so is every eligible failure while the Kasten DR ownership block is in place (dr-ownership-block) or background maintenance is switched off in k10-features (maintenance-feature-off): the cause is cluster-wide, and the section verdict names it."},
          {"code":"retainer-definition","kind":"principle","summary":"A retainer is a scheduled, unpaused policy exporting to the profile; for volumedata it also covers the namespace or wrote first.","detail":"retainerPolicies names the policies that can retire restore points in it: scheduled, not paused and exporting to the profile (for dr, backing up to it also counts); for volumedata, also covering the namespace or being the labelled first writer. KDL checks the policy spec and does not see a retirement happen."},
          {"code":"expiry-artifacts","kind":"principle","summary":"How a restore point with an expiry date is tied to a repository: a Kanister profile counts, a CSI snapshot or resource spec alone writes nowhere.","detail":"A local restore point counts where a Kanister artifact on its /details names the profile, a CSI snapshot or resource spec alone writes to no repository, any other artifact counts, and an unread /details falls back to the backup profile of its policy - expiryArtifactsRequested and expiryArtifactsRead."},
          {"code":"written","kind":"active","summary":"Data was written inside inactiveThresholdDays, so unreclaimed space can still grow.","detail":"An eligible failure is active while unreclaimed space can still grow: written inside inactiveThresholdDays. A zero snapshot count taken after that write outranks it (count-zero)."},
          {"code":"undated","kind":"active","summary":"The last write cannot be dated and no owner is known to be gone, so the repository counts as active.","detail":"An eligible failure is active while unreclaimed space can still grow: a last write that cannot be dated with no owner known to be gone."},
          {"code":"retained","kind":"active","summary":"A live policy can retire restore points here, and each retirement leaves space that only maintenance reclaims.","detail":"Quiet (idle, or orphaned with no datable write) but kept by the gate: a live policy can retire restore points in the repository, and each retirement leaves space that only maintenance reclaims. retainerPolicies names those policies (retainer-definition)."},
          {"code":"retained-uncounted","kind":"active","summary":"As retained, but no storage scan has counted the snapshots, so how many restore points remain is not known.","detail":"A live policy can retire restore points in the repository (retained), and no storage scan has reported a snapshot count for it, so how many restore points remain is not known."},
          {"code":"expiring","kind":"active","summary":"No live policy retires here, but a restore point using this repository has an expiry date, and K10 retires it with no policy run.","detail":"K10 retires an expired restore point with no policy run, so a count above 0 keeps the critical as activeReason expiring, and an unknown count keeps it too. The count is expiringRestorePoints; expiry-artifacts says which restore points count."},
          {"code":"unverified","kind":"active","summary":"KDL could not establish whether anything retires restore points here, so the failure stays critical until that is known.","detail":"Quiet, and the gate could not establish either way: a RestorePointContents or ClusterRestorePoints list that could not be read, or a retainer that could not be determined. Anything unknown keeps the critical (unknown-keeps-critical)."},
          {"code":"count-zero","kind":"quiet","summary":"A storage scan ending at least an hour after the last write counted no snapshots: nothing is left to retire.","detail":"One thing outranks a recent write: a zero snapshot count taken after it (countZeroAfterWrite, from a storage scan ending at least an hour after modifiedTime), because nothing is left to retire and the next export moves the write past the scan. Every restore point has retired (snapshotCount 0, counted after the last write - an earlier count can miss snapshots written since)."},
          {"code":"no-restore-points","kind":"quiet","summary":"volumedata: the RestorePointContents list was read and none references the namespace, so nothing is left to retire.","detail":"For volumedata, no RestorePointContents referencing the namespace (restorePointRefs 0, read from a list that was readable and not empty) proves it directly and outranks an inferred retainer: the snapshot count is refreshed only by a successful scan, so on a failing repository it can be weeks old."},
          {"code":"profile-unreachable","kind":"quiet","summary":"The profile is gone or points elsewhere (profileMismatch), so retirement cannot reach the repository.","detail":"Retirement cannot reach it (profile gone or profileMismatch)."},
          {"code":"no-retainer","kind":"quiet","summary":"No live policy retires restore points here and none has an expiry date, so nothing retires them automatically.","detail":"No live policy retires restore points in it (retainer false: a deleted or paused policy retires nothing, since retirement is a phase of a policy run, and an on-demand policy has no retention) and none of its restore points has an expiry date (expiringRestorePoints 0). An unknown count keeps the critical (expiring)."},
          {"code":"never-written","kind":"quiet","summary":"Never written to since creation, so nothing accumulates here. The finding is the export that wrote nothing.","detail":"A never-written repository is quiet (neverWritten: modifiedTime compared against creationTimestamp). Its first export has produced nothing, which is worth investigating."},
          {"code":"dr-ownership-block","kind":"quiet","summary":"The Kasten DR ownership block is in place: K10 processes no repository, so every eligible failure is quiet.","detail":"The Kasten DR ownership block is in place (dr-ownership-block): K10 processes no repository, so every eligible failure is quiet (cluster-wide-cause). The block is tested before the maintenance flag."},
          {"code":"maintenance-feature-off","kind":"quiet","summary":"Background maintenance is switched off in k10-features, so every eligible failure is quiet.","detail":"Background maintenance is switched off in k10-features (maintenance-feature-off): every eligible failure is quiet (cluster-wide-cause)."}
        ],
        idleStatusNote: "IDLE = K10 has parked the repository: five maintenance results scheduled since the last write, every task since succeeded, so the service stopped scheduling it until the next write (k10SchedulerState parked). Not a fault, and above STALE and OVERDUE because the lapsed schedule is what parking looks like. Stricter than the K10 rule: the newest procedure must not have failed. strandedSignal names what a parked repository still holds - pure-garbage (no snapshot left, blobs above the floor), mostly-garbage (stored above three times in use, the difference above the floor), index-garbage (the smaller of unused content and stored minus in use above the floor) - each bounded by physical bytes, because content can be marked unused after its blobs are deleted. strandedFloorBytes is 1 GB or a quarter of estateStoredBytes, whichever is smaller. A stranded IDLE (idleStranded) rolls up to PARTIAL; a plain one is not a finding.",
        # k10SchedulerState values and the fields beside them, published once (replaces the prose schedulerNote). Every non-null k10SchedulerState resolves here.
        schedulerStateRules: [
          {"code":"first-match-wins","kind":"principle","summary":"k10SchedulerState is what the K10 repositories service is doing with the repository. The first matching state wins.","detail":"k10SchedulerState is what the K10 repositories service is doing with the repository, first match wins. The order is read-only, blocked, running, maintenance-off, scheduled, parked, dropped."},
          {"code":"read-only","kind":"state","summary":"The repository is read-only (status.readOnly) and never processed here.","detail":"read-only: status.readOnly; never processed here."},
          {"code":"blocked","kind":"state","summary":"The Kasten DR ownership block is in place: K10 processes no repository until the block is removed.","detail":"blocked: the Kasten DR ownership block is in place; K10 processes no repository until ConfigMap k10-dr-remove-to-get-ownership is removed."},
          {"code":"running","kind":"state","summary":"An owner or repo-access pod is present for the repository, Pending included.","detail":"running: an owner or repo-access pod is present, Pending included; k10SchedulerPodType names it, and a scan pod is never full maintenance."},
          {"code":"maintenance-off","kind":"state","summary":"Background maintenance is switched off in k10-features: scans still run, the service does not maintain.","detail":"maintenance-off: background maintenance is switched off in k10-features; below running because scans still run, above the next three because none of them describes a service that is not maintaining at all."},
          {"code":"scheduled","kind":"state","summary":"The service holds a timer for the repository (status.details.nextProessTime).","detail":"scheduled: the service holds a timer: status.details.nextProessTime, misspelled in Kasten, published as nextProcessTime."},
          {"code":"parked","kind":"state","summary":"No timer, and five maintenance results scheduled since the last write all succeeded: healthy by design.","detail":"parked: no timer, and the service idle rule holds - five maintenance results scheduled since the last write and every task since succeeded; healthy by design."},
          {"code":"dropped","kind":"state","summary":"No timer and not parked, with the pod list readable: K10 is not scheduling the repository.","detail":"dropped: no timer, not parked, pod list readable."},
          {"code":"undetermined","kind":"state","summary":"k10SchedulerState is null: the state could not be determined.","detail":"null: not determinable."},
          {"code":"timer-overdue","kind":"principle","summary":"k10TimerOverdueSeconds is set only when a held timer is more than 300 seconds in the past with no pod.","detail":"k10TimerOverdueSeconds is set only when a held timer is more than 300 seconds in the past with no pod."},
          {"code":"restart-wont-help","kind":"principle","summary":"k10RestartWontHelp is true when all ten retained process results failed at or after the last write; null otherwise.","detail":"k10RestartWontHelp is true when the ten retained process results are all failures started at or after the last write, so a crypto-svc restart skips the repository until it is next written to; null, never false, otherwise."},
          {"code":"pod-fields","kind":"principle","summary":"ownerPodRunning excuses an overdue run; maintenanceRunning counts full-maintenance pods only.","detail":"ownerPodRunning (an owner pod of any kind running, upgrades included) is what excuses an overdue run; maintenanceRunning counts full-maintenance pods only."},
          {"code":"row-sentences","kind":"principle","summary":"k10SchedulerNote, failureCauseNote and profileNote are row sentences; rowNotes collects them all and every output prints it.","detail":"k10SchedulerNote, failureCauseNote and profileNote are row sentences; rowNotes collects every sentence for the row, and every output prints it verbatim."}
        ],
        maintenanceTypeNote: "recentResults holds only runs Kopia exited 0 on: Kasten appends an entry only after kopia maintenance run --full exits 0. The newest entry is chosen by completedTime, not by position; the list was observed newest-first on a live Kasten 9.0.5 cluster, but nothing in the payload states it. The entries carry no full/quick discriminator, but they are spaced one per day against a configured full interval of 24h and a quick interval of 1h (maintenanceInfo.full.interval / .quick.interval), and quick runs would produce roughly 24x more entries than observed - so recentResults holds full runs. runsTotal exceeds the number of entries kept, so the list is truncated to the most recent.",
        verdictNote: "verdictGloss, verdictDetail and verdictNotes are the best-practices line for this section: the gloss after the verdict, the detail in brackets, and one sentence per line beneath it. Written once, beside the verdict; the terminal and the HTML print them verbatim.",
        labelNote: "statusLabel is the status every output prints for a repository, and statusLevel its colour: error, warn, info or ok. summary holds the section counts as every output prints them: the total, the status rows (every repository counted once) and the context rows (already counted by status), or a message when there is nothing to count. Written once; the terminal and the HTML print them verbatim.",
        preconditionsNote: "k10MaintenancePreconditions holds the two settings above every repository decision. drOwnershipBlock: ConfigMap k10-dr-remove-to-get-ownership, placed by every Kasten DR restore; while it exists K10 processes no repository (k10SchedulerState blocked, the section BLOCKED_DR_OWNERSHIP) and policies keep running. backgroundMaintenanceFeature: the backgroundMaintenanceRun key of ConfigMap k10-features; its presence enables background maintenance whatever its value, its absence leaves storage scans only (the section DISABLED_BY_CONFIG). present is null when the read failed or, for k10-features, when the ConfigMap was not found; null is never read as absent. summary.preconditionNotes is what both outputs print about them."
      },

      retentionAnalysis: {
        snapshotRetentionHigh: {
          count: $highSnapCount,
          items: $highSnapPolicies,
          note: "Policies with at least one snapshot retention key > 7 (source storage I/O impact at high simultaneous snapshot counts)"
        },
        snapshotRetentionZero: {
          count: $zeroSnapCount,
          items: $zeroSnapPolicies,
          note: "Policies with no/zero snapshot retention (no fast local recovery)"
        },
        exportWithoutExplicitRetention: {
          count: $exportNoRetentionCount,
          items: $exportNoRetentionPolicies,
          note: "Export action inherits snapshot retention when no .retention is set on the export action"
        }
      },

      collectionFlags: {
        skipHelm: ($skipHelm == "true")
      },

      immutabilitySignal: ($immutability == "true"),
      immutabilityDays: $immutabilityDays,
      # Raw protection period of the profiles ("168h0m0s"), null when none: shown
      # when immutabilityDays rounds to 0.
      immutabilityProtectionPeriod: (if $immutabilityProtectionPeriod == "" then null else $immutabilityProtectionPeriod end),

      policies: (
        ($policies.items | map(
          {
            name: .metadata.name,
            # #58: policies live in application namespaces too.
            namespace: (.metadata.namespace // null),
            frequency: .spec.frequency,
            subFrequency: .spec.subFrequency,
            actions: [.spec.actions[]?.action],
            # scope: "virtualMachine" for policies using either VM selector key
            # (virtualMachineRef, or virtualMachineNamespace new in Kasten 9.0).
            scope: policy_scope,
            selector: (
              # Every form the policy carries is published, never one of them:
              # Kasten ANDs matchNames, matchExpressions and matchLabels, so a
              # policy can hold several at once, and dropping one reads as a
              # wider selector than the real one. A Kasten 9.0 label-based VM
              # policy carries matchExpressions (the namespace patterns) AND
              # matchLabels (the VM labels); a name-restricted policy may carry
              # matchNames next to matchExpressions. policy_target_ns applies
              # the same three forms with AND.
              ( {}
                + (if .spec.selector.matchNames != null then {matchNames: .spec.selector.matchNames} else {} end)
                + (if .spec.selector.matchExpressions != null then {matchExpressions: .spec.selector.matchExpressions} else {} end)
                + (if (.spec.selector.matchLabels // {}) | length > 0
                   then {matchLabels: .spec.selector.matchLabels} else {} end) ) as $selForms |
              # "all" only for a genuinely empty selector (the catch-all
              # policy_target_ns uses). A non-empty selector carrying none of
              # the three known forms (an unknown key from a newer Kasten) is
              # published as its real content with an explicit marker: "all"
              # there would read as a catch-all protection, the dangerous
              # direction, while the coverage already treats it as
              # unresolvable.
              if ($selForms | length) > 0 then $selForms
              elif (.spec.selector == null) or (.spec.selector == {}) then "all"
              else { unrecognised: true,
                     keys: ((.spec.selector | if type == "object" then keys else [] end)) } end
            ),
            retention: (.spec.retention // {}),
            # The snapshot retention the policy declares: the policy-level one,
            # else the first action-level one; null when it declares none.
            snapshotRetentionEffective: (
              if (.spec.retention and (.spec.retention | length) > 0) then .spec.retention
              elif ([.spec.actions[]? | select(.snapshotRetention and (.snapshotRetention | length) > 0)] | length) > 0 then
                ([.spec.actions[]? | select(.snapshotRetention and (.snapshotRetention | length) > 0) | .snapshotRetention] | first)
              else null end),
            # Take the first export action retention, or null. Must NOT be a
            # bare generator: (.spec.actions[] | select(...)) yields nothing
            # for policies without an export action, which makes the whole
            # object construction empty and silently drops those policies from
            # `items` (count/items mismatch). Wrapping in [] + .[0] keeps one
            # value (null when absent) and de-duplicates multi-export policies.
            # Kept for backward compatibility; `exports` below is authoritative
            # once a policy has more than one export action (Kasten 9.0).
            exportRetention: ([.spec.actions[]? | select(.action == "export") | .retention] | .[0] // null),
            # Full per-destination export view (#kasten-v9). Kasten 9.0
            # additional export allows two export actions on one policy, each
            # with its own profile, frequency and retention.
            exports: [.spec.actions[]? | select(.action == "export") | {
              profile: (.exportParameters.profile.name // null),
              frequency: (.exportParameters.frequency // null),
              retention: (.retention // null),
              exportData: (.exportParameters.exportData.enabled // null),
              # blockModeProfile = send volume snapshot data to a Veeam
              # Backup & Replication repository while metadata goes to the
              # profile above (VBR metadata support, Kasten 9.0).
              blockModeProfile: (.exportParameters.blockModeProfile.name // null),
              metadataOnly: (.exportParameters.exportData.enabled == false)
            }],
            presetRef: .spec.presetRef.name
          # #51: covers every policy here, system DR/reports policies included
          # (policyAnalysis.summary.pausedCount is the app-policies-only twin
          # of this same field, used by coverage and redundant-pair checks).
          } + paused_state($policyPausedSchemaStatus)
        )) as $policyItemsOut |
        {
          count: ($policies.items | length),
          appCount: $policiesAppCount,
          systemCount: $policiesSystemCount,
          withExport: $policiesWithExport,
          withPresets: $policiesWithPresets,
          # Kasten 9.0 additional export (Technical Preview): app policies with
          # more than one export destination (#kasten-v9).
          additionalExport: {
            count: $multiExportCount,
            items: $multiExportPolicies,
            sameProfileTwice: $multiExportSameProfile
          },
          pausedCount: ([$policyItemsOut[] | select(.pausedState == "paused")] | length),
          pausedSchemaStatus: $policyPausedSchemaStatus,
          items: $policyItemsOut
        }
      ),

      profiles: {
        # count is the raw CR total and spans both families. locationCount /
        # infraCount are the numbers that match the Kasten UI, which lists
        # Location and Infrastructure profiles on separate pages (#profile-kind).
        count: ($profiles.items | length),
        locationCount: $profileLocationCount,
        infraCount: $profileInfraCount,
        undeterminedCount: $profileUndeterminedCount,
        # immutableCount stays protectionPeriod-based for backward
        # compatibility; immutableCountTotal adds hardened VBR repositories.
        immutableCount: $immutableProfiles,
        immutableCountTotal: $immutableProfilesTotal,
        vbrCount: $vbrProfileCount,
        vbrHardenedCount: $vbrHardenedCount,
        veeamVaultCount: $veeamVaultProfileCount,
        items: [
          $profiles.items[] |
          # Bounded deep scan: the live CRD nesting differs from the published
          # schema (`locationSpec.type` vs `locationSpec.location.locationType`),
          # so probe by field name rather than by fixed path.
          ( [ .spec | .. | objects | (.objectStoreType? // empty) | select(. != null and . != "") ] | first ) as $storeType |
          ( [ .spec | .. | objects | (.locationType? // empty)  | select(. != null and . != "") ] | first ) as $locType |
          ( [ .spec | .. | objects | (.repoType? // empty)      | select(. != null and . != "") ] | first ) as $repoType |
          ( [ .spec | .. | objects | (.repoName? // empty)      | select(. != null and . != "") ] | first ) as $repoName |
          {
            name: .metadata.name,
            # "location" | "infrastructure" | "undetermined" (#profile-kind)
            profileType: profile_kind,
            backend: (
              # Broadened detection (#43), refined in v2.2.0 (#kasten-v9): the
              # SPECIFIC store type now wins over the generic location type.
              # Previously `locationSpec.type` was tested first, so every object
              # store reported the useless "ObjectStore" and the Veeam Vault
              # backends (VeeamVaultAzure / VeeamVaultAWS) — the ones that
              # actually carry immutability — were never named in the report.
              # "Undetermined" (not "Unknown") signals "could not classify",
              # not a collection failure.
              if .spec.infrastoreBlobStore then "S3"
              elif ($storeType // "") != "" then $storeType
              elif ($locType // "") != "" then $locType
              elif (.spec.locationSpec.type // "") != "" then .spec.locationSpec.type
              elif (.spec.type // "") != "" then .spec.type
              else "Undetermined"
              end
            ),
            locationType: ($locType // .spec.locationSpec.type // null),
            # VBR repository details (Kasten 9.0 can send metadata + snapshot
            # data to a single Veeam repository). repoType conveys immutability
            # (LinuxHardened, object lock); serverAddress is deliberately NOT
            # collected to keep infrastructure addresses out of the report.
            vbrRepoName: $repoName,
            vbrRepoType: $repoType,
            vbrImmutable: (($repoType // "") | test("hardened|objectlock|immutab"; "i")),
            region: (
              ( [ .spec | .. | objects | (.region? // empty) | select(. != null and . != "") ] | first ) // "N/A"
            ),
            endpoint: (
              ( [ .spec | .. | objects | (.endpoint? // empty) | select(. != null and . != "") ] | first ) // "N/A"
            ),
            protectionPeriod: (
              ( [ .spec | .. | objects | (.protectionPeriod? // empty) | select(. != null and . != "") ] | first )
            )
          }
        ]
      }
    }
KDL_REPORT_EOF
} > "$REPORT_PROGRAM"
  jq -n \
    --arg kdlVersion "$KDL_VERSION" \
    --argjson discoveryDuration "$DISCOVERY_ELAPSED" \
    --arg immutabilityProtectionPeriod "$PROTECTION_PERIOD_RAW" \
    --argjson policiesAppCount "$APP_POLICY_COUNT" \
    --argjson policiesSystemCount "$SYSTEM_POLICY_COUNT" \
    --arg catchallPolicies "$CATCHALL_POLICIES" \
    --arg labelSelectorPolicies "$COMPLEX_SELECTOR_POLICIES" \
    --slurpfile protectedNamespaces "$TEMP_DIR/protectedNamespaces.json" \
    --argjson prometheusPodsRunning "${PROMETHEUS_RUNNING:-0}" \
    --arg vmCrdExists "$VM_CRD_EXISTS" \
    --argjson bpCatalog "$(printf '%s\n' "$BP_CATALOG_TABLE" | jq -Rcn '[inputs | select(length > 0) | split("|") | {key: .[0], severity: (.[1] | split(":")[0])} + (if (.[1] | startswith("value-dependent:")) then {baseSeverity: (.[1] | split(":")[1])} else {} end) + {label: .[2], doc: .[3]} + (if ((.[4] // "") != "") then {rule: .[4]} else {} end)]')" \
    --arg schemaVersion "$KDL_SCHEMA_VERSION" \
    --arg generatedAt "$GENERATED_AT" \
    --arg platform "$PLATFORM" \
    --arg version "$KASTEN_VERSION" \
    --arg kastenMajorMinor "${KASTEN_MAJOR_MINOR:-}" \
    --arg kdlKastenTestedMax "$KDL_KASTEN_TESTED_MAX" \
    --arg kastenNewerThanTested "$KASTEN_NEWER_THAN_TESTED" \
    --argjson rbacLimited "$RBAC_LIMITED_JSON" \
    --argjson schemaDrift "$SCHEMA_DRIFT_JSON" \
    --slurpfile profilesArr "$TEMP_DIR/profiles_clean.json" \
    --slurpfile policiesArr "$TEMP_DIR/policies_clean.json" \
    --arg immutability "$IMMUTABILITY" \
    --argjson immutabilityDays "${IMMUTABILITY_DAYS:-0}" \
    --slurpfile immutableProfiles "$TEMP_DIR/immutableProfiles.json" \
    --argjson immutableProfilesTotal "$IMMUTABLE_PROFILES_TOTAL" \
    --argjson vbrProfileCount "$VBR_PROFILE_COUNT" \
    --argjson vbrHardenedCount "$VBR_HARDENED_COUNT" \
    --argjson veeamVaultProfileCount "$VEEAM_VAULT_PROFILE_COUNT" \
    --argjson allNs "$ALL_NS_POLICIES" \
    --argjson policiesWithExport "$POLICIES_WITH_EXPORT" \
    --argjson policiesWithActiveExport "$POLICIES_WITH_ACTIVE_EXPORT" \
    --argjson multiExportCount "$MULTI_EXPORT_COUNT" \
    --argjson multiExportSameProfileCount "$MULTI_EXPORT_SAME_PROFILE_COUNT" \
    --slurpfile multiExportPolicies "$TEMP_DIR/multiExportPolicies.json" \
    --slurpfile multiExportSameProfile "$TEMP_DIR/multiExportSameProfile.json" \
    --argjson policiesWithPresets "$POLICIES_WITH_PRESETS" \
    --argjson pods "$PODS" \
    --argjson podsRunning "$PODS_RUNNING" \
    --argjson podsReady "$PODS_READY" \
    --argjson totalActions "$TOTAL_ACTIONS" \
    --argjson completedActions "$COMPLETED_ACTIONS" \
    --argjson failedActions "$FAILED_ACTIONS" \
    --argjson finishedActions "$FINISHED_ACTIONS" \
    --argjson backupActionsTotal "$BACKUP_ACTIONS_TOTAL" \
    --argjson backupActionsCompleted "$BACKUP_ACTIONS_COMPLETED" \
    --argjson backupActionsFailed "$BACKUP_ACTIONS_FAILED" \
    --argjson exportActionsTotal "$EXPORT_ACTIONS_TOTAL" \
    --argjson exportActionsCompleted "$EXPORT_ACTIONS_COMPLETED" \
    --argjson exportActionsFailed "$EXPORT_ACTIONS_FAILED" \
    --argjson restoreActionsTotal "$RESTORE_ACTIONS_TOTAL" \
    --argjson restoreActionsCompleted "$RESTORE_ACTIONS_COMPLETED" \
    --argjson restoreActionsFailed "$RESTORE_ACTIONS_FAILED" \
    --argjson restoreActionsRunning "$RESTORE_ACTIONS_RUNNING" \
    --argjson restoreActionsOther "$RESTORE_ACTIONS_OTHER" \
    --slurpfile restoreActionsRecent "$TEMP_DIR/restoreActionsRecent.json" \
    --argjson restorePoints "$RESTORE_POINTS_COUNT" \
    --arg successRate "$SUCCESS_RATE" \
    --argjson totalPvcs "$TOTAL_PVCS" \
    --arg totalCapacity "$TOTAL_CAPACITY_GB" \
    --slurpfile snapshotData "$TEMP_DIR/snapshotData.json" \
    --arg exportStorage "$EXPORT_STORAGE_DISPLAY" \
    --argjson exportStorageBytes "$EXPORT_PHYSICAL_BYTES" \
    --argjson exportLogicalBytes "$EXPORT_LOGICAL_BYTES" \
    --arg exportDataSource "$EXPORT_DATA_SOURCE" \
    --arg dedupRatio "$DEDUP_RATIO" \
    --arg dedupDisplay "$DEDUP_DISPLAY" \
    --slurpfile licenseBlock "$TEMP_DIR/licenseBlock.json" \
    --argjson kdrEnabled "$KDR_ENABLED" \
    --arg kdrStatus "$KDR_STATUS" \
    --arg kdrMode "$KDR_MODE" \
    --arg kdrFrequency "$KDR_FREQUENCY" \
    --arg kdrProfile "$KDR_PROFILE" \
    --arg kdrLastRunState "$KDR_LAST_RUN_STATE" \
    --arg kdrLastSuccessfulRun "$KDR_LAST_SUCCESS_TS" \
    --arg kdrLocalSnapshot "$KDR_LOCAL_SNAPSHOT" \
    --arg kdrExportCatalog "$KDR_EXPORT_CATALOG" \
    --arg kdrQuickMode "$KDR_QUICK_MODE" \
    --argjson presetCount "$PRESETS_COUNT_JSON" \
    --arg presetsReason "$PRESETS_REASON" \
    --slurpfile presets "$TEMP_DIR/presets.json" \
    --arg presetsStatus "$PRESETS_STATUS" \
    --argjson presetsUnreadable "$PRESETS_UNREADABLE" \
    --argjson blueprintCount "$BLUEPRINT_COUNT" \
    --slurpfile blueprints "$TEMP_DIR/blueprints.json" \
    --argjson bindingCount "$BINDING_COUNT" \
    --slurpfile bindings "$TEMP_DIR/bindings.json" \
    --argjson transformsetCount "$TRANSFORMSET_COUNT" \
    --slurpfile transformsets "$TEMP_DIR/transformsets.json" \
    --arg prometheusEnabled "$PROMETHEUS_ENABLED" \
    --arg promRemoteWriteEnabled "$PROM_REMOTE_WRITE_ENABLED" \
    --arg promRemoteWriteSource "$PROM_CM_NAME" \
    --arg bpDr "$BP_DR_STATUS" \
    --arg bpImmutability "$BP_IMMUTABILITY_STATUS" \
    --arg bpPresets "$BP_PRESETS_STATUS" \
    --arg bpMonitoring "$BP_MONITORING_STATUS" \
    --arg bpResources "$BP_RESOURCES_STATUS" \
    --arg bpCoverage "$BP_COVERAGE_STATUS" \
    --slurpfile policyLastRun "$TEMP_DIR/policyLastRun.json" \
    --argjson avgDuration "$AVG_DURATION" \
    --argjson minDuration "$MIN_DURATION" \
    --argjson maxDuration "$MAX_DURATION" \
    --argjson durationSampleCount "$DURATION_SAMPLE_COUNT" \
    --argjson runstatsSystemExcluded "$RUNSTATS_SYSTEM_EXCLUDED" \
    --argjson runstatsUnknownAttribution "$RUNSTATS_UNKNOWN_ATTRIBUTION" \
    --argjson runstatsScopedPolicyCount "$RUNSTATS_SCOPED_POLICY_COUNT" \
    --slurpfile policyRunPhaseStats "$TEMP_DIR/policyRunPhaseStats.json" \
    --slurpfile unprotectedNs "$TEMP_DIR/unprotectedNs.json" \
    --argjson unprotectedCount "$UNPROTECTED_COUNT" \
    --slurpfile unprotectedBreakdown "$TEMP_DIR/unprotectedBreakdown.json" \
    --arg hasCatchallPolicy "$HAS_CATCHALL_POLICY" \
    --arg protectionStatus "$PROTECTION_STATUS" \
    --slurpfile protectionUnresolvedPolicies "$TEMP_DIR/protectionUnresolved.json" \
    --argjson protectionUnresolvedCount "$PROTECTION_UNRESOLVED_COUNT" \
    --slurpfile protectionNonStandard "$TEMP_DIR/protectionNonStandard.json" \
    --argjson protectionNonStandardCount "$PROTECTION_NONSTANDARD_COUNT" \
    --slurpfile nsInventory "$TEMP_DIR/nsInventory.json" \
    --slurpfile k10ClusterRoles "$TEMP_DIR/k10ClusterRoles.json" \
    --slurpfile k10ClusterRoleBindings "$TEMP_DIR/k10ClusterRoleBindings.json" \
    --slurpfile k10Roles "$TEMP_DIR/k10Roles.json" \
    --slurpfile k10RoleBindings "$TEMP_DIR/k10RoleBindings.json" \
    --slurpfile k10RbacSubjects "$TEMP_DIR/k10RbacSubjects.json" \
    --argjson rbacSubjectsTotal "$RBAC_SUBJECTS_TOTAL" \
    --argjson rbacUsers "$RBAC_USERS" \
    --argjson rbacGroups "$RBAC_GROUPS" \
    --argjson rbacSAs "$RBAC_SAS" \
    --arg clusterRolesAccessible "$CLUSTERROLES_RBAC_ACCESSIBLE" \
    --arg crbAccessible "$CRB_RBAC_ACCESSIBLE" \
    --arg rolesAccessible "$ROLES_RBAC_ACCESSIBLE" \
    --arg rbAccessible "$RB_RBAC_ACCESSIBLE" \
    --arg rbacFullyAccessible "$RBAC_FULLY_ACCESSIBLE" \
    --slurpfile effectiveRpo "$TEMP_DIR/effectiveRpo.json" \
    --argjson rpoTotal "$RPO_TOTAL" \
    --argjson rpoWithFreq "$RPO_WITH_FREQ" \
    --argjson rpoWithSamples "$RPO_WITH_SAMPLES" \
    --argjson rpoInDrift "$RPO_IN_DRIFT" \
    --argjson rpoPausedCount "$RPO_PAUSED_COUNT" \
    --slurpfile policyAnalysis "$TEMP_DIR/policyAnalysis.json" \
    --arg policyPausedSchemaStatus "$POLICY_PAUSED_SCHEMA_STATUS" \
    --argjson ransomImmut "$RANSOM_IMMUT" \
    --argjson ransomImmutMax "$RANSOM_IMMUT_MAX" \
    --argjson ransomExport "$RANSOM_EXPORT" \
    --argjson ransomExportMax "$RANSOM_EXPORT_MAX" \
    --argjson ransomExportAssessed "$RANSOM_EXPORT_ASSESSED" \
    --argjson ransomAuth "$RANSOM_AUTH" \
    --argjson ransomAuthMax "$RANSOM_AUTH_MAX" \
    --argjson ransomDr "$RANSOM_DR" \
    --argjson ransomDrMax "$RANSOM_DR_MAX" \
    --argjson ransomAudit "$RANSOM_AUDIT" \
    --argjson ransomAuditMax "$RANSOM_AUDIT_MAX" \
    --argjson ransomKms "$RANSOM_KMS" \
    --argjson ransomKmsMax "$RANSOM_KMS_MAX" \
    --argjson ransomNetpol "$RANSOM_NETPOL" \
    --argjson ransomNetpolMax "$RANSOM_NETPOL_MAX" \
    --argjson ransomTls "$RANSOM_TLS" \
    --argjson ransomTlsMax "$RANSOM_TLS_MAX" \
    --argjson ransomTotal "$RANSOM_TOTAL" \
    --argjson ransomMaxTotal "$RANSOM_MAX_TOTAL" \
    --arg ransomGrade "$RANSOM_GRADE" \
    --arg ransomBiggestGap "$RANSOM_BIGGEST_GAP" \
    --argjson ransomBiggestGapPoints "$RANSOM_BIGGEST_GAP_POINTS" \
    --slurpfile profileTlsSkipped "$TEMP_DIR/profileTlsSkipped.json" \
    --argjson profileTlsSkippedCount "$PROFILE_TLS_SKIPPED_COUNT" \
    --slurpfile k10Resources "$TEMP_DIR/k10Resources.json" \
    --slurpfile k10Deployments "$TEMP_DIR/k10Deployments.json" \
    --argjson k10ContainersTotal "$K10_CONTAINERS_TOTAL" \
    --argjson k10ContainersWithLimits "$K10_CONTAINERS_WITH_LIMITS" \
    --argjson k10ContainersWithoutLimits "$K10_CONTAINERS_WITHOUT_LIMITS" \
    --arg catalogSize "$CATALOG_SIZE" \
    --arg catalogPvcName "$CATALOG_PVC_NAME" \
    --arg catalogFreePercent "$CATALOG_FREE_PERCENT" \
    --arg catalogUsedPercent "$CATALOG_USED_PERCENT" \
    --slurpfile orphanedRp "$TEMP_DIR/orphanedRp.json" \
    --argjson orphanedRpCount "$ORPHANED_RP_COUNT" \
    --arg orphanedRpStatus "$ORPHANED_RP_STATUS" \
    --argjson crpRead "$CRP_READ" \
    --argjson crpListed "$CRP_LISTED" \
    --argjson rpUnattributableCount "$RP_UNATTRIBUTABLE_COUNT" \
    --argjson rpImportedCount "$RP_IMPORTED_COUNT" \
    --argjson rpUnverifiableCount "$ORPHANED_RP_UNVERIFIABLE_COUNT" \
    --argjson policyCollection "$(_safe_arg "$POLICY_COLLECTION_JSON" '{"mode":"k10-only","partial":true,"namespaceSource":"none","namespacesAttempted":1,"namespacesRead":0,"namespacesDenied":[],"namespacesNotAttempted":0}')" \
    --argjson protectionPolicySetPartial "$PROTECTION_POLICY_SET_PARTIAL" \
    --slurpfile residualSnapshots "$TEMP_DIR/residualSnapshots.json" \
    --slurpfile residualExpiry "$TEMP_DIR/residualExpiry.json" \
    --argjson residualSnapManualNoExpiry "$RESIDUAL_SNAP_MANUAL_NOEXP_COUNT" \
    --argjson residualSnapManualExpired "$RESIDUAL_SNAP_MANUAL_EXPIRED_COUNT" \
    --argjson residualSnapManualExpires "$RESIDUAL_SNAP_MANUAL_EXPIRES_COUNT" \
    --argjson residualSnapManualUnknown "$RESIDUAL_SNAP_MANUAL_UNKNOWN_COUNT" \
    --argjson residualSnapK10Dr "$RESIDUAL_SNAP_K10_DR_COUNT" \
    --argjson residualThresholdDays "$RESIDUAL_SNAPSHOT_THRESHOLD_DAYS" \
    --arg residualSnapStatus "$RESIDUAL_SNAP_STATUS" \
    --argjson residualSnapListed "$RESIDUAL_SNAP_LISTED" \
    --argjson residualSnapLocal "$RESIDUAL_SNAP_LOCAL_COUNT" \
    --argjson residualSnapImported "$RESIDUAL_SNAP_IMPORTED_COUNT" \
    --argjson residualSnapCount "$RESIDUAL_SNAP_COUNT" \
    --argjson residualSnapUnretained "$RESIDUAL_SNAP_UNRETAINED_COUNT" \
    --argjson residualSnapOnDemand "$RESIDUAL_SNAP_ONDEMAND_COUNT" \
    --argjson residualSnapPolicyDeleted "$RESIDUAL_SNAP_POLICY_DELETED_COUNT" \
    --argjson residualSnapUnbound "$RESIDUAL_SNAP_UNBOUND_COUNT" \
    --argjson residualSnapOverRetention "$RESIDUAL_SNAP_OVER_RETENTION_COUNT" \
    --argjson residualSnapRetained "$RESIDUAL_SNAP_RETAINED_COUNT" \
    --argjson residualSnapUnverifiable "$RESIDUAL_SNAP_UNVERIFIABLE_COUNT" \
    --argjson residualSnapRetentionUnknown "$RESIDUAL_SNAP_RETENTION_UNKNOWN_COUNT" \
    --argjson residualSnapUnknownAge "$RESIDUAL_SNAP_UNKNOWN_AGE_COUNT" \
    --argjson residualSnapOldestUnret "$RESIDUAL_SNAP_OLDEST_UNRET_DAYS" \
    --argjson residualSnapBytes "$RESIDUAL_SNAP_BYTES" \
    --argjson residualSnapSizeUnknown "$RESIDUAL_SNAP_SIZE_UNKNOWN_COUNT" \
    --arg mcRole "$MC_ROLE" \
    --argjson mcClusterCount "${MC_CLUSTER_COUNT:-0}" \
    --arg mcPrimaryName "${MC_PRIMARY_NAME:-}" \
    --arg mcClusterId "${MC_CLUSTER_ID:-}" \
    --arg virtPlatform "$VIRT_PLATFORM" \
    --arg virtVersion "$VIRT_VERSION" \
    --argjson totalVms "$TOTAL_VMS" \
    --argjson vmsRunning "$VMS_RUNNING" \
    --argjson vmsStopped "$VMS_STOPPED" \
    --argjson vmPolicyCount "$VM_POLICY_COUNT" \
    --argjson vmPolicyRefCount "$VM_POLICY_REF_COUNT" \
    --argjson vmPolicyLabelCount "$VM_POLICY_LABEL_COUNT" \
    --argjson protectedVmCount "$PROTECTED_VM_COUNT" \
    --argjson unprotectedVmCount "$UNPROTECTED_VM_COUNT" \
    --argjson protectedVmExplicit "$PROTECTED_VM_COUNT_EXPLICIT" \
    --argjson vmProtectedByVmPolicy "$VM_PROTECTED_BY_VM_POLICY" \
    --argjson vmCoveredByNsPolicy "$VM_COVERED_BY_NS_POLICY" \
    --arg vmHasWildcards "$VM_HAS_WILDCARDS" \
    --arg vmProtectionNote "$VM_PROTECTION_NOTE" \
    --argjson vmRestorePoints "$VM_RESTORE_POINTS" \
    --slurpfile vmRpConsistency "$TEMP_DIR/vmRpConsistency.json" \
    --slurpfile unprotectedVmList "$TEMP_DIR/unprotectedVmList.json" \
    --argjson vmsFreezeDisabled "$VMS_FREEZE_DISABLED" \
    --arg freezeTimeout "$FREEZE_TIMEOUT" \
    --arg vmSnapshotConcurrency "$VM_SNAPSHOT_CONCURRENCY" \
    --slurpfile vmDetails "$TEMP_DIR/vmDetails.json" \
    --slurpfile vmPolicyDetails "$TEMP_DIR/vmPolicyDetails.json" \
    --arg bpVmProtection "$BP_VM_PROTECTION_STATUS" \
    --arg bpVmConsistency "$BP_VM_CONSISTENCY_STATUS" \
    --arg helmValuesSource "$HELM_VALUES_SOURCE" \
    --arg authMethod "$AUTH_METHOD" \
    --arg authDetails "$AUTH_DETAILS" \
    --arg encryptionProvider "$ENCRYPTION_PROVIDER" \
    --arg encryptionDetails "$ENCRYPTION_DETAILS" \
    --arg fipsEnabled "$FIPS_ENABLED" \
    --arg netpolEnabled "$NETPOL_ENABLED" \
    --arg auditEnabled "$AUDIT_ENABLED" \
    --arg auditTargets "$AUDIT_TARGETS" \
    --arg customCa "${CUSTOM_CA:-}" \
    --arg dashboardAccess "$DASHBOARD_ACCESS" \
    --arg dashboardHost "${DASHBOARD_HOST:-}" \
    --arg limCsiSnap "$LIM_CSI_SNAP" \
    --arg limExports "$LIM_EXPORTS" \
    --arg limExportsAct "$LIM_EXPORTS_ACT" \
    --arg limRestores "$LIM_RESTORES" \
    --arg limRestoresAct "$LIM_RESTORES_ACT" \
    --arg limVmSnap "$LIM_VM_SNAP" \
    --arg limGvb "$LIM_GVB" \
    --arg limExecReplicas "$LIM_EXEC_REPLICAS" \
    --arg limExecThreads "$LIM_EXEC_THREADS" \
    --arg limWlSnap "$LIM_WL_SNAP" \
    --arg limWlRestore "$LIM_WL_RESTORE" \
    --arg limVolRetires "$LIM_VOL_RETIRES" \
    --arg toBpBackup "$TO_BP_BACKUP" \
    --arg toBpRestore "$TO_BP_RESTORE" \
    --arg toBpHooks "$TO_BP_HOOKS" \
    --arg toBpDelete "$TO_BP_DELETE" \
    --arg toWorker "$TO_WORKER" \
    --arg toJob "$TO_JOB" \
    --arg toCsiSnapCreate "$TO_CSI_SNAP_CREATE" \
    --arg toCsiSnapReady "$TO_CSI_SNAP_READY" \
    --arg dsUploads "$DS_UPLOADS" \
    --arg dsDownloads "$DS_DOWNLOADS" \
    --arg dsBlkUploads "$DS_BLK_UPLOADS" \
    --arg dsBlkDownloads "$DS_BLK_DOWNLOADS" \
    --arg dsContentCache "$DS_CONTENT_CACHE" \
    --arg dsMetadataCache "$DS_METADATA_CACHE" \
    --slurpfile excludedApps "$TEMP_DIR/excludedApps.json" \
    --argjson excludedAppsCount "$EXCLUDED_APPS_COUNT" \
    --slurpfile policyExclusions "$TEMP_DIR/policyExclusions.json" \
    --argjson policyExclusionsCount "$POLICY_EXCLUSIONS_COUNT" \
    --arg gvbSidecar "$GVB_SIDECAR" \
    --arg scRunAsUser "$SC_RUN_AS_USER" \
    --arg scFsGroup "$SC_FS_GROUP" \
    --arg persistSize "$PERSIST_SIZE" \
    --arg persistCatalog "$PERSIST_CATALOG" \
    --arg persistJobs "$PERSIST_JOBS" \
    --arg persistLogging "$PERSIST_LOGGING" \
    --arg persistMetering "$PERSIST_METERING" \
    --arg persistSc "$PERSIST_SC" \
    --arg gcKeepMax "$GC_KEEP_MAX" \
    --arg gcPeriod "$GC_PERIOD" \
    --arg clusterNameSetting "${CLUSTER_NAME:-}" \
    --arg logLevelSetting "$LOG_LEVEL" \
    --arg sccCreated "$SCC_CREATED" \
    --arg vapEnabled "$VAP_ENABLED" \
    --argjson nonDefaultCount "$NON_DEFAULT_COUNT" \
    --arg nonDefaultItems "$NON_DEFAULT_ITEMS" \
    --arg bpAuth "$BP_AUTH_STATUS" \
    --arg bpEncryption "$BP_ENCRYPTION_STATUS" \
    --arg bpAudit "$BP_AUDIT_STATUS" \
    --arg k8sServerVersion "$K8S_SERVER_VERSION" \
    --arg k8sDistribution "$K8S_DISTRIBUTION" \
    --slurpfile failedActionsTop5 "$TEMP_DIR/failedActionsTop5.json" \
    --argjson failedActionsTop5Count "$FAILED_ACTIONS_TOP5_COUNT" \
    --arg failedActionsStatus "$FAILED_ACTIONS_TOP5_STATUS" \
    --argjson failedActionsTotal "$FAILED_ACTIONS_ALL_COUNT" \
    --slurpfile stuckActions "$TEMP_DIR/stuckActions.json" \
    --argjson stuckActionsCount "$STUCK_ACTIONS_COUNT" \
    --argjson stuckHoursThreshold "$STUCK_HOURS_THRESHOLD" \
    --slurpfile nsProtectionStatus "$TEMP_DIR/nsProtectionStatus.json" \
    --argjson nsProtectionTotal "$NS_PROTECTION_TOTAL" \
    --argjson nsStaleCount "$NS_STALE_COUNT" \
    --argjson nsNeverBackedUp "$NS_NEVER_BACKED_UP" \
    --argjson staleDaysThreshold "$STALE_DAYS_THRESHOLD" \
    --slurpfile rpByNamespaceTop5 "$TEMP_DIR/rpByNamespaceTop5.json" \
    --slurpfile profileValidation "$TEMP_DIR/profileValidation.json" \
    --argjson profileFailedCount "$PROFILE_FAILED_COUNT" \
    --arg reportsPolicyExists "$REPORTS_POLICY_EXISTS" \
    --arg reportsPolicyFrequency "$REPORTS_POLICY_FREQUENCY" \
    --arg reportsPolicyLastState "$REPORTS_POLICY_LAST_RUN_STATE" \
    --arg reportsPolicyLastTs "$REPORTS_POLICY_LAST_RUN_TS" \
    --argjson reportActionsCount "$REPORT_ACTIONS_COUNT" \
    --argjson scCount "$SC_COUNT" \
    --argjson scDefaultCount "$SC_DEFAULT_COUNT" \
    --arg scRbacOk "$SC_RBAC_OK" \
    --slurpfile scSummary "$TEMP_DIR/scSummary.json" \
    --argjson vscCount "$VSC_COUNT" \
    --argjson vscDefaultCount "$VSC_DEFAULT_COUNT" \
    --arg vscRbacOk "$VSC_RBAC_OK" \
    --slurpfile vscSummary "$TEMP_DIR/vscSummary.json" \
    --slurpfile csiDriversWithoutVsc "$TEMP_DIR/csiDriversWithoutVsc.json" \
    --argjson csiDriversWithoutVscCount "$CSI_DRIVERS_WITHOUT_VSC_COUNT" \
    --slurpfile inTreeProvisioners "$TEMP_DIR/inTreeProvisioners.json" \
    --argjson inTreeProvisionerCount "$IN_TREE_PROVISIONER_COUNT" \
    --slurpfile unknownProvisioners "$TEMP_DIR/unknownProvisioners.json" \
    --argjson unknownProvisionerCount "$UNKNOWN_PROVISIONER_COUNT" \
    --slurpfile provisionerClasses "$TEMP_DIR/provisionerClasses.json" \
    --arg csiDriverRbacOk "$CSIDRIVER_RBAC_OK" \
    --argjson importPolicyCount "$IMPORT_POLICY_COUNT" \
    --slurpfile importPolicies "$TEMP_DIR/importPolicies.json" \
    --slurpfile policiesNoExportList "$TEMP_DIR/policiesNoExportList.json" \
    --argjson policiesNoExportCount "$POLICIES_NO_EXPORT_COUNT" \
    --slurpfile highSnapPolicies "$TEMP_DIR/highSnapPolicies.json" \
    --argjson highSnapCount "$HIGH_SNAP_COUNT" \
    --slurpfile zeroSnapPolicies "$TEMP_DIR/zeroSnapPolicies.json" \
    --argjson zeroSnapCount "$ZERO_SNAP_COUNT" \
    --slurpfile exportNoRetentionPolicies "$TEMP_DIR/exportNoRetentionPolicies.json" \
    --argjson exportNoRetentionCount "$EXPORT_NO_RETENTION_COUNT" \
    --arg skipHelm "$([ "$SKIP_HELM" = true ] && echo true || echo false)" \
    --arg bpSnapRetentionHigh "$BP_SNAP_RETENTION_HIGH_STATUS" \
    --arg bpSnapRetentionZero "$BP_SNAP_RETENTION_ZERO_STATUS" \
    --arg bpExportRetention "$BP_EXPORT_RETENTION_STATUS" \
    --arg bpClusterScoped "$BP_CLUSTER_SCOPED_STATUS" \
    --arg bpNoExport "$BP_NO_EXPORT_STATUS" \
    --arg bpK10PvcAccess "$BP_K10_PVC_ACCESS_STATUS" \
    --arg bpStorageRepo "$BP_STORAGE_REPO_STATUS" \
    --arg bpResidualSnapshots "$BP_RESIDUAL_SNAPSHOTS_STATUS" \
    --slurpfile k10InfraVolumes "$TEMP_DIR/k10InfraVolumes.json" \
    --slurpfile k10InfraVolumeFindings "$TEMP_DIR/k10InfraVolumeFindings.json" \
    --slurpfile k10InfraVolumesExcluded "$TEMP_DIR/k10InfraVolumesExcluded.json" \
    --arg k10PvcSource "$K10_PVC_SOURCE" \
    --arg k10Namespace "$NAMESPACE" \
    --argjson k10PvcTotal "$K10_PVC_TOTAL" \
    --argjson k10PvcRwxCount "$K10_PVC_RWX_COUNT" \
    --argjson k10PvcSharedFsCount "$K10_PVC_SHARED_FS_COUNT" \
    --argjson k10PvcUnknownScCount "$K10_PVC_UNKNOWN_SC_COUNT" \
    --argjson k10PvcUnknownBackendCount "$K10_PVC_UNKNOWN_BACKEND_COUNT" \
    --argjson k10PvcExcludedCount "$K10_PVC_EXCLUDED_COUNT" \
    --arg k10PvcScope "$K10_PVC_SCOPE" \
    --argjson profileLocationCount "$PROFILE_LOCATION_COUNT" \
    --argjson profileInfraCount "$PROFILE_INFRA_COUNT" \
    --argjson profileUndeterminedCount "$PROFILE_UNDETERMINED_COUNT" \
    --slurpfile storageRepoMaintenance "$TEMP_DIR/storageRepoMaintenance.json" \
    --argjson storageRepoCount "$STORAGE_REPO_COUNT" \
    --argjson storageRepoStaleCount "$STORAGE_REPO_STALE_COUNT" \
    --argjson storageRepoFailingCount "$STORAGE_REPO_FAILING_COUNT" \
    --argjson storageRepoFailingStaleCount "$STORAGE_REPO_FAILING_STALE_COUNT" \
    --argjson storageRepoOverdueCount "$STORAGE_REPO_OVERDUE_COUNT" \
    --argjson storageRepoOkCount "$STORAGE_REPO_OK_COUNT" \
    --argjson storageRepoIdleCount "$STORAGE_REPO_IDLE_COUNT" \
    --argjson storageRepoIdleStrandedCount "$STORAGE_REPO_IDLE_STRANDED_COUNT" \
    --argjson storageRepoStrandedFloor "$STORAGE_REPO_STRANDED_FLOOR" \
    --argjson storageRepoEstateBytes "$STORAGE_REPO_ESTATE_BYTES" \
    --argjson storageRepoInactiveCount "$STORAGE_REPO_INACTIVE_COUNT" \
    --argjson storageRepoUnusedCount "$STORAGE_REPO_UNUSED_COUNT" \
    --argjson storageRepoUnusedReadOnlyCount "$STORAGE_REPO_UNUSED_READONLY_COUNT" \
    --argjson storageRepoActiveFailingCount "$STORAGE_REPO_ACTIVE_FAILING_COUNT" \
    --argjson storageRepoActiveRetainedCount "$STORAGE_REPO_ACTIVE_RETAINED_COUNT" \
    --argjson storageRepoActiveRetainedUncountedCount "$STORAGE_REPO_ACTIVE_RETAINED_UNCOUNTED_COUNT" \
    --argjson storageRepoActiveUnverifiedCount "$STORAGE_REPO_ACTIVE_UNVERIFIED_COUNT" \
    --argjson storageRepoActiveExpiringCount "$STORAGE_REPO_ACTIVE_EXPIRING_COUNT" \
    --argjson srRpcArtRequested "$SR_RPC_ART_REQUESTED" \
    --argjson srRpcArtRead "$SR_RPC_ART_READ" \
    --argjson storageRepoActiveWrittenCount "$STORAGE_REPO_ACTIVE_WRITTEN_COUNT" \
    --argjson storageRepoQuietCountZeroCount "$STORAGE_REPO_QUIET_COUNT_ZERO_COUNT" \
    --argjson storageRepoQuietUnreachableCount "$STORAGE_REPO_QUIET_UNREACHABLE_COUNT" \
    --argjson storageRepoQuietNoRetainerCount "$STORAGE_REPO_QUIET_NO_RETAINER_COUNT" \
    --argjson storageRepoQuietNoRestorePointsCount "$STORAGE_REPO_QUIET_NO_RPS_COUNT" \
    --argjson storageRepoQuietFailingCount "$STORAGE_REPO_QUIET_FAILING_COUNT" \
    --argjson storageRepoFullyAssessed "$STORAGE_REPO_FULLY_ASSESSED" \
    --argjson storageRepoQuietNeverWrittenCount "$STORAGE_REPO_FAILING_NEVERWRITTEN_COUNT" \
    --argjson storageRepoQuietIdleCount "$STORAGE_REPO_FAILING_IDLE_COUNT" \
    --argjson storageRepoQuietOrphanCount "$STORAGE_REPO_FAILING_ORPHAN_COUNT" \
    --argjson storageRepoInactiveThresholdDays "$STORAGE_REPO_INACTIVE_THRESHOLD_DAYS" \
    --argjson storageRepoOrphanedCount "$STORAGE_REPO_ORPHANED_COUNT" \
    --argjson storageRepoOrphanedOwnerDeletedCount "$STORAGE_REPO_ORPHANED_OWNER_DELETED_COUNT" \
    --argjson storageRepoOrphanedStoppedCount "$STORAGE_REPO_ORPHANED_STOPPED_COUNT" \
    --argjson storageRepoOrphanedNsDeletedCount "$STORAGE_REPO_ORPHANED_NS_DELETED_COUNT" \
    --argjson storageRepoOrphanedNsRecreatedCount "$STORAGE_REPO_ORPHANED_NS_RECREATED_COUNT" \
    --argjson storageRepoProfileMismatchCount "$STORAGE_REPO_PROFILE_MISMATCH_COUNT" \
    --argjson storageRepoReadOnlyCount "$STORAGE_REPO_READONLY_COUNT" \
    --argjson storageRepoNeverRanCount "$STORAGE_REPO_NEVER_RAN_COUNT" \
    --argjson storageRepoNeverRanDueCount "$STORAGE_REPO_NEVER_RAN_DUE_COUNT" \
    --argjson storageRepoActiveNeverRanCount "$STORAGE_REPO_ACTIVE_NEVER_RAN_COUNT" \
    --argjson storageRepoNeverRanNotDueCount "$STORAGE_REPO_NEVER_RAN_NEW_COUNT" \
    --argjson storageRepoDisabledCount "$STORAGE_REPO_DISABLED_COUNT" \
    --argjson storageRepoUnknownCount "$STORAGE_REPO_UNKNOWN_COUNT" \
    --argjson storageRepoListed "$STORAGE_REPO_LISTED" \
    --arg storageRepoVerdictGloss "$SR_VERDICT_GLOSS" \
    --arg storageRepoVerdictDetail "$SR_VERDICT_DETAIL" \
    --arg storageRepoVerdictNotes "$SR_VERDICT_NOTES" \
    --argjson storageRepoSummary "$SR_SUMMARY_JSON" \
    --argjson storageRepoPreconditions "$SR_PRECONDITIONS_JSON" \
    --argjson storageRepoQuietDrBlockCount "${STORAGE_REPO_QUIET_DR_BLOCK_COUNT:-0}" \
    --argjson storageRepoQuietFeatureOffCount "${STORAGE_REPO_QUIET_FEATURE_OFF_COUNT:-0}" \
    -f "$REPORT_PROGRAM" > "$TEMP_DIR/kdl-report.json"

# A computation that fell back to an empty or zero value (a failed jq call) is published
# as NOT_ASSESSED with a reason, never as a clean zero: every output reads these keys.
# The status variables are set at the fallback sites (PA_STATUS, UNP_STATUS, PEX_STATUS,
# NSP_STATUS, VMC_STATUS, BRK_STATUS) and default to OK.
# The breakdown of the unprotected namespaces reads the policy exclusions: when they could
# not be computed (PEX_STATUS), or when the breakdown itself failed (BRK_STATUS), the figures
# derived from them (excludedByPolicy, deliberatelyExcluded, actionable, actionableNamespaces)
# are null, not the zero and the "everything is actionable" the fallbacks computed.
# shellcheck disable=SC2016  # jq program: $vars are jq variables
if ! jq -c --arg pa "${PA_STATUS:-OK}" --arg unp "${UNP_STATUS:-OK}" --arg pex "${PEX_STATUS:-OK}" \
     --arg nsp "${NSP_STATUS:-OK}" --arg vmc "${VMC_STATUS:-OK}" --arg brk "${BRK_STATUS:-OK}" '
    def st($s): {status: $s, reason: (if $s == "OK" then null else "the computation failed with a jq error; the values published here are placeholders, not a measurement" end)};
    .policyAnalysis += st($pa)
    # Empty policies and redundant pairs are judged on the policies that were read. When the
    # collection is partial and no application policy was read, "0 empty, 0 redundant" is the
    # absence of data, not a verified absence (the namespace-protection section already says so).
    | (if (.policyAnalysis.status == "OK") and (.policyCollection.partial == true) and ((.policies.appCount // 0) == 0)
       then .policyAnalysis += {status: "NOT_ASSESSED", reason: "the policy collection is partial and no application policy was read, so empty policies and redundant pairs cannot be judged"}
       else . end)
    | .coverage.unprotectedNamespaces += st($unp)
    | .k10Configuration.policyExclusions += st($pex)
    | .namespaceProtectionStatus += st($nsp)
    | .virtualization.protection += st($vmc)
    | (if $brk != "OK" then "the breakdown of the unprotected namespaces could not be computed because of a jq error, so how many are excluded and how many are actionable is unknown"
       elif $pex != "OK" then "the policy-level exclusions could not be computed, so how many unprotected namespaces they exclude and how many are actionable is unknown"
       else null end) as $bdr
    | .coverage.unprotectedBreakdown += (if $bdr == null then {status: "OK", reason: null}
        else {status: "NOT_ASSESSED", reason: $bdr, excludedByPolicy: null, deliberatelyExcluded: null,
              actionable: null, actionableNamespaces: null} end)' \
     "$TEMP_DIR/kdl-report.json" > "$TEMP_DIR/kdl-report.status.json"; then
  error "Could not record the status of the computations in the report (jq error)."
  exit 1
fi
mv "$TEMP_DIR/kdl-report.status.json" "$TEMP_DIR/kdl-report.json"

##############################################################################
# FINAL REPORT
##############################################################################
# One JSON, built above. --anonymize rewrites that JSON; the terminal text is
# then rendered from it, so every value printed below is a value of the report.
REPORT_JSON="$TEMP_DIR/kdl-report.json"
if [ "$ANONYMIZE" = true ]; then
  if ! anonymize_report "$TEMP_DIR/kdl-report.json" "$TEMP_DIR/kdl-anon.json"; then
    error "Anonymization failed: no report was written (the raw report is never emitted)."
    exit 1
  fi
  REPORT_JSON="$TEMP_DIR/kdl-anon.json"
fi

if [ "$MODE" = "json" ]; then
  if [ -n "$OUTPUT_FILE" ]; then
    cat "$REPORT_JSON" > "$OUTPUT_FILE"
    echo "Output written to $OUTPUT_FILE" >&2
  else
    cat "$REPORT_JSON" >&3
  fi
  exit 0
fi

##############################################################################
# HUMAN OUTPUT: a render of the JSON
##############################################################################
# The terminal report is a jq transformation of the final JSON (the program
# lives in this file so KDL.sh stays a single file; it goes through a file and
# jq -f, never through argv, because Linux caps one argument at 131072 bytes).
# The program emits colour MARKERS (@C_RED@ and so on), never escape sequences:
# the sed below turns them into the real escapes, or into nothing when colours
# are off (--no-color, --output FILE, stdout not a terminal), so the JSON and the
# text can never disagree on a number or a word.
RENDER_PROGRAM="$TEMP_DIR/kdl-render.jq"
{
  printf '%s\n' "$JQ_PRESET_LIB" "$JQ_POLICY_KEY_LIB"
  cat <<'KDL_RENDER_EOF'
def sec_header:
  "",
  "@C_BOLD@@C_BLUE@[SEARCH] Kasten Discovery Lite v\(.kdlVersion)@C_RESET@",
  "==============================",
  "Platform: \(.platform)",
  "Namespace: \(.k10InfraVolumes.namespace)",
  ("Kasten Version: \(.kastenVersion)"
    + (if .kastenCompatibility.newerThanValidated then
         " @C_YELLOW@[WARN] newer than KDL v\(.kdlVersion) validated range (up to \(.kastenCompatibility.validatedUpTo)) - verify new CRD fields@C_RESET@"
       else "" end)),
  "K8s Version: \(.cluster.kubernetesVersion) (\(.cluster.distribution))",
  ( (.kastenCompatibility.schemaDrift.status // "NOT_ASSESSED") as $st
    | (.kastenCompatibility.schemaDrift.summary // "NOT_ASSESSED") as $sm
    | if $st == "DRIFT" then "@C_YELLOW@[WARN] Kasten schema check: \($sm)@C_RESET@"
      else "Kasten schema check: \($sm)" end ),
  (if .collectionFlags.skipHelm then "@C_CYAN@Helm extraction: SKIPPED (--no-helm)@C_RESET@" else empty end);

def sec_license:
  .license as $l
  | "",
    "@C_BOLD@[LICENSE] License Information@C_RESET@",
    ( if $l.status == "NOT_FOUND" then
        "  @C_YELLOW@[WARN]  No license secret detected@C_RESET@"
      elif $l.status == "ERROR" then
        "  @C_YELLOW@[WARN]  License information could not be computed (jq error); this is NOT 'no license'@C_RESET@"
      else
        ($l.parseableCount // 0) as $parseable
        | (($l.unparseable | length) // 0) as $unparseable
        | "  Secrets found:    \($l.secretCount // 0) (\($parseable) parseable, \($unparseable) unparseable)",
          ( if $unparseable > 0 then
              ($l.unparseable[]? | "  Unparseable:      \(.secret) (\(.reason))")
            else empty end ),
          ( $l.licenses | to_entries[] | .key as $i | .value as $x |
            "\n  License #\($i + 1): \($x.secret)"
            + "\n    Customer:       \($x.customer)"
            + "\n    License ID:     \($x.id)"
            + "\n    Type:           \($x.type)"
            + "\n    Product:        \($x.product)"
            + "\n    Valid:          \($x.dateStart | sub("T.*"; "")) -> \($x.dateEnd | sub("T.*"; ""))"
              + (if $x.daysRemaining == null then "" else " (\($x.daysRemaining) days remaining)" end)
            + "\n    Status:         \($x.status)"
            + "\n    Node Limit:     \($x.nodes)"
            + "\n    Features:       \($x.features)" ),
          "",
          "  Node Limit Reconciliation:",
          "    From secrets:   \($l.nodeLimitAggregate.fromSecrets) (sum across \($parseable) license(s))",
          "    From Report CR: \($l.nodeLimitAggregate.fromReportCR // "n/a")",
          ( if $l.nodeLimitAggregate.mismatch == true then
              "    @C_YELLOW@[WARN]          Mismatch detected - K10 may apply internal caps or license\n                    logic not visible from the secret payload@C_RESET@"
            else empty end ),
          ( $l.nodeConsumption as $c
            | "",
              ( if $c.status == "NOT_ASSESSED" then
                  "  Node Consumption: @C_YELLOW@[INFO] not assessed (RBAC - node listing denied)@C_RESET@"
                elif $c.status == "EXCEEDED" then
                  "  Node Consumption: @C_RED@[FAIL] \($c.current) / \($c.limit) (EXCEEDED)@C_RESET@"
                else
                  "  Node Consumption: @C_GREEN@[OK] \($c.current) / \($c.limit)@C_RESET@"
                end ),
              ( ($c.paidLimit | tostring) as $pl
                | if $c.paidStatus == "NOT_ASSESSED" then
                    "  Paid Entitlement: @C_YELLOW@[INFO] not assessed (RBAC - node listing denied)@C_RESET@"
                  elif $c.paidStatus == "EXCEEDS_PAID" then
                    "  Paid Entitlement: @C_RED@[FAIL] \($c.current) / \($pl) (consumption exceeds paid licenses)@C_RESET@"
                  elif $c.paidStatus == "NO_PAID_LICENSE" then
                    "  Paid Entitlement: @C_YELLOW@[WARN] no paid (non-trial) license detected@C_RESET@"
                  elif $pl != "unlimited" and $pl != "none" then
                    "  Paid Entitlement: @C_GREEN@[OK] \($c.current) / \($pl)@C_RESET@"
                  else empty end ),
              ( if $c.trialInflating == true then
                  "    @C_YELLOW@[WARN]          A TRIAL license is inflating the effective node limit; the\n                    deployment only stays within limit because of it@C_RESET@"
                else empty end ) )
      end );

def sec_health:
  .health as $h
  | "",
    "@C_BOLD@[HEALTH] Health Status@C_RESET@",
    "  Pods:",
    "    Total:   \($h.pods.total)",
    "    Running: \($h.pods.running)",
    "    Ready:   \($h.pods.ready)",
    "",
    "  Backup Health (Last 14 Days):",
    "    Total Actions:    \($h.backups.totalActions)",
    "    Finished Actions: \($h.backups.finishedActions) (Complete + Failed)",
    "    Backup Actions:   \($h.backups.backupActions.total) (@C_GREEN@\($h.backups.backupActions.completed) ok@C_RESET@, @C_RED@\($h.backups.backupActions.failed) failed@C_RESET@)",
    "    Export Actions:   \($h.backups.exportActions.total) (@C_GREEN@\($h.backups.exportActions.completed) ok@C_RESET@, @C_RED@\($h.backups.exportActions.failed) failed@C_RESET@)",
    "    Restore Points:   \($h.backups.restorePoints)",
    ( $h.backups.successRate as $sr
      | if $sr != "N/A" then
          ( ($sr | tonumber) as $n
            | (if $n > 95 then "GREEN" elif $n > 80 then "YELLOW" else "RED" end) as $c
            | "    Success Rate:     @C_\($c)@\($sr)%@C_RESET@ @C_CYAN@(of finished actions)@C_RESET@" )
        else "    Success Rate:     N/A" end );

def sec_restore:
  .health.backups.restoreActions as $ra
  | "",
    "@C_BOLD@[RESTORE] Restore Actions History@C_RESET@ @C_CYAN@(NEW)@C_RESET@",
    "  Total:     \($ra.total)",
    "  Completed: @C_GREEN@\($ra.completed)@C_RESET@",
    "  Failed:    @C_RED@\($ra.failed)@C_RESET@",
    "  Running:   \($ra.running)",
    ( if $ra.total > 0 then
        "  Recent restores:",
        limit(5; $ra.recent[] | "    - \(.timestamp | if type == "string" then split("T")[0] else "unknown time" end) | \(.state) | \(.targetNamespace)")
      else empty end );

def sec_failed:
  .failedActionsTop5 as $f
  | "",
    "@C_BOLD@[FAIL] Failed Actions - Top 5@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    ( if $f.status == "NOT_ASSESSED" then
        "  @C_YELLOW@[INFO]@C_RESET@ Not assessed - the failed-action list could not be built (\($f.total) failed action(s) counted); this is NOT 'no failed actions'"
      elif $f.count == 0 then
        "  @C_GREEN@[OK] No failed actions found@C_RESET@"
      else
        "  @C_RED@\($f.count) recent failure(s)@C_RESET@ (most recent first):",
        ( if $f.total > $f.count then
            "  Showing the \($f.count) most recent of \($f.total) failed actions."
          else empty end ),
        ( $f.items[] |
          "  - [\(.kind)] \(.timestamp | split("T")[0])  ns=\(.namespace)" +
          (if .policy != "" then "  policy=\(.policy)" else "" end) +
          "\n      " + (if .message != "" then .message else "(no error message)" end) )
      end );

def sec_stuck:
  .stuckActions as $s
  | "",
    "@C_BOLD@[STUCK] Stuck Actions (Running > \($s.thresholdHours)h)@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    ( if $s.count == 0 then
        "  @C_GREEN@[OK] No stuck actions detected@C_RESET@"
      else
        "  @C_YELLOW@[WARN] \($s.count) action(s) Running for more than \($s.thresholdHours)h@C_RESET@:",
        ( $s.items[] |
          "  - [\(.kind)] \(.name) ns=\(.namespace) age=\(.ageHours)h" +
          (if .policy != "" then " policy=\(.policy)" else "" end) )
      end );

def sec_multicluster:
  .multiCluster as $m
  | "",
    "@C_BOLD@[GLOBE] Multi-Cluster@C_RESET@",
    ( if $m.role == "primary" then
        "  Role:     @C_GREEN@PRIMARY@C_RESET@",
        "  Clusters: \($m.clusterCount) joined"
      elif $m.role == "secondary" then
        "  Role:     @C_CYAN@SECONDARY@C_RESET@",
        ( if ($m.primaryName // "") != "" then "  Primary:  \($m.primaryName)" else empty end ),
        ( if ($m.clusterId // "") != "" then "  Cluster ID: \($m.clusterId)" else empty end )
      else
        "  Status:   @C_YELLOW@Not configured@C_RESET@"
      end );

def sec_reports:
  .reportsPolicy as $p
  | "",
    "@C_BOLD@[REPORTS] k10-system-reports-policy@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    ( if $p.exists != true then
        "  Status:    @C_YELLOW@NOT FOUND@C_RESET@",
        "  @C_YELLOW@[WARN] Without this policy, Export Storage and Dedup Ratio metrics are unavailable@C_RESET@"
      else
        "  Exists:    @C_GREEN@YES@C_RESET@",
        "  Frequency: \($p.frequency)",
        "  ReportActions found: \($p.reportActionsCount)",
        ( if $p.lastRun.timestamp == "N/A" then
            "  Last run:  @C_YELLOW@Never executed@C_RESET@"
          else
            "  Last run:  \($p.lastRun.timestamp)",
            ( $p.lastRun.state as $st
              | (if ($st == "Complete" or $st == "Succeeded" or $st == "Success") then "GREEN"
                 elif $st == "Failed" then "RED" else "YELLOW" end) as $c
              | "  Last state: @C_\($c)@\($st)@C_RESET@" )
          end )
      end );

def sec_dr:
  .disasterRecovery as $d
  | "",
    "@C_BOLD@[SHIELD] Disaster Recovery (KDR)@C_RESET@",
    ( if $d.enabled == true then
        ( if $d.status == "ENABLED" then
            "  Status:    @C_GREEN@[OK] ENABLED@C_RESET@"
          elif $d.status == "CONFIGURED_NOT_HEALTHY" then
            "  Status:    @C_RED@[WARN] CONFIGURED_NOT_HEALTHY@C_RESET@ @C_CYAN@(last run: \($d.lastRunState))@C_RESET@"
          elif $d.status == "CONFIGURED_INCOMPLETE" then
            "  Status:    @C_YELLOW@[WARN] CONFIGURED_INCOMPLETE@C_RESET@ @C_CYAN@(config cannot protect data)@C_RESET@"
          else
            "  Status:    @C_YELLOW@[WARN] \($d.status)@C_RESET@"
          end ),
        "  Mode:      \($d.mode)",
        "  Frequency: \($d.frequency)",
        "  Profile:   \($d.profile)",
        ( if ($d.lastSuccessfulRun // "") != "" then "  Last OK:   \($d.lastSuccessfulRun)"
          else "  Last OK:   @C_YELLOW@none@C_RESET@" end )
      else
        "  @C_RED@[FAIL] NOT CONFIGURED@C_RESET@",
        "  @C_YELLOW@[WARN]  This is critical for Kasten platform resilience@C_RESET@"
      end );

def sec_immutability:
  "",
  "@C_BOLD@[LOCK] Immutability Signal@C_RESET@",
  ( if .immutabilitySignal == true then
      "  Detected:  @C_GREEN@[OK] Yes@C_RESET@",
      ( if .immutabilityDays > 0 then "  Max Protection Period: \(.immutabilityDays) days"
        elif (.immutabilityProtectionPeriod // "") != "" then "  Max Protection Period: \(.immutabilityProtectionPeriod)"
        else empty end ),
      ( "  Profiles with immutability: \(.profiles.immutableCountTotal)"
        + (if .profiles.vbrHardenedCount > 0 then " (incl. \(.profiles.vbrHardenedCount) hardened VBR repository/ies)" else "" end) )
    else
      "  Detected:  @C_YELLOW@[WARN]  No@C_RESET@"
    end );

def sec_profiles:
  .profiles as $p
  | "",
    "@C_BOLD@[PACKAGE] Location Profiles@C_RESET@",
    ( "  Profiles: \($p.count)"
      + (if $p.infraCount > 0 then " (\($p.locationCount) location + \($p.infraCount) infrastructure)" else "" end)
      + (if $p.immutableCountTotal > 0 then " (@C_GREEN@\($p.immutableCountTotal) with immutability@C_RESET@)" else "" end)
      + (if $p.vbrCount > 0 or $p.veeamVaultCount > 0 then " | VBR: \($p.vbrCount) | Veeam Vault: \($p.veeamVaultCount)" else "" end) ),
    ( if $p.count > 0 then
        ( $p.items[] |
          "  - \(.name)\n" +
          "    Backend: \(.backend)\n" +
          (if .vbrRepoName then "    VBR repository: \(.vbrRepoName)" +
             (if .vbrRepoType then " (type=\(.vbrRepoType)" + (if .vbrImmutable then ", immutable" else "" end) + ")" else "" end) + "\n"
           else "" end) +
          "    Region: \(.region)\n" +
          "    Endpoint: \(if .endpoint == "N/A" then "default" else .endpoint end)\n" +
          "    Protection period: \(.protectionPeriod // "not set")\n" )
      else empty end ),
    ( if $p.count > 0 then
        "",
        "  @C_BOLD@Validation status@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@:",
        ( if .profileValidation.failedCount > 0 then
            "  @C_RED@[WARN] \(.profileValidation.failedCount) profile(s) in Failed state@C_RESET@"
          else empty end ),
        ( .profileValidation.items[] |
          if (.state == "Failed" or .state == "Failing") then
            "  - " + .name + ": [FAIL] " + (.state // "Failed") +
              (if .error then " (" + (if (.error|tostring|length) > 120 then (.error|tostring)[0:120]+"..." else .error|tostring end) + ")" else "" end)
          else
            "  - " + .name + ": [OK] " + (.state // "Unknown")
          end )
      else empty end );

def sec_presets:
  .policyPresets as $p
  | ($p.status // "OK") as $st
  | ($p.unreadable // 0) as $unr
  | "",
    "@C_BOLD@[LIST] Policy Presets@C_RESET@",
    ( if ($st == "NOT_ASSESSED") and ($p.count == null) then
        "  Presets: @C_YELLOW@NOT ASSESSED@C_RESET@ (\($p.reason // "the list of policy presets could not be read"); this is NOT 'no presets')"
      elif $st == "NOT_ASSESSED" then
        "  Presets: @C_YELLOW@NOT ASSESSED@C_RESET@ (\($p.count) listed; the preset details could not be read, this is NOT 'no presets')"
      elif $p.count > 0 then
        "  Presets: @C_GREEN@\($p.count)@C_RESET@",
        ( $p.items[] |
          "  - \(.name // "(unreadable preset, no name)")\n" +
          "    Frequency: \(.frequency // "not set")\n" +
          (if .retention then "    Retention: " + (.retention | ret_str) + "\n" else "" end) +
          ([.exports[]? | "    Export" + (if .profile then " to " + .profile else "" end) + ": "
             + (.frequency // "not set")
             + (if .retention then " (retention " + (.retention | ret_str) + ")" else "" end) + "\n"] | join("")) ),
        ( if .policies.withPresets > 0 then
            "  Policies using presets: @C_GREEN@\(.policies.withPresets)@C_RESET@"
          else empty end ),
        ( if $st == "PARTIAL" then
            "  @C_YELLOW@[WARN] \($unr) of \($p.count) preset(s) unreadable: the details above are partial@C_RESET@"
          else empty end )
      else
        "  Presets: @C_YELLOW@0 (consider using presets to standardize SLAs)@C_RESET@"
      end );
def vm_ref_key: "k10.kasten.io/virtualMachineRef";
def vm_ns_key:  "k10.kasten.io/virtualMachineNamespace";
def app_ns_key: "k10.kasten.io/appNamespace";

def hms_s($s):
  if ($s | type) != "number" or $s != ($s | floor) or $s < 0 then "n/a"
  elif $s < 60 then "\($s)s"
  elif $s < 3600 then "\(($s / 60) | floor)m\($s % 60)s"
  else "\(($s / 3600) | floor)h\((($s % 3600) / 60) | floor)m"
  end;

def ordered_retention:
  [["hourly","daily","weekly","monthly","yearly"][] as $k |
    if .[$k] then "\($k | ascii_upcase)=\(.[$k])" else empty end
  ] | join(", ");

def policy_selector_text:
  ( .selector ) as $sel
  | if ($sel | type) != "object" then "all namespaces"
    elif $sel.unrecognised == true then
      "selector not recognised" +
      (if (($sel.keys // []) | length) > 0 then " (keys: " + (($sel.keys // []) | join(", ")) + ")" else "" end)
    else
      ($sel.matchExpressions // []) as $ex |
      ([$ex[]? | select(.key == vm_ref_key) | (.values // [])[]?]) as $vmRefs |
      ([$ex[]? | select(.key == vm_ns_key)  | (.values // [])[]?]) as $vmNs |
      ([$ex[]? | select(.key == app_ns_key and .operator == "In")    | (.values // [])[]?]) as $inNs |
      ([$ex[]? | select(.key == app_ns_key and .operator == "NotIn") | (.values // [])[]?]) as $notNs |
      ($sel.matchLabels // {}) as $ml |
      # A virtualMachineNamespace expression prints the VM labels inline; every
      # other matchLabels is its own AND-ed part. All forms are shown: the
      # selector is their intersection, and printing one reads as a wider scope.
      ( ($sel.matchExpressions != null) and (($vmRefs | length) == 0) and (($vmNs | length) > 0) ) as $labelsInline |
      ( if $sel.matchNames != null then "matchNames: " + ($sel.matchNames | join(", ")) else null end ) as $namesText |
      ( if $sel.matchExpressions == null then null
        elif ($vmRefs | length) > 0 then "VMs: " + ($vmRefs | join(", "))
        elif ($vmNs | length) > 0 then
          "namespaces: " + ($vmNs | join(", ")) +
          (if ($ml | length) > 0
           then " + VM labels: " + ([$ml | to_entries[] | "\(.key)=\(.value)"] | join(", "))
           else " (all VMs)" end)
        elif ($inNs | length) > 0 then
          "namespaces: " + ($inNs | join(", ")) +
          (if ($notNs | length) > 0 then " EXCEPT " + ($notNs | join(", ")) else "" end)
        else "matchExpressions (complex selector)"
        end ) as $exprText |
      ( if (($ml | length) > 0) and ($labelsInline | not)
        then "matchLabels: " + ([$ml | to_entries[] | "\(.key)=\(.value)"] | join(", "))
        else null end ) as $labelsText |
      [$namesText, $exprText, $labelsText] | map(select(. != null))
      | if length == 0 then "all namespaces" else join(" AND ") end
    end;

def policy_text($k10ns):
  "  - \(.name)" + (if ((.namespace // $k10ns) != $k10ns) then " (namespace: \(.namespace))" else "" end) + "\n" +
  "    Frequency: \(.frequency // "manual")\n" +
  (if .presetRef then "    Preset: \(.presetRef)\n" else "" end) +
  (if .subFrequency then
    "    Schedule:\n" +
    (if .subFrequency.minutes and (.subFrequency.minutes | length) > 0 then "      Minutes: \(.subFrequency.minutes | join(", "))\n" else "" end) +
    (if .subFrequency.hours and (.subFrequency.hours | length) > 0 then "      Hours: \(.subFrequency.hours | join(", "))\n" else "" end) +
    (if .subFrequency.weekdays and (.subFrequency.weekdays | length) > 0 then "      Weekdays: \(.subFrequency.weekdays | join(", "))\n" else "" end) +
    (if .subFrequency.days and (.subFrequency.days | length) > 0 then "      Days: \(.subFrequency.days | join(", "))\n" else "" end) +
    (if .subFrequency.months and (.subFrequency.months | length) > 0 then "      Months: \(.subFrequency.months | join(", "))\n" else "" end)
  else "" end) +
  "    Actions: \(.actions | join(", "))\n" +
  (
    .exports as $exports |
    if ($exports | length) == 0 then ""
    else
      (if ($exports | length) > 1 then "    Export destinations: \($exports | length) (additional export)\n" else "" end) +
      ( [ $exports | to_entries[] |
          "    Export[\(.key + 1)]: profile=\(.value.profile // "not set")" +
          " frequency=\(.value.frequency // "inherits policy")" +
          (if .value.blockModeProfile then " vbrSnapshotData=\(.value.blockModeProfile)" else "" end) +
          (if .value.metadataOnly == true then " [metadata only]" else "" end) +
          "\n"
        ] | join("") )
    end
  ) +
  (if .scope == "virtualMachine" then "    VM selector: " else "    Namespace selector: " end) +
    policy_selector_text + "\n" +
  "    Retention: " +
  (
    ( if .snapshotRetentionEffective != null then "Snapshot(" + (.snapshotRetentionEffective | ordered_retention) + ")" else null end ) as $snap |
    ( [.exports[]? | select(.retention != null and (.retention | length) > 0) |
        "Export(" + (.retention | ordered_retention) + ")"
      ] | if length > 0 then join(" + ") else null end ) as $exp |
    if $snap and $exp then $snap + " | " + $exp
    elif $snap then $snap
    elif $exp then $exp
    else "not defined" end
  ) + "\n";

def sec_policies:
  .k10InfraVolumes.namespace as $ns
  | .policyCollection as $pc
  | .policies as $pol
  | "",
    "@C_BOLD@[LICENSE] Kasten Policies@C_RESET@",
    "  Total: \($pol.count) (App: \($pol.appCount), System: \($pol.systemCount))",
    "  With export: \($pol.withExport) | Using presets: \($pol.withPresets)",
    ( if $pc.mode == "cluster" then
        "  Policy scope: cluster-wide (all namespaces)"
      elif $pc.mode == "per-namespace" then
        "  Policy scope: per-namespace read, \($pc.namespacesRead) of \($pc.namespacesAttempted) namespace(s) read, \($pc.namespacesDenied | length) denied"
      else
        "  Policy scope: K10 namespace only (cluster-wide read refused and no namespace list available)"
      end ),
    ( if $pc.partial == true then
        "  @C_YELLOW@[WARN] Partial policy set: policies in namespaces that could not be read are NOT in this report.@C_RESET@",
        "  @C_YELLOW@       Verdicts that an unseen policy could change are reported as not assessed, not as clean.@C_RESET@",
        ( ($pc.namespacesDenied | length) as $den
          | if $den > 0 then
              "  @C_YELLOW@       Not readable (\($den)): \($pc.namespacesDenied[:8] | join(", "))\(if ($pc.namespacesDenied | length) > 8 then ", and \(($pc.namespacesDenied | length) - 8) more (see policyCollection in the JSON)" else "" end)@C_RESET@"
            else empty end ),
        ( ($pc.namespacesNotAttempted // 0) as $na
          | if $na > 0 then
              "  @C_YELLOW@       \($na) namespace(s) were not attempted (read cap reached)@C_RESET@"
            else empty end )
      else empty end ),
    ( if $pol.additionalExport.count > 0 then
        "  Additional export (Kasten 9.0): @C_GREEN@\($pol.additionalExport.count) policy(ies) with 2 export destinations@C_RESET@",
        ( ($pol.additionalExport.sameProfileTwice | length) as $sp
          | if $sp > 0 then
              "  @C_YELLOW@[WARN] \($sp) policy(ies) export twice to the SAME profile (no added redundancy): \($pol.additionalExport.sameProfileTwice | join(", "))@C_RESET@"
            else empty end )
      else empty end ),
    ( if $pol.count > 0 then ($pol.items[] | policy_text($ns)) else empty end );

def sec_import:
  .k10InfraVolumes.namespace as $ns
  | .importPolicies as $ip
  | "",
    "@C_BOLD@[IMPORT] Import Policies@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    ( if $ip.count == 0 then
        ( if .multiCluster.role == "secondary" then
            "  @C_YELLOW@[WARN] Secondary cluster but no import policy configured@C_RESET@"
          else
            "  @C_CYAN@[INFO] No import policies (used for multi-cluster catalog imports)@C_RESET@"
          end )
      else
        "  Import policies: @C_GREEN@\($ip.count)@C_RESET@",
        ( $ip.items[] | "  - \(pdisp($ns)) [\(.frequency)]" + (if .profile != "" then " profile=\(.profile)" else "" end) )
      end );

def sec_lastrun:
  .k10InfraVolumes.namespace as $ns
  | "",
    "@C_BOLD@[TIME] Policy Last Run Status@C_RESET@ @C_CYAN@(NEW)@C_RESET@",
    "  @C_CYAN@App policies only (\(.policyRunStats.averageDuration.scopedPolicyCount)); system DR/reports policies excluded here too@C_RESET@",
    ( .policyRunStats.lastRuns[]? |
      "  \(pdisp($ns)): " +
      (if .lastRun then
        .lastRun.timestamp + " | " + .lastRun.state +
        (if .lastRun.duration then " | " + (.lastRun.duration | tostring) + "s" else "" end) +
        (if .lastRun.error and .lastRun.error != "" then
          "\n      [ERROR] " + (if (.lastRun.error|length) > 180 then .lastRun.error[0:180]+"..." else .lastRun.error end)
        else "" end)
      else "Never" end) );

def sec_duration:
  .k10InfraVolumes.namespace as $ns
  | .policyRunStats.averageDuration as $d
  | (.policyRunStats.phaseBreakdown) as $pb
  | ($d.sampleCount) as $n
  | ($pb.overall.snapshot) as $sn
  | ($pb.overall.export) as $ex
  | ($sn.measuredCount // 0) as $snm
  | ($ex.measuredCount // 0) as $exm
  | ($sn.unknownCount // 0) as $snu
  | ($ex.unknownCount // 0) as $exu
  | ($ex.notConfiguredCount // 0) as $exna
  | "",
    "@C_BOLD@[TIME] Policy Run Duration@C_RESET@ @C_CYAN@(NEW, v2.7.0: app-policy scope)@C_RESET@",
    "  @C_CYAN@App policies only (\($d.scopedPolicyCount) in scope); excluded \($d.systemExcludedCount) system-policy run(s) and \($d.unknownAttributionCount) run(s) with an unresolved policy owner from this sample@C_RESET@",
    "  Sample size: \($n) runs (last 14 days)",
    ( if $n > 0 then
        "  Average: @C_GREEN@\(hms_s($d.seconds))@C_RESET@",
        "  Min: \(hms_s($d.min)) | Max: \(hms_s($d.max))"
      else
        "  @C_YELLOW@[INFO]  No completed runs in the last 14 days@C_RESET@"
      end ),
    "",
    "  @C_BOLD@Phase breakdown@C_RESET@ @C_CYAN@(snapshot vs export, same window/scope)@C_RESET@",
    ( if $snm > 0 then
        "    Snapshot: avg \($sn.avg)s | min \($sn.min)s | max \($sn.max)s (measured on \($snm)/\($n) runs"
        + (if $snu > 0 then ", \($snu) unknown -- action evicted or unreadable" else "" end) + ")"
      else
        "    Snapshot: @C_YELLOW@no measurable phase data in this sample@C_RESET@"
      end ),
    ( if $exm > 0 then
        "    Export:   avg \($ex.avg)s | min \($ex.min)s | max \($ex.max)s (measured on \($exm)/\($n) runs"
        + (if $exu > 0 then ", \($exu) unknown" else "" end)
        + (if $exna > 0 then ", \($exna) not configured" else "" end) + ")"
      else
        "    Export:   @C_YELLOW@no measurable export-phase data in this sample@C_RESET@ (\($exna) not configured, \($exu) unknown)"
      end ),
    "    @C_CYAN@(export phase = wall-clock envelope of a run export action(s), not their sum; snapshot+export is NOT expected to equal the total -- queue time belongs to neither)@C_RESET@",
    ( if ($pb.byPolicy | length) > 0 then
        "",
        "  @C_BOLD@Per policy (14 days)@C_RESET@",
        ( def hms($s):
            if $s == null then "n/a"
            elif $s < 60 then "\($s|floor)s"
            elif $s < 3600 then "\(($s/60)|floor)m\(($s%60)|floor)s"
            else "\(($s/3600)|floor)h\((($s%3600)/60)|floor)m"
            end;
          $pb.byPolicy[] |
          "    " + pdisp($ns) + " | runs=\(.runCount)" +
          " | total avg=" + hms(.total.avg) + " min=" + hms(.total.min) + " max=" + hms(.total.max) +
          " | snapshot avg=" + hms(.snapshot.avg) + (if .snapshot.unknownCount > 0 then " (\(.snapshot.unknownCount) unknown)" else "" end) +
          " | export avg=" + hms(.export.avg) +
            (if .runCount > 0 and .export.notConfiguredCount == .runCount then " (not configured)"
             elif .export.unknownCount > 0 then " (\(.export.unknownCount) unknown)"
             else "" end) )
      else empty end );

def sec_rpo:
  .k10InfraVolumes.namespace as $ns
  | .policyRunStats.effectiveRpo as $r
  | $r.summary as $s
  | ($s.totalPolicies - $s.withEnoughSamples) as $notan
  | "",
    "@C_BOLD@[RPO] Effective RPO per Policy@C_RESET@ @C_CYAN@(NEW v2.0)@C_RESET@",
    "  @C_CYAN@Median interval between consecutive successful backups (14d window)@C_RESET@",
    "  Policies analysed:        \($s.totalPolicies)",
    "  With known frequency:     \($s.withKnownFrequency) (alias-based: @hourly, @daily, etc.)",
    "  With enough samples (>=2): \($s.withEnoughSamples)",
    ( if $s.inDrift > 0 then "  In drift (median > 1.5x): @C_RED@\($s.inDrift)@C_RESET@"
      else "  In drift (median > 1.5x): @C_GREEN@0@C_RESET@" end ),
    ( if $s.pausedSchemaStatus != "schema_confirmed" then
        "  @C_YELLOW@Paused/enabled state:     could not be read (\($s.pausedSchemaStatus))@C_RESET@"
      elif $s.paused > 0 then
        "  Paused (0 samples expected): @C_CYAN@\($s.paused)@C_RESET@"
      else empty end ),
    ( if $s.withEnoughSamples > 0 then
        "",
        "  Per-policy:",
        ( def hms($s):
            if $s == null then "N/A"
            elif $s < 60 then "\($s|floor)s"
            elif $s < 3600 then "\(($s/60)|floor)m\(($s%60)|floor)s"
            elif $s < 86400 then "\(($s/3600)|floor)h\((($s%3600)/60)|floor)m"
            else "\(($s/86400)|floor)d\((($s%86400)/3600)|floor)h"
            end;
          $r.items[] | select(.samples > 0) |
          "    " +
          (if .drift == true then "[DRIFT] " elif .drift == false then "[OK]    " else "[INFO]  " end) +
          pdisp($ns) +
          " | freq=" + (.frequencyDeclared // "n/a") +
          " | median=" + hms(.median) +
          " | max=" + hms(.max) +
          " | n=\(.samples)" +
          (if .pausedState == "paused" then " | PAUSED" else "" end) )
      else empty end ),
    ( if $notan > 0 then
        "",
        "  @C_CYAN@Not analysed (no/insufficient samples in 14d):@C_RESET@",
        limit(10; $r.items[] | select(.samples == 0) |
          "    - " + pdisp($ns) + " (freq=" + (.frequencyDeclared // "manual") + ", samples=0" +
          (if .pausedState == "paused" then ", PAUSED -- expected, not an incident"
           elif .pausedState == "unknown" then ", paused-state unknown"
           else "" end) + ")"),
        ( if $notan > 10 then "    ... and \($notan - 10) more" else empty end )
      else empty end );

def sec_nsprotection_body:
  .coverage as $c
  | .policies as $pol
  | .policyAnalysis.summary as $ps
  | .policyCollection.partial as $partial
  | $c.protectedNamespaces as $prot
  | ($prot | length) as $protn
  | $c.namespacesInventory as $inv
  | $c.unprotectedNamespaces.count as $unp
  | $c.unprotectedBreakdown as $bd
  | ($c.labelSelectorPolicies | length > 0) as $complex
  | "",
    "@C_BOLD@[SHIELD] Namespace Protection@C_RESET@ @C_CYAN@(NEW)@C_RESET@",
    "  @C_CYAN@(Based on \($pol.appCount) app policies, excludes DR/report system policies)@C_RESET@",
    "  Total namespaces in cluster: \($inv.total)",
    "  Application namespaces (non-system): \($inv.application)",
    "  Explicitly targeted by policies: \($protn)",
    ( if $pol.pausedSchemaStatus != "schema_confirmed" then
        "  @C_YELLOW@[INFO]  Paused/enabled state could not be read (\($pol.pausedSchemaStatus)) -- coverage below assumes every policy is active, as it always has@C_RESET@"
      elif ($ps.pausedCount // 0) > 0 then
        "  @C_CYAN@Paused (excluded from coverage): \($ps.pausedCount)@C_RESET@"
      else empty end ),
    ( if $pol.appCount == 0 and $partial == true then
        "  @C_YELLOW@[INFO]  No application backup policy in the policy set that could be read (partial)@C_RESET@",
        "  @C_YELLOW@    Policies in namespaces that were not readable are unseen: this is NOT a verified absence.@C_RESET@"
      elif $pol.appCount == 0 then
        "  @C_RED@[WARN]  No application backup policies found!@C_RESET@",
        "  @C_YELLOW@    Only system policies (DR/report) detected.@C_RESET@"
      elif $c.hasCatchallPolicy == true then
        "  @C_GREEN@[OK] Catch-all policy detected@C_RESET@ - All namespaces protected",
        "  @C_CYAN@    Policy: \($c.catchallPolicies | join(", "))@C_RESET@"
      elif $inv.application == 0 then
        "  @C_YELLOW@[INFO]  No application namespaces found@C_RESET@",
        "  @C_YELLOW@    All namespaces match system patterns (openshift-*, kube-*, etc.)@C_RESET@",
        ( if $protn > 0 then "  @C_CYAN@    Policies target system namespaces: \($prot | join(", "))@C_RESET@" else empty end )
      elif $complex and $protn == 0 then
        "  @C_YELLOW@[WARN]  Cannot determine coverage@C_RESET@",
        "  @C_YELLOW@    Policies use label-based selectors: \($c.labelSelectorPolicies | join(", "))@C_RESET@",
        "  @C_YELLOW@    Coverage depends on namespace labels matching policy selectors@C_RESET@",
        ( if $unp > 0 then
            "  @C_RED@    \($unp) namespace(s) not matching any explicit selector:@C_RESET@",
            ( $c.unprotectedNamespaces.items[:10][] | "      - \(.)" )
          else empty end )
      elif $unp == 0 then
        "  @C_GREEN@[OK] All application namespaces are protected@C_RESET@",
        ( if $protn > 0 then "  @C_CYAN@    Targeted: \($prot | join(", "))@C_RESET@" else empty end )
      elif $c.protection.policySetPartial == true then
        "  @C_YELLOW@[INFO]  \($unp) namespace(s) are matched by no policy that was READ - NOT ASSESSED@C_RESET@",
        "  @C_YELLOW@    The policy set is partial (see Kasten Policies above): a policy in an unreadable namespace may protect them.@C_RESET@",
        ( $c.unprotectedNamespaces.items[:10][] | "    - \(.)" ),
        ( if $unp > 10 then "    ... and \($unp - 10) more" else empty end )
      else
        "  @C_RED@[WARN]  \($unp) unprotected namespace(s) detected:@C_RESET@",
        ( $c.unprotectedNamespaces.items[:10][] | "    - \(.)" ),
        ( if $unp > 10 then "    ... and \($unp - 10) more" else empty end ),
        ( if ($bd.status // "OK") == "NOT_ASSESSED" then
            "  @C_YELLOW@    Excluded and actionable: not assessed (\($bd.reason)); this is NOT 'none excluded'@C_RESET@"
          elif ($bd.deliberatelyExcluded // 0) > 0 then
            "  @C_CYAN@    Of which deliberately excluded (Helm excludedApps / policy exceptions): \($bd.deliberatelyExcluded)@C_RESET@",
            "  @C_YELLOW@    Actionable: \($bd.actionable)@C_RESET@"
          else empty end ),
        ( if $protn > 0 then "  @C_GREEN@  Protected: \($prot | join(", "))@C_RESET@" else empty end )
      end ),
    ( if $complex then
        "  @C_YELLOW@[INFO]  Policies with label selectors: \($c.labelSelectorPolicies | join(", "))@C_RESET@",
        "  @C_YELLOW@    (May protect additional namespaces based on labels)@C_RESET@"
      else empty end );

def sec_policyanalysis_body:
  .k10InfraVolumes.namespace as $ns
  | .policyAnalysis as $pa
  | $pa.summary as $s
  | ($s.redundantPairsGenuine // 0) as $redG
  | ($s.redundantPairsWithCatchall // 0) as $redC
  | ($s.pausedCount // 0) as $paused
  | ($s.emptyCount // 0) as $nempty
  | ($s.withNonExistingNsCount // 0) as $nonex
  | ($s.unresolvableCount // 0) as $unres
  | ($redG + $redC) as $totred
  | "",
    "@C_BOLD@[POLICY-ANALYSIS] Policy Analysis@C_RESET@ @C_CYAN@(NEW v2.0)@C_RESET@",
    "  @C_CYAN@Scope: \(.policies.appCount) app policies (system DR/reports excluded)@C_RESET@",
    ( if .policies.pausedSchemaStatus != "schema_confirmed" then
        "  @C_YELLOW@[INFO]@C_RESET@  Paused/enabled state:  could not be read (\(.policies.pausedSchemaStatus))"
      elif $paused > 0 then
        "  @C_CYAN@[INFO]@C_RESET@  Paused policies:       \($paused) (excluded from coverage and redundant-pair checks)",
        limit(10; $pa.resolved[]? | select(.pausedState == "paused") |
          "    - " + pdisp($ns) + " | selector=" + .selectorKind + " | targeted namespaces=" + (.targetedCount | tostring)),
        ( if $paused > 10 then "    ... and \($paused - 10) more" else empty end )
      else
        "  @C_GREEN@[OK]@C_RESET@ Paused policies:       0"
      end ),
    ( if $nempty == 0 then
        "  @C_GREEN@[OK]@C_RESET@ Empty policies:        0 (all selectors match at least one existing namespace)"
      else
        "  @C_RED@[WARN]@C_RESET@ Empty policies:        \($nempty) (selector matches no existing namespace)",
        limit(10; $pa.emptyPolicies[]? |
          "    - " + pdisp($ns) +
          " | selector=" + .selectorKind +
          (if (.nonExistingReferences | length) > 0 then " | references non-existing: " + (.nonExistingReferences | join(", ")) else "" end))
      end ),
    ( if $nonex > $nempty then
        "  @C_YELLOW@[INFO]@C_RESET@  Policies with dead refs:\($nonex - $nempty) (matchNames includes some non-existing namespaces but still has live ones)"
      else empty end ),
    ( if $unres > 0 then
        "  @C_CYAN@[INFO]@C_RESET@  Unresolvable selectors:\($unres) (complex matchExpressions - NotIn/Exists/etc. - not statically resolved)",
        limit(5; $pa.unresolvablePolicies[]? | "    - " + pdisp($ns) + " (" + .selectorKind + ")")
      else empty end ),
    ( if $totred == 0 then
        "  @C_GREEN@[OK]@C_RESET@ Redundant policy pairs: 0 (no policies share both a namespace and an action)"
      else
        ( if $redG > 0 then
            "  @C_YELLOW@[WARN]@C_RESET@ Redundant policy pairs: \($redG) genuine (two non-catchall policies overlap)",
            limit(10; $pa.redundantPairs[]? | select(.involvesCatchall | not) |
              "    - [" + ([range(0; (.policies | length)) as $i | .policies[$i] + (if ((.policyNamespaces[$i] // $ns) != $ns) then " (ns: " + .policyNamespaces[$i] + ")" else "" end)] | join(" <-> ")) + "]" +
              " | shared NS: " + (.sharedNamespaces | join(", ")) +
              " | shared actions: " + (.sharedActions | join(", ")) +
              (if .sameFrequency then " | same frequency" else " | different frequencies" end)),
            ( if $redG > 10 then "    ... and \($redG - 10) more (see JSON output)" else empty end )
          else
            "  @C_GREEN@[OK]@C_RESET@ Redundant policy pairs: 0 genuine"
          end ),
        ( if $redC > 0 then
            "  @C_CYAN@[INFO]@C_RESET@  Redundant with catch-all: \($redC) pair(s) (by-design when a catch-all policy exists)"
          else empty end )
      end );

def sec_nsstatus_body:
  .namespaceProtectionStatus as $n
  | "",
    "@C_BOLD@[NS-STATUS] Per-Namespace Protection Status@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    "  Last successful action per application namespace (stale = > \($n.thresholdDays) days)",
    "  Application namespaces analyzed: \($n.total)",
    ( if $n.total == 0 then
        "  @C_YELLOW@[INFO]  No application namespaces to evaluate@C_RESET@"
      else
        ( if $n.neverBackedUp > 0 then
            "  @C_RED@[WARN] \($n.neverBackedUp) namespace(s) never successfully backed up@C_RESET@"
          else empty end ),
        ( if $n.stale > 0 then
            "  @C_YELLOW@[WARN] \($n.stale) namespace(s) with stale last backup (>\($n.thresholdDays)d)@C_RESET@"
          else empty end ),
        ( ($n.total - $n.stale - $n.neverBackedUp) as $f
          | (if $f < 0 then 0 else $f end) as $fresh
          | "  @C_GREEN@[OK]   \($fresh) namespace(s) with recent successful backup@C_RESET@" ),
        "",
        "  Detail (showing up to 20):",
        ( $n.items
          | sort_by(if .lastBackup == null then "0000" else .lastBackup end)
          | .[0:20]
          | .[]
          | (if .lastBackup == null then "    [NEVER]"
             elif .stale then "    [STALE]"
             else "    [OK]   " end)
            + " " + .namespace
            + (if .lastBackup then "  last_backup=" + (.lastBackup | split("T")[0]) + " (" + ((.backupAgeDays|tostring)+"d") + ")" else "  last_backup=never" end)
            + (if .lastExport then "  last_export=" + (.lastExport | split("T")[0]) else "" end)
            + (if .lastRestore then "  last_restore=" + (.lastRestore | split("T")[0]) else "" end) ),
        ( if $n.total > 20 then "    ... and \($n.total - 20) more (use --json for the full list)" else empty end )
      end );
def sec_nsprotection:
  if ((.coverage.unprotectedNamespaces.status // "OK") == "NOT_ASSESSED") then
    "",
    "@C_BOLD@[SHIELD] Namespace Protection@C_RESET@ @C_CYAN@(NEW)@C_RESET@",
    "  @C_YELLOW@[INFO]@C_RESET@  Not assessed: the list of unprotected namespaces could not be computed (\(.coverage.unprotectedNamespaces.reason)); this is NOT 'all namespaces are protected'"
  else sec_nsprotection_body end;

def sec_policyanalysis:
  if ((.policyAnalysis.status // "OK") == "NOT_ASSESSED") then
    "",
    "@C_BOLD@[POLICY-ANALYSIS] Policy Analysis@C_RESET@ @C_CYAN@(NEW v2.0)@C_RESET@",
    "  @C_YELLOW@[INFO]@C_RESET@  Not assessed: the policy analysis could not be computed (\(.policyAnalysis.reason)); this is NOT 'no empty policy and no redundant pair'"
  else sec_policyanalysis_body end;

def sec_nsstatus:
  if ((.namespaceProtectionStatus.status // "OK") == "NOT_ASSESSED") then
    "",
    "@C_BOLD@[NS-STATUS] Per-Namespace Protection Status@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    "  @C_YELLOW@[INFO]@C_RESET@  Not assessed: the per-namespace protection status could not be computed (\(.namespaceProtectionStatus.reason)); this is NOT 'every namespace has a recent backup'"
  else sec_nsstatus_body end;

def sec_k10resources:
  .k10Resources as $k
  | $k.summary as $s
  | "",
    "@C_BOLD@[STATS] K10 Resource Limits@C_RESET@ @C_CYAN@(NEW)@C_RESET@",
    "  K10 Pods: \($s.totalPods)",
    ( "  K10 Deployments: \($s.totalDeployments)"
      + (if $s.multiReplicaDeployments > 0 then " (@C_GREEN@\($s.multiReplicaDeployments) with multiple replicas@C_RESET@)" else "" end) ),
    "  Total Containers: \($s.totalContainers)",
    ( if $s.withLimits > 0 then "  Containers with limits: @C_GREEN@\($s.withLimits)@C_RESET@"
      else "  Containers with limits: @C_YELLOW@\($s.withLimits)@C_RESET@" end ),
    ( if $s.withoutLimits == 0 then "  Containers without limits: @C_GREEN@0@C_RESET@"
      else "  Containers without limits: @C_YELLOW@\($s.withoutLimits)@C_RESET@" end ),
    ( if $s.totalDeployments > 0 then
        "",
        "  Deployment Replicas:",
        limit(30; $k.deployments[]? |
          "  - \(.name): \(.ready)/\(.replicas) ready" + (if .replicas > 1 then " *" else "" end)),
        ( ($k.deployments | length) as $dc
          | if $dc > 30 then "  ... and \($dc - 30) more deployments" else empty end )
      else
        "",
        "  @C_YELLOW@No deployments found@C_RESET@"
      end ),
    ( if $s.totalPods > 0 then
        "",
        "  Pod Resource Details:",
        limit(60; $k.pods[:15][]? |
          "  - \(.name) [\(.status // "unknown")]",
          (.containers[]? |
            "      \(.name): CPU \(.requests_cpu)/\(.limits_cpu) | MEM \(.requests_mem)/\(.limits_mem)")),
        ( if $s.totalPods > 15 then "  ... and \($s.totalPods - 15) more pods" else empty end )
      else empty end );

def sec_catalog:
  .catalog as $c
  | "",
    "@C_BOLD@[CATALOG] Catalog@C_RESET@",
    "  PVC Name:   \($c.pvcName)",
    "  Size:       \($c.size)",
    ( if $c.freeSpacePercent != null then
        ( if $c.freeSpacePercent < 10 then
            "  Free Space: @C_RED@\($c.freeSpacePercent)%@C_RESET@ (Used: \($c.usedPercent)%)",
            "  @C_RED@[WARN]  WARNING: Catalog storage critically low!@C_RESET@"
          elif $c.freeSpacePercent < 20 then
            "  Free Space: @C_YELLOW@\($c.freeSpacePercent)%@C_RESET@ (Used: \($c.usedPercent)%)",
            "  @C_YELLOW@[WARN]  Consider expanding catalog storage@C_RESET@"
          else
            "  Free Space: @C_GREEN@\($c.freeSpacePercent)%@C_RESET@ (Used: \($c.usedPercent)%)"
          end )
      else
        "  Free Space: @C_YELLOW@N/A@C_RESET@ (could not determine)"
      end );

def amodes: "[" + (if ((.accessModes // []) | length) == 0 then "unknown" else (.accessModes | join(",")) end) + "]";

def sec_infravol:
  .k10InfraVolumes as $v
  | ($v.storageClassUnresolvedCount + $v.backendUnrecognisedCount) as $unassessed
  | .bestPractices.k10InfraVolumeAccessMode as $bp
  | "",
    "@C_BOLD@[DISK] K10 Infrastructure Volumes@C_RESET@",
    "  @C_CYAN@Scope: PVCs created by the Kasten Helm chart. FileStore profile targets and",
    "         other PVCs in the namespace are listed separately and never flagged.@C_RESET@",
    ( if $v.total == 0 then
        "  @C_CYAN@No Helm-created K10 PVC visible in namespace \($v.namespace)@C_RESET@ (RBAC-limited, or K10 services use storage KDL cannot attribute)"
      else
        "  Namespace:  \($v.namespace) (\($v.total) assessed PVC(s), read: \($v.source), scope: \($v.scope))",
        ( $v.items[] |
          "  - " + .name
            + "  " + amodes
            + "  sc=" + (.storageClass // "N/A")
            + (if .storageClassFromDefault then " (cluster default)" else "" end)
            + "  " + (.capacity // "N/A")
            + (if .provisioner then "  via " + .provisioner else "  (StorageClass not readable)" end) ),
        ( if $v.readWriteManyCount > 0 then
            "  @C_YELLOW@[WARN]  \($v.readWriteManyCount) volume(s) in ReadWriteMany@C_RESET@ - these are single-writer volumes, ReadWriteOnce is sufficient"
          else empty end ),
        ( if $v.sharedFilesystemCount > 0 then
            "  @C_YELLOW@[WARN]  \($v.sharedFilesystemCount) volume(s) on a shared-filesystem backend@C_RESET@ - prefer a block-backed StorageClass (ceph-rbd over ceph-fs, managed disk over Azure Files, EBS over EFS)"
          else empty end ),
        ( if $v.readWriteManyCount > 0 or $v.sharedFilesystemCount > 0 then
            "  @C_YELLOW@        The catalog is a file-backed database: on a shared filesystem it can keep@C_RESET@",
            "  @C_YELLOW@        a stale advisory lock across a K10 upgrade, blocking the new catalog pod.@C_RESET@"
          else empty end ),
        ( if $v.storageClassUnresolvedCount > 0 then
            "  @C_CYAN@[INFO]  \($v.storageClassUnresolvedCount) volume(s) whose StorageClass could not be resolved@C_RESET@ - backend shape not assessed"
          else empty end ),
        ( if $v.backendUnrecognisedCount > 0 then
            "  @C_CYAN@[INFO]  \($v.backendUnrecognisedCount) volume(s) on a provisioner KDL does not recognise@C_RESET@ - backend shape not assessed, check whether it is block or shared"
          else empty end ),
        ( if $bp == "OK" then
            "  @C_GREEN@[OK]@C_RESET@ All K10 infrastructure volumes are ReadWriteOnce on block-backed storage"
          elif $v.readWriteManyCount == 0 and $v.sharedFilesystemCount == 0 and $unassessed > 0 then
            "  @C_CYAN@[INFO]@C_RESET@  All access modes are ReadWriteOnce, but the backend shape of \($unassessed) volume(s) was not determined - no verdict"
          else empty end ),
        ( if ($v.scope | contains("known-name")) then
            "  @C_CYAN@[INFO]  Helm labels absent - scoping fell back to the canonical K10 PVC name list;",
            "          verify it matches this deployment before acting on the finding@C_RESET@"
          else empty end )
      end ),
    ( if $v.excludedCount > 0 then
        "  Not assessed (\($v.excludedCount) PVC(s) in \($v.namespace), out of scope):",
        ( $v.excluded[:10][] | "    - " + .name + "  " + amodes + "  " + .reason )
      else empty end );

def sr_tag:
  if . == "error" then "@C_RED@[FAIL]@C_RESET@"
  elif . == "warn" then "@C_YELLOW@[WARN]@C_RESET@"
  elif . == "ok" then "@C_GREEN@[OK]@C_RESET@"
  else "@C_CYAN@[INFO]@C_RESET@" end;

def sr_pre_notes:
  ((.storageRepositories.summary.preconditionNotes // [])[]
    | "  " + (if .level == "warn" then "@C_YELLOW@[WARN]@C_RESET@" else "@C_CYAN@[INFO]@C_RESET@" end) + "  " + .text);

def sec_storagerepo:
  .storageRepositories as $sr
  | "",
    "@C_BOLD@[STORAGE] Repository Maintenance@C_RESET@ @C_CYAN@(NEW v2.4)@C_RESET@",
    ( if $sr.total == 0 then
        "  @C_CYAN@[INFO]@C_RESET@  \($sr.summary.message // "No Storage Repositories found (not using exports or imports)")",
        sr_pre_notes
      else
        "  \($sr.summary.total.label // "Total repositories"): \($sr.summary.total.value // ($sr.total | tostring))",
        "  Status is evidence a run SUCCEEDED, not the newest timestamp. Durations exclude time spent queued.",
        sr_pre_notes,
        ( $sr.items[] |
          "  - " + .name
            + " [\(.contentType)]"
            + (if (.exportProfile // .importProfile) then " profile=" + (.exportProfile // .importProfile)
               elif .policyName then " policy=" + .policyName
               elif .profile != "N/A" then " profile=" + .profile
               else "" end)
            + ((if has("lastRunDurationHuman") then
                  (if .lastRunDurationHuman != null then .lastRunDurationHuman
                   else .lastRunSpanHuman end)
                else .lastFullMaintenanceDurationHuman end) as $dur
               | if $dur then " duration=" + $dur else "" end)
            + (if .profileMismatch == true then " profile-mismatch" else "" end)
            + (if .inactive == true then " idle=" + (((.daysSinceLastWrite * 10) | round) / 10 | tostring) + "d" else "" end)
            + " " + (if .statusLevel == "error" then "@C_RED@" elif .statusLevel == "warn" then "@C_YELLOW@"
                     elif .statusLevel == "ok" then "@C_GREEN@" else "@C_CYAN@" end)
            + "[" + ((.statusLabel // .status) | tostring) + "]@C_RESET@",
          (.rowNotes[]? | select(type == "string" and . != "") | "      " + .) ),
        ( $sr.summary as $s
          | (if (($s.status // []) | length) > 0 then "  " + $s.statusNote else empty end),
            ($s.status[]? | "  " + (.level | sr_tag) + "  " + .label + ": " + (.count | tostring)),
            (if (($s.context // []) | length) > 0 then "  " + $s.contextNote else empty end),
            ($s.context[]? | ("  " + (.level | sr_tag) + "  " + .label + ": " + (.count | tostring)),
                             ((.note // empty) | "          " + .),
                             (.parts[]? | "          " + .label + ": " + (.count | tostring))) )
      end );

def sec_orphaned:
  .orphanedRestorePoints as $o
  | "",
    "@C_BOLD@[TRASH] Orphaned RestorePoints@C_RESET@ @C_CYAN@(NEW)@C_RESET@",
    ( if $o.status == "NOT_ASSESSED" then
        "  @C_YELLOW@[INFO]@C_RESET@ Not assessed - the computation failed; this is NOT a verified zero"
      elif $o.count == 0 and $o.status == "PARTIAL" then
        "  @C_YELLOW@[INFO]@C_RESET@ No orphan confirmed, but this is NOT a clean verdict (see below)",
        ( if $o.clusterRestorePointsRead != true then
            "  @C_YELLOW@    ClusterRestorePoints could not be listed (RBAC on 'clusterrestorepoints', or not served): an orphan among them cannot be ruled out@C_RESET@"
          else empty end )
      elif $o.count == 0 then
        "  @C_GREEN@[OK] No orphaned RestorePoints detected@C_RESET@"
      else
        "  @C_YELLOW@[WARN]  \($o.count) orphaned RestorePoint(s) found@C_RESET@",
        ( $o.items[:5][] | "    - \(.name) [\(.namespace)]" ),
        ( if $o.clusterRestorePointsRead != true then
            "  @C_YELLOW@    ClusterRestorePoints could not be listed (RBAC on 'clusterrestorepoints', or not served): the list above may be incomplete@C_RESET@"
          else empty end )
      end ),
    ( if $o.unverifiable > 0 then
        "  @C_YELLOW@    \($o.unverifiable) RestorePoint(s) name a policy in a namespace that could not be read: orphan status unknown (partial policy set)@C_RESET@"
      else empty end ),
    ( if $o.unattributable > 0 then
        "  @C_CYAN@    \($o.unattributable) RestorePoint(s) have no source action name (not attributable)@C_RESET@"
      else empty end ),
    ( if $o.importedExcluded > 0 then
        "  @C_CYAN@    \($o.importedExcluded) imported RestorePoint(s) not assessed (retired by the source cluster)@C_RESET@"
      else empty end );

def sec_residual:
  .residualSnapshots as $r
  | $r.breakdown as $b
  | ($r.unknownAge + $b.policyUnverifiable + $b.policyRetentionUnknown + $b.manualExpiryUnknown) as $unk
  | $r.expiry as $x
  | "",
    "@C_BOLD@[SNAP] Residual Snapshots@C_RESET@ @C_CYAN@(NEW v2.5)@C_RESET@",
    "  Local snapshots older than \($r.thresholdDays) days (RestorePointContents, exports excluded)",
    ( if $r.status == "NOT_ASSESSED" then
        "  @C_YELLOW@[INFO]@C_RESET@ Not assessed - RestorePointContents could not be listed or parsed; this is NOT a verified zero"
      else
        ( if $r.clusterRestorePointsRead == true then
            "  RestorePointContents listed: \($r.listed), ClusterRestorePoints: \($r.clusterRestorePointsListed) (\($r.localSnapshots) local snapshot(s))"
          else
            "  RestorePointContents listed: \($r.listed) (\($r.localSnapshots) local snapshot(s))",
            "  @C_YELLOW@    ClusterRestorePoints could not be listed (RBAC on 'clusterrestorepoints', or not served): a residual one cannot be ruled out@C_RESET@"
          end ),
        ( if $r.imported > 0 then
            "  @C_CYAN@    \($r.imported) imported restore point(s) not assessed (retired by the source cluster)@C_RESET@"
          else empty end ),
        ( if $r.unretained > 0 then
            "  @C_YELLOW@[WARN]  \($r.unretained) residual snapshot(s) no live policy retains@C_RESET@",
            "  @C_CYAN@    on demand: \($b.onDemand) | policy deleted: \($b.policyDeleted) | application gone: \($b.unbound) | past declared retention: \($b.policyOverRetention) | manual run, no expiration: \($b.manualNoExpiry) | manual run, expiry passed: \($b.manualExpired)@C_RESET@",
            ( $r.items[:5][] | "    - \(.name) [\(if .kind == "ClusterRestorePoint" then "(cluster-scoped)" elif .appNamespace == "" then "unknown" else .appNamespace end)] \(((.ageDays * 10 | floor) / 10) as $a | if ($a | floor) == $a then ($a | floor) else $a end)d (\(.reason)\(if .reason == "manual-expired" and .state == "Unbound" then "; RestorePoint already removed, content left Unbound" else "" end))" )
          elif $r.clusterRestorePointsRead != true then
            "  @C_YELLOW@[INFO]@C_RESET@ No residual snapshot identified among the RestorePointContents, but this is NOT a clean pass (ClusterRestorePoints not read)"
          elif $r.localSnapshots == 0 then
            "  @C_GREEN@[OK] No local snapshots in the catalog@C_RESET@"
          elif $unk > 0 then
            "  @C_YELLOW@[INFO]@C_RESET@ No residual snapshot identified, but \($unk) snapshot(s) could not be assessed - see below"
          elif $r.beyondThreshold == 0 then
            "  @C_GREEN@[OK] No local snapshot past the threshold@C_RESET@"
          else
            "  @C_GREEN@[OK] No residual snapshot: all \($r.beyondThreshold) past the threshold are accounted for (retained by a live policy or an unexpired expiry date, or managed by Kasten)@C_RESET@"
          end ),
        ( if $b.policyRetained > 0 then
            "  @C_CYAN@    \($b.policyRetained) past the threshold but retained by a live policy (expected with GFS retention)@C_RESET@"
          else empty end ),
        ( if $b.manualExpires > 0 then
            "  @C_CYAN@    \($b.manualExpires) manual run(s) past the threshold but still inside their expiry date (Kasten retires them; not counted as residual)@C_RESET@"
          else empty end ),
        ( if $b.k10Dr > 0 then
            "  @C_CYAN@    \($b.k10Dr) Kasten disaster-recovery manual run(s) with no expiry not assessed (managed by Kasten)@C_RESET@"
          else empty end ),
        ( if $b.manualExpiryUnknown > 0 then
            "  @C_YELLOW@    \($b.manualExpiryUnknown) manual run(s) carry an expiresAt label that could not be parsed (expiry unknown, not counted either way)@C_RESET@"
          else empty end ),
        ( if $b.policyUnverifiable > 0 then
            "  @C_YELLOW@    \($b.policyUnverifiable) carry a policy name that could not be checked (policy list empty, unreadable or partial)@C_RESET@"
          else empty end ),
        ( if $b.policyRetentionUnknown > 0 then
            "  @C_YELLOW@    \($b.policyRetentionUnknown) belong to a policy declaring no snapshot retention (window unknown)@C_RESET@"
          else empty end ),
        ( if $r.unknownAge > 0 then
            "  @C_YELLOW@    \($r.unknownAge) with an absent or unparsable timestamp (age unknown, not counted either way)@C_RESET@"
          else empty end ),
        ( if $r.unretained > 0 and $r.oldestUnretainedDays != null and $r.oldestUnretainedDays > 0 then
            "  @C_CYAN@    oldest residual snapshot: \($r.oldestUnretainedDays) days@C_RESET@"
          else empty end ),
        ( if $r.physicalSizeBytes > 0 then
            "  @C_CYAN@    reported physical size: ~\(($r.physicalSizeBytes / 1073741824) | floor) GiB over \($r.beyondThreshold - $r.sizeUnknownCount) snapshot(s)@C_RESET@"
          else empty end ),
        ( if $r.sizeUnknownCount > 0 then
            "  @C_CYAN@    \($r.sizeUnknownCount) report no physical size (unknown, not zero)@C_RESET@"
          else empty end ),
        "  @C_BOLD@Snapshots with no expiry@C_RESET@ (all RestorePointContents, local and exported, imports excluded)",
        ( if ($x.status // "NOT_ASSESSED") != "OK" then
            "  @C_YELLOW@[INFO]@C_RESET@ Expiry not assessed - not a verified zero"
          else
            "  @C_CYAN@    scheduled, N/A (retention carried by the policy): \($x.scheduledNA)@C_RESET@",
            "  @C_CYAN@    manual runs with no expiration: \($x.manualNoExpiration) (\($x.manualNoExpirationLocal) local, \($x.manualNoExpirationExported) exported) - nothing ever retires them@C_RESET@",
            "  @C_CYAN@    manual runs with an expiry date: \($x.manualWithExpiry) (\($x.manualExpiryPassed) past it by more than \($x.graceDays) days, \($x.unparseable) unparsable)@C_RESET@",
            ( if $x.drPolicy > 0 then
                "  @C_CYAN@    \($x.drPolicy) Kasten disaster-recovery snapshot(s) excluded from the counts above (managed by Kasten)@C_RESET@"
              else empty end ),
            ( $x.items[:5][] | "    - \(.name) [\(if .appNamespace == "" then "unknown" else .appNamespace end)] policy \(if .policy == "" then "none" else .policy end) \(if .ageDays == null then "age unknown" else (((.ageDays * 10 | floor) / 10) as $a | (if ($a | floor) == $a then ($a | floor) else $a end | tostring) + "d") end) (\(if .exported then "exported" else "local" end))" ),
            "  @C_CYAN@    Information only. Label semantics (isRunNow, expiresAt) verified on Kasten 9.0.x only.@C_RESET@"
          end )
      end );

def sec_rpdist:
  .restorePointsByNamespace.top5 as $t
  | "",
    "@C_BOLD@[RP-DIST] RestorePoints by Namespace - Top 5@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    ( if ($t | length) == 0 then
        "  @C_YELLOW@[INFO] No RestorePoints found@C_RESET@"
      else
        ( $t[] | "  - \(.namespace): \(.count) RP(s)" )
      end );

def sec_kanister:
  .kanister as $k
  | "",
    "@C_BOLD@[WRENCH] Kanister Blueprints@C_RESET@",
    "  Blueprints: \($k.blueprints.count)",
    ( if $k.blueprints.count > 0 then
        ( $k.blueprints.items[] | "  - \(.name) (ns: \(.namespace // "cluster-scoped")) actions: \(.actions | join(", "))" )
      else empty end ),
    "  Blueprint Bindings: \($k.bindings.count)",
    ( if $k.bindings.count > 0 then
        ( $k.bindings.items[] | "  - \(.name) -> \(.blueprint)" )
      else empty end ),
    ( if $k.blueprints.count == 0 and $k.bindings.count == 0 then
        "  @C_YELLOW@[INFO]  Consider using Blueprints for database-consistent backups@C_RESET@"
      else empty end );

def sec_transformsets:
  .transformSets as $t
  | "",
    "@C_BOLD@[RESTORE] Transform Sets@C_RESET@",
    ( if $t.count > 0 then
        "  TransformSets: @C_GREEN@\($t.count)@C_RESET@",
        ( $t.items[] | "  - \(.name) (\(.transformCount) transforms)" )
      else
        "  TransformSets: 0",
        "  @C_YELLOW@[INFO]  TransformSets are useful for DR and cross-cluster migrations@C_RESET@"
      end );

def sec_monitoring:
  .monitoring as $m
  | "",
    "@C_BOLD@[CHART] Monitoring@C_RESET@",
    ( if $m.prometheus == true then
        "  Prometheus: @C_GREEN@ENABLED@C_RESET@ (\($m.prometheusPodsRunning) pods running)",
        ( $m.prometheusRemoteWrite as $rw
          | if $rw.enabled == true then
              "  Remote Write: @C_GREEN@ENABLED@C_RESET@ (from \($rw.configSource // ""))"
            elif $rw.enabled == false then
              "  Remote Write: @C_CYAN@NOT CONFIGURED@C_RESET@ (optional - for shipping metrics off-cluster)"
            else
              "  Remote Write: @C_CYAN@NOT ASSESSED@C_RESET@ (Prometheus config not readable)"
            end )
      else
        "  Prometheus: @C_YELLOW@NOT DETECTED@C_RESET@"
      end );

def sec_virtualization:
  .virtualization as $v
  | $v.vmRestorePointConsistency as $con
  | "",
    "@C_BOLD@[VM]  Virtualization@C_RESET@",
    ( if $v.crdPresent == true then
        ( "  Platform:           @C_BOLD@\($v.platform)@C_RESET@"
          + (if $v.version != "unknown" and $v.version != "N/A" then " (\($v.version))" else "" end) ),
        ( "  Total VMs:          \($v.totalVMs)"
          + (if $v.totalVMs > 0 then
               " (@C_GREEN@\($v.vmsRunning) running@C_RESET@"
               + (if $v.vmsStopped > 0 then ", @C_YELLOW@\($v.vmsStopped) stopped@C_RESET@" else "" end)
               + ")"
             else "" end) ),
        ( if $v.totalVMs > 0 then
            ( "  VM Policies:        \($v.vmPolicies.count)"
              + (if $v.vmPolicies.count > 0 then " (byRef: \($v.vmPolicies.byRefSelector), byLabel: \($v.vmPolicies.byLabelSelector))" else "" end) ),
            ( if $v.vmPolicies.count > 0 then
                ( $v.vmPolicies.items[] |
                  "    - \(.name) [\(.frequency)] (\(.selectorKind)) -> " +
                  (
                    [ (if (.vmRefs | length) > 0 then (.vmRefs | join(", ")) else empty end),
                      (if (.vmNamespaces | length) > 0 then
                         "ns=" + (.vmNamespaces | join(",")) +
                         (if (.vmLabels | length) > 0
                          then " labels=" + ([.vmLabels | to_entries[] | "\(.key)=\(.value)"] | join(","))
                          else " labels=<none: all VMs in namespace>" end)
                       else empty end)
                    ] | join(" | ")
                  ) )
              else empty end ),
            ( $v.protection as $p
              | if ($p.status // "OK") == "NOT_ASSESSED" then
                  "  Protected VMs:      @C_YELLOW@not assessed@C_RESET@ (\($p.reason)); this is NOT 'every VM is protected'"
                elif $p.unprotectedVMs == 0 then
                  "  Protected VMs:      @C_GREEN@\($p.protectedVMs) / \($v.totalVMs)@C_RESET@"
                elif $p.protectedVMs > 0 then
                  "  Protected VMs:      @C_YELLOW@\($p.protectedVMs) / \($v.totalVMs)@C_RESET@ (\($p.unprotectedVMs) unprotected)"
                else
                  "  Protected VMs:      @C_RED@0 / \($v.totalVMs)@C_RESET@ (no coverage detected)"
                end ),
            ( if ($v.protection.status // "OK") == "NOT_ASSESSED" then empty else
                "    via VM policies: \($v.protection.coveredByVmPolicies) | via namespace policies: \($v.protection.coveredByNamespacePolicies)" end ),
            ( if ($v.protection.status // "OK") == "NOT_ASSESSED" then empty
              elif $v.protection.unprotectedVMs > 0 then
                "  @C_YELLOW@Unprotected:@C_RESET@        "
                + ( $v.protection.unprotectedVmList
                    | if length > 10 then (.[0:10] | join(", ")) + " (+\(length - 10) more)" else join(", ") end )
              else empty end ),
            "  VM RestorePoints:   \($v.vmRestorePoints)",
            ( if ($con.total // 0) > 0 then
                ( "  Snapshot Consistency: "
                  + ( if $con.crashConsistent > 0 then
                        "@C_YELLOW@\($con.crashConsistent) crash-consistent@C_RESET@, \($con.applicationConsistent) application-consistent"
                      else
                        "@C_GREEN@\($con.applicationConsistent) application-consistent@C_RESET@"
                      end )
                  + (if $con.unknown > 0 then ", \($con.unknown) not reported" else "" end) )
              else empty end ),
            ( "  Guest Freeze:       "
              + ( if $v.freezeConfiguration.vmsWithFreezeDisabled == 0 then
                    "@C_GREEN@Enabled@C_RESET@ (timeout: \($v.freezeConfiguration.timeout))"
                  else
                    "@C_YELLOW@\($v.freezeConfiguration.vmsWithFreezeDisabled) VM(s) excluded@C_RESET@ (timeout: \($v.freezeConfiguration.timeout))"
                  end ) ),
            "  Snapshot Concurrency: \($v.snapshotConcurrency) VM(s) at a time"
          else empty end )
      else
        "  @C_CYAN@No KubeVirt / OpenShift Virtualization detected@C_RESET@"
      end );
def sec_k10config:
  .k10Configuration as $c
  | $c.security as $s
  | $c.concurrencyLimiters as $l
  | $c.timeouts as $t
  | $c.datastore as $d
  | $c.persistence as $p
  | "",
    ( "@C_BOLD@@C_BLUE@K10 Configuration@C_RESET@"
      + (if $c.source != "none" then " @C_CYAN@(source: \($c.source))@C_RESET@" else "" end) ),
    "",
    "  @C_BOLD@Security:@C_RESET@",
    ( "  Authentication:     "
      + ( if $s.authentication.method != "none" then
            "@C_GREEN@\($s.authentication.method)@C_RESET@"
            + (if $s.authentication.details != null then " (\($s.authentication.details))" else "" end)
          else "@C_RED@NONE@C_RESET@ (dashboard may be unauthenticated)" end ) ),
    ( "  KMS Encryption:     "
      + ( if $s.encryption.provider != "none" then
            "@C_GREEN@\($s.encryption.provider)@C_RESET@"
            + (if $s.encryption.details != null then " (\($s.encryption.details))" else "" end)
          else "@C_CYAN@NOT CONFIGURED@C_RESET@ (optional)" end ) ),
    ( if $s.fipsMode == true then "  FIPS Mode:          @C_GREEN@ENABLED@C_RESET@" else empty end ),
    ( "  Network Policies:   "
      + (if $s.networkPolicies == true then "@C_GREEN@ENABLED@C_RESET@" else "@C_YELLOW@DISABLED@C_RESET@" end) ),
    ( "  Audit Logging:      "
      + (if $s.auditLogging.enabled == true then "@C_GREEN@ENABLED@C_RESET@ (targets: \($s.auditLogging.targets // ""))"
         else "@C_YELLOW@NOT CONFIGURED@C_RESET@" end) ),
    ( if $s.customCaCertificate != null then "  Custom CA Cert:     @C_GREEN@\($s.customCaCertificate)@C_RESET@" else empty end ),
    "  Security Context:   runAsUser=\($s.securityContext.runAsUser), fsGroup=\($s.securityContext.fsGroup)",
    ( if .platform == "OpenShift" and $s.scc == true then "  SCC:                @C_GREEN@Created@C_RESET@" else empty end ),
    ( if $s.vap == true then "  VAP:                @C_GREEN@ENABLED@C_RESET@" else empty end ),
    "",
    "  @C_BOLD@Dashboard Access:@C_RESET@",
    ( "  Method:             \($c.dashboardAccess.method)"
      + (if $c.dashboardAccess.host != null then " (\($c.dashboardAccess.host))" else "" end) ),
    "",
    "  @C_BOLD@Concurrency Limiters:@C_RESET@",
    "  Executor:           \($l.executorReplicas) replicas x \($l.executorThreads) threads",
    ( "  CSI Snapshots:      \($l.csiSnapshotsPerCluster)/cluster"
      + (if $l.csiSnapshotsPerCluster != "10" then " @C_CYAN@(tuned)@C_RESET@" else "" end) ),
    "  Exports:            \($l.snapshotExportsPerCluster)/cluster, \($l.snapshotExportsPerAction)/action",
    "  Restores:           \($l.volumeRestoresPerCluster)/cluster, \($l.volumeRestoresPerAction)/action",
    ( "  VM Snapshots:       \($l.vmSnapshotsPerCluster)/cluster"
      + (if $l.vmSnapshotsPerCluster != "1" then " @C_CYAN@(tuned)@C_RESET@" else "" end) ),
    "  GVB:                \($l.genericVolumeBackupsPerCluster)/cluster",
    "",
    "  @C_BOLD@Timeouts (minutes):@C_RESET@",
    ( "  Blueprint backup:   \($t.blueprintBackup)"
      + (if $t.blueprintBackup != "45" then " @C_CYAN@(tuned)@C_RESET@" else "" end)
      + "  | restore: \($t.blueprintRestore)"
      + (if $t.blueprintRestore != "600" then " @C_CYAN@(tuned)@C_RESET@" else "" end) ),
    "  Blueprint hooks:    \($t.blueprintHooks)  | delete: \($t.blueprintDelete)",
    ( "  Worker pod:         \($t.workerPodReady)  | Job wait: \($t.jobWait)"
      + (if $t.jobWait != "600" then " @C_CYAN@(tuned)@C_RESET@" else "" end) ),
    "",
    "  @C_BOLD@Datastore Parallelism:@C_RESET@",
    "  File uploads:       \($d.parallelUploads)  | downloads: \($d.parallelDownloads)",
    "  Block uploads:      \($d.parallelBlockUploads)  | downloads: \($d.parallelBlockDownloads)",
    "",
    "  @C_BOLD@Persistence:@C_RESET@",
    "  Default size:       \($p.defaultSize)",
    "  Catalog:            \($p.catalogSize) | Jobs: \($p.jobsSize)",
    "  Logging:            \($p.loggingSize) | Metering: \($p.meteringSize)",
    ( if $p.storageClass != null then "  Storage class:      \($p.storageClass)" else empty end ),
    "",
    "  @C_BOLD@Excluded Applications (global / Helm):@C_RESET@ \($c.excludedApps.count)",
    ( if $c.excludedApps.count > 0 then
        ( $c.excludedApps.items[:10][] | "    - \(.)" ),
        ( if $c.excludedApps.count > 10 then "    ... and \($c.excludedApps.count - 10) more" else empty end )
      else empty end ),
    "",
    ( if ($c.policyExclusions.status // "OK") == "NOT_ASSESSED" then
        "  @C_BOLD@Policy-level Exclusions (selector NotIn):@C_RESET@ @C_YELLOW@not assessed@C_RESET@ (\($c.policyExclusions.reason)); this is NOT 'no exclusion'"
      else
        "  @C_BOLD@Policy-level Exclusions (selector NotIn):@C_RESET@ \($c.policyExclusions.count) policy(ies)"
      end ),
    ( if $c.policyExclusions.count > 0 then
        "  @C_CYAN@(A policy-level exclusion only means that policy skips these namespaces; another policy may still protect them.)@C_RESET@",
        ( $c.policyExclusions.byPolicy[] | "    - \(.policy): patterns [\(.patterns | join(", "))] -> \(.matchedNamespaces | length) namespace(s)" + (if (.matchedNamespaces | length) > 0 then " (\(.matchedNamespaces[:10] | join(", ")))" else "" end) )
      else empty end ),
    "",
    "  @C_BOLD@Features:@C_RESET@",
    ( if $c.features.gvbSidecarInjection == true then "  GVB Sidecar:        @C_GREEN@ENABLED@C_RESET@" else empty end ),
    ( if $c.logLevel != "info" then "  Log Level:          @C_YELLOW@\($c.logLevel)@C_RESET@ (non-default)" else empty end ),
    ( if $c.clusterName != null then "  Cluster Name:       \($c.clusterName)" else empty end ),
    "  Garbage Collector:  keepMax=\($c.garbageCollector.keepMaxActions), period=\($c.garbageCollector.daemonPeriod)s",
    ( if $c.nonDefaultSettings.count > 0 then
        "",
        "  @C_CYAN@\($c.nonDefaultSettings.count) non-default setting(s): \($c.nonDefaultSettings.items // "")@C_RESET@"
      else empty end );

def sec_rbac:
  .k10Rbac as $r
  | $r.accessibility as $a
  | $r.subjects as $s
  | ([$s.items[] | select(.kind == "User" or .kind == "Group")] | sort_by(.kind, .name) | map("    - [\(.kind)] \(.name)")) as $human
  | ([$r.clusterRoles.items[] | select(.verbsAll or .resourcesAll) | .name] | join(", ")) as $wild
  | "",
    "@C_BOLD@[RBAC] K10 RBAC Inventory@C_RESET@ @C_CYAN@(NEW v2.0)@C_RESET@",
    ( if $a.fullyAccessible == true then
        "  Access:             @C_GREEN@All RBAC resources accessible@C_RESET@"
      else
        "  Access:             @C_YELLOW@Partial@C_RESET@ (some lookups denied - re-run with cluster-wide RBAC view to complete)",
        ( if $a.clusterRoles == false then "    @C_YELLOW@- ClusterRoles read DENIED@C_RESET@" else empty end ),
        ( if $a.clusterRoleBindings == false then "    @C_YELLOW@- ClusterRoleBindings read DENIED@C_RESET@" else empty end ),
        ( if $a.roles == false then "    @C_YELLOW@- Roles (in \(.k10InfraVolumes.namespace)) read DENIED@C_RESET@" else empty end ),
        ( if $a.roleBindings == false then "    @C_YELLOW@- RoleBindings (in \(.k10InfraVolumes.namespace)) read DENIED@C_RESET@" else empty end )
      end ),
    "  ClusterRoles:       \($r.clusterRoles.count)",
    "  ClusterRoleBindings:\($r.clusterRoleBindings.count)",
    "  Roles (in \(.k10InfraVolumes.namespace)): \($r.roles.count)",
    "  RoleBindings (in \(.k10InfraVolumes.namespace)): \($r.roleBindings.count)",
    "",
    ( "  @C_BOLD@Subjects with K10 access:@C_RESET@ \($s.total)"
      + ( if $s.total > 0 then
            " ("
            + ( [ (if $s.users > 0 then "@C_GREEN@\($s.users) user(s)@C_RESET@" else empty end),
                  (if $s.groups > 0 then "@C_GREEN@\($s.groups) group(s)@C_RESET@" else empty end),
                  (if $s.serviceAccounts > 0 then "@C_CYAN@\($s.serviceAccounts) SA(s)@C_RESET@" else empty end) ]
                | join(", ") )
            + ")"
          else "" end ) ),
    ( if ($human | length) > 0 then
        "  Users & Groups:",
        $human[:20][],
        ( if ($human | length) > 20 then "    ... and \(($human | length) - 20) more (see JSON output for full list)" else empty end )
      else empty end ),
    ( if $wild != "" then "  @C_CYAN@Wildcard ClusterRole(s): \($wild)@C_RESET@" else empty end );

def sec_coveragesummary:
  "",
  "@C_BOLD@[STATS] Policy Coverage Summary@C_RESET@",
  "  @C_CYAN@(Excludes system policies: DR, reporting)@C_RESET@",
  "  App policies targeting all namespaces: \(.coverage.policiesTargetingAllNamespaces)";

def sec_datausage:
  .dataUsage as $d
  | "",
    "@C_BOLD@@C_BLUE@[DISK] Data Usage@C_RESET@",
    "  Total PVCs:      \($d.totalPvcs)",
    "  Total Capacity:  \($d.totalCapacityGi) GiB",
    "  Snapshot Data:   ~\($d.snapshotDataGi) GiB",
    ( if $d.exportStorage.dataSource == "none" then
        "  Export Storage:  @C_YELLOW@N/A@C_RESET@ (enable k10-system-reports-policy)"
      elif $d.exportStorage.physicalBytes > 0 then
        ( "  Export Storage:  \($d.exportStorage.display)"
          + (if $d.deduplication.display != "N/A" then "  (Dedup: @C_CYAN@\($d.deduplication.display)@C_RESET@)" else "" end) )
      else
        "  Export Storage:  0 B"
      end );

def sec_storageclasses:
  .storageClasses as $sc
  | .volumeSnapshotClasses as $vsc
  | $vsc.provisionerClassification as $pc
  | "",
    "@C_BOLD@[STORAGE] StorageClasses & VolumeSnapshotClasses@C_RESET@ @C_CYAN@(NEW v1.9)@C_RESET@",
    ( if $sc.rbacAccessible != true then
        "  @C_YELLOW@StorageClasses: N/A (RBAC denied or unreachable)@C_RESET@"
      else
        ( "  StorageClasses: \($sc.count)"
          + (if $sc.defaultCount > 0 then " (@C_GREEN@\($sc.defaultCount) default@C_RESET@)" else " (@C_YELLOW@no default flagged@C_RESET@)" end) ),
        ( if $sc.count > 0 then
            ( $sc.items[] |
              "  - " + .name +
              (if .isDefault then " [DEFAULT]" else "" end) +
              "  provisioner=" + .provisioner +
              "  expand=" + (.expandable|tostring) +
              "  reclaim=" + .reclaimPolicy +
              "  binding=" + .bindingMode )
          else empty end )
      end ),
    ( if $vsc.rbacAccessible != true then
        "",
        "  @C_YELLOW@VolumeSnapshotClasses: N/A (RBAC denied or unreachable)@C_RESET@"
      else
        "",
        ( "  VolumeSnapshotClasses: \($vsc.count)"
          + (if $vsc.defaultCount > 0 then " (@C_GREEN@\($vsc.defaultCount) default@C_RESET@)" else "" end) ),
        ( if $vsc.count > 0 then
            ( $vsc.items[] |
              "  - " + .name +
              (if .isDefault then " [DEFAULT]" else "" end) +
              "  driver=" + .driver +
              "  deletion=" + .deletionPolicy )
          else empty end )
      end ),
    ( if $vsc.csiDriversWithoutVsc.count > 0 then
        "",
        "  @C_YELLOW@[WARN] \($vsc.csiDriversWithoutVsc.count) CSI driver(s) used by SC have NO matching VolumeSnapshotClass:@C_RESET@",
        ( $vsc.csiDriversWithoutVsc.drivers[] | "    - " + . ),
        "  @C_YELLOW@    These PVCs cannot be CSI-snapshotted by Kasten - Kanister/GVB needed@C_RESET@"
      else empty end ),
    ( if $pc.inTree.count > 0 then
        "",
        "  @C_CYAN@[INFO] \($pc.inTree.count) legacy in-tree provisioner(s) in use:@C_RESET@",
        ( $pc.inTree.provisioners[] | "    - " + . ),
        "  @C_CYAN@    CSI snapshots do not apply - a VolumeSnapshotClass would not help here@C_RESET@"
      else empty end ),
    ( if $pc.unrecognised.count > 0 then
        "",
        "  @C_CYAN@[INFO] \($pc.unrecognised.count) provisioner(s) not classifiable as CSI or in-tree:@C_RESET@",
        ( $pc.unrecognised.provisioners[] | "    - " + . ),
        ( if $pc.classificationSource != "csidriver-api" then
            "  @C_CYAN@    CSIDriver API not readable - classification fell back to driver naming@C_RESET@"
          else empty end )
      else empty end );

def spaces($n): if $n <= 0 then "" else (" " * $n) end;
def padr($n): tostring | . + spaces($n - length);
def padl($n): tostring | spaces($n - length) + .;

def pillar_line($plabel; $score; $max; $evidence):
  if $score >= $max then
    "    @C_GREEN@[OK]@C_RESET@   \($plabel | padr(22)) \($score | padl(2))/\($max | padr(2))  \($evidence)"
  elif $score > 0 then
    "    @C_YELLOW@[PARTIAL]@C_RESET@ \($plabel | padr(22)) \($score | padl(2))/\($max | padr(2))  \($evidence)"
  else
    "    @C_RED@[FAIL]@C_RESET@ \($plabel | padr(22)) \($score | padl(2))/\($max | padr(2))  \($evidence)"
  end;

def sec_ransomware:
  .ransomwareReadiness as $r
  | $r.pillars as $p
  | .disasterRecovery as $dr
  | .k10Configuration.security as $sec
  | ( if $r.grade == "A" or $r.grade == "B" then "@C_GREEN@"
      elif $r.grade == "C" or $r.grade == "D" then "@C_YELLOW@"
      elif $r.grade == "F" then "@C_RED@"
      else "@C_RESET@" end ) as $gc
  | "",
    "@C_BOLD@[RANSOMWARE-READINESS] Ransomware Readiness Score@C_RESET@ @C_CYAN@(NEW v2.0)@C_RESET@",
    "  @C_BOLD@Grade: \($gc)\($r.grade)@C_RESET@@C_BOLD@ (\($r.score)/\($r.maxScore)\(if $r.scoreIsLowerBound then ", lower bound" else "" end))@C_RESET@",
    "",
    pillar_line("Immutability"; $p.immutability.score; $p.immutability.max;
      (if $p.immutability.evidence == true then "\(.profiles.immutableCount) profile(s) with retention lock" else "no immutable profile configured" end)),
    ( if $p.offClusterExport.assessed == true then
        pillar_line("Off-cluster export"; $p.offClusterExport.score; $p.offClusterExport.max;
          (if $p.offClusterExport.evidence == true then "\($p.offClusterExport.activeExportPolicies) active policy/policies export to remote location" else "no active policy with export action" end))
      else
        "    @C_CYAN@[NOT ASSESSED]@C_RESET@ \("Off-cluster export" | padr(22)) \($p.offClusterExport.score | padl(2))/\($p.offClusterExport.max | padr(2))  no exporting policy among the policies READ; the policy set is partial, so an exporting policy may be unseen (score is a lower bound)"
      end ),
    pillar_line("Authentication"; $p.authentication.score; $p.authentication.max;
      (if $p.authentication.evidence == true then $sec.authentication.method else "dashboard may be unauthenticated" end)),
    pillar_line("Disaster Recovery"; $p.disasterRecovery.score; $p.disasterRecovery.max;
      (if $dr.status == "ENABLED" then "KDR healthy (\($dr.mode))"
       elif $dr.enabled == true then "KDR present but \($dr.status) - no credit"
       else "KDR not configured" end)),
    pillar_line("Audit logging"; $p.auditLogging.score; $p.auditLogging.max;
      (if $p.auditLogging.evidence == true then "SIEM targets: \($sec.auditLogging.targets // "")" else "no audit/SIEM configured" end)),
    pillar_line("KMS encryption"; $p.kmsEncryption.score; $p.kmsEncryption.max;
      (if $p.kmsEncryption.evidence == true then $sec.encryption.provider else "no KMS provider configured" end)),
    pillar_line("Network policies"; $p.networkPolicies.score; $p.networkPolicies.max;
      (if $p.networkPolicies.evidence == true then "NetworkPolicies present" else "no NetworkPolicies on K10 namespace" end)),
    pillar_line("TLS verification"; $p.tlsVerification.score; $p.tlsVerification.max;
      (if $p.tlsVerification.evidence == true then "all profiles verify TLS" else "\($p.tlsVerification.profilesSkippingTls | length) profile(s) skip TLS verification" end)),
    ( if $r.biggestGap != null and $r.biggestGap.pointsLost > 0 then
        "",
        "  @C_CYAN@Biggest gap:@C_RESET@ @C_BOLD@\($r.biggestGap.pillar)@C_RESET@ (-\($r.biggestGap.pointsLost) points)"
      else empty end ),
    ( if ($p.tlsVerification.profilesSkippingTls | length) > 0 then
        "  @C_RED@Profile(s) skipping TLS verification:@C_RESET@",
        ( $p.tlsVerification.profilesSkippingTls[] | "    - " + .name )
      else empty end );
# The level of a best-practice line is the level of the HTML report, from the same
# place: the report's own bestPracticesCatalog (key, severity) and, for
# storageRepositoryMaintenance, the rule that follows the VALUE (kdl-json-to-html.sh:
# bpSevMap and bpSeverityOf). A line is [OK] when the value is a passing one,
# [INFO] when it could not be assessed or does not apply (N/A), and otherwise [FAIL]
# (crit), [WARN] (warn) or [INFO] (info). Spacing after the tag is by level.
def bp_ok($v):
  (["CONFIGURED","IN_USE","ENABLED","COMPLETE","OK","VALID","COMPLIANT"] | index($v | tostring)) != null or ($v == true);
def bp_sev($cat; $key; $v):
  ( [ $cat[] | select(.key == $key) ] | .[0] ) as $c
  | if $c == null then null
    else ( if $c.severity == "value-dependent" then $c.baseSeverity else $c.severity end ) as $base
      | if $key == "storageRepositoryMaintenance" then
          ( if $v == "FAILING" then "crit"
            elif ($v == "FAILING_INACTIVE") or ($v == "BLOCKED_DR_OWNERSHIP") or ($v == "DISABLED_BY_CONFIG") then "warn"
            elif $v == "NOT_CONFIGURED" then null
            else $base end )
        else $base end
    end;
def bp_tag($cat; $key; $v):
  if ($v == "NOT_ASSESSED") or ($v == "N/A") then "@C_CYAN@[INFO]@C_RESET@  "
  elif bp_ok($v) then "@C_GREEN@[OK]@C_RESET@ "
  else
    ( bp_sev($cat; $key; $v) ) as $s
    | if $s == "crit" then "@C_RED@[FAIL]@C_RESET@ "
      elif $s == "warn" then "@C_YELLOW@[WARN]@C_RESET@  "
      else "@C_CYAN@[INFO]@C_RESET@  " end
  end;

def sec_bestpractices:
  .bestPractices as $bp
  | (.bestPracticesCatalog // []) as $cat
  | .disasterRecovery as $dr
  | .coverage as $cov
  | .virtualization as $vz
  | .k10InfraVolumes as $iv
  | .k10Resources.summary as $kr
  | .retentionAnalysis as $ra
  | .storageRepositories as $sr
  | .k10Configuration.security as $sec
  | ((.rbacLimited.denied // []) | index("list namespaces (cluster-wide)") != null) as $nsdenied
  | ($iv.storageClassUnresolvedCount + $iv.backendUnrecognisedCount) as $backendUnassessed
  | "",
    "@C_BOLD@[LIST] Best Practices Compliance@C_RESET@",
    ( if $bp.disasterRecovery == "ENABLED" then
        "  \(bp_tag($cat; "disasterRecovery"; $bp.disasterRecovery))Disaster Recovery:    @C_GREEN@ENABLED@C_RESET@ (\($dr.mode))"
      elif $dr.enabled == true then
        "  \(bp_tag($cat; "disasterRecovery"; $bp.disasterRecovery))Disaster Recovery:    @C_YELLOW@\($dr.status)@C_RESET@ (\($dr.mode))"
      else
        "  \(bp_tag($cat; "disasterRecovery"; $bp.disasterRecovery))Disaster Recovery:    @C_RED@NOT ENABLED@C_RESET@"
      end ),
    ( if $bp.immutability == "ENABLED" then
        "  \(bp_tag($cat; "immutability"; $bp.immutability))Immutability:         @C_GREEN@ENABLED@C_RESET@ (\(.profiles.immutableCount) profiles)"
      else
        "  \(bp_tag($cat; "immutability"; $bp.immutability))Immutability:         @C_YELLOW@NOT CONFIGURED@C_RESET@"
      end ),
    ( if $bp.policyPresets == "IN_USE" then
        "  \(bp_tag($cat; "policyPresets"; $bp.policyPresets))Policy Presets:       @C_GREEN@IN USE@C_RESET@ (\(.policyPresets.count) presets)"
      elif $bp.policyPresets == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "policyPresets"; $bp.policyPresets))Policy Presets:       NOT ASSESSED (\(.policyPresets.reason // "the list of policy presets could not be read"))"
      else
        "  \(bp_tag($cat; "policyPresets"; $bp.policyPresets))Policy Presets:       Not used (optional - standardizes SLAs)"
      end ),
    ( if $bp.monitoring == "ENABLED" then
        ( if .monitoring.prometheusRemoteWrite.enabled == true then
            "  \(bp_tag($cat; "monitoring"; $bp.monitoring))Monitoring:           @C_GREEN@ENABLED@C_RESET@ (Prometheus + remote write)"
          else
            "  \(bp_tag($cat; "monitoring"; $bp.monitoring))Monitoring:           @C_GREEN@ENABLED@C_RESET@ (Prometheus)"
          end )
      else
        "  \(bp_tag($cat; "monitoring"; $bp.monitoring))Monitoring:           @C_YELLOW@NOT ENABLED@C_RESET@"
      end ),
    ( if $bp.resourceLimits == "CONFIGURED" then
        "  \(bp_tag($cat; "resourceLimits"; $bp.resourceLimits))Resource Limits:      @C_GREEN@CONFIGURED@C_RESET@"
      else
        "  \(bp_tag($cat; "resourceLimits"; $bp.resourceLimits))Resource Limits:      @C_CYAN@PARTIAL@C_RESET@ (informational, not a warning - \($kr.withoutLimits) container(s) without limits; service-mesh/monitoring sidecars routinely lack them)"
      end ),
    ( if $bp.namespaceProtection == "COMPLETE" then
        "  \(bp_tag($cat; "namespaceProtection"; $bp.namespaceProtection))Namespace Protection: @C_GREEN@COMPLETE@C_RESET@"
      elif $bp.namespaceProtection == "NOT_ASSESSED" then
        ( if $cov.protection.policySetPartial == true and ($nsdenied | not) then
            "  \(bp_tag($cat; "namespaceProtection"; $bp.namespaceProtection))Namespace Protection: NOT ASSESSED (partial policy set - policies in unreadable namespaces may protect the namespaces reported unmatched)"
          elif $nsdenied then
            "  \(bp_tag($cat; "namespaceProtection"; $bp.namespaceProtection))Namespace Protection: NOT ASSESSED (RBAC-limited - cluster-wide namespace listing was denied)"
          else
            "  \(bp_tag($cat; "namespaceProtection"; $bp.namespaceProtection))Namespace Protection: NOT ASSESSED (\($cov.protection.unresolvedPolicyCount) policy selector(s) use an operator KDL does not evaluate)"
          end )
      else
        ( if ($cov.unprotectedBreakdown.status // "OK") == "NOT_ASSESSED" then
            "  \(bp_tag($cat; "namespaceProtection"; $bp.namespaceProtection))Namespace Protection: GAPS DETECTED (\($cov.unprotectedNamespaces.count) total, actionable not assessed)"
          else
            "  \(bp_tag($cat; "namespaceProtection"; $bp.namespaceProtection))Namespace Protection: GAPS DETECTED (\($cov.unprotectedBreakdown.actionable) actionable / \($cov.unprotectedNamespaces.count) total)"
          end )
      end ),
    ( if $bp.vmProtection == "COMPLETE" then
        "  \(bp_tag($cat; "vmProtection"; $bp.vmProtection))VM Protection:        @C_GREEN@COMPLETE@C_RESET@ (\($vz.totalVMs) VMs)"
      elif $bp.vmProtection == "PARTIAL" then
        "  \(bp_tag($cat; "vmProtection"; $bp.vmProtection))VM Protection:        @C_YELLOW@PARTIAL@C_RESET@ (\($vz.protection.protectedVMs)/\($vz.totalVMs) VMs protected)"
      elif $bp.vmProtection == "NOT_CONFIGURED" then
        "  \(bp_tag($cat; "vmProtection"; $bp.vmProtection))VM Protection:        @C_RED@NOT CONFIGURED@C_RESET@ (\($vz.totalVMs) VMs unprotected)"
      elif $bp.vmProtection == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "vmProtection"; $bp.vmProtection))VM Protection:        NOT ASSESSED (partial policy set - a policy in an unreadable namespace may protect VMs listed as unprotected)"
      else
        "  \(bp_tag($cat; "vmProtection"; $bp.vmProtection))VM Protection:        \($bp.vmProtection // "N/A") (no VM to protect on this cluster)"
      end ),
    ( if $bp.vmSnapshotConsistency == "OK" then
        "  \(bp_tag($cat; "vmSnapshotConsistency"; $bp.vmSnapshotConsistency))VM snapshot consistency: @C_GREEN@OK@C_RESET@ (no crash-consistent VM restore point)"
      elif $bp.vmSnapshotConsistency == "WARN" then
        "  \(bp_tag($cat; "vmSnapshotConsistency"; $bp.vmSnapshotConsistency))VM snapshot consistency: @C_YELLOW@WARN@C_RESET@ (\($vz.vmRestorePointConsistency.crashConsistent // 0) crash-consistent VM restore point(s) - the guest was not quiesced)"
      else
        "  \(bp_tag($cat; "vmSnapshotConsistency"; $bp.vmSnapshotConsistency))VM snapshot consistency: \($bp.vmSnapshotConsistency // "N/A") (no VM restore point to judge)"
      end ),
    ( if $bp.authentication == "CONFIGURED" then
        "  \(bp_tag($cat; "authentication"; $bp.authentication))Authentication:       @C_GREEN@CONFIGURED@C_RESET@ (\($sec.authentication.method))"
      else
        "  \(bp_tag($cat; "authentication"; $bp.authentication))Authentication:       @C_RED@NOT CONFIGURED@C_RESET@"
      end ),
    ( if $bp.encryption == "CONFIGURED" then
        "  \(bp_tag($cat; "encryption"; $bp.encryption))KMS Encryption:       @C_GREEN@CONFIGURED@C_RESET@ (\($sec.encryption.provider))"
      else
        "  \(bp_tag($cat; "encryption"; $bp.encryption))KMS Encryption:       @C_CYAN@NOT CONFIGURED@C_RESET@ (optional - for data-at-rest encryption)"
      end ),
    ( if $bp.auditLogging == "ENABLED" then
        "  \(bp_tag($cat; "auditLogging"; $bp.auditLogging))Audit Logging:        @C_GREEN@ENABLED@C_RESET@ (\($sec.auditLogging.targets // ""))"
      else
        "  \(bp_tag($cat; "auditLogging"; $bp.auditLogging))Audit Logging:        Not enabled (optional - SIEM integration)"
      end ),
    ( if $bp.snapshotRetentionHigh == "OK" then
        "  \(bp_tag($cat; "snapshotRetentionHigh"; $bp.snapshotRetentionHigh))Snapshot retention:   @C_GREEN@WITHIN LIMITS@C_RESET@ (no policy with snapshot retention >7)"
      elif $bp.snapshotRetentionHigh == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "snapshotRetentionHigh"; $bp.snapshotRetentionHigh))Snapshot retention:   NOT ASSESSED (partial policy set - policies in unreadable namespaces were not checked)"
      else
        "  \(bp_tag($cat; "snapshotRetentionHigh"; $bp.snapshotRetentionHigh))Snapshot retention:   @C_YELLOW@HIGH@C_RESET@ (\($ra.snapshotRetentionHigh.count) policy/policies with snapshot retention >7 - source SC I/O impact)",
        ( $ra.snapshotRetentionHigh.items[:5][] | "      - " + .name + " (max=" + (.max|tostring) + ")" )
      end ),
    ( if $bp.snapshotRetentionZero == "OK" then
        "  \(bp_tag($cat; "snapshotRetentionZero"; $bp.snapshotRetentionZero))Fast local recovery:  @C_GREEN@AVAILABLE@C_RESET@ (all backup policies retain at least 1 snapshot)"
      elif $bp.snapshotRetentionZero == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "snapshotRetentionZero"; $bp.snapshotRetentionZero))Fast local recovery:  NOT ASSESSED (partial policy set - policies in unreadable namespaces were not checked)"
      else
        "  \(bp_tag($cat; "snapshotRetentionZero"; $bp.snapshotRetentionZero))Fast local recovery:  @C_YELLOW@LIMITED@C_RESET@ (\($ra.snapshotRetentionZero.count) policy/policies with zero snapshot retention)",
        ( $ra.snapshotRetentionZero.items[:5][] | "      - " + . )
      end ),
    ( if $bp.exportRetentionExplicit == "OK" then
        "  \(bp_tag($cat; "exportRetentionExplicit"; $bp.exportRetentionExplicit))Export retention:     @C_GREEN@EXPLICIT@C_RESET@"
      elif $bp.exportRetentionExplicit == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "exportRetentionExplicit"; $bp.exportRetentionExplicit))Export retention:     NOT ASSESSED (partial policy set - policies in unreadable namespaces were not checked)"
      else
        "  \(bp_tag($cat; "exportRetentionExplicit"; $bp.exportRetentionExplicit))Export retention:     @C_YELLOW@IMPLICIT@C_RESET@ (\($ra.exportWithoutExplicitRetention.count) policy/policies with export but no explicit .retention)",
        ( $ra.exportWithoutExplicitRetention.items[:5][] | "      - " + . )
      end ),
    ( if $bp.clusterScopedResources == "CONFIGURED" then
        "  \(bp_tag($cat; "clusterScopedResources"; $bp.clusterScopedResources))Cluster-scoped:       @C_GREEN@CONFIGURED@C_RESET@ (CRDs/ClusterRoles backed up)"
      elif $bp.clusterScopedResources == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "clusterScopedResources"; $bp.clusterScopedResources))Cluster-scoped:       NOT ASSESSED (partial policy set - policies in unreadable namespaces were not checked)"
      else
        "  \(bp_tag($cat; "clusterScopedResources"; $bp.clusterScopedResources))Cluster-scoped:       Not configured (no policy with includeClusterResources, appType=cluster or the <k10-namespace>-cluster selector)"
      end ),
    ( if $bp.k10InfraVolumeAccessMode == "OK" then
        "  \(bp_tag($cat; "k10InfraVolumeAccessMode"; $bp.k10InfraVolumeAccessMode))K10 infra volumes:    @C_GREEN@RWO / BLOCK-BACKED@C_RESET@ (\($iv.total) Helm-created PVC(s))"
      elif $bp.k10InfraVolumeAccessMode == "NOT_ASSESSED" and $iv.total == 0 then
        "  \(bp_tag($cat; "k10InfraVolumeAccessMode"; $bp.k10InfraVolumeAccessMode))K10 infra volumes:    NOT ASSESSED (no Helm-created K10 PVC visible in \($iv.namespace))"
      elif $bp.k10InfraVolumeAccessMode == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "k10InfraVolumeAccessMode"; $bp.k10InfraVolumeAccessMode))K10 infra volumes:    NOT ASSESSED (all RWO, but backend shape undetermined on \($backendUnassessed) of \($iv.total) volume(s))"
      else
        "  \(bp_tag($cat; "k10InfraVolumeAccessMode"; $bp.k10InfraVolumeAccessMode))K10 infra volumes:    @C_YELLOW@REVIEW@C_RESET@ (\($iv.readWriteManyCount) RWX, \($iv.sharedFilesystemCount) on shared filesystem - RWO on block storage recommended)",
        ( $iv.findings[:5][] | "      - " + .name + ": " + (.reasons | join("; ")) )
      end ),
    ( if $bp.policiesWithoutExport == "OK" then
        "  \(bp_tag($cat; "policiesWithoutExport"; $bp.policiesWithoutExport))Export coverage:      @C_GREEN@ALL POLICIES EXPORT@C_RESET@"
      elif $bp.policiesWithoutExport == "NOT_ASSESSED" then
        "  \(bp_tag($cat; "policiesWithoutExport"; $bp.policiesWithoutExport))Export coverage:      NOT ASSESSED (partial policy set - policies in unreadable namespaces were not checked)"
      else
        "  \(bp_tag($cat; "policiesWithoutExport"; $bp.policiesWithoutExport))Export coverage:      @C_YELLOW@\(.policiesWithoutExport.count) policy/policies snapshot-only (no export)@C_RESET@",
        ( .policiesWithoutExport.items[:5][] | "      - " + . )
      end ),
    ( ( if ($sr.verdictDetail // "") != "" then " (" + $sr.verdictDetail + ")" else "" end ) as $tail
      | $bp.storageRepositoryMaintenance as $st
      | if $st == "OK" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: @C_GREEN@OK@C_RESET@ - \($sr.verdictGloss)\($tail)"
        elif $st == "FAILING" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: @C_RED@FAILING@C_RESET@ - \($sr.verdictGloss)\($tail)"
        elif $st == "FAILING_INACTIVE" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: @C_YELLOW@FAILING_INACTIVE@C_RESET@ - \($sr.verdictGloss)\($tail)"
        elif $st == "PARTIAL" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: @C_YELLOW@PARTIAL@C_RESET@ - \($sr.verdictGloss)\($tail)"
        elif $st == "BLOCKED_DR_OWNERSHIP" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: @C_YELLOW@BLOCKED_DR_OWNERSHIP@C_RESET@ - \($sr.verdictGloss)\($tail)"
        elif $st == "DISABLED_BY_CONFIG" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: @C_YELLOW@DISABLED_BY_CONFIG@C_RESET@ - \($sr.verdictGloss)\($tail)"
        elif $st == "NOT_ASSESSED" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: NOT_ASSESSED - \($sr.verdictGloss)\($tail)"
        elif $st == "NOT_CONFIGURED" then
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: NOT_CONFIGURED - \($sr.verdictGloss)\($tail)"
        else
          "  \(bp_tag($cat; "storageRepositoryMaintenance"; $st))Repository maintenance: \($st)"
        end ),
    ( $sr.verdictNotes[]? | select(. != "") | "          " + . ),
    ( .residualSnapshots as $rs
      | $bp.residualSnapshots as $v
      | if $v == "OK" then
          "  \(bp_tag($cat; "residualSnapshots"; $v))Residual snapshots:  @C_GREEN@OK@C_RESET@ (no local snapshot is retained by no live policy past \($rs.thresholdDays // 7)d)"
        elif $v == "PARTIAL" then
          "  \(bp_tag($cat; "residualSnapshots"; $v))Residual snapshots:  @C_YELLOW@PARTIAL@C_RESET@ (\($rs.unretained // 0) unretained past \($rs.thresholdDays // 7)d)"
        elif $v == "NOT_ASSESSED" then
          "  \(bp_tag($cat; "residualSnapshots"; $v))Residual snapshots:  NOT ASSESSED (a snapshot could not be assessed, or the ClusterRestorePoints could not be read)"
        elif $v == null then empty
        else
          "  \(bp_tag($cat; "residualSnapshots"; $v))Residual snapshots:  \($v)"
        end );

def sec_footer:
  ( .discoveryDurationSeconds ) as $e
  | "",
    "@C_GREEN@[OK] Discovery completed in \(if $e >= 60 then "\(($e / 60) | floor)m \($e % 60)s" else "\($e)s" end)@C_RESET@";
def isolate(f; $name):
  try f catch "  @C_YELLOW@[WARN] Section \($name) could not be rendered (jq error: \(. | tostring | .[0:120])); this is NOT an empty section@C_RESET@";

( isolate(sec_header; "header"), isolate(sec_license; "license"), isolate(sec_health; "health"),
  isolate(sec_restore; "restore"), isolate(sec_failed; "failed actions"), isolate(sec_stuck; "stuck actions"),
  isolate(sec_multicluster; "multi-cluster"), isolate(sec_reports; "reports policy"),
  isolate(sec_dr; "disaster recovery"), isolate(sec_immutability; "immutability"),
  isolate(sec_profiles; "profiles"), isolate(sec_presets; "presets"),
  isolate(sec_policies; "policies"), isolate(sec_import; "import policies"),
  isolate(sec_lastrun; "policy last run"), isolate(sec_duration; "run duration"),
  isolate(sec_rpo; "effective RPO"), isolate(sec_nsprotection; "namespace protection"),
  isolate(sec_policyanalysis; "policy analysis"), isolate(sec_nsstatus; "namespace status"),
  isolate(sec_k10resources; "K10 resources"), isolate(sec_catalog; "catalog"),
  isolate(sec_infravol; "K10 infrastructure volumes"),
  isolate(sec_storagerepo; "repository maintenance"), isolate(sec_orphaned; "orphaned restore points"),
  isolate(sec_residual; "residual snapshots"), isolate(sec_rpdist; "restore points by namespace"),
  isolate(sec_kanister; "kanister"), isolate(sec_transformsets; "transform sets"),
  isolate(sec_monitoring; "monitoring"), isolate(sec_virtualization; "virtualization"),
  isolate(sec_k10config; "K10 configuration"), isolate(sec_rbac; "RBAC"),
  isolate(sec_coveragesummary; "policy coverage summary"), isolate(sec_datausage; "data usage"),
  isolate(sec_storageclasses; "storage classes"), isolate(sec_ransomware; "ransomware readiness"),
  isolate(sec_bestpractices; "best practices"), isolate(sec_footer; "footer") )
KDL_RENDER_EOF
} > "$RENDER_PROGRAM"

# COLOR_* hold the characters \033; %b turns them into the real ESC byte, which
# sed does not do (it would eat the backslash). Empty stays empty.
_C_RED=$(printf '%b' "$COLOR_RED")
_C_YELLOW=$(printf '%b' "$COLOR_YELLOW")
_C_GREEN=$(printf '%b' "$COLOR_GREEN")
_C_BLUE=$(printf '%b' "$COLOR_BLUE")
_C_CYAN=$(printf '%b' "$COLOR_CYAN")
_C_BOLD=$(printf '%b' "$COLOR_BOLD")
_C_RESET=$(printf '%b' "$COLOR_RESET")

# Data is text, never markup: a value that reads like a colour marker (a policy
# called "@C_RED@") must print as typed, not turn the rest of the line red. The
# markers are plain text and one sed turns them into escapes over the WHOLE
# render, so the sequence "@C_" is neutralised in the DATA first (an SOH byte
# after the "@", which a JSON report cannot carry unescaped) and restored after
# the sed. A report without that sequence (every real one) is rendered as is.
_SOH=$(printf '\001')
RENDER_INPUT="$REPORT_JSON"
if grep -q '@C_' "$REPORT_JSON" 2>/dev/null; then
  RENDER_INPUT="$TEMP_DIR/kdl-render-input.json"
  # shellcheck disable=SC2016  # jq program: $vars are jq variables
  if ! jq -c --arg soh "$_SOH" '
      def neutral: gsub("@C_"; "@" + $soh + "C_");
      def esc: if type == "string" then neutral
               elif type == "array" then map(esc)
               elif type == "object" then with_entries(.key |= neutral | .value |= esc)
               else . end;
      esc' "$REPORT_JSON" > "$RENDER_INPUT"; then
    error "The terminal report could not be prepared from the JSON (jq error)."
    exit 1
  fi
fi

if ! jq -r -f "$RENDER_PROGRAM" "$RENDER_INPUT" > "$TEMP_DIR/kdl-render.txt"; then
  error "The terminal report could not be rendered from the JSON (jq error)."
  exit 1
fi

kdl_colorize() {
  sed \
    -e "s/@C_RED@/${_C_RED}/g" \
    -e "s/@C_YELLOW@/${_C_YELLOW}/g" \
    -e "s/@C_GREEN@/${_C_GREEN}/g" \
    -e "s/@C_BLUE@/${_C_BLUE}/g" \
    -e "s/@C_CYAN@/${_C_CYAN}/g" \
    -e "s/@C_BOLD@/${_C_BOLD}/g" \
    -e "s/@C_RESET@/${_C_RESET}/g" \
    -e "s/@${_SOH}C_/@C_/g" \
    "$TEMP_DIR/kdl-render.txt"
}

if [ -n "$OUTPUT_FILE" ]; then
  kdl_colorize > "$OUTPUT_FILE"
  echo "Output written to $OUTPUT_FILE" >&2
else
  kdl_colorize >&3
fi
