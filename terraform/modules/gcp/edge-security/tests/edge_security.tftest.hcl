mock_provider "google" {}

variables {
  project_id = "proj"
  name       = "relay"
  # Runs that build long lists to test rule splitting lift the per-policy
  # limit; the limit itself has its own runs at the end.
  max_advanced_rules = 1000
  # Most runs pin 5 subexpressions per rule so that small lists exercise the
  # splitting into several rules; the module's default (10) has its own runs.
  max_subexpressions = 5
}

run "defaults_create_only_the_tls_policy" {
  command = apply

  assert {
    condition     = google_compute_ssl_policy.this[0].name == "relay-tls" && google_compute_ssl_policy.this[0].profile == "MODERN" && google_compute_ssl_policy.this[0].min_tls_version == "TLS_1_2"
    error_message = "The default SSL policy is MODERN with a TLS 1.2 minimum."
  }
  assert {
    condition     = length(google_compute_security_policy.this) == 0 && length(google_compute_security_policy_rule.default) == 0 && length(google_compute_security_policy_rule.waf) == 0
    error_message = "Cloud Armor is off by default."
  }
  assert {
    condition     = length(output.chart_values.gkeIngress) == 1 && output.chart_values.gkeIngress.sslPolicy == "relay-tls" && output.security_policy_name == null && output.client_ip_header == null
    error_message = "chart_values carries only the SSL policy by default."
  }
}

run "tls_1_0_is_refused" {
  command = plan
  variables {
    ssl_policy = { profile = "COMPATIBLE", min_tls_version = "TLS_1_0" }
  }
  expect_failures = [var.ssl_policy]
}

run "tls_1_3_needs_restricted" {
  command = plan
  variables {
    ssl_policy = { min_tls_version = "TLS_1_3" }
  }
  expect_failures = [var.ssl_policy]
}

run "waf_and_rate_limit_defaults" {
  command = apply
  variables {
    labels          = { team = "platform", managed-by = "someone-else" }
    security_policy = { create = true }
  }

  assert {
    condition     = google_compute_security_policy.this[0].name == "relay-edge" && google_compute_security_policy.this[0].type == "CLOUD_ARMOR"
    error_message = "The policy is the backend policy <name>-edge."
  }
  assert {
    condition     = google_compute_security_policy.this[0].labels == tomap({ team = "platform", managed-by = "terraform" })
    error_message = "Labels reach the policy and managed-by is reserved."
  }
  assert {
    condition     = google_compute_security_policy_rule.default[0].action == "allow" && google_compute_security_policy_rule.default[0].priority == 2147483647
    error_message = "Without an allowlist the default rule allows."
  }
  assert {
    condition     = length(google_compute_security_policy_rule.waf) == 2 && alltrue([for r in google_compute_security_policy_rule.waf : r.action == "deny(403)" && r.preview])
    error_message = "Nine OWASP rules in two deny rules, in preview by default."
  }
  assert {
    condition     = google_compute_security_policy_rule.waf["0"].match[0].expr[0].expression == "evaluatePreconfiguredWaf('sqli-v33-stable', {'sensitivity': 1}) || evaluatePreconfiguredWaf('xss-v33-stable', {'sensitivity': 1}) || evaluatePreconfiguredWaf('lfi-v33-stable', {'sensitivity': 1}) || evaluatePreconfiguredWaf('rfi-v33-stable', {'sensitivity': 1}) || evaluatePreconfiguredWaf('rce-v33-stable', {'sensitivity': 1})"
    error_message = "WAF expression: five preconfigured rules at sensitivity 1."
  }
  assert {
    condition     = strcontains(google_compute_security_policy_rule.waf["1"].match[0].expr[0].expression, "evaluatePreconfiguredWaf('cve-canary', {'sensitivity': 1})")
    error_message = "The default rules include cve-canary (Log4Shell)."
  }
  assert {
    condition     = keys(google_compute_security_policy_rule.rate_limit) == ["sign-in-0"] && google_compute_security_policy_rule.rate_limit["sign-in-0"].action == "throttle" && google_compute_security_policy_rule.rate_limit["sign-in-0"].match[0].expr[0].expression == "request.path.matches('^/(?:login|(?:cloud/)?api/v1/auth/)')"
    error_message = "One throttle rule on the sign-in paths."
  }
  assert {
    condition     = google_compute_security_policy_rule.rate_limit["sign-in-0"].rate_limit_options[0].enforce_on_key == "IP" && google_compute_security_policy_rule.rate_limit["sign-in-0"].rate_limit_options[0].exceed_action == "deny(429)" && google_compute_security_policy_rule.rate_limit["sign-in-0"].rate_limit_options[0].rate_limit_threshold[0].count == 60
    error_message = "Throttle per connecting address, 60 per minute, 429 beyond."
  }
  assert {
    condition     = length(google_compute_security_policy_rule.allowlist) == 0 && length(google_compute_security_policy_rule.origin_secret) == 0 && length(google_compute_security_policy_rule.client_ip) == 0
    error_message = "No allowlist, secret-header or client rules unless asked for."
  }
  assert {
    condition     = length(output.chart_values.gkeIngress) == 2 && output.chart_values.gkeIngress.sslPolicy == "relay-tls" && output.chart_values.gkeIngress.securityPolicy == "relay-edge"
    error_message = "chart_values names both policies."
  }
}

