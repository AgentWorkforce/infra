output "summary" {
  description = "Non-identifying summary for plan review: mode, org counts by basis, additions and removals against the live list, and the value's sha256 (compare with the live value's digest). Org ids are never output."
  # Counts and a digest only; the org ids themselves stay sensitive.
  value = {
    mode           = var.mode
    org_count      = nonsensitive(length(var.orgs))
    baseline_count = nonsensitive(length([for o in var.orgs : o if o.basis == "baseline"]))
    wave_count     = nonsensitive(length([for o in var.orgs : o if o.basis == "wave"]))
    addition_count = nonsensitive(length(local.additions))
    removal_count  = nonsensitive(length(local.removals))
    value_sha256   = nonsensitive(sha256(local.value))
  }
}
