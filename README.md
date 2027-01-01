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
| `script_resident_poll.lua` | Resident script (Sleep = 5 s) | Holds the configuration and calls the library |
| `script_event_boost.lua` | Event script on the `boost_group` C-Bus group (optional) | Records a Boost bell press for the resident script |
| `tests/test_poll.lua` | (not installed) | Offline test: `luajit tests/test_poll.lua` |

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
3. **Event Script** (1.4.0, only if you want Boost): choose a free C-Bus group (for example a lighting group), set it as
   `boost_group` in the resident script and **set the panel key on that group to bell press**. Then **Scripting → Event-based → Add**,
   choose that group (or a keyword tagged on it), code `script_event_boost.lua`.
4. Reload scripts (**Tools → Reload scripts**). After any change to the library, re-save the resident script: a running resident keeps
   the library copy it started with.

---

## Configuration

Everything is set in the resident script's `config` table; anything you leave out uses the default.

| Key | Default | Meaning |
|---|---|---|
| `cbus_network` | `Ethernet` | Network name of the User Parameters |
| `debug_param` | `Debug` | Boolean User Parameter that turns on verbose logging |
| `tank_capacity_l` | 315 | Tank size in litres |
| `tank_target_c` | 60 | Full-charge temperature |
| `cold_water_c` | 18 | Mains water temperature (fixed). `use_inlet_as_mains = true` uses the inlet sensor instead when it reads 5-30 °C |
| `shower_temp_c`, `shower_flow_lpm` | 42, 8.0 | Shower model for litres and minutes |
| `cop_base`, `cop_per_c` | 2.8, 0.075 | Estimated COP = base + per_c × ambient − 0.015 × (outlet − 55), limited to 1.5-6.5 |
| `poll_active_s`, `poll_idle_s` | 30, 60 | Read requests while the compressor runs and while idle |
| `watchdog_polls` | 3 | Reconnect when no message arrives for this many poll intervals |
| `params` | `{}` | Rename any output (`tank_temp = "HW_Tank"`) or skip it (`current_a = false`) |
| `status_param` | `ReclaimHW_Status` | Connection status text |
| `boost_group` | none | C-Bus group for Boost, e.g. `"0/56/200"`. Set the panel key to bell press. Unset = no Boost |
| `boost_request_timeout_s` | 120 | A Boost press that cannot be sent (not connected) for this long is dropped |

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
| `ReclaimHW_TankEnergy` | Float (14) | kWh | Tank stored thermal energy |
| `ReclaimHW_TankSOC` | Float (14) | % | Tank thermal state of charge (0–100%) |
| `ReclaimHW_EstCOP` | Float (14) | — | Real-time estimated Coefficient of Performance |
| `ReclaimHW_HeatOutput` | Float (14) | kW | Instantaneous thermal heat delivery |
| `ReclaimHW_ReheatTime` | Float (14) | min | Estimated reheat time to 60°C target setpoint |
| `ReclaimHW_HotWaterVol` | Float (14) | L | Usable blended 42°C hot water volume |
| `ReclaimHW_ShowerMins` | Float (14) | min | Available shower duration (8.0 L/min @ 42°C) |
| `ReclaimHW_LastUpdated` | String (255) | — | Last telemetry timestamp string |
| `ReclaimHW_Status` | String (255) | — | Optional. `OK`, `Connecting` or `ERROR: ...` (connection state) |
| `ReclaimHW_State` | UInt32 (12) | — | 1.4.0. Custom values: `0` No data, `1` Idle, `2` Heating, `3` Boost, `4` Error. 0 until the first message |
| `ReclaimHW_LastCOP` | Float (14) | — | 1.4.0. Mean estimated COP of the current or last heating run, held while idle |
| `Debug` | Boolean (1) | — | Global debug logging toggle |

---

## Step 7 — LogicMachine Trend Logs

The following trend logs are configured under **LogicMachine → Trends** in category **Hot Water**:

| Trend Log Name | Source Object | Resolution | Aggregation | Description |
|---|---|---|---|---|
| `Hot Water Tank Temp` | `ReclaimHW_TankTemp` | 5 min | Average | Tank water temperature history |
| `Hot Water Power` | `ReclaimHW_Power` | 5 min | Average | Instantaneous power draw |
| `Hot Water Tank SOC` | `ReclaimHW_TankSOC` | 5 min | Average | Tank state of charge % |
| `Hot Water Stored Energy` | `ReclaimHW_TankEnergy` | 15 min | Average | Net stored thermal energy |
| `Hot Water Heat Pump COP` | `ReclaimHW_EstCOP` | 5 min | Average | Real-time estimated COP |
| `Hot Water Heat Output` | `ReclaimHW_HeatOutput` | 5 min | Average | Thermal heat delivery rate (kW) |
| `Hot Water Shower Runtime Available` | `ReclaimHW_ShowerMins` | 15 min | Average | Usable shower time (min @ 42°C) |
| `Hot Water Outlet Temp` | `ReclaimHW_OutletTemp` | 5 min | Average | Heat pump outlet water temp |

---

## Step 8 — Verification & Logging

1. Open **LogicMachine → Tools → Log viewer**.
2. Within 10–15 seconds of enabling the resident script, you will see:
   ```
   RECLAIM [INFO]: Connected to AWS IoT Core
   ```
   After that the log stays quiet while things work. `ReclaimHW_Status` reads `OK`.
   If the connection drops (a router restart, an internet outage) you will see one `RECLAIM [WARN]: status: ERROR: connection lost ...`
   line, then `Connected to AWS IoT Core` again when it comes back.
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

`WriteRegister` only works **inside the resident script**: it sends on that script's MQTT connection, and every script on the controller
runs in its own Lua state. Called from an event script it returns false ("MQTT client not connected").

**Boost on a bell press (1.4.0):** set `boost_group` in the resident script to a C-Bus group and set the panel key on that group to
**bell press** (a dashboard button can press the same group). `script_event_boost.lua`, attached to that group, stores the press time in
`storage` (`reclaim:boost_request`) and writes the group back to 0. The resident sends register 40990 = 1 within one cycle (about 5 s) and
clears the request. A press older than `boost_request_timeout_s` (120 s, e.g. while the heat pump is offline) is dropped and logged.
There is no stop: a boost ends by itself.
