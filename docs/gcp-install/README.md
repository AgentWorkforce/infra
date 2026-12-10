# GCP customer setup

For assisted setup, the customer has three tasks. Agent Relay completes the
application installation with the approved operator. For a fully
customer-operated install, use the [operator reference](0-START-HERE.md).

## 1. Confirm the inputs

**First, choose the edge profile** (Public, Public + Cloudflare, or Internal
behind your VPN) using the table in
[0-START-HERE.md](0-START-HERE.md#before-step-1-choose-your-edge-profile-required).
It decides the address type, DNS target, certificate and Helm values, and
everyone who touches the project must build the same one. Mixing profiles
(for example a global public IP plus an internal load balancer) leaves an
install that does not serve.

Confirm the GCP project ID/number, region, GKE cluster/VPC, non-overlapping
network/VPN ranges, four hostnames (website, API, Relaycast, History), DNS owner,
TLS choice, first administrator and required labels. Agent Relay prepares the
Terraform inputs, Helm values and production Desktop identity for your review.
Private keys and origin-header values stay in your approved secret path.

**Using Cloudflare, a corporate VPN and vendor MCP?** Use the
[VPN + Cloudflare profile](CLOUDFLARE-VPN.md) for the settings and ownership.
Gating staff with Cloudflare Access (SSO) instead? See
[Cloudflare Access](CLOUDFLARE-ACCESS.md).

**Cluster prerequisite:** the platform root uses existing GKE with Workload
Identity and enforced NetworkPolicies, and a VPC with Private Services Access.
If absent, the approved operator must provision them first. The
[foundation Terraform root](../../terraform/examples/gcp-foundation/README.md)
is still held/source only; the current [cluster setup procedure](0-START-HERE.md#starting-from-an-empty-project)
is manual. This guide does not claim a complete one-command installer.

## 2. Review and apply Terraform

Use the completed inputs. Every root keeps its state in a versioned,
uniform-access GCS bucket in the project (`<project id>-tfstate`, one prefix per
root), never only on a laptop; see
[step 4](0-START-HERE.md#4-create-the-google-cloud-resources-terraform-5-min).
Already created the cluster, Cloud SQL or bucket with your own Terraform?
Keep owning them there: the platform root takes the cluster and network as
inputs and adopts Cloud SQL and the bucket with its `existing_*` inputs
([step 3](0-START-HERE.md#bringing-your-own-terraform)). It cannot adopt
Memorystore, Pub/Sub or the mirror repository.
Run [`preflight.sh`](preflight.sh) to see what is still missing. First apply
[gcp-vpn-network](../../terraform/examples/gcp-vpn-network/README.md) if a VPN
connector is needed, then pass its egress address into the
[gcp platform root](../../terraform/examples/gcp/README.md). Keep separate state.
The operator checks NAT/address ownership and enables the default-off VPN root
only in reviewed inputs; it creates no VM or VPN software.

Reserve the Ingress IP with `create_ingress_ip = true` in the VPN root (output
`vpn_network.ingress.address`), or use the [manual reservation](0-START-HERE.md#6-reserve-the-ip-address-and-point-dns-at-it-dns-owner)
without that root. The platform root does not reserve it.
Keep `name = "agent-relay"` in both Terraform roots for this prepared profile:
the preparer uses `agent-relay-ingress`. The final `gkeIngress.staticIpName`
must match `vpn_network.ingress.name` (or the manually reserved name).

In each selected root, with its own prefix in the state bucket (`vpn-network`
for the VPN root, `agent-relay` for the platform root, as in step 4):

```sh
# Writes the GCS backend override; stops if one exists without a gcs backend.
if [ -e backend_override.tf ]; then grep -q 'backend "gcs"' backend_override.tf
else printf 'terraform {\n  backend "gcs" {}\n}\n' > backend_override.tf; fi &&
rm -f install.tfplan &&   # a failed run leaves no saved plan to apply
terraform init -backend-config="bucket=<project id>-tfstate" -backend-config="prefix=<prefix>" &&
terraform plan -out=install.tfplan
# Review target, changes and costs; apply only the approved saved plan.
terraform apply install.tfplan
```

From the platform root, pass the non-secret output to the application operator:
`terraform output -json chart_values > managed-values.json`.

## 3. Configure DNS and hand over to the application operator

Cloudflare requires **chart 0.7.59 or newer**, with Terraform and scripts from
the same reviewed infra commit. Do not use an older chart (for example
0.7.54, from agent-relay-2026.11.16) for this profile; it ignores the required TLS
and policy keys.

Point the four names at the reserved Ingress IP. For Cloudflare, configure
proxied DNS, Full (strict), Origin CA TLS and the origin header using the
[Cloudflare instructions](3-EDGE-HARDENING.md#3-cloudflare-in-front).

Agent Relay completes database bootstrap, Helm, first-admin setup, Desktop
builds/feed and application checks under the agreed access and release approvals.
The [edge preparer](EDGE-DESKTOP-CONFIG.md) keeps the URLs consistent. Keep MCP
connectors on the API host when that is the host in the vendor allowlist.

Handover requires sign-in, session upload, MCP, the agreed VPN/origin denials
and Desktop download/update checks. Terraform success alone is not acceptance.
Review [qualification limits](NOT-QUALIFIED.md) and the selected release's
evidence before production. [Detailed operator procedures](FILES.md), optional
features, upgrades and recovery are separate from these customer tasks.
