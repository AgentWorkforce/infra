# Static-site disposable proof storage — source preparation

This successor predeclares exactly three empty 32 GiB StandardSSD_LRS/E4 disks
in the fresh AKS managed resource group: `RUN-pg1`, `RUN-pg2`, and
`RUN-relaycast`. They replace, rather than supplement, the three dynamically
provisioned proof data disks. It changes no customer chart, production installer,
resource cap, IAM grant, guard timer, budget, or existing proof/data oracle.
It is not deployment, funding or credential authority. No actual resources or
Root approvals were created while preparing this source.

The initial guard installer copies the additional fixed `static_storage.py`
and `static_site.py` source from its exact reviewed Git SHA. `intent` persists
`static-policy` before any static disk PUT is possible. The existing first-6h,
last-8h calendar, 2h service timeout and 6600s local cleanup deadline remain.
They are engineering controls, not an absence or billing hard cap.

## Ownership and trust

The protected creator is the sole authorized writer for these three fresh disk
slots. A disk name or tag alone is never adoption evidence. Ownership combines
the prearmed exact policy, original fresh parent/AKS/managed-group births,
independently reviewed creator baseline, fresh typed absence, a durable exact
request/body/nonce before PUT, and two matching provider GET birth observations.
The source relies on that sole-writer boundary; it is not protection against a
malicious principal with the same Owner authority forging the complete operation.

After AKS creation, Root supplies an actual public creator inventory and its
independent provenance. This must not be a cleanup-discovered list relabeled as
creator evidence. The baseline approval has exactly:

```
schema: root-reviewed-static-site-baseline/v1
rootApproved: true                 # only the actual Root may promote this
run: actual fresh run
policySha256: actual installed static-policy canonical hash
view: actual Adapter.read shape {parent, cluster, nodes}
creatorEvidence: exactly four {path, sha256} references
```

Root copies the protected public inputs into `/var/lib/azure-app-proof/RUN/`.
The approval filename is `root-static-baseline.json`. The four references are
`parent201`, one of `cluster201`/`cluster-get-identity`, `node-birth`, and
`root-creator-inventory.json`. The latter has exactly
`{schema:"root-observed-static-site-creator-inventory/v1",run,view}` and must
match the approved view. All actual creator provenance is Root's reviewed
attestation; this helper does not invent provider observations or signatures.
The file and reference bytes are hash checked under existing root custody;
foreign parents, aliases, missing/extra evidence and mismatches refuse before
constructing the credential-capable ARM adapter.
The CLI carries the four verified byte/parsed snapshots into `baseline`;
baseline rechecks each approved digest and consumes only that exact set, never
an optional unreferenced cluster record or a later reopen of creator files.
The public `read_baseline_document` mapping return is retained; source callers
of `baseline` must supply its explicit `creator_evidence` snapshots. Missing or
substituted snapshots refuse, rather than falling back to unrelated store keys.

`baseline` performs two fresh complete ownership reads. It binds the existing
immutable creator records, non-relational managed-group birth, exact parent and
node resource inventories, and actual AKS identity. No static disk may already
exist in this baseline. `static-baseline` is a new append-only record; old
inventories or sealed journals are not overwritten.
The baseline's pre-disk node inventory must equal the protected original
`node-inventory` creator receipt. Missing or different originals refuse at
baseline admission and on later reconciliation/ownership sweeps; a Root flag
or matching resource tags cannot replace that receipt.

Disk GET and inventory births must agree exactly and fall between intent start
minus 60 seconds and current time plus 60 seconds, accommodating bounded provider/
local clock skew without changing the six-hour creation cutoff or retry limits.
Fresh absence, the exact body/request nonce, unique disk UID/profile and two
matching GETs remain required. Disk tags are an exact closed set: external tag
policies that add or rewrite tags are unsupported and cause refusal. This proof
does not grant an exception for policy-injected or otherwise unknown tags.

## Guard-owned creation and registration

After actual source/baseline review, Root may invoke the fixed protected source:

