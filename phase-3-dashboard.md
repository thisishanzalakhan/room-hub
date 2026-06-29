# Phase 3 — Dashboard

> **Goal:** A web dashboard you can open on your phone, sign in to with Cognito, and see live and historical charts of your room data. Backed by API Gateway + Lambda querying Timestream, hosted on S3 behind CloudFront.

**Estimated time:** 6–10 hours. This is the biggest learning phase — a lot of AWS surface area.

**Success criteria**

- [ ] Open `https://your-cloudfront-domain/` on your phone
- [ ] Log in with a Cognito user
- [ ] See current temp and humidity as headline numbers
- [ ] See line charts for the last 24h
- [ ] Charts refresh every minute without a page reload

---

## 1. Architecture additions

```
[Browser] -- HTTPS --> [CloudFront] -- origin --> [S3 (static site)]
   |                                                       
   |  Cognito-signed REST                                  
   v                                                       
[API Gateway] --> [Lambda] --> [Timestream]                
   ^                                                       
   |                                                       
[Cognito User Pool]  (auth)                                
```

---

## 2. Cognito user pool

### 2.1 Create the pool

Console: **Amazon Cognito → User pools → Create user pool**.

- Sign-in options: **Email**
- Password policy: default is fine for a personal project
- MFA: optional (skip for now, enable in Phase 5)
- Self-service signup: **Disabled** (this is your private dashboard — you'll create the user yourself)
- Required attributes: `email`
- Email provider: send via Cognito (free for low volume)
- App client name: `room-dashboard`
- Client type: **Public client** (no secret — runs in the browser)
- Authentication flows: enable **ALLOW_USER_SRP_AUTH** and **ALLOW_REFRESH_TOKEN_AUTH**

Save the **User Pool ID** (`REGION_xxxxxxxxx`) and **App client ID** (`xxxxxxxxxxxxxxxxxxxxxxxxxx`).

### 2.2 Create your user

```bash
aws cognito-idp admin-create-user \
  --user-pool-id REGION_xxxxxxxxx \
  --username you@example.com \
  --user-attributes Name=email,Value=you@example.com Name=email_verified,Value=true \
  --message-action SUPPRESS \
  --temporary-password 'ChangeMe123!'
```

You'll be forced to set a permanent password on first sign-in.

---

## 3. Lambda: query Timestream

### 3.1 Function

Create a Python 3.12 Lambda named `query-room-data`. It accepts a query type and returns aggregated data.

```python
# lambda_function.py
import os, json
from datetime import datetime, timezone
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
    return {"statusCode": 200, "headers": {**CORS, "Content-Type": "application/json"},
            "body": json.dumps(body, default=str)}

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
    if "NullValue" in cell: return None
    return cell.get("ScalarValue")

def lambda_handler(event, _ctx):
    qs = event.get("queryStringParameters") or {}
    device = qs.get("device", "room1")
    window = qs.get("window", "24h")  # 1h | 6h | 24h | 7d
    kind   = qs.get("kind", "history")  # history | latest

    # Whitelist to prevent SQL injection
    if window not in {"1h", "6h", "24h", "7d"}:
        return _err(400, "invalid window")
    if not device.replace("-","").replace("_","").isalnum():
        return _err(400, "invalid device")

    if kind == "latest":
        sql = f"""
          SELECT * FROM "{DB}"."{TBL}"
          WHERE device_id = '{device}'
          ORDER BY time DESC LIMIT 1
        """
        return _ok({"rows": _query(sql)})

    # Bucket size scales with window
    bucket = {"1h": "1m", "6h": "5m", "24h": "15m", "7d": "1h"}[window]
    ago    = {"1h": "1h",  "6h": "6h", "24h": "24h", "7d": "7d"}[window]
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
```

### 3.2 IAM role for the Lambda

Attach a role with:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "timestream:Select",
        "timestream:DescribeEndpoints",
        "timestream:DescribeTable",
        "timestream:ListMeasures"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ],
      "Resource": "*"
    }
  ]
}
```

### 3.3 Environment variables

- `TS_DB=iot_room`
- `TS_TABLE=telemetry`

### 3.4 Memory / timeout

512 MB memory, 10-second timeout. Timestream queries on the memory store are fast — most return in <1 second.

---

## 4. API Gateway (HTTP API)

Use **HTTP API**, not REST API. It's cheaper, simpler, and has built-in Cognito JWT authorizers.

### 4.1 Create

Console: **API Gateway → HTTP APIs → Create**.

- Name: `room-api`
- Integration: skip for now
- Routes: skip for now

### 4.2 Add JWT authorizer

**Authorization → Manage authorizers → Create**:

- Authorizer type: **JWT**
- Name: `cognito-jwt`
- Identity source: `$request.header.Authorization`
- Issuer URL: `https://cognito-idp.REGION.amazonaws.com/USER_POOL_ID`
- Audience: your app client ID

