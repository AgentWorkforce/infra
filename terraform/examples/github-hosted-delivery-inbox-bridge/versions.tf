terraform {
  # Import blocks with for_each.
  required_version = ">= 1.7"

  # Backend settings come from the private CI configuration (state bucket, key, lock, KMS).
  backend "s3" {}

  required_providers {
    github = {
      source  = "integrations/github"
      version = ">= 6.2, < 7.0"
    }
  }
}

provider "github" {
  owner = var.owner
}
