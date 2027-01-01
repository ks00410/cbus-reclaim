-- Offline test for user_library_reclaim.lua 1.4.0: reconnect after a silent drop, back-off, watchdog, change-only writes (1.3.0);
-- State, LastCOP, the Boost bell press (script_event_boost.lua and the resident) (1.4.0).
-- Run from the repo root: luajit tests/test_poll.lua
local params, logs, sets = {}, {}, 0
local T = 1000
local _realtime = os.time
os.time = function(t) if t then return _realtime(t) end return T end
log = function(m) logs[#logs + 1] = m end
GetUserParam = function(net, name) return params[name] end
SetUserParam = function(net, name, v) sets = sets + 1; params[name] = v end
local store = {}
storage = { get = function(k) return store[k] end, set = function(k, v) store[k] = v end }
package.preload["user.secrets"] = function() return { reclaim = { unit_id = "253021396535836", cacert = "a", cert = "b", key = "c" } } end

-- json: the library uses json.pdecode on the payload; the fake payload is already a Lua table wrapped in a marker
package.preload["json"] = function() return { pdecode = function(p) return p.__t end, decode = function(p) return p.__t end } end

-- fake lua-mosquitto with the real return conventions (true | nil, code, message) and callbacks
local clients, broker = {}, { up = true, reply = true, slow = 0 }
local regs = {}          -- 1.4.0 tests: register overrides for the fake payload, e.g. regs[200] = 0 (pump off)
local function payload()
  local base = { 79, 110, 200, 1, 213, 58, 214, 20, 218, 25, 225, 900, 226, 3500, 40964, 7, 40990, 0, 222, 1730, 223, 928, 219, 3000 }
  for i = 1, #base, 2 do if regs[base[i]] ~= nil then base[i + 1] = regs[base[i]] end end
  return { __t = { messageId = "read", modbusReg = 1, modbusVal = base } }
end
package.preload["mosquitto"] = function()
  return { new = function(id, clean)
    local c = { id = id, connected = false, published = 0, destroyed = false }
    clients[#clients + 1] = c
    function c:tls_set() return true end
    function c:connect() if not broker.up then return nil, 14, "Connection refused" end self.pending = true return true end
    function c:subscribe() return true end
    function c:publish(topic, p) self.published = self.published + 1; self.last = p; self.all = (self.all or "") .. p .. "\n"; if broker.up and broker.reply then self.reply_due = true end return 1 end
    function c:disconnect() self.connected = false return true end
    function c:destroy() self.destroyed = true end
    function c:loop()
      if self.pending then
        if broker.slow > 0 then broker.slow = broker.slow - 1 else
          self.pending = false; if broker.up then self.connected = true; self.ON_CONNECT(true, 0, "connection accepted") end end
      end
      if self.connected and not broker.up then self.connected = false; self.ON_DISCONNECT(false, 7, "unexpected disconnect"); return nil, 7, "The connection was lost." end
      if self.connected and self.reply_due then self.reply_due = false; self.ON_MESSAGE(1, "t", payload()) end
      return true
    end
    return c
  end }
end

local R = dofile("user_library_reclaim.lua")
local fails = 0
local function check(cond, m) if not cond then fails = fails + 1; print("FAIL: " .. m) else print("ok:   " .. m) end end
local cfg = { status_param = "ReclaimHW_Status" }
local function tick(n, dt) for _ = 1, n do R.Resident_Poll(cfg); T = T + (dt or 5) end end

-- 0. 1.3.0 bug: a connection that takes a few loops to complete must not be dropped (the 60 s allowance counts from connect)
broker.slow = 4                         -- the broker answers on the 5th loop (about 20 s)
tick(3)
check(#clients == 1 and not clients[1].destroyed, "a slow connect is not dropped on its first loops (" .. #clients .. " clients)")

-- 1. connects, reads, writes values and status OK
tick(3)
check(#clients == 1 and clients[1].connected, "connects to the broker")
check(params.ReclaimHW_TankTemp == 55 and params.ReclaimHW_Mode == "User Timers & Temperature", "values written (tank 55 C, mode label)")
check(params.ReclaimHW_Status == "OK", "status OK")
local info = 0; for _, l in ipairs(logs) do if l:find("ON_MESSAGE", 1, true) then info = info + 1 end end
check(info == 0, "no INFO line per message")

-- 2. change-only: the same payload again writes only LastUpdated
sets = 0; T = T + 60; tick(2)
check(sets <= 2, "an unchanged payload writes at most LastUpdated (" .. sets .. " writes)")

-- 3. the 03:17 failure: the broker drops the connection; the old library kept looping silently
broker.up = false
logs = {}
tick(1)
check(params.ReclaimHW_Status:find("^ERROR: connection lost") ~= nil, "status shows the lost connection: " .. tostring(params.ReclaimHW_Status))
check(clients[1].destroyed, "the dead client is destroyed")
local warned = false; for _, l in ipairs(logs) do if l:find("connection lost", 1, true) then warned = true end end
check(warned, "the loss is logged")
tick(1)

-- 4. back-off while the broker is down: few attempts, growing delay
local before = #clients
tick(60)                                -- 5 minutes
check(#clients - before >= 2 and #clients - before <= 6, "reconnect attempts in 5 min while down: " .. (#clients - before))

-- 5. the broker comes back: reconnects and data flows again, status OK
broker.up = true
tick(80)                                -- up to the longest back-off plus a poll
check(clients[#clients].connected, "reconnected after the broker came back")
check(params.ReclaimHW_Status == "OK", "status back to OK")

-- 6. watchdog: connected but the unit stops answering
broker.reply = false
local n0 = #clients
tick(60)                                -- 5 minutes with no messages (idle poll 60 s x 3 = 180 s)
check(#clients > n0, "watchdog reconnects when no data arrives for 3 poll intervals")
check(params.ReclaimHW_Status:find("no data", 1, true) ~= nil or params.ReclaimHW_Status == "OK" or params.ReclaimHW_Status:find("^Connecting") ~= nil, "status reported the silence")
broker.reply = true

-- 7. config: rename and skip outputs
params = {}
local R2 = R
tick(20)
R.Resident_Poll({ status_param = "ReclaimHW_Status", params = { tank_temp = "HW_Tank", current_a = false } })
T = T + 61
R.Resident_Poll({ status_param = "ReclaimHW_Status", params = { tank_temp = "HW_Tank", current_a = false } })
T = T + 5
R.Resident_Poll({ status_param = "ReclaimHW_Status", params = { tank_temp = "HW_Tank", current_a = false } })
check(params.HW_Tank == 55, "params override renames an output")

-- 7b. mains: fixed 18 C by default, the inlet sensor (20 C in the payload) only when use_inlet_as_mains is set
params = {}
local cfgFixed = { status_param = "ReclaimHW_Status", rewrite_after_s = 0 }   -- rewrite every time, so the earlier cache does not hide it
R.Resident_Poll(cfgFixed); T = T + 61
R.Resident_Poll(cfgFixed); T = T + 5
R.Resident_Poll(cfgFixed)
check(params.ReclaimHW_TankSOC == R.calcTankSOC(55, 18, 60), "SOC uses 18 C mains by default (" .. tostring(params.ReclaimHW_TankSOC) .. ")")
params = {}
local cfgInlet = { status_param = "ReclaimHW_Status", use_inlet_as_mains = true, rewrite_after_s = 0 }
R.Resident_Poll(cfgInlet); T = T + 61
R.Resident_Poll(cfgInlet); T = T + 5
R.Resident_Poll(cfgInlet)
check(params.ReclaimHW_TankSOC == R.calcTankSOC(55, 20, 60), "use_inlet_as_mains uses the inlet sensor (" .. tostring(params.ReclaimHW_TankSOC) .. ")")

-- 8. thermal model sanity (defaults)
check(R.calcTankSOC(60, 15, 60) == 100 and R.calcTankSOC(15, 15, 60) == 0, "SOC 0 to 100 between cold and target")
check(math.abs(R.calcStoredEnergy(55, 15, 315) - 14.64) < 0.02, "stored energy 315 L, 15 to 55 C = 14.64 kWh (" .. R.calcStoredEnergy(55, 15, 315) .. ")")

-- =============================================================================
-- 1.4.0
-- =============================================================================
local S = R.STATE
local cfg9 = { status_param = "ReclaimHW_Status", rewrite_after_s = 0 }
local function msgs(n) for _ = 1, (n or 3) do R.Resident_Poll(cfg9); T = T + 31 end end
local function client() return clients[#clients] end

-- 9. deriveState (pure)
check(R.deriveState("OK", nil, nil) == S.NO_DATA, "state: no pump or boost value = No data")
check(R.deriveState("OK", 0, 0) == S.IDLE, "state: pump off = Idle")
check(R.deriveState("OK", 1, 0) == S.HEATING, "state: pump on = Heating")
check(R.deriveState("OK", 1, 1) == S.BOOST and R.deriveState("OK", 0, 1) == S.BOOST, "state: boost on = Boost (wins over Heating)")
check(R.deriveState("ERROR: connection lost", 1, 0) == S.ERROR, "state: an ERROR status = Error")

-- 10. State transitions through Resident_Poll
params = {}; regs = {}
msgs(3)
check(params.ReclaimHW_State == S.HEATING, "state written: Heating while the pump runs (" .. tostring(params.ReclaimHW_State) .. ")")
regs[40990] = 1; msgs(3)
check(params.ReclaimHW_State == S.BOOST, "state: Boost when register 40990 reads 1 (" .. tostring(params.ReclaimHW_State) .. ")")
regs[40990] = 0; regs[200] = 0; regs[225] = 20; msgs(3)
check(params.ReclaimHW_State == S.IDLE, "state: Idle when the pump stops (" .. tostring(params.ReclaimHW_State) .. ")")
broker.up = false
R.Resident_Poll(cfg9); T = T + 5
check(params.ReclaimHW_State == S.ERROR, "state: Error as soon as the connection is lost (" .. tostring(params.ReclaimHW_State) .. ")")
tick(40)                                  -- several retries, each with a new ERROR text
check(params.ReclaimHW_State == S.ERROR, "state stays Error during the outage")
broker.up = true
tick(80)
check(client().connected, "reconnected for the next tests")
check(params.ReclaimHW_State == S.IDLE, "state back to Idle (pump off) after the reconnect (" .. tostring(params.ReclaimHW_State) .. ")")
-- 10b. no data before the first message: the library writes nothing (the parameter keeps 0 No data)
check(R.deriveState("Connecting", nil, nil) == S.NO_DATA, "state: No data before the first message")

-- 11. LastCOP over a heating run (pure function)
local run = { sum = 0, n = 0, active = false }
check(R.updateRunCOP(run, false, 0) == nil, "lastcop: nothing while idle")
check(R.updateRunCOP(run, true, 4.0) == 4.0, "lastcop: first sample of a run")
check(R.updateRunCOP(run, true, 3.0) == 3.5, "lastcop: mean of two samples")
check(R.updateRunCOP(run, true, 0) == nil and run.n == 2, "lastcop: a 0 estimate (under 100 W) is not counted")
check(R.updateRunCOP(run, false, 0) == nil and run.active == false, "lastcop: the run ends when the pump stops")
check(R.updateRunCOP(run, true, 5.0) == 5.0 and run.n == 1, "lastcop: a new run starts fresh")

-- 12. LastCOP through Resident_Poll: held while idle, never written as 0
params = {}; regs = {}                    -- pump on, ambient 25, outlet 58, 900 W: estimate 4.63
msgs(4)
local cop25 = R.calcEstimatedCOP(25, 58, true, 900)
check(params.ReclaimHW_LastCOP == cop25, "lastcop written during a run (" .. tostring(params.ReclaimHW_LastCOP) .. ", estimate " .. cop25 .. ")")
regs[218] = 15; msgs(4)                   -- colder air: estimate 3.88, so the run mean falls between
local cop15 = R.calcEstimatedCOP(15, 58, true, 900)
check(params.ReclaimHW_LastCOP < cop25 and params.ReclaimHW_LastCOP > cop15, "lastcop is the run mean (" .. tostring(params.ReclaimHW_LastCOP) .. ")")
local held = params.ReclaimHW_LastCOP
regs[200] = 0; regs[225] = 20; msgs(4)    -- pump off
check(params.ReclaimHW_EstCOP == 0 and params.ReclaimHW_LastCOP == held, "lastcop held while idle (EstCOP 0, LastCOP " .. tostring(held) .. ")")
regs = {}; msgs(4)                        -- next run at 25 C
check(params.ReclaimHW_LastCOP == cop25, "lastcop: the next run starts its own mean (" .. tostring(params.ReclaimHW_LastCOP) .. ")")

-- 13. Boost: the event script stores a request on a bell press; the resident sends it and clears it
local group = { dst = "0/56/200", level = 0, writes = {} }
SetCBusLevel = function(net, app, g, lvl) group.level = lvl; group.writes[#group.writes + 1] = lvl end
local function press(v)
  event = { dst = group.dst, getvalue = function() return v end }
  dofile("script_event_boost.lua")
end
local cfgBoost = { status_param = "ReclaimHW_Status", rewrite_after_s = 0, boost_group = "0/56/200" }
press(255)
check(store["reclaim:boost_request"] == T, "event script: a press stores the request time")
check(group.writes[#group.writes] == 0, "event script: the group is written back to 0")
local n = #group.writes
press(0)
check(#group.writes == n and store["reclaim:boost_request"] == T, "event script: its own 0 is ignored")
local pressLog = false; for _, l in ipairs(logs) do if l:find("Boost requested", 1, true) then pressLog = true end end
check(pressLog, "event script: the press is logged")
check(not package.loaded["user.reclaim"], "event script does not load the library")
client().all = ""
R.Resident_Poll(cfgBoost); T = T + 5
check(client().all:find('"modbusReg":40990,"modbusVal":%[1%]') ~= nil, "resident sends register 40990 = 1")
check(store["reclaim:boost_request"] == nil, "resident clears the request after sending")
client().all = ""
R.Resident_Poll(cfgBoost); T = T + 5
check(not client().all:find("40990"), "the boost is sent once")
-- no boost_group in the config: the request is not read
press(255)
client().all = ""
R.Resident_Poll(cfg9); T = T + 5
check(not client().all:find("40990") and store["reclaim:boost_request"] ~= nil, "boost off when boost_group is not set")
store["reclaim:boost_request"] = nil
-- pressed while offline: it waits, then is dropped after boost_request_timeout_s
broker.up = false
R.Resident_Poll(cfgBoost); T = T + 5
press(1)
local cfgB = { status_param = "ReclaimHW_Status", boost_group = "0/56/200", boost_request_timeout_s = 30 }
R.Resident_Poll(cfgB); T = T + 5
check(store["reclaim:boost_request"] ~= nil, "boost request waits while not connected")
logs = {}
for _ = 1, 8 do R.Resident_Poll(cfgB); T = T + 5 end
check(store["reclaim:boost_request"] == nil, "boost request dropped after the timeout (not sent hours later)")
local dropped = false; for _, l in ipairs(logs) do if l:find("Boost request dropped", 1, true) then dropped = true end end
check(dropped, "the dropped request is logged")
broker.up = true
tick(80)
client().all = ""
for _ = 1, 3 do R.Resident_Poll(cfgB); T = T + 5 end
check(not client().all:find("40990"), "a dropped request is not sent after the reconnect")
-- no stop boost: the bell press only ever starts one
check(not client().all:find('"modbusVal":%[0%]'), "no stop: nothing writes 40990 = 0")

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
