# Phase 4 — Control Plane

> **Goal:** Add relays for switching lights/fan and an IR LED for controlling the AC. The dashboard gets toggle buttons; pressing them updates an AWS IoT **device shadow**, which the ESP8266 subscribes to and acts on.

**Estimated time:** 5–8 hours (more if capturing AC IR codes takes a while).

**Success criteria**

- [ ] Tap a button on the dashboard, light comes on within ~1 second
- [ ] State persists across ESP8266 reboot (last desired state is reapplied)
- [ ] Dashboard reflects current real state (reported by device), not just desired
- [ ] AC can be turned on, set to a temperature, and turned off via IR

---

## 1. Why device shadows

A naïve design uses a `home/room1/cmd` MQTT topic where the dashboard publishes "turn light on". Three problems:

1. **No persistence.** If the ESP8266 was offline when you pressed the button, the message is gone.
2. **No source of truth.** Two browsers in different tabs see different views.
3. **No acknowledgment.** Did the device actually do it, or just receive the request?

Device Shadows solve all three. A shadow is a JSON document AWS IoT Core stores per device, with three fields:

```
{
  "state": {
    "desired":  { "light": "on",  "fan": "off" },
    "reported": { "light": "off", "fan": "off" },
    "delta":    { "light": "on" }                  // computed: desired minus reported
  },
  "version": 42
}
```

Flow:
1. **Dashboard** writes to `desired` via REST → Lambda → `UpdateThingShadow` API
2. AWS IoT computes `delta` and publishes it on `$aws/things/<id>/shadow/update/delta`
3. **ESP8266** subscribes to that topic, acts on changes, publishes new `reported` state
4. AWS IoT recomputes `delta` (now empty), the dashboard sees `reported` match `desired`

Offline? When the device reconnects, AWS replays the current delta. Persistent and idempotent.

---

## 2. Architecture additions

```
[Browser button] -> [API GW POST /control] -> [Lambda update-shadow] -> [IoT Core Shadow]
                                                                            |
                                                                            v   delta
                                              [ESP8266] <-- MQTT subscribe ----
                                                  |
                                                  v
                                            [Relay / IR LED]
                                                  |
                                                  v
                                              [ESP8266 publish reported]
                                                  |
                                                  v
                                              [IoT Core Shadow]
                                                  |
                                                  v   (next dashboard poll)
                                              [Browser updated]
```

---

## 3. Hardware additions

### 3.1 4-channel relay module

Pick a module with **optocouplers** and an active-low control (most are). Powered from 5V, signal lines at 3.3V (most are 3.3V-compatible — check the listing).

| ESP8266 pin | Pin label | Relay channel |
|---|---|---|
| 5V (Vin) | VIN | VCC (relay coil supply) |
| GND | GND | GND |
| GPIO12 | D6 | IN1 (light) |
| GPIO13 | D7 | IN2 (fan) |
| GPIO14 | D5 | IN3 (spare) |
| GPIO15 | D8 | IN4 (spare — note: GPIO15 must be LOW at boot) |

Why these pins: avoid GPIO0, 2, 16, and any pin already used (DHT22 sits on GPIO2/D4). GPIO15 is OK if your relay module is active-low and idles HIGH at the input, because GPIO15 must be LOW at boot. Many modules pull IN lines high — verify with a multimeter before wiring or you'll have boot problems.

**Mains safety:** If you're switching mains voltage, do not breadboard this. Mount the relay in an insulated enclosure, use ferrules on stranded wire, terminate solidly. If you're not comfortable, use Sonoff S26 smart plugs as drop-in replacements — they can be flashed with Tasmota and controlled via the same MQTT topics, no mains contact on your part.

### 3.2 IR LED circuit

ESP8266 can't drive an IR LED at full power directly. Use a transistor.

```
GPIO0 (D3) --[ 1kΩ ]-- base of 2N2222 (NPN)
                       collector --- IR LED anode --- [ 220Ω ] --- +5V (or +3.3V)
                       emitter  --- GND
```

GPIO0 (D3) has a boot constraint — must be HIGH at boot to start in flash mode — but it's fine as an output once running. With the transistor wiring above, GPIO0 idling LOW (LED off) at runtime is normal; the internal pull-up on most NodeMCU boards keeps it HIGH at boot.

| ESP8266 pin | Pin label | Function |
|---|---|---|
| GPIO0 | D3 | IR LED via 2N2222 |

Point the IR LED at the AC unit. Range is ~3–5m for a small LED; if your AC is across the room, use a higher-current LED or two in series.

### 3.3 Pin map summary (Phase 1 + 4 combined)

| GPIO | Label | Used for |
|---|---|---|
| GPIO2 | D4 | DHT22 data |
| GPIO0 | D3 | IR LED (via transistor) |
| GPIO12 | D6 | Relay 1 (light) |
| GPIO13 | D7 | Relay 2 (fan) |
| GPIO14 | D5 | Relay 3 (spare) |
| GPIO15 | D8 | Relay 4 (spare — verify boot behavior) |

