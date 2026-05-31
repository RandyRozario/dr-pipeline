# =============================================================================
# Zero-Downtime Multi-Region Disaster Recovery Pipeline
# File: terraform/main.tf
# =============================================================================
#
# RESOURCES PROVISIONED (in dependency order):
#
# ── IAM ────────────────────────────────────────────────────────────────────
#   1.  aws_iam_role.s3_replication_role          — Allows S3 to replicate objects
#   2.  aws_iam_policy.s3_replication_policy       — Least-privilege replication perms
#   3.  aws_iam_role_policy_attachment.replication — Attaches policy to role
#
# ── S3 CROSS-REGION REPLICATION ────────────────────────────────────────────
#   4.  aws_s3_bucket.primary                      — Source bucket (us-east-1)
#   5.  aws_s3_bucket_versioning.primary            — Required for replication
#   6.  aws_s3_bucket.dr_replica                   — Destination bucket (us-west-2)
#   7.  aws_s3_bucket_versioning.dr_replica         — Required on destination too
#   8.  aws_s3_bucket_replication_configuration     — Active replication rule
#
# ── RDS CROSS-REGION READ REPLICA ─────────────────────────────────────────
#   9.  aws_db_instance.primary                    — PostgreSQL primary (us-east-1)
#   10. aws_db_instance.dr_replica                 — Read replica (us-west-2)
#
# ── SNS ALERTING ──────────────────────────────────────────────────────────
#   11. aws_sns_topic.dr_alerts                    — DR event notification topic
#   12. aws_sns_topic_subscription.email_alert     — Email subscription
#
# ── ROUTE 53 FAILOVER DNS ─────────────────────────────────────────────────
#   13. aws_route53_zone.app                       — Private hosted zone
#   14. aws_route53_health_check.primary           — HTTP health probe (primary LB)
#   15. aws_route53_record.primary_failover        — PRIMARY failover DNS record
#   16. aws_route53_record.dr_failover             — SECONDARY failover DNS record
#
# ── CLOUDWATCH ALARMS ─────────────────────────────────────────────────────
#   17. aws_cloudwatch_metric_alarm.primary_health — Monitors Route53 health check
#   18. aws_cloudwatch_metric_alarm.rds_primary_cpu — Primary RDS CPU spike alert
#   19. aws_cloudwatch_metric_alarm.s3_replication_latency — Replication lag alert
#   20. aws_cloudwatch_metric_alarm.dr_replica_lag — RDS replica lag alert
#
# =============================================================================

# =============================================================================
# LOCAL VALUES
# =============================================================================

locals {
  # Common tags applied to every resource for governance, audit, and FinOps
  common_tags = {
    Project     = var.project_name
    Environment = var.environment
    Owner       = var.owner_tag
    ManagedBy   = "terraform"
    DR_Pipeline = "true"
  }

  # Fully qualified application DNS name (app.enterprise.local)
  app_fqdn = "${var.app_subdomain}.${var.hosted_zone_name}"
}

# =============================================================================
# IAM — S3 CROSS-REGION REPLICATION ROLE
# =============================================================================
# S3 replication requires an IAM role that the S3 service can assume to
# copy objects from the source bucket to the destination bucket across regions.

# Trust policy: allows S3 service to assume this role
data "aws_iam_policy_document" "s3_replication_trust" {
  provider = aws

  statement {
    sid     = "AllowS3AssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
  }
}

# IAM role for S3 replication
resource "aws_iam_role" "s3_replication_role" {
  provider = aws

  name               = "${var.project_name}-s3-replication-role"
  assume_role_policy = data.aws_iam_policy_document.s3_replication_trust.json
  description        = "Allows S3 to replicate objects from primary bucket to DR replica bucket"

  tags = merge(local.common_tags, {
    Name = "${var.project_name}-s3-replication-role"
  })
}

