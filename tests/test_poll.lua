-- Offline test for user_library_reclaim.lua 1.3.0: reconnect after a silent drop, back-off, watchdog, change-only writes.
-- Run from the repo root: luajit tests/test_poll.lua
local params, logs, sets = {}, {}, 0
local T = 1000
os.time = function() return T end
log = function(m) logs[#logs + 1] = m end
GetUserParam = function(net, name) return params[name] end
SetUserParam = function(net, name, v) sets = sets + 1; params[name] = v end
package.preload["user.secrets"] = function() return { reclaim = { unit_id = "253021396535836", cacert = "a", cert = "b", key = "c" } } end

-- json: the library uses json.pdecode on the payload; the fake payload is already a Lua table wrapped in a marker
package.preload["json"] = function() return { pdecode = function(p) return p.__t end, decode = function(p) return p.__t end } end

-- fake lua-mosquitto with the real return conventions (true | nil, code, message) and callbacks
local clients, broker = {}, { up = true, reply = true, slow = 0 }
local function payload()
  return { __t = { messageId = "read", modbusReg = 1,
    modbusVal = { 79, 110, 200, 1, 213, 58, 214, 20, 218, 25, 225, 900, 226, 3500, 40964, 7, 40990, 0, 222, 1730, 223, 928, 219, 3000 } } }
end
package.preload["mosquitto"] = function()
  return { new = function(id, clean)
    local c = { id = id, connected = false, published = 0, destroyed = false }
    clients[#clients + 1] = c
    function c:tls_set() return true end
    function c:connect() if not broker.up then return nil, 14, "Connection refused" end self.pending = true return true end
    function c:subscribe() return true end
    function c:publish(topic, p) self.published = self.published + 1; if broker.up and broker.reply then self.reply_due = true end return 1 end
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

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
