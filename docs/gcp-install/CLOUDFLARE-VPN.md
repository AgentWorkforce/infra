# Corporate VPN + Cloudflare profile

Use this with the [three customer setup tasks](README.md). The intended access is:

```text
Staff on VPN -> private OpenVPN connector -> fixed NAT IP -> Cloudflare -> Google LB -> Agent Relay
Claude/ChatGPT -> Cloudflare -> allowed API MCP/OAuth and History ingest/read paths
```

The website and other staff paths are VPN-only. Vendor ranges do not grant
general website access. The origin admits Cloudflare only, with the origin
header; direct-to-LB requests must fail even when they carry that header.
Use a dedicated production project and production Desktop identity, separate
from the POC.

Use **chart 0.7.59 or newer**, with Terraform and scripts from the same reviewed
infra commit. Charts older than 0.7.59 (for example 0.7.54, from agent-relay-2026.11.16) ignore the TLS Secret
and security-policy keys needed here. Keep `name = "agent-relay"` in both
Terraform roots for the prepared resource names; verify `gkeIngress.staticIpName`
matches `vpn_network.ingress.name` or the manual reservation.

## Settings and ownership

| Requirement | Configuration and owner |
| --- | --- |
| Corporate VPN | Customer deploys the outbound OpenVPN connector into the Terraform-created subnet, without a public IP, using the output network tag and IP forwarding. Configure site routes, DNS and guest source NAT so forwarded traffic exits as `vpn_network.egress_cidr`. Terraform alone does not establish the VPN. |
| Fixed VPN access | Agent Relay prepares platform staff/sign-in rules using that egress CIDR. Customer reviews/applies them. Keep the GKE node NAT separate from the connector NAT. |
| Cloudflare and TLS | Customer picks four flat names under their zone, configures proxied DNS and Full (strict), and supplies Origin CA TLS and the secret header through their own secret path. Agent Relay attaches the TLS 1.2 policy and Cloud Armor to every application backend. |
| Claude/ChatGPT access | Customer-approved vendor ranges are limited to API MCP/OAuth and the gate-only History paths listed below; browser authorization remains VPN-only. The full list uses an existing Cloud Armor Enterprise address group created by the customer. Confirm enrollment/cost and validate the address-group rule live before acceptance. Keep MCP connector URLs on the API host. |
| Labels and firewall policy | Apply `app=agent-relay` and approved extra labels wherever supported. For a no-`0.0.0.0/0` rule requirement, leave GCP `enforce_deny_rules = false` and audit existing/generated firewall rules too. Review required VPN egress with the customer; that setting alone does not restrict it. |
| relaygate | Agent Relay retains the approved gate policy, enablement and Secret references. `gate_only = true` prepares matching History URLs; it does not enable or create the gate policy. |
| Desktop and signed updates | Agent Relay prepares production site/profile builds and enables feed storage with its signer together. Customer supplies final names; the operator provisions the private signer. Reuse no POC identity by accident. |

## Prepared configuration

Start from [the profile input template](edge-site-cloudflare-vpn.example.json).
It selects `mode: cloudflare`, `require_single_level_zone: true` and
`gate_only: true`; turn off the gate option if it is not part of the approved
deployment. Fill the remaining public inputs once. The operator runs the
[configuration preparer](EDGE-DESKTOP-CONFIG.md); VPN ranges and access rules
remain in the reviewed Terraform inputs. The JSON does not configure the VPN,
create the address group, change Cloudflare or provision credentials.

With `gate_only: true`, vendor History reads use `/v1/sessions` and its child
paths. The supported ingest/event routes are exact `/v1/ingest`, `/v1/events`,
`/v1/delivery/batches`, `/v1/delivery/limits` and `/v1/auth/token/refresh`.
Use these paths in the vendor access rules and acceptance checks. Gate-only
ingress denies `/v1/turns/`; allowing it in Cloud Armor cannot expose it.
If `gate_only` changes, review the rendered Ingress and access rules together:
the ordinary native History route list differs.

## Acceptance

Require staff sign-in, Desktop upload and a long connection through the VPN;
the same staff request must fail off-VPN. Verify direct-origin denial on all
four hosts, allowed vendor MCP/History paths and denied vendor staff paths.
In gate-only mode, verify an authorized vendor read under `/v1/sessions`
succeeds and `/v1/turns/` remains blocked.
Raise trusted proxies from 2 to 3 only after origin denial is proven. Verify
signed downloads and Desktop updates before handover. Record any remaining
unproven item explicitly; the network proof alone does not qualify this whole
application profile.

Operator details: [VPN routing and NAT](../vpn-networking.md),
[Cloudflare and origin lockdown](3-EDGE-HARDENING.md#3-cloudflare-in-front),
[Cloud Armor client rules/address groups](../../terraform/modules/gcp/edge-security/README.md).

## VPN-only Desktop with Slack Socket Mode

For this narrower profile, keep Desktop, Dashboard, interactive authorization, cast and History on the staff VPN. Set slack-relay's `slack.mode: socket` and `ingress.enabled: false`. The router receives Slack events on its outbound WebSocket. It needs no inbound Slack callback. Its optional sessions MCP client runs inside the installation. A separate hosted MCP client needs the URL of its chosen MCP resource, protected-resource and authorization-server discovery, and the token endpoint advertised in that metadata. Include dynamic registration only for a client that uses it. Socket Mode does not authenticate requests from an external hosted MCP client. Keep that integration disabled until its authenticated access path is qualified. [Slack installation](../self-hosted-slack-relay.md) · [Socket Mode](https://docs.slack.dev/apis/events-api/using-socket-mode/)

For Claude, use only the approved Anthropic connector egress CIDRs as inline `cidrs`. Confirm the ranges against the actual connector. Inline ranges and the Cloudflare connecting ASN guard require no Enterprise address group. Keep the origin-secret and connecting-ASN checks. A matching client rule decides the whole path; include staff VPN CIDRs on any connector route staff also need. Rate-limit connector traffic. The module's path prefixes include children, so use a fronting exact host/path restriction where only one endpoint is approved. Keep the OAuth browser and sign-in routes on VPN. Open only individually verified gate History paths if the connector requires them. End with the VPN-only catch-all and set `rate_limits = []`. Verify off-VPN denial for Dashboard, Desktop upload, cast, general History and neighboring paths.
