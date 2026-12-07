-- AP/Achievements.lua
-- No free Steam achievements from an AP run. The game awards every one through
-- ULibrarianGameInstanceBase:UnlockSteamAchievement(FString AchievementID): the blueprints call it for the
-- result screen (ACH_3HOURS, ACH_NO_MAGIC, ACH_FIRED) and for the book that reaches the ground (ACH_SP_STAGE),
-- and the game's own code for the row counts, first level-up and the magic sets.
--
-- A UE4SS hook cannot cancel a call, but it can rewrite the parameter from the pre-callback, so while an AP run
-- is active the id is replaced by one Steam does not know and the call does nothing. Vanilla play (the mod's
-- gameplay flag is off) keeps every achievement, unless diag_flags.ACHIEVEMENTS_ALWAYS_BLOCK is true (test copies).
local M = {}
local LOG_PREFIX = "[achievements]"
local function log(msg) print(LOG_PREFIX .. " " .. tostring(msg)) end

local FN = "/Script/Librarian.LibrarianGameInstanceBase:UnlockSteamAchievement"
local INVALID_ID = "AP_BLOCKED"     -- module-level: the string stays alive for the life of the mod
local seen = {}                     -- id -> true, so each id is logged once
M.S = { installed = false, blocked = 0, allowed = 0, rewrite_failed = 0 }

local function ap_run_active()
    local IA = package.loaded["AP/ItemApply"]
    return IA ~= nil and IA._gameplay_active == true
end
M.ap_run_active = ap_run_active

--- diag_flags.ACHIEVEMENTS_ALWAYS_BLOCK == true: block outside AP runs too. Raw true only; players never have it.
local function always_block()
    local ok, t = pcall(require, "diag_flags")
    return ok and type(t) == "table" and t.ACHIEVEMENTS_ALWAYS_BLOCK == true
end

local function read_id(p)
    local id
    pcall(function() local v = p:get(); id = type(v) == "string" and v or v:ToString() end)
    return id
end

local function pre(self, p)
    local id = read_id(p)
    local label = tostring(id)
    local in_run = ap_run_active()
    if not in_run and not always_block() then
        M.S.allowed = M.S.allowed + 1
        if not seen["a:" .. label] then
            seen["a:" .. label] = true
            log(("allowed %s (not an AP run)"):format(label))
        end
        return
    end
    local set_ok = pcall(function() p:set(INVALID_ID) end)
    local after = read_id(p)
    local rewritten = set_ok and after == INVALID_ID
    if rewritten then M.S.blocked = M.S.blocked + 1 else M.S.rewrite_failed = M.S.rewrite_failed + 1 end
    if not seen["b:" .. label] then
        seen["b:" .. label] = true
        if rewritten then
            log(("blocked %s %s"):format(label, in_run and "during an AP run" or "(always-block switch)"))
        else
            log(("could NOT block %s (set_ok=%s, id now %s)"):format(label, tostring(set_ok), tostring(after)))
        end
    end
end

function M.install()
    if M.S.installed then return true end
    local ok, err = pcall(function() RegisterHook(FN, pre) end)
    if not ok then
        log("hook not installed: " .. tostring(err))
        return false
    end
    M.S.installed = true
    log("hook installed on UnlockSteamAchievement")
    return true
end

return M
