# Reclaim Energy Hot Water — C-Bus LogicMachine Integration

AWS IoT Core MQTT integration for the Reclaim Energy CO₂ heat-pump hot water system (Dontek controller) on a Clipsal C-Bus 5500AC / 5500NAC / Wiser for C-Bus running LogicMachine (Lua 5.1).

---

## Overview

The integration connects via mutual TLS to Reclaim's AWS IoT Core broker, subscribes to the device's status topic, and synchronises decoded Modbus telemetry directly into C-Bus User Parameters.

- **Active Polling**: Queries telemetry every **30 seconds** when the compressor is active.
- **Idle Polling**: Backs off to every **60 seconds** when idle.
- **Event-Driven**: Non-blocking `client:loop()` execution inside a 5-second resident script.
- **Controls**: Supports Boost toggle and Operating Mode changes via Modbus register writes.

---

## File Inventory

| File | LogicMachine slot | Purpose |
|---|---|---|
| `user_library_reclaim.lua` | User library | Core driver module — registered as `reclaim` |
| `script_resident_poll.lua` | Resident script (Sleep = 5 s) | Execution wrapper |

---

## Step 1 — Obtain AWS IoT Core Certificates

Reclaim uses an open Amazon Cognito Identity Pool to authenticate units and clients. You can generate active client certificates and download the Amazon Root CA using the provided Python script (no AWS account or login required).

### Option A — Automated Python Certificate Fetcher

Run the following Python script locally on your workstation:

```python
import boto3
import urllib.request
import pathlib

AWS_REGION = "ap-southeast-2"
IDENTITY_POOL = "ap-southeast-2:e04c5d62-0c40-4eac-a343-27d5f76c4920"

print("1. Authenticating to Reclaim Cognito Identity Pool...")
cognito = boto3.client("cognito-identity", region_name=AWS_REGION)
identity = cognito.get_id(IdentityPoolId=IDENTITY_POOL)["IdentityId"]
creds = cognito.get_credentials_for_identity(IdentityId=identity)["Credentials"]

print("2. Generating active client certificate and private key...")
iot = boto3.client(
    "iot",
    region_name=AWS_REGION,
    aws_access_key_id=creds["AccessKeyId"],
    aws_secret_access_key=creds["SecretKey"],
    aws_session_token=creds["SessionToken"],
)
keys = iot.create_keys_and_certificate(setAsActive=True)
iot.attach_policy(policyName="pswpolicy", target=keys["certificateArn"])

pathlib.Path("reclaim_cert.pem").write_text(keys["certificatePem"])
pathlib.Path("reclaim_key.pem").write_text(keys["keyPair"]["PrivateKey"])

print("3. Downloading Amazon Root CA...")
urllib.request.urlretrieve(
    "https://www.amazontrust.com/repository/AmazonRootCA1.pem",
    "AmazonRootCA1.pem"
)

print("Done! Files created: AmazonRootCA1.pem, reclaim_cert.pem, reclaim_key.pem")
```

---

## Step 2 — Upload Certificate Files to the 5500AC

Upload all three generated files to `/data/ftp/` on the C-Bus controller via FTPS or FTP:

- `AmazonRootCA1.pem`
- `reclaim_cert.pem`
- `reclaim_key.pem`

---

## Step 3 — Locate Your Unit ID

The unit ID is a **17-digit decimal number** found on the sticker inside your Reclaim controller lid or in the Reclaim mobile app under **Device → Details → Serial Number**.

*(Note: The integration automatically handles 64-bit precision conversion and derives the 12-character MAC hex address required for the MQTT topic).*

---

## Step 4 — Configure `user.secrets`

In **LogicMachine → Scripting → user.secrets**, add your Reclaim configuration block:

```lua
s.reclaim = {
  unit_id = "12345678901234567",   -- Your 17-digit decimal Unit ID
  cacert  = "/data/ftp/AmazonRootCA1.pem",
  cert    = "/data/ftp/reclaim_cert.pem",
  key     = "/data/ftp/reclaim_key.pem",
}
```

