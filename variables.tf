variable "project_name" {
  description = "Name prefix used on every resource"
  type        = string
  default     = "room-hub"
}

variable "aws_region" {
  description = "AWS region (must have IoT Core + Timestream)"
  type        = string
  default     = "us-east-1"
}

variable "device_id" {
  description = "Logical ID / Thing name for the primary ESP8266"
  type        = string
  default     = "room1"
}

variable "alert_email" {
  description = "Email subscribed to the SNS alerts topic"
  type        = string
}

variable "dashboard_admin_email" {
  description = "Email of the initial Cognito user for the dashboard"
  type        = string
}

variable "thresholds" {
  description = "Alert thresholds (used inline in the IoT Rule SQL)"
  type = object({
    temp_high     = number
    temp_low      = number
    humidity_high = number
    humidity_low  = number
  })
  default = {
    temp_high     = 30
    temp_low      = 10
    humidity_high = 70
    humidity_low  = 25
  }
}

variable "timestream_memory_hours" {
  description = "Timestream memory store retention (hours)"
  type        = number
  default     = 12
}

variable "timestream_magnetic_days" {
  description = "Timestream magnetic store retention (days)"
  type        = number
  default     = 30
}

variable "monthly_budget_usd" {
  description = "Budget threshold in USD; alert fires at 80% of this"
  type        = number
  default     = 10
}

variable "log_retention_days" {
  description = "CloudWatch log retention for Lambda log groups"
  type        = number
  default     = 14
}
