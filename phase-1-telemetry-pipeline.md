# Phase 1 — Telemetry Pipeline

> **Goal:** ESP8266 reads sensors → publishes JSON over MQTT/TLS to AWS IoT Core → IoT Rule writes each message to Timestream. By the end you can query "last 24h of room temperature" in the AWS console.

**Estimated time:** 4–6 hours the first time. Most of that is fighting TLS and certificates, not writing code.

**Success criteria**

- [ ] ESP8266 boots, joins WiFi, and connects to AWS IoT Core over MQTT/TLS
- [ ] Sensor readings published as JSON to `home/<deviceId>/telemetry` every 30s
- [ ] Records appear in Timestream
- [ ] `SELECT * FROM "iot_room"."telemetry" ORDER BY time DESC LIMIT 10` shows fresh rows

---

## 1. Architecture for this phase

```
+-------------------+     MQTT/TLS:8883     +----------------+    IoT Rule     +-------------+
|  ESP8266          |  ------------------>  |  AWS IoT Core  |  -------------> | Timestream  |
|  + DHT22          |   home/room1/telemetry|  MQTT broker   |   SQL + role    | iot_room.   |
+-------------------+                       +----------------+                  | telemetry   |
                                                                                +-------------+
```

Everything else in later phases hangs off this pipeline.

---

## 2. Prerequisites

- AWS account with admin or sufficient IAM
- AWS CLI installed and configured (`aws configure`)
- ESP8266 NodeMCU v3 or Wemos D1 Mini
- DHT22 sensor (most breakout boards include the 10kΩ pull-up; if yours is a bare 4-pin sensor you'll need to add one)
- Breadboard, jumpers, micro-USB cable
- Arduino IDE 2.x with the ESP8266 board package (`http://arduino.esp8266.com/stable/package_esp8266com_index.json`) installed via Boards Manager

---

## 3. AWS IoT Core setup

### 3.1 Create the Thing

Console path: **AWS IoT → Manage → All devices → Things → Create things**.

- Single thing
- Thing name: `room1` (use this consistently; it becomes your MQTT client ID and shows up in topics)
- Thing type: leave blank for now (you can add types in Phase 5)
- Auto-generate a new certificate

CLI alternative:

```bash
aws iot create-thing --thing-name room1
```

### 3.2 Generate device certificate

In the same Create Thing flow, choose **Auto-generate a new certificate (recommended)**. Download:

- Device certificate (`xxx-certificate.pem.crt`)
- Public key (`xxx-public.pem.key`) — not needed on the device
- Private key (`xxx-private.pem.key`) — keep this safe
- Amazon Root CA 1 (`AmazonRootCA1.pem`) — download from the same screen

**Activate** the certificate before leaving the screen.

> The private key is shown exactly once. If you lose it, you have to generate a new cert.

### 3.3 Create and attach the IoT policy

Console: **AWS IoT → Security → Policies → Create policy**. Name it `room1-policy`.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "iot:Connect",
      "Resource": "arn:aws:iot:REGION:ACCOUNT_ID:client/${iot:Connection.Thing.ThingName}"
    },
    {
      "Effect": "Allow",
      "Action": "iot:Publish",
      "Resource": "arn:aws:iot:REGION:ACCOUNT_ID:topic/home/${iot:Connection.Thing.ThingName}/*"
    },
    {
      "Effect": "Allow",
      "Action": "iot:Subscribe",
      "Resource": "arn:aws:iot:REGION:ACCOUNT_ID:topicfilter/home/${iot:Connection.Thing.ThingName}/*"
    },
    {
      "Effect": "Allow",
      "Action": "iot:Receive",
      "Resource": "arn:aws:iot:REGION:ACCOUNT_ID:topic/home/${iot:Connection.Thing.ThingName}/*"
    }
  ]
}
```

Replace `REGION` and `ACCOUNT_ID`. The `${iot:Connection.Thing.ThingName}` substitution means each device can only touch its own topics — important security hygiene.

Attach the policy to your certificate: **Security → Certificates → (your cert) → Actions → Attach policy**.

Also attach the cert to the Thing if not already linked: **Things → room1 → Certificates → Attach**.

### 3.4 Find your IoT endpoint

```bash
aws iot describe-endpoint --endpoint-type iot:Data-ATS
```

You'll get something like `a1b2c3d4e5f6g7-ats.iot.us-east-1.amazonaws.com`. Save this — the firmware needs it. Always use the `-ats` endpoint; it uses Amazon Trust Services certs which match the root CA you downloaded.

---

## 4. Timestream setup

### 4.1 Create database and table

Console: **Amazon Timestream → Databases → Create database**.

- Standard database
- Name: `iot_room`
- KMS key: use default AWS-managed key

Then **Tables → Create table**:

- Table name: `telemetry`
- Database: `iot_room`
- Memory store retention: `12 hours` (fast queries on recent data)
- Magnetic store retention: `30 days` (cheap long-term storage)

You can extend retention later; these defaults keep Phase 1 cheap.

CLI alternative:

```bash
aws timestream-write create-database --database-name iot_room
aws timestream-write create-table \
  --database-name iot_room \
  --table-name telemetry \
  --retention-properties MemoryStoreRetentionPeriodInHours=12,MagneticStoreRetentionPeriodInDays=30
