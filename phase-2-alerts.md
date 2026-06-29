# Phase 2 — Alerts

> **Goal:** Get notified when room conditions go out of bounds. Email (and optionally SMS or push) when temperature spikes, humidity goes out of range, or the device goes silent. Optionally use AWS IoT Events to detect stateful patterns ("temp above 30°C for 5+ minutes" rather than a single spike).

**Estimated time:** 2–3 hours.

**Success criteria**

- [ ] Email arrives within seconds when sensor values cross configured thresholds
- [ ] Alerts don't spam — at most one per condition per cooldown window
- [ ] A device-offline alert fires when the ESP8266 stops publishing
- [ ] (Optional) IoT Events detector model fires on sustained conditions, not single readings

---

## 1. Architecture additions

```
                          +-------------------+
                          |  IoT Rule (new):  |
                          |  alert thresholds |
                          +---------+---------+
                                    |
                                    v
[ESP8266] -> [IoT Core] -> [Rule] -> [SNS topic] -> Email/SMS/Push
                            |
                            +-> [Lambda] -> [DynamoDB]   (cooldown state — optional)
                                                            
                          +-------------------+
                          | IoT Events        |
                          | Detector Model    |  (optional, stateful)
                          +-------------------+
```

---

## 2. SNS topic

### 2.1 Create the topic

Console: **Amazon SNS → Topics → Create topic**.

- Type: **Standard**
- Name: `room-alerts`

CLI:

```bash
aws sns create-topic --name room-alerts
```

Save the ARN — you'll need it for the IoT Rule.

### 2.2 Subscriptions

Add a subscription per channel you want.

**Email** (simplest, free):

```bash
aws sns subscribe \
  --topic-arn arn:aws:sns:REGION:ACCOUNT_ID:room-alerts \
  --protocol email \
  --notification-endpoint you@example.com
```

You'll receive a confirmation email — click the link.

**SMS** (US/most countries, costs ~$0.006–0.075 per message):

```bash
aws sns subscribe \
  --topic-arn arn:aws:sns:REGION:ACCOUNT_ID:room-alerts \
  --protocol sms \
  --notification-endpoint +1234567890
```

Note SMS via SNS in some regions requires an account-level setup (origination number, spending limit). For Pakistan and several other countries, SNS-SMS support is limited; email and push are usually easier.

**Mobile push** (later, when you have a dashboard PWA — Phase 3): create an SNS platform application bound to FCM or APNs and subscribe device endpoints.

---

## 3. IoT Rule: threshold alerts

### 3.1 IAM role for SNS publish

Role `iot-rule-sns-role`:

Trust policy: same as Phase 1's rule role (service principal `iot.amazonaws.com`).

Inline policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": "sns:Publish",
    "Resource": "arn:aws:sns:REGION:ACCOUNT_ID:room-alerts"
  }]
}
```

### 3.2 Create the alert rule

Console: **AWS IoT → Message routing → Rules → Create rule**. Name: `room_threshold_alerts`.

SQL — use a WHERE clause to fire only on bad conditions, and build a human-readable message inline:

```sql
SELECT
  deviceId AS device,
  temp_c,
  humidity,
  ts,
  CASE
    WHEN temp_c   > 30 THEN concat('High temp: ',     cast(temp_c   AS String), 'C in ', deviceId)
    WHEN temp_c   < 10 THEN concat('Low temp: ',      cast(temp_c   AS String), 'C in ', deviceId)
    WHEN humidity > 70 THEN concat('High humidity: ', cast(humidity AS String), '% in ', deviceId)
    WHEN humidity < 25 THEN concat('Low humidity: ',  cast(humidity AS String), '% in ', deviceId)
    ELSE 'Threshold breach'
  END AS message
