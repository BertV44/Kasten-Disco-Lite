#!/usr/bin/env python3
"""Draft kdl-report.schema.json: inference from many reports + a code-derived overlay.

    python3 kdl-schema-tools/build_schema.py OUT.json REPORT.json...

The first report fixes the key order and must come from the current KDL.sh (it
decides which top-level keys are required). Maintainer tooling, not shipped. The
committed schema is hand-maintained after this draft: diff the draft against it
and port what is intended (see README.md next to this file).
"""
import json, re, sys, copy, os
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from infer import N, emit

def _schema_version():
    """KDL_SCHEMA_VERSION, read from KDL.sh at the repository root: one source."""
    kdl = os.path.join(HERE, "..", "KDL.sh")
    for line in open(kdl):
        m = re.match(r'KDL_SCHEMA_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"', line)
        if m:
            return m.group(1)
    sys.exit("KDL_SCHEMA_VERSION not found in " + kdl)

SCHEMA_VERSION = _schema_version()
if len(sys.argv) < 3:
    sys.exit(__doc__)
OUT = sys.argv[1]
REPORTS = sys.argv[2:]

root = N()
for f in REPORTS:
    try:
        root.add(json.load(open(f)))
    except Exception as e:
        print("skip", f, e, file=sys.stderr)

def emit2(n, in_array=False):
    """like infer.emit but keeps insertion order and no x- noise except observed."""
    return emit(n, "", in_array)

draft = emit2(root)

# ---------------------------------------------------------------- helpers ---
def node(schema, path):
    """navigate a draft schema by '.a.b[].c' path; returns the sub-schema or None."""
    cur = schema
    for part in re.findall(r"\.[^.\[\]]+|\[\]", path):
        if part == "[]":
            cur = cur.get("items")
        else:
            cur = (cur.get("properties") or {}).get(part[1:])
        if cur is None:
            return None
    return cur

def typelist(s):
    t = s.get("type")
    if t is None: return []
    return t if isinstance(t, list) else [t]

def set_types(s, types):
    types = list(dict.fromkeys(types))
    s["type"] = types[0] if len(types) == 1 else types

warnings = []

def add_null(path):
    s = node(draft, path)
    if s is None:
        warnings.append("NULLABLE path not in draft: " + path); return
    t = typelist(s)
    if not t:
        return
    if "null" not in t:
        set_types(s, t + ["null"])

def set_enum(path, values, nullable=False):
    s = node(draft, path)
    if s is None:
        warnings.append("ENUM path not in draft: " + path); return
    obs = set(s.get("x-observed", []))
    miss = obs - set(values)
    if miss:
        warnings.append("ENUM %s: observed values not in code enum: %s" % (path, sorted(miss)))
    s["type"] = ["string", "null"] if nullable else "string"
    s["enum"] = list(values) + ([None] if nullable else [])
    s.pop("x-observed", None)

def force(path, schema):
    """replace the sub-schema at path wholesale."""
    parts = re.findall(r"\.[^.\[\]]+|\[\]", path)
    cur = draft
    for part in parts[:-1]:
        cur = cur["items"] if part == "[]" else cur["properties"][part[1:]]
    last = parts[-1]
    if last == "[]":
        cur["items"] = schema
    else:
        cur.setdefault("properties", {})[last[1:]] = schema

def drop_required(path, keys=None):
    s = node(draft, path)
    if s is None:
        warnings.append("drop_required path not in draft: " + path); return
    if keys is None:
        s.pop("required", None)
    else:
        s["required"] = [k for k in s.get("required", []) if k not in keys]
        if not s["required"]: s.pop("required")

STR = {"type": "string"}
INT = {"type": "integer"}
NUM = {"type": "number"}
BOOL = {"type": "boolean"}
def arr(items): return {"type": "array", "items": items}
def obj(props, req=None):
    o = {"type": "object", "properties": props}
    if req is not None: o["required"] = req
    return o
NSTR = {"type": ["string", "null"]}