GPIO4 (D2) and GPIO5 (D1) are unused — keep them free for an OLED display, second I²C sensor, or whatever you add later.

---

## 4. Capturing AC IR codes

Air conditioners are harder than TVs — they send the entire state as one long message every button press (mode + temp + fan + swing all together), not incremental commands. You can't just send "+1 temp"; you have to send "cool, 24°C, fan auto, swing off" as a complete packet.

### 4.1 Use IRremoteESP8266

This library has decoders for ~150 AC protocols and can synthesize a complete state for many of them.

```cpp
#include <IRremoteESP8266.h>
#include <IRrecv.h>
#include <IRsend.h>
#include <IRac.h>
```

### 4.2 Step 1 — Identify your protocol

Wire an IR receiver (TSOP38238 or VS1838B) to a spare GPIO temporarily. Run the `IRrecvDumpV3` example sketch from the library. Point your AC remote at the receiver and press a few buttons. Serial output names the protocol (e.g., `MITSUBISHI_AC`, `DAIKIN`, `GREE`).

### 4.3 Step 2 — Use IRac to synthesize state

If the protocol is supported (most major brands are), you don't need to capture raw codes. You set state programmatically:

```cpp
#include <ir_Daikin.h>

IRDaikinESP ac(/* IR LED pin */ 0);

void acOn(int tempC) {
  ac.begin();
  ac.on();
  ac.setMode(kDaikinCool);
  ac.setTemp(tempC);
  ac.setFan(kDaikinFanAuto);
  ac.setSwingVertical(false);
  ac.send();
}

void acOff() {
  ac.begin();
  ac.off();
  ac.send();
}
```

Adjust the class for your protocol (`IRMitsubishiAC`, `IRGreeAC`, etc.).

### 4.4 Step 3 — Fallback: raw codes

If your AC isn't supported as a stateful object, capture each command as a raw timing array and replay it:

```cpp
const uint16_t powerOn[] = { 9000, 4500, 560, 560, /* ... */ };
irsend.sendRaw(powerOn, sizeof(powerOn)/sizeof(powerOn[0]), 38);
```

This works but lacks flexibility (one array per exact state combination).

---

## 5. Shadow document design

Define the shadow schema up front. This is the contract between device and dashboard.

```json
{
  "state": {
    "desired": {
      "light": "off",
      "fan":   "off",
      "ac": {
        "power": "off",
        "temp":  24,
        "mode":  "cool",
        "fan_speed": "auto"
      }
    },
    "reported": {
      "light": "off",
      "fan":   "off",
      "ac": {
        "power": "off",
        "temp":  24,
        "mode":  "cool",
        "fan_speed": "auto"
      },
      "firmware": "1.2.0",
      "rssi": -62
    }
  }
}
```

Rules of thumb:
- `desired` is what you *want*, `reported` is what *is*.
- The device only writes `reported`. The dashboard only writes `desired`.
- When they match, the delta is empty — system is in sync.
- Don't put high-frequency telemetry in `reported`. The shadow is for *state*, not time series. Temperature readings stay on the telemetry topic.

---

## 6. Firmware additions

Extend the Phase 1 firmware to:
1. Subscribe to `$aws/things/room1/shadow/update/delta`
2. Apply incoming desired state to outputs
3. Publish reported state after acting
4. On boot, request the current shadow (`$aws/things/room1/shadow/get`) to recover state

### 6.1 Update the IoT policy

Add shadow permissions to `room1-policy`:

```json
{
  "Effect": "Allow",
  "Action": [
    "iot:Publish",
    "iot:Receive",
    "iot:Subscribe"
  ],
  "Resource": [
    "arn:aws:iot:REGION:ACCOUNT_ID:topic/$aws/things/${iot:Connection.Thing.ThingName}/shadow/*",
    "arn:aws:iot:REGION:ACCOUNT_ID:topicfilter/$aws/things/${iot:Connection.Thing.ThingName}/shadow/*"
  ]
}
```

### 6.2 Pin definitions and state

```cpp
// In room-hub.ino (or a new actuators.h)
#define PIN_LIGHT  12  // D6
#define PIN_FAN    13  // D7
#define PIN_IR     0   // D3

#define SHADOW_GET_TOPIC          "$aws/things/" DEVICE_ID "/shadow/get"
#define SHADOW_GET_ACCEPTED       "$aws/things/" DEVICE_ID "/shadow/get/accepted"
#define SHADOW_UPDATE_TOPIC       "$aws/things/" DEVICE_ID "/shadow/update"
#define SHADOW_UPDATE_DELTA       "$aws/things/" DEVICE_ID "/shadow/update/delta"

struct State {
  bool light = false;
  bool fan   = false;
  bool ac_power = false;
  int  ac_temp  = 24;
  String ac_mode = "cool";
} reported;
```