FROM 'home/+/telemetry'
WHERE temp_c > 30 OR temp_c < 10 OR humidity > 70 OR humidity < 25
```

Pick thresholds that make sense for your climate. In a humid region you might bump the humidity-high limit to 80%; in a dry winter, 20% might be normal.

Action: **SNS — Send a message as a push notification**.

- SNS target: `arn:aws:sns:REGION:ACCOUNT_ID:room-alerts`
- Message format: **JSON**
- IAM role: `iot-rule-sns-role`

Save and enable.

### 3.3 Why not a Lambda here?

You could route to Lambda for richer logic, but for fixed thresholds the rule SQL is faster, cheaper, and has fewer moving parts. Use Lambda when the logic needs external state (e.g., cooldown, lookup user preferences from DynamoDB).

---

## 4. Alert cooldown (preventing spam)

The naive rule above will send a message every 30 seconds while a threshold stays breached. That's not what you want.

Two options:

### Option A: IoT Events (recommended for learning)

IoT Events is built for exactly this. You define a **detector model** as a state machine. Skip ahead to section 6.

### Option B: Lambda + DynamoDB cooldown table

If you want to roll it yourself:

1. Replace the SNS action with a Lambda action.
2. Lambda reads a DynamoDB item `{deviceId, alertType}` with a `lastSentAt` timestamp.
3. Only publish to SNS if `now - lastSentAt > 600s` (10 minute cooldown).
4. Update `lastSentAt`.

DynamoDB table:

```bash
aws dynamodb create-table \
  --table-name alert-state \
  --attribute-definitions \
      AttributeName=deviceId,AttributeType=S \
      AttributeName=alertType,AttributeType=S \
  --key-schema \
      AttributeName=deviceId,KeyType=HASH \
      AttributeName=alertType,KeyType=RANGE \
  --billing-mode PAY_PER_REQUEST
```

Lambda code sketch (Python):

```python
import os, time, json, boto3

ddb  = boto3.client("dynamodb")
sns  = boto3.client("sns")
TOPIC = os.environ["SNS_TOPIC_ARN"]
TABLE = os.environ["ALERT_STATE_TABLE"]
COOLDOWN = 600  # seconds

def lambda_handler(event, _ctx):
    device     = event["device"]
    alert_type = classify(event)            # 'co2_high', 'temp_high', etc.
    now        = int(time.time())

    resp = ddb.get_item(
        TableName=TABLE,
        Key={"deviceId": {"S": device}, "alertType": {"S": alert_type}},
    )
    last = int(resp.get("Item", {}).get("lastSentAt", {}).get("N", 0))
    if now - last < COOLDOWN:
        return {"skipped": True}

    sns.publish(TopicArn=TOPIC, Subject=f"Room alert: {alert_type}",
                Message=json.dumps(event))
    ddb.put_item(
        TableName=TABLE,
        Item={
            "deviceId":   {"S": device},
            "alertType":  {"S": alert_type},
            "lastSentAt": {"N": str(now)},
        },
    )
    return {"sent": True}

def classify(e):
    if e.get("temp_c", 0)   > 30:  return "temp_high"
    if e.get("temp_c", 99)  < 10:  return "temp_low"
    if e.get("humidity", 0) > 70:  return "humidity_high"
    if e.get("humidity", 100) < 25: return "humidity_low"
    return "unknown"
```

Grant the Lambda role `dynamodb:GetItem`, `dynamodb:PutItem`, and `sns:Publish`. Set environment variables `SNS_TOPIC_ARN` and `ALERT_STATE_TABLE`.

Change the IoT Rule action from "SNS" to "Lambda", pointing at this function.

---

## 5. Device-offline alert

The above only fires when the device publishes bad data. If the ESP8266 dies, you'll get nothing — exactly when you most want to know.

Two ways to detect offline:

### 5.1 MQTT Last Will and Testament (LWT)

Easy and immediate. On connect, configure a will message:

```cpp
// In connectAWS() in firmware:
mqtt.connect(
  DEVICE_ID,
  /* username */ nullptr, /* password */ nullptr,
  /* willTopic */ "home/room1/status",
  /* willQos */   1,
  /* willRetain */ true,
  /* willMessage */ "{\"online\":false}"
);
```

And publish `{"online": true}` on `home/room1/status` (retained) immediately after connecting.

Then add an IoT Rule on `home/+/status`:

```sql
SELECT deviceId, online FROM 'home/+/status' WHERE online = false
```

Action: SNS publish.

This fires the moment the broker detects a TCP-level disconnect (keepalive miss).

### 5.2 Lambda + CloudWatch Events on schedule (heartbeat)

Run a Lambda every 5 minutes that queries Timestream for the most recent message per device. If the latest is older than N minutes, publish to SNS.

```python
import os, time, boto3
ts  = boto3.client("timestream-query")
sns = boto3.client("sns")
TOPIC   = os.environ["SNS_TOPIC_ARN"]
MAX_AGE = 600  # 10 minutes

QUERY = """
  SELECT device_id, MAX(time) AS last_seen
  FROM "iot_room"."telemetry"
  WHERE time > ago(1h)
  GROUP BY device_id
"""

def lambda_handler(event, _ctx):
    rows = ts.query(QueryString=QUERY)["Rows"]
    for row in rows:
        device    = row["Data"][0]["ScalarValue"]
        last_seen = row["Data"][1]["ScalarValue"]
        # parse last_seen, compare to now
        # if older than MAX_AGE, publish SNS