# ------------------------------------------------- top-level descriptions ---
DESC = {
 "kdlVersion": "Version of the KDL script that produced the report.",
 "schemaVersion": "Version of this JSON report contract (semver), independent of kdlVersion. MAJOR: a key removed or renamed, or a type changed. MINOR: a key added, or an enum value added. PATCH: description-only correction of this schema. A report without schemaVersion predates KDL 2.8.0.",
 "generatedAt": "When the run started: UTC, RFC3339 without fraction (for example 2026-11-11T10:00:00Z), taken once at the start of the run. kdl-diff.sh --trend orders reports by it. null only if the host could not provide the date. Anonymization does not touch it.",
 "bestPracticesCatalog": "The best practices catalog: one entry per check in bestPractices, declared once in KDL.sh (BP_CATALOG_TABLE). Severity, label and documentation anchor for each key; the HTML report reads it.",
 "anonymized": "Present only when the report was written with --anonymize (see docs/anonymization.md). Describes the transformation; the salt is never written.",
 "platform": "Kubernetes or OpenShift, as detected.",
 "kastenVersion": "Kasten version string, or 'unknown'.",
 "kastenCompatibility": "Highest Kasten release this KDL build was validated against, and whether the cluster is newer.",
 "rbacLimited": "Cluster reads the run was denied. Anything denied makes the dependent sections partial or NOT_ASSESSED.",
 "policyCollection": "Which policies the run could see (cluster-wide, per namespace, or Kasten namespace only).",
 "license": "Kasten licence secrets and node consumption.",
 "health": "Pods, action totals and restore-action counters.",
 "multiCluster": "Kasten multi-cluster role.",
 "disasterRecovery": "Kasten Disaster Recovery policy state (Kasten DR / KDR).",
 "policyPresets": "Policy presets.",
 "kanister": "Kanister blueprints and bindings.",
 "transformSets": "TransformSets inventory.",
 "monitoring": "Prometheus and remote-write signals.",
 "virtualization": "Virtual machine platform, VM policies and VM protection.",
 "coverage": "Selector view of namespace protection (which namespaces policies target).",
 "policyAnalysis": "Empty, unresolvable, redundant and dangling-reference policy findings.",
 "policyRunStats": "Last runs, durations, phase breakdown and effective RPO per policy.",
 "k10Resources": "Kasten pods, containers and deployments.",
 "catalog": "Catalog volume size and free space.",
 "orphanedRestorePoints": "RestorePoints and ClusterRestorePoints whose policy no longer exists.",
 "residualSnapshots": "Local snapshots (RestorePointContents) kept past the threshold, and the expiry overview.",
 "dataUsage": "PVC capacity, snapshot data, export storage and deduplication.",
 "k10Configuration": "Helm values and settings of the Kasten install.",
 "k10Rbac": "Kasten roles, bindings and subjects.",
 "ransomwareReadiness": "Score, grade and pillars of the ransomware readiness synthesis.",
 "bestPractices": "One status string per best-practice check; the value sets are per-check enums.",
 "cluster": "Kubernetes version and distribution.",
 "failedActionsTop5": "The five most recent failed actions.",
 "stuckActions": "Actions Running past the threshold.",
 "namespaceProtectionStatus": "Proof view of protection: last successful backup per namespace.",
 "restorePointsByNamespace": "Top namespaces by restore point count.",
 "profileValidation": "Validation state of each location profile.",
 "reportsPolicy": "State of the k10-system-reports-policy.",
 "storageClasses": "StorageClasses.",
 "volumeSnapshotClasses": "VolumeSnapshotClasses and the CSI / in-tree provisioner classification.",
 "importPolicies": "Import policies.",
 "policiesWithoutExport": "Application policies with no export action.",
 "k10InfraVolumes": "PVCs of the Kasten services and their access-mode findings.",
 "storageRepositories": "Kopia repositories and the maintenance verdict.",
 "retentionAnalysis": "Snapshot and export retention findings.",
 "collectionFlags": "Collection options that change what the report can say.",
 "immutabilitySignal": "True when an immutable location profile was detected.",
 "immutabilityDays": "Immutability period of the profiles, in days (0 when none).",
 "policies": "Every policy read, with selector, retention and export view.",
 "profiles": "Location and infrastructure profiles.",
}

# -------------------------------------------------------------- nullables ---
for p in """
.kastenCompatibility.detectedMajorMinor
.multiCluster.clusterCount .multiCluster.primaryName .multiCluster.clusterId
.disasterRecovery.quickMode .disasterRecovery.localCatalogSnapshot .disasterRecovery.exportCatalogSnapshot
.disasterRecovery.lastSuccessfulRun
.monitoring.prometheusRemoteWrite.enabled .monitoring.prometheusRemoteWrite.configSource
.catalog.freeSpacePercent .catalog.usedPercent
.residualSnapshots.oldestUnretainedDays
.k10Configuration.security.authentication.details .k10Configuration.security.encryption.details
.k10Configuration.security.auditLogging.targets .k10Configuration.security.customCaCertificate
.k10Configuration.dashboardAccess.host
.k10Configuration.datastore.contentCacheSizeMB .k10Configuration.datastore.metadataCacheSizeMB
.k10Configuration.persistence.storageClass .k10Configuration.clusterName
.k10Configuration.nonDefaultSettings.items
""".split():
    pass  # applied after type fix-up below (null-only nodes need a base type first)

