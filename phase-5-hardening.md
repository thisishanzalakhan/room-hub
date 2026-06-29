# Phase 5 — Hardening

> **Goal:** Take the project from "hobby project that works" to "thing I trust running in my house indefinitely." Over-the-air firmware updates, security auditing with Device Defender, structured logging, CloudWatch dashboards and alarms, secrets management, backups, and cost controls.

**Estimated time:** 6–10 hours, spread across multiple sessions.

**Success criteria**

- [ ] You can update ESP8266 firmware without plugging in a USB cable
- [ ] Device Defender audits run automatically and flag misconfigurations
- [ ] CloudWatch dashboard shows device health, alert volume, API latency at a glance
- [ ] Alarms notify you when things break (Lambda errors, Timestream throttles, device offline)
- [ ] Device-side secrets are not hardcoded in firmware that you check into git
- [ ] You have a documented recovery plan if AWS resources are accidentally deleted

---

## 1. OTA firmware updates via AWS IoT Jobs

The goal: build a `.bin` on your laptop, upload it to S3, create a Job, and the ESP8266 fetches and installs it on the next check-in. No USB cable.

### 1.1 How it works

- **AWS IoT Jobs** are work items you assign to one or more Things. A job has a JSON document describing what to do.
- The device subscribes to job topics, receives notifications, downloads the firmware from a pre-signed S3 URL, flashes it, reboots, and reports the new version.
- Failed jobs can be retried or rolled back.

### 1.2 Firmware bucket

```bash
aws s3 mb s3://room-firmware-yourname --region REGION
```

Block public access — devices fetch via pre-signed URLs.

### 1.3 IAM role for IoT Jobs presigned URLs

Create role `iot-job-s3-role`:

Trust:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "iot.amazonaws.com" },
    "Action": "sts:AssumeRole"
  }]
}
```

Inline policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::room-firmware-yourname/*"
  }]
}
```

### 1.4 ArduinoOTA vs Jobs

There are two ways to do OTA on ESP8266:

| Approach | Pros | Cons |
|---|---|---|
| `ArduinoOTA` library (local Wi-Fi push) | Trivial setup, no AWS plumbing | Only works on the same LAN, no version tracking, no rollback |
| AWS IoT Jobs + HTTP download from S3 | Works anywhere, versioned, rollback-capable | More code, more services to set up |

For Phase 5 we'll do Jobs. The library `ESPhttpUpdate` from the ESP8266 core handles the actual download and flash.

### 1.5 Firmware-side OTA code

