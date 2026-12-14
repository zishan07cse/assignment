terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.80" }
  }

  # Partial configuration: bucket/key/region come from envs/<env>.backend.hcl so the
  # same code gets a separate state file per environment.
  #   terraform init -backend-config=envs/staging.backend.hcl
  backend "s3" {
    encrypt      = true
    use_lockfile = true # S3-native state locking (Terraform >= 1.10), no DynamoDB table needed
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = "devops-task"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