# ------------------------------------------------- base types for null-only ---
BASE = {
 ".catalog.freeSpacePercent": ["number", "null"],
 ".catalog.usedPercent": ["number", "null"],
 ".multiCluster.clusterId": ["string", "null"],
 ".multiCluster.primaryName": ["string", "null"],
 ".multiCluster.clusterCount": ["integer", "null"],
 ".k10Configuration.clusterName": ["string", "null"],
 ".k10Configuration.datastore.contentCacheSizeMB": ["string", "null"],
 ".k10Configuration.datastore.metadataCacheSizeMB": ["string", "null"],
 ".k10Configuration.persistence.storageClass": ["string", "null"],
 ".k10Configuration.nonDefaultSettings.items": ["string", "null"],
 ".k10Configuration.security.authentication.details": ["string", "null"],
 ".k10Configuration.security.encryption.details": ["string", "null"],
 ".k10Configuration.security.auditLogging.targets": ["string", "null"],
 ".k10Configuration.security.customCaCertificate": ["string", "null"],
 ".k10Configuration.dashboardAccess.host": ["string", "null"],
 ".kastenCompatibility.detectedMajorMinor": ["string", "null"],
 ".disasterRecovery.lastSuccessfulRun": ["string", "null"],
 ".disasterRecovery.quickMode": ["boolean", "null"],
 ".disasterRecovery.localCatalogSnapshot": ["boolean", "null"],
 ".disasterRecovery.exportCatalogSnapshot": ["boolean", "null"],
 ".monitoring.prometheusRemoteWrite.enabled": ["boolean", "null"],
 ".monitoring.prometheusRemoteWrite.configSource": ["string", "null"],
 ".residualSnapshots.oldestUnretainedDays": ["number", "null"],
 ".policyCollection.namespacesAttempted": ["integer", "null"],
 ".policyCollection.namespacesRead": ["integer", "null"],
 ".policies.items[].presetRef": ["string", "null"],
 ".policies.items[].exports[].blockModeProfile": ["string", "null"],
 ".policies.items[].exports[].profile": ["string", "null"],
 ".policies.items[].frequency": ["string", "null"],
 ".policies.items[].subFrequency": ["object", "null"],
 ".profiles.items[].vbrRepoName": ["string", "null"],
 ".profiles.items[].vbrRepoType": ["string", "null"],
 ".profileValidation.items[].error": ["string", "null"],
 ".residualSnapshots.items[].physicalSizeBytes": ["number", "null"],
 ".policyAnalysis.emptyPolicies[].paused": ["boolean", "null"],
 ".policyAnalysis.policiesWithNonExistingReferences[].pausedReason": ["string", "null"],
 ".storageRepositories.summary.message": ["string", "null"],
}
for p, t in BASE.items():
    s = node(draft, p)
    if s is None:
        warnings.append("BASE path not in draft: " + p); continue
    ex = typelist(s)
    # keep structure (properties) when the observed node was an object
    s["type"] = t
    s.pop("x-observed", None)

# ------------------------------------------- always-nullable additions -----
for p in """
.policyAnalysis.resolved[].frequency .policyAnalysis.resolved[].namespace .policyAnalysis.resolved[].paused
.policyAnalysis.resolved[].pausedReason
.policyAnalysis.emptyPolicies[].frequency .policyAnalysis.emptyPolicies[].namespace
.policyAnalysis.policiesWithNonExistingReferences[].frequency .policyAnalysis.policiesWithNonExistingReferences[].namespace
.policyAnalysis.policiesWithNonExistingReferences[].paused
.policies.items[].namespace .policies.items[].paused .policies.items[].pausedReason
.policies.items[].exportRetention .policies.items[].exports[].exportData .policies.items[].exports[].frequency
.policies.items[].exports[].retention
.policyRunStats.effectiveRpo.items[].namespace .policyRunStats.effectiveRpo.items[].paused
.policyRunStats.effectiveRpo.items[].pausedReason
.policyRunStats.lastRuns[].namespace .policyRunStats.lastRuns[].lastRun
.policyRunStats.lastRuns[].lastRun.error
.policyRunStats.phaseBreakdown.byPolicy[].namespace
.profiles.items[].protectionPeriod .profiles.items[].locationType
.k10Rbac.subjects.items[].namespace .k10Rbac.clusterRoleBindings.items[].subjects[].namespace
.k10Rbac.roleBindings.items[].subjects[].namespace
.residualSnapshots.items[].expiresAt
.license.licenses[].daysRemaining .orphanedRestorePoints.items[].created
.residualSnapshots.items[].ageDays .residualSnapshots.items[].refTime .residualSnapshots.expiry.items[].ageDays
.policyRunStats.lastRuns[].lastRun.duration
""".split():
    add_null(p)

# --------------------------------------------------------------- enums ------
OK_NA = ["OK", "NOT_ASSESSED"]
OK_WARN_NA = ["OK", "WARN", "NOT_ASSESSED"]
BP = {
 "disasterRecovery": ["ENABLED", "NOT_ENABLED", "CONFIGURED_INCOMPLETE", "CONFIGURED_NOT_HEALTHY"],
 "immutability": ["ENABLED", "NOT_CONFIGURED"],
 "policyPresets": ["IN_USE", "NOT_USED"],
 "monitoring": ["ENABLED", "NOT_ENABLED"],
 "resourceLimits": ["CONFIGURED", "PARTIAL"],
 "namespaceProtection": ["COMPLETE", "GAPS_DETECTED", "NOT_ASSESSED"],
 "vmProtection": ["COMPLETE", "N/A", "NOT_ASSESSED", "NOT_CONFIGURED", "PARTIAL"],
 "vmSnapshotConsistency": ["N/A", "OK", "WARN"],
 "authentication": ["CONFIGURED", "NOT_CONFIGURED"],
 "encryption": ["CONFIGURED", "NOT_CONFIGURED"],
 "auditLogging": ["ENABLED", "NOT_ENABLED"],
 "snapshotRetentionHigh": OK_WARN_NA,
 "snapshotRetentionZero": OK_WARN_NA,
 "exportRetentionExplicit": OK_WARN_NA,
 "clusterScopedResources": ["CONFIGURED", "NOT_CONFIGURED", "NOT_ASSESSED"],
 "policiesWithoutExport": OK_WARN_NA,
 "k10InfraVolumeAccessMode": OK_WARN_NA,
 "storageRepositoryMaintenance": ["OK", "PARTIAL", "FAILING", "FAILING_INACTIVE", "BLOCKED_DR_OWNERSHIP",
                                  "DISABLED_BY_CONFIG", "NOT_CONFIGURED", "NOT_ASSESSED"],
 "residualSnapshots": ["OK", "PARTIAL", "NOT_ASSESSED"],
}
for k, v in BP.items():
    set_enum(".bestPractices." + k, v)

