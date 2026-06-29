# Terraform setup for the IoT Room Hub

Provisions all AWS infrastructure for Phases 1–5 in code. Run `terraform apply` once and the entire backend exists; tear it all down with `terraform destroy`.

## What this manages (and what it doesn't)

**Managed by Terraform:**

- IoT Thing, device certificate, IoT policy, attachments
- Timestream database + table
- All IoT Rules (telemetry, alerts) + their IAM roles
- SNS topic + email subscription
- Cognito User Pool + app client + initial admin user
- Lambda functions (code packaged via `archive_file`) + IAM roles
- API Gateway HTTP API + JWT authorizer + routes
- S3 buckets (dashboard, firmware) + bucket policies
- CloudFront distribution with OAC
- IoT Device Defender audit + role
- CloudWatch alarms, log retention
- AWS Budget alarm

**Stays imperative:**

- Lambda Python source — lives in `lambdas/*/index.py`, Terraform packages it
- Frontend React build — `npm run build && aws s3 sync` after Terraform creates the bucket
- ESP8266 firmware — Arduino IDE compile + flash
- Creating an IoT Job for OTA — typically a one-off `aws iot create-job` call per firmware release; could be Terraformed but rarely is

## Prerequisites

- Terraform >= 1.5
- AWS CLI configured with credentials that have admin or sufficient IAM
- Python 3.12 (for the Lambda code Terraform packages)

## Files

```
terraform/
├── versions.tf              # Provider version pins
├── variables.tf             # Inputs (region, email, thresholds, …)
├── main.tf                  # Provider config + common locals
├── outputs.tf               # Endpoint, cert, dashboard URL, etc.
├── phase1-iot-core.tf       # Thing, cert, policy, Timestream, rule
├── phase2-alerts.tf         # SNS, alert rule, IAM
├── phase3-dashboard.tf      # Cognito, Lambda, API GW, S3, CloudFront
├── phase4-control.tf        # Shadow Lambda + API routes
├── phase5-hardening.tf      # OTA bucket, Device Defender, alarms, budget
├── lambdas/
│   ├── query-data/index.py
│   └── update-shadow/index.py
└── .gitignore
```

Each `phaseN-*.tf` corresponds to the same-numbered Markdown doc; refer to the doc for context, use the `.tf` to actually create the resources.

## Quick start

```bash
cd terraform/

terraform init

# review what'll be created
terraform plan \
  -var "alert_email=you@example.com" \
  -var "dashboard_admin_email=you@example.com"

terraform apply \
  -var "alert_email=you@example.com" \
  -var "dashboard_admin_email=you@example.com"
```

Or create a `terraform.tfvars` file (gitignored):

```hcl
aws_region            = "us-east-1"
alert_email           = "you@example.com"
dashboard_admin_email = "you@example.com"
```

Then just `terraform apply`.

## Getting the values you need afterward

```bash
# IoT endpoint — paste into firmware secrets.h
terraform output iot_endpoint

# Device certificate (mark each as -raw to strip quoting)
terraform output -raw device_certificate_pem > ../firmware/certs/cert.pem
terraform output -raw device_private_key     > ../firmware/certs/key.pem
chmod 600 ../firmware/certs/*

# Dashboard temp password (for first Cognito sign-in)
terraform output -raw dashboard_temp_password

# Cognito + API IDs for the dashboard frontend config
terraform output cognito_user_pool_id
terraform output cognito_user_pool_client_id
terraform output api_endpoint
terraform output dashboard_url
```

## Phasing your apply

If you want to roll out one phase at a time (matching the docs), use `-target` for the first pass:

```bash
# Phase 1 only
terraform apply -target=aws_timestreamwrite_table.telemetry \
                -target=aws_iot_topic_rule.telemetry_to_timestream \
                -target=aws_iot_thing_principal_attachment.device \
                -target=aws_iot_policy_attachment.device
```

In practice, after Phase 1 works once, just `apply` the whole thing — Terraform won't re-create existing resources.

## State

Default config uses local state (`terraform.tfstate` in this directory). For a personal project that's fine. If you want remote state with locking:

```hcl
# main.tf
terraform {
  backend "s3" {
    bucket = "yourname-tfstate"
    key    = "iot-room-hub/terraform.tfstate"
    region = "us-east-1"
  }
}
```

Create the bucket separately first (don't manage it in this same state file).

## Sensitive outputs

`device_private_key` and `dashboard_temp_password` are marked sensitive. They won't show in `terraform output` without `-raw`, and they won't appear in plan/apply logs. They **do** sit in your `terraform.tfstate` file in plaintext — keep that file safe (don't commit it; use the remote state backend if you have any concern).

## Common gotchas

- **Cognito email**: confirm the email subscription to SNS after first `apply` — you'll get a confirmation email; click the link or you won't receive alerts.
- **CloudFront takes 5–15 min** to propagate after creation. The dashboard URL won't work immediately.
- **Lambda code changes**: editing `lambdas/*/index.py` and running `apply` re-zips and redeploys. The `source_code_hash` triggers it automatically.
- **Destroying**: `terraform destroy` will wipe Timestream data and S3 contents. Empty the firmware bucket manually first if Terraform refuses to delete it (versioning + objects).
- **Region**: must have both IoT Core and Timestream. `us-east-1`, `us-west-2`, `eu-west-1`, `eu-central-1`, `ap-southeast-2` are safe choices.
