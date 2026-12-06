-- Librarian Archipelago Mod (UE4SS Lua)
-- Top-level wiring: AP client, save-slot redirection, title gating, BP hooks,
-- F4/F9 keybinds, post-connect pre-apply loop. World mutations live in AP/ItemApply.lua.

local MOD = "LibrarianAP"

local function log(msg)
    print(("[%s] %s\n"):format(MOD, tostring(msg)))
end
-- One log file per launch under Mods/Librarian-AP/logs/ (AP/runlog.lua), mirrored from print,
-- before anything else prints. UE4SS.log itself is rewritten by UE4SS on every start.
pcall(require, "AP/runlog")
pcall(function() require("AP/statelog") end)

-- The mod allocates faster than the default collector settings keep up with while a ward pass or
-- the rolling check runs, so the heap peaked at several times its live size. A shorter pause and a
-- faster step keep the peak close to what is in use.
pcall(function()
    local p0 = collectgarbage("setpause", 120)
    local s0 = collectgarbage("setstepmul", 400)
    log(("[gc] pause %s -> 120, step multiplier %s -> 400"):format(tostring(p0), tostring(s0)))
end)

-- ============================================================
-- Crash-hunt instrumentation (see AP/trace.lua, diag_flags.lua, CRASH_HANDOFF.md)
-- ============================================================
-- diag_flags: runtime bisection switches. Each defaults ON; unknown/missing flag -> ON.
local DIAG = (function()
    local ok, t = pcall(require, "diag_flags")
    return (ok and type(t) == "table") and t or {}
end)()
local function diag_on(flag)
    local v = DIAG[flag]
    if v == nil then return true end   -- unknown/missing flag -> current behavior
    return v and true or false
end
local function diag_flags_str()
    local order = { "CASE_WARDING", "RENDER_STATE_DIRTY", "BOOK_ACTOR_WARDING",
                    "BOOK_ACTOR_GAMETHREAD", "WARD_GROUND_TRUTH", "CASE_WARD_GAMETHREAD",
                    "NAMED_HOOKS", "BOOK_EVENT_HOOKS",
                    "BOOK_EVENT_REVEAL", "BOOK_EVENT_GRABFIX", "BOOK_OPACITY_FIX",
                    "BOOK_REFRESH_FIX", "BOOK_REFRESH_SWEEP",
                    "BOOK_ACTOR_RECONCILE", "BOOK_INVIS_SCAN" }
    local parts = {}
    for _, k in ipairs(order) do parts[#parts + 1] = k .. "=" .. tostring(diag_on(k)) end
    return table.concat(parts, ",")
end

-- trace: durable, flushed-on-every-write crash breadcrumb ledger. Stubbed to no-ops if absent.
local trace = (function()
    local ok, t = pcall(require, "AP/trace")
    if ok and type(t) == "table" and t.begin then return t end
    return { init = function() end, begin = function() end, finish = function() end,
             mark = function() end, recent = function() return {} end }
end)()
_G._librarian_trace = trace   -- reachable from hook callbacks if ever needed

-- Cached once at load: single-thread (game-thread pawn tick) mode. When on, warding runs inline on
-- the caller (the pawn tick IS the game thread) instead of via the async pump; the async LoopAsync
-- loops are gated off and their work moves to the pawn-tick master scheduler (Stage 2 single-thread fix).
local POLL_GT = diag_on("POLL_ON_GAME_THREAD")

-- Published for modules that need the single-thread decision but do not read diag_flags
-- themselves (AP/HUD.lua). Set before any require below, so it is live by the time they load.
_G._librarian_poll_gt = POLL_GT

-- Stage-2 single-thread scheduler. When POLL_GT, periodic work that used to run on the async LoopAsync
-- thread is registered here and driven by the game-thread pawn tick (the ReceiveTick master scheduler)
-- at each step's own interval, via a DeltaSeconds accumulator. When off, gt_loop just starts a normal
-- LoopAsync (legacy, unchanged). A step that returns true is latched off (mirrors LoopAsync stop).
local _gt_steps = {}          -- name -> { fn, interval, accum, stopped }
local _gt_step_order = {}
local _gt_pending_activate = nil  -- reason string set by a title-button hook; consumed on the game thread by the scheduler
local _gt_pending_f9 = false      -- F9/F4/F6 fire on the UE4SS input thread; the binds set a
local _gt_pending_f4  = false     -- boolean and the master tick runs the actual work
local _gt_pending_f6  = false     -- dev: fire the Recall Stone once (MAGIC_TEST_RECALL_STONE)
-- A global, not a local: the main chunk sits at Lua's 200-local ceiling. Same role as the three
-- above: set on the input thread, drained by the master tick.
_gt_pending_f7 = false            -- accept the loaded save as this run's (layout mismatch only)
_gt_pending_f8 = false            -- write the diagnostic report (also a global, same reason)
local _gt_last_epoch = -1         -- last world epoch the scheduler saw; a bump means the captured warding arrays are freed
-- Hitch attribution + memory triage, reported to the log so a TESTER'S session can name the
-- culprit. dt is the whole previous frame, so a spike blames every step that ran in it plus
-- whatever the game itself was doing -- the names are suspects, not verdicts. The 60s summary
-- carries the Lua heap: if the process RSS climbs while that line stays flat, the growth is not
-- in the mod's Lua (engine streaming, or native-side object caches).
local _perf = { names = {}, n = 0, worst = 0, sum = 0, cnt = 0,
                b33 = 0, b66 = 0, b100 = 0, b150 = 0,
                blame = {}, since = 0, cool = 0, kb0 = nil }

local function gt_loop(name, interval_ms, fn)
    if POLL_GT then
        if not _gt_steps[name] then _gt_step_order[#_gt_step_order + 1] = name end
        _gt_steps[name] = { fn = fn, interval = interval_ms, accum = 0, stopped = false }
    else
        LoopAsync(interval_ms, fn)
    end
end
local function gt_run_steps(dt_ms)
    for i = 1, #_gt_step_order do
        local name = _gt_step_order[i]
        local st = _gt_steps[name]
        if st and not st.stopped then
            st.accum = st.accum + dt_ms
            if st.accum >= st.interval then
                st.accum = 0
                _perf.n = _perf.n + 1
                _perf.names[_perf.n] = name
                local ok, res = pcall(st.fn)
                if ok then
                    if res == true then st.stopped = true end
                else
                    -- A silently dropped step looks exactly like one that ran clean.
                    log(("[gt-step] %s error: %s"):format(tostring(name), tostring(res)))
                end
            end
        end
    end
end

-- Deferred one-shot work, run on the game thread once `delay_ms` of tick time has elapsed.
--
-- This replaces marshalling from the async thread. Marshalling looked safe -- the body ran on the
-- game thread -- but the ExecuteInGameThread CALL still happens off-thread, and crash stacks that
-- run engine-tick -> UE4SS -> Lua with NO ProcessEvent frame between them are exactly that queue
-- executing a body. Handing the work to the master tick keeps the async thread out of it entirely.
--
-- Nothing here needs to beat the pawn tick: it starts at the first M01 load, seconds before the
-- title is interactive. Anything queued earlier just runs on the first tick.
local _gt_deferred = {}
local _gt_clock_ms = 0
local function gt_defer(delay_ms, fn)
    if not POLL_GT then
        LoopAsync(delay_ms, function() fn() return true end)
        return
    end
    if delay_ms < 1 then delay_ms = 1 end   -- 0 would be due in the same pass it was queued
    _gt_deferred[#_gt_deferred + 1] = { due = _gt_clock_ms + delay_ms, fn = fn }
end
-- Run fn on the game thread. Under POLL_GT every caller is already there, so marshalling would
-- only push the work onto UE4SS's deferred queue for no benefit.
local function gt_run_now(fn)
    if POLL_GT then return fn() end
    if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(fn) else fn() end
end

local function gt_run_deferred(dt_ms)
    _gt_clock_ms = _gt_clock_ms + dt_ms   -- advance even when idle, or a later due-time reads stale
    local RL = package.loaded["AP/runlog"]
    if RL then RL.advance(dt_ms) end
    local i = 1
    while i <= #_gt_deferred do
        local d = _gt_deferred[i]
        if _gt_clock_ms >= d.due then
            table.remove(_gt_deferred, i)
            local ok, err = pcall(d.fn)
            if not ok then log(("[gt-defer] error: %s"):format(tostring(err))) end
        else
            i = i + 1
        end
    end
end



-- ============================================================================
-- Book-event hooks: correct the game's own book events for warded and unwarded books
-- (SetActorVisible / SetBookInfo / CanBeGrab).
-- Gated BOOK_EVENT_HOOKS; registered once on the game thread (single one-shot
-- ExecuteInGameThread). Each callback re-checks its flag, so a flip = no-op.
-- ============================================================================
local BOOK_BP = "/Game/Librarian/Prop/GrabbingItem/BP_GrabbingBook.BP_GrabbingBook_C"

-- Book-restore helpers, on one table: the main chunk sits just under Lua's 200-local ceiling and
-- a table costs one slot however many hang off it. PROBE_MODE attaches dev diagnostics here too.
--
-- Declared here rather than beside the functions because the eviction path above calls into it.
-- A local declared later is not an upvalue for earlier code -- it would resolve to a nil global.
local _dev = {}
local _book_hooks_attempted = false
local _bh = { setvis = 0, setinfo = 0, canbegrab = 0, samples = 0,
              revealed = 0, rev_samples = 0, grabbed = 0, grab_samples = 0, grabfix = 0 }

local function _bh_series(book_obj)
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._book_valid_asset_idx and IA._asset_to_series) then return nil, nil end
    local aidx = IA._book_valid_asset_idx(book_obj)
    if aidx == nil then return nil, nil end
    return aidx, IA._asset_to_series[aidx]
end

--- The (asset, chapter) pair identifying a book: its pile component and its instance in it.
local function _bh_book_key(book_obj)
    if not book_obj then return nil end
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._book_valid_asset_idx) then return nil end
    local aidx = IA._book_valid_asset_idx(book_obj)
    if aidx == nil then return nil end
    local chapter
    pcall(function()
        local info = book_obj.ItemInfo
        if info and info:IsValid() then chapter = tonumber(info.Chapter) end
    end)
    if chapter == nil then return nil end
    return aidx, chapter
end

--- Is this book one the run has NOT earned? ItemApply.book_rule answers, the same rule the ward
--- flush applies, so the hooks and magic-skill guards below cannot drift from it.
---
--- Returns nil, not false, when the answer cannot be established -- no series, a book mid-spawn or
--- being carried. Callers must treat nil as "leave it alone": denying a grab on a book that simply
--- could not be read would break ordinary play, which is a worse outcome than the leak.
local function _bh_book_is_warded(book_obj)
    if not book_obj then return nil end
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA.book_shows) then return nil end
    local shows, series = IA.book_shows(book_obj)
    if not series then return nil end
    -- A book a Veil holds hidden counts as warded for the length of the Veil.
    if IA._veil_has and IA._veil_has(book_obj) then return true end
    if shows == nil then return nil end
    return not shows
end

