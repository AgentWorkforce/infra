# Self-hosted Agent Relay on AWS EKS

Status: proven end to end on EKS Auto Mode inside a Pippen sandbox
(2026-11-04): all 15 cases of the e2e plus the EKS checks pass, with real DNS
(`aws-proof.agentrelay.com`) and TLS (ACM). Chart
`oci://ghcr.io/agentworkforce/charts/agent-relay` 0.3.11 with
[`values-eks.yaml` at 0.3.11](https://github.com/AgentWorkforce/infra/blob/agent-relay-0.3.11/charts/agent-relay/values-eks.yaml); every image is a
public GHCR image pinned by digest. Results: [What was proven](#what-was-proven).
This is a proof profile, not a production reference architecture.

The proof and reproduction commands below use the historical 0.3.11 chart,
whose keys are `relay-cloud-api` and `relay-dashboard`. The current source uses
`relay-control` and `relay-webapp`; its examples are not overrides for 0.3.11.
The proof installer loads the EKS base values from the selected published chart
and emits legacy keys. See the [rename guide](control-webapp-chart-rename.md)
for a separately reviewed upgrade. Existing ALB backends can be retained with
`EKS_ALB_CONTROL_SERVICE` and `EKS_ALB_WEBAPP_SERVICE`. For the recorded 0.3.11
layout use `EKS_ALB_CONTROL_SERVICE=relay-cloud-api` and
`EKS_ALB_WEBAPP_SERVICE=relay-dashboard`; these are also the historical installer
defaults. Explicit overrides are forwarded to the generator.

The 0.3.11 proof also ran RelayAuth and the standalone RelayHistory. The
standalone RelayHistory was removed in agent-relay 0.7.0: the current
`values-eks.yaml` is native History (Control's native backend, the Sessions
read API and ingest edge on the history host, no RelayAuth); see
[self-host without RelayAuth](self-hosted-no-relayauth.md).

Scope: the core suite with Relaycast on SQLite and Relayfile off. For the
separate AWS actor profile, see
[durable actors](self-hosted-durable-actors.md).

Files:

| File | What it is |
| --- | --- |
| [`charts/agent-relay/values-eks.yaml`](../charts/agent-relay/values-eks.yaml) | Customer-neutral EKS values. Your `site:` block ([Site values](../charts/agent-relay/README.md#site-values)) fills the domain, bucket, region, OpenSearch and org copies; set any other `REQUIRED OVERRIDE` yourself. |
| [`scripts/selfhost/check-values.sh`](../scripts/selfhost/check-values.sh) | Lists every values problem at once, with no cluster: example values left in, then the chart's own checks, each with the value's path and the fix. |
| [`scripts/selfhost/eks-alb-ingress.sh`](../scripts/selfhost/eks-alb-ingress.sh) | Prints the ALB Ingress (one ALB, four hosts, ACM TLS, edge denials; internet-facing or `EKS_ALB_SCHEME=internal`). With `--apply` it checks every backend Service first, applies, and waits until every target group is healthy ([Apply the edge](#apply-the-edge-and-wait-for-healthy-targets)). The documented way; the chart's opt-in `eksIngress` renders the same Ingress from the release ([EKS ALB Ingress](../charts/agent-relay/README.md#eks-alb-ingress)). The script has no relaygate mode: with the built-in relaygate (`values-eks-relaygate.yaml`, [sessions-only](self-hosted-relaygate.md#built-in-sessions-only)) render the edge from the release. |
| [`scripts/selfhost/eks-proof-dns.sh`](../scripts/selfhost/eks-proof-dns.sh) | ACM certificate (request, wait, delete) and the DNS records (validation CNAMEs, host CNAMEs to the ALB) in the parent Cloudflare zone, removed by recorded id. |
| [`scripts/selfhost/eks-proof-sandbox.sh`](../scripts/selfhost/eks-proof-sandbox.sh) | The proof substrate: VPC, EKS Auto Mode cluster, IAM roles, S3 bucket, Pod Identity, StorageClass/IngressClass. Pippen conventions. |
| `scripts/selfhost/eks-proof-install.sh` (removed in agent-relay 0.7.0; see git history) | The 0.3.x/0.4.x proof installer: CNPG operator, the control-API and RelayHistory Postgres, generated Secret, Helm install, Ingress, installation org, HoopDb role bootstrap, uninstall. It only installed published charts that shipped the standalone RelayHistory, so it was removed with that component. |
| [`scripts/selfhost/e2e-eks-proof.sh`](../scripts/selfhost/e2e-eks-proof.sh) | The e2e: the GKE proof's 15 cases through the HTTPS edge (`e2e-gcp-proof.sh --edge alb --require-public`) plus EKS checks. |
| [`scripts/selfhost/e2e-eks-proof-s3.ts`](../scripts/selfhost/e2e-eks-proof-s3.ts) | The Pod Identity to S3 round trip the e2e runs in the alleyoop pod. |

## Pod Identity: ServiceAccounts and what each needs

The current chart's EKS profiles (`values-eks.yaml`, with `values-eks-native.yaml`
or `values-eks-rds-native.yaml`) run these ServiceAccounts in the release
namespace with AWS access, through EKS Pod Identity. Each needs an association:

| ServiceAccount | Workloads | Needs |
| --- | --- | --- |
| `<release>-worker` | session summary, status and metadata workers; HoopDb migrate Job | S3 read/write |
| `<release>-session-ingest-api` | ingest edge | S3 read/write |
| `<release>-search-indexer` | search indexer; its bootstrap Job | S3 read, OpenSearch write |
| `<release>-session-read` | read API | S3 read, OpenSearch read |
| `<release>-alleyoop` | only profiles that render the legacy ingest API | S3 read/write |

S3 is the sessions bucket ([settings it needs](#sessions-bucket-settings);
read/write: `s3:ListBucket` on the bucket and
`s3:GetObject`/`PutObject`/`DeleteObject` on its objects; read: `s3:ListBucket`,
`s3:GetObject`). OpenSearch is `es:ESHttp*` on the domain, plus the
fine-grained-access role mapping for the indexer and reader roles
([OpenSearch roles](#opensearch-roles)). With a KMS
key on the bucket, add `kms:Decrypt` (and `kms:GenerateDataKey` for read/write).

[`terraform/examples/aws-existing-cluster`](../terraform/examples/aws-existing-cluster/main.tf)
and [`terraform/examples/aws`](../terraform/examples/aws/main.tf) create all
five: one sessions role associated with `worker`, `alleyoop` and
`session-ingest-api` (`modules/aws/object-storage`), and the indexer and reader
roles (`modules/aws/search`). If you create the roles yourself, check that every
ServiceAccount has an association before the install; the worker is the one most
easily missed, and without it the session-summary worker logs `no Locker
credentials: set LOCKER_ACCESS_KEY_ID/LOCKER_SECRET_ACCESS_KEY, or run with EKS
Pod Identity`:

```bash
for sa in worker session-ingest-api search-indexer session-read; do
  aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --region "$REGION" \
    --namespace agent-relay --service-account "agent-relay-$sa" --query 'associations[0].associationId' --output text |
    grep -q '^a-' && echo "ok agent-relay-$sa" || echo "MISSING agent-relay-$sa"
done
```

After the install, `scripts/support/diagnose-install.py` runs the same check
against the ServiceAccounts the release actually renders, prints the exact
`aws eks create-pod-identity-association` line for each missing one, and asks
IAM whether each role allows its access
([EKS Pod Identity](support/diagnose-install.md#eks-pod-identity)).

## Sessions bucket settings

Set these when you create the sessions (Locker) bucket, not later. The install
runs without them, but [operator session erase](#deleting-sessions-operator-session-erase)
needs them. If one is missing, the AWS admin has to change a production bucket
in the middle of an erase upgrade.

| Setting | Required | Why |
| --- | --- | --- |
| Versioning | **Enabled** | The eraser deletes exact object versions (`s3:DeleteObjectVersion`) and then lists versions to prove none is left. It supports versioned buckets only. |
| MFA delete | **off** (the default) | With MFA delete on, every version delete needs the root user's MFA code, so the eraser cannot delete anything. |
| Lifecycle rules | **none in force that expire objects (`Expiration`), noncurrent versions (`NoncurrentVersionExpiration`) or delete markers (`ExpiredObjectDeleteMarker`)** under the session key root (`sessions-pipeline.ingestEdge.keyRoot`, chart default `96bulls/`) | A rule that removes versions or markers behind the eraser makes its verification fail. An abort-incomplete-multipart-upload rule is fine. |
| Default encryption | **none or SSE-S3 (`AES256`)**, not `aws:kms`, when the fence-aware workers are on (`worker.components.<name>.eraseFence.enforced`) | The fence-aware erase supports none or SSE-S3 only. |

**What enforces each one.** `08-session-erase.sh` checks only part of this:

| Setting | `08-session-erase.sh` | `01-preflight.sh` |
| --- | --- | --- |
| Versioning | refuses at `--stage bytes` on every install, and at `--stage fence` with the fence-aware workers | WARN |
| Lifecycle rules, default encryption | refuse at `--stage fence` and `--stage bytes` **only with the fence-aware workers**; a configuration this login can't read is reported UNKNOWN and not refused | WARN |
| MFA delete | **not checked** (the erase then fails when it deletes) | WARN |

`bash 01-preflight.sh` in the [EKS recipe](../scripts/selfhost/recipes/eks-rds-okta/README.md)
is the complete read-only check. It reads all four settings (and, on an SSE-S3 bucket, the
`DenySSEKMSWrites`/`DenySSECWrites` bucket-policy statements) with `s3api get-*`
only. It takes the bucket and key root from the same values files the install
passes to Helm (`HELM_EXTRA_VALUES`, then `VALUES`, then the HoopDb layout
overlay `$STATE_DIR/hoopdb-layout-values.yaml` when there is one), else from
the deployed release. When it can't tell the key root, it says so and checks lifecycle
rules over the whole bucket. `08-session-erase.sh --check` reports versioning
and the next stage's unmet requirements.

For a bucket you create by hand:

```bash
aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled
aws s3api get-bucket-versioning --bucket <bucket>               # "Status": "Enabled", and no "MFADelete": "Enabled"
aws s3api get-bucket-lifecycle-configuration --bucket <bucket>  # NoSuchLifecycleConfiguration, or no enabled rule over <keyRoot>/ with
                                                                # Expiration, NoncurrentVersionExpiration or ExpiredObjectDeleteMarker
aws s3api get-bucket-encryption --bucket <bucket>               # fence-aware workers: AES256 or no configuration, never aws:kms
```

**A bucket from the Terraform examples.** The examples (`aws`,
`aws-existing-cluster`, `aws-environments`, through
`modules/aws/object-storage`) create the bucket versioned, never set MFA
delete, and add no expiry rule by default. Their
`sessions_bucket_noncurrent_version_expiration_days` (default `0`) adds a
noncurrent-version expiry rule only for an install that will never run session
erase. Default encryption comes from `sessions_bucket_encryption` (module input
`sse_algorithm`):

- **`"aws:kms"`** (SSE-KMS with `kms_key_arn`) is the variable's default, so an
  existing state plans no change. `08-session-erase.sh` refuses it when the
  fence-aware workers are on, and changing it by hand is reverted by the next
  apply.
- **`"AES256"`** (SSE-S3) is what the fence-aware erase accepts. The examples'
  `terraform.tfvars.example` and the `aws-environments` `dev`/`staging`/`prod`
  profiles set it, so a **new** install started from them gets SSE-S3. It
  cannot be combined with `history_upload` (direct uploads are SSE-KMS by
  contract, and the fence requires them off).

**Switching an existing Terraform-built bucket to SSE-S3.** Set
`sessions_bucket_encryption = "AES256"`. The plan shows two in-place updates:
`module.sessions_bucket.aws_s3_bucket_server_side_encryption_configuration.this`
(`sse_algorithm` `aws:kms` to `AES256`, the KMS key ID removed, Bucket Key
off) and `module.sessions_bucket.aws_s3_bucket_policy.this[0]` (adds the
`DenySSEKMSWrites` and `DenySSECWrites` statements below; none with an
unmanaged policy). Nothing
else changes: no bucket replacement, no KMS key change, and the workload and
search roles keep their `kms:Decrypt` grant on `kms_key_arn`.
Default encryption applies to **new** objects only. **Objects already written
stay SSE-KMS.** S3 does not re-encrypt them, and the fence-aware erase cannot
erase a session whose objects are still SSE-KMS: it verifies its summary
sentinels by MD5 ETag, which SSE-KMS objects do not have. Those sessions stay
refused until their objects are rewritten with SSE-S3; KMS support in the
eraser is a later follow-up
([infra#730](https://github.com/AgentWorkforce/infra/issues/730), Option B).
If a customer-managed `kms_key_arn` encrypted the old objects, keep it set and
the key enabled, and never schedule it for deletion, while any object is still
SSE-KMS under it. With `kms_key_arn = null` the old objects use the
AWS-managed `aws/s3` key and there is no customer key to keep.

**Bucket policy for an SSE-S3 sessions bucket.** With `"AES256"` the bucket
policy also denies any `s3:PutObject` (including copies and multipart uploads)
that explicitly requests SSE-KMS or DSSE-KMS (`DenySSEKMSWrites`) or SSE-C
(`DenySSECWrites`), so a writer configured with such a header gets
`AccessDenied` instead of creating an SSE-KMS, DSSE-KMS or SSE-C object.
Writes with no encryption header, or an explicit `AES256` one, are
unaffected. The denies constrain encryption only, not upload mode: on their
own they do not make every new object eligible for the fence-aware erase (a
multipart upload, for example, never has an MD5 ETag). The `aws-environments` live verifier requires
both statements exactly as below on an SSE-S3 bucket. For a bucket you manage
yourself, or with `sessions_bucket_unmanaged = ["policy"]` (`aws-environments`,
where this state does not write the policy), merge them into the bucket policy
by hand (`aws s3api get-bucket-policy`, add both, `put-bucket-policy`):

```json
{"Sid": "DenySSEKMSWrites", "Effect": "Deny", "Principal": "*", "Action": "s3:PutObject",
 "Resource": "arn:aws:s3:::<bucket>/*",
 "Condition": {"StringEquals": {"s3:x-amz-server-side-encryption": ["aws:kms", "aws:kms:dsse"]}}},
{"Sid": "DenySSECWrites", "Effect": "Deny", "Principal": "*", "Action": "s3:PutObject",
 "Resource": "arn:aws:s3:::<bucket>/*",
 "Condition": {"Null": {"s3:x-amz-server-side-encryption-customer-algorithm": "false"}}}
```

## OpenSearch roles

With an OpenSearch domain that has fine-grained access control (FGAC), IAM
only opens the door: OpenSearch must also map the indexer and reader roles.
Without the mapping, the search preflight fails with `403 from fine-grained
access control`, and an install that skipped it has a crash-looping search
indexer. [`scripts/selfhost/opensearch-roles.sh`](../scripts/selfhost/opensearch-roles.sh)
does it once per domain, as the domain's FGAC admin:

```bash
export INDEXER_ROLE_ARN=<indexer role ARN> READER_ROLE_ARN=<reader role ARN> \
  OPENSEARCH_DOMAIN=<domain> AWS_REGION=<region> KUBE_CONTEXT=<cluster context>
scripts/selfhost/opensearch-roles.sh            # apply, then verify
scripts/selfhost/opensearch-roles.sh --check    # verify only; writes nothing
```

- **Roles.** It creates or updates `relayhistory_indexer` (write and index
  bootstrap on `relayhistory-*`, with the cluster permissions
  `cluster_monitor`, `indices:data/write/bulk`, `indices:data/read/mget` and
  `indices:data/read/scroll*`; without `_mget` the indexer's version-conflict
  path fails with 403, #572, and without cluster-level scroll its
  `_delete_by_query` of an erased session's or stale documents fails with 403) and
  `relayhistory_reader` (read on `relayhistory-*`). These are the bodies the
  search preflight prints. An existing role keeps every permission it already
  has; only the missing ones are added. Set `INDEX_PREFIX` when the chart's
  `indexPrefix` is not `relayhistory`.
- **Mappings.** Each ARN is added with and without its IAM path (STS reports
  the path-less form). Existing backend roles, users and hosts are kept: an
  existing role or mapping changes only through additive JSON Patch, so a
  grant another admin adds meanwhile is not overwritten. Only the security
  API's own 404 `NOT_FOUND` means "not there yet": any other failed or
  malformed read stops the script before it writes anything. A role with any
  document- or field-level restricted entry overlapping the pattern (DLS does
  not stop writes) is refused, and the run stops if a role or mapping changed
  between its read and its write;
  grants beyond what the workload needs are kept and shown as a WARN.
- **Verify.** It reads back both roles and both mappings and exits 1 unless
  every required permission and both ARN forms are there and nothing that was
  mapped before was dropped. `--check` runs only this part.
- **Sign-in.** `OS_AUTH=sigv4` (default) signs with this shell's AWS
  credentials, which must be the FGAC master role; the keys go from
  `aws configure export-credentials` into a private 0600 curl config and are
  never exported. `OS_AUTH=basic` uses the FGAC internal master user
  (`OS_ADMIN_USER`, default `admin`; the password from `OS_ADMIN_PASSWORD_FILE`,
  `OS_ADMIN_PASSWORD_CMD` or a hidden prompt).
- **Reaching a VPC domain.** By default a temporary non-root relay pod
  (`RELAY_IMAGE`, default `alpine/socat:1.8.0.3`; use a mirrored copy if Docker
  Hub is blocked) in `RELAY_NAMESPACE` (default `default`) forwards to the
  domain through a port-forward, and is deleted on exit. TLS and the SigV4 host
  stay the real endpoint. From a machine inside the VPC, `--direct` skips the
  pod (and so does setting `OPENSEARCH_URL`). Without `es:DescribeDomain`, set
  `OPENSEARCH_ENDPOINT` to the VPC endpoint host.

The search indexer picks the mapping up without a restart. Afterwards
`helm test` repeats the search preflight against the real index
([Check the install](#check-the-install-helm-test)). The manual requests are in
the [search module README](../terraform/modules/aws/search/README.md#after-apply).

## Mapping from the GKE profile

| GKE (`values-gcp.yaml`) | EKS (`values-eks.yaml`) |
| --- | --- |
| `gkeIngress` (GCE Ingress, ManagedCertificate, FrontendConfig, static IP) | `gkeIngress.enabled=false`; one ALB Ingress from `eks-alb-ingress.sh`, or the same Ingress from the chart with `eksIngress.enabled=true` (EKS Auto Mode's built-in ALB controller, IngressClass `alb`; the AWS Load Balancer Controller takes the same annotations): host rules for `<domain>` (dashboard, with `/cloud/api`, `/login` and `/relay-node` to the control API), `api.`, `cast.`, `history.`; HTTPS 443 with an ACM certificate for the four names, HTTP 80 redirects (301). Edge denials (`/internal`, `//internal*`, Relaycast workspace create) are ALB fixed-response 404 actions. |
| ManagedCertificate | ACM certificate, DNS-validated |
| NEG annotations, BackendConfig | `alb.ingress.kubernetes.io/healthcheck-path` on each Service; ALB idle timeout 3600 s for WebSocket/SSE |
| GKE Workload Identity | The pinned 0.3.11 proof uses `<release>-worker` and `<release>-alleyoop` (one IAM role with S3 access to the bucket). New descriptive-name charts use `<release>-session-ingest-api`; retain the actual legacy identity through a deliberate cutover. No IRSA/OIDC provider needed. |
| GCS Locker bucket (`locker.provider: gcs`) | S3 bucket (`locker.provider: s3`, empty endpoint, `credentials.mode: podIdentity`) |
| Cloud SQL (HoopDb, control API) | HoopDb: the chart's in-cluster CloudNativePG cluster. Control API: PostgreSQL 16 or later, 17 or 18 recommended (the 0.3.11 proof used two more CNPG clusters, one for the control API and one for the since-removed RelayHistory). Production: RDS/Aurora PostgreSQL. |
| Memorystore, Pub/Sub (GCS data-path env) | Not used: the services' S3 data path needs neither |
| GCE load-balancer ranges in NetworkPolicy `ingressFrom` | The ALB's subnet CIDRs (the ALB in IP target mode reaches pods from its subnets). The proof's ALB shares the cluster's public subnets, so it used the VPC CIDR, which also admits any other VPC client |
| Artifact Registry mirrors | Public GHCR images by digest; no pull secret |

## DNS and TLS

The charts accept only `https://` public origins, so a working install needs
DNS names and a certificate. The proof used four names under one domain:

| Host | Origin value |
| --- | --- |
| `aws-proof.agentrelay.com` | `relay-dashboard.runtime.publicUrl`, `relay-cloud-api.dashboardUrl` |
| `api.aws-proof.agentrelay.com` | `relay-cloud-api.publicUrl` |
| `cast.aws-proof.agentrelay.com` | `relaycast.baseUrl`, `relay-cloud-api.services.relaycastPublicUrl` |
| `history.aws-proof.agentrelay.com` | `relay-cloud-api.services.relayhistoryPublicUrl`, `relayhistory.relayauth.historyOrigin`, `sessions-pipeline.alleyoop.auth.historyOrigin` (all three byte-equal) |

Those are the 0.3.11 keys. In the current native profile the history host is
`relay-control.services.sessionReadApiPublicUrl`,
`sessions-pipeline.sessionReadApi.origin`,
`sessions-pipeline.ingestEdge.origin` and
`sessions-pipeline.alleyoop.auth.historyOrigin` (all the same origin).

Steps (any DNS provider; with Route 53 create the same records there):

1. Request one ACM certificate in the cluster's region for the four names,
   DNS validation (`eks-proof-dns.sh cert-request`).
2. Create the validation CNAMEs (`eks-proof-dns.sh cf-validation`) and wait
   for `ISSUED` (`cert-wait`; about 2 minutes in the proof).
3. Install, then apply the Ingress with `EKS_ALB_DOMAIN` and
   `EKS_ALB_CERT_ARN` (`eks-proof-install.sh install` did both; today
   `eks-alb-ingress.sh --apply`, below). Alternatively
   set `eksIngress.enabled`, `eksIngress.domain` and
   `eksIngress.certificateArn` and the release renders the Ingress.
4. Point the four names at the ALB's DNS name (CNAMEs, unproxied, or Route 53
   alias records): `eks-proof-dns.sh alb`, then `cf-hosts`.

**An existing wildcard usually doesn't cover the install.** A wildcard covers
exactly one label. When `<domain>` is itself a subdomain (`ar.example.com`), a
certificate for the parent zone (`*.example.com`) covers the dashboard but not
`api.ar.example.com`, `cast.ar.example.com` or `history.ar.example.com`. The
dashboard then loads, but the desktop app reports the server can't be reached,
uploads stay on "Waiting to retry", and web sign-in fails with "That request
failed". Request `<domain>` plus `*.<domain>` (or the four exact names). Check
each host without `-k`. A hostname-mismatch error ("no alternative certificate
subject name matches") means the name isn't covered; other TLS errors (an
untrusted chain, an expired certificate) need their own fix:

```sh
for h in <domain> api.<domain> cast.<domain> history.<domain>; do
  curl -sS -o /dev/null -w "$h %{http_code}\n" "https://$h/"
done
```

The EKS recipe's `01-preflight.sh` reports each uncovered host, and
`05-ingress.sh` refuses to apply the Ingress until the certificate covers all
four.

Why the proof's records are in Cloudflare and not in a delegated Route 53
zone: the Pippen sandbox's agent-session policy grants ACM (tagged
`pippen:sandbox`) but no Route 53 writes, so the sandbox cannot own a hosted
zone. Every record the script creates is a name under the proof domain,
unproxied, commented, and recorded by id in `.eks-proof/cloudflare-records.txt`;
`cf-remove` deletes exactly those and checks that nothing is left under the
proof domain. The 96bulls `aws-proof-sandbox` stage validates ACM through
Cloudflare DNS the same way.

## Apply the edge and wait for healthy targets

`eks-alb-ingress.sh` prints the Ingress by default. Options:

| Variable | Default | What it does |
| --- | --- | --- |
| `EKS_ALB_SCHEME` | `internet-facing` | `internal` puts the ALB on the VPC's private subnets only (reach it over a VPN, Direct Connect or peering; DNS still points at the ALB's name, which resolves to private addresses). Chart: `eksIngress.scheme`. |
| `EKS_ALB_INBOUND_CIDRS` | empty (the controller's `0.0.0.0/0`) | Comma-separated source CIDRs allowed to reach the ALB, e.g. the corporate VPN ranges. Chart: `eksIngress.inboundCidrs`. |

Both apply to every edge of the release. AWS cannot change a load
balancer's scheme in place: changing it on a live Ingress gives it a new ALB
with a new DNS name, so repoint the records afterwards.

Instead of `| kubectl apply -f -`, the script can apply and check the edge
itself:

```sh
EKS_ALB_DOMAIN=relay.example.com EKS_ALB_CERT_ARN=arn:aws:acm:... \
EKS_ALB_SCHEME=internal \
  scripts/selfhost/eks-alb-ingress.sh --apply agent-relay
```

| Mode | What it does |
| --- | --- |
| `--check-backends` | Read-only. Every backend Service and port the Ingress routes to must exist in the namespace (otherwise that route has no working targets, or the controller refuses to reconcile the Ingress). If the IngressClass has IngressClassParams that set another `scheme` or other `inboundCIDRs`, which override the Ingress's annotations, it fails; if they cannot be read (cluster-scope `get`), it warns. |
| `--apply` | `--check-backends` (nothing is applied if it fails, or if the AWS CLI is missing), then `kubectl apply`, then `--verify`. |
| `--verify` | Read-only. Waits until the Ingress's ALB has the requested scheme (after a scheme change the old ALB stays in the Ingress status until the controller replaces it; the address is re-read on every pass), every backend has a target group and every target in every group is exactly `healthy`. No target group, or a group with no targets, is not healthy; `initial`, `unhealthy`, `draining`, `unused` and `unavailable` are not either. After `EKS_ALB_WAIT_SECONDS` (default 600; polled every `EKS_ALB_POLL_SECONDS`, default 15) it prints the state of each group and exits 1. |

`--apply` and `--verify` need `kubectl`, `jq` and the AWS CLI with
`elasticloadbalancing:DescribeLoadBalancers`, `DescribeTargetGroups`,
`DescribeTags` and `DescribeTargetHealth`; `EKS_ALB_KUBE_CONTEXT` selects the kubectl context and
`AWS_REGION` the region (default: the one in the ALB's DNS name). Each
backend needs a target group bound to exactly that Service and port: the
controller's tag
`ingress.k8s.aws/resource=<namespace>/<ingress>-<service>:<port>` (read with
`elasticloadbalancing:DescribeTags`), or a TargetGroupBinding in the namespace
(`elbv2.k8s.aws`, or `eks.amazonaws.com` on EKS Auto Mode; read with
`get targetgroupbindings`) whose `serviceRef` is that Service and port and
whose `targetGroupARN` is the group. Group names, shared name prefixes and
group counts are never taken as proof, so an old Service's or port's healthy
group never stands in for a new one; with no binding, `--verify` fails. Every
AWS and kubectl call inside the wait gets only the time left (TERM, then KILL
to the call's whole process group 2 s later), so a stalled call or credential
helper cannot outlast it. A
failed call is a failure, never a pass. `--verify` does not read the ALB's
security group, so the inbound CIDRs are checked only against the
IngressClassParams, before apply.

## Images used

The EKS deployment was upgraded to the published agent-relay 0.3.11 chart
with its image pins and the interim bearer off. `values-eks.yaml` pins
selfhost-api 0.3.0
(`sha256:95c7877741054dc2f1cafa26be3faa9bfe4660ed85d637aef4524daa10481963`)
and dashboard
(`sha256:c50005fcdd1fc5ab5ef3dac9b621db8e0c7e03480406bfe519743ae435d8f1ad`)
digests, the same as `values-gcp.yaml`. The table below describes that
image set.

| Component in proven 0.3.11 (current source name) | Image | Source |
| --- | --- | --- |
| relaycast | `ghcr.io/agentworkforce/relaycast-self-host@sha256:81274dca…` | chart pin |
| relayauth | `ghcr.io/agentworkforce/relayauth@sha256:c23c92d2…` | chart pin |
| relay-cloud-api (relay-control) | `ghcr.io/agentworkforce/selfhost-api@sha256:95c78777…` (relaycontrol 9b80b04, 0.3.0) | chart pin |
| relay-dashboard (relay-webapp) | `ghcr.io/agentworkforce/relay-dashboard@sha256:c50005fc…` (relay-dashboard e5003d0) | chart pin |
| relayhistory | `ghcr.io/agentworkforce/relayhistory@sha256:d3166bb14e1d6043426a4dd8cc05408b94574c8d79ad5fd6e789e0de00ab371b` | `values-eks.yaml` at 0.3.11 |
| worker, alleyoop, privileged SQL | `ghcr.io/agentworkforce/96bulls-services@sha256:070fe6fd46ecd1e1f9db32ff22379f6df9b9e6c4d48ede5312c8fb986a95f3a9` (sessions-pipeline f1c2672, with #204) | `values-eks.yaml` |
| CNPG Postgres | `ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9…` | chart pin |

The services image f1c2672 includes sessions-pipeline #204: the ingest
verifies the origin-bound History assertion whenever `RELAYHISTORY_ORIGIN`
(`alleyoop.auth.historyOrigin`) is set, so `allowInterimRelayAuthBearer`
stays `false`. It verifies two privileged HoopDb roles the sessions-pipeline
0.6.0 chart does not create; `eks-proof-install.sh install` runs
`hoopdb-roles` (the image's own bootstrap SQL as the CNPG superuser) as soon
as the HoopDb cluster is Ready. The older 7d7229b build
(`sha256:6f22ea17…`, the one the 0.6.0 chart is audited with) needs no role
bootstrap but accepts a courier push only with the interim bearer on.

## What was proven

Environment: EKS Auto Mode 1.34 (`pippen-sbx-eks-proof`, us-west-2) in the
Pippen sandbox of agent `aws-proof` (account 361835732085), public subnets,
built-in node pools (one to two nodes). Helm release `agent-relay`, chart
0.3.11 from GHCR, `values-eks.yaml` plus the generated proof overlay; all
Deployments Ready, every migration Job Complete, three CNPG clusters healthy.
Edge: one internet-facing ALB, ACM certificate `ISSUED` for the four hosts.

| Run | Services image | Interim bearer | Result |
| --- | --- | --- | --- |
| 2 (2026-11-04 08:00Z) | 7d7229b `6f22ea17…` | on (`environment: local`) | 15/15 PASS, EKS checks PASS |
| 3 (2026-11-04 08:16Z) | f1c2672 `070fe6fd…` | **off** (`environment: production`) | **15/15 PASS, EKS checks PASS** |

Run 3, `scripts/selfhost/e2e-eks-proof.sh` (102 checks PASS, 2 SKIP:
`public.verify_public` is GKE-only, and the control plane has no workspace
delete API):

| Case | Result |
| --- | --- |
| 1 bootstrap (single org, two workspaces, device auth, membership gate) | PASS |
| 2 messaging (register, roster, A to B, reply, history) | PASS |
| 3 session delivery (durable receipt, identical retry, one projection) | PASS |
| 4 reads (dashboard list/replay/search, RelayHistory direct) | PASS |
| 5 isolation (B gets 404 on A's sessions, flows, env, settings, History, Relaycast) | PASS |
| 6 durability (relayhistory and relaycast restarts) | PASS |
| 7 auth (JWKS, assertion signature, token verification) | PASS |
| 8 Sessions Pipeline (courier push with the origin-bound assertion, indexer, referee, summaries, events, no dead letters, S3 objects, scrub, worker logs) | PASS |
| 9 erasure | PASS |
| 10 public edge (authenticated calls through HTTPS; edge denials) | PASS |
| 11 sessions API via `/cloud/api` | PASS |
| 12 admin (env vars masked, audit, `/internal` and `//internal` denied at the edge) | PASS |
| 13 flows (enrollment token, worker Pod, deterministic run) | PASS |
| 14 dashboard (SPA, runtime-config, deep links) | PASS |
| 15 cleanup | PASS |

EKS checks (run 3):

```
EKS|PASS|eks.pod_identity|associations=relaycast agent-relay-alleyoop agent-relay-worker   (relaycast no longer gets one: SQLite needs no bucket)
EKS|PASS|eks.s3_locker_roundtrip|credentials=pod-identity bucket=pippen-sbx-eks-proof-361835732085 ... read_back=true
EKS|PASS|eks.s3_locker_delete|key=e2e-eks-proof/1793780715739.txt
EKS|PASS|eks.alb_targets|alb=k8s-agentrel-agentrel-a5e75ddcd6-28012270.us-west-2.elb.amazonaws.com healthy_target_groups=4
EKS|PASS|eks.acm_certificate|status=ISSUED names=aws-proof.agentrelay.com,history.aws-proof.agentrelay.com,cast.aws-proof.agentrelay.com,api.aws-proof.agentrelay.com
EKS|PASS|eks.tls.dashboard|host=aws-proof.agentrelay.com verify=ok https_status=200 http_redirect=301 issuer="C=US, O=Amazon, CN=Amazon RSA 2048 M01"
EKS|PASS|eks.tls.api|host=api.aws-proof.agentrelay.com verify=ok https_status=200 http_redirect=301
EKS|PASS|eks.tls.cast|host=cast.aws-proof.agentrelay.com verify=ok http_redirect=301
EKS|PASS|eks.tls.history|host=history.aws-proof.agentrelay.com verify=ok https_status=200 http_redirect=301
EKS|PASS|eks.cnpg|control-api-pg, hoopdb, relayhistory-pg: Cluster in healthy state
```

## Reproduce

Inside a Pippen sandbox lease (`pippen sandbox up <agent>`), from this repo
(`CF_API_TOKEN` is a DNS edit token for the parent zone, in the environment
of the `cf-*` commands only):

These are the 0.3.11 proof's commands, kept as a record. `eks-proof-install.sh`
was removed in agent-relay 0.7.0; a current install uses `values-eks.yaml`
(native History) or `values-eks-rds-native.yaml` with your own Secrets and
`eks-alb-ingress.sh`.

On RDS, set `site.rds: true` (with `site.region`) or `global.rdsCa.bundle` to
the RDS region (or `global`) in your values;
[`examples/aws/values.yaml`](../examples/aws/values.yaml) uses `site.rds`. The
chart ships AWS's public RDS CA bundles, renders the `rds-ca` ConfigMap and
pins its SHA-256 in every Postgres client, so there is no bundle to download,
ConfigMap to create or hash to paste. To bring your own CA instead, see
[RDS CA bundle](self-hosted-rds-manual-setup.md#12-rds-ca-bundle).

```sh
export EKS_PROOF_API_CIDR=<operator egress>/32
export EKS_PROOF_CHART_VERSION=0.3.11
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-sandbox.sh up
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-dns.sh cert-request
CF_API_TOKEN=... scripts/selfhost/eks-proof-dns.sh cf-validation
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-dns.sh cert-wait
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-install.sh prereqs
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-install.sh install
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-dns.sh alb
CF_API_TOKEN=... scripts/selfhost/eks-proof-dns.sh cf-hosts
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-install.sh bootstrap-org
pippen sandbox exec <agent> -- scripts/selfhost/e2e-eks-proof.sh
# teardown
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-install.sh uninstall
CF_API_TOKEN=... scripts/selfhost/eks-proof-dns.sh cf-remove
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-dns.sh cert-delete
pippen sandbox exec <agent> -- scripts/selfhost/eks-proof-sandbox.sh down
pippen sandbox down <agent>          # must report clean: true
```

`EKS_PROOF_DOMAIN` (default `aws-proof.agentrelay.com`) names the domain.
Outside Pippen, run the same scripts with your own AWS credentials and set
`PIPPEN_SANDBOX_ACCOUNT_ID` to your AWS account ID (the scripts read the
account from it): `export PIPPEN_SANDBOX_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)`.
`eks-proof-sandbox.sh` hard-codes the Pippen IAM conventions (the
`pippen:sandbox` tags, the `/pippen/workload/` role path and the
`pippen-agent-session-boundary` permissions boundary, which must exist);
adapt `ROLE_PATH`, `BOUNDARY` and `TAG_KEY` for your account.

## Install path

For a customer install on EKS with RDS, `scripts/selfhost/configure-rds.sh`
is the primary path (scripts/selfhost/README.md). It creates the database
logins, writes the five install Secrets, pins the CA and image digests, runs
Helm and ends with the `helm test` table below. Hand-written Secrets are the
bring-your-own option and must pass the chart's `databaseGuard`
(docs/self-hosted-rds-manual-setup.md §1.13).

## Check the install (helm test)

Once the migration Jobs have finished, one command prints the state of the
install as a single table:

```bash
helm test agent-relay -n agent-relay --logs
```

```text
Agent Relay install status (release agent-relay, namespace agent-relay)
  AREA          CHECK                                     STATUS  DETAIL
  migrations    relaycast-migrate                         ok      completed
  workloads     relay-control                             ok      1/1 ready
  database      agent-relay-secrets: database-url         ok      login=control_api_runtime: dedicated service login
  database      agent-relay-secrets: database-owner-url   ok      login=relaycast_owner: relaycast owner identity
  ca            configMap/rds-ca/ca.crt                   ok      <n> certificate(s), sha256 9f2c... matches values
  pod identity  serviceaccount/agent-relay-worker         ok      AWS credentials injected
  s3            example-agent-relay-sessions              ok      endpoint reachable, bucket exists (HTTP 403 unauthenticated)
  search        vpc-agent-relay-...es.amazonaws.com       ok      reachable (HTTP 403)
  ...
HEALTHY: <n> check(s) ok
```

Every row is `ok`, `FAIL` (with the fix in DETAIL) or `skip` (not applicable
yet). The test exits non-zero when any row fails, so `helm test` reports the
failure; `kubectl -n agent-relay logs agent-relay-status` shows the table
again later.

| Area | What it checks |
| --- | --- |
| migrations | the newest Job of each kind completed (needs the Role below) |
| workloads | each Deployment has its ready replicas on the current revision and no pod crash-looping or stuck (`CrashLoopBackOff`, image pull, config error, or 3+ restarts with a crash in the last 2 minutes, even while it shows Ready), with the cause line the container left (needs the Role below) |
| database | each Secret's URL connects over verify-full TLS and passes relaycast's identity rules: the same check as the install-time `databaseGuard` (docs/self-hosted-rds-manual-setup.md §1.13) |
| ca | each CA bundle parses and matches the `caSha256`/`sha256` values pin |
| pod identity | every running pod that uses the S3 bucket got AWS credentials (EKS Pod Identity or IRSA) injected (needs the Role below) |
| s3 | `s3.<region>.amazonaws.com/<bucket>` answers and the bucket exists in that region (network only, unauthenticated) |
| search | the OpenSearch endpoint answers over HTTPS (network only). `indexer` and `reader`: the search indexer and read API Deployments the values enable exist, are fully ready and have no crash-looping pod, with its cause (for example `error: pipeline consumer secret is not JSON`) and the `kubectl logs --previous` command (needs the Role below). `preflight indexer`/`preflight reader`: the result of the search preflight test Pods below that this release renders (a Pod kept from before a role or the preflight was turned off is ignored), which run first; a failed one is `FAIL` with its cause (needs the Role below; without it, one `preflight` row says `skip`). If the Pod list cannot be read, a Deployment that looks ready is `skip`, never `ok`, because the crash-loop check did not run. Causes are redacted (URLs, credential-named values, Authorization headers, AWS key ids, long opaque tokens) |
| search preflight | separate test Pods (`<release>-search-preflight-indexer-test`, `-reader-test`), run as the indexer's and read API's ServiceAccounts: Pod Identity credentials, STS identity, TCP/TLS to OpenSearch (a timeout names the security group) and signed FGAC probes, with the fix for each failure. The same checks run as pre-install/pre-upgrade hooks ([sessions-pipeline README](../charts/sessions-pipeline/README.md#search-preflight-opensearch)) |

`helm test` stops at the first test Pod that fails. The preflight test Pods run
before the status Pod (hook weight), so a failed preflight fails `helm test` and
the table is not printed; `kubectl -n agent-relay logs <release>-search-preflight-indexer-test`
shows the fix lines. With `helm test --filter name=<release>-status` the table
reads the preflight Pods of the last full run.

The rows that read the Kubernetes API need a read-only Role (list Jobs,
Deployments and Pods; no Secrets). Creating it needs RBAC rights that the
namespace-scoped operator Role in docs/selfhost-secret-access.md does not
grant, so it is off by default and those rows say `skip` with the `kubectl`
command to run instead. Turn it on when the installer may create Roles:
`--set databaseGuard.statusTest.rbac.create=true`. The test runs in the
relaycast image the release pins, only when relaycast uses PostgreSQL
(`databaseGuard.statusTest.enabled=false` removes it).

`helm test` itself creates the status Pod, so whoever runs it needs `create` on
Pods in the namespace. The operator Role in docs/selfhost-secret-access.md grants
only Pod reads, so without that right `helm test` fails before printing anything.
The install and upgrade are unaffected. Run it as someone who may create Pods
(the installer usually can), or use `scripts/support/diagnose-install.py`
instead. Granting `create` on Pods also lets that person mount any Secret in the
namespace, so it is a deliberate choice, not a default.

For a deeper report from your own machine (Secret manifests, values lint,
ingest pointers, S3 objects), use `scripts/support/diagnose-install.py`.

## Deleting sessions (operator session erase)

Operator session erase (hard delete of a session) is off by default and is
not turned on by any install path. On an existing EKS install it is enabled in
the three stages of
[operator-session-erase-upgrade.md](operator-session-erase-upgrade.md): the
fence, then byte and search deletion, then the ingest erase API with the
Control handoff. The EKS recipe runs them, one stage per run:

```bash
cd scripts/selfhost/recipes/eks-rds-okta
bash 08-session-erase.sh --check          # read-only: what is on, missing or half-configured
bash 08-session-erase.sh --stage fence
bash 08-session-erase.sh --stage bytes
bash 08-session-erase.sh --stage api
```

Each stage refuses on unmet prerequisites, renders the chart first, and
applies only its own keys with `helm upgrade --reuse-values`; the recipe
README ("Optional: deleting sessions") lists what each stage changes and
needs. What EKS installs specifically need:

- **The fence refuses a stock install.** The default legacy worker components
  (`hoopdb-indexer`, `referee`, `bob-costas`) must be scaled to zero first;
  agree that with Agent Relay support.
- **The eraser's S3 key is static.** EKS Pod Identity covers the ingest
  writer, but the eraser runtime reads only
  `SESSION_ERASE_S3_ACCESS_KEY_ID`/`SESSION_ERASE_S3_SECRET_ACCESS_KEY` from a
  Secret. The AWS admin creates a dedicated IAM user with only
  `s3:ListBucketVersions` (bucket, key root prefix) and
  `s3:DeleteObjectVersion` (`<bucket>/<keyRoot>/*`);
  `08-session-erase.sh --print-s3-policy` prints the exact policy (it adds
  the summary sentinel PutObject and GetObject and, on an SSE-KMS bucket
  with a customer managed key, `kms:GenerateDataKey` and `kms:Decrypt` on
  that key; see the
  [upgrade doc](operator-session-erase-upgrade.md#prepare)). The bucket
  must be versioned, with MFA delete off, no lifecycle rule expiring objects,
  versions or delete markers under the key root and, with the fence-aware
  workers, SSE-S3 or no default encryption; a bucket from the Terraform
  examples is SSE-KMS unless `sessions_bucket_encryption = "AES256"`
  ([Sessions bucket settings](#sessions-bucket-settings)).
- **Search.** OpenSearch needs fine-grained access control with the internal
  user database and a dedicated basic-auth eraser user. An IAM/SigV4-only
  domain cannot provide one, so byte deletion (and with it the API stage)
  stays off there. PostgreSQL search needs the `bulls96_session_erase_search`
  login from `rds-setup.sh post` with `PROVISION_ERASE_SEARCH_LOGIN=1`, which
  the dedicated-owner RDS layout cannot activate yet.
- **Rollback** is `--stage api-off`, then `--stage bytes-off`. The fence is
  never removed once an erase may exist.

## Enforcing the capture policy on uploads

The server checks every upload against the organization's capture policy.
By default both checks are `report`: they log a violating upload
(`capture_policy_upload_violation`) and accept it. To refuse such uploads, set
both values to `enforce` (umbrella keys shown; `null`, the default, renders
nothing and leaves the service on `report`; any other value fails the render):

```yaml
sessions-pipeline:
  ingestEdge:
    capturePolicyUploads: enforce   # RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS
relay-control:
  capturePolicyUploads: enforce     # SELFHOST_CAPTURE_POLICY_UPLOADS
```

- The ingest edge checks batch uploads, so the first value only takes effect
  where `sessions-pipeline.ingestEdge.enabled: true` (the RDS-native layering,
  `values-eks-rds-native.yaml`, enables it). Without the ingest edge nothing
  renders and batch uploads stay unchecked. It refuses 409
  `capture_policy_stale` when the request names no policy revision or an older
  one (Desktop reads the policy again and retries), and 422
  `capture_policy_session_predates_policy` when, under `sharing_mode: new`, a
  session's first activity predates the organization's `sharing_mode_since`.
  It refuses these sessions on the server even when a Desktop sends them.
- Control checks the direct-upload credentials ask and refuses a stale
  revision 409 `capture_policy_stale`.
- **The 422 check needs a saved policy.** `sharing_mode_since` exists only
  after an organization owner SAVES `sharing_mode: new` on the Policies page.
  A deployment default (`relay-control.sharing.defaultMode: new`) has no
  `sharing_mode_since`, so that check does not apply to it.
- Both checks apply only when the organization's policy sets a key. An image
  without the check ignores the variable; the ingest edge needs a services
  image from pipeline #532 or later.
- Turn on `report` first and watch for `capture_policy_upload_violation`
  log lines before you switch to `enforce`. To roll back, set the values
  to `null` or `report`.

## Gaps and follow-ups

1. **The EKS edge is opt-in in the chart.** `scripts/selfhost/eks-alb-ingress.sh`
   stays the documented way. `eksIngress.enabled=true` renders the same
   Ingress from the release (deep-equal to the script for the same options,
   `ci/agent-relay/test_eks_alb_ingress.py`), plus `eksIngress.controlPaths`
   to pin the dashboard-host control routes. An Ingress applied with the script
   can be adopted by the release without a new ALB: see
   [Adopting an Ingress that was applied with the script](../charts/agent-relay/README.md#adopting-an-ingress-that-was-applied-with-the-script).
2. **ALB rule order.** The controller orders a host's rules Exact, then
   Prefix, then ImplementationSpecific. `//internal*` must be an
   ImplementationSpecific path (Kubernetes refuses `//` in Exact/Prefix
   paths, and the ALB does not collapse it), so the api and cast catch-alls
   are ImplementationSpecific `/*` after it; a Prefix `/` would match first.
3. **One-time organization bootstrap.** A fresh control plane has no
   installation organization; `eks-proof-install.sh bootstrap-org` creates it
   (`POST /api/v1/organizations` with the bootstrap token, from inside the API
   pod). relay-cloud-api 0.2.4 (helm-charts #52) adds first-boot bootstrap
   through chart values.
4. **Services image versus the sessions-pipeline 0.6.0 chart.** Builds newer
   than 7d7229b verify two more privileged roles before they migrate
   (`session_token_verifier`, the session ingest roles), which the 0.6.0 chart
   does not bootstrap; the migrate Job fails with 42501 until an operator runs
   them (`eks-proof-install.sh hoopdb-roles`).
5. **Route 53 in the Pippen sandbox.** The agent-session policy has no
   Route 53 writes, so the proof's DNS is in the parent Cloudflare zone (see
   DNS and TLS). A pippen-tools policy change would allow a delegated zone.
6. **EKS Auto Mode with IAM paths.** A custom NodeClass refused a node role
   under `/pippen/workload/` ("unauthorized to join nodes to the cluster");
   the built-in pools accept it. Custom tags on ALBs (IngressClassParams
   `tags`) break `CreateRule`, because `AmazonEKSLoadBalancingPolicy` allows
   only its own tag keys. Do not tag Auto Mode ALBs.
7. **Flow artifacts** stay inline in PostgreSQL
   (`relay-cloud-api.flows.storage: postgres`); there is no S3 option.
8. **Not yet proven on EKS:** RDS/Aurora instead of CNPG, private subnets
   with NAT, NetworkPolicy enforcement (the policies render with the VPC CIDR,
   but Auto Mode's network policy controller was not enabled), backup/restore
   and upgrade drills, and HA (relaycast and relayauth are single-replica
   SQLite on EBS).
