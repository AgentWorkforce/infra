# Release prestage: session delete with summaries on (design A)

LOCAL DRAFT. Branch `release/erase-design-a-prestage`, not pushed. Nothing here was
deployed, and no cloud account or credential was used.

Commits on top of `origin/main` `a7d23804`:

| Commit | What |
| --- | --- |
| `3bd3a2cc` | merge of #716 `feat/erase-fence-worker-allowlist` @ `6053f728` (clean, no conflicts) |
| `a31acf21` | merge of #717 `feat/eks-update-erase-v2-cutover` @ `b5cb58e4` (clean, no conflicts) |
| `HEAD` | DRAFT release edits, this file and the kind rehearsal script (see `git log -1`) |

Neither PR branch contains `origin/main` `0df387a0`/`a7d23804` (#715, #699). Both merged
without conflicts. #717's `update.sh` already sits on #715's one-file `update.sh`.

## 1. How a self-hosted release is cut here

The release version is `agent-relay-YYYY.MM.N`. The umbrella chart has its own SemVer.
The release flow has four stages. Each stage has its own gate.

1. **Chart changes land on `main` through ordinary PRs.** Every changed chart gets a
   version bump (`scripts/ci/version-bump.sh`). The requirements registry gets a
   current row (`self-hosted/requirements.yaml` `compatibility.releases`, checked by
   `ci/self-hosted-requirements/registry.mjs check matrix`). `release.yml` publishes the
   leaf charts on every push to `main`.
2. **Candidate pins come from the component publish workflows.**
   `release-candidate.yml` runs on `repository_dispatch component-published`, or on a
   manual dispatch with component, digest, source_sha and the sessions publish_run_id.
   For each pin it checks the blocked-digest policy and the scrubber pin, and verifies
   provenance (Sigstore receipt for sessions-pipeline, `gh attestation verify` for
   relay-control and relay-webapp). It then writes `releases/agent-relay-<v>/pins.json`
   and the generated `values.yaml` (`scripts/release/update-release-candidate.py`; do
   not hand-edit). It pushes branch `release/agent-relay-<v>` and opens the PR
   "Release agent-relay-<v>" (for example #709), then dispatches exact-head acceptance.
3. **Acceptance and approval.** `local-acceptance.yml` (`release-candidate-acceptance`,
   which runs on the self-hosted acceptance runner) posts the `acceptance` check. An
   exact-head approval comes from someone with push access. On merge,
   `release-candidate-tag.yml` validates
   (`scripts/release/validate-release-candidate-gate.py`) and tags
   `agent-relay-<v>` at the merge commit.
4. **Publish.** The tag starts `release-agent-relay.yml`. It reverifies the pins and
   provenance, runs `helm dependency build` with locks unchanged, and runs lint and
   `ci/agent-relay/render.sh`. It then packages the umbrella and renders
   `values-gcp.yaml` with the candidate overlay into the customer image list, checked
   against `self-hosted/customer-images.yaml` plus the candidate pins
   (`build-agent-relay-release-manifest.py`). It also writes `release-manifest.json`,
   `release-images.values.yaml` (EKS overlay), the EKS install pack and `SHA256SUMS`,
   attests, pushes `oci://ghcr.io/agentworkforce/charts/agent-relay:<chart>` and creates
   the GitHub release with its assets. `09-upgrade.sh` reads
   `releases/download/agent-relay-<v>/release-manifest.json` from that release.
5. **After publish** (the PR body checklist): move `docs/azure-install`,
   `docs/gcp-install`, agentrelay.com `install-{aks,gke,eks}.md` and its EKS
   `values.yaml` pins, and relay-agent selfhost docs to the release, then render each
   guide against the published assets.

The customer release gate is `scripts/release/validate-customer-release.py`:
`--consistency` in lint, and the full gate with `self-hosted/customer-release-evidence.json`.
It reads `customer-images.yaml` (approval, license, platforms, acquisition).

## 2. Checklist: every file and field this release touches

Legend: **done** = in the draft commit. **TBD** = a placeholder in the draft (marked
`PRESTAGE-TBD`). **later** = done by a workflow or after publish, not in this branch.

### Prerequisites (other repos / PRs)
- [ ] #716 merged (chart: fence-aware bob-costas and referee, `workerTransition`, `unverifiedOutcome`, `compatibleReceiptReaders`, `fenceCapableWorkerDigests`; sessions-pipeline 0.8.88, worker 0.7.26, agent-relay 0.7.127).
- [ ] #717 merged (recipe: `08-session-erase.sh` FAW path, `update.sh` fence-aware legacy-workers step).
- [ ] The fence-capable services image published (relayhistory-pipeline `publish-image.yml`, Sigstore receipt), under the `sessions-pipeline` name. The same index is also published as `96bulls-services`.
- [x] relay-control #433/#434 released as 0.5.47 (956c37a, run 48013495030, digest 64108eb7…) — an image that accepts `erased_unverified` (attested by `release-relay-control-image.yml`).
- [x] relay-web #197/#198/#199 released as relay-webapp a13b4c6b (run 48013534215, digest 6cc056f4…) — a relay-webapp image that accepts `erased_unverified` (attested by `container.yml`).

### Chart defaults and profiles (this branch)
- [x] `charts/agent-relay/values.yaml` `global.operatorSessionErase.fenceCapableWorkerDigests` holds exactly one entry, `ghcr.io/agentworkforce/sessions-pipeline@<services digest>` (**TBD** digest). `update.sh` reads this with `helm show values` to choose the fence-aware path (`fence_aware_capable`).
- [x] `charts/agent-relay/values-eks.yaml`: `sessions-pipeline.worker.image`, `alleyoop.image` and `privilegedSql.sqlImage` digest set to the services digest (**TBD**). **New:** `sessions-pipeline.ingestEdge.image` with the same repository and digest, because the chart requires ingest edge == fenced worker image.
- [x] `charts/agent-relay/values-eks-rds-native.yaml`: the `x-pins.services-image` anchor (worker, alleyoop, sessionReadApi, ingestEdge, searchIndexer, SQL jobs) (**TBD**), relay-control and relay-webapp digests (**TBD**).
- [x] `charts/agent-relay/values-gcp.yaml`: five services pins including `ingestEdge.image`, plus the relay-control and relay-webapp digests (**TBD**).
- [x] `charts/agent-relay/values-gcp-proof-live.yaml`, `values-kind-core.yaml` (relay-control), `ci/aks-native-values.yaml`, `ci/gcp-native-values.yaml` (services, relay-control, relay-webapp) (**TBD**).
- [x] `charts/relay-control/values.yaml` `image.digest` (**TBD**) and `charts/relay-control/Chart.yaml` 0.4.31 -> **0.4.32**.
- [x] `charts/agent-relay/Chart.yaml` 0.7.127 -> **0.7.128**, dependency `relay-control: 0.4.32`. Regenerated `charts/agent-relay/Chart.lock`.
- [ ] Not changed on purpose: `charts/sessions-pipeline-worker/values.yaml` and `charts/session-ingest-api/values.yaml` default `image.digest` (`96bulls-services@6f22ea17…`). Changing them cascades into `compatibility.services_images.ghcr`, `ci/sessions-pipeline-profiles/matrix.sh` `GHCR`, `ci/sessions-pipeline-search-worker-role/services-commit` and `services-generation`, every `charts/sessions-pipeline/profiles/*.yaml` and `ci/*-values.yaml` pin, and the search-worker-role-kind lane, which builds that commit. That is a separate services-line bump. The customer path (umbrella + profile) does not use these defaults. The `sessions-pipeline` subchart's own `fenceCapableWorkerDigests` and `ingestEdge.image.digest` defaults stay `[]`/`""`, so a standalone sessions-pipeline install lists its own image.
- [ ] Not changed: `charts/relay-webapp/values.yaml` default (`bd295ccb…`). It already differs from the profile pin, and changing it needs a relay-webapp 0.2.9 bump. Decide whether this release should make it follow the profile.

### Release metadata (this branch)
- [x] `self-hosted/requirements.yaml`: new row `agent-relay-0.7.128` (`status: unreleased`, `current: true`, charts `agent-relay 0.7.128`, `relay-control 0.4.32`, `relay-webapp 0.2.8`, depends, images, notes). `agent-relay-0.7.127` becomes `status: planned`. The `sessions-pipeline-worker` image in the new row is **TBD**.
- [x] `docs/self-hosted-requirements.md` re-rendered (`node ci/self-hosted-requirements/registry.mjs render`).
- [x] `self-hosted/customer-images.yaml`: `sessions-pipeline`, `relay-control` and `relay-webapp` `current.digest` (**TBD**). Approval set to `provenance-review-required`, with a PRESTAGE `blockingReasons` entry. Fill in `current.note`, `source.revision`, `release.workflow/run/publishedTags`, `platforms.verifiedFromRegistry` and `approval.status/basis` from the real images.
- [x] `docs/self-hosted-image-supply-chain.md` relay-control row digest (**TBD**). The revision, run and version text in that row also need the new build.
- [x] `ci/agent-relay/test_native_no_relayauth.py`, `ci/agent-relay/fixtures/aws-long-form-values.yaml`, `examples/aws/values.yaml`: expected digests (**TBD**).
- [ ] `self-hosted/customer-release-evidence.json`: regenerate `imageManifestSha256` (and the evidence it binds) for the final `customer-images.yaml`. (**later**; #705 shows the pattern.)
- [ ] Profile comment blocks that describe the services build (abd4e8a8, publish run 45199432277, migrations) and the relay-control and relay-webapp builds are marked `PRESTAGE-TBD(*-provenance)`. Rewrite them.

### Recipe (this branch)
- [x] `scripts/selfhost/recipes/eks-rds-okta/update.sh` `KIT_COMMIT` and `kit_pins`. The pins are computed from the merged #717 scripts at `a31acf21`; 08 and 09 changed (09 through #699). **TBD:** `KIT_COMMIT` is the local merge commit. Set it to the main commit (or release tag commit) that carries the same eight files, then recompute. The command is in the comment above `KIT_COMMIT`. `tests/update.sh` compares every pin with that commit. With unchanged files, only `KIT_COMMIT` changes. `refresh-kit.sh --ref agent-relay-<v>` then gives operators that kit.
- [ ] `scripts/selfhost/recipes/eks-rds-okta/README.md` and `update.sh` header examples still say 2026.12.6. Update them to the new version (optional).

### Done by the release workflows (not in this branch)
- [ ] `releases/agent-relay-<v>/pins.json` and `values.yaml` (generated; three dispatches of `release-candidate.yml`: sessions-pipeline with `publish_run_id`, relay-control, relay-webapp). The `sessions-pipeline` pin must be the same digest as the profiles and the `fenceCapableWorkerDigests` entry.
- [ ] `releases/agent-relay-<v>/FROZEN` once qualified.
- [ ] The tag `agent-relay-<v>`, then the OCI chart, the GitHub release assets and the install pack.
- [ ] After publish: the docs and guide moves listed in section 1, step 5. `docs/gcp-install/images.md` and `0-START-HERE.md` still pin `459104bc…` and are left for this step.

## 3. Placeholders

| Token | Placeholder value | Where | Replace with |
| --- | --- | --- | --- |
| `PRESTAGE-TBD(services-digest)` | `sha256:feedfeed…feed` (64 hex) | umbrella `fenceCapableWorkerDigests`, values-eks*/gcp/ci/examples services pins, `customer-images.yaml` sessions-pipeline, requirements row, `test_native_no_relayauth.py` (incl. short `@sha256:feedfeed`) | the fence-capable services index digest |
| `PRESTAGE-TBD(relay-control-digest)` | `sha256:c0dec0de…c0de` | relay-control chart default, profiles, ci values, fixture, examples, `customer-images.yaml`, supply-chain doc, requirements row, test | relay-control #433 image digest |
| `PRESTAGE-TBD(relay-webapp-digest)` | `sha256:beefbeef…beef` | profiles, ci values, fixture, examples, `customer-images.yaml`, test | relay-web #197 image digest |
| `PRESTAGE-TBD(*-provenance)` | comment lines | profiles, relay-control values | build notes (commit, run, migrations) |
| `PRESTAGE-TBD(kit-commit)` | `KIT_COMMIT=a31acf21…` (local) | `update.sh` | main/tag commit carrying #717's scripts, then recompute the pins |
| `provenance-review-required` + PRESTAGE blockingReasons | approval | `customer-images.yaml` ×3 | `approved` with basis |
| version | `2026.12.9` assumed | rehearsal script `TO` | the actual next release version |

`grep -rn 'PRESTAGE-TBD\|feedfeedfeed\|c0dec0dec0de\|beefbeefbeef' .` lists every placeholder.
The placeholders are valid lowercase hex, so they render and pass format checks. The
release gates must reject them (see section 4).

## 4. Local checks

Baseline = the merge of #716 and #717 (`a31acf21`). Release = the draft commit. Both were
run with `scripts/ci/charts.sh static` first, because it builds the chart dependencies.

| Check | Baseline | Release | Note |
| --- | --- | --- | --- |
| `scripts/ci/charts.sh static` (lint --strict, render determinism, kubeconform, every `ci/*-values.yaml`) | pass | pass | |
| `node ci/self-hosted-requirements/registry.mjs check` (schema, coverage, shipped, planned, matrix, doc) | pass | pass | the new `agent-relay-0.7.128` row matches the chart versions and images |
| `ci/operator-session-erase/test_chart.py` (#716 fenced-worker tests) | pass | pass | |
| `scripts/selfhost/recipes/eks-rds-okta/tests/offline.sh` (258 tests, incl. `tests/update.sh` 99) | pass | pass | includes "every pin in update.sh is the SHA-256 of that file at commit a31acf21695e" |
| `ci/agent-relay/render.sh` (GCP proof render contract) | pass | pass | golden-hash diff skipped: local Helm is v4.1.1, CI pins v4.3.1 |
| `ci/sessions-pipeline-profiles/matrix.sh static` (21 profiles) | pass | pass | |
| `scripts/ci/version-bump.sh origin/main` | pass | pass | agent-relay 0.7.126->0.7.128, relay-control 0.4.31->0.4.32, sessions-pipeline 0.8.88, worker 0.7.26 |
| `scripts/ci/deps.sh` | pass | pass | |
| `ci/customer-release-gate/test.py` | pass | pass | |
| `ci/agent-relay/test_release_candidate*.py`, `test_release_images_cover_pins.py`, `test_release_manifest.py`, `test_install_pack.py` | pass | pass | |
| `scripts/release/validate-customer-release.py --consistency` | pass | **FAIL (placeholder only)** | 3 × "blocking reason PRESTAGE-TBD … is not a recorded blocker" (the placeholder approval hold) and `imageManifestSha256` mismatch (`customer-release-evidence.json` is regenerated for the final `customer-images.yaml`) |
| `ci/agent-relay/test_native_no_relayauth.py` | pass | **FAIL (placeholder only)** | `test_aks_native_fixture…` builds the overlay from *approved* `customer-images.yaml` entries; the three held entries drop out ("missing overlay images: relay-control, relay-webapp, sessions-pipeline"). It passes once they are `approved` |
| `ci/self-hosted-requirements/test.sh` | FAIL | FAIL | environmental: GNU `sed -i` under macOS BSD sed; same on the baseline. Run on Linux |
| kind lanes (`kind`, `db-guard-kind`, `search-worker-role-kind`), `relaycast-smoke`, acceptance | not run | not run | Docker not running; search-worker-role-kind also needs `BULLS96_READ_TOKEN` (not used) |

The full customer gate (with evidence) and the publish workflow's provenance checks
cannot pass until real digests exist; the `feed…`/`c0de…`/`beef…` digests also cannot
be pulled, so any live install of this exact commit would fail on image pull.

Render proof (`helm template` of the umbrella with `values-eks.yaml` +
`values-eks-rds-native.yaml` + the FAW stage-fence keys 08 writes):

- With the release defaults: bob-costas (`session-summary-worker`) and referee
  (`session-status-worker`) render at 1 replica with `SESSION_ERASE_FENCE_ENFORCED=1`;
  hoopdb-indexer (`session-metadata-indexer`) renders at 0. The ingest edge renders
  `SESSION_ERASE_FENCE_ENFORCED`, `SESSION_ERASE_UNVERIFIED_OUTCOME` and
  `SESSION_ERASE_WORKER_TRANSITION` = 1, all on the same `sessions-pipeline@sha256:feed…` image.
- With a VALUES that still pins the old services image (the exported `services-image`
  anchor), the chart refuses: `requires the rendered worker image
  ghcr.io/agentworkforce/sessions-pipeline@sha256:459104bc… in fenceCapableWorkerDigests`.
- With a mirrored worker repository (ECR), the chart refuses the same way and names the
  mirrored reference.

## 5. Gaps found (decide before the release)

- **G1: repository name.** The brief names `agentworkforce/96bulls-services@sha256:<TBD>`.
  The chart compares the full rendered `<repository>@<digest>` string. Every customer
  profile and the release overlay (`update-release-candidate.py`,
  `build-agent-relay-release-manifest.py`) render `ghcr.io/agentworkforce/sessions-pipeline`.
  A list with only the `96bulls-services` name would refuse fenced workers on every
  customer profile, so the draft lists the `sessions-pipeline` name. Keeping
  `96bulls-services` instead means moving every profile, the candidate overlay
  allowlist and `customer-images.yaml` to that repository name.
- **G2: exported VALUES pin the services image.** The recipe's VALUES is exported from
  the live release by `autoenv.sh`, which requires an `x-pins.services-image`
  repository and digest. That pin overrides the profile. `update.sh` and 09 never
  rewrite it. On the one-command path, 08 `--stage fence` would then fail to render with
  the G2 error above. Fix options: (a) an `update.sh` or 09 step that sets
  `services-image` (and relay-control/relay-webapp) to the target release manifest's
  refs, with a backup (best); (b) a documented manual edit before `update.sh`;
  (c) the fence stage writes the image keys. This belongs to #717's owner.
  - **#717 owner reply (2026-12-07): already handled for ghcr repositories, no change made.**
    The pins do move, one level down: `update.sh` runs 09, which writes `RELEASE_VERSION=<target>`
    into env.sh, then runs 03. 03 runs the vendored `configure-rds.sh` (2026.11.24, sha256
    `fcb384af…` in `vendor/SHA256SUMS`). Its "Release pins" block (lines 176-200 of that file)
    keeps `VALUES.bak-<ts>`, downloads
    `releases/agent-relay-<target>/pins.json`, and rewrites every `sha256:` on or within two
    lines after a `repository: <pinned repository>` line. `autoenv.sh`'s `normalize_image_maps`
    exists for that matcher: it moves `repository:` above `digest:` and folds `services-image`
    to one line ("otherwise an upgrade leaves the workloads on old images"). So `services-image`,
    and any ingestEdge/worker image map naming `ghcr.io/agentworkforce/sessions-pipeline`, are
    on the target's pins before Helm runs and before 08. Limits: (1) the matcher is literal,
    so a mirrored repository (ECR, `__IMAGE_MIRROR_ROOT__/…`) is **not** realigned (that's G3);
    (2) 09's own pre-flight render (its step 3) runs before 03, on the old digests.
    A rehearsal that runs 08 against an exported VALUES without the 09→03 step will still
    see the old pin.
- **G3: mirrored registries.** `release-images.values.yaml` rewrites every repository to
  `__IMAGE_MIRROR_ROOT__/…`, and customers such as the ECR mirror in
  `requirements.yaml` run mirrored images. The default list then never matches.
  Either the overlay generator also emits
  `global.operatorSessionErase.fenceCapableWorkerDigests: [__IMAGE_MIRROR_ROOT__/ghcr.io/agentworkforce/sessions-pipeline@<digest>]`
  (`build_values_overlay`, plus `test_release_manifest.py`/`test_install_pack.py`), or the
  08 fence stage writes the rendered reference after checking its digest equals the
  chart's listed digest. Today `fence_aware_capable` only checks that some digest is
  listed, so `update.sh` takes the FAW path and then 08 refuses.
  - **#717 owner reply (2026-12-07): update.sh side fixed in e4d34577.** `fence_aware_capable`
    now renders the target chart with VALUES, the extra values, the layout overlay and the
    cluster's Kubernetes version. It takes the fence-aware path only when every rendered
    ingest-edge and referee/bob-costas image (`global.imageRegistry` or mirror included) is in
    `fenceCapableWorkerDigests`. That list is VALUES' own if VALUES sets one, else the chart's.
    Otherwise it warns once and takes the old path (legacy workers stop before the fence)
    instead of 08 refusing later. A mirrored install opts in by listing its mirrored reference
    in VALUES. The overlay-generator half (emitting the mirrored entry) is still open for the
    release tooling owner.
- **G4: the candidate overlay.** `releases/<v>/values.yaml` (generated) sets the worker
  and ingest images but not the list. This is consistent only when the
  `sessions-pipeline` candidate pin is the same digest as the chart default. Add a
  release check (for example in `validate` or `test_release_images_cover_pins.py`) that
  `global.operatorSessionErase.fenceCapableWorkerDigests` == `[<sessions-pipeline pin ref>]`.
- **G5:** `08-session-erase.sh` still has `TODO(faw-sql)`: the one-time
  `operator_erase_select_worker_transition.sql` owner operation is not run or checked.
  Confirm whether this release needs it before the first erase in FAW mode.
- **G6:** subchart defaults are unchanged (see section 2). The relay-webapp chart default
  does not follow the profile.

## 6. Rehearsal plan: `update.sh <version> --create-eraser-role` on kind

Script: `ci/eks-recipe-kind/rehearse-update.sh` (DRAFT, not run). Docker was not running
here, so kind could not start. The script fails closed at the PostgreSQL TODO. It is
syntax-checked and passes shellcheck at `-S warning`.

**Reuse.** The `kind` lane (`scripts/ci/charts.sh dryrun`, CNPG CRDs from `deps/pins.txt`)
gives server-side dry runs of every chart. `db-guard-kind` (`ci/agent-relay/db-guard/kind.sh`)
provides an RDS-shaped PostgreSQL on the kind network: `rdsadmin` as the only superuser,
`postgres` with `rds_superuser`, TLS with the `rds-ca` ConfigMap, verify-full, and real
helm installs. `search-worker-role-kind` (`ci/sessions-pipeline-search-worker-role/kind.sh`)
builds a local services image and drives a real sessions-pipeline release and migrate
Job on kind. The recipe's offline stubs (`tests/update.sh`, `tests/session-erase.sh`) show
the `aws`, helm and kubectl stub patterns and `UPDATE_KIT_RAW`/`UPDATE_KIT_COMMIT`/`UPDATE_KIT_SUMS`.

**Shape.**
1. No cloud: an `aws` PATH shim answers only a fixed table (sts identity, RDS snapshot
   and instance describe, EKS pod-identity reads, OpenSearch FGAC off, S3 bucket
   versioning/lifecycle/encryption reads, and the IAM role reads and writes that
   `--create-eraser-role` makes, kept in a JSON file). Any other call exits 99. Every
   call is logged. `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` point at
   `/dev/null`, with no `AWS_*` credentials. A `curl` shim maps raw.githubusercontent
   (kit and vendor scripts) and the GitHub release-download URL (`release-manifest.json`)
   to local files and refuses every other http(s) URL.
2. kind cluster plus a local registry (`localhost:5001`). Images are copied by digest
   (crane/skopeo), so digests are preserved. The chart is packaged from this checkout
   with the placeholders replaced by `SERVICES_IMAGE`, `RELAY_CONTROL_IMAGE` and
   `RELAY_WEBAPP_IMAGE`, then pushed to `oci://localhost:5001/charts` (HELM_CHART).
3. The RDS-shaped PostgreSQL comes from db-guard (TODO: factor it into a helper).
   configure-rds.sh runs its SQL in cluster Jobs, so the kind network works from macOS too.
4. Start state: chart `FROM_VERSION` installed as 03 would, with values-eks.yaml plus a
   values-eks-rds-native-style VALUES. Locker on the `session-object-storage` MinIO
   subchart. Postgres search backend (no OpenSearch). EKS default workers on.
5. Run `bash update.sh <TO> --create-eraser-role --no-edge` with `RDS_SNAPSHOT_ID`,
   `UPGRADE_CONFIRM`, `ERASE_CONFIRM`, `UPDATE_ACCEPT_CHECK` and the
   `UPDATE_KIT_COMMIT`/`UPDATE_KIT_SUMS` override, so the kit is this checkout's.
6. Assert the following: `update.sh` exits 0 and took the fence-aware path;
   hoopdb-indexer is at 0; bob-costas and referee are running and Ready (the /readyz
   fence gate) with `SESSION_ERASE_FENCE_ENFORCED=1`; the ingest edge has
   `WORKER_TRANSITION`, `UNVERIFIED_OUTCOME`, `BYTES` and `API` = 1; the ingest edge and
   the fenced workers run one image; 08 `--check` ends "all three stages are on"; 07
   passes; the AWS call log contains only the expected reads plus the eraser-role
   writes (create-role, put-role-policy on the eraser and ingest roles, tag-role).

**Provable on kind:** chart render and install with the release defaults (and the
negative renders: old pinned image, mirrored repository). The 09 upgrade
mechanics: manifest, render check, 03, migrations on a real services image. The
`update.sh` step machine and resume. The fence-aware decision from `helm show values`.
hoopdb-indexer to 0 through VALUES and 03. 08 stages fence, bytes and api in order,
including the FAW keys written to VALUES and the rollout waits. Fence-aware workers kept
running and Ready. The ingest edge env. 07 `--no-edge`. The exact set of IAM API calls
and the policy documents `--create-eraser-role` would send (from the stub log, compared
with `08 --print-iam-policy`).

**Not provable on kind:** real IAM: trust and TagSession, Pod Identity association, that
the eraser role can assume and delete, and `--erase-protocol-v2` retirement. S3 bucket
versioning, lifecycle and encryption (stubbed answers; MinIO is not S3's policy model).
The RDS snapshot. OpenSearch FGAC role mapping. The ALB edge (`--no-edge`). That the
services image honours the fence and `workerTransition` (this needs the real fence-capable
build; with the default `459104bc` image the rehearsal proves only mechanics). That
relay-control and relay-web accept `erased_unverified` (needs their new images plus an
erase through the API).

**Before it can run:** start Docker; finish the PostgreSQL helper and the start-state
install (the TODOs in the script); confirm that `helm show`/`pull` on the local OCI
registry works with Helm 4 (may need `--plain-http`, which the kit's helm calls do not
pass; otherwise use a TLS registry with a trusted test CA); and fill `x-pins.services-image`
and the mirrored list entry (G2, G3) in the rehearsal VALUES.
