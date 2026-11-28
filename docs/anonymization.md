# Anonymization (`--anonymize`)

Reports leave the customer's site. `--anonymize` replaces what identifies the
customer with pseudonyms, in the JSON report and therefore in the HTML rendered
from it, and in the terminal report, which KDL renders from that anonymized JSON.
It changes **no number, status, score, date or structure**: only identifier
strings (and the keys of label maps) are rewritten.

```bash
# Random salt: one-off report
./KDL.sh kasten-io --json --anonymize --output report-anon.json

# The terminal report, anonymized too (rendered from the anonymized JSON)
./KDL.sh kasten-io --anonymize --output report-anon.txt

# Fixed salt: same pseudonyms at every run, so two reports can be compared
KDL_ANON_SALT='a-long-secret' ./KDL.sh kasten-io --json --anonymize --output run1-anon.json
KDL_ANON_SALT='a-long-secret' ./KDL.sh kasten-io --json --anonymize --output run2-anon.json
./kdl-diff.sh run1-anon.json run2-anon.json

# Keep the pseudonym -> real name table at the customer (mode 600)
./KDL.sh kasten-io --json --anonymize --anonymize-map ./map.json --output report-anon.json

./kdl-json-to-html.sh report-anon.json report-anon.html
```

`kdl-diff.sh` (two reports and `--trend`) compares pseudonyms as names. When the
reports were not anonymized with the same salt (a random salt, different
`saltId`, or only some of them anonymized), it prints a warning at the top: the
counts and statuses stay comparable, but every line that compares names (added
or removed policies, profiles, subjects, licenses; the per-member rows of
`--trend`) is marked `[N/C]` / `not comparable` and is neither counted nor
judged.

| Option | Meaning |
|--------|---------|
| `--anonymize` | Anonymize the final JSON. With `--json` (or `--output FILE.json`) the anonymized JSON is written; otherwise the terminal report is rendered from the anonymized JSON. The raw report is written to neither stdout nor the output file |
| `--anonymize-salt VALUE`, `KDL_ANON_SALT` | Secret salt. The environment variable is preferred (an option value is visible in `ps`). No salt: a random one per run |
| `--anonymize-map FILE` | Write the table `original -> pseudonym` to FILE (mode 600, also when FILE already exists with another mode: the file is replaced, never merely truncated; a symbolic link is refused). It is the one file that undoes the anonymization: it stays on the customer side. It is never part of the report |

The report gains a top-level `anonymized` key (`enabled`, `saltMode`, `stable`,
`hash`, `saltId`, `identifiers`, `byClass`, `rules`). The salt is never written;
`saltId` is the first 8 characters of a one-way hash of it (null without a salt),
so that `kdl-diff.sh` can tell two reports that share their pseudonyms from two
that do not.

The raw report is only ever written to KDL's private temporary directory. If the
anonymization fails, KDL exits with status 1 and writes **no** report.

## How it works

One transformation of the final JSON, in three `jq` passes plus a check (programs
embedded in `KDL.sh`, no change to any collection section):

1. **Collect**: list the identifiers found in the report.
2. **Assign**: give each one a pseudonym.
3. **Apply**: rewrite the string values that sit at an identifier position, the
   sentences, and every label key (see "Where a value is rewritten").
4. **Check**: two controls on the anonymized report, either of which makes KDL exit
   with status 1 and write **no** report.
   - It is compared with the raw one: everything that is not an identifier position
     (numbers, booleans, enumerations, statuses, codes, the check keys, KDL's own
     texts) must be identical. Any difference is a defect of the anonymizer.
   - **Leak guard**: the replacement is applied again to the anonymized report, and
     nothing may be left to replace. A collected identifier that is still there (exact
     value, or as a delimited part of a sentence) sits at a key that no rule reached,
     typically a key added to the report and not to the lists of `KDL.sh`. The message
     names the key path (`.some.new.key[0]`), never the value. A bare word that is a
     word of KDL itself (`primary`, `monitoring`), a field name of the report or a
     sentinel is not a leak: `role: "primary"` next to a customer namespace called
     `primary` is the intended result.