SEL_KIND = ["", "catchall", "appScoped", "unrecognised", "matchNames", "matchLabels", "matchExpressions",
            "matchNames+matchLabels", "matchNames+matchExpressions", "matchLabels+matchExpressions",
            "matchNames+matchLabels+matchExpressions"]
ENUMS = {
 ".platform": ["Kubernetes", "OpenShift"],
 ".policyCollection.mode": ["cluster", "per-namespace", "k10-only"],
 ".policyCollection.namespaceSource": ["all-namespaces", "namespaces", "projects", "none"],
 ".license.status": ["NOT_FOUND", "UNPARSEABLE", "PRESENT", "ERROR"],
 ".license.licenses[].type": ["TRIAL", "STARTER", "ENTERPRISE"],
 ".license.licenses[].status": ["VALID", "EXPIRED", "UNKNOWN"],
 ".license.nodeConsumption.status": ["OK", "NOT_ASSESSED", "EXCEEDED"],
 ".license.nodeConsumption.paidStatus": ["OK", "NOT_ASSESSED", "NO_PAID_LICENSE", "EXCEEDS_PAID"],
 ".multiCluster.role": ["none", "primary", "secondary"],
 ".disasterRecovery.status": ["ENABLED", "NOT_ENABLED", "CONFIGURED_INCOMPLETE", "CONFIGURED_NOT_HEALTHY"],
 ".virtualization.platform": ["None", "KubeVirt", "OpenShift Virtualization", "SUSE Virtualization (Harvester)"],
 ".coverage.protection.status": OK_NA,
 ".orphanedRestorePoints.status": ["OK", "PARTIAL", "NOT_ASSESSED"],
 ".orphanedRestorePoints.items[].attributedBy": ["label", "actionName"],
 ".orphanedRestorePoints.items[].kind": ["RestorePoint", "ClusterRestorePoint"],
 ".residualSnapshots.status": OK_NA,
 ".residualSnapshots.expiry.status": OK_NA,
 ".residualSnapshots.items[].kind": ["RestorePointContent", "ClusterRestorePoint"],
 ".residualSnapshots.expiry.items[].kind": ["RestorePointContent", "ClusterRestorePoint"],
 ".ransomwareReadiness.grade": ["A", "B", "C", "D", "F"],
 ".k10Configuration.source": ["helm-cli", "helm-secret", "skipped", "none"],
 ".k10Configuration.security.authentication.method": ["none", "OIDC", "LDAP", "OpenShift OAuth", "Basic Auth", "Token"],
 ".k10Configuration.security.encryption.provider": ["none", "AWS KMS", "Azure Key Vault", "HashiCorp Vault"],
 ".k10Configuration.dashboardAccess.method": ["ClusterIP", "Ingress", "Route", "External Gateway"],
 ".failedActionsTop5.status": OK_NA,
 ".failedActionsTop5.items[].kind": ["BackupAction", "ExportAction", "RestoreAction"],
 ".stuckActions.items[].kind": ["BackupAction", "ExportAction", "RestoreAction"],
 ".k10InfraVolumes.source": ["cluster-wide", "namespace-scoped"],
 ".k10InfraVolumes.scope": ["none", "helm-release", "helm-release+known-name", "known-name"],
 ".k10InfraVolumes.items[].origin": ["helm", "known-name"],
 ".dataUsage.exportStorage.dataSource": ["none", "reports"],
 ".cluster.distribution": ["Kubernetes", "OpenShift", "AKS", "EKS", "GKE", "Harvester", "K3s", "Rancher/RKE"],
 ".policies.items[].scope": ["namespace", "virtualMachine"],
 ".policies.items[].pausedState": ["enabled", "paused", "unknown"],
 ".policies.pausedSchemaStatus": ["schema_confirmed", "schema_absent"],
 ".policyAnalysis.summary.pausedSchemaStatus": ["schema_confirmed", "schema_absent"],
 ".policyRunStats.effectiveRpo.summary.pausedSchemaStatus": ["schema_confirmed", "schema_absent"],
 ".policyRunStats.effectiveRpo.items[].pausedState": ["enabled", "paused", "unknown"],
 ".profiles.items[].profileType": ["location", "infrastructure", "undetermined"],
 ".volumeSnapshotClasses.provisionerClassification.classificationSource": ["csidriver-api", "name-heuristic"],
 ".volumeSnapshotClasses.provisionerClassification.items[].class": ["csi", "inTree", "unknown"],
 ".storageRepositories.severityGateRules[].kind": ["principle", "active", "quiet"],
 ".storageRepositories.schedulerStateRules[].kind": ["principle", "state"],
}
for p in ("emptyPolicies", "unresolvablePolicies", "resolved", "policiesWithNonExistingReferences"):
    ENUMS[".policyAnalysis.%s[].pausedState" % p] = ["enabled", "paused", "unknown"]
    ENUMS[".policyAnalysis.%s[].scope" % p] = ["namespace", "virtualMachine"]
    ENUMS[".policyAnalysis.%s[].selectorKind" % p] = SEL_KIND

