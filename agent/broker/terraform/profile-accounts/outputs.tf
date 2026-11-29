output "profiles" {
  description = "Operator-supplied profile inventory; this output does not imply native issuance for lease accounts."
  value       = local.profiles
}

output "source_policy" {
  description = "Additive exact-target AssumeRole grant on the existing broker role."
  value       = local.source_policy
}

output "trust_policies" {
  description = "Trust for each new read-only role."
  value = {
    (var.tooling_profile)    = module.tooling_read.trust_policy
    (var.management_profile) = module.management_read.trust_policy
  }
}

output "ceilings" {
  description = "Read-only-role deny ceilings, in addition to AWS ReadOnlyAccess and request policy."
  value = {
    (var.tooling_profile)    = module.tooling_read.ceiling_by_sid
    (var.management_profile) = module.management_read.ceiling_by_sid
  }
}
