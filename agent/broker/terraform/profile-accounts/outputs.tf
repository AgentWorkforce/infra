output "profiles" {
  description = "Local provisioning profile -> stable target account; requests use account ids."
  value       = local.profiles
}

output "source_policy" {
  description = "Additive exact-target AssumeRole grant on the existing broker role."
  value       = local.source_policy
}

output "trust_policies" {
  description = "Trust for each new read-only role."
  value = {
    pippen-tooling = module.tooling_read.trust_policy
    pippen-mgmt    = module.management_read.trust_policy
    aa-sbx         = module.automation_read.trust_policy
  }
}

output "ceilings" {
  description = "Read-only-role deny ceilings, in addition to AWS ReadOnlyAccess and request policy."
  value = {
    pippen-tooling = module.tooling_read.ceiling_by_sid
    pippen-mgmt    = module.management_read.ceiling_by_sid
    aa-sbx         = module.automation_read.ceiling_by_sid
  }
}