# paused reasons are open-ended by construction (schemaStatus or unexpected_value)
# -> plain nullable string, handled via add_null above.

# ------------------------------------------------------ item shapes by code --
force(".rbacLimited.denied", arr(STR))
force(".license.unparseable", arr(obj({"secret": STR, "reason": STR}, ["secret", "reason"])))
force(".license.nodeLimitAggregate.fromReportCR", {"type": ["integer", "string", "null"]})
force(".license.nodeLimitAggregate.fromPaidSecrets", {"type": ["integer", "string"]})
force(".license.nodeConsumption.limit", {"type": ["integer", "string"]})
force(".license.nodeConsumption.paidLimit", {"type": ["integer", "string"]})
force(".kanister.bindings.items", arr(obj({"name": STR, "namespace": STR, "blueprint": STR}, ["name", "namespace", "blueprint"])))
force(".policyPresets.items", arr(obj({"name": STR, "frequency": NSTR, "retention": {"type": ["object", "null"]},
    "exports": arr(obj({"frequency": NSTR, "retention": {"type": ["object", "null"]}, "profile": NSTR}))}, ["name"])))
force(".transformSets.items", arr(obj({"name": STR, "transformCount": INT}, ["name", "transformCount"])))
force(".coverage.protection.unresolvedPolicies", arr(STR))
force(".coverage.protection.nonStandardPatterns", arr(obj({"policy": STR, "patterns": arr(STR)}, ["policy", "patterns"])))
force(".coverage.unprotectedBreakdown.backedUpDespiteSelectorNamespaces", arr(STR))
force(".policyCollection.namespacesDenied", arr(STR))
force(".policies.additionalExport.sameProfileTwice", arr(STR))
force(".virtualization.protection.unprotectedVmList", arr(STR))
force(".virtualization.vmPolicies.items", arr(obj({
    "name": STR, "frequency": STR, "actions": arr(STR), "vmRefs": arr(STR), "vmNamespaces": arr(STR),
    "vmLabels": {"type": "object", "additionalProperties": STR},
    "selectorKind": {"type": "string", "enum": ["byRef+byLabel", "byLabel", "byRef", "unknown"]}},
    ["name", "frequency", "actions", "vmRefs", "vmNamespaces", "vmLabels", "selectorKind"])))
force(".virtualization.vms", arr(obj({
    "name": STR, "namespace": STR, "status": STR, "ready": BOOL, "freezeDisabled": BOOL, "protected": BOOL,
    "protectedBy": arr(STR),
    "protectionSource": {"type": "string", "enum": ["vm+namespace", "vm", "namespace", "none"]}},
    ["name", "namespace", "status", "ready", "freezeDisabled", "protected", "protectedBy", "protectionSource"])))
force(".stuckActions.items", arr(obj({
    "kind": {"type": "string", "enum": ["BackupAction", "ExportAction", "RestoreAction"]},
    "name": STR, "namespace": STR, "policy": STR, "timestamp": STR, "ageHours": NUM},
    ["kind", "name", "namespace", "policy", "timestamp", "ageHours"])))
force(".volumeSnapshotClasses.csiDriversWithoutVsc.drivers", arr(STR))
force(".volumeSnapshotClasses.provisionerClassification.inTree.provisioners", arr(STR))
force(".volumeSnapshotClasses.provisionerClassification.unrecognised.provisioners", arr(STR))
force(".storageRepositories.items[].backgroundProcessTimeout", {"type": ["string", "null"]})
force(".storageRepositories.items[].backgroundProcessTimeoutSeconds", {"type": ["number", "null"]})
force(".storageRepositories.items[].nonK10MaintenanceCorroborated", {"type": ["boolean", "null"]})
force(".k10InfraVolumes.excluded", arr(obj({"name": STR, "accessModes": arr(STR), "storageClass": NSTR,
                                           "origin": STR, "reason": {"type": ["string", "null"]}}, ["name"])))
