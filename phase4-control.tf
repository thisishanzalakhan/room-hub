###############################################################
# Phase 4 — Control plane
# Lambda that updates and reads the device shadow,
# additional routes on the existing API Gateway
###############################################################

data "archive_file" "update_shadow_zip" {
  type        = "zip"
  source_dir  = "${path.module}/lambdas/update-shadow"
  output_path = "${path.module}/build/update-shadow.zip"
}

resource "aws_iam_role" "update_shadow" {
  name = "${var.project_name}-update-shadow-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "update_shadow" {
  name = "shadow-and-logs"
  role = aws_iam_role.update_shadow.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "iot:UpdateThingShadow",
          "iot:GetThingShadow"
        ]
        Resource = "arn:aws:iot:${local.region}:${local.account_id}:thing/${var.device_id}"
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

resource "aws_lambda_function" "update_shadow" {
  function_name    = "${var.project_name}-update-shadow"
  filename         = data.archive_file.update_shadow_zip.output_path
  source_code_hash = data.archive_file.update_shadow_zip.output_base64sha256
  handler          = "index.lambda_handler"
  runtime          = "python3.12"
  role             = aws_iam_role.update_shadow.arn
  timeout          = 10
  memory_size      = 256

  environment {
    variables = {
      THING_NAME = var.device_id
    }
  }
}

# ---- API Gateway routes — reuse api + authorizer from Phase 3 --

resource "aws_apigatewayv2_integration" "update_shadow" {
  api_id                 = aws_apigatewayv2_api.room_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.update_shadow.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "control_get" {
  api_id             = aws_apigatewayv2_api.room_api.id
  route_key          = "GET /control"
  target             = "integrations/${aws_apigatewayv2_integration.update_shadow.id}"
  authorization_type = "JWT"
  authorizer_id      = aws_apigatewayv2_authorizer.cognito.id
}

resource "aws_apigatewayv2_route" "control_post" {
  api_id             = aws_apigatewayv2_api.room_api.id
  route_key          = "POST /control"
  target             = "integrations/${aws_apigatewayv2_integration.update_shadow.id}"
  authorization_type = "JWT"
  authorizer_id      = aws_apigatewayv2_authorizer.cognito.id
}

resource "aws_lambda_permission" "api_invoke_update_shadow" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.update_shadow.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.room_api.execution_arn}/*/*"
}
