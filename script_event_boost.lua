-- =============================================================================
-- RECLAIM ENERGY HOT WATER — BOOST BELL PRESS (EVENT SCRIPT)
-- =============================================================================
-- Platform : Schneider SpaceLogic C-Bus Application Controller (5500AC / 5500NAC), Lua 5.1
-- File     : script_event_boost.lua
-- Version  : 1.4.0 (2027-01-01)
-- Attach to: the C-Bus group set as boost_group in script_resident_poll.lua (e.g. lighting "0/56/200"). Set the wall panel key on
--            that group to BELL PRESS. A dashboard button can press it too (it writes ON to the same group).
--
-- What it does: on a press (value above 0) it stores the time under the storage key below, then writes the group back to 0 so the
-- next press is a change. Its own write of 0 fires this script again and is ignored.
-- It does NOT load user.reclaim or open MQTT: WriteRegister needs the resident script's connection, so the resident script sends the
-- boost (register 40990 = 1) within one cycle (about 5 s) and clears the key. A request older than boost_request_timeout_s (120 s)
-- is dropped by the resident, so a press while the heat pump is offline does not start a boost hours later.
-- =============================================================================

local STORAGE_KEY = "reclaim:boost_request"    -- must match boost_storage_key in the resident config (the library default)

local value = tonumber(event.getvalue()) or (event.getvalue() == true and 1 or 0)
if value <= 0 then return end                  -- the release, or this script's own write of 0

storage.set(STORAGE_KEY, os.time())
log("RECLAIM [INFO]: Boost requested (bell press on " .. tostring(event.dst) .. "); the resident script sends it")

-- Back to 0, so the next press is a change. event.dst is "network/application/group".
local net, app, group = tostring(event.dst):match("^(%d+)/(%d+)/(%d+)$")
if net and type(SetCBusLevel) == "function" then
  pcall(SetCBusLevel, tonumber(net), tonumber(app), tonumber(group), 0, 0)
elseif type(grp) == "table" and grp.write then
  pcall(grp.write, event.dst, 0)
end