run "pure_source_ip_allowlist" {
  command = apply
  variables {
    security_policy = {
      create              = true
      waf                 = { enabled = false }
      rate_limits         = []
      source_ip_allowlist = ["198.51.100.0/24", "203.0.113.7/32"]
    }
  }

  assert {
    condition     = google_compute_security_policy_rule.default[0].action == "deny(403)"
    error_message = "An allowlist makes the default rule deny."
  }
  assert {
    condition     = length(google_compute_security_policy_rule.allowlist) == 1 && google_compute_security_policy_rule.allowlist["0"].action == "allow" && google_compute_security_policy_rule.allowlist["0"].match[0].config[0].src_ip_ranges == toset(["198.51.100.0/24", "203.0.113.7/32"]) || tolist(google_compute_security_policy_rule.allowlist["0"].match[0].config[0].src_ip_ranges) == tolist(["198.51.100.0/24", "203.0.113.7/32"])
    error_message = "The allowlist is one basic allow rule."
  }
  assert {
    condition     = length(google_compute_security_policy_rule.waf) + length(google_compute_security_policy_rule.rate_limit) == 0
    error_message = "WAF and rate limits can be switched off: a pure allowlist."
  }
}

run "cloudflare_origin_lockdown" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules = [{
        name          = "uploads"
        path_prefixes = ["/v1/delivery", "/v1/turns"]
        cidrs         = ["192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "192.0.2.128/25", "198.18.0.0/15"]
        unthrottled   = true
      }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }

  assert {
    condition     = google_compute_security_policy_rule.default[0].action == "deny(403)" && length(google_compute_security_policy_rule.allowlist) == 2 && length(flatten([for r in google_compute_security_policy_rule.allowlist : tolist(r.match[0].config[0].src_ip_ranges)])) == 15
    error_message = "Cloudflare's 15 IPv4 ranges in two basic allow rules, default deny."
  }
  assert {
    condition     = google_compute_security_policy.this[0].advanced_options_config[0].user_ip_request_headers == toset(["CF-Connecting-IP"]) && output.client_ip_header == "CF-Connecting-IP"
    error_message = "The client address comes from CF-Connecting-IP."
  }
  assert {
    condition     = google_compute_security_policy_rule.origin_secret[0].priority == 100 && google_compute_security_policy_rule.origin_secret[0].action == "deny(403)" && nonsensitive(google_compute_security_policy_rule.origin_secret[0].match[0].expr[0].expression) == "!has(request.headers['x-origin-auth']) || !(request.headers['x-origin-auth'] == '0123456789abcdef0123456789abcdef')"
    error_message = "The secret-header rule is the first rule and denies a missing or wrong value."
  }
  # Throttle admits conforming requests, so each throttle rule also requires a Cloudflare address.
  assert {
    condition     = length(google_compute_security_policy_rule.rate_limit) == 4 && alltrue([for r in google_compute_security_policy_rule.rate_limit : strcontains(r.match[0].expr[0].expression, "&& (inIpRange(origin.ip, '") && r.rate_limit_options[0].enforce_on_key == "USER_IP"])
    error_message = "Rate limits stay inside the allowlist and count per client address."
  }
  assert {
    condition     = google_compute_security_policy_rule.rate_limit["sign-in-0"].match[0].expr[0].expression == "request.path.matches('^/(?:login|(?:cloud/)?api/v1/auth/)') && (inIpRange(origin.ip, '173.245.48.0/20') || inIpRange(origin.ip, '103.21.244.0/22') || inIpRange(origin.ip, '103.22.200.0/22') || inIpRange(origin.ip, '103.31.4.0/22'))"
    error_message = "Five subexpressions at most: the path and four ranges."
  }
  assert {
    condition     = keys(google_compute_security_policy_rule.client_ip) == ["uploads-allow-0", "uploads-allow-1", "uploads-deny"]
    error_message = "Five client ranges: two allow rules and the path deny."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["uploads-allow-1"].match[0].expr[0].expression == "request.path.matches('^(?:/v1/delivery|/v1/turns)(?:/|$)') && (inIpRange(origin.user_ip, '198.18.0.0/15'))" && google_compute_security_policy_rule.client_ip["uploads-deny"].action == "deny(403)" && google_compute_security_policy_rule.client_ip["uploads-deny"].match[0].expr[0].expression == "request.path.matches('^(?:/v1/delivery|/v1/turns)(?:/|$)')"
    error_message = "Client rules match the path and origin.user_ip, then deny the path."
  }
  # Order: secret header, WAF, client rules, rate limits, allowlist, default.
  assert {
    condition     = max([for r in google_compute_security_policy_rule.waf : r.priority]...) < min([for r in google_compute_security_policy_rule.client_ip : r.priority]...) && max([for r in google_compute_security_policy_rule.client_ip : r.priority]...) < min([for r in google_compute_security_policy_rule.rate_limit : r.priority]...) && max([for r in google_compute_security_policy_rule.rate_limit : r.priority]...) < min([for r in google_compute_security_policy_rule.allowlist : r.priority]...)
    error_message = "Rule priorities keep deny rules ahead of every allow."
  }
}

run "client_rules_need_the_secret_header" {
  command = plan
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules    = [{ name = "uploads", path_prefixes = ["/v1/delivery"], cidrs = ["192.0.2.0/24"] }]
    }
  }
  expect_failures = [google_compute_security_policy.this]
}

run "client_header_needs_a_locked_edge" {
  command = plan
  variables {
    security_policy = { create = true, client_ip_header = "True-Client-IP" }
  }
  expect_failures = [google_compute_security_policy.this]
}