### 4.3 Add routes

| Method | Path | Integration | Authorization |
|---|---|---|---|
| GET | `/data` | Lambda `query-room-data` | `cognito-jwt` |
| GET | `/data/latest` | Lambda `query-room-data` | `cognito-jwt` |
| OPTIONS | `/data` | Mock 204 (CORS) | none |

Or just one route `/data` and switch on query params (matches the Lambda code above).

### 4.4 CORS

Console: **API → CORS**.

- Access-Control-Allow-Origin: your CloudFront URL (or `*` during dev)
- Access-Control-Allow-Headers: `Content-Type, Authorization`
- Access-Control-Allow-Methods: `GET, OPTIONS`
- Max age: `3600`

Save the **Invoke URL** — looks like `https://xxxxxx.execute-api.REGION.amazonaws.com`.

---

## 5. Frontend

Stack: React + Vite + Chart.js, plus `amazon-cognito-identity-js` for auth. Keep it minimal — this is a personal dashboard, not a SaaS.

### 5.1 Scaffold

```bash
npm create vite@latest dashboard -- --template react-ts
cd dashboard
npm install amazon-cognito-identity-js chart.js react-chartjs-2
```

### 5.2 Config (src/config.ts)

```typescript
export const config = {
  region:       "REGION",
  userPoolId:   "REGION_xxxxxxxxx",
  userPoolClientId: "xxxxxxxxxxxxxxxxxxxxxxxxxx",
  apiBase:      "https://xxxxxx.execute-api.REGION.amazonaws.com",
};
```

### 5.3 Auth helper (src/auth.ts)

```typescript
import {
  CognitoUserPool, CognitoUser, AuthenticationDetails,
  CognitoUserSession,
} from "amazon-cognito-identity-js";
import { config } from "./config";

const pool = new CognitoUserPool({
  UserPoolId: config.userPoolId,
  ClientId:   config.userPoolClientId,
});

export function signIn(email: string, password: string): Promise<CognitoUserSession> {
  const user = new CognitoUser({ Username: email, Pool: pool });
  const auth = new AuthenticationDetails({ Username: email, Password: password });
  return new Promise((resolve, reject) =>
    user.authenticateUser(auth, {
      onSuccess: resolve,
      onFailure: reject,
      newPasswordRequired: () => reject(new Error("New password required")),
    })
  );
}

export function getSession(): Promise<CognitoUserSession | null> {
  const user = pool.getCurrentUser();
  if (!user) return Promise.resolve(null);
  return new Promise((resolve) =>
    user.getSession((_err: Error | null, session: CognitoUserSession | null) =>
      resolve(session && session.isValid() ? session : null)
    )
  );
}

export function signOut() {
  pool.getCurrentUser()?.signOut();
}

export async function getIdToken(): Promise<string | null> {
  const session = await getSession();
  return session ? session.getIdToken().getJwtToken() : null;
}
```

### 5.4 API client (src/api.ts)

```typescript
import { config } from "./config";
import { getIdToken } from "./auth";

export async function getData(window: "1h" | "6h" | "24h" | "7d" = "24h") {
  const token = await getIdToken();
  if (!token) throw new Error("Not authenticated");
  const res = await fetch(`${config.apiBase}/data?window=${window}`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw new Error(`API ${res.status}`);
  return res.json();
}

export async function getLatest() {
  const token = await getIdToken();
  if (!token) throw new Error("Not authenticated");
  const res = await fetch(`${config.apiBase}/data?kind=latest`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw new Error(`API ${res.status}`);
  return res.json();
}
```

