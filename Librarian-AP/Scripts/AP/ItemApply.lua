-- AP/ItemApply.lua
-- Translates received AP items into game-state mutations.
--
-- Two warding axes:
--   • Per-book by SERIES: a book is unwarded iff its series is in _series_unlocked.
--     Ward = SetActorHiddenInGame(true) + collision-off (hide title, block pickup).
--   • Per-bookcase by SECTION: cases sorted, visible_count = _shelves_open[section].
--     Each Progressive Shelf Unlock (X) reveals one more case in section X.
-- Major Magic = UpgradePlayer(idx) (guarded by _ap_grant vs the main.lua hook echo).
-- Minor Magic abilities aren't items — earned from the in-world chest each key opens.
--
-- Derived state:
--   _series_unlocked = { [series] = true } from N unlocks × series_per_unlock into series_order.
--   _shelves_open    = { [section] = open_count }; section active iff >= 1, visible cases = count.

local M = {}

local LOG_PREFIX = "[ItemApply]"
local function log(msg) print(LOG_PREFIX .. " " .. tostring(msg)) end

-- Crash-hunt instrumentation (see CRASH_HANDOFF.md). trace = durable breadcrumb ledger;
-- _diag_on = bisection switches (default on). Both pcall-guarded so a missing module is safe.
local trace = (function()
    local ok, t = pcall(require, "AP/trace")
    if ok and type(t) == "table" and t.begin then return t end
    return { init = function() end, begin = function() end, finish = function() end, mark = function() end }
end)()
local _DIAG = (function()
    local ok, t = pcall(require, "diag_flags")
    return (ok and type(t) == "table") and t or {}
end)()
local function _diag_on(flag)
    local v = _DIAG[flag]
    if v == nil then return true end
    return v and true or false
end

-- Run fn on the GAME THREAD via ExecuteInGameThread. LoopAsync callbacks run on a
-- separate async thread, so warding writes from there race the engine's collision/render/
-- cluster-tree workers -> crash (CRASH_HANDOFF.md). `flag` gates the marshal for bisection;
-- falls back to inline when off or ExecuteInGameThread is missing, so loading never breaks.
-- Cached once at load: single-thread (pawn-tick) mode. When on, warding runs inline on the caller
-- (already the game thread) -- no async pump marshal (Stage 2 single-thread fix).
M._poll_on_game_thread = _diag_on("POLL_ON_GAME_THREAD")

local function _on_game_thread(fn, flag)
    if M._poll_on_game_thread then return fn() end   -- single-thread: run inline on the pawn tick
    if _diag_on(flag) and type(ExecuteInGameThread) == "function" then
        M._pump_enqueue(fn)
    else
        fn()
    end
end

-- ============================================================================
-- Ward pump: ONE serialized game-thread drain for every warding marshal.
-- ----------------------------------------------------------------------------
-- L1 (book actors), L2 (bookcases), L3 (HISM pile, from main.lua), and the
-- reconcile write pass all append a work unit to ONE FIFO; the pump drains it
-- ONE AT A TIME via ExecuteInGameThread, so at most one marshal is ever in
-- flight. That moves the writes onto the game thread (killing the off-thread
-- render race) while keeping the concurrent-marshal count at 1 -- structurally
-- under UE4SS #1180 regardless of burst size. Producers keep their own chunking,
-- LoopAsync reschedule, and re-entry guards verbatim; the ONLY change is that the
-- marshal point (_on_game_thread / main.lua on_game_thread) enqueues here instead
-- of calling ExecuteInGameThread directly. FIFO preserves the existing
-- L2-before-L1 order (flush_apply enqueues L2 first).
-- Threading: enqueue + pop run on the async (LoopAsync) thread; _pump_busy is set
-- async and cleared in the game-thread closure -- the same cross-thread flag
-- pattern used elsewhere for one-in-flight game-thread work.
-- ============================================================================
local PUMP_MS   = 25     -- drain cadence (between the ~16ms frame and the 50ms chunk delay)
M._ward_q       = {}
M._ward_q_head  = 1
M._ward_q_tail  = 0
M._pump_busy    = false
M._pump_gen     = 0
M._pump_started = false

-- Append a game-thread work unit, stamped with the current world epoch. A reload
-- between enqueue and drain bumps the epoch; the pump drops the unit before it
-- marshals -- the L1 chunk worker has no epoch guard of its own, so this is it.
function M._pump_enqueue(fn)
    M._ward_q_tail = M._ward_q_tail + 1
    M._ward_q[M._ward_q_tail] = { run = fn, epoch = M._world_epoch or 0 }
end

-- True when nothing is queued and no marshal is in flight. The title-settle loop
-- gates Continue on this so the menu doesn't re-enable mid-drain.
function M._pump_idle()
    return (not M._pump_busy) and (M._ward_q_head > M._ward_q_tail)
end

local function _pump_tick()
    -- One marshal at a time. The busy gate clears only via the closure (gen-guarded
    -- below) or reset_hism_state. There is deliberately NO time-based watchdog: a
    -- closure that never runs means the game thread is stalled/dead, and the gate then
    -- correctly PAUSES the pump until the thread resumes (the queued closure clears it).
    -- Force-clearing during a stall would issue overlapping marshals -- the very #1180
    -- abort the pump exists to prevent. The title-settle drain cap (main.lua) keeps a
    -- stalled pump from soft-locking the menu on its own.
    if M._pump_busy then return false end
    if M._ward_q_head > M._ward_q_tail then return false end   -- queue empty
    local unit = M._ward_q[M._ward_q_head]
    M._ward_q[M._ward_q_head] = nil
    M._ward_q_head = M._ward_q_head + 1
    if not unit then return false end
    if (unit.epoch or 0) ~= (M._world_epoch or 0) then return false end   -- stale world -> drop
    if type(ExecuteInGameThread) ~= "function" then
        pcall(unit.run)   -- no marshal available (loading edge): run inline
        return false
    end
    M._pump_busy = true
    local gen = M._pump_gen
    if not M._pump_alive_logged then
        M._pump_alive_logged = true
        log("[ward-pump] alive: draining first unit on the game thread")
    end
    ExecuteInGameThread(function()
        -- Re-check the epoch INSIDE the closure (the world can reload between the
        -- async pop and this game-thread run). pcall so a throw still clears the gate.
        if (unit.epoch or 0) == (M._world_epoch or 0) then pcall(unit.run) end
        -- Unconditional, generation-guarded clear (finally-style). A reset mid-marshal
        -- bumped _pump_gen, so a stale closure leaves the new world's gate untouched.
        if gen == M._pump_gen then M._pump_busy = false end
    end)
    return false
end

-- Install the pump once. LoopAsync ticks in ALL phases (title + gameplay), so the
-- connect-time burst -- the worst crash window, behind the title menu -- is covered.
function M._ward_pump_start()
    if M._poll_on_game_thread then return end   -- single-thread: no async pump (warding runs inline)
    if M._pump_started then return end
    if type(LoopAsync) ~= "function" then return end
    M._pump_started = true
    LoopAsync(PUMP_MS, _pump_tick)
end

-- ============================================================================
-- Constants (mirror apworld/librarian/data.py + Locations.py)
-- ============================================================================

-- AP location ID layout (mirrors apworld/librarian/Locations.py)
local AP_BASE              = 1910000
local AP_LOC_SECTION_FIRST = AP_BASE + 500   -- 31 entries: section completions
local AP_LOC_FLOOR_FIRST   = AP_BASE + 550   -- 2 entries: Floor 1, Floor 2
local AP_LOC_LEVEL_FIRST   = AP_BASE + 560   -- 45 entries: Level 1..45
local AP_LOC_MILESTONE_FIRST = AP_BASE + 640 -- 22 entries: aligned to MILESTONE_THRESHOLDS order
local AP_LOC_ROW_COMPLETION_FIRST = AP_BASE + 1000 -- 50 entries: aligned to ROW_COMPLETION_THRESHOLDS order
local AP_MAX_PLAYER_LEVEL  = 45

-- section_id → ordinal in data.SECTIONS. Fallback when slot_data lacks
-- section_location_map; "Section Complete: <id>" loc = AP_LOC_SECTION_FIRST + SECTION_IDX[id].
-- Keep in lockstep with the SECTIONS tuple ordering.
local SECTION_IDX = {
    ["1A"] =  0, ["1B"] =  1, ["1C"] =  2, ["1D"] =  3, ["1E"] =  4,
    ["1F"] =  5, ["1G"] =  6, ["1H"] =  7, ["1I"] =  8, ["1J"] =  9,
    ["1K"] = 10, ["1L"] = 11, ["1M"] = 12, ["1N"] = 13,
    ["2A"] = 14, ["2B"] = 15, ["2C"] = 16, ["2D"] = 17, ["2E"] = 18,
    ["2F"] = 19, ["2G"] = 20, ["2H"] = 21, ["2I"] = 22, ["2J"] = 23,
    ["2K"] = 24, ["2L"] = 25, ["2M"] = 26, ["2N"] = 27, ["2O"] = 28,
    ["2P"] = 29, ["2Q"] = 30,
}

-- floor number → ordinal offset within AP_LOC_FLOOR_FIRST. Fallback when
-- slot_data lacks floor_location_map. Floor 1 → loc 1910550, Floor 2 → 1910551.
local FLOOR_IDX = {
    [1] = 0,
    [2] = 1,
}

-- Cumulative XP curve (mirrors data.py:XP_CURVE). Fallback for run_baseline_sync's
-- level catch-up when player.SkillLevelUpRowNum isn't readable; live BP read is primary.
-- Keep in lockstep with data.py XP_CURVE.
local XP_CURVE = {
    2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14, 16, 19, 22, 25, 29, 33, 37, 41,
    46, 50, 55, 61, 66, 72, 78, 84, 91, 98, 105, 112, 120, 127, 135,
    152, 161, 170, 179, 189, 200, 212, 225, 239, 254,
}

local UPGRADE = {
    JUMP                = 0,
    UPGRADE_BAG         = 1,
    UPGRADE_BAG_2       = 2,
    SHOW_MATCHING_SHELF = 3,
    JOGGING             = 4,
    SORT_BOOKS          = 5,
    AUTO_SHELVE         = 6,
    SHOW_SAME_TYPE_BOOK = 7,
    GRAB_SAME_TYPE_BOOK = 8,
}

-- AP item name → UpgradeAbility index. Progressive: each instance bumps level by 1.
local SKILL_ITEM_TO_ABILITY = {
    ["Progressive Sort"]          = UPGRADE.SORT_BOOKS,
    ["Progressive Shelf Guide"]   = UPGRADE.SHOW_MATCHING_SHELF,
    ["Progressive Insight"]       = UPGRADE.SHOW_SAME_TYPE_BOOK,
    ["Progressive Auto-Shelving"] = UPGRADE.AUTO_SHELVE,
    ["Progressive Assemble"]      = UPGRADE.GRAB_SAME_TYPE_BOOK,
}

-- Skill Mastery: a "<name> Mastery" item is interchangeable with a Progressive level -- both raise
-- the same skill, so 1 Mastery + 1 Progressive = level 2. Levels 1..max are native (UpgradePlayer);
-- each level past max instead retunes the top cd/at slot, steps 1..#cd. `max` must match the game's
-- *PreLevel array length: too low and the past-max curve never engages, too high and UpgradePlayer
-- no-ops past the cap and desyncs the applied counter. (Internally still called "attunement".)
local ATTUNE_SKILLS = {
    { name = "Sort",          prog = "Progressive Sort",          cls = "Skill_SortBook_C",            max = 5,  active = false,
      cd = { 3, 2, 1, 1, 1 } },
    { name = "Shelf Guide",   prog = "Progressive Shelf Guide",   cls = "Skill_ShowCorrentBookCase_C", max = 10, active = true,
      cd = { 4, 3, 2, 2, 1 },      at = { 65, 70, 75, 80, 85 } },
    { name = "Insight",       prog = "Progressive Insight",       cls = "Skill_ShowSameTypeBook_C",    max = 10, active = true,
      cd = { 18, 16, 14, 12, 11 }, at = { 45, 50, 55, 60, 65 } },
    { name = "Auto-Shelving", prog = "Progressive Auto-Shelving", cls = "Skill_AutoShelve_C",          max = 10, active = true,
      cd = { 8, 6, 5, 4, 3 },      at = { 60, 65, 70, 75, 80 } },
    { name = "Assemble",      prog = "Progressive Assemble",      cls = "Skill_GrabSameTypeBook_C",    max = 10, active = false,
      cd = { 8, 6, 4, 3, 3 } },
}

-- Progressive item -> { mastery = item name, max = native max }; Mastery item -> Progressive.
-- The "<name> Mastery" concat must match the names Items.py builds from its own _ATTUNE_SKILLS --
-- a mismatch is silent: the Mastery routes nowhere and the item no-ops.
local SKILL_INTERCHANGE = {}
local MASTERY_TO_PROG = {}
for _, _cfg in ipairs(ATTUNE_SKILLS) do
    SKILL_INTERCHANGE[_cfg.prog] = { mastery = _cfg.name .. " Mastery", max = _cfg.max }
    MASTERY_TO_PROG[_cfg.name .. " Mastery"] = _cfg.prog
end

-- Fatigue traps: one-shot debuffs. For FATIGUE_DURATION seconds the skill recovers at five
-- times its normal cooldown and stays active for a tenth of its normal time, then snaps back.
-- The highest fired item index is kept in server data storage, so a clean reconnect or a fresh
-- session won't replay old traps. A second trap on the same skill while one is running extends
-- the timer.
local FATIGUE_DURATION = 120
local FATIGUE_CD_MULT  = 5.0
local FATIGUE_AT_MULT  = 0.1

-- ============================================================================
-- State
-- ============================================================================

-- Static lookups (loaded from asset_idx_to_series.json on init).
M._asset_to_series  = {}  -- { [asset_idx_int] = series_name_string }
M._asset_to_section = {}  -- { [asset_idx_int] = section_id_string }
M._asset_to_volumes = {}  -- { [asset_idx_int] = volume_count_int (3/5/10) }

-- individual_series_items (set from slot_data in set_slot_data; defaults = grouped mode).
M._individual_series_items = false
M._series_item_to_series   = {}

-- BookSanity: each book is its own item AND its own check (set from slot_data; defaults = off).
-- Keys are the "<AssetIdx>|<Chapter>" the in-game book actor reports.
M._book_sanity_enabled = false
M._book_location_map   = {}  -- { ["<asset>|<chapter>"] = AP location id }
M._book_item_to_book   = {}  -- { ["Book: <series> Vol N"] = { asset, chapter } }
M._books_unlocked      = {}  -- { ["<asset>|<chapter>"] = true } from received book items
M._books_correct_seen  = {}  -- de-dupe: books whose correct-placement check already fired

-- AP-supplied per-seed data (set in set_slot_data()).
M._slot_data = nil

-- Per-session state.
M._received_counts   = {}  -- { [item_name] = count }
M._series_unlocked   = {}  -- { [series_name] = true }
M._shelves_open      = {}  -- { [section_id] = open_count }
-- Read-only {[series]=true} snapshot for the GAME-THREAD book hooks (REVEAL/grab-check).
-- They must NOT call _compute_unwarded_set: it allocates a table and iterates _series_unlocked on
-- the game thread, racing _recompute_state's mod-thread rebuild -> Lua-heap corruption / UE4SS abort
-- (the rc3 crash). Published atomically by _recompute_state; hooks do a single lookup, no alloc.
M._unwarded_snapshot = {}
-- {[series]=true} for series whose home bookcase is open, or nil when only_unward_shelfable_books
-- is off. Published by _recompute_state beside _unwarded_snapshot; read by book_rule.
M._case_open_snapshot = nil
-- Count of OnLevelUp events deferred off the game thread; drained by the 3s mod-thread loop.
M._pending_level_ups = 0

-- Fatigue-trap state. The floor is the highest item index whose trap already fired (read from
-- server data storage on connect); traps received before it arrives wait in _fatigue_pending.
-- _fatigue_active maps skill name -> debuff seconds remaining. _fatigue_persist is set by
-- main.lua and pushes a newly fired index back to storage.
M._fatigue_floor   = nil
M._fatigue_pending = {}
M._fatigue_active  = {}
M._fatigue_persist = nil
-- True while the live skill arrays hold attunement/fatigue edits, so a slot that turns the
-- system off knows to put the game's own values back once instead of leaving them modified.
M._attune_dirty    = false
-- The player's live carry max, captured from the game's SetHandingMaxNum (main.lua hook). nil
-- until the first capture; apply_bag_capacity grants up to its target by reading this back.
M._bag_live_max    = nil

-- True around AP-driven UpgradePlayer calls so the main.lua hook doesn't echo a check.
M._ap_grant = false

-- True once both slot_data + asset_data are loaded. Until then items only count.
M._initialized = false

-- True only during real gameplay (not title). Set by main.lua's LoadMap hook.
-- World mutations gate on this — touching actors at the title screen crashes.
M._gameplay_active = false

-- Pre-apply: warding runs behind the post-connect title screen so it completes
-- BEFORE Continue. main.lua keeps Continue disabled until _pre_apply_complete,
-- which the settle loop sets once the deferred tree-walk queue drains and stays empty.
M._allow_pre_apply = false
M._pre_apply_complete = false

-- Bumped every apply_item. The pre-apply settle loop watches it for "items quieted":
-- N idle ticks => fire one world-mutating flush_apply with the FINAL state, not N.
M._last_item_apply_tick = 0

-- Mid-gameplay reconnect: AP re-sends every received item one at a time. Without this,
-- each apply_item would flush_apply on partial state and flash every bookcase to hidden.
-- Set by set_slot_data() when it fires mid-gameplay; cleared by main.lua's reconnect-settle
-- watcher, which then fires ONE flush_apply with the fully rebuilt state.
M._reconnect_settle_active = false

-- Skill grants requested while not in gameplay; replayed on the gameplay-active transition.
M._pending_skill_grants = {}

-- Successful UpgradePlayer bumps per skill. Seeded from save's PlayerExtraData.SkillData
-- at apply-safe so already-applied levels don't re-trigger on reconnect.
M._applied_skill_counts = {}

-- Mutating book actors right after LoadMap crashes (sub-levels still streaming / actors
-- un-init), even with _gameplay_active. Set true only after a post-LoadMap delay + probe.
M._apply_safe = false

-- FindFirstOf walks the engine's whole object list: measured in game at 3 to 5 ms for an object
-- that exists and about 13 ms for one that does not. The periodic passes ask for the same few
-- long-lived objects every time, so the answer is kept while the world is confirmed stable
-- (apply-safe) and unchanged, and checked for validity on every use. Outside that window, and
-- for an object not found yet, every call is a plain FindFirstOf.
local _first_kept = {}
local function _first(cls)
    if not M._apply_safe then return FindFirstOf(cls) end
    local ep, gen = M._world_epoch or 0, M._safe_gen or 0
    local e = _first_kept[cls]
    if e and e.epoch == ep and e.gen == gen then
        local obj = e.obj
        local ok, valid = pcall(function() return obj:IsValid() end)
        if ok and valid then return obj end
    end
    local obj = FindFirstOf(cls)
    if obj and obj:IsValid() then
        _first_kept[cls] = { obj = obj, epoch = ep, gen = gen }
    else
        _first_kept[cls] = nil
    end
    return obj
end

-- Bookcase index (section_id → array of unique case actors), built at apply-time.
-- Reset on leaving gameplay (cases torn down on level reload).
M._section_to_cases = {}
M._cases_indexed    = false

-- Reverse lookup: case actor key → section_id.
M._case_to_section  = {}

-- Last-logged bookcase summary; only re-log on change (the 5s re-apply spammed it).
M._last_apply_log_key = nil

-- Already-sent row location IDs this session (de-dupe defense).
M._sent_row_locations = {}

-- Already-fired row-completion thresholds this session (de-dupe), keyed by threshold value.
M._sent_row_completions = {}

-- Already-fired book-completion thresholds this session (de-dupe), keyed by threshold value.
M._sent_book_completions = {}

-- Already-fired section completions this session (de-dupe, keyed by section_id).
-- Fires when every row location in the section is in _sent_row_locations.
M._sent_section_completions = {}

-- section_id → list of its row location IDs. Built once from slot_data.row_location_map.
M._section_to_row_locs = {}

-- Already-fired floor completions this session (de-dupe, keyed by floor int 1/2).
-- Fires when every row location across the floor's active sections is sent.
M._sent_floor_completions = {}

-- floor number → flat list of row location IDs in its active sections. Built from
-- _section_to_row_locs. Floor-goal seeds only have the active floor's entry.
M._floor_to_row_locs = {}

