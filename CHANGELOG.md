# Changelog

All notable changes to this project will be documented in this file.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/), following [Semantic Versioning](https://semver.org/).

## [1.4.0] - 2027-01-01
### Added
- **`ReclaimHW_State`** (uint32 with custom values): `0` No data, `1` Idle, `2` Heating, `3` Boost, `4` Error. Derived in the library from the connection status and the pump (register 200) and boost (40990) values. It stays 0 until the first message; an error writes `4` once per outage. Written change-only, like every value.
- **`ReclaimHW_LastCOP`** (float): the mean estimated COP of the current or last heating run. It is held while the compressor is off, so a display never shows the idle `EstCOP` of 0. Samples below 100 W (estimate 0) are not counted.
- **Boost on a bell press.** New resident setting `boost_group` (a C-Bus group, no default: unset = no Boost). Set the panel key on that group to bell press. **`script_event_boost.lua`** (event script on that group) stores the press time in `storage` (`reclaim:boost_request`) and writes the group back to 0; it does not load the library. The resident sends register 40990 = 1 and clears the request; a request older than `boost_request_timeout_s` (120 s) is dropped and logged. There is no stop.
### Changed
- The README's example event script that called `reclaim.WriteRegister` is replaced. `WriteRegister` sends on the resident script's MQTT connection; an event script runs in its own Lua state with no connection, so the call returned false there ("MQTT client not connected").
- README: `cold_water_c` default is 18 (the table still said 15 after 1.3.2).
### Tests
- `tests/test_poll.lua`: state derivation and transitions (Heating, Boost, Idle, Error on a lost connection, held through retries, back after the reconnect), LastCOP over a run (mean, held while idle, a new run starts fresh), and Boost (the event script stores the press, writes the group to 0 and ignores its own 0; the resident sends 40990 = 1 once and clears it; off without `boost_group`; a press while offline waits, then is dropped after the timeout and not sent later; never 40990 = 0). 56 checks.

## [1.3.2] - 2026-12-31
### Changed
- **Mains water temperature is a fixed 18 °C by default** (`cold_water_c`, set in the resident script). The heat pump inlet sensor was used as mains whenever it read 5-30 °C, but on this unit it reads tank or loop water: 23 °C idle and 49-50 °C while heating (2026-12-31). The idle reading made the charge, stored energy, litres and shower minutes depend on that sensor. `use_inlet_as_mains = true` restores the old behaviour for installs where it really measures mains. 18 °C matches r5e/ha-reclaim-tank-insights.

## [1.3.1] - 2026-12-31
### Fixed
- 1.3.0 never connected on the controller. The "not connected after 60 s" check counted from 0 on a fresh start, so it dropped every new connection on its first loop, before the TLS handshake with AWS could finish. It now counts from when the connect started. The offline test broker connected on the first loop, so the tests missed it; a test with a slow connect is added.

## [1.3.0] - 2026-12-31
### Fixed
- **The integration went silent after the broker connection dropped.** On 2026-12-31 the router restarted at 03:18 (a UniFi firmware update). Reclaim's last message arrived at 03:17 and nothing was written or logged for the next 7 hours. lua-mosquitto's `loop()` does not raise an error when the connection is lost; it returns `nil, code, message` and calls `ON_DISCONNECT`. Neither was handled, so the script kept looping on a dead client.
  - `loop()`, `connect()`, `publish()` and `subscribe()` results are checked. A lost connection drops the client and reconnects with back-off (5, 15, 30, 60, 120, then 300 s).
  - A watchdog reconnects when no message has arrived for 3 poll intervals (3 minutes while idle).
  - Optional `ReclaimHW_Status` parameter: `OK`, `Connecting`, or `ERROR: <why> (retry in N s)`. The error is logged once per change.
### Changed
- No `INFO` log line for every message (it is a debug line now).
- Values are written only when they change, and again every 10 minutes. `ReclaimHW_LastUpdated` is still written with every message.
- The MQTT client id can be set with `mqtt_client_id` (default `reclaim-cbus`, as before). It must be unique per installation.
- All settings can be set in the resident script's `config` table: tank size and target, cold water, shower temperature and flow, the COP model, poll intervals, the network name, and any User Parameter name (`params = { current_a = false }` skips one). The library defaults are the 1.2.0 values.
- The library returns its module, so `local reclaim = require("user.reclaim")` works as well as the global.
### Tests
- `tests/test_poll.lua` (offline, a fake lua-mosquitto with the real return conventions): connect, values written, no per-message log, change-only writes, the 03:17 drop (status shows it, the client is destroyed, back-off, reconnect when the broker returns), the watchdog, a renamed output and the thermal model. The 1.2.0 library fails at the first check that needs a status or a reconnect.

## [1.2.0] - 2026-12-30
### Added
- Reclaim Tank Insights thermal model:
  - `ReclaimHW_TankEnergy` (kWh): Stored thermal energy in tank above cold water baseline.
    - `ReclaimHW_TankSOC` (%): Tank thermal state of charge relative to 60°C target setpoint.
    - `ReclaimHW_EstCOP`: Real-time empirical inverter heat pump Coefficient of Performance based on ambient air and water temperature.
    - `ReclaimHW_HeatOutput` (kW): Instantaneous thermal heat delivery to the tank.
    - `ReclaimHW_ReheatTime` (min): Estimated time to reach full 60°C charge.
    - `ReclaimHW_HotWaterVol` (L): Estimated usable 42°C blended hot water volume.
    - `ReclaimHW_ShowerMins` (min): Available continuous shower runtime in minutes based on 8.0 L/min flow rate at 42°C.
  - Created LogicMachine Trend Logs (Category: "Hot Water") for Tank Temperature, Electrical Power, Tank SOC, Stored Energy, Estimated COP, Heat Output, Shower Minutes Available, and Outlet Temperature.

## [1.1.1] - 2026-12-30
### Changed
- Changed debug toggle parameter from `ReclaimHW_Debug` to global C-Bus UserParam `Debug` (`0/250/65535`).

## [1.1.0] - 2026-12-30
### Fixed
- Fixed `ParsePayload` Modbus register extraction: Reclaim status payloads return `modbusVal` as an interleaved `[reg, val, reg, val, ...]` array rather than a contiguous zero-indexed array.
- Fixed `deriveHexId`: Reclaim 17-digit decimal unit IDs convert to 14 hex characters (12-char MAC + 2-char checksum); added arbitrary-precision decimal-to-hex conversion for 32-bit Lua engines and trimmed the checksum so the MQTT topic correctly subscribes to `dontek<mac>/status/psw`.
- Fixed `CBUS_NETWORK` parameter: Defaulted to local network `0` with string conversion for `SetUserParam`.
- Added automatic initial QoS 1 read publish on MQTT connect.

## [1.0.0] - 2025-01-01
### Added
- Initial release of Reclaim Energy Hot Water C-Bus LogicMachine integration.
- `user_library_reclaim.lua` and `script_resident_poll.lua`.