### 5.5 Dashboard component (src/App.tsx)

```tsx
import { useEffect, useState } from "react";
import { Line } from "react-chartjs-2";
import "chart.js/auto";
import { getData, getLatest } from "./api";
import { signIn, getSession, signOut } from "./auth";

type Row = {
  bucket?: string; time?: string;
  temp_c?: string; humidity?: string;
};

export default function App() {
  const [authed, setAuthed] = useState(false);
  const [latest, setLatest] = useState<Row | null>(null);
  const [history, setHistory] = useState<Row[]>([]);

  useEffect(() => {
    getSession().then((s) => setAuthed(!!s));
  }, []);

  useEffect(() => {
    if (!authed) return;
    const refresh = async () => {
      const [l, h] = await Promise.all([getLatest(), getData("24h")]);
      setLatest(l.rows?.[0] ?? null);
      setHistory(h.rows ?? []);
    };
    refresh();
    const id = setInterval(refresh, 60_000);
    return () => clearInterval(id);
  }, [authed]);

  if (!authed) return <SignIn onSuccess={() => setAuthed(true)} />;

  const labels = history.map((r) => r.bucket ?? "");
  const tempData     = history.map((r) => Number(r.temp_c   ?? 0));
  const humidityData = history.map((r) => Number(r.humidity ?? 0));

  return (
    <div style={{ padding: 16, fontFamily: "system-ui" }}>
      <header style={{ display: "flex", justifyContent: "space-between" }}>
        <h1>Room hub</h1>
        <button onClick={() => { signOut(); setAuthed(false); }}>Sign out</button>
      </header>

      <section style={{ display: "grid", gridTemplateColumns: "repeat(2,1fr)", gap: 12 }}>
        <Stat label="Temp"     value={latest?.temp_c}   unit="°C" />
        <Stat label="Humidity" value={latest?.humidity} unit="%" />
      </section>

      <h2>Last 24h</h2>
      <Line data={{
        labels,
        datasets: [
          { label: "Temp °C",   data: tempData,     borderColor: "#d97706" },
          { label: "Humidity %", data: humidityData, borderColor: "#0ea5e9", yAxisID: "y1" },
        ],
      }} options={{
        scales: {
          y:  { position: "left"  },
          y1: { position: "right", grid: { drawOnChartArea: false } },
        },
      }} />
    </div>
  );
}

function Stat({ label, value, unit }: { label: string; value?: string; unit: string }) {
  return (
    <div style={{ padding: 16, border: "1px solid #ddd", borderRadius: 8 }}>
      <div style={{ color: "#666", fontSize: 13 }}>{label}</div>
      <div style={{ fontSize: 28 }}>{value ? Number(value).toFixed(1) : "—"} {unit}</div>
    </div>
  );
}

function SignIn({ onSuccess }: { onSuccess: () => void }) {
  const [email, setEmail] = useState("");
  const [pw, setPw]       = useState("");
  const [err, setErr]     = useState("");
  return (
    <form
      onSubmit={async (e) => {
        e.preventDefault();
        try { await signIn(email, pw); onSuccess(); }
        catch (err) { setErr((err as Error).message); }
      }}
      style={{ padding: 32, maxWidth: 360, margin: "auto" }}
    >
      <h1>Sign in</h1>
      <input type="email" placeholder="Email" value={email} onChange={(e) => setEmail(e.target.value)} />
      <input type="password" placeholder="Password" value={pw} onChange={(e) => setPw(e.target.value)} />
      <button type="submit">Sign in</button>
      {err && <p style={{ color: "red" }}>{err}</p>}
    </form>
  );
}
```

This is bare bones — no styling library, no router, no state management. Sufficient for Phase 3; polish later if you want.

---

## 6. Hosting: S3 + CloudFront

### 6.1 Build

```bash
npm run build
# outputs to dist/
```

### 6.2 S3 bucket

```bash
aws s3 mb s3://room-dashboard-yourname --region REGION
aws s3 website s3://room-dashboard-yourname \
  --index-document index.html \
  --error-document index.html
```