### Where a value is rewritten

A customer may call a namespace `monitoring`, `authentication`, `primary`,
`live`, `csi` or `volumedata`: the words KDL itself writes in its enumerations
and check keys. A value is therefore rewritten by **position**, never by
equality with a collected name:

| Position | Rewritten |
|----------|-----------|
| Keys that carry an identifier (`name`, `namespace`, `profile`, `roleRef`, ...) and the lists of identifiers (`unprotectedNamespaces`, `storageClasses`, `vmRefs`, ...) | Every collected identifier in the value |
| A sentence (a value with a space: notes, error messages, details) | Every collected identifier, with the vocabulary guard below |
| A bare word at any other key (`role: "primary"`, `appNamespaceState: "live"`, `class: "csi"`, `kind: "volumedata"`, a status, a code) | Never a name. Only what is recognised by its shape: URL, host, IP, UUID, e-mail |
| `bestPracticesCatalog`, `severityGateRules`, `schedulerStateRules` (KDL's own constant tables), and the keys read by the report logic (`version`, `provisioner`, `driver`, dates, ...) | Never |

Vocabulary guard, in sentences: a collected name that is also a word of KDL's
texts (`monitoring`, `backup`, `state`, `frontend`, `primary`, ... and every field
name of the report) is replaced only where it is used **as a name**: inside a
dashed token (`x-monitoring-y`), quoted, next to a `/`, or right after
`namespace`, `ns`, `policy`, `profile`, `application`, `repository`, ... So
"monitoring is not configured" keeps its first word while "namespace monitoring
has no backup" does not name the customer. A bare use of such a word as a name
(`Not protected: monitoring, db`) is not recognised as one and is kept: the
price of never breaking KDL's own text. Names that are not KDL words are replaced
wherever they appear.

The vocabulary includes every value of an enumeration of `kdl-report.schema.json`
(`S3`, `Azure`, `GCS`, `NFS`, `error`, `warn`, `OK`, `NOT_ASSESSED`, ...) and the
values KDL passes through from the cluster at a free-string key (`backend`,
`locationType`). A profile called `S3` or `error` is therefore legitimate: its
name is pseudonymized at the name position, `backend: "S3"` stays, and the leak
guard does not mistake that enumeration for the name. A dotted path made only of
the report's own field names (`protection.status`, `status.details.modifiedTime`)
is KDL's text, not a use of a name: a customer called `status` does not rename the
field. The list of enumeration values is kept by hand in `KDL.sh`
(`ENUMV-BEGIN` / `ENUMV-END`); `kdl-anonymize-test.sh` fails when the schema has an
enumeration it lacks.

## The map file (`--anonymize-map`)

Without `--anonymize-map`, no table is written anywhere: with the default random
salt, nobody (the user included) can map a pseudonym back to its real name.

With it, KDL writes a JSON file, owner-only (mode 600), that lists every
replacement made in this report:

```json
{
  "ids":  { "kdrill-demo": "ns-048213", "storj-new": "profile-102944",
            "k10-route-kasten-io.apps.example.home": "host-382146.example.invalid" },
  "labk": { "lab-test": "label-231190" },
  "labv": { "k10-rbac-check": "lval-507727" },
  "counts": { "ns": 9, "policy": 6, "profile": 4, "repo": 9, "host": 2 },
  "warning": "Maps pseudonyms back to the real names. Keep it on the customer side; never send it."
}
```

- `ids`: real name -> pseudonym, for every identifier (names, hosts, IPs,
  UUIDs, ...);
- `labk` / `labv`: custom label keys and label values -> pseudonym;
- `counts`: how many pseudonyms of each class the report holds.

The salt is not in the file. To look a pseudonym up, search its value, for
example `jq -r '.ids | to_entries[] | select(.value == "policy-048213") | .key' map.json`.

Typical support workflow:

1. The customer runs KDL with `--anonymize --anonymize-map` and sends **only**
   the anonymized report.
2. Support answers with pseudonyms ("`policy-048213` has no export action").
3. The customer finds the real name in the map, which never left the site.

With a fixed salt (`KDL_ANON_SALT`) the pseudonyms are the same at every run,
so one map stays valid across reports and `kdl-diff.sh` can compare them; with
a random salt, each run needs its own map.

## What is replaced

An identifier is collected from three sources:

- **By the key that carries it**: `name` (of policies, profiles, repositories,
  RestorePoints, actions, PVCs, roles, blueprints, VMs, ...), `namespace`,
  `appName`, `appNamespace`, `targetNamespace`, `policy`, `policyName`,
  `displayName`, `profile`, `exportProfile`, `secret`, `customer`, license `id`,
  `pvcName`, `clusterName`, `primaryName`, `clusterId`, `bucket`, `container`,
  `target`, `region`, `host`, `endpoint`, `storageClass`, ... and the arrays
  that list them (`targetedNamespaces`, `unprotectedNamespaces`, `excludedApps`,
  `retainerPolicies`, `retainerOnDemandPolicies`, `retainerPausedPolicies`,
  `unresolvedPolicies`, `sameProfileTwice`, `protectedBy`, `namespacesDenied`,
  `vmNamespaces`, `matchNames`, `unprotectedVmList`, `storageClasses`, `vmRefs`, ...;
  `roleRef` is `Kind/name`, only the name is an identifier), the ConfigMap of a
  custom CA (`customCaCertificate`) and the host of the authentication provider
  (`details` under `authentication`).
  RBAC subjects are
  classified by their `kind` (User, Group, ServiceAccount).
- **By its shape, in any string** (values, error messages, notes, object keys):
  URLs (`scheme://host[:port]/path`, kept as `scheme://pseudonym[:port]`, path,
  query and credentials dropped; an IPv6 host stays between brackets), IPv4 and
  IPv6 addresses (bare or `[bracketed]`; `::1` is kept), AWS account ids inside
  an ARN (`arn:aws:iam::123456789012:...`), UUIDs, e-mail addresses, host names
  under a domain learned from the host-bearing keys (`oc11.home` once a route is
  `x.apps.oc11.home`), dotted names ending in a common top-level domain, and, in
  a sentence, any lowercase dotted name of three labels or more whatever its
  top-level domain (`kopia.internal.acme`) unless it starts like a field path
  (`spec.`, `status.`, ...) or ends like a file name (`.json`, `.yaml`, ...). A host
  read at a host-bearing key is a host whatever its top-level domain.
- **Label maps** (`labels`, `matchLabels`, `vmLabels`): custom label keys and
  values are replaced as a whole (`label-NNNN`, `lval-NNNN`); infrastructure
  keys (`kubernetes.io/...`, `*.openshift.io/...`, `k10.kasten.io/...`,
  `olm...`) keep their key, and keep their value unless it is a known
  identifier.

Every occurrence of a collected identifier is then replaced everywhere:
in values, in prose, and in object keys that contain a separator.

### Pseudonyms

| Original | Pseudonym |
|----------|-----------|
| namespace, application | `ns-NNNN` |
| policy | `policy-NNNN` |
| profile | `profile-NNNN` |
| StorageRepository | `repo-NNNN` |
| VM | `vm-NNNN` |
| PVC / PV | `pvc-NNNN` / `pv-NNNN` |
| secret, ConfigMap | `secret-NNNN`, `cm-NNNN` |
| user, group, service account | `user-NNNN`, `group-NNNN`, `sa-NNNN` |
| role, role binding | `role-NNNN`, `rbinding-NNNN` |
| RestorePoint, action | `rp-NNNN`, `action-NNNN` |
| StorageClass, VolumeSnapshotClass | `sc-NNNN`, `vsc-NNNN` |
| cluster name / id | `cluster-NNNN` |
| license customer, license id | `customer-NNNN`, `license-NNNN` |
| bucket, container, region, repository target | `bucket-NNNN`, `region-NNNN`, `target-NNNN` |
| host name / FQDN | `host-NNNN.example.invalid` |
| domain | `domain-NNNN.example.invalid` |
| IPv4 address | `10.a.b.c` (`10.0.0.1`, `10.0.0.2`, ...) |
| IPv6 address | `2001:db8::x:y` (documentation prefix) |
| AWS account id | `acct-NNNN` |
| UUID | `00000000-0000-4000-8000-xxxxxxxxxxxx` |
| e-mail | `mail-NNNN@example.invalid` |
| custom label key / value | `label-NNNN` / `lval-NNNN` |

The same original always gets the same pseudonym, in every section. A value met
in several roles (a namespace that is also a policy name) takes the pseudonym of
the first role of the list above.

### Salt, stability and the hash

- **No salt** (default): a random salt per run; pseudonyms are numbered
  `class-0001`, `class-0002`, ... in a random order. Two runs of the same cluster
  do not match.
- **With a salt** (`KDL_ANON_SALT`, `--anonymize-salt`): the pseudonym number is
  derived from `SHA-256(salt, original)` (6 digits, `class-048213`; a collision
  inside one class is resolved by probing in a fixed order), so it does not
  depend on the other identifiers of the report. Two runs with the same salt
  give the same pseudonyms, and `kdl-diff.sh` between the two anonymized reports
  shows only real changes. A different salt gives unrelated pseudonyms.
- SHA-256 comes from `sha256sum`, `shasum` or `openssl`, in that order. If none
  exists, `cksum` (POSIX) is used and KDL warns: it is not resistant to a
  dictionary attack on the pseudonyms.
- With a salt, one hash command runs per identifier (about 10 ms each): a
  report with several thousand identifiers adds about a minute.

## What is NOT replaced

| Kept | Rule |
|------|------|
| Standard namespaces | `default`, `kasten-io`, `kasten-io-mc`, `openshift`, the namespace KDL was run against (whatever its name), and every name starting with `kube-` or `openshift-` (a customer namespace created under those prefixes is kept too). Applies to **namespaces only** |
| Standard Kasten names | Decided **by class**, never by resemblance. Prefixed or suffixed K10 names are kept where K10 owns the object: `k10-disaster-recovery-policy` and `k10-system-reports-policy` (policies), the K10 roles and bindings (`k10-admin`, `k10-ns-admin`, `k10-kasten-operator-...`, `kasten-io-k10-...`, `kasten-<service>-svc`), the `<service>-svc` service accounts, the license objects (`k10-license`, `k10-license-xxxxx`, `starter-license`, `trialstarter-license`), `k10-config`, `k10-features`, `k10-dr-secret`, `k10-k10-prometheus-config`. The bare component words (`frontend`, `gateway`, `logging`, `state`, `catalog`, `server`, `manager`, `nginx`, ...) and the K10 pod names (`<component>-<hash>-<id>`) are kept only in the K10 pods and infra volumes sections and for the K10 service accounts of the K10 namespace. A customer namespace, policy, profile, PVC, bucket or restore point named `frontend`, `openshift-vault` or `catalog-prod1` is replaced; `default` is kept in every class |
| Provisioners and drivers | Values of `provisioner`, `driver`, `drivers`, `provisioners` (CSI drivers such as `topolvm.io`) |
| Public regions | An explicit closed list of the AWS, Azure and GCP regions (`eu-west-3`, `europe-west4`, `westeurope`, ...). Anything else at a `region` key is a customer value and is replaced: `eu1`, `acme-prod-1`, or a name that merely looks like a region |
| Sentinel values | `N/A`, `none`, `all`, `true`, `false`, `unknown`, `HOST`, `UUID`, `IP`, `enabled`, `disabled`, `paused`, `active`: they stand for "no identifier". Other words KDL writes (`backup`, `system`, `restore`, `state`, ...) are ordinary names when a customer uses them at an identifier position |
| Documentation domains | `kasten.io`, `kubernetes.io`, `k8s.io`, `openshift.io`, `openshift.com`, `coreos.com`, `veeam.com`, `redhat.com`, `golang.org` and everything under them |
| Versions, numbers, booleans, dates, statuses, scores, counts | Never touched. Keys of the report (field names) are never touched, except the keys of label maps |
| Loopback and `0.0.0.0` | Kept |

### How an identifier is matched in prose

A name that is a short common word (an `app` or `test` namespace) must not corrupt
the words around it. Matching is done on whole runs of letters and digits, never
on raw substrings, leftmost and longest first (a name that begins or ends with
punctuation, such as `Acme Inc.`, `Acme (Prod)` or `+ops`, is matched literally
first, with a word boundary on the side that is a letter or a digit):

- an identifier of **5 characters or more**, or made of several runs
  (`kdrill-demo`, `k10:admins`, a UUID, a FQDN), matches wherever its runs line
  up: `x-kdrill-demo-y` becomes `x-ns-0001-y`;
- an identifier of **4 characters or fewer and a single word** (`app`, `test`,
  `dev`, `prod`) matches only on its own: `app` is replaced in "the namespace
  app." and in `ns/app`, but not in `app-x`, `x-app`, `app_y`, `app.example`,
  `apply`, `application` or `happy`;
- a standard name is copied whole, so an identifier inside it is never rewritten
  (a customer namespace `monitoring` does not alter `openshift-monitoring`);
- a namespace pattern (`prod-*`) is replaced on its literal part (`ns-0001-*`).

## What is not guaranteed

Anonymization here is **pseudonymization of the identifiers KDL knows how to
find**. It is not a proof that the report contains nothing identifying. Check
what you send. In particular:

- **A name at a key that is not listed above is not rewritten at that key**: a bare
  word at an unlisted key is taken for an enumeration or a status (see "Where a
  value is rewritten"). When the same name was collected elsewhere in the report and
  carries a separator or a digit (`acme-prod`), the leak guard refuses the report
  and names the key; a single plain word (`acme`) at an unlisted key cannot be told
  from an enumeration and passes. Keys KDL adds later must be added to the lists in
  `KDL.sh`.
- **A name that is read nowhere else and sits at a key that is not listed above
  is not collected.** Free text published by the cluster (error messages,
  `procedureError`, `lastRunError`, notes) is protected only for the
  identifiers collected elsewhere in the report and for URLs, hosts under known
  domains, IPs, UUIDs and e-mails. A bare name that appears only inside a
  message is not replaced.
- **A host name is recognised by its shape or its domain.** A host in a sentence
  whose domain never appears at a host-bearing key, that has fewer than three labels
  and whose last label is not in the short built-in list (`com`, `net`, `org`, `io`, `local`, `lan`, `home`, `internal`,
  `corp`, `intranet`, `localdomain`, `cloud`, `dev`, `info`, `biz` and a few
  country codes) can be missed. A single-label host in prose is not recognised.
- **Common-word names read oddly.** A namespace called `app` is replaced in the
  fixed explanatory texts too ("Scope: ns-0003 policies only"). Structure,
  numbers and statuses are unaffected.
- **Names under `kube-` or `openshift-`, and anything that matches the standard
  Kasten patterns, are kept** even if the customer created them.
- **Object keys are rewritten only in label maps and when they contain a
  separator** (`-`, `.`, `/`, `:` or a space). A future map keyed by a plain
  word would keep its keys.
- **Dates and sizes are kept.** Creation times, the number of namespaces, the
  amount of data and similar figures can help to recognise an installation.
- **Case-sensitive, ASCII.** A name written in another case, or containing
  non-ASCII characters, is not matched as the original.
- **stderr is not anonymized.** `--debug` output and warnings can name objects.
  Do not send them.
- A pseudonym can collide with an existing name only by accident (all classes use
  distinct prefixes); a collision inside one class with a salt is resolved by
  probing, which makes that one pseudonym depend on the other colliding name.
- The pseudonym is not a cryptographic commitment: with a weak or guessable salt
  anyone who can guess names can test them. Use a long random salt, keep it
  secret, and do not send the `--anonymize-map` file.
- The terminal report is rendered from the anonymized JSON, so it has exactly
  the limits of the JSON above: whatever the JSON keeps (versions, dates, sizes,
  statuses, standard Kasten names, free text without a collected identifier) the
  text prints as is. There is no second anonymization pass over the text.