```cpp
#include <ESP8266httpUpdate.h>

#define JOB_NOTIFY_TOPIC      "$aws/things/" DEVICE_ID "/jobs/notify-next"
#define JOB_GET_TOPIC         "$aws/things/" DEVICE_ID "/jobs/$next/get"
#define JOB_GET_ACCEPTED      "$aws/things/" DEVICE_ID "/jobs/$next/get/accepted"
#define JOB_UPDATE_TOPIC_FMT  "$aws/things/" DEVICE_ID "/jobs/%s/update"

const char* FIRMWARE_VERSION = "1.3.0";

void subscribeJobs() {
  mqtt.subscribe(JOB_NOTIFY_TOPIC, 1);
  mqtt.subscribe(JOB_GET_ACCEPTED, 1);
  mqtt.publish(JOB_GET_TOPIC, "");  // request any pending job on boot
}

void onJobNotification(const char* payload, unsigned int length) {
  StaticJsonDocument<1024> doc;
  if (deserializeJson(doc, payload, length)) return;

  // job document looks like:
  // { "execution": { "jobId": "...", "jobDocument": { "url": "https://...", "version": "1.3.0", "sha256": "..." } } }
  JsonObject ex = doc["execution"];
  if (ex.isNull()) return;

  const char* jobId   = ex["jobId"];
  const char* url     = ex["jobDocument"]["url"];
  const char* version = ex["jobDocument"]["version"];

  if (strcmp(version, FIRMWARE_VERSION) == 0) {
    reportJobStatus(jobId, "SUCCEEDED", "already on this version");
    return;
  }

  reportJobStatus(jobId, "IN_PROGRESS", "downloading");

  // Set certificate fingerprint or use insecure (BearSSL on ESP8266)
  BearSSL::WiFiClientSecure secureClient;
  secureClient.setTrustAnchors(&rootCA);  // S3 cert chain
  secureClient.setBufferSizes(1024, 1024);

  ESPhttpUpdate.setLedPin(LED_BUILTIN, LOW);
  auto result = ESPhttpUpdate.update(secureClient, url);

  if (result == HTTP_UPDATE_OK) {
    reportJobStatus(jobId, "SUCCEEDED", "flashed, rebooting");
    delay(500);
    ESP.restart();
  } else {
    reportJobStatus(jobId, "FAILED",
                    ESPhttpUpdate.getLastErrorString().c_str());
  }
}

void reportJobStatus(const char* jobId, const char* status, const char* detail) {
  char topic[160];
  snprintf(topic, sizeof(topic), JOB_UPDATE_TOPIC_FMT, jobId);

  StaticJsonDocument<256> doc;
  doc["status"] = status;
  doc["statusDetails"]["detail"] = detail;
  doc["statusDetails"]["version"] = FIRMWARE_VERSION;

  char buf[256];
  size_t n = serializeJson(doc, buf);
  mqtt.publish(topic, buf, n);
}
```

Hook it into the existing MQTT callback:

```cpp
void onMqttMessage(char* topic, byte* payload, unsigned int length) {
  if (strstr(topic, "/jobs/notify-next") || strstr(topic, "/jobs/$next/get/accepted")) {
    onJobNotification((const char*) payload, length);
  } else if (strstr(topic, "/shadow/update/delta")) {
    onShadowDelta(topic, payload, length);
  }
  // ...
}
```

### 1.6 Update the IoT policy

Add Jobs permissions to `room1-policy`:

```json
{
  "Effect": "Allow",
  "Action": [ "iot:Publish", "iot:Receive", "iot:Subscribe" ],
  "Resource": [
    "arn:aws:iot:REGION:ACCOUNT_ID:topic/$aws/things/${iot:Connection.Thing.ThingName}/jobs/*",
    "arn:aws:iot:REGION:ACCOUNT_ID:topicfilter/$aws/things/${iot:Connection.Thing.ThingName}/jobs/*"
  ]
}
```

### 1.7 Publishing a new firmware

```bash
# Build .bin in Arduino IDE: Sketch → Export Compiled Binary
aws s3 cp room-hub.ino.bin s3://room-firmware-yourname/v1.3.0/room-hub.bin

# Create presigned URL (valid 24h)
URL=$(aws s3 presign s3://room-firmware-yourname/v1.3.0/room-hub.bin --expires-in 86400)

# Create the job
aws iot create-job \
  --job-id room-hub-v130 \
  --targets arn:aws:iot:REGION:ACCOUNT_ID:thing/room1 \
  --document "{\"url\":\"$URL\",\"version\":\"1.3.0\"}" \
  --target-selection SNAPSHOT
```

Watch progress:

```bash
aws iot describe-job-execution --job-id room-hub-v130 --thing-name room1
```

### 1.8 Safety tips

- **Always test on a dev device first.** Bricked firmware is harder to recover than just plugging in a USB cable, ironically.
- **Embed version in firmware**, log it on boot, report in shadow. You want a clear way to confirm what's running.
- **Don't update during high-temp or low-battery conditions** if you ever go battery-powered.
- Consider a watchdog timer that reverts to a known-good partition if the new firmware doesn't connect within 60s — out of scope here but a real-world hardening step.

---

## 2. AWS IoT Device Defender

Device Defender audits your IoT setup for security anti-patterns and detects anomalous device behavior.

### 2.1 Enable audit