Save and reload scripts (**Tools → Reload scripts**).

---

## Step 5 — Load the Scripts

1. **User Library**: Go to **Scripting → User library**, paste the contents of `user_library_reclaim.lua`, name it `user.reclaim`, and save.
2. **Resident Script**: Go to **Scripting → Resident scripts → Add**:
   - **Name**: `Reclaim HW Poll`
   - **Sleep interval**: `5` seconds
   - **Code**: paste the contents of `script_resident_poll.lua`
   - **Active**: Check Enabled and save.
3. Reload scripts (**Tools → Reload scripts**).

---

## Step 6 — C-Bus User Parameters

Create the following User Parameters in your C-Bus project / LogicMachine under **Network 0 (App 250)**:

| Parameter Name | Data Type | Units | Description |
|---|---|---|---|
| `ReclaimHW_TankTemp` | Float (14) | °C | Tank water temperature |
| `ReclaimHW_AmbientTemp` | Float (14) | °C | Outdoor ambient temperature |
| `ReclaimHW_OutletTemp` | Float (14) | °C | Heat pump outlet water temperature |
| `ReclaimHW_InletTemp` | Float (14) | °C | Heat pump inlet water temperature |
| `ReclaimHW_Power` | UInt32 (12) | W | Instantaneous power consumption |
| `ReclaimHW_Current` | Float (14) | A | Compressor current draw |
| `ReclaimHW_PumpActive` | Boolean (1) | — | Compressor active state (0 = Idle, 1 = Active) |
| `ReclaimHW_BoostActive` | Boolean (1) | — | Boost mode state (0 = Off, 1 = On) |
| `ReclaimHW_Mode` | String (255) | — | Operating mode label (e.g. "User Timers & Temperature") |
| `ReclaimHW_CompSpeed` | UInt32 (12) | RPM | Compressor inverter speed |
| `ReclaimHW_CompHours` | UInt32 (12) | hrs | Lifetime compressor run hours |
| `ReclaimHW_CompStarts` | UInt32 (12) | starts | Lifetime compressor start count |
| `ReclaimHW_LastUpdated` | String (255) | — | Last telemetry timestamp string |
| `Debug` | Boolean (1) | — | Global debug logging toggle |

---

## Step 7 — Verification & Logging

1. Open **LogicMachine → Tools → Log viewer**.
2. Within 10–15 seconds of enabling the resident script, you will see:
   ```
   RECLAIM [INFO]: Connected to AWS IoT Core (a254daig9zo2wn-ats.iot.ap-southeast-2.amazonaws.com)
   RECLAIM [INFO]: Subscribed to dontek<mac_hex>/status/psw
   RECLAIM [INFO]: ON_MESSAGE received on dontek<mac_hex>/status/psw (len=1295)
   ```
3. When the global `Debug` User Parameter is enabled (`true`), the script logs detailed register decodes and value updates.

---

## Modbus Control Reference

You can trigger Reclaim controls from any C-Bus Event Script or automation using `reclaim.WriteRegister(reg, value)`:

| Register | Function | Values |
|---|---|---|
| `40990` | **Boost Control** | `1` = On, `0` = Off |
| `40964` | **Operating Mode** | `2`–`9` (see mode table below) |

### Mode Codes:
- `2`: 24H
- `3`: Off-Peak 1
- `4`: Off-Peak 2
- `5`: PV Connectivity
- `6`: User Timers
- `7`: User Timers & Temperature
- `8`: PV Default Timer
- `9`: Holiday Mode

**Example Event Script to Toggle Boost:**
```lua
-- Attach to a C-Bus Boost Group Address or Trigger button:
local val = event.getvalue()
local is_on = (val == 255 or val == 1 or val == true)
reclaim.WriteRegister(40990, is_on and 1 or 0)
```
