-- =============================================================================
-- RECLAIM ENERGY HOT WATER — C-BUS LOGICMACHINE INTEGRATION
-- =============================================================================
-- Platform : Clipsal C-Bus 5500AC (LogicMachine OEM), Lua 5.1
-- Protocol : AWS IoT Core MQTT, mutual TLS, port 8883
-- Version  : 1.4.0 (2027-01-01)
-- Author   : C-Bus Smart Home
--
-- File     : user_library_reclaim.lua
-- Purpose  : Full library module. Load via LogicMachine "User library" slot.
--            Exposes global table `reclaim` with entry point reclaim.Resident_Poll()
--
-- CHANGELOG:
--   v1.4.0 (2027-01-01): ReclaimHW_State (0 No data, 1 Idle, 2 Heating, 3 Boost, 4 Error), derived from the status, pump and boost
--                        values. ReclaimHW_LastCOP: the mean estimated COP of the current or last heating run, held while idle (the
--                        live EstCOP reads 0 whenever the compressor is off). Boost on a bell press: script_event_boost.lua (on the
--                        boost_group) stores a request in storage; the resident sends register 40990 = 1 and clears it. WriteRegister
--                        only works inside the resident script (it needs the resident's MQTT connection).
--   v1.3.2 (2026-12-31): mains temperature is a fixed 18 C by default (cold_water_c). The heat pump inlet sensor is not mains on
--                        Reclaim units (23 C idle, 49-50 C while heating), so using it skewed every derived figure. use_inlet_as_mains
--                        turns the old behaviour back on.
--   v1.3.1 (2026-12-31): FIX (1.3.0): the 'not connected after 60 s' check counted from 0 on a fresh start, so it dropped every
--                        new connection on its first loop and never let one finish. It now counts from when the connect started.
--   v1.3.0 (2026-12-31): FIX: the integration went silent after the broker dropped the connection (seen 2026-12-31 03:17, no data for
--                        7 hours, nothing logged). lua-mosquitto's loop() does not raise on a lost connection: it returns nil, code, message
--                        and calls ON_DISCONNECT, and neither was handled, so the script kept looping on a dead client. Now: loop()'s
--                        return value and ON_DISCONNECT are checked, the client reconnects with back-off (5 s up to 5 min), and a watchdog
--                        reconnects if no message arrives for 3 poll intervals. ReclaimHW_Status shows OK or the error.
--                        Quieter: no INFO line per message (debug only); values are written only when they change (and every 10 min).
--                        All settings (tank size, target, shower, parameter names, intervals) can be overridden from the resident
--                        script's config table; the defaults are the 1.2.0 values.
--   v1.2.0 (2026-12-30): Added Tank Insights thermal model (stored thermal energy, state of charge %, estimated COP, instantaneous heat output, reheat time, blended 42°C hot water volume, and available shower runtime in minutes).
--   v1.1.0 (2026-12-30): Fixed modbusVal interleaved register parsing, 12-char MAC hexid derivation, and string network parameter.
--   v1.0.0 (2025-01-01): Initial release.
-- =============================================================================


-- =============================================================================
-- SECTION 1 — REQUIRE / MODULE TABLE
-- =============================================================================

local mqtt = require('mosquitto')
local json = require('json')
local sec  = require('user.secrets').reclaim

local R = {}
reclaim = R   -- global registration so LogicMachine resident scripts can call reclaim.Resident_Poll()


-- =============================================================================
-- SECTION 2 — CONFIGURATION
-- =============================================================================

-- Defaults. Every value here can be overridden from the resident script: reclaim.Resident_Poll({ tank_capacity_l = 250, ... }).
local DEFAULTS = {
  cbus_network         = "Ethernet",   -- C-Bus network name for the User Parameters ("Ethernet" = local network 0)
  debug_param          = "Debug",      -- boolean User Parameter that turns on verbose logging
  aws_hostname         = "a254daig9zo2wn-ats.iot.ap-southeast-2.amazonaws.com",   -- Reclaim's AWS IoT Core endpoint (all units)
  mqtt_port            = 8883,
  mqtt_keepalive       = 60,           -- seconds
  mqtt_client_id       = "reclaim-cbus", -- must be unique per installation; kept as 1.2.0 had it (the AWS policy may restrict ids)
  poll_active_s        = 30,           -- read request while the compressor runs
  poll_idle_s          = 60,           -- read request while idle
  watchdog_polls       = 3,            -- reconnect when no message arrives for this many poll intervals
  rewrite_after_s      = 600,          -- an unchanged value is written again after this long
  loop_timeout_ms      = 200,          -- client:loop() wait per resident cycle
  -- tank model (Reclaim / Sanden 315 L by default)
  tank_capacity_l      = 315,
  tank_target_c        = 60.0,
  cold_water_c         = 18.0,         -- mains water temperature (as r5e/ha-reclaim-tank-insights). 1.3.2: was 15 and the inlet sensor
  use_inlet_as_mains   = false,        -- true = use the heat pump inlet sensor (5-30 C) as mains. Off: on Reclaim units it reads tank
                                       -- or loop water (23 C idle, 49-50 C heating on 2026-12-31), not mains
  shower_temp_c        = 42.0,
  shower_flow_lpm      = 8.0,
  nominal_heat_kw      = 4.5,
  cop_base             = 2.8,          -- estimated COP = cop_base + cop_per_c x ambient - 0.015 x (outlet - 55), clamped 1.5-6.5
  cop_per_c            = 0.075,
  status_param         = "ReclaimHW_Status",       -- OK / Connecting / ERROR: ...   (optional: create it to see the state)
  last_updated_param   = "ReclaimHW_LastUpdated",
  -- 1.4.0: Boost on a bell press. boost_group is the C-Bus group the panel key (set to bell press) or dashboard button presses;
  -- script_event_boost.lua on that group stores a request under boost_storage_key, and this script sends it. No default: nil = off.
  boost_group          = nil,          -- e.g. "0/56/200" (network/application/group)
  boost_storage_key    = "reclaim:boost_request",   -- must match script_event_boost.lua
  boost_request_timeout_s = 120,       -- a request older than this (e.g. pressed while offline) is dropped and logged
  params               = nil,          -- override any User Parameter name, e.g. { tank_temp = "HW_Tank" }; false = do not write it
}

-- Backoff between reconnect attempts (seconds), indexed by consecutive failures.
local RECONNECT_BACKOFF = { 5, 15, 30, 60, 120, 300 }

local SPECIFIC_HEAT_WATER_KWH = 0.0011622 -- kWh per litre per °C (4.186 kJ / 3600)

-- Modbus read request: register 1, value 1 asks the unit for a full dump.
local READ_REG, READ_VAL = 1, 1

-- Active config (DEFAULTS merged with the resident script's table on each poll).
local C = DEFAULTS

-- =============================================================================
-- SECTION 3 — ID MAPS / LOOKUP TABLES
-- =============================================================================

-- Operating mode code → human-readable label (Australian English).
local MODE_LABELS = {
  [2] = "24H",
  [3] = "Off-Peak 1",
  [4] = "Off-Peak 2",
  [5] = "PV Connectivity",
  [6] = "User Timers",
  [7] = "User Timers & Temperature",
  [8] = "PV Default Timer",
  [9] = "Holiday Mode",
}

-- Register address → field name in the decoded status table.
-- Temperatures marked "signed" require the signed-short conversion.
local REGISTER_MAP = {
  [50]    = { field = "case_temp",     scale = 0.5,    signed = true  },
  [79]    = { field = "tank_temp",     scale = 0.5,    signed = true  },
  [200]   = { field = "pump",          scale = 1,      signed = false },
  [213]   = { field = "outlet_temp",   scale = 1,      signed = true  },
  [214]   = { field = "inlet_temp",    scale = 1,      signed = true  },
  [215]   = { field = "discharge_temp",scale = 1,      signed = true  },
  [216]   = { field = "suction_temp",  scale = 1,      signed = true  },
  [217]   = { field = "evap_temp",     scale = 1,      signed = true  },
  [218]   = { field = "ambient_temp",  scale = 1,      signed = true  },
  [219]   = { field = "comp_speed",    scale = 1,      signed = false },
  [220]   = { field = "water_speed",   scale = 1,      signed = false },
  [221]   = { field = "fan_speed",     scale = 1,      signed = false },
  [222]   = { field = "comp_hours",    scale = 1,      signed = false },
  [223]   = { field = "comp_starts",   scale = 1,      signed = false },
  [225]   = { field = "power_w",       scale = 1,      signed = false },
  [226]   = { field = "current_a",     scale = 0.001,  signed = false },
  [40964] = { field = "mode",          scale = 1,      signed = false },
  [40990] = { field = "boost",         scale = 1,      signed = false },
}

-- UserParam names to write for each decoded field (defaults; override with config.params).
-- nil entries are silently ignored by safeSetUserParam.
local DEFAULT_PARAM_MAP = {
  tank_temp     = "ReclaimHW_TankTemp",
  ambient_temp  = "ReclaimHW_AmbientTemp",
  outlet_temp   = "ReclaimHW_OutletTemp",
  inlet_temp    = "ReclaimHW_InletTemp",
  power_w       = "ReclaimHW_Power",
  current_a     = "ReclaimHW_Current",
  pump          = "ReclaimHW_PumpActive",
  boost         = "ReclaimHW_BoostActive",
  mode          = "ReclaimHW_Mode",
  comp_speed    = "ReclaimHW_CompSpeed",
  comp_hours    = "ReclaimHW_CompHours",
  comp_starts   = "ReclaimHW_CompStarts",
  tank_energy   = "ReclaimHW_TankEnergy",
  tank_soc      = "ReclaimHW_TankSOC",
  est_cop       = "ReclaimHW_EstCOP",
  heat_output   = "ReclaimHW_HeatOutput",
  reheat_time   = "ReclaimHW_ReheatTime",
  hot_water_vol = "ReclaimHW_HotWaterVol",
  shower_mins   = "ReclaimHW_ShowerMins",
  state         = "ReclaimHW_State",      -- 1.4.0: 0 No data, 1 Idle, 2 Heating, 3 Boost, 4 Error (create it with these custom values)
  last_cop      = "ReclaimHW_LastCOP",    -- 1.4.0: mean estimated COP of the current or last heating run
}

-- ReclaimHW_State values (set the same numbers as the parameter's custom values so the dashboard shows the words).
local STATE = { NO_DATA = 0, IDLE = 1, HEATING = 2, BOOST = 3, ERROR = 4 }
R.STATE = STATE

local BOOST_REG = 40990   -- Modbus register: 1 = start boost

-- The parameter name for a field: config.params wins (false = do not write), then the default.
local function paramFor(field)
  local over = C.params
  if type(over) == "table" and over[field] ~= nil then return over[field] end
  return DEFAULT_PARAM_MAP[field]
end


-- =============================================================================
-- SECTION 4 — MODULE STATE
-- =============================================================================

-- MQTT client handle (created once, reused across polls).
local _mqttClient = nil

-- Whether the MQTT client is currently connected to the broker.
local _mqttConnected = false

-- UNIX timestamp of the last read request sent to the device.
local _lastPublishTime = 0

-- Cached pump state from the last successful decode (true = compressor running).
local _pumpActive = false

-- Most recent decoded status table (populated by the ON_MESSAGE callback).
local _latestStatus = nil

-- Prevents repeated "missing UserParam" log entries (key = "network:paramName").
local _missingParamWarned = {}

-- Tracks whether we logged a connection error this cycle (avoids spam).
local _connectErrorLogged = false

-- Reconnect back-off and the watchdog.
local _failCount       = 0
local _retryAt         = 0
local _lastMessageTime = 0
local _connectedAt     = 0     -- when the current client was created (connect started), for the 'not connected' check

-- Change-only writes: last value written per param and when.
local _lastWritten, _lastWrittenAt = {}, {}

-- Last status text written, so it is written (and logged) only on change.
local _lastStatus = nil

-- 1.4.0: the current heating run's COP samples (for ReclaimHW_LastCOP).
local _run = { sum = 0, n = 0, active = false }
local _errorStateWritten = false   -- State 4 written for the current outage (reset by the next OK)


-- =============================================================================
-- SECTION 5 — LOGGING HELPERS
-- =============================================================================

-- Returns true when the global Debug UserParam (0/250/65535) is set to a truthy value.
local function isDebuggingEnabled(network, custom_debug_param, explicit_debug)
  if explicit_debug == true then return true end
  local net = network or C.cbus_network or "Ethernet"
  local param_name = custom_debug_param or C.debug_param
  local ok, val = pcall(GetUserParam, net, param_name)
  if ok and val ~= nil then
    return val == true or val == 1 or val == "1" or val == "true"
  end
  return false
end

-- Write a debug-level log line only when debug logging is enabled.
-- dbg must be the cached boolean from the top of Resident_Poll.
local function debuglog(str, dbg)
  if dbg then log("RECLAIM [DBG]: " .. tostring(str)) end
end

-- Unconditional informational log line (always visible in the LM log).
local function infolog(str)
  log("RECLAIM [INFO]: " .. tostring(str))
end

-- Unconditional warning log line.
local function warnlog(str)
  log("RECLAIM [WARN]: " .. tostring(str))
end


-- =============================================================================
-- SECTION 6 — C-BUS I/O HELPERS
-- =============================================================================

-- Read a UserParam by name. Returns the value on success, nil on error.
local function safeGetUserParam(network, name)
  local net = network or C.cbus_network or "Ethernet"
  local ok, val = pcall(GetUserParam, net, name)
  return ok and val or nil
end

-- Write a UserParam by name.
--   value == nil  → silent no-op (no guard needed at call sites)
--   missing param → warns once per param per session, then is silent
local function safeSetUserParam(network, name, value, dbg)
  if value == nil or name == nil or name == false then return end
  local net = network or C.cbus_network or "Ethernet"
  local ok, err = pcall(SetUserParam, net, name, value)
  if not ok then
    local key = tostring(net) .. ":" .. tostring(name)
    if not _missingParamWarned[key] then
      warnlog("UserParam '" .. tostring(name) .. "' does not exist on network '"
              .. tostring(net) .. "' – skipping write: " .. tostring(err))
      _missingParamWarned[key] = true
    end
  else
    debuglog("  SET " .. tostring(name) .. " = " .. tostring(value), dbg)
  end
end


-- Write only when the value changed (or was last written more than rewrite_after_s ago). Numbers are compared after rounding to
-- 2 decimals so float noise does not count as a change.
local function setIfChanged(name, value, dbg)
  if value == nil or name == nil or name == false then return end
  local key = tostring(name)
  local cmp = type(value) == "number" and string.format("%.2f", value) or tostring(value)
  local t = os.time()
  if _lastWritten[key] == cmp and t - (_lastWrittenAt[key] or 0) < C.rewrite_after_s then return end
  _lastWritten[key], _lastWrittenAt[key] = cmp, t
  safeSetUserParam(C.cbus_network, name, value, dbg)
end

-- Status text for the optional status parameter. Logged once per change.
local function setStatus(text, dbg)
  if text == _lastStatus then return end
  _lastStatus = text
  if text:find("^ERROR") then warnlog("status: " .. text) else debuglog("status: " .. text, dbg) end
  setIfChanged(C.status_param, text, dbg)
  -- 1.4.0: the first error shows on the State parameter at once, once per outage (the retries alternate "Connecting" and new
  -- ERROR texts; one write is enough, and it keeps the writes change-only).
  if text == "OK" then
    _errorStateWritten = false
  elseif text:find("^ERROR") and not _errorStateWritten then
    _errorStateWritten = true
    setIfChanged(paramFor("state"), STATE.ERROR, dbg)
  end
end

-- =============================================================================
-- SECTION 7 — UTILITY FUNCTIONS
-- =============================================================================

-- Decode a signed 16-bit integer from an unsigned register value.
-- Modbus registers are unsigned 16-bit; values above 32767 represent negatives.
local function toSignedShort(val)
  if val == nil then return nil end
  if val > 32767 then
    return val - 65536
  end
  return val
end

-- Arbitrary-precision decimal string to hex converter for 32-bit Lua engines.
local function decimalStringToHex(dec_str)
  dec_str = tostring(dec_str):match("^%s*(.-)%s*$")
  if #dec_str == 12 and dec_str:match("^[0-9a-fA-F]+$") then
    return dec_str:lower()
  end
  local digits = {}
  for i = 1, #dec_str do
    local d = tonumber(dec_str:sub(i, i))
    if not d then return nil end
    digits[i] = d
  end
  local hex = {}
  while #digits > 0 do
    local rem = 0
    local next_digits = {}
    for i = 1, #digits do
      local cur = rem * 10 + digits[i]
      local q = math.floor(cur / 16)
      rem = cur % 16
      if #next_digits > 0 or q > 0 then
        next_digits[#next_digits + 1] = q
      end
    end
    hex[#hex + 1] = string.format("%x", rem)
    digits = next_digits
  end
  local res = {}
  for i = #hex, 1, -1 do
    res[#res + 1] = hex[i]
  end
  return table.concat(res)
end

-- Derive the 12-character hex device ID (MAC address) from a 17-digit unit_id string.
-- The 17-digit decimal number converts to a 14-hex-digit string (12-char MAC + 2-char checksum).
-- The MQTT topic requires the 12-char MAC prefix without the checksum suffix.
local function deriveHexId(unit_id)
  if unit_id == nil or unit_id == "" then
    warnlog("unit_id is not configured in secrets.reclaim")
    return nil
  end
  local hex = decimalStringToHex(unit_id)
  if not hex then
    warnlog("unit_id '" .. tostring(unit_id) .. "' is not a valid number")
    return nil
  end
  if #hex >= 14 then
    return hex:sub(1, 12)
  elseif #hex >= 12 then
    return hex:sub(1, 12)
  else
    return hex
  end
end

-- Return the MQTT subscribe topic for this device.
local function subscribeTopicFor(hexid)
  return "dontek" .. hexid .. "/status/psw"
end

-- Return the MQTT publish topic (command) for this device.
local function publishTopicFor(hexid)
  return "dontek" .. hexid .. "/cmd/psw"
end

-- Build a read-request JSON payload string (no external JSON library needed).
local function buildReadPayload()
  return string.format(
    '{"messageId":"read","modbusReg":%d,"modbusVal":[%d]}',
    READ_REG,
    READ_VAL
  )
end

-- Build a write-request JSON payload string.
local function buildWritePayload(reg, value)
  return string.format(
    '{"messageId":"write","modbusReg":%d,"modbusVal":[%d]}',
    reg,
    value
  )
end

-- Current UNIX timestamp (seconds). Uses os.time() which is available on LM.
local function now()
  return os.time()
end

-- Format a timestamp for display.
local function formatTimestamp(t)
  return os.date("%d %b %Y, %H:%M:%S", t)
end


-- =============================================================================
-- SECTION 8 — DERIVED VALUE FUNCTIONS
-- =============================================================================

-- Derive the human-readable mode label from a raw mode register value.
-- Returns the label string, or "Unknown (N)" when the code is not in the map.
local function deriveModeLabel(modeCode)
  if modeCode == nil then return nil end
  return MODE_LABELS[modeCode] or ("Unknown (" .. tostring(modeCode) .. ")")
end

-- Determine the appropriate poll interval (seconds) based on pump state.
-- When the compressor is active we want frequent updates; otherwise we back off.
local function derivePollInterval(pumpActive)
  if pumpActive then
    return C.poll_active_s
  end
  return C.poll_idle_s
end

-- Calculate thermal energy stored in tank above cold water baseline (kWh).
function R.calcStoredEnergy(tankTemp, coldTemp, capacityL)
  if tankTemp == nil then return nil end
  local cold = coldTemp or C.cold_water_c
  local cap  = capacityL or C.tank_capacity_l
  local deltaT = math.max(0, tankTemp - cold)
  local kwh = cap * deltaT * SPECIFIC_HEAT_WATER_KWH
  return math.floor(kwh * 100 + 0.5) / 100
end
local calcStoredEnergy = R.calcStoredEnergy

-- Calculate thermal state of charge (% of 60°C target).
function R.calcTankSOC(tankTemp, coldTemp, targetTemp)
  if tankTemp == nil then return nil end
  local cold   = coldTemp or C.cold_water_c
  local target = targetTemp or C.tank_target_c
  if target <= cold then return 0 end
  local soc = ((tankTemp - cold) / (target - cold)) * 100
  soc = math.max(0, math.min(100, soc))
  return math.floor(soc * 10 + 0.5) / 10
end
local calcTankSOC = R.calcTankSOC

-- Calculate empirical Coefficient of Performance (COP) based on ambient & outlet temp.
function R.calcEstimatedCOP(ambientTemp, outletTemp, pumpActive, powerW)
  if not pumpActive or (powerW and powerW < 100) then
    return 0.0
  end
  local amb  = ambientTemp or 20.0
  local outT = outletTemp or 60.0
  local cop  = C.cop_base + (C.cop_per_c * amb) - (0.015 * (outT - 55.0))
  cop = math.max(1.5, math.min(6.5, cop))
  return math.floor(cop * 100 + 0.5) / 100
end
local calcEstimatedCOP = R.calcEstimatedCOP

-- Calculate instantaneous thermal heat output delivery in kW.
function R.calcThermalHeatOutput(powerW, cop, pumpActive)
  if not pumpActive or powerW == nil or powerW < 100 or cop == nil or cop <= 0 then
    return 0.0
  end
  local kw = (powerW * cop) / 1000.0
  return math.floor(kw * 100 + 0.5) / 100
end
local calcThermalHeatOutput = R.calcThermalHeatOutput

-- Calculate estimated reheat time in minutes to reach target temperature.
function R.calcReheatTime(tankTemp, targetTemp, heatOutputKw, capacityL)
  if tankTemp == nil then return nil end
  local target = targetTemp or C.tank_target_c
  if tankTemp >= target then return 0.0 end
  local cap = capacityL or C.tank_capacity_l
  local energyNeededKwh = cap * (target - tankTemp) * SPECIFIC_HEAT_WATER_KWH
  local rateKw = (heatOutputKw and heatOutputKw > 0.5) and heatOutputKw or C.nominal_heat_kw
  local mins = (energyNeededKwh / rateKw) * 60.0
  return math.floor(mins + 0.5)
end
local calcReheatTime = R.calcReheatTime

-- Calculate usable blended 42°C hot water volume in Litres.
function R.calcHotWaterVolume(tankTemp, coldTemp, capacityL)
  if tankTemp == nil then return nil end
  local cold = coldTemp or C.cold_water_c
  local cap  = capacityL or C.tank_capacity_l
  local showerT = C.shower_temp_c
  if tankTemp <= cold then return 0.0 end
  if tankTemp <= showerT then
    local partial = cap * ((tankTemp - cold) / (showerT - cold))
    return math.floor(math.max(0, partial) + 0.5)
  end
  local vol = cap * ((tankTemp - cold) / (showerT - cold))
  return math.floor(vol + 0.5)
end
local calcHotWaterVolume = R.calcHotWaterVolume

-- Calculate estimated available shower duration in minutes (based on 8.0 L/min @ 42°C).
function R.calcShowerMins(hotWaterVol, flowRateLpm)
  if hotWaterVol == nil then return nil end
  local flow = flowRateLpm or C.shower_flow_lpm
  if flow <= 0 then return 0.0 end
  local mins = hotWaterVol / flow
  return math.floor(mins * 10 + 0.5) / 10
end
local calcShowerMins = R.calcShowerMins

-- 1.4.0: the state the dashboard shows. statusText is the last status ("OK", "Connecting", "ERROR: ..."), pump and boost the
-- decoded register values (1 = on). Boost wins over Heating (a boost run heats too). Returns a STATE number.
function R.deriveState(statusText, pump, boost)
  if type(statusText) == "string" and statusText:find("^ERROR") then return STATE.ERROR end
  if pump == nil and boost == nil then return STATE.NO_DATA end
  if boost == 1 then return STATE.BOOST end
  if pump == 1 then return STATE.HEATING end
  return STATE.IDLE
end

-- 1.4.0: mean estimated COP over a heating run. run = { sum, n, active } (module state, or a test table). Call once per decoded
-- message. A sample counts only while the compressor runs and the estimate is above 0 (calcEstimatedCOP gives 0 below 100 W).
-- A new run starts on the first counted sample after the compressor was off. Returns the run's mean (2 decimals), or nil when the
-- run has no samples yet: the caller then writes nothing, so the parameter keeps the last run's value while idle.
function R.updateRunCOP(run, pumpActive, cop)
  if not pumpActive then
    run.active = false
    return nil
  end
  if cop == nil or cop <= 0 then return nil end
  if not run.active then run.sum, run.n, run.active = 0, 0, true end
  run.sum, run.n = run.sum + cop, run.n + 1
  return math.floor(run.sum / run.n * 100 + 0.5) / 100
end

-- Build a sorted debug table string from a flat key→value table for log output.
local function buildDebugTable(tbl, title)
  local keys = {}
  for k in pairs(tbl) do keys[#keys + 1] = k end
  table.sort(keys)
  local lines = { "  " .. string.rep("─", 36), "  " .. title }
  for _, k in ipairs(keys) do
    lines[#lines + 1] = string.format("  %-24s %s", k, tostring(tbl[k]))
  end
  lines[#lines + 1] = "  " .. string.rep("─", 36)
  return table.concat(lines, "\n")
end


-- =============================================================================
-- SECTION 9 — MQTT CONNECT / PUBLISH
-- =============================================================================

-- Drop the client (after an error, a disconnect or a silent broker) and schedule the next attempt with back-off.
local function dropClient(reason, dbg)
  if _mqttClient then
    pcall(function() _mqttClient:disconnect() end)
    pcall(function() _mqttClient:destroy() end)
  end
  _mqttClient, _mqttConnected = nil, false
  _failCount = _failCount + 1
  local delay = RECONNECT_BACKOFF[math.min(_failCount, #RECONNECT_BACKOFF)]
  _retryAt = now() + delay
  setStatus("ERROR: " .. tostring(reason) .. " (retry in " .. delay .. " s)", dbg)
end

-- Initialise the MQTT client, attach callbacks and start the connection.
-- lua-mosquitto: connect/loop/publish return true on success, or nil, code, message on a lost connection (they only raise for
-- programming errors), and ON_DISCONNECT(success, rc, text) runs when the broker goes away.
local function initMqttClient(hexid, dbg)
  if not sec or not sec.unit_id then
    setStatus("ERROR: secrets.reclaim.unit_id is not set", dbg)
    return false
  end
  local client_id = C.mqtt_client_id or "reclaim-cbus"
  debuglog("Initialising MQTT client id=" .. client_id, dbg)
  setStatus("Connecting", dbg)

  local client = mqtt.new(client_id, true)

  -- Mutual TLS: CA, client certificate and key from user.secrets.
  local tlsOk, tlsRes, _, tlsMsg = pcall(function() return client:tls_set(sec.cacert, nil, sec.cert, sec.key) end)
  if not tlsOk or tlsRes == nil then
    dropClient("TLS setup failed: " .. tostring(tlsOk and tlsMsg or tlsRes), dbg)
    return false
  end

  client.ON_CONNECT = function(success, rc, text)
    if success then
      _mqttConnected = true
      _connectErrorLogged = false
      _lastMessageTime = now()        -- the watchdog counts from the connection
      infolog("Connected to AWS IoT Core")
      local subTopic = subscribeTopicFor(hexid)
      local okS, resS, _, msgS = pcall(function() return client:subscribe(subTopic, 0) end)
      if okS and resS then
        debuglog("Subscribed to " .. subTopic, dbg)
        local okP = pcall(function() return client:publish(publishTopicFor(hexid), buildReadPayload(), 1, false) end)
        if okP then _lastPublishTime = now() end
      else
        warnlog("Subscribe failed: " .. tostring(okS and msgS or resS))
      end
    else
      _mqttConnected = false
      if not _connectErrorLogged then
        warnlog("MQTT connection refused: " .. tostring(text) .. " (rc=" .. tostring(rc) .. ")")
        _connectErrorLogged = true
      end
    end
  end

  client.ON_DISCONNECT = function(success, rc, text)
    _mqttConnected = false
    if not success then debuglog("ON_DISCONNECT: " .. tostring(text) .. " (rc=" .. tostring(rc) .. ")", dbg) end
  end

  client.ON_MESSAGE = function(mid, topic, payload)
    _lastMessageTime = now()
    debuglog("message on " .. tostring(topic) .. " (" .. tostring(payload and #payload or 0) .. " bytes)", dbg)
    local decoded, err = R.ParsePayload(payload, false)
    if decoded then
      _latestStatus = decoded
    else
      warnlog("Payload parse error: " .. tostring(err))
    end
  end

  local connOk, res, _, msg = pcall(function() return client:connect(C.aws_hostname, C.mqtt_port, C.mqtt_keepalive) end)
  _mqttClient = client
  _connectedAt = now()                -- the 60 s 'not connected' allowance counts from here
  if not connOk or res == nil then
    dropClient("connect failed: " .. tostring(connOk and msg or res), dbg)
    return false
  end
  return true
end

-- Send a read-request to the device over MQTT. Returns true on success.
local function publishReadRequest(hexid, dbg)
  if not _mqttClient or not _mqttConnected then return false end
  local ok, res, _, msg = pcall(function() return _mqttClient:publish(publishTopicFor(hexid), buildReadPayload(), 1, false) end)
  if not ok or res == nil then
    dropClient("publish failed: " .. tostring(ok and msg or res), dbg)
    return false
  end
  debuglog("Published read request", dbg)
  _lastPublishTime = now()
  return true
end

-- Send a write-request to the device over MQTT.
-- reg   : Modbus register address (integer)
-- value : integer value to write
-- Returns true on success.
function R.WriteRegister(reg, value)
  local hexid = deriveHexId(sec and sec.unit_id)
  if not hexid then return false end
  if not _mqttClient or not _mqttConnected then
    warnlog("WriteRegister: MQTT client not connected")
    return false
  end
  local ok, res, _, msg = pcall(function() return _mqttClient:publish(publishTopicFor(hexid), buildWritePayload(reg, value), 0, false) end)
  if not ok or res == nil then
    warnlog("WriteRegister publish failed: " .. tostring(ok and msg or res))
    return false
  end
  infolog("WriteRegister reg=" .. reg .. " val=" .. value)
  _lastPublishTime = 0               -- read back the new state on the next cycle
  return true
end


-- =============================================================================
-- SECTION 10 — PAYLOAD PARSER (register decode)
-- =============================================================================

-- Parse a JSON payload string received from the device status topic.
--
-- The device returns a JSON object with a "modbusVal" key containing a flat
-- array of register values.  The array is zero-indexed; register address N
-- maps to array index (N - 1).
--
-- Returns (decoded_table, nil) on success.
-- Returns (nil, error_string) on failure.
--
-- NOTE: LogicMachine's Lua 5.1 environment provides a built-in JSON library
--       as the global `JSON` (or `json`). We attempt both names.
function R.ParsePayload(payload, dbg)
  if payload == nil or payload == "" then
    return nil, "empty payload"
  end

  -- ── JSON decode ───────────────────────────────────────────────────────────
  local parsed
  local ok, err = pcall(function()
    parsed = (json.pdecode and json.pdecode(payload)) or json.decode(payload)
  end)
  if not ok or type(parsed) ~= "table" then
    return nil, "JSON decode failed: " .. tostring(err or "unknown")
  end

  local modbusVal = parsed["modbusVal"]
  if type(modbusVal) ~= "table" then
    return nil, "modbusVal missing or not an array"
  end

  debuglog("ParsePayload: modbusVal array length=" .. #modbusVal, dbg)

  -- ── Build register lookup map ─────────────────────────────────────────────
  -- The device returns modbusVal as an interleaved [reg, val, reg, val, ...] array
  -- or for write acknowledgements, as a single [val] associated with modbusReg.
  local rawRegisters = {}
  if parsed["messageId"] == "read" and parsed["modbusReg"] == 1 then
    for i = 1, #modbusVal, 2 do
      local r = modbusVal[i]
      local v = modbusVal[i + 1]
      if r and v then
        rawRegisters[r] = v
      end
    end
  elseif parsed["messageId"] == "write" and parsed["modbusReg"] then
    rawRegisters[parsed["modbusReg"]] = modbusVal[1]
  end

  -- ── Register extraction ───────────────────────────────────────────────────
  local status = {}

  for reg, meta in pairs(REGISTER_MAP) do
    local raw = rawRegisters[reg]
    if raw ~= nil then
      local val = tonumber(raw)
      if val ~= nil then
        if meta.signed then
          val = toSignedShort(val)
        end
        if meta.scale ~= 1 then
          val = val * meta.scale
          -- Round to 2 decimal places to avoid floating-point noise.
          val = math.floor(val * 100 + 0.5) / 100
        end
        status[meta.field] = val
      end
    end
  end

  -- ── Mode label derivation ─────────────────────────────────────────────────
  if status.mode ~= nil then
    status.mode_label = deriveModeLabel(status.mode)
  end

  debuglog("ParsePayload decoded " .. (function()
    local n = 0; for _ in pairs(status) do n = n + 1 end; return n
  end)() .. " fields", dbg)

  return status, nil
end


-- =============================================================================
-- SECTION 11 — RESIDENT POLL
-- =============================================================================

-- Primary entry point called by the resident script on every wake-up cycle.
-- The resident script should sleep about 5 seconds between calls.
--
-- Responsibilities per cycle:
--   1. Cache the debug flag once.
--   2. Ensure the MQTT client exists and is looped (callbacks fired).
--   3. Decide whether to send a read request (adaptive polling).
--   4. Write any newly decoded status values to UserParams.
function R.Resident_Poll(config)

  -- ── 0. Merge the resident script's config over the defaults ───────────────
  if type(config) == "table" then
    local merged = {}
    for k, v in pairs(DEFAULTS) do merged[k] = v end
    for k, v in pairs(config) do merged[k] = v end
    C = merged
  else
    C = DEFAULTS
  end

  -- ── 1. Cache debug flag once per cycle ───────────────────────────────────
  local ok, dbgVal = pcall(isDebuggingEnabled, C.cbus_network, C.debug_param, C.debug)
  local dbg = ok and dbgVal or false

  -- ── 2. Derive hexid from secrets ──────────────────────────────────────────
  local unit_id = sec and sec.unit_id
  if not unit_id then
    setStatus("ERROR: secrets.reclaim.unit_id is not set", dbg)
    return
  end
  local hexid = deriveHexId(unit_id)
  if not hexid then return end

  -- ── 2b. Boost request (1.4.0): stored by script_event_boost.lua on a bell press ─
  -- Before the connection steps, which return early while the client is down, so a stale request is still dropped in an outage.
  if C.boost_group then R._handleBoostRequest(dbg) end

  -- ── 3. Ensure the MQTT client exists (with back-off after a failure) ─────
  if not _mqttClient then
    if now() < _retryAt then return end
    if not initMqttClient(hexid, dbg) then return end
  end

  -- ── 4. Process MQTT traffic and callbacks ────────────────────────────────
  -- loop() returns nil, code, message when the connection is lost; it does not raise.
  local loopOk, res, code, msg = pcall(function() return _mqttClient:loop(C.loop_timeout_ms) end)
  if not loopOk then
    dropClient("loop error: " .. tostring(res), dbg)
    return
  end
  if res == nil then
    dropClient("connection lost: " .. tostring(msg) .. " (" .. tostring(code) .. ")", dbg)
    return
  end

  -- ── 5. Watchdog: connected but silent ────────────────────────────────────
  local interval = derivePollInterval(_pumpActive)
  local quiet = now() - _lastMessageTime
  if _mqttConnected and quiet > interval * C.watchdog_polls then
    dropClient("no data for " .. quiet .. " s", dbg)
    return
  end
  if not _mqttConnected and _mqttClient and now() - _connectedAt > 60 then
    dropClient("not connected after 60 s", dbg)
    return
  end

  -- ── 6. Adaptive polling: send a read request when due ────────────────────
  if _mqttConnected and now() - _lastPublishTime >= interval then
    publishReadRequest(hexid, dbg)
  end

  -- ── 7. Write decoded status to User Parameters ───────────────────────────
  if _latestStatus == nil then return end
  local st = _latestStatus
  _latestStatus = nil   -- consume: only write each payload once
  _failCount = 0        -- a message arrived, so the connection is healthy
  setStatus("OK", dbg)

  _pumpActive = (st.pump == 1)
  -- 1.4.0: State from the pump and boost values (change-only, like every other value). 0 No data until the first message.
  setIfChanged(paramFor("state"), R.deriveState("OK", st.pump, st.boost), dbg)

  -- Thermal model (Tank Insights). Mains temperature is cold_water_c (fixed) unless use_inlet_as_mains is set.
  local coldTemp = C.cold_water_c
  if C.use_inlet_as_mains and st.inlet_temp and st.inlet_temp >= 5 and st.inlet_temp <= 30 then coldTemp = st.inlet_temp end
  st.tank_energy   = calcStoredEnergy(st.tank_temp, coldTemp, C.tank_capacity_l)
  st.tank_soc      = calcTankSOC(st.tank_temp, coldTemp, C.tank_target_c)
  st.est_cop       = calcEstimatedCOP(st.ambient_temp, st.outlet_temp, _pumpActive, st.power_w)
  st.heat_output   = calcThermalHeatOutput(st.power_w, st.est_cop, _pumpActive)
  st.reheat_time   = calcReheatTime(st.tank_temp, C.tank_target_c, st.heat_output, C.tank_capacity_l)
  st.hot_water_vol = calcHotWaterVolume(st.tank_temp, coldTemp, C.tank_capacity_l)
  st.shower_mins   = calcShowerMins(st.hot_water_vol, C.shower_flow_lpm)
  st.last_cop      = R.updateRunCOP(_run, _pumpActive, st.est_cop)     -- nil while idle: the last run's value is kept

  local fields = { "tank_temp", "ambient_temp", "outlet_temp", "inlet_temp", "power_w", "current_a", "pump", "boost",
                   "comp_speed", "comp_hours", "comp_starts", "tank_energy", "tank_soc", "est_cop", "heat_output",
                   "reheat_time", "hot_water_vol", "shower_mins", "last_cop" }
  for _, f in ipairs(fields) do setIfChanged(paramFor(f), st[f], dbg) end
  setIfChanged(paramFor("mode"), st.mode_label, dbg)          -- the label, not the raw code

  -- LastUpdated says when data last arrived, so it is written each time (at most once a poll).
  safeSetUserParam(C.cbus_network, C.last_updated_param, formatTimestamp(now()), dbg)

  if dbg then
    local summary = {}
    for _, f in ipairs(fields) do summary[f] = tostring(st[f]) end
    summary.mode = tostring(st.mode_label)
    log("RECLAIM [DBG]:\n" .. buildDebugTable(summary, "Reclaim HW Status"))
  end
end

-- 1.4.0: send a pending Boost request. script_event_boost.lua stores os.time() under boost_storage_key on a bell press of
-- boost_group. Runs here because WriteRegister needs this script's MQTT connection. A request older than boost_request_timeout_s
-- (pressed while offline) is dropped, so a press during an outage does not start a boost hours later.
local function storageGet(k) if type(storage) == "table" and storage.get then local ok, v = pcall(storage.get, k) return ok and v or nil end end
local function storageClear(k) if type(storage) == "table" and storage.set then pcall(storage.set, k, nil) end end

function R._handleBoostRequest(dbg)
  local key = C.boost_storage_key
  local at = tonumber(storageGet(key))
  if not at then return end
  local age = now() - at
  if age > C.boost_request_timeout_s then
    warnlog("Boost request dropped: " .. age .. " s old (not sent within " .. C.boost_request_timeout_s .. " s)")
    storageClear(key)
    return
  end
  if not _mqttConnected then return end             -- wait for the connection, up to the timeout
  if R.WriteRegister(BOOST_REG, 1) then
    infolog("Boost started (bell press on " .. tostring(C.boost_group) .. ")")
    storageClear(key)
  end
end

-- For tests and diagnostics.
function R._state()
  return { connected = _mqttConnected, client = _mqttClient ~= nil, fail = _failCount, retry_at = _retryAt,
           last_message = _lastMessageTime, last_publish = _lastPublishTime, status = _lastStatus,
           run = { sum = _run.sum, n = _run.n, active = _run.active } }
end

return R


-- =============================================================================
-- End of user_library_reclaim.lua
-- =============================================================================
