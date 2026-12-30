-- =============================================================================
-- RECLAIM ENERGY HOT WATER — C-BUS LOGICMACHINE INTEGRATION
-- =============================================================================
-- Platform : Clipsal C-Bus 5500AC (LogicMachine OEM), Lua 5.1
-- Protocol : AWS IoT Core MQTT, mutual TLS, port 8883
-- Version  : 1.1.0 (2026-12-30)
-- Author   : C-Bus Smart Home
--
-- File     : user_library_reclaim.lua
-- Purpose  : Full library module. Load via LogicMachine "User library" slot.
--            Exposes global table `reclaim` with entry point reclaim.Resident_Poll()
--
-- CHANGELOG:
--   v1.1.0 (2026-12-30): Fixed modbusVal interleaved register parsing, 12-char MAC hexid derivation, and string network parameter.
--   v1.0.0 (2025-01-01): Initial release.
-- =============================================================================


-- =============================================================================
-- SECTION 1 — REQUIRE / MODULE TABLE
-- =============================================================================

local mqtt = require('mosquitto')
local sec = require('user.secrets').reclaim

local R = {}
reclaim = R   -- global registration so LogicMachine resident scripts can call reclaim.Resident_Poll()


-- =============================================================================
-- SECTION 2 — CONFIGURATION
-- =============================================================================

-- C-Bus network number used for all UserParam reads/writes (0 = local).
local CBUS_NETWORK = 0

-- AWS IoT Core endpoint (ap-southeast-2 ATS endpoint for Reclaim).
local AWS_HOSTNAME = "a254daig9zo2wn-ats.iot.ap-southeast-2.amazonaws.com"

-- MQTT port for mutual TLS.
local MQTT_PORT = 8883

-- MQTT keep-alive interval (seconds).
local MQTT_KEEPALIVE = 60

-- MQTT client ID — must be unique per 5500AC installation.
local MQTT_CLIENT_ID = "reclaim-cbus"

-- Number of characters to use from the hex-encoded unit_id to form the device hexid.
local HEXID_LENGTH = 14

-- Base Modbus register for the flat read-back array. The modbusVal response
-- array is zero-indexed; register N maps to array index (N - BASE_REG).
local BASE_REG = 1

-- Modbus register number used in the read-request payload. The device returns
-- a flat array of all registers starting from this register.
local READ_REG = 1

-- Value sent in the modbusVal field of a read request (triggers a full dump).
local READ_VAL = 1

-- UserParam name used to enable verbose debug logging (global Debug parameter 0/250/65535).
local DEBUG_PARAM = "Debug"

-- When the compressor pump is active, poll this often (seconds).
local POLL_INTERVAL_ACTIVE_S = 30

-- When the system is idle, poll this often (seconds).
local POLL_INTERVAL_IDLE_S = 60

-- Resident script sleep interval (seconds). The poll logic inside the loop
-- decides whether to actually fire a read request on each wake-up.
local RESIDENT_SLEEP_S = 5

-- MQTT loop timeout (milliseconds) passed to client:loop() each cycle.
local MQTT_LOOP_TIMEOUT_MS = 200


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

-- UserParam names to write for each decoded field.
-- nil entries are silently ignored by safeSetUserParam.
local PARAM_MAP = {
  tank_temp    = "ReclaimHW_TankTemp",
  ambient_temp = "ReclaimHW_AmbientTemp",
  outlet_temp  = "ReclaimHW_OutletTemp",
  inlet_temp   = "ReclaimHW_InletTemp",
  power_w      = "ReclaimHW_Power",
  current_a    = "ReclaimHW_Current",
  pump         = "ReclaimHW_PumpActive",
  boost        = "ReclaimHW_BoostActive",
  mode         = "ReclaimHW_Mode",
  comp_speed   = "ReclaimHW_CompSpeed",
  comp_hours   = "ReclaimHW_CompHours",
  comp_starts  = "ReclaimHW_CompStarts",
}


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


-- =============================================================================
-- SECTION 5 — LOGGING HELPERS
-- =============================================================================

-- Returns true when the global Debug UserParam (0/250/65535) is set to a truthy value.
local function isDebuggingEnabled(network, custom_debug_param, explicit_debug)
  if explicit_debug == true then return true end
  local net = network or CBUS_NETWORK or 0
  local param_name = custom_debug_param or DEBUG_PARAM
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
  local ok, val = pcall(GetUserParam, network, name)
  return ok and val or nil
end

-- Write a UserParam by name.
--   value == nil  → silent no-op (no guard needed at call sites)
--   missing param → warns once per param per session, then is silent
local function safeSetUserParam(network, name, value, dbg)
  if value == nil then return end
  local net = network or CBUS_NETWORK
  local ok, err = pcall(SetUserParam, net, name, tostring(value))
  if not ok then
    local key = tostring(net) .. ":" .. tostring(name)
    if not _missingParamWarned[key] then
      warnlog("UserParam '" .. tostring(name) .. "' does not exist on network "
              .. tostring(net) .. " – skipping write")
      _missingParamWarned[key] = true
    end
  else
    debuglog("  SET " .. tostring(name) .. " = " .. tostring(value), dbg)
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
    return POLL_INTERVAL_ACTIVE_S
  end
  return POLL_INTERVAL_IDLE_S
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

