terraform {
  required_version = ">= 1.7"

  # Backend settings come from the private CI configuration.
  backend "s3" {}

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0, < 7.0"
    }
  }
}

# The IAM Identity Center (SSO) account: the permission set and its account assignment.
provider "aws" {
  alias               = "sso"
  region              = var.sso_region
  allowed_account_ids = [var.sso_account_id]
  # A distinct identity per account: allowed_account_ids only checks whichever credentials are present.
  assume_role {
    role_arn     = var.sso_admin_role_arn
    session_name = "aws-sso-eks-readonly"
  }
}

# The account that runs the cluster: the EKS access entry for the permission set's role.
provider "aws" {
  alias               = "target"
  region              = var.region
  allowed_account_ids = [var.target_account_id]
  assume_role {
    role_arn     = var.target_admin_role_arn
    session_name = "aws-sso-eks-readonly"
  }
}