### 6.3 Apply desired state

```cpp
void applyState() {
  digitalWrite(PIN_LIGHT, reported.light ? LOW : HIGH);  // active-low relay
  digitalWrite(PIN_FAN,   reported.fan   ? LOW : HIGH);
  applyAC();  // sends IR
}

void onShadowDelta(char* topic, byte* payload, unsigned int length) {
  StaticJsonDocument<512> doc;
  if (deserializeJson(doc, payload, length)) return;
  JsonObject state = doc["state"];

  if (state.containsKey("light")) reported.light = (state["light"] == "on");
  if (state.containsKey("fan"))   reported.fan   = (state["fan"]   == "on");
  if (state.containsKey("ac")) {
    JsonObject ac = state["ac"];
    if (ac.containsKey("power")) reported.ac_power = (ac["power"] == "on");
    if (ac.containsKey("temp"))  reported.ac_temp  = ac["temp"];
    if (ac.containsKey("mode"))  reported.ac_mode  = String((const char*) ac["mode"]);
  }

  applyState();
  publishReported();
}
```

### 6.4 Publish reported

```cpp
void publishReported() {
  StaticJsonDocument<512> doc;
  JsonObject reportedObj = doc["state"].createNestedObject("reported");
  reportedObj["light"] = reported.light ? "on" : "off";
  reportedObj["fan"]   = reported.fan   ? "on" : "off";
  JsonObject ac = reportedObj.createNestedObject("ac");
  ac["power"] = reported.ac_power ? "on" : "off";
  ac["temp"]  = reported.ac_temp;
  ac["mode"]  = reported.ac_mode;
  reportedObj["firmware"] = "1.2.0";
  reportedObj["rssi"]     = WiFi.RSSI();

  char buf[512];
  size_t n = serializeJson(doc, buf);
  mqtt.publish(SHADOW_UPDATE_TOPIC, buf, n);
}
```

### 6.5 Boot-time shadow get

In `connectAWS()` after `mqtt.connect()`:

```cpp
mqtt.subscribe(SHADOW_UPDATE_DELTA, 1);
mqtt.subscribe(SHADOW_GET_ACCEPTED, 1);
mqtt.setCallback(onMqttMessage);
mqtt.publish(SHADOW_GET_TOPIC, "");  // request current shadow
```

And in `onMqttMessage()` dispatch by topic:

```cpp
void onMqttMessage(char* topic, byte* payload, unsigned int length) {
  if (strstr(topic, "/shadow/update/delta")) {
    onShadowDelta(topic, payload, length);
  } else if (strstr(topic, "/shadow/get/accepted")) {
    onShadowGetAccepted(topic, payload, length);
  }
}
```

`onShadowGetAccepted` parses `state.delta` (if present) the same way as the delta handler — that's how reboot recovery works.

---

## 7. Backend additions

### 7.1 Lambda: update shadow

Create a new function `update-room-shadow`:

```python
import os, json, boto3

iot = boto3.client("iot-data")
THING = os.environ.get("THING_NAME", "room1")

CORS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Content-Type,Authorization",
    "Access-Control-Allow-Methods": "POST,OPTIONS",
}

ALLOWED_KEYS = {"light", "fan", "ac"}

def lambda_handler(event, _ctx):
    try:
        body = json.loads(event.get("body") or "{}")
    except Exception:
        return _err(400, "invalid json")

    bad = set(body.keys()) - ALLOWED_KEYS
    if bad:
        return _err(400, f"unknown keys: {bad}")

    payload = {"state": {"desired": body}}
    iot.update_thing_shadow(
        thingName=THING,
        payload=json.dumps(payload).encode("utf-8"),
    )
    return _ok({"ok": True})

def _ok(body):
    return {"statusCode": 200, "headers": CORS, "body": json.dumps(body)}
def _err(code, msg):
    return {"statusCode": code, "headers": CORS, "body": json.dumps({"error": msg})}
```

IAM role needs:

```json
{
  "Effect": "Allow",
  "Action": [
    "iot:UpdateThingShadow",
    "iot:GetThingShadow"
  ],
  "Resource": "arn:aws:iot:REGION:ACCOUNT_ID:thing/room1"
}
```

Environment variable: `THING_NAME=room1`.

### 7.2 Lambda: get shadow

A read endpoint for the dashboard to know the current reported state. Same function, separate route — or just one function that handles both:

```python
def lambda_handler(event, _ctx):
    method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
    if method == "POST":
        return update(event)
    elif method == "GET":
        return read(event)
    return _err(405, "method not allowed")

def read(event):
    resp = iot.get_thing_shadow(thingName=THING)
    body = json.loads(resp["payload"].read())
    return _ok(body)
```

