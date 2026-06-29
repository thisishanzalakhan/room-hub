###############################################################
# Phase 5 — Hardening
# OTA firmware bucket + role, IoT Device Defender audit,
# CloudWatch alarms, log retention, AWS Budget alarm
###############################################################

# ====== OTA firmware bucket ===================================

resource "aws_s3_bucket" "firmware" {
  bucket = "${var.project_name}-firmware-${local.account_id}"
}

resource "aws_s3_bucket_public_access_block" "firmware" {
  bucket                  = aws_s3_bucket.firmware.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "firmware" {
  bucket = aws_s3_bucket.firmware.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Role IoT Jobs assumes to presign download URLs

resource "aws_iam_role" "iot_job_s3" {
  name = "${var.project_name}-iot-job-s3-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "iot.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "iot_job_s3" {
  name = "firmware-read"
  role = aws_iam_role.iot_job_s3.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "s3:GetObject"
      Resource = "${aws_s3_bucket.firmware.arn}/*"
    }]
  })
}

# ====== IoT Device Defender audit =============================

resource "aws_iam_role" "device_defender" {
  name = "${var.project_name}-device-defender-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "iot.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "device_defender" {
  role       = aws_iam_role.device_defender.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSIoTDeviceDefenderAudit"
}

resource "aws_iot_account_audit_configuration" "main" {
  account_id = local.account_id
  role_arn   = aws_iam_role.device_defender.arn

  audit_notification_target_configurations {
    target_type = "SNS"
    role_arn    = aws_iam_role.device_defender.arn
    target_arn  = aws_sns_topic.alerts.arn
    enabled     = true
  }

  audit_check_configurations {
    name    = "AUTHENTICATED_COGNITO_ROLE_OVERLY_PERMISSIVE_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "CA_CERTIFICATE_EXPIRING_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "CONFLICTING_CLIENT_IDS_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "DEVICE_CERTIFICATE_EXPIRING_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "DEVICE_CERTIFICATE_KEY_QUALITY_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "DEVICE_CERTIFICATE_SHARED_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "IOT_POLICY_OVERLY_PERMISSIVE_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "LOGGING_DISABLED_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "REVOKED_CA_CERTIFICATE_STILL_ACTIVE_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "REVOKED_DEVICE_CERTIFICATE_STILL_ACTIVE_CHECK"
    enabled = true
  }
  audit_check_configurations {
    name    = "UNAUTHENTICATED_COGNITO_ROLE_OVERLY_PERMISSIVE_CHECK"
    enabled = true
  }
}

resource "aws_iot_scheduled_audit" "daily" {
  scheduled_audit_name = "${var.project_name}-daily-audit"
  frequency            = "DAILY"

  target_check_names = [
    "DEVICE_CERTIFICATE_EXPIRING_CHECK",
    "DEVICE_CERTIFICATE_KEY_QUALITY_CHECK",
    "IOT_POLICY_OVERLY_PERMISSIVE_CHECK",
    "REVOKED_DEVICE_CERTIFICATE_STILL_ACTIVE_CHECK",
  ]

  depends_on = [aws_iot_account_audit_configuration.main]
}

# ====== CloudWatch log retention ==============================

resource "aws_cloudwatch_log_group" "lambda" {
  for_each = toset([
    "/aws/lambda/${aws_lambda_function.query_data.function_name}",
    "/aws/lambda/${aws_lambda_function.update_shadow.function_name}",
  ])

  name              = each.key
  retention_in_days = var.log_retention_days
}

# ====== CloudWatch alarms =====================================

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  for_each = {
    query_data    = aws_lambda_function.query_data.function_name
    update_shadow = aws_lambda_function.update_shadow.function_name
  }

  alarm_name          = "${each.value}-errors"
  alarm_description   = "${each.value} returned errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    FunctionName = each.value
  }
}

resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name          = "${var.project_name}-api-5xx"
  alarm_description   = "API Gateway returning 5xx errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "5xx"
  namespace           = "AWS/ApiGateway"
  period              = 300
  statistic           = "Sum"
  threshold           = 5
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    ApiId = aws_apigatewayv2_api.room_api.id
  }
}

resource "aws_cloudwatch_metric_alarm" "timestream_user_errors" {
  alarm_name          = "${var.project_name}-timestream-user-errors"
  alarm_description   = "Timestream rejecting writes — usually bad payload schema"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "UserErrors"
  namespace           = "AWS/Timestream"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    DatabaseName = aws_timestreamwrite_database.iot_room.database_name
    TableName    = aws_timestreamwrite_table.telemetry.table_name
    Operation    = "WriteRecords"
  }
}

# ====== Budget alarm ==========================================

resource "aws_budgets_budget" "monthly" {
  name         = "${var.project_name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
}