Console: **AWS IoT → Defend → Audit → Audit configurations → Manage audit**.

Enable these checks (all are free for the first audit per month):

- Authenticated Cognito role overly permissive
- CA certificate expiring
- Conflicting client IDs
- Device certificate expiring
- Device certificate key quality (e.g., short keys)
- Device certificate shared by multiple devices
- IoT policies overly permissive
- IoT role alias overly permissive
- Logging disabled
- Revoked CA certificate still active
- Revoked device certificate still active
- Unauthenticated Cognito role overly permissive

Schedule: daily.

Add SNS notification when findings are non-compliant — reuse the `room-alerts` topic from Phase 2 or create `room-security-alerts`.

### 2.2 Address common findings

- **Policy overly permissive** — your Phase 1 policy used `${iot:Connection.Thing.ThingName}` variables, which is good. If you have any policies with `Resource: "*"`, tighten them.
- **Device certificate expiring** — set a calendar reminder; rotate before expiry.

### 2.3 Detect (optional)

Detect monitors *runtime* behavior — message rates, byte volumes, source IPs. Set up a security profile with metrics like:

- `aws:num-messages-sent` between 10 and 1000 over a 5-minute window
- `aws:num-connection-attempts` < 10/hour
- `aws:source-ip` only from your home IP range (skip if dynamic)

Anomalies route to SNS.

This catches a compromised device that suddenly starts spamming or connecting from elsewhere.

---

## 3. CloudWatch observability

### 3.1 Dashboard

Console: **CloudWatch → Dashboards → Create dashboard** (`room-hub`). Add these widgets:

| Widget | Metric source | Why |
|---|---|---|
| IoT messages/min | `AWS/IoT` namespace, `Connect.Success`, `PublishIn.Success` | Device health |
| Timestream write errors | `AWS/Timestream`, `UserErrors`, `SystemErrors` for table `telemetry` | Pipeline health |
| API Gateway 5xx | `AWS/ApiGateway` 5xx count for your API | Backend health |
| API Gateway latency (p50/p99) | Latency metric | UX |
| Lambda errors | `AWS/Lambda` Errors for each function | Backend health |
| Lambda duration p99 | Duration metric, p99 statistic | Cost + UX |
| SNS publishes | `AWS/SNS` NumberOfMessagesPublished by topic | Alert volume sanity check |
| CloudFront 4xx | `AWS/CloudFront` 4xxErrorRate | Frontend errors |

### 3.2 Custom application metrics

Add metric filters on Lambda log groups to count business events:

```bash
aws logs put-metric-filter \
  --log-group-name /aws/lambda/query-room-data \
  --filter-name dashboard-loads \
  --filter-pattern '"dashboard_load"' \
  --metric-transformations \
      metricName=DashboardLoads,metricNamespace=RoomHub,metricValue=1
```

In your Lambda, log a structured event when a dashboard query comes in:

```python
print(json.dumps({"event": "dashboard_load", "device": device, "window": window}))
```

### 3.3 Alarms

Critical alarms (route to SNS `room-alerts`):

- **Lambda errors > 0 over 5 min** for each function
- **API Gateway 5xx > 1% over 5 min**
- **Timestream UserErrors > 0** (usually means write rejected — bad payload or schema drift)
- **No messages from device in 10 min** (use a metric math expression on `PublishIn.Success` count)
- **AWS bill > $10/month** (CloudWatch billing alarm — see section 6)

Example alarm:

```bash
aws cloudwatch put-metric-alarm \
  --alarm-name room-hub-lambda-errors \
  --metric-name Errors --namespace AWS/Lambda \
  --statistic Sum --period 300 --threshold 0 \
  --comparison-operator GreaterThanThreshold \
  --evaluation-periods 1 \
  --dimensions Name=FunctionName,Value=query-room-data \
  --alarm-actions arn:aws:sns:REGION:ACCOUNT_ID:room-alerts \
  --treat-missing-data notBreaching
```