### 7.3 API Gateway routes

Add to the existing HTTP API:

| Method | Path | Integration | Authorization |
|---|---|---|---|
| POST | `/control` | Lambda `update-room-shadow` | `cognito-jwt` |
| GET | `/control` | Lambda `update-room-shadow` (read mode) | `cognito-jwt` |

---

## 8. Frontend additions

Add a control panel to the dashboard.

### 8.1 API additions (src/api.ts)

```typescript
export async function getShadow() {
  const token = await getIdToken();
  const res = await fetch(`${config.apiBase}/control`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  return res.json();
}

export async function setDesired(patch: Record<string, unknown>) {
  const token = await getIdToken();
  const res = await fetch(`${config.apiBase}/control`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(patch),
  });
  return res.json();
}
```

### 8.2 Controls component

```tsx
function Controls() {
  const [shadow, setShadow] = useState<any>(null);

  const refresh = async () => setShadow(await getShadow());
  useEffect(() => {
    refresh();
    const id = setInterval(refresh, 5000);
    return () => clearInterval(id);
  }, []);

  const reported = shadow?.state?.reported ?? {};
  const desired  = shadow?.state?.desired  ?? {};
  const pending  = (key: string) => desired[key] && desired[key] !== reported[key];

  return (
    <section style={{ display: "grid", gridTemplateColumns: "repeat(2,1fr)", gap: 12 }}>
      <Toggle
        label="Light"
        value={reported.light === "on"}
        pending={pending("light")}
        onChange={(v) => setDesired({ light: v ? "on" : "off" }).then(refresh)}
      />
      <Toggle
        label="Fan"
        value={reported.fan === "on"}
        pending={pending("fan")}
        onChange={(v) => setDesired({ fan: v ? "on" : "off" }).then(refresh)}
      />
      <ACControl
        ac={reported.ac ?? {}}
        onChange={(patch) => setDesired({ ac: patch }).then(refresh)}
      />
    </section>
  );
}

function Toggle({ label, value, pending, onChange }: {
  label: string; value: boolean; pending: boolean;
  onChange: (v: boolean) => void;
}) {
  return (
    <button
      onClick={() => onChange(!value)}
      style={{
        padding: 16, borderRadius: 8,
        background: value ? "#0ea5e9" : "#e5e5e5",
        color: value ? "white" : "black",
        opacity: pending ? 0.6 : 1,
      }}
    >
      {label}: {value ? "on" : "off"}{pending && " ⏳"}
    </button>
  );
}
```

The `pending` flag (when `desired` differs from `reported`) is the right UX hint for IoT — buttons feel sluggish if you don't show that the command is in-flight.

---

## 9. Testing

1. Open the dashboard, sign in
2. Tap "Light: off" — button should immediately go to "Light: on ⏳" (pending)
3. ESP8266 serial log shows the delta arriving, output toggling
4. Within 1–2 seconds, ⏳ should disappear (reported caught up)
5. Verify the LED on the relay module lights up
6. Reboot the ESP8266 — light should return to the last desired state automatically

Test the AC by tapping its power/temp controls and watching the indoor unit. If you see it beep but not change state, your IR code is wrong or the LED isn't aimed well.

---

## 10. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Dashboard button does nothing, no MQTT message | API 403 — Lambda role missing `iot:UpdateThingShadow` |
| Shadow updates but ESP doesn't react | Not subscribed to delta topic, or topic ACL in IoT policy missing |
| Relay clicks but light doesn't turn on | Mains wiring issue — separate from the IoT path; debug with a multimeter |
| AC ignores commands | Wrong protocol class, IR LED not aimed, weak LED current (use transistor with 5V supply) |
| Pending ⏳ never clears | Device not publishing `reported`, or shadow keys nested differently from desired |
| ESP8266 reboot loops with relay wired up | GPIO15 high at boot (HIGH on IN line of active-low relay pulls boot mode wrong) — move that relay channel or invert with a transistor |

---

## 11. What you learned

- AWS IoT Device Shadow model (desired / reported / delta)
- Pull-based state recovery on reconnect via `shadow/get`
- Separating state (shadow) from telemetry (time-series)
- IRremoteESP8266 patterns for stateful devices (AC) vs stateless (TV-style)
- Active-low relay modules and ESP8266 boot pin gotchas

## 12. Cost

- IoT Core shadow operations: $1.25 per million; you'll do maybe a few hundred per day. **<$0.01/month.**
- Additional Lambda invocations: still well within free tier
- No new always-on charges

**Total Phase 4 incremental: negligible (<$0.10/month).**

---

## 13. Next

In **Phase 5** you'll harden the whole thing: OTA firmware updates so you never have to plug the ESP8266 in again, IoT Device Defender for security audits, CloudWatch dashboards, and structured logging.