```

### 4.2 Schema note (multi-measure)

Timestream supports two record styles. Use **multi-measure** records — one row carries all sensor values for a timestamp. This is much cheaper and easier to query than single-measure (one row per metric).

Your row will look like:

| time | device_id (dim) | temp_c | humidity |
|---|---|---|---|
| 2026-06-29T10:00:00Z | room1 | 24.3 | 45.2 |

---

## 5. IoT Rule (Core → Timestream)

### 5.1 IAM role for the rule

The rule needs permission to write to Timestream. Create role `iot-rule-timestream-role`:

Trust policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "iot.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
```

Inline policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "timestream:WriteRecords",
        "timestream:DescribeEndpoints"
      ],
      "Resource": "*"
    }
  ]
}
```

### 5.2 Create the rule

Console: **AWS IoT → Message routing → Rules → Create rule**. Name: `route_telemetry_to_timestream`.

SQL statement:

```sql
SELECT * FROM 'home/+/telemetry'
```

`home/+/telemetry` matches one device level — `home/room1/telemetry`, `home/room2/telemetry`, etc. You'll thank yourself later when you add more rooms.

Rule action: **Timestream table**.

- Database: `iot_room`
- Table: `telemetry`
- Dimensions: add one dimension with name `device_id`, value `${deviceId}` (this pulls from your JSON payload — see schema below)
- Timestamp: leave default (rule will use ingest time) or set to `${ts}` if you publish a timestamp
- IAM role: `iot-rule-timestream-role`

Save and enable the rule.

---

## 6. MQTT topic and payload design

### Topic structure

```
home/<deviceId>/telemetry      # sensor readings (this phase)
home/<deviceId>/status         # online/offline LWT (later)
home/<deviceId>/cmd            # incoming commands (Phase 4)
home/<deviceId>/cmd/ack        # command acknowledgments (Phase 4)
$aws/things/<deviceId>/shadow/*  # device shadows (Phase 4)
```

Reserved AWS topics start with `$aws/` — don't fight them.

### Telemetry payload (JSON)

```json
{
  "deviceId": "room1",
  "ts": 1719655200,
  "temp_c": 24.3,
  "humidity": 45.2,
  "wifi_rssi": -62,
  "uptime_s": 12345
}
```

Field naming: snake_case, units in the field name when ambiguous (`temp_c`, not `temp`). Avoid nesting — Timestream multi-measure flatten is easier without it.

---

## 7. Hardware wiring

DHT22 has 4 pins (sometimes labeled, sometimes not): VCC, DATA, NC, GND. Most breakout boards have just 3 pins (VCC/DATA/GND) and include the required 10kΩ pull-up resistor between VCC and DATA.

| ESP8266 pin | Pin label | DHT22 |
|---|---|---|
| 3.3V | 3V3 | VCC |
| GND | GND | GND |
| GPIO2 | D4 | DATA |

If your DHT22 is a bare sensor (no breakout PCB), add a 10kΩ resistor between DATA and VCC.

### Why GPIO2 (D4)?

- No boot-mode constraint that conflicts with DHT22 (D4 must idle HIGH at boot — the DHT22 pull-up does exactly that)
- Leaves the I²C pins (D1/D2) free in case you want to add an OLED display or other sensor later
- D4 is also the onboard LED on most NodeMCU boards, which gives you a small visual heartbeat when the sensor is being read — harmless and occasionally useful for debugging

---

## 8. Firmware

### 8.1 Project structure

```
firmware/
├── room-hub.ino
├── secrets.h          # gitignored
└── certs.h            # gitignored (or store inline in .ino)
```

### 8.2 Libraries (install via Arduino Library Manager)

- `ESP8266WiFi` — bundled with ESP8266 core
- `PubSubClient` by Nick O'Leary
- `ArduinoJson` by Benoit Blanchon (v6 or v7)
- `DHT sensor library` by Adafruit
- `Adafruit Unified Sensor` (dependency of the DHT library)

### 8.3 secrets.h

```cpp
#pragma once

#define WIFI_SSID       "your-wifi"
#define WIFI_PASSWORD   "your-password"

// from `aws iot describe-endpoint --endpoint-type iot:Data-ATS`
#define AWS_ENDPOINT    "xxxxxx-ats.iot.REGION.amazonaws.com"
#define AWS_PORT        8883
#define DEVICE_ID       "room1"

#define TELEMETRY_TOPIC "home/room1/telemetry"

// Amazon Root CA 1 — paste the full PEM
static const char AWS_ROOT_CA[] PROGMEM = R"EOF(
-----BEGIN CERTIFICATE-----
MIIDQTCCAimgAwIBAgITBmyfz5m/jAo54vB4ikPmljZbyjANBgkqhkiG9w0BAQsF
... (full Amazon Root CA 1 here) ...
-----END CERTIFICATE-----
)EOF";

// Device certificate (xxxx-certificate.pem.crt)
static const char DEVICE_CERT[] PROGMEM = R"EOF(
-----BEGIN CERTIFICATE-----
... your device cert ...
-----END CERTIFICATE-----
)EOF";

// Private key (xxxx-private.pem.key)
static const char DEVICE_KEY[] PROGMEM = R"EOF(
-----BEGIN RSA PRIVATE KEY-----
... your private key ...
-----END RSA PRIVATE KEY-----
)EOF";
```

### 8.4 room-hub.ino

```cpp
#include <ESP8266WiFi.h>
#include <WiFiClientSecureBearSSL.h>
#include <PubSubClient.h>
#include <ArduinoJson.h>
#include <DHT.h>
#include <time.h>

#include "secrets.h"

// Telemetry interval (ms) — DHT22 minimum is 2s, we publish every 30s
const unsigned long TELEMETRY_INTERVAL_MS = 30 * 1000UL;

// DHT22 wiring
#define DHT_PIN   2     // GPIO2 / D4
#define DHT_TYPE  DHT22

BearSSL::WiFiClientSecure net;
BearSSL::X509List rootCA(AWS_ROOT_CA);
BearSSL::X509List clientCert(DEVICE_CERT);
BearSSL::PrivateKey clientKey(DEVICE_KEY);
PubSubClient mqtt(net);

DHT dht(DHT_PIN, DHT_TYPE);

unsigned long lastTelemetry = 0;

void setupTime() {
  // TLS certificates need accurate time. Sync via NTP.
  configTime(0, 0, "pool.ntp.org", "time.nist.gov");
  Serial.print("Waiting for NTP");
  time_t now = time(nullptr);
  while (now < 8 * 3600 * 2) {
    delay(500);
    Serial.print(".");
    now = time(nullptr);
  }
  Serial.println(" done");
}

void connectWiFi() {
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  Serial.print("WiFi connecting");
  while (WiFi.status() != WL_CONNECTED) {
    delay(500);
    Serial.print(".");
  }
  Serial.printf(" connected, IP=%s, RSSI=%d\n",
                WiFi.localIP().toString().c_str(), WiFi.RSSI());
}

void connectAWS() {
  net.setTrustAnchors(&rootCA);
  net.setClientRSACert(&clientCert, &clientKey);
  // Tighten buffers — ESP8266 has limited RAM
  net.setBufferSizes(1024, 1024);

  mqtt.setServer(AWS_ENDPOINT, AWS_PORT);
  mqtt.setKeepAlive(60);

  Serial.print("MQTT connecting");
  while (!mqtt.connect(DEVICE_ID)) {
    Serial.printf(" failed rc=%d", mqtt.state());
    delay(2000);
  }
  Serial.println(" connected");
}

void setupSensors() {
  dht.begin();
  // First read after power-on is often garbage; do a throwaway
  delay(2000);
  dht.readTemperature();
}

void publishTelemetry() {
  float t = dht.readTemperature();
  float h = dht.readHumidity();

  if (isnan(t) || isnan(h)) {
    Serial.println("DHT read failed, skipping this cycle");
    return;
  }

  StaticJsonDocument<192> doc;
  doc["deviceId"]  = DEVICE_ID;
  doc["ts"]        = (uint32_t) time(nullptr);
  doc["temp_c"]    = t;
  doc["humidity"]  = h;
  doc["wifi_rssi"] = WiFi.RSSI();
  doc["uptime_s"]  = millis() / 1000;

  char buf[192];
  size_t n = serializeJson(doc, buf);

  if (mqtt.publish(TELEMETRY_TOPIC, buf, n)) {
    Serial.printf("→ %s\n", buf);
  } else {
    Serial.printf("publish failed, state=%d\n", mqtt.state());
  }
}

void setup() {
  Serial.begin(115200);
  delay(200);
  Serial.println("\n=== room-hub starting ===");
  connectWiFi();
  setupTime();
  setupSensors();
  connectAWS();
}

void loop() {
  if (WiFi.status() != WL_CONNECTED) connectWiFi();
  if (!mqtt.connected()) connectAWS();
  mqtt.loop();

  unsigned long now = millis();
  if (now - lastTelemetry >= TELEMETRY_INTERVAL_MS) {
    lastTelemetry = now;
    publishTelemetry();
  }
}
```

### 8.5 Notes on the firmware

- **NTP first, TLS second.** Certificate validation needs the clock to be roughly correct (within ~30 days). Without `configTime()` you'll see opaque TLS handshake failures.
- **Buffer sizes.** ESP8266 has ~50KB heap; default BearSSL buffers are 16KB+16KB which is fragile. `setBufferSizes(1024, 1024)` is enough for small payloads. AWS IoT MQTT messages must fit; if you grow your JSON, raise this to 2048.
- **PubSubClient max packet size.** The library default is 256 bytes — fits this payload, but if you grow it call `mqtt.setBufferSize(512)` before connecting.
- **DHT22 quirks.** First read after boot is often garbage (the `setupSensors()` throwaway handles it). Reads can occasionally return `NaN` even after warmup — always check `isnan()` and skip the cycle rather than publishing bad data.
- **Reconnect logic** here is naïve (blocking retries). Acceptable for Phase 1; revisit in Phase 5.

---

## 9. Testing

### 9.1 MQTT test client

Console: **AWS IoT → MQTT test client → Subscribe to a topic**. Topic filter: `home/#`. Boot the ESP8266 and watch messages stream in.

If you don't see anything:
1. Serial monitor — is WiFi connecting? NTP completing? MQTT state >= 0?
2. Re-check endpoint string (no `https://`, no trailing slash, must be the `-ats` endpoint)
3. Re-check the IoT policy is attached to the certificate

### 9.2 Verify Timestream ingestion

Console: **Timestream → Query editor**. Run:

```sql
SELECT * FROM "iot_room"."telemetry"
ORDER BY time DESC
LIMIT 20
```

You should see rows with your latest readings. If the IoT test client shows messages but Timestream is empty:
- Open the rule and check the **Error action** tab; common issue is missing IAM permissions on the role
- Verify the dimension mapping (`device_id ← ${deviceId}`) matches your JSON field
- Look at the IoT Core metrics in CloudWatch — `RuleExecution` and `RuleActionFailure` will tell you where it broke

---

## 10. Troubleshooting

| Symptom | Likely cause |
|---|---|
| `mqtt.state() == -2` (CONNECT_FAILED) | TLS handshake failure — usually clock not synced, wrong root CA, or buffer sizes too small |
| `mqtt.state() == 5` (CONNECT_UNAUTHORIZED) | Policy not attached to cert, or cert not active, or topic ARN doesn't match policy |
| Connects then disconnects every ~30s | Keep-alive too short, or you're not calling `mqtt.loop()` often enough |
| Rule action fails silently | IAM role missing `timestream:WriteRecords`, or dimension references a field not in payload |
| `RejectedRecordsException` in Timestream | Timestamp out of retention window (publishing future or very old timestamps) |
| DHT22 reads `nan` repeatedly | Bad data pin (must be GPIO with internal pull-up tolerated), missing 10kΩ pull-up between DATA and VCC, or sensor power flaky — try a separate 3.3V wire to a stable rail |
| DHT22 reads `nan` sometimes | Normal — the protocol is finicky. Code already skips on `isnan()` |

Enable detailed IoT logging during debugging:

```bash
aws iot set-v2-logging-options \
  --role-arn arn:aws:iam::ACCOUNT_ID:role/iot-logging-role \
  --default-log-level DEBUG
```

Don't leave DEBUG on — it gets expensive and noisy.

---

## 11. What you learned

- X.509 mutual TLS device authentication
- MQTT topic design and AWS policy variable substitution
- IoT Rules SQL and rule actions
- Timestream multi-measure schema, memory vs magnetic store
- TLS on ESP8266 with BearSSL (clock sync, buffer sizing)

## 12. Cost

At one message every 30s, ~86,400 messages/month:

- IoT Core messaging: <$0.01/month
- IoT Core connectivity (minutes connected): ~$0.05/month
- Timestream writes: ~$0.05/month
- Timestream memory store (12h retention, ~100KB): negligible
- Timestream magnetic store (30d, a few MB): pennies

**Total Phase 1: ~$0.20/month.**

---

## 13. Next

You now have a clean telemetry pipeline. In **Phase 2** you'll add SNS-based alerts triggered by IoT Rules so the system notifies you when conditions cross thresholds.
