"""Read and update the device shadow — backs GET/POST /control."""

import os
import json
import boto3

iot = boto3.client("iot-data")
THING = os.environ.get("THING_NAME", "room1")

CORS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Content-Type,Authorization",
    "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
}

ALLOWED_KEYS = {"light", "fan", "ac"}


def _ok(body):
    return {
        "statusCode": 200,
        "headers": {**CORS, "Content-Type": "application/json"},
        "body": json.dumps(body),
    }


def _err(code, msg):
    return {"statusCode": code, "headers": CORS, "body": json.dumps({"error": msg})}


def lambda_handler(event, _ctx):
    method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
    if method == "POST":
        return _update(event)
    if method == "GET":
        return _read()
    return _err(405, "method not allowed")


def _read():
    resp = iot.get_thing_shadow(thingName=THING)
    return _ok(json.loads(resp["payload"].read()))


def _update(event):
    try:
        body = json.loads(event.get("body") or "{}")
    except Exception:
        return _err(400, "invalid json")

    bad = set(body.keys()) - ALLOWED_KEYS
    if bad:
        return _err(400, f"unknown keys: {sorted(bad)}")

    payload = {"state": {"desired": body}}
    iot.update_thing_shadow(
        thingName=THING,
        payload=json.dumps(payload).encode("utf-8"),
    )
    return _ok({"ok": True, "desired": body})