run "open_ranges_are_refused" {
  command = plan
  variables {
    security_policy = { create = true, source_ip_allowlist = ["0.0.0.0/0"] }
  }
  expect_failures = [var.security_policy]
}

run "weak_secret_is_refused" {
  command = plan
  variables {
    security_policy      = { create = true }
    origin_secret_header = { name = "x-origin-auth", values = ["short"] }
  }
  expect_failures = [var.origin_secret_header]
}

# Rotation without an outage: the current and the next value are both accepted.
run "secret_rotation_accepts_two_values" {
  command = apply
  variables {
    security_policy      = { create = true }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210"] }
  }

  assert {
    condition     = nonsensitive(google_compute_security_policy_rule.origin_secret[0].match[0].expr[0].expression) == "!has(request.headers['x-origin-auth']) || !(request.headers['x-origin-auth'] == '0123456789abcdef0123456789abcdef' || request.headers['x-origin-auth'] == 'fedcba9876543210fedcba9876543210')"
    error_message = "A request carrying either value passes; anything else is denied."
  }
}

run "four_secret_values_are_refused" {
  command = plan
  variables {
    security_policy      = { create = true }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcde1", "0123456789abcdef0123456789abcde2", "0123456789abcdef0123456789abcde3", "0123456789abcdef0123456789abcde4"] }
  }
  expect_failures = [var.origin_secret_header]
}

# The documented shape behind a proxy: vendor ranges reach only the upload and
# MCP paths, the organisation's own ranges reach everything, nobody else
# reaches anything.
run "vendor_paths_and_a_closed_remainder" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      rate_limits        = []
      secret_header_only = true
      client_ip_rules = [
        {
          name          = "vendors"
          hosts         = ["history.relay.example.com"]
          path_prefixes = ["/v1/delivery", "/v1/turns", "/v1/auth/token/refresh"]
          cidrs         = ["192.0.2.0/24", "198.51.100.0/24"]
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
          path_prefixes = ["/"]
          cidrs         = ["203.0.113.0/24", "192.0.2.128/25", "198.18.0.0/15", "198.51.100.128/25", "203.0.113.128/25"]
          unthrottled   = true
        },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }

  assert {
    condition     = keys(google_compute_security_policy_rule.client_ip) == ["sign-in-allow-0", "sign-in-deny", "staff-allow-0", "staff-allow-1", "staff-deny", "vendors-allow-0", "vendors-deny"]
    error_message = "Every rule admits its clients (four ranges per rule, three with hosts) and then denies its paths."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-allow-0"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:history\\\\.relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^(?:/v1/delivery|/v1/turns|/v1/auth/token/refresh)(?:/|$)') && (inIpRange(origin.user_ip, '192.0.2.0/24') || inIpRange(origin.user_ip, '198.51.100.0/24'))"
    error_message = "Host, path and the client ranges, within five subexpressions."
  }
  # A short vendor list ahead of a staff-only "/" rule: the vendor is admitted
  # by its own rule, which ends evaluation, so the later staff rule cannot
  # deny it.
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-allow-0"].action == "throttle" && google_compute_security_policy_rule.client_ip["vendors-allow-0"].priority < google_compute_security_policy_rule.client_ip["vendors-deny"].priority && google_compute_security_policy_rule.client_ip["vendors-deny"].priority < google_compute_security_policy_rule.client_ip["sign-in-allow-0"].priority && google_compute_security_policy_rule.client_ip["sign-in-deny"].priority < google_compute_security_policy_rule.client_ip["staff-allow-0"].priority
    error_message = "Rules apply in list order: the first rule that matches the path decides."
  }
  # A rule's own limit applies whatever the length of its list.
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-allow-0"].rate_limit_options[0].rate_limit_threshold[0].count == 600 && google_compute_security_policy_rule.client_ip["sign-in-allow-0"].action == "throttle" && google_compute_security_policy_rule.client_ip["sign-in-allow-0"].rate_limit_options[0].rate_limit_threshold[0].count == 60 && google_compute_security_policy_rule.client_ip["sign-in-allow-0"].rate_limit_options[0].enforce_on_key == "USER_IP" && google_compute_security_policy_rule.client_ip["sign-in-allow-0"].rate_limit_options[0].exceed_action == "deny(429)"
    error_message = "A one-range rule with a rate_limit throttles per client address."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-allow-0"].action == "allow" && length(google_compute_security_policy_rule.client_ip["staff-allow-0"].rate_limit_options) == 0 && google_compute_security_policy_rule.client_ip["staff-deny"].action == "deny(403)" && google_compute_security_policy_rule.client_ip["staff-deny"].match[0].expr[0].expression == "request.path.matches('^/')"
    error_message = "An unthrottled rule admits with allow; the closing rule denies every remaining path."
  }
  assert {
    condition     = alltrue([for r in google_compute_security_policy_rule.client_ip : r.priority > google_compute_security_policy_rule.origin_secret[0].priority]) && length(google_compute_security_policy_rule.rate_limit) == 0
    error_message = "The secret-header rule runs before any client rule."
  }
}

