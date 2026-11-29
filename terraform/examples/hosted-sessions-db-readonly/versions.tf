terraform {
  # write-only arguments (password_wo) need Terraform 1.11+ / OpenTofu 1.11+.
  required_version = ">= 1.11"

  required_providers {
    postgresql = {
      source  = "cyrilgdn/postgresql"
      version = ">= 1.26, < 2.0" # password_wo / password_wo_version arrived in 1.26.0
    }
  }

  backend "s3" {}
}

# Connection comes from the standard libpq environment (PGHOST, PGPORT, PGUSER, PGPASSWORD, PGSSLMODE) set by the
# applying CI job from its own secret store. Nothing about the hosted database is committed here.
provider "postgresql" {
  superuser = false # Supabase's postgres role is not a superuser
}