--- Take the force field down so the player can reach the ending door.
---
--- Its own handler fades only when GameManager.OnBookCaseNumChanged hands it InsertedBookNum ==
--- 3072, so it cannot be driven honestly. It is not what keeps the player in, either: the door
--- is (see door_hold). Hiding it and dropping its collision is reversible.
--- Re-asserted rather than run once: a level load brings a fresh barrier back, and a player
--- who reloads after reaching the goal would otherwise be walled off from their own ending.
--- Each actor is checked before it is touched, so the repeat costs nothing and stays silent.
function _bh.drop_end_barrier()
    local barriers
    pcall(function() barriers = FindAllOf("BP_M01_Barrier_01_C") end)
    local n = 0
    if barriers then pcall(function() n = #barriers end) end
    local hid = 0
    for i = 1, n do
        local b = barriers[i]
        local alive = false; pcall(function() alive = b and b:IsValid() end)
        local down = false; pcall(function() down = b.bHidden end)
        if alive and not down then
            pcall(function() b.FadingEffect:PlayFromStart() end)
            pcall(function() b:SetActorHiddenInGame(true) end)
            pcall(function() b:SetActorEnableCollision(false) end)
            hid = hid + 1
        end
    end
    if hid == 0 then return end
    -- The door is deliberately left shut. Reaching the goal clears the way to it; opening it
    -- is the player's own move, and the ending follows from that.
    _bh.barrier_dropped = true
    log(("[end-door] barrier down (%d), door left for the player"):format(hid))
end

--- Refuse a warded book by setting what the game's own predicate reads, since its answer cannot
--- be overridden.
---
--- The game excludes shelved books this way: it asks CanBeGrab about every book of the series,
--- shelved ones included, and its own answer keeps them out. Across one Assemble, the only book
--- of ten it declined was the one carrying AttachedActor=BP_BookCase_C. So anchor a warded book
--- to a bookcase and the game refuses it itself -- no grab, nothing to evict.
---
--- Writes only over nil and clears only its own anchor, so a genuinely shelved book's attachment
--- is never disturbed. Note what this deliberately does NOT touch: 'Is Abs Correct' is the other
--- field that marked the shelved book, and it is the flag the mod's own book checks read -- setting it
--- would hand out checks the run has not earned.
function _bh.set_ward_attach(b, warded)
    local anchor = _bh.ward_anchor
    local ok = anchor ~= nil and _bh.rd_ok(anchor)
    if not ok then
        pcall(function() anchor = FindFirstOf("BP_BookCase_C") end)
        if not _bh.rd_ok(anchor) then return end
        _bh.ward_anchor = anchor
        pcall(function() _bh.ward_anchor_name = anchor:GetFullName() end)
    end
    local _, cur = pcall(_bh.rd_att, b)
    local has = _bh.rd_ok(cur)
    local anchored = _bh.anchored
    if not anchored then anchored = {}; _bh.anchored = anchored end
    if warded then
        if has then return end                     -- already attached to something real
        local _, key = pcall(_bh.rd_name, b)
        pcall(_bh.wr_att, b, anchor)
        if type(key) == "string" then anchored[key] = true end
        _bh.ward_attached = (_bh.ward_attached or 0) + 1
    elseif has then
        local _, key = pcall(_bh.rd_name, b)
        if type(key) ~= "string" or not anchored[key] then return end
        local _, cur_name = pcall(_bh.rd_name, cur)
        if cur_name == _bh.ward_anchor_name then
            -- Clear only an anchor the mod recorded setting. The anchor is a real bookcase, so matching on
            -- identity alone would also strip the attachment off a book the player genuinely shelves
            -- there, which is the game's own bookkeeping and not ours to erase.
            pcall(_bh.wr_att, b, nil)
            anchored[key] = nil
            _bh.ward_detached = (_bh.ward_detached or 0) + 1
        end
    end
end

-- Readers for set_ward_attach, named so each call hands pcall a function instead of building a
-- closure: it runs for every locked book on every ward pass.
do
    local function chk(o) return o ~= nil and o:IsValid() end
    function _bh.rd_ok(o)
        local ok, v = pcall(chk, o)
        return ok and v == true
    end
end
function _bh.rd_att(b) return b.AttachedActor end
function _bh.rd_name(o) return o:GetFullName() end
function _bh.wr_att(b, a) b.AttachedActor = a end

--- Keep the end door shut until the AP goal is reached.
---
--- The game lets the player leave once every book has an AttachedActor
--- (BP_LibrarianCharacter.CanBeFinish); it never checks the order. The ward anchors each locked
--- book to a bookcase, so a player who has shelved every unlocked book passes that test with the
--- library unfinished. Lift the anchor off a few locked books for the length of the door's check,
--- and the game refuses with its own message. door_release puts them back a tick later.
---
--- Runs from the door's Interact hook, which UE4SS calls before the blueprint body (a script hook
--- has one slot, and it is the pre slot), so the books are already loose when the body asks
--- CanBeFinish.
---
--- Which books, best first:
---   1. on the ward anchor and either recorded as warded by the mod or called locked by the ward rule;
---   2. attached to anything else but called locked by the ward rule (a stale anchor after a
---      reload, a Veil book).
--- No world test: a book's world never matches the door's (none of the game's 3072 books do),
--- and every book lives in the one library level anyway.
--- If some book already has nothing attached, the game refuses by itself and nothing is touched.
--- Every write is read back, so the log says whether the game really saw a loose book.
_bh.DOOR_LIFT_MAX = 8
function _bh.door_hold(door)
    if _bh.door_lifted and #_bh.door_lifted > 0 then return true, { note = "already lifted" } end
    local anchor = _bh.ward_anchor
    local aa
    pcall(function() aa = anchor and anchor:IsValid() and anchor:GetAddress() or nil end)
    local books; pcall(function() books = FindAllOf("BP_GrabbingBook_C") end)
    local n = 0; if books then pcall(function() n = #books end) end
    local st = { books = n, attached = 0, on_anchor = 0, ours = 0, picked = 0, lifted = 0, loose_after = 0 }
    local MAX = _bh.DOOR_LIFT_MAX
    local first, second = {}, {}
    for i = 1, n do
        local b = books[i]
        local cur, ca
        pcall(function()
            local c = b.AttachedActor
            if c and c:IsValid() then cur = c; ca = c:GetAddress() end
        end)
        if cur then
            st.attached = st.attached + 1
            local on_anchor = (aa ~= nil and ca == aa)
            if on_anchor then st.on_anchor = st.on_anchor + 1 end
            local key; pcall(function() key = b:GetFullName() end)
            local mine = on_anchor and key ~= nil and _bh.anchored ~= nil and _bh.anchored[key] == true
            if mine then st.ours = st.ours + 1 end
            if #first < MAX and on_anchor then
                if mine or _bh_book_is_warded(b) == true then
                    first[#first + 1] = { b = b, prev = cur, on_anchor = true }
                end
            elseif #first == 0 and #second < MAX and not on_anchor and _bh_book_is_warded(b) == true then
                second[#second + 1] = { b = b, prev = cur, on_anchor = false }
            end
        end
    end
    st.loose_before = n - st.attached
    _bh.door_stats = st
    if n > 0 and st.loose_before > 0 then
        st.note = "a book is already loose, the game refuses by itself"
        return true, st
    end
    local pick = (#first > 0) and first or second
    st.picked = #pick
    local lifted = {}
    for _, e in ipairs(pick) do
        pcall(function() e.b.AttachedActor = nil end)
        local still = true
        pcall(function() local c = e.b.AttachedActor; still = (c ~= nil and c:IsValid()) and true or false end)
        lifted[#lifted + 1] = e
        if not still then st.loose_after = st.loose_after + 1 end
    end
    st.lifted = #lifted
    if #lifted > 0 then _bh.door_lifted = lifted end
    if st.loose_after == 0 then
        st.note = (#pick == 0) and "no locked book to lift" or "the lift did not stick"
        return false, st
    end
    return true, st
end

--- Put back what door_hold lifted. A book taken off a real shelf always gets it back. One taken off
--- the anchor gets it back unless the ward rule now says it is unlocked; an unreadable book (nil)
--- keeps its old attachment too, since leaving a locked book loose is the leak this whole anchor
--- exists to stop. Run from the 1 s goal loop, after the door's own check has finished.
function _bh.door_release()
    local lifted = _bh.door_lifted
    if not lifted then return end
    _bh.door_lifted = nil
    for _, e in ipairs(lifted) do
        local ok = false; pcall(function() ok = e.b:IsValid() end)
        if ok and (not e.on_anchor or _bh_book_is_warded(e.b) ~= false) then
            local has = false; pcall(function() local c = e.b.AttachedActor; has = c and c:IsValid() end)
            if not has then
                local back = false
                pcall(function() back = e.prev and e.prev:IsValid() end)
                if back then pcall(function() e.b.AttachedActor = e.prev end)
                else _bh.set_ward_attach(e.b, true) end
            end
        end
    end
end

--- Close the leave prompt the door has just opened, the way its own Cancel does, and say why.
---
--- Loosening books is too late when the hook runs after the door's own code: the game has already
--- asked CanBeFinish and opened the prompt. So when the hook finds the prompt up before the AP
--- goal, it shuts it again inside the same call, before the frame is drawn: take the dialog off the
--- screen, run the door's CancelLeave, unpause and start the play-time counter again.
--- Returns how many dialogs it closed (0 when the hook ran first, or the game refused itself).
--- With look_only it closes nothing and only counts the dialogs on screen.
function _bh.door_shut_prompt(door, look_only)
    local dialogs; pcall(function() dialogs = FindAllOf("WBP_ConfirmationDialogue_C") end)
    local n = 0; if dialogs then pcall(function() n = #dialogs end) end
    local closed = 0
    for i = 1, n do
        local w = dialogs[i]
        local up = false
        pcall(function() up = w:IsValid() and w:IsInViewport() end)
        if up then
            if not look_only then pcall(function() w:RemoveFromParent() end) end
            closed = closed + 1
        end
    end
    if closed == 0 or look_only then return closed end
    pcall(function() door:CancelLeave() end)
    local p = rawget(_G, "_librarian_tick_pawn")
    local pok = false; pcall(function() pok = p and p:IsValid() end)
    if not pok then pcall(function() p = FindFirstOf("BP_LibrarianCharacter_C") end) end
    pcall(function() p:SetPauseGame(false) end)
    -- The door stops the game's play-time counter when it opens the prompt, and its own CancelLeave
    -- never starts it again. The skills' cooldowns and active times only run while it counts, so Insight
    -- and Assemble would stay frozen until the pause menu is used.
    local gm; pcall(function() gm = FindFirstOf("GameManager") end)
    local gok = false; pcall(function() gok = gm and gm:IsValid() end)
    if gok then pcall(function() gm:SetIsCountingTime(true) end) end
    local HUD_mod = package.loaded["AP/HUD"]
    if HUD_mod and HUD_mod.notify then
        pcall(HUD_mod.notify, "The way out stays shut until your Archipelago goal is reached")
    end
    return closed
end

local function _bh_sample(tag, book_obj, extra)
    if _bh.samples >= 15 then return end
    _bh.samples = _bh.samples + 1
    pcall(function()
        local aidx, series = _bh_series(book_obj)
        log(("[book-hook] %-15s aidx=%s series=%s%s"):format(
            tag, tostring(aidx), tostring(series), extra and (" " .. extra) or ""))
    end)
end

-- Read a named scalar param from a MID's OVERRIDDEN list (ScalarParameterValues). Must read the
-- array directly: GetScalarParameterValue returns nil here. nil = param not overridden on this MID.
local function _mid_scalar(mid, name)
    local out
    pcall(function()
        local arr = mid.ScalarParameterValues
        local n = 0; if arr then pcall(function() n = #arr end) end
        for i = 1, n do
            local e = arr[i]
            if e then
                local nm
                pcall(function() nm = e.ParameterInfo.Name:ToString() end)
                if not nm then pcall(function() nm = e.ParameterName:ToString() end) end
                if nm == name then pcall(function() out = e.ParameterValue end) break end
            end
        end
    end)
    return out
end

-- Dump all overridden scalar params as "name=value,..." for diagnostics.
local function _mid_dump(mid)
    local s = "?"
    pcall(function()
        local arr = mid.ScalarParameterValues
        local n = 0; if arr then pcall(function() n = #arr end) end
        local parts = {}
        for i = 1, math.min(n, 12) do
            local e = arr[i]
            if e then
                local nm, val = "?", "?"
                pcall(function() nm = e.ParameterInfo.Name:ToString() end)
                if nm == "?" or not nm then pcall(function() nm = e.ParameterName:ToString() end) end
                pcall(function() val = e.ParameterValue end)
                parts[#parts + 1] = tostring(nm) .. "=" .. tostring(val)
            end
        end
        s = "[" .. table.concat(parts, ",") .. "](" .. tostring(n) .. ")"
    end)
    return s
end

-- Same for VECTOR params (colors): opacity may live in a color's alpha. Logs name=(R,G,B,a=A).
local function _mid_dump_vec(mid)
    local s = "?"
    pcall(function()
        local arr = mid.VectorParameterValues
        local n = 0; if arr then pcall(function() n = #arr end) end
        local parts = {}
        for i = 1, math.min(n, 10) do
            local e = arr[i]
            if e then
                local nm = "?"
                pcall(function() nm = e.ParameterInfo.Name:ToString() end)
                if nm == "?" or not nm then pcall(function() nm = e.ParameterName:ToString() end) end
                local r, g, bl, a = "?", "?", "?", "?"
                pcall(function() local v = e.ParameterValue; r = v.R; g = v.G; bl = v.B; a = v.A end)
                parts[#parts + 1] = ("%s=(%s,%s,%s,a=%s)"):format(tostring(nm), tostring(r), tostring(g), tostring(bl), tostring(a))
            end
        end
        s = "[" .. table.concat(parts, ",") .. "](" .. tostring(n) .. ")"
    end)
    return s
end

-- Inspect a book's pile copy (the GRAB hook reads the ACTOR and can't see it), for the grab dump:
-- the component's visibility and material and the nearest instance's height. hi = AssetIdx+1.
-- Read-only, diagnostics only.
local function _inspect_pile(b)
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._book_valid_asset_idx) then return "no-IA" end
    local aidx = IA._book_valid_asset_idx(b)
    if aidx == nil then return "no-aidx" end
    local mgr = FindFirstOf("BP_HISM_Manager_C")
    if not (mgr and mgr:IsValid()) then return "no-mgr" end
    local arr; pcall(function() arr = mgr.HISMArray end)
    local hn = 0; if arr then pcall(function() hn = #arr end) end
    local hi = aidx + 1
    if hi < 1 or hi > hn then return ("hi=%d out-of-range(%d)"):format(hi, hn) end
    local h; pcall(function() h = arr[hi] end)
    if not (h and h:IsValid()) then return "no-hism@" .. tostring(hi) end
    local cvis, chid, cmat = "?", "?", "?"
    pcall(function() cvis = h.bVisible end)
    pcall(function() chid = h.bHiddenInGame end)
    pcall(function() local m = h:GetMaterial(0); if m and m:IsValid() then cmat = m:GetFullName() end end)
    -- nearest instance to the book actor's X,Y, and its Z (hugely negative => moved off-screen)
    local bx, by
    pcall(function() local loc = b:K2_GetActorLocation(); if loc then bx = loc.X; by = loc.Y end end)
    local sm; pcall(function() sm = h.PerInstanceSMData end)
    local sn = 0; if sm then pcall(function() sn = #sm end) end
    local bd2, bz
    if bx and by then
        for j = 1, sn do
            local x, y, z
            pcall(function() local wp = sm[j].Transform.WPlane; x = wp.X; y = wp.Y; z = wp.Z end)
            if x and y then
                local dx, dy = x - bx, y - by
                local d2 = dx * dx + dy * dy
                if not bd2 or d2 < bd2 then bd2 = d2; bz = z end
            end
        end
    end
    return ("hi=%d compVis=%s compHidden=%s compMat=%s instN=%d nearDist=%s nearZ=%s"):format(
        hi, tostring(cvis), tostring(chid), tostring(cmat), sn,
        bd2 and tostring(math.floor(math.sqrt(bd2))) or "?", tostring(bz))
end

-- Proactive RefreshInfo sweep: redraw every unwarded book in chunks so a corrupt one (invisible
-- but correct identity) self-heals without a grab. Can't detect broken books by value, so redraw
-- all; RefreshInfo re-derives look from BookInfo (no-op for healthy, rebuild for corrupt) and is a
-- redraw the Tick won't revert (no churn). World-epoch guarded. Gated BOOK_REFRESH_SWEEP.
local _rsw_books, _rsw_n, _rsw_cursor, _rsw_epoch, _rsw_uw = nil, 0, 1, nil, nil
local RSWEEP_BUDGET = 12
local function _refresh_sweep_step()
    if not diag_on("BOOK_REFRESH_SWEEP") then return end
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._apply_safe and IA._book_valid_asset_idx and IA._asset_to_series
            and IA._compute_unwarded_set) then return end
    if _rsw_books and (IA._world_epoch or 0) ~= (_rsw_epoch or 0) then _rsw_books = nil end
    if not _rsw_books or _rsw_cursor > _rsw_n then
        _rsw_books = FindAllOf("BP_GrabbingBook_C")
        _rsw_n = 0; if _rsw_books then pcall(function() _rsw_n = #_rsw_books end) end
        _rsw_cursor = 1
        _rsw_epoch = IA._world_epoch
        -- GAME THREAD (rides SetActorVisible): cache the snapshot ref, never compute on this thread.
        _rsw_uw = IA._unwarded_snapshot
        if _rsw_n == 0 then return end
    end
    local uw = _rsw_uw
    if not uw then return end
    local last = math.min(_rsw_cursor + RSWEEP_BUDGET - 1, _rsw_n)
    for i = _rsw_cursor, last do
        local b = _rsw_books[i]
        if b and b:IsValid() then
            local aidx = IA._book_valid_asset_idx(b)
            local series = aidx and IA._asset_to_series[aidx]
            if series and uw[series] then
                pcall(function() b:RefreshInfo() end)
                _bh.rsweep = (_bh.rsweep or 0) + 1
            end
        end
    end
    _rsw_cursor = last + 1
end

-- Shared grab-path check, called from BOTH GrabFromPlayer and CanBeGrab (routing through both
-- hedges against GrabFromPlayer not firing). Logs the book's full visibility state, then restores
-- an unwarded book that's hidden. Logging gated BOOK_EVENT_HOOKS, restore gated BOOK_EVENT_GRABFIX.
-- Game thread; the setters used aren't hooked (no re-entrancy).
local function _bh_grab_check(b, tag)
    if not b then return end
    local _, series = _bh_series(b)
    local bhidden, mesh_hidden, mat = nil, nil, "?"
    local mesh_vis, opacity, scalex, midref, scalars_dump, vectors_dump = nil, nil, nil, nil, "?", "?"
    local actorz, meshz, meshname, cpd = "?", "?", "?", "?"
    pcall(function() bhidden = b.bHidden end)
    pcall(function() local s = b:GetActorScale3D(); if s then scalex = s.X end end)
    pcall(function() local al = b:K2_GetActorLocation(); if al then actorz = al.Z end end)
    local sm; pcall(function() sm = b.SM_Book_1 end)
    if sm and sm:IsValid() then
        pcall(function() mesh_hidden = sm.bHiddenInGame end)
        pcall(function() mesh_vis = sm.bVisible end)
        pcall(function()
            local m = sm:GetMaterial(0)
            if m and m:IsValid() then mat = m:GetFullName(); midref = m end
        end)
        if midref then
            opacity = _mid_scalar(midref, "Opacity")   -- value if "Opacity" is overridden, else nil
            scalars_dump = _mid_dump(midref)            -- DEFINITIVE: every overridden scalar param
            vectors_dump = _mid_dump_vec(midref)        -- and every overridden vector/color param
        end
        -- GEOMETRY check: is the MESH shoved to deep Z (our -1,000,000 hide pattern) while the
        -- ACTOR root sits at the hand? That = grab-able-but-invisible. Plus the mesh asset
        -- (null/wrong?) and CustomPrimitiveData (per-book floats a WPO/material may read).
        pcall(function() local ml = sm:K2_GetComponentLocation(); if ml then meshz = ml.Z end end)
        pcall(function() local msh = sm.StaticMesh; if msh and msh:IsValid() then meshname = msh:GetFullName() end end)
        pcall(function()
            local arr = sm.CustomPrimitiveData and sm.CustomPrimitiveData.Data
            local nn = 0; if arr then pcall(function() nn = #arr end) end
            local parts = {}
            for k = 1, math.min(nn, 12) do local v; pcall(function() v = arr[k] end); parts[#parts + 1] = tostring(v) end
            cpd = "[" .. table.concat(parts, ",") .. "](" .. tostring(nn) .. ")"
        end)
    end
    local IA = package.loaded["AP/ItemApply"]
    local unwarded_here
    if series and IA and IA.book_shows then
        -- The shared rule, read from the published snapshots (lookups only, nothing computed on
        -- the game thread). A book it cannot judge is not restored.
        unwarded_here = IA.book_shows(b) == true
        -- Not while a Veil holds it: showing it here would end the Veil for this one book.
        if unwarded_here and IA._veil_has and IA._veil_has(b) then unwarded_here = false end
    end
    -- BROKEN = any signal that renders an unwarded book invisible/unpickable: meshZ far from
    -- actorZ (deep-Z hide), opacity<1 (stuck-transparent MID), scaleX~0, or the raw hide flags.
    local meshz_off = (type(meshz) == "number" and type(actorz) == "number") and math.abs(meshz - actorz) or 0
    local looks_broken = (bhidden == true) or (mesh_hidden == true) or (mesh_vis == false)
        or (type(opacity) == "number" and opacity < 1.0)
        or (type(scalex) == "number" and scalex < 0.01)
        or (meshz_off > 1000.0)
    -- Dump full state for the first 5 grabs (baseline) AND any broken-looking grab beyond that
    -- (bounded), so an intermittent invisible book is captured long after the baseline cap.
    local dump = (tag == "SCAN") or (_bh.grab_samples < 5) or (looks_broken and (_bh.broken_dumps or 0) < 60)
    if dump then
        if looks_broken then
            _bh.broken_dumps = (_bh.broken_dumps or 0) + 1
            log(("[book-hook] *** BROKEN-GRAB *** %s series=%s unwarded=%s bHidden=%s meshHidden=%s meshVis=%s opacity=%s scaleX=%s meshZoff=%.1f"):format(
                tostring(tag), tostring(series), tostring(unwarded_here), tostring(bhidden),
                tostring(mesh_hidden), tostring(mesh_vis), tostring(opacity), tostring(scalex), meshz_off))
        elseif tag ~= "SCAN" then
            _bh.grab_samples = _bh.grab_samples + 1
        end
        log(("[book-hook] %s series=%s unwarded=%s bHidden=%s meshHidden=%s meshVis=%s opacity=%s scaleX=%s mat=%s"):format(
            tostring(tag), tostring(series), tostring(unwarded_here), tostring(bhidden),
            tostring(mesh_hidden), tostring(mesh_vis), tostring(opacity), tostring(scalex), tostring(mat)))
        log(("[book-hook] %s-PARAMS series=%s scalars=%s"):format(tostring(tag), tostring(series), scalars_dump))
        log(("[book-hook] %s-VPARAMS series=%s vectors=%s"):format(tostring(tag), tostring(series), vectors_dump))
        log(("[book-hook] %s-PILE series=%s %s"):format(tostring(tag), tostring(series), _inspect_pile(b)))
        log(("[book-hook] %s-MESH series=%s actorZ=%s meshZ=%s cpd=%s mesh=%s"):format(
            tostring(tag), tostring(series), tostring(actorz), tostring(meshz), tostring(cpd), tostring(meshname)))
    end
    -- The deferred render-truth probe that used to sit here is gone: it held a book-actor
    -- reference across a 0.6s async delay and then read it off-thread, so it both entered the VM
    -- on the async thread and could deref an actor freed in the meantime.
    if diag_on("BOOK_EVENT_GRABFIX") and unwarded_here == true then
        local did = {}
        if bhidden == true then
            pcall(function() b:SetActorHiddenInGame(false) end)
            did[#did + 1] = "actorHidden"
        end
        if sm then
            if mesh_hidden == true then
                pcall(function() sm:SetHiddenInGame(false, false) end)
                did[#did + 1] = "meshHidden"
            end
            if mesh_vis == false then
                pcall(function() sm:SetVisibility(true, false) end)
                did[#did + 1] = "meshVisible"
            end
        end
        -- "all flags visible but invisible" = the per-book MID's "Opacity" stuck < 1. Restore via
        -- the mesh material's GetMaterial(0) MID (b.BookMatInst is nil). Gated BOOK_OPACITY_FIX.
        -- Setting a scalar on the EXISTING actor MID is safe; creating a MID on the HISM crashes.
        if diag_on("BOOK_OPACITY_FIX") and midref and type(opacity) == "number" and opacity < 1.0 then
            pcall(function() midref:SetScalarParameterValue("Opacity", 1.0) end)
            did[#did + 1] = "opacity(" .. tostring(opacity) .. ")"
        end
        pcall(function() b:SetActorEnableCollision(true) end)
        if #did > 0 then
            _bh.grabfix = _bh.grabfix + 1
            log("[book-hook] GRAB-FIX series=" .. tostring(series) .. " fixed=" .. table.concat(did, "+"))
        end
    end
    -- Some broken books have correct identity but corrupt display (out-of-range Tints + invisible)
    -- while every flag reads normal. RefreshInfo re-derives appearance from BookInfo; redraw on
    -- grab of an unwarded book. Gated BOOK_REFRESH_FIX.
    --
    -- Never while Insight is showing. RefreshInfo rebuilds the book's material instances, and the
    -- highlight is one of them -- refreshing a lit book leaves the skill's later "turn it off"
    -- writing to a material that is no longer the one on screen, so the book stays yellow until a
    -- reload rebuilds it. Grabbing a highlighted book is exactly what Assemble does during Insight.
    -- This redraw only heals a cosmetic fault, so deferring it past a skill window costs nothing.
    local insight_showing = false
    pcall(function()
        local p = FindFirstOf("BP_LibrarianCharacter_C")
        if p and p:IsValid() then
            local sidx = p:GetShowingSameTypeIdx()
            insight_showing = (type(sidx) == "number" and sidx >= 0)
        end
    end)
    if diag_on("BOOK_REFRESH_FIX") and unwarded_here == true and not insight_showing then
        local ok = pcall(function() b:RefreshInfo() end)
        _bh.refreshed = (_bh.refreshed or 0) + 1
        if (_bh.refresh_samples or 0) < 20 then
            _bh.refresh_samples = (_bh.refresh_samples or 0) + 1
            log(("[book-hook] REFRESH series=%s ok=%s"):format(tostring(series), tostring(ok)))
        end
    end
end

local function try_register_book_hooks()
    if _book_hooks_attempted then return end
    if not diag_on("BOOK_EVENT_HOOKS") then return end
    _book_hooks_attempted = true
    -- Marshalled deliberately, even under POLL_GT: the only caller is the warding_maint step, which
    -- runs inside the ReceiveTick hook, and RegisterHook would then mutate UE4SS's hook table from
    -- inside a ProcessEvent dispatch of that same table (UE4SS #1180). Marshalling FROM the game
    -- thread is heap-safe -- it takes no cross-thread reference -- and defers this out of dispatch.
    ExecuteInGameThread(function()
        local function reg(fn, cb, cb_post)
            local ok, err
            if cb_post then
                ok, err = pcall(function() RegisterHook(BOOK_BP .. ":" .. fn, cb, cb_post) end)
            else
                ok, err = pcall(function() RegisterHook(BOOK_BP .. ":" .. fn, cb) end)
            end
            log(("[book-hook] register %-16s %s"):format(
                fn, ok and (cb_post and "OK (pre+post)" or "OK") or ("FAILED: " .. tostring(err))))
        end
        reg("SetActorVisible", function(self, is_visible)
            if not diag_on("BOOK_EVENT_HOOKS") then return end
            -- The pile lever's own call (ItemApply.lever_hide / lever_show) is left exactly as made.
            local IA = package.loaded["AP/ItemApply"]
            if IA and IA._lever_busy then return end
            _bh.setvis = _bh.setvis + 1
            pcall(_refresh_sweep_step)    -- proactive: redraw unwarded books in chunks (heal corrupt ones)
            -- A locked book has no pile link (ItemApply.lever_hide), so the game's call does nothing
            -- for it. One whose link has come back is locked again on the next tick. For an unlocked
            -- one, REVEAL-complete below rides the game's own show call.
            local b, v
            pcall(function() b = self:get() end)
            pcall(function() v = is_visible:get() end)
            _bh_sample("SetActorVisible", b, "vis=" .. tostring(v))
            -- The verdict from the shared rule (ItemApply.book_rule). It reads the published
            -- snapshots only: this fires per book on every distance swap.
            local show_book, series = nil, nil
            if v == true and b and IA and IA.book_shows then
                show_book, series = IA.book_shows(b)
                -- Not while a Veil holds it: the Veil hides unlocked books for a while.
                if show_book == true and IA._veil_has and IA._veil_has(b) then show_book = false end
            end
            -- The game is showing a locked book, which it can only do through a pile link that has
            -- come back by some route other than the pile rebuild. Not during a reconnect, when the
            -- empty snapshots read every book as locked.
            if series and show_book ~= true and IA.lever_note_shown and not IA._reconnect_settle_active
                    and IA.lever_on and IA.lever_on() then
                local linked = false
                pcall(function() local c = b.HISMController; linked = c ~= nil and c:IsValid() end)
                if linked then IA.lever_note_shown(b) end
            end
            -- REVEAL-complete: when the game SHOWS an UNWARDED book it doesn't always restore the
            -- MESH -- a stuck SM_Book_1 bHiddenInGame/bVisible leaves it "shown" yet invisible.
            -- Clear the mesh hide flags + ensure collision. Rides the show call, so Tick keeps it.
            if diag_on("BOOK_EVENT_REVEAL") and show_book == true then
                local sm; pcall(function() sm = b.SM_Book_1 end)
                if sm and sm:IsValid() then
                    local mh, vis, op, mid
                    pcall(function() mh = sm.bHiddenInGame end)
                    pcall(function() vis = sm.bVisible end)
                    pcall(function() mid = sm:GetMaterial(0) end)
                    if mid and mid:IsValid() then op = _mid_scalar(mid, "Opacity") end
                    -- op < 1 = stuck-transparent book; restore Opacity here too so just
                    -- LOOKING at it repairs it. Gated BOOK_OPACITY_FIX.
                    local op_bad = diag_on("BOOK_OPACITY_FIX") and type(op) == "number" and op < 1.0
                    -- Collision first, and unconditionally. It used to be restored only
                    -- inside the mesh-repair branch below, so a book whose mesh flags were
                    -- already fine came back visible and still not pickable -- reported as
                    -- "unhid but not interactable, Assemble fixes it", Assemble being the
                    -- grab path that restores collision by another route. Showing an
                    -- unwarded book and leaving it un-grabbable is never right, and the
                    -- call is idempotent.
                    pcall(function() b:SetActorEnableCollision(true) end)
                    if mh == true or vis == false or op_bad then
                        if mh == true then pcall(function() sm:SetHiddenInGame(false, false) end) end
                        if vis == false then pcall(function() sm:SetVisibility(true, false) end) end
                        if op_bad then pcall(function() mid:SetScalarParameterValue("Opacity", 1.0) end) end
                        _bh.revealed = _bh.revealed + 1
                        if _bh.rev_samples < 15 then
                            _bh.rev_samples = _bh.rev_samples + 1
                            log(("[book-hook] REVEAL-complete series=%s mh=%s vis=%s op=%s"):format(
                                tostring(series), tostring(mh), tostring(vis), tostring(op)))
                        end
                    end
                end
            end
        end)
        reg("SetBookInfo", function(self)
            if not diag_on("BOOK_EVENT_HOOKS") then return end
            _bh.setinfo = _bh.setinfo + 1
            local b; pcall(function() b = self:get() end)
            _bh_sample("SetBookInfo", b)
        end)
        -- CanBeGrab is the game's own "may this be taken" predicate. Answering it is how a warded
        -- book is refused without moving or touching the actor -- which matters twice over: the
        -- save-identity fingerprint reads book actor positions, and collision-off only stops the
        -- paths that trace, not a skill that walks a type registry.
        -- CanBeGrab cannot be answered, only pre-empted. UE4SS registers it as a script hook,
        -- which has a single callback slot, so a post-hook that would write the return value is
        -- registered OK and never called -- the denial that used to live here never ran once.
        -- What works instead is setting the state the skill reads BEFORE it asks: Assemble skips
        -- any book whose AttachedActor is set, which is how it leaves shelved books alone.
        --
        -- The anchor is applied with the rest of the warding, so this is only a top-up for a book
        -- the flush has not reached. It cannot help the cast in progress: the skill tests the
        -- attachment before calling this, so a write here lands a cast late.
        reg("CanBeGrab", function(self)
            if not diag_on("BOOK_EVENT_HOOKS") then return end
            _bh.canbegrab = _bh.canbegrab + 1
            local b; pcall(function() b = self:get() end)
            _bh_grab_check(b, "CANGRAB")
            if diag_on("MAGIC_WARD_CANBEGRAB") then
                local w = _bh_book_is_warded(b)
                if w ~= nil then _bh.set_ward_attach(b, w) end
            end
        end)
        -- GRAB-path observe + fix for "pickable book invisible" (which SetActorVisible/REVEAL
        -- never sees). _bh_grab_check runs from BOTH CanBeGrab (above) and GrabFromPlayer.
        reg("GrabFromPlayer", function(self)
            if not diag_on("BOOK_EVENT_HOOKS") then return end
            _bh.grabbed = _bh.grabbed + 1
            local b; pcall(function() b = self:get() end)
            _bh_grab_check(b, "GRAB")
        end)
        log("[book-hook] hooks registered (reveal/grabfix active per flags)")
    end)
end

-- ============================================================
-- Magic-skill guards: keep the mass-book skills off warded books
-- ============================================================
-- Set by the bag-intake hook when a warded book arrives. Only a hint for the watcher below -- the
-- watcher does not depend on it, because the whole difficulty here is that the interesting routes
-- may not dispatch through anything hookable.
local _magic_bag_dirty = false

-- Books dropped out of the bag that are on their way home. Held only until the game's own return
-- has had time to run, then re-warded. Actor references are kept across frames here, which is only
-- safe because every one of these runs on the game thread and each is re-validated at use.
local _magic_reward_q = {}
-- Wait for the book to STOP MOVING rather than for a fixed delay. Cancel only interrupts the grab;
-- the game returns the book to its shelf position afterwards, on its own schedule, and a fixed
-- timer expired before that happened -- re-warding mid-flight and, worse, re-opening the save gate
-- while the book still had a journey left to make.
local MAGIC_STILL_TICKS  = 3      -- consecutive ~stationary samples before it counts as at rest
local MAGIC_OBSERVE_MAX  = 90     -- keep watching this long; the game's return is late and silent
local MAGIC_STILL_DIST2  = 25.0   -- squared units; below this counts as not moving

local function _magic_pos(book)
    local x, y, z
    pcall(function()
        local l = book:K2_GetActorLocation()
        x, y, z = l.X, l.Y, l.Z
    end)
    return x, y, z
end

local function _magic_queue_reward(book, sent_home)
    local x, y, z = _magic_pos(book)
    -- Where we asked it to end up, so the log can report whether it obeyed. A book that reports
    -- "sent home" but comes to rest somewhere else is the failure mode that matters here.
    --
    -- Measured against the actor's own SpawnTransform, not the pile instance's stored transform.
    -- The old target was the pile record, which is a different point: it reported every returned
    -- book as ~1000 units adrift while the books were in fact sitting where they belonged. An
    -- off_home number that cannot be trusted is worse than none.
    local hx, hy, hz
    pcall(function()
        local v = book.SpawnTransform and book.SpawnTransform.Translation
        if v then hx, hy, hz = v.X, v.Y, v.Z end
    end)
    _magic_reward_q[#_magic_reward_q + 1] = {
        book = book, sent_home = sent_home,
        x0 = x, y0 = y, z0 = z,           -- where it was dropped, for the moved= report
        hx = hx, hy = hy, hz = hz,        -- where it should end up
        lx = x, ly = y, lz = z,           -- last sample
        still = 0, age = 0,
    }
end

--- Re-ward the books whose return has had time to complete, and report how far each actually moved.
--- The distance is the diagnostic that matters: a book that has not moved never went home, and its
--- position will not be where a reload puts it -- which is the failure that refused a run its own
--- save. Near-zero movement here means the return call is the wrong one.
--- Watch an evicted book for as long as the game might still move it.
---
--- Coming to rest once is not the end of the story: the game returns books to their shelves on a
--- delay of its own, well after they have stopped rolling, so a watcher that stopped at the first
--- stillness declared victory while the real journey was still to come. Each book therefore stays
--- under observation for the full window, is re-warded whenever it is at rest, and any later
--- movement re-arms both the re-ward and the save gate.
local function gt_drain_magic_reward()
    if #_magic_reward_q == 0 then return end
    local IA = package.loaded["AP/ItemApply"]
    local keep = {}
    for _, e in ipairs(_magic_reward_q) do
        local b = e.book
        local alive = false
        pcall(function() alive = b and b:IsValid() end)
        if alive then
            e.age = e.age + 1

            -- The game sets this while it is carrying the book somewhere; trust it over position.
            local teleporting = false
            pcall(function() teleporting = b.Teleporting and true or false end)

            local x, y, z = _magic_pos(b)
            local moved_now = false
            if x and e.lx then
                local dx, dy, dz = x - e.lx, y - e.ly, z - e.lz
                moved_now = (dx*dx + dy*dy + dz*dz) >= MAGIC_STILL_DIST2
            end
            e.lx, e.ly, e.lz = x, y, z

            if moved_now or teleporting then
                e.still = 0
                if e.warded then
                    -- It moved after we had already put it away: the return we were waiting for.
                    e.warded = false
                    log("[magic] evicted book moved again -- still not home, holding slot writes")
                end
            else
                e.still = e.still + 1
            end

            if e.still >= MAGIC_STILL_TICKS and not e.warded then
                e.warded = true
                local moved = "?"
                if x and e.x0 then
                    local dx, dy, dz = x - e.x0, y - e.y0, z - e.z0
                    moved = ("%.0f"):format(math.sqrt(dx*dx + dy*dy + dz*dz))
                end
                if IA and IA.lever_on and IA.lever_on() then
                    -- The ward's lock, which also clears a pile link the drop gave back.
                    pcall(IA.lever_hide, b)
                else
                    pcall(function()
                        if not IA or IA._book_hide_mode then b:SetActorHiddenInGame(true) end
                        b:SetActorEnableCollision(false)
                    end)
                end
                -- The number that decides whether this approach works: how far the book came to
                -- rest from where we told it to go. Near zero means the teleport home landed and
                -- the recorded layout will still describe this world after a reload.
                local off = "?"
                if x and e.hx then
                    local dx, dy, dz = x - e.hx, y - e.hy, z - e.hz
                    off = ("%.0f"):format(math.sqrt(dx*dx + dy*dy + dz*dz))
                end
                log(("[magic] re-warded at rest (moved=%s after %ds, sent_home=%s, off_home=%s)")
                    :format(moved, e.age, tostring(e.sent_home), off))
            end

            if e.age < MAGIC_OBSERVE_MAX then
                keep[#keep + 1] = e
            elseif not e.warded then
                log("[magic] observation window closed while book was STILL MOVING -- position suspect")
            end
        end
    end
    _magic_reward_q = keep
end

--- Hand back any book in the bag the run has not earned.
---
--- Eviction rather than refusal because the skill that puts them there dispatches through nothing
--- we can intercept -- its own functions register cleanly and never fire, so the bag is the first
--- point the book is observable at all. Runs from the tick, never from inside the intake call: the
--- game is mid-way through adding the item at that moment, and taking it back underneath itself is
--- how re-entrancy bugs start.
---
--- Re-wards the actor after dropping. The game returns a dropped book to its rest position and
--- restores its visibility on the way, so without this the book ends up parked in the open.
local function _magic_evict_bag()
    if not diag_on("MAGIC_WARD_BAG_EVICT") then return end
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._per_book_unlocks) then return end
    pcall(function()
        local pawn = FindFirstOf("BP_LibrarianCharacter_C")
        if not (pawn and pawn:IsValid()) then return end
        local bag; pcall(function() bag = pawn.ItemBagComponent end)
        if not (bag and bag:IsValid()) then return end
        -- Re-read the bag between every drop. DropGameItem re-packs the array, so references
        -- collected up front go stale after the first removal -- which is what made this evict one
        -- book per pass, i.e. one per second, instead of clearing in one go.
        local guard = 0
        while guard < 32 do
            guard = guard + 1
            local it
            pcall(function()
                local items = bag.Items
                if not items then return end
                local n = 0; pcall(function() n = #items end)
                for i = 1, math.min(n, 32) do
                    local cand = items[i]
                    if cand and cand:IsValid() and _bh_book_is_warded(cand) == true then
                        it = cand
                        return
                    end
                end
            end)
            if not it then break end
            local dropped = pcall(function() bag:DropGameItem(it) end)
            -- Do NOT re-ward here. A warded book has collision off, so dropping one and immediately
            -- re-warding leaves it hanging in the air exactly where the player stood -- which is how
            -- the run's recorded book layout stopped matching its own save. Give it collision back,
            -- ask the game to put it away, and re-ward only once it has arrived.
            pcall(function() it:SetActorEnableCollision(true) end)
            pcall(function() it:Cancel() end)

            -- Put it back directly instead of letting it fall. The previous version aimed
            -- TeleportEffect at the pile instance's stored transform and then waited; its own
            -- telemetry showed 8 of 9 books coming to rest ~1000 units off. What actually returned
            -- them was the game's out-of-bounds rescue -- the dropped book fell through the floor,
            -- left the world, and was caught seconds later, banner and all. That round trip is the
            -- window in which the layout the save fingerprint reads is in motion.
            --
            -- SpawnTransform is the book's own record of where it belongs, and the write holds once
            -- simulation is off, so there is nothing to fall and nothing to wait for.
            local home = false
            if _dev.restore_book_home then
                home = _dev.restore_book_home(it) and true or false
            end
            _magic_queue_reward(it, home)
            _bh.bag_evicted = (_bh.bag_evicted or 0) + 1
            -- Remember what we evicted so the anchor can be re-applied to it between casts.
            -- Dropping clears AttachedActor, which is why every cast so far has anchored these
            -- books from inside the query pass -- too late, if the skill tests attachment first.
            _bh.evicted = _bh.evicted or {}
            if #_bh.evicted < 32 then _bh.evicted[#_bh.evicted + 1] = it end
            if (_bh.evict_samples or 0) < 8 then
                _bh.evict_samples = (_bh.evict_samples or 0) + 1
                local _, series = _bh_series(it)
                log(("[magic] BAG EVICT series=%s dropped=%s"):format(
                    tostring(series), tostring(dropped)))
            end
        end
    end)
end

-- Trace budget. These fire from inside a skill's own dispatch, so an unbounded log would both spam
-- the file and perturb the thing it is measuring.
local _magic_trace_n = 0
local function _magic_trace(what, detail)
    if _magic_trace_n >= 10 then return end
    _magic_trace_n = _magic_trace_n + 1
    log(("[magic] %s%s"):format(tostring(what), detail and (" -- " .. tostring(detail)) or ""))
end

--- Report what is in the player's bag and whether any of it is warded. The whole question about
--- Assemble is whether a book the run has not earned can end up here: from the bag it can be
--- shelved, and shelving is what fires row-completion checks.
local function _magic_bag_report(when)
    if _magic_trace_n >= 10 then return end
    local total, warded, example = 0, 0, nil
    pcall(function()
        local pawn = FindFirstOf("BP_LibrarianCharacter_C")
        if not (pawn and pawn:IsValid()) then return end
        local bag
        pcall(function() bag = pawn.ItemBagComponent end)
        if not (bag and bag:IsValid()) then return end
        local items
        pcall(function() items = bag.Items end)
        if not items then return end
        local n = 0
        pcall(function() n = #items end)
        for i = 1, math.min(n, 32) do
            local it = items[i]
            if it and it:IsValid() then
                total = total + 1
                if _bh_book_is_warded(it) == true then
                    warded = warded + 1
                    if not example then
                        local _, s = _bh_series(it)
                        example = s
                    end
                end
            end
        end
    end)
    _magic_trace(("bag %s"):format(tostring(when)),
        ("items=%d warded=%d%s"):format(total, warded,
            example and (" e.g. " .. tostring(example)) or ""))
end

-- Two skills reach books by a route the ward does not cover. Assemble collects by book type rather
-- than by what the player can touch, so collision-off does not stop it; Insight lights every book
-- of a series, locked ones included.
--
-- The guards ride the game's own calls and correct their arguments -- nothing here moves an
-- actor. That is deliberate: the save-identity fingerprint reads book actor positions to decide
-- whether a save belongs to the run, so a mod that relocates actors turns that signal into a
-- record of itself.
--
-- Registered separately from the book hooks because these live on the character and the HISM
-- manager, not on the book, and each class only becomes resident once its actor exists.
local _magic_hooks_attempted = false
local HISM_MGR_BP  = "/Game/Librarian/Prop/BP_HISM_Manager.BP_HISM_Manager_C"
local CHAR_NATIVE  = "/Script/Librarian.LibrarianCharacter"
local BAG_NATIVE   = "/Script/Librarian.ItemBagComponent"

local function try_register_magic_hooks()
    if _magic_hooks_attempted then return end
    if not diag_on("BOOK_EVENT_HOOKS") then return end
    -- Both classes must be resident: registering against one that is not is not a harmless no-op.
    local mgr, char
    pcall(function() mgr = FindFirstOf("BP_HISM_Manager_C") end)
    pcall(function() char = FindFirstOf("BP_LibrarianCharacter_C") end)
    if not (mgr and mgr:IsValid() and char and char:IsValid()) then return end
    _magic_hooks_attempted = true

    -- Marshalled for the same reason the book hooks are: the caller runs inside ReceiveTick, and
    -- RegisterHook would mutate UE4SS's hook table from inside a dispatch of that same table.
    ExecuteInGameThread(function()
        local function mreg(path, label, pre, post)
            local ok, err
            if post then ok, err = pcall(function() RegisterHook(path, pre, post) end)
            else         ok, err = pcall(function() RegisterHook(path, pre) end) end
            log(("[magic-hook] register %-22s %s"):format(
                label, ok and "OK" or ("FAILED: " .. tostring(err))))
            return ok
        end

        -- The game rebuilding every book pile (once per world entry). It sets every book's pile link
        -- again, which undoes the pile lever's locks, so ItemApply checks the whole library again
        -- one tick later (lever_tick). Only counted here: the rebuild runs inside this call.
        mreg(HISM_MGR_BP .. ":CreateHISMArray", "CreateHISMArray", function()
            local IA = package.loaded["AP/ItemApply"]
            if IA then IA._lever_rebuilt = (IA._lever_rebuilt or 0) + 1 end
        end)

        -- Insight's per-book highlight. The skill lights the book ACTOR, which is the layer the
        -- player sees; a locked book's cleared pile link does not stop that call. Answering the
        -- toggle with "off" refuses the effect at source (a bool argument does write back). It is
        -- what keeps a locked book unlit in the stacks look too, where its actor stays drawn.
        mreg(BOOK_BP .. ":ToggleSameTypeEffect", "ToggleSameTypeEffect", function(self, is_on)
            if not diag_on("BOOK_EVENT_HOOKS") then return end
            local v; pcall(function() v = is_on:get() end)
            if v ~= true then return end                     -- turning it off is always fine
            local b; pcall(function() b = self:get() end)
            if _bh_book_is_warded(b) ~= true then return end
            if not diag_on("MAGIC_WARD_SAMETYPE_FX") then return end
            local set_ok = pcall(function() is_on:set(false) end)
            _bh.fx_denied = (_bh.fx_denied or 0) + 1
            if diag_on("MAGIC_LEAK_TRACE") and (_bh.fx_samples or 0) < 5 then
                _bh.fx_samples = (_bh.fx_samples or 0) + 1
                local _, series = _bh_series(b)
                _magic_trace("ToggleSameTypeEffect DENY",
                    ("series=%s set_ok=%s"):format(tostring(series), tostring(set_ok)))
            end
        end)

        -- The bag's own intake. Whatever moves a book -- a skill, a manual grab, anything -- it
        -- has to arrive here, so this catches the leak without knowing which route carried it.
        -- That matters because the skill's own functions register fine and never dispatch.
        mreg(BAG_NATIVE .. ":PickUpGameItem", "PickUpGameItem", function(self, item)
            if not diag_on("BOOK_EVENT_HOOKS") then return end
            local b; pcall(function() b = item:get() end)
            local warded = _bh_book_is_warded(b)
            if diag_on("MAGIC_LEAK_TRACE") then
                local aidx = _bh_series(b)
                local chap; pcall(function()
                    local i = b.ItemInfo
                    if i and i:IsValid() then chap = i.Chapter end
                end)
                -- Chapter, not just the series: the skill queries ten books and the bag takes
                -- nine, so the only thing worth logging is which one it leaves behind.
                _magic_trace("PickUpGameItem", ("warded=%s aidx=%s chap=%s")
                    :format(tostring(warded), tostring(aidx), tostring(chap)))
            end
            if warded == true then _magic_bag_dirty = true end
        end)

        -- The game's own ending. Which call the player takes to commit, and which marks the
        -- cutscene starting, is where a goal send belongs -- the threshold fires long before
        -- the player has actually finished anything.
        -- ConfirmLeave is the commit: the player has chosen to finish and the cutscene is
        -- starting. That is the moment the run is really over, so the goal hangs off it.
        -- The door refuses until every book has an AttachedActor (CanBeFinish), and otherwise
        -- offers to leave even with rows unfinished. The mod's ward anchors pass that test for locked
        -- books, so before the AP goal door_hold makes it fail again.
        --
        -- ConfirmLeave, though, starts the ending whatever the game thinks. So the player's
        -- interaction still drives it: they walk to the door and use it, and once the AP goal
        -- is reached we answer for the prompt they would otherwise be refused.
        mreg("/Game/Librarian/Environment/M01_Library/Meshes/BP_M01_Door_01.BP_M01_Door_01_C" .. ":Interact", "Door.InteractGoal", function(self)
            local d; pcall(function() d = self:get() end)
            local ok = false; pcall(function() ok = d and d:IsValid() end)
            if not ok then return end
            -- Only a world entered as an AP run: gameplay is activated only while connected, and stays
            -- active through a disconnect until the player leaves the world. Vanilla play keeps the
            -- game's own door, ending and achievements.
            local IAd = package.loaded["AP/ItemApply"]
            if not (IAd and IAd._gameplay_active) then return end
            if not _bh.goal_reached then
                -- The prompt already up means this hook ran after the door's own code: close it.
                -- Otherwise the hook ran first (or the game refused by itself), and loosening a few
                -- locked books makes the game's own check refuse.
                local closed = _bh.door_shut_prompt(d)
                if closed > 0 then
                    log(("[end-door] door used before the AP goal; the game had opened the leave prompt (the hook runs after the door's code), closed it (%d) and kept the door shut"):format(closed))
                    return
                end
                local held, st = _bh.door_hold(d)
                local d_ = type(st) == "table" and st or {}
                log(("[end-door] door used before the AP goal; %s (books=%s attached=%s on_anchor=%s ours=%s picked=%s lifted=%s loose_before=%s loose_after=%s%s)"):format(
                    held and "no leave prompt; locked books loosened for the game's check"
                    or "FAILED to loosen a book, the game decides",
                    tostring(d_.books), tostring(d_.attached), tostring(d_.on_anchor), tostring(d_.ours),
                    tostring(d_.picked), tostring(d_.lifted), tostring(d_.loose_before), tostring(d_.loose_after),
                    d_.note and ("; " .. d_.note) or ""))
                return
            end
            -- The game's own leave prompt is already up (the hook ran after the door's code and
            -- every book is on a shelf): leave the choice to the player. Confirming runs
            -- ConfirmLeave, whose hook below sends the goal; starting the ending from here would
            -- run it under a paused game with the dialog still on screen.
            if _bh.door_shut_prompt(d, true) > 0 then
                log("[end-door] goal reached and the player used the door -- the game's leave prompt is up, the player confirms")
                return
            end
            log("[end-door] goal reached and the player used the door -- starting the ending")
            -- The sequence opens the door itself, so leave it alone: calling OpenDoor here just
            -- snapped it open a frame before the cutscene did the same thing properly.
            pcall(function() d:ConfirmLeave() end)
        end)

        -- Cancelling the leave prompt, by the player's No button or by this mod, leaves the game's play-time
        -- counter off: the door's CancelLeave switches it off itself after the hook runs, and the skills' cooldowns
        -- and active times only run while it counts. Hooks on script functions run before the function, so the
        -- restart is queued for the next game-thread steps and checked until the flag reads on. An AP run only;
        -- vanilla play keeps the game's own behaviour.
        mreg("/Game/Librarian/Environment/M01_Library/Meshes/BP_M01_Door_01.BP_M01_Door_01_C" .. ":CancelLeave", "Door.CancelLeave", function()
            _bh.resume_counting = 12
        end)
        gt_loop("door_counter", 250, function()
            local left = _bh.resume_counting
            if not left then return end
            local IAc = package.loaded["AP/ItemApply"]
            if not (IAc and IAc._gameplay_active) then _bh.resume_counting = nil; return end
            local gm; pcall(function() gm = FindFirstOf("GameManager") end)
            local gok = false; pcall(function() gok = gm and gm:IsValid() end)
            if not gok then _bh.resume_counting = left - 1; if left <= 1 then _bh.resume_counting = nil end; return end
            pcall(function() gm:SetIsCountingTime(true) end)
            local on = false; pcall(function() on = gm.IsCountingGameTime end)
            if on == true or left <= 1 then
                _bh.resume_counting = nil
                log(("[end-door] play-time counter %s after the leave prompt was cancelled"):format(on == true and "restarted" or "could not be restarted"))
            else
                _bh.resume_counting = left - 1
            end
        end)

        mreg("/Game/Librarian/Environment/M01_Library/Meshes/BP_M01_Door_01.BP_M01_Door_01_C" .. ":ConfirmLeave", "Door.ConfirmLeave", function()
            -- _goal is declared further down the file, so naming it here would read a nil
            -- global rather than the local. _bh exists by now, so the goal code hangs its
            -- entry point there.
            log("[end-door] player confirmed the ending")
            if _bh.goal_reached and _bh.arm_victory then _bh.arm_victory() end
        end)
    end)
end

local _bh_report_tick = 0
local function bh_report_periodic()
    if not diag_on("BOOK_EVENT_HOOKS") then return end
    _bh_report_tick = _bh_report_tick + 1
    if _bh_report_tick % 60 ~= 0 then return end  -- ~every 5 min (60 ticks of the 5s loop)
    -- refresh-grab is reported alongside refresh-sweep: the grab-path redraw rewrites book
    -- materials, and leaving it out of this line hid it while a material-state bug was being
    -- chased through the counters that were printed.
    log(("[book-hook] counts: SetActorVisible=%d (rev=%d) SetBookInfo=%d CanBeGrab=%d Grab=%d (grabfix=%d) refresh-grab=%d refresh-sweep=%d | magic: anchored=%d cleared=%d fx-denied=%d bag-evicted=%d"):format(
        _bh.setvis, _bh.revealed, _bh.setinfo, _bh.canbegrab,
        _bh.grabbed, _bh.grabfix, _bh.refreshed or 0, _bh.rsweep or 0,
        _bh.ward_attached or 0, _bh.ward_detached or 0,
        _bh.fx_denied or 0, _bh.bag_evicted or 0))
end

-- ============================================================================
-- Passive invisible-book scanner. The "visible in pile, invisible when held" bug
-- leaves no flag/material/transform trace; only WasRecentlyRendered exposes it.
-- Every 5s, walk a budget of unwarded shown books; one NEAR + shown-but-not-drawn
-- across INVIS_STREAK scans is a SUSPECT, dumped once. Gated BOOK_INVIS_SCAN;
-- budgeted so it never starves the AP poll loop. The fault it hunts is the stuck render proxy
-- described under Known issues in the README, which the mod cannot fix from its side.
-- ============================================================================
local _invis_books, _invis_cursor, _invis_n, _invis_epoch, _invis_uw = nil, 1, 0, nil, nil
local _invis_streak, _invis_dumped = {}, {}
local _invis_sw_shown, _invis_sw_notdrawn, _invis_sw_nearnd, _invis_sw_suspects = 0, 0, 0, 0
local INVIS_BUDGET = 400
local INVIS_STREAK = 3        -- consecutive NEAR shown-but-not-drawn scans before we call it a suspect
local INVIS_NEAR   = 2000.0   -- "near the player" radius (UE cm). Beyond this, not-drawn = normal cull
local INVIS_NEAR2  = INVIS_NEAR * INVIS_NEAR

local function _invis_scan_step()
    if not diag_on("BOOK_INVIS_SCAN") then return end
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._apply_safe and IA._book_valid_asset_idx and IA._asset_to_series
            and IA._compute_unwarded_set) then return end
    if _invis_books and (IA._world_epoch or 0) ~= (_invis_epoch or 0) then
        _invis_books = nil; _invis_streak = {}; _invis_dumped = {}
    end
    if not _invis_books or _invis_cursor > _invis_n then
        -- Sweep boundary: report (only if something was not-drawn), then reset snapshot + counters.
        if (_invis_sw_notdrawn or 0) > 0 or (_invis_sw_suspects or 0) > 0 then
            log(("[invis-scan] census: shown(bHidden=false)=%d notDrawn=%d nearNotDrawn=%d newSuspects=%d (of %d actors)"):format(
                _invis_sw_shown, _invis_sw_notdrawn, _invis_sw_nearnd, _invis_sw_suspects, _invis_n or 0))
        end
        _invis_books = FindAllOf("BP_GrabbingBook_C")
        _invis_n = 0; if _invis_books then pcall(function() _invis_n = #_invis_books end) end
        _invis_cursor = 1
        _invis_epoch = IA._world_epoch
        _invis_sw_shown, _invis_sw_notdrawn, _invis_sw_nearnd, _invis_sw_suspects = 0, 0, 0, 0
        -- GAME THREAD: cache the snapshot ref, never compute on this thread.
        _invis_uw = IA._unwarded_snapshot
        if _invis_n == 0 then return end
    end
    local uw = _invis_uw
    if not uw then return end
    -- Player location (once per pass). Far + not-drawn = normal cull; only NEAR + not-drawn is a
    -- suspect. No player loc -> px nil -> nothing near -> no suspects (safe no-op).
    local px, py, pz = nil, nil, nil
    do
        local pawn = FindFirstOf("BP_LibrarianCharacter_C")
        if pawn and pawn:IsValid() then
            pcall(function() local loc = pawn:K2_GetActorLocation(); px, py, pz = loc.X, loc.Y, loc.Z end)
        end
    end
    local last = math.min(_invis_cursor + INVIS_BUDGET - 1, _invis_n)
    for i = _invis_cursor, last do
        local b = _invis_books[i]
        if b and b:IsValid() then
            local aidx = IA._book_valid_asset_idx(b)
            local series = aidx and IA._asset_to_series[aidx]
            if series and uw[series] then
                local hid; pcall(function() hid = b.bHidden end)
                if hid == false then
                    _invis_sw_shown = _invis_sw_shown + 1
                    local ar; pcall(function() ar = b:WasRecentlyRendered(0.5) end)
                    local key; pcall(function() key = b:GetFullName() end)
                    if ar == false then
                        _invis_sw_notdrawn = _invis_sw_notdrawn + 1
                        -- Proximity gate: far + not-drawn = normal cull (ignore). Only NEAR books count.
                        local near = false
                        if px then
                            local bl; pcall(function() bl = b:K2_GetActorLocation() end)
                            if bl then
                                local dx, dy, dz = (bl.X or 0) - px, (bl.Y or 0) - py, (bl.Z or 0) - pz
                                if (dx*dx + dy*dy + dz*dz) < INVIS_NEAR2 then near = true end
                            end
                        end
                        if near and key then
                            _invis_sw_nearnd = _invis_sw_nearnd + 1
                            _invis_streak[key] = (_invis_streak[key] or 0) + 1
                            if _invis_streak[key] >= INVIS_STREAK and not _invis_dumped[key] then
                                _invis_dumped[key] = true
                                _invis_sw_suspects = _invis_sw_suspects + 1
                                log(("[invis-scan] *** SUSPECT *** series=%s streak=%d -- NEAR player + SHOWN but NOT drawn across %d scans; full dump follows:"):format(
                                    tostring(series), _invis_streak[key], _invis_streak[key]))
                                pcall(function() _bh_grab_check(b, "SCAN") end)
                            end
                        elseif key then
                            _invis_streak[key] = nil   -- far / no player loc -> not a suspect, clear streak
                        end
                    elseif key then
                        _invis_streak[key] = nil   -- drawn this scan -> not stuck, clear streak
                    end
                end
            end
        end
    end
    _invis_cursor = last + 1
end




-- Emit a lifecycle state-machine event. No-op until the SM module loads.
-- Observational only: drives [lifecycle] logging, gates nothing yet.
local function lc_event(name)
    pcall(function()
        local L = package.loaded["AP/lifecycle"]
        if L and L[name] then L[name]() end
    end)
end

log("Loading Librarian-AP")

-- Native level-up grants a free skill point; invalid for AP (skills come via AP items),
-- so zero EnableUpgradeNum on each OnLevelUp.
local suppress_levelup = true

-- ============================================================
-- AP integration state
-- ============================================================

-- Set true around AP-delivered UpgradePlayer calls so the UpgradePlayer hook
-- doesn't echo the call back as a "key pickup" location check.
local _ap_grant = false

-- AP location ID layout (mirrors apworld/librarian/Locations.py). main.lua only needs the
-- chest-opening IDs (ItemApply owns row/level/milestone); the UpgradePlayer hook lives here.
local AP_BASE = 1910000
local AP_LOC_CHEST_CRIMSON = AP_BASE + 620
local AP_LOC_CHEST_EMERALD = AP_BASE + 621
local AP_LOC_CHEST_AZURE   = AP_BASE + 622
local AP_LOC_CHEST_GOLDEN  = AP_BASE + 623

-- ability index -> chest-opening location id
local AP_CHEST_LOC_BY_ABILITY = {
    [0] = AP_LOC_CHEST_CRIMSON,  -- Jump        (Crimson Octagon chest)
    [4] = AP_LOC_CHEST_EMERALD,  -- Jogging     (Emerald Club chest)
    [1] = AP_LOC_CHEST_AZURE,    -- UpgradeBag  (Azure Star chest)
    [2] = AP_LOC_CHEST_GOLDEN,   -- UpgradeBag2 (Golden Diamond chest)
}

-- ============================================================
-- Save slot redirection
-- ============================================================
-- GameInstance.SaveGameName is the SaveGameToSlot/LoadGameFromSlot slot (default "Sav").
-- For AP runs we point it at "Sav_AP_<seed>_<slot>" so each seed has its own save file.

local DEFAULT_SAVE_SLOT = "Sav"
local _original_save_slot = nil  -- captured the first time we redirect

-- Sanitize for use in a filename: keep alphanum + _, replace others with _.
local function sanitize_slot(s)
    s = tostring(s or "")
    return (s:gsub("[^%w_]", "_"))
end

local function find_game_instance()
    local gi = FindFirstOf("BP_LibrarianGameInstance_C")
    if gi and gi:IsValid() then return gi end
    gi = FindFirstOf("LibrarianGameInstanceBase")
    if gi and gi:IsValid() then return gi end
    return nil
end

local function read_save_slot()
    local gi = find_game_instance()
    if not gi then return nil end
    local s
    pcall(function() s = gi.SaveGameName:ToString() end)
    return s
end

local function set_save_slot(name)
    local gi = find_game_instance()
    if not gi then
        log("[AP][save] cannot set slot — GameInstance not found")
        return false
    end
    local before = read_save_slot()
    if _original_save_slot == nil then
        _original_save_slot = before or DEFAULT_SAVE_SLOT
    end
    local ok, err = pcall(function() gi.SaveGameName = name end)
    if not ok then
        log(("[AP][save] FAILED to set SaveGameName: %s"):format(tostring(err)))
        return false
    end
    local after = read_save_slot()
    log(("[AP][save] SaveGameName: %s -> %s (read-back: %s)"):format(
        tostring(before), tostring(name), tostring(after)))
    return true
end

local function restore_save_slot()
    local target = _original_save_slot or DEFAULT_SAVE_SLOT
    set_save_slot(target)
end

-- Fingerprint the in-memory GameSaveData (rows/books/bgm) to confirm a forced reload swapped it.
local function snapshot_save_data()
    local gi = find_game_instance()
    if not gi then return "<no-gameinstance>" end
    local sg
    pcall(function() sg = gi.GameSaveData end)
    if not sg then return "<no-savegamedata>" end
    local valid = false
    pcall(function() valid = sg:IsValid() end)
    if not valid then return "<invalid>" end
    local rows, books, bgm = "?", "?", "?"
    pcall(function() rows  = tostring(sg.GameProgressData.CurrentFinishedRowNum) end)
    pcall(function() books = tostring(sg.GameProgressData.InsertedBookNum) end)
    pcall(function() bgm   = tostring(sg.BGMIdx) end)
    return ("valid: rows=%s books=%s bgm=%s"):format(rows, books, bgm)
end

-- ============================================================
-- Title-screen button gating
-- ============================================================
-- Disable Start Game / Continue while not AP-connected. After connect:
--   - Continue enabled iff Sav_AP_<seed>_<slot>.sav exists.
--   - Start Game enabled iff that save does NOT exist (fresh AP run).
-- Other title buttons are left alone.

-- The game moved saves into numbered slot directories, so the old flat
-- SaveGames/<name>.sav test always failed -- which disabled Continue for every
-- player, connected or not. Ask the game instead of guessing at a path.
-- Reached via package.loaded: this runs above the module requires.
local function ap_save_exists()
    local SI = package.loaded["AP/SaveIdentity"]
    if not SI then return false end
    return SI.any_save_exists()
end

local function find_title_widget()
    local widgets = FindAllOf("WBP_Title_C")
    if not widgets then return nil end
    local n = 0
    pcall(function() n = #widgets end)
    for i = 1, n do
        local w = widgets[i]
        if w and w:IsValid() then return w end
    end
    return nil
end

--- Name it, so a missing property is reported rather than swallowed: a typo'd
--- widget property reads as nil and the write vanishes, which looks exactly
--- like the gating working.
local function set_button_enabled(btn, enabled, name)
    if not btn then
        log(("[title-buttons] %s not found on the widget — gating had no effect")
            :format(tostring(name or "?")))
        return
    end
    local valid = false
    pcall(function() valid = btn:IsValid() end)
    if not valid then return end
    pcall(function() btn:SetIsEnabled(enabled) end)
end

-- Vanilla latch: set when the player clicks Close on the AP window. Restores the real
-- Continue/New Game buttons and gates off every gameplay mod (fully passive). One-way:
-- only relaunching re-enables connecting.
local _vanilla_mode = false

local function update_title_buttons()
    local widget = find_title_widget()
    if not widget then return end  -- not at title screen

    local APClient = package.loaded["AP/APClient"]
    local connected = APClient and APClient._slot_connected

    local enable_continue, enable_start = false, false

    local SIf = package.loaded["AP/SaveIdentity"]
    if connected and SIf and SIf.slots_full then
        log("[title-buttons] connected; AP save slots full -> both gameplay buttons disabled")
    elseif connected then
        local IA = package.loaded["AP/ItemApply"]
        -- Keep Continue/New Game disabled until the world is fully READY: items pre-applied
        -- (_pre_apply_complete) AND the bookcases finished streaming + warding (_ward_settled). Entering
        -- before the shelves are warded shows an un-warded world for a beat; gating the buttons on both
        -- means the player only enters a world that's already warded (lights then come on right after).
        -- Only hold the buttons for warding when we are actually warding the
        -- title-behind world. On a fresh run that world is about to be thrown
        -- away by New Game, so waiting for it just delays the player.
        local SIg = package.loaded["AP/SaveIdentity"]
        local warding_title = SIg and SIg.title_preapply
        local not_ready = warding_title and IA and IA._allow_pre_apply
            and (not IA._pre_apply_complete or not IA._ward_settled)
        if not_ready then
            log(("[title-buttons] connected; not ready (pre_apply=%s ward_settled=%s) → buttons disabled"):format(
                tostring(IA and IA._pre_apply_complete), tostring(IA and IA._ward_settled)))
        else
            -- Ask about THIS RUN's save, not saves in general: the player's
            -- vanilla saves say nothing about whether this seed has been
            -- started. No claimed slot means a fresh run, so New Game is the
            -- only way forward and Continue would land in someone else's world.
            local SI = package.loaded["AP/SaveIdentity"]
            local run_slot = SI and SI.slot
            local has_run_save = run_slot and (SI.slot_exists(run_slot, false) == true) or false
            enable_continue = has_run_save
            enable_start = not has_run_save
            log(("[title-buttons] connected; run_slot=%s exists=%s → continue=%s start=%s"):format(
                tostring(run_slot), tostring(has_run_save),
                tostring(enable_continue), tostring(enable_start)))
        end
    elseif _vanilla_mode then
        -- Vanilla (Close clicked): restore base-game button behavior -- Continue if
        -- the player's (non-AP) save exists, New Game always. Mod stays passive.
        local vanilla_slot = read_save_slot()
        enable_continue = ap_save_exists()
        enable_start = true
        log(("[title-buttons] vanilla — continue=%s start=true (slot='%s')"):format(
            tostring(enable_continue), tostring(vanilla_slot)))
    else
        log("[title-buttons] not connected; both gameplay buttons disabled")
    end

    -- Property names, not delegate names: the Continue button's bound event is
    -- called Button_LoadGame but the widget property is Button_Continue, so
    -- writing the delegate name silently did nothing. Button_Load is the slot
    -- picker, which reaches any save and so has to follow Continue.
    -- Publish the New Game verdict so auto-New-Game can defer to it instead of re-deriving
    -- "does this run have a save" and drifting from what the button actually shows.
    pcall(function()
        local S = package.loaded["AP/SaveIdentity"]
        if S then S.start_enabled = enable_start end
    end)
    pcall(function() set_button_enabled(widget.Button_Continue, enable_continue, "Button_Continue") end)
    pcall(function() set_button_enabled(widget.Button_Load, enable_continue, "Button_Load") end)
    pcall(function() set_button_enabled(widget.Button_StartGame, enable_start, "Button_StartGame") end)
end

-- Latch Vanilla mode. Called from the BroadcastCloseRequest hook via the global
-- _librarian_menu table (hook callbacks can't see this file's locals).
local function enter_vanilla_mode()
    if _vanilla_mode then return end
    _vanilla_mode = true
    -- Vanilla means fully passive: no slot claiming, no mirroring, no checks.
    local SIv = package.loaded["AP/SaveIdentity"]
    if SIv then SIv.reset(); SIv.disabled = true end
    log("[menu] Close clicked — VANILLA mode latched; mod passive until relaunch")
    if _G._librarian_menu and _G._librarian_menu.hide then
        pcall(function() _G._librarian_menu.hide() end)
    end
    pcall(function() update_title_buttons() end)
end

-- ============================================================
-- Title-screen status text hijack
-- ============================================================
-- WBP_Title.Text_Version (top-right) becomes "<Game v> | LibAP vX.YY | AP: <state>".
-- Append "(UNTESTED)" when the game version isn't in TESTED_GAME_VERSIONS.

local MOD_VERSION = "3.0.4"
local TESTED_GAME_VERSIONS = { "1.0.12", "1.0.13" }

-- Hard floor, not a preference. Below this the game keeps saves as one flat file, so the slot the
-- run claims cannot exist, the save-existence test can never return true (leaving Continue dead),
-- and the load menu the auto-load drives is not in the build at all.
local MIN_GAME_VERSION = { 1, 0, 12 }

local function get_game_version()
    local gi = find_game_instance()
    if not gi then return nil end
    local v
    pcall(function() v = gi:GetProjectVersion():ToString() end)
    return v
end

local function is_tested_version(v)
    if not v or v == "" then return false end
    for _, t in ipairs(TESTED_GAME_VERSIONS) do
        if v == t then return true end
    end
    return false
end

--- True when the game is older than the save system needs. Unknown/unparseable reads as
--- supported: refusing on a version we could not measure would be worse than the warning.
local function is_below_min_version(v)
    if not v or v == "" then return false end
    local parts = {}
    for n in tostring(v):gmatch("%d+") do parts[#parts + 1] = tonumber(n) end
    if #parts == 0 then return false end
    for i = 1, 3 do
        local got, want = parts[i] or 0, MIN_GAME_VERSION[i]
        if got ~= want then return got < want end
    end
    return false
end

local function compose_title_status_text()
    local game_v = get_game_version() or "?"
    local game_part
    if is_below_min_version(game_v) then
        game_part = "Game v" .. game_v .. " (TOO OLD)"
    else
        game_part = "Game v" .. game_v .. (is_tested_version(game_v) and "" or " (UNTESTED)")
    end

    local APClient = package.loaded["AP/APClient"]
    local IA = package.loaded["AP/ItemApply"]
    local ap_part
    if APClient and APClient._slot_connected then
        if IA and IA._allow_pre_apply and not IA._pre_apply_complete then
            ap_part = "AP: preparing world..."
        else
            ap_part = "AP: connected as " .. tostring(APClient.slot or "?")
        end
    else
        ap_part = "AP: not connected"
    end

    local VC = package.loaded["AP/VersionCheck"]
    local vtag = VC and VC.title_tag and VC.title_tag() or ""
    return string.format("%s | LibAP v%s | %s%s", game_part, MOD_VERSION, ap_part, vtag)
end

-- Logging-only: tv:SetText(luaString) crashes (UE wants an FText UE4SS Lua won't auto-wrap).
-- Composing + reading is safe; a real overwrite needs a companion UMG widget BP.
local function update_title_status_text()
    local widget = find_title_widget()
    if not widget then return end
    local tv
    pcall(function() tv = widget.Text_Version end)
    if not tv then return end
    local valid = false
    pcall(function() valid = tv:IsValid() end)
    if not valid then return end
    local text = compose_title_status_text()
    -- Read existing for diagnostics; show what we'd write.
    local current
    pcall(function() current = tv.Text:ToString() end)
    local tsig = tostring(text) .. "|" .. tostring(current)
    if tsig ~= _bh._title_sig then
        _bh._title_sig = tsig
        log(("[title-text] would set Text_Version: '%s' (currently: '%s')"):format(
            text, tostring(current)))
    end
end

-- Via package.loaded so callable before the require() at the bottom resolves (hooks fire later).
local function ap_send_check(loc_id)
    local c = package.loaded["AP/APClient"]
    if c and c.send_check then c:send_check(loc_id) end
end

local function ap_send_goal()
    local c = package.loaded["AP/APClient"]
    if c and c.set_status and c.STATUS_GOAL then
        c:set_status(c.STATUS_GOAL)
    end
end

-- EUpgradeAbility (from CXXHeaderDump/Librarian_enums.hpp)
local EUpgradeAbility = {
    [0] = "Jump",
    [1] = "UpgradeBag",
    [2] = "UpgradeBag2",
    [3] = "ShowMatchingShelf",
    [4] = "Jogging",
    [5] = "SortBooks",
    [6] = "AutoShelve",
    [7] = "ShowSameTypeBook",
    [8] = "GrabSameTypeBook",
}

local function ability_name(idx)
    return EUpgradeAbility[idx] or ("?" .. tostring(idx))
end

local function safe_name(obj)
    if not obj then return "<nil>" end
    local ok, valid = pcall(function() return obj:IsValid() end)
    if not ok or not valid then return "<invalid>" end
    local ok2, name = pcall(function() return obj:GetFullName() end)
    return ok2 and name or "<err>"
end

local function safe_class(obj)
    if not obj then return "?" end
    local ok, name = pcall(function() return obj:GetClass():GetFName():ToString() end)
    return ok and name or "?"
end

local function dump_num_array(arr)
    if not arr then return "<nil>" end
    local n = 0
    pcall(function() n = #arr end)
    if n == 0 then return "[]" end
    local parts = {}
    for i = 1, n do parts[i] = tostring(arr[i]) end
    return "[" .. table.concat(parts, ", ") .. "]"
end


-- ============================================================
-- HOOK: LoadMap → poll until player exists, then probe once
-- ============================================================
local register_bp_hooks_once  -- forward declaration; defined below

-- M01 LoadMap counter. Title loads M01 once (background); New Game forces a 2nd load -> 2nd+
-- M01 load = gameplay. Continue reuses the title's M01 (no 2nd load), so the SelectedLevel
-- watcher below catches that path too. activate_gameplay is idempotent, so both can converge.
local m01_load_count = 0
local _gameplay_loops_started = false
local _mirror_ticks = nil     -- tick counter for the periodic slot mirror
local _reject_nag = nil       -- tick counter for the repeated wrong-save warning
local _pre_apply_settle_state = nil  -- {empty_ticks, reapplies_done} during pre-apply settle
local _reconnect_settle_state = nil  -- {last_item_tick, quiet_ticks, total_ticks} during mid-game reconnect

--- Describe a layout record as "hash/sample". The sample count is the number of loose books that
--- went into the hash, and it is the diagnostic that matters: if it differs between the save and
--- the next load, no arrangement of books can make the hashes agree.
local function _fp_desc(record_fn)
    local fp, sample = record_fn()
    if fp then return ("%d/%s books"):format(fp, tostring(sample or "?")) end
    -- Re-sampling can legitimately fail here: the quit mirror runs while the world is being torn
    -- down. That is not a problem as long as a layout was already taken during play -- report the
    -- one on record rather than implying nothing was saved.
    local SI = package.loaded["AP/SaveIdentity"]
    if SI and SI.stored_fp then return ("%d (recorded earlier)"):format(SI.stored_fp) end
    -- "none" on its own is what made two rounds of this hard to diagnose: it reads as "nothing to
    -- record" when it actually meant "could not record, and here is why".
    return ("none (%s)"):format((SI and SI.fp_why) or "no reason recorded")
end

--- Warding is held until the world is known to be this run's. Beyond saving the
--- work, warding a foreign save would hide the player's own books in their own
--- game.
local function ward_allowed()
    local SI = package.loaded["AP/SaveIdentity"]
    return (not SI) or SI.may_ward()
end

--- Decide whether the loaded world belongs to this run, before anything is
--- warded and before any check can be sent. Runs on every entry path.
local function identity_evaluate(why)
    local SI = package.loaded["AP/SaveIdentity"]
    if not SI then return end
    local before = SI.verdict
    local v = SI.evaluate()
    -- The layout comparison decides accept-or-reject on its own, so its numbers have to be visible.
    -- Without them a rejection says only "does not match" -- no way to tell a genuinely foreign save
    -- from our own book count having shifted, which is the difference between working as intended
    -- and refusing the player's own run.
    if SI.last_fp then
        log(("[save-id] %s: %s"):format(why, SI.last_fp))
    end
    if SI.last_counts then
        log(("[save-id] %s: %s -> %s (%s)"):format(why, tostring(before), tostring(v), SI.last_counts))
    end
    if v ~= before then
        log(("[save-id] %s -> %s%s"):format(why, tostring(v), SI.reason and (": " .. SI.reason) or ""))
        if v == SI.VERIFIED then
            -- Warding was held pending this answer, so run it now that the world
            -- is known to be ours. Without this the hold would never lift for a
            -- returning run, whose verdict lands after the world is already up.
            local IA2 = package.loaded["AP/ItemApply"]
            if IA2 and IA2._gameplay_active and IA2._apply_safe then
                log("[save-id] verified → applying warding")
                pcall(function() IA2.flush_apply() end)
            end
        end
        if v == SI.REJECTED then
            pcall(function()
                local H = package.loaded["AP/HUD"]
                if H then H.notify(SI.reject_advice(), 45.0) end
            end)
        end
    end
end

local function start_gameplay_loops()
    if _gameplay_loops_started then return end
    _gameplay_loops_started = true

    -- Fast world-ready poller (gates the Continue/New Game buttons ONLY -- never warding, which is now
    -- mid-stream-safe). Poll the live BookCase count at 1s; once it holds steady (streaming done) or a
    -- hard cap (soft-lock guard), latch M._ward_settled, force one full bookcase-ward pass so the shelves
    -- are done, then re-enable the title buttons. Runs behind the title menu, so by the time the buttons
    -- light up the world is fully streamed + warded. Stops once latched. (This poller drove a CRASH when
    -- it gated WARDING; now warding is safe regardless of timing, so it only affects button enablement.)
    gt_loop("ward_ready_fast", 1000, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end
        if IA._ward_settled then return true end                 -- already ready -> stop
        if not (IA._gameplay_active or IA._allow_pre_apply) then return false end
        IA._fast_total = (IA._fast_total or 0) + 1
        local live = FindAllOf("BookCaseBase")
        local n = 0; if live then pcall(function() n = #live end) end
        if n > 0 and n == (IA._fast_prev_case_n or -1) then
            IA._fast_stable = (IA._fast_stable or 0) + 1
        else
            IA._fast_stable = 0
        end
        IA._fast_prev_case_n = n
        if (n > 0 and (IA._fast_stable or 0) >= 3) or (IA._fast_total or 0) >= 30 then
            IA._ward_settled = true
            IA._ward_ground_truth_due = true                      -- force a full ward pass so shelves are done...
            pcall(function() IA._apply_bookcases_to_world() end)  -- ...before the buttons enable
            log(("[ward-ready] %d bookcases stable -> world warded, enabling Continue/New Game"):format(n))
            pcall(function() update_title_buttons() end)
            return true                                           -- stop the poller
        end
        return false
    end)

    -- Apply-gate retry loop: wait for books to fully populate before mutating
    -- the world. Cheap once gate passes (returns true immediately).
    --
    -- A book count and a few seconds are not enough on their own: a New Game spawns its books over
    -- several seconds, longer on a slower machine, and a pass started in the middle of that walks
    -- actors the game has not finished setting up. The game builds its book piles as the last
    -- step of filling a world (after the spawn pass, or after a load has put every book back) and
    -- gives each book its pile link in that same step, so the gate also waits until a book has
    -- one.
    local APPLY_MIN_TICKS    = 10   -- 5s of grace before mutating
    local APPLY_MIN_BOOKS    = 1000
    local APPLY_SAMPLE_SIZE  = 50
    local APPLY_MIN_DISTINCT = 5
    local APPLY_GIVEUP_TICKS = 40   -- 20s

    local apply_attempts = 0
    gt_loop("apply_gate", 500, function()
        apply_attempts = apply_attempts + 1
        local books = FindAllOf("BP_GrabbingBook_C")
        local n = 0
        pcall(function() n = #books end)

        local enough_books = n >= APPLY_MIN_BOOKS

        -- Sampled among books in play only (see ItemApply._sample_live_identities).
        local distinct = 0
        local IA0 = package.loaded["AP/ItemApply"]
        if enough_books and IA0 and IA0._sample_live_identities then
            distinct = IA0._sample_live_identities(books, n, APPLY_SAMPLE_SIZE)
        end

        local enough_ticks    = apply_attempts >= APPLY_MIN_TICKS
        local enough_distinct = distinct >= APPLY_MIN_DISTINCT
        local piles_built = false
        if enough_books and enough_distinct and enough_ticks then
            for i = 1, n do
                local b = books[i]
                local linked = false
                pcall(function()
                    if b and b:IsValid() then
                        local c = b.HISMController
                        linked = c ~= nil and c:IsValid()
                    end
                end)
                if linked then piles_built = true break end
            end
        end
        local ready = enough_books and enough_distinct and enough_ticks and piles_built

        if not ready then
            if apply_attempts >= APPLY_GIVEUP_TICKS then
                log(("LoadMap apply-gate → giving up after %d attempts (books=%d distinct=%d ticks_ok=%s) — marking apply-safe anyway so pre-apply completes")
                    :format(apply_attempts, n, distinct, tostring(enough_ticks)))
                if enough_books and enough_distinct and not piles_built then
                    log(("[book-vis] the game had not built its book piles %d s after the world loaded; hiding locked books without waiting any longer")
                        :format(math.floor(apply_attempts / 2)))
                end
                -- Unblock the downstream pipeline exactly like the PASS path below: preapply_settle waits
                -- on _apply_safe, and the Continue/New Game buttons gate on _pre_apply_complete (which only
                -- latches after that). Silently dropping the pipeline here would leave the menu
                -- unenterable forever (the apply-gate/settle giveup contracts were inconsistent).
                local IA = package.loaded["AP/ItemApply"]
                if IA and IA.set_apply_safe then
                    pcall(function() IA.set_apply_safe(true) end)
                    identity_evaluate("apply-gate give-up")
                    lc_event("on_world_ready")
                    if IA._gameplay_active and ward_allowed() then
                        pcall(function() IA.flush_apply() end)
                    end
                end
                return true
            end
            if apply_attempts % 20 == 0 then
                log(("LoadMap apply-gate waiting: books=%d/%d distinct=%d/%d ticks=%d/%d piles=%s")
                    :format(n, APPLY_MIN_BOOKS, distinct, APPLY_MIN_DISTINCT,
                            apply_attempts, APPLY_MIN_TICKS, tostring(piles_built)))
            end
            return false
        end

        local IA = package.loaded["AP/ItemApply"]
        if IA and IA.set_apply_safe then
            log(("LoadMap apply-gate PASSED (books=%d distinct=%d ticks=%d) → set_apply_safe (flush deferred to settle loop)")
                :format(n, distinct, apply_attempts))
            pcall(function() IA.set_apply_safe(true) end)
            identity_evaluate("apply-gate pass")
            lc_event("on_world_ready")  -- world populated → CONNECTING→PRE_APPLY
            -- Pre-apply path defers flush to the settle loop below; gameplay-active flushes now.
            if IA._gameplay_active and ward_allowed() then
                pcall(function() IA.flush_apply() end)
            end
        end
        return true
    end)

    -- Pre-apply settle loop. Runs only during the post-connect title phase.
    -- Three phases:
    --   1. Wait for the starting-item dump to quiet down (_last_item_apply_tick
    --      stable for ~1s) AND apply_safe to be true.
    --   2. Fire ONE flush_apply with final state (single warding pass).
    --   3. Wait for the deferred tree-walk queue to drain + a short settle.
    --      Then mark _pre_apply_complete and re-enable Continue/Start.
    gt_loop("preapply_settle", 500, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end
        if not IA._allow_pre_apply then return true end
        if IA._pre_apply_complete then return true end
        if not IA._apply_safe then return false end

        if not _pre_apply_settle_state then
            _pre_apply_settle_state = {
                phase = "wait_items",   -- → "draining" → done
                last_item_tick = -1,
                quiet_ticks = 0,
                total_ticks = 0,
            }
        end
        local s = _pre_apply_settle_state

        if s.phase == "wait_items" then
            s.total_ticks = s.total_ticks + 1
            local cur = IA._last_item_apply_tick or 0
            if cur ~= s.last_item_tick then
                s.last_item_tick = cur
                s.quiet_ticks = 0
                return false
            end
            s.quiet_ticks = s.quiet_ticks + 1
            -- Proceed once items quiet for ≥2 ticks (1s) OR we've waited
            -- 10 ticks total (5s) — safety net so a slot with zero
            -- starting items doesn't deadlock the loop.
            if s.quiet_ticks >= 2 or s.total_ticks >= 10 then
                log(("[pre-apply] items quiet (%d items applied, %d ticks waited); firing single flush_apply"):format(
                    cur, s.total_ticks))
                if ward_allowed() then pcall(function() IA.flush_apply() end) end
                s.phase = "draining"
                s.quiet_ticks = 0
            end
            return false
        end

        if s.phase == "draining" then
            -- Hold the draining phase while the chunked Pass-1 flush is still running
            -- OR the ward pump still has queued/in-flight units — both are async, so the
            -- world isn't truly settled until each idles. The drain_ticks cap is a safety
            -- net: a wedged pump must not permanently soft-lock the title menu.
            s.drain_ticks = (s.drain_ticks or 0) + 1
            local pump_idle = (not IA._pump_idle) or IA._pump_idle()
            if (IA._flush_in_progress or not pump_idle) and s.drain_ticks < 30 then
                s.quiet_ticks = 0
                return false
            end
            s.quiet_ticks = s.quiet_ticks + 1
            -- 4 ticks × 500ms = 2s of empty queue → world settled.
            if s.quiet_ticks < 4 then return false end
            IA._pre_apply_complete = true
            _pre_apply_settle_state = nil
            log("[pre-apply] complete — enabling Continue/Start buttons")
            pcall(function() update_title_buttons() end)
            pcall(function() update_title_status_text() end)
            if _G._librarian_menu and _G._librarian_menu.set_status then
                _G._librarian_menu.set_status("World ready", "ok")
            end
            -- No toast here any more: the mod enters the world itself the moment it is ready, so a
            -- "world ready" popup only ever appeared a beat before the screen changed under it.
            return true
        end
        return false
    end)

    -- Reconnect-settle watcher. On a mid-gameplay reconnect (_reconnect_settle_active) the server
    -- re-sends every item one at a time; apply them all THEN flush once, else bookcases flicker as
    -- shelves_open[X] rebuilds from zero. Fires the single flush once the item storm quiets.
    gt_loop("reconnect_settle", 500, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end
        -- Die when we leave gameplay (same context check the 5s loop uses) so the next entry respawns it.
        if not (IA._gameplay_active or IA._allow_pre_apply) then
            _reconnect_settle_state = nil
            return true
        end

        if not IA._reconnect_settle_active then
            -- Idle: no reconnect storm in progress. Reset settle state
            -- so the NEXT reconnect starts the wait from scratch.
            _reconnect_settle_state = nil
            return false
        end

        if not _reconnect_settle_state then
            _reconnect_settle_state = {
                last_item_tick = -1,
                quiet_ticks = 0,
                total_ticks = 0,
            }
        end
        local s = _reconnect_settle_state
        s.total_ticks = s.total_ticks + 1

        local cur = IA._last_item_apply_tick or 0
        if cur ~= s.last_item_tick then
            s.last_item_tick = cur
            s.quiet_ticks = 0
            return false
        end
        s.quiet_ticks = s.quiet_ticks + 1

        -- Fire after items quiet ≥2 ticks (1s), or 10 ticks (5s) as a safety net; then clear the
        -- flag so apply_item resumes the per-item path.
        if s.quiet_ticks >= 2 or s.total_ticks >= 10 then
            log(("[reconnect-settle] items quiet (%d total apply ticks, %d settle ticks); firing single flush_apply"):format(
                cur, s.total_ticks))
            IA._reconnect_settle_active = false
            pcall(function() IA.flush_apply() end)
            _reconnect_settle_state = nil
        end
        return false
    end)

    -- Periodic re-index + force re-apply every 5s. The re-index catches
    -- bookcases that may have lazy-spawned. The force re-apply is a safety
    -- net for any visibility drift (rare but observed). Both are cheap.
    gt_loop("warding_maint", 5000, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end
        -- Keep running during the post-connect pre-apply window too, so
        -- bookcase drift is corrected in the background.
        if not (IA._gameplay_active or IA._allow_pre_apply) then
            _gameplay_loops_started = false   -- allow restart on next entry
            return true
        end
        if not IA._apply_safe then return false end
        -- Not during a flush: registering the book hooks installs SetActorVisible / SetBookInfo /
        -- CanBeGrab callbacks that _apply_one_book's own visibility and collision writes would then
        -- re-enter, nesting Lua inside the flush. It missed this window by timing last run rather
        -- than by design.
        if not IA._flush_in_progress then
            pcall(try_register_book_hooks)   -- register the book hooks (one-shot, game thread)
            pcall(try_register_magic_hooks)  -- character + HISM-manager hooks (one-shot)
        end
        pcall(bh_report_periodic)        -- ~30s [book-hook] count report
        pcall(function() IA.refresh_index_if_changed() end)   -- catch lazy-spawned bookcases
        pcall(function() IA._apply_bookcases_to_world() end)  -- Layer 2 bookcase ward
        -- Actor-state reconcile for the BP_GrabbingBook ACTOR.
        -- Re-asserts collision + SM_Book_1 mesh on unwarded books whose flags drifted (heals
        -- visible-not-grabbable + grabbable-invisible). Read-before-write, gated BOOK_ACTOR_RECONCILE.
        pcall(function() IA.reconcile_book_actors() end)
        pcall(_invis_scan_step)   -- passive invisible-book detector (off by default)
        return false
    end)

    -- Periodic milestone / level sync (3s). Book-placement milestones key off InsertedBookNum,
    -- which grows without finishing rows; the FinishRow hook would miss those until the next row.
    -- Level-ups are event-driven (OnLevelUp), so this poll is mostly milestones.
    -- Runs the scan a shelving event asked for. Separate from the 3s sync pass
    -- so the check lands about as fast as the player expects; costs a flag test
    -- per tick when nothing is pending.
    gt_loop("book_scan", 500, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end
        if not (IA._gameplay_active or IA._allow_pre_apply) then return true end
        -- _dcb_fast keeps the insert-triggered sweep riding this 500ms loop until it wraps;
        -- without it the fast chunks would fall back to the 3s loop and take ~12s to cover.
        if (IA._dcb_full_scan or IA._dcb_fast) and IA._apply_safe and not IA._flush_in_progress then
            local sent = 0
            pcall(function() sent = IA.detect_correct_books() or 0 end)
        end
        -- A full row that is out of order is named on the HUD until it is fixed. Self-gated.
        if diag_on("MISORDER_NOTICE") then pcall(function() IA.pulse_misordered_rows() end) end
        -- Count checks: re-read the bookcases' slot lists a dozen cases per pass, the case the
        -- game just judged a placement on first; fires the ticks the count reaches.
        pcall(function() IA.count_pulse() end)
        -- Finishing a row is announced by FinishRow, which only arms this flag. Run the checks
        -- here, on the same 500ms loop BookSanity's shelving sweep already rides, so every mode
        -- reacts to a completed row at the same speed rather than waiting on the rotation.
        -- The pass walks every bookcase, so shelving a full bag would otherwise run it on
        -- consecutive ticks. The flag stays armed while the cooldown holds: nothing is lost,
        -- the check just lands within ~1.5s instead of 0.5s.
        if (IA._row_pass_cool or 0) > 0 then IA._row_pass_cool = IA._row_pass_cool - 1 end
        if IA._row_check_pending and IA._apply_safe and not IA._flush_in_progress
            and (IA._row_pass_cool or 0) <= 0 then
            IA._row_check_pending = false
            IA._row_pass_cool = 3
            pcall(function() IA.fire_completion_passes() end)
        end
        return false
    end)

    -- Keep this run's slot current: after each save the game makes, and on a
    -- timer as well, since a BookSanity session can run for hours without the
    -- game autosaving at all.
    gt_loop("slot_mirror", 2000, function()
        local IA = package.loaded["AP/ItemApply"]
        local SI = package.loaded["AP/SaveIdentity"]
        if not (IA and SI) then return false end
        if not (IA._gameplay_active or IA._allow_pre_apply) then return true end

        _mirror_ticks = (_mirror_ticks or 0) + 1
        if (_mirror_cool or 0) > 0 then _mirror_cool = _mirror_cool - 1 end
        if _mirror_ticks % 60 == 0 then SI.mirror_pending = "timer" end   -- ~2 min
        if not SI.mirror_pending then return false end
        -- Coalesce bursts. The game autosaves on every shelved book, and each echo used to cost a
        -- second full SaveGameData right behind the game's own -- back-to-back full saves several
        -- times a minute during active shelving, felt as hitches. The request stays armed and fires
        -- once the window passes; a hard crash loses at most the last ~30s of mirror, which the
        -- home-keyed fingerprint still verifies. Quitting mirrors immediately via mirror_now.
        if (_mirror_cool or 0) > 0 then return false end

        local ok, why = SI.can_force_save()
        if not ok then
            -- Usually just "mid-save" or "not settled"; keep the request.
            if _mirror_ticks % 15 == 0 then
                log(("[save-id] mirror waiting: %s"):format(tostring(why)))
            end
            return false
        end

        local which = SI.mirror_pending
        SI.mirror_pending = nil
        local gi = find_game_instance()
        if not gi then return false end
        SI.mirroring = true
        local wrote = pcall(function() gi:SaveGameData(SI.slot, false) end)
        SI.mirroring = false
        if wrote then
            _mirror_cool = 15   -- 15 ticks of the 2s loop ≈ 30s before the next mirror
            log(("[save-id] mirrored to slot %d on %s (layout=%s)")
                :format(SI.slot, tostring(which), _fp_desc(SI.record_layout)))
        end
        return false
    end)

    gt_loop("sync", 3000, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end

        -- A world with nothing shelved yet gives the identity test nothing to
        -- judge, so it stays undecided and checks stay held. Retry while that
        -- is the case; the first correctly shelved book settles it.
        local SI = package.loaded["AP/SaveIdentity"]
        if SI and SI.verdict == SI.UNKNOWN and IA._apply_safe and IA._gameplay_active then
            identity_evaluate("progress made")
        end

        -- Sample the layout while the world is still alive.
        --
        -- The mirror writes on a timer and on quit, and it used to compute the fingerprint at that
        -- moment. On quit that is too late: the gameplay world is already being torn down, its
        -- books destroyed, and the only book actors left belong to the resident test level -- so
        -- the fingerprint described nothing and recorded "none". Homes do not change during play,
        -- so sampling once per world is both sufficient and cheap; the mirror then just writes
        -- what is already stored.
        if SI and SI.verdict == SI.VERIFIED and not SI.stored_fp
           and IA._apply_safe and IA._gameplay_active and SI.record_layout then
            local fp, sample = SI.record_layout()
            log(("[save-id] layout recorded: %s (%s books)")
                :format(tostring(fp), tostring(sample or (SI.fp_why or "?"))))
        end

        -- Keep saying it. A rejected save means everything the player does goes
        -- unreported, so a single notification they happened to miss is worse
        -- than none -- they would play on believing it counted.
        if SI and SI.verdict == SI.REJECTED and IA._gameplay_active then
            _reject_nag = (_reject_nag or 0) + 1
            if _reject_nag % 7 == 1 then   -- ~every 21s on the 3s loop
                pcall(function()
                    local H = package.loaded["AP/HUD"]
                    if H then H.notify(SI.reject_advice(), 20.0) end
                end)
            end
        elseif _reject_nag then
            _reject_nag = nil
        end
        -- Stop only when fully out of gameplay/pre-apply (returning true ENDS the loop). Don't
        -- early-exit on _gameplay_active alone -- that kills the loop before gameplay starts.
        if not (IA._gameplay_active or IA._allow_pre_apply) then
            _gameplay_loops_started = false   -- allow restart on next entry
            return true
        end
        -- During pre-apply (title menu), keep the loop alive but skip the
        -- sync — InsertedBookNum / level data aren't meaningful yet.
        if not IA._gameplay_active then return false end
        if not IA._apply_safe then return false end
        if not IA._slot_data then return false end
        -- Drain OnLevelUp events deferred off the game thread (see the OnLevelUp hook). Run them on
        -- THIS mod thread before the sync so M._levels_reached is current.
        local _lvls = IA._pending_level_ups or 0
        if _lvls > 0 then
            IA._pending_level_ups = 0
            for _ = 1, _lvls do pcall(function() IA.on_level_up_event() end) end
        end
        -- ONE group of passes per tick, not all of them. Running the whole tail back-to-back put
        -- ~11 passes -- a 500-book reflected-read chunk, nine FindFirstOf scans, the save reads --
        -- into a single frame every 3s, measured as a 33-50ms spike every ~3.5s: the rhythmic
        -- hitch players felt. Everything here is an idempotent backstop (the prompt paths are
        -- hooks and the insert-triggered fast sweep), so each group running every 12s costs only
        -- edge-case latency, not correctness.
        _sync_rot = ((_sync_rot or 0) % 4) + 1
        if _sync_rot == 1 then
            -- Backstop only. A finished row is picked up within 500ms by the fast path below;
            -- this catches what no event announces, chiefly a swap (remove a completed series,
            -- refill with another), which leaves the row count unchanged so FinishRow never fires.
            pcall(function() IA.fire_completion_passes() end)
        elseif _sync_rot == 2 then
            -- BookSanity rolling sweep (reads each book's "Is Abs Correct"). The insert-triggered
            -- fast sweep is the prompt path; this is the backstop for missed events.
            pcall(function() IA.detect_correct_books() end)
        elseif _sync_rot == 3 then
            pcall(function() IA.sync_progress_state() end)
            -- Skill resync: if save-side level lags received item count (a dropped
            -- UpgradePlayer), retry the missing applies. Never over-grants.
            pcall(function() IA.resync_skill_state() end)
        else
            -- Attunement extensions + Fatigue countdown (arg = seconds since this group last ran).
            pcall(function() IA.apply_attunement(12) end)
            pcall(function() IA.apply_bag_capacity() end)
            pcall(function() IA.recover_orphaned_bag_books() end)
        end
        return false
    end)

    -- Trap clock: waits out a trap that arrived while loading, runs a Veil's hide and restore in
    -- chunks. Idle when no trap is live.
    gt_loop("traps", 250, function()
        local IA = package.loaded["AP/ItemApply"]
        if IA and IA.traps_tick then IA.traps_tick() end
        return false
    end)

    -- First-movement detection. At the title the previous save is still loaded, so GameSaveData
    -- reads stale (spurious milestone/level checks on a fresh New Game). Movement only becomes
    -- possible once the new save takes over in memory, so use it as the baseline-sync trigger.
    local title_pos = nil
    gt_loop("first_move", 500, function()
        local IA = package.loaded["AP/ItemApply"]
        if not IA then return false end
        if not IA._gameplay_active then return true end          -- exit on title return
        if IA._baseline_sync_done then return true end           -- already triggered
        if not IA._apply_safe then return false end              -- wait for world apply

        local player = FindFirstOf("BP_LibrarianCharacter_C")
        if not player or not player:IsValid() then return false end

        local pos
        pcall(function()
            local v = player:K2_GetActorLocation()
            pos = { x = v.X, y = v.Y, z = v.Z }
        end)
        if not pos then return false end

        if not title_pos then
            title_pos = pos
            log(("[gameplay] Snapshot title-state position (%.0f, %.0f, %.0f); waiting for first move"):format(
                pos.x, pos.y, pos.z))
            return false
        end

        local dx = pos.x - title_pos.x
        local dy = pos.y - title_pos.y
        local dz = pos.z - title_pos.z
        local dist2 = dx*dx + dy*dy + dz*dz
        if dist2 > 100 then  -- ~10 unreal units of movement (sqrt 100)
            log(("[gameplay] First movement detected (Δ=%.1f units) → running baseline sync"):format(
                math.sqrt(dist2)))
            IA._state_sig, IA._bundle_sig, IA._apply_sig = nil, nil, nil   -- a new world logs its first State again
            pcall(function() IA.run_baseline_sync() end)
            return true  -- one-shot, exit loop
        end
        return false
    end)
end

local function activate_gameplay(reason)
    -- Only activate when AP-connected; otherwise (vanilla / not connected) stay fully passive.
    -- The single gate every activation path (button / SelectedLevel / LoadMap) funnels through.
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient._slot_connected) then
        log(("activate_gameplay skipped — not connected (reason: %s)"):format(reason or "?"))
        return
    end
    log(("Activating gameplay (reason: %s)"):format(reason or "?"))
    lc_event("on_continue")  -- PRE_APPLY→GAMEPLAY
    if APClient.set_in_game then APClient:set_in_game(true) end
    local IA = package.loaded["AP/ItemApply"]
    if IA and IA.set_gameplay_active then IA.set_gameplay_active(true) end
    start_gameplay_loops()
end

local function deactivate_gameplay(reason)
    log(("Deactivating gameplay (reason: %s)"):format(reason or "?"))
    lc_event("on_returned_to_title")  -- → TITLE
    local APClient = package.loaded["AP/APClient"]
    if APClient and APClient.set_in_game then APClient:set_in_game(false) end
    local IA = package.loaded["AP/ItemApply"]
    if IA and IA.set_gameplay_active then IA.set_gameplay_active(false) end
    -- Reset the apply-gate guard so the next gameplay entry re-runs the gate. Without this, a
    -- second Continue skips set_apply_safe(true) and books never re-ward ("books visible, cases hidden").
    _gameplay_loops_started = false
end

-- SelectedLevel watcher (handles "Continue" path where no LoadMap fires).
-- BP_LibrarianGameInstance_C.SelectedLevel is -1 at title and >= 0 once the
-- player has picked a save. We poll once per second and activate/deactivate
-- on transitions.
local _prev_selected_level = -1
-- Load this run's save automatically once we know which slot it is.
--
-- The slot cannot be handed to the loader directly: LoadGameData is discarded by
-- the world rebuild, and there is no slot variable to set. What does work is the
-- path a player takes -- open the load menu, point it at a slot, confirm -- so
-- that is driven here. The menu flashing open is intentional; it shows the
-- player something is happening rather than the game appearing to hang.
--
-- Staged rather than done in one pass because the menu needs a moment to build
-- its slot widgets after the button press.
local TITLE_LOAD_BTN =
    "BndEvt__WBP_Title_Button_Load_K2Node_ComponentBoundEvent_2_OnButtonPressedEvent__DelegateSignature"
local TITLE_START_BTN =
    "BndEvt__TitleUMG_Button_StartGame_K2Node_ComponentBoundEvent_0_OnButtonPressedEvent__DelegateSignature"
local _autoload_stage = nil   -- nil | "opening"

-- HUD notification drain, on the game thread. Lives here rather than in AP/HUD.lua because
-- _gt_step_order is order-sensitive for warding and must stay auditable in one file; module-scope
-- steps always register before the start_gameplay_loops ones, so this cannot perturb that order.
if POLL_GT then gt_loop("hud_drain", 300, function()
    local H = package.loaded["AP/HUD"]
    if H and H._drain_one then H._drain_one() end
    return false
end) end   -- with the flag off, AP/HUD.lua keeps its own async drain; registering both halves DRAIN_MS

-- Does a book the run has not earned ever end up in the bag? Polled rather than hooked on purpose:
-- the skill's own functions register and never dispatch, so a hook-based answer could be a false
-- negative. From the bag a book can be shelved, and shelving is what fires row-completion checks --
-- so this is the question that decides whether the leak is cosmetic or reaches the multiworld.
-- Reports only on change, so a steady bag costs one array walk a second and says nothing.
local _magic_bag_last = -1
-- Insight re-ward: keep a locked book's ACTOR hidden while the skill shows its series.
--
-- Measured: with the skill up a warded book reads bHidden=false while its pile copy stays hidden,
-- so the reveal is the actor.
--
-- The book list is walked once per activation and only warded books of that series are kept
-- (about a dozen); walking all 3072 on a timer would hitch several times per use. `rehid` climbing
-- with `passes` would mean the skill re-shows continuously -- then hook its call, not poll faster.
-- Passes to keep guarding after the skill drops. The skill restores visibility on its way out, and
-- standing down the instant it ends leaves that last reveal uncaught -- seen in testing as a
-- split-second flash AFTER the effect expired.
local INSIGHT_GRACE = 15

local _insight = { idx = -1, books = nil, rehid = 0, passes = 0, grace = 0 }

gt_loop("insight_ward", 100, function()
    if not diag_on("MAGIC_WARD_INSIGHT_ACTOR") then return end
    local IA = package.loaded["AP/ItemApply"]
    -- Every mode, not just BookSanity. The reveal is the actor's own hidden flag, and books are
    -- hidden the same way whichever unlock mode warded them -- gating this on book-sanity left the
    -- two series modes exposed. _bh_book_is_warded already answers correctly in all of them.
    if not (IA and IA._apply_safe) then return end

    local sidx = -1
    pcall(function()
        -- This step runs inside the pawn-tick callback, so the per-frame wrapper is valid here.
        -- FindFirstOf scans the whole object array; at this loop's 100ms cadence that was a
        -- measurable steady cost for a pawn the tick already has in hand.
        local p = _G._librarian_tick_pawn
        if not (p and p:IsValid()) then p = FindFirstOf("BP_LibrarianCharacter_C") end
        if p and p:IsValid() then sidx = p:GetShowingSameTypeIdx() end
    end)

    if sidx == nil or sidx < 0 then
        -- Skill is down. Keep re-asserting through the grace window before letting go.
        if _insight.books and _insight.grace > 0 then
            _insight.grace = _insight.grace - 1
        else
            if _insight.idx >= 0 then
                log(("[magic] Insight ended (series %d): re-hid %d actor(s) over %d passes")
                    :format(_insight.idx, _insight.rehid, _insight.passes))
                _insight.idx, _insight.books = -1, nil
                _insight.rehid, _insight.passes = 0, 0
            end
            return
        end
    elseif sidx ~= _insight.idx then
        _insight.grace = INSIGHT_GRACE
        _insight.idx, _insight.rehid, _insight.passes = sidx, 0, 0
        local keep = {}
        pcall(function()
            local books = FindAllOf("BP_GrabbingBook_C")
            local n = 0
            if books then pcall(function() n = #books end) end
            -- The series' own volume count is how many there are to find, so the walk can stop
            -- early instead of running the whole library on every activation. Two full sets of
            -- book actors exist, so allow for the duplicate before giving up on an early exit.
            local want = (IA._asset_to_volumes and IA._asset_to_volumes[sidx] or 0) * 2
            for i = 1, math.min(n, 8000) do
                local b = books[i]
                local alive = false
                pcall(function() alive = b and b:IsValid() end)
                if alive and _bh_book_is_warded(b) == true then
                    local aidx
                    pcall(function()
                        local info = b.ItemInfo
                        if info then aidx = tonumber(info.AssetIdx) end
                    end)
                    if aidx == sidx then
                        keep[#keep + 1] = b
                        if want > 0 and #keep >= want then break end
                    end
                end
            end
        end)
        _insight.books = keep
        log(("[magic] Insight showing series %d -- guarding %d warded book(s)")
            :format(sidx, #keep))
    end

    -- Refresh the window on every pass the skill is up, not only on the edge: re-firing it on the
    -- SAME series while the previous grace is draining would otherwise inherit the leftover count
    -- and stand down early.
    if sidx and sidx >= 0 then _insight.grace = INSIGHT_GRACE end

    local list = _insight.books
    if not list then return end
    _insight.passes = _insight.passes + 1
    for i = 1, #list do
        local b = list[i]
        pcall(function()
            if b and b:IsValid() and b.bHidden == false then
                b:SetActorHiddenInGame(true)
                _insight.rehid = _insight.rehid + 1
            end
        end)
    end
end)

-- The bag guard always runs; MAGIC_LEAK_TRACE only switches its log line.
gt_loop("magic_bag_watch", 1000, function()
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._gameplay_active and IA._per_book_unlocks) then return false end
    -- Re-anchor the books we evicted, a second after the drop cleared the field. The rolling
    -- reconcile sweep gets there on its own, but a book dropped at the player's feet is the one
    -- most likely to be grabbed again before the cursor comes back around.
    if _bh.evicted and diag_on("MAGIC_WARD_CANBEGRAB") then
        local n = 0
        for i = 1, #_bh.evicted do
            local b = _bh.evicted[i]
            local ok = false; pcall(function() ok = b and b:IsValid() end)
            if ok and _bh_book_is_warded(b) == true then
                local a, has = nil, false
                pcall(function() a = b.AttachedActor end)
                pcall(function() has = a and a:IsValid() end)
                if not has then _bh.set_ward_attach(b, true); n = n + 1 end
            end
        end
    end
    local total, warded, example = 0, 0, nil
    pcall(function()
        local pawn = FindFirstOf("BP_LibrarianCharacter_C")
        if not (pawn and pawn:IsValid()) then return end
        local bag; pcall(function() bag = pawn.ItemBagComponent end)
        if not (bag and bag:IsValid()) then return end
        local items; pcall(function() items = bag.Items end)
        if not items then return end
        local n = 0; pcall(function() n = #items end)
        for i = 1, math.min(n, 32) do
            local it = items[i]
            if it and it:IsValid() then
                total = total + 1
                if _bh_book_is_warded(it) == true then
                    warded = warded + 1
                    if not example then local _, s = _bh_series(it); example = s end
                end
            end
        end
    end)
    if warded ~= _magic_bag_last or _magic_bag_dirty then
        _magic_bag_last = warded
        _magic_bag_dirty = false
        if diag_on("MAGIC_LEAK_TRACE") then
            log(("[magic] BAG items=%d warded=%d%s"):format(
                total, warded, example and (" e.g. " .. tostring(example)) or ""))
        end
    end
    if warded > 0 then _magic_evict_bag() end
    gt_drain_magic_reward()

    -- There used to be a settle window here that blocked slot writes while evicted books were in
    -- the air, because the layout hash was taken from where books currently sat and a book caught
    -- mid-fall would record positions no reload reproduces. The hash now keys on each book's own
    -- SpawnTransform, which does not move -- so a save taken mid-flight records exactly what a
    -- save taken at rest would, and there is nothing left to wait for.
    return false
end)




-- Telling live books from the inert copies in the resident test level is done by POSITION -- an
-- inert copy sits exactly at the world origin, a book in play never does. There is deliberately no
-- helper here for "the pawn's world", because using one to filter books is wrong and was written
-- twice: which world holds the live books depends on how the world was entered, and on a loaded
-- save they are NOT in the pawn's world. The pawn's world is published to _G purely so the load
-- can be identified in the log.




function _dev.restore_book_home(book)
    local alive = false
    pcall(function() alive = book and book:IsValid() end)
    if not alive then return false end
    -- A book whose spawn point is on a shelf goes to the floor in front of it instead, the spot it
    -- was moved to when revealed; its shelf spawn is exactly where it must not reappear.
    if diag_on("SHELF_BOOK_DROP") then
        local SD, IA = package.loaded["AP/ShelfDrop"], package.loaded["AP/ItemApply"]
        if SD and IA and SD.redirect_home(IA, book) == true then return true end
    end

    local t
    pcall(function() t = book.SpawnTransform end)
    if not t then return false end

    local hx, hy, hz
    pcall(function()
        local p = t.Translation
        if p then hx, hy, hz = p.X, p.Y, p.Z end
    end)
    -- An unfilled FTransform reads as the world origin, and no book belongs there. Writing it
    -- would pile every such book at 0,0,0 -- far worse than leaving it where it is.
    if not hx or (hx == 0 and hy == 0 and hz == 0) then return false end

    pcall(function() book:SetSimulate(false) end)

    -- The transform carries rotation and scale as well as position, so the book lands the way it
    -- was placed rather than at whatever angle it happened to stop rolling at. The out-parameter
    -- is a concrete FHitResult, which UE4SS can marshal -- unlike the wildcard row struct that
    -- kills the process; an empty table is enough to receive it.
    local ok = false
    -- The out table is pinned by UE4SS for good, so one is reused rather than a new one per call.
    local sweep = _bh.xform_out
    if not sweep then sweep = {}; _bh.xform_out = sweep end
    for k in pairs(sweep) do sweep[k] = nil end    -- starts empty each call, as a new table did
    pcall(function() ok = book:K2_SetActorTransform(t, false, sweep, true) and true or false end)
    if not ok then
        -- No out-parameter at all on this one, so it survives a marshalling failure above.
        pcall(function()
            local r = book:K2_GetActorRotation()
            ok = book:K2_TeleportTo(t.Translation, r) and true or false
        end)
    end

    -- Second layer, the pile copy: the game moves it to the actor, and a locked book's stays
    -- undrawn. Reported separately because the actor moving without it is exactly the
    -- half-restored state this is here to fix.
    local IA = package.loaded["AP/ItemApply"]
    local pile_ok, pile_why = false, "no ItemApply"
    if IA and IA.lever_pile_follow then pile_ok, pile_why = IA.lever_pile_follow(book) end

    return ok, hx, hy, hz, pile_ok, pile_why
end

-- Sends a book to its own home; used by the Recall Stone.
_G._librarian_restore_book_home = _dev.restore_book_home

-- The Recall Stone sends loose books home before the last 20 (AP/RecallStone); once a frame.
gt_loop("recall_stone", 1, function()
    if not diag_on("RECALL_STONE") then return true end
    local ok, RS = pcall(require, "AP/RecallStone")
    if ok and type(RS) == "table" then
        local okt, e = pcall(RS.tick)
        if not okt then print("[recall-stone] tick error: " .. tostring(e)) end
    end
    return false
end)




-- Register the magic hooks from module scope, not from the warding maintenance step.
--
-- They used to ride warding_maint, which only starts once the mod is connected and gameplay is
-- active. That meant loading a save just to look at something registered nothing, and every probe
-- stayed silent -- which reads identically to "the game never calls these", and produced exactly
-- that false negative once already. What the hooks observe is a property of the level, not the run.
gt_loop("magic_hook_reg", 2000, function()
    if _magic_hooks_attempted then return true end
    if not diag_on("BOOK_EVENT_HOOKS") then return true end
    pcall(try_register_magic_hooks)
    return _magic_hooks_attempted   -- latch off once they are on
end)

-- Deliberately NOT gated on the mod being connected or the world being apply-safe: the stone is a
-- fact about the level, not about the run, and gating it on gameplay meant it never ran at all for
-- someone who just loaded a save to look.
local _rs_tries = 0
gt_loop("find_recall_stone", 5000, function()
    if not diag_on("MAGIC_LEAK_TRACE") then return true end
    _rs_tries = _rs_tries + 1
    if _rs_tries > 12 then
        log("[magic] recall stone: not found after a minute of looking -- giving up")
        return true
    end

    -- The stone is BP_G01_Crystal_01 -- "TimeStone" internally, nothing in its class name says
    -- Recall. Ask for it directly rather than sifting every actor by name.
    local found = 0
    pcall(function()
        local all = FindAllOf("BP_G01_Crystal_01_C")
        if not all then return end
        local n = 0
        pcall(function() n = #all end)
        for i = 1, n do
            local a = all[i]
            if a and a:IsValid() then
                found = found + 1
                local nm, actived, ridx = "?", "?", "?"
                pcall(function() nm = a:GetFullName() end)
                pcall(function() actived = tostring(a.Actived) end)
                pcall(function() ridx = tostring(a.RespawnIdx) end)
                log(("[magic] recall stone PRESENT: Actived=%s RespawnIdx=%s %s")
                    :format(actived, ridx, nm))
                -- Which of its entry points actually exist on the instance. The interesting one is
                -- OnConfirmed_Event: if that is callable we can put every loose book back with one
                -- call instead of dropping books and waiting to see where they land.
                for _, fn in ipairs({ "Interact", "OnConfirmed_Event", "OnCanceled_Event",
                                      "ActiveTimeStone", "OnBookCaseNumChanged_Event" }) do
                    local present = false
                    pcall(function() present = type(a[fn]) ~= "nil" end)
                    log(("    %-28s %s"):format(fn, present and "callable" or "MISSING"))
                end
            end
        end
    end)
    if found == 0 then return false end   -- level may still be streaming; try again
    if diag_on("MAGIC_TEST_RECALL_STONE") then
        log("[magic] recall-stone test ARMED -- press F6 to fire it")
    end
    return true                            -- reported; this answers a yes/no question
end)

gt_loop("autoload", 500, function()
    local SI = package.loaded["AP/SaveIdentity"]
    local IA = package.loaded["AP/ItemApply"]
    local AC = package.loaded["AP/APClient"]
    if not (SI and IA and AC) then return false end

    -- Only from the title, only once, and only for a slot that is really there.
    if SI.autoload_done or IA._gameplay_active then return false end
    if not (AC._slot_connected and SI.slot) then return false end
    if SI.slot_exists(SI.slot, false) ~= true then return false end

    if _autoload_stage == nil then
        local title = FindFirstOf("WBP_Title_C")
        if not (title and title:IsValid()) then return false end
        local ok = pcall(function() title[TITLE_LOAD_BTN](title) end)
        log(("[save-id] auto-load: opening the load menu for slot %d (ok=%s)")
            :format(SI.slot, tostring(ok)))
        _autoload_stage = ok and "opening" or nil
        return false
    end

    if _autoload_stage == "opening" then
        local menu = FindFirstOf("WBP_SaveMenu_C")
        if not (menu and menu:IsValid()) then return false end   -- still building
        -- The menu reads its target from LoadSlotInfo; OnLoadSave takes no
        -- argument. SaveLoadMode has to say Load, or a never-opened menu can
        -- still be in Save mode.
        pcall(function() menu.SaveLoadMode = 1 end)
        pcall(function() menu:RefreshSlotList() end)
        local set = pcall(function()
            local ls = menu.LoadSlotInfo
            ls.SlotNum = SI.slot
            ls.AutoSave = false
        end)
        local ok = set and pcall(function() menu:OnLoadSave() end)
        log(("[save-id] auto-load: loading slot %d (set=%s load=%s)")
            :format(SI.slot, tostring(set), tostring(ok)))
        SI.autoload_done = true
        -- A loaded save DOES have history, so the baselines must read it again.
        SI.fresh_world = false
        _autoload_stage = nil
        return false
    end

    return false
end)

-- First connect to a seed leaves the player on the title with exactly one legal move, and nothing
-- saying so -- it reads as the mod having stalled. Press New Game for them, the same way auto-load
-- drives the load menu for a run that already has a save.
--
-- The failure this must never have is starting a new game over someone's run, so every condition is
-- the strict form. slot_resolved means the server has actually answered about this run's slot: until
-- then M.slot holds at most the local fallback and "no slot" only means "not yet told". start_enabled
-- is the title gating's own verdict, so this can never press a button the mod is holding disabled.
-- And it defers outright to auto-load, which owns the case where a save exists.
--
-- One shot, whether or not the press lands: a retry loop on this button risks starting twice, and a
-- press that silently fails leaves the player exactly where they are today, able to click it.
gt_loop("autonew", 500, function()
    local SI = package.loaded["AP/SaveIdentity"]
    local IA = package.loaded["AP/ItemApply"]
    local AC = package.loaded["AP/APClient"]
    if not (SI and IA and AC) then return false end
    if SI.disabled then return false end  -- vanilla: hands off, but a later connect re-arms this
    if SI.slots_full then return false end
    if SI.autonew_done or SI.autoload_done or IA._gameplay_active then return false end
    if not (AC._slot_connected and SI.slot_resolved and SI.start_enabled) then return false end
    -- No slot recorded at all: this seed has genuinely never been started. A run that HAS a record
    -- is left alone even when its save has gone missing, because the StartGame hook only arms the
    -- slot claim while SI.slot is nil -- auto-pressing there would build a world that never claims
    -- one. That case keeps today's behaviour: New Game is enabled and the player clicks it.
    if SI.slot ~= nil then return false end
    -- A record that only the server holds leaves SI.slot nil while its save is missing. Starting
    -- over erases that record, so the press has to be the player's own.
    if SI.save_missing then return false end

    local title = FindFirstOf("WBP_Title_C")
    if not (title and title:IsValid()) then return false end
    SI.autonew_done = true
    local ok = pcall(function() title[TITLE_START_BTN](title) end)
    log(("[save-id] auto-New Game: fresh run, no save to load (slot=%s) — pressed Start (ok=%s)")
        :format(tostring(SI.slot), tostring(ok)))
    return false
end)

-- Hold the player still until the world is actually ready.
--
-- The title screen used to do this: Continue and New Game stayed disabled until warding finished,
-- so nobody entered an unwarded world. Entering automatically took that guard away -- the player now
-- lands in the world as soon as the run is verified, seconds before the shelves are warded, free to
-- walk into books that are about to change under them.
--
-- The game's own pause menu stands in for it. Measured: it does not stop BP_LibrarianCharacter's
-- tick, so the warding we are waiting on continues normally behind the menu. Resume, Save and Load
-- are disabled while it waits, since each either lets the player out early or writes a save of a
-- half-warded world. Quit, Back, Options and How To Play stay live, and the wait is capped, so a
-- readiness signal that never arrives cannot trap anyone in here.
--
-- A New Game started with no save up at the title plays the game's opening first: the title world
-- becomes the game world in place, and the character waits at the world origin, not in control,
-- until the game places it at the library entrance about 45 s after Start. The hold waits for that
-- placement, so the menu does not sit over the opening. A New Game started with a save up at the
-- title reloads the library instead and the player is in control at the entrance at once, so the
-- hold starts from the load there, as it does for a Continue. Checked every tick.
local _pause_gate = { shown = false, done = false, waited = 0 }

--- Is the player in the library (New Game)? The character stands away from the world origin, or
--- the first-move watcher has seen it move. Read from the same character the watcher reads: during
--- the opening the ticking pawn already stands away from the origin while this one waits there.
_pause_gate.placed = function(IA)
    if IA._baseline_sync_done == true then return true end
    local away = false
    pcall(function()
        local l = FindFirstOf("BP_LibrarianCharacter_C"):K2_GetActorLocation()
        away = math.abs(l.X) > 50 or math.abs(l.Y) > 50
    end)
    return away
end

--- Enable/disable the three buttons that would let the player out or save mid-ward. Returns false
--- when the widget is not up yet, which is also how the gate knows the menu has not appeared.
_pause_gate.apply = function(pawn, enable)
    local w
    pcall(function() w = pawn.PasueMenuWidget end)   -- the game's own spelling, not a typo here
    if not (w and w:IsValid()) then w = FindFirstOf("WBP_PauseMenu_C") end
    if not (w and w:IsValid()) then return false end
    for _, name in ipairs({ "Button_Resume", "Button_Save", "Button_Load" }) do
        pcall(function() set_button_enabled(w[name], enable, name) end)
    end
    return true
end

gt_loop("ready_gate", 0, function()
    local IA = package.loaded["AP/ItemApply"]
    local SI = package.loaded["AP/SaveIdentity"]
    if not (IA and SI) then return false end
    if SI.disabled then return false end  -- vanilla: holds nobody, but a later connect re-arms this
    if not IA._gameplay_active then
        -- Left the world: the next one starts from a clean state. The state fields are cleared in
        -- place, so the functions kept on the same table (placed, apply) stay with it.
        local g = _pause_gate
        g.shown, g.done, g.waited = false, false, 0
        g.since, g.reassert, g.new_game, g.opening_said = nil, nil, nil, nil
        IA._hold_active = false
        return false
    end
    if _pause_gate.done then IA._hold_active = false; return false end

    local pawn = _G._librarian_tick_pawn
    if not (pawn and pawn:IsValid()) then pawn = FindFirstOf("BP_LibrarianCharacter_C") end
    if not (pawn and pawn:IsValid()) then return false end

    -- The same drain predicate claim_slot and the pre-apply settle use, plus the bookcase settle,
    -- plus pre-apply's own completion where it is running. That last clause is not redundant:
    -- measured, the drain went quiet 1.5s before _pre_apply_complete was set, and releasing on the
    -- drain alone handed the player those 1.5s early -- the beat of freedom testers noticed.
    -- Locked books are hidden by the ward flush itself (the pile lever); when the game rebuilds its
    -- piles after that flush, the lever's fast lap has to finish too, or locked books would show
    -- for a moment once the hold lifts. Not waited for while the save may not be warded at all.
    local lever_done = (not IA.lever_ready) or IA.lever_ready() or not ward_allowed()

    local ready = IA._apply_safe and IA._ward_settled
        and not IA._flush_in_progress
        and (not IA._pump_idle or IA._pump_idle())
        and (not IA._allow_pre_apply or IA._pre_apply_complete)
        and lever_done

    if not _pause_gate.shown then
        -- Already ready on arrival (a quick world, or a reload into a warded one): never show it.
        if ready then _pause_gate.done = true; return false end
        -- The game's New Game opening: the player is not in the library yet (see above).
        -- Noted on the first pass: SI.fresh_world is cleared again mid-opening, once the save data
        -- reads as a fresh world, long before the player is placed.
        if SI.fresh_world then _pause_gate.new_game = true end
        if _pause_gate.new_game and not _pause_gate.placed(IA) then
            if not _pause_gate.opening_said then
                _pause_gate.opening_said = true
                log("[ready-gate] the game's opening is playing; holding the player once it places them")
            end
            return false
        end
        pcall(function() pawn:SetPauseMenuVisible(true) end)
        -- Only latch once the widget is really up; on the first frames of a world it may not be
        -- spawned yet, and latching early would leave the buttons live behind a menu we think we own.
        if not _pause_gate.apply(pawn, false) then return false end
        _pause_gate.shown = true
        _pause_gate.since, _pause_gate.reassert = _gt_clock_ms, _gt_clock_ms
        IA._hold_active = true
        log("[ready-gate] world not ready — holding the player in the pause menu")
        return false
    end

    -- The opening moved the character back to the origin after the hold went up: let it play.
    if _pause_gate.new_game and not _pause_gate.placed(IA) then
        _pause_gate.shown, IA._hold_active = false, false
        _pause_gate.apply(pawn, true)
        pcall(function() pawn:SetPauseMenuVisible(false) end)
        log("[ready-gate] the game's opening started; hold lifted until it places the player")
        return false
    end

    _pause_gate.waited = _gt_clock_ms - (_pause_gate.since or _gt_clock_ms)
    local timed_out = _pause_gate.waited >= 60000
    if ready or timed_out then
        _pause_gate.done = true
        IA._hold_active = false
        _pause_gate.apply(pawn, true)    -- re-enable BEFORE releasing, never leave them dead
        pcall(function() pawn:SetPauseMenuVisible(false) end)
        log(("[ready-gate] released after %.1fs (%s)"):format(
            _pause_gate.waited / 1000, timed_out and "TIMEOUT — world may still be warding" or "world ready"))
        return false
    end
    -- Re-assert four times a second: the menu rebuilds its buttons when it is shown or navigated
    -- back to.
    if _gt_clock_ms - (_pause_gate.reassert or 0) >= 250 then
        _pause_gate.reassert = _gt_clock_ms
        _pause_gate.apply(pawn, false)
    end
    return false
end)

-- Keep the library out of sight until its locked books are hidden.
--
-- Entering a world shows the library before the locked books can be hidden: a Continue or a New
-- Game over a save lifts the game's loading screen about half a second after the game builds its
-- book piles, while the first ward flush needs a few more seconds to lock every book; a New Game
-- with the opening shows the whole book heap from Start. The pause hold keeps the player still
-- but does not hide the world behind it. So from the moment the world becomes gameplay until the
-- pile lever is ready, the 3D view is faded to black with the camera's own fade (the loading
-- screen, the pause menu and the HUD are drawn over it), set again every tick so that no fade of
-- the game's own can lift it early; then it fades back in over half a second. Once
-- per world. Capped, so a lever that never becomes ready cannot leave anyone on a black screen.
-- Only in the hidden book look: in the stacks look locked books are meant to be seen.
gt_loop("world_cover", 0, function()
    local IA = package.loaded["AP/ItemApply"]
    local SI = package.loaded["AP/SaveIdentity"]
    if not (IA and SI) then return false end
    local cv = IA._cover
    if not cv then
        cv = { epoch = nil, done = false, since = nil, CAP_MS = 20000, FADE_S = 0.5,
               BLACK = { R = 0.0, G = 0.0, B = 0.0, A = 1.0 } }
        IA._cover = cv
    end
    local ep = IA._world_epoch or 0
    if cv.epoch ~= ep then cv.epoch, cv.done, cv.since, cv.no_pcm_said = ep, false, nil, false end

    -- The player's camera manager: through the character's controller, or, while the game's opening
    -- has not handed the character to the player yet, through the first local player controller.
    local pcm
    pcall(function()
        local pawn = _G._librarian_tick_pawn
        if not (pawn and pawn:IsValid()) then pawn = FindFirstOf("BP_LibrarianCharacter_C") end
        local m
        pcall(function() m = pawn.Controller.PlayerCameraManager end)
        if not (m and m:IsValid()) then
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            m = gs:GetPlayerCameraManager(pawn, 0)
        end
        if m and m:IsValid() then pcm = m end
    end)

    -- Covered from the moment the world becomes gameplay, without waiting for the save's identity
    -- check (that passes only once the books are populated, seconds into the world); a world found
    -- to belong to another run is never warded, so it is not covered either.
    local want = not SI.disabled and IA._gameplay_active == true and IA._slot_data ~= nil
        and IA.lever_on ~= nil and IA.lever_on() and SI.verdict ~= SI.REJECTED
    if IA._cover_up and (cv.done or not want) then
        -- left a world or the run stopped warding while covered: give the view back at once
        if pcm then pcall(function() pcm:StopCameraFade() end) end
        IA._cover_up = false
        log("[world-cover] lifted: the world is no longer warded")
        return false
    end
    if cv.done or not want then return false end

    local ready = IA.lever_ready == nil or IA.lever_ready()
    local waited = cv.since and (_gt_clock_ms - cv.since) or 0
    if ready or waited >= cv.CAP_MS then
        cv.done = true
        if IA._cover_up then
            if pcm then
                pcall(function() pcm:StartCameraFade(1.0, 0.0, cv.FADE_S, cv.BLACK, false, false) end)
            end
            IA._cover_up = false
            if ready then
                log(("[world-cover] library shown after %.1fs (locked books hidden)"):format(waited / 1000))
            else
                log(("[world-cover] TIMEOUT after %.1fs: locked books not confirmed hidden; showing the library anyway")
                    :format(waited / 1000))
            end
        end
        return false
    end
    if not pcm then
        if not cv.no_pcm_said then
            cv.no_pcm_said = true
            log("[world-cover] waiting: no camera to cover yet")
        end
        return false
    end
    if pcall(function() pcm:SetManualCameraFade(1.0, cv.BLACK, false) end) then
        cv.since = cv.since or _gt_clock_ms        -- the cap counts from this world's first black frame
        if not IA._cover_up then
            IA._cover_up = true
            log("[world-cover] library covered until its locked books are hidden")
        end
    end
    return false
end)

-- Claim a save slot for a fresh run. Module scope, not inside the gameplay
-- loops, because it has to survive the New Game world transition. Waits for the
-- first ward pass to drain so the claimed save contains a fully applied world,
-- and never picks a slot it could not confirm empty.
gt_loop("claim_slot", 1000, function()
    -- Reached via package.loaded: this runs above the module requires.
    local SI = package.loaded["AP/SaveIdentity"]
    if not (SI and SI.pending_fresh) then return false end

    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._gameplay_active and IA._apply_safe) then return false end
    -- Same drain predicate the pre-apply settle uses: warding finished writing.
    if IA._flush_in_progress then return false end
    if IA._pump_idle and not IA._pump_idle() then return false end

    local slot = SI.first_free_slot()
    if not slot then
        -- Normally caught at connect time; this is the world that got away (a slot filled between
        -- connecting and settling, or a probe that could not answer then). Same refusal, and the
        -- connection goes with it so nothing from this unsaved world is sent.
        SI.pending_fresh = false
        log(("[save-id] no free slot in %d-%d — cannot claim"):format(SI.SLOT_MIN, SI.SLOT_MAX))
        SI.refuse_slots_full("claim")
        local AC0 = package.loaded["AP/APClient"]
        if AC0 then gt_defer(50, function() AC0:disconnect("no free AP save slot") end) end
        return false
    end

    -- Verified by causation: we watched this world start from New Game.
    SI.mark_fresh_verified()
    local ok_gate, why = SI.can_force_save(slot)
    if not ok_gate then
        log(("[save-id] claim held off: %s"):format(tostring(why)))
        return false
    end

    local gi = find_game_instance()
    if not gi then return false end
    local wrote = pcall(function() gi:SaveGameData(slot, false) end)
    if not wrote then
        log("[save-id] SaveGameData failed — will retry")
        return false
    end

    SI.pending_fresh = false
    SI.slot, SI.slot_source = slot, "claimed"
    SI.write_local(SI.seed, SI.ap_slot, slot)
    local AC = package.loaded["AP/APClient"]
    if AC and SI.storage_key then pcall(function() AC:storage_write(SI.storage_key, slot) end) end
    local fp = SI.record_layout()
    log(("[save-id] claimed slot %d for this run (layout=%s)"):format(slot, tostring(fp)))
    pcall(function()
        local H = package.loaded["AP/HUD"]
        if H then H.notify(("AP: this run is saved to slot %d — load that slot to continue it."):format(slot), 30.0) end
    end)
    return false
end)

-- STATE snapshot every five minutes while connected (AP/statelog.lua builds the sentence).
gt_loop("state_log", 1000, function()
    local RL = package.loaded["AP/runlog"]
    local AC = package.loaded["AP/APClient"]
    if RL and AC and AC._slot_connected then RL.tick_snapshot() end
    return false
end)

gt_loop("selected_level", 1000, function()
    local gi = FindFirstOf("BP_LibrarianGameInstance_C")
    if not gi or not gi:IsValid() then return false end
    local selected = -1
    pcall(function() selected = gi.SelectedLevel or -1 end)
    if selected ~= _prev_selected_level then
        if _prev_selected_level < 0 and selected >= 0 then
            log(("SelectedLevel transition: -1 → %d (Continue or save load)"):format(selected))
            local RL = package.loaded["AP/runlog"]
            if RL then RL.event("INFO", "state", ("Save selected (level %s)"):format(tostring(selected))) end
            activate_gameplay("SelectedLevel >= 0")
        elseif _prev_selected_level >= 0 and selected < 0 then
            log(("SelectedLevel transition: %d → -1 (returned to title)"):format(_prev_selected_level))
            local RL = package.loaded["AP/runlog"]
            if RL then RL.event("INFO", "state", "Returned to the title screen") end
            deactivate_gameplay("SelectedLevel = -1")
        end
        _prev_selected_level = selected
    end
    return false
end)

-- LoadMap PRE-hook: fires as UEngine::LoadMap begins, BEFORE the old world is torn down -- the only
-- signal that LEADS the world-free on every transition (New Game, Continue, quit-to-title, and the
-- forced connect-time reload). Disarm the cross-frame warding resume here: the L1 (book-flush)
-- resume closure captured the OLD world's actor array, and firing it after the
-- free is a native access violation pcall can't catch. The epoch guard and the 1Hz SelectedLevel
-- watcher both LAG the free (the epoch only bumps on M01 ENTRY via reset_hism_state; apply_safe drops
-- ~1s later on the watcher), so those guards miss the leave side -- this closes it. Runs on the game
-- thread (LoadMap is game-thread), so clearing these here is not a cross-thread write.
RegisterLoadMapPreHook(function()
    local IA = package.loaded["AP/ItemApply"]
    if IA then
        IA._l1_resume = nil
        pcall(function() IA.set_apply_safe(false) end)
    end
end)

RegisterLoadMapPostHook(function(Engine, World)
    local lvlname = "<unknown>"
    pcall(function() lvlname = World:get():GetFullName() end)
    log("LoadMap post: " .. lvlname)

    -- Determine in_gameplay. GameSaveData/LibrarianGameMode are non-null even at the title, so
    -- the reliable signal is the 2nd+ M01 LoadMap; SelectedLevel >= 0 is a secondary positive.
    local in_gameplay = false
    if lvlname:find("PL_M01", 1, true) then
        m01_load_count = m01_load_count + 1
        local gi = FindFirstOf("BP_LibrarianGameInstance_C")
        local selected = -1
        if gi and gi:IsValid() then
            pcall(function() selected = gi.SelectedLevel or -1 end)
        end
        if (selected and selected >= 0) or m01_load_count >= 2 then
            in_gameplay = true
        end
        -- The player chose Back to Title: this load is the title screen. SelectedLevel stays set
        -- and the load count is past the first, so without this the title would count as
        -- gameplay, and the next Continue would enter its world with no pause hold.
        local to_title = _bh.to_title == true
        _bh.to_title = nil
        if to_title then in_gameplay = false end
        log(("(M01 LoadMap #%d, SelectedLevel=%s → in_gameplay=%s%s%s)"):format(
            m01_load_count, tostring(selected), tostring(in_gameplay),
            to_title and " [Back to Title]" or "",
            is_our_forced_reload and " [forced reload, count suppressed]" or ""))
        if to_title then
            deactivate_gameplay("Back to Title")
            -- The player went to the title on purpose: leave Continue and New Game to them, rather
            -- than loading the run straight back in.
            local SIt = package.loaded["AP/SaveIdentity"]
            if SIt then SIt.autoload_done, SIt.autonew_done = true, true end
        end

        -- Fresh world -> reset HISM mapping state (captured transforms refer to the old world).
        local IA = package.loaded["AP/ItemApply"]
        if IA and IA.reset_hism_state then IA.reset_hism_state() end

        -- The identity verdict describes the world that just went away. Clear it
        -- so the incoming one is judged on its own -- otherwise verifying the
        -- run's own save would go on vouching for whatever is loaded next.
        local SIw = package.loaded["AP/SaveIdentity"]
        -- Read before the reset: it is what says whether this world's checks were
        -- being held, and reset_world clears it.
        local left_unverified = (not SIw) or SIw.verdict ~= SIw.VERIFIED
        if SIw then SIw.reset_world() end

        -- Every detector dedupes on what it has already seen, and marks a
        -- location seen whether or not its check actually sent. Held checks in a
        -- world we then leave would otherwise be lost for good: the location
        -- stays flagged and is never re-examined where it does count. Rows,
        -- sections, floors and milestones have the same shape as books here.
        if IA then
            IA._books_correct_seen = {}
            IA._dcb_books, IA._dcb_cursor = nil, 0
            if left_unverified and IA.clear_check_dedupe then
                log("[save-id] leaving an unverified world → re-arming check detection")
                pcall(IA.clear_check_dedupe)
            end
        end

        -- The ward anchor records and the evicted-book list name the old world's actors, as
        -- ItemApply's _books_warded does. A stale anchor record could let set_ward_attach strip a
        -- real attachment off a book of the same name the player shelves in the new world.
        _bh.anchored = {}
        _bh.evicted = nil

        -- Re-arm the apply-gate for this fresh world. Menu->Continue reloads M01 but never calls
        -- deactivate_gameplay, so without this reset the gate never re-runs and warding indexes 0
        -- bookcases ("books visible, cases hidden"). Mirrors deactivate_gameplay.
        if IA and IA.set_apply_safe then pcall(function() IA.set_apply_safe(false) end) end
        _gameplay_loops_started = false

        -- Tell the connection-menu LoopAsync that M01 is loaded — its
        -- initial show should now fire on the M01 ModActor.
        _G._librarian_menu_m01_loaded = true
    end

    -- Defer-register BP-path hooks now that the BP class is (probably) loaded.
    if register_bp_hooks_once then register_bp_hooks_once() end

    -- New Game / save-reload path: explicit LoadMap fired the gameplay
    -- transition. Activate via the shared function (idempotent with the
    -- SelectedLevel watcher above).
    if in_gameplay then
        activate_gameplay("LoadMap → in_gameplay")
    else
        -- Title path: an M01 load with the player still at the menu. Kick off
        -- the apply-gate retry loop so warding runs while they wait; Continue /
        -- Start stay disabled until _pre_apply_complete.
        local IA = package.loaded["AP/ItemApply"]
        if IA and IA._allow_pre_apply and lvlname:find("PL_M01", 1, true) then
            log("LoadMap (post-connect title) → start pre-apply loops")
            start_gameplay_loops()
        end
    end

end)

-- ============================================================
-- HOOK: Upgrade flow
-- ============================================================
RegisterHook("/Script/Librarian.LibrarianCharacter:UpgradePlayer", function(self, ability)
    if not diag_on("NAMED_HOOKS") then return end
    local idx
    pcall(function() idx = ability:get() end)
    log((">> UpgradePlayer    ability=%s (%s)"):format(tostring(idx), ability_name(idx or -1)))

    -- Don't echo AP-delivered grants back as location checks (ItemApply._ap_grant is set
    -- true around AP-driven UpgradePlayer calls).
    do
        local IA = package.loaded["AP/ItemApply"]
        if IA and IA._ap_grant then return end
    end
    if _ap_grant then return end

    -- Minor Magic chest openings (idx 0/1/2/4) -> AP chest location check; native grant proceeds.
    -- Major Magic point-spends (idx 3/5/6/7/8) fall through the table miss.
    local loc = AP_CHEST_LOC_BY_ABILITY[idx]
    if loc then
        log(("[AP] queueing chest-open check id=%d (ability=%d %s)"):format(
            loc, idx, ability_name(idx)))
        -- Through ItemApply, which keeps a refused chest check and retries it.
        local IA = package.loaded["AP/ItemApply"]
        if IA and IA.send_chest_check then IA.send_chest_check(loc) else ap_send_check(loc) end
    end
end)

-- Book capacity: the game pushes the live carry max to the HUD via SetHandingMaxNum on every
-- change (bag upgrade, reload, item pickup). Capture it so ItemApply.apply_bag_capacity reads the
-- real capacity and grants up to its target instead of guessing what the save restored.
-- Shelving a book is the moment its check becomes due. Without an event the
-- rolling scan can take ~20s to reach it, which reads as the mod not working.
-- Two sources because either alone could be missed: the HUD counter update and
-- the game manager's own insert call.
--- Shelving a book is when its check becomes due, but the counters that report
--- it also move while the world streams and the connect item dump runs -- and a
--- full actor walk there reads half-built books, which is a native access
--- violation pcall cannot catch.
---
--- So this only ASKS for a full scan; the periodic pass runs it from the game
--- thread at a moment already known to be safe. Latency drops from a full
--- ~20s cursor wrap to one tick, without adding a scan on an unsafe path.
local function on_book_shelved(which, inserted)
    local IA = package.loaded["AP/ItemApply"]
    if not IA then return end
    if not (IA._gameplay_active and IA._apply_safe) then return end
    -- Row completions, every mode. FinishRow announces a row the FIRST time the count goes up,
    -- so a swap -- pull a finished series off a shelf, refill it with another -- announces
    -- nothing at all, and the check waited on the 12s rotation backstop. That reads as broken,
    -- and it is the normal loop for anyone playing with only_unward_shelfable_books off.
    -- Arming the flag here puts a swap on the same 500ms path as a first-time row.
    --
    -- Inserts only: a row can only complete when a book goes onto a shelf. The shelved-count
    -- hook also fires on pickups, and arming there ran the full bookcase walk at 2Hz for
    -- walking around, which is the hitch the rotation was split up to avoid.
    if inserted then IA._row_check_pending = true end
    -- by_count counts correctly shelved books from the same sweep BookSanity uses, so a
    -- shelving event has to arm it there too or the count never moves.
    if IA._per_book_checks or IA._check_by_count then
        IA.request_full_book_scan()
    end
end

RegisterHook("/Script/Librarian.LibrarianPlayerInfo:SetCurrentBookNum", function(_, n)
    on_book_shelved("shelved-count changed")
end)

RegisterHook("/Script/Librarian.GameManager:BookInserted", function()
    on_book_shelved("book inserted", true)
end)

RegisterHook("/Script/Librarian.LibrarianPlayerInfo:SetHandingMaxNum", function(_, maxBookNum)
    local IA = package.loaded["AP/ItemApply"]
    if not IA then return end
    pcall(function() IA._bag_live_max = maxBookNum:get() end)
end)

RegisterHook("/Script/Librarian.LibrarianCharacter:UpgradePlayerBP", function(self, ability, levelNum)
    local idx, lvl
    pcall(function() idx = ability:get() end)
    pcall(function() lvl = levelNum:get() end)
    log((">> UpgradePlayerBP  ability=%s (%s)  level=%s"):format(
        tostring(idx), ability_name(idx or -1), tostring(lvl)))
end)

-- ============================================================
-- HOOK: Save/Load probes (verify SaveGameName redirect lands)
-- ============================================================
-- Read-only diagnostics. UE4SS hook callbacks always get `self` first (even static UFunctions),
-- then params; param accessors return wrappers, FString needs :ToString().
local function fstring_to_str(p)
    if not p then return "<nil>" end
    local v
    pcall(function() v = p:get() end)
    if not v then return "<getfail>" end
    local s
    pcall(function() s = v:ToString() end)
    if not s then pcall(function() s = tostring(v) end) end
    return tostring(s or "<?>")
end

-- Record the world layout whenever the game saves. A save captures the world at
-- that instant, so this is what a later load of that slot must reproduce.
-- Autosaves fire StartSaveProgress and no SaveGameData; manual saves the
-- reverse, so both are needed to catch every save.
--- The game's own saves go to its own slots, so without mirroring, this run's
--- slot falls behind whatever the player did since they last saved there by
--- hand -- and then no longer matches the layout we recorded, which reads as the
--- wrong save. Every save the game makes is therefore mirrored into our slot.
---
--- Deferred rather than done here: this fires ~1s BEFORE the game writes, so
--- saving now would race it. The mirror step below waits for that write to land.
--- The game saves into its own slots, so without mirroring this run's slot falls
--- behind whatever was played since the last manual save there -- and then stops
--- matching the recorded layout, which reads as the wrong save.
---
--- Only requests the copy: this fires shortly BEFORE the game writes, so saving
--- here would race it. The mirror step waits for that write to land.
local function record_layout_on_save(which)
    local SI = package.loaded["AP/SaveIdentity"]
    if not (SI and SI.slot and SI.verdict == SI.VERIFIED) then return end
    -- Our own mirror writes come back through this same hook, and treating one
    -- as a fresh save request makes the mirror re-trigger itself forever.
    if SI.mirroring then return end
    SI.mirror_pending = which or "save"
end


-- /Script/Engine.GameplayStatics:SaveGameToSlot(SaveGameObject, SlotName, UserIndex)
RegisterHook("/Script/Engine.GameplayStatics:SaveGameToSlot", function(self, _save, slot_param, _user)
    log(("[AP][save-probe] GameplayStatics.SaveGameToSlot SlotName='%s'"):format(fstring_to_str(slot_param)))
end)

-- /Script/Engine.GameplayStatics:LoadGameFromSlot(SlotName, UserIndex) → USaveGame*
RegisterHook("/Script/Engine.GameplayStatics:LoadGameFromSlot", function(self, slot_param, _user)
    log(("[AP][save-probe] GameplayStatics.LoadGameFromSlot SlotName='%s'"):format(fstring_to_str(slot_param)))
end)

-- /Script/Engine.GameplayStatics:DoesSaveGameExist(SlotName, UserIndex) → bool
RegisterHook("/Script/Engine.GameplayStatics:DoesSaveGameExist", function(self, slot_param, _user)
    local sn = fstring_to_str(slot_param)
    if _bh._probe_exist ~= sn then
        _bh._probe_exist = sn
        log(("[AP][save-probe] GameplayStatics.DoesSaveGameExist SlotName='%s'"):format(sn))
    end
end)

-- /Script/Librarian.LibrarianGameInstanceBase:SaveGameData(saveSlotNum)
-- Deleting a save is only offered in the SAVE menu. A player clearing an old AP run before
-- starting a new one therefore has to load a world first, or go digging in AppData -- for the one
-- operation they most want to do from the title screen.
--
-- So offer it in the Load menu too, by calling the menu's own DeleteSave rather than deleting
-- anything ourselves. Measured: DeleteSave raises the confirmation dialog and OnDeleteSave runs
-- when it is accepted (0.9s apart while the dialog was read), so going through it inherits the
-- guard. A right-click must never destroy an AP save on its own -- those cannot be recovered.
--
-- The click is only observed, never interpreted here: the pre-hook sets a scalar, and the work
-- happens a frame later off a fresh lookup. The BP sets IsRightClick during its own execution, so
-- the flag cannot be read until after that, and holding a widget wrapper across frames is the
-- stale-handle hazard that has already cost a crash hunt.
gt_loop("load_delete_hooks", 2000, function()
    if _G._librarian_slot_hook_done then return true end
    local slot = FindFirstOf("WBP_SaveSlot_C")
    if not (slot and slot:IsValid()) then return false end   -- only exists while a slot list is up
    _G._librarian_slot_hook_done = true
    local cls = "?"
    pcall(function() cls = slot:GetClass():GetFullName() end)
    local pkg = tostring(cls):match("(/Game/[%w_/]+%.[%w_]+)_C")
    if not pkg then
        log(("[save-delete] could not derive a class path from %s; Load-menu delete unavailable")
            :format(tostring(cls)))
        return true
    end
    local path = pkg .. "_C:OnMouseButtonDown"
    local ok, err = pcall(function()
        RegisterHook(path, function(self, geometry, mouse)
            -- IsRightClick is set and cleared inside the Blueprint's own execution, so reading it a
            -- frame later always finds false. Take the button from the event instead, and the slot
            -- number from the widget as a plain value -- never the widget itself, which must not be
            -- held across frames.
            -- Every call here IS a right-click. Measured: three right-clicks produced three calls
            -- and a left-click produced none, because Button_Slot's own pressed-event delegate
            -- consumes the left button before it reaches the widget's OnMouseButtonDown. So the
            -- button never has to be decoded -- which is just as well, since the event param reads
            -- as opaque userdata and every property path into it returned nil.
            --
            -- Only the slot NUMBER is kept, as a plain value. The widget itself must not be held
            -- across frames.
            local slotn
            pcall(function() slotn = tonumber(self:get().CurrentSlotIdx.SlotNum) end)
            _G._librarian_slot_num = slotn
            _G._librarian_slot_rclick = true
        end)
    end)
    log(("[save-delete] hook %s %s"):format(path, ok and "registered" or ("FAILED: " .. tostring(err))))
    return true
end)

-- Drain: one frame after a slot was clicked, decide whether it was a right-click in the Load menu
-- and, if so, hand it to the menu's own delete.
gt_loop("load_delete_drain", 100, function()
    if not _G._librarian_slot_rclick then return false end
    _G._librarian_slot_rclick = false
    pcall(function()
        local menu = FindFirstOf("WBP_SaveMenu_C")
        local mode, n, hit = nil, 0, nil
        if menu and menu:IsValid() then
            -- 1 is Load; the auto-load path sets it to that for the same reason. In Save mode the
            -- game already offers this, so leave that alone rather than firing it twice.
            pcall(function() mode = tonumber(menu.SaveLoadMode) end)
            local widgets
            pcall(function() widgets = menu.SaveSlotWidgets end)
            if widgets then pcall(function() n = #widgets end) end
            -- Match on the slot NUMBER captured at click time, not on a stored widget.
            local want = _G._librarian_slot_num
            for i = 1, n do
                local w = widgets[i]
                if w and w:IsValid() and want then
                    local sn
                    pcall(function() sn = tonumber(w.CurrentSlotIdx.SlotNum) end)
                    if sn == want then hit = w break end
                end
            end
        end
        -- Report every click, not just the ones that act. A drain that only logs on success is
        -- indistinguishable from one that never ran, which has already wasted two test rounds here.
        local fired = false
        if hit and mode == 1 then
            -- DeleteSave returns cleanly in Load mode but raises no dialog, so it gates on
            -- SaveLoadMode itself. Flip to Save for the duration of the call and put it straight
            -- back: the mode is restored before anything else can read it, and leaving it on Save
            -- would turn the next slot click into an overwrite, which is far worse than the
            -- inconvenience this fixes.
            pcall(function() menu.SaveLoadMode = 0 end)
            fired = pcall(function() menu:DeleteSave(hit) end)
            pcall(function() menu.SaveLoadMode = 1 end)
            local back
            pcall(function() back = tonumber(menu.SaveLoadMode) end)
            if back ~= 1 then
                log(("[save-delete] WARNING: mode did not restore (now %s) -- forcing Load")
                    :format(tostring(back)))
                pcall(function() menu.SaveLoadMode = 1 end)
            end
        end
        log(("[save-delete] right-click on slot %s (mode=%s, %d slots) -> %s")
            :format(tostring(_G._librarian_slot_num), tostring(mode), n,
                (mode ~= 1 and "not the Load menu, left to the game")
                    or (not hit and "slot widget not found")
                    or ("DeleteSave ok=" .. tostring(fired))))
    end)
    return false
end)

-- Deleting a save in-game clears our record of it too, so nobody has to go and edit
-- LibrarianAP_slots.txt by hand. POST-hook: act only once the deletion has actually run.
--
-- Clearing SI.slot is what makes the delete stick. Both mirror paths write to that slot -- the quit
-- mirror and the 2s timer -- and with it still set, quitting rewrote the file the player had just
-- deleted. mirror_now bails on a nil slot and can_force_save answers "no slot claimed", so dropping
-- it silences both.
--
-- The server key matters as much as the local line. It is authoritative on reconnect, so leaving it
-- pointing at a deleted save is the state the 1.1.2 hotfix existed to dig people out of: auto-load
-- waiting forever for a save that is not there. -1 is the sentinel the storage handler already
-- reads as "never claimed", after which auto-New-Game starts a fresh run and claim_slot writes a
-- new slot, server value and fingerprint.
-- Single (pre) hook, deliberately. The pre+post form was tried and the post callback never fired,
-- so the cleanup silently did nothing while looking correct. Running just before the deletion is
-- fine here: the player has already confirmed by this point (DeleteSave raises the dialog and
-- OnDeleteSave, which precedes this, is the confirm handler), and the worst case of a failed
-- deletion is a dropped record the next claim rebuilds.
RegisterHook("/Script/Librarian.LibrarianGameInstanceBase:DeleteGameData",
    function(self, mapIdx, deleteSlotNum, isAuto)
        local slot, auto
        pcall(function() slot = tonumber(deleteSlotNum:get()) end)
        pcall(function() auto = isAuto:get() and true or false end)
        if not slot or auto then return end            -- autosaves are never ours
        local SI = package.loaded["AP/SaveIdentity"]
        if not SI then return end
        if slot < SI.SLOT_MIN or slot > SI.SLOT_MAX then return end   -- a player's own save; leave it

        -- Deliberately NOT gated on SI.disabled. Vanilla is exactly when this runs: the game will
        -- not let you delete the slot you are playing, so clearing old AP saves means going in
        -- passive and deleting them there. Pruning our own record is bookkeeping, not gameplay, and
        -- skipping it in vanilla is why the first attempt did nothing while looking correct.
        -- Only the server write below needs a live connection.

        local was_ours = (SI.slot == slot)
        local ok, dropped = SI.forget_local_slot(slot)
        if was_ours then
            SI.slot, SI.slot_source = nil, nil
            SI.stored_fp, SI.fp_checked, SI.stored_fp_kind = nil, false, nil
            SI.autoload_done, SI.autonew_done = false, false
            local AC = package.loaded["AP/APClient"]
            if AC and SI.storage_key then
                pcall(function() AC:storage_write(SI.storage_key, -1) end)
            end
        end
        log(("[save-id] save slot %d deleted: %d local record(s) dropped%s%s")
            :format(slot, dropped, ok and "" or " (FILE WRITE FAILED)",
                was_ours and "; this run's slot released and the server record cleared" or ""))
        if was_ours then
            pcall(function()
                local H = package.loaded["AP/HUD"]
                if H then H.notify("AP: this run's save was deleted. Reconnect to start it again.", 15.0) end
            end)
        end
    end)

RegisterHook("/Script/Librarian.LibrarianGameInstanceBase:SaveGameData", function(self, slot_num_param)
    local n = "?"
    pcall(function() n = tostring(slot_num_param:get()) end)
    if _bh._probe_save ~= n then
        _bh._probe_save = n
        log(("[AP][save-probe] GI.SaveGameData(slot=%s)"):format(n))
    end
    record_layout_on_save("manual save")
    -- After save, InsertedBookNum is fresh -> re-run the progress sync so book milestones catch
    -- up (safety net if a BP-hook counter missed an event).
    -- Post-save resync used to call IA.sync_progress_state() here, but SaveGameData fires on the GAME
    -- thread and sync_progress_state mutates the shared _milestones_sent / _levels_reached tables the
    -- 3s mod-thread loop also writes -> cross-thread Lua-heap race. The 3s loop already resyncs; no
    -- game-thread mutation needed.
end)

-- /Script/Librarian.LibrarianGameInstanceBase:LoadGameData(loadSlotNum) → bool
RegisterHook("/Script/Librarian.LibrarianGameInstanceBase:LoadGameData", function(self, slot_num_param)
    local n = "?"
    pcall(function() n = tostring(slot_num_param:get()) end)
    log(("[AP][save-probe] GI.LoadGameData(slot=%s) — current SaveGameName='%s'")
        :format(n, tostring(read_save_slot())))
end)

RegisterHook("/Script/Librarian.SaveSubsystem:StartSaveProgress", function()
    record_layout_on_save("autosave")
end)

--- Write into this run's slot immediately, on the calling thread.
--- Only for the way out: the deferred mirror waits for the game's own write to
--- land, which never happens once the process is leaving, so quitting has to
--- write before the game proceeds.
local function mirror_now(which)
    local SI = package.loaded["AP/SaveIdentity"]
    if not (SI and SI.slot) or SI.mirroring then return end
    local ok, why = SI.can_force_save()
    if not ok then
        log(("[save-id] quit mirror skipped (%s): %s"):format(tostring(which), tostring(why)))
        return
    end
    local gi = find_game_instance()
    if not gi then return end
    SI.mirroring = true
    local wrote = pcall(function() gi:SaveGameData(SI.slot, false) end)
    -- SaveGameData is ASYNCHRONOUS -- can_force_save consults SaveSubsystem.WaitingSave for exactly
    -- that reason. On the quit path the engine goes straight on to tear the world down, and a save
    -- still serialising actors as they are destroyed reads a freed object: a native access
    -- violation, engine-side, a couple of hundred ms after this call.
    --
    -- Until 71d045b the fingerprint walk below ran uncached and took long enough that the save
    -- always won that race; caching it removed the delay and exposed the bug. So wait on the flag
    -- deliberately rather than on a side effect. Bounded, because a wait that never ends would hang
    -- the quit instead of crashing it, and no os.clock in this UE4SS build to time it with.
    for _ = 1, 400 do
        local busy = false
        pcall(function()
            local ss = FindFirstOf("SaveSubsystem")
            if ss and ss:IsValid() then busy = ss.WaitingSave and true or false end
        end)
        if not busy then break end
    end
    SI.mirroring = false
    if wrote then
        SI.mirror_pending = nil
        log(("[save-id] mirrored to slot %d on %s (layout=%s)")
            :format(SI.slot, tostring(which), _fp_desc(SI.record_layout)))
    end
end

-- Quit and back-to-title end the session and are hookable BEFORE they run, which
-- is the only reason a save can still land. Registration waits for the menu's class
-- to be resident and is attempted once -- retrying RegisterHook against a class that
-- is not resident is not free. It does not wait for the menu itself: the widget only
-- exists while the menu is open, and hooks put on after it first opened missed a
-- Back to Title confirmed within the same second, which left the title counted as
-- gameplay and skipped the save.
local _pause_hooks_tried = false
local PAUSE_BP = "/Game/Librarian/UI/Title/WBP_PauseMenu.WBP_PauseMenu_C:"
gt_loop("pause_hooks", 1000, function()
    if _pause_hooks_tried then return true end
    local cls
    pcall(function() cls = StaticFindObject(PAUSE_BP:sub(1, -2)) end)
    if not (cls and cls:IsValid()) then return false end
    _pause_hooks_tried = true
    local n = 0
    for _, fn in ipairs({ "OnQuitGame", "OnBackToTitleMenu", "OnBackToTitileScreen" }) do
        if pcall(function()
            RegisterHook(PAUSE_BP .. fn, function()
                -- Back to Title: the next M01 load is the title screen, not gameplay (see the
                -- LoadMap post hook). The game keeps SelectedLevel set there, so nothing else says so.
                if fn ~= "OnQuitGame" then _bh.to_title = true end
                mirror_now("quit: " .. fn)
            end)
        end) then n = n + 1 end
    end
    log(("[save-id] quit hooks registered (%d/3)"):format(n))
    return true
end)

-- /Script/Librarian.LibrarianGameInstanceBase:LoadGameDataBP() (BP override)
RegisterHook("/Script/Librarian.LibrarianGameInstanceBase:LoadGameDataBP", function(self)
    log(("[AP][save-probe] GI.LoadGameDataBP — current SaveGameName='%s'")
        :format(tostring(read_save_slot())))
end)

-- OnLevelUp is redeclared on BP_LibrarianCharacter, so runtime dispatches to the BP version;
-- the BP-path hook must register after the BP class loads (hence hook_safe's deferred retry).
local function hook_safe(path, label, handler)
    local ok, err = pcall(function() RegisterHook(path, handler) end)
    if not ok then
        log(("(hook deferred) %s — %s"):format(label, tostring(err)))
        return false
    end
    return true
end

local function on_level_up_bp(self)
    if not diag_on("NAMED_HOOKS") then return end
    local n = "?"
    pcall(function() n = tostring(self:get().EnableUpgradeNum) end)
    log((">> [BP]  OnLevelUp        EnableUpgradeNum=%s"):format(n))
    -- Vanilla / not connected: leave the base game's level-up alone (no skill-point
    -- suppression, no AP level tracking).
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient._slot_connected) then return end
    if suppress_levelup then
        pcall(function()
            local p = self:get()
            p.EnableUpgradeNum = 0
            log("   [SUPPRESS] EnableUpgradeNum forced to 0")
        end)
    end

    -- Event-based increment: CurrentFinishedRowNum isn't committed yet when OnLevelUp fires, so
    -- count one per event instead of reading it.
    -- on_level_up_event() mutates the shared M._levels_reached table + sends a check; OnLevelUp fires
    -- on the GAME thread, so doing that here races the 3s mod-thread sync_progress_state (rc3 crash
    -- class). Defer: record the event as a scalar count the mod-thread 3s loop drains. (The skill-
    -- point suppression above stays inline -- it writes a BP property, not a Lua table.)
    local IA = package.loaded["AP/ItemApply"]
    if IA then
        IA._pending_level_ups = (IA._pending_level_ups or 0) + 1
    end
end

-- Title-widget button handlers. Continue doesn't always fire LoadMap (when M01 is pre-loaded
-- behind the title it just hides + unpauses), so hook the button press to force activate_gameplay.
local function on_title_load_game_pressed(self)
    log(">> [WBP_Title] Continue/LoadGame button pressed")
    log(("    SaveGameName='%s'  GameSaveData: %s"):format(
        tostring(read_save_slot()), snapshot_save_data()))

    -- Do NOT reload the save here (gi:LoadGameData): Continue resumes the world
    -- already loaded behind the title, and a reload re-applies bag-skill
    -- increments past the bag cap.

    -- Force gameplay activation next tick in case LoadMap never fires. Delay so the widget's own
    -- handler (level transition / UI hide) runs first.
    if POLL_GT then
        _gt_pending_activate = "WBP_Title.LoadGame button → forced"   -- single-thread: activate on the pawn tick
    else
        LoopAsync(100, function()
            local IA = package.loaded["AP/ItemApply"]
            if APClient and APClient._slot_connected and IA and not IA._gameplay_active then
                activate_gameplay("WBP_Title.LoadGame button → forced")
            end
            return true  -- one-shot
        end)
    end
end

local function on_title_start_game_pressed(self)
    log(">> [WBP_Title] StartGame button pressed")
    -- A connected New Game is the run's own world by construction, so the slot
    -- claim is armed here and completes once the world has settled.
    local AC = package.loaded["AP/APClient"]
    local SI = package.loaded["AP/SaveIdentity"]
    -- Pressing New Game while a recorded save is missing IS the confirmation. Only now are the
    -- records cleared, so a player who declined -- by restoring their files instead, or by simply
    -- not pressing it -- still has an intact binding between this seed and its save.
    if AC and AC._slot_connected and SI and SI.save_missing then
        local gone = SI.save_missing
        log(("[save-id] New Game pressed with slot %d missing -- releasing it and starting over")
            :format(gone))
        pcall(function() SI.forget_local_slot(gone) end)
        if SI.storage_key then pcall(function() AC:storage_write(SI.storage_key, -1) end) end
        SI.slot, SI.slot_source = nil, nil
        SI.stored_fp, SI.fp_checked = nil, false
        SI.save_missing = nil
    end
    if AC and AC._slot_connected and SI and not SI.slot then
        SI.pending_fresh = true
        -- Outlives pending_fresh on purpose: the progress baselines read GameSaveData, which still
        -- holds the PREVIOUS session's save when a New Game world settles. Reading it granted
        -- phantom level-ups and left incoming skills looking already-applied.
        SI.fresh_world = true
        log("[save-id] fresh run armed — will claim a slot once the world settles")
    end
end

local function on_title_hide_menu(self)
    log(">> [WBP_Title] HideTitleMenu")
    log(("    SaveGameName='%s'  GameSaveData: %s"):format(
        tostring(read_save_slot()), snapshot_save_data()))
    -- Belt-and-suspenders: also activate on HideTitleMenu (covers both
    -- Continue and StartGame paths). activate_gameplay is idempotent.
    if POLL_GT then
        _gt_pending_activate = "WBP_Title.HideTitleMenu → forced"   -- single-thread: activate on the pawn tick
    else
        LoopAsync(150, function()
            local APClient = package.loaded["AP/APClient"]
            if APClient and APClient._slot_connected then
                local IA = package.loaded["AP/ItemApply"]
                if IA and not IA._gameplay_active then
                    activate_gameplay("WBP_Title.HideTitleMenu → forced")
                end
            end
            return true
        end)
    end
end

-- Once per session: a 12s title-screen notification with mod/game version + compatibility marker.
local _compat_notified = false
local function notify_version_compat()
    if _compat_notified then return end
    _compat_notified = true
    local game_v = get_game_version() or "?"
    local msg, secs
    if is_below_min_version(game_v) then
        -- Not a "may have issues": on these builds the save system cannot work at all, and the
        -- symptom (Continue permanently disabled) looks like the mod is broken rather than the
        -- pairing being wrong. Say which way to go and hold it on screen longer.
        msg = ("LibAP v%s — Game v%s is TOO OLD. Update the game to %d.%d.%d or newer, or use LibAP 1.1.0.")
            :format(MOD_VERSION, game_v, MIN_GAME_VERSION[1], MIN_GAME_VERSION[2], MIN_GAME_VERSION[3])
        secs = 30.0
    elseif is_tested_version(game_v) then
        msg = ("LibAP v%s — Game v%s (verified compatible)"):format(MOD_VERSION, game_v)
        secs = 12.0
    else
        msg = ("LibAP v%s — Game v%s UNTESTED, may have issues"):format(MOD_VERSION, game_v)
        secs = 12.0
    end
    log(msg)
    local RL = package.loaded["AP/runlog"]
    if RL then
        RL.event("INFO", "start", ("Librarian-AP %s started. Game %s, apworld %s expected"):format(
            MOD_VERSION, game_v, MOD_VERSION))
    end
    local HUD = package.loaded["AP/HUD"]
    if HUD and HUD.notify then HUD.notify(msg, secs) end
end

-- Title-refresh bodies. All three touch widgets and read the save system, so they run on the
-- game thread via gt_defer.
local function _title_refresh()
    update_title_buttons()
    update_title_status_text()
end

local function _title_refresh_compat()
    update_title_buttons()
    update_title_status_text()
    notify_version_compat()
end

local function _title_status_only()
    update_title_status_text()
end

local function on_title_construct(self)
    log(">> [WBP_Title] Construct")
    -- Defer so the widget's own Construct (button bindings, styles) runs first, then apply gating
    -- state + the Text_Version status line.
    gt_defer(50, _title_refresh_compat)
end

-- Stage-2 master game-thread scheduler body. Runs in main.lua scope (sees all module locals) and is
-- published to _G so the ReceiveTick hook callback can reach it regardless of hook-state visibility.
-- Every frame: poll+apply the AP client, drain a deferred title activation + a deferred L1 re-flush,
-- then drive all the throttled periodic steps (apply-gate / settle / warding / sync / SelectedLevel).
_G._librarian_gt_master_tick = function(dt_ms)
    local c = package.loaded["AP/APClient"]
    if not (c and c._poll_on_game_thread) then return end
    c._gt_tick_count = (c._gt_tick_count or 0) + 1

    -- This frame's dt reflects the PREVIOUS tick's work, so the steps recorded then are the
    -- suspects for a spike now. worst/avg/buckets are tracked UNCONDITIONALLY -- the first version
    -- only measured frames past a 150ms bar and reported "worst=0ms" through stutter the player
    -- could feel: at ~115fps a 60-120ms spike drops a dozen frames and never reached the bar.
    _perf.cnt = _perf.cnt + 1
    _perf.sum = _perf.sum + dt_ms
    if dt_ms > _perf.worst then _perf.worst = dt_ms end
    if dt_ms >= 33 then
        _perf.b33 = _perf.b33 + 1
        if dt_ms >= 66 then _perf.b66 = _perf.b66 + 1 end
        if dt_ms >= 100 then _perf.b100 = _perf.b100 + 1 end
        if dt_ms >= 150 then _perf.b150 = _perf.b150 + 1 end
    end
    _perf.cool = _perf.cool - dt_ms
    -- Blame accrues from 33ms up -- the felt stutter class at high fps sits at 33-50ms, and the
    -- first version's 66ms gate counted those spikes without naming a suspect. Detail lines keep
    -- the higher bar plus a cooldown so the log stays readable.
    if dt_ms >= 33 and _perf.n > 0 then
        local parts = {}
        for i = 1, _perf.n do
            parts[i] = _perf.names[i]
            _perf.blame[parts[i]] = (_perf.blame[parts[i]] or 0) + 1
        end
        local IAp = package.loaded["AP/ItemApply"]
        if dt_ms >= 66 and IAp and IAp._gameplay_active and _perf.cool <= 0 then
            _perf.cool = 5000
            log(("[perf] %dms frame; steps last tick: %s")
                :format(math.floor(dt_ms), table.concat(parts, ",")))
        end
    end
    _perf.n = 0
    _perf.since = _perf.since + dt_ms
    if _perf.since >= 60000 then
        _perf.since = 0
        local kb = collectgarbage("count")
        _perf.kb0 = _perf.kb0 or kb
        local top = {}
        for k, v in pairs(_perf.blame) do top[#top + 1] = ("%s=%d"):format(k, v) end
        table.sort(top)
        _perf.quiet = (_perf.quiet or 0) + 1
        if _perf.b66 + _perf.b100 + _perf.b150 > 0 or _perf.quiet >= 10 then   -- quiet minutes: every 10th
        _perf.quiet = 0
        log(("[perf] 60s: avg=%.1fms worst=%dms spikes(33/66/100/150ms)=%d/%d/%d/%d lua=%.1fMB (%+.1fMB since start)%s"):format(
            _perf.sum / math.max(1, _perf.cnt), math.floor(_perf.worst),
            _perf.b33, _perf.b66, _perf.b100, _perf.b150,
            kb / 1024, (kb - _perf.kb0) / 1024,
            #top > 0 and ("; spike-steps: " .. table.concat(top, ",")) or ""))
        end
        _perf.worst, _perf.sum, _perf.cnt = 0, 0, 0
        _perf.b33, _perf.b66, _perf.b100, _perf.b150 = 0, 0, 0, 0
        _perf.blame = {}
    end
    pcall(function() c:_tick_once() end)                 -- create + poll + outgoing + item-apply
    -- Both reached at runtime, not through the file-locals: `APClient` and `menu_toggle` are
    -- declared further down the file, so a closure built here would only see nil globals.
    if _gt_pending_f9 then                              -- F9 pressed on the input thread
        _gt_pending_f9 = false
        local SIc = package.loaded["AP/SaveIdentity"]
        if SIc and SIc.slots_full then
            SIc.refuse_slots_full("F9")
        elseif not c._slot_connected then
            log("[F9] connecting to AP...")
            -- Show the attempt in the window the way its Connect button does, with the details
            -- F9 uses, which may not be what was typed there.
            local m = _G._librarian_menu
            if m then
                pcall(function() m.set_fields(c.server, c.slot, c.password) end)
                pcall(function() m.set_status("Connecting...", "warn") end)
            end
            pcall(function() c:connect() end)
        else
            log("[F9] already connected")
            local m = _G._librarian_menu
            if m then pcall(function() m.set_status("Already connected", "warn") end) end
        end
    end
    if _gt_pending_f7 then                               -- F7 pressed on the input thread
        _gt_pending_f7 = false
        local SI7 = package.loaded["AP/SaveIdentity"]
        local IA7 = package.loaded["AP/ItemApply"]
        local H7 = package.loaded["AP/HUD"]
        local ok7, why7 = false, "save identity unavailable"
        if SI7 then ok7, why7 = SI7.accept_loaded_save() end
        log(("[save-id] F7 accept: %s%s"):format(tostring(ok7), ok7 and "" or (" (" .. tostring(why7) .. ")")))
        if ok7 then
            if H7 then H7.notify("AP: save accepted as this run's. Checks resume.", 15.0) end
            if IA7 and IA7._gameplay_active and IA7._apply_safe then pcall(function() IA7.flush_apply() end) end
        elseif H7 then
            H7.notify("AP: cannot accept this save: " .. tostring(why7), 15.0)
        end
    end
    if _gt_pending_f8 then                               -- F8 pressed on the input thread
        _gt_pending_f8 = false
        local IA8 = package.loaded["AP/ItemApply"]
        if IA8 and IA8.diagnostic_report then
            IA8._mod_version = MOD_VERSION
            pcall(function() IA8.diagnostic_report() end)
        end
    end
    if _gt_pending_f6 then                               -- F6 pressed on the input thread
        _gt_pending_f6 = false
        -- Diagnostics live in dev/AP/probe_magic.lua and are attached to _dev only under
        -- PROBE_MODE, so this does nothing in a normal build.
        for _, name in ipairs({ "probe_spawn_home", "probe_insight_state", "probe_home_agreement",
                                "probe_world_split", "probe_spawn_table" }) do
            if _dev[name] then pcall(_dev[name]) end
        end
        if diag_on("MAGIC_TEST_RESTORE_HOME") and _dev.test_restore_home then
            pcall(_dev.test_restore_home)
        end
        if diag_on("MAGIC_TEST_RECALL_STONE") and _dev.test_recall_stone then
            pcall(_dev.test_recall_stone)
        end
    end
    if _gt_pending_f4 then                               -- F4 pressed on the input thread
        _gt_pending_f4 = false
        log("[F4] toggle connection menu")
        local m = _G._librarian_menu
        if m and m.toggle then pcall(m.toggle) end
    end
    if _gt_pending_activate then                         -- title-button activation, on the game thread
        local reason = _gt_pending_activate; _gt_pending_activate = nil
        pcall(function() activate_gameplay(reason) end)
    end
    local IA = package.loaded["AP/ItemApply"]
    if IA then
        -- World-reload safety for the cross-frame warding resume (L1 book actors). The resume
        -- closure captured the OLD world's actor array; firing it across a LoadMap is a
        -- use-after-free the epoch guard alone can't catch in time (the async pump used to drop stale
        -- marshals; inline per-frame drive lost that net). So: (1) drop the resume the instant the
        -- world epoch bumps, and (2) only drive it and the pile lever while the world is confirmed
        -- stable (apply_safe) -- during a LoadMap sublevels are still streaming/freeing, exactly when the
        -- captured arrays go dangling and apply_safe is false.
        local ep = IA._world_epoch or 0
        if ep ~= _gt_last_epoch then
            _gt_last_epoch = ep
            IA._l1_resume = nil
            -- Same reason the resumes go: a pawn resolved under the old world must not be reachable
            -- by any step running under the new one.
            _G._librarian_tick_pawn = nil
        end
        if IA._apply_safe then
            if IA._l1_resume then pcall(IA._l1_resume) end   -- one L1 warding chunk / frame
            if IA.lever_tick then pcall(IA.lever_tick) end    -- pile lever: rolling check, re-lock after a rebuild
        end
        if IA._flush_reflush_pending
                or (IA._books_retry_at and (os.time() >= IA._books_retry_at or IA._hold_active or IA._cover_up)) then   -- L1 finalizer re-fire / book-population retry (every frame while the player is held or the view is black)
            IA._flush_reflush_pending = false
            IA._books_retry_at = nil
            pcall(function() IA.flush_apply() end)
        end
    end
    gt_run_deferred(dt_ms)                                   -- one-shot deferred work (title/HUD refreshes)
    gt_run_steps(dt_ms)                                      -- apply-gate / settle / warding / sync / etc.
    if (c._gt_tick_count % 600) == 0 then
        -- Name the registered steps, not just the count: thirteen registrations exist (five at
        -- module scope, eight in start_gameplay_loops), so a bare number says little. Printing the
        -- array contents next to the key count of _gt_steps makes damage visible -- array N with
        -- keys N-1 is a stray array entry that never registered.
        local names, keyn = {}, 0
        for i = 1, #_gt_step_order do names[i] = tostring(_gt_step_order[i]) end
        for _ in pairs(_gt_steps) do keyn = keyn + 1 end
        local sig = ("steps=%d, keys=%d) order=[%s]"):format(#_gt_step_order, keyn, table.concat(names, ","))
        if sig ~= c._gt_sig then                             -- once, then only if the step list changes
            c._gt_sig = sig
            log(("[gt-tick] master driver (ticks=%d, %s"):format(c._gt_tick_count, sig))
        end
    end
end

-- BP-path hooks: defer to first LoadMap so the BP class is loaded.
-- (register_bp_hooks_once was forward-declared above near the LoadMap hook.)
local bp_hooks_registered = false
register_bp_hooks_once = function()
    if bp_hooks_registered then return end
    local ok1 = hook_safe("/Game/Librarian/Blueprints/Character/BP_LibrarianCharacter.BP_LibrarianCharacter_C:OnLevelUp",
        "OnLevelUp (BP)", on_level_up_bp)
    -- The game's verdict on a placement. Count checks re-read that bookcase on the next pass
    -- (ItemApply.note_book_verdict); a scalar and one object read.
    hook_safe(BOOK_BP .. ":Correct", "Book Correct (BP)", function(self, is_abs)
        local IA = package.loaded["AP/ItemApply"]
        if not (IA and IA.note_book_verdict) then return end
        local b, v = nil, nil
        pcall(function() b = self:get() end)
        pcall(function() v = is_abs:get() end)
        if b then IA.note_book_verdict(b, v) end
    end)

    -- Single-thread crash-fix driver (Stage 1, gated POLL_ON_GAME_THREAD). Registered ONLY when the
    -- flag is on, so the default build gains ZERO per-frame overhead. A per-frame GAME-THREAD pawn
    -- tick drives the AP client (create + poll + apply) so it no longer races the async LoopAsync --
    -- that concurrency (two threads in one lua_State) is what corrupts the VM. Fetch APClient via
    -- package.loaded each fire; hook callbacks can't see main.lua's local APClient.
    if POLL_GT then
        hook_safe(
            "/Game/Librarian/Blueprints/Character/BP_LibrarianCharacter.BP_LibrarianCharacter_C:ReceiveTick",
            "BP_LibrarianCharacter.ReceiveTick (master driver)",
            function(self, DeltaSeconds)
                local dt = 16
                pcall(function()
                    local d = DeltaSeconds and DeltaSeconds:get()
                    if d and d > 0 then dt = d * 1000 end
                end)
                -- Resolve here and keep only plain values: the wrapper `self` yields is valid
                -- only inside this callback, and stashing the object left every later read
                -- looking at an invalid handle. The name is refreshed only when the address
                -- changes, i.e. once per world.
                --
                -- Dropped BEFORE the resolve, never merely overwritten after it. The resolve below
                -- throws when self:get() comes back empty, which is what a world teardown looks
                -- like -- and the steps still run afterwards, since that failure is only logged. A
                -- cache that is only overwritten on success therefore hands those steps the
                -- PREVIOUS world's pawn, and calling a method on a destroyed pawn is a native
                -- access violation no pcall can catch. It cost a long hunt through the warding
                -- layers before the cache itself turned out to be the difference.
                _G._librarian_tick_pawn = nil
                local _wok, _werr = pcall(function()
                    local pawn = self:get()
                    if not pawn then error("self:get() returned nothing", 0) end
                    -- SAME-FRAME USE ONLY: set here, read by the gt steps that the master tick runs
                    -- later in this same callback, and cleared again at the top of the next one.
                    -- Never read it from a later frame or an async context. Consumers must still
                    -- IsValid() and fall back to FindFirstOf.
                    _G._librarian_tick_pawn = pawn
                    local w = pawn:GetWorld()
                    if not w then error("pawn:GetWorld() returned nothing", 0) end
                    if not w:IsValid() then error("pawn world is not valid", 0) end
                    local a = w:GetAddress()
                    if not a then error("world GetAddress() returned nothing", 0) end
                    if a ~= _G._librarian_live_world_addr then
                        _G._librarian_live_world_addr = a
                        _G._librarian_live_world_name = w:GetFullName()
                        log(("[world] live world = %s"):format(tostring(_G._librarian_live_world_name)))
                    end
                end)
                -- Logged once. A silent failure here disables the world filter everywhere it is
                -- used -- the fingerprint simply stops existing -- with nothing in the log to say
                -- so, which is exactly how this went unnoticed twice.
                if not _wok and not _G._librarian_world_err then
                    _G._librarian_world_err = true
                    log(("[world] FAILED to resolve live world: %s"):format(tostring(_werr)))
                end
                local f = _G._librarian_gt_master_tick
                if f then f(dt) end
            end)
    end

    -- Title-widget hooks. Use hook_safe since the BP class may not be loaded
    -- yet on first attempt; we'll retry on subsequent LoadMaps.
    hook_safe(
        "/Game/Librarian/UI/Title/WBP_Title.WBP_Title_C:BndEvt__WBP_Title_Button_LoadGame_K2Node_ComponentBoundEvent_3_OnButtonPressedEvent__DelegateSignature",
        "WBP_Title.LoadGame pressed", on_title_load_game_pressed)
    hook_safe(
        "/Game/Librarian/UI/Title/WBP_Title.WBP_Title_C:BndEvt__TitleUMG_Button_StartGame_K2Node_ComponentBoundEvent_0_OnButtonPressedEvent__DelegateSignature",
        "WBP_Title.StartGame pressed", on_title_start_game_pressed)
    hook_safe(
        "/Game/Librarian/UI/Title/WBP_Title.WBP_Title_C:HideTitleMenu",
        "WBP_Title.HideTitleMenu", on_title_hide_menu)
    hook_safe(
        "/Game/Librarian/UI/Title/WBP_Title.WBP_Title_C:Construct",
        "WBP_Title.Construct", on_title_construct)

    -- Connect button calls ModActor.BroadcastConnectRequest(server, slot, password); read them
    -- into APClient and connect.
    hook_safe(
        "/Game/Mods/LibrarianAPHUDFix/ModActor.ModActor_C:BroadcastConnectRequest",
        "ModActor.BroadcastConnectRequest",
        function(self, server_p, slot_p, password_p)
            local server, slot, password = "", "", ""
            pcall(function() server   = server_p:get():ToString() end)
            pcall(function() slot     = slot_p:get():ToString() end)
            pcall(function() password = password_p:get():ToString() end)
            log(("[menu] Connect requested — server=%s slot=%s pw=%d chars"):format(
                server, slot, #password))
            -- UE4SS hook callbacks run in a separate Lua state that can't see
            -- main.lua's local APClient. Fetch via package.loaded each fire.
            local c = package.loaded["AP/APClient"]
            if not c then
                log("[menu] APClient module not loaded; cannot connect")
                return
            end
            local SIm = package.loaded["AP/SaveIdentity"]
            if SIm and SIm.slots_full then
                SIm.refuse_slots_full("menu")
                return
            end
            if c._slot_connected then
                log("[menu] already connected — ignoring Connect (use F9 or restart to switch slots)")
                if _G._librarian_menu and _G._librarian_menu.set_status then
                    _G._librarian_menu.set_status("Already connected", "warn")
                end
                return
            end
            c.server   = server
            c.slot     = slot
            c.password = password
            if _G._librarian_menu and _G._librarian_menu.set_status then
                _G._librarian_menu.set_status("Connecting...", "warn")
            end
            c:connect()
        end)

    -- Close button -> latch Vanilla mode. Needs the pak's ModActor to wire a BroadcastCloseRequest
    -- event to Btn_Close.OnClicked; until then this hook defers harmlessly. Reached via _G menu table.
    hook_safe(
        "/Game/Mods/LibrarianAPHUDFix/ModActor.ModActor_C:BroadcastCloseRequest",
        "ModActor.BroadcastCloseRequest",
        function(self)
            if _G._librarian_menu and _G._librarian_menu.enter_vanilla then
                pcall(function() _G._librarian_menu.enter_vanilla() end)
            end
        end)

    if ok1 then
        bp_hooks_registered = true
        log("BP hooks registered (OnLevelUp, WBP_Title buttons, ConnectMenu)")
    end
end

-- ============================================================
-- HOOK: Row / level completion
-- ============================================================
-- FinishRow gives a global Nth-row counter but not which (section, series); ItemApply resolves
-- that by diffing its per-bookcase RowStatus snapshot. `row` is logged for diagnostics only.
-- Goal latch: set on the first STATUS_GOAL so a re-fire doesn't double-send. Reset on connect/disconnect.
-- All goal state on one table, on purpose. The main chunk sits at Lua's hard ceiling of 200
-- locals, so anything goal-related that wants a name up here has to share this one slot -- a
-- second `local` at this level does not fail at its own line, it stops the whole file loading.
--   sent       -- latched on the first STATUS_GOAL so a re-fire cannot double-send
--   milestones -- 25/50/75% progress toasts, each at most once per connection
--   send       -- the row-threshold check itself
local _goal = { sent = false, milestones = {} }

local function announce_goal_progress(have, want, unit)
    if not (have and want) or want <= 0 then return end
    local HUD_mod = package.loaded["AP/HUD"]
    if not (HUD_mod and HUD_mod.notify) then return end
    -- Only the highest mark newly passed: a load past two of them says one thing, not three.
    local said
    for _, pct in ipairs({25, 50, 75}) do
        local mark = math.floor((want * pct) / 100)
        if mark > 0 and have >= mark and not _goal.milestones[pct] then
            _goal.milestones[pct] = true
            said = pct
        end
    end
    if said then
        HUD_mod.notify(("Goal progress: %d / %d %s (%d%%)"):format(have, want, unit, said), 6.0)
    end
end

--- Send STATUS_GOAL when `rows` meets the seed's threshold. Idempotent; the latch does the rest.
---
--- EVERY goal resolves here now, "full" included. Full used to be excluded and left to the game's
--- own EndGame at the end door, on the assumption the two amount to the same thing. They do not:
--- EndGame is a walk-through-a-door event, not a completion one, so a player sitting on every check
--- in the seed had no goal and no way to get one. The apworld has always sent the full row count in
--- goal_row_threshold, so the threshold path needed no new data -- only permission to run.
---
--- EndGame stays hooked and still fires the goal wherever it does happen; the latch stops the two
--- paths double-sending.
--- BookSanity + custom is the one goal counted in BOOKS rather than rows. Everywhere else the two
--- describe the same finish line -- a row completes exactly when its books are correctly placed --
--- so the row threshold covers them and goal_book_threshold is redundant. Under a custom target it
--- stops being redundant: 400 rows hold 3072 books, so "500" means very different runs, and only
--- the book threshold describes the one the player picked.
---
--- Books come from the bookcases of the loaded world, not GameSaveData's counters, so this needs no
--- stale-save guard; a world that is not this run's is held by the goal's own identity gate.
function _goal.book_target(sd)
    -- The check mode decides whether the goal counts books, not the unlock mode: a seed
    -- can check per book while unlocking whole series. Older seeds carry no flag and are
    -- book-counted exactly when BookSanity was on.
    local by_books = sd and (sd.goal_counts_books == 1
        or (sd.goal_counts_books == nil and sd.book_sanity == 1))
    if not (by_books and sd.goal == 1) then return nil end   -- 1 = option_custom
    local want = tonumber(sd.goal_book_threshold)
    if not want or want <= 0 then return nil end
    local IA = package.loaded["AP/ItemApply"]
    if not IA then return nil end
    -- The books in place on the shelves, once every case is read: what the count checks and the
    -- book milestones count. Not the server's checked set, which a collect fills with books
    -- nobody shelved.
    if not IA._cnt_lap_done then return nil end
    return IA._count_total or 0, want
end

function _goal.send(rows)
    if _goal.sent then return end
    -- The counts below come from the loaded world. A world that is not this run's (wrong save,
    -- verdict pending) proves nothing, so it neither opens the way out nor arms the goal. Same
    -- gate as checks: a rejected save used to hold every check and still send the goal.
    if not _goal.allowed() then return end
    local APClient_mod = package.loaded["AP/APClient"]
    local sd = APClient_mod and APClient_mod.slot_data
    if not sd then return end

    local have, want, unit
    local by_books = sd.goal == 1 and (sd.goal_counts_books == 1
        or (sd.goal_counts_books == nil and sd.book_sanity == 1))
    if by_books then
        -- Book-counted goal: a custom goal under booksanity or count checks, whatever the unlock
        -- mode. Keyed on the unlock mode it missed count checks with book bundles, which fell to
        -- the row path and compared rows against the unused row default instead of the books the
        -- player chose. Never fall through to the row path from here; if the count is not
        -- readable yet, wait for the next pass.
        have, want = _goal.book_target(sd)
        if not have then return end
        unit = "books shelved"
    else
        if not rows then return end
        have, want, unit = rows, tonumber(sd.goal_row_threshold) or 0, "rows finished"
    end
    if not (have and want) or want <= 0 or have < want then return end

    -- Reaching the target opens the way out rather than ending the run outright: the library
    -- has its own ending, and firing the goal here skipped it entirely. The barrier comes down,
    -- the door stays shut, and the player walks to it when they are ready.
    _goal.reached = true
    _bh.goal_reached = true
    log(("[AP] %d/%d %s: goal reached; opening the way out (goal=%s)"):format(
        have, want, unit, tostring(sd.goal)))
    local HUD_mod = package.loaded["AP/HUD"]
    if HUD_mod and HUD_mod.notify then
        HUD_mod.notify(("Goal reached! (%d %s). Leave through the library door to finish"):format(
            want, unit:match("^(%a+)")), 12.0)
    end
    _bh.drop_end_barrier()
end

--- The goal follows the same rule as checks: only from a world proven to be this run's.
function _goal.allowed()
    local SI = package.loaded["AP/SaveIdentity"]
    if SI and not SI.may_send_checks() then
        if not _goal.held_logged then
            _goal.held_logged = true
            log(("[AP] goal held: %s"):format(SI.reason or "save identity not confirmed"))
        end
        return false
    end
    _goal.held_logged = nil
    return true
end

--- Send the goal a beat after the ending starts, not on the same frame.
---
--- The server releases the rest of the seed the moment the goal lands, and taking three
--- thousand items in one frame froze the game just as the cutscene began. Counted in ticks of
--- the 1s loop below rather than a clock: os.clock is not safe in this UE4SS build.
function _goal.arm_victory()
    if _goal.sent or _goal.victory_ticks then return end
    _goal.victory_ticks = 10
    log("[AP] ending started; goal follows in ~10s so the item flood lands well clear of it")
end

_bh.arm_victory = function() _goal.arm_victory() end

function _goal.tick_victory()
    if _goal.sent then return end
    if not _goal.victory_ticks then
        -- The ending is the goal, but it should not be the only way to claim one. A player who
        -- reaches their target and wanders off would otherwise sit finished-but-unsent forever,
        -- so after five minutes send it anyway. Counted in ticks of this loop, which only runs
        -- during gameplay, so a long pause or a trip to the menu does not spend the clock.
        if not _goal.reached then return end
        _goal.idle_ticks = (_goal.idle_ticks or 0) + 1
        if _goal.idle_ticks % 60 == 0 and _goal.idle_ticks < 300 then
            local HUD_mod = package.loaded["AP/HUD"]
            if HUD_mod and HUD_mod.notify then
                local left = (300 - _goal.idle_ticks) // 60
                HUD_mod.notify(("Goal reached: leave through the library door to send it (sends by itself in %d min)")
                    :format(left), 8.0)
            end
        end
        if _goal.idle_ticks < 300 then return end   -- ticks of the 1s loop
        if not _goal.allowed() then return end      -- not latched: sends once the world is verified
        _goal.sent = true
        log("[AP] goal reached and the ending untaken for 5 minutes; sending STATUS_GOAL")
        ap_send_goal()
        return
    end
    _goal.victory_ticks = _goal.victory_ticks - 1
    if _goal.victory_ticks > 0 then return end
    _goal.victory_ticks = nil
    if not _goal.allowed() then return end          -- the ending in a foreign world is not ours
    _goal.sent = true
    log("[AP] sending STATUS_GOAL")
    ap_send_goal()
end

RegisterHook("/Script/Librarian.LibrarianCharacter:FinishRow", function(self, finishedRow)
    if not diag_on("NAMED_HOOKS") then return end
    local row
    pcall(function() row = finishedRow:get() end)
    log((">> FinishRow        row=%s"):format(tostring(row)))

    -- Rows only for a goal counted in rows; a book-counted goal reports from the catch-up loop.
    local sd_f = package.loaded["AP/APClient"] and package.loaded["AP/APClient"].slot_data
    local by_books = sd_f and sd_f.goal == 1 and (sd_f.goal_counts_books == 1
        or (sd_f.goal_counts_books == nil and sd_f.book_sanity == 1))
    if row and sd_f and not by_books then
        announce_goal_progress(row, tonumber(sd_f.goal_row_threshold), "rows")
    end
    _goal.send(row)

    -- Arm the fast path; do not run the checks here. They mutate the shared _sent_* / _milestones_sent
    -- de-dup tables, and this hook can fire in the middle of a pass that is already walking them.
    -- Setting one boolean cannot, so the 500ms loop does the work a beat later.
    --
    -- It used to be enough to leave this to the sync loop, which ran every pass each tick. Splitting
    -- that loop into a four-way rotation to kill the periodic hitch quietly turned <=3s of latency
    -- into <=12s, which reads as the check having failed rather than being on its way.
    local IAf = package.loaded["AP/ItemApply"]
    if IAf then IAf._row_check_pending = true end
end)

RegisterHook("/Script/Librarian.LibrarianGameMode:NewRowFinished", function(self, num)
    if not diag_on("NAMED_HOOKS") then return end
    local n
    pcall(function() n = num:get() end)
    log((">> NewRowFinished   num=%s"):format(tostring(n)))
end)

RegisterHook("/Script/Librarian.LibrarianGameMode:EndGame", function(self)
    if not diag_on("NAMED_HOOKS") then return end
    log(">> EndGame  (GAME COMPLETE)")
end)

-- Backstop for an ending that starts without passing through the door's ConfirmLeave. Gated on
-- the AP goal, not on the game's: finishing the library early is not a goal, and sending one
-- from here would end the run for a player who never met their own target.
RegisterHook("/Script/Librarian.LibrarianGameMode:EndGame", function()
    if _goal.reached and not _goal.sent then _goal.arm_victory() end
end)

-- Goal catch-up. FinishRow announces a row as it completes and nothing re-announces it, so a run
-- that finished its last row in an earlier session -- or while disconnected -- would never see the
-- trigger again however long it played. The save's own counter is the durable record of the same
-- fact, so re-read it on a slow timer. Cheap, and the latch makes it a no-op the moment the goal
-- is out; it deliberately does NOT unregister on success, so a second connection can still fire.
gt_loop("goal_victory", 1000, function()
    _bh.door_release()
    _goal.tick_victory()
    return false
end)

gt_loop("goal_catchup", 5000, function()
    if _goal.reached then
        -- Keep the way out open across level loads; silent once the barrier is already down.
        pcall(_bh.drop_end_barrier)
        return false
    end
    if _goal.sent then return false end
    local IA = package.loaded["AP/ItemApply"]
    if not (IA and IA._gameplay_active and IA._apply_safe) then return false end
    -- A book-counted goal reads the shelves, not the save, so it needs neither the GameSaveData walk
    -- below nor its stale guard -- and it must not be gated on a row count, since the target can be
    -- met with few rows finished.
    local APClient_mod = package.loaded["AP/APClient"]
    local have, want = _goal.book_target(APClient_mod and APClient_mod.slot_data)
    if have then
        announce_goal_progress(have, want, "books")
        _goal.send(nil)
        return false
    end
    local rows
    pcall(function()
        local gi = FindFirstOf("BP_LibrarianGameInstance_C")
            or FindFirstOf("LibrarianGameInstanceBase")
        if gi and gi:IsValid() then
            local sg = gi.GameSaveData
            if sg and sg:IsValid() then
                rows = tonumber(sg.GameProgressData.CurrentFinishedRowNum)
            end
        end
    end)
    -- Same stale-save rule as every other progress read: during a New Game this still describes the
    -- PREVIOUS run, and a goal is the one check that genuinely cannot be taken back.
    if rows and rows > 0 and not IA.save_progress_is_stale(rows) then
        _goal.send(rows)
    end
    return false
end)



-- ============================================================
-- Keybinds
-- ============================================================
-- F9 = connect to the Archipelago server (or trigger a reconnect).


-- ============================================================
-- Archipelago client
-- ============================================================

local APClient = require("AP/APClient")
local ItemApply = require("AP/ItemApply")
-- Wired at load, not from a loop: the first warding flush runs at connect, and an anchor that is
-- only installed once the 5s maintenance loop has ticked would miss every book in it.
ItemApply._ward_anchor = _bh.set_ward_attach
-- Traps are dropped once the goal is reached.
ItemApply._goal_met = function() return _bh.goal_reached and true or false end
local APConfig = require("AP/APConfig")
local HUD = require("AP/HUD")
local SaveIdentity = require("AP/SaveIdentity")
require("AP/VersionCheck").mod_version = MOD_VERSION

-- Open the crash breadcrumb ledger now, before any world mutation can fire. Re-opened
-- with the seed on slot connect (header then carries it for triage). See AP/trace.lua.
trace.init({ version = MOD_VERSION, flags = diag_flags_str() })
trace.mark("boot")

-- No crash-ledger heartbeat. It ran string.format + os.date + a shared ring write + flushed file
-- I/O on the async thread every second, and raced trace.init's own close/reopen on the game
-- thread. Its forensic value was marginal: trace.init truncates the ledger on slot connect
-- anyway, so the heartbeat never survived to describe a connect-time crash.

-- Lifecycle state machine, driven by the lc_event(...) calls below. Observational only: logs
-- [lifecycle] transitions, gates nothing yet. pcall'd require so it can't break mod loading.
do
    local ok, Lifecycle = pcall(require, "AP/lifecycle")
    if ok and Lifecycle then
        Lifecycle.init(nil, log)
        Lifecycle.on_title_loaded()  -- mod loads at the title screen → BOOT→TITLE
        log("[lifecycle] event-driven observer started")
    end
end

local AP_CONFIG_PATH = "Mods/Librarian-AP/Scripts/ap_config.json"
local AP_GAME_NAME = "Librarian Tidy Up the Arcane Library"

-- Load static asset data (AssetIdx -> series_name / section_id).
ItemApply.load_asset_data()

APClient.on_item = function(it, item_name)

    -- HUD: classify by sender. player=0 = server (starting items / connect re-dump) -- logged but
    -- no popup (the dump floods the BP notifier); player=us = self-check echo; else = another player.
    local sender = tonumber(it.player) or -1
    local me = APClient.slot_number or -1
    local color, prefix = HUD.COL_RECEIVED, "← "
    local show_popup = true
    if sender == 0 then
        color, prefix = HUD.COL_RECEIVED_S, "★ "
        show_popup = false  -- bulk-dump silencer
    elseif sender ~= me and sender > 0 then
        color, prefix = HUD.COL_RECEIVED_X, "← "
    end
    -- During pre-apply, silence all item toasts (self re-deliveries crowd out "Preparing world...").
    -- Items still log + apply; only the toast is suppressed.
    do
        local IA_mod = package.loaded["AP/ItemApply"]
        if IA_mod and IA_mod._allow_pre_apply and not IA_mod._gameplay_active then
            show_popup = false
        end
    end
    local label = prefix .. tostring(item_name or ("item " .. tostring(it.item)))
    if sender ~= me and sender > 0 then
        local alias = APClient:get_alias(sender)
        if alias and alias ~= "" then
            label = label .. " (from " .. alias .. ")"
        else
            label = label .. " (from player " .. sender .. ")"
        end
    end
    -- A trap shows its own "Received ... Trap" notice when it is acted on (ItemApply), so the item popup
    -- is left off for it: one notice, and none for a replay the fired-floor drops.
    local trap_kind, trap_arg
    if item_name then trap_kind, trap_arg = ItemApply.trap_kind(item_name) end
    if trap_kind then show_popup = false end
    HUD.push_log(label, color, show_popup)

    if item_name then
        ItemApply.apply_item(item_name)
        local RLi = package.loaded["AP/runlog"]
        if RLi then RLi.event("INFO", "items", "Applied " .. tostring(item_name)) end
        -- Traps (Fatigue and the rest) are one-shot, keyed on the item's server index so a
        -- reconnect re-dump can't replay them. Everything else re-derives from counts and doesn't care.
        if trap_kind then
            if sender ~= me and sender > 0 then
                local alias = APClient:get_alias(sender)
                ItemApply._trap_from[tonumber(it.index) or -1] = (alias and alias ~= "") and alias or ("player " .. sender)
            end
            ItemApply.on_trap_received(trap_kind, trap_arg, tonumber(it.index) or -1)
        end
    end
end

-- Outgoing location check -> "You sent ITEM to PLAYER (LOCATION)". Reads the scout cache (filled
-- by the location_info handler); falls back to "→ loc N" if the scout response hasn't returned.
APClient.on_check_sent = function(loc_id)
    local entry = APClient._scout_cache and APClient._scout_cache[loc_id]
    if not entry or not entry.item_name or entry.item_name == "" then
        -- The scout for it has not answered yet (they arrive in batches over the first few
        -- seconds), so the item is unknown; the location's name is still in the data package.
        local name = APClient.location_name and APClient:location_name(loc_id)
        HUD.push_log(name and ("You sent a check: " .. name) or "You sent a check", HUD.COL_SENT)
        return
    end

    local me = APClient.slot_number or -1
    local recipient
    if entry.player == me then
        recipient = "yourself"
    elseif entry.player_name and entry.player_name ~= "" then
        recipient = entry.player_name
    else
        recipient = "player " .. tostring(entry.player)
    end

    local loc_name = (entry.location_name and entry.location_name ~= "")
        and entry.location_name
        or ("loc " .. tostring(loc_id))

    local msg = ("You sent %s to %s (%s)"):format(entry.item_name, recipient, loc_name)
    HUD.push_log(msg, HUD.COL_SENT)
end

APClient.on_slot_connected = function(slot_data)
    lc_event("on_slot_connected")  -- TITLE→CONNECTING (no-op if reconnect in GAMEPLAY)
    log("[AP] slot_connected — slot data summary:")
    -- The first STATE line of the session, once the server's counts have arrived.
    gt_defer(3000, function()
        local RL = package.loaded["AP/runlog"]
        if RL then RL.snapshot(); RL.reset_snapshot_clock() end
    end)
    pcall(function()
        if slot_data.starting_section then
            log("  starting_section: " .. tostring(slot_data.starting_section))
        end
        if slot_data.starting_series and #slot_data.starting_series > 0 then
            log(("  starting_series: %d entries (first 3: %s)"):format(
                #slot_data.starting_series,
                table.concat({slot_data.starting_series[1] or "",
                              slot_data.starting_series[2] or "",
                              slot_data.starting_series[3] or ""}, " | ")))
        end
        if slot_data.series_order then
            log(("  series_order: %d entries"):format(#slot_data.series_order))
        end
        if slot_data.bookcase_counts then
            local total = 0
            for _, c in pairs(slot_data.bookcase_counts) do total = total + c end
            log(("  bookcase_counts: %d sections, %d bookcases total"):format(
                (function() local n = 0; for _ in pairs(slot_data.bookcase_counts) do n = n + 1 end; return n end)(),
                total))
        end
        if slot_data.seed then
            log("  seed: " .. tostring(slot_data.seed))
        end
    end)

    -- Redirect save slot to a per-seed name so AP runs don't clobber the
    -- player's normal Sav.sav.
    local seed = sanitize_slot(slot_data and slot_data.seed or "unknown")
    -- Re-open the crash ledger now that we know the seed (header carries it for triage).
    pcall(function() trace.init({ version = MOD_VERSION, seed = seed, flags = diag_flags_str() }) end)
    local slot_num = tostring(APClient.slot_number or -1)
    local ap_slot_name = ("Sav_AP_%s_%s"):format(seed, sanitize_slot(slot_num))
    set_save_slot(ap_slot_name)

    -- No forced world reload on connect. It existed to make the title-behind
    -- world pick up the redirected save file, but nothing reads SaveGameName
    -- any more, so it reloaded an identical world -- costing a load screen and
    -- leaving the player unable to reach New Game.

    -- Update title-screen buttons + Text_Version line. Deferred a tick so the redirected
    -- SaveGameName is the one we read. Marshalled to the game thread: this fires ~58ms after
    -- connect, i.e. inside the item-apply burst, and it walks actors (FindAllOf), reads the save
    -- system (DoesSaveGameExist) and writes UMG -- none of which may run off-thread.
    gt_defer(50, _title_refresh)

    -- HUD: status line + clear stale log entries from prior connect.
    HUD.set_status(("AP: connected as %s (slot #%s)"):format(
        tostring(APClient.slot or "?"),
        tostring(APClient.slot_number or -1)),
        HUD.COL_STATUS_OK)
    HUD.clear_log()
    -- Connect menu: status + auto-hide on success (pre-apply status then surfaces on Text_Version).
    if _G._librarian_menu then
        _G._librarian_menu.set_status(
            ("Connected as %s — preparing world..."):format(
                tostring(APClient.slot or "?")),
            "ok")
        _G._librarian_menu.hide()
    end
    -- Reset goal latch so this fresh connection can fire STATUS_GOAL again. `reached` gates the
    -- catch-up loop, so leaving it set would stop a new seed ever re-opening the way out.
    _goal.sent, _goal.reached = false, false
    _goal.milestones = {}
    _bh.goal_reached, _bh.barrier_dropped = false, false
    _goal.idle_ticks = 0

    -- Persist working connection info so next launch auto-fills.
    pcall(function()
        APConfig.save(AP_CONFIG_PATH, APClient.server, APClient.slot, APClient.password)
        log("[AP] saved working connection info to ap_config.json")
    end)

    -- Hand slot data to ItemApply; it will flush any queued items.
    ItemApply.set_slot_data(slot_data)

    -- Pre-apply is decided once the run's slot record comes back, not here:
    -- warding the title-behind world only pays off if that world might be this
    -- run's save. A mid-gameplay reconnect keeps its existing loops.

    -- Fatigue traps fire once ever. The highest fired index lives in server storage under a
    -- per-slot key (created at -1 on first connect); read it back and route into ItemApply,
    -- which holds received traps until the floor lands. New traps raise the floor via storage_max.
    -- on_storage is a single function slot, cleared on every connect, so every
    -- reader has to share one dispatch table -- a second bare assignment would
    -- silently drop whichever handler lost the race.
    local storage_handlers = {}
    APClient.on_storage = function(k, v)
        local h = storage_handlers[k]
        if h then pcall(h, v) end
    end

    if (tonumber(slot_data.attunement) or 0) ~= 0 then
        local fatigue_key = ("librarian_fatigue_fired_%d"):format(APClient.slot_number or 0)
        ItemApply._fatigue_persist = function(idx) APClient:storage_max(fatigue_key, idx) end
        storage_handlers[fatigue_key] = function(v) ItemApply.set_fatigue_floor(v) end
        APClient:storage_read(fatigue_key, -1)
    end

    -- Which save slot this run owns. The server copy is authoritative (it
    -- survives a reinstall and cannot be forged by copying local files); the
    -- local file is the fallback and is also what lets the title screen know
    -- the slot before any connection exists.
    SaveIdentity.reset()
    local ap_slot = APClient.slot_number or 0
    local slot_key = ("librarian_save_slot_%d"):format(ap_slot)
    SaveIdentity.storage_key = slot_key
    SaveIdentity.seed = seed
    SaveIdentity.ap_slot = ap_slot

    local from_local = SaveIdentity.read_local(seed, ap_slot)
    if from_local then
        SaveIdentity.slot, SaveIdentity.slot_source = from_local, "local"
    end

    storage_handlers[slot_key] = function(v)
        local n = tonumber(v)
        -- A save brought over from another PC with the save sharing tool. When the slot it came from was
        -- taken here, it sits in another slot and the local record is marked "moved"; the server still
        -- names the old slot, which on this PC holds a different save. Only while that imported save is
        -- really on disk does the local record win: the server is told the new slot and the mark is
        -- dropped, so every later connect follows the server again.
        if SaveIdentity.imported then
            SaveIdentity.imported = false
            if from_local and SaveIdentity.slot_exists(from_local, false) == true then
                if n ~= from_local then
                    pcall(function() APClient:storage_write(slot_key, from_local) end)
                    log(("[save-id] imported save: slot %d here, server named %s -- server updated")
                        :format(from_local, tostring(n)))
                end
                n = from_local
                SaveIdentity.write_local(seed, ap_slot, from_local)
            end
        end
        -- The server seeds this key to -1 when absent, which means "never claimed".
        if n and n >= SaveIdentity.SLOT_MIN and n <= SaveIdentity.SLOT_MAX
                and SaveIdentity.slot_exists(n, false) == false then
            -- The record names a save that is gone: the player deleted it. Adopting it strands the
            -- run -- auto-load waits for a save that is not there, auto-New-Game and the claim both
            -- require a nil slot, so pressing New Game by hand never claims one either, the identity
            -- never verifies and warding stays off. That is the "sat at the title with nothing
            -- warded" report.
            --
            -- Nothing is erased here, and the slot is deliberately left set. A missing save is not
            -- proof the run is over: the player may have moved their saves, or copied them to
            -- another machine. Clearing the records at this point would throw away the only binding
            -- between this seed and its progress, and it cannot be reconstructed.
            --
            -- So say so and let them decide. Continue is already disabled (there is nothing to
            -- load), New Game is enabled, and pressing it is the confirmation -- the records are
            -- cleared there, not here. Doing nothing is the safe answer: restore the save file,
            -- reconnect, and the run picks up exactly where it was.
            --
            -- Only an explicit false counts. slot_exists returns nil when the check itself failed,
            -- and warning on a failed read would push people into starting over for no reason.
            SaveIdentity.save_missing = n
            log(("[save-id] recorded slot %d is missing on disk -- holding the record; "
                .. "New Game will start this seed over, doing nothing keeps it"):format(n))
            pcall(function()
                if HUD and HUD.notify then
                    HUD.notify(("AP: this run's save (slot %d) is missing. Press New Game to start "
                        .. "this seed over, or restore the save file and reconnect to keep your progress.")
                        :format(n), 45.0)
                end
            end)
            pcall(function()
                if _G._librarian_menu and _G._librarian_menu.set_status then
                    _G._librarian_menu.set_status(
                        ("Save for slot %d is missing — New Game starts over, or restore it and reconnect")
                            :format(n), "warn")
                end
            end)
        elseif n and n >= SaveIdentity.SLOT_MIN and n <= SaveIdentity.SLOT_MAX then
            SaveIdentity.slot, SaveIdentity.slot_source = n, "server"
            if n ~= from_local then SaveIdentity.write_local(seed, ap_slot, n) end
            log(("[save-id] server says slot %d"):format(n))
        else
            log(("[save-id] no slot recorded on server (local=%s) -- fresh run"):format(
                tostring(from_local)))
            -- The local file is only a fallback, and it is read before this reply arrives. If it
            -- named a save that is gone, warn the same way rather than discarding it: the server
            -- has no claim on this seed, so the local line is the last thing tying it to a save.
            if SaveIdentity.slot and SaveIdentity.slot_exists(SaveIdentity.slot, false) == false then
                SaveIdentity.save_missing = SaveIdentity.slot
                log(("[save-id] local record names slot %d, which is missing on disk -- holding it")
                    :format(SaveIdentity.slot))
                pcall(function()
                    if HUD and HUD.notify then
                        HUD.notify(("AP: this run's save (slot %d) is missing. Press New Game to start "
                            .. "this seed over, or restore the save file and reconnect to keep your progress.")
                            :format(SaveIdentity.slot), 45.0)
                    end
                end)
            end
        end
        log("[save-id] " .. SaveIdentity.describe())

        -- A fresh run needs a slot of its own. With every mod slot taken the game would still start
        -- a New Game and save it wherever it likes, so stop here: no New Game, no connection.
        if not SaveIdentity.slot and SaveIdentity.all_slots_taken() then
            SaveIdentity.refuse_slots_full("connect")
            gt_defer(50, function() APClient:disconnect("no free AP save slot") end)
            return
        end

        -- Only a returning run has a world worth warding before the player
        -- enters it. A fresh run goes straight to New Game, which rebuilds the
        -- world anyway, so warding the title-behind one would only make the
        -- player wait for work that is about to be discarded.
        local returning = SaveIdentity.slot
            and (SaveIdentity.slot_exists(SaveIdentity.slot, false) == true)
        if returning and not ItemApply._gameplay_active then
            SaveIdentity.title_preapply = true
            log(("[save-id] returning run (slot %d) → pre-apply the title world")
                :format(SaveIdentity.slot))
            start_gameplay_loops()
        elseif not returning then
            log("[save-id] fresh run → no title warding; New Game only")
        end

        -- The reply is asynchronous and decides which buttons make sense, so
        -- re-run the gating now that the run's slot is known. This is also the point at which
        -- "no slot" becomes trustworthy rather than merely unanswered, which auto-New-Game waits on.
        SaveIdentity.slot_resolved = true
        pcall(function() update_title_buttons() end)
    end
    APClient:storage_read(slot_key, -1)

    -- Let the starting-item dump flow during pre-apply: items update derived state but their
    -- per-item flush is suppressed (ItemApply.apply_item), so the settle loop wards once with final
    -- state instead of ward-then-unwarding the starting series on every item.
    APClient:set_in_game(true)

    -- Pre-apply takes ~10-20s and the screen sits still for it, so say something. It no longer
    -- mentions Continue: the mod loads the run, or starts a new one, without the player pressing
    -- anything. Shorter than the old 30s toast, which used to outlive the wait it described.
    if HUD and HUD.notify then
        HUD.notify("AP: Connected, preparing your world...", 15.0)
    end
end

APClient.on_disconnected = function()
    log("[AP] disconnected")
    restore_save_slot()
    _goal.sent, _goal.reached = false, false
    _goal.milestones = {}
    _bh.goal_reached, _bh.barrier_dropped = false, false
    _goal.idle_ticks = 0
    -- Clear pre-apply state so a reconnect starts fresh (else buttons enable early / settle thinks
    -- it's done).
    local IA = package.loaded["AP/ItemApply"]
    if IA and IA.clear_pre_apply then IA.clear_pre_apply() end
    _pre_apply_settle_state = nil
    -- Drop the run's slot and verdict. Leaving them set would let the mirror
    -- keep writing to that slot after the run has ended.
    local SId = package.loaded["AP/SaveIdentity"]
    if SId then SId.reset() end
    -- Disconnected: both gameplay buttons return to disabled-by-default.
    gt_defer(50, _title_refresh)
    HUD.set_status("AP: disconnected — F4 for menu, F9 to reconnect", HUD.COL_STATUS_BAD)
    -- Connect menu: re-show + status. Repopulate fields from current
    -- APClient values so the player can edit and retry.
    if _G._librarian_menu then
        _G._librarian_menu.show()
        _G._librarian_menu.set_status("Disconnected", "bad")
    end
    -- A refusal outlives the disconnect it caused: keep it on screen instead of the plain banner.
    local SIs = package.loaded["AP/SaveIdentity"]
    if SIs and SIs.slots_full then SIs.refuse_slots_full("disconnected") end
end

APClient.on_slot_refused = function(reason)
    log("[AP] slot refused: " .. tostring(reason))
    HUD.set_status("AP: slot refused — " .. tostring(reason), HUD.COL_STATUS_BAD)
    gt_defer(50, _title_status_only)
    -- Connect menu: leave open (already up from the Connect click) and
    -- surface the refusal reason. Don't call show() — if the user closed
    -- it between click and refused, respect that.
    if _G._librarian_menu then
        _G._librarian_menu.set_status("Refused: " .. tostring(reason), "bad")
    end
end

-- Initialize the client (loads config + starts LoopAsync poll thread).
-- Connection is NOT triggered automatically — press F9 to connect.
APClient:init(AP_CONFIG_PATH)
-- Stage 1 single-thread fix: when POLL_ON_GAME_THREAD is on, the game-thread pawn tick (registered in
-- register_bp_hooks_once) owns AP client create+poll+apply; the async loop stays idle while it fires.
-- Both consult APClient._poll_on_game_thread.
APClient._poll_on_game_thread = diag_on("POLL_ON_GAME_THREAD")
if APClient._poll_on_game_thread then
    log("[single-thread] POLL_ON_GAME_THREAD ON -- AP client will poll on the BP_LibrarianCharacter game-thread tick")
end

-- Initial HUD status. Wait briefly so the world exists for PrintString's WorldContextObject.
-- On the game thread: set_status enqueues into the same _notif_queue the HUD drain now reads
-- from the game thread, and a cross-thread write to that table is the rc3 crash class.
local function _initial_hud_status()
    -- The delay is tick time now, so this can land after a fast connect; don't overwrite it.
    if APClient._slot_connected then return end
    HUD.set_status(
        ("AP: not connected (server=%s, slot=%s) — F4 for menu, F9 to connect"):format(
            tostring(APClient.server or "?"),
            tostring(APClient.slot or "?")),
        HUD.COL_STATUS_WARN)
end
gt_defer(2000, _initial_hud_status)

-- F9: connect to Archipelago (or trigger a reconnect if the socket dropped). Not F12: Steam and
-- most capture tools take a screenshot on it.
-- Keybind callbacks fire on the UE4SS input thread, so the handler only sets a scalar; the master
-- tick does the work on the game thread. Same discipline probe.lua already applies to its binds.
RegisterKeyBind(Key.F9, function() _gt_pending_f9 = true end)

log("Press F9 to connect to Archipelago.")

-- ============================================================
-- Connection menu (F4 toggle, default on)
-- ModActor (LibrarianAPHUDFix.pak) hosts a UMG widget (Server/Slot/Password + Connect). The
-- menu_* helpers below drive it; status callbacks show Connecting/Connected/Refused in-widget.
-- ============================================================
local _menu_initial_shown = false
-- Gate the initial show on M01: the Intro level also spawns a ModActor, but its widget dies when
-- Intro unloads, so wait until we know we're on M01.
_G._librarian_menu_m01_loaded = _G._librarian_menu_m01_loaded or false

local function _get_mod_actor()
    local a = FindFirstOf("ModActor_C")
    if a and a:IsValid() then return a end
    return nil
end

local function _menu_color(status)
    if status == "ok"   then return 0.4,  0.85, 0.4  end
    if status == "warn" then return 0.95, 0.85, 0.3  end
    if status == "bad"  then return 0.85, 0.3,  0.3  end
    return 0.85, 0.85, 0.85
end

local function menu_set_status(text, status)
    -- Kept for the next show: the window is rebuilt each time it opens, and a status sent while
    -- it is shut lands nowhere.
    _G._librarian_menu_status = { text = text, status = status }
    local ma = _get_mod_actor()
    if not ma then log("[menu] set_status: no ModActor_C"); return end
    local r, g, b = _menu_color(status or "neutral")
    local ok, err = pcall(function() ma:SetConnectStatus(text, r, g, b) end)
    if not ok then log("[menu] set_status FAILED: " .. tostring(err)) end
end

local function menu_set_fields(server, slot, password)
    local ma = _get_mod_actor()
    if not ma then log("[menu] set_fields: no ModActor_C"); return end
    local ok, err = pcall(function() ma:SetConnectFields(server or "", slot or "", password or "") end)
    if not ok then log("[menu] set_fields FAILED: " .. tostring(err)) end
end

-- The window is a Border in a canvas slot anchored to stretch across the screen with a fixed
-- right margin, so its width is whatever the viewport leaves over: about 290 on a 1080p Windows
-- screen, about 90 on a 16:10 or DPI-scaled one (the Linux reports), and the fields, plain
-- EditableText sized to their text, clip inside that. Collapse the anchors so the panel has a
-- real size and the fields fill it, so nothing depends on the screen. Idempotent;
-- runs on the game thread each time the window is shown. Nested in menu_show rather than a
-- chunk-level local: the main chunk sits at Lua's 200-local ceiling.
local function menu_show()
  local MENU_W, MENU_MIN_H = 480, 340
  -- Every widget under the root, with its class name. Names are not variables on the widget
  -- (reading one back gives an invalid wrapper, not nil), so the tree is the only way in.
  local function menu_walk(widget, out, depth)
    if not (widget and widget:IsValid()) or depth > 8 then return end
    local cls, nm = "?", "?"
    pcall(function() cls = widget:GetClass():GetFName():ToString() end)
    pcall(function() nm = widget:GetFName():ToString() end)
    out[#out + 1] = { w = widget, cls = cls, name = nm }
    local n = 0
    pcall(function() n = widget:GetChildrenCount() end)
    for i = 0, n - 1 do
      local c = nil
      pcall(function() c = widget:GetChildAt(i) end)
      menu_walk(c, out, depth + 1)
    end
  end
  local function menu_fix_layout(w)
    if not (w and w:IsValid()) then return end
    local root = nil
    pcall(function() root = w.WidgetTree.RootWidget end)
    local found = {}
    menu_walk(root, found, 0)
    if not _G._librarian_menu_tree_logged then
      _G._librarian_menu_tree_logged = true
      local names = {}
      for _, e in ipairs(found) do names[#names + 1] = e.name .. ":" .. e.cls end
      log(("[menu] layout: tree (%d): %s"):format(#found, table.concat(names, ", ")))
    end
    local border = nil
    for _, e in ipairs(found) do
      if e.cls == "Border" then border = e.w; break end
    end
    if not border then log("[menu] layout: panel not found"); return end
    local slot = border.Slot
    local before, left, top = "?", 40, 40
    pcall(function() local sz = slot:GetSize(); before = ("%.0fx%.0f"):format(sz.X, sz.Y) end)
    pcall(function() local pos = slot:GetPosition(); left, top = pos.X, pos.Y end)
    pcall(function() border:ForceLayoutPrepass() end)
    local dw, dh = 0, 0
    pcall(function() local d = border:GetDesiredSize(); dw, dh = d.X, d.Y end)
    local want_w, want_h = math.max(MENU_W, dw), math.max(MENU_MIN_H, dh)
    -- Collapse the anchors onto their own minimum corner, so Size is a size again instead of a
    -- margin, and leave the position alone: the Blueprint places the panel relative to that
    -- corner (it reads 36,-358), and moving the anchor to the top-left put it off screen.
    local amin, amax = "?", "?"
    local anchored = pcall(function()
      local a = slot:GetAnchors()
      amin = ("%.2f,%.2f"):format(a.Minimum.X, a.Minimum.Y)
      amax = ("%.2f,%.2f"):format(a.Maximum.X, a.Maximum.Y)
      slot:SetAnchors({ Minimum = { X = a.Minimum.X, Y = a.Minimum.Y },
                        Maximum = { X = a.Minimum.X, Y = a.Minimum.Y } })
    end)
    local ok = pcall(function()
      slot:SetAutoSize(false)
      slot:SetSize({ X = want_w, Y = want_h })
    end)
    local after = "?"
    pcall(function() local sz = slot:GetSize(); after = ("%.0fx%.0f"):format(sz.X, sz.Y) end)
    log(("[menu] layout: panel slot was %s at %.0f,%.0f anchors %s..%s, desired %.0fx%.0f -> anchors %s, "
        .. "set %.0fx%.0f (%s, reads back %s)"):format(before, left, top, amin, amax, dw, dh,
        anchored and "collapsed" or "UNCHANGED", want_w, want_h, ok and "ok" or "FAILED", after))
  end
    local ma = _get_mod_actor()
    if not ma then log("[menu] show: no ModActor_C"); return end
    local path = "?"
    pcall(function() path = ma:GetFullName() end)
    log("[menu] show: calling ShowConnectMenu on " .. path)
    local ok, err = pcall(function() ma:ShowConnectMenu() end)
    if not ok then log("[menu] show FAILED: " .. tostring(err)); return end
    -- Probe: did the BP actually create + store the widget?
    local ref_status = "unset"
    pcall(function()
        local ref = ma.ConnectMenuRef
        if ref then
            local valid = false
            pcall(function() valid = ref:IsValid() end)
            if valid then
                local rpath = "?"
                pcall(function() rpath = ref:GetFullName() end)
                ref_status = "VALID widget = " .. rpath
            else
                ref_status = "INVALID widget reference"
            end
        else
            ref_status = "null (BP did not create widget)"
        end
    end)
    log("[menu] post-show: ConnectMenuRef = " .. ref_status)
    pcall(function() menu_fix_layout(ma.ConnectMenuRef) end)
    -- The Blueprint builds the window afresh on every show, empty. Fill it from the settings in
    -- use, which a working connect has also saved to ap_config.json.
    menu_set_fields(APClient.server, APClient.slot, APClient.password)
    local last = _G._librarian_menu_status
    if last then
        menu_set_status(last.text, last.status)
    else
        menu_set_status("Disconnected — enter details and Connect", "warn")
    end
end

local function menu_hide()
    local ma = _get_mod_actor()
    if not ma then log("[menu] hide: no ModActor_C"); return end
    log("[menu] hide: calling HideConnectMenu")
    local ok, err = pcall(function() ma:HideConnectMenu() end)
    if not ok then log("[menu] hide FAILED: " .. tostring(err)) end
end

local function menu_toggle()
    local ma = _get_mod_actor()
    if not ma then log("[menu] toggle: no ModActor_C"); return end
    -- Open or shut, read from the window itself, since its Close button shuts it without us. A
    -- reopen goes through menu_show so it is filled and sized like the first one.
    local open = nil
    pcall(function()
        local ref = ma.ConnectMenuRef
        if not (ref and ref:IsValid()) then open = false; return end
        local shown = ref:IsInViewport()
        pcall(function() shown = shown and ref:IsVisible() end)   -- hidden by collapsing, not removal
        open = shown and true or false
    end)
    if open == true then menu_hide(); return end
    if open == false then menu_show(); return end
    log("[menu] toggle: window state unreadable; leaving it to the Blueprint")
    local ok, err = pcall(function() ma:ToggleConnectMenu() end)
    if not ok then log("[menu] toggle FAILED: " .. tostring(err)) end
    menu_set_fields(APClient.server, APClient.slot, APClient.password)
end

-- Expose to other modules (used by on_slot_connected / on_disconnected /
-- on_slot_refused handlers above, which were defined before this section).
_G._librarian_menu = {
    set_status    = menu_set_status,
    set_fields    = menu_set_fields,
    show          = menu_show,
    hide          = menu_hide,
    toggle        = menu_toggle,
    enter_vanilla = enter_vanilla_mode,
}

-- Input thread: set a scalar only. menu_toggle walks actors and builds a UMG widget, none of which
-- may run off the game thread. Drained by the master tick.
RegisterKeyBind(Key.F4, function() _gt_pending_f4 = true end)

-- DEV: fire the Recall Stone once per press. Same discipline as the two above -- the handler sets a
-- boolean and nothing else, since a key runs on a third thread and reaching into the game from there
-- is the corruption everything else here was rewritten to avoid.
-- Inert unless MAGIC_TEST_RECALL_STONE is on, so a stray press cannot rearrange a real run.
RegisterKeyBind(Key.F6, function() _gt_pending_f6 = true end)
-- F7: vouch for the loaded save after a layout-mismatch refusal. Same input-thread discipline.
RegisterKeyBind(Key.F7, function() _gt_pending_f7 = true end)
-- F8: the diagnostic report, to the log.
RegisterKeyBind(Key.F8, function() _gt_pending_f8 = true end)

-- DEV: feasibility probe harness (AP/probe.lua). Loads only when diag PROBE_MODE is EXPLICITLY
-- true -- diag_on() defaults missing flags to ON, so gate on the raw table value to keep the
-- probe out of normal builds. Strip this block + AP/probe.lua before shipping.
do
    local _pok, _pf = pcall(require, "diag_flags")
    if _pok and type(_pf) == "table" and _pf.PROBE_MODE == true then
        local ok, err = pcall(function() require("AP/probe") end)
        if ok then log("[probe] AP/probe loaded (PROBE_MODE on)")
        else log("[probe] failed to load AP/probe: " .. tostring(err)) end
    end
end

-- Poll for ModActor on startup and show the menu once. Subsequent shows
-- are user-driven via F4 — auto-show on disconnect is handled in the
-- on_disconnected handler.
-- On the game thread: it walks actors (FindFirstOf), reads GetFullName and constructs the menu
-- widget. Returning true latches the step off, the same contract gt_loop and LoopAsync share.
gt_loop("menu_show", 500, function()
    if _menu_initial_shown then return true end
    if APClient._slot_connected then
        _menu_initial_shown = true
        log("[menu] initial-show suppressed (already connected)")
        return true
    end
    if not _G._librarian_menu_m01_loaded then
        return false  -- still on Intro / not yet at title screen
    end
    local ma = _get_mod_actor()
    if not ma then return false end  -- ModActor not spawned yet, keep polling
    -- Make sure FindFirstOf returned an M01-level ModActor, not a stale
    -- Intro one. Intro-level actors persist briefly after LoadMap post.
    local path = "?"
    pcall(function() path = ma:GetFullName() end)
    if not path:find("PL_M01", 1, true) then
        log("[menu] initial-show: skipping stale ModActor (" .. path .. ")")
        return false
    end
    _menu_initial_shown = true
    log("[menu] ModActor found on M01; running initial show + prefill")
    menu_show()
    return true
end)

log("Press F4 to toggle the connection menu.")
