mock_provider "aws" {
  alias = "broker"
}
mock_provider "aws" {
  alias = "tooling"
}
mock_provider "aws" {
  alias = "management"
}

variables {
  profile_inventory_path = "../../aws-profiles.example.json"
  allowlist_path         = "tests/fixtures/allowlist.json"
  broker_profile         = "broker"
  tooling_profile        = "tooling"
  management_profile     = "management"
  sessions_profile       = "jobs"
}

run "all_configured_profiles_are_inventoried_and_native_targets_are_exact" {
  command = plan
  assert {
    condition     = output.profiles == { broker = "100000000001", tooling = "100000000002", management = "100000000003", jobs = "100000000004", production = "100000000005", lease = "100000000006" }
    error_message = "Pin every configured profile to its account; no ambient profile can change a target."
  }
  assert {
    condition = output.source_policy.Statement == [{
      Sid    = "VendConfiguredProfileSessions", Effect = "Allow",
      Action = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"],
      Resource = [
        "arn:aws:iam::100000000002:role/agent-broker-profile-read",
        "arn:aws:iam::100000000003:role/agent-broker-profile-read",
        "arn:aws:iam::100000000004:role/agent-broker-sessions-read",
      ]
    }]
    error_message = "Only the two missing native targets and the existing sessions-read target; no wildcard or administrator role."
  }
  assert {
    condition     = length(output.source_policy.Statement) == 1 && length(output.source_policy.Statement[0].Resource) == 3 && !contains(keys(jsondecode(file(var.allowlist_path)).accounts), "100000000006")
    error_message = "the separate additive source policy has exactly three targets and no direct Pippen lease target"
  }
}

run "new_roles_trust_only_the_broker_and_require_traceable_sessions" {
  command = plan
  assert {
    condition     = length(output.trust_policies) == 2 && !contains(keys(output.trust_policies), "lease")
    error_message = "Only tooling and management create persistent targets; the Pippen lease account has none."
  }
  assert {
    condition     = alltrue(flatten([for p in values(output.trust_policies) : [for s in p.Statement : s.Principal.AWS == "arn:aws:iam::100000000001:role/agent-cred-broker"]]))
    error_message = "No SSO identity, human, account root or arbitrary agent may assume a target directly."
  }
  assert {
    condition     = alltrue([for p in values(output.trust_policies) : p.Statement[0].Condition.Null == { "aws:RequestTag/agent-run" = "false", "aws:RequestTag/agent-ns" = "false", "aws:RequestTag/agent" = "false", "sts:SourceIdentity" = "false" } && p.Statement[0].Condition.StringLike["aws:RequestTag/broker-request-id"] == "cb-*"])
    error_message = "Every target requires source identity and request/run/namespace/agent tags."
  }
  assert {
    condition     = alltrue([for p in values(output.trust_policies) : p.Statement[1].Condition["ForAllValues:StringEquals"]["aws:TagKeys"] == ["broker-request-id", "agent-run", "agent-ns", "agent"]])
    error_message = "No additional session tag keys."
  }
}

run "new_roles_cannot_change_identity_audit_or_escape_regions" {
  command = plan
  assert {
    condition     = alltrue([for p in values(output.ceilings) : length(setintersection(toset(p.DenyIdentityAccountAndAuditControl.Action), toset(["iam:*", "sts:*", "organizations:*", "cloudtrail:*", "kms:PutKeyPolicy", "kms:CreateGrant"]))) == 6])
    error_message = "No IAM/STS/org/audit/key-policy control."
  }
  assert {
    condition     = alltrue([for p in values(output.ceilings) : p.DenySessionsWithoutBrokerTags.Condition.Null["aws:PrincipalTag/broker-request-id"] == "true" && toset(p.DenyOutsideAllowedRegions.Condition.StringNotEquals["aws:RequestedRegion"]) == toset(["us-east-1", "us-west-2"])])
    error_message = "Every session is tagged and region bounded."
  }
  assert {
    condition     = length(regexall("base_policy_arn = \"arn:aws:iam::aws:policy/ReadOnlyAccess\"", file("${path.module}/main.tf"))) == 2 && !strcontains(file("${path.module}/main.tf"), "policy/AdministratorAccess")
    error_message = "Both native role bases are ReadOnlyAccess; no administrator attachment."
  }
}