force(".k10InfraVolumes.findings", arr(obj({
    "name": STR, "accessModes": arr(STR), "storageClass": NSTR, "provisioner": NSTR, "rwx": BOOL,
    "sharedFilesystemBackend": {"type": ["boolean", "null"]}, "reasons": arr(STR)},
    ["name", "reasons"])))
# policyAnalysis.unresolvablePolicies shares the item shape of .resolved
us = node(draft, ".policyAnalysis.unresolvablePolicies")
us["items"] = copy.deepcopy(node(draft, ".policyAnalysis.resolved[]"))
for k in ("targetedNamespaces", "nonExistingReferences"):
    e = node(draft, ".policyAnalysis.emptyPolicies[]")["properties"][k]
    e["items"] = STR
    e.pop("x-never-nonempty", None)
us.pop("x-never-nonempty", None)

for p, v in ENUMS.items():
    if node(draft, p) is None:
        warnings.append("ENUM path not in draft (skipped): " + p); continue
    set_enum(p, v)

# ----------------------------------------------- dynamic-key / free maps -----
force(".coverage.namespacesInventory.items[].labels", {"type": "object", "additionalProperties": STR})
force(".policies.items[].selector.matchLabels", {"type": "object", "additionalProperties": STR})
force(".policies.items[].selector.matchNames", {"type": "array", "items": STR})
sel = node(draft, ".policies.items[].selector")
sel["type"] = ["string", "object"]
sel["x-selector"] = True

# --------------------------------------------- required relaxations (code) ---
# Producers that fall back to a reduced object, or that are fed by jq files.
drop_required(".license", ["nodeLimitAggregate", "nodeConsumption", "nearestExpiry"])
drop_required(".residualSnapshots.expiry", [k for k in node(draft, ".residualSnapshots.expiry")["required"] if k != "status"])
drop_required(".storageRepositories.summary")
drop_required(".storageRepositories.k10MaintenancePreconditions.backgroundMaintenanceFeature")
drop_required(".storageRepositories.k10MaintenancePreconditions.drOwnershipBlock")
drop_required(".policies.items[].selector")

# ---------------------------------------------------- storage repo items -----
SR = ".storageRepositories.items[]"
for k, vals, nl in [
  ("status", ["OK", "STALE", "OVERDUE", "IDLE", "UNKNOWN", "NEVER_RAN", "FAILING", "FAILING_STALE", "DISABLED", "READ_ONLY"], False),
  ("statusLevel", ["error", "warn", "info", "ok"], False),
  ("k10SchedulerState", ["read-only", "blocked", "running", "maintenance-off", "scheduled", "parked", "dropped"], True),
  ("k10SchedulerPodType", ["maintenance", "upgrade", "other", "scan"], True),
  ("severityGate", ["quiet", "active"], True),
  ("quietReason", ["dr-ownership-block", "maintenance-feature-off", "never-written", "count-zero", "no-restore-points",
                   "profile-unreachable", "no-retainer"], True),
  ("activeReason", ["written", "undated", "retained", "retained-uncounted", "expiring", "unverified"], True),
  ("strandedSignal", ["pure-garbage", "mostly-garbage", "index-garbage", "none"], True),
  ("successEvidence", ["both", "procedure", "tasks", "none"], False),
  ("orphanReason", ["profile-deleted", "policy-deleted", "policy-stopped-exporting", "namespace-recreated",
                    "namespace-deleted"], True),
  ("gateReason", ["count-zero", "no-restore-points", "profile-unreachable", "no-retainer"], True),
  ("appNamespaceState", ["live", "recreated", "absent"], True),
  ("repositoryRole", ["import", "export"], True),
  ("maintenanceInfoCause", ["never-processed", "scans-only", "attempts-evicted"], True),
  ("maintenanceFailureCause", ["clock-skew"], True),
  ("ownerStopped", ["deleted", "no-longer-exports"], True),
]:
    if node(draft, SR + "." + k) is None:
        warnings.append("SR key not in draft: " + k); continue
    set_enum(SR + "." + k, vals, nl)

# --------------------------------------------------------------- finalize ---
INTEGER_NAME = re.compile(r"(Count|Bytes|Total|count|total|replicas|ready|running|available|samples|rank|"
                          r"completed|failed|finished|other|stale|users|groups|serviceAccounts|application|system|"
                          r"actionable|pods|containers|score|max|min|pointsLost|transformCount|exportCount|"
                          r"thresholdDays|thresholdHours|window)$")
# `max`/`min` stay numbers inside duration/retention blocks: see NUMERIC_KEEP.
NUMERIC_KEEP = re.compile(r"\.(averageDuration|phaseBreakdown|effectiveRpo)")