**Block all public access** on the bucket. CloudFront will reach it via Origin Access Control (OAC), not directly.

Upload:

```bash
aws s3 sync ./dist s3://room-dashboard-yourname --delete
```

### 6.3 CloudFront distribution

Console: **CloudFront → Distributions → Create distribution**.

- Origin domain: your S3 bucket (use the bucket name, not the website endpoint)
- Origin access: **Origin Access Control (recommended)** → create new OAC
- After creating, CloudFront shows a bucket policy snippet — apply it to your S3 bucket
- Viewer protocol policy: **Redirect HTTP to HTTPS**
- Allowed HTTP methods: GET, HEAD
- Cache policy: **CachingOptimized**
- Default root object: `index.html`
- Custom error response: 403 and 404 → return `/index.html` with 200 (so SPA routes work)

The distribution gets a URL like `https://d1234567890.cloudfront.net`. That's your dashboard URL. Custom domain (Route 53 + ACM certificate) is optional.

### 6.4 Re-deploys

```bash
npm run build
aws s3 sync ./dist s3://room-dashboard-yourname --delete
aws cloudfront create-invalidation --distribution-id ABCDEF1234 --paths "/*"
```

---

## 7. Putting it together — first run

1. Open the CloudFront URL on your phone
2. Sign in with the Cognito user (initial temp password)
3. Set a new permanent password when prompted
4. Dashboard should load, show "—" briefly, then populate
5. Headline numbers and 24h chart appear

If the API returns 401, your JWT didn't make it — open browser devtools and inspect the `Authorization` header on the `/data` request.

If the API returns 403 with `User is not authorized to perform: timestream:Select`, your Lambda role is missing the Timestream policy.

---

## 8. Polish ideas (skip for first pass)

- Time-window selector (1h / 6h / 24h / 7d buttons)
- Multiple charts on tabs (heat index, dew point computed from temp + humidity)
- Alert config UI (write thresholds to DynamoDB; Phase 2 Lambda reads them)
- Dark mode
- PWA manifest + service worker → installable on phone home screen
- Charts streaming via WebSockets (IoT Core supports MQTT-over-WSS with Cognito Identity Pool credentials — much fancier; consider in Phase 5)

---

## 9. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Sign-in returns "User does not exist" | Username case-sensitivity; Cognito stores email as `email_verified` but signs in by `username` (the email) |
| API 401 even with valid login | JWT authorizer issuer URL wrong, audience mismatch, or `Authorization` header missing in CORS allowed-headers |
| API 200 but `rows: []` | Device ID filter mismatch — Timestream stores `device_id` (snake), check Phase 1 rule dimension mapping |
| CORS errors in browser console | `OPTIONS` route not configured, or CloudFront stripping headers (set origin request policy to forward auth headers) |
| 403 on CloudFront for `/somewhere` | SPA routing not configured — set custom error responses (404, 403 → /index.html, 200) |
| `npm run dev` works but built site doesn't | Hardcoded `localhost` URLs in config; rebuild with the prod API URL |

---

## 10. What you learned

- Cognito user pools, app clients, JWT validation
- HTTP API Gateway with JWT authorizer (cheaper, simpler than REST API)
- Lambda + Timestream query patterns, parameterized aggregations
- IAM least-privilege for the Lambda role
- S3 + CloudFront with Origin Access Control (the right way; public buckets are out)
- SPA hosting quirks (custom error responses for client-side routing)

## 11. Cost

- Cognito: 50k MAU free
- API Gateway HTTP API: $1 per million requests — ~free at your usage
- Lambda: 1M requests + 400k GB-s free — free
- Timestream queries: $0.01 per GB scanned — chart query scans a few KB, ~free
- S3 storage: pennies for a built React app
- CloudFront: 1 TB egress + 10M requests free for new accounts; otherwise $0.085/GB egress

**Total Phase 3: ~$0.10–0.50/month**, dominated by CloudFront if you're past the new-account tier.

---

## 12. Next

In **Phase 4** you'll add actuators: relays for lights/fan and IR control for AC, driven by the dashboard via device shadows.