-- Initialise the MQTT client and attach callbacks.
-- Creates _mqttClient and registers ON_CONNECT / ON_MESSAGE handlers.
-- Called once from Resident_Poll on the first cycle (or after disconnect).
local function initMqttClient(hexid, dbg)
  if not sec or not sec.unit_id then
    warnlog("sec.unit_id is not defined — cannot initialise MQTT client")
    return false
  end

  debuglog("Initialising MQTT client id=" .. MQTT_CLIENT_ID, dbg)

  local client = mqtt.new(MQTT_CLIENT_ID, true)

  -- Mutual TLS — cacert, client cert, and private key from secrets.
  local tlsOk, tlsErr = pcall(function()
    client:tls_set(
      sec.cacert,
      nil,
      sec.cert,
      sec.key
    )
  end)
  if not tlsOk then
    warnlog("tls_set failed: " .. tostring(tlsErr))
    return false
  end

  -- ── ON_CONNECT callback ────────────────────────────────────────────────────
  client.ON_CONNECT = function(status)
    if status then
      _mqttConnected = true
      _connectErrorLogged = false
      infolog("Connected to AWS IoT Core (" .. AWS_HOSTNAME .. ")")
      local subTopic = subscribeTopicFor(hexid)
      local subOk, subErr = pcall(function()
        client:subscribe(subTopic, 0)
      end)
      if subOk then
        infolog("Subscribed to " .. subTopic)
        local cmdTopic = publishTopicFor(hexid)
        local readPayload = buildReadPayload()
        local pubOk, pubErr = pcall(function()
          client:publish(cmdTopic, readPayload, 1, false)
        end)
        if pubOk then
          infolog("Published initial read request → " .. cmdTopic)
        else
          warnlog("Initial read publish failed: " .. tostring(pubErr))
        end
        _lastPublishTime = now()
      else
        warnlog("Subscribe failed: " .. tostring(subErr))
      end
    else
      _mqttConnected = false
      if not _connectErrorLogged then
        warnlog("MQTT connection refused or failed (status=" .. tostring(status) .. ")")
        _connectErrorLogged = true
      end
    end
  end

  -- ── ON_MESSAGE callback ────────────────────────────────────────────────────
  client.ON_MESSAGE = function(mid, topic, payload)
    infolog("ON_MESSAGE received on " .. tostring(topic) .. " (len=" .. tostring(payload and #payload or 0) .. ")")
    local decoded, err = R.ParsePayload(payload, false)
    if decoded then
      _latestStatus = decoded
    else
      warnlog("Payload parse error: " .. tostring(err))
    end
  end

  -- ── Connect ───────────────────────────────────────────────────────────────
  local connOk, connErr = pcall(function()
    client:connect(AWS_HOSTNAME, MQTT_PORT, MQTT_KEEPALIVE)
  end)
  if not connOk then
    warnlog("client:connect failed: " .. tostring(connErr))
    return false
  end

  _mqttClient = client
  debuglog("MQTT client created and connect initiated", dbg)
  return true
end

-- Send a read-request to the device over MQTT.
-- Returns true on success, false on failure.
local function publishReadRequest(hexid, dbg)
  if not _mqttClient or not _mqttConnected then
    debuglog("publishReadRequest: client not connected, skipping", dbg)
    return false
  end
  local topic   = publishTopicFor(hexid)
  local payload = buildReadPayload()
  local ok, err = pcall(function()
    _mqttClient:publish(topic, payload, 1, false)
  end)
  if not ok then
    warnlog("publish failed: " .. tostring(err))
    return false
  end
  debuglog("Published read request → " .. topic, dbg)
  _lastPublishTime = now()
  return true
end

-- Send a write-request to the device over MQTT.
-- reg   : Modbus register address (integer)
-- value : integer value to write
-- Returns true on success.
function R.WriteRegister(reg, value)
  local unit_id = sec and sec.unit_id
  local hexid   = deriveHexId(unit_id)
  if not hexid then return false end
  if not _mqttClient or not _mqttConnected then
    warnlog("WriteRegister: MQTT client not connected")
    return false
  end
  local topic   = publishTopicFor(hexid)
  local payload = buildWritePayload(reg, value)
  local ok, err = pcall(function()
    _mqttClient:publish(topic, payload, 0, false)
  end)
  if not ok then
    warnlog("WriteRegister publish failed: " .. tostring(err))
    return false
  end
  infolog("WriteRegister reg=" .. reg .. " val=" .. value)
  return true
end


-- =============================================================================
-- SECTION 10 — PAYLOAD PARSER (register decode)
-- =============================================================================

-- Parse a JSON payload string received from the device status topic.
--
-- The device returns a JSON object with a "modbusVal" key containing a flat
-- array of register values.  The array is zero-indexed; register address N
-- maps to array index (N - BASE_REG).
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
  local jsonLib = JSON or json
  if not jsonLib then
    local ok, lib = pcall(require, "json")
    if ok and type(lib) == "table" then
      jsonLib = lib
    else
      return nil, "no JSON library available"
    end
  end

  local parsed, parseErr
  local decodeOk = pcall(function()
    parsed = jsonLib.decode(payload)
  end)
  if not decodeOk or type(parsed) ~= "table" then
    return nil, "JSON decode failed: " .. tostring(parseErr or "unknown")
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
-- The resident script should sleep for RESIDENT_SLEEP_S seconds between calls.
--
-- Responsibilities per cycle:
--   1. Cache the debug flag once.
--   2. Ensure the MQTT client exists and is looped (callbacks fired).
--   3. Decide whether to send a read request (adaptive polling).
--   4. Write any newly decoded status values to UserParams.
function R.Resident_Poll()

  -- ── 1. Cache debug flag once per cycle ───────────────────────────────────
  local ok, dbgVal = pcall(isDebuggingEnabled)
  local dbg = ok and dbgVal or false

  -- ── 2. Derive hexid from secrets ──────────────────────────────────────────
  local unit_id = sec and sec.unit_id
  if not unit_id then
    warnlog("sec.unit_id is not set — aborting poll")
    return
  end

  local hexid = deriveHexId(unit_id)
  if not hexid then return end

  -- ── 3. Ensure MQTT client is initialised ─────────────────────────────────
  if not _mqttClient then
    local initOk = initMqttClient(hexid, dbg)
    if not initOk then
      warnlog("MQTT client initialisation failed — will retry next cycle")
      return
    end
  end

  -- ── 4. Process MQTT callbacks (non-blocking) ─────────────────────────────
  local loopOk, loopErr = pcall(function()
    _mqttClient:loop(MQTT_LOOP_TIMEOUT_MS)
  end)
  if not loopOk then
    warnlog("client:loop error: " .. tostring(loopErr))
    -- Reset client so next cycle attempts a reconnect.
    _mqttClient  = nil
    _mqttConnected = false
    return
  end

  -- ── 5. Adaptive polling — decide whether to send a read request ───────────
  local interval = derivePollInterval(_pumpActive)
  local elapsed  = now() - _lastPublishTime

  if elapsed >= interval then
    debuglog("Poll due (elapsed=" .. elapsed .. "s, interval=" .. interval .. "s)", dbg)
    publishReadRequest(hexid, dbg)
  else
    debuglog("Poll skipped (elapsed=" .. elapsed .. "s, next in "
             .. (interval - elapsed) .. "s)", dbg)
  end

  -- ── 6. Write decoded status to UserParams ─────────────────────────────────
  if _latestStatus == nil then
    debuglog("No status received yet", dbg)
    return
  end

  local st = _latestStatus
  _latestStatus = nil   -- consume: only write each payload once

  -- Update pump state for next adaptive poll calculation.
  _pumpActive = (st.pump == 1)

  -- Scalar sensor values.
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.tank_temp,    st.tank_temp,    dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.ambient_temp, st.ambient_temp, dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.outlet_temp,  st.outlet_temp,  dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.inlet_temp,   st.inlet_temp,   dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.power_w,      st.power_w,      dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.current_a,    st.current_a,    dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.pump,         st.pump,         dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.boost,        st.boost,        dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.comp_speed,   st.comp_speed,   dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.comp_hours,   st.comp_hours,   dbg)
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.comp_starts,  st.comp_starts,  dbg)

  -- Mode — write the human-readable label rather than the raw code.
  safeSetUserParam(CBUS_NETWORK, PARAM_MAP.mode, st.mode_label, dbg)

  -- Timestamp.
  safeSetUserParam(CBUS_NETWORK, "ReclaimHW_LastUpdated", formatTimestamp(now()), dbg)

  -- ── 7. Debug summary table ────────────────────────────────────────────────
  if dbg then
    local summary = {
      tank_temp    = tostring(st.tank_temp)    .. " °C",
      ambient_temp = tostring(st.ambient_temp) .. " °C",
      outlet_temp  = tostring(st.outlet_temp)  .. " °C",
      inlet_temp   = tostring(st.inlet_temp)   .. " °C",
      power_w      = tostring(st.power_w)      .. " W",
      current_a    = tostring(st.current_a)    .. " A",
      pump         = st.pump == 1 and "Active" or "Idle",
      boost        = st.boost == 1 and "On"     or "Off",
      mode         = tostring(st.mode_label),
      comp_speed   = tostring(st.comp_speed)   .. " RPM",
      comp_hours   = tostring(st.comp_hours),
      comp_starts  = tostring(st.comp_starts),
    }
    log("RECLAIM [DBG]:\n" .. buildDebugTable(summary, "Reclaim HW Status"))
  end
end


-- =============================================================================
-- End of user_library_reclaim.lua
-- =============================================================================
