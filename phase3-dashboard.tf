###############################################################
# Phase 3 — Dashboard
# Cognito User Pool, query-data Lambda, API Gateway HTTP API,
# S3 static hosting + CloudFront with Origin Access Control
###############################################################

# ====== Cognito ===============================================

resource "aws_cognito_user_pool" "dashboard" {
  name                     = "${var.project_name}-users"
  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  password_policy {
    minimum_length    = 8
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = false
  }

  admin_create_user_config {
    # This is your private dashboard — don't allow public signup.
    allow_admin_create_user_only = true
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }
}

resource "aws_cognito_user_pool_client" "dashboard" {
  name            = "${var.project_name}-dashboard"
  user_pool_id    = aws_cognito_user_pool.dashboard.id
  generate_secret = false # public client (runs in browser)

  explicit_auth_flows = [
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH"
  ]

  prevent_user_existence_errors = "ENABLED"
}

# Initial admin user — you'll get a temp password from terraform output

resource "random_password" "admin_temp" {
  length           = 16
  special          = true
  override_special = "!@#$%^&*"
}

resource "aws_cognito_user" "admin" {
  user_pool_id = aws_cognito_user_pool.dashboard.id
  username     = var.dashboard_admin_email

  attributes = {
    email          = var.dashboard_admin_email
    email_verified = true
  }

  temporary_password = random_password.admin_temp.result
  message_action     = "SUPPRESS"

  # Forced to change password on first login.
}

# ====== Lambda: query-data ====================================

data "archive_file" "query_data_zip" {
  type        = "zip"
  source_dir  = "${path.module}/lambdas/query-data"
  output_path = "${path.module}/build/query-data.zip"
}

resource "aws_iam_role" "query_data" {
  name = "${var.project_name}-query-data-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "query_data" {
  name = "timestream-and-logs"
  role = aws_iam_role.query_data.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "timestream:Select",
          "timestream:DescribeEndpoints",
          "timestream:DescribeTable",
          "timestream:ListMeasures"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_lambda_function" "query_data" {
  function_name    = "${var.project_name}-query-data"
  filename         = data.archive_file.query_data_zip.output_path
  source_code_hash = data.archive_file.query_data_zip.output_base64sha256
  handler          = "index.lambda_handler"
  runtime          = "python3.12"
  role             = aws_iam_role.query_data.arn
  timeout          = 10
  memory_size      = 512

  environment {
    variables = {
      TS_DB    = aws_timestreamwrite_database.iot_room.database_name
      TS_TABLE = aws_timestreamwrite_table.telemetry.table_name
    }
  }
}

# ====== API Gateway HTTP API ==================================

resource "aws_apigatewayv2_api" "room_api" {
  name          = "${var.project_name}-api"
  protocol_type = "HTTP"

  cors_configuration {
    # Tighten to your CloudFront URL once you have it — but you
    # don't know it yet at first apply, so leave wildcard initially.
    allow_origins = ["*"]
    allow_methods = ["GET", "POST", "OPTIONS"]
    allow_headers = ["content-type", "authorization"]
    max_age       = 3600
  }
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.room_api.id
  name        = "$default"
  auto_deploy = true
}

resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.room_api.id
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]
  name             = "cognito-jwt"

  jwt_configuration {
    audience = [aws_cognito_user_pool_client.dashboard.id]
    issuer   = "https://cognito-idp.${local.region}.amazonaws.com/${aws_cognito_user_pool.dashboard.id}"
  }
}

resource "aws_apigatewayv2_integration" "query_data" {
  api_id                 = aws_apigatewayv2_api.room_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.query_data.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "data" {
  api_id             = aws_apigatewayv2_api.room_api.id
  route_key          = "GET /data"
  target             = "integrations/${aws_apigatewayv2_integration.query_data.id}"
  authorization_type = "JWT"
  authorizer_id      = aws_apigatewayv2_authorizer.cognito.id
}

resource "aws_lambda_permission" "api_invoke_query_data" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.query_data.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.room_api.execution_arn}/*/*"
}

# ====== Dashboard hosting (S3 + CloudFront) ===================

resource "aws_s3_bucket" "dashboard" {
  bucket = "${var.project_name}-dashboard-${local.account_id}"
}

resource "aws_s3_bucket_public_access_block" "dashboard" {
  bucket                  = aws_s3_bucket.dashboard.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudfront_origin_access_control" "dashboard" {
  name                              = "${var.project_name}-dashboard-oac"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_distribution" "dashboard" {
  enabled             = true
  default_root_object = "index.html"
  price_class         = "PriceClass_100" # NA + EU only — cheapest

  origin {
    domain_name              = aws_s3_bucket.dashboard.bucket_regional_domain_name
    origin_id                = "s3-dashboard"
    origin_access_control_id = aws_cloudfront_origin_access_control.dashboard.id
  }

  default_cache_behavior {
    target_origin_id       = "s3-dashboard"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true

    # AWS managed policy: CachingOptimized
    cache_policy_id = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  }

  # SPA fallback — any unknown path returns index.html so React Router works
  custom_error_response {
    error_code         = 403
    response_code      = 200
    response_page_path = "/index.html"
  }
  custom_error_response {
    error_code         = 404
    response_code      = 200
    response_page_path = "/index.html"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

resource "aws_s3_bucket_policy" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowCloudFrontRead"
      Effect    = "Allow"
      Principal = { Service = "cloudfront.amazonaws.com" }
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.dashboard.arn}/*"
      Condition = {
        StringEquals = {
          "AWS:SourceArn" = aws_cloudfront_distribution.dashboard.arn
        }
      }
    }]
  })
}
