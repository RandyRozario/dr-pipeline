# =============================================================================
# Zero-Downtime Multi-Region Disaster Recovery Pipeline
# File: terraform/variables.tf
# =============================================================================

# =============================================================================
# REGION CONFIGURATION
# =============================================================================

variable "primary_region" {
  type        = string
  description = "AWS region for primary (active) infrastructure deployment."
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.primary_region))
    error_message = "primary_region must be a valid AWS region code (e.g., us-east-1)."
  }
}

variable "dr_region" {
  type        = string
  description = "AWS region for Disaster Recovery (standby) infrastructure deployment."
  default     = "us-west-2"

  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.dr_region))
    error_message = "dr_region must be a valid AWS region code (e.g., us-west-2)."
  }
}

# =============================================================================
# LOCALSTACK CONFIGURATION
# =============================================================================

variable "localstack_endpoint" {
  type        = string
  description = "LocalStack API gateway endpoint URL. All AWS provider aliases point here in local simulation mode."
  default     = "http://localhost:4566"
}

# =============================================================================
# PROJECT METADATA
# =============================================================================

variable "project_name" {
  type        = string
  description = "Project name prefix applied to all resource names and tags."
  default     = "dr-pipeline"

  validation {
    condition     = length(var.project_name) <= 20
    error_message = "project_name must be 20 characters or fewer to avoid resource name length limits."
  }
}

variable "environment" {
  type        = string
  description = "Deployment environment. Controls resource naming and tagging."
  default     = "production"

  validation {
    condition     = contains(["development", "staging", "production"], var.environment)
    error_message = "environment must be one of: development, staging, production."
  }
}

variable "owner_tag" {
  type        = string
  description = "Team or individual owner tag for all AWS resources (FinOps cost allocation)."
  default     = "platform-sre"
}

# =============================================================================
# DNS CONFIGURATION
# =============================================================================

variable "hosted_zone_name" {
  type        = string
  description = "Route 53 hosted zone domain name for the application."
  default     = "enterprise.local"
}

variable "app_subdomain" {
  type        = string
  description = "Subdomain for the application DNS record (combined: app.enterprise.local)."
  default     = "app"
}

variable "dns_ttl" {
  type        = number
  description = "DNS record TTL in seconds. Lower = faster failover propagation. Minimum recommended: 30s."
  default     = 30

  validation {
    condition     = var.dns_ttl >= 10 && var.dns_ttl <= 300
    error_message = "dns_ttl must be between 10 and 300 seconds for DR pipelines."
  }
}

# =============================================================================
# HEALTH CHECK CONFIGURATION
# =============================================================================

variable "health_check_path" {
  type        = string
  description = "HTTP path for Route 53 health check probe. Must return HTTP 200 when healthy."
  default     = "/health"
}

variable "health_check_port" {
  type        = number
  description = "Port for Route 53 health check probe."
  default     = 80
}

variable "health_check_interval_seconds" {
  type        = number
  description = "How often Route 53 probes the health check endpoint (seconds). Min: 10, Fast: 10, Standard: 30."
  default     = 10

  validation {
    condition     = contains([10, 30], var.health_check_interval_seconds)
    error_message = "health_check_interval_seconds must be 10 (fast) or 30 (standard)."
  }
}

variable "health_check_failure_threshold" {
  type        = number
  description = "Number of consecutive health check failures before Route 53 triggers failover."
  default     = 3

  validation {
    condition     = var.health_check_failure_threshold >= 1 && var.health_check_failure_threshold <= 10
    error_message = "health_check_failure_threshold must be between 1 and 10."
  }
}

# =============================================================================
# S3 REPLICATION CONFIGURATION
# =============================================================================

variable "primary_bucket_name" {
  type        = string
  description = "Name of the primary S3 bucket in us-east-1. Must be globally unique."
  default     = "dr-pipeline-primary-data-east"
}

variable "dr_bucket_name" {
  type        = string
  description = "Name of the DR replica S3 bucket in us-west-2. Must be globally unique."
  default     = "dr-pipeline-replica-data-west"
}

variable "s3_replication_prefix" {
  type        = string
  description = "S3 key prefix filter for replication. Empty string = replicate all objects."
  default     = ""
}

# =============================================================================
# RDS DATABASE CONFIGURATION
# =============================================================================

variable "db_name" {
  type        = string
  description = "PostgreSQL database name."
  default     = "appdb"
}

variable "db_username" {
  type        = string
  description = "PostgreSQL master username."
  default     = "dbadmin"
  sensitive   = true
}

variable "db_password" {
  type        = string
  description = "PostgreSQL master password. In production, use AWS Secrets Manager."
  default     = "DrP1p3l1ne$ecure!"
  sensitive   = true
}

variable "db_instance_class" {
  type        = string
  description = "RDS instance class. db.t3.micro is free tier eligible."
  default     = "db.t3.micro"
}

variable "db_allocated_storage_gb" {
  type        = number
  description = "RDS allocated storage in gigabytes."
  default     = 20

  validation {
    condition     = var.db_allocated_storage_gb >= 20 && var.db_allocated_storage_gb <= 65536
    error_message = "db_allocated_storage_gb must be between 20 and 65536 GB."
  }
}

variable "db_backup_retention_days" {
  type        = number
  description = "Number of days to retain automated RDS backups. Required for read replica creation (must be > 0)."
  default     = 7

  validation {
    condition     = var.db_backup_retention_days >= 1 && var.db_backup_retention_days <= 35
    error_message = "db_backup_retention_days must be between 1 and 35."
  }
}

variable "db_deletion_protection" {
  type        = bool
  description = "Enable RDS deletion protection. Set false for LocalStack testing."
  default     = false
}

# =============================================================================
# CLOUDWATCH ALARM CONFIGURATION
# =============================================================================

variable "alarm_evaluation_periods" {
  type        = number
  description = "Number of CloudWatch evaluation periods before triggering alarm state."
  default     = 2
}

variable "alarm_period_seconds" {
  type        = number
  description = "Duration of each CloudWatch evaluation period in seconds."
  default     = 60
}

# =============================================================================
# SNS ALERTING
# =============================================================================

variable "alert_email" {
  type        = string
  description = "Email address to receive DR failover alert notifications via SNS."
  default     = "sre-oncall@enterprise.local"
}

# =============================================================================
# SIMULATED LOAD BALANCER ENDPOINTS
# =============================================================================
# In a real deployment, these would be actual ALB DNS names.
# For LocalStack simulation, we use mock endpoint strings.

variable "primary_lb_endpoint" {
  type        = string
  description = "Primary region load balancer DNS name (simulated for LocalStack)."
  default     = "primary-alb.us-east-1.elb.amazonaws.com"
}

variable "dr_lb_endpoint" {
  type        = string
  description = "DR region load balancer DNS name (simulated for LocalStack)."
  default     = "dr-alb.us-west-2.elb.amazonaws.com"
}
