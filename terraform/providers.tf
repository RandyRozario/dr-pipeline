# =============================================================================
# Zero-Downtime Multi-Region Disaster Recovery Pipeline
# File: terraform/providers.tf
# =============================================================================
#
# WHAT THIS FILE DOES:
#   Configures THREE Terraform AWS provider instances:
#
#   1. aws (default)        — Global services (Route 53, IAM) — us-east-1
#   2. aws.primary          — Primary region resources         — us-east-1
#   3. aws.dr               — DR standby region resources      — us-west-2
#
#   All three point to LocalStack (http://localhost:4566) instead of real AWS.
#   This allows Terraform to simultaneously manage infrastructure in both
#   simulated regions using a single `terraform apply` command.
#
# PROVIDER ALIAS PATTERN:
#   Resources use `provider = aws.primary` or `provider = aws.dr` to
#   explicitly declare which region they belong to. This mirrors exactly
#   how a real production multi-region Terraform codebase is structured —
#   the only difference is the `endpoints` block pointing to LocalStack.
#
# =============================================================================

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# =============================================================================
# LOCAL VALUES — endpoint configuration
# =============================================================================
# Centralizes the LocalStack endpoint URL so it can be swapped to real AWS
# endpoints for production deployment by changing a single variable.

locals {
  # LocalStack endpoint — used by all provider aliases in local simulation mode
  # In production: remove the `endpoints` blocks from all providers below
  localstack_endpoint = var.localstack_endpoint
}

# =============================================================================
# DEFAULT PROVIDER — Global AWS Services (Route 53, IAM, ACM)
# =============================================================================
# Route 53 is a global service (not region-specific), so it uses the default
# provider without an alias. IAM is also global.

provider "aws" {
  region = var.primary_region

  # LocalStack does not require real credentials — use dummy values
  access_key = "test"
  secret_key = "test"

  # Skip all AWS credential and endpoint validation checks
  # These are unnecessary and would fail against LocalStack
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  # Override all service endpoints to point to LocalStack
  endpoints {
    route53      = local.localstack_endpoint
    iam          = local.localstack_endpoint
    s3           = local.localstack_endpoint
    ec2          = local.localstack_endpoint
    cloudwatch   = local.localstack_endpoint
    sns          = local.localstack_endpoint
    rds          = local.localstack_endpoint
    ssm          = local.localstack_endpoint
  }

  # S3-specific: use path-style addressing for LocalStack compatibility
  # (LocalStack uses http://localhost:4566/bucket-name, not http://bucket-name.localhost)
  s3_use_path_style = true
}

# =============================================================================
# PRIMARY REGION PROVIDER — us-east-1
# =============================================================================
# Used by all primary region resources: S3 primary bucket, RDS primary
# instance, CloudWatch alarms, primary load balancer target.

provider "aws" {
  alias  = "primary"
  region = var.primary_region

  access_key = "test"
  secret_key = "test"

  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  endpoints {
    route53      = local.localstack_endpoint
    iam          = local.localstack_endpoint
    s3           = local.localstack_endpoint
    ec2          = local.localstack_endpoint
    cloudwatch   = local.localstack_endpoint
    sns          = local.localstack_endpoint
    rds          = local.localstack_endpoint
    ssm          = local.localstack_endpoint
  }

  s3_use_path_style = true
}

# =============================================================================
# DR STANDBY REGION PROVIDER — us-west-2
# =============================================================================
# Used by all DR standby resources: S3 replication destination bucket,
# RDS cross-region read replica, DR CloudWatch alarms.
# In a real deployment, this provider would connect to the actual us-west-2
# region. LocalStack simulates both regions on the same endpoint.

provider "aws" {
  alias  = "dr"
  region = var.dr_region

  access_key = "test"
  secret_key = "test"

  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  endpoints {
    route53      = local.localstack_endpoint
    iam          = local.localstack_endpoint
    s3           = local.localstack_endpoint
    ec2          = local.localstack_endpoint
    cloudwatch   = local.localstack_endpoint
    sns          = local.localstack_endpoint
    rds          = local.localstack_endpoint
    ssm          = local.localstack_endpoint
  }

  s3_use_path_style = true
}
