# Private Azure application proof handoff

The [current System pool candidate and surge budget](app-proof/README.md#system-pool-surge-reserve-current-candidate) supersede the two-node-only upgrade assumptions and cost totals in the historical estimates below.

Use the render-only Azure fixture at `charts/sessions-pipeline/ci/azure-blob-values.yaml` to establish the chart baseline. It enables ingest edge, search indexing and bootstrap. The migration job also receives native Azure Locker configuration. Run `python3 ci/sessions-pipeline-azure-blob/test_chart.py` after assembling the chart dependencies. This checks manifests only.

At infra revision `1cc78be7`, the umbrella chart is 0.7.94, Sessions Pipeline is 0.8.68 and the worker chart is 0.7.18. The quoted versions identify baseline source. The fixture contains synthetic references. The release candidate requires its own private image manifest digest, chart package digest and migration ledger digest.

## Candidate inputs

| Producer | Evidence to hand off privately |
| --- | --- |
| Pipeline release owner | One reviewed source tree integrating S1, Bob summary, S2 and the accepted 062550 and S2c contracts. Supply the migration sequence and checksum manifest for the same tree as the runtime. |
| Private image builder | Build Linux amd64 from that tree using a private runner and private registry repository. Supply the OCI index digest, selected platform manifest digest, build provenance and pull authorization for the proof cluster. Verify the selected manifest config matches the node architecture. Keep source, layers, build context and caches within approved private storage. |
| Infra chart owner | Package the reviewed chart and locked dependencies. Record the package SHA-256 and rendered workload-to-image digest list, including bootstrap and migration jobs. Pull by digest with a dedicated read-only registry identity. |
| Proof operator | Once the disposable account and container exist, record their exact scope privately. Request a dedicated short-lived child grant for the accepted operations only. Use encrypted delivery and consume the credential in memory; exclude it from values, manifests, command arguments, logs and artifacts. |

The current native chart renders Shared Key references. A container SAS is a different authentication contract. Before enabling a proof worker, its owner must demonstrate that the selected image consumes the proposed in-memory credential and that the chart can deliver it through that supported interface. Passing a SAS through the account-key field would invalidate the proof. Registry pull authorization is separate from Blob access.

## Forward chart changes

Enable each required worker explicitly only after its entry point, configuration, auth mode and image are pinned. Test the rendered Azure settings and the worker's actual operation against synthetic inputs. Retain refusal for unsupported stage workers, nativeConsumer, history and operator erase paths. For history, require namespace binding before a Blob GET, including the two-account/same-container/key case and refusal for an unknown legacy namespace. For operator qualification, tie migration 062550 and the reviewed S2c publication/erasure path to the same image and ledger. Builder owns runtime changes; Infra owns the profile and render assertions.

The original proof estimate assumed two fixed D8as_v5 nodes, AKS Free, autoscaling disabled, LRS storage, CNPG and at most five public IPs. Carry the supplied 86.964 reserve, six-hour guard and eight-hour maximum into the separate resource-plan review; reconcile the isolated worker reserve of 40 against the 250 ceiling. Source and render review incur no Azure resource allocation.

## Proposed SAS injection for a bounded proof

The combined S2 source is `3ab156ad9a5b7dbd9d45fe9808b9d003424c197e` (tree `68e5379a66750332834123a3b1b0deab39622cf7`). The conservative operator/migration 062550 candidate is `8562b6443cab600eaa729690f6018d6580bb63db` (tree `b790429dc79f50f8fc50d962efe24a2ea87de2d0`). Its independent review and the separate S2c runtime/read contract are prerequisites for enabling those paths. Neither source SHA is a release image digest.

**Reuse the existing SAS transport.** At the combined S2 pin, `packages/object-store/src/azure.ts` accepts `{kind: "sas", token: async () => ({sas, expiresAt: Date})}`. Its cached provider refreshes five minutes before expiry. The service factory in `src/shared/locker.ts` currently always constructs Shared Key auth for Azure. Pipeline/Builder should review one explicit auth selector in `src/shared/env.ts` and the factory, for example `LOCKER_AZURE_AUTH_MODE=sas-socket` plus a fixed local socket path. Require exactly one auth mode; reject a simultaneous account key, missing expiry, or a missing socket. Trace each enabled service to that factory; any separate client constructor needs its own qualification. SAS mode cannot call the adapter's Shared-Key-only presignGet. A container-wide SAS must never be returned as a download URL. The current broker permission sets also omit deletion. Keep presign-dependent and erase paths off unless separately supported and reviewed.

**Delivery contract for the proof.** Use one small credential receiver per pod, owned by the broker/launcher team. It creates a one-time envelope keypair in process memory and exposes its public key and pod-instance nonce. The authorized requester privately verifies the receiving pod UID, service account, image digest and public-key fingerprint via the authenticated cluster control plane. Only then submit that public key for the fixed account/container/profile grant. Deliver the encrypted envelope through an authenticated stdin stream to the designated receiver, with no payload in command arguments or manifests. Bind it to the outstanding request ID and pod instance; reject repeats and discard the one-time private key after decryption. Qualify this recipient-key handoff against issuer policy before use.

The receiver validates subscription, account, container, permissions, HTTPS scope and expiration against its pinned profile. It serves the current SAS and absolute expiry over a Unix socket restricted to the application UID/group. Mount a pod-local `emptyDir.medium: Memory` for the socket inode only. Keep plaintext and private keys in process memory; require a host configuration preventing swap and core dumps, and redact request URLs from logs, traces and error reports. No credential bytes enter Secret objects, etcd, Helm values, volumes or environment variables. A replacement pod generates a new key; stale ciphertext cannot bootstrap it.

The receiver signals renewal before the cache refresh boundary. Repeat the verified request with a new one-time key, decrypt and validate the replacement, then atomically swap the in-memory lease. On renewal failure stop admitting work before expiry; a cold start, expired lease or receiver disconnect fails closed. Readiness must reflect the available lease and workers must never continue using an expired cached value. For this bounded proof, a run controller can perform the authenticated handoff for each replica and renewal; an unattended production issuer is separate work.

**Infra-owned follow-up.** Extend the Azure branches in `charts/sessions-pipeline/templates/ingest-edge.yaml`, `_search-indexer.tpl`, `search-indexer.yaml` and worker `templates/_env.tpl` / `_advisor-analysis.tpl` only for source-qualified consumers. Render receiver, socket mount and nonsecret mode/path for each selected pod or job, with a private receiver image pinned by digest. Include startup and completion behavior for jobs. Existing Shared Key installs retain their auth mode.

**Acceptance evidence.** With synthetic credentials, cover passing native reads and conditional writes for their respective profiles, cross-account/container refusal, replay and wrong recipient, two consecutive leases without pod restart, expiry during failed renewal, and pod replacement. Inspect rendered manifests, etcd-facing objects, process arguments, filesystem writes and captured logs for a synthetic marker. Assert that unsupported history, presign and operator paths still refuse. Before a live proof, record the exact worker, receiver and chart digests, credential-receiver custody, grant recipient and profile scope. No private image or source goes to a public registry or build cache.

## East US 2 node-size review, November 29, 2026

The CI operator reported HTTP 409 SkuNotAvailable on the Standard_D8as_v5 VM PUT, a subscription-level location restriction and restrictions in zones 1–3. The operator reported zero VMs created and teardown underway. Keep that failed CI attempt separate; do not retry or adopt its groups for the application proof.

**Conditional app candidate:** two fixed Standard_D8s_v5 Linux nodes, each x86-64, 8 vCPUs and 32 GiB, with no local temp disk. Select managed OS disks and include them in the noncompute reserve. Keep AKS Free, no autoscaler, LRS, CNPG, the five-public-IP limit, six-hour guard and eight-hour maximum. At eight cores the standard kube reservation is 180m, leaving approximately 7820m CPU per node before DaemonSet and workload requests. For AKS 1.29+, deduct the lesser of 25% memory or (20 MB × maxPods + 50 MB), plus the eviction reservation (default 100 Mi). Check the actual node image, maxPods, per-node workload fit, CNPG placement constraints and required add-ons. [VM specifications](https://learn.microsoft.com/en-us/azure/virtual-machines/sizes/general-purpose/dsv5-series) · [AKS node reservations](https://learn.microsoft.com/en-us/azure/aks/node-resource-reservations)

USD Linux on-demand retail, region eastus2, consumption VM meter only. Exclude Windows, Spot, Low Priority and Cloud Services offers. Two nodes × eight hours = 16 node-hours. [Azure Retail Prices API](https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices)

| SKU | USD/node-hour | Eight-hour compute | Maximum other costs within 86.964 |
| --- | ---: | ---: | ---: |
| D8as_v5 (failed CI SKU) | 0.344 | 5.504 | 81.460 |
| D8s_v5 | 0.384 | 6.144 | 80.820 |
| D8ds_v5 | 0.452 | 7.232 | 79.732 |

D8s_v5 requires 0.640 more than the original compute line. The original itemized reserve was unavailable to this reviewer. If 86.964 was fully allocated and all other allowances stay fixed, the new total is 87.604 and the plan fails. Require the plan owner to demonstrate at least 0.640 of real headroom or document an offset within the existing reserve. Reconcile managed disks/PVs, Blob transactions and versions, load balancer/IP, network transfer, registry, logs, teardown time and contingency. Keep the separate CI allocation in the overall ledger.

**Placement remains unverified.** Reuse the CI child's subscription-scoped SKU restriction and quota receipt when available. For the actual AKS subscription, region and chosen zones, require an allowed VMSS SKU, supported Linux system pool/OS disk combination, at least 16 free regional and Dsv5-family vCPUs after concurrent reservations, and room for any planned surge. Before promotion of this plan, verify the AKS pool constraints independently; a successful single CI VM allocation would establish neither two-node capacity nor workload fit. Current capacity is not guaranteed by a quota read. No paid validation is part of this review.

### Revised application reservation

The plan owner identified the offset in the optional model allowance. The compute and optional model subtotal stays at USD 15.504 in both versions.

| USD per eight-hour proof | Original | Revised |
| --- | ---: | ---: |
| Two fixed nodes | 5.504 | 6.144 |
| Optional LLM allowance | 10.000 | 9.360 |
| Other reserved costs | 71.460 | 71.460 |
| Total application reservation | 86.964 | 86.964 |

Use real extractive/v1 summaries for qualification. The optional allowance has no configured or qualified model-backed call. For the D8s_v5 candidate, require a fixed two-node pool with autoscaling disabled and upgrade maxSurge set to 0. Verify that the selected AKS version and pool support the resulting upgrade settings before creation. If the pool requires a transient third node, return the plan for repricing. The subscription SKU, zones, quota, AKS support and workload-fit checks above remain open.

### Private image delivery proposal

Use one dedicated Basic ACR in the owned East US 2 proof group. AKS supports pulling directly with its kubelet managed identity. Streaming archives would add a privileged node importer, require cache verification on each node and lose the cache on node replacement. Keep that alternative outside this proof. Basic assumes an authenticated registry on a network-reachable endpoint. If the private route requires Private Link, stop and reprice.

- **Authorization.** Disable registry admin and anonymous access. Select and verify the registry's RBAC Registry Permissions mode. Limit Root's AcrPush and the fixed kubelet identity's AcrPull to this registry resource ID. Check the exact principal IDs and effective permissions before transfer. ABAC mode requires different roles and a revised plan. Use ephemeral publisher authentication on the private runner. Pod manifests need no registry credentials. [AKS integration](https://learn.microsoft.com/en-us/azure/aks/cluster-container-registry-integration)
- **Cost.** Propose USD 1.000 within the existing miscellaneous reserve, subject to Root confirming that much is available. The East US 2 Basic Registry Unit retail meter is USD 0.1666/day. Allow one full daily unit and at most USD 0.8334 for ancillary charges. Limit all stored artifacts to 10 GB total, including indexes and provenance. Use the same region, with no registry builds, replication or external pulls from this registry. Before creation, bound transfer and other charges from measured archive sizes and the planned pulls; stop if they exceed the sublimit. The application total stays USD 86.964, including the registry, with the same six-hour guard and eight-hour maximum. [Registry pricing](https://azure.microsoft.com/en-us/pricing/details/container-registry/) · [Retail meters](https://prices.azure.com/api/retail/prices)
- **Acceptance.** For every rendered image, including jobs, init containers and receiver, bind the reviewed source and build provenance to the OCI manifest digest. For an index, verify the linux/amd64 descriptor, selected child digest and config OS/architecture. Verify manifest and config digests again at the destination. Render the exact registry/repository@sha256 child reference and check it against the release manifest, chart package and migration ledger. Require an authenticated digest pull on each fixed node and record node UID, platform and resolved image identity. If the runtime reports a config digest, reconcile it through the pinned manifest. Keep build contexts, layers and caches private.
- **Teardown.** Root inventories the registry and both scoped assignment IDs in the guarded resource plan before transfer. After proof, remove those assignments, delete the owned registry and group, and verify absence by exact resource IDs. Reconcile residual registry/transfer billing and dispose of proof-only runner caches under existing custody. Record redacted receipts. Exact digest pins, principal IDs, node receipts and confirmed miscellaneous headroom remain prerequisites for execution or acceptance at their respective stages.

### D8as_v7 alternative under review

Root reports unrestricted East US 2 Compute metadata, 0/65 regional and 0/350 Dasv7-family vCPUs used. At the reported USD 0.363 per node-hour, 16 node-hours cost USD 5.808. The optional LLM allowance becomes USD 9.696; other costs remain USD 71.460, totaling USD 86.964. Keep two nodes, autoscaling disabled and maxSurge 0.

AKS selects the node image from the OS SKU, VM size and Kubernetes version. Managed OS disk selection alone does not identify its controller. The CI Marketplace image's NVMe capability provides no AKS image-selection evidence. Before selecting v7, obtain an AKS provider support statement for this exact East US 2 system-pool tuple or a matching existing pool receipt showing Kubernetes version, OS SKU, nodeImageVersion, zones and VMSS image reference plus storageProfile.diskControllerType=NVMe. Verify the chosen image supports Gen2 x64 NVMe boot and the pool's upgrade settings are admissible. No such receipt is in the handoff. Keep v7 conditional and recheck placement before any independently authorized create. [AKS image selection](https://learn.microsoft.com/en-us/azure/aks/node-images) · [Agent pool API](https://learn.microsoft.com/en-us/rest/api/aks/agentpools/createorupdate)

Root must check current subscription SKU restrictions and quota privately at preflight.

Keep Standard_D8as_v7 as the first candidate for provider validation. Root's proof-subscription operator can select an offered East US 2 Kubernetes patch, confirm its Ubuntu2404 support, and submit the complete two-node system-pool template with the intended zones and network to ARM deployment group validate at ProviderNoRbac level in an existing authorized resource group. Record template digest, tuple, UTC and nested provider result. This host lacks the proof subscription in its signed-in CLI context. No provider result or realized AKS image/controller receipt is available here. Switching to any of the six E8 sizes would still require the same NVMe qualification and its own price check. [ARM validation levels](https://learn.microsoft.com/en-us/cli/azure/deployment/group#az-deployment-group-validate)