def finalize(s, path=""):
    t = typelist(s)
    # numbers
    if "integer" in t or "number" in t:
        key = path.rsplit(".", 1)[-1].replace("[]", "")
        want_int = bool(INTEGER_NAME.search(key)) and not (key in ("max", "min", "avg") and NUMERIC_KEEP.search(path)) \
                   and not key.endswith("Seconds") and not key.startswith("days")
        base = ["integer"] if want_int else ["number"]
        extra = [x for x in t if x not in ("integer", "number")]
        new = base + extra
        if "null" in extra: new = base + ["null"] + [x for x in extra if x != "null"]
        set_types(s, new)
    # null-only observed -> unconstrained
    if t == ["null"]:
        s.pop("type", None)
    s.pop("x-never-nonempty", None)
    s.pop("x-dynamic-keys", None)
    s.pop("x-selector", None)
    if "x-observed" in s:
        del s["x-observed"]
    for k, v in (s.get("properties") or {}).items():
        finalize(v, path + "." + k)
    if isinstance(s.get("items"), dict):
        finalize(s["items"], path + "[]")

finalize(draft)

# ------------------------------- 2.8.0 keys, forced after finalize() ---------
# Forced after finalize() so the integer / number heuristics do not reinterpret them.
COUNT = {"type": "integer"}
force(".generatedAt", {"type": ["string", "null"],
      "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$", "format": "date-time"})
force(".bestPracticesCatalog", {"type": "array", "items": {"type": "object", "properties": {
    "key": {"type": "string", "description": "Key of the check under bestPractices."},
    "severity": {"type": "string", "enum": ["crit", "warn", "info", "value-dependent"],
                 "description": "Severity of a finding. value-dependent: it depends on the status value, see rule and baseSeverity."},
    "baseSeverity": {"type": "string", "enum": ["crit", "warn", "info"],
                     "description": "Severity of a non-OK value when severity is value-dependent."},
    "label": STR,
    "doc": {"type": "string", "description": "Documentation file under docs/."},
    "rule": {"type": "string", "description": "Free text: how the severity follows the value. Present only for value-dependent checks."}},
    "required": ["key", "severity", "label", "doc"], "additionalProperties": False}})
force(".kastenCompatibility.schemaDrift", {"type": "object", "properties": {
    "status": {"type": "string", "enum": ["OK", "DRIFT", "NOT_ASSESSED"],
               "description": "OK: every inventoried field resolves in the served schema. DRIFT: at least one is absent (see missing). NOT_ASSESSED: a document could not be read, or Kasten predates the 9.0 baseline of the inventory; the counts beside it are not a verified zero."},
    "reason": {"type": ["string", "null"], "description": "Why the status is NOT_ASSESSED; null otherwise."},
    "summary": {"type": "string", "description": "The one-line verdict, printed verbatim in the terminal and the HTML."},
    "kastenVersion": STR, "validatedUpTo": STR,
    "generatedAt": {"type": "string", "description": "When the probe ran (UTC RFC3339); empty if the host could not provide the date."},
    "inventoryFields": COUNT, "fieldsChecked": COUNT, "fieldsPresent": COUNT,
    "fieldsOpaque": {"type": "integer", "description": "Fields below a free-form object: counted apart, never OK."},
    "fieldsSkippedByVersion": COUNT,
    "missing": {"type": "array", "items": STR, "description": "group/version Kind field path of each field absent from the served schema."},
    "groupsRead": arr(STR),
    "groupsUnreadable": arr(obj({"groupVersion": STR, "reason": STR}, ["groupVersion", "reason"])),
    "indexReadable": BOOL},
    "required": ["status", "reason", "summary", "missing", "groupsRead", "groupsUnreadable", "fieldsChecked"]})
# schemaDrift is published on every run: required in its section
_kc = node(draft, ".kastenCompatibility")
if "schemaDrift" not in _kc["required"]:
    _kc["required"].append("schemaDrift")
# anonymized: optional at the top level (only with --anonymize), closed like a section
force(".anonymized", {"type": "object", "properties": {
    "enabled": {"type": "boolean", "const": True},
    "schema": {"type": "integer", "description": "Version of the anonymization method."},
    "saltMode": {"type": "string", "enum": ["supplied", "random"],
                 "description": "supplied: --anonymize-salt or KDL_ANON_SALT, pseudonyms are stable across runs. random: one salt per run."},
    "stable": {"type": "boolean", "description": "True when pseudonyms are the same at every run (saltMode supplied)."},
    "hash": {"type": "string", "enum": ["sha256sum", "shasum", "openssl", "cksum", "none"],
             "description": "Hash tool used with a supplied salt (cksum does not resist a dictionary attack); none in random mode."},
    "pseudonymFormat": {"type": "string", "enum": ["class-NNNNNN", "class-NNNN"]},
    "identifiers": {"type": "integer", "description": "Number of distinct identifiers replaced."},
    "byClass": {"type": "object", "additionalProperties": {"type": "integer"},
                "description": "Identifiers replaced, per class (ns, policy, profile, ...). The classes present depend on the report."},
    "rules": {"type": "string", "description": "Where the rules are documented."},
    "notAnonymized": {"type": "array", "items": STR, "description": "What is deliberately left as is."}},
    "required": ["enabled", "schema", "saltMode", "stable", "hash", "pseudonymFormat", "identifiers", "byClass", "rules", "notAnonymized"]})

