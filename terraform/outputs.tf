# =============================================================================
# Zero-Downtime Multi-Region Disaster Recovery Pipeline
# File: terraform/outputs.tf
# =============================================================================
# Outputs displayed after terraform apply. Used for:
#   - Validation that all resources were created correctly
#   - Input to failover simulation scripts
#   - Reference in operational runbooks
# =============================================================================

# =============================================================================
# DNS OUTPUTS
# =============================================================================

output "hosted_zone_id" {
  description = "Route 53 hosted zone ID for the application domain."
  value       = aws_route53_zone.app.zone_id
}

output "hosted_zone_name" {
  description = "Route 53 hosted zone domain name."
  value       = aws_route53_zone.app.name
}

output "app_fqdn" {
  description = "Fully qualified domain name for the application (app.enterprise.local)."
  value       = local.app_fqdn
}

output "primary_dns_record" {
  description = "Primary failover DNS record details."
  value = {
    name           = aws_route53_record.primary_failover.name
    type           = aws_route53_record.primary_failover.type
    failover_type  = "PRIMARY"
    target         = var.primary_lb_endpoint
    region         = var.primary_region
    health_check   = aws_route53_health_check.primary.id
  }
}

output "dr_dns_record" {
  description = "DR secondary failover DNS record details."
  value = {
    name          = aws_route53_record.dr_failover.name
    type          = aws_route53_record.dr_failover.type
    failover_type = "SECONDARY"
    target        = var.dr_lb_endpoint
    region        = var.dr_region
  }
}

output "health_check_id" {
  description = "Route 53 health check ID. Use this to simulate failover via AWS CLI."
  value       = aws_route53_health_check.primary.id
}

# =============================================================================
# S3 REPLICATION OUTPUTS
# =============================================================================

output "primary_s3_bucket" {
  description = "Primary S3 bucket configuration."
  value = {
    bucket_name   = aws_s3_bucket.primary.id
    bucket_arn    = aws_s3_bucket.primary.arn
    region        = var.primary_region
    versioning    = "Enabled"
    replication   = "Active → us-west-2"
  }
}

output "dr_s3_bucket" {
  description = "DR replica S3 bucket configuration."
  value = {
    bucket_name = aws_s3_bucket.dr_replica.id
    bucket_arn  = aws_s3_bucket.dr_replica.arn
    region      = var.dr_region
    role        = "replication-destination"
  }
}

output "s3_replication_role_arn" {
  description = "IAM role ARN used for S3 cross-region replication."
  value       = aws_iam_role.s3_replication_role.arn
}

# =============================================================================
# RDS OUTPUTS
# =============================================================================

output "primary_rds" {
  description = "Primary PostgreSQL RDS instance details."
  value = {
    identifier = aws_db_instance.primary.id
    endpoint   = aws_db_instance.primary.endpoint
    engine     = aws_db_instance.primary.engine
    version    = aws_db_instance.primary.engine_version_actual
    region     = var.primary_region
    role       = "primary-writer"
  }
  sensitive = true
}

output "dr_rds_replica" {
  description = "DR cross-region read replica details."
  value = {
    identifier    = aws_db_instance.dr_replica.id
    endpoint      = aws_db_instance.dr_replica.endpoint
    region        = var.dr_region
    role          = "dr-read-replica"
    promote_cmd   = "aws rds promote-read-replica --db-instance-identifier ${aws_db_instance.dr_replica.id} --region ${var.dr_region}"
  }
  sensitive = true
}

# =============================================================================
# CLOUDWATCH ALARM OUTPUTS
# =============================================================================

output "cloudwatch_alarms" {
  description = "CloudWatch alarm names for monitoring dashboard configuration."
  value = {
    health_check_alarm     = aws_cloudwatch_metric_alarm.primary_health_check_failure.alarm_name
    rds_cpu_alarm          = aws_cloudwatch_metric_alarm.rds_primary_cpu.alarm_name
    replica_lag_alarm      = aws_cloudwatch_metric_alarm.dr_replica_lag.alarm_name
    s3_replication_alarm   = aws_cloudwatch_metric_alarm.s3_replication_latency.alarm_name
  }
}

# =============================================================================
# SNS OUTPUTS
# =============================================================================

output "sns_alert_topic_arn" {
  description = "SNS topic ARN for DR alert notifications."
  value       = aws_sns_topic.dr_alerts.arn
}

# =============================================================================
# SSM PARAMETER OUTPUTS
# =============================================================================

output "ssm_parameters" {
  description = "SSM Parameter Store paths for DR pipeline configuration."
  value = {
    active_region      = aws_ssm_parameter.active_region.name
    dr_region          = aws_ssm_parameter.dr_region_param.name
    primary_db         = aws_ssm_parameter.primary_db_endpoint.name
    dr_db              = aws_ssm_parameter.dr_db_endpoint.name
    health_check_id    = aws_ssm_parameter.health_check_id.name
  }
}

# =============================================================================
# DEPLOYMENT SUMMARY
# =============================================================================

output "deployment_summary" {
  description = "Complete DR pipeline deployment summary."
  value = {
    project              = var.project_name
    environment          = var.environment
    primary_region       = var.primary_region
    dr_region            = var.dr_region
    app_endpoint         = local.app_fqdn
    dns_ttl_seconds      = var.dns_ttl
    health_check_interval = "${var.health_check_interval_seconds}s"
    failure_threshold    = "${var.health_check_failure_threshold} consecutive failures"
    estimated_rto        = "${var.health_check_interval_seconds * var.health_check_failure_threshold + var.dns_ttl} seconds max"
    s3_replication       = "Active (${var.primary_region} → ${var.dr_region})"
    rds_replication      = "Async read replica (${var.primary_region} → ${var.dr_region})"
    localstack_mode      = "true"
  }
}

# =============================================================================
# FAILOVER SIMULATION COMMANDS
# =============================================================================

output "failover_simulation_commands" {
  description = "AWS CLI commands to simulate DR failover against LocalStack."
  value = {
    step1_check_health = "AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url=http://localhost:4566 route53 get-health-check --health-check-id ${aws_route53_health_check.primary.id}"

    step2_list_dns_records = "AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url=http://localhost:4566 route53 list-resource-record-sets --hosted-zone-id ${aws_route53_zone.app.zone_id}"

    step3_trigger_alarm = "AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url=http://localhost:4566 cloudwatch set-alarm-state --alarm-name ${aws_cloudwatch_metric_alarm.primary_health_check_failure.alarm_name} --state-value ALARM --state-reason 'DR Failover Simulation: Primary region unreachable'"

    step4_verify_alarm = "AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url=http://localhost:4566 cloudwatch describe-alarms --alarm-names ${aws_cloudwatch_metric_alarm.primary_health_check_failure.alarm_name}"

    step5_promote_replica = "AWS_DEFAULT_REGION=us-west-2 aws --endpoint-url=http://localhost:4566 rds promote-read-replica --db-instance-identifier ${aws_db_instance.dr_replica.id}"

    step6_verify_s3_replication = "AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url=http://localhost:4566 s3api get-bucket-replication --bucket ${aws_s3_bucket.primary.id}"

    step7_reset_alarm = "AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url=http://localhost:4566 cloudwatch set-alarm-state --alarm-name ${aws_cloudwatch_metric_alarm.primary_health_check_failure.alarm_name} --state-value OK --state-reason 'DR Failover Simulation: Primary region recovered'"
  }
}
