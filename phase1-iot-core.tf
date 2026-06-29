###############################################################
# Phase 1 — Telemetry pipeline
# IoT Thing, X.509 certificate, IoT policy, Timestream, rule
###############################################################

# ---- Timestream -------------------------------------------------

resource "aws_timestreamwrite_database" "iot_room" {
  database_name = "iot_room"
}

resource "aws_timestreamwrite_table" "telemetry" {
  database_name = aws_timestreamwrite_database.iot_room.database_name
  table_name    = "telemetry"

  retention_properties {
    memory_store_retention_period_in_hours  = var.timestream_memory_hours
    magnetic_store_retention_period_in_days = var.timestream_magnetic_days
  }
}

# ---- IoT Thing + certificate -----------------------------------

resource "aws_iot_thing" "room1" {
  name = var.device_id
}

resource "aws_iot_certificate" "room1" {
  active = true
}

resource "aws_iot_thing_principal_attachment" "device" {
  principal = aws_iot_certificate.room1.arn
  thing     = aws_iot_thing.room1.name
}

# ---- IoT policy (used by all phases) ---------------------------
# Scoped via ${iot:Connection.Thing.ThingName} so the same policy
# attached to multiple certs only lets each device touch its own
# topics and shadow.

resource "aws_iot_policy" "device" {
  name = "${var.project_name}-device-policy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "iot:Connect"
        Resource = "arn:aws:iot:${local.region}:${local.account_id}:client/$${iot:Connection.Thing.ThingName}"
      },
      {
        Effect = "Allow"
        Action = [
          "iot:Publish",
          "iot:Receive"
        ]
        Resource = [
          "arn:aws:iot:${local.region}:${local.account_id}:topic/home/$${iot:Connection.Thing.ThingName}/*",
          "arn:aws:iot:${local.region}:${local.account_id}:topic/$aws/things/$${iot:Connection.Thing.ThingName}/shadow/*",
          "arn:aws:iot:${local.region}:${local.account_id}:topic/$aws/things/$${iot:Connection.Thing.ThingName}/jobs/*"
        ]
      },
      {
        Effect = "Allow"
        Action = "iot:Subscribe"
        Resource = [
          "arn:aws:iot:${local.region}:${local.account_id}:topicfilter/home/$${iot:Connection.Thing.ThingName}/*",
          "arn:aws:iot:${local.region}:${local.account_id}:topicfilter/$aws/things/$${iot:Connection.Thing.ThingName}/shadow/*",
          "arn:aws:iot:${local.region}:${local.account_id}:topicfilter/$aws/things/$${iot:Connection.Thing.ThingName}/jobs/*"
        ]
      }
    ]
  })
}

resource "aws_iot_policy_attachment" "device" {
  policy = aws_iot_policy.device.name
  target = aws_iot_certificate.room1.arn
}

# ---- IAM role: IoT Rule → Timestream ----------------------------

resource "aws_iam_role" "iot_to_timestream" {
  name = "${var.project_name}-iot-timestream-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "iot.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "iot_to_timestream" {
  name = "timestream-write"
  role = aws_iam_role.iot_to_timestream.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "timestream:WriteRecords",
        "timestream:DescribeEndpoints"
      ]
      Resource = "*"
    }]
  })
}

# ---- IoT Rule: route telemetry → Timestream --------------------

resource "aws_iot_topic_rule" "telemetry_to_timestream" {
  name        = "${local.name_underscored}_telemetry_to_timestream"
  enabled     = true
  sql         = "SELECT * FROM 'home/+/telemetry'"
  sql_version = "2016-03-23"

  timestream {
    database_name = aws_timestreamwrite_database.iot_room.database_name
    table_name    = aws_timestreamwrite_table.telemetry.table_name
    role_arn      = aws_iam_role.iot_to_timestream.arn

    dimension {
      name  = "device_id"
      value = "$${deviceId}"
    }
  }
}

# ---- Endpoint discovery (output uses this) ---------------------

data "aws_iot_endpoint" "ats" {
  endpoint_type = "iot:Data-ATS"
}
