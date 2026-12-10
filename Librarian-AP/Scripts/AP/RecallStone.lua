-- AP/RecallStone.lua
-- The Recall Stone on the library wall is only switched on when 20 or fewer books are left to shelve, and using it
-- brings every loose book to the player. Before that, this keeps the stone switched on and changes what using it does:
-- every loose, unlocked book goes back to its own spot (the same restore Assemble's eviction uses), which frees books
-- stuck in floors and walls. With 20 or fewer books left by the game's own count (3072 - InsertedBookNum) nothing here
-- acts and the stone is the base game's.
--
-- How, from what was measured:
--  * The stone's confirm loop skips any book that has an AttachedActor or an OwningCharacter. Hooks on the confirm path
--    (the confirm event, the dialogue's ConfirmOption) run too late for that, and rewriting hook parameters does not
--    stick, so the books get AttachedActor = the stone as soon as the stone's dialogue is up, and the guard is taken off
--    again on the first frame after the dialogue is gone (confirmed or not).
--  * The stone is kept on by looking at its Actived flag each frame, not by a parameter rewrite.
--  * The loose books are sent home on a time budget per frame.
local M = {}
local LOG_PREFIX = "[recall-stone]"
local function log(msg) print(LOG_PREFIX .. " " .. tostring(msg)) end

local TOTAL_BOOKS = 3072        -- the stone's own constant
local VANILLA_AT = 20           -- the stone is the game's own with this many books or fewer left
local BUDGET_MS = 12            -- milliseconds of sends per frame
local AWAIT_FRAMES = 600        -- a dialogue is expected within this many frames of the stone being used
-- "Send every loose book back where it started? ( <reference mark>Shelved books are not moved. )"
local DIALOG_TEXT = "Send every loose book back where it started? ( \226\128\187Shelved books are not moved. )"

local STONE_BP = "/Game/Librarian/Gimmick/G01/G01_Crystal_01/BP_G01_Crystal_01.BP_G01_Crystal_01_C"
local DLG_BP = "/Game/Librarian/UI/Options/WBP_ConfirmationDialogue.WBP_ConfirmationDialogue_C"
local KML_PATH = "/Script/Engine.Default__KismetMathLibrary"
local FLY = { "CloseUp", "GoToPath", "BezierCurveMove", "ToCenterPoint", "RotateFromCenter", "ToBookCase" }

local S = { frame = 0, stone = nil, stone_try = 0, hooks = "none", hook_tries = 0, await = nil, dlg = nil,
            guarded = nil, queue = nil, guard_stone = nil, confirmed = false, drain = nil, epoch = nil,
            stats = { uses = 0, sent = 0, failed = 0, missed_guard = 0 } }
M.S = S

local function valid(o)
    local ok, v = pcall(function() return o ~= nil and o:IsValid() end)
    return ok and v == true
end

local function loc_of(o)
    local x, y, z
    pcall(function() local l = o:K2_GetActorLocation(); x, y, z = l.X, l.Y, l.Z end)
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return nil end
    return x, y, z
end

local function clock_ms()
    local k
    pcall(function() k = StaticFindObject(KML_PATH) end)
    if not (k and k:IsValid()) then return nil end
    local ok, v = pcall(function()
        local n = k:Now()
        return ((k:GetHour(n) * 60 + k:GetMinute(n)) * 60 + k:GetSecond(n)) * 1000 + k:GetMillisecond(n)
    end)
    if ok and type(v) == "number" then return v end
    return nil
end

local function elapsed(t0)
    local t1 = clock_ms()
    if not (t0 and t1) then return nil end
    local d = t1 - t0
    if d < 0 then d = d + 3600000 end
    return d
end

--- 3072 minus the game's own count of inserted books; nil when the game manager is not there.
local function books_left()
    local n
    pcall(function()
        local gm = FindFirstOf("BP_LibrarianGameMode_C")
        if not (gm and gm:IsValid()) then gm = FindFirstOf("LibrarianGameMode") end
        local mgr = gm and gm.GameManager
        if mgr and mgr:IsValid() then n = tonumber(mgr.InsertedBookNum) end
    end)
    if n == nil then return nil end
    return TOTAL_BOOKS - n
end

--- True when the send-home use applies: more than the stone's own 20 books are left.
local function send_home_mode()
    local left = books_left()
    return left ~= nil and left > VANILLA_AT
end

local function find_stone()
    local all = FindAllOf("BP_G01_Crystal_01_C")
    local first
    for i = 1, (all and #all or 0) do
        local s = all[i]
        if valid(s) then
            first = first or s
            local x, y, z = loc_of(s)
            if x and not (math.abs(x) < 1 and math.abs(y) < 1 and math.abs(z) < 1) then return s end
        end
    end
    return first
end

local function flying(b)
    for _, n in ipairs(FLY) do
        local on = false
        pcall(function() on = b[n]:IsPlaying() == true end)
        if on then return true end
    end
    return false
end

--- Full names of the books in the player's bag.
local function held_set()
    local held = {}
    pcall(function()
        local p = rawget(_G, "_librarian_tick_pawn")
        if not valid(p) then p = FindFirstOf("BP_LibrarianCharacter_C") end
        local items = p.ItemBagComponent.Items
        for i = 1, #items do
            local it = items[i]
            if valid(it) then held[it:GetFullName()] = true end
        end
    end)
    return held
end

--- A book that is really loose: placed, unlocked, solid, not held, not flying, not one a trap is holding. The caller has
--- already ruled out books that are owned or attached.
local function loose_book(b, unwarded, held)
    local x, y, z = loc_of(b)
    if not (x and not (math.abs(x) < 1 and math.abs(y) < 1 and math.abs(z) < 1)) then return false end
    local T = package.loaded["AP/Traps"]
    local loose = false
    pcall(function() loose = unwarded(b) == true and b:GetActorEnableCollision() == true end)
    if loose and held[b:GetFullName()] then loose = false end
    if loose and flying(b) then loose = false end
    if loose and T and T.bf_pins and T.util and T.util.key then
        local ok, k = pcall(T.util.key, b)
        if ok and k and T.bf_pins[k] then loose = false end
    end
    return loose
end

--- Every book the stone's confirm loop would take gets AttachedActor = the stone, so it skips them. The books that
--- are really loose (unlocked, not held, not on a shelf, drawn, still, not placed by a trap) are kept to be sent home.
local function set_guard(stone)
    local IA = package.loaded["AP/ItemApply"]
    local unwarded = IA.unwarded_checker()
    local held = held_set()
    local t0 = clock_ms()
    local guarded, queue, scanned = {}, {}, 0
    local all = FindAllOf("BP_GrabbingBook_C")
    for i = 1, (all and #all or 0) do
        local b = all[i]
        if valid(b) then
            scanned = scanned + 1
            local owned, attached = false, false
            pcall(function() owned = valid(b.OwningCharacter) end)
            pcall(function() attached = valid(b.AttachedActor) end)
            if not owned and not attached then
                pcall(function() b.AttachedActor = stone end)
                guarded[#guarded + 1] = b
                if loose_book(b, unwarded, held) then queue[#queue + 1] = b end
            end
        end
    end
    S.guarded, S.queue, S.guard_stone = guarded, queue, stone
    log(("guard set on %d of %d books, %d loose to send home (%s ms)"):format(
        #guarded, scanned, #queue, tostring(elapsed(t0))))
end

local function clear_guard()
    local list = S.guarded
    S.guarded = nil
    if not list then return end
    local left = 0
    for _, b in ipairs(list) do
        if valid(b) then
            pcall(function() b.AttachedActor = nil end)
            local still = false
            pcall(function() still = valid(b.AttachedActor) end)
            if still then left = left + 1 end
        end
    end
    if left > 0 then log(("guard: %d books still attached after the clear"):format(left)) end
end

local function notify(text)
    local H = package.loaded["AP/HUD"]
    if H and H.notify then pcall(H.notify, text, 8.0) end
end

local function register_hooks()
    S.hooks = "pending"
    S.hook_tries = S.hook_tries + 1
    ExecuteInGameThread(function()
        local ok_n, bad = 0, {}
        local function reg(label, path, cb)
            local ok, e = pcall(function() RegisterHook(path, cb) end)
            if ok then ok_n = ok_n + 1 else bad[#bad + 1] = label .. ": " .. tostring(e) end
        end
        reg("Interact", STONE_BP .. ":Interact", function()
            if S.guarded == nil then
                S.dlg = nil
                if send_home_mode() then S.await = S.frame end
            end
        end)
        -- the dialogue the stone made: re-worded on its first Tick
        reg("DialogTick", DLG_BP .. ":Tick", function(self)
            if S.await == nil then return end
            if S.frame - S.await > AWAIT_FRAMES then S.await = nil; return end
            local w
            pcall(function() w = self:get() end)
            if not valid(w) then return end
            S.await, S.dlg = nil, w
            pcall(function() w:SetDialogue(FText(DIALOG_TEXT)) end)
            if S.guarded == nil and valid(S.stone) then
                local ok, e = pcall(set_guard, S.stone)
                if not ok then log("guard failed: " .. tostring(e)) end
            end
        end)
        reg("OnConfirmed", STONE_BP .. ":OnConfirmed_Event", function()
            if S.guarded ~= nil then
                S.confirmed = true
            elseif S.dlg ~= nil then
                S.stats.missed_guard = S.stats.missed_guard + 1
                log("the stone was confirmed without the guard: it will bring books to the player")
            end
        end)
        S.hooks = (#bad == 0) and "done" or "partial"
        log(("hooks: %d registered%s"):format(ok_n, (#bad > 0) and (", failed: " .. table.concat(bad, "; ")) or ""))
    end)
end

-- estimates of each piece of a send, in ms; a piece only starts in a frame when its estimate still fits what is left of the
-- budget (the first piece of a frame always runs, so a send always moves on)
local EST0 = { find = 3, spots = 5, trace = 4, finish = 8, plain = 4 }

local function shelf_drop() return package.loaded["AP/ShelfDrop"] end

--- Whether the restore sends a book whose spawn is on a shelf to the floor in front of it (SHELF_BOOK_DROP); the split
--- search only stands in for that.
local function shelf_drop_on()
    local ok, t = pcall(require, "diag_flags")
    return not (ok and type(t) == "table" and t.SHELF_BOOK_DROP == false)
end

--- A floor search that is waiting for the next frame has changed nothing yet (its traces and the landing choice come
--- before the move). Finish its book in one piece, or drop it.
local function drop_open(D, finish)
    local cur = D.cur
    D.cur = nil
    if finish and cur and valid(cur.book) then
        local home = rawget(_G, "_librarian_restore_book_home")
        local ok, res = pcall(home, cur.book)
        if ok and res then D.sent = D.sent + 1 else D.failed = D.failed + 1 end
    end
end

local function start_drain(label)
    local queue = S.queue or {}
    S.queue = nil
    S.stats.uses = S.stats.uses + 1
    local old = S.drain
    if old then
        -- confirmed again while the last one was still going: finish its open book, carry the rest over
        drop_open(old, true)
        S.stats.sent, S.stats.failed = S.stats.sent + old.sent, S.stats.failed + old.failed
        local merged, seen = {}, {}
        for k = old.i + 1, #old.queue do
            local b = old.queue[k]
            if valid(b) then merged[#merged + 1] = b; seen[b:GetFullName()] = true end
        end
        for _, b in ipairs(queue) do
            if valid(b) and not seen[b:GetFullName()] then merged[#merged + 1] = b end
        end
        queue = merged
    end
    local SD = shelf_drop()
    local est = {}
    for k, v in pairs(EST0) do est[k] = v end
    S.drain = { queue = queue, i = 0, sent = 0, failed = 0, frames = 0, max_ms = 0, max_book_ms = 0, max_step_ms = 0, worst = {},
                slow = {}, excess_ms = 0, redirect_n = 0, max_redirect_ms = 0, max_plain_ms = 0, est = est,
                pmax = { find = 0, spots = 0, trace = 0, finish = 0, plain = 0 },
                split_off = not (SD and SD.redirect_find and shelf_drop_on()), steps = 0, waits = 0, split_errors = 0,
                retries = 0, retry_ok = 0, land = {}, t0 = clock_ms(), label = label }
    log(("confirmed: sending %d loose books home"):format(#queue))
end

--- Abandon a send (the world changed, the module stopped): the open book is finished in one piece when the world is still
--- there, else dropped.
function M.stop_drain(finish)
    local D = S.drain
    if not D then return end
    drop_open(D, finish)
    S.drain = nil
end

--- One piece of sending one book: "find" (is its home inside a case), "spots" (the floor spots in front of it), "trace" (one
--- floor trace), "finish" (the landing and the move) for a book that goes to the floor in front of a shelf, or "plain" (the
--- whole restore in one piece, retried once when it fails).
local function run_phase(D, cur, ph)
    local b = cur.book
    if ph ~= "plain" and S.dev_fail_split and S.dev_fail_split > 0 then
        S.dev_fail_split = S.dev_fail_split - 1
        error("forced split failure")
    end
    local SD = shelf_drop()
    local IA = package.loaded["AP/ItemApply"]
    if ph == "find" then
        local job = SD.redirect_find(IA, b)
        if not job then return "plain" end
        return "job", job
    elseif ph == "spots" then
        if not SD.redirect_spots(IA, cur.job) then return "noland" end
        return "ok"
    elseif ph == "trace" then
        SD.redirect_trace(cur.job, 1)
        return "ok"
    elseif ph == "finish" then
        return "done", SD.redirect_finish(IA, cur.job)
    end
    local home = rawget(_G, "_librarian_restore_book_home")
    local ok, res, hx = pcall(home, b)
    if not (ok and res) then
        D.retries = D.retries + 1
        ok, res, hx = pcall(home, b)
        if ok and res then D.retry_ok = D.retry_ok + 1 end
    end
    return "complete", ok and res, hx
end

local function drain_step()
    local D = S.drain
    local t_start = clock_ms()
    local t_prev = t_start
    D.frames = D.frames + 1
    local did, worst_step, waited = 0, 0, false
    while true do
        local cur = D.cur
        if not cur then
            if D.i >= #D.queue then break end
            D.i = D.i + 1
            local b = D.queue[D.i]
            if valid(b) then
                cur = { book = b, ms = 0, ph = D.split_off and "plain" or "find" }
                D.cur = cur
            end
        end
        if cur then
            local ph = cur.ph
            if cur.job then
                if not cur.job.spot then ph = "spots" elseif not cur.job.st.done then ph = "trace" else ph = "finish" end
            end
            -- a piece only starts when its estimate fits what is left of the budget (the first of a frame always runs)
            if did > 0 then
                local used = t_prev and t_start and ((t_prev - t_start) % 3600000) or nil
                if (used == nil and did >= 3) or (used ~= nil and used + D.est[ph] > BUDGET_MS) then
                    if cur.job then waited = true end
                    break
                end
            end
            local okp, r1, r2, r3 = pcall(run_phase, D, cur, ph)
            local now = clock_ms()
            local dt = (now and t_prev) and ((now - t_prev) % 3600000) or 0
            t_prev = now or t_prev
            cur.ms = cur.ms + dt
            D.steps = D.steps + 1
            D.est[ph] = 0.7 * D.est[ph] + 0.3 * dt
            if dt > D.pmax[ph] then D.pmax[ph] = dt end
            if dt > D.max_step_ms then D.max_step_ms = dt end
            if dt > worst_step then worst_step = dt end
            did = did + 1
            local complete, ok, res, hx, redirect = false, true, false, nil, false
            if not okp then
                -- the split went wrong: say so once, finish this book in one piece and send the rest of this use that way
                D.split_errors = D.split_errors + 1
                D.split_off = true
                cur.job, cur.ph = nil, "plain"
                if not S.split_logged then
                    S.split_logged = true
                    log("splitting a restore across frames failed (" .. tostring(r1) .. "); sending in one piece")
                end
            elseif r1 == "plain" then cur.ph = "plain"
            elseif r1 == "job" then cur.job, cur.ph = r2, "job"
            elseif r1 == "noland" then cur.job, cur.ph = nil, "plain"
            elseif r1 == "done" then
                if r2 == true then complete, ok, res, redirect = true, true, true, true
                else cur.job, cur.ph = nil, "plain" end      -- no landing found: the restore as the game path does it
            elseif r1 == "complete" then
                complete, ok, res = true, true, r2
                redirect = ph == "plain" and r2 == true and r3 == nil
            end
            if complete then
                D.cur = nil
                if ok and res then
                    D.sent = D.sent + 1
                    local lx, ly, lz = loc_of(cur.book)
                    if lx then S.landed = S.landed or {}; S.landed[cur.book:GetFullName()] = { lx, ly, lz } end
                else D.failed = D.failed + 1 end
                local whole = cur.ms
                if whole > D.max_book_ms then D.max_book_ms = whole end
                if redirect then
                    D.redirect_n = D.redirect_n + 1
                    if whole > D.max_redirect_ms then D.max_redirect_ms = whole end
                    if #D.land < 40 then
                        local x, y, z = loc_of(cur.book)
                        D.land[#D.land + 1] = { id = cur.book:GetFullName(), x = x, y = y, z = z }
                    end
                elseif whole > D.max_plain_ms then
                    D.max_plain_ms = whole
                end
                if whole >= 20 and #D.slow < 8 then D.slow[#D.slow + 1] = { ms = whole, redirect = redirect } end
            end
        end
    end
    if waited then D.waits = D.waits + 1 end
    local used = elapsed(t_start) or 0
    if used > D.max_ms then D.max_ms = used end
    -- what the frame cost beyond its single slowest piece: the scheduling, as against one slow piece
    if used - worst_step > D.excess_ms then D.excess_ms = used - worst_step end
    if #D.worst < 5 or used > D.worst[#D.worst] then
        D.worst[#D.worst + 1] = used
        table.sort(D.worst, function(a, b) return a > b end)
        while #D.worst > 5 do table.remove(D.worst) end
    end
    if D.i >= #D.queue and not D.cur then
        S.stats.sent = S.stats.sent + D.sent
        S.stats.failed = S.stats.failed + D.failed
        S.last = { sent = D.sent, failed = D.failed, frames = D.frames, max_ms = D.max_ms, max_step_ms = D.max_step_ms,
                   max_book_ms = D.max_book_ms, excess_ms = D.excess_ms, redirect_n = D.redirect_n,
                   max_redirect_ms = D.max_redirect_ms, max_plain_ms = D.max_plain_ms, slow = D.slow, worst = D.worst,
                   queued = #D.queue, pmax = D.pmax, split = { steps = D.steps, waits = D.waits, errors = D.split_errors,
                   off = D.split_off, retries = D.retries, retry_ok = D.retry_ok }, land = D.land }
        log(("sent %d books home (%d could not be sent) in %d frames, longest frame %d ms, longest piece %d ms (find %d, spots %d, trace %d, finish %d, plain %d), %d floor-in-front books, longest whole restore %d ms, %d frames that waited, %d split errors, %d retried, scheduling beyond one piece %d ms"):format(
            D.sent, D.failed, D.frames, D.max_ms, D.max_step_ms, D.pmax.find, D.pmax.spots, D.pmax.trace, D.pmax.finish, D.pmax.plain,
            D.redirect_n, D.max_redirect_ms, D.waits, D.split_errors, D.retries, D.excess_ms))
        if D.sent > 0 then notify(("%s: %d books sent back where they started."):format(D.label or "Recall Stone", D.sent)) end
        S.drain = nil
    end
end

local LANDED_NEAR = 15    -- a book this close to where a send left it has not been moved since
local AT_HOME = 50        -- a loose book this close to its own spot is already home: sending it would show nothing
local SETTLED_DROP = 50   -- how far below its landing a settled book may lie and still count as sent

--- True when the book lies more than AT_HOME from the spot its SpawnTransform records.
local function away_from_home(b)
    local x, y, z = loc_of(b)
    local hx, hy, hz
    -- a book lying where a send put it (the floor in front of its case) is home, even when its own spot is inside the case
    -- or straight below it: the settle puts a book left over the floor down after its landing is recorded (up to 50)
    local L = S.landed and S.landed[b:GetFullName()]
    if L and (x - L[1]) ^ 2 + (y - L[2]) ^ 2 <= LANDED_NEAR * LANDED_NEAR and z <= L[3] + LANDED_NEAR
            and z >= L[3] - SETTLED_DROP then return false end
    pcall(function() local t = b.SpawnTransform.Translation; hx, hy, hz = t.X, t.Y, t.Z end)
    if not (x and type(hx) == "number" and type(hy) == "number" and type(hz) == "number") then return false end
    return (x - hx) ^ 2 + (y - hy) ^ 2 + (z - hz) ^ 2 > AT_HOME * AT_HOME
end

--- Return to Origin: up to n books chosen at random from the loose ones that lie away from their own spot (never shelved,
--- locked, held or flying books) are sent home the way the stone sends them. Returns how many were chosen, or nil and a reason.
function M.send_random_loose(n, label)
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._gameplay_active and IA._apply_safe) then return nil, "world not ready" end
    local unwarded = IA.unwarded_checker()
    local held = held_set()
    local pool = {}
    local all = FindAllOf("BP_GrabbingBook_C")
    for i = 1, (all and #all or 0) do
        local b = all[i]
        if valid(b) then
            local owned, attached = false, false
            pcall(function() owned = valid(b.OwningCharacter) end)
            pcall(function() attached = valid(b.AttachedActor) end)
            if not owned and not attached and loose_book(b, unwarded, held) and away_from_home(b) then pool[#pool + 1] = b end
        end
    end
    if #pool == 0 then return nil, "no loose book away from its spot" end
    local queue = {}
    for _ = 1, math.min(n, #pool) do
        local k = math.random(#pool)
        queue[#queue + 1] = table.remove(pool, k)
    end
    S.queue = queue
    log(("%s: %d books chosen"):format(label or "send", #queue))
    start_drain(label)
    return #queue
end

--- Once a frame, from the master tick.
function M.tick()
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._gameplay_active and IA._apply_safe) then
        if S.guarded then clear_guard() end
        M.stop_drain(false)
        S.stone, S.dlg, S.await, S.queue, S.drain, S.confirmed = nil, nil, nil, nil, nil, false
        return
    end
    S.frame = S.frame + 1
    local ep = IA._world_epoch or 0
    if S.epoch ~= ep then
        if S.guarded then clear_guard() end
        M.stop_drain(false)
        S.epoch, S.stone, S.dlg, S.await, S.queue, S.drain, S.confirmed = ep, nil, nil, nil, nil, nil, false
        S.landed = nil   -- landings belong to the world that recorded them
    end

    -- the guard stays while the stone's dialogue is up; off again on the first frame after it is gone
    if S.guarded then
        local open = false
        if valid(S.dlg) then pcall(function() open = S.dlg:IsInViewport() == true end) end
        if S.confirmed or not open then
            clear_guard()
            if S.confirmed then start_drain() else S.queue = nil; log("dialogue closed without a confirm: guard released") end
            S.confirmed = false
        end
    end
    if S.drain then
        local ok, e = pcall(drain_step)
        if not ok then
            log("send stopped, error " .. tostring(e))
            M.stop_drain(true)
            S.drain = nil
        end
    elseif S.frame % 2 == 0 then
        -- once the sending is over: books stacked on a loose book that was itself sent home are put down
        local SD = shelf_drop()
        if SD and SD.settle and SD._rest and #SD._rest > 0 then pcall(SD.settle, IA, 3) end
    end

    -- find the stone (a second at a time) and keep it switched on while more than 20 books are left
    if not valid(S.stone) then
        S.stone = nil
        if S.frame % 60 == 0 then
            S.stone = find_stone()
            if S.stone and S.hooks == "none" then register_hooks() end
            if S.stone then S.dlg = nil end
        end
        return
    end
    if S.hooks == "partial" and S.hook_tries < 5 and S.frame % 300 == 0 then register_hooks() end
    if S.frame % 10 == 0 then
        local active
        pcall(function() active = S.stone.Actived end)
        if active == false and send_home_mode() then
            pcall(function() S.stone:ActiveTimeStone(true) end)
        end
    end
    if S.dlg ~= nil and not valid(S.dlg) then S.dlg = nil end
end

return M