```
python3 -I -B static_site.py baseline RUN --baseline /var/lib/azure-app-proof/RUN/root-static-baseline.json --sha256 ACTUAL_SHA
python3 -I -B static_site.py create RUN
python3 -I -B static_site.py inspect RUN
```

These commands require existing Root authorization and the reviewed protected
operator adapter. They are not instructions to acquire a new identity or execute
unreviewed source. The author did not run them against Azure.

All operations hold the original cleanup flock. Each slot first receives a
fresh typed 404 and a fsynced immutable intent with its exact ID, body hash,
request UUID, and timestamp. Only an absent intent permits PUT. A timeout or
process crash never permits re-PUT; subsequent calls use the same slot's GET
only. A not-yet-existing/creating/ambiguous result refuses and preserves the
intent. Later GET-only reconciliation may complete the record once the exact
preauthorized object is observable. It never treats GET as a recovered PUT ACK.

Two GETs must agree on disk uniqueId and creation time; SKU, size, location,
zone, exact policy/request tags, empty creation, no import/snapshot/extra shares,
network export disabled and ordinary platform-key encryption must match.
The generic ARM inventory creation time must equal disk `timeCreated` at up to
seven fractional digits, preserving the original strings. Unsupported real
provider shapes refuse; do not loosen them to fit a live attempt.

Each `static-birth-SLOT` and finally `static-ready` is committed by the original
immutable fsync/link/directory-fsync store. Missing baselines, existing cleanup
intents, changed anchors, extra/fourth disks and changed birth/profile refuse.
`static-ready` alone is not a current health observation: a fresh successful
`inspect` plus Root's exact source/baseline review is required by the upcoming
proof compiler admission.
`check` and `inspect` are observational: neither creates missing
`static-birth-*` records. They refuse with
`static_birth_reconciliation_required` if an existing intent needs durable
GET-only reconciliation first. The explicitly mutating `create`/cleanup path
retains that recovery without replaying a disk PUT. Lock bookkeeping remains
the original protected operator exclusion.

Cleanup performs GET-only pending-slot reconciliation before combining the
closed original inventory with these exact recorded disk births.
`seal` compares and records that verified union, leaving the disk-free original
`node-inventory` immutable. It does not replace creator evidence with a live list.
All original foreign/unknown resources and managedBy-only orphan refusals remain. Original
resource disappearance before a recorded parent DELETE also refuses. After a
recorded parent deletion, normal disappearing-child subsets are allowed.
The original sealed/unsealed orchestration, DELETE once/ACK ambiguity handling
and typed absence rules remain. There is no new individual disk DELETE.
The original parent-created-but-no-baseline partial path remains original
behavior only when no static intent or disk exists; it is not represented as
complete closed-inventory static qualification.

## Kubernetes boundary — separate proof compiler successor required

`static_manifests.build` is pure and returns **rootApproved=false candidates**.
It creates a no-provisioner, no-expansion class and three exact CSI PVs with
32Gi RWO/ext4, Retain reclaim policy, zone `eastus2-1`, and claims
`agent-relay/hoopdb-1`, `hoopdb-2`, `relaycast-data`. Both PG PVs share a
run/PG selector; each claimRef fixes its individual claim name. The Relaycast
PVC explicitly names its PV. The CNPG template specifies the same static class,
selector and size; it must not contain one shared volumeName for both instances.

C13's old dynamic StorageClass/PV-kind contract intentionally rejects this
configuration. A separate compiler adapter must require fresh namespace birth,
actual guard registration/inspection and physical PV/PVC/owner checks before
phase promotion. Requested post-bind checks are not observations or receipts.
The candidate records each registered disk ID, slot, uniqueId, creation time and
inventory creation time in `requiredPostBindChecks.registeredDiskBirths`.
A future actual validator must compare fresh ARM disk birth evidence as well as
the PV's handle with these values; Kubernetes PVs do not expose Azure uniqueId.
This metadata supplies the comparison target, not an observed post-bind result.
No existing envelope or false candidate can bypass the admission. The original
full fault controller retains exactly two PVC names during primary-Pod deletion;
its nine-roll, CNPG failover, physical rebind and application/data checks are not
changed. These remain actual-proof obligations, not passing synthetic tests.