```

Use EventBridge to trigger every 5 minutes.

LWT (5.1) is faster and free; the heartbeat Lambda (5.2) catches cases where the device is hung but TCP is still alive. In practice, do LWT in Phase 2 and add the heartbeat in Phase 5 as part of hardening.

---

## 6. IoT Events (optional but worth the time)

AWS IoT Events lets you define a state machine ("detector model") that consumes MQTT messages and transitions states based on conditions. Perfect for "sustained" alerts.

### 6.1 Input

Define an input schema matching your telemetry JSON: **IoT Events → Inputs → Create input**.

- Name: `RoomTelemetry`
- Upload a sample message (paste one from your test client) — IoT Events infers the schema

### 6.2 Detector model

**Detector models → Create detector model**.

- Detector model name: `RoomTemperature`
- Key: `deviceId` (one detector instance per device)

States:

- **Normal** (initial)
  - On input event "temp_rising": if `$input.RoomTelemetry.temp_c > 30`, transition to **Elevated**, set `timer.elevated = 5 minutes`
- **Elevated**
  - On input event "temp_normal": if `$input.RoomTelemetry.temp_c < 28`, transition to **Normal**
  - On timer expiration `elevated`: enter **Action** state
- **Action**
  - On enter: publish to SNS `room-alerts`
  - Transition immediately to **Cooldown**, set `timer.cooldown = 30 minutes`
- **Cooldown**
  - On timer `cooldown` expiration: → **Normal**

This pattern (Normal → Elevated → Action → Cooldown → Normal) gives you:
- A 5-minute "must be sustained" filter (no alerts on a brief afternoon spike when a window's open)
- A 30-minute cooldown
- One alert per genuine sustained event

Same pattern works for any sustained condition — duplicate the detector model for humidity if you care about that too.

### 6.3 Route MQTT to IoT Events

You need an IoT Rule that forwards telemetry to the IoT Events input:

SQL: `SELECT * FROM 'home/+/telemetry'`
Action: **IoT Events → Send messages to an IoT Events input**
- Input name: `RoomTelemetry`
- Message ID: `${deviceId}-${ts}` (uniqueness)
- IAM role: needs `iotevents:BatchPutMessage`

### 6.4 Cost

IoT Events is priced per message evaluated (~$0.0025 per 1k messages). At your rate that's pennies/month — but turn it off when not in use during development.

---

## 7. Testing alerts

### 7.1 Force a threshold breach

Temporarily lower a threshold to something your room actually exceeds. Or breathe directly on the DHT22 — humidity spikes fast and recovers within a minute.

You can also fake a publish from the IoT Core MQTT test client by publishing to `home/room1/telemetry` with a payload like:

```json
{"deviceId":"room1","ts":1719655200,"temp_c":35.0,"humidity":80}
```

Expect: email within 5–10 seconds (or longer if you're using IoT Events with sustained-state logic — that's by design).

### 7.2 Test LWT

Unplug the ESP8266. Within ~90 seconds (your keepalive setting in PubSubClient × 1.5) the broker should publish your retained will message, your status rule fires, you get an SNS notification.

---

## 8. Troubleshooting

| Symptom | Likely cause |
|---|---|
| No email arriving | SNS subscription not confirmed |
| Email arrives only for some thresholds | Rule SQL `WHERE` clause not matching — print payload to Serial and re-check field names |
| Spammed every 30s | No cooldown (use IoT Events or Lambda + DynamoDB) |
| Offline alert never fires | LWT topic/payload mismatch with status rule; or you forgot to set `willRetain` |
| IoT Events detector "stuck" in Elevated | A condition transition uses `==` where you wanted `<`, or you forgot to update the timer reset |

---

## 9. What you learned

- SNS topics, subscriptions, and platform endpoints
- Writing alert logic inline in IoT Rules SQL
- The MQTT Last Will mechanism
- Stateful event processing with IoT Events (state machines, timers, cooldowns)

## 10. Cost

- SNS email: free for first 1k notifications/month
- SNS SMS: ~$0.006–$0.075 each depending on country (off by default until you set a spending limit)
- DynamoDB on-demand: pennies — a few writes/reads per day
- Lambda: invocations + ms — well within free tier
- IoT Events: ~$0.0025 per 1k messages evaluated → ~$0.20/month at one msg every 30s

**Total Phase 2: ~$0.20–1.00/month** depending on whether you use IoT Events.

---

## 11. Next

In **Phase 3** you'll build the web dashboard that lets you actually *see* the data instead of just being yelled at when something's wrong.
