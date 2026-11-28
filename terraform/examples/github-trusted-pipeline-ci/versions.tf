terraform {
  required_version = ">= 1.7"
  required_providers {
    github = {
      source  = "integrations/github"
      version = "~> 6.13"
    }
  }
  backend "s3" {}
}

provider "github" {
  owner = "AgentWorkforce"
}
