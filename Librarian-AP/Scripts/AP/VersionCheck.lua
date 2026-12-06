-- Compares the seed's apworld version (slot_data.version) with the mod's version.
-- Only major.minor matter: a patch difference (3.0.3 seed on a 3.0.4 mod) is fine.
local M = {}

M.mod_version = nil   -- set by main.lua at load
M.seed_version = nil
M.state = "unknown"   -- "ok" | "mismatch" | "missing" | "unknown"

local function major_minor(v)
    local a, b = tostring(v or ""):match("^%s*v?(%d+)%.(%d+)")
    if not a then return nil end
    return tonumber(a), tonumber(b)
end

-- Returns the notice text for a mismatch / missing version, or nil when all is well.
function M.evaluate(seed_version, mod_version)
    mod_version = mod_version or M.mod_version
    M.seed_version = seed_version
    local sa, sb = major_minor(seed_version)
    local ma, mb = major_minor(mod_version)
    if not ma then
        M.state = "unknown"
        return nil
    end
    if not sa then
        M.state = "missing"
        return "This seed does not say which Librarian apworld made it. If things look wrong, check that the mod and apworld versions match."
    end
    if sa == ma and sb == mb then
        M.state = "ok"
        return nil
    end
    M.state = "mismatch"
    return ("This seed was made with apworld %s, but the mod is %s. Things may not work right: use matching versions."):format(
        tostring(seed_version), tostring(mod_version))
end

-- Run on slot connect. Shows the HUD notice when needed.
function M.check(seed_version)
    local text = M.evaluate(seed_version)
    if text then
        local H = package.loaded["AP/HUD"]
        if H and H.notify then pcall(function() H.notify(text, 20.0) end) end
    end
    return M.state
end

-- Short tag for the title Text_Version line, or "".
function M.title_tag()
    if M.state == "mismatch" then
        return " | apworld " .. tostring(M.seed_version) .. "!"
    elseif M.state == "missing" then
        return " | apworld ?"
    end
    return ""
end

return M