# ---------------------------------------------------------------- assemble ---
top = draft
props = top["properties"]
sections = {}
final_props = {}
# keep the order of the first reference report, then anything else
order = list(json.load(open(REPORTS[0])).keys())
keys = order + [k for k in props if k not in order]
for k in keys:
    if k not in props: continue
    s = props[k]
    if k in DESC: s = {**s, "description": DESC[k]} if False else s
    if s.get("type") == "object" and "properties" in s:
        s["additionalProperties"] = False
        s = {"description": DESC.get(k, ""), **{kk: vv for kk, vv in s.items()}}
        sections[k] = s
        final_props[k] = {"$ref": "#/$defs/" + k}
    else:
        s = {"description": DESC.get(k, ""), **s}
        final_props[k] = s
final_props["schemaVersion"] = {"description": DESC["schemaVersion"], "type": "string", "const": SCHEMA_VERSION,
                                "pattern": "^[0-9]+\\.[0-9]+\\.[0-9]+$"}
# put schemaVersion right after kdlVersion
ordered = {}
for k, v in final_props.items():
    if k == "schemaVersion": continue
    ordered[k] = v
    if k == "kdlVersion": ordered["schemaVersion"] = final_props["schemaVersion"]
if "schemaVersion" not in ordered: ordered["schemaVersion"] = final_props["schemaVersion"]

# required: every key KDL always publishes
OPTIONAL_TOP = {"anonymized"}   # present only with --anonymize
required = [k for k in ordered.keys() if k not in OPTIONAL_TOP]

defs = {}
for k in sections:
    defs[k] = sections[k]

schema = {
    "$schema": "https://json-schema.org/draft/2020-12/schema",
    "$id": "https://github.com/BertV44/Kasten-Disco-Lite/blob/main/kdl-report.schema.json",
    "title": "Kasten Discovery Lite report",
    "description": "Contract of the JSON written by KDL.sh --json. schemaVersion (const below) is bumped by the rules in docs/json-schema.md. additionalProperties is false at the top level and at the first level of every section: a key added to KDL.sh without updating this file fails validation, on purpose.",
    "type": "object",
    "properties": ordered,
    "required": required,
    "additionalProperties": False,
    "$defs": defs,
}

# --------------------------------------------------------- hoist primitives --
PRIMS = {
 json.dumps({"type": ["string", "null"]}): "nullableString",
 json.dumps({"type": ["boolean", "null"]}): "nullableBoolean",
 json.dumps({"type": ["integer", "null"]}): "nullableInteger",
 json.dumps({"type": ["number", "null"]}): "nullableNumber",
 json.dumps({"type": "integer"}): "count",
 json.dumps({"type": "array", "items": {"type": "string"}}): "stringList",
 json.dumps({"type": "string", "enum": OK_NA}): "okOrNotAssessed",
}
used = set()
def hoist(s):
    if isinstance(s, dict):
        for k, v in list(s.items()):
            if k == "$ref": continue
            if isinstance(v, dict):
                key = json.dumps(v)
                if key in PRIMS:
                    s[k] = {"$ref": "#/$defs/" + PRIMS[key]}; used.add(PRIMS[key])
                else:
                    hoist(v)
            elif isinstance(v, list):
                for e in v:
                    hoist(e)
        # items of arrays
    return s

# (hoist only property values and items; `type`/`enum` lists are untouched)
def walk_hoist(s):
    if not isinstance(s, dict): return
    for k in ("properties",):
        if k in s:
            for pk, pv in list(s[k].items()):
                key = json.dumps(pv)
                if key in PRIMS and "$ref" not in pv:
                    s[k][pk] = {"$ref": "#/$defs/" + PRIMS[key]}; used.add(PRIMS[key])
                else:
                    walk_hoist(pv)
    if "items" in s and isinstance(s["items"], dict):
        key = json.dumps(s["items"])
        if key in PRIMS:
            s["items"] = {"$ref": "#/$defs/" + PRIMS[key]}; used.add(PRIMS[key])
        else:
            walk_hoist(s["items"])
for k, v in defs.items():
    walk_hoist(v)

PRIM_DEFS = {
 "count": {"description": "Whole number: a counter or a measure published as an integer.", "type": "integer"},
 "nullableString": {"description": "null means unknown or not applicable, never an empty string.", "type": ["string", "null"]},
 "nullableBoolean": {"description": "Three-state: true, false, or null for unknown.", "type": ["boolean", "null"]},
 "nullableInteger": {"type": ["integer", "null"]},
 "nullableNumber": {"type": ["number", "null"]},
 "stringList": {"type": "array", "items": {"type": "string"}},
 "okOrNotAssessed": {"description": "NOT_ASSESSED means the computation failed or a read was refused: the counts beside it are not a verified zero.", "type": "string", "enum": OK_NA},
}
defs_out = {k: PRIM_DEFS[k] for k in sorted(used)}
defs_out.update(dict(sorted(defs.items(), key=lambda kv: list(ordered).index(kv[0]))))
schema["$defs"] = defs_out
json.dump(schema, open(OUT, "w"), indent=2, ensure_ascii=True)
open(OUT, "a").write("\n")
for w in warnings: print("WARN:", w, file=sys.stderr)
print("written", OUT, file=sys.stderr)
