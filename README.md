# Reclaim Energy Hot Water — C-Bus LogicMachine Integration

AWS IoT Core MQTT integration for the Reclaim Energy CO₂ heat-pump hot water
system on a Clipsal C-Bus 5500AC running LogicMachine (Lua 5.1).

---

## Overview

The integration subscribes to the device's AWS IoT Core status topic and writes
decoded values to C-Bus UserParams every **30 seconds while the compressor is
active**, or every **5 minutes when idle**. The resident script wakes every 5
seconds to process MQTT callbacks without blocking the C-Bus controller.

---

## File Inventory

| File | LogicMachine slot | Purpose |
|------|------------------|---------|
| `user_library_reclaim.lua` | User library | Full module — `reclaim` global |
| `script_resident_poll.lua` | Resident script (Sleep = 5 s) | Thin wrapper |

---

## Step 1 — Issue AWS IoT Core Certificates

You need three files per device: the Amazon root CA, a device certificate, and
a device private key. The steps below use the AWS CLI (Python boto3 variant
follows).

### Option A — AWS CLI

```bash
# 1. Create a Thing
aws iot create-thing --thing-name Reclaim-HW-CBus

# 2. Create keys and certificate (saves files locally)
aws iot create-keys-and-certificate \
    --set-as-active \
    --certificate-pem-outfile reclaim_cert.pem \
    --public-key-outfile      reclaim_pub.pem \
    --private-key-outfile     reclaim_key.pem

# Note the certificateArn from the output — needed in step 3.

# 3. Attach the certificate to your Thing
aws iot attach-thing-principal \
    --thing-name Reclaim-HW-CBus \
    --principal <certificateArn>

# 4. Create an IoT policy (if you don't already have one)
aws iot create-policy \
    --policy-name Reclaim-CBus-Policy \
    --policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Action": ["iot:Connect","iot:Subscribe","iot:Publish","iot:Receive"],
        "Resource": "*"
      }]
    }'

# 5. Attach the policy to the certificate
aws iot attach-principal-policy \
    --policy-name Reclaim-CBus-Policy \
    --principal <certificateArn>

# 6. Download the Amazon Root CA
curl -o AmazonRootCA1.pem \
    https://www.amazontrust.com/repository/AmazonRootCA1.pem
```

### Option B — Python boto3

```python
import boto3, json, pathlib

region  = "ap-southeast-2"
client  = boto3.client("iot", region_name=region)

# Create Thing
client.create_thing(thingName="Reclaim-HW-CBus")

# Create certificate
resp = client.create_keys_and_certificate(setAsActive=True)
pathlib.Path("reclaim_cert.pem").write_text(resp["certificatePem"])
pathlib.Path("reclaim_key.pem").write_text(resp["keyPair"]["PrivateKey"])
cert_arn = resp["certificateArn"]

# Attach Thing
client.attach_thing_principal(thingName="Reclaim-HW-CBus", principal=cert_arn)

# Create + attach policy
policy = {
    "Version": "2012-10-17",
    "Statement": [{
        "Effect": "Allow",
        "Action": ["iot:Connect", "iot:Subscribe", "iot:Publish", "iot:Receive"],
        "Resource": "*"
    }]
}
client.create_policy(policyName="Reclaim-CBus-Policy",
                     policyDocument=json.dumps(policy))
client.attach_principal_policy(policyName="Reclaim-CBus-Policy", principal=cert_arn)

# Amazon Root CA
import urllib.request
urllib.request.urlretrieve(
    "https://www.amazontrust.com/repository/AmazonRootCA1.pem",
    "AmazonRootCA1.pem"
)

print("Done. Files: AmazonRootCA1.pem, reclaim_cert.pem, reclaim_key.pem")
```

---

## Step 2 — Upload Certificate Files to the 5500AC

The 5500AC exposes an FTP server on the LAN. Upload all three files to
`/data/ftp/` (the default FTP root).

```bash
# Using curl
curl -T AmazonRootCA1.pem ftp://192.168.1.x/ --user admin:admin
curl -T reclaim_cert.pem  ftp://192.168.1.x/ --user admin:admin
curl -T reclaim_key.pem   ftp://192.168.1.x/ --user admin:admin
```

Replace `192.168.1.x` with your controller's IP address and `admin:admin` with
the FTP credentials configured in LogicMachine → Settings → FTP.