# Permission policy for S3 replication — least privilege
# Grants only the specific S3 actions required for cross-region replication
data "aws_iam_policy_document" "s3_replication_permissions" {
  provider = aws

  # Read from source bucket (primary)
  statement {
    sid    = "AllowSourceBucketRead"
    effect = "Allow"

    actions = [
      "s3:GetReplicationConfiguration",
      "s3:ListBucket",
    ]

    resources = [
      "arn:aws:s3:::${var.primary_bucket_name}",
    ]
  }

  # Read objects from source bucket
  statement {
    sid    = "AllowSourceObjectRead"
    effect = "Allow"

    actions = [
      "s3:GetObjectVersionForReplication",
      "s3:GetObjectVersionAcl",
      "s3:GetObjectVersionTagging",
      "s3:GetObjectRetention",
      "s3:GetObjectLegalHold",
    ]

    resources = [
      "arn:aws:s3:::${var.primary_bucket_name}/*",
    ]
  }

  # Write objects to destination bucket (DR replica)
  statement {
    sid    = "AllowDestinationBucketWrite"
    effect = "Allow"

    actions = [
      "s3:ReplicateObject",
      "s3:ReplicateDelete",
      "s3:ReplicateTags",
      "s3:ObjectOwnerOverrideToBucketOwner",
    ]

    resources = [
      "arn:aws:s3:::${var.dr_bucket_name}/*",
    ]
  }
}

