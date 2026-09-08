-- =============================================================================
-- RECLAIM ENERGY HOT WATER — RESIDENT POLL SCRIPT
-- =============================================================================
-- Platform : Clipsal C-Bus 5500AC (LogicMachine OEM), Lua 5.1
-- File     : script_resident_poll.lua
-- Purpose  : Thin resident wrapper.  Load this file as a LogicMachine
--            "Resident script" with Sleep = 5 seconds.
--
-- Prerequisites:
--   1. user_library_reclaim.lua loaded in the "User library" slot — this
--      makes the global `reclaim` table available.
--   2. secrets.reclaim populated in user.secrets (see README.md).
--   3. AWS certificate files uploaded to /data/ftp/ on the 5500AC.
-- =============================================================================

-- Guard: if the library has not loaded yet (e.g. boot race), skip this cycle
-- rather than raising an unhandled error.
if type(reclaim) ~= "table" or type(reclaim.Resident_Poll) ~= "function" then
  log("RECLAIM [WARN]: user_library_reclaim not loaded yet — skipping cycle")
  return
end

-- Delegate everything to the library module.
reclaim.Resident_Poll()

-- =============================================================================
-- End of script_resident_poll.lua
-- =============================================================================