Verify the upload path in the LogicMachine file manager:
**Tools → File manager → /data/ftp/**

---

## Step 3 — Locate the Unit ID

The unit ID is a **17-digit decimal string** printed on the Reclaim Energy
unit's label (usually inside the cabinet lid or on the main PCB label). It may
also appear in the Reclaim Connect app under **Device → Details → Unit Serial**.

Example: `12345678901234567`

The integration derives a 14-character hex string from this number to form the
MQTT topic prefix (`dontek{hexid}/status/psw`).

---

## Step 4 — Configure `user.secrets`

Open **LogicMachine → Scripting → user.secrets** and add:

```lua
secrets.reclaim = {
  unit_id = "12345678901234567",   -- 17-digit decimal from the unit label
  cacert  = "/data/ftp/AmazonRootCA1.pem",
  cert    = "/data/ftp/reclaim_cert.pem",
  key     = "/data/ftp/reclaim_key.pem",
}
```

Save and reload scripts (**Tools → Reload scripts**).

---

## Step 5 — Load the Scripts

1. **User library** — go to **Scripting → User library**, paste the contents of
   `user_library_reclaim.lua`, and save.

2. **Resident script** — go to **Scripting → Resident scripts → Add**:
   - Name: `Reclaim HW Poll`
   - Sleep: `5` seconds
   - Code: paste the contents of `script_resident_poll.lua`
   - Enable and save.

3. Reload scripts: **Tools → Reload scripts**.

---

## Step 6 — Create UserParams

In **LogicMachine → Project → User parameters**, add the following parameters
on network `254` (or whichever network number matches `CBUS_NETWORK` in the
library). All types are **String** unless noted.

| Parameter name | Type | Unit / Notes |
|---|---|---|
| `ReclaimHW_TankTemp` | Number | °C |
| `ReclaimHW_AmbientTemp` | Number | °C |
| `ReclaimHW_OutletTemp` | Number | °C |
| `ReclaimHW_InletTemp` | Number | °C |
| `ReclaimHW_Power` | Number | W |
| `ReclaimHW_Current` | Number | A |
| `ReclaimHW_PumpActive` | Number | 0 = Idle, 1 = Active |
| `ReclaimHW_BoostActive` | Number | 0 = Off, 1 = On |
| `ReclaimHW_Mode` | String | Operating mode label |
| `ReclaimHW_CompSpeed` | Number | RPM |
| `ReclaimHW_CompHours` | Number | Total compressor hours |
| `ReclaimHW_CompStarts` | Number | Total compressor starts |
| `ReclaimHW_LastUpdated` | String | e.g. "01 Jan 2025, 08:30:00" |
| `ReclaimHW_Debug` | Boolean | Set to `true` for verbose logging |

---

## Step 7 — Verify Operation

1. Open **LogicMachine → Tools → Log viewer**.
2. Within 30 seconds you should see:

   ```
   RECLAIM [INFO]: Connected to AWS IoT Core (a254daig9zo2wn-ats.iot.ap-southeast-2.amazonaws.com)
   RECLAIM [INFO]: Subscribed to dontek<hexid>/status/psw
   ```

3. Set `ReclaimHW_Debug` to `true` and reload; on the next status message you
   will see a full decoded value table in the log.

---

## Adaptive Polling

| Compressor state | Poll interval |
|---|---|
| Active (`ReclaimHW_PumpActive = 1`) | Every **30 seconds** |
| Idle (`ReclaimHW_PumpActive = 0`) | Every **5 minutes** |

The resident script wakes every 5 seconds to service MQTT callbacks (keep-alive
and inbound messages), but only publishes a new read request when the above
interval has elapsed.

---

## PV Connectivity Mode

When `ReclaimHW_Mode` reads **"PV Connectivity"** (mode code 5), the unit is
drawing power from excess solar generation. You can use this in C-Bus
automations to:

- Display a solar hot water indicator on touch screens.
- Avoid boosting when the unit is already in PV mode.
- Log energy offset from solar vs. grid heating cycles.

To force PV Connectivity mode via Modbus write (register 40964, value 5):

```lua
-- In any LogicMachine event script:
reclaim.WriteRegister(40964, 5)
```

---

## Write Register Reference

Use `reclaim.WriteRegister(reg, value)` from any LogicMachine event script to
send a Modbus write command.

| Register | Function | Values |
|---|---|---|
| 40964 | Operating mode | 2–9 (see mode labels below) |
| 40990 | Boost | 0 = Off, 1 = On |

**Mode codes:**

| Code | Label |
|---|---|
| 2 | 24H |
| 3 | Off-Peak 1 |
| 4 | Off-Peak 2 |
| 5 | PV Connectivity |
| 6 | User Timers |
| 7 | User Timers & Temperature |
| 8 | PV Default Timer |
| 9 | Holiday Mode |

---

## Troubleshooting

**No log output at all**
- Confirm `user_library_reclaim.lua` is saved as a User library (not a resident
  script).
- Confirm the resident script has Sleep = 5 s and is enabled.
- Check **Tools → Reload scripts** was run after saving.

**`secrets.reclaim.unit_id is not set`**
- Open `user.secrets` and verify the `secrets.reclaim` block is syntactically
  correct Lua.

**`tls_set failed`**
- Verify the certificate paths match those in `user.secrets`.
- Use the LogicMachine file manager to confirm all three files exist in
  `/data/ftp/`.

**`MQTT connection refused`**
- Confirm the AWS IoT Core policy allows `iot:Connect` for the client ID
  `reclaim-cbus`.
- Verify the endpoint hostname in `AWS_HOSTNAME` matches your AWS account's
  IoT endpoint (check with `aws iot describe-endpoint --endpoint-type iot:Data-ATS`).

**Values not updating in UserParams**
- Check that all `ReclaimHW_*` parameters exist on the correct C-Bus network
  number (`CBUS_NETWORK` defaults to 254).
- Enable `ReclaimHW_Debug` and watch the log for the decoded value table.

---

## Architecture Notes

- The MQTT client is created once and reused across poll cycles. A `client:loop()`
  call each cycle services all MQTT callbacks without blocking.
- Decoded payloads are held in `_latestStatus` until the next write cycle
  consumes them, preventing duplicate UserParam writes.
- `_missingParamWarned` ensures missing-parameter warnings appear only once per
  session, keeping the log clean in production.
- `isDebuggingEnabled()` is pcall-wrapped and called once per poll; the result
  is cached in `dbg` and passed to all helpers.
