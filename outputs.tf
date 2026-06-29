###############################################################
# Phase 1 outputs — needed for firmware secrets.h
###############################################################

output "iot_endpoint" {
  description = "AWS IoT MQTT-ATS endpoint (paste into AWS_ENDPOINT in secrets.h)"
  value       = data.aws_iot_endpoint.ats.endpoint_address
}

output "device_id" {
  description = "Thing name / MQTT client ID for the ESP8266"
  value       = aws_iot_thing.room1.name
}

output "device_certificate_pem" {
  description = "Device X.509 certificate PEM (paste into DEVICE_CERT in secrets.h)"
  value       = aws_iot_certificate.room1.certificate_pem
  sensitive   = true
}

output "device_private_key" {
  description = "Device private key (paste into DEVICE_KEY in secrets.h)"
  value       = aws_iot_certificate.room1.private_key
  sensitive   = true
}

output "timestream_database" {
  value = aws_timestreamwrite_database.iot_room.database_name
}

output "timestream_table" {
  value = aws_timestreamwrite_table.telemetry.table_name
}

###############################################################
# Phase 2 outputs
###############################################################

output "alert_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

###############################################################
# Phase 3 outputs — needed for dashboard config.ts
###############################################################

output "cognito_user_pool_id" {
  value = aws_cognito_user_pool.dashboard.id
}

output "cognito_user_pool_client_id" {
  value = aws_cognito_user_pool_client.dashboard.id
}

output "api_endpoint" {
  description = "Base URL for the dashboard API (paste into dashboard config.apiBase)"
  value       = aws_apigatewayv2_api.room_api.api_endpoint
}

output "dashboard_bucket" {
  description = "S3 bucket to sync the built React app into"
  value       = aws_s3_bucket.dashboard.bucket
}

output "dashboard_url" {
  description = "Open this URL on your phone after `npm run build && aws s3 sync ./dist s3://...`"
  value       = "https://${aws_cloudfront_distribution.dashboard.domain_name}"
}

output "cloudfront_distribution_id" {
  description = "Use with `aws cloudfront create-invalidation` after re-deploying"
  value       = aws_cloudfront_distribution.dashboard.id
}

output "dashboard_temp_password" {
  description = "Initial Cognito password — you'll be forced to change it on first sign-in"
  value       = random_password.admin_temp.result
  sensitive   = true
}

###############################################################
# Phase 5 outputs
###############################################################

output "firmware_bucket" {
  description = "Upload firmware .bin files here for OTA jobs"
  value       = aws_s3_bucket.firmware.bucket
}