### 3.4 Log retention

By default CloudWatch log groups retain forever. Set sensible retention:

```bash
for lg in /aws/lambda/query-room-data /aws/lambda/update-room-shadow /aws/iot/AWSIotLogsV2; do
  aws logs put-retention-policy --log-group-name $lg --retention-in-days 14
done
```

Two weeks is plenty for debugging; longer just costs money.

---

## 4. Structured logging

Replace `print("foo:", x)` with JSON logs everywhere. CloudWatch Logs Insights queries get easy.

```python
import json, logging
log = logging.getLogger()
log.setLevel(logging.INFO)

def jlog(event, **kwargs):
    log.info(json.dumps({"event": event, **kwargs}))
```

Query example in CloudWatch Logs Insights:

```
fields @timestamp, event, device, window
| filter event = "dashboard_load"
| stats count() by device, bin(1h)
```

Same pattern in firmware Serial output (not collected by AWS, but useful when debugging via USB):

```cpp
void slog(const char* event, const char* k = "", const char* v = "") {
  Serial.printf("{\"t\":%lu,\"event\":\"%s\"", millis(), event);
  if (k[0]) Serial.printf(",\"%s\":\"%s\"", k, v);
  Serial.println("}");
}
```

---

## 5. Secrets and config hygiene

### 5.1 What's currently in your firmware

Phase 1 had `secrets.h` with WiFi credentials and an embedded device certificate + private key. The private key especially must never be checked into a public git repository.

### 5.2 Practical layout

- `.gitignore` includes `secrets.h` and `certs/` — always
- Keep a `secrets.example.h` checked in as a template
- Store actual certs and keys in a password manager (1Password, Bitwarden) — they're as sensitive as a password

### 5.3 AWS-side secrets

- **AWS Systems Manager Parameter Store** (free for standard parameters) for Lambda env values like SNS topic ARNs, table names, thresholds.
- **AWS Secrets Manager** for things that genuinely need rotation (API keys to third-party services, database creds). $0.40/month per secret, so use selectively.

Refactor Lambdas to read non-secret config from Parameter Store on cold start:

```python
import boto3, os, json
ssm = boto3.client("ssm")
def _param(name):
    return ssm.get_parameter(Name=name)["Parameter"]["Value"]

THRESHOLD_CO2 = int(_param("/room-hub/thresholds/co2"))
```

Permission:

```json
{
  "Effect": "Allow",
  "Action": "ssm:GetParameter",
  "Resource": "arn:aws:ssm:REGION:ACCOUNT_ID:parameter/room-hub/*"
}
```

Now you can change thresholds without redeploying Lambda code.

### 5.4 Certificate rotation

X.509 device certificates last for years by default but eventually expire. Build a rotation plan:

1. Generate a new certificate (`aws iot create-keys-and-certificate`)
2. Attach the existing policy to it
3. Push the new cert to the device via an IoT Job (it writes to LittleFS or SPIFFS, then reboots)
4. Old cert remains active until you confirm the new one works
5. Deactivate and detach the old cert

This is a serious chunk of work; defer until you actually need it. Just track expiry in your CloudWatch dashboard.

---

## 6. Cost controls

### 6.1 Budget alert

```bash
aws budgets create-budget \
  --account-id ACCOUNT_ID \
  --budget '{
    "BudgetName": "room-hub-monthly",
    "BudgetLimit": {"Amount": "10", "Unit": "USD"},
    "TimeUnit": "MONTHLY",
    "BudgetType": "COST"
  }' \
  --notifications-with-subscribers '[{
    "Notification": {"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":80},
    "Subscribers":[{"SubscriptionType":"EMAIL","Address":"you@example.com"}]
  }]'
```

Alerts at 80% of $10/month → $8. Catches runaway costs early.

### 6.2 Things to watch

