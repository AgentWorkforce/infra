# The production DELIVERY_INBOX_BRIDGE variable of the relayhistory-cloud deploy workflow
# (relayhistory-cloud docs/delivery-inbox-bridge.md). The value is rendered in the established key order
# (version, mode, orgs, witnessTtlSeconds) so adopting the live value plans no change.
#
# Changing this variable deploys nothing: the Worker picks it up only at the next production deploy,
# which stays a separate, separately approved step.

locals {
  org_ids = [for o in var.orgs : o.id]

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
