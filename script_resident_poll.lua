-- =============================================================================
-- RECLAIM ENERGY HOT WATER — RESIDENT POLL SCRIPT
-- =============================================================================
-- Platform : Schneider SpaceLogic C-Bus Application Controller (5500AC / 5500NAC), Lua 5.1
-- File     : script_resident_poll.lua   (resident script, sleep 5 s)
-- Needs    : the user library user.reclaim (user_library_reclaim.lua 1.4.0 or later), secrets.reclaim in user.secrets, and the
--            three certificate files on the controller (see README).
-- Version  : 1.4.0 (2027-01-01)  - all settings live here; anything left out uses the library default.
-- Boost     : optional. Set boost_group below to a C-Bus group, set the panel key on that group to BELL PRESS, and attach
--             script_event_boost.lua (event script) to the same group. Leave boost_group nil for no Boost.
-- =============================================================================

local loaded = require("user.reclaim")
local reclaim = (type(loaded) == "table" and loaded) or _G.reclaim
if type(reclaim) ~= "table" or type(reclaim.Resident_Poll) ~= "function" then
  log("RECLAIM [WARN]: user.reclaim did not load (" .. tostring(loaded) .. ") - check the library script")
  return
end

local config = {
  cbus_network    = "Ethernet",   -- network name of the User Parameters
  debug_param     = "Debug",      -- boolean User Parameter for verbose logging
  -- Tank and shower model (defaults: Reclaim / Sanden 315 L, 60 C target, 42 C shower at 8 L/min)
  tank_capacity_l = 315,
  tank_target_c   = 60.0,
  cold_water_c    = 18.0,         -- mains water temperature; the inlet sensor reads tank water, so a fixed value is used
  shower_temp_c   = 42.0,
  shower_flow_lpm = 8.0,
  -- Polling (seconds): read requests while the compressor runs / while idle
  poll_active_s   = 30,
  poll_idle_s     = 60,
  -- Boost (1.4.0): the C-Bus group a panel key (set to bell press) or dashboard button presses, e.g. "0/56/200". nil = no Boost.
  -- script_event_boost.lua on that group stores the request; this script sends it. A request older than the timeout is dropped.
  boost_group             = nil,
  boost_request_timeout_s = 120,
  -- Optional: rename or skip any output, e.g. params = { current_a = false, tank_temp = "HW_TankTemp" }
  params          = {},
}

reclaim.Resident_Poll(config)