-- Highest level we've sent a "Reached Level N" check for. Synced to max of the XP curve
-- vs CurrentFinishedRowNum and APClient._sent_checks (max guards stale GameSaveData).
-- Subsequent level-ups arrive via on_level_up_event(), which catches up from _sent_checks
-- first (CurrentFinishedRowNum hasn't updated yet when OnLevelUp fires).
M._levels_reached = 0
M._level_baseline_done = false

-- Milestone thresholds already checked ({ [threshold] = true }).
M._milestones_sent = {}



-- BookCase actors not referenced by any CabinetLabel's CountBookCase — level-design
-- artifacts (cases tucked in walls). The placement system can still find them by aim
-- angle and accept an unreachable book = softlock, so they're kept permanently
-- hidden + collision-off by _apply_bookcases_to_world.
M._stray_cases = {}

-- One-shot: baseline sync runs only on first player movement after entering gameplay.
-- The title screen has the previous save loaded, so a GameSaveData read at apply-safe
-- can be stale; movement is a reliable "new save is live" signal.
M._baseline_sync_done = false

-- ============================================================================
-- Init
-- ============================================================================

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

--- Load asset_idx_to_series.json from disk and populate the static lookups.
function M.load_asset_data(path)
    path = path or "Mods/Librarian-AP/Scripts/AP/asset_idx_to_series.json"
    local raw = read_file(path)
    if not raw then
        log("ERROR: asset data not found at " .. tostring(path))
        return false
    end
    local APConfig = require("AP/APConfig")
    if not APConfig.decode then
        log("ERROR: APConfig.decode not exposed; update APConfig.lua")
        return false
    end
    local ok, parsed = pcall(APConfig.decode, raw)
    if not ok or type(parsed) ~= "table" then
        log("ERROR: failed to parse asset data: " .. tostring(parsed))
        return false
    end

    local count = 0
    for idx_str, info in pairs(parsed) do
        local idx = tonumber(idx_str)
        if idx and type(info) == "table" then
            M._asset_to_series[idx] = info.name
            M._asset_to_section[idx] = info.section
            M._asset_to_volumes[idx] = tonumber(info.volumes) or 0
            count = count + 1
        end
    end
    log(("Loaded %d asset entries"):format(count))
    return true
end

--- Called by main.lua on slot-connect. Stores seed orderings and resets per-connection
--- state. AP re-sends all items on (re)connect, so reset _received_counts to avoid double-counts.
function M.set_slot_data(slot_data)
    M._slot_data = slot_data
    -- Same-slot MID-GAMEPLAY reconnect. Clearing _applied_skill_counts would zero the
    -- `applied >= target` guard, so AP's reconnect item re-dump re-issues UpgradePlayer against
    -- skills already at level -> over-level. Re-seeding from the save can't cover it: the seed runs
    -- only on the apply-safe false->true edge, and SkillData reads 0 between save events.
    local midgame_reconnect = M._gameplay_active and M._apply_safe
    -- BookVisibility option. true = HIDE warded books (default); false = "stacks" = visible
    -- but non-grabbable. The three hide paths gate on this so stacks keeps only collision-off.
    -- "~= stacks" defaults any missing/unknown value to the safe hide.
    M._book_hide_mode = (slot_data and slot_data.book_visibility ~= "stacks")
    log(("[book-vis] mode=%s (slot_data.book_visibility=%s)%s"):format(
        M._book_hide_mode and "HIDDEN" or "stacks",
        tostring(slot_data and slot_data.book_visibility),
        M.lever_on() and ", locked books held by the pile lever" or ""))
    M._received_counts    = {}
    M._series_unlocked    = {}
    M._shelves_open       = {}
    M._unwarded_snapshot  = {}
    -- Every case counts as shut until the items arrive, so the gate holds books back meanwhile.
    M._case_open_snapshot = (slot_data and slot_data.only_unward_shelfable_books == 1) and {} or nil
    M._pending_level_ups  = 0
    -- Fatigue: re-read the fired-floor from server storage each connect and drop traps queued
    -- against a stale connection; main.lua re-wires the persist hook per connection. Running
    -- debuffs stay -- a same-slot reconnect doesn't cure fatigue.
    M._fatigue_floor      = nil
    M._fatigue_pending    = {}
    M._fatigue_persist    = nil
    if M._traps_reset then M._traps_reset() end
    M._pending_skill_grants = {}
    if not midgame_reconnect then
        M._applied_skill_counts = {}
    end
    M._sent_row_locations = {}
    M._sent_row_completions = {}
    M._sent_book_completions = {}
    M._sent_section_completions = {}
    M._section_to_row_locs = {}
    M._sent_floor_completions = {}
    M._floor_to_row_locs = {}
    M._last_applied_series_unlocked = {}
    M._levels_reached = 0
    M._level_baseline_done = false
    M._milestones_sent = {}
    M._baseline_sync_done = false
    M._stale_save_logged = false
    M._books_placed_observed = 0
    M._books_placed_peak = 0
    M._initialized = next(M._asset_to_series) ~= nil
    if not M._initialized then
        log("WARNING: slot data set but asset data not loaded; init incomplete")
        return
    end

    log("slot_data version=" .. tostring(slot_data.version or "?"))
    do local VC = package.loaded["AP/VersionCheck"]; if VC then pcall(function() VC.check(slot_data.version) end) end end

    -- Derived lookups (per-seed, built once) so the per-book warding decision is cheap:
    --   _series_to_section[name]     = section_id
    --   _series_to_asset_idx[name]   = numeric AssetIdx
    --   _section_bookcase_count[sid] = case count for that section
    M._series_to_section = {}
    M._series_to_asset_idx = {}
    for aidx, sname in pairs(M._asset_to_series) do
        M._series_to_section[sname] = M._asset_to_section[aidx]
        M._series_to_asset_idx[sname] = aidx
    end
    M._section_bookcase_count = {}
    if type(slot_data.bookcase_counts) == "table" then
        for sid, n in pairs(slot_data.bookcase_counts) do
            M._section_bookcase_count[sid] = tonumber(n) or 0
        end
    end

    -- individual_series_items: each received "Series Unlock: <name>" item unlocks its specific
    -- series. Map item_name -> series_name (empty table for the grouped default path).
    M._individual_series_items = (slot_data.individual_series_items == 1)
    M._series_item_to_series = (type(slot_data.series_item_to_series) == "table")
        and slot_data.series_item_to_series or {}

    -- BookSanity: per-book items + per-volume checks. book_location_map ("<asset>|<chapter>" ->
    -- loc id) fires the check when that book is placed correctly; book_item_to_book ("Book: ..."
    -- -> {asset,chapter}) drives which book un-wards on receiving the item.
    -- random_book_bundle: books arrive in fungible bundles rather than one item each. The
    -- unlocked set is a prefix of book_order, so the client needs the order and the size --
    -- neither can be re-derived, both are rolled at generation.
    M._random_bundle = (slot_data.random_bundle == 1)
    M._book_order = (type(slot_data.book_order) == "table") and slot_data.book_order or {}
    M._books_per_bundle = tonumber(slot_data.books_per_bundle) or 1
    -- check_mode. by_series and by_book are already what detect_completed_rows and
    -- detect_correct_books do; by_count needs its own sender.
    M._check_by_series = (slot_data.check_by_series == 1)
    M._check_by_count = (slot_data.check_by_count == 1)
    M._count_location_map = (type(slot_data.count_location_map) == "table")
        and slot_data.count_location_map or {}
    -- by_count has no per-book locations, so the tick count comes from the correct-book sweep
    -- instead of the server's checked set. Scope it to this seed's own series: under a floor
    -- goal the other floor's books are still shelvable and must not inflate the count.
    -- How many bookcases one unlock item opens, per section. Absent on pre-3.0.0 seeds,
    -- where the answer was always one.
    M._bookcases_per_unlock = (type(slot_data.bookcases_per_unlock) == "table")
        and slot_data.bookcases_per_unlock or {}
    -- The series in the goal's scope, for the count checks. Series seeds carry series_order;
    -- bundle seeds carry book_order and the book map instead, so read the series from that. An
    -- empty set meant nothing ever counted under book bundles with count checks.
    M._count_series = {}
    for _, name in ipairs(slot_data.series_order or {}) do M._count_series[name] = true end
    if not next(M._count_series) and type(slot_data.book_item_to_book) == "table" then
        for _, ac in pairs(slot_data.book_item_to_book) do
            if type(ac) == "table" and type(ac[1]) == "string" then M._count_series[ac[1]] = true end
        end
    end
    if not next(M._count_series) then M._count_series = nil end   -- no scope known: count everything
    M._count_total, M._cnt_cases, M._cnt_by_case, M._cnt_hot, M._cnt_verdicts = nil, nil, nil, nil, nil
    M._cnt_lap_done, M._count_last_logged, M._cnt_layer_said = false, nil, nil
    M._cnt_wrong, M._cnt_wrong_seen, M._cnt_wrong_said = nil, nil, nil
    M._sent_count_ticks = {}

    M._book_sanity_enabled = (slot_data.book_sanity == 1)
    -- book_sanity used to answer two different questions at once, and random_book_bundle is
    -- the first mode where they differ: it hands out books individually (so a book is
    -- unwarded by its OWN arrival, not its series') while its checks may be rows or counts.
    -- Splitting them is what stops a bundle seed showing an empty library.
    M._per_book_unlocks = M._book_sanity_enabled or M._random_bundle
    M._per_book_checks = false   -- set below, once book_location_map is read
    M._book_location_map = (type(slot_data.book_location_map) == "table")
        and slot_data.book_location_map or {}
    M._book_item_to_book = (type(slot_data.book_item_to_book) == "table")
        and slot_data.book_item_to_book or {}
    M._books_unlocked = {}
    M._books_correct_seen = {}
    -- Books are the CHECKS when the seed mapped book locations, whatever hands them out.
    M._per_book_checks = next(M._book_location_map) ~= nil
    -- The shelf count: count checks tick on it, and per-book seeds count their "Correctly shelve
    -- N books" milestones on it. Never the server's checked set, which a collect fills with books
    -- nobody shelved.
    M._shelf_count = M._per_book_checks or (slot_data.check_by_count == 1)
    if M._book_sanity_enabled then
        local nloc, nitem = 0, 0
        for _ in pairs(M._book_location_map) do nloc = nloc + 1 end
        for _ in pairs(M._book_item_to_book) do nitem = nitem + 1 end
        log(("[book-sanity] ENABLED: book_location_map=%d book_item_to_book=%d")
            :format(nloc, nitem))
    end

    -- Build section_id → list of row location IDs from row_location_map keys
    -- (for fire_section_completions). Skipped for seeds without row_location_map.
    M._section_to_row_locs = {}
    if type(slot_data.row_location_map) == "table" then
        for key, loc_id in pairs(slot_data.row_location_map) do
            local sid = type(key) == "string" and key:match("^([^|]+)|") or nil
            local lid = tonumber(loc_id)
            if sid and lid then
                local list = M._section_to_row_locs[sid]
                if not list then
                    list = {}
                    M._section_to_row_locs[sid] = list
                end
                list[#list + 1] = lid
            end
        end
    end

    -- Build floor_number → flat list of row location IDs by re-bucketing
    -- _section_to_row_locs. Section IDs are "<floor><letter>" so sid[1] is the floor.
    -- Floor-goal seeds only have the active floor's sections, so the other drops out.
    M._floor_to_row_locs = {}
    for sid, row_locs in pairs(M._section_to_row_locs) do
        local floor_n = tonumber(sid:sub(1, 1))
        if floor_n then
            local list = M._floor_to_row_locs[floor_n]
            if not list then
                list = {}
                M._floor_to_row_locs[floor_n] = list
            end
            for _, lid in ipairs(row_locs) do
                list[#list + 1] = lid
            end
        end
    end
    -- Allow pre-apply: main.lua's OpenLevel-on-connect triggers a fresh M01 LoadMap →
    -- apply-gate retry loop. Continue stays disabled until _pre_apply_complete.
    M._allow_pre_apply = true
    M._pre_apply_complete = false

    -- Mid-gameplay reconnect: AP is about to re-send every received item. Without this
    -- flag each apply_item would flush_apply on partial state and flicker cases to hidden.
    -- main.lua's reconnect-settle watcher fires ONE flush_apply once items quiet, then clears.
    if M._gameplay_active then
        M._reconnect_settle_active = true
        log("Slot data set; per-connection state reset; reconnect-settle window opened (mid-gameplay)")
    else
        M._reconnect_settle_active = false
        log("Slot data set; per-connection state reset; pre-apply enabled")
    end

    -- Goal-scope verification: log series_order's section/floor coverage. The apworld
    -- filters series_order to active sections, and _recompute_state only unlocks series
    -- in series_order, so this log is authoritative for "no off-floor series unlockable".
    do
        local goal = slot_data.goal
        local goal_name = ({ [0]="full", [1]="custom", [2]="floor_1", [3]="floor_2" })[goal] or ("?"..tostring(goal))
        local series_order = slot_data.series_order or {}
        local sections_seen = {}
        local floors_seen = {}
        for _, sname in ipairs(series_order) do
            local found_sid = nil
            for aidx, asname in pairs(M._asset_to_series) do
                if asname == sname then
                    found_sid = M._asset_to_section[aidx]
                    break
                end
            end
            if found_sid then
                sections_seen[found_sid] = (sections_seen[found_sid] or 0) + 1
                local floor = found_sid:sub(1, 1)
                floors_seen[floor] = (floors_seen[floor] or 0) + 1
            end
        end
        local section_list = {}
        for sid in pairs(sections_seen) do section_list[#section_list+1] = sid end
        table.sort(section_list)
        local floor_list = {}
        for f in pairs(floors_seen) do
            floor_list[#floor_list+1] = ("floor%s=%d"):format(f, floors_seen[f])
        end
        table.sort(floor_list)
        log(("[goal-scope] goal=%s, series_order has %d series across %d sections (%s)"):format(
            goal_name, #series_order, #section_list, table.concat(floor_list, ", ")))
        log(("[goal-scope]   sections: %s"):format(table.concat(section_list, ", ")))
        if goal == 2 and floors_seen["2"] then
            log(("[goal-scope] WARNING: goal=floor_1 but %d floor-2 series in series_order — Python filter broke!"):format(floors_seen["2"]))
        elseif goal == 3 and floors_seen["1"] then
            log(("[goal-scope] WARNING: goal=floor_2 but %d floor-1 series in series_order — Python filter broke!"):format(floors_seen["1"]))
        end
    end
end

--- Called by main.lua on disconnect. Clears pre-apply state so reconnect starts fresh.
function M.clear_pre_apply()
    M._allow_pre_apply = false
    M._pre_apply_complete = false
end

--- Forget which checks the detectors believe they have already handled.
---
--- They mark a location handled at the moment they decide to fire it, not when
--- it reaches the server, so anything the identity gate refused to send is
--- flagged and never looked at again. Leaving a world whose checks were held
--- would lose them for good; clearing here lets the next world re-derive them.
--- Re-firing is free: send_check still dedupes against what the server has
--- already recorded.
---
--- The book-sanity dedupe is cleared alongside this at the same call site.
function M.clear_check_dedupe()
    M._sent_row_locations = {}
    M._sent_row_completions = {}
    M._sent_book_completions = {}
    M._sent_section_completions = {}
    M._sent_floor_completions = {}
    M._milestones_sent = {}
    M._baseline_sync_done = false
    M._level_baseline_done = false
    M._stale_save_logged = false
end

--- Called by main.lua's LoadMap hook. Toggles whether we're in gameplay. World apply does
--- NOT happen here — the LoadMap retry loop drives set_apply_safe + flush_apply later.
function M.set_gameplay_active(state)
    state = state and true or false
    if M._gameplay_active == state then return end
    M._gameplay_active = state
    M._state_sig, M._bundle_sig, M._apply_sig = nil, nil, nil
    log(("Gameplay-active: %s"):format(tostring(state)))

    if not state then
        -- Leaving gameplay: book + case actors are about to be torn down. Force the next
        -- entry to re-prove safety and re-index — actor pointers don't survive the reload.
        if M._apply_safe then
            log("Resetting _apply_safe (left gameplay)")
            M._apply_safe = false
        end
        M._baseline_sync_done = false
        if M._cases_indexed then
            log("Clearing bookcase index (left gameplay)")
            M._section_to_cases = {}
            M._case_to_section = {}
            M._stray_cases = {}
            M._last_apply_log_key = nil
            M._cases_indexed = false
            -- WardCover actors die with the old world; drop refs so the next apply re-spawns.
            M._case_covers = {}
        end
        -- Warding + sign-glow trackers are keyed to the old world's actors. Drop them so the
        -- next entry (Continue, which may not fully reload) re-wards/re-glows from scratch
        -- instead of apply-on-change skipping as "unchanged".
        M._case_ward_state = {}
        M._case_placement_mesh = {}   -- stale (old world's components)
        M._comp_vis_orig = {}
        M._section_to_label = nil
        M._section_glow_state = {}
        M._section_glow_orig = {}
        -- Pending skill grants get re-queued on the next slot_connect's item re-dump.
        if #M._pending_skill_grants > 0 then
            log(("Clearing %d pending skill grants (left gameplay)"):format(#M._pending_skill_grants))
            M._pending_skill_grants = {}
        end
    end
    -- Entering gameplay: glow locked signs now instead of waiting for the periodic loop
    -- (no-op if not yet apply-safe; the loop is the backstop).
    M._maybe_glow_now()
end

--- Called by main.lua's LoadMap retry loop once book sub-levels have streamed in and
--- ItemInfo is populated. Until true, flush_apply recomputes state but touches no actors.
--- Also drains queued skill grants (UpgradePlayer no-ops before the world is fully wired).
function M.set_apply_safe(state)
    state = state and true or false
    if M._apply_safe == state then return end
    M._apply_safe = state
    M._safe_gen = (M._safe_gen or 0) + 1   -- objects kept by _first are looked up again
    -- Readiness-settle reset -- ONLY when LEAVING apply-safe (world changing / reloading): the bookcases
    -- are (re)streaming, so re-require the settle before the title buttons re-enable. Must NOT reset on the
    -- false->TRUE edge: the ward_ready poller latches M._ward_settled during pre-apply, and the apply-gate
    -- PASS then calls set_apply_safe(true) -- wiping it there left the buttons stuck (never both-ready at
    -- once). reset_hism_state still clears it on an actual world reload.
    if not state then
        M._ward_settled = false
        M._ward_stable_passes = 0
        M._ward_total_passes = 0
        M._ward_prev_case_n = nil
        M._fast_stable = 0; M._fast_total = 0; M._fast_prev_case_n = nil   -- reset the button-gate readiness poller
    end
    log(("Apply-safe: %s"):format(tostring(state)))
    if state then
        -- Save is stable here — seed the applied counter from its skill levels BEFORE
        -- draining queued grants, so prior-session skills aren't re-bumped by the re-dump.
        M._init_applied_skill_counts_from_save()
        if #M._pending_skill_grants > 0 then
            local q = M._pending_skill_grants
            M._pending_skill_grants = {}
            log(("Apply-safe: replaying %d queued skill grants"):format(#q))
            for _, name in ipairs(q) do
                M._apply_skill(name)
            end
        end
        -- Count what the save arrived with. Nothing else asks for a full sweep until the player
        -- shelves something, so a run resuming with books already correct was discovered only as
        -- the rolling backstop crawled past them -- 250 books a pass over ~3000, which read as the
        -- completion thresholds being late or missing. Asking here costs one fast sweep (the whole
        -- library in ~4 passes) and it still runs behind the same apply-safe gate as every other
        -- book walk, so it cannot touch a half-built actor.
        if M._per_book_checks or M._check_by_count then
            M.request_full_book_scan()
        end
    end
end

-- ============================================================================
-- Public: apply a single received AP item
-- ============================================================================

function M.apply_item(name)
    if not name then return end
    M._received_counts[name] = (M._received_counts[name] or 0) + 1
    M._state_sig, M._apply_sig = nil, nil   -- the State line after a received item always prints
    M._last_item_apply_tick = M._last_item_apply_tick + 1

    -- Skill items: grant immediately (no slot_data / asset_data dependency).
    if SKILL_ITEM_TO_ABILITY[name] then
        M._apply_skill(name)
    elseif MASTERY_TO_PROG[name] then
        -- Mastery is interchangeable with a level: drive the matching skill's native level up
        -- toward the new combined count now, rather than waiting for the periodic resync.
        M._apply_skill(MASTERY_TO_PROG[name])
    end

    -- Section / Series / Shelf items: affect derived state. Require slot_data.
    if not M._initialized then
        log(("queued (not initialized): %s × %d"):format(name, M._received_counts[name]))
        return
    end
    -- Defer the world-apply during the two settle windows (pre-apply title burst,
    -- mid-gameplay reconnect re-dump): per-item flush is wasteful + flickers, so main.lua's
    -- settle watchers fire ONE flush with the FINAL state. recompute still runs to track counts.
    if (M._allow_pre_apply and not M._gameplay_active)
            or M._reconnect_settle_active then
        M._recompute_state()
        return
    end
    M.flush_apply()
end

--- Recompute derived state and apply to world. Idempotent. World mutations gate on
--- _gameplay_active (not title) AND _apply_safe (sub-levels streamed). State recompute
--- always runs so in-memory state is correct when apply does fire.
function M.flush_apply()
    if not M._initialized then return end
    M._recompute_state()
    if not (M._gameplay_active or M._allow_pre_apply) then
        log("(state recomputed; world apply skipped — not in gameplay and not connected)")
        return
    end
    if not M._apply_safe then
        log("(state recomputed; world apply skipped — not yet apply-safe)")
        return
    end
    if M._allow_pre_apply and not M._gameplay_active then
        log("(pre-apply: warding behind title menu)")
    end
    local first_index = not M._cases_indexed
    if first_index then
        M._index_bookcases()
    end
    -- Bookcases first (fast, immediate visual feedback); books drain in the background.
    M._apply_bookcases_to_world()
    M._apply_books_to_world()
    -- Baseline syncs run from run_baseline_sync (first-movement), not here: GameSaveData
    -- can be stale at apply-safe time since the title menu loads the prior save behind it.
end

-- Called by main.lua's movement-detection loop on first post-load movement, by which
-- point GameSaveData reflects the actually-loaded save, so the baseline read is safe.
--- Is GameSaveData still describing the PREVIOUS run rather than this one?
---
--- During a New Game the last session's save stays resident until the game resets it, so anything
--- that derives progress from it grants the new run the old one's history. The three read sites
--- (this module's baseline and progress sync, plus main.lua's row-threshold catch-up) all funnel
--- through here so a fourth cannot be added without meeting the rule.
---
--- The save's own row count is the clearing signal: a world with no history reads 0, and the first
--- time it does the guard drops for the rest of the session. Anything above 0 while the flag is up
--- is last run's data -- a genuinely new world cannot have finished a row before the player has
--- moved. Real progress still flows the whole time via the OnLevelUp / FinishRow hooks, which read
--- events rather than the save; only the catch-up backstops are held back.
function M.save_progress_is_stale(rows_finished)
    local SI = package.loaded["AP/SaveIdentity"]
    if not (SI and SI.fresh_world) then return false end
    if (tonumber(rows_finished) or 0) == 0 then
        SI.fresh_world = false
        log("[baseline] save data now reads as a fresh world -- progress reads re-enabled")
        return false
    end
    if not M._stale_save_logged then
        M._stale_save_logged = true
        log(("[baseline] ignoring stale save progress (rows=%s) -- New Game, previous save still resident")
            :format(tostring(rows_finished)))
    end
    return true
end

function M.run_baseline_sync()
    if M._baseline_sync_done then return end
    M._baseline_sync_done = true

    -- Nothing to catch up on in a world that has just been created. Every sync below reads prior
    -- progress -- completed rows, sections, floors, and the row count behind the XP level -- and
    -- GameSaveData still holds the PREVIOUS session's save when a New Game world settles. Reading
    -- it sent a burst of level-up checks the run had not earned into a live multiworld.
    local SI = package.loaded["AP/SaveIdentity"]
    if SI and SI.fresh_world then
        log("[baseline] fresh New Game — no prior progress to sync")
        return
    end

    local row_synced = 0
    pcall(function() row_synced = M.detect_completed_rows() end)
    if row_synced and row_synced > 0 then
        log(("Row baseline sync: sent %d check(s) for already-completed rows"):format(row_synced))
    end

    -- Hydrate _sent_row_locations from the server's checked locations so
    -- fire_section_completions can see prior-session-completed sections. Without this,
    -- detect_completed_rows skips already-checked rows (correct) but never marks them
    -- in _sent_row_locations this session, so the Section Complete check never fires.
    local prior_row_synced = 0
    pcall(function() prior_row_synced = M._sync_sent_row_locations_from_server() end)
    if prior_row_synced and prior_row_synced > 0 then
        log(("Row-location server sync: mirrored %d prior-session check(s) into _sent_row_locations"):format(
            prior_row_synced))
    end

    local sec_synced = 0
    pcall(function() sec_synced = M.fire_section_completions() end)
    if sec_synced and sec_synced > 0 then
        log(("Section-completion baseline sync: sent %d check(s) for already-complete sections"):format(
            sec_synced))
    end

    local floor_synced = 0
    pcall(function() floor_synced = M.fire_floor_completions() end)
    if floor_synced and floor_synced > 0 then
        log(("Floor-completion baseline sync: sent %d check(s) for already-complete floors"):format(
            floor_synced))
    end

    -- Fire any "Complete N Rows" thresholds the save already passed. Without this a
    -- mid-run save skips them (FinishRow only fires for NEW completions).
    local rows_finished = 0
    pcall(function()
        local gi = _first("BP_LibrarianGameInstance_C")
            or _first("LibrarianGameInstanceBase")
        if gi and gi:IsValid() then
            local sg = gi.GameSaveData
            if sg and sg:IsValid() then
                rows_finished = tonumber(sg.GameProgressData.CurrentFinishedRowNum) or 0
            end
        end
    end)
    local rc_synced = 0
    pcall(function() rc_synced = M.fire_row_completion_checks(rows_finished) end)
    if rc_synced and rc_synced > 0 then
        log(("Row-completion baseline sync: sent %d check(s) for thresholds <= %d rows"):format(
            rc_synced, rows_finished))
    end

    -- Level-up baseline. current_level = max(xp_level, capped sent_level):
    --   xp_level   — walk player.SkillLevelUpRowNum vs rows_finished (needs BP loaded).
    --   sent_level — highest level loc in APClient._sent_checks (works without GameSaveData).
    -- The _sent_checks floor stops _levels_reached resetting to 0 on reconnect (else every
    -- OnLevelUp re-queues an already-deduped level and the real one never sends), but it is
    -- server-side state that outlives the save, so save_level_cap bounds it by this run's rows.
    local xp_level = 0
    do
        local player = _first("BP_LibrarianCharacter_C")
        if player and player:IsValid() then
            pcall(function()
                local arr = player.SkillLevelUpRowNum
                local n = 0; pcall(function() n = #arr end)
                for i = 1, math.min(n, AP_MAX_PLAYER_LEVEL) do
                    local needed = tonumber(arr[i]) or 0
                    if rows_finished >= needed then
                        xp_level = i
                    else
                        return  -- XP curve is monotonic; short-circuit
                    end
                end
            end)
        end
    end
    -- Static-curve fallback: if the BP read returned 0 (player BP not resolved / array
    -- read errored), recompute from XP_CURVE so offline-earned levels still get credited.
    if xp_level == 0 and rows_finished > 0 then
        local static_level = 0
        for i = 1, #XP_CURVE do
            if rows_finished >= XP_CURVE[i] then
                static_level = i
            else
                break
            end
        end
        if static_level > 0 then
            log(("Level-up baseline: BP read returned 0; static XP_CURVE fallback → Level %d at %d rows"):format(
                static_level, rows_finished))
            xp_level = static_level
        end
    end
    local sent_level = M._compute_sent_level_baseline()
    local lvl_cap = M.save_level_cap()
    if lvl_cap and sent_level > lvl_cap then sent_level = lvl_cap end
    local current_level = math.max(xp_level, sent_level)
    log(("Level-up baseline sync: rows_finished=%d, xp_level=%d, sent_level=%d → current_level=%d"):format(
        rows_finished, xp_level, sent_level, current_level))
    local all_sent = true
    if current_level > 0 then
        local APClient = package.loaded["AP/APClient"]
        if APClient and APClient.send_check then
            for level = 1, current_level do
                if not APClient:send_check(AP_LOC_LEVEL_FIRST + (level - 1)) then all_sent = false end
            end
        end
    end
    -- A refused send (identity not yet verified) leaves the counter at what the server already
    -- has, so the catch-up in sync_progress_state re-sends the rest once checks are allowed.
    M._levels_reached = all_sent and current_level or sent_level

    local lvl_sent, ms_sent = 0, 0
    pcall(function() lvl_sent, ms_sent = M.sync_progress_state() end)
    if (lvl_sent or 0) + (ms_sent or 0) > 0 then
        log(("Progress baseline sync: %d level-up(s), %d milestone(s)"):format(
            lvl_sent or 0, ms_sent or 0))
    end
end

-- ============================================================================
-- State derivation
-- ============================================================================

function M._recompute_state()
    if not M._slot_data then return end

    -- THREADING: the game-thread book hooks read M._series_unlocked / M._shelves_open / the unwarded
    -- snapshot concurrently with this mod-thread rebuild. Build into LOCALS and swap each M.* reference
    -- in ONE assignment -- never mutate a published table in place. A reader then observes the whole
    -- old table or the whole new one, never a half-built one mid-pairs() (which corrupts the Lua heap
    -- across threads -> the rc3 'next'/'compare' errors + UE4SS abort). See _unwarded_snapshot.

    -- Series: which series are unlocked. Two modes.
    local series_unlocked = {}
    if M._individual_series_items then
        -- Per-series: each received "Series Unlock: <name>" item unlocks its series.
        local map = M._series_item_to_series or {}
        for item_name, count in pairs(M._received_counts) do
            if count and count > 0 then
                local sname = map[item_name]
                if sname then series_unlocked[sname] = true end
            end
        end
    else
        -- Grouped (default). Numbered bundles (3.0.0 beta 2): "Series Bundle k" opens
        -- series_order[(k-1)*per+1 .. k*per], whatever order they arrive in. Older
        -- seeds send copies of one name, and the count is a prefix of the same order.
        local per_unlock = M._slot_data.series_per_unlock or 5
        local series_order = M._slot_data.series_order or {}
        local numbered = false
        for item_name, count in pairs(M._received_counts) do
            local k = tonumber(item_name:match("^Series Bundle (%d+)$"))
            if k and count and count > 0 then
                numbered = true
                for i = (k - 1) * per_unlock + 1, math.min(k * per_unlock, #series_order) do
                    series_unlocked[series_order[i]] = true
                end
            end
        end
        if not numbered then
            local series_count = M._received_counts["Progressive Series Unlock"] or 0
            local total_series = math.min(series_count * per_unlock, #series_order)
            for i = 1, total_series do
                series_unlocked[series_order[i]] = true
            end
        end
    end

    -- Shelf unlocks: per-section open_count = received count of that section's item, times
    -- how many bookcases one of them opens. That multiplier is 1 in the progressive mode and
    -- the whole section under bookcase_unlocks: whole, where a section arrives as one item --
    -- the client cannot tell the two apart from the item name, so the apworld sends it.
    local shelves_open = {}
    local per_unlock = M._bookcases_per_unlock or {}
    for item_name, count in pairs(M._received_counts) do
        local section_id = item_name:match("^Progressive Shelf Unlock %((.+)%)$")
        if section_id then
            shelves_open[section_id] = count * (tonumber(per_unlock[section_id]) or 1)
        else
            section_id = item_name:match("^Section Unlock %((.+)%)$")
            if section_id and count and count > 0 then
                -- One item, the whole section. Fall back to the progressive count if the
                -- seed did not send a size, so a missing key cannot leave a case shut.
                shelves_open[section_id] = math.max(shelves_open[section_id] or 0,
                    tonumber(per_unlock[section_id]) or 99)
            end
        end
    end

    -- BookSanity: which individual books are unlocked (per-book item received). Built into a local
    -- and swapped atomically below, same thread-safety discipline as series_unlocked.
    local books_unlocked = {}
    if M._book_sanity_enabled then
        local item_to_book = M._book_item_to_book or {}
        for item_name, count in pairs(M._received_counts) do
            if count and count > 0 then
                local ac = item_to_book[item_name]   -- { series_name, chapter }
                if type(ac) == "table"
                        and type(ac[1]) == "string" and type(ac[2]) == "number" then
                    books_unlocked[ac[1] .. "|" .. ac[2]] = true
                end
            end
        end
        local nb = 0
        for _ in pairs(books_unlocked) do nb = nb + 1 end
        log(("[book-sanity] _books_unlocked = %d books"):format(nb))
    end

    -- random_book_bundle: the Nth bundle reveals the next books_per_bundle entries of
    -- book_order, so the unlocked set is a prefix of that list. Same shape as the grouped
    -- series_order walk above, and it reuses book_item_to_book to resolve each name.
    if M._random_bundle then
        local order = M._book_order or {}
        local per = M._books_per_bundle
        local item_to_book = M._book_item_to_book or {}
        local function unlock_slice(k)
            for i = (k - 1) * per + 1, math.min(k * per, #order) do
                local ac = item_to_book[order[i]]
                if type(ac) == "table"
                        and type(ac[1]) == "string" and type(ac[2]) == "number" then
                    books_unlocked[ac[1] .. "|" .. ac[2]] = true
                end
            end
        end
        -- Numbered bundles (3.0.0 beta 2): "Book Bundle k" is slice k of book_order,
        -- in whatever order they arrive. Older seeds send copies of one name; the
        -- count is a prefix of the same order.
        local held, numbered = 0, false
        for item_name, count in pairs(M._received_counts) do
            local k = tonumber(item_name:match("^Book Bundle (%d+)$"))
            if k and count and count > 0 then
                numbered = true
                held = held + 1
                unlock_slice(k)
            end
        end
        if not numbered then
            held = M._received_counts["Progressive Book Bundle"] or 0
            for k = 1, held do unlock_slice(k) end
        end
        local nb = 0
        for _ in pairs(books_unlocked) do nb = nb + 1 end
        local bsig = ("%d bundle(s) x %d -> %d of %d books unlocked%s"):format(
            held, per, nb, #order, numbered and " (numbered)" or "")
        if bsig ~= M._bundle_sig then                         -- only when the count moves
            M._bundle_sig = bsig
            log("[bundle] " .. bsig)
        end
    end

    -- Publish atomically (single reference assignment each), tables first so the snapshot below is
    -- computed from the fresh state.
    M._series_unlocked = series_unlocked
    M._shelves_open    = shelves_open
    M._books_unlocked  = books_unlocked
    -- Precompute the read-only unwarded snapshot the game-thread hooks lookup against (no per-call
    -- alloc/iterate on the game thread). only_unward_shelfable_books is constant per session, so one
    -- snapshot in the active gating mode serves every hook. _compute_unwarded_set allocates here on
    -- the MOD thread (safe) and reads the just-published tables.
    M._unwarded_snapshot = M._compute_unwarded_set(
        M._slot_data.only_unward_shelfable_books == 1)
    -- The bookcase gate for per-book unlocks, published the same way for book_rule. nil means
    -- the gate is off.
    M._case_open_snapshot = (M._slot_data.only_unward_shelfable_books == 1)
        and M._compute_case_open_set() or nil
end

-- ============================================================================
-- Apply: Books
-- ============================================================================

--- BP_GrabbingBook_C's AssetIdx if initialized, else nil (orphan with default ItemInfo).
--- AssetIdx=0 is VALID (section 1A's first series), so we can't gate on >0; instead
--- disambiguate via ItemInfo.Mesh (real books have a mesh, OpenLevel-reload orphans leave nil).
-- Property readers for the per-book paths (the ward flush, the pile lever's rolling check). Named
-- functions handed to pcall, so reading a property builds no closure: those paths touch thousands of
-- books, and a closure per read was most of the garbage they made.
local _rd = {}
function _rd.info(b) return b.ItemInfo end
function _rd.aidx(i) return i.AssetIdx end
function _rd.mesh_ok(i) local m = i.Mesh; return m ~= nil and m:IsValid() end
function _rd.ok(o) return o ~= nil and o:IsValid() end
function _rd.hism(b) return b.HISMController end
function _rd.owner(b) return b.OwningCharacter end
function _rd.hidden(b) return b.bHidden end
function _rd.setvis(b, v) b:SetActorVisible(v) end
function _rd.hide(b) b:SetActorHiddenInGame(true) end
function _rd.coll(b, v) b:SetActorEnableCollision(v) end
function _rd.set_hism(b, m) b.HISMController = m end

local function _book_valid_asset_idx(book)
    if not book or not book:IsValid() then return nil end
    local _, info = pcall(_rd.info, book)
    -- IsValid the ItemInfo sub-UObject too: book:IsValid() alone isn't enough — a stale
    -- ItemInfo ref makes the next .AssetIdx read AV in IsA (a native crash pcall can't catch).
    if not info or not info:IsValid() then return nil end
    local _, aidx = pcall(_rd.aidx, info)
    if aidx == nil then return nil end
    if aidx > 0 then return aidx end
    if aidx == 0 then
        local ok, mesh_valid = pcall(_rd.mesh_ok, info)
        if ok and mesh_valid then return 0 end
    end
    return nil
end
M._book_valid_asset_idx = _book_valid_asset_idx  -- expose for diagnostics

--- Distinct non-zero AssetIdx values among up to `want` books in play, read from entries spread
--- across the whole list. Books at the world origin are skipped: they are the inert copies of the
--- book set, which never get an identity, and on some ways into a world they fill the front of the
--- list, so a sample taken from its start reads "not populated" while every book in play is.
--- Stops early once `enough` distinct values are seen. Returns the count and the books read.
function M._sample_live_identities(books, n, want, enough)
    local seen, distinct, read = {}, 0, 0
    if not books or n <= 0 then return 0, 0 end
    local visits = math.min(n, want * 4)
    local step = math.max(1, math.floor(n / visits))
    for i = 1, n, step do
        local b = books[i]
        local live = false
        pcall(function()
            if b and b:IsValid() then
                local v = b:K2_GetActorLocation()
                live = not (math.abs(v.X) < 1 and math.abs(v.Y) < 1 and math.abs(v.Z) < 1)
            end
        end)
        if live then
            read = read + 1
            -- Split the ItemInfo access: a chained b.ItemInfo.AssetIdx hands a stale sub-UObject to
            -- UE4SS and crashes before pcall can catch it.
            local item_info
            pcall(function() item_info = b.ItemInfo end)
            if item_info and item_info:IsValid() then
                local idx
                pcall(function() idx = item_info.AssetIdx end)
                if idx and idx > 0 and not seen[idx] then
                    seen[idx] = true
                    distinct = distinct + 1
                    if enough and distinct >= enough then break end
                end
            end
            if read >= want then break end
        end
    end
    return distinct, read
end

--- A book's Chapter (0-based volume), or nil. Call through pcall: the ItemInfo read can throw on
--- a book mid-spawn or mid-pickup. A named function, so the per-frame hooks pass it to pcall
--- without building a closure each time.
function M._book_chapter(book)
    local info = book.ItemInfo
    if info and info:IsValid() then return tonumber(info.Chapter) end
    return nil
end

--- Should this book show? The single rule every hide and show path asks, so that the ward flush,
--- the reconcile sweep, the traps and the game-event hooks cannot disagree about a book.
---
--- true = show it, false = keep it warded, nil = cannot tell. nil comes back when the series is
--- unknown, or in the per-book modes when the chapter could not be read (a book being carried,
--- mid-spawn, or part-way into the bag). Callers that act on a book treat nil as "leave it alone":
--- refusing a book that simply could not be read breaks ordinary play.
---
--- A book shows when its series is in the unwarded set (series modes; that set already applies
--- the bookcase gate), or, in the per-book modes, when its own item has arrived and, with
--- only_unward_shelfable_books on, its series' home bookcase is open.
---
--- uw and co are the unwarded-series and open-case sets to read. Omit both to read the snapshots
--- _recompute_state publishes; the ward flush passes its own copy, taken once at flush start.
--- co == nil means the bookcase gate is off. Plain table lookups with no allocation, so it is
--- cheap enough for hooks that fire per book per frame.
function M.book_rule(series, chapter, uw, co)
    if uw == nil then uw, co = M._unwarded_snapshot, M._case_open_snapshot end
    if not series then return nil end
    if uw and uw[series] then return true end
    if not M._per_book_unlocks then return false end
    if chapter == nil then return nil end
    local bu = M._books_unlocked
    if not (bu and bu[series .. "|" .. chapter]) then return false end
    if co == nil then return true end
    return co[series] == true
end

--- book_rule for a book actor, against the published snapshots. Returns the verdict and the
--- book's series; series is nil when the book cannot be identified (uninitialised, or an asset
--- with no series), and the verdict is then nil too.
function M.book_shows(book, aidx)
    aidx = aidx or _book_valid_asset_idx(book)
    if aidx == nil then return nil, nil end
    local series = M._asset_to_series[aidx]
    if not series then return nil, nil end
    local uw = M._unwarded_snapshot
    if uw and uw[series] then return true, series end
    local chapter = nil
    if M._per_book_unlocks then
        local ok, ch = pcall(M._book_chapter, book)
        if ok then chapter = ch end
    end
    return M.book_rule(series, chapter), series
end

-- ============================================================================
-- Pile lever: hide a locked book through the game's own link to its pile copy
-- ============================================================================
-- At a distance the game does not draw a book's actor: it draws one instance of a per-series
-- instanced mesh, the book's "pile copy", and swaps the actor in when the player comes close. Every
-- swap goes through the book's SetActorVisible, which returns at once when the book's
-- HISMController (its link to the manager that owns the pile copies) is not valid.
--
-- So a locked book is hidden by:
--   1. SetActorVisible(true), left to the game, which shrinks the pile copy to nothing and shows the
--      actor;
--   2. hiding the actor and turning its collision off;
--   3. the bookcase anchor (AttachedActor), which keeps Assemble off it;
--   4. clearing HISMController, after which no swap the game makes can draw the book again.
-- An unlocked book gets its link back from a live book of the same world, then
-- SetActorVisible(false), which lays its pile copy at the actor, then collision on and no anchor.
--
-- The game rebuilds every pile and sets every book's link again once per world entry
-- (BP_HISM_Manager_C:CreateHISMArray), which undoes a lock made before it. main.lua hooks that call
-- and counts it in M._lever_rebuilt; one tick later the whole library is checked again, quickly.
-- Between rebuilds a slow rolling check (M.lever_tick) confirms that every locked book still has
-- no link and a hidden actor, and locks again any that does not.
--
-- Locked books are hidden this way in the hidden book look only: in the stacks look a locked book
-- stays drawn and is only made ungrabbable. The Veil trap uses the same lock and unlock in both.

-- Books checked per tick by the rolling check: slow between rebuilds (a lap over the library, with
-- the inert copies of the book set, takes about a minute at 60 fps; it is a backstop, since the
-- SetActorVisible hook locks a shown book at once), fast for the lap that follows a rebuild (under a
-- second). Each lap lists every book actor and each book read allocates, so a faster slow lap only
-- fed the garbage collector. Locking costs about 0.07 ms a book, so the fast lap stays near 4 ms a frame.
M.LEVER_SLOW_PER_TICK = 2
M.LEVER_FAST_PER_TICK = 64
-- The rolling check's repair line is written at most this often (seconds), with the counts summed.
M.LEVER_REPORT_S = 60

--- Are locked books hidden (the hidden book look) in this run, and so held by the lever?
function M.lever_on()
    return M._book_hide_mode ~= false
end

local function _lever_valid(o)
    local ok, v = pcall(_rd.ok, o)
    return ok and v == true
end

--- This world's pile manager, taken from a live book's own link: never FindFirstOf, which can
--- return a manager of another world, and never one kept from an earlier world. Cached for the
--- world; nil while no live book has a link (before the game has built the piles).
function M._lever_world_mgr()
    local ep = M._world_epoch or 0
    if M._lever_mgr_epoch == ep and _lever_valid(M._lever_mgr) then return M._lever_mgr end
    M._lever_mgr, M._lever_mgr_epoch = nil, nil
    -- One search per tick at most: a world with no linked book yet would otherwise be searched
    -- once for every book that asks.
    if M._lever_miss_tick ~= nil and M._lever_miss_tick == M._lever_ticks then return nil end
    local books = FindAllOf("BP_GrabbingBook_C")
    local n = 0
    if books then pcall(function() n = #books end) end
    for i = 1, n do
        local b = books[i]
        if _lever_valid(b) then
            local c, at_origin = nil, true
            pcall(function() c = b.HISMController end)
            -- The inert copies of the book set sit at the world origin; only a book in play counts.
            pcall(function()
                local l = b:K2_GetActorLocation()
                at_origin = math.abs(l.X) < 1 and math.abs(l.Y) < 1 and math.abs(l.Z) < 1
            end)
            if not at_origin and _lever_valid(c) then
                M._lever_mgr, M._lever_mgr_epoch = c, ep
                return c
            end
        end
    end
    M._lever_miss_tick = M._lever_ticks
    return nil
end

--- Call the book's own SetActorVisible. The SetActorVisible hook in main.lua leaves the call alone
--- while M._lever_busy is set, so the mod's other visibility rules do not rewrite it.
function M._lever_set_visible(book, v)
    M._lever_busy = true
    local ok = pcall(_rd.setvis, book, v)
    M._lever_busy = false
    return ok
end

--- Lock one book (see above). Idempotent: a book already locked only has its actor hidden and its
--- collision turned off again. Returns true when the link is clear afterwards.
function M.lever_hide(book)
    if not _lever_valid(book) then return false end
    local _, ctrl = pcall(_rd.hism, book)
    local had = _lever_valid(ctrl)
    if had then
        -- Remember the manager while the link is still there: unlocking needs it back.
        local ep = M._world_epoch or 0
        if M._lever_mgr_epoch ~= ep or not _lever_valid(M._lever_mgr) then
            M._lever_mgr, M._lever_mgr_epoch = ctrl, ep
        end
        M._lever_set_visible(book, true)
    end
    pcall(_rd.hide, book)
    pcall(_rd.coll, book, false)
    if M._ward_anchor then pcall(M._ward_anchor, book, true) end
    if had then pcall(_rd.set_hism, book, nil) end
    local _, still = pcall(_rd.hism, book)
    if _lever_valid(still) then
        M._lever_note_fail(book, "link would not clear")
        return false
    end
    return true
end

--- Unlock one book (see above). A book that still has its link is left as it is. Returns false
--- when the link could not be put back: no live book of this world has one yet, so the game has
--- not built the piles, and building them gives every book its link anyway.
function M.lever_show(book)
    if not _lever_valid(book) then return false end
    local _, ctrl = pcall(_rd.hism, book)
    if _lever_valid(ctrl) then return true end
    local mgr = M._lever_world_mgr()
    if not mgr then return false end
    pcall(_rd.set_hism, book, mgr)
    _, ctrl = pcall(_rd.hism, book)
    if not _lever_valid(ctrl) then
        M._lever_note_fail(book, "link would not set")
        return false
    end
    M._lever_set_visible(book, false)
    pcall(_rd.coll, book, true)
    if M._ward_anchor then pcall(M._ward_anchor, book, false) end
    return true
end

--- After the mod has moved a book's actor (ShelfDrop, the traps, the bag guard sending a book
--- home): bring its pile copy along the way the game itself would. SetActorVisible(false) lays the
--- pile copy at the actor; an actor that was showing is shown again and its collision kept, so the
--- book looks and behaves as it did, only in its new place. A locked book is never drawn: one with
--- no link has nothing to move, one that still has a link is left for the rolling check to lock.
--- In the stacks look a locked book is drawn, so its pile copy follows like any other.
--- Returns ok and a word saying what happened.
function M.lever_pile_follow(book)
    if not _lever_valid(book) then return false, "no book" end
    local ctrl
    pcall(function() ctrl = book.HISMController end)
    if not _lever_valid(ctrl) then return true, "held by the lever" end
    if M.lever_on() then
        local shows = M.book_shows(book)
        if M._veil_has(book) then shows = false end
        if shows ~= true then return true, "locked, left for the lever" end
    end
    local shown, coll = false, nil
    pcall(function() shown = book.bHidden == false end)
    pcall(function() coll = book:GetActorEnableCollision() end)
    local ok = M._lever_set_visible(book, false)
    if shown then pcall(function() book:SetActorHiddenInGame(false) end) end
    if coll ~= nil then pcall(function() book:SetActorEnableCollision(coll) end) end
    return ok, ok and "moved" or "SetActorVisible failed"
end

--- Read a book's pile copy through this world's manager (taken from a live book, see
--- _lever_world_mgr): true when it is drawn, false when it is collapsed or sunk, nil when it cannot
--- be read. comps caches each series' component for one lap.
function M._lever_pile_drawn(book, aidx, comps)
    local ch
    pcall(function() ch = tonumber(book.ItemInfo.Chapter) end)
    if ch == nil or aidx == nil then return nil end
    local comp = comps and comps[aidx]
    if comp == nil then
        local mgr = M._lever_world_mgr()
        if not mgr then return nil end
        pcall(function() comp = mgr.HISMArray[aidx + 1] end)
        if not _lever_valid(comp) then comp = false end
        if comps then comps[aidx] = comp end
    end
    if not comp then return nil end
    -- One out table for every call. UE4SS pins every out-parameter table it is handed (a registry
    -- reference that is never released), and with it the structs filled into it: a fresh table per
    -- call cost about 0.6 KB of Lua heap each time (two books a frame, about 4 MB a minute), a
    -- reused one costs a 16 byte registry slot.
    local cap = M._lever_cap
    if not cap then cap = {}; M._lever_cap = cap end
    local got = false
    pcall(function() got = comp:GetInstanceTransform(ch, cap, true) end)
    if not got then return nil end
    local s, z
    pcall(function() s = cap.Scale3D.X; z = cap.Translation.Z end)
    if type(s) ~= "number" then return nil end
    if type(z) == "number" and z < -500000 then return false end
    return math.abs(s) >= 0.01
end

--- One book of the rolling check. Judged by book_rule against the published snapshots, with a
--- book a Veil holds counted as locked. A book the player is carrying, or that cannot be judged,
--- is left alone. Returns what was done:
---   "relocked"  a locked book had its pile link back and was locked again;
---   "rehid"     a locked book's actor was showing and was hidden again;
---   "rezeroed"  a locked book had no link but its pile copy was drawn (written by something other
---               than the game's SetActorVisible); the link was given back for the lock to collapse it;
---   "released"  an unlocked book had no pile link and was given it back;
---   "unjudged"  a book in play whose identity could not be read yet (retried, see lever_tick);
---   nil         nothing to do.
--- comps: the lap's component cache for the pile read (optional).
function M._lever_check(book, comps)
    if not _lever_valid(book) then return nil end
    local aidx = _book_valid_asset_idx(book)
    if aidx == nil then
        -- The inert copies of the book set sit at the world origin and never have an identity; a
        -- book in play that has none yet is retried until it does.
        local at_origin = true
        pcall(function()
            local l = book:K2_GetActorLocation()
            at_origin = math.abs(l.X) < 1 and math.abs(l.Y) < 1 and math.abs(l.Z) < 1
        end)
        return (not at_origin) and "unjudged" or nil
    end
    local shows, series = M.book_shows(book, aidx)
    if series == nil then return nil end
    if M._veil_has(book) then shows = false end
    if shows == nil then return "unjudged" end
    local _, holder = pcall(_rd.owner, book)
    if _lever_valid(holder) then return nil end
    local _, ctrl = pcall(_rd.hism, book)
    local linked = _lever_valid(ctrl)
    if shows == false then
        if linked then
            M.lever_hide(book)
            return "relocked"
        end
        -- No link, so the game's own swap cannot draw it. Its collision is left as it is: the bag
        -- guard turns it on for a book it is sending home.
        local hok, hv = pcall(_rd.hidden, book)
        local hidden = (not hok) or hv == true
        if not hidden then
            pcall(_rd.hide, book)
            return "rehid"
        end
        -- The pile copy itself, in case anything but SetActorVisible wrote it.
        if M._lever_pile_drawn(book, aidx, comps) == true then
            local mgr = M._lever_world_mgr()
            if mgr then
                pcall(_rd.set_hism, book, mgr)
                M.lever_hide(book)
                return "rezeroed"
            end
        end
        return nil
    end
    if not linked and M.lever_show(book) then return "released" end
    return nil
end

--- The SetActorVisible hook saw the game show a locked book that still has its pile link. Checked
--- on the next tick (the hook runs inside the game's own call), so it is locked again at once
--- instead of waiting for the rolling check to reach it.
function M.lever_note_shown(book)
    local q = M._lever_q
    if not q then q = {}; M._lever_q = q end
    if #q < 128 then q[#q + 1] = book end
end

--- Count a book the lever could not lock or unlock, keeping a few names for the log line.
function M._lever_note_fail(book, what)
    M._lever_fail = (M._lever_fail or 0) + 1
    local ex = M._lever_fail_ex
    if not ex then ex = {}; M._lever_fail_ex = ex end
    if #ex < 3 then
        local aidx = _book_valid_asset_idx(book)
        local ch
        pcall(function() ch = tonumber(book.ItemInfo.Chapter) end)
        ex[#ex + 1] = ("%s vol %s (%s)"):format(tostring(aidx and M._asset_to_series[aidx]),
            ch and tostring(ch + 1) or "?", what)
    end
end

--- The ward flush has applied the lever to this world: the rolling check may run from now on.
function M._lever_armed_now(epoch)
    if not M.lever_on() then return end
    if (M._world_epoch or 0) ~= epoch then return end
    M._lever_armed = epoch
    M._lever_restart_lap()    -- start a fresh lap over the books as the flush left them
end

--- Drop the current lap (its counts go to the report first) so the next tick starts a new one.
function M._lever_restart_lap()
    if M._lever_lap_r then M._lever_report(M._lever_lap_r, "rolling check", true) end
    M._lever_lap, M._lever_lap_r, M._lever_lap_comps = nil, nil, nil
end

local LEVER_KINDS = { "relocked", "rehid", "rezeroed", "released", "unjudged" }

--- Write what the lever repaired or could not do, at INFO under [book-vis]: the first time in a
--- world at once, then at most once per LEVER_REPORT_S with the counts summed, and only when the
--- result differs from the last line. hold = only add to the counts.
function M._lever_report(r, why, hold)
    local acc = M._lever_acc
    if not acc then
        acc = {}
        for _, k in ipairs(LEVER_KINDS) do acc[k] = 0 end
        M._lever_acc = acc
    end
    for _, k in ipairs(LEVER_KINDS) do acc[k] = acc[k] + (r[k] or 0) end
    if r.example and not acc.example then acc.example = r.example end
    acc.why = acc.why or why
    if hold then return end
    local fails = M._lever_fail or 0
    local repaired = acc.relocked + acc.rehid + acc.rezeroed + acc.released
    if repaired == 0 and acc.unjudged == 0 and fails == (M._lever_fail_said or 0) then
        M._lever_acc = nil
        return
    end
    local ep, now = M._world_epoch or 0, os.time()
    if M._lever_said_epoch == ep and now - (M._lever_said_t or 0) < M.LEVER_REPORT_S then return end
    local sig = ("%d/%d/%d/%d/%d/%d"):format(acc.relocked, acc.rehid, acc.rezeroed, acc.released,
        acc.unjudged, fails)
    M._lever_acc = nil
    if M._lever_said_epoch == ep and sig == M._lever_said_sig and repaired == 0 then return end
    M._lever_said_epoch, M._lever_said_t, M._lever_said_sig = ep, now, sig
    M._lever_fail_said = fails
    local parts = {}
    if acc.relocked > 0 then parts[#parts + 1] = ("%d locked book(s) had their pile link back and were locked again"):format(acc.relocked) end
    if acc.rehid > 0 then parts[#parts + 1] = ("%d locked book(s) were showing their actor and were hidden again"):format(acc.rehid) end
    if acc.rezeroed > 0 then parts[#parts + 1] = ("%d locked book(s) had their pile copy drawn without a link and were hidden again"):format(acc.rezeroed) end
    if acc.released > 0 then parts[#parts + 1] = ("%d unlocked book(s) had no pile link and were given it back"):format(acc.released) end
    if acc.unjudged > 0 then parts[#parts + 1] = ("%d book(s) in play could not be identified yet and are retried"):format(acc.unjudged) end
    if fails > 0 then
        parts[#parts + 1] = ("%d lock or unlock(s) failed in this world%s"):format(fails,
            M._lever_fail_ex and (" (" .. table.concat(M._lever_fail_ex, ", ") .. ")") or "")
    end
    log(("[book-vis] %s: %s%s"):format(acc.why or why, table.concat(parts, "; "),
        acc.example and ("; e.g. " .. acc.example) or ""))
end

--- Driven every tick by main.lua while the world is apply-safe. Locks again the books the
--- SetActorVisible hook flagged, runs the rolling check, retries books that could not be
--- identified, and runs a fast lap one tick after the game has rebuilt its piles.
function M.lever_tick()
    if not M.lever_on() then return end
    M._lever_ticks = (M._lever_ticks or 0) + 1
    local ep = M._world_epoch or 0
    -- A pile rebuild seen by the hook: wait one tick for the game to finish setting the links.
    -- A rebuild before this world's first flush needs nothing more, since the flush locks every
    -- book; one during or after it undoes locks already made, so a fast lap follows.
    if (M._lever_rebuilt or 0) ~= (M._lever_rebuilt_seen or 0) then
        if not M._lever_rebuilt_tick then
            M._lever_rebuilt_tick = M._lever_ticks
        elseif M._lever_ticks > M._lever_rebuilt_tick then
            M._lever_rebuilt_seen, M._lever_rebuilt_tick = M._lever_rebuilt, nil
            M._lever_mgr, M._lever_mgr_epoch = nil, nil
            if M._lever_armed == ep or M._flush_in_progress then M._lever_fast_due = ep end
        end
    end
    -- Not while a reconnect is settling: the snapshots are empty then, so every book would read
    -- as locked.
    if M._reconnect_settle_active then return end
    if not (M._gameplay_active or M._allow_pre_apply) then return end
    -- Books the game just tried to show while locked and linked: lock them now.
    local q = M._lever_q
    if q and #q > 0 and M._lever_armed == ep then
        M._lever_q = nil
        local r = { relocked = 0, rehid = 0, rezeroed = 0, released = 0, unjudged = 0 }
        for i = 1, #q do
            local ok, what = pcall(M._lever_check, q[i])
            if ok and what and r[what] then r[what] = r[what] + 1 end
        end
        M._lever_report(r, "locked again when the game tried to show it", true)
    elseif q and M._lever_armed ~= ep then
        M._lever_q = nil      -- the flush has not run in this world yet; it locks every book
    end
    -- Only in a world the ward flush has already applied the lever to, and not during a flush,
    -- which does the same work.
    if M._lever_armed ~= ep then return end
    if M._flush_in_progress then return end
    if M._lever_fast_due == ep then
        M._lever_fast_due = nil
        M._lever_restart_lap()
        M._lever_fast = true
    end
    -- Books in play that could not be identified: tried again about once a second.
    local u = M._lever_unjudged
    if u and #u > 0 and (M._lever_ticks % 60) == 0 then
        local keep = {}
        for i = 1, #u do
            local ok, what = pcall(M._lever_check, u[i])
            if ok and what == "unjudged" and #keep < 256 then keep[#keep + 1] = u[i] end
        end
        M._lever_unjudged = keep
    end
    if not M._lever_lap or M._lever_lap_epoch ~= ep or M._lever_i > M._lever_n then
        if M._lever_lap and M._lever_lap_epoch == ep and M._lever_lap_r then
            M._lever_report(M._lever_lap_r, M._lever_lap_fast and "after the game rebuilt its book piles"
                or "rolling check")
        end
        M._lever_lap = FindAllOf("BP_GrabbingBook_C")
        M._lever_n = 0
        if M._lever_lap then pcall(function() M._lever_n = #M._lever_lap end) end
        M._lever_i, M._lever_lap_epoch = 1, ep
        M._lever_lap_fast = M._lever_fast and true or false
        M._lever_fast = false
        M._lever_lap_r = { relocked = 0, rehid = 0, rezeroed = 0, released = 0, unjudged = 0 }
        M._lever_lap_comps = {}
        M._lever_unjudged = M._lever_unjudged or {}
        if M._lever_n == 0 then M._lever_lap = nil; return end
    end
    local per = M._lever_lap_fast and M.LEVER_FAST_PER_TICK or M.LEVER_SLOW_PER_TICK
    if M._lever_lap_fast and (M._hold_active or M._cover_up) then per = M.BOOK_APPLY_CHUNK_HOLD end   -- behind the pause hold or the black-out
    local hi = math.min(M._lever_i + per - 1, M._lever_n)
    local r = M._lever_lap_r
    for i = M._lever_i, hi do
        local b = M._lever_lap[i]
        local ok, what = pcall(M._lever_check, b, M._lever_lap_comps)
        if ok and what then
            r[what] = r[what] + 1
            if what == "unjudged" then
                local u2 = M._lever_unjudged
                if #u2 < 256 then u2[#u2 + 1] = b end
            elseif not r.example then
                local aidx = _book_valid_asset_idx(b)
                local ch
                pcall(function() ch = tonumber(b.ItemInfo.Chapter) end)
                r.example = ("%s vol %s (%s)"):format(tostring(aidx and M._asset_to_series[aidx]),
                    ch and tostring(ch + 1) or "?", what)
            end
        end
    end
    M._lever_i = hi + 1
end

--- Has the lever finished locking this world: its first flush done, and no pile rebuild waiting
--- for, or in the middle of, its fast lap? The pause hold waits for this. Always true in the
--- stacks look.
function M.lever_ready()
    if not M.lever_on() then return true end
    local ep = M._world_epoch or 0
    if M._lever_armed ~= ep then return false end
    if M._lever_fast_due == ep or M._lever_fast then return false end
    if (M._lever_rebuilt or 0) ~= (M._lever_rebuilt_seen or 0) then return false end
    if M._lever_lap_fast and M._lever_lap and (M._lever_i or 1) <= (M._lever_n or 0) then return false end
    return true
end

--- What the pile lever holds in this world, for diagnostics and the F8 report.
function M.lever_state()
    return { on = M.lever_on() and true or false,
             armed = M._lever_armed == (M._world_epoch or 0), ready = M.lever_ready(),
             rebuilt = M._lever_rebuilt or 0, failed = M._lever_fail or 0,
             unjudged = M._lever_unjudged and #M._lever_unjudged or 0,
             lap_i = M._lever_i, lap_n = M._lever_n,
             fast = M._lever_lap_fast and true or false }
end

--- One bookcase component's visibility. Showing puts it back to the game's own state, recorded the
--- first time it is touched, rather than forcing it on: forcing it on lit PreviewBookLocation, the
--- ghost book the game shows only while a book is aimed at the case, on every shelf from load, green
--- until looked at and then the game's thin red outline. That ghost is the game's alone to show.
M._comp_vis_orig = {}
local function _set_comp_vis(comp, visible)
    local name, key = "", nil
    pcall(function() name = comp:GetFName():ToString() end)
    if name == "PreviewBookLocation" then return end
    pcall(function() key = comp:GetFullName() end)
    local orig = key and M._comp_vis_orig[key]
    if key and not orig then
        local v, h
        pcall(function() v = comp:IsVisible() end)
        pcall(function() h = comp.bHiddenInGame end)
        if type(v) == "boolean" and type(h) == "boolean" then
            orig = { vis = v, hid = h }
            M._comp_vis_orig[key] = orig
        end
    end
    if visible then
        if not orig then return end          -- unread: leave the game's state alone
        pcall(function() comp:SetVisibility(orig.vis, false) end)
        pcall(function() comp:SetHiddenInGame(orig.hid, false) end)
    else
        pcall(function() comp:SetVisibility(false, false) end)
        pcall(function() comp:SetHiddenInGame(true, false) end)
    end
end

--- Recursively set visibility on a SceneComponent tree. bHiddenInGame alone doesn't
--- always refresh the render proxy in UE 5.5; MarkRenderStateDirty forces invalidation.
local function _walk_set_visibility(comp, visible, owner, depth)
    if not comp or not comp:IsValid() then return end
    if (depth or 0) >= 6 then return end   -- bound recursion depth (runaway / cyclic trees)
    -- Stay within THIS bookcase actor. A child owned by a DIFFERENT actor is an attached book/prop
    -- (handled by L1/L3); recursing into one mid-stream or being torn down derefs freed memory -- the
    -- recurring ward native AV. Fail OPEN (process) if GetOwner is unavailable so warding still works.
    if owner then local same = true; pcall(function() same = (comp:GetOwner() == owner) end); if not same then return end end
    _set_comp_vis(comp, visible)
    -- MarkRenderStateDirty dropped: it force-recreates the render proxy and native-faults on a not-ready
    -- component (a confirmed mid-stream AV site); SetVisibility/SetHiddenInGame above already refresh it.
    local children
    pcall(function() children = comp.AttachChildren end)
    if children then
        local n = 0
        pcall(function() n = #children end)
        if n > 32 then n = 32 end   -- bound a corrupt AttachChildren count (huge Num -> OOB read -> AV @ 0xffff...)
        for i = 1, n do
            local child = children[i]
            if child and child:IsValid() then
                _walk_set_visibility(child, visible, owner, (depth or 0) + 1)
            end
        end
    end
end

-- Ward a bookcase via its OWN StaticMesh collision (no runtime spawn = no world-leak crash).
-- LOCKED: each solid StaticMeshComponent → BLOCK object channels (Pawn=player,
-- PhysicsBody/WorldDynamic=thrown books), IGNORE trace channels (Visibility/Camera/Game) so
-- the placement line-trace misses → solid AND un-interactable. UNLOCKED: restore the captured
-- profile. Treats ALL meshes, not just one — large cases have multiple placement meshes and a
-- single-mesh approach left them placeable at angles hitting an unhandled mesh.
-- Risk: if placement ever traces an object channel instead of a trace channel, cases stay
-- placeable.
local function _ward_collision(case, case_key, locked)
    if not (case and case:IsValid()) then return end
    -- Actor-level collision MUST be on or per-component settings are ignored.
    pcall(function() case:SetActorEnableCollision(true) end)

    local meshes = {}
    local seen, inventory = {}, {}
    local function consider(c)
        if not (c and c:IsValid()) then return end
        local fk; pcall(function() fk = c:GetFullName() end)
        if fk then if seen[fk] then return end seen[fk] = true end
        local nm, cls = "?", "?"
        pcall(function() nm = c:GetFName():ToString() end)
        pcall(function() cls = c:GetClass():GetFName():ToString() end)
        inventory[#inventory + 1] = nm .. ":" .. cls
        -- PreviewBookLocation is a non-blocking marker, not the placement target — skip it.
        if cls == "StaticMeshComponent" and nm ~= "PreviewBookLocation" then
            meshes[#meshes + 1] = c
        end
    end
    local root; pcall(function() root = case:K2_GetRootComponent() end)
    local function walk(c, depth)
        if not (c and c:IsValid()) or depth > 6 then return end
        -- Stay within this bookcase actor (skip attached books/props being torn down); fail OPEN if
        -- GetOwner is unavailable so collision warding still finds the case's own meshes.
        local same = true; pcall(function() same = (c:GetOwner() == case) end); if not same then return end
        consider(c)
        local kids; pcall(function() kids = c.AttachChildren end)
        if kids then
            local n = 0; pcall(function() n = #kids end)
            if n > 32 then n = 32 end   -- bound a corrupt AttachChildren count (huge Num -> OOB read -> AV)
            for i = 1, n do walk(kids[i], depth + 1) end
        end
    end
    if root then walk(root, 0) end
    local comps; pcall(function() comps = case.BlueprintCreatedComponents end)
    if comps then
        local n = 0; pcall(function() n = #comps end)
        if n > 32 then n = 32 end   -- corrupt-count cap (mid-stream BlueprintCreatedComponents Num -> OOB -> AV)
        for i = 1, n do consider(comps[i]) end
    end

    -- Capture each mesh's original collision once (enabled + profile) for restore.
    M._case_orig_collision = M._case_orig_collision or {}
    if case_key and M._case_orig_collision[case_key] == nil then
        local rec = {}
        for i = 1, #meshes do
            if not (meshes[i] and meshes[i]:IsValid()) then goto capture_next end  -- mesh not-ready mid-stream: skip its collision read (native AV)
            local en, pf = 3, "?"
            pcall(function() en = meshes[i]:GetCollisionEnabled() end)
            pcall(function() pf = meshes[i]:GetCollisionProfileName():ToString() end)
            -- Capture per-channel responses so UNLOCK restores the EXACT original, not a
            -- block-all (block-all makes a cabinet body/wall block the placement trace that
            -- originally passed THROUGH to the inner shelf → stays un-placeable when unwarded).
            local resp = {}
            for ch = 0, 31 do
                local v = 0
                pcall(function() v = meshes[i]:GetCollisionResponseToChannel(ch) end)
                resp[ch] = tonumber(v) or 0
            end
            rec[i] = { en = tonumber(en) or 3, pf = pf, resp = resp }
            ::capture_next::
        end
        M._case_orig_collision[case_key] = rec
    end
    local rec = (case_key and M._case_orig_collision[case_key]) or {}

    -- Log the structure once per distinct static-mesh count (so large cases, if
    -- they have extra meshes, are visible).
    M._ward_logged_counts = M._ward_logged_counts or {}
    if not M._ward_logged_counts[#meshes] then
        M._ward_logged_counts[#meshes] = true
        log(("[ward-collision] %d static meshes: %s"):format(#meshes, table.concat(inventory, ", ")))
    end

    -- Object channels (player + thrown books) that must keep blocking:
    -- 0 WorldStatic, 1 WorldDynamic, 2 Pawn, 5 PhysicsBody, 6 Vehicle, 7 Destructible.
    local OBJ_CHANNELS = { 0, 1, 2, 5, 6, 7 }
    local OBJ_SET = { [0] = true, [1] = true, [2] = true, [5] = true, [6] = true, [7] = true }

    -- Identify the PLACEMENT mesh (shelf surface the placement line-trace must hit): the
    -- component named "StaticMesh", or the sole mesh of a single-mesh case (whose name may
    -- differ). Driven to a DETERMINISTIC state in BOTH directions OUTSIDE the captured-
    -- collision gate so a bad/partial capture can never strand it un-placeable.
    local placement_idx = nil
    for i = 1, #meshes do
        local nm = "?"; pcall(function() nm = meshes[i]:GetFName():ToString() end)
        if nm == "StaticMesh" then placement_idx = i; break end
    end
    if not placement_idx and #meshes == 1 then placement_idx = 1 end

    -- Stash the placement mesh so the periodic ward pass reads its ACTUAL collision as
    -- ground truth (Camera channel 4: Ignore=warded, Block=unwarded) instead of re-mutating.
    if case_key and placement_idx then
        M._case_placement_mesh = M._case_placement_mesh or {}
        M._case_placement_mesh[case_key] = meshes[placement_idx]
    end

    -- One-shot per case CLASS: log the unlock placement decision so a future stuck-shelf
    -- report names which mesh was used (and flags the un-disambiguatable multi-mesh/no-StaticMesh case).
    if not locked and case then
        local cls = "?"; pcall(function() cls = case:GetClass():GetFName():ToString() end)
        M._ward_unlock_logged = M._ward_unlock_logged or {}
        if not M._ward_unlock_logged[cls] then
            M._ward_unlock_logged[cls] = true
            if placement_idx then
                local pnm = "?"; pcall(function() pnm = meshes[placement_idx]:GetFName():ToString() end)
                local pen = rec[placement_idx] and rec[placement_idx].en
                log(("[ward-unlock] %s: %d mesh(es), placement='%s' (%s), captured en=%s -> force block-all"):format(
                    cls, #meshes, pnm, (pnm == "StaticMesh") and "by-name" or "sole-mesh", tostring(pen)))
            else
                log(("[ward-unlock] WARNING %s: %d meshes, no 'StaticMesh' + not single-mesh -> per-channel restore MAY stick; send this log"):format(
                    cls, #meshes))
            end
        end
    end

    for i = 1, #meshes do
        if not (meshes[i] and meshes[i]:IsValid()) then goto ward_mesh_next end  -- mesh went not-ready mid-stream: skip BodyInstance mutation (native AV)
        local r = rec[i] or { en = 3, pf = "?" }
        local is_placement = (i == placement_idx)
        -- Safe enabled value for the placement mesh: captured if real, else QueryAndPhysics
        -- (a captured NoCollision must not disable the shelf).
        local pen = (r.en and r.en ~= 0) and r.en or 3
        if locked then
            if is_placement then
                -- Ward the placement mesh deterministically (bypass the captured-en gate) so
                -- the ground-truth read + unlock stay reliable: ignore all, re-block objects.
                pcall(function() meshes[i]:SetCollisionEnabled(pen) end)
                pcall(function() meshes[i]:SetCollisionResponseToAllChannels(0) end)
                for _, ch in ipairs(OBJ_CHANNELS) do
                    pcall(function() meshes[i]:SetCollisionResponseToChannel(ch, 2) end)
                end
                M._ward_canary = meshes[i]
            elseif (r.en or 3) ~= 0 then
                -- Other meshes: same ward (ignore all so the placement trace misses, re-block
                -- object channels so player + books bounce).
                pcall(function() meshes[i]:SetCollisionEnabled(3) end)
                pcall(function() meshes[i]:SetCollisionResponseToAllChannels(0) end)
                for _, ch in ipairs(OBJ_CHANNELS) do
                    pcall(function() meshes[i]:SetCollisionResponseToChannel(ch, 2) end)
                end
                M._ward_canary = meshes[i]
            end
        else
            if is_placement then
                -- UNLOCK the placement mesh UNCONDITIONALLY (solid + block-all) so the trace
                -- always hits it regardless of capture quality.
                pcall(function() meshes[i]:SetCollisionEnabled(pen) end)
                pcall(function() meshes[i]:SetCollisionResponseToAllChannels(2) end)
            elseif (r.en or 3) ~= 0 then
                -- Structural meshes (cabinet body/wall): restore the capture so the placement
                -- trace passes THROUGH to the inner shelf (block-all-ing them was the cabinet bug).
                pcall(function() meshes[i]:SetCollisionEnabled(r.en or 3) end)
                if r.resp then
                    for ch = 0, 31 do
                        local orig = r.resp[ch] or 0
                        local warded_val = OBJ_SET[ch] and 2 or 0
                        if orig ~= warded_val then
                            pcall(function() meshes[i]:SetCollisionResponseToChannel(ch, orig) end)
                        end
                    end
                end
            end
        end
        ::ward_mesh_next::
    end

end

--- Decompose UE FMatrix44f planes into a Lua FTransform table. UE FMatrix is row-major:
--- rows 0-2 are scaled basis vectors, row 3 is translation. Scale = basis magnitudes;
--- rotation via Shoemake matrix→quaternion.
local function _decompose_matrix(xp, yp, zp, wp)
    local sx = math.sqrt(xp.X*xp.X + xp.Y*xp.Y + xp.Z*xp.Z)
    local sy = math.sqrt(yp.X*yp.X + yp.Y*yp.Y + yp.Z*yp.Z)
    local sz = math.sqrt(zp.X*zp.X + zp.Y*zp.Y + zp.Z*zp.Z)
    if sx <= 1e-6 or sy <= 1e-6 or sz <= 1e-6 then return nil end

    -- Normalized rotation matrix (UE row-major: row i = basis vector i)
    local m00, m01, m02 = xp.X/sx, xp.Y/sx, xp.Z/sx
    local m10, m11, m12 = yp.X/sy, yp.Y/sy, yp.Z/sy
    local m20, m21, m22 = zp.X/sz, zp.Y/sz, zp.Z/sz

    -- Shoemake quaternion-from-matrix; sign conventions chosen to invert UE's FQuat→FMatrix.
    local trace = m00 + m11 + m22
    local qx, qy, qz, qw
    if trace > 0 then
        local s = math.sqrt(trace + 1.0) * 2
        qw = 0.25 * s
        qx = (m12 - m21) / s
        qy = (m20 - m02) / s
        qz = (m01 - m10) / s
    elseif m00 > m11 and m00 > m22 then
        local s = math.sqrt(1.0 + m00 - m11 - m22) * 2
        qw = (m12 - m21) / s
        qx = 0.25 * s
        qy = (m10 + m01) / s
        qz = (m20 + m02) / s
    elseif m11 > m22 then
        local s = math.sqrt(1.0 + m11 - m00 - m22) * 2
        qw = (m20 - m02) / s
        qx = (m10 + m01) / s
        qy = 0.25 * s
        qz = (m21 + m12) / s
    else
        local s = math.sqrt(1.0 + m22 - m00 - m11) * 2
        qw = (m01 - m10) / s
        qx = (m20 + m02) / s
        qy = (m21 + m12) / s
        qz = 0.25 * s
    end

    return {
        Rotation    = {X = qx, Y = qy, Z = qz, W = qw},
        Translation = {X = wp.X, Y = wp.Y, Z = wp.Z},
        Scale3D     = {X = sx, Y = sy, Z = sz},
    }
end

-- Pass 1 actor-warding tracker: key → true once a book has bHidden + collision-off applied.
-- Read by the warding/unward passes and the unlocked-state dump.
M._books_warded = {}

-- Drift probe: per case (keyed by GetFullName), the bHidden we last wrote. Compared before
-- the next write to log [bookcase-drift] if the game's BP tick reverted our flag.
M._case_last_applied_hidden = {}

-- Per-case WardCover actor (BP_WardCover chain-link overlay), keyed by GetFullName. The
-- cover is the durable visual ward — its tick is disabled at the class level so the game
-- can't revert it; the legacy SetActorHiddenInGame on the case is kept as a harmless backup.
-- If the pak lacks SpawnWardCover the pcall fails silently → legacy bHidden path alone.
M._case_covers = {}

-- Per-case captured original component collision (keyed by GetFullName). Cleared on reload.
M._case_orig_collision = {}

-- Apply-on-change tracker: last visible (lock) state applied per case (by GetFullName), so
-- warding only re-touches on change — perf + avoids racing world teardown on quit.
M._case_ward_state = {}

-- Per-case placement-mesh ref stashed by _ward_collision. The periodic ward pass reads its
-- Camera-channel collision as GROUND TRUTH so an already-correct case is a no-op (no render-
-- state churn = the crash suspect), still catching drift within one pass. Dropped only on reload.
M._case_placement_mesh = {}

-- One-shot diagnostic flags for v1.1.0 pak functions (first-success / first-failure logging).
M._diag_spawnwardcover_ok    = false
M._diag_spawnwardcover_err   = false
M._diag_pak_probed           = false
M._diag_no_modactor_logged   = false
M._diag_spawnwardcover_table_dumped = false
M._diag_geometry_dumped             = false

-- Books with no HISM canonical (AddInstance failed). Their mesh renders via the actor's own
-- component at its RootComponent position — which can be inside a wall if the level placed
-- the actor at a trigger, so they appear "stuck" when unwarded. Captured for diagnostics.
M._unmapped_warded_books = {}  -- key → { asset_idx, series, section, x, y, z }

-- Snapshot of _series_unlocked from the last apply, to diff + log newly-unlocked series.
M._last_applied_series_unlocked = {}

-- Chunked Pass-1 flush state. _apply_books_to_world walks ~3000 actors; doing it in one tick
-- blocks LoopAsync long enough that AP times out on big bursts, so it's chunked via LoopAsync.
-- _flush_in_progress held start→finalizer; _flush_pending makes the finalizer self-re-fire if
-- a flush was requested mid-run.
M._flush_in_progress = false
M._flush_pending     = false

--- Reset per-world state on every LoadMap into M01 — a fresh world means all captured
--- actor/HISM/glow refs are stale. Bumps the world-epoch so deferred game-thread closures
--- that captured the old world bail (see below).
function M.reset_hism_state()
    -- World epoch, bumped on every reset. Any DEFERRED game-thread closure that captured
    -- the OLD world's refs (book and bookcase arrays) re-checks this and bails instead
    -- of dereferencing freed memory — the LoadMap-teardown use-after-free (a native AV).
    M._world_epoch = (M._world_epoch or 0) + 1
    M._state_sig, M._bundle_sig, M._apply_sig = nil, nil, nil   -- the first State line of every world prints
    M._cnt_cases, M._cnt_by_case, M._cnt_hot, M._cnt_verdicts, M._cnt_lap_done, M._count_total = nil, nil, nil, nil, false, nil   -- a new world starts over
    M._mis_flagged = nil
    M._cnt_wrong, M._cnt_wrong_seen, M._cnt_wrong_said = nil, nil, nil
    -- Ward pump: invalidate the old world. Bump the generation (so an in-flight stale
    -- closure self-noops its gen-guarded busy-clear), free the gate, reset the alive
    -- log, and release the L1 flush lock. The queue is deliberately NOT rebound here --
    -- that would race the async pump's pop; the old-epoch units still in it are dropped
    -- harmlessly by the pump's epoch check as it drains.
    M._pump_gen = (M._pump_gen or 0) + 1
    M._pump_busy = false
    M._pump_alive_logged = false
    M._flush_in_progress = false
    M._flush_pending = false
    M._l1_resume = nil   -- drop any cross-frame L1 book-flush resume that captured the old world's actors
    M._ward_settled = false   -- fresh world: bookcase sublevels re-streaming; re-require the settle before warding
    M._ward_stable_passes = 0
    M._ward_total_passes = 0
    M._ward_prev_case_n = nil
    M._fast_stable = 0; M._fast_total = 0; M._fast_prev_case_n = nil   -- reset the button-gate readiness poller
    M._section_sorted_cache = nil   -- old world's case refs; rebuild the cached per-section sort next pass
    M._books_warded = {}
    -- Pile lever: the new world's books have their links again and its own manager; the rolling
    -- check waits for this world's first flush. A rebuild already counted belongs to the old world.
    M._lever_mgr, M._lever_mgr_epoch, M._lever_armed = nil, nil, nil
    M._lever_lap, M._lever_lap_r, M._lever_fast, M._lever_acc = nil, nil, false, nil
    M._lever_q, M._lever_unjudged, M._lever_fast_due, M._lever_lap_comps = nil, nil, nil, nil
    M._lever_fail, M._lever_fail_ex, M._lever_fail_said = 0, nil, nil
    M._hold_active = false   -- main.lua's pause hold sets it again once it holds the player in this world
    M._lever_rebuilt_seen, M._lever_rebuilt_tick = M._lever_rebuilt, nil
    M._attune_base = {}          -- old world's skill objects are gone; recapture on next pass
    M._attune_log_state = {}
    M._attune_dirty = false      -- fresh skill objects hold the game's own values
    M._bag_live_max = nil        -- capacity reset to the saved <=15; re-bootstrap from the chest checks
    M._bag_logged_target = nil
    M._bag_gate_logged = nil
    M._bag_orphans_done = false  -- the surplus is re-orphaned by every load, so re-check each world
    M._unmapped_warded_books = {}
    M._books_retry_at = nil
    M._last_applied_series_unlocked = {}
    M._case_last_applied_hidden = {}
    -- WardCover actors are destroyed on reload; drop dangling refs (next apply re-spawns).
    M._case_covers = {}
    M._case_orig_collision = {}
    M._case_ward_state = {}
    M._case_placement_mesh = {}
    M._comp_vis_orig = {}
    M._section_to_label = nil
    M._section_glow_state = {}
    M._section_glow_orig = {}
    -- Bookcase index points at the OLD world's actors. Keeping it pins the old world (no GC)
    -- and makes the next pass ward stale cases, leaving the new ones un-warded after
    -- Menu→Continue (which doesn't fire set_gameplay_active(false)). Clear + force re-index.
    M._section_to_cases = {}
    M._case_to_section = {}
    M._stray_cases = {}
    M._cases_indexed = false
    M._ward_canary = nil
    -- A full collect used to run here, to reclaim the world's worth of bridge wrappers the clears
    -- above just released. Removed: this function runs inside the LoadMap teardown, which is the
    -- one window this game is known to die in (the 1.1.0-beta5 use-after-free), and a crash landed
    -- there within milliseconds of this line. Finalizing wrappers while the engine frees the
    -- objects behind them is not a risk worth taking for an unproven memory saving. The collector
    -- reclaims them a little later on its own.
    log("[hism-reset] cleared HISM mapping state (will re-init on next apply-safe)")
end

--- Set of series that are unwarded (pickable) now, given item state + the
--- only_unward_shelfable_books mode. Returns {[series] = true}; recomputed each apply.
---   Off (default): every RECEIVED series is pickable, no shelf gating. (Row completion
---     still needs the home case open — separate bookcase warding — so this never makes
---     a check unreachable.)
---   On (strict): a series stays warded until its home case is open (cases_open >= shelf_req).
function M._compute_unwarded_set(only_shelfable)
    local unwarded = {}
    if not only_shelfable then
        -- Off (default): every RECEIVED series is pickable, no shelf gating.
        for series_name in pairs(M._series_unlocked) do
            unwarded[series_name] = true
        end
        return unwarded
    end
    -- On (strict): gate each received series on its home bookcase being open
    -- (cases_open >= shelf_req for its section).
    local shelf_req_map = (M._slot_data and M._slot_data.shelf_req_map) or {}
    for series_name in pairs(M._series_unlocked) do
        local section_id = M._series_to_section[series_name]
        if section_id then
            local cases_open = M._shelves_open[section_id] or 0
            local needed = shelf_req_map[series_name] or 1
            if cases_open >= needed then unwarded[series_name] = true end
        end
    end
    return unwarded
end

--- Series whose home bookcase is open right now, unlock state aside.
---
--- The per-book unlocks (bundles, individual books) reveal a book on its own item, so the
--- series gate above never sees them: with no series unlocked its set is empty, and every
--- bundled book came out whether or not its bookcase was open. only_unward_shelfable_books
--- means the same thing however a book arrived, so the per-book path checks this instead.
function M._compute_case_open_set()
    local open = {}
    local shelf_req_map = (M._slot_data and M._slot_data.shelf_req_map) or {}
    for series_name, section_id in pairs(M._series_to_section) do
        local cases_open = M._shelves_open[section_id] or 0
        if cases_open >= (shelf_req_map[series_name] or 1) then open[series_name] = true end
    end
    return open
end

-- Chunked-flush tuning: books per tick, and the yield between chunks so the LoopAsync poll
-- thread can pump c:poll(). 50ms < the 100-150ms AP heartbeat, keeping the socket alive.
local BOOK_APPLY_CHUNK_SIZE     = M._poll_on_game_thread and 30 or 300  -- single-thread: tiny chunks/frame (spread the flush over ~100 frames, <1s even at 120fps)
-- While main.lua holds the player in the pause menu (M._hold_active) or keeps the view black while
-- a world comes up (M._cover_up), a frame hitch cannot be felt, so the flush takes bigger chunks
-- and the wait ends sooner.
M.BOOK_APPLY_CHUNK_HOLD = 400
local BOOK_APPLY_CHUNK_DELAY_MS = 50

--- Ward/unward every BP_GrabbingBook_C by whether its series is in the unwarded set.
--- Section is NOT part of the per-book gate (that's bookcase visibility). Chunked so the
--- LoopAsync poll thread keeps the AP socket alive during big bursts; finalizer runs last.
--- Re-entry: a flush requested mid-run sets _flush_pending and the finalizer self-re-fires;
--- concurrent flushes aren't supported.
function M._apply_books_to_world()
    -- Re-entry guard: if a flush is running, mark a follow-up; the finalizer picks it up.
    if M._flush_in_progress then
        M._flush_pending = true
        return
    end

    local books = FindAllOf("BP_GrabbingBook_C")
    if not books then
        log("(FindAllOf returned nil; no books to apply)")
        return
    end
    local n = 0
    pcall(function() n = #books end)
    if n == 0 then
        log("(no books in level)")
        return
    end

    -- Unwarded set computed once per apply (per-book code just does a table lookup). The
    -- snapshot stays consistent across this flush's chunks; mid-flight changes are caught
    -- by the _flush_pending re-fire.
    local only_shelfable = M._slot_data
        and M._slot_data.only_unward_shelfable_books == 1
    local unwarded_set = M._compute_unwarded_set(only_shelfable)
    local case_open_set = only_shelfable and M._compute_case_open_set() or nil

    -- MOD-thread snapshots of the Lua state tables the game-thread finalizer (_finalize_apply_books,
    -- which runs INSIDE the L1 pump closure) diffs against. The finalizer must never iterate the live
    -- M._series_unlocked / M._shelves_open / M._last_applied_series_unlocked that the mod thread
    -- (_recompute_state / reset_hism_state) rewrites concurrently -> the rc3 cross-thread Lua-heap
    -- race. Captured here on the mod thread (serialized with _recompute_state).
    local series_snap = {}
    for s in pairs(M._series_unlocked) do series_snap[s] = true end
    local shelves_snap = {}
    for sid, c in pairs(M._shelves_open) do shelves_snap[sid] = c end
    local last_applied_snap = M._last_applied_series_unlocked or {}

    -- Are book actors INITIALIZED yet? On first M01 load ItemInfo.AssetIdx is default 0
    -- until the game's population logic runs, and warding un-init actors crashes. Require
    -- >=2 distinct non-zero AssetIdx among 20 books in play before treating it as safe.
    do
        local distinct, read = M._sample_live_identities(books, n, 20, 2)
        if distinct < 2 then
            local isig = ("%d/%d"):format(distinct, read)
            if isig ~= M._ii_sig then                         -- once per distinct reading
                M._ii_sig = isig
                log(("(books spawned but ItemInfo not populated: %d distinct AssetIdx in sample of %d; deferring)"):format(
                    distinct, read))
            end
            -- Nothing else re-fires the pass until the next item, so poll for population.
            if M._poll_on_game_thread then
                M._books_retry_at = os.time() + 2
            elseif not M._books_retry_async then
                M._books_retry_async = true
                LoopAsync(2000, function()
                    M._books_retry_async = false
                    M.flush_apply()
                    return true
                end)
            end
            return
        end
    end

    -- Committed to a flush: take the lock and start the chunked Pass-1 driver.
    M._flush_in_progress = true
    -- Capture the world epoch at flush start. The chunk worker closes over `books`
    -- (the old-world actor array); if the world reloads mid-flush, a pending LoopAsync
    -- reschedule would re-stamp its pump unit with the NEW epoch and pass the pump's
    -- guard, then iterate freed actors -> native AV. The per-flush epoch closes that
    -- gap (mirrors reconcile, which the chunk worker otherwise lacks).
    local flush_epoch = M._world_epoch
    -- The ~3000-actor walk is too high-volume to mark per book; timestamp the whole flush
    -- so a crash trace shows a flush was in flight. BOOK_ACTOR_WARDING is the bisection lever.
    trace.mark("books-flush", nil, "n=" .. tostring(n))
    local stats = { warded = 0, unwarded = 0, skipped = 0, gate_skipped_unwards = 0,
                    unwarded_set = unwarded_set, case_open_set = case_open_set, seen = {} }
    local cursor = 1

    -- Cache ModActor once per flush (vs FindFirstOf per book). nil if the pre-v1.1.0 pak is
    -- installed or load failed → legacy SetActorHiddenInGame is the only ward.
    local mod_actor = FindFirstOf("ModActor_C")
    if not (mod_actor and mod_actor:IsValid()) then mod_actor = nil end

    -- Hidden book look: locked books are held by the pile lever (see "Pile lever" above).
    local lever_on = M.lever_on()


    -- Cache any valid BP_BookCase_C as a MoveToBookCase attachment target (it needs a
    -- non-null AttchedActor; any case works).
    local any_case
    do
        local cases = FindAllOf("BP_BookCase_C")
        if cases then
            local n = 0; pcall(function() n = #cases end)
            for i = 1, n do
                local c = cases[i]
                if c and c:IsValid() then
                    any_case = c
                    break
                end
            end
        end
    end

    -- One-shot ModActor function probe: logs which expected BP functions exist, to tell
    -- "pak loaded but functions missing" from "pak not loaded" from "spawn fails at call time".
    if mod_actor and not M._diag_pak_probed then
        M._diag_pak_probed = true
        local found = {
            SpawnWardCover          = false,
            SpawnWardCover_Cabinet  = false,
            SpawnWardCover_Small    = false,
            SpawnWardCover_Smallest = false,
            DespawnWardCover        = false,
        }
        for fname, _ in pairs(found) do
            local probe_ok = pcall(function()
                local fn = mod_actor[fname]
                if fn ~= nil then found[fname] = true end
            end)
            if not probe_ok then
                found[fname] = false
            end
        end
        log(("[ward-diag] ModActor function probe: SpawnWardCover=%s SpawnWardCover_Cabinet=%s SpawnWardCover_Small=%s SpawnWardCover_Smallest=%s DespawnWardCover=%s"):format(
            tostring(found.SpawnWardCover),
            tostring(found.SpawnWardCover_Cabinet),
            tostring(found.SpawnWardCover_Small),
            tostring(found.SpawnWardCover_Smallest),
            tostring(found.DespawnWardCover)))
    elseif not mod_actor and not M._diag_no_modactor_logged then
        M._diag_no_modactor_logged = true
        log("[ward-diag] No ModActor_C found in world — cover features disabled. Pak missing or not yet loaded?")
    end

    --- Ward/unward one book. Extracted to keep the chunk loop readable.
    local function _apply_one_book(book)
        if not (book and book:IsValid()) then
            stats.skipped = stats.skipped + 1
            return
        end
        -- Skip uninitialized orphans (default BookInfo; warding them corrupts HISM state).
        -- _book_valid_asset_idx returns nil for orphans but 0 for the real 1A series.
        local asset_idx = _book_valid_asset_idx(book)
        if asset_idx == nil then
            stats.skipped = stats.skipped + 1
            return
        end
        -- A book a Veil holds hidden stays as it is until the Veil ends and re-asserts the ward.
        if M._veil_has(book) then
            stats.skipped = stats.skipped + 1
            return
        end
        local series_name = M._asset_to_series[asset_idx]
        -- Per-book modes: read this book's Chapter once -- used for both the unlock rule here and
        -- the pile-instance teleport after warding.
        local chapter = nil
        if M._per_book_unlocks and series_name then
            local cok, ch = pcall(M._book_chapter, book)
            if cok then chapter = ch end
        end
        -- The shared rule, on this flush's own copy of the sets. A book it cannot judge (nil) is
        -- warded: the flush is what establishes the ward, and the reconcile sweep heals a book
        -- that turns out to be unlocked.
        local should_unward = M.book_rule(series_name, chapter, unwarded_set, case_open_set) == true
        if should_unward and chapter ~= nil then stats.seen[series_name .. "|" .. chapter] = true end
        local key = book:GetFullName()
        local is_warded = M._books_warded[key] or false
        local ok = pcall(function()
            if should_unward then
                -- Unconditional unward (SetActorHiddenInGame/Collision are idempotent). An
                -- `if is_warded` gate stranded the last 1-2 of a series: a book first seen at
                -- AssetIdx=0, or respawned by streaming with a new key, had no tracker entry.
                -- gate_skipped_unwards counts those (high first flush, ~0 = real drift catches).
                if not is_warded then
                    stats.gate_skipped_unwards = stats.gate_skipped_unwards + 1
                end
                -- Before the actor writes: giving the link back lets the game lay the pile copy
                -- at the actor, which also hides the actor; the write below shows it again.
                if lever_on and _diag_on("BOOK_ACTOR_WARDING") then
                    if not M.lever_show(book) then stats.lever_fail = (stats.lever_fail or 0) + 1 end
                end
                if _diag_on("BOOK_ACTOR_WARDING") then
                    book:SetActorHiddenInGame(false)
                    book:SetActorEnableCollision(true)
                end
                M._books_warded[key] = nil
            elseif lever_on then
                -- Every pass, not only the first: the lock is cheap once in place, and it puts back
                -- a link the game has set again since.
                if _diag_on("BOOK_ACTOR_WARDING") then
                    if M.lever_hide(book) then stats.lever_held = (stats.lever_held or 0) + 1
                    else stats.lever_fail = (stats.lever_fail or 0) + 1 end
                end
                M._books_warded[key] = true
            else
                -- The stacks look: a locked book stays VISIBLE and is only made ungrabbable.
                if not is_warded then
                    if _diag_on("BOOK_ACTOR_WARDING") then book:SetActorEnableCollision(false) end
                    M._books_warded[key] = true
                end
            end
        end)
        -- Assemble ward, set with the rest of the warding rather than left to the sweep. The skill
        -- skips any book whose AttachedActor is set, and reads it before asking CanBeGrab, so the
        -- anchor has to be in place before the first cast -- the reconcile cursor covers 20 books
        -- every 5s and would take a quarter of an hour to reach the whole library.
        if M._ward_anchor then pcall(M._ward_anchor, book, not should_unward) end
        -- A revealed book resting on a shelf it spawned on goes to the floor in front of it, so it
        -- is not inside a book the player shelved into its space while it was hidden. Once per
        -- book per world, and only a book that has never been moved.
        if ok and should_unward and _diag_on("SHELF_BOOK_DROP") then
            local SD = package.loaded["AP/ShelfDrop"]
            if not SD then
                local rok, mod = pcall(require, "AP/ShelfDrop")
                SD = rok and mod or nil
            end
            if SD then pcall(SD.on_unward, M, book) end
        end
        if ok then
            if should_unward then stats.unwarded = stats.unwarded + 1
            else stats.warded = stats.warded + 1 end
        else
            stats.skipped = stats.skipped + 1
        end
    end

    -- Finalizer after the last chunk: diff log, state summary, in-progress/pending bookkeeping.
    local function _finalize_apply()
        M._finalize_apply_books(books, n, stats, series_snap, shelves_snap, last_applied_snap)
        if lever_on then
            log(("[book-lever] flush: %d locked book(s) held by the pile lever, %d could not be locked or unlocked"):format(
                stats.lever_held or 0, stats.lever_fail or 0))
            M._lever_armed_now(flush_epoch)
        end
        M._flush_in_progress = false

        if M._flush_pending then
            M._flush_pending = false
            if M._poll_on_game_thread then
                -- Single-thread: no marshal to nest -- let the pawn-tick scheduler re-fire flush next
                -- frame (a flag, not recursion, so a self-re-pending flush can't starve the tick).
                M._flush_reflush_pending = true
            else
                -- Bounce to the ASYNC thread, not inline: this finalizer can run inside a
                -- game-thread closure, and flush_apply → ExecuteInGameThread would then NEST
                -- those calls (UE4SS #1180: scheduling a tick-action mid-iteration of the list).
                LoopAsync(10, function() M.flush_apply() return true end)
            end
        end
    end

    --- Chunked Pass 1 on the game thread. Each chunk's writes run via _on_game_thread, then
    --- reschedule through LoopAsync so the next ExecuteInGameThread is issued from the async
    --- thread, never nested in a game-thread callback (UE4SS #1180). pcall-guarded so a
    --- throwing chunk releases the flush lock instead of wedging every future flush.
    local _book_run_chunk
    local function _book_process_one_chunk()
        local per = ((M._hold_active or M._cover_up) and M._poll_on_game_thread) and M.BOOK_APPLY_CHUNK_HOLD
            or BOOK_APPLY_CHUNK_SIZE
        local chunk_end = math.min(cursor + per - 1, n)
        -- The flush spans ~100 frames and logs nothing until the finalizer, so a crash inside it
        -- would otherwise leave no cursor. Every 10th chunk only: trace.mark flushes to disk, and
        -- one synchronous write per frame would perturb the window it is meant to describe.
        if (cursor % (BOOK_APPLY_CHUNK_SIZE * 10)) < BOOK_APPLY_CHUNK_SIZE or chunk_end >= n then
            trace.mark("l1-chunk", nil, ("cur=%d/%d"):format(cursor, n))
        end
        for i = cursor, chunk_end do
            _apply_one_book(books[i])
        end
        cursor = chunk_end + 1
    end
    _book_run_chunk = function()
        _on_game_thread(function()
            -- World reloaded mid-flush: `books`/cursor point at the freed old world.
            -- Abort without touching them, and without rescheduling or running the
            -- finalizer (which would clobber a new flush's lock -- reset_hism_state owns
            -- it now). The orphaned driver self-terminates here.
            if (M._world_epoch or 0) ~= flush_epoch then M._l1_resume = nil; return end
            local ok, err = pcall(_book_process_one_chunk)
            if not ok then
                M._flush_in_progress = false
                M._l1_resume = nil
                trace.mark("books-chunk-error", nil, tostring(err))
                log("[apply] book chunk error -> released flush lock: " .. tostring(err))
                return
            end
            if cursor <= n then
                if M._poll_on_game_thread then
                    -- single-thread: process ONE 300-book chunk per pawn-tick frame (doing all ~3072
                    -- in one frame is the item-receipt hitch). The master scheduler calls M._l1_resume().
                    M._l1_resume = _book_run_chunk
                else
                    LoopAsync(BOOK_APPLY_CHUNK_DELAY_MS, function() _book_run_chunk() return true end)
                end
            else
                M._l1_resume = nil
                _finalize_apply()
            end
        end, "BOOK_ACTOR_GAMETHREAD")
    end

    _book_run_chunk()
end

--- Pass-1 finalizer: diff log, state summary.
function M._finalize_apply_books(books, n, stats, series_snap, shelves_snap, last_applied_snap)
    -- series_snap / shelves_snap / last_applied_snap are MOD-thread snapshots passed by
    -- _apply_books_to_world. This runs on the GAME thread (L1 pump closure), so it must NOT iterate
    -- the live M._series_unlocked / M._shelves_open / M._last_applied_series_unlocked (the mod thread
    -- rewrites them) -> use the immutable snapshots. Fallback to live for any direct call.
    series_snap = series_snap or M._series_unlocked
    shelves_snap = shelves_snap or M._shelves_open
    last_applied_snap = last_applied_snap or M._last_applied_series_unlocked
    -- Diff series vs the last snapshot for newly-unwarded series; logs per-series
    -- counts and flags any unmapped books (may appear stuck at an internal trigger location).
    local newly_unlocked = {}
    for s in pairs(series_snap) do
        if not last_applied_snap[s] then
            newly_unlocked[#newly_unlocked+1] = s
        end
    end
    if #newly_unlocked > 0 then
        local newly_set = {}
        local per_series_total, per_series_stuck, per_series_section = {}, {}, {}
        for _, s in ipairs(newly_unlocked) do
            newly_set[s] = true
            per_series_total[s] = 0
            per_series_stuck[s] = 0
        end
        for i = 1, n do
            local book = books[i]
            if book and book:IsValid() then
                local aidx = _book_valid_asset_idx(book)
                if aidx ~= nil then
                    local sname = M._asset_to_series[aidx]
                    if sname and newly_set[sname] then
                        per_series_total[sname] = per_series_total[sname] + 1
                        if not per_series_section[sname] then
                            per_series_section[sname] = M._asset_to_section[aidx] or "?"
                        end
                        local k = book:GetFullName()
                        if M._unmapped_warded_books[k] then
                            per_series_stuck[sname] = per_series_stuck[sname] + 1
                        end
                    end
                end
            end
        end
        table.sort(newly_unlocked, function(a, b)
            local sa, sb = per_series_section[a] or "?", per_series_section[b] or "?"
            if sa ~= sb then return sa < sb end
            return a < b
        end)
        local total_stuck = 0
        for _, s in ipairs(newly_unlocked) do total_stuck = total_stuck + (per_series_stuck[s] or 0) end
        log(("[series-unlock] %d series newly unwarded (%d book(s) may be stuck):"):format(
            #newly_unlocked, total_stuck))
        for _, sname in ipairs(newly_unlocked) do
            local total = per_series_total[sname] or 0
            local stuck = per_series_stuck[sname] or 0
            local section = per_series_section[sname] or "?"
            if stuck > 0 then
                log(("  [%s] '%s': %d book(s) unwarded, %d POTENTIALLY STUCK"):format(
                    section, sname, total, stuck))
            else
                log(("  [%s] '%s': %d book(s) unwarded (clean)"):format(
                    section, sname, total))
            end
        end
    end
    -- Update snapshot for next diff (build local, swap the reference atomically).
    local new_last_applied = {}
    for s in pairs(series_snap) do new_last_applied[s] = true end
    M._last_applied_series_unlocked = new_last_applied

    local section_n = 0
    for _, c in pairs(shelves_snap) do
        if c > 0 then section_n = section_n + 1 end
    end
    local series_n = 0
    for _ in pairs(series_snap) do series_n = series_n + 1 end
    local ssig = ("sections-active=%d series=%d | applied: unwarded=%d warded=%d skipped=%d gate-skipped-unwards=%d"):format(
        section_n, series_n, stats.unwarded, stats.warded, stats.skipped, stats.gate_skipped_unwards)
    if ssig ~= M._state_sig then                              -- only when it changes (reset at first movement)
        M._state_sig = ssig
        log("State: " .. ssig)
    end
    -- Per-book modes: what the rule says should be unwarded against the books the walk reached.
    -- A difference names the books, so a book that stays hidden is a line in the log rather
    -- than a search of the library.
    if M._per_book_unlocks and stats.seen then
        local open, uw = stats.case_open_set, stats.unwarded_set or {}
        local expected, reached, missing = 0, 0, {}
        for _ in pairs(stats.seen) do reached = reached + 1 end
        for bid in pairs(M._books_unlocked or {}) do
            local sname = bid:match("^(.*)|%d+$")
            if sname and (uw[sname] or not open or open[sname]) then
                expected = expected + 1
                if not stats.seen[bid] and #missing < 6 then missing[#missing + 1] = bid end
            end
        end
        local asig = expected .. "/" .. reached
        if expected == reached then asig = nil end
        if asig ~= M._apply_sig then
            M._apply_sig = asig
            if asig then
            log(("[apply] %d book(s) should be unwarded, the walk reached %d; not reached: %s%s"):format(
                expected, reached, table.concat(missing, ", "), (expected - reached) > #missing and ", ..." or ""))
            end
        end
    end
end

-- ============================================================================
-- Periodic actor-state reconciliation
-- ============================================================================
-- Continuous repair of the book ACTOR (not its pile copy). Pass 1's actor ward
-- is event-driven and the SetActorVisible/grab hooks miss cases, so when an unwarded book's
-- actor lazy-streams in or the game's distance swap leaves a flag stale, two bugs appear:
--   * collision left OFF -> visible but not grabbable.
--   * SM_Book_1 left hidden -> grabbable but invisible (the shown actor form renders nothing).
-- For each UNWARDED book, assert those two flags, writing ONLY when the live value disagrees
-- (read-before-write ground truth, like WARD_GROUND_TRUTH) so steady state = zero render-
-- state churn. Swap-safe: never touches actor bHidden
-- (the game's distance swap — pinning it would double-render a far book), and corrects
-- SM_Book_1 only when bHidden=false (the shown form). Rolling cursor + budget keeps the async
-- poll loop pumping; warded books are skipped (the pile lever keeps them hidden).
-- Single-thread runs the reconcile pass on the 60fps pawn tick, so a 1000-book pass hitches; use a
-- smaller per-pass budget (its rolling cursor still covers everything over a few passes). Legacy async = 1000.
-- 100 books per 5s pass reads the library in about two and a half minutes; the read pass is a
-- few property reads per book, and only mismatches reach the write pass.
local RECONCILE_BUDGET = M._poll_on_game_thread and 100 or 1000
function M.reconcile_book_actors()
    if not _diag_on("BOOK_ACTOR_RECONCILE") then return end
    if not M._apply_safe then return end
    if M._flush_in_progress then return end          -- don't race an active Pass-1 flush
    -- Drop the snapshot when the world reloaded (stale epoch).
    if M._recon_books and (M._world_epoch or 0) ~= (M._recon_epoch or 0) then
        M._recon_books = nil
    end
    if not M._recon_books or (M._recon_cursor or 1) > (M._recon_n or 0) then
        -- Sweep boundary: re-snapshot the book list + unwarded set.
        M._recon_books = FindAllOf("BP_GrabbingBook_C")
        M._recon_n = 0
        if M._recon_books then pcall(function() M._recon_n = #M._recon_books end) end
        M._recon_cursor = 1
        M._recon_epoch = M._world_epoch
        if M._recon_n == 0 then return end
    end
    -- Each book is judged by book_rule against the current snapshots, never a set held for the
    -- lap. A lap over the library takes minutes, and a lap-old set called every book a shelf
    -- unlock had just revealed warded, so this sweep put the ward anchor back on it and Assemble
    -- and Insight skipped it as shelved: a book the player could not find until a reload.
    local books = M._recon_books
    if not books then return end
    local epoch0 = M._world_epoch
    local lo = M._recon_cursor
    local hi = math.min(lo + RECONCILE_BUDGET - 1, M._recon_n)
    -- READ pass (async thread): collect only the unwarded books whose live flags are wrong.
    local fixes = {}
    local checked_unwarded = 0
    for i = lo, hi do
        local b = books[i]
        if b and b:IsValid() then
            local aidx = _book_valid_asset_idx(b)
            local series = aidx ~= nil and M._asset_to_series[aidx] or nil
            -- Reconcile (restore mesh/collision) any book that SHOULD be shown by the shared
            -- rule. A book it cannot judge is treated as warded here, as the flush treats it.
            local reconcile_this = false
            if series then
                local chapter = nil
                if M._per_book_unlocks then
                    local cok, ch = pcall(M._book_chapter, b)
                    if cok then chapter = ch end
                end
                reconcile_this = M.book_rule(series, chapter) == true
            end
            -- A Veil holds this book hidden: treated as warded here, so nothing below shows it.
            if reconcile_this and M._veil_has(b) then reconcile_this = false end
            -- Anchor warded books to a bookcase, clear the anchor when they become unwarded.
            -- Assemble skips any book whose AttachedActor is set -- that is how it leaves shelved
            -- books alone -- and it reads the field before asking CanBeGrab, so the anchor has to
            -- already be there when the skill runs. This rolling sweep is what keeps it there.
            if series ~= nil and M._ward_anchor then
                pcall(M._ward_anchor, b, not reconcile_this)
            end
            if reconcile_this then
                checked_unwarded = checked_unwarded + 1
                -- Collision must be ON for an unwarded book.
                local coll
                pcall(function() coll = b:GetActorEnableCollision() end)
                local fix_coll = (coll == false)
                -- SM_Book_1: only fix in the SHOWN form (bHidden=false); the far HISM form
                -- renders via the pile, leave it alone.
                local bhid
                pcall(function() bhid = b.bHidden end)
                local fix_mesh, sm = false, nil
                if bhid == false then
                    pcall(function() sm = b.SM_Book_1 end)
                    if sm and sm:IsValid() then
                        local mh, mv
                        pcall(function() mh = sm.bHiddenInGame end)
                        pcall(function() mv = sm.bVisible end)
                        if mh == true or mv == false then fix_mesh = true end
                    end
                end
                -- Hidden by the ward while it should show: the flush did not reach this book (an
                -- actor or a chapter it could not read at the time). Healed here, and named in the
                -- log, so a book that stayed hidden is a line to read rather than a library to
                -- search. Only a book this mod hid: the game hides actors of its own, a far book
                -- drawn by its pile, a book in the bag, and those are not ours to show.
                local wkey = nil
                pcall(function() wkey = b:GetFullName() end)
                local fix_hide = (bhid == true) and M._book_hide_mode and wkey and M._books_warded[wkey] == true or false
                local chapter = nil
                if fix_hide then
                    pcall(function()
                        local info = b.ItemInfo
                        if info and info:IsValid() then chapter = tonumber(info.Chapter) end
                    end)
                end
                if fix_coll or fix_mesh or fix_hide then
                    fixes[#fixes + 1] = { book = b, coll = fix_coll, mesh = fix_mesh, hide = fix_hide,
                                          sm = sm, series = series, aidx = aidx, chapter = chapter }
                end
            end
        end
    end
    M._recon_cursor = hi + 1
    if #fixes == 0 then return end
    -- WRITE pass (mismatched books only), game-thread-gated like Pass 1. Re-check the world
    -- epoch first — a reload between read and a marshaled write leaves `fixes` pointing at
    -- freed actors (a native AV pcall can't catch).
    _on_game_thread(function()
        if (M._world_epoch or 0) ~= (epoch0 or 0) then return end
        local c_coll, c_mesh, c_hide = 0, 0, 0
        for _, f in ipairs(fixes) do
            local b = f.book
            if b and b:IsValid() then
                if f.hide then
                    pcall(function() b:SetActorHiddenInGame(false) end)
                    pcall(function() b:SetActorEnableCollision(true) end)
                    local key = nil
                    pcall(function() key = b:GetFullName() end)
                    if key then M._books_warded[key] = nil end
                    -- Give the pile link back; the game then lays the pile copy at the actor and
                    -- hides the actor, so it is shown again after.
                    pcall(M.lever_show, b)
                    pcall(function() b:SetActorHiddenInGame(false) end)
                    c_hide = c_hide + 1
                    if c_hide <= 5 then
                        log(("[reconcile] unwarded %s vol %s: it should show and was hidden"):format(
                            tostring(f.series), f.chapter and tostring(f.chapter + 1) or "?"))
                    end
                end
                if f.coll then
                    pcall(function() b:SetActorEnableCollision(true) end)
                    c_coll = c_coll + 1
                end
                if f.mesh and f.sm and f.sm:IsValid() then
                    pcall(function() f.sm:SetHiddenInGame(false, false) end)
                    pcall(function() f.sm:SetVisibility(true, false) end)
                    c_mesh = c_mesh + 1
                end
            end
        end
        log(("[reconcile] corrected %d book(s) (coll=%d mesh=%d unhid=%d) of %d examined"):format(
            #fixes, c_coll, c_mesh, c_hide, checked_unwarded))
    end, "BOOK_ACTOR_GAMETHREAD")
end

-- ============================================================================
-- Apply: Bookcases (section-gated visibility)
-- ============================================================================

-- Each section has one BP_M01_CabinetLabel_01_C whose `Label Number` (int32) maps
-- ordinally: 1..14 → 1A..1N, 21..37 → 2A..2Q (gap 15-20 unused). This is the authoritative
-- section mapping — CDI[1]-based derivation is wrong for ~10 sections vs the in-game labels.
local function _label_num_to_section(n)
    if n == nil then return nil end
    n = tonumber(n)
    if not n then return nil end
    if n >= 1 and n <= 14 then
        return "1" .. string.char(string.byte("A") + n - 1)
    elseif n >= 21 and n <= 37 then
        return "2" .. string.char(string.byte("A") + n - 21)
    end
    return nil
end

--- What identifies a list of bookcase actors: each one's address and full name, in list order.
local function _case_list_sig(list, n)
    local parts = {}
    for i = 1, n do
        local c = list[i]
        local addr, name = "?", "?"
        if c and c:IsValid() then
            pcall(function() addr = tostring(c:GetAddress()) end)
            pcall(function() name = c:GetFullName() end)
        end
        parts[i] = addr .. "=" .. name
    end
    return table.concat(parts, ";")
end

--- `live` is the caller's own fresh list of every bookcase actor, when it has one, so the
--- object list is not walked for it again here.
function M._index_bookcases(silent, live)
    M._case_sig = nil
    M._section_to_cases = {}
    M._case_to_section  = {}
    -- A (re)index means our view of the world changed (e.g. quit→Continue reuses actor
    -- paths). Drop the warding tracker so every case re-wards fresh.
    M._case_ward_state = {}
    M._section_sorted_cache = nil   -- case membership/order changed -> rebuild the cached per-section sort
    M._ward_ground_truth_due = true -- first pass after (re)index reads real collision to seed the ward cache
    -- Do NOT drop the sign-glow caches here. refresh_index_if_changed re-indexes on every
    -- streaming change, but CabinetLabels + their SpotLights live in the PERSISTENT level.
    -- Clearing the caches forced _apply_label_glow to re-touch all 31 SpotLights every
    -- re-index, and touching a SpotLight whose render state is mid-stream is a write-null
    -- crash. The caches ARE reset on a genuine reload (reset_hism_state / gameplay exit /
    -- canary drift), so glow stays correct across Continue while only touching on change.
    M._ward_canary = nil

    -- Step 1: build boi → BP_BookCase_C map. Wrappers (PillarCabinet, Cabinet_01) reference
    -- children via BookOrderIndex (== child's BookOrderIdx) — more reliable than
    -- ChildActorComponent:GetChildActor(), which returns nil for us.
    local boi_to_case = {}
    local cases = live or FindAllOf("BookCaseBase")
    if not cases or (function() local n = 0; pcall(function() n = #cases end); return n end)() == 0 then
        cases = FindAllOf("BP_BookCase_C")
    end
    local case_sig = nil
    if cases then
        local cn = 0
        pcall(function() cn = #cases end)
        case_sig = _case_list_sig(cases, cn)
        for i = 1, cn do
            local c = cases[i]
            if c and c:IsValid() then
                local boi
                pcall(function() boi = c.BookOrderIdx end)
                if boi and boi >= 0 then boi_to_case[boi] = c end
            end
        end
    end

    -- Step 2: walk CabinetLabels. LabelNumber → section. CountBookCase entries are direct
    -- BookCases (add as-is) or wrappers whose BookOrderIndex resolves children via boi_to_case.
    local labels = FindAllOf("BP_M01_CabinetLabel_01_C")
    if not labels then
        log("(no CabinetLabels found; cannot index)")
        M._cases_indexed = true
        return
    end
    local n = 0
    pcall(function() n = #labels end)
    if n == 0 then
        log("(0 CabinetLabels in level)")
        M._cases_indexed = true
        return
    end

    local seen = {}
    local labels_ok, labels_skipped = 0, 0
    local resolved, unresolved = 0, 0

    -- De-dup by GetFullName, not tostring(case): UE4SS returns different Lua wrappers for the
    -- same UObject across fetch paths, but GetFullName is the stable UE path.
    local function _case_key(case)
        local name
        pcall(function() name = case:GetFullName() end)
        return name or tostring(case)
    end

    local function add_case(sid, case)
        if not case or not case:IsValid() then return end
        local key = _case_key(case)
        if seen[key] then return end
        seen[key] = true
        table.insert(M._section_to_cases[sid], case)
        M._case_to_section[key] = sid
        resolved = resolved + 1
    end

    for i = 1, n do
        local lbl = labels[i]
        if lbl and lbl:IsValid() then
            local num
            pcall(function() num = lbl["Label Number"] end)
            local sid = _label_num_to_section(num)
            if sid then
                M._section_to_cases[sid] = M._section_to_cases[sid] or {}
                pcall(function()
                    local cb = lbl.CountBookCase
                    if cb then
                        local cn = 0
                        pcall(function() cn = #cb end)
                        for j = 1, cn do
                            local actor = cb[j]
                            if actor and actor:IsValid() then
                                local cls
                                pcall(function() cls = actor:GetClass():GetFName():ToString() end)
                                if cls == "BP_M01_PillarCabinet_01_01_C" then
                                    -- BookOrderIndex array → child BookCases
                                    pcall(function()
                                        local arr = actor.BookOrderIndex
                                        if arr then
                                            local an = 0
                                            pcall(function() an = #arr end)
                                            for k = 1, an do
                                                local b = tonumber(arr[k])
                                                if b and b >= 0 and boi_to_case[b] then
                                                    add_case(sid, boi_to_case[b])
                                                else
                                                    unresolved = unresolved + 1
                                                end
                                            end
                                        end
                                    end)
                                elseif cls == "BP_M01_Cabinet_01_C" then
                                    -- Single scalar BookOrderIndex
                                    pcall(function()
                                        local b = tonumber(actor.BookOrderIndex)
                                        if b and b >= 0 and boi_to_case[b] then
                                            add_case(sid, boi_to_case[b])
                                        else
                                            unresolved = unresolved + 1
                                        end
                                    end)
                                else
                                    -- Direct BookCase actor (BP_BookCase_C and subclasses)
                                    add_case(sid, actor)
                                end
                            end
                        end
                    end
                end)
                labels_ok = labels_ok + 1
            else
                labels_skipped = labels_skipped + 1
            end
        end
    end

    -- Stray-case sweep: any BookCase not added via a CabinetLabel walk is a level-design
    -- artifact not in any section. Kept permanently hidden + collision-off (else placement
    -- can drop an unreachable book = softlock). Same _case_key so indexed cases aren't reclassified.
    M._stray_cases = {}
    local all_cases = cases       -- the same actors step 1 listed, in this same call
    if all_cases then
        local an = 0
        pcall(function() an = #all_cases end)
        for i = 1, an do
            local c = all_cases[i]
            if c and c:IsValid() then
                local key = _case_key(c)
                if not seen[key] then
                    seen[key] = true
                    M._stray_cases[#M._stray_cases + 1] = c
                end
            end
        end
    end

    M._cases_indexed = true
    M._case_sig = case_sig
    if silent then return end

    local section_keys = {}
    for k in pairs(M._section_to_cases) do section_keys[#section_keys + 1] = k end
    table.sort(section_keys)
    log(("Indexed %d BookCases across %d sections (labels: %d ok, %d skipped, %d unresolved-boi), %d stray"):format(
        resolved, #section_keys, labels_ok, labels_skipped, unresolved, #M._stray_cases))
    log(("Sections with bookcases: %s"):format(table.concat(section_keys, ", ")))

    local missing = {}
    for sid, count in pairs(M._shelves_open) do
        if count > 0 and not M._section_to_cases[sid] then
            missing[#missing + 1] = sid
        end
    end
    if #missing > 0 then
        table.sort(missing)
        log(("WARNING: sections with shelf unlocks but no bookcases indexed: %s"):format(
            table.concat(missing, ", ")))
    end
end

--- Re-index and return true iff the index grew (new sections/cases). main.lua's refresh
--- loop uses this to catch lazily-streamed bookcases without re-applying when unchanged.
local REFRESH_FORCE_EVERY = 12   -- full-rebuild backstop (catches same-count case swaps) ~ every 12 maint passes
function M.refresh_index_if_changed()
    if not M._gameplay_active or not M._apply_safe then return false end

    -- Cheap streaming pre-check. A full _index_bookcases() rebuild (multiple FindAllOf + per-case
    -- GetClass/GetFName/GetFullName reflection) every 5s IS the maintenance-pass hitch. Streaming
    -- sublevels change the live BookCase COUNT, so skip the rebuild while the count is unchanged;
    -- rebuild only on a count delta (a case streamed in/out), every REFRESH_FORCE_EVERY passes as a
    -- same-count-swap backstop, or when not yet indexed (post-reload).
    local live = FindAllOf("BookCaseBase")
    local live_n = 0; if live then pcall(function() live_n = #live end) end
    if live_n == 0 then
        live = FindAllOf("BP_BookCase_C")
        if live then pcall(function() live_n = #live end) end
    end
    -- Streaming-settle tracking: the connect-time crash is the bookcase ward walking a case whose
    -- sublevel is still streaming (deep component-tree walk derefs a freed/half-built child -> native
    -- AV, worse as the connect item-sync grows). The live case count only holds steady once streaming
    -- has quiesced, so require a couple of stable passes before warding is allowed. Latches true after
    -- the first settle; only a world transition (set_apply_safe / reset_hism_state) re-arms it.
    M._ward_total_passes = (M._ward_total_passes or 0) + 1
    if live_n == (M._ward_prev_case_n or -1) then
        M._ward_stable_passes = (M._ward_stable_passes or 0) + 1
    else
        M._ward_stable_passes = 0
    end
    M._ward_prev_case_n = live_n
    -- Latch after a couple of stable passes, OR after a hard cap so constant streaming churn (a player
    -- walking through the library during the settle) can't wedge warding off forever. By the cap the
    -- connect item-sync burst is long over, so forcing it on is safe.
    if (M._ward_stable_passes or 0) >= 2 or (M._ward_total_passes or 0) >= 6 then
        M._ward_settled = true
    end

    M._refresh_pass = (M._refresh_pass or 0) + 1
    local forced = (M._refresh_pass % REFRESH_FORCE_EVERY == 0)
    if M._cases_indexed and live_n == M._last_case_scan_count then
        if not forced then return false end
        -- The backstop pass. The rebuild exists to catch a case swapped for another at the same
        -- count; when the live list is actor for actor the one the index was built from, the
        -- rebuild would produce the same index, so only its side effects are kept: every case
        -- is warded afresh on the next bookcase pass. The rebuild itself walks the object list
        -- three more times and re-reads every label, measured at 55 to 65 ms in one frame.
        if M._case_sig and live and _case_list_sig(live, live_n) == M._case_sig then
            M._case_ward_state = {}
            M._section_sorted_cache = nil
            M._ward_ground_truth_due = true
            M._ward_canary = nil
            return false
        end
    end
    M._last_case_scan_count = live_n

    local before_total = 0
    local before_sections = {}
    for sid, cases in pairs(M._section_to_cases) do
        before_total = before_total + #cases
        before_sections[sid] = #cases
    end

    -- Force re-index (silent). We blow away the old map; rebuild quietly,
    -- then log only if something changed.
    M._cases_indexed = false
    M._index_bookcases(true, live_n > 0 and live or nil)

    local after_total = 0
    local new_sections = {}
    local grew_sections = 0
    for sid, cases in pairs(M._section_to_cases) do
        after_total = after_total + #cases
        if before_sections[sid] == nil then
            new_sections[#new_sections + 1] = sid
        elseif #cases > before_sections[sid] then
            grew_sections = grew_sections + 1
        end
    end

    if after_total ~= before_total or #new_sections > 0 then
        if #new_sections > 0 then
            table.sort(new_sections)
            log(("Re-index found new sections: %s"):format(table.concat(new_sections, ", ")))
        end
        log(("Bookcase index changed: %d → %d total cases (%d sections grew)"):format(
            before_total, after_total, grew_sections))
        return true
    end
    return false
end

-- Class-name → vol-capacity tier for ordering cases within a section (smaller unlocks
-- first, matching the apworld's shelf_req). tier 1 = 4x5 (5-vol), tier 2 = rest (10-vol).
local CASE_VOL_TIER = {
    BP_BookCase_4x5_C  = 1,
    BP_BookCase_C      = 2,
    BP_BookCase_4x16_C = 2,
    BP_BookCase_6x16_C = 2,
}

local function _case_tier(case)
    local cls
    pcall(function() cls = case:GetClass():GetFName():ToString() end)
    return CASE_VOL_TIER[cls] or 2
end

-- Flat list of AssetIdx a BookCase accepts.
--   Uniform (CDI[1] in the case's section): CDI[1..RowStatus length].
--   Mixed (4x16, 6x16): CDI is a decorator set; use BookArrayInfo.CorrectIdx groups, deduped.
local function _case_accepted_assets(case, sid)
    local out = {}
    if not case or not case:IsValid() then return out end

    local rs_len = 0
    pcall(function() rs_len = #case.RowStatus end)

    local cdi_first = nil
    pcall(function() cdi_first = tonumber(case.CorrectBookDataIndex[1]) end)
    local uniform = cdi_first and M._asset_to_section[cdi_first] == sid

    if uniform then
        pcall(function()
            local cdi = case.CorrectBookDataIndex
            for i = 1, rs_len do
                local v = tonumber(cdi[i])
                if v and v >= 0 then out[#out + 1] = v end
            end
        end)
    else
        pcall(function()
            local bai = case.BookArrayInfo
            local n = 0; pcall(function() n = #bai end)
            local seen = {}
            for k = 1, n do
                local entry = bai[k]
                if entry then
                    pcall(function()
                        local ci = entry.CorrectIdx
                        local cn = 0; pcall(function() cn = #ci end)
                        for j = 1, cn do
                            local v = tonumber(ci[j])
                            if v and v >= 0 and not seen[v] then
                                seen[v] = true
                                out[#out + 1] = v
                            end
                        end
                    end)
                end
            end
        end)
    end
    return out
end

-- Fence-cover variants (chain-link in front of each warded case), sized per case:
--   standard — BP_WardCover: 10-vol case / uniform section
--   cabinet  — BP_WardCover_Cabinet: tall alcove sections (wider collision so books
--              can't be thrown through the sides)
--   small    — BP_WardCover_Small: 5-vol case of a mixed section
--   smallest — BP_WardCover_Smallest: 2O outer cases (narrower than small)
-- FENCE_PER_CASE maps section → { [case_idx] = variant }; unlisted cases default to standard
-- unless the section is in FENCE_CABINET_SECTIONS. case_idx is CountBookCase order, which may
-- not match physical left-to-right layout — verify visually after changes.
local FENCE_CABINET_SECTIONS = {
    ["1C"] = true, ["1D"] = true, ["1G"] = true, ["1H"] = true,
    ["2C"] = true, ["2D"] = true, ["2G"] = true,
    ["2H"] = true, ["2K"] = true, ["2L"] = true,
}
local FENCE_PER_CASE = {
    ["1M"] = { [1] = "small",    [2] = "small" },               -- 5 cases: 1-2 small, 3-5 standard
    ["1N"] = { [1] = "small",    [2] = "small" },               -- 5 cases: 1-2 small, 3-5 standard
    ["2M"] = { [1] = "small" },                                 -- 2 cases: 1 small, 2 standard
    ["2N"] = { [1] = "small" },                                 -- 2 cases: 1 small, 2 standard
    ["2O"] = { [1] = "smallest", [2] = "smallest" },            -- 3 cases: 1-2 smallest (outer L+R), 3 standard (middle)
    ["2P"] = { [1] = "small" },                                 -- 2 cases: 1 small, 2 standard
    ["2Q"] = { [1] = "small" },                                 -- 2 cases: 1 small, 2 standard
}
local FENCE_BP_FUNC = {
    standard = "SpawnWardCover",
    cabinet  = "SpawnWardCover_Cabinet",
    small    = "SpawnWardCover_Small",
    smallest = "SpawnWardCover_Smallest",
}

local function _fence_variant_for_case(section_id, case_idx)
    if FENCE_CABINET_SECTIONS[section_id] then return "cabinet" end
    local per_case = FENCE_PER_CASE[section_id]
    if per_case and per_case[case_idx] then return per_case[case_idx] end
    return "standard"
end

-- Section-sign (CabinetLabel) glow. Each sign's SpotLight is driven as an unlock-progress
-- cue: RED = none of the section's cases unlocked, YELLOW = some, OFF = all (game's own
-- completion glow takes over). label→section map comes from the indexer. SAFE: gameplay-only
-- (never the streaming window that AV'd), apply-on-change, and we never persistently hold the
-- SpotLight (a render-tied ref held across teardown hung the game) — look it up on the rare
-- state-change and keep only primitives.

-- Bright value by ELightUnits (0 Unitless, 1 Candelas, 2 Lumens, 3 EV). Signs use Candelas.
local GLOW_INTENSITY = { [0] = 0.5, [1] = 0.5, [2] = 180.0, [3] = 1.0 }

-- Glow locked signs now (gameplay + apply-safe) instead of waiting for the 5s loop. Forces a
-- fresh map first (drops stale label refs from the prior world) so it's safe right after Continue.
function M._maybe_glow_now()
    if not (M._gameplay_active and M._apply_safe) then return end
    -- Request a glow remap on the GAME thread (the L2 pump impl honors it). Do NOT clear the glow
    -- tables or run _apply_label_glow here -- this runs on the MOD thread and would rebuild/iterate
    -- M._section_to_label concurrently with the game-thread _apply_label_glow (the L2 impl) -> the
    -- rc3 cross-thread Lua-heap race. The remap lands on the next L2 pass (<=5s; cosmetic).
    M._glow_remap_pending = true
end

function M._apply_label_glow(cases_snap)
    -- Map sections → CabinetLabel via `Label Number`, once per session in gameplay. Done here
    -- (not at index/load) so nothing touches these actors during the fragile streaming window.
    if not M._section_to_label then
        M._section_to_label = {}
        local labels = FindAllOf("BP_M01_CabinetLabel_01_C")
        local nl = 0; if labels then pcall(function() nl = #labels end) end
        if nl > 64 then nl = 64 end   -- corrupt-count cap (a mid-stream/teardown FindAllOf Num -> OOB read -> AV)
        for i = 1, nl do
            local lb = labels[i]
            if lb and lb:IsValid() then
                local num; pcall(function() num = lb["Label Number"] end)
                local sid = _label_num_to_section(num)
                if sid then M._section_to_label[sid] = lb end
            end
        end
        local c = 0; for _ in pairs(M._section_to_label) do c = c + 1 end
        log(("[label-glow] mapped %d sections to signs (gameplay)"):format(c))
    end
    M._section_glow_state = M._section_glow_state or {}
    M._section_glow_orig = M._section_glow_orig or {}
    for sid, lbl in pairs(M._section_to_label) do
        -- RED = none unlocked, YELLOW = some, OFF (game owns the light) = all, by
        -- shelves-open vs the section's total case count.
        local open = M._shelves_open[sid] or 0
        local total = (cases_snap and cases_snap[sid] and #cases_snap[sid]) or 0
        if total == 0 and M._section_bookcase_count then
            total = M._section_bookcase_count[sid] or 0
        end
        local state
        if total <= 0 then            state = "off"      -- unknown total -> leave it to the game
        elseif open <= 0 then         state = "red"
        elseif open >= total then     state = "off"
        else                          state = "yellow" end
        if M._section_glow_state[sid] ~= state then
            if lbl and lbl:IsValid() then
                -- Look the SpotLight up on-demand; never store the component.
                local spot
                local comps; pcall(function() comps = lbl.BlueprintCreatedComponents end)
                local cn = 0; if comps then pcall(function() cn = #comps end) end
                if cn > 32 then cn = 32 end   -- corrupt-count cap (mid-stream BlueprintCreatedComponents Num -> OOB -> AV)
                for j = 1, cn do
                    local c = comps[j]
                    if c and c:IsValid() then
                        local cls = ""; pcall(function() cls = c:GetClass():GetFName():ToString() end)
                        if cls == "SpotLightComponent" then spot = c; break end
                    end
                end
                if spot and spot:IsValid() then
                    if not M._section_glow_orig[sid] then
                        local oi, ov, ou
                        pcall(function() oi = spot.Intensity end)
                        pcall(function() ov = spot:IsVisible() end)
                        pcall(function() ou = spot.IntensityUnits end)
                        M._section_glow_orig[sid] = { int = oi, vis = ov, units = ou }
                    end
                    local o = M._section_glow_orig[sid] or {}
                    if state == "red" or state == "yellow" then
                        local col = (state == "red")
                            and { R = 1.0, G = 0.0, B = 0.0, A = 1.0 }   -- none unlocked
                            or  { R = 1.0, G = 1.0, B = 0.0, A = 1.0 }   -- some but not all
                        pcall(function() spot:SetLightColor(col, true) end)
                        local inten = GLOW_INTENSITY[o.units or 0] or 15.0
                        pcall(function() spot:SetIntensity(inten) end)
                        pcall(function() spot:SetVisibility(true, false) end)
                    else
                        -- All unlocked: restore original light state; the game owns the
                        -- real completion glow from here.
                        pcall(function() spot:SetIntensity(o.int or 0.0) end)
                        pcall(function() spot:SetVisibility(o.vis == true, false) end)
                        pcall(function() spot:SetLightColor({ R = 1.0, G = 1.0, B = 1.0, A = 1.0 }, true) end)
                    end
                end
            end
            M._section_glow_state[sid] = state
        end
    end
end

-- Layer-2 ward marshaled onto the GAME THREAD (gated CASE_WARD_GAMETHREAD) for both callers,
-- so its collision/visibility writes + reads can't race the engine's collision/render workers.
function M._apply_bookcases_to_world()
    if not M._cases_indexed then return end
    -- Snapshot the section->cases map + shelf counts on the MOD thread so the game-thread impl
    -- iterates an immutable copy, never the live M._section_to_cases that _index_bookcases rebuilds
    -- in place (the rc3 cross-thread Lua-heap race). Shallow copy: new outer + inner lists, same
    -- case UObjects (read on the game thread).
    local cases_snap = {}
    for sid, list in pairs(M._section_to_cases) do
        local ln = 0; pcall(function() ln = #list end)
        local copy = {}
        for i = 1, ln do copy[i] = list[i] end
        cases_snap[sid] = copy
    end
    local shelves_snap = {}
    for sid, c in pairs(M._shelves_open) do shelves_snap[sid] = c end
    -- Stray cases (no section) are warded by an index loop in the impl; snapshot them too so the
    -- game thread never reads M._stray_cases while _index_bookcases rebuilds it on the mod thread.
    local stray_snap = {}
    do local sn = 0; pcall(function() sn = #M._stray_cases end)
       for i = 1, sn do stray_snap[i] = M._stray_cases[i] end end
    _on_game_thread(function() M._apply_bookcases_impl(cases_snap, shelves_snap, stray_snap) end, "CASE_WARD_GAMETHREAD")
end

function M._apply_bookcases_impl(cases_snap, shelves_snap, stray_snap)
    if not M._cases_indexed then return end
    -- Streaming-settle gate REMOVED: the whole L2 path is now mid-stream-safe like book warding -- every
    -- component-array read is corrupt-count-capped, every mesh/component IsValid-guarded at point of use,
    -- and the render-proxy-recreate MarkRenderStateDirty calls are gone. So the ward + glow run as soon
    -- as gameplay is active (no ~15s wait) and just skip any not-yet-ready actor/mesh they encounter.
    -- Iterate the MOD-thread snapshots, not live M._section_to_cases / M._shelves_open / M._stray_cases
    -- (the mod thread rewrites them). Fallback to live for a direct/legacy call.
    cases_snap = cases_snap or M._section_to_cases
    shelves_snap = shelves_snap or M._shelves_open
    stray_snap = stray_snap or M._stray_cases
    -- Section sign glow (gameplay-only, apply-on-change). ALL glow-table mutation happens HERE on
    -- the game thread; _maybe_glow_now (mod thread) only sets _glow_remap_pending so a Continue
    -- re-maps the labels without touching the glow tables off-thread.
    if M._gameplay_active and M._apply_safe then
        if M._glow_remap_pending then
            M._glow_remap_pending = false
            M._section_to_label = nil
            M._section_glow_state = {}
            M._section_glow_orig = {}
        end
        pcall(function() M._apply_label_glow(cases_snap) end)
    end
    -- Drift canary: the game silently resets case collision on some transitions (Menu→Continue)
    -- with NO mod event, so apply-on-change would skip the now-unwarded cases forever. If our
    -- sample warded mesh's Camera response is no longer Ignore, drop the trackers to re-apply all.
    if M._ward_canary then
        if M._ward_canary:IsValid() then
            local resp
            pcall(function() resp = M._ward_canary:GetCollisionResponseToChannel(4) end)
            if resp ~= nil and resp ~= 0 then
                log("[ward-canary] warding drift detected — re-warding + re-glowing")
                M._case_ward_state = {}
                M._ward_ground_truth_due = true   -- drift: re-read every case's real collision this pass
                M._section_to_label = nil
                M._section_glow_state = {}
                M._section_glow_orig = {}
                M._ward_canary = nil
            end
        else
            M._ward_canary = nil   -- stale (world reloaded); other paths re-ward
        end
    end

    -- Periodic ward reconciliation. Apply-on-change is cheap but can strand a case recorded
    -- as done in _case_ward_state while its real collision is wrong (an unlock restore that
    -- silently didn't take, or a reset the canary's single mesh missed). Every RECONCILE_EVERY
    -- passes, drop the ward cache to force a clean full re-assert from _shelves_open. Gated on
    -- gameplay+apply_safe so it never races teardown; cheap (~1-8 calls/mesh). Captures kept.
    local RECONCILE_EVERY = 30
    if M._gameplay_active and M._apply_safe then
        M._reconcile_tick = (M._reconcile_tick or 0) + 1
        if M._reconcile_tick >= RECONCILE_EVERY then
            M._reconcile_tick = 0
            if M._case_ward_state and next(M._case_ward_state) ~= nil then
                log("[ward-reconcile] periodic re-assert of all bookcase ward state")
                M._case_ward_state = {}
                M._ward_ground_truth_due = true   -- reconcile: force a full ground-truth re-read this pass
            end
        end
    end

    -- Skip the whole ~71-case re-assert loop when nothing affecting case warding changed: the shelf-open
    -- counts (which drive visible_count) are identical to last pass AND no drift/reconcile/reindex was
    -- flagged (_ward_ground_truth_due). Steady state then costs a canary read + a tiny signature compare
    -- instead of 71 case:IsValid()+lookups every 5s (the 18ms maintenance hitch). Drift is still caught:
    -- the canary sets the flag, which forces the full re-assert next pass -- same detection as today.
    local _sids = {}
    for sid in pairs(shelves_snap) do _sids[#_sids + 1] = sid end
    table.sort(_sids)
    local shelf_sig = ""
    for _, sid in ipairs(_sids) do shelf_sig = shelf_sig .. tostring(sid) .. "=" .. tostring(shelves_snap[sid]) .. ";" end
    if not (M._ward_ground_truth_due or shelf_sig ~= M._last_shelf_sig) then
        M._last_shelf_sig = shelf_sig
        return
    end
    M._last_shelf_sig = shelf_sig

    local shown, hidden, dead = 0, 0, 0
    for section_id, cases in pairs(cases_snap) do
        local shelves_open = shelves_snap[section_id] or 0
        local visible_count = math.min(shelves_open, #cases)

        -- Stable order: smaller-vol cases first, BookOrderIdx breaks ties. The order + all sort keys
        -- (_case_tier = GetClass():GetFName():ToString(), BookOrderIdx, GetFullName) are INVARIANT
        -- between re-indexes, so build + cache the sorted list ONCE per section instead of redoing ~4
        -- reflection round-trips per case every 5s pass (the maintenance hitch). Invalidated in
        -- _index_bookcases (the sole rebuild of M._section_to_cases) + reset_hism_state.
        M._section_sorted_cache = M._section_sorted_cache or {}
        local sorted = M._section_sorted_cache[section_id]
        if not sorted or #sorted ~= #cases then
            sorted = {}
            for i, c in ipairs(cases) do
                local bi = -2; pcall(function() bi = c.BookOrderIdx end)
                local key; pcall(function() key = c:GetFullName() end)
                sorted[i] = { case = c, tier = _case_tier(c), boi = bi or -2, key = key }
            end
            table.sort(sorted, function(a, b)
                if a.tier ~= b.tier then return a.tier < b.tier end
                return a.boi < b.boi
            end)
            M._section_sorted_cache[section_id] = sorted
        end

        for i, e in ipairs(sorted) do
            local case = e.case
            local visible = i <= visible_count
            if case and case:IsValid() then
                local case_key = e.key   -- cached at sort-build time (GetFullName is invariant per case)

                -- Apply-on-change gate: only mutate on a visible-state change. Warding sticks
                -- (the BP doesn't fight our collision), so steady-state passes are no-ops —
                -- perf, and it closes the window where a poll races world teardown on quit.
                M._case_ward_state = M._case_ward_state or {}
                -- Decide by reading the case's ACTUAL collision, not the cache: the placement
                -- mesh's Camera channel (4) reads Ignore(0)=warded, Block(2)=unwarded. A
                -- correctly-warded case is then a no-op (no render-state churn = the crash),
                -- while game-side drift is still caught within one pass. Falls back to the
                -- cache on a case's first pass or when the read is unavailable.
                local desired_warded = not visible
                local changed
                -- Steady state (no drift) trusts the ward cache and SKIPS the per-case collision read
                -- (GetCollisionResponseToChannel x71/pass was the L2 maintenance hitch). The single-
                -- sample canary + RECONCILE_EVERY set _ward_ground_truth_due to force a real re-read on
                -- drift, which then corrects every case via the cache-miss path -- so drift is still caught.
                if _diag_on("WARD_GROUND_TRUTH") and M._ward_ground_truth_due then
                    local actual_warded = nil
                    local pm = case_key and M._case_placement_mesh and M._case_placement_mesh[case_key]
                    if pm then
                        local pm_valid = false
                        pcall(function() pm_valid = pm:IsValid() end)
                        if pm_valid then
                            local ch4
                            pcall(function() ch4 = pm:GetCollisionResponseToChannel(4) end)
                            if ch4 ~= nil then actual_warded = (tonumber(ch4) == 0) end
                        end
                    end
                    if actual_warded == nil then
                        changed = (not case_key) or (M._case_ward_state[case_key] ~= visible)
                    else
                        changed = (actual_warded ~= desired_warded)
                    end
                else
                    changed = (not case_key) or (M._case_ward_state[case_key] ~= visible)
                end

                if changed and _diag_on("CASE_WARDING") then
                    trace.begin(visible and "ward-show" or "ward-hide", case)
                    local ok = pcall(function()
                        -- Collision warding via _ward_collision. The case actor itself stays
                        -- shown; warding is collision-only so the mesh remains a visible stack.
                        case:SetActorHiddenInGame(false)
                        _ward_collision(case, case_key, not visible)
                        -- Tree-walk children: BP_BookCase children don't always inherit the actor flag.
                        local root = case:K2_GetRootComponent()
                        if root and root:IsValid() then
                            _walk_set_visibility(root, true, case)
                        end
                        local comps
                        pcall(function() comps = case.BlueprintCreatedComponents end)
                        if comps then
                            local cn = 0; pcall(function() cn = #comps end)
                            if cn > 32 then cn = 32 end   -- corrupt-count cap (mid-stream BlueprintCreatedComponents -> OOB -> AV)
                            for j = 1, cn do
                                local c = comps[j]
                                if c and c:IsValid() then
                                    _set_comp_vis(c, true)
                                    -- MarkRenderStateDirty dropped (render-proxy recreate AVs on a not-ready comp)
                                end
                            end
                        end
                    end)
                    trace.finish(visible and "ward-show" or "ward-hide", case)
                    if ok then
                        if case_key then M._case_ward_state[case_key] = visible end
                        if visible then shown = shown + 1 else hidden = hidden + 1 end
                    else
                        dead = dead + 1
                    end
                end

                -- Cover-actor overlay (chain-link fence) per (section, case_idx) variant, all
                -- pcall-wrapped so an older pak falls back to standard SpawnWardCover.
                -- GATED OFF (M._covers_enabled nil/false): runtime cover actors are a
                -- connect/quit crash source, so warding is collision-only for now.
                if case_key and M._covers_enabled then
                    local mod_actor = FindFirstOf("ModActor_C")
                    if mod_actor and mod_actor:IsValid() then
                        if visible then
                            -- Visible: despawn cover if any.
                            local existing_cover = M._case_covers[case_key]
                            if existing_cover and existing_cover:IsValid() then
                                pcall(function()
                                    mod_actor:DespawnWardCover(existing_cover)
                                end)
                            end
                            M._case_covers[case_key] = nil
                        else
                            -- Warded: spawn cover if not present.
                            local existing_cover = M._case_covers[case_key]
                            if not existing_cover or not existing_cover:IsValid() then
                                local variant = _fence_variant_for_case(section_id, i)
                                local fn_name = FENCE_BP_FUNC[variant] or "SpawnWardCover"
                                -- One-shot per (section, case_idx): confirm the variant assignment.
                                M._diag_fence_dispatch_logged = M._diag_fence_dispatch_logged or {}
                                local diag_key = section_id .. "|" .. tostring(i)
                                if not M._diag_fence_dispatch_logged[diag_key] then
                                    M._diag_fence_dispatch_logged[diag_key] = true
                                    log(("[fence-dispatch] section=%s case_idx=%d variant=%s (%s)"):format(
                                        section_id, i, variant, fn_name))
                                end
                                local spawned
                                local out_table = {}
                                local pcall_ok, pcall_err = pcall(function()
                                    -- UE4SS BP out-params: pass an empty table UE4SS populates
                                    -- under the BP param name (nil fails "no table on the stack").
                                    local fn = mod_actor[fn_name]
                                    if fn ~= nil then
                                        fn(mod_actor, case, out_table)
                                    else
                                        -- Variant absent in this pak; fall back to standard.
                                        mod_actor:SpawnWardCover(case, out_table)
                                    end
                                end)
                                spawned = out_table.spawned_cover
                                    or out_table.SpawnedCover
                                    or out_table[1]
                                    or out_table.ReturnValue
                                -- One-shot: dump out_table keys to see what UE4SS populated.
                                if not M._diag_spawnwardcover_table_dumped then
                                    M._diag_spawnwardcover_table_dumped = true
                                    local keys = {}
                                    for k, v in pairs(out_table) do
                                        keys[#keys + 1] = tostring(k) .. "=" .. tostring(v)
                                    end
                                    log(("[ward-diag] SpawnWardCover out_table keys: {%s}"):format(
                                        table.concat(keys, ", ")))
                                end
                                -- One-shot geometry diagnostic via tostring() (the UE4SS
                                -- wrapper's; raw .X/.Y/.Z field access fails silently here).
                                if spawned and spawned:IsValid()
                                        and not M._diag_geometry_dumped then
                                    M._diag_geometry_dumped = true
                                    local ok_a, val_a = pcall(function()
                                        return tostring(case:K2_GetActorLocation())
                                    end)
                                    local ok_b, val_b = pcall(function()
                                        return tostring(spawned:K2_GetActorLocation())
                                    end)
                                    log(("[ward-diag] case_loc=%s cover_loc=%s (ok=%s/%s)"):format(
                                        tostring(val_a), tostring(val_b),
                                        tostring(ok_a), tostring(ok_b)))
                                end
                                if pcall_ok and spawned and spawned:IsValid() then
                                    M._case_covers[case_key] = spawned
                                    if not M._diag_spawnwardcover_ok then
                                        M._diag_spawnwardcover_ok = true
                                        local sname
                                        pcall(function() sname = spawned:GetFullName() end)
                                        log(("[ward-diag] SpawnWardCover SUCCEEDED for first time: section=%s case_idx=%d -> %s"):format(
                                            section_id, i, tostring(sname)))
                                    end
                                    -- BlockerBox saved values come through as Overlap(1) at
                                    -- runtime despite the editor showing Block, so force every
                                    -- channel to Block(2) on it directly. Idempotent.
                                    pcall(function()
                                        local force_comps = spawned.BlueprintCreatedComponents
                                        local fn = 0; pcall(function() fn = #force_comps end)
                                        if fn > 32 then fn = 32 end   -- corrupt-count cap
                                        for fj = 1, fn do
                                            local c = force_comps[fj]
                                            if c and c:IsValid() then
                                                local cname
                                                pcall(function() cname = c:GetFName():ToString() end)
                                                if cname == "BlockerBox" then
                                                    pcall(function() c:SetCollisionResponseToAllChannels(2) end)
                                                    if not M._diag_blocker_forced then
                                                        M._diag_blocker_forced = true
                                                        log("[ward-diag] BlockerBox responses force-set to Block on first spawned cover")
                                                    end
                                                end
                                            end
                                        end
                                    end)
                                else
                                    if not M._diag_spawnwardcover_err then
                                        M._diag_spawnwardcover_err = true
                                        local kind
                                        if not pcall_ok then
                                            kind = "pcall ERROR: " .. tostring(pcall_err)
                                        elseif spawned == nil then
                                            kind = "returned nil (function may not exist on ModActor)"
                                        elseif not spawned:IsValid() then
                                            kind = "returned invalid actor"
                                        else
                                            kind = "unknown failure"
                                        end
                                        log(("[ward-diag] SpawnWardCover FAILED on first attempt: section=%s case_idx=%d — %s"):format(
                                            section_id, i, kind))
                                    end
                                end
                            end
                        end
                    end
                end
            else
                dead = dead + 1
            end
        end
    end

    -- Stray cases (not tied to any section): keep permanently hidden + collision-off so
    -- placement can't drop books on them.
    local stray_disabled, stray_dead = 0, 0
    for i = 1, (_diag_on("CASE_WARDING") and #stray_snap or 0) do
        local case = stray_snap[i]
        if case and case:IsValid() then
            local ok = pcall(function()
                case:SetActorHiddenInGame(true)
                case:SetActorEnableCollision(false)
                local root = case:K2_GetRootComponent()
                if root and root:IsValid() then
                    _walk_set_visibility(root, false, case)
                end
                local comps
                pcall(function() comps = case.BlueprintCreatedComponents end)
                if comps then
                    local cn = 0; pcall(function() cn = #comps end)
                    if cn > 32 then cn = 32 end   -- corrupt-count cap (mid-stream BlueprintCreatedComponents -> OOB -> AV)
                    for j = 1, cn do
                        local c = comps[j]
                        if c and c:IsValid() then
                            _set_comp_vis(c, false)
                            -- MarkRenderStateDirty dropped (render-proxy recreate AVs on a not-ready comp)
                        end
                    end
                end
            end)
            if ok then stray_disabled = stray_disabled + 1
            else stray_dead = stray_dead + 1 end
        else
            stray_dead = stray_dead + 1
        end
    end

    M._ward_ground_truth_due = false   -- consumed for this full pass; canary/reconcile re-arm it on drift

    -- Only log on change vs the last apply (the 5s re-apply spammed identical lines).
    local _diag_total = 0
    for _, _cs in pairs(cases_snap) do _diag_total = _diag_total + #_cs end
    local key = string.format("%d/%d/%d/%d/%d", _diag_total, shown, hidden, dead, stray_disabled)
    if M._last_apply_log_key ~= key then
        log(("Bookcases: cases=%d shown=%d hidden=%d dead=%d stray=%d (gp=%s as=%s)"):format(
            _diag_total, shown, hidden, dead, stray_disabled,
            tostring(M._gameplay_active), tostring(M._apply_safe)))
        M._last_apply_log_key = key
    end

end

--- Per-section log of which series each VISIBLE case accepts vs which are UNLOCKED (* marker).
--- Useful when the player can't find a book that fits an open shelf.
function M.log_visible_case_series()
    if not M._cases_indexed then return end

    local active_sids = {}
    for sid, n in pairs(M._shelves_open) do
        if (n or 0) > 0 then active_sids[#active_sids + 1] = sid end
    end
    if #active_sids == 0 then
        log("(no sections with shelf unlocks; no visible cases to summarize)")
        return
    end
    table.sort(active_sids)

    log("--- Visible case → accepted series (* = unlocked, . = locked) ---")
    for _, section_id in ipairs(active_sids) do
        local cases = M._section_to_cases[section_id] or {}
        local shelves_open = M._shelves_open[section_id] or 0
        local visible_count = math.min(shelves_open, #cases)
        if visible_count == 0 then
            log(("Section %s: %d unlocks, but no indexed cases"):format(
                section_id, shelves_open))
        else
            local sorted = {}
            for i, c in ipairs(cases) do sorted[i] = c end
            table.sort(sorted, function(a, b)
                local at, bt = _case_tier(a), _case_tier(b)
                if at ~= bt then return at < bt end
                local ai, bi = -2, -2
                pcall(function() ai = a.BookOrderIdx end)
                pcall(function() bi = b.BookOrderIdx end)
                return (ai or -2) < (bi or -2)
            end)

            log(("Section %s: %d/%d cases visible"):format(
                section_id, visible_count, #cases))
            for i = 1, visible_count do
                local case = sorted[i]
                local cls = "?"
                pcall(function() cls = case:GetClass():GetFName():ToString() end)
                local accepted = _case_accepted_assets(case, section_id)
                local unlocked_count = 0
                for _, aidx in ipairs(accepted) do
                    local name = M._asset_to_series[aidx]
                    if name and M._series_unlocked[name] then
                        unlocked_count = unlocked_count + 1
                    end
                end
                log(("  case[%d] %s — %d accepted, %d unlocked:"):format(
                    i, cls, #accepted, unlocked_count))
                for _, aidx in ipairs(accepted) do
                    local name = M._asset_to_series[aidx] or "?"
                    local vols = M._asset_to_volumes[aidx] or 0
                    local marker = M._series_unlocked[name] and "*" or "."
                    log(("    %s [aidx=%d, %2d vol] %s"):format(
                        marker, aidx, vols, name))
                end
            end
        end
    end
end

-- ============================================================================
-- Row completion detection (FinishRow → AP location check)
-- ============================================================================

-- Fire the AP row-completion location for each genuinely-completed shelf. AUTHORITATIVE
-- signal: per-case RowStatus (TArray<bool>, ONE ENTRY PER SHELF); rs[i]==true ONLY when
-- shelf i's series is fully placed IN ORDER (the game validates order + section first).
-- Read the bool VALUES, never #RowStatus (that's the shelf count, not a completion count).
--   • Uniform case  -> completed shelf i maps to series CorrectBookDataIndex[i].
--   • Mixed cabinet -> "fully present in home section", capped by # completed shelves.
--- BookSanity: scan every book actor's "Is Abs Correct" bool (the game's own correct-placement
--- verdict, the gold-highlight) and fire the per-book location check for newly-correct books.
--- De-duped via M._books_correct_seen. Runs on the game thread, so it may read actors directly.
--- Returns the count of new checks sent.
local DCB_CHUNK = 250        -- books per rolling pass. Halved from 500: this sweep is only the
                             -- backstop now (inserts drive the fast sweep), and 250 reflected
                             -- "Is Abs Correct" reads fit a frame without a visible spike.
local DCB_FAST_CHUNK = 1536  -- insert-triggered sweep: whole library in ~4 passes of the 500ms loop

--- Ask the next scan to cover every book instead of one chunk. Called when the
--- game reports a book was shelved, so the check fires promptly rather than
--- whenever the rolling cursor happens to reach it.
function M.request_full_book_scan()
    M._dcb_full_scan = true
end
function M.detect_correct_books()
    if not M._per_book_checks then return 0 end
    local blm = M._book_location_map or {}
    if not next(blm) then return 0 end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end

    -- CHUNKED scan: FindAllOf over ~3000 book actors plus a string-keyed book["Is Abs Correct"] read
    -- on each stalls the frame at the 3s cadence. BookSanity loads every book up front (no mid-play
    -- streaming), so snapshot the list once and walk a slice per pass; actors freed under the
    -- snapshot are caught by the IsValid() below. The re-snap at the wrap is the only thing that
    -- refreshes the list after a world reload.
    -- A shelved book used to trigger a FULL scan in one frame -- the exact stall the chunking
    -- exists to avoid, paid on every insert, which in BookSanity is the player's core loop. It now
    -- arms a FAST sweep instead: fresh snapshot, larger chunks, driven by the 500ms loop until it
    -- wraps. Worst-case check latency is ~2s after shelving; no single frame carries the library.
    if M._dcb_full_scan then
        M._dcb_full_scan = false
        M._dcb_fast = true
        -- Two laps, not one. BookInserted fires when the book goes in, but the game sets its own
        -- "Is Abs Correct" a beat later, so a single ~1s lap can finish while the flag is still
        -- false and the book then waits on the rolling backstop -- minutes away at 250 books per
        -- rotation tick. Reported as a shelved book whose check only arrived after re-shelving it.
        M._dcb_fast_laps = 2
        M._dcb_books, M._dcb_cursor = nil, 0   -- fresh snapshot, from the top
    end

    -- Drop the snapshot when the world reloaded, the same guard reconcile_book_actors applies to
    -- its own. This sweep spans passes, so a world change mid-sweep leaves the array holding the
    -- OLD world's book actors; the next pass then walks destroyed objects, and reading a freed
    -- actor is a native access violation no pcall can catch. Every other cross-pass snapshot in
    -- the mod is epoch-guarded -- this one was missed, and it only became reachable once the sweep
    -- started running on the 500ms loop instead of finishing inside a single call.
    if M._dcb_books and (M._world_epoch or 0) ~= (M._dcb_epoch or 0) then
        M._dcb_books, M._dcb_cursor, M._dcb_n = nil, 0, 0
    end

    local books = M._dcb_books
    local cursor = M._dcb_cursor or 0
    if not books or cursor >= (M._dcb_n or 0) then
        books = FindAllOf("BP_GrabbingBook_C")
        if not books then M._dcb_books = nil; return 0 end
        local cnt = 0; pcall(function() cnt = #books end)
        M._dcb_books = books
        M._dcb_n = cnt
        M._dcb_epoch = M._world_epoch or 0
        cursor = 0
    end
    local n = M._dcb_n or 0
    if n == 0 then M._dcb_books = nil; return 0 end

    local seen = M._books_correct_seen
    local sent = 0
    local stop = math.min(cursor + (M._dcb_fast and DCB_FAST_CHUNK or DCB_CHUNK), n)
    for i = cursor + 1, stop do
        local book = books[i]
        if book and book:IsValid() then
            -- nil for uninitialized orphans; 0 is a valid AssetIdx (1A's first).
            local asset_idx = _book_valid_asset_idx(book)
            if asset_idx ~= nil then
                local is_correct = false
                local chapter = nil
                pcall(function()
                    is_correct = (book["Is Abs Correct"] == true)
                    if is_correct then
                        local info = book.ItemInfo
                        if info and info:IsValid() then chapter = tonumber(info.Chapter) end
                    end
                end)
                local series_name = M._asset_to_series[asset_idx]
                if is_correct and chapter ~= nil and series_name then
                    local bid = series_name .. "|" .. chapter
                    if not seen[bid] then
                        local loc_id = tonumber(blm[bid])
                        if not loc_id then
                            -- No mapped location (the other floor under a floor goal): mark
                            -- seen so it isn't rescanned every sweep.
                            seen[bid] = true
                        elseif APClient:send_check(loc_id) then
                            -- Marked only on an accepted send. send_check refuses while identity
                            -- is unverified, and marking first burned the check for the session.
                            seen[bid] = true
                            sent = sent + 1
                            log(("[book-correct] %s ch%d -> loc %d"):format(
                                series_name, chapter, loc_id))
                        end
                    end
                end
            end
        end
    end
    M._dcb_cursor = stop
    if M._dcb_fast and stop >= n then                             -- fast sweep wrapped
        M._dcb_fast_laps = (M._dcb_fast_laps or 1) - 1
        if M._dcb_fast_laps > 0 then
            M._dcb_cursor = 0                                    -- go round again, same snapshot
        else
            M._dcb_fast = false                                  -- back to the rolling backstop
        end
    end
    -- Thresholds ride the same sweep that counts the books: shelving is what moves the count, and
    -- waiting for the row hub would leave them unfired until a whole row happened to close.
    pcall(function() M.fire_book_completion_checks() end)
    return sent
end

-- ---------------------------------------------------------------------------
-- Misordered rows: every volume on the shelf, not every volume in its slot
-- ---------------------------------------------------------------------------
-- The game flashes a book red the moment it is placed wrong, once, and only while it is looked
-- at. A row filled out of order shows nothing afterwards; it simply never counts, and a tester
-- spent a while looking for a book that was on the shelf all along. This walks the bookcases in
-- chunks on the game thread, reads each row that does not count, and names on the HUD any
-- series whose every volume is on the row with some out of order: once when first seen, then
-- once a minute until it is right. The per-book "Is Abs Correct" flag is not used: the game does
-- not restore it on load, so it reads false for everything placed in an earlier session.
local MIS_CASES = 12    -- bookcases per 500ms pass: the library's ~70 cases in about 3s
function M.pulse_misordered_rows()
    if not (M._gameplay_active and M._apply_safe) or M._flush_in_progress then return end
    if not M._cases_indexed then return end
    if M._mis_cases and (M._world_epoch or 0) ~= (M._mis_epoch or 0) then M._mis_cases = nil end
    local cases, cursor = M._mis_cases, M._mis_cursor or 0
    if not cases or cursor >= #cases then
        cases = {}
        for sid, list in pairs(M._section_to_cases or {}) do
            for _, c in ipairs(list) do cases[#cases + 1] = { sid = sid, case = c } end
        end
        if #cases == 0 then return end
        M._mis_cases, M._mis_epoch, cursor = cases, M._world_epoch or 0, 0
        M._mis_found = {}   -- aidx -> { sid, vols, wrong = { book, ... } }
    end
    local found = M._mis_found
    local stop = math.min(cursor + MIS_CASES, #cases)
    for ci = cursor + 1, stop do
        local sid, case = cases[ci].sid, cases[ci].case
        if case and case:IsValid() then
            -- Row i's slots are (i-1)*per_row+1 .. i*per_row of the flat PlacingBookInfo grid, the
            -- same reading detect_completed_rows uses. A row the case marks done is left alone.
            local rs, pbi = nil, nil
            pcall(function() rs = case.RowStatus end)
            pcall(function() pbi = case.PlacingBookInfo end)
            local rs_n, pbi_n = 0, 0
            if rs then pcall(function() rs_n = #rs end) end
            if pbi then pcall(function() pbi_n = #pbi end) end
            local per_row = (rs_n > 0 and pbi_n > 0 and pbi_n % rs_n == 0) and math.floor(pbi_n / rs_n) or 0
            -- Judge one set of books (slot order) of one series: every volume present and the
            -- left-to-right order not the chapter order. Chapters are 0-based and a finished row
            -- is the run 0..n-1, the same reading detect_completed_rows uses for cabinets.
            local function judge(aidx, g)
                local vols = M._asset_to_volumes[aidx] or 0
                local sname = M._asset_to_series[aidx]
                local unlocked = sname and (M._series_unlocked[sname]
                    or M._books_unlocked[sname .. "|" .. g[1].ch])
                if not (vols > 0 and #g == vols and unlocked) then return end
                local sorted = {}
                for k, e in ipairs(g) do sorted[k] = e.ch end
                table.sort(sorted)
                local wrong = {}
                for k, e in ipairs(g) do
                    if e.ch ~= sorted[k] then wrong[#wrong + 1] = e.book end
                end
                if #wrong > 0 then found[aidx] = { sid = sid, vols = vols, wrong = wrong } end
            end
            local function read_slot(slot, into)
                local book = nil
                pcall(function() book = pbi[slot] end)
                if book and book:IsValid() then
                    local aidx = _book_valid_asset_idx(book)
                    if aidx ~= nil then
                        local ch = nil
                        pcall(function() ch = tonumber(book.ItemInfo.Chapter) end)
                        if ch ~= nil then into[#into + 1] = { book = book, aidx = aidx, ch = ch } end
                    end
                end
            end
            if per_row == 0 and pbi_n > 0 then
                -- Cabinet shape (1C/1D/1G/1H and the floor-2 cabinets): the slot count is not
                -- rows x per_row and no slot-to-row map is readable, so read the whole case as one
                -- run. A series that sits in chapter order is finished and yields nothing; one
                -- with every volume present in any other order is out of order, whichever rows
                -- it spans.
                if not (M._mis_shapes or {})[sid] then
                    M._mis_shapes = M._mis_shapes or {}
                    M._mis_shapes[sid] = true
                    local cls = "?"; pcall(function() cls = case:GetClass():GetFName():ToString() end)
                    log(("[misorder] %s: cabinet shape %s, %d slots, %d row flags; reading as one run")
                        :format(sid, cls, pbi_n, rs_n))
                end
                local flat = {}
                for slot = 1, pbi_n do read_slot(slot, flat) end
                local by_aidx = {}
                for _, e in ipairs(flat) do
                    local g = by_aidx[e.aidx]; if not g then g = {}; by_aidx[e.aidx] = g end
                    g[#g + 1] = e
                end
                for aidx, g in pairs(by_aidx) do judge(aidx, g) end
            end
            if per_row > 0 then
                for i = 1, rs_n do
                    local done = false
                    pcall(function() local v = rs[i]; done = (v == true or v == 1) end)
                    if not done then
                        -- Books on this row, in slot order, with their series and chapter.
                        local row = {}
                        for slot = (i - 1) * per_row + 1, i * per_row do read_slot(slot, row) end
                        local by_aidx = {}
                        for _, e in ipairs(row) do
                            local g = by_aidx[e.aidx]; if not g then g = {}; by_aidx[e.aidx] = g end
                            g[#g + 1] = e
                        end
                        for aidx, g in pairs(by_aidx) do judge(aidx, g) end
                    end
                end
            end
        end
    end
    M._mis_cursor = stop
    if stop < #cases then return end

    -- Lap done. Say which rows: once when a row is first caught, again every minute while it
    -- stays wrong. (The game's own red flash, Correct(false), only shows while the book is being
    -- looked at, so it is not replayed here; the notice is the indicator.)
    local was = M._mis_flagged or {}
    local now = {}
    local tick = (M._mis_tick or 0) + 1
    M._mis_tick = tick
    for aidx, f in pairs(found) do
        now[aidx] = true
        local sname = M._asset_to_series[aidx] or "?"
        if not was[aidx] then
            log(("[misorder] %s '%s': all %d volumes shelved, %d out of place"):format(f.sid, sname, f.vols, #f.wrong))
        end
        if not was[aidx] or tick % 15 == 0 then
            pcall(function()
                local H = package.loaded["AP/HUD"]
                if H then H.notify(("A row in %s is complete but out of order: %s (%d volume%s)"):format(
                    f.sid, sname, #f.wrong, #f.wrong == 1 and "" or "s"), 12.0) end
            end)
        end
    end
    for aidx in pairs(was) do
        if not now[aidx] then log(("[misorder] %s: row fixed"):format(M._asset_to_series[aidx] or "?")) end
    end
    M._mis_flagged = now
    M._mis_laps = (M._mis_laps or 0) + 1
    local nf = 0; for _ in pairs(now) do nf = nf + 1 end
    if M._mis_laps == 1 or nf ~= M._mis_nf then
        M._mis_nf = nf
        log(("[misorder] lap %d: %d cases, %d row(s) out of order"):format(M._mis_laps, #cases, nf))
    end
    M._mis_found = {}
end

-- ---------------------------------------------------------------------------
-- Diagnostic report (F8): where every unlocked book is, in one screen of text
-- ---------------------------------------------------------------------------
-- Written to the log, so a player asking for help still has one file to send. One frame's walk
-- of the books and the cases, on demand only.
local function _report_lines()
    local L = {}
    local function add(fmt, ...) L[#L + 1] = select("#", ...) > 0 and fmt:format(...) or fmt end
    local sd = M._slot_data or {}
    local SI = package.loaded["AP/SaveIdentity"]
    local AC = package.loaded["AP/APClient"]

    -- Case -> section, by full name, so a book's AttachedActor can be placed.
    local placed = M.index_placed_books()
    local only_shelfable = sd.only_unward_shelfable_books == 1
    local case_open = only_shelfable and M._compute_case_open_set() or nil

    -- Per series: volumes, unlocked, on a shelf at home / elsewhere, loose, and order.
    local ser = {}   -- aidx -> record
    local loose_books = {}
    local function rec(aidx)
        local r = ser[aidx]
        if not r then
            local name = M._asset_to_series[aidx] or ("asset " .. tostring(aidx))
            r = { aidx = aidx, name = name, sid = M._asset_to_section[aidx] or "?",
                  vols = M._asset_to_volumes[aidx] or 0, unlocked = 0, gated = 0, home = 0, away = {},
                  loose = {}, misordered = false }
            ser[aidx] = r
        end
        return r
    end
    local totals = { books = 0, unlocked = 0, gated = 0, shelved = 0, loose = 0, away = 0, locked = 0 }
    local books = FindAllOf("BP_GrabbingBook_C") or {}
    local n = 0; pcall(function() n = #books end)
    for i = 1, n do
        local b = books[i]
        local aidx = _book_valid_asset_idx(b)
        if aidx ~= nil then
            totals.books = totals.books + 1
            local sname = M._asset_to_series[aidx]
            local ch = nil
            pcall(function() ch = tonumber(b.ItemInfo.Chapter) end)
            local unlocked = sname and (M._series_unlocked[sname]
                or (ch ~= nil and M._books_unlocked[sname .. "|" .. ch])) or false
            if unlocked then
                local r = rec(aidx)
                r.unlocked = r.unlocked + 1
                totals.unlocked = totals.unlocked + 1
                if case_open and sname and not case_open[sname] then
                    -- Still warded behind a shut bookcase. The mod anchors a warded book to a
                    -- case, so its AttachedActor says nothing about shelving.
                    r.gated = r.gated + 1
                    totals.gated = totals.gated + 1
                else
                    -- On a shelf means a bookcase lists the book in its slots; an attachment
                    -- alone can be the mod's own ward anchor.
                    local where = nil
                    pcall(function() where = placed[b:GetFullName()] end)
                    if where == nil then
                        r.loose[#r.loose + 1] = (ch or -1) + 1
                        totals.loose = totals.loose + 1
                        loose_books[#loose_books + 1] = b
                    elseif where == r.sid then
                        r.home = r.home + 1
                        totals.shelved = totals.shelved + 1
                    else
                        r.away[#r.away + 1] = ("vol %d on %s"):format((ch or -1) + 1, tostring(where))
                        totals.away = totals.away + 1
                    end
                end
            else
                totals.locked = totals.locked + 1
            end
        end
    end

    -- Order, per case: a series' books in slot order against their chapters.
    local rows_by_case = 0
    for _, list in pairs(M._section_to_cases or {}) do
        for _, c in ipairs(list) do
            if c and c:IsValid() then
                local rs, pbi = nil, nil
                pcall(function() rs = c.RowStatus end)
                pcall(function() pbi = c.PlacingBookInfo end)
                local rs_n, pbi_n = 0, 0
                if rs then pcall(function() rs_n = #rs end) end
                if pbi then pcall(function() pbi_n = #pbi end) end
                for k = 1, rs_n do pcall(function() local v = rs[k]; if v == true or v == 1 then rows_by_case = rows_by_case + 1 end end) end
                local seq = {}
                for slot = 1, pbi_n do
                    local b = nil
                    pcall(function() b = pbi[slot] end)
                    if b and b:IsValid() then
                        local aidx = _book_valid_asset_idx(b)
                        local ch = nil
                        pcall(function() ch = tonumber(b.ItemInfo.Chapter) end)
                        if aidx ~= nil and ch ~= nil then
                            seq[aidx] = seq[aidx] or {}
                            seq[aidx][#seq[aidx] + 1] = ch
                        end
                    end
                end
                for aidx, chs in pairs(seq) do
                    if ser[aidx] and #chs > 1 then
                        local sorted = {}
                        for k, v in ipairs(chs) do sorted[k] = v end
                        table.sort(sorted)
                        for k = 1, #chs do
                            if chs[k] ~= sorted[k] then ser[aidx].misordered = true; break end
                        end
                    end
                end
            end
        end
    end

    -- Header.
    add("==== LibAP %s diagnostic ====", tostring(M._mod_version or "?"))
    local unlock = M._individual_series_items and "individual series"
        or M._random_bundle and "book bundles"
        or M._book_sanity_enabled and "individual books" or "series bundles"
    local checks = M._check_by_count and "count" or M._per_book_checks and "booksanity" or "series"
    add("run: seed %s  ap slot %s  save slot %s  verdict %s", tostring(SI and SI.seed), tostring(SI and SI.ap_slot),
        tostring(SI and SI.slot), tostring(SI and SI.verdict))
    add("modes: unlocks %s, checks %s, shelf gate %s, goal %s", unlock, checks, only_shelfable and "on" or "off", tostring(sd.goal))
    do
        local ls = M.lever_state()
        add("pile lever: %s, %s, %s; rebuilds seen %d, lock or unlock failures %d, books not yet identified %d, rolling check at %s of %s%s",
            ls.on and "on" or "off (stacks look)", ls.armed and "armed" or "not armed",
            ls.ready and "ready" or "not ready", ls.rebuilt, ls.failed, ls.unjudged,
            tostring(ls.lap_i), tostring(ls.lap_n),
            M._lever_fail_ex and ("; failed e.g. " .. table.concat(M._lever_fail_ex, ", ")) or "")
    end
    local game_rows, game_books = 0, 0
    pcall(function()
        local gi = _first("BP_LibrarianGameInstance_C") or _first("LibrarianGameInstanceBase")
        local gpd = gi and gi:IsValid() and gi.GameSaveData and gi.GameSaveData.GameProgressData
        if gpd then game_rows = tonumber(gpd.CurrentFinishedRowNum) or 0; game_books = tonumber(gpd.InsertedBookNum) or 0 end
    end)
    add("books: %d unlocked of %d (%d locked) | of the unlocked: %d behind a shut bookcase, %d on their shelf, %d on a wrong shelf, %d loose",
        totals.unlocked, totals.books, totals.locked, totals.gated, totals.shelved, totals.away, totals.loose)
    add("progress: game says %d books shelved, %d rows finished; bookcases show %d rows finished; level %d",
        game_books, game_rows, rows_by_case, M._levels_reached or 0)
    do
        local SD = package.loaded["AP/ShelfDrop"]
        if SD then add("books moved off shelves they spawned on: %s", SD.summary()) end
        -- A loose book by a bookcase may be one the move missed: where it is and how it reads.
        -- Inside a case first, then the highest off its floor; piles in front sort last.
        if SD and SD.explain then
            local near = {}
            for _, b in ipairs(loose_books) do
                local ok, text, by_case, out, up = pcall(SD.explain, M, b)
                if ok and by_case then near[#near + 1] = { text = text, inside = out <= 0, up = up } end
            end
            table.sort(near, function(a, b)
                if a.inside ~= b.inside then return a.inside end
                return a.up > b.up
            end)
            for i = 1, math.min(#near, 15) do add("  loose by a bookcase: %s", near[i].text) end
            add("loose books by a bookcase: %d of %d loose", #near, #loose_books)
        end
    end
    if M._per_book_checks and not M._check_by_count then
        local done = 0
        for _ in pairs(M._sent_book_completions or {}) do done = done + 1 end
        add("book milestones: counting %d books in place on the shelves%s; %d reached",
            M._count_total or 0, M._cnt_lap_done and "" or " (first read not finished)", done)
    end
    if M._check_by_count then
        local sent, nxt = 0, nil
        for k in pairs(M._count_location_map or {}) do
            local t = tonumber(k)
            if t and M._sent_count_ticks[t] then sent = sent + 1
            elseif t and (nxt == nil or t < nxt) then nxt = t end
        end
        add("count ticks: %d sent, next at %s books (counting %d in place on the shelves)", sent, tostring(nxt), M._count_total or 0)
        local t = M.count_layers_report()
        add("count sources: game verdicts this session %d, bookcase flags %d (%d of %d cases answered), row offset %d (%d answered), column-and-order %d (%d answered), chapter order %d; in use %d",
            t.judged or 0, t.state, t.with_state, t.cases, t.pos, t.with_pos, t.col, t.with_col, t.order, t.n)
        -- The report above just re-read every case, so this list is current.
        local nw = 0
        for _, list in pairs(M._cnt_wrong or {}) do
            for _, w in ipairs(list) do
                nw = nw + 1
                if nw <= 20 then add("  %s (slot %d)", M.uncounted_text(w), w.slot - 1) end
            end
        end
        add("books on a shelf the count leaves out: %d", nw)
        -- One uniform case and one cabinet with books on them, raw.
        local shown = {}
        for sid2, list in pairs(M._section_to_cases or {}) do
            for _, c in ipairs(list) do
                if c and c:IsValid() then
                    local rs_n, pbi_n, placed = 0, 0, 0
                    pcall(function() rs_n = #c.RowStatus end)
                    pcall(function()
                        local pbi = c.PlacingBookInfo
                        pbi_n = #pbi
                        for i = 1, pbi_n do local b = pbi[i]; if b and b:IsValid() then placed = placed + 1 end end
                    end)
                    local shape = (rs_n > 0 and pbi_n > 0 and pbi_n % rs_n == 0) and "uniform" or "cabinet"
                    if placed > 0 and not shown[shape] then
                        shown[shape] = true
                        M.dump_case_structure(c, sid2, add)
                    end
                end
            end
        end
    end

    -- Sections: one line each, then the series that need attention.
    local counts = sd.bookcase_counts or {}
    local sids = {}
    for sid in pairs(M._section_to_cases or {}) do sids[#sids + 1] = sid end
    table.sort(sids)
    local per_sid = {}
    for _, r in pairs(ser) do per_sid[r.sid] = per_sid[r.sid] or {}; table.insert(per_sid[r.sid], r) end
    local attention = 0
    for _, sid in ipairs(sids) do
        local rs = per_sid[sid] or {}
        table.sort(rs, function(a, b) return a.name < b.name end)
        -- Per series: done (every volume placed in order), waiting (every unlocked volume placed,
        -- more to come), gated (bookcase shut), or a line saying what is wrong.
        local done, waiting, gated, lines = 0, 0, 0, {}
        for _, r in ipairs(rs) do
            local tags = {}
            if #r.away > 0 then tags[#tags + 1] = "WRONG SHELF: " .. table.concat(r.away, ", ") end
            if r.misordered then tags[#tags + 1] = "OUT OF ORDER" end
            if #r.loose > 0 then
                table.sort(r.loose)
                local lv = {}
                for _, v in ipairs(r.loose) do lv[#lv + 1] = tostring(v) end
                tags[#tags + 1] = ("LOOSE vol %s (%d of %d unlocked placed)"):format(
                    table.concat(lv, ","), r.home, r.unlocked - r.gated)
            end
            if #tags > 0 then
                local more = r.unlocked < r.vols and (" [%d/%d unlocked]"):format(r.unlocked, r.vols) or ""
                lines[#lines + 1] = ("      %-52s %s%s"):format(r.name:sub(1, 52), table.concat(tags, "; "), more)
            elseif r.gated > 0 and r.home == 0 then
                gated = gated + 1
            elseif r.home == r.vols then
                done = done + 1
            else
                waiting = waiting + 1
            end
        end
        add("  %s  bookcases %d/%s  series %d: done %d, waiting for volumes %d, behind a shut bookcase %d%s",
            sid, M._shelves_open[sid] or 0, tostring(counts[sid] or "?"), #rs, done, waiting, gated,
            #lines > 0 and (", NEED ATTENTION " .. #lines) or "")
        for _, l in ipairs(lines) do add(l) end
        attention = attention + #lines
    end
    add("==== end of diagnostic ====")
    return L, totals, attention
end

function M.diagnostic_report()
    if not (M._gameplay_active and M._cases_indexed) then
        pcall(function()
            local H = package.loaded["AP/HUD"]
            if H then H.notify("Diagnostic: not in a loaded world yet.", 8.0) end
        end)
        return
    end
    local ok, lines, totals, attention = pcall(_report_lines)
    if not ok then log("[report] failed: " .. tostring(lines)); return end
    local RL = package.loaded["AP/runlog"]
    if RL then RL.force = "report" end
    for _, l in ipairs(lines) do log(l) end
    pcall(function()                                    -- bundle seeds: what each series still needs
        local BV = require("AP/BundleView")
        local H = package.loaded["AP/HUD"]
        BV.report(M._slot_data, M._received_counts, log, H and H.notify)
    end)
    if RL then RL.force = nil end
    pcall(function()
        local H = package.loaded["AP/HUD"]
        if H then
            local unwarded = totals.shelved + totals.loose + totals.away
            local msg = ("Books: %d unwarded, %d on their shelf, %d loose (%d in the library). The full report is in the AP log")
                :format(unwarded, totals.shelved, totals.loose, totals.books)
            if totals.away > 0 then
                H.notify(("%d on a wrong shelf, see the report."):format(totals.away), 20.0)
            end
            H.notify(msg, 20.0)
        end
    end)
end

function M.detect_completed_rows()
    if not M._cases_indexed then return 0 end
    if not M._slot_data then return 0 end
    local row_loc_map = M._slot_data.row_location_map
    if type(row_loc_map) ~= "table" then return 0 end

    local sent_count = 0
    local rows_by_case = 0   -- RowStatus trues across every case: the shelves' own finished-row count
    local complete_aidx = {} -- series (by asset idx) sitting on a row the case marks complete
    local complete_partial = {}      -- sections where a case took the non-grid fallback: unknown there
    local flags = {}                 -- sid -> { done, total, ok }: every case's RowStatus, summed

    -- Send the row-completion location for one (section, series), de-duped via
    -- _sent_row_locations. Returns true if a NEW check was actually sent.
    local function fire_row(sid, series_name, dbg)
        if not series_name then return false end
        local loc_id = row_loc_map[sid .. "|" .. series_name]
        if not loc_id then
            log(("[row-detect] %s / %s -- no loc_id in row_location_map"):format(sid, series_name))
            return false
        end
        if M._sent_row_locations[loc_id] then return false end
        local APClient = package.loaded["AP/APClient"]
        if not (APClient and APClient.send_check) then return false end
        -- Mark it only once the send is accepted. send_check refuses while save identity is
        -- unverified, and marking first burned the location for the session -- detected, never
        -- sent, and never retried.
        if not APClient:send_check(loc_id) then return false end
        M._sent_row_locations[loc_id] = true
        log(("[row-detect] %s / %s -> loc %d %s"):format(sid, series_name, loc_id, dbg or ""))
        return true
    end

    for sid, cases in pairs(M._section_to_cases) do
        local f = { done = 0, total = 0, ok = true }
        flags[sid] = f
        for _, case in ipairs(cases) do
            if not (case and case:IsValid()) then f.ok = false end
            if case and case:IsValid() then
                -- RowStatus[i] (TArray<bool>, one per shelf) == true only when shelf i holds
                -- its series fully placed in order. Read the bool values, not the length.
                local rs = nil; pcall(function() rs = case.RowStatus end)
                local rs_n = 0; if rs then pcall(function() rs_n = #rs end) end
                if rs_n == 0 then f.ok = false end
                local completed = {}   -- 1-based shelf indices with rs[i] == true
                for i = 1, rs_n do
                    local done = false
                    pcall(function() local v = rs[i]; done = (v == true or v == 1) end)
                    if done then completed[#completed + 1] = i end
                end
                rows_by_case = rows_by_case + #completed
                f.done, f.total = f.done + #completed, f.total + rs_n

                if #completed > 0 then
                    -- Read the completed series from the books ACTUALLY on each row: under free
                    -- placement CorrectBookDataIndex is the section's answer-set, not a per-row
                    -- map, so cdi[i] fires the wrong series. PlacingBookInfo is a flat row-major
                    -- grid of rows*per_row slots, so row i's books are slots (i-1)*per_row+1..i*per_row.
                    -- Split ItemInfo access — a book sub-object can be transiently freed (native AV).
                    local pbi = nil; pcall(function() pbi = case.PlacingBookInfo end)
                    local pbi_n = 0; if pbi then pcall(function() pbi_n = #pbi end) end
                    local per_row = (rs_n > 0 and pbi_n > 0 and pbi_n % rs_n == 0)
                        and math.floor(pbi_n / rs_n) or 0

                    if pbi and per_row > 0 then
                        -- GRID: read each completed row's own slots and take the dominant AssetIdx
                        -- (dominant guards a transient partial read). No cdi[i], no section guessing.
                        for _, i in ipairs(completed) do
                            local counts = {}
                            for slot = (i - 1) * per_row + 1, i * per_row do
                                local book = pbi[slot]
                                if book and book:IsValid() then
                                    local item_info
                                    pcall(function() item_info = book.ItemInfo end)
                                    if item_info and item_info:IsValid() then
                                        local aidx
                                        pcall(function() aidx = tonumber(item_info.AssetIdx) end)
                                        if aidx and aidx >= 0 then
                                            counts[aidx] = (counts[aidx] or 0) + 1
                                        end
                                    end
                                end
                            end
                            local best_aidx, best_n = nil, 0
                            for aidx, c in pairs(counts) do
                                if c > best_n then best_aidx, best_n = aidx, c end
                            end
                            -- Fire ONLY when the row's series belongs to THIS case's section;
                            -- a foreign mapping (mis-index / cross-section / mis-read) is logged, not fired.
                            local best_sid = best_aidx and M._asset_to_section[best_aidx]
                            if best_aidx then complete_aidx[best_aidx] = true end
                            if best_aidx and best_sid == sid then
                                if fire_row(sid, M._asset_to_series[best_aidx],
                                        ("(row %d, AssetIdx %d, %d/%d slots)"):format(i, best_aidx, best_n, per_row)) then
                                    sent_count = sent_count + 1
                                end
                            elseif best_aidx then
                                log(("[row-detect] SKIP cross-section: row %d series=%s is section %s, not %s -- not firing"):format(
                                    i, tostring(M._asset_to_series[best_aidx]), tostring(best_sid), sid))
                            end
                        end
                    else
                        complete_partial[sid] = true
                        -- FALLBACK (non-grid PBI: slot count isn't rows*per_row): "fully present in
                        -- home section" scan capped by #completed. Less precise but never invents a
                        -- not-present series.
                        local current = {}
                        pcall(function()
                            if pbi then
                                for i = 1, pbi_n do
                                    local book = pbi[i]
                                    if book and book:IsValid() then
                                        local item_info
                                        pcall(function() item_info = book.ItemInfo end)
                                        if item_info and item_info:IsValid() then
                                            local aidx
                                            pcall(function() aidx = tonumber(item_info.AssetIdx) end)
                                            if aidx and aidx >= 0 then
                                                current[aidx] = (current[aidx] or 0) + 1
                                            end
                                        end
                                    end
                                end
                            end
                        end)
                        local candidates = {}
                        local already_fired = 0
                        for aidx, count in pairs(current) do
                            local expected = M._asset_to_volumes[aidx] or 0
                            if expected > 0 and count >= expected
                                    and M._asset_to_section[aidx] == sid then
                                local series_name = M._asset_to_series[aidx]
                                local loc_id = series_name and row_loc_map[sid .. "|" .. series_name]
                                if loc_id then
                                    if M._sent_row_locations[loc_id] then
                                        already_fired = already_fired + 1
                                    else
                                        candidates[#candidates + 1] = { aidx = aidx, name = series_name }
                                    end
                                end
                            end
                        end
                        -- Which of these actually finished, read from the books rather than
                        -- guessed from index order.
                        --
                        -- Being present is not being finished: a series can have every volume in the
                        -- case, contiguous, and still not count, because they are out of order. A
                        -- finished row reads as a complete ascending chapter run. Measured in 1C,
                        -- ordered runs matched the game's own completed-row count exactly.
                        --
                        -- Do NOT swap this for a slot-to-row map. None is reachable: GetRowNumArray
                        -- answers [0,0,0], GetCorrectColumn's values do not read, GetCurrentRowNum
                        -- does not marshal, and the row geometry differs per section shape.
                        local chapters = {}
                        pcall(function()
                            for slot = 1, pbi_n do
                                local book = pbi[slot]
                                if book and book:IsValid() then
                                    local info
                                    pcall(function() info = book.ItemInfo end)
                                    if info and info:IsValid() then
                                        local a, ch
                                        pcall(function()
                                            a = tonumber(info.AssetIdx)
                                            ch = tonumber(info.Chapter)
                                        end)
                                        if a then
                                            chapters[a] = chapters[a] or {}
                                            chapters[a][#chapters[a] + 1] = ch
                                        end
                                    end
                                end
                            end
                        end)
                        local finished = {}
                        for _, c in ipairs(candidates) do
                            local ch = chapters[c.aidx]
                            local want = M._asset_to_volumes[c.aidx] or 0
                            if ch and want > 0 and #ch == want and ch[1] == 0 then
                                local asc = true
                                for k = 2, #ch do
                                    if not ch[k] or ch[k] ~= ch[k - 1] + 1 then asc = false; break end
                                end
                                if asc then finished[#finished + 1] = c end
                            end
                        end
                        -- Cross-check against the game's own count before sending anything. They
                        -- agree when the reading is right; a disagreement means a row is complete
                        -- that this cannot see (or vice versa), and firing on a guess is what the
                        -- old behaviour did. Hold instead -- the periodic pass retries every cycle.
                        if #finished + already_fired == #completed then
                            for _, c in ipairs(finished) do
                                if fire_row(sid, c.name,
                                        ("(AssetIdx %d) [ordered %d/%d rows]"):format(
                                            c.aidx, #completed, rs_n)) then
                                    sent_count = sent_count + 1
                                end
                            end
                        elseif #candidates > 0 then
                            local names = {}
                            for k = 1, #candidates do
                                names[k] = ("%d"):format(candidates[k].aidx)
                            end
                            log(("[row-detect] %s: holding -- %d ordered + %d already sent ~= %d complete"
                                .. " (candidates %s). Nothing fired; will retry.")
                                :format(sid, #finished, already_fired, #completed,
                                    table.concat(names, ",")))
                        end
                    end
                end
            end
        end
    end
    -- The game's CurrentFinishedRowNum can miss a row the case already marks done (a tester's
    -- 19th row counted only on the next load, one level late). The shelves are the truth the
    -- level and threshold checks fall back on.
    M._rows_by_case, M._rows_by_case_epoch = rows_by_case, M._world_epoch or 0
    M._complete_by_case, M._complete_by_case_partial = complete_aidx, complete_partial
    M._section_flags, M._section_flags_epoch = flags, M._world_epoch or 0
    return sent_count
end

--- Whether a section is finished on its own bookcases: every RowStatus flag true, on at least as
--- many rows as the seed gives it. Section and floor completions go by this rather than by row
--- checks the server holds, since a collect marks rows checked that nobody shelved.
local function _section_finished(sid, seed_rows)
    if (M._section_flags_epoch or -1) ~= (M._world_epoch or 0) then return false end
    local f = M._section_flags and M._section_flags[sid]
    return f ~= nil and f.ok and f.total > 0 and f.total >= seed_rows and f.done == f.total
end

--- Finished rows: the game's counter or the bookcases' own RowStatus count, whichever is higher.
--- Both describe the current world; the case count is only trusted from this world's epoch.
function M.rows_finished_floor(game_rows)
    local by_case = ((M._rows_by_case_epoch or -1) == (M._world_epoch or 0)) and (M._rows_by_case or 0) or 0
    local rows = math.max(tonumber(game_rows) or 0, by_case)
    if by_case > (tonumber(game_rows) or 0) and M._rows_floor_logged ~= by_case then
        M._rows_floor_logged = by_case
        log(("[progress] bookcases report %d finished rows, the game's counter says %d; using %d")
            :format(by_case, tonumber(game_rows) or 0, rows))
    end
    return rows
end

--- Mark every row location the server already knows checked (APClient._sent_checks) into
--- _sent_row_locations, so fire_section_completions sees prior-session-completed sections
--- without re-discovering each row. Returns the count newly marked.
function M._sync_sent_row_locations_from_server()
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient._sent_checks) then return 0 end
    if not M._slot_data then return 0 end
    local map = M._slot_data.row_location_map
    if type(map) ~= "table" then return 0 end
    local synced = 0
    for _, loc_id in pairs(map) do
        local lid = tonumber(loc_id)
        if lid and APClient._sent_checks[lid] and not M._sent_row_locations[lid] then
            M._sent_row_locations[lid] = true
            synced = synced + 1
        end
    end
    return synced
end

--- Fire "Section Complete: <id>" for any section finished on its own bookcases (de-duped via
--- _sent_section_completions). The game emits no section-complete signal; detect_completed_rows,
--- which every caller runs first, reads the rows. Called from the FinishRow hook and the sync.
function M.fire_section_completions()
    if not M._slot_data then return 0 end
    if not M._section_to_row_locs then return 0 end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end

    -- Prefer slot_data.section_location_map; fall back to AP_LOC_SECTION_FIRST + SECTION_IDX[sid]
    -- for legacy seeds (location ids are allocated identically apworld-side).
    local sec_loc_map = M._slot_data.section_location_map
    local use_slot_map = (type(sec_loc_map) == "table")

    local sent = 0
    for sid, row_locs in pairs(M._section_to_row_locs) do
        local complete_loc
        if use_slot_map then
            complete_loc = sec_loc_map[sid]
            complete_loc = complete_loc and tonumber(complete_loc) or nil
        else
            local idx = SECTION_IDX[sid]
            complete_loc = idx and (AP_LOC_SECTION_FIRST + idx) or nil
        end
        if complete_loc and not M._sent_section_completions[sid]
                and #row_locs > 0 then
            -- Marked only on an accepted send, per send_check's contract: a refusal is temporary
            -- (identity not yet verified) and marking through one loses the check for the session.
            if _section_finished(sid, #row_locs) and APClient:send_check(complete_loc) then
                M._sent_section_completions[sid] = true
                log(("[section] All %d row(s) complete for section %s → loc %d%s"):format(
                    #row_locs, sid, complete_loc,
                    use_slot_map and "" or " (legacy fallback)"))
                sent = sent + 1
            end
        end
    end
    return sent
end

--- Fire "Floor N Complete" for any floor whose every active section is finished on its own
--- bookcases. Like fire_section_completions at floor granularity (loc 1910550/1910551).
function M.fire_floor_completions()
    if not M._slot_data then return 0 end
    if not M._floor_to_row_locs then return 0 end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end

    -- Prefer slot_data.floor_location_map; fall back to AP_LOC_FLOOR_FIRST + FLOOR_IDX[floor_n].
    -- Map keys are stringified ints; try the int key first defensively.
    local floor_loc_map = M._slot_data.floor_location_map
    local use_slot_map = (type(floor_loc_map) == "table")

    local sent = 0
    for floor_n, row_locs in pairs(M._floor_to_row_locs) do
        local complete_loc
        if use_slot_map then
            local v = floor_loc_map[floor_n] or floor_loc_map[tostring(floor_n)]
            complete_loc = v and tonumber(v) or nil
        else
            local idx = FLOOR_IDX[floor_n]
            complete_loc = idx and (AP_LOC_FLOOR_FIRST + idx) or nil
        end
        if complete_loc and not M._sent_floor_completions[floor_n]
                and #row_locs > 0 then
            local all_done = true
            for sid, srows in pairs(M._section_to_row_locs) do
                if tonumber(sid:sub(1, 1)) == floor_n and not _section_finished(sid, #srows) then
                    all_done = false
                    break
                end
            end
            -- Marked only on an accepted send, as for sections above.
            if all_done and APClient:send_check(complete_loc) then
                M._sent_floor_completions[floor_n] = true
                log(("[floor] All %d row(s) complete for Floor %d -> loc %d%s"):format(
                    #row_locs, floor_n, complete_loc,
                    use_slot_map and "" or " (legacy fallback)"))
                sent = sent + 1
            end
        end
    end
    return sent
end

--- Chest-opening checks that send_check refused, kept for the world they were opened in. A chest
--- opens once and nothing re-detects it, so a refused send would otherwise be lost for good.
M._chest_checks_held = {}

--- Send a chest-opening check. A refusal (identity not yet verified) is held and retried by
--- fire_held_chest_checks; holds from a world that has since been left are dropped.
function M.send_chest_check(loc)
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return end
    if APClient:send_check(loc) then return end
    if not (M._slot_data and M._gameplay_active) then return end
    local epoch = M._world_epoch or 0
    if M._chest_checks_epoch ~= epoch then
        M._chest_checks_held, M._chest_checks_epoch = {}, epoch
    end
    M._chest_checks_held[loc] = true
    log(("[chest] check %d held until checks are allowed"):format(loc))
end

--- Retry the held chest checks. Returns the count sent.
function M.fire_held_chest_checks()
    if next(M._chest_checks_held) == nil then return 0 end
    if M._chest_checks_epoch ~= (M._world_epoch or 0) then
        M._chest_checks_held = {}
        return 0
    end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end
    local sent = 0
    for loc in pairs(M._chest_checks_held) do
        if APClient:send_check(loc) then
            M._chest_checks_held[loc] = nil
            sent = sent + 1
            log(("[chest] held check %d sent"):format(loc))
        end
    end
    return sent
end

--- Fire "Complete N Rows" for any threshold <= total_rows (the game's correct-row counter
--- Every check that a finished row can produce: the row itself, the "complete N rows" thresholds,
--- and the section/floor completions a row can close out. One place, because it is called from two
--- -- the 500ms fast path a FinishRow arms, and the rotating sync loop that backstops it -- and a
--- copy in each would drift.
---
--- All of it is idempotent and de-duped, so running it twice costs nothing.
function M.fire_completion_passes()
    pcall(function() M.detect_completed_rows() end)
    pcall(function()
        local rf = 0
        local gi = _first("BP_LibrarianGameInstance_C")
            or _first("LibrarianGameInstanceBase")
        if gi and gi:IsValid() then
            local sg = gi.GameSaveData
            if sg and sg:IsValid() then
                rf = tonumber(sg.GameProgressData.CurrentFinishedRowNum) or 0
            end
        end
        -- Same stale-save rule as the other progress reads: during a New Game this is the PREVIOUS
        -- run's row count, and firing it sent 52 unearned thresholds.
        if M.save_progress_is_stale(rf) then rf = 0 end
        rf = M.rows_finished_floor(rf)
        if rf > 0 then M.fire_row_completion_checks(rf) end
    end)
    pcall(function() M.fire_book_completion_checks() end)
    pcall(function() M.fire_count_ticks() end)
    pcall(function() M.fire_section_completions() end)
    pcall(function() M.fire_floor_completions() end)
    pcall(function() M.fire_held_chest_checks() end)
end

--- from FinishRow or CurrentFinishedRowNum). Returns the count sent.
function M.fire_row_completion_checks(total_rows)
    if not M._slot_data then return 0 end
    if not total_rows or total_rows <= 0 then return 0 end
    local thresholds = M._slot_data.row_completion_thresholds
    if type(thresholds) ~= "table" then return 0 end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end

    local sent = 0
    for i = 1, #thresholds do
        local t = tonumber(thresholds[i])
        if t and total_rows >= t and not M._sent_row_completions[t] then
            local loc_id = AP_LOC_ROW_COMPLETION_FIRST + (i - 1)
            -- Marked only on an accepted send, per send_check's contract: a refusal is temporary
            -- (identity not yet verified) and marking through one loses the threshold for the
            -- session. This ran often enough before identity settles for it to matter.
            if APClient:send_check(loc_id) then
                M._sent_row_completions[t] = true
                log(("[row-completion] %d rows finished → loc %d ('Complete %d Rows')"):format(
                    total_rows, loc_id, t))
                sent = sent + 1
            end
        end
    end
    return sent
end

--- Count checks: what the bookcases say. A case's PlacingBookInfo lists the books placed in its
--- slots; a book the mod anchored to a case for warding is never in it, nor is a book lying
--- loose, and a book taken off a shelf leaves it. A listed book counts when the case belongs to
--- the book's own section and its series-mates on that row sit in chapter order around it, the
--- reading the finished-row flag agrees with. Neither the per-book flag (not restored on load),
--- nor the game's verdict call (missed for some placements), nor its counter (moves for a wrong
--- slot too) is used, so a resumed run and a live one count the same way and the count can go
--- down. A dozen cases per pass re-reads the library every few seconds; the case the game just
--- judged a placement on is re-read on the very next pass.
local CNT_CASES = 12

--- Books in place in one bookcase. The game's own rule, as far as it can be read through
--- UE4SS: a book is in place when this case accepts its series in that slot's column
--- (IsPlaceWithAbsCorrectColumn, the one bookcase call that answers) and it stands at its
--- volume's offset from the start of its run: volume k in the k-th slot of the row. On the
--- ordinary cases every row is one run of per_row slots and a series may sit on any row, so
--- the offset is the slot's position within its row. The cabinets (4x16, 6x16) have columns
--- of widths nothing readable gives (GetRowNumArray answers zeros, GetCorrectColumn's values
--- do not read, GetCurrentRowNum does not marshal), so there the acceptance call plus
--- chapter order along the run stands in; F8 dumps one cabinet's raw structure to settle it.
--- The order rule alone is the floor when the call does not answer. Returns the count used,
--- then each source's count and whether it answered, for F8.
function M.count_case_correct(case, sid)
    local pbi = nil; pcall(function() pbi = case.PlacingBookInfo end)
    local pbi_n = 0; if pbi then pcall(function() pbi_n = #pbi end) end
    if pbi_n == 0 then return 0, 0, 0, 0, 0, false, false, false end
    local case_name = nil
    pcall(function() case_name = case:GetFullName() end)
    local verdicts = M._cnt_verdicts or {}
    local slots, placed_n, judged = {}, 0, {}
    for i = 1, pbi_n do
        local book = nil; pcall(function() book = pbi[i] end)
        if book and book:IsValid() then
            local aidx = _book_valid_asset_idx(book)
            if aidx ~= nil then
                local ch = nil; pcall(function() ch = tonumber(book.ItemInfo.Chapter) end)
                if ch ~= nil then
                    -- The game judged this book on this case this session: that answer stands.
                    local bname = nil
                    pcall(function() bname = book:GetFullName() end)
                    slots[i] = { aidx = aidx, ch = ch, bname = bname }; placed_n = placed_n + 1
                    -- Bound to the slot the book is first read in after that placement, so a
                    -- move along the same case whose call is missed falls back to the rule.
                    local v = bname and verdicts[bname]
                    if v and v.case == case_name then
                        if v.slot == nil then v.slot = i end
                        if v.slot == i then judged[i] = v.ok end
                    end
                end
            end
        end
    end
    if placed_n == 0 then return 0, 0, 0, 0, 0, false, false, false end
    local function counted_book(aidx, ch)
        local sname = M._asset_to_series[aidx]
        if not sname then return false end
        if M._count_series and not M._count_series[sname] then return false end
        if M._per_book_checks and not M._book_location_map[sname .. "|" .. ch] then return false end
        return (M._series_unlocked[sname] or M._books_unlocked[sname .. "|" .. ch]) and true or false
    end
    local function in_scope(aidx, ch)
        return M._asset_to_section[aidx] == sid and counted_book(aidx, ch)
    end
    -- Order along each run: rows of the grid shape, the whole case for a cabinet.
    local rs = nil; pcall(function() rs = case.RowStatus end)
    local rs_n = 0; if rs then pcall(function() rs_n = #rs end) end
    local per_row = (rs_n > 0 and pbi_n % rs_n == 0) and math.floor(pbi_n / rs_n) or 0
    local order_ok = {}
    local function run(first, last)
        local by, order = {}, {}
        for i = first, last do
            local e = slots[i]
            if e then
                local g = by[e.aidx]
                if not g then g = {}; by[e.aidx] = g; order[#order + 1] = e.aidx end
                g[#g + 1] = { slot = i, ch = e.ch }
            end
        end
        -- In order means part of the longest run of rising chapters along the shelf: the
        -- books outside it are the fewest whose removal leaves the series ordered, so one
        -- misplaced volume is the only one that reads wrong. Ranking each book against the
        -- sorted chapters instead let one intruder take its series-mates down with it: a
        -- wrong placement in a cabinet dropped the count by three and removing it gave them
        -- back.
        for _, aidx in ipairs(order) do
            local g = by[aidx]
            local n_g = #g
            local best, prev = {}, {}
            for a = 1, n_g do
                best[a], prev[a] = 1, nil
                for b = 1, a - 1 do
                    if g[b].ch < g[a].ch and best[b] + 1 > best[a] then best[a], prev[a] = best[b] + 1, b end
                end
            end
            local tail = 1
            for a = 2, n_g do if best[a] > best[tail] then tail = a end end
            local k = tail
            while k do order_ok[g[k].slot] = true; k = prev[k] end
        end
    end
    if per_row > 0 then
        for i = 1, rs_n do run((i - 1) * per_row + 1, i * per_row) end
    else
        run(1, pbi_n)
    end
    local n_order = 0
    for i, e in pairs(slots) do
        if order_ok[i] and in_scope(e.aidx, e.ch) then n_order = n_order + 1 end
    end
    -- The case asked slot by slot (column only), combined with the order along the run.
    local n_col, have_col, col_ok = 0, false, {}
    pcall(function()
        for i, e in pairs(slots) do
            local ok = case:IsPlaceWithAbsCorrectColumn(i - 1, e.aidx)
            if type(ok) == "boolean" then
                have_col = true
                if ok then col_ok[i] = true end
            end
        end
    end)
    if have_col then
        for i, e in pairs(slots) do
            if col_ok[i] and order_ok[i] and in_scope(e.aidx, e.ch) then n_col = n_col + 1 end
        end
    end
    -- The exact slot on a uniform case: accepted here, and standing at its volume's offset
    -- from the start of its row.
    local n_pos, have_pos = 0, false
    if have_col and per_row > 0 then
        have_pos = true
        for i, e in pairs(slots) do
            if col_ok[i] and ((i - 1) % per_row) == e.ch and in_scope(e.aidx, e.ch) then
                n_pos = n_pos + 1
            end
        end
    end
    -- The case's own per-slot flags.
    local n_state, have_state = 0, false
    pcall(function()
        local st = case:GetCorrectState()
        local st_n = 0; pcall(function() st_n = #st end)
        if st_n ~= pbi_n then
            if not M._cnt_state_said then
                M._cnt_state_said = true
                log(("[count] GetCorrectState gave %s of length %d for %d slots; not used"):format(
                    type(st), st_n, pbi_n))
            end
            return
        end
        local trues = {}
        for i = 1, st_n do
            local v = st[i]
            if v == true or v == 1 then
                if not slots[i] then return end        -- a flag on an empty slot: not believed
                trues[i] = true
            end
        end
        if per_row > 0 then
            for r = 1, rs_n do
                local done = false
                pcall(function() local v = rs[r]; done = (v == true or v == 1) end)
                if done then
                    local any = false
                    for i = (r - 1) * per_row + 1, r * per_row do
                        if trues[i] then any = true; break end
                    end
                    if not any then return end          -- a finished row with no flag: stale list
                end
            end
        end
        have_state = true
        for i, e in pairs(slots) do
            if trues[i] and in_scope(e.aidx, e.ch) then n_state = n_state + 1 end
        end
    end)
    -- For a book the game has not judged this session: accepted here and in chapter order
    -- along its run. Measured against 53 of the game's own verdicts in one session, this
    -- agreed on every book; the slot-offset reading rejected 12 the game had accepted.
    local layer = have_state and 1 or (have_col and 3 or 4)
    local rule_ok = have_col and function(i) return col_ok[i] and order_ok[i] end
        or function(i) return order_ok[i] end
    -- Books on this case the count leaves out, for the notice and F8: wrong slot here, or a
    -- book of another section put on this case.
    local n, n_judged, wrong = 0, 0, {}
    for i, e in pairs(slots) do
        if in_scope(e.aidx, e.ch) then
            local ok
            if judged[i] ~= nil then ok = judged[i]; n_judged = n_judged + 1 else ok = rule_ok(i) and true or false end
            if ok then n = n + 1
            else wrong[#wrong + 1] = { aidx = e.aidx, ch = e.ch, slot = i, sid = sid } end
        elseif counted_book(e.aidx, e.ch) and not col_ok[i] then   -- this case refuses it
            wrong[#wrong + 1] = { aidx = e.aidx, ch = e.ch, slot = i, sid = sid,
                                  home = M._asset_to_section[e.aidx] }
        end
    end
    if case_name then
        for _, w in ipairs(wrong) do
            local e = slots[w.slot]
            w.key = ("%s@%s#%d"):format(e.bname or (w.aidx .. "|" .. w.ch), case_name, w.slot)
        end
        M._cnt_wrong = M._cnt_wrong or {}
        M._cnt_wrong[case_name] = wrong
    end
    M._cnt_layer_said = M._cnt_layer_said or {}
    local shape = per_row > 0 and "uniform" or "cabinet"
    if M._cnt_layer_said[shape] ~= layer then
        M._cnt_layer_said[shape] = layer
        log(("[count] %s cases: reading %s"):format(shape,
            layer == 1 and "the bookcases' own per-slot flags (GetCorrectState)"
            or layer == 2 and "the bookcase's acceptance of each slot with the volume's offset along its row"
            or layer == 3 and "the game's verdict on each placement; for books it has not judged, the bookcase's acceptance with chapter order along the run"
            or "the order along each run only (the bookcase calls did not answer)"))
    end
    return n, n_state, n_pos, n_col, n_order, have_state, have_pos, have_col, n_judged
end

--- One case's raw structure, for the log: what each readable field and call gives, and for
--- every placed book its slot, series, chapter, the acceptance call and the game's own flag.
--- Run from F8 on one uniform case and one cabinet, so a report settles the cabinet geometry.
function M.dump_case_structure(case, sid, add)
    local cls = "?"
    pcall(function() cls = case:GetClass():GetFName():ToString() end)
    local function arr_str(get)
        local out = {}
        pcall(function()
            local a = get()
            local n = 0; pcall(function() n = #a end)
            for k = 1, math.min(n, 24) do out[#out + 1] = tostring(a[k]) end
            if n > 24 then out[#out + 1] = "..." end
        end)
        return #out > 0 and table.concat(out, ",") or "-"
    end
    add("  case %s (%s): RowStatus=[%s] RowNumArray=[%s] GetRowNumArray=[%s] GetCorrectState=[%s] CDI=[%s]",
        sid, cls,
        arr_str(function() return case.RowStatus end),
        arr_str(function() return case.RowNumArray end),
        arr_str(function() return case:GetRowNumArray() end),
        arr_str(function() return case:GetCorrectState() end),
        arr_str(function() return case.CorrectBookDataIndex end))
    pcall(function()
        local bai = case.BookArrayInfo
        local n = 0; pcall(function() n = #bai end)
        local groups = {}
        for k = 1, math.min(n, 24) do
            groups[#groups + 1] = arr_str(function() return bai[k].CorrectIdx end)
        end
        add("    BookArrayInfo (%d): %s", n, table.concat(groups, " | "))
    end)
    local pbi = nil; pcall(function() pbi = case.PlacingBookInfo end)
    local pbi_n = 0; if pbi then pcall(function() pbi_n = #pbi end) end
    local lines = 0
    for i = 1, pbi_n do
        local book = nil; pcall(function() book = pbi[i] end)
        if book and book:IsValid() and lines < 24 then
            local aidx = _book_valid_asset_idx(book)
            local ch, acc, flag = nil, "?", "?"
            pcall(function() ch = tonumber(book.ItemInfo.Chapter) end)
            if aidx ~= nil then pcall(function() acc = tostring(case:IsPlaceWithAbsCorrectColumn(i - 1, aidx)) end) end
            pcall(function() flag = tostring(book["Is Abs Correct"]) end)
            add("    slot %d: asset %s ch %s accepted=%s abs-correct=%s", i - 1, tostring(aidx), tostring(ch), acc, flag)
            lines = lines + 1
        end
    end
end

--- Every source's total over the library, for F8.
function M.count_layers_report()
    local t = { n = 0, state = 0, pos = 0, col = 0, order = 0, cases = 0,
                with_state = 0, with_pos = 0, with_col = 0 }
    M._cnt_wrong = {}   -- rebuilt by the reads below
    for sid, list in pairs(M._section_to_cases or {}) do
        for _, c in ipairs(list) do
            if c and c:IsValid() then
                local n, ns, np, nc, no, hs, hp, hc, nj = M.count_case_correct(c, sid)
                t.n, t.state, t.pos, t.col, t.order = t.n + n, t.state + ns, t.pos + np, t.col + nc, t.order + no
                t.judged = (t.judged or 0) + (nj or 0)
                t.cases = t.cases + 1
                if hs then t.with_state = t.with_state + 1 end
                if hp then t.with_pos = t.with_pos + 1 end
                if hc then t.with_col = t.with_col + 1 end
            end
        end
    end
    return t
end

--- Which section's bookcase lists each placed book, keyed by the book's full name. One walk of
--- the library, for the diagnostic.
function M.index_placed_books()
    local placed = {}
    for sid, list in pairs(M._section_to_cases or {}) do
        for _, c in ipairs(list) do
            if c and c:IsValid() then
                local pbi = nil; pcall(function() pbi = c.PlacingBookInfo end)
                local n = 0; if pbi then pcall(function() n = #pbi end) end
                for slot = 1, n do
                    local b = nil; pcall(function() b = pbi[slot] end)
                    if b and b:IsValid() then pcall(function() placed[b:GetFullName()] = sid end) end
                end
            end
        end
    end
    return placed
end

--- The game's verdict on a placement, from the hook on the book's Correct(IsAbsCorrect). Not
--- counted from: the case the book sits on is marked for re-reading on the next pass, right or
--- wrong, so a tick follows a placement within half a second.
function M.note_book_verdict(book, is_correct)
    M._verdict_dbg = (M._verdict_dbg or 0) + 1
    if M._verdict_dbg <= 3 then
        log(("[count] Correct(%s) fired (%s)"):format(tostring(is_correct),
            M._check_by_count and "count mode" or "not count mode"))
    end
    if not M._shelf_count then return end
    local name, case = nil, nil
    pcall(function()
        local a = book.AttachedActor
        if a and a:IsValid() then case, name = a, a:GetFullName() end
    end)
    if not name then return end
    -- The game's own answer for this book on this case, kept while the book stays there. The
    -- count prefers it to any rule of ours; a book moved again gets a new verdict.
    local bname = nil
    pcall(function() bname = book:GetFullName() end)
    if bname then
        M._cnt_verdicts = M._cnt_verdicts or {}
        M._cnt_verdicts[bname] = { case = name, ok = (is_correct == true) }
    end
    M._cnt_hot = M._cnt_hot or {}
    M._cnt_hot[name] = { case = case, laps = 2 }
end

--- A bookcase's own change events: CorrectNumUpdated when a placement moves its correct count,
--- BookDetached when a book leaves it. Either marks the case for re-reading on the next pass.
function M.note_case_event(case)
    if not (M._shelf_count and case) then return end
    local name = nil
    pcall(function() if case:IsValid() then name = case:GetFullName() end end)
    if not name then return end
    M._cnt_hot = M._cnt_hot or {}
    M._cnt_hot[name] = { case = case, laps = 2 }
end

--- One pass of the count: the cases a verdict just landed on, then the next dozen of the lap.
--- Fires the ticks when the total moves. Rides the 500ms loop.
function M.count_pulse()
    if not M._shelf_count then return end
    if not (M._gameplay_active and M._apply_safe and M._cases_indexed) or M._flush_in_progress then return end
    if M._cnt_cases and (M._world_epoch or 0) ~= (M._cnt_epoch or 0) then
        M._cnt_cases, M._cnt_by_case, M._cnt_hot, M._cnt_lap_done = nil, nil, nil, false
        M._cnt_wrong, M._cnt_wrong_seen, M._cnt_wrong_said = nil, nil, nil
    end
    local cases, cursor = M._cnt_cases, M._cnt_cursor or 0
    if not cases or cursor >= #cases then
        cases = {}
        local sids = {}
        for sid, list in pairs(M._section_to_cases or {}) do
            for _, c in ipairs(list) do
                cases[#cases + 1] = { sid = sid, case = c }
                pcall(function() sids[c:GetFullName()] = sid end)
            end
        end
        if #cases == 0 then return end
        M._cnt_cases, M._cnt_sid, M._cnt_epoch, cursor = cases, sids, M._world_epoch or 0, 0
        M._cnt_by_case = M._cnt_by_case or {}
    end
    local by_case = M._cnt_by_case
    local function read(c, sid)
        if not (c and c:IsValid()) then return end
        local key = nil
        pcall(function() key = c:GetFullName() end)
        if key then
            if M._cnt_wrong then M._cnt_wrong[key] = nil end   -- an emptied case lists nothing
            by_case[key] = M.count_case_correct(c, sid)
        end
    end
    for name, hot in pairs(M._cnt_hot or {}) do
        local sid = M._cnt_sid and M._cnt_sid[name]
        if sid then read(hot.case, sid) end
        hot.laps = hot.laps - 1
        if hot.laps <= 0 or not sid then M._cnt_hot[name] = nil end
    end
    local stop = math.min(cursor + CNT_CASES, #cases)
    for ci = cursor + 1, stop do read(cases[ci].case, cases[ci].sid) end
    M._cnt_cursor = stop
    local total = 0
    for _, n in pairs(by_case) do total = total + n end
    local moved = total ~= M._count_total
    M._count_total = total
    if stop >= #cases and not M._cnt_lap_done then
        M._cnt_lap_done = true
        moved = true
    end
    if moved then
        M.fire_count_ticks()
        M.fire_book_completion_checks()
    end
    if M._check_by_count then M.notice_uncounted() end
end

--- A shelved book the count leaves out sits there silently: the game flashes it red once,
--- only while it is looked at, and its own counter includes it. A tester spent an hour one
--- book short. Name it on the HUD once it has stayed put ~10s (a book set down for a moment
--- is not flagged), right away for each new one, and once a minute while any remain. One
--- notice covers them all. Counted in 500ms count passes.
local CNT_WRONG_GRACE, CNT_WRONG_REPEAT = 20, 120
function M.notice_uncounted()
    -- A save the checks are held on is not this run's library; say nothing about it.
    local SI = package.loaded["AP/SaveIdentity"]
    if SI and not SI.may_send_checks() then return end
    M._cnt_pass = (M._cnt_pass or 0) + 1
    local pass, seen, now = M._cnt_pass, M._cnt_wrong_seen or {}, {}
    local ready, fresh = {}, nil
    for _, list in pairs(M._cnt_wrong or {}) do
        for _, w in ipairs(list) do
            local s = seen[w.key] or { first = pass }
            now[w.key] = s
            -- A full row out of order already has its own notice; its books wait here unnamed.
            if not (M._mis_flagged and M._mis_flagged[w.aidx]) and pass - s.first >= CNT_WRONG_GRACE then
                if not s.text then
                    s.text = M.uncounted_text(w)
                    log(("[count] %s (slot %d)"):format(s.text, w.slot - 1))
                end
                ready[#ready + 1] = s
                if not s.announced then fresh = fresh or s end
            end
        end
    end
    -- New books are named as they come due, ten seconds apart at most; the rest once a minute.
    local last = M._cnt_wrong_said
    if #ready > 0 and (not last or pass - last >= CNT_WRONG_REPEAT
                       or (fresh and pass - last >= CNT_WRONG_GRACE)) then
        M._cnt_wrong_said = pass
        for _, s in ipairs(ready) do s.announced = true end
        local text = (fresh or ready[1]).text
        if #ready > 1 then text = ("%s (and %d more; F8 lists them)"):format(text, #ready - 1) end
        pcall(function()
            local H = package.loaded["AP/HUD"]
            if H then H.notify(text, 12.0) end
        end)
    end
    for key, s in pairs(seen) do
        if not now[key] and s.text then log("[count] moved: " .. s.text) end
    end
    M._cnt_wrong_seen = now
end

function M.uncounted_text(w)
    local name = ("%s vol %d"):format(M._asset_to_series[w.aidx] or "?", w.ch + 1)
    if w.home then
        return ("Not counted: %s is on a %s shelf; it belongs in %s"):format(name, w.sid, w.home)
    end
    return ("Not counted: %s on %s is in the wrong slot"):format(name, w.sid)
end

--- Fire "Shelved N Books" for every tick the count has reached. check_mode=by_count only.
function M.fire_count_ticks()
    if not M._check_by_count then return 0 end
    local map = M._count_location_map
    if type(map) ~= "table" then return 0 end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end

    -- Nothing fires until every bookcase has been read once: a partial lap only undercounts,
    -- and the sends below are permanent.
    if not M._cnt_lap_done then return 0 end
    local count = M._count_total or 0
    if count ~= M._count_last_logged then
        M._count_last_logged = count
        log(("[count-tick] counting %d books in place on the shelves"):format(count))
    end
    local sent = 0
    for key, loc_id in pairs(map) do
        local n = tonumber(key)
        local lid = tonumber(loc_id)
        if n and lid and count >= n and not M._sent_count_ticks[n] then
            -- Marked only on an accepted send, per send_check's contract: a refusal while
            -- identity is unverified is temporary, and marking through one loses the tick.
            if APClient:send_check(lid) then
                M._sent_count_ticks[n] = true
                sent = sent + 1
                log(("[count-tick] %d books shelved -> loc %d ('Shelved %d Books')")
                    :format(count, lid, n))
            end
        end
    end
    return sent
end

--- Fire "Correctly shelve N books" for every threshold the run has reached.
---
--- BookSanity only; the apworld sends book_completion_map ({ "<threshold>" = location id }) just for
--- that mode and leaves it empty otherwise, so this is inert elsewhere without needing to ask.
---
--- The map is keyed by threshold rather than indexed, so unlike the row version there is no base-id
--- arithmetic to keep aligned with the apworld's ordering.
function M.fire_book_completion_checks()
    if not M._slot_data then return 0 end
    if not M._per_book_checks then return 0 end
    local map = M._slot_data.book_completion_map
    if type(map) ~= "table" then return 0 end
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient.send_check) then return 0 end
    -- Books in place on the shelves, once every bookcase has been read: a partial lap only
    -- undercounts, and these sends are permanent.
    if not M._cnt_lap_done then return 0 end
    local total_books = M._count_total or 0
    if total_books <= 0 then return 0 end

    local sent = 0
    for k, v in pairs(map) do
        local t = tonumber(k)
        local loc_id = tonumber(v)
        if t and loc_id and total_books >= t and not M._sent_book_completions[t] then
            if APClient:send_check(loc_id) then
                M._sent_book_completions[t] = true
                log(("[book-completion] %d books shelved → loc %d ('Correctly shelve %d books')")
                    :format(total_books, loc_id, t))
                sent = sent + 1
            end
        end
    end
    return sent
end

-- ============================================================================
-- Progress sync (level-ups + milestones)
-- ============================================================================

-- Live book-placement counter from a BP hook. Dormant — no registered BP function fired;
-- the widget read below is the real source. Kept in case a pak-side per-book hook is added.
M._books_placed_observed = 0

-- Highest book count seen this session. The widget can DROP when books are removed, but
-- milestones never un-fire. Reset on slot-connect.
M._books_placed_peak = 0

-- Live "books placed" from the HUD widget. Multiple WBP_PlayerInfo_C exist; FindFirstOf
-- returns a stale title-screen one reading 0, so walk FindAllOf and take the max. nil if none.
function M._read_widget_book_count()
    -- The widget list is kept like _first keeps an object: while the world is apply-safe and
    -- unchanged, and only as long as it still yields a count. Listing the widgets walks the
    -- engine's whole object list, and this runs on a timer.
    local ep, gen = M._world_epoch or 0, M._safe_gen or 0
    local kept = M._apply_safe and M._info_kept
    if kept and not (kept.epoch == ep and kept.gen == gen) then kept = nil end
    for attempt = 1, 2 do
        local infos = kept and kept.list or FindAllOf("WBP_PlayerInfo_C")
        if not infos then M._info_kept = nil; return nil end
        local best = -1
        local n = 0
        pcall(function() n = #infos end)
        for i = 1, n do
            local info = infos[i]
            if info and info:IsValid() then
                pcall(function()
                    local t = info.Text_CurrentBookNum
                    if t and t:IsValid() then
                        local s = t:GetText():ToString()
                        local v = tonumber(s)
                        if v and v > best then best = v end
                    end
                end)
            end
        end
        if best >= 0 then
            if not kept and M._apply_safe then M._info_kept = { list = infos, epoch = ep, gen = gen } end
            return best
        end
        M._info_kept = nil
        if not kept then return nil end
        kept = nil                         -- the kept list gave nothing: list the widgets again
    end
    return nil
end

-- Highest level-up location in APClient._sent_checks (server-populated at slot_connect),
-- the cross-session truth for "what level has this slot reached", independent of GameSaveData.
-- Scans the full range (not contiguous-only) so prior-session gaps still give a correct bound.
function M._compute_sent_level_baseline()
    local APClient = package.loaded["AP/APClient"]
    if not (APClient and APClient._sent_checks) then return 0 end
    local max_sent = 0
    for level = 1, AP_MAX_PLAYER_LEVEL do
        if APClient._sent_checks[AP_LOC_LEVEL_FIRST + (level - 1)] then
            max_sent = level
        end
    end
    return max_sent
end

--- The highest level THIS save's own progress justifies, or nil when the save can't be read.
--- _sent_checks lives on the server, so it outlives restarts, reinstalls and deleted saves: a run
--- that starts over on the same slot inherits the old run's level count. Capping the sent floor
--- with this keeps the reconnect case working (an unreadable save still gets the floor) while a
--- restarted run can no longer claim levels it never earned.
function M.save_level_cap()
    local rows, ok = 0, false
    pcall(function()
        local gi = _first("BP_LibrarianGameInstance_C")
            or _first("LibrarianGameInstanceBase")
        if gi and gi:IsValid() then
            local sg = gi.GameSaveData
            if sg and sg:IsValid() then
                rows = tonumber(sg.GameProgressData.CurrentFinishedRowNum) or 0
                ok = true
            end
        end
    end)
    if not ok then return nil end
    -- Read-only stale check: during a New Game these are still the PREVIOUS save's numbers, which
    -- say nothing about this run. Deliberately not save_progress_is_stale() -- that clears
    -- fresh_world as a side effect, and this is only meant to observe.
    local SI = package.loaded["AP/SaveIdentity"]
    if SI and SI.fresh_world and rows > 0 then return nil end
    local lvl = 0
    local player = _first("BP_LibrarianCharacter_C")
    if player and player:IsValid() then
        pcall(function()
            local arr = player.SkillLevelUpRowNum
            local n = 0; pcall(function() n = #arr end)
            for i = 1, math.min(n, AP_MAX_PLAYER_LEVEL) do
                if rows >= (tonumber(arr[i]) or 0) then lvl = i else return end
            end
        end)
    end
    if lvl == 0 and rows > 0 then   -- BP not resolved; same static fallback as the baseline sync
        for i = 1, #XP_CURVE do
            if rows >= XP_CURVE[i] then lvl = i else break end
        end
    end
    return lvl
end

-- Bump _levels_reached and send the level-up check. Called from main.lua's OnLevelUp hook,
-- one per in-game level-up. Self-heals from _sent_checks BEFORE incrementing: else after a
-- reload (_levels_reached=0) every OnLevelUp re-queues an already-deduped level and lags forever.
function M.on_level_up_event()
    if not M._slot_data then return end
    -- Only fire in gameplay (guards a stale callback claiming a level during a title save flush).
    if not M._gameplay_active then return end
    if M._levels_reached >= AP_MAX_PLAYER_LEVEL then return end

    local sent_level = M._compute_sent_level_baseline()
    -- Cap the server floor at what this save supports. Without it, a player who reached level 10,
    -- lost the save and started over levels up once and sends level 11 instead of their own first.
    local lvl_cap = M.save_level_cap()
    if lvl_cap and sent_level > lvl_cap then
        log(("[progress] level-up event: sent floor %d exceeds this save's level (%d) → capping (restarted run?)"):format(
            sent_level, lvl_cap))
        sent_level = lvl_cap
    end
    if sent_level > M._levels_reached then
        log(("[progress] level-up event: catch-up _levels_reached %d → %d (server's _sent_checks reflects prior-session levels)"):format(
            M._levels_reached, sent_level))
        M._levels_reached = sent_level
    end

    M._levels_reached = M._levels_reached + 1
    local loc = AP_LOC_LEVEL_FIRST + (M._levels_reached - 1)

    -- Calibration diagnostic: log row count + XP-curve prediction at level-up time to check
    -- whether XP_CURVE matches the game's actual level-up rows. CurrentFinishedRowNum may lag 1.
    pcall(function()
        local gi = _first("BP_LibrarianGameInstance_C") or _first("LibrarianGameInstanceBase")
        if not (gi and gi:IsValid()) then return end
        local sg = gi.GameSaveData
        if not (sg and sg:IsValid()) then return end
        local rf = tonumber(sg.GameProgressData.CurrentFinishedRowNum) or -1
        local xp_pred = 0
        local player = _first("BP_LibrarianCharacter_C")
        if player and player:IsValid() then
            pcall(function()
                local arr = player.SkillLevelUpRowNum
                local n = 0; pcall(function() n = #arr end)
                for i = 1, math.min(n, AP_MAX_PLAYER_LEVEL) do
                    local needed = tonumber(arr[i]) or 0
                    if rf >= needed then xp_pred = i else return end
                end
            end)
        end
        log(("[calibration] OnLevelUp fired: _levels_reached=%d (just incremented), rows_finished=%d (may lag 1), xp_curve predicts Level %d"):format(
            M._levels_reached, rf, xp_pred))
    end)

    log(("[progress] level-up event: Reached Level %d → loc %d"):format(
        M._levels_reached, loc))
    local APClient = package.loaded["AP/APClient"]
    if APClient and APClient.send_check and not APClient:send_check(loc) then
        -- Refused (identity not yet verified): step back, so the catch-up in sync_progress_state
        -- sends this level once checks are allowed.
        M._levels_reached = M._levels_reached - 1
    end
end

-- Reads GameSaveData + the player's XP curve to: (one-time at baseline) catch up
-- _levels_reached to the saved level; (every call) sync milestone checks from book count.
function M.sync_progress_state()
    if not M._slot_data then return 0, 0 end

    -- Never sync outside gameplay: a bad-timing fire mid-transition to title can read the
    -- WRONG save slot and flood milestone checks.
    if not M._gameplay_active then return 0, 0 end
    if not M._apply_safe then return 0, 0 end

    -- Book count source: HUD widget Text_CurrentBookNum (InsertedBookNum is the fallback).
    -- Track peak — a crossed threshold stays crossed even if books are later removed.
    -- Save-slot guard: only read GameSaveData when SaveGameName is our AP slot (Sav_AP_*);
    -- mid-transition to title it can revert to the default "Sav", which may already have
    -- books=3072 and blow past every milestone.
    -- Split the chained property reads into validated steps: an autosave can reallocate
    -- GameProgressData while sg:IsValid() still passes, AVing the chained read.
    local current_slot = nil
    pcall(function()
        local gi = _first("BP_LibrarianGameInstance_C") or _first("LibrarianGameInstanceBase")
        if gi and gi:IsValid() then
            local sgn
            pcall(function() sgn = gi.SaveGameName end)
            if sgn then
                pcall(function() current_slot = sgn:ToString() end)
            end
        end
    end)
    local is_ap_slot = current_slot and current_slot:find("^Sav_AP_") ~= nil

    local rows_finished = 0
    local books_placed_save = 0
    if is_ap_slot then
        pcall(function()
            local gi = _first("BP_LibrarianGameInstance_C") or _first("LibrarianGameInstanceBase")
            if gi and gi:IsValid() then
                local sg
                pcall(function() sg = gi.GameSaveData end)
                if sg and sg:IsValid() then
                    -- Capture GameProgressData once and verify before reading fields (a
                    -- concurrent autosave reallocating it would AV the chained read).
                    local gpd
                    pcall(function() gpd = sg.GameProgressData end)
                    if gpd then
                        pcall(function() rows_finished     = tonumber(gpd.CurrentFinishedRowNum) or 0 end)
                        pcall(function() books_placed_save = tonumber(gpd.InsertedBookNum) or 0 end)
                    end
                end
            end
        end)
    else
        -- Log once per distinct non-AP slot (no spam); don't trust GameSaveData here.
        if M._last_skipped_save_slot ~= current_slot then
            M._last_skipped_save_slot = current_slot
            log(("[progress] skipping GameSaveData read — current slot %q is not our AP slot"):format(
                tostring(current_slot)))
        end
    end
    -- The is_ap_slot test above only proves the save NAME is ours; on a New Game the name is set
    -- before the previous run's contents are cleared, so it passes while the data is still stale.
    -- That is the gap this closes: 44 level-ups and 52 row thresholds were sent from a save the
    -- new run had never played.
    if M.save_progress_is_stale(rows_finished) then
        rows_finished, books_placed_save = 0, 0
    end
    rows_finished = M.rows_finished_floor(rows_finished)
    local books_placed_widget = M._read_widget_book_count() or 0
    local books_placed_current = math.max(books_placed_save, books_placed_widget,
                                          M._books_placed_observed or 0)
    if books_placed_current > (M._books_placed_peak or 0) then
        M._books_placed_peak = books_placed_current
    end
    local books_placed = M._books_placed_peak or 0

    -- Current level from the player's XP curve. SkillLevelUpRowNum values are CUMULATIVE
    -- thresholds: Level N at rows >= arr[N] (Level 45 = 254 rows; a sum interpretation
    -- gives an unreachable 3500+).
    local current_level = 0
    do
        local player = _first("BP_LibrarianCharacter_C")
        if player and player:IsValid() then
            -- Split the array fetch from iteration (a reallocation between would AV arr[i]).
            local arr
            pcall(function() arr = player.SkillLevelUpRowNum end)
            if arr then
                pcall(function()
                    local n = 0; pcall(function() n = #arr end)
                    for i = 1, math.min(n, AP_MAX_PLAYER_LEVEL) do
                        local needed
                        pcall(function() needed = tonumber(arr[i]) or 0 end)
                        if needed == nil then break end
                        if rows_finished >= needed then
                            current_level = i
                        else
                            return
                        end
                    end
                end)
            end
        end
    end

    -- Level-up baseline lives in run_baseline_sync; here just raise _levels_reached back up
    -- if it ever regresses below the XP-curve level or the server's sent floor.
    local levels_sent = 0
    if not M._level_baseline_done then
        log(("[progress] baseline rows=%d current_level=%d (sync delegated to run_baseline_sync)"):format(
            rows_finished, current_level))
        M._level_baseline_done = true
    end
    local sent_level_floor = M._compute_sent_level_baseline()
    -- current_level is this save's own row-derived level; the server floor may stand in for a save
    -- we couldn't read, but must never exceed what the save justifies. See save_level_cap.
    local lvl_cap = M.save_level_cap()
    if lvl_cap and sent_level_floor > lvl_cap then sent_level_floor = lvl_cap end
    local floor_level = math.max(current_level, sent_level_floor)
    if floor_level > M._levels_reached then
        local prev_levels_reached = M._levels_reached
        log(("[progress] sync catch-up: _levels_reached %d → %d (xp=%d sent=%d) — firing send_check for missed levels"):format(
            prev_levels_reached, floor_level, current_level, sent_level_floor))
        -- Fire send_check for every level in the catch-up range, else the counter advances
        -- but skipped levels never transmit (send_check dedupes, so re-firing is a no-op).
        -- The counter only advances once every send is accepted: advancing past a refusal would
        -- close this branch and the levels would never be retried.
        local APClient = package.loaded["AP/APClient"]
        if APClient and APClient.send_check then
            local all_sent = true
            for level = 1, floor_level do
                if not APClient:send_check(AP_LOC_LEVEL_FIRST + (level - 1)) then all_sent = false end
            end
            if all_sent then
                M._levels_reached = floor_level
                levels_sent = floor_level - prev_levels_reached
            end
        end
    end

    -- Send milestone checks for crossed thresholds (ordinal-indexed book counts from slot_data).
    local milestones_sent = 0
    local thresholds = M._slot_data.milestone_thresholds or {}
    for i, threshold in ipairs(thresholds) do
        if books_placed >= threshold and not M._milestones_sent[threshold] then
            local loc = AP_LOC_MILESTONE_FIRST + (i - 1)
            local APClient = package.loaded["AP/APClient"]
            -- Marked only on an accepted send: a milestone never re-fires, so recording one that
            -- the identity gate refused would lose it for good.
            if APClient and APClient.send_check and APClient:send_check(loc) then
                M._milestones_sent[threshold] = true
                log(("[progress] milestone: %d books placed (have %d) → loc %d"):format(
                    threshold, books_placed, loc))
                milestones_sent = milestones_sent + 1
            end
        end
    end

    return levels_sent, milestones_sent
end

-- ============================================================================
-- Apply: Skills
-- ============================================================================

-- EUpgradeAbility index → AP item name, to baseline the applied counter from saved levels.
local SKILL_ITEM_BY_ABILITY_IDX = {
    [3] = "Progressive Shelf Guide",     -- ShowMatchingShelf
    [5] = "Progressive Sort",            -- SortBooks
    [6] = "Progressive Auto-Shelving",   -- AutoShelve
    [7] = "Progressive Insight",         -- ShowSameTypeBook
    [8] = "Progressive Assemble",        -- GrabSameTypeBook
}

-- Return the save's SkillData TArray + which field it came from + entry count, preferring
-- whichever V-version has data. The game migrated to PlayerExtraDataV1; legacy PlayerExtraData
-- reads EMPTY on current builds, which zeroed the baseline and re-applied skills every load.
function M._read_save_skill_data(sg)
    if not (sg and sg:IsValid()) then return nil, nil, 0 end
    local v1; pcall(function() v1 = sg.PlayerExtraDataV1.SkillData end)
    local c1 = 0; if v1 then pcall(function() c1 = #v1 end) end
    local v0; pcall(function() v0 = sg.PlayerExtraData.SkillData end)
    local c0 = 0; if v0 then pcall(function() c0 = #v0 end) end
    if not M._skill_src_logged then
        M._skill_src_logged = true
        log(("[skill-baseline] SkillData counts: PlayerExtraDataV1=%d PlayerExtraData(legacy)=%d"):format(c1, c0))
    end
    if c1 > 0 then return v1, "PlayerExtraDataV1", c1 end
    if c0 > 0 then return v0, "PlayerExtraData", c0 end
    if v1 then return v1, "PlayerExtraDataV1", 0 end
    if v0 then return v0, "PlayerExtraData", 0 end
    return nil, nil, 0
end

--- Seed _applied_skill_counts from the save's SkillData (each CurrentLevel = applied count)
--- so AP's reconnect re-dump doesn't re-bump skills already at level. Also refreshes the HUD.
function M._init_applied_skill_counts_from_save()
    M._applied_skill_counts = {}
    -- A New Game world starts every skill at zero, but GameSaveData still holds the previous
    -- session's save when it settles. Seeding from that made every incoming Progressive item
    -- no-op against `applied >= target`, so the player was granted skills they never received.
    local SI = package.loaded["AP/SaveIdentity"]
    if SI and SI.fresh_world then
        log("[skill-baseline] fresh New Game — skills start at zero, not reading the save")
        return
    end
    local gi = _first("BP_LibrarianGameInstance_C")
        or _first("LibrarianGameInstanceBase")
    if not gi or not gi:IsValid() then
        log("[skill-baseline] no GameInstance — skipping init")
        return
    end
    local sg
    pcall(function() sg = gi.GameSaveData end)
    if not sg or not sg:IsValid() then
        log("[skill-baseline] no GameSaveData — skipping init")
        return
    end
    local skill_data, src, n = M._read_save_skill_data(sg)
    if not skill_data then
        log("[skill-baseline] no SkillData (PlayerExtraDataV1 or legacy) — skipping init")
        return
    end
    log(("[skill-baseline] using %s.SkillData (%d entries)"):format(tostring(src), n))
    for i = 1, n do
        local entry
        pcall(function() entry = skill_data[i] end)
        if entry then
            local lvl = 0
            pcall(function() lvl = tonumber(entry.CurrentLevel) or 0 end)
            local ability_idx = i - 1  -- 1-based array → 0-based enum
            local item_name = SKILL_ITEM_BY_ABILITY_IDX[ability_idx]
            if item_name and lvl > 0 then
                M._applied_skill_counts[item_name] = lvl
                log(("[skill-baseline] %s = level %d (idx=%d)"):format(item_name, lvl, ability_idx))
            end
        end
    end

    -- HUD refresh via our BP (ModActor_C): direct UpdateSkill from Lua AVs (the BP graph
    -- derefs SkillObject internals Lua leaves inconsistent); the BP event keeps it in engine context.
    M._refresh_hud_from_save()
end

--- Refresh HUD ability icons from save-side levels via our BP's RefreshSkillIcon (every
--- skill at level > 0, including non-AP ones). Requires LibrarianAPHUDFix.pak; no-ops with
--- a warning if the BP isn't loaded (only the on-screen icon row is missing).
function M._refresh_hud_from_save()
    local mod_actor = FindFirstOf("ModActor_C")
    if not mod_actor or not mod_actor:IsValid() then
        log("[hud-refresh] no ModActor_C — LibrarianAPHUDFix.pak not loaded")
        return
    end

    local player_info = FindFirstOf("WBP_PlayerInfo_C")
    if not player_info or not player_info:IsValid() then
        log("[hud-refresh] no WBP_PlayerInfo_C — HUD not yet built")
        return
    end

    local gi = _first("BP_LibrarianGameInstance_C")
        or _first("LibrarianGameInstanceBase")
    if not gi or not gi:IsValid() then return end
    local sg
    pcall(function() sg = gi.GameSaveData end)
    if not sg or not sg:IsValid() then return end
    local skill_data = M._read_save_skill_data(sg)
    if not skill_data then return end

    local n = 0
    pcall(function() n = #skill_data end)

    local refreshed, failed = 0, 0
    -- Refresh all icons EXCEPT bags: UpgradeBag (1) / UpgradeBag2 (2) re-apply the bag-level
    -- increment via RefreshSkillIcon's BP graph, double-bumping capacity on reload (15→20).
    -- Bags restore naturally from save; other icons are refreshed here or stay empty until use.
    local SKIP_INDICES = { [1]=true, [2]=true }
    for i = 1, n do
        local entry
        pcall(function() entry = skill_data[i] end)
        if entry then
            local lvl = 0
            pcall(function() lvl = tonumber(entry.CurrentLevel) or 0 end)
            local ability_idx = i - 1  -- 1-based array → 0-based enum
            if lvl > 0 and ability_idx >= 0 and ability_idx <= 8 and not SKIP_INDICES[ability_idx] then
                -- left=-1, not 0: 0 crashes the UpdateSkill BP path; -1 = "no banked points
                -- credited" (correct for a load refresh), 0 = "0 just spent" → desync.
                local ok, err = pcall(function()
                    mod_actor:RefreshSkillIcon(player_info, ability_idx, lvl, -1)
                end)
                if ok then
                    refreshed = refreshed + 1
                else
                    failed = failed + 1
                    log(("[hud-refresh] FAILED idx=%d lvl=%d: %s"):format(
                        ability_idx, lvl, tostring(err)))
                end
            end
        end
    end
    log(("[hud-refresh] refreshed %d icons (%d failed)"):format(refreshed, failed))
end

function M._apply_skill(name)
    local idx = SKILL_ITEM_TO_ABILITY[name]
    if not idx then return end

    -- Gate on apply_safe: right after Continue, UpgradePlayer can land before the world is
    -- wired and the BP silently drops it. Queue until set_apply_safe drains us.
    if not M._gameplay_active or not M._apply_safe then
        log(("queued (not yet apply-safe): %s"):format(name))
        M._pending_skill_grants[#M._pending_skill_grants + 1] = name
        return
    end

    -- Counter-based skip: only bump if applied < received. The counter is seeded from save
    -- at apply-safe, so the reconnect re-dump doesn't double-bump skills already at level.
    -- Interchange: Progressive AND Mastery both level the skill. Drive the native level toward the
    -- combined count, capped at the native max so UpgradePlayer never no-ops past the cap (which
    -- would run the applied counter past the save-capped level and desync on reconnect).
    local xc      = SKILL_INTERCHANGE[name]
    local mastery = (xc and (M._received_counts[xc.mastery] or 0)) or 0
    local native_max = (xc and xc.max) or (M._received_counts[name] or 0)
    local target  = math.min((M._received_counts[name] or 0) + mastery, native_max)
    local applied = M._applied_skill_counts[name] or 0
    if applied >= target then
        return
    end

    local player = _first("BP_LibrarianCharacter_C")
    if not player or not player:IsValid() then
        log(("requeuing %s — no player yet"):format(name))
        M._pending_skill_grants[#M._pending_skill_grants + 1] = name
        return
    end

    M._ap_grant = true
    local ok, err = pcall(function() player:UpgradePlayer(idx) end)
    M._ap_grant = false
    if ok then
        M._applied_skill_counts[name] = applied + 1
        log(("Granted skill: %s (UpgradeAbility=%d, applied %d/%d)"):format(
            name, idx, M._applied_skill_counts[name], target))
    else
        log(("Skill grant FAILED: %s — %s"):format(name, tostring(err)))
    end
end

--- Periodic skill resync: if _applied_skill_counts lags _received_counts, retry the missing
--- levels via _apply_skill. Trusts _applied_skill_counts, NOT save's SkillData (which reads 0
--- between save events — comparing against it once over-granted every skill to level 10).
--- Conservative: only ever applies up to the received count.
function M.resync_skill_state()
    if not M._gameplay_active or not M._apply_safe then return 0 end
    if not M._slot_data then return 0 end

    local retried_total = 0
    for item_name, ability_idx in pairs(SKILL_ITEM_TO_ABILITY) do
        -- Combined Progressive + Mastery target (capped at native max), matching _apply_skill.
        local xc = SKILL_INTERCHANGE[item_name]
        local mastery = (xc and (M._received_counts[xc.mastery] or 0)) or 0
        local native_max = (xc and xc.max) or (M._received_counts[item_name] or 0)
        local target = math.min((M._received_counts[item_name] or 0) + mastery, native_max)
        local applied = M._applied_skill_counts[item_name] or 0
        if target > applied then
            local missing = target - applied
            log(("[skill-resync] %s (ability=%d): applied=%d target=%d → re-applying %d"):format(
                item_name, ability_idx, applied, target, missing))
            for _ = 1, missing do
                M._apply_skill(item_name)
            end
            retried_total = retried_total + missing
        end
    end
    return retried_total
end

local function _alen(a)
    local n = 0
    if a then pcall(function() n = #a end) end
    return n
end

-- Who sent each trap, by item index, set by main.lua when the item arrives.
M._trap_from = {}

--- The "Received ... Trap" notice, shown when a trap is first acted on (never for a replay after a
--- reconnect, which the fired-floor drops first). The item's own popup is silent for traps, so this
--- is the one notice, and it shows whoever sent the item (the server's /send included).
function M._trap_notice(kind, arg, index)
    local name = (kind == "Fatigue") and ((arg and (tostring(arg) .. " ") or "") .. "Fatigue Trap") or (kind .. " Trap")
    local from = M._trap_from[index]
    M._trap_from[index] = nil
    local text = "Received " .. name
    if from and from ~= "" then text = text .. " from " .. from end
    local H = package.loaded["AP/HUD"]
    if H and H.notify then pcall(H.notify, text) end
end

-- Fire a fatigue trap if its item index is above the fired-floor, then raise the floor both
-- locally and in server storage so the same trap can never fire again.
local function _maybe_fire_fatigue(skill, index)
    local floor = M._fatigue_floor or -1
    if index <= floor then
        log(("[fatigue] %s idx=%d already fired (floor=%d); skipping"):format(skill, index, floor))
        return
    end
    if index > floor then M._fatigue_floor = index end
    if M._fatigue_persist then pcall(M._fatigue_persist, index) end
    M._trap_notice("Fatigue", skill, index)
    local dur = FATIGUE_DURATION
    M._fatigue_active[skill] = (M._fatigue_active[skill] or 0) + dur
    log(("[fatigue] %s hit for %ds (idx=%d, total %ds)"):format(
        skill, dur, index, M._fatigue_active[skill]))
end

-- The trap module, loaded on first use; nil if it cannot load, which drops traps rather than
-- breaking item handling.
local function _traps()
    if M._traps_mod == nil then
        local ok, t = pcall(require, "AP/Traps")
        M._traps_mod = (ok and type(t) == "table") and t or false
    end
    return M._traps_mod or nil
end

--- A function(book) -> true when the mod treats that book as unwarded (earned and its case open
--- where that matters), false when warded, nil when unreadable. Reads the state the ward flush
--- itself reads, never the live collision flags, which lag the flush after a load or an unlock.
--- The sets are the ones current when the checker is made, so one checker gives one consistent
--- answer for the length of a trap. A book with no series, or no readable chapter, counts as warded.
function M.unwarded_checker()
    local uw, co = M._unwarded_snapshot or {}, M._case_open_snapshot
    return function(book)
        local aidx = _book_valid_asset_idx(book)
        if aidx == nil then return nil end
        local series = M._asset_to_series[aidx]
        if not series then return false end
        local ch = nil
        if M._per_book_unlocks and not uw[series] then
            local ok, c = pcall(M._book_chapter, book)
            if ok then ch = c end
        end
        return M.book_rule(series, ch, uw, co) == true
    end
end

--- True once the ward flush has run for this world.
function M.ward_applied()
    return not M._flush_in_progress
        and (next(M._books_warded) ~= nil or next(M._last_applied_series_unlocked or {}) ~= nil)
end

--- True while a Veil holds this book hidden. The ward paths ask before they show a book.
function M._veil_has(book)
    local t = _traps()
    return t ~= nil and t.has(book)
end

--- Called four times a second by main.lua: the traps' own clock.
function M.traps_tick()
    local t = _traps()
    if t then t.tick(M) end
end

--- A new connection: traps waiting on the old one are dropped, a running Veil is wound up.
function M._traps_reset()
    local t = M._traps_mod
    if t then t.reset() end
end

--- "Floor Shuffle Trap" -> kind; "Sort Fatigue Trap" -> "Fatigue", "Sort"; not a trap -> nil.
function M.trap_kind(item_name)
    local t = _traps()
    if not t then return nil end
    return t.kind_of(item_name)
end

-- Fire one trap, once per item index: the floor test and the raise to it are shared by every kind.
-- Fatigue is a timer in this file; the rest run in Traps.lua.
local function _fire_trap(kind, arg, index)
    if kind == "Fatigue" then return _maybe_fire_fatigue(arg, index) end
    local floor = M._fatigue_floor or -1
    if index <= floor then
        log(("[traps] %s idx=%d already fired (floor=%d); skipping"):format(kind, index, floor))
        return
    end
    if index > floor then M._fatigue_floor = index end
    if M._fatigue_persist then pcall(M._fatigue_persist, index) end
    M._trap_notice(kind, arg, index)
    local t = _traps()
    if t then t.run(M, kind, arg, index) end
end

--- Called by main.lua when the fired-floor arrives from server storage. Drains any traps that
--- queued up while the floor was unknown.
function M.set_fatigue_floor(value)
    M._fatigue_floor = tonumber(value) or -1
    log(("[fatigue] fired-floor = %d (%d trap(s) waiting)"):format(
        M._fatigue_floor, #M._fatigue_pending))
    local pending = M._fatigue_pending
    M._fatigue_pending = {}
    for _, p in ipairs(pending) do _fire_trap(p.kind or "Fatigue", p.arg or p.skill, p.index) end
end

--- Called by main.lua for each received trap item (Fatigue, Floor Shuffle, Veil, ...). Held until the fired-floor is
--- known so a reconnect's item re-dump can't replay old traps.
function M.on_trap_received(kind, arg, index)
    if M._fatigue_floor == nil then
        M._fatigue_pending[#M._fatigue_pending + 1] = { kind = kind, arg = arg, index = index }
        return
    end
    _fire_trap(kind, arg, index)
end
function M.on_fatigue_received(skill, index) return M.on_trap_received("Fatigue", skill, index) end

-- Write each captured skill's arrays back to the game's own values. Used when a slot with the
-- tuning system off inherits arrays a previous slot left modified (mid-gameplay reconnect keeps
-- the same skill objects, so a world reload won't do it for us).
function M._restore_attune_base()
    if not M._attune_base then return end
    for _, cfg in ipairs(ATTUNE_SKILLS) do
        local base = M._attune_base[cfg.cls]
        if base then
            local so = _first(cfg.cls)
            if so and so:IsValid() then
                pcall(function()
                    local cd = so.CoolDownTimePreLevel
                    for i = 1, math.min(_alen(cd), #base.cd) do cd[i] = base.cd[i] end
                end)
                if cfg.active and base.at then
                    pcall(function()
                        local at = so.ActiveTimePreLevel
                        for i = 1, math.min(_alen(at), #base.at) do at[i] = base.at[i] end
                    end)
                end
            end
        end
    end
end

-- Skill-tuning pass: writes Attunement extensions for maxed skills and ticks down any running
-- Fatigue debuffs (elapsed = seconds since the last pass, i.e. the caller's loop interval, so
-- debuff time only burns during gameplay). Below the real max we write back the game's own
-- values -- normal progression is untouched. A fatigued skill is debuffed at ANY level.
-- Re-runs every maintenance pass so it survives level-ups and reloads.
function M.apply_attunement(elapsed)
    if not (M._gameplay_active and M._apply_safe and M._slot_data) then return end
    local enabled = (tonumber(M._slot_data.attunement) or 0) ~= 0

    -- Tick debuffs down every pass, even on a slot with the system off, so switching away can't
    -- freeze one mid-effect.
    for skill, left in pairs(M._fatigue_active) do
        local remaining = left - (tonumber(elapsed) or 0)
        if remaining > 0 then
            M._fatigue_active[skill] = remaining
        else
            M._fatigue_active[skill] = nil
            log(("[fatigue] %s recovered"):format(skill))
        end
    end

    if not enabled then
        -- A slot without the tuning system carries no debuffs; if a prior slot left the arrays
        -- modified, put the game's values back once, then there's nothing more to maintain.
        M._fatigue_active = {}
        if M._attune_dirty then
            M._restore_attune_base()
            M._attune_dirty = false
            M._attune_log_state = {}
        end
        return
    end

    M._attune_base = M._attune_base or {}
    M._attune_log_state = M._attune_log_state or {}
    local any_mod = false
    for _, cfg in ipairs(ATTUNE_SKILLS) do
        local so = _first(cfg.cls)
        if so and so:IsValid() then
            local fatigued = (M._fatigue_active[cfg.name] or 0) > 0
            -- Capture the game's default arrays once. Skip while fatigued so a mod hot-reload
            -- mid-debuff can't record the multiplied values as "base" -- wait for it to recover.
            local base = M._attune_base[cfg.cls]
            if not base and not fatigued then
                base = { cd = {}, at = {} }
                pcall(function()
                    local a = so.CoolDownTimePreLevel
                    for i = 1, _alen(a) do base.cd[i] = tonumber(a[i]) end
                end)
                if cfg.active then
                    pcall(function()
                        local a = so.ActiveTimePreLevel
                        for i = 1, _alen(a) do base.at[i] = tonumber(a[i]) end
                    end)
                end
                M._attune_base[cfg.cls] = base
            end
            local max_level = base and #base.cd or 0
            if max_level > 0 then
                local real_level = M._applied_skill_counts[cfg.prog] or 0
                -- Interchange: steps past the native max = (Progressive + Mastery) - max_level.
                -- Native levels are driven by _apply_skill/resync; here we only retune the top
                -- cooldown/active slot for each level beyond max (curve steps 1..#cd).
                local total = (M._received_counts[cfg.prog] or 0)
                    + (M._received_counts[cfg.name .. " Mastery"] or 0)
                local steps = total - max_level
                if steps < 0 then steps = 0 end
                if steps > #cfg.cd then steps = #cfg.cd end
                if real_level < max_level then steps = 0 end
                if steps > 0 or fatigued then any_mod = true end
                -- The game reads the current level's entry, so attunement only needs the top
                -- slot; fatigue multiplies every level so it bites wherever the player is.
                pcall(function()
                    local cd = so.CoolDownTimePreLevel
                    for i = 1, math.min(_alen(cd), max_level) do
                        local v = base.cd[i]
                        if steps > 0 and i == max_level then v = cfg.cd[steps] end
                        if fatigued then v = base.cd[i] * FATIGUE_CD_MULT end
                        cd[i] = v
                    end
                end)
                if cfg.active then
                    pcall(function()
                        local at = so.ActiveTimePreLevel
                        for i = 1, math.min(_alen(at), #base.at) do
                            local v = base.at[i]
                            if steps > 0 and cfg.at and i == #base.at then v = cfg.at[steps] end
                            if fatigued then v = math.max(1.0, base.at[i] * FATIGUE_AT_MULT) end
                            at[i] = v
                        end
                    end)
                end
                -- Log once per state change, not per pass.
                local state = ("%d|%s"):format(steps, fatigued and "F" or "-")
                if M._attune_log_state[cfg.name] ~= state then
                    M._attune_log_state[cfg.name] = state
                    if steps > 0 or fatigued then
                        log(("[attune] %s: level=%d/%d steps=%d fatigued=%s"):format(
                            cfg.name, real_level, max_level, steps, tostring(fatigued)))
                    end
                end
            end
        end
    end
    M._attune_dirty = any_mod
end

-- Book capacity: the two bag grants add +2 (UpgradeBag) and +3 (UpgradeBag2) to the carry max.
-- The game saves capacity only up to 15, so the surplus is rebuilt each load -- but rather than
-- guess how much was restored, apply_bag_capacity reads the LIVE max (captured from the game's
-- SetHandingMaxNum via a main.lua hook) and grants up to the target. "value" is the grant's +N;
-- ability 1 (+2) is used for the fill, ability 2 (+3) only to land an odd remainder exactly.
local BAG_ITEMS = {
    { item = "+2 Book Capacity", value = 2 },
    { item = "+3 Book Capacity", value = 3 },
}

-- True if the player has checked that chest's location -- this session, or per the server's
-- authoritative checked set after a reconnect. Both chests grabbed => carry capacity is 15.
local function _bag_chest_grabbed(loc)
    local ap = package.loaded["AP/APClient"]
    if not ap then return false end
    if ap._sent_checks and ap._sent_checks[loc] then return true end
    local checked
    pcall(function()
        if ap._client and ap._client.get_checked_locations then
            checked = ap._client:get_checked_locations()
        end
    end)
    local hit = false
    if checked then
        pcall(function()
            for _, l in ipairs(checked) do if tonumber(l) == loc then hit = true; break end end
        end)
    end
    return hit
end

-- Grant book capacity up to what the player's "+N Book Capacity" items (and grabbed chests) call
-- for. Reads the live carry max and grants up to target -- idempotent: on reload capacity restores
-- to <=15, we read that and fill the rest; a mid-session chest grab shrinks the gap, never
-- overshoots. Grabbing a chest (its AP check) adds that chest's +N on top of the items.
function M.apply_bag_capacity()
    if not (M._gameplay_active and M._apply_safe and M._slot_data) then return end
    if (tonumber(M._slot_data.bag_capacity) or 0) == 0 then return end

    -- Both chests, before anything is granted.
    --
    -- KNOWN: these chest ids are duplicated in main.lua (AP_LOC_CHEST_*) and Locations.py -- AP ids
    -- are frozen so they won't drift on their own, but keep the three in sync by hand.
    --
    -- This used to guard only the bootstrap below, which the live-max hook walked straight past:
    -- grabbing ONE chest fires SetHandingMaxNum, so _bag_live_max stopped being nil and the fill
    -- ran from a baseline that already held that chest's bonus. The surplus activated a chest
    -- early, and the second chest then stacked on top of an already-filled bar -- 27 where 25 was
    -- right, until a reload rebuilt it from the correct 15.
    if not (_bag_chest_grabbed(1910622) and _bag_chest_grabbed(1910623)) then
        if not M._bag_gate_logged then
            M._bag_gate_logged = true
            log("[bag] surplus parked -- both chests must be checked first")
        end
        return
    end
    M._bag_gate_logged = nil

    -- Bootstrap the live max: SetHandingMaxNum only fires on a CHANGE, so on a plain load we have
    -- no value. Both chests are in by here, so capacity is exactly 15 -- the fill's first grant
    -- fires the hook and the real value takes over.
    if M._bag_live_max == nil then
        M._bag_live_max = 15
        log("[bag] bootstrapped live=15 (both chests grabbed)")
    end
    local player = _first("BP_LibrarianCharacter_C")
    if not player or not player:IsValid() then return end
    local target = 15   -- base 10 + both chests (Azure +2, Golden +3)
    for _, cfg in ipairs(BAG_ITEMS) do
        target = target + cfg.value * (M._received_counts[cfg.item] or 0)
    end
    -- Fill up to target. The hook updates M._bag_live_max synchronously after each grant, so we
    -- read it back and stop the instant it reaches target (only ever adding).
    local guard = 0
    while (M._bag_live_max or 0) < target and guard < 60 do
        local gap = target - M._bag_live_max
        local ability = (gap == 3) and 2 or 1   -- +2 normally; +3 to land an odd gap of 3 exactly
        local prev = M._bag_live_max
        M._ap_grant = true
        pcall(function() player:UpgradePlayer(ability) end)
        M._ap_grant = false
        guard = guard + 1
        if (M._bag_live_max or 0) <= prev then break end   -- grant didn't take; stop
    end
    if M._bag_logged_target ~= target then
        M._bag_logged_target = target
        log(("[bag] target=%d live=%s"):format(target, tostring(M._bag_live_max)))
    end
end

--- Put books the game orphaned on load back into the bag.
---
--- The game persists carry capacity only up to 15, so a save taken while holding more restores a
--- 15-slot bag holding all of them. The surplus ends up attached to the player but absent from
--- Items: it follows the player around, cannot be dropped, and cannot be shelved.
---
--- Recovering is preferable to preventing. Capacity is rebuilt a moment after the world settles,
--- so the bag can hold them again by the time this runs -- and the alternative, dropping the
--- surplus before every save, would take books out of the player's hands on each autosave.
---
--- Runs only once capacity has reached its target, and only while the count is genuinely over what
--- the game restored: re-adding while the bag still reads 15 would be re-orphaned immediately.
function M.recover_orphaned_bag_books()
    if not _diag_on("BAG_ORPHAN_RECOVERY") then return end
    if not (M._gameplay_active and M._apply_safe) then return end
    if M._bag_orphans_done then return end
    -- Capacity has to be back up first, or the bag has nowhere to put them.
    if not M._bag_live_max or (M._bag_logged_target and M._bag_live_max < M._bag_logged_target) then
        return
    end

    local player = _first("BP_LibrarianCharacter_C")
    if not (player and player:IsValid()) then return end
    local bag
    pcall(function() bag = player.ItemBagComponent end)
    if not (bag and bag:IsValid()) then return end

    -- Address set of what the bag already holds; orphans are attached books absent from it.
    local held, n_held = {}, 0
    pcall(function()
        local items = bag.Items
        local n = 0
        if items then pcall(function() n = #items end) end
        for i = 1, math.min(n, 64) do
            local it = items[i]
            if it and it:IsValid() then
                local a; pcall(function() a = it:GetAddress() end)
                if a then held[a] = true; n_held = n_held + 1 end
            end
        end
    end)

    local orphans = {}
    pcall(function()
        local books = FindAllOf("BP_GrabbingBook_C")
        local n = 0
        if books then pcall(function() n = #books end) end
        for i = 1, math.min(n, 8000) do
            local b = books[i]
            local alive = false
            pcall(function() alive = b and b:IsValid() end)
            if alive then
                local parent
                pcall(function() parent = b:GetAttachParentActor() end)
                if parent and parent:IsValid() then
                    local pa, ba
                    pcall(function() pa = parent:GetAddress() end)
                    pcall(function() ba = b:GetAddress() end)
                    local player_addr
                    pcall(function() player_addr = player:GetAddress() end)
                    if pa and player_addr and pa == player_addr and ba and not held[ba] then
                        orphans[#orphans + 1] = b
                    end
                end
            end
        end
    end)

    if #orphans == 0 then
        M._bag_orphans_done = true
        return
    end

    log(("[bag] %d book(s) attached to the player but not in the bag (holding %d, max %s) -- re-adding")
        :format(#orphans, n_held, tostring(M._bag_live_max)))
    local ok_n = 0
    for _, b in ipairs(orphans) do
        if pcall(function() bag:PickUpGameItem(b) end) then ok_n = ok_n + 1 end
    end
    M._bag_orphans_done = true

    -- Report what the bag actually holds afterwards rather than what was attempted: PickUpGameItem
    -- can refuse silently, and "re-added 3" with an unchanged bag would read as a fix that worked.
    local after = 0
    pcall(function()
        local items = bag.Items
        if items then pcall(function() after = #items end) end
    end)
    log(("[bag] re-add issued for %d/%d; bag now holds %d (was %d)")
        :format(ok_n, #orphans, after, n_held))
end

-- ============================================================================
-- Diagnostic
-- ============================================================================

--- Print the current derived state. For ad-hoc debugging from a UE4SS console.
function M.dump()
    local series, shelves = {}, {}
    for sn in pairs(M._series_unlocked) do series[#series + 1] = sn end
    for sid, c in pairs(M._shelves_open) do shelves[#shelves + 1] = sid .. "=" .. tostring(c) end
    table.sort(series); table.sort(shelves)
    log(("DUMP series  (%d): first 5 = %s"):format(
        #series, table.concat({series[1] or "", series[2] or "", series[3] or "",
                                series[4] or "", series[5] or ""}, " | ")))
    log(("DUMP shelves (%d): %s"):format(#shelves, table.concat(shelves, ", ")))
    log(("DUMP received counts:"))
    for k, v in pairs(M._received_counts) do
        log(("  %s × %d"):format(k, v))
    end
end

--- Report actor-level state (bHidden, collision, _books_warded) for every unlocked-series
--- book. A still-hidden / collision-off book means Pass 1 failed to unward it. Logs each
--- problem book; all-correct series are summarized "OK".
function M.dump_unlocked_books_state()
    local books = FindAllOf("BP_GrabbingBook_C")
    if not books then log("DUMP unlocked-state: no books in level"); return end
    local bn = 0; pcall(function() bn = #books end)
    if bn == 0 then log("DUMP unlocked-state: 0 books"); return end

    local by_series = {}
    for i = 1, bn do
        local book = books[i]
        if book and book:IsValid() then
            local aidx = _book_valid_asset_idx(book)
            if aidx ~= nil then
                local sname = M._asset_to_series[aidx]
                if sname and M._series_unlocked[sname] then
                    local section = M._asset_to_section[aidx] or "?"
                    by_series[sname] = by_series[sname] or {
                        total=0, problems={}, section=section,
                    }
                    by_series[sname].total = by_series[sname].total + 1
                    local hidden, coll
                    pcall(function() hidden = book.bHidden end)
                    pcall(function() coll = book:GetActorEnableCollision() end)
                    local key = book:GetFullName()
                    if hidden == true or coll == false then
                        local x, y, z = 0, 0, 0
                        pcall(function()
                            local loc = book:K2_GetActorLocation()
                            if loc then x, y, z = loc.X or 0, loc.Y or 0, loc.Z or 0 end
                        end)
                        table.insert(by_series[sname].problems, {
                            aidx = aidx,
                            hidden = hidden,
                            coll = coll,
                            warded_tracked = M._books_warded[key] and true or false,
                            is_unmapped = M._unmapped_warded_books[key] and true or false,
                            x = x, y = y, z = z,
                        })
                    end
                end
            end
        end
    end

    local names = {}
    for s in pairs(by_series) do names[#names+1] = s end
    table.sort(names, function(a, b)
        local sa, sb = by_series[a].section, by_series[b].section
        if sa ~= sb then return sa < sb end
        return a < b
    end)

    local total_problems = 0
    for _, b in pairs(by_series) do total_problems = total_problems + #b.problems end
    log(("DUMP unlocked-state: %d unlocked series with books in level, %d UNPICKABLE book(s)"):format(
        #names, total_problems))
    for _, sname in ipairs(names) do
        local b = by_series[sname]
        if #b.problems > 0 then
            log(("  [%s] '%s' UNPICKABLE: %d / %d"):format(
                b.section, sname, #b.problems, b.total))
            for _, p in ipairs(b.problems) do
                log(("      aidx=%d hidden=%s coll=%s _warded=%s unmapped=%s @ (%.0f, %.0f, %.0f)"):format(
                    p.aidx,
                    tostring(p.hidden), tostring(p.coll),
                    tostring(p.warded_tracked), tostring(p.is_unmapped),
                    p.x, p.y, p.z))
            end
        else
            log(("  [%s] '%s' OK: %d book(s) pickable"):format(b.section, sname, b.total))
        end
    end
end

--- Print every book with no HISM canonical (renders at its actor position, possibly inside
--- a wall). Verifies the stuck set is the same across runs. Coords in cm; 'unlocked' = unwarded now.
function M.dump_unmapped_books()
    local entries = {}
    for _, ud in pairs(M._unmapped_warded_books) do entries[#entries + 1] = ud end
    if #entries == 0 then
        log("DUMP unmapped: 0 books (all warded books have HISM canonicals — nothing should appear stuck)")
        return
    end
    table.sort(entries, function(a, b)
        if a.section ~= b.section then return (a.section or "?") < (b.section or "?") end
        if a.series  ~= b.series  then return (a.series  or "?") < (b.series  or "?") end
        return (a.asset_idx or 0) < (b.asset_idx or 0)
    end)
    log(("DUMP unmapped: %d book(s) with no HISM canonical (may appear stuck when unwarded):"):format(#entries))
    for _, ud in ipairs(entries) do
        local unlocked = M._series_unlocked[ud.series] and "UNLOCKED" or "warded"
        log(("  [%s] '%s' aidx=%d @ (%.0f, %.0f, %.0f) [%s]"):format(
            ud.section or "?", ud.series or "?", ud.asset_idx or 0,
            ud.x or 0, ud.y or 0, ud.z or 0, unlocked))
    end
end


-- ============================================================================
-- Debug console commands
-- ============================================================================
-- Force-unward every book whose series name contains a substring (case-insensitive),
-- bypassing slot_data / _series_unlocked. Clears the tracker so a normal apply won't re-ward
-- this session; leaves _shelves_open / case covers alone (for testing fence-collision grabs).
--   Usage: ap_unward_series Seduction Magic
function M.force_unward_series(pattern)
    if type(pattern) ~= "string" or pattern == "" then
        log("[ap_unward] usage: ap_unward_series <series-name-substring>")
        return 0
    end
    local pat_lower = pattern:lower()
    local matched_aidx = {}
    for aidx, sname in pairs(M._asset_to_series) do
        if sname:lower():find(pat_lower, 1, true) then
            matched_aidx[aidx] = sname
        end
    end
    if not next(matched_aidx) then
        log(("[ap_unward] no series matching '%s'"):format(pattern))
        return 0
    end
    for aidx, sname in pairs(matched_aidx) do
        log(("[ap_unward] matched: '%s' (aidx=%d)"):format(sname, aidx))
    end
    local books = FindAllOf("BP_GrabbingBook_C")
    if not books then return 0 end
    local n = 0; pcall(function() n = #books end)
    local count = 0
    for i = 1, n do
        local book = books[i]
        if book and book:IsValid() then
            local aidx = _book_valid_asset_idx(book)
            if aidx and matched_aidx[aidx] then
                pcall(function()
                    book:SetActorHiddenInGame(false)
                    book:SetActorEnableCollision(true)
                end)
                M._books_warded[book:GetFullName()] = nil
                count = count + 1
            end
        end
    end
    log(("[ap_unward] force-unwarded %d book(s) across %d series"):format(
        count, (function() local k = 0; for _ in pairs(matched_aidx) do k = k + 1 end; return k end)()))
    return count
end

RegisterConsoleCommandHandler("ap_unward_series", function(_, params)
    -- UE4SS passes params as space-split tokens; rejoin for multi-word series names.
    local pattern = ""
    if type(params) == "table" then
        pattern = table.concat(params, " ")
    elseif type(params) == "string" then
        pattern = params
    end
    pcall(function() M.force_unward_series(pattern) end)
    return true
end)

-- Start the serialized ward pump (drains every game-thread warding marshal one at a
-- time; see _on_game_thread above). Safe at module load -- it ticks idle until warding
-- begins, and covers the connect-time burst at the title before gameplay.
M._ward_pump_start()

return M
