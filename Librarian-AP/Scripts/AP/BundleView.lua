-- AP/BundleView.lua
-- The F8 view of bundle seeds: which series still need bundles, and how many more.
-- Read-only. It reads slot_data and the received item counts, and walks the same slices the unlock
-- code in ItemApply walks:
--   series bundles   Series Bundle k opens series_order[(k-1)*per+1 .. k*per]
--   book bundles     Book Bundle k opens book_order[(k-1)*per+1 .. k*per]
-- A seed with numbered items names each bundle; an older seed sends copies of one name and the count
-- is a prefix of the same order. Individual-series and individual-book seeds have no bundles.
local M = {}

local MAX_LISTED = 6   -- bundle numbers named on one line, then "..."

local function count(rc, name) return tonumber(rc[name]) or 0 end

--- The state of every bundle seed series, from slot_data and received counts alone.
--- Returns nil, why when the seed has no bundles. Otherwise a table:
---   kind "series"|"book", numbered, per, total (bundles in the seed), held (bundles received),
---   rows = { { series = name, need = bundles still missing, nums = { k, ... } (numbered only) } },
---   so every row has need >= 1, sorted by need then name.
function M.compute(sd, rc)
    if type(sd) ~= "table" then return nil, "no slot data" end
    rc = rc or {}
    if sd.individual_series_items == 1 then return nil, "individual series" end
    local rows = {}
    local info
    if sd.random_bundle == 1 then
        local order = type(sd.book_order) == "table" and sd.book_order or {}
        local map = type(sd.book_item_to_book) == "table" and sd.book_item_to_book or {}
        local per = math.max(1, tonumber(sd.books_per_bundle) or 1)
        local numbered = sd.numbered_books == 1
        local total = math.ceil(#order / per)
        local held = 0
        if numbered then
            for k = 1, total do if count(rc, "Book Bundle " .. k) > 0 then held = held + 1 end end
        else
            held = math.min(count(rc, "Progressive Book Bundle"), total)
        end
        local by = {}   -- series -> { max = highest bundle needed, set = { [k] = true } }
        for i, name in ipairs(order) do
            local ac = map[name]
            local sname = type(ac) == "table" and ac[1] or nil
            if type(sname) == "string" then
                local k = math.ceil(i / per)
                local open = numbered and count(rc, "Book Bundle " .. k) > 0 or (not numbered and k <= held)
                if not open then
                    local e = by[sname]
                    if not e then e = { max = 0, set = {} }; by[sname] = e end
                    e.set[k] = true
                    if k > e.max then e.max = k end
                end
            end
        end
        for sname, e in pairs(by) do
            local r = { series = sname }
            if numbered then
                r.nums = {}
                for k in pairs(e.set) do r.nums[#r.nums + 1] = k end
                table.sort(r.nums)
                r.need = #r.nums
            else
                r.need = e.max - held
            end
            if r.need >= 1 then rows[#rows + 1] = r end
        end
        info = { kind = "book", numbered = numbered, per = per, total = total, held = held }
    elseif sd.book_sanity == 1 then
        return nil, "individual books"
    else
        local order = type(sd.series_order) == "table" and sd.series_order or {}
        local per = math.max(1, tonumber(sd.series_per_unlock) or 5)
        local numbered = sd.bundle_items == 1
        local total = math.ceil(#order / per)
        local held = 0
        if numbered then
            for k = 1, total do if count(rc, "Series Bundle " .. k) > 0 then held = held + 1 end end
        else
            held = math.min(count(rc, "Progressive Series Unlock"), total)
        end
        for i, sname in ipairs(order) do
            local k = math.ceil(i / per)
            if numbered then
                if count(rc, "Series Bundle " .. k) == 0 then
                    rows[#rows + 1] = { series = sname, need = 1, nums = { k } }
                end
            elseif k > held then
                rows[#rows + 1] = { series = sname, need = k - held }
            end
        end
        info = { kind = "series", numbered = numbered, per = per, total = total, held = held }
    end
    table.sort(rows, function(a, b)
        if a.need ~= b.need then return a.need < b.need end
        return a.series < b.series
    end)
    info.rows = rows
    return info
end

local function nums_text(nums, name)
    local t = {}
    for i, k in ipairs(nums) do
        if i > MAX_LISTED then t[#t + 1] = "..."; break end
        t[#t + 1] = name .. " " .. k
    end
    return table.concat(t, ", ")
end

--- The report text for F8, one entry per line. Empty for seeds without bundles.
function M.lines(sd, rc)
    local v = M.compute(sd, rc)
    if not v then return {} end
    local L = {}
    local what = v.kind == "series" and "Series" or "Book"
    L[#L + 1] = ("bundles: %d of %d %s bundles received, %d series still waiting"):format(
        v.held, v.total, v.kind, #v.rows)
    for _, r in ipairs(v.rows) do
        local detail
        if v.numbered then
            detail = (r.need == 1 and "1 more bundle" or (r.need .. " more bundles")) .. ": " .. nums_text(r.nums, what .. " Bundle")
        else
            detail = r.need == 1 and "1 more bundle" or (r.need .. " more bundles")
        end
        L[#L + 1] = ("  %-52s %s"):format(r.series:sub(1, 52), detail)
    end
    return L
end

--- F8: log the lines (caller sets the log force flag) and give the player the short version.
function M.report(sd, rc, log, notify)
    local v = M.compute(sd, rc)
    if not v then return end
    for _, l in ipairs(M.lines(sd, rc)) do log(l) end
    if notify then
        local msg = #v.rows == 0 and "Bundles: nothing left to open."
            or ("Bundles: %d series still need more. The list is in the AP log."):format(#v.rows)
        notify(msg, 20.0)
    end
end

return M