This qualifies only explicitly labeled static-site provisioning. CNPG's pinned
1.30.1 documentation supports preprovisioned PVs with a coherent pvcTemplate,
but warns about high-availability/self-healing limitations. It does not establish
dynamic PVC provisioning or automatic replacement-volume recovery. Azure's
static-disk guidance places disks in the managed resource group to avoid an
additional AKS Contributor grant to another group.

Sources:
- https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.30.1/docs/src/storage.md
- https://learn.microsoft.com/en-us/azure/aks/create-volume-azure-disk

## Local validation and remaining integration

`python3 -m unittest discover -s docs/azure-install/app-proof -p 'test_*.py'`
runs the retained tests plus strict baseline/custody, crash/fsync/unknown-ACK,
no-replay, changed birth/shape/nonce, foreign/fourth resource, missing anchor,
original-inventory-removal and static claim-mapping controls. On macOS, prepend
existing GNU coreutils to PATH for the original Linux `date -d` calendar test.
The first native BSD-date test refusal and initial synthetic-clock fixture
mismatch are retained in author evidence; neither was a provider operation.

Before a fresh paid proof: independently review this source and the sole-writer
ambiguity boundary; implement/review the separate compiler storage adapter and
actual post-bind gates; repin bootstrap installed-file hashes/public receipt
projection and exact source admission; qualify fresh provider response shapes
without permissive defaults; obtain actual new Root baseline/registration and
new budget/funding review. Chart85ce and all old frozen sources stay unchanged.

## Offline test prerequisites and refusal recovery

Prepare test dependencies explicitly before the offline runner, preferably in a
virtual environment: `python3 -m pip install -r scripts/selfhost/tests/requirements.txt`.
CI has a separate pinned dependency setup step. The offline runner checks
PyYAML, a working local Helm (CI pins v4.3.1), and GNU-compatible `date -d`
epoch/calendar parsing before discovering tests. Helm rendering/packaging and
expiry date calculations are real local operations; cloud/cluster calls use
fakes. On macOS, put GNU coreutils' `gnubin` directory before BSD `date` in
`PATH`. The runner never installs dependencies or contacts a package index,
cluster or cloud; missing/incompatible prerequisites fail rather than skip tests.

Inspection reports only allowlisted local refusal codes. In particular,
`static_birth_reconciliation_required` also covers an absent pending disk: use
reviewed GET-only reconciliation, not another PUT. Unknown/provider exceptions
use `static_site_refused`; raw provider diagnostics are never printed.
Creation rechecks its existing guard/window after intent fsync and immediately
before PUT. An expired window leaves the intent for reconciliation. A final
inspection GET revalidates each registered birth/profile. Cleanup accepts a
registered disk's typed absence only after an exact parent- or node-delete record exists;
a pre-delete list/GET disagreement refuses before deletion.

A durable static intent without a matching birth must not be sealed, even if
its current exact GET is 404 after a pre-PUT cutoff or an unknown ACK. `seal`
refuses with `static_birth_reconciliation_required`; the intent is preserved.
GET-only mutating cleanup reconciliation remains available to check the closed
original inventory, and an observed matching disk can acquire its durable
birth without re-PUT. There is no implicit abandoned-static outcome.
Registered disk disappearance is accepted only after exact path-matching
parent- or node-group deletion records. Each key is bound to its corresponding
group; a foreign or cross-group path cannot authorize that disappearance.

Before submitting parent deletion, the complete listed inventory must match the
original inventory plus every durably registered static birth, even if a
missing list entry still has a matching exact GET. Pending intents without a
registered birth add no expected inventory entry. While the parent exists,
only exact parent-path deletion records permit a disappearing-child subset;
a foreign/malformed parent marker or a node-only marker does not relax that
check. The existing parent-already-absent orphan ownership branch is unchanged.
