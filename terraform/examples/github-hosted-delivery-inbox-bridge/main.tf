# The production DELIVERY_INBOX_BRIDGE variable of the relayhistory-cloud deploy workflow
# (relayhistory-cloud docs/delivery-inbox-bridge.md). The value is rendered in the established key order
# (version, mode, orgs, witnessTtlSeconds) so adopting the live value plans no change.
#
# Changing this variable deploys nothing: the Worker picks it up only at the next production deploy,
# which stays a separate, separately approved step.

locals {
  org_ids = [for o in var.orgs : o.id]

  # The authoritative baseline (var.live_baseline_value, from protected CI), parsed strictly. Only a supported bridge
  # document is accepted: {"version":1,"mode":"off"} with exactly those two keys, or {"version":1,"mode":"on",
  # "orgs":[non-empty list of segment strings],"witnessTtlSeconds"?:whole number of 14-30 days}.
  live_doc       = try(jsondecode(var.live_baseline_value), null)
  live_keys      = try(keys(local.live_doc), [])
  live_version_1 = try(jsonencode(local.live_doc.version) == "1", false)
  live_off       = local.live_version_1 && try(jsonencode(local.live_doc.mode) == "\"off\"", false) && length(local.live_keys) == 2
  live_on = (
    local.live_version_1
    && try(jsonencode(local.live_doc.mode) == "\"on\"", false)
    && length(setsubtract(local.live_keys, ["version", "mode", "orgs", "witnessTtlSeconds"])) == 0
    # orgs must be a JSON array: Terraform iterates an object's values like a list's, so {"slot":"x"} would otherwise pass.
    && try(startswith(jsonencode(local.live_doc.orgs), "["), false)
    && try(length(local.live_doc.orgs) > 0 && alltrue([for x in local.live_doc.orgs : startswith(jsonencode(x), "\"") && can(regex("^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$", x))]), false)
    && (!contains(local.live_keys, "witnessTtlSeconds") || try(can(regex("^[0-9]+$", jsonencode(local.live_doc.witnessTtlSeconds))) && local.live_doc.witnessTtlSeconds >= 1209600 && local.live_doc.witnessTtlSeconds <= 2592000, false))
  )
  live_valid = local.live_off || local.live_on
  live_orgs  = local.live_on ? [for x in local.live_doc.orgs : tostring(x)] : []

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
      condition     = local.live_valid
      error_message = "The live baseline is not a supported bridge document (version 1; off with exactly two keys, or on with a non-empty list of segment-string orgs and an optional 14-30 day witnessTtlSeconds), so membership cannot be checked against it."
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
