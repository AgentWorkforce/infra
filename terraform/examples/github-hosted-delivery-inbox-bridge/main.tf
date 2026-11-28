# The production DELIVERY_INBOX_BRIDGE variable of the relayhistory-cloud deploy workflow
# (relayhistory-cloud docs/delivery-inbox-bridge.md). The value is rendered in the established key order
# (version, mode, orgs, witnessTtlSeconds) so adopting the live value plans no change.
#
# Changing this variable deploys nothing: the Worker picks it up only at the next production deploy,
# which stays a separate, separately approved step.

# The authoritative baseline: the live variable, read at plan time (not the private tfvars' own claim about it).
data "github_actions_environment_variables" "live" {
  count       = var.read_live_baseline ? 1 : 0
  name        = var.repository
  environment = var.environment
}

locals {
  org_ids = [for o in var.orgs : o.id]

  live_value = var.read_live_baseline ? one([for v in data.github_actions_environment_variables.live[0].variables : v.value if v.name == "DELIVERY_INBOX_BRIDGE"]) : var.test_live_value
  live_doc   = try(jsondecode(local.live_value == null ? "{\"version\":1,\"mode\":\"off\"}" : local.live_value), null)
  live_orgs  = try(local.live_doc.mode == "on" ? tolist(local.live_doc.orgs) : [], [])

  additions   = [for o in var.orgs : o if !contains(local.live_orgs, o.id)]
  removals    = [for id in local.live_orgs : id if !contains(local.org_ids, id)]
  removal_ids = [for r in var.approved_removals : r.id]

  value = format(
    "{\"version\":1,\"mode\":%s%s%s}",
    jsonencode(var.mode),
    var.mode == "on" ? format(",\"orgs\":%s", jsonencode(local.org_ids)) : "",
    var.mode == "on" && var.witness_ttl_seconds != null ? format(",\"witnessTtlSeconds\":%d", var.witness_ttl_seconds) : "",
  )
}

resource "github_actions_environment_variable" "delivery_inbox_bridge" {
  repository    = var.repository
  environment   = var.environment
  variable_name = "DELIVERY_INBOX_BRIDGE"
  # Sensitive (from var.orgs, and explicitly) so plan output and CI logs never show org ids; review with the
  # summary output instead.
  value = sensitive(local.value)

  lifecycle {
    precondition {
      condition     = var.mode == "off" ? length(var.orgs) == 0 && var.witness_ttl_seconds == null : length(var.orgs) > 0
      error_message = "An \"on\" list needs at least one org; an \"off\" list takes no orgs and no witness lifetime (the parser rejects extra keys)."
    }
    precondition {
      condition     = local.live_doc != null
      error_message = "The live DELIVERY_INBOX_BRIDGE value is not valid JSON, so membership cannot be checked against it."
    }
    precondition {
      condition     = alltrue([for o in local.additions : o.basis == "wave" && trimspace(o.evidence == null ? "" : o.evidence) != ""])
      error_message = "An org that is not in the live list is an addition: it must be basis = \"wave\" with evidence."
    }
    precondition {
      condition     = alltrue([for o in var.orgs : o.basis != "baseline" || contains(local.live_orgs, o.id)])
      error_message = "An org labeled baseline must be in the live list."
    }
    precondition {
      condition     = alltrue([for id in local.removals : contains(local.removal_ids, id)])
      error_message = "A live org is missing from orgs without an approved removal: list it in approved_removals with evidence, or keep it."
    }
    precondition {
      condition     = alltrue([for id in local.removal_ids : contains(local.removals, id)])
      error_message = "An approved removal names an org that is not being removed (not live, or still in orgs)."
    }
    precondition {
      condition     = length(local.value) <= 4096
      error_message = "The deploy refuses a bridge input over 4096 bytes."
    }
  }
}

import {
  for_each = var.import_existing ? toset(["existing"]) : toset([])
  to       = github_actions_environment_variable.delivery_inbox_bridge
  id       = "${var.repository}:${var.environment}:DELIVERY_INBOX_BRIDGE"
}
