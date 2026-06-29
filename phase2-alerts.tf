###############################################################
# Phase 2 — Alerts
# SNS topic, email subscription, threshold IoT rule
###############################################################

resource "aws_sns_topic" "alerts" {
  name = "${var.project_name}-alerts"
}

resource "aws_sns_topic_subscription" "alert_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
  # You'll receive a confirmation email after `terraform apply`.
  # Click the link or alerts won't actually reach you.
}

# ---- IAM: IoT Rule → SNS ---------------------------------------

resource "aws_iam_role" "iot_to_sns" {
  name = "${var.project_name}-iot-sns-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "iot.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "iot_to_sns" {
  name = "sns-publish"
  role = aws_iam_role.iot_to_sns.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "sns:Publish"
      Resource = aws_sns_topic.alerts.arn
    }]
  })
}

# ---- IoT Rule: threshold breaches → SNS ------------------------
# Thresholds come from var.thresholds — change them and `apply`,
# Terraform will re-publish the rule.

resource "aws_iot_topic_rule" "threshold_alerts" {
  name        = "${local.name_underscored}_threshold_alerts"
  enabled     = true
  sql_version = "2016-03-23"

  sql = <<-EOT
    SELECT
      deviceId AS device,
      temp_c,
      humidity,
      ts,
      CASE
        WHEN temp_c   > ${var.thresholds.temp_high}     THEN concat('High temp: ',     cast(temp_c AS String),   'C in ', deviceId)
        WHEN temp_c   < ${var.thresholds.temp_low}      THEN concat('Low temp: ',      cast(temp_c AS String),   'C in ', deviceId)
        WHEN humidity > ${var.thresholds.humidity_high} THEN concat('High humidity: ', cast(humidity AS String), '% in ', deviceId)
        WHEN humidity < ${var.thresholds.humidity_low}  THEN concat('Low humidity: ',  cast(humidity AS String), '% in ', deviceId)
        ELSE 'Threshold breach'
      END AS message
    FROM 'home/+/telemetry'
    WHERE temp_c > ${var.thresholds.temp_high}
       OR temp_c < ${var.thresholds.temp_low}
       OR humidity > ${var.thresholds.humidity_high}
       OR humidity < ${var.thresholds.humidity_low}
  EOT

  sns {
    target_arn = aws_sns_topic.alerts.arn
    role_arn   = aws_iam_role.iot_to_sns.arn
  }
}

# Note: without cooldown logic, this rule fires every 30s while
# a threshold stays breached. See phase-2-alerts.md section 4 for
# the IoT Events / Lambda+DynamoDB cooldown patterns; add them
# here when you want them.
