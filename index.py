"""Query Timestream for room telemetry — backs GET /data."""

import os
import json
import boto3

ts = boto3.client("timestream-query")
DB = os.environ.get("TS_DB", "iot_room")
TBL = os.environ.get("TS_TABLE", "telemetry")

CORS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Content-Type,Authorization",
    "Access-Control-Allow-Methods": "GET,OPTIONS",
}


def _ok(body):
    return {
        "statusCode": 200,
        "headers": {**CORS, "Content-Type": "application/json"},
        "body": json.dumps(body, default=str),
    }


def _err(code, msg):
    return {"statusCode": code, "headers": CORS, "body": json.dumps({"error": msg})}


def _query(sql):
    rows = []
    paginator = ts.get_paginator("query")
    for page in paginator.paginate(QueryString=sql):
        cols = [c["Name"] for c in page["ColumnInfo"]]
        for row in page["Rows"]:
            rows.append({cols[i]: _val(row["Data"][i]) for i in range(len(cols))})
    return rows


def _val(cell):
    if "NullValue" in cell:
        return None
    return cell.get("ScalarValue")


def lambda_handler(event, _ctx):
    qs = event.get("queryStringParameters") or {}
    device = qs.get("device", "room1")
    window = qs.get("window", "24h")
    kind = qs.get("kind", "history")

    # Whitelist to prevent injection — values are interpolated into SQL below
    if window not in {"1h", "6h", "24h", "7d"}:
        return _err(400, "invalid window")
    if not device.replace("-", "").replace("_", "").isalnum():
        return _err(400, "invalid device")

    if kind == "latest":
        sql = f"""
          SELECT * FROM "{DB}"."{TBL}"
          WHERE device_id = '{device}'
          ORDER BY time DESC LIMIT 1
        """
        return _ok({"rows": _query(sql)})

    bucket = {"1h": "1m", "6h": "5m", "24h": "15m", "7d": "1h"}[window]
    ago = {"1h": "1h", "6h": "6h", "24h": "24h", "7d": "7d"}[window]

    sql = f"""
      SELECT
        bin(time, {bucket}) AS bucket,
        AVG(temp_c)   AS temp_c,
        AVG(humidity) AS humidity
      FROM "{DB}"."{TBL}"
      WHERE device_id = '{device}'
        AND time > ago({ago})
      GROUP BY bin(time, {bucket})
      ORDER BY bucket ASC
    """
    return _ok({"rows": _query(sql), "window": window, "bucket": bucket})