# Admitted requests skip rate_limits, so a rule must say how it is limited.
run "client_rule_must_choose_a_limit" {
  command = plan
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules    = [{ name = "uploads", path_prefixes = ["/v1/delivery"], cidrs = ["192.0.2.0/24"] }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}

# A rule for every path decides every request, so path rate_limits would be dead.
run "catch_all_client_rule_refuses_dead_rate_limits" {
  command = plan
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules    = [{ name = "staff", path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}

# A regex escape in path_regex survives the expression's string literal.
run "rate_limit_regex_with_an_escape" {
  command = apply
  variables {
    security_policy = {
      create      = true
      waf         = { enabled = false }
      rate_limits = [{ name = "v1", path_regex = "^/v1\\.0/", count = 10, interval_sec = 60 }]
    }
  }

  assert {
    condition     = google_compute_security_policy_rule.rate_limit["v1-0"].match[0].expr[0].expression == "request.path.matches('^/v1\\\\.0/')"
    error_message = "The backslash is doubled inside the quoted expression string."
  }
}

# The policy reports what it costs against the project's rule quotas, and a
# higher max_subexpressions packs a long client list into fewer rules.
run "rule_counts_and_wider_expressions" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      rate_limits        = []
      secret_header_only = true
      client_ip_rules = [{
        name          = "vendors"
        hosts         = ["history.relay.example.com"]
        path_prefixes = ["/v1/delivery"]
        cidrs         = [for i in range(24) : "198.51.${i}.0/24"]
        unthrottled   = true
      }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }

  # 24 ranges at 3 per rule = 8 admitting rules + 1 deny; + secret header + 2 WAF = 12 advanced; + 2 allowlist + default = 15.
  assert {
    condition     = length(google_compute_security_policy_rule.client_ip) == 9 && output.rule_counts.advanced == 12 && output.rule_counts.total == 15
    error_message = "rule_counts must equal the rules created."
  }
  assert {
    condition     = output.rule_counts.total == length(google_compute_security_policy_rule.client_ip) + length(google_compute_security_policy_rule.waf) + length(google_compute_security_policy_rule.origin_secret) + length(google_compute_security_policy_rule.rate_limit) + length(google_compute_security_policy_rule.allowlist) + length(google_compute_security_policy_rule.default)
    error_message = "total counts every rule resource."
  }
}

run "ten_subexpressions_need_a_third_of_the_rules" {
  command = apply
  variables {
    max_subexpressions = 10
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      rate_limits        = []
      secret_header_only = true
      client_ip_rules = [{
        name          = "vendors"
        hosts         = ["history.relay.example.com"]
        path_prefixes = ["/v1/delivery"]
        cidrs         = [for i in range(24) : "198.51.${i}.0/24"]
        unthrottled   = true
      }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }

  # 8 ranges per rule (10 - host - path): 3 admitting rules + 1 deny.
  assert {
    condition     = length(google_compute_security_policy_rule.client_ip) == 4 && output.rule_counts.advanced == 7 && length(regexall("inIpRange", google_compute_security_policy_rule.client_ip["vendors-allow-0"].match[0].expr[0].expression)) == 8
    error_message = "With 10 subexpressions a host-scoped rule carries 8 ranges."
  }
}

run "policy_off_reports_zero_rules" {
  command = apply
  assert {
    condition     = output.rule_counts.advanced == 0 && output.rule_counts.total == 0
    error_message = "No policy, no rules."
  }
}

# A capture group in a user regex is refused at plan: Cloud Armor rejects it at apply.
run "capture_group_in_path_regex_refused" {
  command = plan
  variables {
    security_policy = { create = true, rate_limits = [{ name = "auth", path_regex = "^/(login|setup)", count = 10, interval_sec = 60 }] }
  }
  expect_failures = [var.security_policy]
}

run "non_capturing_and_escaped_parentheses_accepted" {
  command = apply
  variables {
    security_policy = { create = true, waf = { enabled = false }, rate_limits = [{ name = "auth", path_regex = "^/(?:login|setup)\\(x\\)", count = 10, interval_sec = 60 }] }
  }
  assert {
    condition     = length(google_compute_security_policy_rule.rate_limit) == 1
    error_message = "(?:...) groups and escaped parentheses are allowed."
  }
}

# No expression the module builds contains a capture group.
run "generated_expressions_have_no_capture_groups" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules = [
        { name = "vendors", hosts = ["history.relay.example.com", "api.relay.example.com"], path_prefixes = ["/v1/delivery", "/.well-known"], cidrs = ["192.0.2.0/24"], unthrottled = true },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition = alltrue([for e in concat(
      [for r in google_compute_security_policy_rule.client_ip : r.match[0].expr[0].expression],
      [for r in google_compute_security_policy_rule.rate_limit : r.match[0].expr[0].expression],
    ) : length(regexall("matches\\('[^']*\\((?:[^?]|$)", e)) == 0])
    error_message = "Every group inside a matches() pattern must be non-capturing."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-deny"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:history\\\\.relay\\\\.example\\\\.com|api\\\\.relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^(?:/v1/delivery|/\\\\.well-known)(?:/|$)')"
    error_message = "Host and path patterns in the form the API accepted."
  }
}

# The default: 10 subexpressions. Cloudflare's 15 ranges need two throttle rules, not four.
run "default_is_ten_subexpressions" {
  command = apply
  variables {
    max_subexpressions   = 10
    security_policy      = { create = true, cloudflare = { enabled = true } }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = length(google_compute_security_policy_rule.rate_limit) == 2 && length(regexall("inIpRange", google_compute_security_policy_rule.rate_limit["sign-in-0"].match[0].expr[0].expression)) == 9 && output.rule_counts.advanced == 5
    error_message = "Path plus nine ranges per throttle rule."
  }
}

# A list longer than the old cap (294 ranges, 99 rules per list): 300 ranges
# at three per rule is 100 admitting rules. Its rules must stay in one band,
# in order, ahead of the next client rule.
run "long_list_keeps_its_band_and_order" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      rate_limits        = []
      secret_header_only = true
      client_ip_rules = [
        {
          name          = "vendors"
          hosts         = ["history.relay.example.com"]
          path_prefixes = ["/v1/delivery"]
          cidrs         = [for i in range(300) : "10.${floor(i / 256)}.${i % 256}.0/24"]
          unthrottled   = true
        },
        {
          name          = "staff"
          path_prefixes = ["/"]
          cidrs         = ["203.0.113.0/24"]
          unthrottled   = true
        },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }

  assert {
    condition     = length([for k, r in google_compute_security_policy_rule.client_ip : k if startswith(k, "vendors-allow-")]) == 100
    error_message = "300 ranges at three per rule are 100 admitting rules."
  }
  assert {
    condition     = length(distinct([for r in google_compute_security_policy_rule.client_ip : r.priority])) == length(google_compute_security_policy_rule.client_ip)
    error_message = "No two client rules share a priority."
  }
  assert {
    condition     = max([for k, r in google_compute_security_policy_rule.client_ip : r.priority if startswith(k, "vendors-allow-")]...) < google_compute_security_policy_rule.client_ip["vendors-deny"].priority && google_compute_security_policy_rule.client_ip["vendors-deny"].priority < google_compute_security_policy_rule.client_ip["staff-allow-0"].priority && google_compute_security_policy_rule.client_ip["staff-allow-0"].priority < google_compute_security_policy_rule.client_ip["staff-deny"].priority
    error_message = "Every admitting rule precedes its deny, and the deny precedes the next client rule."
  }
  assert {
    condition     = max([for r in google_compute_security_policy_rule.client_ip : r.priority]...) < min([for r in google_compute_security_policy_rule.allowlist : r.priority]...) && output.rule_counts.advanced == 106
    error_message = "Client rules stay ahead of the allowlist, and the count is reported (100 + 2 denies + 1 staff allow + secret header + 2 WAF)."
  }
}

# Patterns without a capture group that contain other parentheses are accepted.
run "flags_and_bracketed_parentheses_accepted" {
  command = apply
  variables {
    security_policy = {
      create = true
      waf    = { enabled = false }
      rate_limits = [
        { name = "flag", path_regex = "(?i)^/login", count = 10, interval_sec = 60 },
        { name = "class", path_regex = "^/file[(]old[)]$", count = 10, interval_sec = 60 },
        { name = "escaped", path_regex = "^/a\\(b\\)(?:c|d)", count = 10, interval_sec = 60 },
      ]
    }
  }
  assert {
    condition     = length(google_compute_security_policy_rule.rate_limit) == 3
    error_message = "Flags, parentheses in a character class and escaped parentheses are not capture groups."
  }
}

run "named_capture_group_refused" {
  command = plan
  variables {
    security_policy = { create = true, rate_limits = [{ name = "named", path_regex = "^/(?P<v>v1|v2)/", count = 10, interval_sec = 60 }] }
  }
  expect_failures = [var.security_policy]
}

run "capture_group_after_a_class_refused" {
  command = plan
  variables {
    security_policy = { create = true, rate_limits = [{ name = "mixed", path_regex = "^/[(]x[)](a|b)", count = 10, interval_sec = 60 }] }
  }
  expect_failures = [var.security_policy]
}

# One policy holds 20 rules with an expression, and Google does not raise it.
# A plan that needs more is refused before anything is created.
run "more_than_twenty_advanced_rules_refused_at_plan" {
  command = plan
  variables {
    max_subexpressions = 10
    max_advanced_rules = 20
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      rate_limits        = []
      secret_header_only = true
      client_ip_rules = [{
        name          = "vendors"
        hosts         = ["history.relay.example.com"]
        path_prefixes = ["/v1/delivery"]
        cidrs         = [for i in range(293) : "10.${floor(i / 256)}.${i % 256}.0/24"]
        unthrottled   = true
      }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}

# The shape the live proof applied cleanly: exactly 20.
run "twenty_advanced_rules_fit" {
  command = apply
  variables {
    max_subexpressions = 10
    max_advanced_rules = 20
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      rate_limits        = []
      secret_header_only = true
      client_ip_rules = [
        { name = "vendors", hosts = ["history.relay.example.com"], path_prefixes = ["/v1/delivery"], cidrs = [for i in range(96) : "10.0.${i}.0/24"], unthrottled = true },
        { name = "sign-in", path_prefixes = ["/login"], cidrs = ["203.0.113.0/24"], rate_limit = { count = 60, interval_sec = 60 } },
        { name = "staff", path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  # 96 ranges at 8 = 12 admitting rules + deny; sign-in 2; staff 2; secret header; 2 WAF.
  assert {
    condition     = output.rule_counts.advanced == 20 && output.rule_counts.total == 23
    error_message = "96 host-scoped vendor ranges with sign-in and staff rules need exactly 20 advanced rules."
  }
}

# A prefix stops at a path segment, and a trailing slash in the input does not double it.
run "path_prefix_ends_at_a_segment" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules    = [{ name = "mcp", path_prefixes = ["/mcp", "/cloud/mcp/"], cidrs = ["192.0.2.0/24"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["mcp-deny"].match[0].expr[0].expression == "request.path.matches('^(?:/mcp|/cloud/mcp)(?:/|$)')"
    error_message = "/mcp must match /mcp and /mcp/x but not /mcpfoo."
  }
  # The same pattern, checked against sample paths.
  assert {
    condition     = google_compute_security_policy_rule.client_ip["mcp-deny"].action == "deny(403)" && length(regexall("^(?:/mcp|/cloud/mcp)(?:/|$)", "/mcpfoo")) == 0 && length(regexall("^(?:/mcp|/cloud/mcp)(?:/|$)", "/mcp/tools")) == 1 && length(regexall("^(?:/mcp|/cloud/mcp)(?:/|$)", "/mcp")) == 1
    error_message = "The pattern has the segment boundary."
  }
}

# connecting_asns: a connection from outside the proxy's network is denied
# before any rule can admit it, so the secret header alone is not enough.
run "connecting_asns_deny_other_networks_first" {
  command = apply
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335, 209242]
      rate_limits     = []
      client_ip_rules = [{ name = "staff", path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.connecting[0].action == "deny(403)" && google_compute_security_policy_rule.connecting[0].match[0].expr[0].expression == "origin.asn != 13335 && origin.asn != 209242"
    error_message = "Deny when the connection comes from none of the listed networks."
  }
  assert {
    condition     = google_compute_security_policy_rule.origin_secret[0].priority < google_compute_security_policy_rule.connecting[0].priority && google_compute_security_policy_rule.connecting[0].priority < min([for r in google_compute_security_policy_rule.client_ip : r.priority]...) && google_compute_security_policy_rule.connecting[0].priority < min([for r in google_compute_security_policy_rule.waf : r.priority]...)
    error_message = "The network check runs before the WAF and before every rule that admits."
  }
  assert {
    condition     = output.rule_counts.advanced == 6
    error_message = "Secret header, network check, two WAF rules, staff allow and deny."
  }
}

run "no_connecting_asn_rule_by_default" {
  command = apply
  variables {
    security_policy = { create = true, cloudflare = { enabled = true } }
  }
  assert {
    condition     = length(google_compute_security_policy_rule.connecting) == 0
    error_message = "connecting_asns is opt-in."
  }
}

# client_ip_rules admit before the connecting-address allowlist, so the plan is
# refused until connections from outside the proxy are denied first, or the
# operator accepts the secret header as the only guard.
run "client_rule_needs_a_connecting_check" {
  command = plan
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      client_ip_rules = [{ name = "staff", path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true }]
      rate_limits     = []
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}

# The same guard with an address group of the proxy's ranges (Cloud Armor Enterprise).
run "connecting_address_group_denies_other_sources_first" {
  command = apply
  variables {
    security_policy = {
      create                    = true
      cloudflare                = { enabled = true }
      connecting_address_groups = ["relay-cloudflare"]
      rate_limits               = []
      client_ip_rules           = [{ name = "staff", path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.connecting[0].match[0].expr[0].expression == "!evaluateAddressGroup('relay-cloudflare', origin.ip)" && google_compute_security_policy_rule.connecting[0].action == "deny(403)" && google_compute_security_policy_rule.connecting[0].priority < min([for r in google_compute_security_policy_rule.client_ip : r.priority]...)
    error_message = "A connection whose address is outside the proxy's address group is denied before any client rule."
  }
}

# Address groups (Cloud Armor Enterprise): a vendor's whole list is one
# subexpression, so the rule needs one admitting rule and its deny.
run "address_group_keeps_a_long_vendor_list_in_one_rule" {
  command = apply
  variables {
    max_subexpressions = 10
    max_advanced_rules = 20
    security_policy = {
      create                    = true
      cloudflare                = { enabled = true }
      connecting_address_groups = ["relay-cloudflare"]
      rate_limits               = []
      client_ip_rules = [
        {
          name           = "vendors"
          hosts          = ["history.relay.example.com"]
          path_prefixes  = ["/v1/delivery"]
          address_groups = ["relay-vendor-a", "relay-vendor-b"]
          cidrs          = ["203.0.113.0/24"]
          rate_limit     = { count = 600, interval_sec = 60 }
        },
        { name = "staff", path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }

  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-allow-0"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:history\\\\.relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^(?:/v1/delivery)(?:/|$)') && (evaluateAddressGroup('relay-vendor-a', origin.user_ip) || evaluateAddressGroup('relay-vendor-b', origin.user_ip) || inIpRange(origin.user_ip, '203.0.113.0/24'))"
    error_message = "Each address group is one subexpression, evaluated against the client address, ahead of the plain ranges."
  }
  assert {
    condition     = length([for k, r in google_compute_security_policy_rule.client_ip : k if startswith(k, "vendors-")]) == 2 && output.rule_counts.advanced == 8
    error_message = "One admitting rule and one deny for the vendors, whatever the groups hold: 8 advanced rules in all (secret header, connecting check, two WAF, vendors 2, staff 2)."
  }
}

run "address_group_only_rule_is_valid" {
  command = apply
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules    = [{ name = "vendors", path_prefixes = ["/v1/delivery"], address_groups = ["relay-vendor-a"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-allow-0"].match[0].expr[0].expression == "request.path.matches('^(?:/v1/delivery)(?:/|$)') && (evaluateAddressGroup('relay-vendor-a', origin.user_ip))"
    error_message = "A rule may list only address groups."
  }
}

run "rule_without_clients_refused" {
  command = plan
  variables {
    security_policy = { create = true, cloudflare = { enabled = true }, secret_header_only = true, client_ip_rules = [{ name = "vendors", path_prefixes = ["/v1/delivery"], unthrottled = true }] }
  }
  expect_failures = [var.security_policy]
}

run "address_group_path_instead_of_name_refused" {
  command = plan
  variables {
    security_policy = { create = true, cloudflare = { enabled = true }, secret_header_only = true, client_ip_rules = [{ name = "vendors", path_prefixes = ["/v1/delivery"], address_groups = ["projects/p/locations/global/addressGroups/relay-vendor-a"], unthrottled = true }] }
  }
  expect_failures = [var.security_policy]
}

# Staff gated by the fronting proxy's identity layer (Cloudflare Access): the
# rule admits requests carrying the header Access sets, and vendors keep their
# address allowlist on their own paths, decided first.
run "client_rule_admits_by_request_header" {
  command = apply
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335]
      rate_limits     = []
      client_ip_rules = [
        { name = "vendors", hosts = ["api.relay.example.com"], path_prefixes = ["/mcp"], cidrs = ["192.0.2.0/24"], rate_limit = { count = 600, interval_sec = 60 } },
        { name = "staff", path_prefixes = ["/"], request_headers = ["cf-access-jwt-assertion"], unthrottled = true },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-allow-0"].match[0].expr[0].expression == "request.path.matches('^/') && (has(request.headers['cf-access-jwt-assertion']))"
    error_message = "A header-only client rule admits on the header's presence."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-allow-0"].description == "staff: listed client headers on /" && google_compute_security_policy_rule.client_ip["vendors-allow-0"].description == "vendors: listed client addresses on api.relay.example.com, /mcp"
    error_message = "Descriptions name what the rule admits; address-only rules keep their description."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-allow-0"].priority < google_compute_security_policy_rule.client_ip["staff-allow-0"].priority && google_compute_security_policy_rule.client_ip["staff-deny"].action == "deny(403)"
    error_message = "Vendor paths are decided before the header rule, and everyone else is denied."
  }
  # Without hosts nothing changes: the deny matches the same paths as the allow.
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-deny"].match[0].expr[0].expression == "request.path.matches('^/')" && google_compute_security_policy_rule.client_ip["staff-deny"].description == "staff: any other client on /"
    error_message = "A header rule without hosts denies its paths, as before."
  }
}

# hosts on a header-only rule names where the proxy enforces the header. The
# allow matches host, path and header; the deny matches the path on every
# host, so a hostname missing from hosts is denied there instead of falling
# through to the Cloudflare allowlist (priority 30000), which would admit it
# with no header at all. Rules with cidrs keep a host-scoped deny.
run "header_rule_with_hosts_denies_its_paths_on_every_host" {
  command = apply
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335]
      rate_limits     = []
      client_ip_rules = [
        { name = "vendors", hosts = ["api.relay.example.com"], path_prefixes = ["/mcp"], cidrs = ["192.0.2.0/24"], request_headers = ["cf-access-jwt-assertion"], rate_limit = { count = 600, interval_sec = 60 } },
        { name = "sign-in", hosts = ["relay.example.com", "api.relay.example.com"], path_prefixes = ["/login", "/api/v1/auth"], request_headers = ["cf-access-jwt-assertion"], rate_limit = { count = 60, interval_sec = 60 } },
        { name = "staff", hosts = ["relay.example.com", "api.relay.example.com"], path_prefixes = ["/"], request_headers = ["cf-access-jwt-assertion"], unthrottled = true },
      ]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-allow-0"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:relay\\\\.example\\\\.com|api\\\\.relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^/') && (has(request.headers['cf-access-jwt-assertion']))"
    error_message = "The staff allow matches host, path and header."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-deny"].match[0].expr[0].expression == "request.path.matches('^/')" && !strcontains(google_compute_security_policy_rule.client_ip["staff-deny"].match[0].expr[0].expression, "host")
    error_message = "The staff deny has no host condition: an unlisted hostname is denied on every path."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["sign-in-allow-0"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:relay\\\\.example\\\\.com|api\\\\.relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^(?:/login|/api/v1/auth)(?:/|$)') && (has(request.headers['cf-access-jwt-assertion']))" && google_compute_security_policy_rule.client_ip["sign-in-deny"].match[0].expr[0].expression == "request.path.matches('^(?:/login|/api/v1/auth)(?:/|$)')"
    error_message = "The sign-in allow is host-scoped; its deny matches the sign-in paths on every host."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-deny"].action == "deny(403)" && google_compute_security_policy_rule.client_ip["staff-deny"].description == "staff: any other client on / (any host)" && google_compute_security_policy_rule.client_ip["staff-allow-0"].description == "staff: listed client headers on relay.example.com, api.relay.example.com, /"
    error_message = "The descriptions say the allow is host-scoped and the deny is not."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["vendors-deny"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:api\\\\.relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^(?:/mcp)(?:/|$)')" && google_compute_security_policy_rule.client_ip["vendors-deny"].description == "vendors: any other client on api.relay.example.com, /mcp"
    error_message = "A rule with cidrs keeps its host-scoped deny: its hosts route the path, and later rules decide it on other hosts."
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-deny"].priority < google_compute_security_policy_rule.allowlist["0"].priority
    error_message = "The staff deny is evaluated before the Cloudflare allowlist."
  }
}

# A header-only "/" rule with hosts now denies every path on every host, so
# path rate_limits after it would never apply.
run "header_rule_with_hosts_for_every_path_refuses_dead_rate_limits" {
  command = plan
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335]
      client_ip_rules = [{ name = "staff", hosts = ["relay.example.com"], path_prefixes = ["/"], request_headers = ["cf-access-jwt-assertion"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}

# A host-scoped "/" rule with cidrs still leaves other hosts to later rules,
# so rate_limits stay reachable and the plan is accepted, as before.
run "address_rule_with_hosts_for_every_path_keeps_rate_limits" {
  command = plan
  variables {
    security_policy = {
      create             = true
      cloudflare         = { enabled = true }
      secret_header_only = true
      client_ip_rules    = [{ name = "staff", hosts = ["relay.example.com"], path_prefixes = ["/"], cidrs = ["203.0.113.0/24"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = google_compute_security_policy_rule.client_ip["staff-deny"].match[0].expr[0].expression == "request.headers['host'].lower().matches('^(?:relay\\\\.example\\\\.com)(?::[0-9]+)?$') && request.path.matches('^/')"
    error_message = "An address rule with hosts keeps its host-scoped deny."
  }
}

run "client_rule_refuses_a_client_address_header" {
  command = plan
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335]
      rate_limits     = []
      client_ip_rules = [{ name = "staff", path_prefixes = ["/"], request_headers = ["cf-connecting-ip"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [var.security_policy]
}

# Cloud Armor refuses rule descriptions over 256 characters (seen live with
# two hosts and eleven vendor paths), so long host and path lists are cut.
run "long_client_rule_description_is_cut_to_the_api_limit" {
  command = apply
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335]
      rate_limits     = []
      client_ip_rules = [{
        name          = "vendors"
        hosts         = ["api-host-with-a-long-name.relay.example.com", "history-host-with-a-long-name.relay.example.com"]
        path_prefixes = ["/mcp", "/cloud/mcp", "/.well-known", "/cloud/.well-known", "/cloud/api/oauth", "/cloud/api/v1/mcp", "/v1/ingest", "/v1/events", "/v1/delivery", "/v1/auth/token/refresh", "/v1/sessions"]
        cidrs         = ["192.0.2.0/24"]
        unthrottled   = true
      }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = length(google_compute_security_policy_rule.client_ip["vendors-allow-0"].description) == 256 && endswith(google_compute_security_policy_rule.client_ip["vendors-allow-0"].description, "...") && length(google_compute_security_policy_rule.client_ip["vendors-deny"].description) <= 256
    error_message = "Client rule descriptions are cut to Cloud Armor's 256-character limit."
  }
  assert {
    condition     = strcontains(google_compute_security_policy_rule.client_ip["vendors-allow-0"].match[0].expr[0].expression, "cloud/api/v1/mcp") && strcontains(google_compute_security_policy_rule.client_ip["vendors-allow-0"].match[0].expr[0].expression, "v1/sessions")
    error_message = "Cutting the description never cuts the match expression."
  }
}

# An unthrottled header-only rule never reads origin.user_ip, so a proxy that
# reports no client address (no client_ip_header, not Cloudflare) is enough.
run "header_only_rule_needs_no_client_ip_header" {
  command = plan
  variables {
    security_policy = {
      create             = true
      secret_header_only = true
      rate_limits        = []
      client_ip_rules    = [{ name = "staff", path_prefixes = ["/"], request_headers = ["x-proxy-identity"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  assert {
    condition     = output.security_policy_name != null
    error_message = "A header-only, unthrottled client rule plans without a client address header."
  }
}

run "throttled_header_rule_still_needs_a_client_ip_header" {
  command = plan
  variables {
    security_policy = {
      create             = true
      secret_header_only = true
      rate_limits        = []
      client_ip_rules    = [{ name = "staff", path_prefixes = ["/"], request_headers = ["x-proxy-identity"], rate_limit = { count = 60, interval_sec = 60 } }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}

run "client_rule_refuses_x_real_ip" {
  command = plan
  variables {
    security_policy = { create = true, cloudflare = { enabled = true }, secret_header_only = true, client_ip_rules = [{ name = "staff", path_prefixes = ["/"], request_headers = ["x-real-ip"], unthrottled = true }] }
  }
  expect_failures = [var.security_policy]
}

run "client_rule_refuses_the_configured_client_ip_header" {
  command = plan
  variables {
    security_policy = { create = true, client_ip_header = "X-Client-Address", secret_header_only = true, client_ip_rules = [{ name = "staff", path_prefixes = ["/"], request_headers = ["x-client-address"], unthrottled = true }] }
  }
  expect_failures = [var.security_policy]
}

# The proxy adds the origin secret header to every request, so admitting on it
# would admit everyone.
run "client_rule_refuses_the_origin_secret_header" {
  command = plan
  variables {
    security_policy = {
      create          = true
      cloudflare      = { enabled = true }
      connecting_asns = [13335]
      rate_limits     = []
      client_ip_rules = [{ name = "staff", path_prefixes = ["/"], request_headers = ["x-origin-auth"], unthrottled = true }]
    }
    origin_secret_header = { name = "x-origin-auth", values = ["0123456789abcdef0123456789abcdef"] }
  }
  expect_failures = [google_compute_security_policy.this]
}