- **Timestream queries** are charged per GB scanned. Don't run `SELECT *` over weeks of data — always `WHERE time > ago(24h)` or equivalent.
- **CloudFront** egress is the easiest thing to accidentally make expensive. Set a viewer geo-restriction if you only need it from one country.
- **Lambda + API Gateway** is essentially free at your scale, but a bug that hammers the API in an infinite loop will burn through requests fast. The alarm on Lambda errors is your safety net.
- **IoT Core debug logging** — fine for short troubleshooting, expensive if left on.

---

## 7. Backups and recovery

Most of this stack is recreatable from code, with two exceptions:

1. **Timestream data** — historical sensor readings. If you delete the table, it's gone.
2. **Device certificates and Cognito users** — losing the cert bricks the device until you generate a new one and flash it.

### 7.1 Timestream export

Run a daily Lambda that exports the last 24h of Timestream to S3 as Parquet. Or use Timestream's built-in **scheduled queries** to materialize rolled-up summaries into a separate table with longer magnetic retention.

Simplest version:

```python
# scheduled Lambda, daily
sql = """
  UNLOAD (SELECT * FROM "iot_room"."telemetry"
          WHERE time > ago(1d) AND time < ago(0d))
  TO 's3://room-backup-yourname/telemetry/'
  WITH (format='parquet', compression='gzip',
        partitioned_by=ARRAY['device_id'])
"""
ts.query(QueryString=sql)
```

### 7.2 Infrastructure as code

Even if you set everything up in the console, write it down. Either:

- **CloudFormation / SAM** — AWS-native, declarative
- **Terraform** — multi-cloud-friendly, larger ecosystem
- **CDK** — TypeScript/Python, generates CloudFormation

Pick one and migrate gradually. Phase 5 is a fine time to start; convert one service at a time. The first one you convert teaches you the most.

### 7.3 Disaster recovery runbook

A one-page markdown doc in the repo:

- "If the device certificate is compromised: revoke in console, generate new, flash via USB"
- "If Timestream is accidentally deleted: re-create, restore from S3 backup, replay if needed"
- "If the AWS account is locked: where the root-account recovery info is stored"

You won't need it often, but when you do, you'll be glad it's not all in your head.

---

## 8. What you learned

- OTA firmware updates with AWS IoT Jobs end-to-end
- Security auditing with IoT Device Defender
- CloudWatch dashboards, metric filters from Lambda logs, alarms
- Structured JSON logging and Logs Insights queries
- Parameter Store vs Secrets Manager and when to use each
- Budget alarms and cost controls
- The basics of disaster recovery thinking for a hobby production system

## 9. Cost

- IoT Jobs: $0.0025 per execution — pennies/month
- Device Defender Audit: free first audit per month, $0.0011 per check after
- Device Defender Detect: $0.011 per device per month if you enable it
- CloudWatch alarms: $0.10 per alarm/month (you'll have ~6–10, so ~$1/month)
- CloudWatch dashboards: first 3 free, $3 each after
- Parameter Store standard parameters: free
- Secrets Manager: $0.40/month per secret (avoid unless needed)

**Total Phase 5 incremental: ~$1–3/month.**

---

## 10. After Phase 5

You're done with the core build. Possible extensions:

- **More rooms.** The topic structure `home/<deviceId>/...` already supports multiple devices. Add a second ESP8266, give it a different Thing name, the same firmware works.
- **Automation rules.** "If no motion for 30 min and lights are on, turn them off." This is where AWS IoT Events shines — full state machine logic.
- **Voice control.** Alexa Skills Kit or Google Assistant via an additional Lambda that proxies into your shadow API.
- **HomeKit / Matter bridge.** Run a homebridge instance on a Raspberry Pi that mirrors your AWS shadow into HomeKit.
- **Energy monitoring.** Add a CT clamp via ADS1115 → measure room power draw → store in Timestream → bill yourself.

But the right next step is usually: **stop adding features and live with it for a few weeks.** You'll find out what's actually broken in real use, and that's what to fix next.