resource "aws_iam_policy" "s3_replication_policy" {
  provider = aws

  name        = "${var.project_name}-s3-replication-policy"
  description = "Least-privilege policy for S3 cross-region replication"
  policy      = data.aws_iam_policy_document.s3_replication_permissions.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "s3_replication_attachment" {
  provider = aws

  role       = aws_iam_role.s3_replication_role.name
  policy_arn = aws_iam_policy.s3_replication_policy.arn
}

# =============================================================================
# S3 — PRIMARY BUCKET (us-east-1)
# =============================================================================
# The primary data bucket. All application writes go here.
# Replication configuration automatically syncs new objects to us-west-2.

resource "aws_s3_bucket" "primary" {
  provider = aws.primary

  bucket        = var.primary_bucket_name
  force_destroy = true  # Allow terraform destroy to delete non-empty bucket

  tags = merge(local.common_tags, {
    Name   = "${var.project_name}-primary-data"
    Region = var.primary_region
    Role   = "primary-source"
  })
}

# Versioning is REQUIRED on both source and destination buckets for replication
resource "aws_s3_bucket_versioning" "primary" {
  provider = aws.primary
  bucket   = aws_s3_bucket.primary.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Server-side encryption for primary bucket
resource "aws_s3_bucket_server_side_encryption_configuration" "primary" {
  provider = aws.primary
  bucket   = aws_s3_bucket.primary.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

# Block public access on primary bucket
resource "aws_s3_bucket_public_access_block" "primary" {
  provider = aws.primary
  bucket   = aws_s3_bucket.primary.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# =============================================================================
# S3 — DR REPLICA BUCKET (us-west-2)
# =============================================================================
# Cross-region replication destination. Read-only from application perspective.
# If primary region fails, this bucket is promoted to accept writes.

resource "aws_s3_bucket" "dr_replica" {
  provider = aws.dr

  bucket        = var.dr_bucket_name
  force_destroy = true

  tags = merge(local.common_tags, {
    Name   = "${var.project_name}-dr-replica"
    Region = var.dr_region
    Role   = "dr-destination"
  })
}

# Versioning required on destination bucket for replication
resource "aws_s3_bucket_versioning" "dr_replica" {
  provider = aws.dr
  bucket   = aws_s3_bucket.dr_replica.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Server-side encryption for DR replica bucket
resource "aws_s3_bucket_server_side_encryption_configuration" "dr_replica" {
  provider = aws.dr
  bucket   = aws_s3_bucket.dr_replica.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

# Block public access on DR bucket
resource "aws_s3_bucket_public_access_block" "dr_replica" {
  provider = aws.dr
  bucket   = aws_s3_bucket.dr_replica.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# =============================================================================
# S3 CROSS-REGION REPLICATION CONFIGURATION
# =============================================================================
# This resource activates automatic cross-region replication.
# When an object is PUT to the primary bucket, S3 automatically copies it
# to the DR replica bucket within seconds (RPO: near-zero for new writes).

resource "aws_s3_bucket_replication_configuration" "primary_to_dr" {
  provider = aws.primary

  # Replication must be configured after versioning is enabled
  depends_on = [
    aws_s3_bucket_versioning.primary,
    aws_s3_bucket_versioning.dr_replica,
  ]

  role   = aws_iam_role.s3_replication_role.arn
  bucket = aws_s3_bucket.primary.id

  rule {
    id     = "replicate-all-to-dr-west"
    status = "Enabled"

    # Prefix filter: empty string = replicate ALL objects
    # Set to a specific prefix (e.g., "transactions/") to replicate selectively
    filter {
      prefix = var.s3_replication_prefix
    }

    destination {
      bucket        = aws_s3_bucket.dr_replica.arn
      storage_class = "STANDARD_IA"  # Cost-optimized storage for DR replica

      # Replicate encryption settings to destination
      encryption_configuration {
        replica_kms_key_id = "arn:aws:kms:${var.dr_region}:000000000000:alias/aws/s3"
      }
    }

    # Replicate delete markers (keeps DR in sync with primary deletions)
    delete_marker_replication {
      status = "Enabled"
    }
  }
}

# =============================================================================
# RDS — PRIMARY PostgreSQL INSTANCE (us-east-1)
# =============================================================================
# The primary relational database. All application reads and writes go here.
# Automated backups are enabled (required for read replica creation).

resource "aws_db_instance" "primary" {
  provider = aws.primary

  # Instance identity
  identifier = "${var.project_name}-primary-db"

  # Engine configuration
  engine               = "postgres"
  engine_version       = "15.4"
  instance_class       = var.db_instance_class
  allocated_storage    = var.db_allocated_storage_gb
  storage_type         = "gp3"
  storage_encrypted    = true

  # Database credentials
  db_name  = var.db_name
  username = var.db_username
  password = var.db_password

  # Backup configuration
  # backup_retention_period > 0 is REQUIRED to create a read replica
  backup_retention_period = var.db_backup_retention_days
  backup_window           = "03:00-04:00"  # UTC — 11PM-12AM EST
  maintenance_window      = "Mon:04:00-Mon:05:00"

  # High availability
  multi_az = false  # Set true in production for AZ-level redundancy

  # Network
  publicly_accessible = false
  skip_final_snapshot = true  # Allow terraform destroy without snapshot

  # Protection
  deletion_protection = var.db_deletion_protection

  # Performance monitoring
  performance_insights_enabled = false  # Not supported in LocalStack

  tags = merge(local.common_tags, {
    Name   = "${var.project_name}-primary-db"
    Region = var.primary_region
    Role   = "primary-writer"
  })
}

# =============================================================================
# RDS — CROSS-REGION READ REPLICA (us-west-2)
# =============================================================================
# Asynchronous read replica of the primary database.
# Replication lag (RPO) is typically < 1 minute under normal conditions.
#
# FAILOVER PROCEDURE (if primary region fails):
#   1. Promote this replica to standalone instance (aws rds promote-read-replica)
#   2. Update Route 53 failover record to point to this instance
#   3. Application connects to promoted DR database
#   The replica then accepts writes and becomes the new primary.

resource "aws_db_instance" "dr_replica" {
  provider = aws.dr

  identifier = "${var.project_name}-dr-replica-db"

  # Read replica configuration — references primary instance ARN
  # replicate_source_db links this instance to the primary for auto-replication
  replicate_source_db = aws_db_instance.primary.arn

  # Instance configuration (can differ from primary for cost optimization)
  instance_class    = var.db_instance_class
  storage_encrypted = true

  # Read replicas do not have their own backup configuration
  # (they inherit from the primary)
  backup_retention_period = 0
  skip_final_snapshot     = true

  # Network
  publicly_accessible = false

  # Protection
  deletion_protection = false

  tags = merge(local.common_tags, {
    Name   = "${var.project_name}-dr-replica-db"
    Region = var.dr_region
    Role   = "dr-read-replica"
  })

  # Replica must wait for primary to be fully available
  depends_on = [aws_db_instance.primary]
}

# =============================================================================
# SNS — DISASTER RECOVERY ALERT TOPIC
# =============================================================================
# SNS fan-out delivers DR events to email, Slack, PagerDuty, or any
# configured endpoint. CloudWatch alarms publish here when failover triggers.

resource "aws_sns_topic" "dr_alerts" {
  provider = aws

  name         = "${var.project_name}-dr-alerts"
  display_name = "DR Pipeline Failover Alerts"

  # Encrypt SNS topic at rest
  kms_master_key_id = "alias/aws/sns"

  tags = merge(local.common_tags, {
    Name = "${var.project_name}-dr-alerts"
  })
}

# Email subscription for on-call SRE team
resource "aws_sns_topic_subscription" "email_alert" {
  provider = aws

  topic_arn = aws_sns_topic.dr_alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# =============================================================================
# ROUTE 53 — PRIVATE HOSTED ZONE
# =============================================================================
# Private hosted zone for the application domain.
# In production, this would be a public zone (remove the vpc block).
# For LocalStack simulation, we use a private zone.

resource "aws_route53_zone" "app" {
  provider = aws

  name    = var.hosted_zone_name
  comment = "DR Pipeline hosted zone — managed by Terraform"

  tags = merge(local.common_tags, {
    Name = "${var.project_name}-hosted-zone"
  })
}

# =============================================================================
# ROUTE 53 — HEALTH CHECK (Primary Region)
# =============================================================================
# Route 53 continuously probes the primary load balancer endpoint.
# If the health check fails `failure_threshold` times consecutively,
# Route 53 marks the PRIMARY record as unhealthy and automatically
# routes ALL traffic to the SECONDARY (DR) failover record.
#
# This is the automated failover trigger — no human intervention required.

resource "aws_route53_health_check" "primary" {
  provider = aws

  # In production: use the actual ALB DNS name
  # For LocalStack: use the simulated endpoint string
  fqdn              = var.primary_lb_endpoint
  port              = var.health_check_port
  type              = "HTTP"
  resource_path     = var.health_check_path

  # How often to probe (10s = fast failover, 30s = standard)
  request_interval = var.health_check_interval_seconds

  # Consecutive failures before marking unhealthy
  failure_threshold = var.health_check_failure_threshold

  # Enable CloudWatch metric publication for this health check
  # This feeds the CloudWatch alarm that triggers SNS notifications
  cloudwatch_alarm_region = var.primary_region
  measure_latency         = true

  tags = merge(local.common_tags, {
    Name   = "${var.project_name}-primary-health-check"
    Region = var.primary_region
  })
}

# =============================================================================
# ROUTE 53 — PRIMARY FAILOVER DNS RECORD (us-east-1)
# =============================================================================
# This record serves traffic to the primary region under normal conditions.
# When the health check above reports UNHEALTHY, Route 53 automatically
# stops routing to this record and switches to the SECONDARY record below.
#
# TTL=30s means DNS caches expire within 30 seconds of a health check failure,
# ensuring rapid traffic migration to the DR region.

resource "aws_route53_record" "primary_failover" {
  provider = aws

  zone_id = aws_route53_zone.app.zone_id
  name    = local.app_fqdn
  type    = "CNAME"
  ttl     = var.dns_ttl

  # FAILOVER routing policy — PRIMARY sends traffic here when healthy
  failover_routing_policy {
    type = "PRIMARY"
  }

  # Tie this record to the health check — if health check fails, record is bypassed
  health_check_id = aws_route53_health_check.primary.id
  set_identifier  = "${var.project_name}-primary-${var.primary_region}"

  records = [var.primary_lb_endpoint]
}

# =============================================================================
# ROUTE 53 — SECONDARY FAILOVER DNS RECORD (us-west-2)
# =============================================================================
# Standby DNS record pointing to the DR region load balancer.
# Route 53 only routes traffic here when the PRIMARY record is UNHEALTHY.
#
# NOTE: The secondary record intentionally has NO health_check_id.
# This ensures DR traffic is always accepted, even if the DR endpoint
# hasn't been fully validated — prioritizing availability over perfection.

resource "aws_route53_record" "dr_failover" {
  provider = aws

  zone_id = aws_route53_zone.app.zone_id
  name    = local.app_fqdn
  type    = "CNAME"
  ttl     = var.dns_ttl

  # FAILOVER routing policy — SECONDARY only receives traffic when PRIMARY fails
  failover_routing_policy {
    type = "SECONDARY"
  }

  set_identifier = "${var.project_name}-dr-${var.dr_region}"

  records = [var.dr_lb_endpoint]
}

# =============================================================================
# CLOUDWATCH ALARM — PRIMARY REGION HEALTH CHECK FAILURE
# =============================================================================
# This alarm monitors the Route 53 health check metric.
# When the health check fails (HealthCheckStatus = 0), the alarm transitions
# to ALARM state and:
#   1. Publishes a notification to the SNS DR alerts topic
#   2. Route 53 simultaneously detects the health check failure and
#      initiates automatic DNS failover to the DR record
#
# BUSINESS IMPACT: The combination of this alarm + Route 53 failover routing
# delivers automated disaster recovery within 30-60 seconds of primary failure.

resource "aws_cloudwatch_metric_alarm" "primary_health_check_failure" {
  provider = aws

  alarm_name          = "${var.project_name}-primary-health-check-failure"
  alarm_description   = "CRITICAL: Primary region health check failure detected. Route 53 failover to us-west-2 initiated automatically."
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = var.alarm_evaluation_periods
  metric_name         = "HealthCheckStatus"
  namespace           = "AWS/Route53"
  period              = var.alarm_period_seconds
  statistic           = "Minimum"
  threshold           = 1  # 1 = healthy, 0 = unhealthy

  # Dimensions target this specific health check
  dimensions = {
    HealthCheckId = aws_route53_health_check.primary.id
  }

  # Alert the SRE team via SNS when alarm triggers
  alarm_actions = [aws_sns_topic.dr_alerts.arn]

  # Alert when alarm resolves (primary region recovered)
  ok_actions = [aws_sns_topic.dr_alerts.arn]

  # Treat missing data as breaching — safer for DR scenarios
  # (if health check data stops arriving, assume something is wrong)
  treat_missing_data = "breaching"

  tags = merge(local.common_tags, {
    Name     = "${var.project_name}-health-check-alarm"
    Severity = "CRITICAL"
  })
}

# =============================================================================
# CLOUDWATCH ALARM — PRIMARY RDS CPU SPIKE
# =============================================================================
# Monitors primary database CPU utilization.
# High CPU on the primary database often precedes a region-level failure
# or indicates a query storm that warrants DR readiness preparation.

resource "aws_cloudwatch_metric_alarm" "rds_primary_cpu" {
  provider = aws.primary

  alarm_name          = "${var.project_name}-primary-rds-cpu-high"
  alarm_description   = "WARNING: Primary RDS CPU utilization exceeded 80%. Evaluate DR readiness."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = var.alarm_evaluation_periods
  metric_name         = "CPUUtilization"
  namespace           = "AWS/RDS"
  period              = var.alarm_period_seconds
  statistic           = "Average"
  threshold           = 80

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.primary.id
  }

  alarm_actions = [aws_sns_topic.dr_alerts.arn]
  ok_actions    = [aws_sns_topic.dr_alerts.arn]

  treat_missing_data = "notBreaching"

  tags = merge(local.common_tags, {
    Name     = "${var.project_name}-rds-cpu-alarm"
    Severity = "WARNING"
  })
}

# =============================================================================
# CLOUDWATCH ALARM — RDS REPLICA LAG
# =============================================================================
# Monitors the replication lag between primary and DR replica databases.
# High replica lag means the DR database is falling behind the primary —
# if a failover occurs with high lag, more data will be lost (higher RPO).
# Alert threshold: 60 seconds lag.

resource "aws_cloudwatch_metric_alarm" "dr_replica_lag" {
  provider = aws.dr

  alarm_name          = "${var.project_name}-dr-replica-lag-high"
  alarm_description   = "WARNING: DR database replica lag exceeded 60 seconds. RPO guarantee at risk. Investigate replication bottleneck."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = var.alarm_evaluation_periods
  metric_name         = "ReplicaLag"
  namespace           = "AWS/RDS"
  period              = var.alarm_period_seconds
  statistic           = "Average"
  threshold           = 60  # seconds

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.dr_replica.id
  }

  alarm_actions = [aws_sns_topic.dr_alerts.arn]
  ok_actions    = [aws_sns_topic.dr_alerts.arn]

  treat_missing_data = "notBreaching"

  tags = merge(local.common_tags, {
    Name     = "${var.project_name}-replica-lag-alarm"
    Severity = "WARNING"
  })
}

# =============================================================================
# CLOUDWATCH ALARM — S3 REPLICATION LATENCY
# =============================================================================
# Monitors S3 cross-region replication latency.
# If replication latency exceeds 5 minutes, S3 data RPO may be compromised.
# Triggers alert so SRE team can investigate S3 replication health.

resource "aws_cloudwatch_metric_alarm" "s3_replication_latency" {
  provider = aws.primary

  alarm_name          = "${var.project_name}-s3-replication-latency-high"
  alarm_description   = "WARNING: S3 cross-region replication latency exceeded 300 seconds. Storage RPO at risk."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = var.alarm_evaluation_periods
  metric_name         = "ReplicationLatency"
  namespace           = "AWS/S3"
  period              = var.alarm_period_seconds
  statistic           = "Maximum"
  threshold           = 300  # 5 minutes in seconds

  dimensions = {
    SourceBucket      = aws_s3_bucket.primary.id
    DestinationBucket = aws_s3_bucket.dr_replica.id
    RuleId            = "replicate-all-to-dr-west"
  }

  alarm_actions = [aws_sns_topic.dr_alerts.arn]
  ok_actions    = [aws_sns_topic.dr_alerts.arn]

  treat_missing_data = "notBreaching"

  tags = merge(local.common_tags, {
    Name     = "${var.project_name}-s3-replication-alarm"
    Severity = "WARNING"
  })
}

# =============================================================================
# SSM PARAMETER STORE — DR Configuration Registry
# =============================================================================
# Stores DR pipeline configuration in SSM Parameter Store for runtime access.
# Applications and Lambda functions can read these parameters to determine
# the current active region without hardcoding values.

resource "aws_ssm_parameter" "active_region" {
  provider = aws

  name        = "/${var.project_name}/active-region"
  type        = "String"
  value       = var.primary_region
  description = "Currently active primary region. Update to dr_region during failover."

  tags = merge(local.common_tags, {
    Name = "${var.project_name}-active-region"
  })
}

resource "aws_ssm_parameter" "dr_region_param" {
  provider = aws

  name        = "/${var.project_name}/dr-region"
  type        = "String"
  value       = var.dr_region
  description = "DR standby region. Promoted to active during failover event."

  tags = merge(local.common_tags, {
    Name = "${var.project_name}-dr-region"
  })
}

resource "aws_ssm_parameter" "primary_db_endpoint" {
  provider = aws

  name        = "/${var.project_name}/primary-db-endpoint"
  type        = "SecureString"
  value       = aws_db_instance.primary.endpoint
  description = "Primary PostgreSQL database endpoint."

  tags = local.common_tags
}

resource "aws_ssm_parameter" "dr_db_endpoint" {
  provider = aws

  name        = "/${var.project_name}/dr-db-endpoint"
  type        = "SecureString"
  value       = aws_db_instance.dr_replica.endpoint
  description = "DR replica PostgreSQL database endpoint. Promote during failover."

  tags = local.common_tags
}

resource "aws_ssm_parameter" "health_check_id" {
  provider = aws

  name        = "/${var.project_name}/route53-health-check-id"
  type        = "String"
  value       = aws_route53_health_check.primary.id
  description = "Route 53 health check ID for primary region. Used by failover simulation scripts."

  tags = local.common_tags
}
