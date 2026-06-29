# IoT Room Hub — Project Overview

Build an ESP8266-based room monitoring and control hub on AWS infrastructure. Sensors stream environmental data to the cloud, alerts fire when thresholds are crossed, a web dashboard lets you view history and control devices, and the whole thing is hardened for production-like operation.

## Goals

- **Monitor** temperature and humidity in your room
- **Control** lights/fan (via relays) and AC (via IR) from a phone or laptop
- **Learn** the major AWS IoT building blocks end-to-end: IoT Core, Device Shadows, IoT Rules, Timestream, Lambda, API Gateway, Cognito, S3/CloudFront, SNS, CloudWatch, IoT Jobs, Device Defender
- **Use it daily** — it should keep running once built, not be a one-weekend toy

## Phased plan

Each phase is independently usable. You can stop at any point and have a working system.

| # | Phase | What you get | New AWS services |
|---|---|---|---|
| 1 | Telemetry Pipeline | Sensor data flowing into Timestream | IoT Core, Timestream |
| 2 | Alerts | Email/SMS when thresholds breached | SNS, optional IoT Events |
| 3 | Dashboard | Web UI with charts, behind login | Lambda, API Gateway, Cognito, S3, CloudFront |
| 4 | Control Plane | Toggle lights/fan/AC from dashboard | Device Shadows (deeper), more Lambda |
| 5 | Hardening | OTA updates, security audit, observability | IoT Jobs, IoT Device Defender, CloudWatch |

## Hardware shortlist

- ESP8266 NodeMCU v3 (or Wemos D1 Mini)
- DHT22 sensor (temp + humidity, single-wire) — many breakout boards include the required 10kΩ pull-up
- 4-channel 5V relay module with optocouplers
- IR LED + 2N2222 NPN transistor + 220Ω resistor
- 0.96" SSD1306 OLED display (optional, for local readout)
- Breadboard, jumper wires, 5V/2A USB power supply

Total: ~$30–40.

## Region selection

Pick a single AWS region with both **IoT Core** and **Timestream**. As of writing, safe choices include `us-east-1`, `us-west-2`, `eu-west-1`, `eu-central-1`, and `ap-southeast-2`. Verify on the AWS regional services table before you start — Timestream is the limiting factor; IoT Core is in nearly every region. Use the same region for every service in this project.

## Cost expectation

At the message rates this project produces (one telemetry message every 30 seconds, occasional control commands, a few dashboard loads per day), total monthly AWS cost should be **$1–5/month**. The bulk of it is Timestream memory store and CloudFront. Most other services stay within free tier.

## Repository layout suggestion

```
iot-room-hub/
├── firmware/
│   ├── room-hub.ino          # ESP8266 firmware
│   ├── secrets.h             # WiFi creds, AWS endpoint (gitignored)
│   └── certs/                # Device cert + private key (gitignored)
├── infra/
│   ├── iot-policy.json
│   ├── iot-rule-telemetry.sql
│   ├── lambda-query-data/
│   └── lambda-shadow-update/
├── dashboard/
│   ├── src/
│   ├── public/
│   └── package.json
└── docs/
    └── phase-1..5.md
```

## Files in this set

- `phase-1-telemetry-pipeline.md` — foundation; get data flowing
- `phase-2-alerts.md` — SNS-driven notifications
- `phase-3-dashboard.md` — web UI, auth, charts
- `phase-4-control-plane.md` — relays, IR, device shadows
- `phase-5-hardening.md` — OTA, security, observability
- `terraform/` — Infrastructure-as-Code for everything above; see `terraform/README.md`. The phase docs explain *what* and *why*; the `phaseN-*.tf` files are *how*.

Read them in order. Each builds on the previous.
