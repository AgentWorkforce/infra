# gcp/edge-security

Edge controls for the GKE Ingress of the `agent-relay` chart. Both resources are global Compute resources that the chart refers to by name; GKE attaches them to the load balancer.

| Resource | Chart value | Default |
| --- | --- | --- |
| Compute SSL policy `<name>-tls` (`MODERN`, TLS 1.2 minimum) | `gkeIngress.sslPolicy` | created |
| Cloud Armor backend security policy `<name>-edge` | `gkeIngress.securityPolicy` | not created (`security_policy.create = true`) |

Without an SSL policy a Google load balancer uses its default policy, which still accepts TLS 1.0 and 1.1.

`labels` reach the Cloud Armor policy (plus `managed-by = terraform`). Compute SSL policies and security policy rules have no labels in the API.

## Cloud Armor policy

**Use the module from a release later than agent-relay-2026.11.18 for this.** The copy in that release writes regular expressions with capture groups, which Google refuses at apply, and has no `connecting_asns` check. If this directory's `variables.tf` has no `max_advanced_rules`, it is that copy: create only the SSL policy with it.

Rules are evaluated in priority order and the first match decides. A rule that admits a request ends evaluation, so the order below matters: the secret header and the WAF rules can only deny, and come first.

| Priority | Rule | Action |
| --- | --- | --- |
| 100 | `origin_secret_header`: the shared-secret header is missing or wrong | deny 403 |
| 150 | `connecting_asns`, `connecting_address_groups`: the connection does not come from the fronting proxy | deny 403 |
| 1000+ | `waf`: OWASP preconfigured rules (SQLi, XSS, LFI, RFI, RCE, scanner detection, protocol attack, session fixation, CVE canary) at sensitivity 1 | deny 403, **preview by default** |
| 10000+ | `client_ip_rules`: on the listed paths, admit the listed client addresses (with the rule's own rate limit) and deny everyone else | allow or throttle, then deny 403 |
| 20000+ | `rate_limits`: per-client throttle on path regexes (default: sign-in and password paths, 60 requests a minute) | 429 beyond the limit |
| 30000+ | the allowlist of connecting addresses (`source_ip_allowlist`, Cloudflare's ranges) | allow |
| last | default | allow, or **deny 403 when an allowlist is set** |

**The WAF rules start in preview.** Session transcripts, messages and flows carry code, SQL and shell text, which is what the OWASP signatures look for. Preview logs each match without blocking. Read the load balancer's request log (`jsonPayload.previewSecurityPolicy`) for a week of normal use, then set `waf.preview = false`, or remove the rule names that only match your own traffic from `waf.rules`.

A throttle rule admits the requests under its limit, so when an allowlist is set each throttle rule also requires an allowlisted connecting address. Cloud Armor expressions take ten subexpressions, which is why an allowlist appears there in groups of nine.

### Only some addresses may connect

```hcl
security_policy = {
  create              = true
  source_ip_allowlist = ["198.51.100.0/24"] # for example your VPN's egress range
}
```

Add `waf = { enabled = false }` and `rate_limits = []` for a policy that is the allowlist and nothing else.

### Behind Cloudflare

```hcl
security_policy = {
  create     = true
  cloudflare = { enabled = true }
}
origin_secret_header = { name = "x-origin-auth", values = [var.origin_secret] } # openssl rand -hex 32
```

- `cloudflare.enabled` admits only [Cloudflare's published ranges](https://www.cloudflare.com/ips/) as connecting addresses (the IPv4 list as read on 2026-11-18; `include_ipv6` adds the IPv6 list, which a load balancer with an IPv4 address never sees). Cloudflare announces changes to the list: override `cloudflare.ipv4_cidrs` when it changes.
- Cloudflare's ranges are shared by every Cloudflare customer, so the allowlist alone does not prove a request came through **your** zone. `origin_secret_header` does: add the header in a Cloudflare request header transform rule, and Cloud Armor denies any request without it. `values` takes up to three accepted values, so rotation has no outage: add the new value and apply, switch the Cloudflare rule to it, then remove the old one and apply. The values are kept in Terraform state and are readable in the policy by anyone with `compute.securityPolicies.get`.
- The client address is read from `CF-Connecting-IP` (Cloud Armor `origin.user_ip`), so rate limits count per client and not per Cloudflare address.
- `client_ip_rules` decide which clients may reach which paths, by the client address in `CF-Connecting-IP`. They trust that header, so they require `origin_secret_header`. See the next section.

- There is now one more proxy in front of the application, so `relay-control.auth.trustedProxies` goes up by one: 3 behind Cloudflare, 2 for the Google load balancer alone (both measured on a live install). `docs/gcp-install/3-EDGE-HARDENING.md` shows how to check it. With the wrong number, sign-in rate limits and lockout are shared by every user.

### Which clients may reach which paths

`client_ip_rules` are allowlists of client addresses, each scoped to path prefixes and optionally to hosts. They are evaluated in list order, and **the first rule whose paths (and hosts) match a request decides it**: admitted if the client address is in `cidrs`, denied 403 otherwise. A request that matches no rule falls through to the rules below.

A rule can also admit by `request_headers`: a request carrying one of the named headers is admitted. Cloud Armor can only check that a header is present, not that it is valid, so use it only on hosts and paths where the fronting proxy enforces what the header attests. Example: with Cloudflare Access enforced on every staff hostname, `request_headers = ["cf-access-jwt-assertion"]` admits requests that passed Access. Any Access *Bypass* must cover only paths an earlier rule decides (vendor paths), or a caller could send the header itself on a bypassed path.

On a header-only rule (no `cidrs` or `address_groups`), `hosts` names the hostnames where the proxy enforces the header. Such a rule admits the header only on those hosts, but **denies its paths on every host**: a hostname added later without the proxy's check is denied there, instead of falling through to the allowlist of connecting addresses, which admits every request that reaches it from Cloudflare with no header at all. Rules with `cidrs` or `address_groups` keep a deny scoped to their `hosts`, because there `hosts` routes a path to the host that serves it and the rules after them decide the same path on other hosts.

A Cloud Armor rule that admits a request ends evaluation. So a request admitted by a client rule meets no later rule: not a later client rule, not `rate_limits`, and **not the allowlist of connecting addresses**. Three consequences, all enforced by the module:

- **Connections from outside the proxy must be denied first.** Otherwise the secret header is the only guard: a caller that holds it could connect straight to the load balancer and put any client address it likes in the header. (Measured on a live policy: such a caller was admitted as a staff address and as a vendor.) The proxy's ranges do not fit one negated expression, so name its network instead: `connecting_asns = [13335]` for Cloudflare, or `connecting_address_groups` with a Cloud Armor address group of its ranges (Enterprise). `secret_header_only = true` accepts the header as the sole guard. Measured on a live policy with `connecting_asns = [13335]`: 31 of 31 direct requests carrying the secret were denied by this rule, and none of 668 requests through Cloudflare were (two Cloudflare locations sampled). A new rule took almost 4 minutes to be enforced on every backend. What remains: another customer of the same proxy who holds your secret arrives from the same network, so the secret still has to stay secret.
- **Every rule states its own limit**: `rate_limit = { count, interval_sec }` (per client address, 429 beyond it) or `unthrottled = true`.
- **A rule for every path (`["/"]` without `hosts`, or a header-only `["/"]` rule with `hosts`) makes `rate_limits` unreachable**, so set `rate_limits = []` and express the sign-in limit as a narrower rule ahead of it, as below.

This example lets two vendors' published ranges reach only the session upload paths on the history host and the hosted MCP paths on the API host, limits sign-in attempts, lets the organisation's own ranges reach everything, and closes the rest. Check the path lists against the release you run:

```hcl
security_policy = {
  create          = true
  cloudflare      = { enabled = true }
  connecting_asns = [13335] # Cloudflare's network: nothing else may connect
  rate_limits     = []
  client_ip_rules = [
    {
      name          = "vendor-uploads" # session uploads, on the history host
      hosts         = ["history.relay.example.com"]
      path_prefixes = ["/v1/ingest", "/v1/delivery", "/v1/auth/token/refresh"] # an example; Agent Relay's vendor routes are in self-hosted/edge-routes.json
      cidrs         = ["192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24"] # vendor ranges, then your own
      rate_limit    = { count = 600, interval_sec = 60 }
    },
    {
      name          = "vendor-mcp" # hosted MCP and its OAuth endpoints, on the API host
      hosts         = ["api.relay.example.com"]
      path_prefixes = ["/cloud/api/v1/mcp", "/mcp", "/cloud/mcp", "/.well-known"]
      cidrs         = ["192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24"]
      rate_limit    = { count = 600, interval_sec = 60 }
    },
    {
      name          = "sign-in"
      path_prefixes = ["/login", "/api/v1/auth", "/cloud/api/v1/auth"]
      cidrs         = ["203.0.113.0/24"]
      rate_limit    = { count = 60, interval_sec = 60 }
    },
    {
      name          = "staff"
      path_prefixes = ["/"] # every remaining path, on every host
      cidrs         = ["203.0.113.0/24"]
      unthrottled   = true
    },
  ]
}
origin_secret_header = { name = "x-origin-auth", values = [var.origin_secret] }
```

- A path prefix ends at a path segment: `/mcp` covers `/mcp` and `/mcp/tools`, not `/mcpfoo`. A trailing slash is ignored, so `/.well-known/` also covers `/.well-known`. With `hosts`, every listed host is paired with every listed path; use two rules when two hosts need different paths.
- Put narrower rules first. Repeat your own ranges (for example your VPN's egress range) in a vendor rule: your users' desktop uploads and MCP clients use those paths too, and a rule denies everyone it does not list.
- Without the closing `["/"]` rule, paths that no rule names stay open to every client that comes through the proxy (and `rate_limits` still apply to them).
- Each rule costs one advanced rule per nine client ranges (eight with `hosts`) plus one. See "Quotas" below before you list a vendor's published ranges.
- No rule in this module can contain `0.0.0.0/0` or `::/0`: validation refuses them in every list. The only "all addresses" match is Cloud Armor's mandatory default rule, which is deny whenever an allowlist is set.

## Quotas: check before you apply

Rules with an expression ("advanced" rules: everything here except the allowlist and the default rule) meet two limits. Both were measured on a live project.

| Limit | Value | Can it be raised? |
| --- | --- | --- |
| Per **policy**: `SECURITY_POLICY_ADVANCED_RULES_PER_SECURITY_POLICY` | 20 | **No.** It is fixed; a request is refused |
| Per **project**: `SECURITY_POLICY_CEVAL_RULES` | 20 | Yes. A request to 100 was granted automatically in seconds (`gcloud beta quotas preferences create`, needs `cloudquotas.googleapis.com`). A new project may be treated differently |
| Per project, all rules: `SECURITY_POLICY_RULES` | 100 | Yes |

**So one policy holds at most 20 advanced rules, whatever the project allows.** The module refuses a plan that needs more (`max_advanced_rules`), before anything is created. The `rule_counts` output shows the need:

| Configuration | Advanced rules | Rules in all |
| --- | --- | --- |
| `create = true` (defaults) | 3 | 4 |
| `cloudflare.enabled` with `origin_secret_header` | 5 | 8 |
| the above, with `rate_limits = []` and client rules: 96 host-scoped vendor ranges, a sign-in rule, a closing staff rule | 20 | 23 |
| the same with 293 vendor ranges | 45: **refused** | |

The `rule_counts` output is what the configuration needs, not what exists: after a failed apply it shows the planned numbers. The connecting check (`connecting_asns`) is itself one rule.

With the secret header, two WAF rules and sign-in and staff rules, about 13 rules are left for a vendor list: roughly **100 client ranges** (8 per rule with `hosts`, 9 without). A vendor that publishes more than that does not fit in this policy. The options:

- **merge ranges**: published lists often contain adjacent blocks that one wider CIDR covers; a wider block also admits the addresses in between, so this is your decision to make;
- **enforce the long list at the fronting proxy** (a Cloudflare WAF custom rule sees the same client address and has no such limit) and keep only your own short ranges in `client_ip_rules`;
- **address groups** (Cloud Armor Enterprise): a named list that counts as one subexpression whatever its size. See the next section.

### Long vendor lists: address groups

An address group is a project resource holding a list of ranges. A rule that names it spends one subexpression on the whole list, so a vendor's 300 published ranges cost one admitting rule and one deny, where plain `cidrs` would need more rules than a policy holds.

**It needs Cloud Armor Enterprise**, which is billed per project and can take up to an hour to become active:

```sh
gcloud compute project-info describe --format='value(cloudArmorTier)'   # CA_STANDARD or CA_ENTERPRISE_PAYGO
gcloud compute project-info update --cloud-armor-tier CA_ENTERPRISE_PAYGO
```

Create the group with `gcloud` and name it in the rule. This module does not create it: the Google provider below 8.0, which this repository pins, cannot set the group's purpose to `CLOUD_ARMOR`.

```sh
gcloud network-security address-groups create relay-vendor-a --location global \
  --type IPv4 --capacity 600 --purpose CLOUD_ARMOR --description "Vendor A published ranges"
gcloud network-security address-groups add-items relay-vendor-a --location global \
  --items 192.0.2.0/24,198.51.100.0/24
```

```hcl
client_ip_rules = [{
  name           = "vendors"
  hosts          = ["history.relay.example.com"]
  path_prefixes  = ["/v1/ingest", "/v1/delivery", "/v1/auth/token/refresh"] # an example; Agent Relay's vendor routes are in self-hosted/edge-routes.json
  address_groups = ["relay-vendor-a"]     # the group's name, not its full path
  cidrs          = ["203.0.113.0/24"]     # your own ranges can stay inline
  rate_limit     = { count = 600, interval_sec = 60 }
}]
```

- `capacity` is fixed when the group is created: leave room for the vendor adding ranges.
- When the vendor's list changes, update the group with `add-items` and `remove-items`. No Terraform apply is needed, and the policy does not change.
- The group must exist before `terraform apply`, and must not be deleted while a rule names it.
- IPv4 and IPv6 ranges need separate groups.
- The rule is `evaluateAddressGroup('<name>', origin.user_ip)`: the client address from the proxy's header, as for `cidrs`.
- With Enterprise you can also put the proxy's own ranges in a group and name it in `connecting_address_groups`, in place of `connecting_asns`.

This path is tested by rendering only. It has not yet been applied to a project enrolled in Cloud Armor Enterprise.

If the project quota (not the per-policy limit) is the one you hit, the apply fails part-way with:

```
Error waiting to create SecurityPolicyRule: ... Quota 'SECURITY_POLICY_CEVAL_RULES' exceeded.  Limit: 20.0 globally.
```

`terraform plan` does not check the project quota. It matters when other policies in the project also use advanced rules.

**A failed apply leaves a partial policy. Do not attach it.** Terraform creates rules in parallel, so an arbitrary subset exists afterwards: in the measured case a deny rule for the sign-in paths without the rule that admits its clients, and 14 of 37 vendor rules. Attached like that, sign-in and most vendors get 403. Set `gkeIngress.securityPolicy` only after an apply has exited 0. The default rule does not count against `SECURITY_POLICY_RULES`.

One rule expression holds 10 subexpressions (`max_subexpressions`; the API accepted 10 and refused 11 when measured, although Google's rules language reference still says 5). A rule spends one on the path, one on the host when `hosts` is set, and the rest on client ranges: 8 or 9 ranges per rule. A list is limited to 2,500 ranges and 999 rules.

Regular expressions must not contain capture groups: Cloud Armor refuses `(a|b)` with "Capture Groups are not allowed". The module writes `(?:a|b)` in everything it generates and refuses a capture group in `rate_limits[*].path_regex`.

## Chart side

`gkeIngress.securityPolicy` puts the policy on the BackendConfig of every backend Service. The dashboard Service (and Relayfile with `gkeIngress.hosts.files`) needs its `cloud.google.com/backend-config` annotation; `helm template` fails with the exact value until it is set. See the chart README, "GKE edge hardening".

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.6 |
| google | >= 7.0, < 8.0 |

### Providers

| Name | Version |
| ---- | ------- |
| google | >= 7.0, < 8.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [google_compute_security_policy.this](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy) | resource |
| [google_compute_security_policy_rule.allowlist](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_security_policy_rule.client_ip](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_security_policy_rule.connecting](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_security_policy_rule.default](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_security_policy_rule.origin_secret](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_security_policy_rule.rate_limit](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_security_policy_rule.waf](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_security_policy_rule) | resource |
| [google_compute_ssl_policy.this](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_ssl_policy) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| name | Name prefix: the SSL policy is <name>-tls and the Cloud Armor policy <name>-edge. | `string` | n/a | yes |
| project\_id | Project of the GKE cluster. GKE Ingress resolves gkeIngress.sslPolicy and gkeIngress.securityPolicy by name in this project. | `string` | n/a | yes |
| labels | Labels for every resource here that takes labels (the Cloud Armor policy; Compute SSL policies have none in the API). managed-by=terraform is always added. | `map(string)` | `{}` | no |
| max\_advanced\_rules | Rules with an expression that one Cloud Armor policy may hold. Google fixes this at 20 per policy (quota SECURITY\_POLICY\_ADVANCED\_RULES\_PER\_SECURITY\_POLICY, not adjustable), so a plan that needs more is refused here instead of failing half-way through the apply. Change it only if Google has given your project a different limit. | `number` | `20` | no |
| max\_subexpressions | Subexpressions in one rule expression. Cloud Armor accepts 10 and refuses 11 (measured against the API; the rules language reference still says 5). A rule that matches a path (and host) and a list of client ranges uses one (two) for the match and the rest for ranges, so fewer means more rules for the same list. Lower it only if your project's API refuses a rule. | `number` | `10` | no |
| origin\_secret\_header | Optional shared-secret request header a fronting proxy adds on every request (for Cloudflare: a request header transform rule). Requests without the exact value are denied 403 before any other rule, which proves the request came through the proxy and makes its client-address header trustworthy. values lists every accepted value (1 to 3), so a rotation has no outage: add the new value here and apply, switch the proxy to it, then remove the old value and apply. The values are stored in Terraform state and readable in the Cloud Armor policy by anyone with compute.securityPolicies.get: treat both as secret stores. | ```object({ name = string values = list(string) })``` | `null` | no |
| security\_policy | Cloud Armor backend security policy (chart value gkeIngress.securityPolicy), off unless create = true.  - waf: preconfigured OWASP rules (deny 403) at the given sensitivity (1 = fewest false positives). preview = true (the default) only logs matches: session transcripts and messages carry code, SQL and shell text, so read the logs before enforcing. - rate\_limits: per-client throttle (429) on the listed path regexes; the default covers password sign-in, setup-key and login paths. - source\_ip\_allowlist: when non-empty (or cloudflare.enabled), the default rule becomes deny 403 and only these connecting addresses are admitted: a pure source-IP allowlist. - cloudflare: admit Cloudflare's published ranges as the connecting addresses (origin lockdown) and read the client address from CF-Connecting-IP. - client\_ip\_header: header an upstream proxy sets with the real client address (Cloud Armor origin.user\_ip). Only trustworthy when nothing but that proxy can reach the load balancer: combine with an allowlist of the proxy's ranges, or origin\_secret\_header. - client\_ip\_rules: per-client allowlists scoped to paths (and optionally hosts), evaluated in list order. The first rule whose path\_prefixes (and hosts, when given) match a request decides it: admitted if the client address (origin.user\_ip) is in cidrs, denied 403 otherwise. A last rule with path\_prefixes = ["/"] therefore closes every other path to everyone but its cidrs. Requires origin\_secret\_header. A rule lists its clients as cidrs, address\_groups and/or request\_headers (admit a request carrying one of these headers: only for paths where the fronting proxy enforces what the header attests, such as Cloudflare Access and cf-access-jwt-assertion, because Cloud Armor checks presence, not validity). On a header-only rule (no cidrs or address\_groups) hosts scopes only the admit: its deny covers its paths on every host, so a hostname missing from hosts is denied rather than reaching the allowlist of connecting addresses. A rule that has hosts and also cidrs or address\_groups (such as the vendor rules, which may carry request\_headers too) keeps a host-scoped deny: on a hostname not in its hosts, its paths fall through to later rules, so end the list with a header-only or address rule for "/" (no hosts) that denies everything else. address\_groups are names of existing project-scoped Cloud Armor address groups (purpose CLOUD\_ARMOR, created outside this module; needs Cloud Armor Enterprise): each is one subexpression whatever its size, so a vendor's long published list fits in one rule. An admitted request meets no later rule, including rate\_limits, so every rule states its own limit: rate\_limit (requests per interval per client address), or unthrottled = true. With a rule for "/" set rate\_limits = [] and express sign-in limits as an earlier, narrower rule. - connecting\_asns, connecting\_address\_groups: where the fronting proxy connects from, as autonomous system numbers (Cloudflare: 13335) or names of existing Cloud Armor address groups holding its ranges (Cloud Armor Enterprise). A connection from anywhere else is denied 403 right after the secret-header check. client\_ip\_rules require one of them: a request those rules admit is not checked against the allowlist of connecting addresses, so otherwise a caller that holds the secret header could skip the proxy and choose its own client address. secret\_header\_only = true accepts that instead. - adaptive\_protection: Layer 7 DDoS detection (alerts; automatic deployment needs Cloud Armor Enterprise). | ```object({ create = optional(bool, false) waf = optional(object({ enabled = optional(bool, true) preview = optional(bool, true) sensitivity = optional(number, 1) rules = optional(list(string), [ "sqli-v33-stable", "xss-v33-stable", "lfi-v33-stable", "rfi-v33-stable", "rce-v33-stable", "scannerdetection-v33-stable", "protocolattack-v33-stable", "sessionfixation-v33-stable", "cve-canary", ]) }), {}) rate_limits = optional(list(object({ name = string path_regex = string count = number interval_sec = number ban_duration_sec = optional(number, 0) })), [{ name = "sign-in" path_regex = "^/(?:login|(?:cloud/)?api/v1/auth/)" count = 60 interval_sec = 60 }]) source_ip_allowlist = optional(list(string), []) cloudflare = optional(object({ enabled = optional(bool, false) include_ipv6 = optional(bool, false) # https://www.cloudflare.com/ips/ as read on 2026-11-18. Cloudflare # announces changes; compare the list with that page before each apply. ipv4_cidrs = optional(list(string), [ "173.245.48.0/20", "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "141.101.64.0/18", "108.162.192.0/18", "190.93.240.0/20", "188.114.96.0/20", "197.234.240.0/22", "198.41.128.0/17", "162.158.0.0/15", "104.16.0.0/13", "104.24.0.0/14", "172.64.0.0/13", "131.0.72.0/22", ]) ipv6_cidrs = optional(list(string), [ "2400:cb00::/32", "2606:4700::/32", "2803:f800::/32", "2405:b500::/32", "2405:8100::/32", "2a06:98c0::/29", "2c0f:f248::/32", ]) }), {}) client_ip_header = optional(string) connecting_asns = optional(list(number), []) connecting_address_groups = optional(list(string), []) secret_header_only = optional(bool, false) client_ip_rules = optional(list(object({ name = string path_prefixes = list(string) hosts = optional(list(string), []) cidrs = optional(list(string), []) address_groups = optional(list(string), []) # Admit a request that carries one of these headers. Only for paths where # the fronting proxy itself enforces what the header attests (for example # Cloudflare Access sets cf-access-jwt-assertion): Cloud Armor checks the # header is present, it cannot verify it. request_headers = optional(list(string), []) rate_limit = optional(object({ count = number, interval_sec = number })) unthrottled = optional(bool, false) })), []) adaptive_protection = optional(bool, false) })``` | `{}` | no |
| ssl\_policy | Compute SSL policy for the load balancer's HTTPS listener (chart value gkeIngress.sslPolicy). MODERN with TLS 1.2 serves current browsers, the desktop app and CLIs; RESTRICTED narrows the cipher list further (TLS 1.2 minimum is required by it). | ```object({ create = optional(bool, true) profile = optional(string, "MODERN") min_tls_version = optional(string, "TLS_1_2") })``` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| chart\_values | The gkeIngress keys to merge into the agent-relay values. With securityPolicy, also set the backend-config annotation the chart names on the relay-webapp (and relayfile) Service. |
| client\_ip\_header | Header Cloud Armor reads the client address from (null: the connecting address). When set there is one more proxy in front of the load balancer: relay-control.auth.trustedProxies is one more than for the Google load balancer alone (2), so 3 (docs/gcp-install/3-EDGE-HARDENING.md). |
| rule\_counts | Rules the Cloud Armor policy needs, to compare with the project's quotas before applying: advanced counts rules with an expression (quota SECURITY\_POLICY\_CEVAL\_RULES, default 20 per project), total is every rule including the default (quota SECURITY\_POLICY\_RULES, default 100 per project). Zero without a policy. |
| security\_policy\_name | Chart value gkeIngress.securityPolicy. Null when security\_policy.create is false. |
| ssl\_policy\_name | Chart value gkeIngress.sslPolicy. Null when ssl\_policy.create is false. |
<!-- END_TF_DOCS -->
