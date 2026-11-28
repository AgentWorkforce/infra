output "summary" {
  description = "Non-identifying summary for plan review: mode, org counts by basis and the value's sha256 (compare with the live value's digest). Org ids are never output."
  value = {
    mode           = var.mode
    org_count      = length(var.orgs)
    baseline_count = length([for o in var.orgs : o if o.basis == "baseline"])
    wave_count     = length([for o in var.orgs : o if o.basis == "wave"])
    value_sha256   = sha256(local.value)
  }
}
