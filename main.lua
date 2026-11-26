--[[
    ReadingOS — a reading-first dashboard for KOReader.

    One screen answers "what should I know, do or continue right now": the book
    on top, then only what falls inside the horizon (past due, today, tomorrow).

    Design rules this file has to keep. They are the whole point on e-ink, where
    there is no hover, no cursor and no colour:

      1. Long-press is never the only way to do anything. Everything essential
         is reachable by tap; long-press only duplicates something a tap reaches.
      2. Three shapes, three meanings, never mixed:
           [ BOX ]   does something now
           NAME   >  opens another screen
           sym row   tap completes this row
      3. Every tap gets a receipt before the network is touched, so a tap is
         never silent on a slow radio.
      4. Anything not tappable carries no marker and reacts to nothing.
      5. One rotating hint line, retired after the counter runs out.
      6. No invented gestures. Back is KOReader's own swipe-right.

    HTTP, cache and token-file handling follow tasksss.koplugin, which is proven
    on this device — same idioms on purpose.
--]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InputContainer = require("ui/widget/container/inputcontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local RightContainer = require("ui/widget/container/rightcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local TextWidget = require("ui/widget/textwidget")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local QRMessage = require("ui/widget/qrmessage")
local GestureRange = require("ui/gesturerange")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local Device = require("device")
local Screen = Device.screen
local NetworkMgr = require("ui/network/manager")
local lfs = require("libs/libkoreader-lfs")
local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local Geom = require("ui/geometry")
local Font = require("ui/font")
local util = require("util")
local logger = require("logger")
local _ = require("gettext")

local DEFAULTS = {
    -- LAN address of apps-lxc, which is DHCP: check `hostname -I` there if the
    -- Kindle stops syncing. Overridable in the plugin menu ("Adres serwera").
    readingos_url = "http://192.168.100.142:8098",
    readingos_token = "",
    readingos_cache_max_age = 21600, -- 6 h; anything older renders as stale
    readingos_hints_left = 10,
    readingos_update_checked = 0,    -- unix time of the last update check
    readingos_ss_refresh_rtc = 0,    -- sleep-screen redraw on an RTC wake in s (900 = 15 min); 0 = off
    readingos_ss_min_battery = 20,   -- below this the device just sleeps
    readingos_ss_lab = false,        -- planes + ISS band under the tasks
    readingos_ss_light_off = true,   -- keep the frontlight dark across a redraw
    readingos_lock_minutes = 30,     -- on-demand lock screen auto-unlocks after
    readingos_teraz_minutes = 0,     -- TERAZ auto-closes after N minutes; 0 = no limit
    readingos_ss_landscape = true,   -- three categories side by side need the width
    readingos_device_id = "",        -- generated once on first "Telefon" open, never regenerated
    readingos_presence_seconds = 0,  -- Phone Companion heartbeat while awake + on Wi-Fi (60); 0 = off
    readingos_craft_awake = 0,       -- last "nie gaś ekranu" choice in minutes, re-applied on open
    -- 2.13 (leo, 2026-10-20): every extra that costs a request, a file write
    -- or a layout pass is OFF until switched on in USTAWIENIA.
    readingos_show_weather = false,       -- dashboard header + sleep-screen weather
    readingos_show_cover = false,         -- hero book cover from the cover browser's sqlite cache
    readingos_show_tasks_preview = false, -- ZADANIA rows on the dashboard (card stays a target)
    readingos_update_on_open = false,     -- daily manifest check when the dashboard opens
    readingos_telemetry = false,          -- usage log (file write per tap + upload)
    readingos_battery_log = false,        -- battery samples for the USTAWIENIA drain line
    readingos_show_counts = false,        -- ZAKUPY / DOM badges in the nav
}

local CACHE_FILE = DataStorage:getDataDir() .. "/cache/readingos.json"
local TELEMETRY_FILE = DataStorage:getDataDir() .. "/cache/readingos-telemetry.json"
local TOKEN_FILE = DataStorage:getDataDir() .. "/readingos-token.txt"
local TELEMETRY_MAX = 500

local HINTS = {
    "dotknij zadania, żeby wybrać co z nim zrobić",
    "dotknij nazwy sekcji, żeby zobaczyć całą listę",
    "przesuń w prawo, żeby wrócić",
    "czytanie odsuwa ciemność",
}

-- The Kindle's C locale has no Polish month names, so os.date("%b") would put
-- "Aug" on a screen that is otherwise entirely Polish.
local DAYS = { "nd", "pn", "wt", "śr", "cz", "pt", "sb" }
local MONTHS = { "sty", "lut", "mar", "kwi", "maj", "cze",
                 "lip", "sie", "wrz", "paź", "lis", "gru" }

local function plDate(t)
    local d = os.date("*t", t)
    return string.format("%s %d %s", DAYS[d.wday], d.day, MONTHS[d.month])
end

--- "1180.41" -> "1 180,41 zł" — space thousands separator, comma decimal,
--- the Polish convention every other Moneeey surface already uses.
local function formatPln(n)
    local neg = n < 0
    n = math.abs(n)
    local whole = math.floor(n)
    local cents = math.floor((n - whole) * 100 + 0.5)
    local grouped = tostring(whole):reverse():gsub("(%d%d%d)", "%1 "):reverse():gsub("^%s+", "")
    return (neg and "-" or "") .. grouped .. string.format(",%02d zł", cents)
end

local function isoDay(offset)
    return os.date("%Y-%m-%d", os.time() + (offset or 0) * 86400)
end

-- Notatki/Artykuły read local files directly — no server round trip, no new
-- token, no touching Minifolio or the Readeck sync themselves. These are the
-- same default directories both already use on this device (confirmed: no
-- config.lua override for Minifolio, so it still reads /mnt/us/notes).
local NOTES_DIR = "/mnt/us/notes"
local ARTICLES_DIR = "/mnt/us/ARTICLES"

--- Every `.md` file directly in NOTES_DIR, newest mtime first. No recursion,
--- no index, no metadata beyond what the filesystem already gives for free —
--- exactly what a "notes" concept means when the source is plain Markdown.
local function notesList()
    local items = {}
    if lfs.attributes(NOTES_DIR, "mode") ~= "directory" then return items end
    for entry in lfs.dir(NOTES_DIR) do
        if entry:match("%.md$") then
            local mtime = lfs.attributes(NOTES_DIR .. "/" .. entry, "modification") or 0
            items[#items + 1] = { name = (entry:gsub("%.md$", "")), mtime = mtime }
        end
    end
    table.sort(items, function(a, b) return a.mtime > b.mtime end)
    return items
end

--- Read status from KOReader's own per-book sidecar, never a second source.
--- `summary.status == "complete"` is the one value this device has actually
--- shown (confirmed on a real .sdr this session) — trust only that. No
--- sidecar at all means the book was never opened, which is equally certain.
--- Anything else (a "reading" value was never actually observed, only
--- assumed possible) gets a deliberately generic label rather than a guess.
local function articleStatus(epub_path)
    local sdr = epub_path:gsub("%.epub$", "") .. ".sdr/metadata.epub.lua"
    local ok, chunk = pcall(dofile, sdr)
    if not ok or type(chunk) ~= "table" or type(chunk.summary) ~= "table" then
        return "nieprzeczytany"
    end
    if chunk.summary.status == "complete" then return "przeczytany" end
    return "otwarty" -- touched, but the exact progress isn't something this file confirms
end

--- Title = the text before the first " - <feed>" — Readeck's export names
--- every file "<title> - <feed name> [rd-id_...].epub"; this stops before
--- both the feed name and the bookmark id without needing to parse the id
--- out separately. Falls back to the bare filename if a title has no dash.
local function articlesList()
    local items = {}
    if lfs.attributes(ARTICLES_DIR, "mode") ~= "directory" then return items end
    for entry in lfs.dir(ARTICLES_DIR) do
        if entry:match("%.epub$") then
            local path = ARTICLES_DIR .. "/" .. entry
            local mtime = lfs.attributes(path, "modification") or 0
            local title = entry:match("^(.-) %- ") or (entry:gsub("%.epub$", ""))
            items[#items + 1] = { title = title, mtime = mtime, status = articleStatus(path) }
        end
    end
    table.sort(items, function(a, b) return a.mtime > b.mtime end)
    return items
end

--- Unread first (mirrors the same "mine first" preview rule the dashboard's
--- own task list already uses), newest within each group, capped at 3 —
--- this is the whole screen, not a paginated browser.
local function articlesPreview(items)
    local unread, read = {}, {}
    for _i, it in ipairs(items) do
        if it.status == "przeczytany" then
            read[#read + 1] = it
        else
            unread[#unread + 1] = it
        end
    end
    local preview = {}
    for i = 1, math.min(3, #unread) do preview[#preview + 1] = unread[i] end
    for i = 1, #read do
        if #preview >= 3 then break end
        preview[#preview + 1] = read[i]
    end
    return preview
end

--- plDate() only ever formats "now" (see its callers above) — Task Detail
--- needs to format an arbitrary server-supplied "YYYY-MM-DD" the same way,
--- so this reuses it via a timestamp instead of duplicating DAYS/MONTHS.
local function isoToPl(iso)
    local y, m, d = tostring(iso):match("^(%d+)-(%d+)-(%d+)")
    if not y then return tostring(iso or "") end
    return plDate(os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 }))
end

local ReadingOS = WidgetContainer:extend {
    name = "readingos",
    session_start = nil,
    -- sleep screen: RTC bookkeeping and the frontlight level to put back
    wakeup_mgr = nil,
    rtc_scheduled = false,
    rtcRefreshCallback = nil,
    simulated_wakeup = false,
    saved_frontlight = nil,
}

-- ---------------------------------------------------------------- settings

local function get(key)
    local v = G_reader_settings:readSetting(key)
    if v == nil then return DEFAULTS[key] end
    return v
end

local function set(key, value)
    G_reader_settings:saveSetting(key, value)
    G_reader_settings:flush()
end

-- Typing a 48-character token on a Kindle keyboard is miserable, so a token
-- dropped in <koreader>/readingos-token.txt over USB wins when the setting is
-- empty. Same trick as tasksss.koplugin.
local function getToken()
    local token = tostring(get("readingos_token") or "")
    if token ~= "" then return token end
    local f = io.open(TOKEN_FILE, "r")
    if not f then return "" end
    local content = f:read("*line") or ""
    f:close()
    return (content:gsub("%s+", ""))
end

local function baseUrl()
    return (tostring(get("readingos_url")):gsub("/+$", ""))
end

-- ---------------------------------------------------------- phone companion
--
-- V1 (pairing only) — see TODO.md "ReadingOS Phone Companion / Remote".
-- Not a secret: it only ever identifies which Kindle a heartbeat/pairing
-- request came from, so math.random is fine — no crypto module needed on
-- device for this. Persisted, never regenerated, so it survives restarts.
local function deviceId()
    local id = tostring(get("readingos_device_id") or "")
    if id ~= "" then return id end
    math.randomseed(os.time() + (os.clock() * 1000000))
    id = string.format("kindle-%08x%08x", math.random(0, 0xffffffff), math.random(0, 0xffffffff))
    set("readingos_device_id", id)
    return id
end

-- ------------------------------------------------------------------- http

local function request(method, url, body)
    local ltn12 = require("ltn12")
    local sink = {}
    local headers = { ["Authorization"] = "Bearer " .. getToken() }
    if body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body)
    end
    -- A stalled socket freezes the UI mid-tap, which on e-ink reads as a dead
    -- device. Cap it hard: an honest failure beats a late answer. The 15 s
    -- total only holds through socketutil.table_sink (plain ltn12 ignores
    -- it), and the sink reads the cap when built — so set it first.
    local ok_su, socketutil = pcall(require, "socketutil")
    if ok_su and socketutil then socketutil:set_timeout(5, 15) end
    local req = {
        url = url,
        method = method,
        sink = (ok_su and socketutil and socketutil.table_sink)
            and socketutil.table_sink(sink) or ltn12.sink.table(sink),
        headers = headers,
        source = body and ltn12.source.string(body) or nil,
    }

    local code
    local ok_ssl, https = pcall(require, "ssl.https")
    if ok_ssl and https and https.request and url:match("^https") then
        local _r, c = https.request(req)
        code = c
    else
        local ok_sock, http = pcall(require, "socket.http")
        if not ok_sock or not http then
            if ok_su and socketutil then socketutil:reset_timeout() end
            return nil, "no http client"
        end
        local _r, c = http.request(req)
        code = c
    end
    if ok_su and socketutil then socketutil:reset_timeout() end

    -- luasec refuses every https request while KOReader's HTTP proxy is on;
    -- its own wording tells Leo nothing about where to fix it.
    if code == "proxy not supported" then
        return nil, "wyłącz HTTP proxy w ustawieniach sieci KOReadera", nil
    end
    if type(code) ~= "number" then return nil, tostring(code), nil end
    if code ~= 200 then return nil, "HTTP " .. code, code end
    return table.concat(sink), nil, code
end

--- Maps a GET Task Detail failure to what the screen should say: a real 404
--- means the task is gone, everything else (5xx, an unrecognised code, or no
--- code at all because the socket never got a response) is transient upstream
--- trouble — the two must never share a screen. Pure so it can be checked
--- without booting the KOReader environment.
local function reasonForCode(code)
    if code == 404 then return "not_found" end
    return "unavailable"
end

local function decode(body)
    if not body then return nil end
    local json = require("json")
    local ok, decoded = pcall(json.decode, body)
    if not ok or type(decoded) ~= "table" then return nil end
    return decoded
end

local function encode(tbl)
    local json = require("json")
    local ok, out = pcall(json.encode, tbl)
    return ok and out or nil
end

-- ------------------------------------------------------------------ cache

local function saveCache(data)
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local encoded = encode({ timestamp = os.time(), data = data })
    if not encoded then return end
    local f = io.open(CACHE_FILE, "w")
    if not f then return end
    f:write(encoded)
    f:close()
end

--- @return table|nil data, number|nil age_seconds
local function loadCache()
    local f = io.open(CACHE_FILE, "r")
    if not f then return nil, nil end
    local content = f:read("*all")
    f:close()
    local cached = decode(content)
    if not cached or not cached.data then return nil, nil end
    return cached.data, os.time() - (cached.timestamp or 0)
end

-- -------------------------------------------------------------- telemetry
--
-- Every screen opened and every row tapped is queued here and shipped with the
-- next fetch, so the radio wakes once rather than once per tap. This is what
-- the readingos skill reads later to say which sections earn their place and
-- which are dead weight.

-- ------------------------------------------------- craft cache + tick journal
--
-- Two small stores, both in the cache dir next to the dashboard's own, so a
-- crochet session survives what a PW3 actually does: the radio drops on
-- suspend, and Wi-Fi is off most of the time while you work.
--
--   * the pattern, one file per send id — reopening offline shows the rows
--     instead of "nie udało się pobrać wzoru";
--   * the ticks that could not reach the server, replayed on the next call.
--
-- The tick API is idempotent by construction (the server sets is_done to the
-- value sent, never toggles — see the craft_row branch of /act), so replaying
-- a tick can never double-apply it. That is why the journal stores the
-- server's own row id and the wanted state and nothing else: no new
-- identifier, no client-side clock, nothing to reconcile.
local CRAFT_JOURNAL_FILE = DataStorage:getDataDir() .. "/cache/readingos-craft-ticks.json"
local CRAFT_JOURNAL_MAX = 400 -- a session is tens of rows; this is the runaway guard

local function craftCacheFile(send_id)
    return DataStorage:getDataDir() .. "/cache/readingos-craft-" .. tostring(send_id) .. ".json"
end

--- A payload is only worth caching (or trusting on the way back) if it is the
--- shape CraftView draws from. A half-written file must never replace a good
--- pattern on screen.
local function craftPayloadOk(p)
    return type(p) == "table" and type(p.rows) == "table" and #p.rows > 0
end

local function craftCacheSave(send_id, payload)
    if not craftPayloadOk(payload) then return end
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local encoded = encode({ timestamp = os.time(), data = payload })
    if not encoded then return end
    -- Write beside it and rename: a power cut mid-write leaves the previous
    -- good pattern in place rather than a truncated one.
    local tmp = craftCacheFile(send_id) .. ".new"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write(encoded)
    f:close()
    os.remove(craftCacheFile(send_id))
    os.rename(tmp, craftCacheFile(send_id))
end

--- @return table|nil payload, number|nil age_seconds
local function craftCacheLoad(send_id)
    local f = io.open(craftCacheFile(send_id), "r")
    if not f then return nil, nil end
    local content = f:read("*all")
    f:close()
    local cached = decode(content)
    if type(cached) ~= "table" or not craftPayloadOk(cached.data) then return nil, nil end
    return cached.data, os.time() - (cached.timestamp or 0)
end

local function craftJournal()
    local f = io.open(CRAFT_JOURNAL_FILE, "r")
    if not f then return {} end
    local content = f:read("*all")
    f:close()
    local j = decode(content)
    if type(j) == "table" and type(j.ticks) == "table" then return j.ticks end
    return {}
end

local function craftJournalSave(ticks)
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local f = io.open(CRAFT_JOURNAL_FILE, "w")
    if not f then return end
    f:write(encode({ ticks = ticks }) or '{"ticks":[]}')
    f:close()
end

--- Record a tick the server did not take. One entry per row: ticking and
--- un-ticking the same row offline leaves the last intention, which is also
--- what the row shows on screen.
local function craftJournalAdd(row_id, done)
    if not row_id then return end
    local ticks = craftJournal()
    for _i, t in ipairs(ticks) do
        if t.id == row_id then t.done = done and true or false; craftJournalSave(ticks); return end
    end
    if #ticks >= CRAFT_JOURNAL_MAX then table.remove(ticks, 1) end
    ticks[#ticks + 1] = { id = row_id, done = done and true or false }
    craftJournalSave(ticks)
end

local function telemetryQueue()
    local f = io.open(TELEMETRY_FILE, "r")
    if not f then return {} end
    local content = f:read("*all")
    f:close()
    local q = decode(content)
    if type(q) == "table" and type(q.events) == "table" then return q.events end
    return {}
end

local function telemetrySave(events)
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local f = io.open(TELEMETRY_FILE, "w")
    if not f then return end
    f:write(encode({ events = events }) or '{"events":[]}')
    f:close()
end

local function track(screen, action, detail, dwell_ms)
    if not get("readingos_telemetry") then return end
    local q = telemetryQueue()
    -- Bounded: a device offline for a month must not grow an unbounded file.
    while #q >= TELEMETRY_MAX do table.remove(q, 1) end
    q[#q + 1] = {
        at = os.time(), screen = screen, action = action,
        detail = detail, dwell_ms = dwell_ms,
    }
    telemetrySave(q)
end

-- ------------------------------------------------------------ battery log
--
-- A ring buffer of {t, cap, chg, ev} samples (ev = "awake" | "suspend" |
-- "resume"), written on every TERAZ refresh, on suspend / resume and when the
-- dashboard opens. USTAWIENIA turns it into "%/h awake" and "%/h asleep".

local BATT_FILE = DataStorage:getDataDir() .. "/cache/readingos-battery.json"
local BATT_MAX = 500

-- BEGIN battery-pure (test_teraz.lua loads this region straight out of main.lua)
local BATT_WINDOW = 48 * 3600     -- only the last two days count
local BATT_MIN_DT = 300           -- shorter segments are 1 % quantisation noise
local BATT_AWAKE_MAX_DT = 3 * 3600 -- a longer gap between awake samples is not "TERAZ"

--- Drain in %/h from the sample list. A segment is two CONSECUTIVE samples:
--- awake = (awake|resume) -> awake, asleep = suspend -> resume. A charging
--- endpoint, a rise in charge or a too-short gap makes a segment unusable.
--- Rates are total % over total hours (not an average of noisy per-segment
--- rates); a kind with fewer than 2 usable segments reports nil.
--- @return table { awake = %/h|nil, asleep = %/h|nil, awake_n, asleep_n, hours_left|nil }
local function batteryDrain(samples, now)
    local cutoff = (now or os.time()) - BATT_WINDOW
    local a_drop, a_sec, a_n = 0, 0, 0
    local s_drop, s_sec, s_n = 0, 0, 0
    for i = 2, #samples do
        local p, c = samples[i - 1], samples[i]
        if type(p) == "table" and type(c) == "table" and type(p.t) == "number"
            and type(c.t) == "number" and type(p.cap) == "number" and type(c.cap) == "number"
            and p.t >= cutoff and not p.chg and not c.chg then
            local dt, drop = c.t - p.t, p.cap - c.cap
            if dt >= BATT_MIN_DT and drop >= 0 then
                if (p.ev == "awake" or p.ev == "resume") and c.ev == "awake" and dt <= BATT_AWAKE_MAX_DT then
                    a_drop, a_sec, a_n = a_drop + drop, a_sec + dt, a_n + 1
                elseif p.ev == "suspend" and c.ev == "resume" then
                    s_drop, s_sec, s_n = s_drop + drop, s_sec + dt, s_n + 1
                end
            end
        end
    end
    local out = { awake_n = a_n, asleep_n = s_n }
    if a_n >= 2 then out.awake = a_drop / (a_sec / 3600) end
    if s_n >= 2 then out.asleep = s_drop / (s_sec / 3600) end
    local last = samples[#samples]
    if out.awake and out.awake > 0 and type(last) == "table" and type(last.cap) == "number" then
        out.hours_left = last.cap / out.awake
    end
    return out
end

--- The one USTAWIENIA line. Polish decimal comma, a real minus sign.
local function batteryText(st)
    local function pct(v) return (string.format("%.1f", v):gsub("%.", ",")) end
    if not st.awake and not st.asleep then return "Bateria: za mało danych" end
    local parts = {}
    parts[#parts + 1] = "na żywo " .. (st.awake and ("\u{2212}" .. pct(st.awake) .. " %/h") or "za mało danych")
    parts[#parts + 1] = "uśpiony " .. (st.asleep and ("\u{2212}" .. pct(st.asleep) .. " %/h") or "za mało danych")
    if st.hours_left then
        parts[#parts + 1] = string.format("zostało ~%d h (na żywo)", math.floor(st.hours_left + 0.5))
    end
    return "Bateria: " .. table.concat(parts, " \u{00B7} ")
end

--- "2026-10-20T14:05:00.000Z" (UTC) -> epoch. The local UTC offset is taken
--- from now with the same DST flag on both sides, so it is the true offset.
local function isoUtcToEpoch(iso)
    local y, mo, d, h, mi, sec = tostring(iso or ""):match("^(%d+)-(%d+)-(%d+)[T ](%d+):(%d+):?(%d*)")
    if not y then return nil end
    local now = os.time()
    local lt, ut = os.date("*t", now), os.date("!*t", now)
    ut.isdst = lt.isdst
    local off = os.time(lt) - os.time(ut)
    return os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
        hour = tonumber(h), min = tonumber(mi), sec = tonumber(sec) or 0, isdst = lt.isdst }) + off
end

local function isoUtcToHM(iso)
    local e = isoUtcToEpoch(iso)
    return e and os.date("%H:%M", e) or ""
end
-- END battery-pure

local function battLoad()
    local f = io.open(BATT_FILE, "r")
    if not f then return {} end
    local content = f:read("*all")
    f:close()
    local j = decode(content)
    if type(j) == "table" and type(j.samples) == "table" then return j.samples end
    return {}
end

local function battSample(ev)
    if not get("readingos_battery_log") then return end
    local ok, cap = pcall(function() return Device:getPowerDevice():getCapacity() end)
    if not ok or type(cap) ~= "number" then return end
    local ok_c, chg = pcall(function() return Device:getPowerDevice():isCharging() end)
    local s = battLoad()
    while #s >= BATT_MAX do table.remove(s, 1) end
    s[#s + 1] = { t = os.time(), cap = cap, chg = (ok_c and chg) and true or false, ev = ev }
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local f = io.open(BATT_FILE, "w")
    if not f then return end
    f:write(encode({ samples = s }) or '{"samples":[]}')
    f:close()
end

local function flushTelemetry()
    if not get("readingos_telemetry") then return end
    local q = telemetryQueue()
    if #q == 0 then return end
    local body = encode({ events = q })
    if not body then telemetrySave({}) return end
    -- Kept on failure, never dropped: a lost week of usage is a lost week of
    -- evidence for tuning the dashboard.
    if request("POST", baseUrl() .. "/api/readingos/telemetry", body) then
        telemetrySave({})
    end
end

-- ------------------------------------------------------------------- data

--- @return table|nil data, number|nil age_seconds, string|nil err
function ReadingOS:fetch()
    local body, err = request("GET", baseUrl() .. "/api/readingos/dashboard")
    if body then
        local data = decode(body)
        if data then
            saveCache(data)
            flushTelemetry()
            return data, nil, nil
        end
        err = "bad JSON"
    end
    logger.warn("ReadingOS: fetch failed:", err)
    local cached, age = loadCache()
    if cached and age and age <= (tonumber(get("readingos_cache_max_age")) or 0) then
        return cached, age, err
    end
    return nil, nil, err
end

--- The server's change cursor (tasksss2's, proxied by hooome). A string
--- that moves whenever a task/note/list changed anywhere — phone, browser,
--- Telegram. nil when unreachable; callers treat that as "unknown", never
--- as "changed".
--- Replay ticks the network ate. Each is removed only once the server has
--- taken it; the first failure stops the run and the rest stay for next time,
--- so nothing is dropped on a flaky connection. Safe to call at any moment:
--- replaying a tick the server already has is a no-op there.
--- @return number flushed, number remaining
function ReadingOS:flushCraftTicks()
    local ticks = craftJournal()
    if #ticks == 0 then return 0, 0 end
    local flushed = 0
    while ticks[1] do
        local t = ticks[1]
        local res = self:act("craft_row", t.id, { done = t.done })
        if not (res and res.ok ~= false) then break end
        table.remove(ticks, 1)
        flushed = flushed + 1
    end
    craftJournalSave(ticks)
    if flushed > 0 then track("craft", "ticks_flushed", tostring(flushed)) end
    return flushed, #ticks
end

function ReadingOS:fetchRev()
    local body = request("GET", baseUrl() .. "/api/readingos/rev")
    local data = body and decode(body)
    local rev = type(data) == "table" and data.rev
    if type(rev) == "string" and rev ~= "" then return rev end
    return nil
end

--- @return table|nil result, string|nil err — the reason matters: "has open
--- steps" and "offline" need different words on screen, and collapsing both to
--- nil is how the device ended up blaming the radio for a refused write.
--- The one undo record for every screen of this Kindle: { label, at, undone }.
--- Set on each successful task act; home and KUCHNIA both read it for the
--- "✓ <label> · COFNIJ" footer, which lives ReadingOS.UNDO_S seconds.
function ReadingOS:noteAct(label)
    self.last_act = { label = label, at = os.time() }
    return self.last_act
end

--- The record while its COFNIJ window is open, else nil.
function ReadingOS:liveAct()
    local a = self.last_act
    if a and (os.time() - a.at) < ReadingOS.UNDO_S then return a end
    return nil
end

function ReadingOS:act(kind, id, extra)
    local payload = { kind = kind, id = id }
    for k, v in pairs(extra or {}) do payload[k] = v end
    local body = encode(payload)
    if not body then return nil, "encode failed" end
    local res, err = request("POST", baseUrl() .. "/api/readingos/act", body)
    if not res then return nil, err end
    return decode(res), nil
end

--- Task Detail's data: everything the dashboard row deliberately drops
--- (description, subtask labels, project, the raw priority/fixed bits) for
--- radio cost. nil on any failure — the screen still opens and works off the
--- row it already has, just without opis/subtaski/GDZIE.
function ReadingOS:fetchTaskDetail(id)
    local body, err, code = request("GET", baseUrl() .. "/api/readingos/task/" .. tostring(id))
    if not body then
        logger.warn("ReadingOS: task detail fetch failed:", err)
        return nil, reasonForCode(code)
    end
    return decode(body), nil
end

-- ------------------------------------------------------------------- view

-- One knob for the whole dashboard. Every size below is relative to it, so
-- retuning the density is a one-line change rather than four numbers that
-- drift apart.
-- 0.5 put four size tokens inside two rendered pixels of each other: labels and
-- meta both landed at 6 px, which is where COLOR_GRAY_5 stops being gray and
-- starts being a smudge on this panel. 0.72 keeps the same density (tappable
-- rows are floored by MIN_TAP, not by the font) and gives the hierarchy back.
local FONT_SCALE = 0.72

local SIZE_TITLE = 21
local SIZE_HEAD = 15  -- section headers: caps + a rule, one step under a row
local SIZE_ROW = 16
local SIZE_META = 13
local SIZE_LABEL = 12

-- Smallest a tappable row may become, whatever FONT_SCALE says. Roughly a
-- fingertip; below this the wrong task gets completed.
local MIN_TAP = Screen:scaleBySize(34)

local function face(size)
    -- max(1, floor(...)) rather than the raw product: scaleBySize on a zero or
    -- fractional size yields an unusable face, and a dashboard of invisible
    -- text looks exactly like the plugin failing to load.
    return Font:getFace("cfont", Screen:scaleBySize(math.max(1, math.floor(size * FONT_SCALE))))
end

--- The dashboard's type scale. face() above pre-scales with Screen:scaleBySize
--- and Font:getFace then scales by DPI again (font.lua: `size =
--- Screen:scaleBySize(size)`), so on the PW3 a SIZE_ROW face is a 36 px font
--- with a 58 px line — twice what the reference mock is drawn at, and the
--- reason a three-line day ran past the bottom of the screen. This passes
--- the token straight through: 16 → 29 px, the same "24 = 43 px" convention
--- KOReader's own UI uses. Dashboard only — TaskDetail/LearnView/CraftView
--- keep face(), they were tuned by eye at that size and are not part of the
--- redesign.
local function dashFace(size)
    return Font:getFace("cfont", math.max(1, math.floor(size)))
end

--- Ignores FONT_SCALE. For the pattern screen, which is read at arm's length
--- with both hands busy — the one place where small text defeats the purpose.
local function faceFull(size)
    return Font:getFace("cfont", Screen:scaleBySize(size))
end

local function rule(width, dashed)
    return LineWidget:new {
        dimen = Geom:new { w = width, h = Screen:scaleBySize(dashed and 1 or 2) },
        background = dashed and Blitbuffer.COLOR_GRAY_5 or Blitbuffer.COLOR_BLACK,
    }
end

--- A left/right line: the workhorse of every section.
---
--- The right-hand text is measured first and the left is then given only the
--- room actually left over. A flat percentage does not work — "expires 08-05"
--- and "rations · restock" are wildly different widths, and on the first device
--- run the long ones ran straight underneath the left-hand text.
local icon -- defined below with the icon set; lrRow's close X uses it

--- `close` puts the X at the far right: the one close control every ReadingOS
--- screen shares (same icon, same corner as KOReader's own lists and WIĘCEJ),
--- closing just this screen. The caller still makes the whole row the target.
local function lrRow(width, height, left, right, left_face, right_face, right_gray, close)
    local group = OverlapGroup:new { dimen = { w = width, h = height } }
    local gap = Screen:scaleBySize(10)

    if (right and right ~= "") or close then
        local right_widget = HorizontalGroup:new { align = "center" }
        if right and right ~= "" then
            table.insert(right_widget, TextWidget:new {
                text = right,
                face = right_face or left_face,
                fgcolor = right_gray and Blitbuffer.COLOR_GRAY_5 or nil,
                max_width = math.floor(width * 0.55), -- truncate rather than collide
            })
        end
        if close then
            if #right_widget > 0 then table.insert(right_widget, HorizontalSpan:new { width = gap * 2 }) end
            table.insert(right_widget, icon("close", height))
        end
        local rw = right_widget:getSize().w
        local left_room = math.max(Screen:scaleBySize(40), width - rw - gap)
        table.insert(group, LeftContainer:new {
            dimen = { w = width, h = height },
            TextWidget:new { text = left, face = left_face, max_width = left_room },
        })
        table.insert(group, RightContainer:new {
            dimen = { w = width, h = height },
            right_widget,
        })
    else
        table.insert(group, LeftContainer:new {
            dimen = { w = width, h = height },
            TextWidget:new { text = left, face = left_face, max_width = width },
        })
    end
    return group
end

--- COFNIJ as a button (2.18.2): black fill, white bold text, rounded: the look of
--- GOTUJ › in KUCHNIA. Sized by its text + padding, so a row only has to be one
--- text line plus 2 × pady tall. A field, not a local (200-local limit).
function ReadingOS.blackBtn(label, face, padx, pady)
    return FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, radius = Screen:scaleBySize(6),
        padding = 0, margin = 0, padding_left = padx, padding_right = padx,
        padding_top = pady, padding_bottom = pady,
        TextWidget:new { text = label, face = face, bold = true, fgcolor = Blitbuffer.COLOR_WHITE, padding = 0 },
    }
end

--- What a row says, in the order the list is sorted in: kind, priority, clock,
--- title. Reading the row therefore explains why it sits where it does — and a
--- glance down the left edge finds the urgent ones without reading any titles.
local function rowText(it)
    local parts = { it.sym or "·" }
    if it.pmark and it.pmark ~= "" then parts[#parts + 1] = it.pmark end
    if it.time and it.time ~= "" then parts[#parts + 1] = it.time end
    parts[#parts + 1] = it.text or "?"
    return table.concat(parts, "  ")
end

-- ------------------------------------------------------------------ icons
--
-- No icon font, no emoji: the dashboard's icons are KOReader's own SVG set
-- (resources/icons/mdlight — the files every KOReader menu bar on this device
-- already renders through NanoSVG), so nothing here depends on a glyph the UI
-- font may lack. The five shapes that set has no equivalent for (cart, yarn,
-- wallet, task list, more) are tiny inline SVGs written once to the plugin
-- cache and rendered through the very same NanoSVG file path. Inline rather
-- than shipped as files because OTA delivers main.lua alone (PLUGIN_FILES on
-- the server) — a separate icon file would never reach the device.
--
-- Everything degrades to an empty box of the same size: a missing renderer
-- must never shift the layout, and never crash the dashboard.
local ok_iconw, IconWidget = pcall(require, "ui/widget/iconwidget")
if not ok_iconw then IconWidget = nil end
local ok_imagew, ImageWidget = pcall(require, "ui/widget/imagewidget")
if not ok_imagew then ImageWidget = nil end

local ICON_SVG = {
    cart = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M4 8h6l5 22h21l4-14H12"/><circle cx="18" cy="38" r="3"/><circle cx="33" cy="38" r="3"/></g></svg>]],
    yarn = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><circle cx="22" cy="26" r="17"/><path d="M6 22q16-2 32 8"/><path d="M8 34q14 0 28-12"/><path d="M16 11q4 16 14 31"/><path d="M32 6l12 12"/></g></svg>]],
    wallet = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="12" width="38" height="26" rx="3"/><path d="M5 19h38"/><rect x="29" y="24" width="14" height="8" rx="2"/></g><circle cx="35" cy="28" r="1.8" fill="#000000"/></svg>]],
    tasks = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M19 12h25M19 24h25M19 36h25"/><path d="M5 12l3 3 6-6M5 24l3 3 6-6M5 36l3 3 6-6"/></g></svg>]],
    more = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="#000000"><circle cx="11" cy="24" r="4"/><circle cx="24" cy="24" r="4"/><circle cx="37" cy="24" r="4"/></g></svg>]],
    -- Sleep screen v2.0: category, section, data-type and weather shapes.
    ["list"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="8" width="30" height="36" rx="3"/><rect x="17" y="4" width="14" height="8" rx="2"/><path d="M16 22h16M16 30h16M16 37h9"/></g></svg>]],
    ["check"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M8 25l11 11 21-23"/></g></svg>]],
    ["fork"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M12 5v14q0 5 5 5v19M17 5v12M22 5v14q0 5-5 5"/><path d="M34 43V5q-7 4-7 16v6h7"/></g></svg>]],
    ["broom"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M38 5L24 24"/><path d="M24 24l-8-5-9 13 4 3-3 7 7-4 3 4 13-9z"/><path d="M13 31l7 5M17 27l7 5"/></g></svg>]],
    ["paw"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><ellipse cx="24" cy="33" rx="9" ry="7"/><circle cx="12" cy="21" r="4"/><circle cx="19" cy="12" r="4"/><circle cx="29" cy="12" r="4"/><circle cx="36" cy="21" r="4"/></g></svg>]],
    ["calendar"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="9" width="36" height="33" rx="3"/><path d="M6 18h36M15 5v8M33 5v8"/><path d="M14 26h4M22 26h4M30 26h4M14 34h4M22 34h4"/></g></svg>]],
    ["clock"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><circle cx="24" cy="24" r="18"/><path d="M24 13v11l7 5"/></g></svg>]],
    ["plane"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M44 8L4 22l14 5 5 14 6-10 9 6z"/><path d="M18 27l26-19"/></g></svg>]],
    ["satellite"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><rect x="19" y="19" width="10" height="10" transform="rotate(45 24 24)"/><path d="M17 17l-5-5M31 31l5 5"/><rect x="3" y="7" width="12" height="7" transform="rotate(45 9 10.5)"/><rect x="33" y="34" width="12" height="7" transform="rotate(45 39 37.5)"/></g></svg>]],
    ["refresh"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M40 16A17 17 0 0 0 9 18"/><path d="M40 6v10H30"/><path d="M8 32a17 17 0 0 0 31-2"/><path d="M8 42V32h10"/></g></svg>]],
    ["warn"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M24 5L3 42h42z"/><path d="M24 18v12"/><circle cx="24" cy="36" r="0.5"/></g></svg>]],
    ["sun"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><circle cx="24" cy="24" r="8"/><path d="M24 4v6M24 38v6M4 24h6M38 24h6M10 10l4 4M34 34l4 4M10 38l4-4M34 14l4-4"/></g></svg>]],
    ["sun-cloud"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><circle cx="17" cy="16" r="6"/><path d="M17 4v3M5 16h3M8 7l2 2M26 7l-2 2"/><path d="M15 40h22a8 8 0 0 0 0-16 11 11 0 0 0-21 3 7 7 0 0 0-1 13z"/></g></svg>]],
    ["cloud"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M13 38h24a9 9 0 0 0 0-18 12 12 0 0 0-23 3 8 8 0 0 0-1 15z"/></g></svg>]],
    ["fog"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M13 28h24a8 8 0 0 0 0-16 11 11 0 0 0-21 3 7 7 0 0 0-3 13z"/><path d="M8 35h32M12 42h24"/></g></svg>]],
    ["rain"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M13 30h24a8 8 0 0 0 0-16 11 11 0 0 0-21 3 7 7 0 0 0-3 13z"/><path d="M16 36l-2 6M24 36l-2 6M32 36l-2 6"/></g></svg>]],
    ["snow"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M13 30h24a8 8 0 0 0 0-16 11 11 0 0 0-21 3 7 7 0 0 0-3 13z"/><path d="M16 37v6M13 40h6M30 37v6M27 40h6"/></g></svg>]],
    ["storm"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M13 30h24a8 8 0 0 0 0-16 11 11 0 0 0-21 3 7 7 0 0 0-3 13z"/><path d="M25 32l-5 7h7l-4 7"/></g></svg>]],
    ["umbrella"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M4 24a20 20 0 0 1 40 0z"/><path d="M24 24v14a4 4 0 0 1-8 0"/><path d="M24 4v2"/></g></svg>]],
    ["drop"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M24 5C17 16 12 23 12 30a12 12 0 0 0 24 0c0-7-5-14-12-25z"/></g></svg>]],
    ["wind"] = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M4 18h26a6 6 0 1 0-6-6"/><path d="M4 26h34a6 6 0 1 1-6 6"/><path d="M4 34h16"/></g></svg>]],
}
-- Q100: the dashboard's light box — a dim sun (short rays) and the light off
-- (crossed out, white gap around the slash like Phosphor's *Slash icons).
ICON_SVG.sun_dim = [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48"><g fill="none" stroke="#000000" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><circle cx="24" cy="24" r="9"/><path d="M24 7v2M24 39v2M7 24h2M39 24h2M12 12l1 1M35 35l1 1M12 36l1-1M35 13l1-1"/></g></svg>]]
ICON_SVG.sun_off = ICON_SVG.sun:gsub("</svg>$", [[<path d="M7 7l34 34" stroke="#FFFFFF" stroke-width="9" stroke-linecap="round"/><path d="M7 7l34 34" stroke="#000000" stroke-width="3" stroke-linecap="round"/></svg>]])
local ICON_DIR = DataStorage:getDataDir() .. "/cache/readingos-icons"

--- Path of the cached SVG for an inline icon, written on first use (or when
--- the shape changed size, i.e. after an update). nil when the cache dir is
--- not writable — the caller then draws the empty box instead.
local function iconFile(name, svg)
    local path = ICON_DIR .. "/" .. name .. ".svg"
    local ok, size = pcall(function() return lfs.attributes(path, "size") end)
    if ok and size == #svg then return path end
    pcall(function() lfs.mkdir(ICON_DIR) end)
    local fh = io.open(path, "w")
    if not fh then return nil end
    fh:write(svg)
    fh:close()
    return path
end

--- A square icon `size` px wide: a KOReader icon by name, or one of ICON_SVG.
function icon(name, size)
    local ok, w = pcall(function()
        local svg = ICON_SVG[name]
        if svg then
            local file = iconFile(name, svg)
            if not (file and IconWidget) then return nil end
            -- A white twin keeps its alpha: KOReader flattens other icons onto white (1252).
            return IconWidget:new { file = file, width = size, height = size, alpha = name:match("_w$") and true or nil }
        end
        if not IconWidget then return nil end
        return IconWidget:new { icon = name, width = size, height = size }
    end)
    if ok and w then return w end
    return CenterContainer:new { dimen = Geom:new { w = size, h = size }, HorizontalSpan:new { width = size } }
end

--- The battery glance: a body filled to the charge level plus the nub. Drawn
--- from ProgressWidget + LineWidget rather than a glyph — nothing to verify
--- on the panel, and it reads at a glance the way the phone's does.
local function batteryIcon(fraction, h)
    local body_w = math.floor(h * 2)
    return HorizontalGroup:new {
        ProgressWidget:new {
            width = body_w, height = h, percentage = fraction,
            margin_h = 0, margin_v = 0, radius = Screen:scaleBySize(1),
            bordersize = Screen:scaleBySize(1), fillcolor = Blitbuffer.COLOR_BLACK,
        },
        LineWidget:new {
            dimen = Geom:new { w = Screen:scaleBySize(2), h = math.floor(h / 2) },
            background = Blitbuffer.COLOR_BLACK,
        },
    }
end

-- Front light: PW3 has 25 levels (0–24), so one tap moves two — twelve taps
-- end to end. Q100 (2.16.3): the sun says where the light is — crossed out at
-- 0 (no number), a dim sun up to a third of the range, the full sun above.
local LIGHT_STEP = 2
--- The level's number ("" when off) and its sun: `base` is "sun" on the
--- dashboard, "k_sun" in KUCHNIA; `max` is the hardware's top level.
local function lightLabel(level, base, max)
    if level <= 0 then return "", base .. "_off" end
    return tostring(level), level * 3 <= (max or 24) and (base .. "_dim") or base
end

-- Most task rows the dashboard previews; the server sends the same number
-- (PREVIEW_ROWS in hooome), and the layout drops rows until the card fits.
local PREVIEW_MAX = 8

--[[ The dashboard.

     Rows register their screen-space y range as they are laid out, so a tap is
     resolved by position. Giving every row its own InputContainer would mean
     hundreds of gesture ranges on a 1 GHz CPU — exactly the thing that makes a
     Kindle feel broken. ]]
local Dashboard = InputContainer:extend {
    data = nil,
    age = nil,
    plugin = nil,
    hit = nil,       -- ordered { y1, y2, kind, id, screen, label }
    opened_at = nil,
}

function Dashboard:init()
    self.hit = {}
    self.opened_at = os.time()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "dashboard" -- Phone Companion V2: identifies this widget to executeRemoteCommand

    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            Hold = { GestureRange:new { ges = "hold", range = self.dimen } },
            SwipeBack = { GestureRange:new { ges = "swipe", range = self.dimen } },
        }
    end
    -- Kindles with a physical Back key should honour it too; on a PW3 this is
    -- inert, and costs nothing.
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    self[1] = self:build()
    self:scheduleAuto()
end

-- Timed refresh (Q211): the same one setting as KUCHNIA and TERAZ
-- (Kitchen.cfg: SAMO SIĘ ODŚWIEŻA + CO ILE + the CISZA windows), planned by the
-- same Quiet.next. Inside a quiet window nothing is fetched; the quiet start
-- puts the light out and the quiet end brings it back (Kitchen.onEvent).
-- Only the screen on top acts: while KUCHNIA/TERAZ/anything else covers the
-- dashboard its tick just re-arms, so a quiet start is never acted on twice
-- and a rebuild never swaps the hit map out from under the user. Also skipped
-- when asleep (UIManager's clock does not tick in suspend, so every wake finds
-- this task overdue — including the RTC bounce that redraws the sleep screen)
-- and when the radio is down (request() would block for its socket timeout).
-- A skipped tick consumes nothing and re-plans from the clock.
function Dashboard:scheduleAuto()
    if not self.auto_cb then
        self.auto_cb = function() self:autoTick() end
    end
    UIManager:unschedule(self.auto_cb)
    self.next_event = nil
    if self.closed then return end
    local ev = ReadingOS._Kitchen.plan(os.time())
    self.next_event = ev
    if ev then UIManager:scheduleIn(math.max(1, ev.at - os.time()), self.auto_cb) end
end

function Dashboard:autoTick()
    if self.closed then return end
    local ev, now = self.next_event, os.time()
    if ev and now < ev.at then -- the timer runs on its own clock; a second early is not yet
        return UIManager:scheduleIn(ev.at - now, self.auto_cb)
    end
    local asleep = Device.screen_saver_mode or self.plugin.simulated_wakeup
    if ev and not asleep and UIManager:getTopmostVisibleWidget() == self then
        local K = ReadingOS._Kitchen
        if K.onEvent(self.plugin, ev, K.cfg()) then
            local ok, connected = pcall(function() return NetworkMgr:isConnected() end)
            if ok and connected then
                track("home", "auto_refresh")
                self.plugin:refreshInto(self)
            end
        end
    end
    self:scheduleAuto()
end

function Dashboard:cancelAuto()
    self.closed = true
    if self.auto_cb then UIManager:unschedule(self.auto_cb) end
    if self.undo_cb then UIManager:unschedule(self.undo_cb) end
end

--- Register a tap target covering the next `height` pixels.
function Dashboard:claim(y, height, target)
    target.y1 = y
    target.y2 = y + height
    self.hit[#self.hit + 1] = target
    return y + height
end

--- HEADER (one bordered strip: clock | date | weather | Wi-Fi icon + SSID +
--- dot | version | battery — vertical rules between, the SSID the only part
--- that may truncate), then CO CZYTAM (the book's real cover) with the front
--- light box beside it, the same height, then ZADANIA as one full-width
--- preview card that opens the full task view, then a five-item icon BOTTOM
--- NAV pinned to the bottom: ZAMKNIJ, ZAKUPY and DOM with count badges,
--- CRAFTSSS, WIĘCEJ (2026-09-24, leo). DOM/ZAKUPY/CRAFTSSS are nav keys, not
--- cards; RACHUNKI, NAUKA, Notatki and Artykuły live in WIĘCEJ.
---
--- The screen never scrolls, so ZADANIA is laid out against a measured
--- budget (everything above it + the pinned nav) and, when a busy day does
--- not fit, re-laid with fewer preview rows. One row always fits, so the
--- nav always does.
function Dashboard:build()
    local W, H = Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(18)
    local cw = W - 2 * pad
    local d = self.data or {}
    local rows = {}
    local y = pad -- running screen-space offset used for hit registration

    -- A± text step (the shared readingos_kitchen_font): text faces and the rows
    -- that hold them multiply by sz.z; padding, icons, cover, chevrons, MIN_TAP,
    -- the nav and the A±/☼ row stay put (same rule as the kitchen rail). The
    -- Kitchen block is defined further down, so it is reached at call time.
    local sz = { z = ReadingOS._Kitchen.zoom() }
    sz.f = function(n) return dashFace(n * sz.z) end

    -- Text scales; fingers do not. Rows that can be tapped keep a floor of
    -- MIN_TAP so shrinking the font makes the dashboard denser rather than
    -- unusable — at 50 % an unclamped row would be a ~16 px target.
    local h_label = Screen:scaleBySize(SIZE_LABEL * 2 * FONT_SCALE) -- nav only: not scaled
    local h_row = math.max(MIN_TAP, Screen:scaleBySize(SIZE_ROW * 2 * FONT_SCALE * sz.z))
    local h_meta = Screen:scaleBySize(SIZE_META * 1.7 * FONT_SCALE * sz.z)

    local bord = Screen:scaleBySize(1)
    local card_pad = Screen:scaleBySize(9)
    local iw = cw - 2 * (bord + card_pad) -- width inside any card
    local gray = Blitbuffer.COLOR_GRAY_5

    local function size(widget, fallback)
        local ok, s = pcall(function() return widget:getSize() end)
        return (ok and s and s.h and s.h > 0) and s or { w = fallback or 0, h = fallback or 0 }
    end

    -- The height passed in is what the row was *asked* for; what a widget then
    -- renders can differ (a FrameContainer adds its own border and padding, a
    -- TextWidget rounds to its font metrics). Registering the asked-for height
    -- made every row below a mismatch drift a few pixels further down the
    -- screen, and the drift accumulates — which is why the bottom rows used
    -- to swallow each other's taps. Measure the widget instead and the whole
    -- column stays honest, top to bottom.
    local function add(widget, height, target)
        rows[#rows + 1] = widget
        local real = size(widget, height).h
        if target then y = self:claim(y, real, target) else y = y + real end
    end
    local function gap(px)
        local h = Screen:scaleBySize(px)
        rows[#rows + 1] = VerticalSpan:new { width = h }
        y = y + h
    end
    local function vline(h)
        return LineWidget:new { dimen = Geom:new { w = bord, h = h }, background = Blitbuffer.COLOR_BLACK }
    end
    local function hline(w)
        return LineWidget:new { dimen = Geom:new { w = w, h = bord }, background = Blitbuffer.COLOR_BLACK }
    end
    local function text(s, f, opts)
        opts = opts or {}
        return TextWidget:new { text = s, face = f, bold = opts.bold, max_width = opts.max_width,
            fgcolor = opts.gray and gray or nil }
    end
    --- One row of a card: left text, optional right widget, fixed height.
    local function cardRow(h, left, right)
        local group = OverlapGroup:new { dimen = Geom:new { w = iw, h = h } }
        table.insert(group, LeftContainer:new { dimen = Geom:new { w = iw, h = h }, left })
        if right then
            table.insert(group, RightContainer:new { dimen = Geom:new { w = iw, h = h }, right })
        end
        return group
    end

    --- A bordered card built from rows, each row optionally its own tap
    --- target. Hit regions come from each row's measured height at its real
    --- offset inside the frame (border + padding) — the same measure-don't-
    --- guess rule add() follows for the column as a whole. Rows register
    --- before the card-wide target, so a row wins over the card's padding.
    local function addCard(items, whole_target)
        local group = VerticalGroup:new { align = "left" }
        for _i, it in ipairs(items) do table.insert(group, it.widget) end
        local frame = FrameContainer:new { bordersize = bord, padding = card_pad, width = cw, radius = 0, group }
        rows[#rows + 1] = frame
        local real = size(frame).h
        local top = y
        local ry = top + bord + card_pad
        for _i, it in ipairs(items) do
            local h = size(it.widget).h
            if it.target then self:claim(ry, h, it.target) end
            ry = ry + h
        end
        if whole_target then self:claim(top, real, whole_target) end
        y = top + real
    end

    -- ---- header. Rule 4 (inert glance, no marker, no reaction): device data
    -- (Wi-Fi, version, battery) comes from KOReader's own APIs, never a
    -- network round trip — pcall'd because a hardware quirk must degrade to
    -- "—", not crash the whole dashboard. ZAMKNIJ is no longer up here: the
    -- close action is the first, largest bottom-nav target instead.
    local weather = get("readingos_show_weather") and d.weather or nil
    local weather_text = ""
    if type(weather) == "table" and weather.temp then
        weather_text = string.format("%d°C", weather.temp)
        if weather.stale then weather_text = weather_text .. " ·" end
    end

    -- Offline: the Wi-Fi icon and nothing else. Online it is not drawn at all
    -- (S4): what matters is how old the screen is, and that is "stan na".
    -- Local calls only (never NetworkMgr:isOnline(), which resolves a hostname
    -- with no Lua-side timeout).
    local ok_wifi_on, wifi_on = pcall(function() return NetworkMgr:isWifiOn() end)
    local wifi_off = not (ok_wifi_on and wifi_on)
    if not wifi_off then
        local ok_conn, connected = pcall(function() return NetworkMgr:isConnected() end)
        wifi_off = ok_conn and not connected
    end

    local ok_batt, capacity = pcall(function() return Device:getPowerDevice():getCapacity() end)
    local has_batt = ok_batt and type(capacity) == "number"
    local ok_chg, charging = pcall(function() return Device:getPowerDevice():isCharging() end)
    charging = ok_chg and charging and true or false
    self.drawn_charging = charging -- onCharging compares against it
    -- Battery only when it matters: 20 % or less, or on the cable (⚡ already
    -- renders on the PW3 sleep-screen header).
    local show_batt = has_batt and (charging or capacity <= 20)
    local batt_text = has_batt and (charging and ("\u{26A1}" .. capacity .. "%") or (capacity .. "%")) or "—"

    -- "stan na HH:MM": KUCHNIA's own wording (Kitchen.status) with the time of
    -- the data on screen; the ⚙ button after it (and the text) open the one settings screen.
    local shown_at = self.age and (os.time() - self.age) or self.fetched_at or self.opened_at
    local status_text = ReadingOS._Kitchen.status({ offline = self.age ~= nil, next_event = self.next_event }, shown_at)

    local hdr_h = Screen:scaleBySize(40 * sz.z)
    local seg_pad = Screen:scaleBySize(9)
    local hdr_ico = Screen:scaleBySize(20)
    local hdr_gap = Screen:scaleBySize(6)
    local f_hdr = sz.f(SIZE_META)
    local segs = {
        { widget = text(os.date("%H:%M"), sz.f(SIZE_TITLE), { bold = true }) },
        { widget = text(plDate(), f_hdr), optional = 2 },
    }
    if weather_text ~= "" then segs[#segs + 1] = { widget = text(weather_text, f_hdr), optional = 1 } end
    segs[#segs + 1] = { flex = true }
    if wifi_off then segs[#segs + 1] = { widget = icon("wifi", hdr_ico) } end
    if show_batt then
        local batt_widget = HorizontalGroup:new { text(batt_text, f_hdr) }
        table.insert(batt_widget, HorizontalSpan:new { width = hdr_gap })
        table.insert(batt_widget, batteryIcon(math.max(0, math.min(capacity, 100)) / 100, Screen:scaleBySize(11)))
        segs[#segs + 1] = { widget = batt_widget }
    end
    -- ⚙ (2.18.2): an outlined icon button, the last cell of the strip
    segs[#segs + 1] = { widget = ReadingOS._Kitchen.settingsBtn(hdr_h - 2 * Screen:scaleBySize(4)), btn = true }
    for _i, sg in ipairs(segs) do
        if not sg.flex then sg.w = size(sg.widget).w + 2 * seg_pad end
    end
    local hdr_inner = cw - 2 * bord
    local function usedWidth()
        local used = (#segs - 1) * bord
        for _i, sg in ipairs(segs) do used = used + (sg.w or 0) end
        return used
    end
    -- the status gets at least a third of the strip; weather, then the date, give way first
    local status_min = math.floor(cw / 3)
    for drop = 1, 2 do
        if hdr_inner - usedWidth() >= status_min then break end
        for i, sg in ipairs(segs) do
            if sg.optional == drop then table.remove(segs, i); break end
        end
    end
    local flex_w = math.max(status_min, hdr_inner - usedWidth())
    local header = HorizontalGroup:new {}
    local seg_x, status_x1, status_x2 = pad + bord, nil, nil
    local gear_x1, gear_x2
    for i, sg in ipairs(segs) do
        if i > 1 then
            table.insert(header, vline(hdr_h))
            seg_x = seg_x + bord
        end
        local w = sg.flex and flex_w or sg.w
        local inner_w = sg.flex and (w - 2 * seg_pad) or nil
        table.insert(header, CenterContainer:new {
            dimen = Geom:new { w = w, h = hdr_h },
            sg.flex and text(status_text, f_hdr, { max_width = inner_w }) or sg.widget })
        if sg.flex then status_x1, status_x2 = seg_x, seg_x + w end
        if sg.btn then gear_x1, gear_x2 = seg_x, seg_x + w end
        seg_x = seg_x + w
    end
    local hdr_top = y
    add(FrameContainer:new { bordersize = bord, padding = 0, width = cw, radius = 0, header }, hdr_h)
    if status_x1 then
        self.hit[#self.hit + 1] = { kind = "settings", label = "status",
            x1 = status_x1, x2 = status_x2, y1 = hdr_top, y2 = y }
    end
    if gear_x1 then
        self.hit[#self.hit + 1] = { kind = "settings", label = "gear",
            x1 = gear_x1, x2 = gear_x2, y1 = hdr_top, y2 = y }
    end
    gap(8)

    -- (the undo is a footer row above the nav now, from plugin.last_act; the
    -- server's d.undo is not drawn)

    -- ---- update banner. Announces itself on the dashboard rather than in a
    -- popup: you came here to read, and a modal on arrival would be an ambush.
    if self.plugin.update_ready then
        add(lrRow(cw, h_row, "AKTUALIZACJA  v" .. tostring(self.plugin.update_ready),
            "zainstaluj  >", sz.f(SIZE_LABEL), sz.f(SIZE_META), true),
            h_row, { kind = "update", label = "update" })
        gap(8)
    end

    -- ---- footer text, decided once (it spends a hint) and drawn inside the
    -- budgeted block below.
    local foot = ""
    if self.age then
        foot = string.format("offline · dane sprzed %d h", math.floor(self.age / 3600))
    else
        local left = tonumber(get("readingos_hints_left")) or 0
        if left > 0 then
            foot = "· " .. HINTS[(left % #HINTS) + 1] .. " ·"
            set("readingos_hints_left", left - 1)
        end
    end

    -- ---- what the cards must fit above: the pinned nav.
    local nav_ico = Screen:scaleBySize(24)
    local nav_h = math.max(MIN_TAP, nav_ico + Screen:scaleBySize(4) + h_label + Screen:scaleBySize(12))
    local nav_rule = Screen:scaleBySize(2)
    -- ---- the undo footer: only while the shared record is live (this Kindle's
    -- own last act, from any screen). A tap on e-ink lands a row off more often
    -- than on a phone, so the way back is a visible row, not a hidden gesture.
    local act = self.plugin.liveAct and self.plugin:liveAct()
    local foot_h = act and (h_row + Screen:scaleBySize(6)) or 0
    -- the A±/☼ row sits between the undo footer and the nav (S4)
    local ctl_h = MIN_TAP
    local ctl_gap = Screen:scaleBySize(6)
    local limit = H - pad - nav_rule - nav_h - foot_h - ctl_h - ctl_gap
    UIManager:unschedule(self.undo_cb)
    if act and not self.closed then
        self.undo_cb = self.undo_cb or function() self:rebuildForUndo() end
        UIManager:scheduleIn(ReadingOS.UNDO_S - (os.time() - act.at) + 1, self.undo_cb)
    end

    local chev = Screen:scaleBySize(18)
    local f_head = sz.f(SIZE_HEAD)
    local ico_col = Screen:scaleBySize(56)
    local chev_col = chev + Screen:scaleBySize(6)

    -- ▲ counts tasks only. What is missing at home is the DOM key's badge now,
    -- so the same fact is never on screen twice.
    local overdue, out = 0, 0
    for _i, t in ipairs(d.tasks or {}) do if t.sym == "▲" then overdue = overdue + 1 end end
    for _i, hh in ipairs(d.house or {}) do if hh.state == "out" then out = out + 1 end end

    local totals = d.totals or {}
    local tb = totals.task_buckets or {}
    local tparts = {}
    if (tb.past or 0) > 0 then tparts[#tparts + 1] = tb.past .. " zaległe" end
    if (tb.today or 0) > 0 then tparts[#tparts + 1] = tb.today .. " dziś" end
    if (tb.tmrw or 0) > 0 then tparts[#tparts + 1] = tb.tmrw .. " jutro" end
    local summary = table.concat(tparts, " · ")
    if summary == "" and totals.tasks and totals.tasks > 0 then summary = tostring(totals.tasks) end
    local tasks = d.preview_tasks or d.tasks or {}
    local show_preview = get("readingos_show_tasks_preview")
    local show_counts = get("readingos_show_counts")
    local shopping = d.shopping or { total = 0 }

    -- CO CZYTAM's lead column: the book's real cover where the other cards
    -- have an icon. No cover on this device (not in the cover browser's
    -- cache, no open document) → KOReader's own book icon, same column,
    -- nothing broken. Built once: an ImageWidget scales its BlitBuffer on
    -- first measure, and that work is not repeated.
    local ico = Screen:scaleBySize(34)
    local book = self.plugin:currentBook(d)
    local cover_w, cover_h = Screen:scaleBySize(60), Screen:scaleBySize(82)
    local ok_cov, cover_bb = false, nil
    if get("readingos_show_cover") then
        ok_cov, cover_bb = pcall(function() return self.plugin:bookCover(book.title) end)
    end
    local lead, lead_w = icon("book.opened", ico), ico_col
    if ok_cov and cover_bb and ImageWidget then
        local ok_img, img = pcall(function()
            return ImageWidget:new { image = cover_bb, image_disposable = false,
                width = cover_w, height = cover_h, scale_factor = 0 }
        end)
        if ok_img and img then
            lead = FrameContainer:new { bordersize = bord, padding = 0, radius = 0, img }
            lead_w = cover_w + 2 * bord + Screen:scaleBySize(14)
        end
    end

    local function cardTitle(label, count)
        local g = HorizontalGroup:new { text(label, f_head, { bold = true }) }
        if count and count ~= "" then
            table.insert(g, HorizontalSpan:new { width = Screen:scaleBySize(12) })
            table.insert(g, text(count, f_head))
        end
        return g
    end

    -- ---- CO CZYTAM: the full width (the light switch moved to the A±/☼ row
    -- above the nav, S4).
    local book_cw = cw
    local book_iw = book_cw - 2 * (bord + card_pad)
    do
        local bw = book_iw - lead_w - chev_col
        local content = VerticalGroup:new { align = "left",
            text(book.title, sz.f(SIZE_ROW), { max_width = bw }) }
        if book.author ~= "" or book.percent ~= "" then
            local meta = HorizontalGroup:new {}
            if book.author ~= "" then
                table.insert(meta, text(book.author, sz.f(SIZE_META), { gray = true, max_width = math.floor(bw * 0.7) }))
                table.insert(meta, HorizontalSpan:new { width = Screen:scaleBySize(14) })
            end
            if book.percent ~= "" then table.insert(meta, text(book.percent, sz.f(SIZE_META))) end
            table.insert(content, meta)
        end
        table.insert(content, VerticalSpan:new { width = Screen:scaleBySize(6) })
        table.insert(content, ProgressWidget:new {
            width = bw, height = Screen:scaleBySize(5), percentage = book.fraction or 0,
            margin_h = 0, margin_v = 0, bordersize = bord, radius = Screen:scaleBySize(2),
            fillcolor = Blitbuffer.COLOR_BLACK,
        })
        local body = VerticalGroup:new { align = "left",
            cardTitle("CO CZYTAM"),
            VerticalSpan:new { width = Screen:scaleBySize(2) },
            content,
        }
        local body_h = math.max(size(lead).h, size(body).h)
        local inner = OverlapGroup:new { dimen = Geom:new { w = book_iw, h = body_h } }
        table.insert(inner, LeftContainer:new { dimen = Geom:new { w = book_iw, h = body_h },
            HorizontalGroup:new {
                CenterContainer:new { dimen = Geom:new { w = lead_w, h = body_h }, lead },
                body,
            } })
        table.insert(inner, RightContainer:new { dimen = Geom:new { w = book_iw, h = body_h },
            icon("chevron.right", chev) })
        local book_frame = FrameContainer:new { bordersize = bord, padding = card_pad, width = book_cw, radius = 0, inner }
        local book_h = size(book_frame).h
        local top = y
        local book_row = HorizontalGroup:new { align = "top", book_frame }
        add(book_row, book_h)
        self.hit[#self.hit + 1] = { kind = "continue", label = "continue",
            x1 = pad, x2 = pad + book_cw, y1 = top, y2 = top + book_h }
        gap(10)
    end

    --- ZADANIA, at a given number of preview rows. A preview and nothing
    --- else (leo, 2026-09-24): the rows are not targets, the whole card is,
    --- and it opens the full view with its filters. Acting on a task happens
    --- there, one screen deeper — never on the glance screen.
    local function layoutTasks(max_tasks)
        local task_items = {}
        local chevron_used = false
        local function chevron()
            if chevron_used then return nil end
            chevron_used = true
            return icon("chevron.right", chev)
        end
        if overdue > 0 then
            task_items[#task_items + 1] = {
                widget = cardRow(h_row, text("▲  " .. overdue .. " PO TERMINIE", f_head, { bold = true, max_width = iw - chev - hdr_gap }), chevron()),
            }
            task_items[#task_items + 1] = { widget = hline(iw) }
        end
        local summary_widget = HorizontalGroup:new { text("ZADANIA", f_head, { bold = true }) }
        if summary ~= "" then
            table.insert(summary_widget, HorizontalSpan:new { width = Screen:scaleBySize(14) })
            table.insert(summary_widget, text(summary, f_head, { max_width = iw - chev - Screen:scaleBySize(90) }))
        end
        task_items[#task_items + 1] = { widget = cardRow(h_row, summary_widget, chevron()) }
        -- Preview off: the header line alone, still the way into the task view.
        if show_preview and #tasks == 0 then
            task_items[#task_items + 1] = { widget = cardRow(h_row, text("nic na mnie", sz.f(SIZE_META), { gray = true })) }
        elseif show_preview then
            task_items[#task_items + 1] = { widget = hline(iw) }
            for i = 1, math.min(max_tasks, #tasks) do
                local it = tasks[i]
                task_items[#task_items + 1] = {
                    widget = lrRow(iw, h_row, rowText(it), it.meta, sz.f(SIZE_ROW), sz.f(SIZE_META), false),
                }
            end
        end
        addCard(task_items, { screen = "tasks", label = "tasks-card" })

        -- footer: staleness / one rotating hint, inert, glance-only.
        if foot ~= "" then
            gap(10)
            local ft = text(foot, sz.f(SIZE_META), { gray = true })
            local fh = size(ft, h_meta).h
            add(CenterContainer:new { dimen = Geom:new { w = cw, h = fh }, ft }, fh)
        end
    end

    -- As many preview rows as fit (the server sends up to eight), fewest one.
    for n = show_preview and PREVIEW_MAX or 1, 1, -1 do
        local rows_n, hit_n, y0 = #rows, #self.hit, y
        layoutTasks(n)
        if y <= limit or n == 1 then break end
        for k = #rows, rows_n + 1, -1 do rows[k] = nil end
        for k = #self.hit, hit_n + 1, -1 do self.hit[k] = nil end
        y = y0
    end

    -- ---- bottom nav: five equal icon+label targets pinned to the very bottom
    -- of the screen, ZAMKNIJ first — the one way out of the whole screen. The
    -- spacer below is computed from `y`, the REAL running offset every add()
    -- above already measured via getSize() — never an assumed content height.
    local spacer = limit - y
    if spacer > 0 then
        rows[#rows + 1] = VerticalSpan:new { width = spacer }
        y = y + spacer
    end

    --- A nav icon with a count on it: a black pill with white digits, laid
    --- over the icon's top-right corner. The box is exactly the icon's height
    --- (the pill is shorter than the icon), so a badge can never move the nav
    --- or its tap targets. No count → the bare icon, never a "0".
    local function badged(name, count)
        local ic = icon(name, nav_ico)
        if not count or count <= 0 then return ic end
        local badge = FrameContainer:new {
            bordersize = 0, margin = 0, padding = 0,
            padding_left = Screen:scaleBySize(4), padding_right = Screen:scaleBySize(4),
            radius = Screen:scaleBySize(8), background = Blitbuffer.COLOR_BLACK,
            TextWidget:new { text = count > 99 and "99+" or tostring(count), face = dashFace(SIZE_LABEL),
                bold = true, fgcolor = Blitbuffer.COLOR_WHITE },
        }
        local bw = size(badge).w
        local shift = math.floor(bw / 2)
        ic.overlap_offset = { shift, 0 }
        badge.overlap_offset = { nav_ico + shift - math.floor(bw / 2), 0 }
        return OverlapGroup:new { dimen = Geom:new { w = nav_ico + bw, h = nav_ico }, ic, badge }
    end

    if act then
        gap(6)
        if act.undone then
            add(lrRow(cw, h_row, _("Cofnięte: ") .. tostring(act.label), "", sz.f(SIZE_LABEL), sz.f(SIZE_META)), h_row)
        else
            local ubtn = ReadingOS.blackBtn("COFNIJ", sz.f(SIZE_META), Screen:scaleBySize(12), Screen:scaleBySize(3))
            local urow = OverlapGroup:new { dimen = { w = cw, h = h_row } }
            table.insert(urow, LeftContainer:new { dimen = { w = cw, h = h_row },
                TextWidget:new { text = "✓ " .. tostring(act.label), face = sz.f(SIZE_LABEL),
                    max_width = math.max(Screen:scaleBySize(40), cw - ubtn:getSize().w - Screen:scaleBySize(20)) } })
            table.insert(urow, RightContainer:new { dimen = { w = cw, h = h_row }, ubtn })
            add(urow, h_row, { kind = "undo", label = tostring(act.label) })
        end
    end
    -- ---- A−  A+ | ☼−  level  ☼+ : text size (the shared readingos_kitchen_font,
    -- same clamp and greying as the kitchen rail) and the front light (the same
    -- stepLight handler, repainted in place).
    do
        gap(6)
        local K = ReadingOS._Kitchen
        local step = K.fontStep()
        local light = self.plugin:lightLevel()
        local light_max = light and self.plugin:lightMax()
        local cells = {}
        local function label(str, off, target)
            local t = text(str, dashFace(SIZE_TITLE), { bold = true })
            t.fgcolor = off and Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_BLACK
            cells[#cells + 1] = { widget = t, target = (not off) and target or nil, t = t }
            return t
        end
        label("A−", step <= K.ZOOM_MIN, { kind = "zoom", delta = -1, label = "zoom_down" })
        label("A+", step >= K.ZOOM_MAX, { kind = "zoom", delta = 1, label = "zoom_up" })
        if light then
            self.light_down = label("☼−", light <= 0, { kind = "light", delta = -LIGHT_STEP, label = "light_down" })
            local lbl, sun = lightLabel(light, "sun", light_max)
            self.light_text = text(lbl, dashFace(SIZE_META), { bold = true })
            self.light_icon = sun
            self.light_group = HorizontalGroup:new { align = "center",
                icon(sun, Screen:scaleBySize(12)),
                HorizontalSpan:new { width = light > 0 and Screen:scaleBySize(2) or 0 },
                self.light_text,
            }
            cells[#cells + 1] = { widget = self.light_group }
            self.light_up = label("☼+", light_max and light >= light_max, { kind = "light", delta = LIGHT_STEP, label = "light_up" })
        end
        local n = #cells
        local inner = cw - 2 * bord - (n - 1) * bord
        local row = HorizontalGroup:new {}
        local cx, ctl_top = pad + bord, y
        for i, c in ipairs(cells) do
            local w = math.floor(inner / n) + (i <= inner % n and 1 or 0)
            if i > 1 then
                table.insert(row, vline(ctl_h - 2 * bord))
                cx = cx + bord
            end
            table.insert(row, CenterContainer:new { dimen = Geom:new { w = w, h = ctl_h - 2 * bord }, c.widget })
            if c.target then
                c.target.x1, c.target.x2, c.target.y1, c.target.y2 = cx, cx + w, ctl_top, ctl_top + ctl_h
                self.hit[#self.hit + 1] = c.target
            end
            cx = cx + w
        end
        self.light_region = Geom:new { x = pad, y = ctl_top, w = cw, h = ctl_h }
        add(FrameContainer:new { bordersize = bord, padding = 0, margin = 0, width = cw, radius = 0, row }, ctl_h)
    end

    add(rule(cw), nav_rule)
    local nav_items = {
        { icon = "k_tasks", label = "ZADANIA", target = { screen = "tasks", label = "tasks" } },
        { icon = "k_cook", label = "KUCHNIA", target = { screen = "kitchen", label = "kitchen" } },
        { icon = "yarn", label = "CRAFTSSS", target = { screen = "crafts", label = "crafts" } },
        { icon = "more", label = "WIĘCEJ", target = { kind = "more", label = "more" } },
    }
    local seg_w = math.floor(cw / #nav_items)
    local nav_group = HorizontalGroup:new {}
    for i, it in ipairs(nav_items) do
        if i > 1 then table.insert(nav_group, vline(nav_h)) end
        table.insert(nav_group, CenterContainer:new {
            dimen = Geom:new { w = seg_w - bord, h = nav_h },
            VerticalGroup:new { align = "center",
                badged(it.icon, tonumber(it.count)),
                VerticalSpan:new { width = Screen:scaleBySize(4) },
                text(it.label, dashFace(SIZE_LABEL), { max_width = seg_w - 2 * bord }),
            },
        })
    end
    local nav_ty = y
    add(nav_group, nav_h)
    for i, it in ipairs(nav_items) do
        local x1 = pad + (i - 1) * seg_w
        local x2 = (i == #nav_items) and (pad + cw) or (pad + i * seg_w)
        local target = { screen = it.target.screen, kind = it.target.kind, label = it.target.label }
        target.y1, target.y2, target.x1, target.x2 = nav_ty, y, x1, x2
        self.hit[#self.hit + 1] = target
    end

    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = pad,
        width = W,
        height = Screen:getHeight(),
        VerticalGroup:new { align = "left", unpack(rows) },
    }
end

-- x is optional on purpose: every full-width row registers without one, and
-- only the side-by-side tiles at the bottom care which half was hit.
function Dashboard:targetAt(x, y)
    for _i, t in ipairs(self.hit) do
        if y >= t.y1 and y < t.y2
            and (not t.x1 or x >= t.x1)
            and (not t.x2 or x < t.x2) then
            return t
        end
    end
    return nil
end

function Dashboard:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end -- taps on inert areas do nothing, by design
    self.plugin:handle(self, t, false)
    return true
end

-- Rule 1: a long press only ever duplicates something a tap can already reach.
function Dashboard:onHold(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end
    self.plugin:handle(self, t, true)
    return true
end

function Dashboard:onSwipeBack(_arg, ges)
    if ges.direction == "east" then self:onClose() end
    return true
end

function Dashboard:onClose()
    track("home", "close", nil, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

--- KOReader broadcasts Charging/NotCharging on plug/unplug: rebuild from the
--- data already held (no request) so the header's ⚡ follows the cable.
--- Only on a real change: build() reads isCharging (a powerd lipc call), and
--- on the PW3 rebuilding on every event ended in ~120 isCharging reads/s that
--- froze KOReader (2026-10-21) — powerd apparently answers a read with a fresh
--- notCharging event. The event name is the state; never read isCharging here.
function Dashboard:rebuildForCharging(charging)
    if charging == self.drawn_charging then return end
    self.drawn_charging = charging -- before build(): an event fired by its own read must match
    local stale_root = self[1]
    self[1] = nil
    if stale_root and stale_root.free then pcall(function() stale_root:free() end) end
    self.hit = {}
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end
--- The COFNIJ window ran out (or an undo changed the row): rebuild from the
--- data already held, no request.
function Dashboard:rebuildForUndo()
    if self.closed then return end
    local stale_root = self[1]
    self[1] = nil
    if stale_root and stale_root.free then pcall(function() stale_root:free() end) end
    self.hit = {}
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end
function Dashboard:onCharging() self:rebuildForCharging(true) end
function Dashboard:onNotCharging() self:rebuildForCharging(false) end

function Dashboard:onCloseWidget()
    self:cancelAuto()
    UIManager:setDirty(nil, "full")
end

-- ------------------------------------------------------------------ screens

--- The hero book.
---
--- What the reading board in tasksss shows wins over whatever file happens to
--- be open here (leo, 2026-08-20): the board is the record of what is being
--- read, and it is right even when the last thing opened on the Kindle was a
--- leaflet. The open document still decides whether CZYTAJ DALEJ has anywhere
--- to go, because only KOReader knows that.
--- @param d table|nil the dashboard payload
function ReadingOS:currentBook(d)
    local ui = self.ui
    local doc = ui and ui.document
    local server = d and d.book
    if type(server) == "table" and server.title and server.title ~= "" then
        return {
            title = server.title,
            author = server.author or "",
            fraction = tonumber(server.fraction) or 0,
            percent = server.percent or "",
            open = doc ~= nil,
        }
    end
    if not doc then
        return { title = "nie ma otwartej książki", author = "", fraction = 0, percent = "", open = false }
    end
    local ok, info = pcall(function()
        local props = (doc.getProps and doc:getProps()) or {}
        local title = props.title
        if not title or title == "" then
            local _dir, name = util.splitFilePathName(doc.file or "")
            title = (name or "book"):gsub("%.%w+$", "")
        end
        local percent
        if doc.info and doc.info.has_pages then
            percent = ui.paging and ui.paging:getLastPercent()
        else
            percent = ui.rolling and ui.rolling:getLastPercent()
        end
        percent = math.max(0, math.min(tonumber(percent) or 0, 1))
        return {
            title = title,
            author = props.authors or "",
            fraction = percent,
            percent = string.format("%d%%", math.floor(percent * 100 + 0.5)),
            open = true,
        }
    end)
    if not ok or not info then
        return { title = "książka", author = "", fraction = 0, percent = "", open = true }
    end
    return info
end


-- BEGIN reading-pure (test_reading_list.lua runs this region on its own)
--- Title as a comparison key: case-folded, punctuation and spacing dropped.
local function titleKey(s)
    return (tostring(s or ""):lower():gsub("[%s%p]", ""))
end

local function titleMatches(key, other)
    local o = titleKey(other)
    if key == "" or o == "" then return false end
    if key == o then return true end
    -- "Gadka" vs "Gadka. W sześćdziesiąt języków…": the board and the file's
    -- metadata do not always agree on the subtitle. Eight characters so a
    -- one-word title cannot claim every book that starts the same way.
    local short = #key < #o and key or o
    return #short >= 8 and (key:sub(1, #short) == o:sub(1, #short))
end

-- Positions from two readers of the same chapter differ by about 1 %
-- (r/xteinkereader), so less than half a percent ahead is noise, not progress.
local READING_JUMP_MIN = 0.005

--- Payload text only: KOReader's JSON null is a truthy table, never text.
local function readingStr(v)
    if type(v) == "string" then return v end
    if type(v) == "number" then return tostring(v) end
    return ""
end

local function readingFraction(v)
    return math.max(0, math.min(tonumber(v) or 0, 1))
end

--- "13%", and "<1%" for a book just started (the X4 reports 0.13 %).
local function readingPct(fraction)
    if fraction > 0 and fraction < 0.01 then return "<1%" end
    return string.format("%d%%", math.floor(fraction * 100 + 0.5))
end

--- CO CZYTAM rows from the dashboard's `reading` list (hooome: max 5,
--- newest first): the title, and "X4 · 13% · 13.10 20:27" on the right.
local function readingItems(list)
    local out = {}
    for _, e in ipairs(type(list) == "table" and list or {}) do
        local title = type(e) == "table" and readingStr(e.title) or ""
        if title ~= "" and #out < 5 then
            local meta = {}
            local device = readingStr(e.device)
            if device ~= "" then meta[#meta + 1] = device end
            meta[#meta + 1] = readingPct(readingFraction(e.fraction))
            local when = readingStr(e.when)
            if when ~= "" then meta[#meta + 1] = when end
            out[#out + 1] = { text = title, mandatory = table.concat(meta, " · "), entry = e }
        end
    end
    return out
end

--- The file a CO CZYTAM row opens, or nil (then the plugin asks).
--- Order: the file picked for this title before → the recent file whose
--- partial MD5 is the row's kosync document → a recent file whose title
--- matches. `candidates` = { { file, titles = {…} } }; `exists` and `md5`
--- are passed in so this runs without KOReader.
local function readingPath(entry, saved, candidates, exists, md5)
    local key = titleKey(readingStr(entry.title))
    if key == "" then return nil end
    local s = type(saved) == "table" and saved[key]
    if type(s) == "string" and exists(s) then return s end
    local doc = readingStr(entry.doc):lower()
    if #doc == 32 then
        for _, c in ipairs(candidates) do
            if exists(c.file) and md5(c.file) == doc then return c.file end
        end
    end
    for _, c in ipairs(candidates) do
        for _, t in ipairs(c.titles or {}) do
            if titleMatches(key, t) and exists(c.file) then return c.file end
        end
    end
    return nil
end

--- The question after opening a book, or nil when the newest sync is not
--- ahead of where this Kindle is. Second value: the fraction to jump to.
local function jumpOffer(entry, local_fraction)
    local remote = readingFraction(entry.fraction)
    if remote - (tonumber(local_fraction) or 0) < READING_JUMP_MIN then return nil end
    local device = readingStr(entry.device)
    local when = readingStr(entry.when)
    local pct = readingPct(remote)
    return string.format("%s: %s%s.\nPrzejść do %s?", device ~= "" and device or "Inny czytnik", pct,
        when ~= "" and (" (" .. when .. ")") or "", pct), remote
end
-- END reading-pure

-- ---------------------------------------------------------------- CO CZYTAM

--- Up to 25 recent files with every title each goes by: the cover browser's
--- (what the file browser already extracted — no document is opened) and the
--- file name without its extension.
local function readingCandidates()
    local out = {}
    pcall(function()
        local ok_h, ReadHistory = pcall(require, "readhistory")
        if not (ok_h and type(ReadHistory) == "table" and type(ReadHistory.hist) == "table") then return end
        local ok_b, BookInfoManager = pcall(require, "bookinfomanager")
        if not (ok_b and type(BookInfoManager) == "table") then BookInfoManager = nil end
        for i, it in ipairs(ReadHistory.hist) do
            if i > 25 then break end
            if type(it) == "table" and type(it.file) == "string" then
                local titles = {}
                local info = BookInfoManager and BookInfoManager:getBookInfo(it.file, false)
                if type(info) == "table" and type(info.title) == "string" then titles[#titles + 1] = info.title end
                local _dir, name = util.splitFilePathName(it.file)
                if name then titles[#titles + 1] = (name:gsub("%.%w+$", "")) end
                out[#out + 1] = { file = it.file, titles = titles }
            end
        end
    end)
    return out
end

local function isFile(p)
    return type(p) == "string" and lfs.attributes(p, "mode") == "file"
end

--- Where the open document is, 0..1 (same reading as currentBook).
local function readerFraction(ui)
    local ok, p = pcall(function()
        if ui.document.info and ui.document.info.has_pages then
            return ui.paging and ui.paging:getLastPercent()
        end
        return ui.rolling and ui.rolling:getLastPercent()
    end)
    return ok and readingFraction(p) or 0
end

--- Tell the board which kosync document this file is (CWA rewrites EPUBs on
--- download, so its own checksum table misses them). Once per file, only on
--- Wi-Fi that is already up, never when the row already carries this hash.
local function reportFingerprint(entry, path)
    local ok, md5 = pcall(util.partialMD5, path)
    if not (ok and type(md5) == "string" and #md5 == 32) then return end
    if md5 == readingStr(entry.doc):lower() then return end
    local sent = get("readingos_docs_sent")
    sent = type(sent) == "table" and sent or {}
    if sent[md5] then return end
    local ok_c, connected = pcall(function() return NetworkMgr:isConnected() end)
    if not (ok_c and connected) then return end
    local body = encode({ title = readingStr(entry.title), authors = readingStr(entry.author), doc = md5 })
    local res, err
    if body then res, err = request("POST", baseUrl() .. "/api/readingos/reading/doc", body) end
    if not res then
        logger.warn("ReadingOS: fingerprint not sent:", err)
        return
    end
    local copy = {}
    for k, v in pairs(sent) do copy[k] = v end
    copy[md5] = true
    set("readingos_docs_sent", copy)
end

--- Runs in the NEW ReaderUI once the book is ready (the plugin instance that
--- opened it is gone by then, so nothing here may touch `self`). Always asks,
--- never jumps on its own (Leo Q26).
local function afterReadingOpen(ui, entry, path)
    UIManager:nextTick(function()
        local text, remote = jumpOffer(entry, readerFraction(ui))
        if text then
            track("co czytam", "jump_offer")
            UIManager:show(ConfirmBox:new {
                text = text,
                ok_text = _("Tak"),
                cancel_text = _("Nie"),
                ok_callback = function()
                    track("co czytam", "jump")
                    pcall(function() ui.link:addCurrentLocationToStack() end)
                    ui:handleEvent(require("ui/event"):new("GotoPercent", remote * 100))
                end,
            })
        end
        UIManager:scheduleIn(1, function() reportFingerprint(entry, path) end)
    end)
end

--- Open `path` for a CO CZYTAM row and remember it for that title.
--- showReader closes the current document and the file manager, so every
--- ReadingOS widget goes first. Same open routes as KOReader's own bookmark
--- browser: the open book, another book from the reader, or the file manager.
function ReadingOS:openReading(dashboard, menu, entry, path)
    local saved = get("readingos_book_paths")
    local paths = {}
    for k, v in pairs(type(saved) == "table" and saved or {}) do paths[k] = v end
    paths[titleKey(readingStr(entry.title))] = path
    set("readingos_book_paths", paths)

    if menu then UIManager:close(menu) end
    dashboard:onClose()
    local after = function(ui) afterReadingOpen(ui, entry, path) end
    local ui = self.ui
    if ui and ui.document then
        if ui.document.file == path then return after(ui) end
        return ui:switchDocument(path, nil, after)
    end
    if ui and ui.openFile then return ui:openFile(path, nil, nil, nil, after) end
    require("apps/reader/readerui"):showReader(path, nil, nil, nil, after)
end

--- No file found for the row: Leo points at it once, it is remembered.
function ReadingOS:chooseReadingPath(dashboard, menu, entry)
    local PathChooser = require("ui/widget/pathchooser")
    local chooser = PathChooser:new {
        title = string.format(_("Gdzie jest „%s”? Stuknij plik."), readingStr(entry.title)),
        select_directory = false,
        path = G_reader_settings:readSetting("home_dir") or Device.home_dir or "/",
        onConfirm = function(path)
            track("co czytam", "path_chosen")
            -- the chooser closes itself right after this returns
            UIManager:nextTick(function() self:openReading(dashboard, menu, entry, path) end)
        end,
    }
    -- PathChooser takes a file only on a long press and ignores a tap. Long
    -- press is never the only route (design contract): a tap on a file asks
    -- the same "Choose this file?" question.
    chooser.onMenuSelect = function(c, item)
        local p = item and item.path
        if type(p) == "string" and p:sub(-2) ~= "/." and isFile(p) then return c:onMenuHold(item) end
        return PathChooser.onMenuSelect(c, item)
    end
    UIManager:show(chooser)
end

--- CO CZYTAM: the books in progress on every kosync device. The first row
--- goes back to the open book, which is what a tap on the card used to do.
function ReadingOS:showReading(dashboard, list)
    local items = readingItems(list)
    if self.ui and self.ui.document then
        table.insert(items, 1, { text = _("CZYTAJ DALEJ: ") .. self:currentBook(nil).title, bold = true, kind = "back" })
    end
    self:showList("CO CZYTAM", items, function(item, menu)
        if item.kind == "back" then
            UIManager:close(menu)
            return dashboard:onClose()
        end
        local entry = item.entry
        track("co czytam", "pick")
        local memo = {}
        local path = readingPath(entry, get("readingos_book_paths"), readingCandidates(), isFile, function(p)
            if memo[p] == nil then memo[p] = util.partialMD5(p) or false end
            return memo[p]
        end)
        if path then return self:openReading(dashboard, menu, entry, path) end
        self:chooseReadingPath(dashboard, menu, entry)
    end)
end

--- The hero book's cover, looked up on the device — never fetched.
---
--- The dashboard's book is the reading board's (see currentBook), which may
--- not be the file open in KOReader, so the cover is found by title: the open
--- document first, then the reading history, each looked up in the cover
--- browser's own cache (settings/bookinfo_cache.sqlite3 — a read of what the
--- file browser already extracted, no document is opened here). The open
--- document's own cover is the one fallback, because KOReader has it decoded
--- already. Nothing else: opening a second book just to read its cover is a
--- second engine instance on a 256 MB device, and no cover is the correct
--- answer far more often than a stall would be.
---
--- Cached per title so a refresh does not re-read the blob; the BlitBuffer
--- stays owned here (image_disposable = false on the widget), so re-building
--- the dashboard never paints from freed memory.
--- @return BlitBuffer|nil
function ReadingOS:bookCover(title)
    local key = titleKey(title)
    if key == "" then return nil end
    if self.cover_cache and self.cover_cache.key == key then return self.cover_cache.bb end

    local bb
    pcall(function()
        local doc = self.ui and self.ui.document
        local files = {}
        if doc and doc.file then files[#files + 1] = doc.file end
        local ok_h, ReadHistory = pcall(require, "readhistory")
        if ok_h and type(ReadHistory) == "table" and type(ReadHistory.hist) == "table" then
            for i, it in ipairs(ReadHistory.hist) do
                if i > 25 then break end
                if type(it) == "table" and it.file then files[#files + 1] = it.file end
            end
        end
        local ok_b, BookInfoManager = pcall(require, "bookinfomanager")
        if not (ok_b and type(BookInfoManager) == "table") then BookInfoManager = nil end
        for _i, file in ipairs(files) do
            local info = BookInfoManager and BookInfoManager:getBookInfo(file, false)
            local matched = type(info) == "table" and titleMatches(key, info.title)
            if matched and info.has_cover then
                local full = BookInfoManager:getBookInfo(file, true)
                bb = type(full) == "table" and full.cover_bb or nil
            end
            if not bb and doc and doc.file == file and doc.getCoverPageImage then
                local props = doc.getProps and doc:getProps() or {}
                if matched or titleMatches(key, props.title) then bb = doc:getCoverPageImage() end
            end
            if bb then return end
        end
    end)
    if bb then self.cover_cache = { key = key, bb = bb } end
    return bb
end

--- Current front light level, or nil on a device without one (the dashboard
--- then draws no light box at all).
function ReadingOS:lightLevel()
    local ok, level = pcall(function()
        if not Device:hasFrontlight() then return nil end
        return Device:getPowerDevice():frontlightIntensity()
    end)
    return ok and tonumber(level) or nil
end

--- Top front light level (24 on the PW3), nil when it cannot be read.
function ReadingOS:lightMax()
    local ok, max = pcall(function() return Device:getPowerDevice().fl_max end)
    return ok and tonumber(max) or nil
end

--- Step the front light by `delta`, the way KOReader's own FrontLightWidget
--- does it: reaching 0 turns the light off, any level above it turns it back
--- on. Returns the level the hardware actually ended at, nil on failure.
function ReadingOS:stepLight(delta)
    local ok, level = pcall(function()
        local powerd = Device:getPowerDevice()
        local cur = powerd:frontlightIntensity()
        local new = math.max(powerd.fl_min, math.min(powerd.fl_max, cur + delta))
        if new == cur then return cur end
        if new == powerd.fl_min then
            powerd:turnOffFrontlight()
        else
            powerd:setIntensity(new)
            if powerd:isFrontlightOff() then powerd:turnOnFrontlight() end
        end
        if powerd.updateResumeFrontlightState then powerd:updateResumeFrontlightState() end
        return powerd:frontlightIntensity()
    end)
    if not ok then
        logger.warn("ReadingOS: front light step failed:", level)
        return nil
    end
    track("home", "light", tostring(level))
    return level
end

--- Detail screens reuse KOReader's Menu: it already handles paging, tap
--- feedback and back on e-ink, and re-implementing that would be worse.
function ReadingOS:showList(title, items, on_pick)
    local menu
    menu = Menu:new {
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        -- Phone Companion V2: only a Menu tagged this way is offered Next/Prev
        -- by executeRemoteCommand — KOReader's Menu is the only ReadingOS
        -- screen with real page navigation (onNextPage/onPrevPage).
        readingos_screen = "menu",
        -- `inert` and `dim` are deliberately different things. KOReader renders
        -- a dim item in COLOR_DARK_GRAY, which is right for a row that has been
        -- spent and wrong for the manual — that is why the help text came out
        -- barely readable on e-ink. Prose that simply cannot be tapped is
        -- `inert`: full black, no reaction.
        onMenuSelect = function(_self, item)
            if item.inert or item.dim then return true end
            if on_pick then on_pick(item, menu) end
            return true
        end,
        close_callback = function() track(title:lower(), "back") end,
    }
    track(title:lower(), "open")
    UIManager:show(menu)
    return menu
end

--- @return boolean true if a fetch actually succeeded (fresh or acceptably-
--- cached, self:fetch()'s own definition of "worked") and got applied to the
--- widget; false if it didn't touch anything. executeRemoteCommand's
--- "refresh" reports done/failed off this — the real signal fetch() already
--- has, not a guess.
function ReadingOS:refreshInto(dashboard)
    local data, age = self:fetch()
    if not data then return false end
    dashboard.data = data
    dashboard.age = age
    dashboard.fetched_at = os.time()
    dashboard.hit = {}
    -- Release the tree being replaced before dropping the reference: a
    -- rebuild is routine now (the live-refresh poll), and each one allocates
    -- a fresh scaled cover BlitBuffer. free() is KOReader's own recursive
    -- release (WidgetContainer:free walks its children); pcall'd because a
    -- widget that refuses to free must not cost us the refresh, and the old
    -- root is dropped either way. The new tree is built after this line, so
    -- it can never be the one freed, and `dashboard[1]` is nil'd so a second
    -- refresh cannot free the same tree twice.
    local stale_root = dashboard[1]
    dashboard[1] = nil
    if stale_root and stale_root.free then
        local ok_free, err = pcall(function() stale_root:free() end)
        if not ok_free then logger.warn("ReadingOS: dashboard free failed:", err) end
    end
    dashboard[1] = dashboard:build()
    UIManager:setDirty(dashboard, "full")
    return true
end

--- ODŚWIEŻ from the WIĘCEJ menu: a visible receipt either way, and the
--- cursor is re-read so the poll does not immediately refresh again.
function ReadingOS:refreshNow(dashboard)
    track("home", "refresh")
    if self:refreshInto(dashboard) then
        local ok_rev, rev = pcall(function() return self:fetchRev() end)
        if ok_rev and rev then dashboard.rev = rev end
        self:receipt(_("Odświeżono."))
    else
        UIManager:show(InfoMessage:new { text = _("Brak połączenia — pokazuję ostatnie dane.") })
    end
end

--- Rule 3: the receipt lands before the network is touched.
function ReadingOS:receipt(label)
    UIManager:show(InfoMessage:new { text = label, timeout = 1 })
end

-- ------------------------------------------------------------- task actions
--
-- A tap used to complete the row it landed on. On e-ink a tap lands a row off
-- often enough that this was, in practice, a way to silently finish the wrong
-- task — and "done" is not even the usual answer. What is usually true is that
-- the thing has moved, or belongs to someone else, or is not happening today.
-- So a tap now asks, and every answer here is one request and one undo record.

--- Run one action against a task and refresh whatever is on screen.
--- @param after function|nil called on success, for a list that must redraw
function ReadingOS:taskAct(dashboard, row, op, extra, receipt, after)
    local payload = { op = op, label = row.text }
    for k, v in pairs(extra or {}) do payload[k] = v end
    track("task", op, tostring(row.id))
    self:receipt(receipt)
    local res, err = self:act("task", row.id, payload)
    if not res then
        local msg = _("Nie zapisano — brak połączenia.")
        if err == "HTTP 409" and op == "give" then
            msg = _("Nie da się oddać — druga osoba nie widzi zadania. Odśwież ekran.")
        elseif err == "HTTP 409" then
            msg = _("Zadanie ma otwarte kroki. Dokończ je w tasksss.")
        elseif err == "HTTP 400" then
            msg = _("Tego zadania nie da się pominąć — nie jest cykliczne.")
        elseif err == "HTTP 404" then
            msg = _("Zadania już nie ma. Odśwież ekran.")
        end
        UIManager:show(InfoMessage:new { text = msg })
        return false
    end
    self:noteAct(row.text)
    if after then after() end
    self:refreshInto(dashboard)
    return true
end

--- Set a time today, or a date, with KOReader's own picker. Typing "14:30" on a
--- Kindle keyboard is a worse answer than three taps on a spinner.
function ReadingOS:askWhen(dashboard, row, what, after)
    local DateTimeWidget = require("ui/widget/datetimewidget")
    local now = os.date("*t")

    if what == "time" then
        local hh, mm = tostring(row.time or ""):match("^(%d+):(%d+)$")
        UIManager:show(DateTimeWidget:new {
            hour = tonumber(hh) or now.hour,
            min = tonumber(mm) or 0,
            ok_text = _("Ustaw"),
            title_text = _("Godzina na dziś"),
            callback = function(t)
                local time = string.format("%02d:%02d", t.hour, t.min)
                self:taskAct(dashboard, row, "move",
                    { date = isoDay(0), time = time },
                    _("Na dziś ") .. time, after)
            end,
        })
    else
        UIManager:show(DateTimeWidget:new {
            year = now.year, month = now.month, day = now.day,
            ok_text = _("Ustaw"),
            title_text = _("Data zadania"),
            callback = function(t)
                local date = string.format("%04d-%02d-%02d", t.year, t.month, t.day)
                self:taskAct(dashboard, row, "move", { date = date },
                    _("Przeniesiono na ") .. date, after)
            end,
        })
    end
end

--- The house has one action, but it still gets a confirmation: the row sits
--- inside a finger's width of the task rows above it, and "restocked" is just
--- as wrong to record by accident.
function ReadingOS:restockMenu(dashboard, row, after)
    local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
    local dialog
    dialog = ButtonDialogTitle:new {
        title = (row.text or "?") .. "\n" .. (row.meta or ""),
        title_align = "left",
        buttons = { {
            { text = _("Uzupełnione"), callback = function()
                UIManager:close(dialog)
                track("home", "restock", tostring(row.id))
                self:receipt(_("Uzupełnione: ") .. (row.text or ""))
                local res = self:act("restock", row.id, { label = row.text })
                if not res then
                    UIManager:show(InfoMessage:new { text = _("Nie zapisano — brak połączenia.") })
                    return
                end
                if after then after() end
                self:refreshInto(dashboard)
            end },
            { text = _("Anuluj"), callback = function() UIManager:close(dialog) end },
        } },
    }
    UIManager:show(dialog)
end

-- ------------------------------------------------------------- task detail
--
-- Wireframe v0.3. Tapping a task never used to complete it (taskMenu above
-- already made every action its own explicit button) — what this adds is the
-- persistent detail screen (CO/KTO/GDZIE/KIEDY + opis + subtaski) and a real
-- second confirmation step before anything is written, per spec.
--
-- No icon font exists in this codebase for E-Ink glyphs — icons here are
-- plain mono/emoji characters already proven to render on this device
-- (✓ ⚡ 🔒 ✈ elsewhere in this file). Decisions: priority reuses "!" (already
-- the convention for priority everywhere else — pmark, web's bang());
-- fixed-hour is "\u{23F0}" (⏰), new, chosen to be visually unlike ▲●○.

--- Human "when" line: dashboard's ▲●○ convention, plus a real calendar date
--- beyond tomorrow (which the one-line dashboard row never had to print).
local function whenLabel(d)
    if not d.date or d.date == "" then return "" end
    local parts = {}
    if d.sym then parts[#parts + 1] = d.sym end
    if d.date == isoDay(0) then parts[#parts + 1] = _("dziś")
    elseif d.date == isoDay(1) then parts[#parts + 1] = _("jutro")
    else parts[#parts + 1] = isoToPl(d.date) end
    if d.time and d.time ~= "" then parts[#parts + 1] = d.time end
    return table.concat(parts, "  ")
end

local TaskDetail = InputContainer:extend {
    plugin = nil,
    dashboard = nil, -- the real Home screen underneath — taskAct refreshes it
    row = nil,       -- the tapped row: always available, even if detail below is nil
    detail = nil,    -- GET /api/readingos/task/:id payload, or nil on failure
    reason = nil,    -- set whenever detail is nil: "not_found" or "unavailable"
    after = nil,     -- optional: the caller's own optimistic-UI callback (e.g. ZADANIA list)
    opened_at = nil,
}

function TaskDetail:init()
    self.opened_at = os.time()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "detail" -- Phone Companion V2: identifies this widget to executeRemoteCommand
    self.hit = {}
    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            SwipeBack = { GestureRange:new { ges = "swipe", range = self.dimen } },
        }
    end
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    self[1] = self:build()
end

function TaskDetail:claim(y, height, target)
    target.y1, target.y2 = y, y + height
    self.hit[#self.hit + 1] = target
    return y + height
end

function TaskDetail:targetAt(x, y)
    for _i, t in ipairs(self.hit) do
        if y >= t.y1 and y < t.y2
            and (not t.x1 or x >= t.x1)
            and (not t.x2 or x < t.x2) then
            return t
        end
    end
    return nil
end

--- Whether the task repeats — from the fetched detail when it landed, else
--- from the row the dashboard already had (so the screen still gates
--- "Zrobione → X"/"Pomiń" correctly even fully offline).
function TaskDetail:repeats()
    if self.detail then return not not self.detail.repeats end
    return not not (self.row and self.row.repeats)
end

--- The other person the hand-over buttons name, or nil. Server-computed
--- (hooome handoverOf), from the detail when it landed, else from the row.
function TaskDetail:handover()
    local v = (self.detail and self.detail.handover) or (self.row and self.row.handover)
    if type(v) == "string" and v ~= "" then return v end
    return nil
end

function TaskDetail:build()
    local Blitbuffer = require("ffi/blitbuffer")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local W, H = Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(18)
    local cw = W - 2 * pad
    local rows, y = {}, pad
    local d = self.detail

    local h_meta = Screen:scaleBySize(SIZE_META * 1.7 * FONT_SCALE)
    local h_row = math.max(MIN_TAP, Screen:scaleBySize(SIZE_ROW * 2 * FONT_SCALE))
    local h_title = Screen:scaleBySize(SIZE_TITLE * 1.8 * FONT_SCALE)

    -- Measure the widget instead of trusting the height it was asked for —
    -- same fix as Dashboard:build(), same reason (a wrapped/wrapping widget's
    -- real render height can differ from the request, and hit-tests drift
    -- from there down).
    local function add(w, h, target)
        rows[#rows + 1] = w
        local ok, size = pcall(function() return w:getSize() end)
        local real = (ok and size and size.h and size.h > 0) and size.h or h
        if target then y = self:claim(y, real, target) else y = y + real end
    end
    local function gap(px)
        local h = Screen:scaleBySize(px)
        rows[#rows + 1] = VerticalSpan:new { width = h }
        y = y + h
    end

    -- lrRow draws in exactly the height it is given, and a faceFull() line
    -- is taller than any height derived from its size token (Font:getFace
    -- scales again): the header spilled onto the rule under it (PW3,
    -- 2026-09-24). So each lrRow here gets at least its text's real height.
    local function fit(h, face)
        return math.max(h, TextWidget:new { text = "Ąg", face = face }:getSize().h)
    end

    add(lrRow(cw, fit(h_meta, dashFace(SIZE_HEAD)), _("Zadanie"), "", dashFace(SIZE_HEAD), dashFace(SIZE_HEAD), true, true),
        h_meta, { kind = "back" })
    add(rule(cw), Screen:scaleBySize(2))
    gap(8)

    if self.reason then
        -- A real 404 and a transient upstream failure must never share the
        -- old "offline" row fallback: that showed the tapped row's own text
        -- and still offered ZROBIONE/POMIŃ/Więcej, which is wrong on both
        -- counts here — a deleted task has nothing to complete, and a
        -- network hiccup should say so rather than pretend the screen works.
        local msg = self.reason == "not_found"
            and _("Zadanie nie istnieje lub zostało usunięte.")
            or _("Nie można pobrać szczegółów. Sprawdź połączenie.")
        add(TextBoxWidget:new {
            text = msg, face = faceFull(SIZE_ROW), width = cw, alignment = "left",
        }, h_row)
    else
        -- CO: title, priority ("!") ahead of it, never an empty/off marker.
        local title = (self.row and self.row.text) or (d and d.title) or "?"
        local prio = (d and d.priority) or (self.row and (self.row.priority or 0) > 0)
        add(TextBoxWidget:new {
            text = (prio and "!  " or "") .. title,
            face = faceFull(SIZE_TITLE), width = cw, alignment = "left",
        }, h_title)
        gap(6)

        -- KTO: never a raw CSV — one name, or a joined readable list.
        if #d.assignees > 0 then
            add(TextWidget:new { text = table.concat(d.assignees, ", "), face = faceFull(SIZE_ROW), max_width = cw }, h_meta)
        end
        -- GDZIE: only if tasksss actually has one — no invented empty section.
        if d.project and d.project ~= "" then
            add(TextWidget:new { text = d.project, face = faceFull(SIZE_ROW), fgcolor = Blitbuffer.COLOR_GRAY_5, max_width = cw }, h_meta)
        end
        -- KIEDY: ▲●○ + calendar date + godzina, ⏰ only when fixed=true.
        local when = whenLabel(d)
        if d.fixed and when ~= "" then when = when .. "  \u{23F0}" end
        if when ~= "" then
            add(TextWidget:new { text = when, face = faceFull(SIZE_ROW), max_width = cw }, h_meta)
        end

        gap(10)
        add(rule(cw, true), Screen:scaleBySize(1))
        gap(8)

        -- OPIS: full text is never inlined here — a real one in this DB runs past
        -- 1500 characters, and this canvas has no scroll. The row previews and
        -- taps through to TextViewer, which paginates any length natively.
        if d.description and d.description ~= "" then
            local preview = d.description:sub(1, 90)
            if #d.description > 90 then preview = preview .. "…" end
            add(lrRow(cw, fit(h_row, faceFull(SIZE_ROW)), _("Opis"), preview, faceFull(SIZE_ROW), faceFull(SIZE_META), true),
                h_row, { kind = "opis" })
            gap(8)
            add(rule(cw, true), Screen:scaleBySize(1))
            gap(8)
        end

        -- SUBTASKI: the cycle's checklist, always shown fresh (0 done) on a new
        -- occurrence — server-side (spawnNext), nothing to do here but display it.
        if #d.subtasks > 0 then
            local doneN = 0
            for _i, s in ipairs(d.subtasks) do if s.done then doneN = doneN + 1 end end
            add(lrRow(cw, fit(h_meta, dashFace(SIZE_HEAD)), string.upper(_("Subtaski")), string.format("%d/%d", doneN, #d.subtasks),
                dashFace(SIZE_HEAD), dashFace(SIZE_HEAD), true), h_meta)
            gap(4)
            -- This screen does not scroll, so the list stops where the action
            -- buttons would start leaving the screen, and says how many it left
            -- out — the full checklist is in tasksss. Budget: the buttons below
            -- (each h_row + frame + gap), the closing rule, one "więcej" line.
            -- ZROBIONE + Więcej, plus Pomiń on recurring, plus the hand-over row
            -- (→ X on recurring, ODDAJ on one-time) when the server names someone.
            local n_actions = 2 + (self:repeats() and 1 or 0) + (self:handover() and 1 or 0)
            local action_h = h_row + 2 * Screen:scaleBySize(9) + Screen:scaleBySize(8)
            local line_h = fit(0, faceFull(SIZE_ROW))
            local budget = H - pad - n_actions * action_h - Screen:scaleBySize(20) - line_h
            for i, s in ipairs(d.subtasks) do
                if y + line_h > budget and i < #d.subtasks then
                    add(TextWidget:new { text = string.format("… i %d więcej w tasksss", #d.subtasks - i + 1),
                        face = faceFull(SIZE_META), max_width = cw }, h_meta)
                    break
                end
                add(TextWidget:new {
                    text = (s.done and "\u{2611}  " or "\u{2610}  ") .. s.label,
                    face = faceFull(SIZE_ROW), max_width = cw,
                }, h_row)
            end
            gap(8)
            add(rule(cw, true), Screen:scaleBySize(1))
            gap(8)
        end

        -- ACTIONS: fixed wireframe v0.3 order. Every one of these opens a
        -- confirmation, per spec — nothing here writes on this tap.
        local function actionRow(label, target, bold)
            add(FrameContainer:new {
                bordersize = Screen:scaleBySize(1), padding = Screen:scaleBySize(8),
                width = cw, radius = 0, background = bold and Blitbuffer.COLOR_BLACK or nil,
                CenterContainer:new { dimen = { w = cw - Screen:scaleBySize(16), h = h_row },
                    TextWidget:new { text = label, face = faceFull(SIZE_ROW), fgcolor = bold and Blitbuffer.COLOR_WHITE or nil } },
            }, h_row + Screen:scaleBySize(14), target)
            gap(8)
        end

        -- Same rule as the web, Telegram and HA (tasksss2 doneChoices):
        -- recurring → "ZROBIONE → X" first, then "BEZ ZMIANY"; one-time →
        -- "ZROBIONE", then "ODDAJ → X" (hands it over still open). X comes
        -- from the server (handover) and is nil when the other person can't
        -- see the task — then only ZROBIONE.
        local other = self:handover()
        if self:repeats() then
            if other then
                actionRow(_("ZROBIONE → ") .. other, { kind = "act_doneswap" }, true)
                actionRow(_("ZROBIONE, BEZ ZMIANY"), { kind = "act_done" })
            else
                actionRow(_("ZROBIONE"), { kind = "act_done" }, true)
            end
            actionRow(_("POMIŃ"), { kind = "act_skip" })
        else
            actionRow(_("ZROBIONE"), { kind = "act_done" }, true)
            if other then actionRow(_("ODDAJ → ") .. other, { kind = "act_give" }) end
        end
        actionRow(_("Więcej"), { kind = "act_more" })
    end

    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = pad,
        width = W,
        height = Screen:getHeight(),
        VerticalGroup:new { align = "left", unpack(rows) },
    }
end

--- One line naming the operation, plus the task's title+termin — spec forbids
--- a bare "Na jutro?"; every confirmation names its own variant explicitly.
function TaskDetail:confirm(opLabel, op, extra)
    local title = (self.row and self.row.text) or (self.detail and self.detail.title) or "?"
    local whenTxt = self.detail and whenLabel(self.detail) or (self.row and self.row.meta) or ""
    UIManager:show(ConfirmBox:new {
        text = opLabel .. "\n\n" .. title .. (whenTxt ~= "" and ("\n" .. whenTxt) or ""),
        ok_text = _("Potwierdź"),
        cancel_text = _("Anuluj"),
        ok_callback = function()
            self.plugin:taskAct(self.dashboard, self.row, op, extra, opLabel, function()
                if self.after then self.after() end
                self:onClose()
            end)
        end,
    })
end

--- Section 14: one-time gets [Na jutro, Archiwizuj]; cyclic gets the two
--- Na-jutro variants + Archiwizuj. "Godzina…/Data…" (free date/time editing,
--- pre-existing) live here too rather than being dropped — see task report.
function TaskDetail:moreMenu()
    local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
    local dialog
    local buttons = {}
    if self:repeats() then
        buttons[#buttons + 1] = { { text = _("Na jutro — zachowaj cykl"), callback = function()
            UIManager:close(dialog)
            self:confirm(_("Na jutro — zachowaj cykl"), "move", { date = isoDay(1), keep_cycle = true })
        end } }
        buttons[#buttons + 1] = { { text = _("Na jutro — przesuń cykl"), callback = function()
            UIManager:close(dialog)
            self:confirm(_("Na jutro — przesuń cykl"), "move", { date = isoDay(1) })
        end } }
    else
        buttons[#buttons + 1] = { { text = _("Na jutro"), callback = function()
            UIManager:close(dialog)
            self:confirm(_("Na jutro"), "move", { date = isoDay(1) })
        end } }
    end
    buttons[#buttons + 1] = { { text = _("Archiwizuj"), callback = function()
        UIManager:close(dialog)
        self:confirm(_("Archiwizuj"), "archive", nil)
    end } }
    buttons[#buttons + 1] = {
        { text = _("Godzina…"), callback = function()
            UIManager:close(dialog)
            self.plugin:askWhen(self.dashboard, self.row, "time", self.after)
            self:onClose()
        end },
        { text = _("Data…"), callback = function()
            UIManager:close(dialog)
            self.plugin:askWhen(self.dashboard, self.row, "date", self.after)
            self:onClose()
        end },
    }
    buttons[#buttons + 1] = { { text = _("Anuluj"), callback = function() UIManager:close(dialog) end } }
    dialog = ButtonDialogTitle:new { title = _("Więcej"), title_align = "center", buttons = buttons }
    UIManager:show(dialog)
end

function TaskDetail:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end

    if t.kind == "back" then return self:onClose() end

    if t.kind == "opis" then
        local TextViewer = require("ui/widget/textviewer")
        UIManager:show(TextViewer:new {
            title = _("Opis"),
            text = (self.detail and self.detail.description) or "",
        })
        return true
    end

    if t.kind == "act_done" then
        self:confirm(_("Zrobione: ") .. ((self.row and self.row.text) or "?"), "done", nil)
        return true
    end

    if t.kind == "act_skip" then
        self:confirm(_("Pomiń to wystąpienie"), "skip", nil)
        return true
    end

    if t.kind == "act_doneswap" then
        local who = self:handover()
        if who then self:confirm(_("Zrobione → ") .. who, "done", { assign = who }) end
        return true
    end

    if t.kind == "act_give" then
        local who = self:handover()
        if who then self:confirm(_("Oddaj → ") .. who .. _(" (jeszcze niezrobione)"), "give", { assign = who }) end
        return true
    end

    if t.kind == "act_more" then
        self:moreMenu()
        return true
    end

    return true
end

function TaskDetail:onSwipeBack(_arg, ges)
    if ges.direction == "east" then self:onClose() end
    return true
end

function TaskDetail:onClose()
    track("task", "detail_close", tostring(self.row and self.row.id), (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

function TaskDetail:onCloseWidget()
    UIManager:setDirty(nil, "full")
end

--- Entry point for every tap on a task, wherever the row is shown (Home,
--- ZADANIA list). Fetches detail synchronously, same blocking-call contract
--- as every other network action in this file (checkForUpdate, restockMenu,
--- taskAct) — a 5-15s socket timeout, never a silent hang.
-- ------------------------------------------------------------- task view
--
-- The full ZADANIA screen (leo, 2026-09-24). The dashboard card is a
-- preview; this is where the whole horizon is filtered, sorted and acted on.
-- Filters apply on tap — filtering is local, so there is no slow page load
-- an Apply button would batch. The "Teraz:" line always says which filters
-- are on, and an option that would empty the list is drawn gray and ignores
-- taps, so there are no dead ends. The choice is remembered between visits.

-- group "*" is every group; "" is the tasks that have none.
local TASK_FILTER_DEFAULT = { who = "mine", when = "all", group = "*", sort = "horizon" }
local TASK_WHO = { { "mine", "MOJE", "moje" }, { "all", "WSZYSCY", "wszyscy" } }
local TASK_WHEN = { { "all", "WSZYSTKO", "cały horyzont" }, { "past", "ZALEGŁE", "zaległe" },
    { "today", "DZIŚ", "dziś" }, { "tmrw", "JUTRO", "jutro" } }
local TASK_SORT = { { "horizon", "HORYZONT", "wg horyzontu" }, { "priority", "PRIORYTET", "wg priorytetu" },
    { "time", "GODZINA", "wg godziny" }, { "az", "A–Z", "A–Z" } }
local NO_GROUP = "(bez grupy)"

local function copyFilter(f)
    local g = {}
    for k, v in pairs(f) do g[k] = v end
    return g
end

--- The remembered filter, every key present and a string.
local function taskFilter()
    local saved = get("readingos_tasks_filter")
    local f = copyFilter(TASK_FILTER_DEFAULT)
    if type(saved) == "table" then
        for k in pairs(TASK_FILTER_DEFAULT) do
            if type(saved[k]) == "string" then f[k] = saved[k] end
        end
    end
    return f
end

--- Does row `r` pass filter `f`? `skip` names one key to ignore, which is how
--- an option counts what it WOULD show. A row from a server older than the
--- `mine` field counts as mine: hiding everything would be the worse guess.
local function taskPasses(r, f, skip)
    if skip ~= "who" and f.who == "mine" and r.mine == false then return false end
    if skip ~= "when" and f.when ~= "all" and r.bucket ~= f.when then return false end
    if skip ~= "group" and f.group ~= "*" and (r.project or "") ~= f.group then return false end
    return true
end

--- How many rows `f` would show with `key` set to `value`.
local function taskCount(rows, f, key, value)
    local g = copyFilter(f)
    g[key] = value
    local n = 0
    for _i, r in ipairs(rows) do if taskPasses(r, g) then n = n + 1 end end
    return n
end

--- Lower case for A–Z: KOReader's UTF-8 aware lowering, so "Łóżko" sorts
--- with "łóżko"; plain :lower() where it is unavailable.
local function lowerKey(s)
    local ok, l = pcall(util.stringLower, s)
    return (ok and l) or s:lower()
end

--- Rows passing `f`, in f.sort order. The server sends the horizon order, so
--- every tie falls back on it and HORYZONT is simply "as sent".
local function taskView(rows, f)
    local picked = {}
    for i, r in ipairs(rows) do
        if taskPasses(r, f) then picked[#picked + 1] = { row = r, i = i } end
    end
    table.sort(picked, function(a, b)
        local ra, rb = a.row, b.row
        if f.sort == "priority" then
            local pa, pb = tonumber(ra.priority) or 0, tonumber(rb.priority) or 0
            if pa ~= pb then return pa > pb end
        elseif f.sort == "time" then
            local ta, tb = ra.time or "", rb.time or ""
            if ta ~= tb then
                if ta == "" then return false end
                if tb == "" then return true end
                return ta < tb
            end
        elseif f.sort == "az" then
            local na, nb = lowerKey(ra.text or ""), lowerKey(rb.text or "")
            if na ~= nb then return na < nb end
        end
        return a.i < b.i
    end)
    local out = {}
    for k, e in ipairs(picked) do out[k] = e.row end
    return out
end

--- Groups present in the rows the other filters leave, most tasks first.
local function taskGroups(rows, f)
    local counts, order = {}, {}
    for _i, r in ipairs(rows) do
        if taskPasses(r, f, "group") then
            local g = r.project or ""
            if not counts[g] then counts[g] = 0; order[#order + 1] = g end
            counts[g] = counts[g] + 1
        end
    end
    table.sort(order, function(a, b)
        if counts[a] ~= counts[b] then return counts[a] > counts[b] end
        return a < b
    end)
    local out = {}
    for k, g in ipairs(order) do out[k] = { name = g, count = counts[g] } end
    return out
end

local function optionWord(list, value, idx)
    for _i, o in ipairs(list) do if o[1] == value then return o[idx] end end
    return value
end

--- "moje · dziś · wszystkie grupy · wg horyzontu"
local function taskFilterLine(f)
    return table.concat({
        optionWord(TASK_WHO, f.who, 3),
        optionWord(TASK_WHEN, f.when, 3),
        f.group == "*" and "wszystkie grupy" or (f.group == "" and NO_GROUP or f.group),
        optionWord(TASK_SORT, f.sort, 3),
    }, " · ")
end

local function isDefaultFilter(f)
    for k, v in pairs(TASK_FILTER_DEFAULT) do if f[k] ~= v then return false end end
    return true
end

local TasksView = InputContainer:extend {
    plugin = nil,
    dashboard = nil,
    rows = nil,    -- the whole horizon, server order
    total = nil,   -- how many exist, which is more than #rows when offline
    offline = nil, -- rows are the dashboard's cached slice
}

function TasksView:init()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    -- Phone Companion: a "menu" is what the remote pages with next/prev.
    self.readingos_screen = "menu"
    self.title = "ZADANIA"
    self.filter = taskFilter()
    self.page = 1
    self.spent = {}
    self.opened_at = os.time()
    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            Swipe = { GestureRange:new { ges = "swipe", range = self.dimen } },
        }
    end
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    self[1] = self:build()
end

function TasksView:build()
    self.hit = {}
    local W, H = Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(18)
    local cw = W - 2 * pad
    local bord = Screen:scaleBySize(1)
    local h_row = math.max(MIN_TAP, Screen:scaleBySize(SIZE_ROW * 2 * FONT_SCALE))
    local chip_h = MIN_TAP
    local chip_gap = Screen:scaleBySize(8)
    local chip_pad = Screen:scaleBySize(10)
    local lab_w = Screen:scaleBySize(70)
    local f_row, f_meta, f_head = dashFace(SIZE_ROW), dashFace(SIZE_META), dashFace(SIZE_HEAD)
    local gray = Blitbuffer.COLOR_GRAY_5
    local f = self.filter
    local shown = taskView(self.rows, f)
    local out = {}
    local y = pad

    local function add(widget, target)
        out[#out + 1] = widget
        local h = widget:getSize().h
        if target then
            target.y1, target.y2 = y, y + h
            self.hit[#self.hit + 1] = target
        end
        y = y + h
    end
    local function gap(px)
        out[#out + 1] = VerticalSpan:new { width = px }
        y = y + px
    end

    -- title: what, how many of how many, and the X every ReadingOS screen has.
    local count_text = string.format("%d z %d", #shown, self.total or #self.rows)
    add(lrRow(cw, h_row, "ZADANIA", count_text, f_head, f_meta, false, true), { kind = "close" })
    add(rule(cw))
    gap(Screen:scaleBySize(8))

    --- A chip: black with white text when chosen, gray when it would show
    --- nothing. Returns the widget and its width.
    local function chip(label, selected, enabled, width)
        local t = TextWidget:new { text = label, face = f_meta, bold = selected,
            fgcolor = selected and Blitbuffer.COLOR_WHITE or (not enabled and gray or nil) }
        local w = width or (t:getSize().w + 2 * chip_pad)
        return FrameContainer:new { bordersize = bord, padding = 0, margin = 0, radius = 0,
            background = selected and Blitbuffer.COLOR_BLACK or nil,
            CenterContainer:new { dimen = Geom:new { w = w - 2 * bord, h = chip_h - 2 * bord }, t } }, w
    end
    local function label(s)
        return LeftContainer:new { dimen = Geom:new { w = lab_w, h = chip_h },
            TextWidget:new { text = s, face = f_meta, bold = true } }
    end
    --- One filter row of chips; each chip is its own target.
    local function chipRow(name, key, options)
        local row = HorizontalGroup:new { label(name) }
        local x = pad + lab_w
        local targets = {}
        for i, o in ipairs(options) do
            local selected = f[key] == o[1]
            local enabled = selected or key == "sort" or taskCount(self.rows, f, key, o[1]) > 0
            local w_chip, w = chip(o[2], selected, enabled)
            if i > 1 then
                table.insert(row, HorizontalSpan:new { width = chip_gap })
                x = x + chip_gap
            end
            table.insert(row, w_chip)
            if enabled and not selected then
                targets[#targets + 1] = { kind = "filter", key = key, value = o[1], x1 = x, x2 = x + w }
            end
            x = x + w
        end
        local top = y
        add(row)
        for _i, t in ipairs(targets) do
            t.y1, t.y2 = top, y
            self.hit[#self.hit + 1] = t
        end
        gap(chip_gap)
    end

    chipRow("KTO", "who", TASK_WHO)
    chipRow("KIEDY", "when", TASK_WHEN)
    do
        -- Eleven groups do not fit as chips, so GRUPA is one button that
        -- opens the list of groups with their counts.
        local name = f.group == "*" and "wszystkie" or (f.group == "" and NO_GROUP or f.group)
        local w_chip = chip(name .. "  ›", f.group ~= "*", true, cw - lab_w)
        local top = y
        add(HorizontalGroup:new { label("GRUPA"), w_chip })
        self.hit[#self.hit + 1] = { kind = "group_pick", x1 = pad + lab_w, x2 = pad + cw, y1 = top, y2 = y }
        gap(chip_gap)
    end
    chipRow("SORT", "sort", TASK_SORT)

    -- Teraz: the whole filter in words, and the one-tap way back to default.
    local now = "Teraz: " .. taskFilterLine(f)
    if self.offline then now = now .. " · offline" end
    if isDefaultFilter(f) then
        add(LeftContainer:new { dimen = Geom:new { w = cw, h = h_row },
            TextWidget:new { text = now, face = f_meta, max_width = cw } })
    else
        local clear_w = select(2, chip("WYCZYŚĆ", false, true))
        local line = OverlapGroup:new { dimen = Geom:new { w = cw, h = chip_h } }
        table.insert(line, LeftContainer:new { dimen = Geom:new { w = cw, h = chip_h },
            TextWidget:new { text = now, face = f_meta, max_width = cw - clear_w - chip_gap } })
        table.insert(line, RightContainer:new { dimen = Geom:new { w = cw, h = chip_h },
            (chip("WYCZYŚĆ", false, true)) })
        local top = y
        add(line)
        self.hit[#self.hit + 1] = { kind = "clear", x1 = pad + cw - clear_w, x2 = pad + cw, y1 = top, y2 = y }
    end
    add(rule(cw))

    -- the list, paged: bucket headers only where the order is the horizon's.
    local entries = {}
    local bucket
    local BUCKETS = { past = "ZALEGŁE", today = "DZIŚ", tmrw = "JUTRO" }
    for _i, r in ipairs(shown) do
        if f.sort == "horizon" and r.bucket and r.bucket ~= bucket then
            bucket = r.bucket
            entries[#entries + 1] = { header = BUCKETS[bucket] or bucket }
        end
        entries[#entries + 1] = { row = r }
    end
    local pager_h = MIN_TAP
    local per_page = math.max(1, math.floor((H - pad - pager_h - Screen:scaleBySize(4) - y) / h_row))
    local pages, cur = {}, {}
    for _i, e in ipairs(entries) do
        if #cur == per_page then
            -- a header never ends a page: it moves over with its first row
            local carry = cur[#cur].header and table.remove(cur) or nil
            pages[#pages + 1] = cur
            cur = { carry }
        end
        cur[#cur + 1] = e
    end
    if #cur > 0 then pages[#pages + 1] = cur end
    self.pages = #pages
    self.page = math.max(1, math.min(self.page, #pages))

    if #entries == 0 then
        add(LeftContainer:new { dimen = Geom:new { w = cw, h = h_row },
            TextWidget:new { text = "Nic tu nie ma przy tych filtrach.", face = f_row, max_width = cw } })
    end
    for _i, e in ipairs(pages[self.page] or {}) do
        if e.header then
            add(LeftContainer:new { dimen = Geom:new { w = cw, h = h_row },
                TextWidget:new { text = e.header, face = f_meta, bold = true } })
        elseif self.spent[e.row.id] then
            add(LeftContainer:new { dimen = Geom:new { w = cw, h = h_row },
                TextWidget:new { text = "✓  " .. rowText(e.row), face = f_row, fgcolor = gray, max_width = cw } })
        else
            -- why it is here, then what it is part of — the same right column
            -- the old list had (project · owner · subtasks).
            local right = e.row.meta or ""
            if e.row.detail and e.row.detail ~= "" then right = right .. "  ·  " .. e.row.detail end
            add(lrRow(cw, h_row, rowText(e.row), right, f_row, f_meta, false), { kind = "task", row = e.row })
        end
    end

    -- pager, pinned to the bottom; absent when everything fits on one page.
    if #pages > 1 then
        local spacer = H - pad - pager_h - Screen:scaleBySize(4) - y
        if spacer > 0 then gap(spacer) end
        add(rule(cw))
        local third = math.floor(cw / 3)
        local function cell(s, enabled)
            return CenterContainer:new { dimen = Geom:new { w = third, h = pager_h },
                TextWidget:new { text = s, face = f_meta, bold = enabled, fgcolor = not enabled and gray or nil } }
        end
        local top = y
        add(HorizontalGroup:new {
            cell("‹  POPRZEDNIA", self.page > 1),
            cell(string.format("%d / %d", self.page, #pages), false),
            cell("NASTĘPNA  ›", self.page < #pages),
        })
        if self.page > 1 then
            self.hit[#self.hit + 1] = { kind = "page", delta = -1, x1 = pad, x2 = pad + third, y1 = top, y2 = y }
        end
        if self.page < #pages then
            self.hit[#self.hit + 1] = { kind = "page", delta = 1, x1 = pad + 2 * third, x2 = pad + cw, y1 = top, y2 = y }
        end
    end

    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = pad,
        width = W, height = H,
        VerticalGroup:new { align = "left", unpack(out) },
    }
end

function TasksView:redraw()
    local old = self[1]
    self[1] = nil
    if old and old.free then pcall(function() old:free() end) end
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end

function TasksView:setFilter(f)
    self.filter = f
    self.page = 1
    set("readingos_tasks_filter", f)
    track("zadania", "filter", taskFilterLine(f))
    self:redraw()
end

TasksView.targetAt = Dashboard.targetAt

function TasksView:pickGroup()
    local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
    local dialog
    local function choose(g)
        return function()
            UIManager:close(dialog)
            local f = copyFilter(self.filter)
            f.group = g
            self:setFilter(f)
        end
    end
    local all = taskCount(self.rows, self.filter, "group", "*")
    local buttons = { { { text = string.format("wszystkie  (%d)", all), callback = choose("*") } } }
    for _i, g in ipairs(taskGroups(self.rows, self.filter)) do
        buttons[#buttons + 1] = { { text = string.format("%s  (%d)", g.name == "" and NO_GROUP or g.name, g.count),
            callback = choose(g.name) } }
    end
    dialog = ButtonDialogTitle:new { title = _("Grupa"), title_align = "center", buttons = buttons }
    UIManager:show(dialog)
end

function TasksView:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end
    if t.kind == "close" then return self:onClose() end
    if t.kind == "filter" then
        local f = copyFilter(self.filter)
        f[t.key] = t.value
        return self:setFilter(f)
    end
    if t.kind == "clear" then return self:setFilter(copyFilter(TASK_FILTER_DEFAULT)) end
    if t.kind == "group_pick" then return self:pickGroup() end
    if t.kind == "page" then return t.delta > 0 and self:onNextPage() or self:onPrevPage() end
    if t.kind == "task" then
        local row = t.row
        self.plugin:openTaskDetail(self.dashboard, row, function()
            self.spent[row.id] = true -- genuinely spent: grayed, no longer a target
            self:redraw()
        end)
    end
    return true
end

function TasksView:onSwipe(_arg, ges)
    if ges.direction == "west" then return self:onNextPage() end
    if ges.direction == "east" then
        if self.page > 1 then return self:onPrevPage() end
        return self:onClose()
    end
    return true
end

function TasksView:onNextPage()
    if self.page < (self.pages or 1) then self.page = self.page + 1; self:redraw() end
    return true
end

function TasksView:onPrevPage()
    if self.page > 1 then self.page = self.page - 1; self:redraw() end
    return true
end

function TasksView:onClose()
    track("zadania", "back", nil, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

function TasksView:onCloseWidget()
    UIManager:setDirty(nil, "full")
end

--- The whole horizon for the task view; nil when offline or on any failure,
--- and the caller falls back on the dashboard's cached slice. No request at
--- all without a connection: request() would block for its socket timeout.
function ReadingOS:fetchTasks()
    local ok_conn, connected = pcall(function() return NetworkMgr:isConnected() end)
    if not (ok_conn and connected) then return nil end
    local body, err = request("GET", baseUrl() .. "/api/readingos/tasks")
    if not body then
        logger.warn("ReadingOS: task list fetch failed:", err)
        return nil
    end
    local data = decode(body)
    if type(data) ~= "table" or type(data.rows) ~= "table" then return nil end
    return data.rows
end

function ReadingOS:openTasksView(dashboard)
    local d = (dashboard and dashboard.data) or {}
    local rows = self:fetchTasks()
    local offline = rows == nil
    if offline then rows = d.tasks or {} end
    local total = offline and ((d.totals or {}).tasks or #rows) or #rows
    track("zadania", "open", offline and "offline" or nil)
    UIManager:show(TasksView:new { plugin = self, dashboard = dashboard, rows = rows,
        total = total, offline = offline }, "full")
end

function ReadingOS:openTaskDetail(dashboard, row, after)
    track("task", "open_detail", tostring(row.id))
    local detail, reason = self:fetchTaskDetail(row.id)
    UIManager:show(TaskDetail:new { plugin = self, dashboard = dashboard, row = row, detail = detail, reason = reason, after = after }, "full")
end

function ReadingOS:handle(dashboard, target, is_hold)
    -- A long press opens the detail screen a tap can also reach.
    if is_hold and target.screen then
        return self:openScreen(dashboard, target.screen)
    end

    if target.kind == "continue" then
        track("home", "continue")
        local list = type(dashboard.data) == "table" and dashboard.data.reading
        if #readingItems(list) > 0 then return self:showReading(dashboard, list) end
        dashboard:onClose()
        if not (self.ui and self.ui.document) then
            UIManager:show(InfoMessage:new { text = _("Najpierw otwórz książkę w menedżerze plików.") })
        end
        return
    end

    if target.kind == "close" then
        return dashboard:onClose()
    end

    -- Only the light box repaints: the level text is swapped in place and
    -- its region refreshed, so twelve taps never flash the whole panel.
    if target.kind == "light" then
        local level = self:stepLight(target.delta)
        if level and dashboard.light_text then
            local max = self:lightMax()
            local label, sun = lightLabel(level, "sun", max)
            dashboard.light_text:setText(label)
            local g = dashboard.light_group
            if sun ~= dashboard.light_icon then
                g[1] = icon(sun, Screen:scaleBySize(12))
                dashboard.light_icon = sun
            end
            g[2].width = level > 0 and Screen:scaleBySize(2) or 0
            if dashboard.light_up then
                dashboard.light_up.fgcolor = (max and level >= max) and Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_BLACK
                dashboard.light_down.fgcolor = level <= 0 and Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_BLACK
            end
            -- the group caches its width; the sun and the number change size
            if g.resetLayout then g:resetLayout() end
            UIManager:setDirty(dashboard, "ui", dashboard.light_region)
        end
        return
    end

    if target.kind == "update" then
        return self:checkForUpdate(false)
    end

    -- header "stan na HH:MM ›": the one settings screen, in the current orientation
    if target.kind == "settings" then
        track("home", "settings")
        return self:openSettings()
    end

    -- A− / A+: the shared text size (readingos_kitchen_font), same clamp as the rail
    if target.kind == "zoom" then
        local K = self._Kitchen or ReadingOS._Kitchen
        local n = math.max(K.ZOOM_MIN, math.min(K.ZOOM_MAX, K.fontStep() + target.delta))
        if n ~= K.fontStep() then
            set("readingos_kitchen_font", n)
            track("home", "font", tostring(n))
            dashboard:rebuildForUndo()
        end
        return
    end

    if target.kind == "undo" then
        track("home", "undo", target.label)
        self:receipt(_("Cofam…"))
        local res = self:act("undo")
        if res and res.ok then
            if self.last_act then self.last_act.undone = true end
        else
            UIManager:show(InfoMessage:new { text = _("Nie da się cofnąć. Za stare, już cofnięte gdzie indziej, albo brak połączenia.") })
        end
        return self:refreshInto(dashboard)
    end

    -- Rule: nothing on the home screen completes on touch. The whole screen is
    -- read at a glance and tapped without looking twice, so every write it can
    -- start has to be confirmed on a second screen first.
    if target.kind == "task" then
        return self:openTaskDetail(dashboard, target.row or { id = target.id, text = target.label })
    end

    if target.kind == "restock" then
        return self:restockMenu(dashboard, target.row or { id = target.id, text = target.label })
    end

    -- One honest placeholder, reused everywhere a section has no data source
    -- yet (Zakupy's full list, Rachunki, and — from the WIĘCEJ menu —
    -- Notatki/Artykuły). Never a fake screen, never fake rows.
    if target.kind == "soon" then
        UIManager:show(InfoMessage:new { text = _(target.label or "Jeszcze niedostępne.") })
        return
    end

    if target.kind == "more" then
        return self:openMore(dashboard)
    end

    if target.screen then return self:openScreen(dashboard, target.screen) end
end

--- WIĘCEJ: KOReader's TouchMenu, the same widget USTAWIENIA always used —
--- one icon per tab on the bar at the top, X last (closes WIĘCEJ, same icon
--- and place as every other ReadingOS screen's close). Tabs, most-used first
--- (ADHD rule: one tap from WIĘCEJ to the action): DZIAŁANIA (things you do
--- now), EKRANY (surfaces that left the dashboard), USTAWIENIA, INFORMACJE.
--- `start_tab` opens on a given tab; `dashboard` nil (Tools → ReadingOS when
--- the dashboard cannot open) leaves only the tabs that need no dashboard.
function ReadingOS:openMore(dashboard, start_tab)
    local ok, err = pcall(function()
        local TouchMenu = require("ui/widget/touchmenu")
        local container = CenterContainer:new {
            covers_header = true,
            ignore = "height",
            dimen = Screen:getSize(),
            readingos_screen = "more", -- Phone Companion: back closes it, next/prev page it
        }
        local menu
        local function close()
            track("więcej", "back")
            UIManager:close(container)
        end
        -- Close WIĘCEJ first, then act: the screen an item opens must never
        -- end up underneath the menu it was picked from.
        local function item(text, run)
            return {
                text = text,
                keep_menu_open = true,
                callback = function()
                    close()
                    run()
                end,
            }
        end
        local tabs = {}
        if dashboard then
            tabs[#tabs + 1] = {
                text = _("Działania"), icon = "appbar.tools",
                item(_("Zamknij ReadingOS"), function() dashboard:onClose() end),
                item("ODŚWIEŻ", function() self:refreshNow(dashboard) end),
                item("TELEFON", function() self:showPhone() end),
                item("TERAZ", function() self:showTeraz() end),
                item("ZABLOKUJ EKRAN", function() self:showLockScreen() end),
                item("HISTORIA", function() self:showHistory() end),
            }
            tabs[#tabs + 1] = {
                text = _("Ekrany"), icon = "appbar.navigation",
                item("RACHUNKI", function() self:openScreen(dashboard, "bills") end),
                item("CRAFTSSS", function() self:openScreen(dashboard, "crafts") end),
                item("NAUKA", function() self:openScreen(dashboard, "learn") end),
                item("NOTATKI", function() self:openScreen(dashboard, "notes") end),
                item("ARTYKUŁY", function() self:openScreen(dashboard, "articles") end),
            }
        end
        local settings = self:settingsItems()
        settings.text = _("Zaawansowane")
        settings.icon = "appbar.settings"
        tabs[#tabs + 1] = settings
        local info = {
            text = _("Informacje"), icon = "info",
            {
                text_func = function() return _("SPRAWDŹ AKTUALIZACJE") .. "  (v" .. self:localVersion() .. ")" end,
                keep_menu_open = true,
                callback = function() self:checkForUpdate(false) end,
            },
        }
        if dashboard then
            info[#info + 1] = item("JAK TO DZIAŁA", function() self:openScreen(dashboard, "help") end)
        end
        tabs[#tabs + 1] = info
        -- The X: a tab that is never selected, only acts (remember = false —
        -- the same trick KOReader's own menus use for their exit icon).
        tabs[#tabs + 1] = { text = _("Zamknij"), icon = "close", remember = false, callback = close }

        menu = TouchMenu:new {
            width = Screen:getWidth(),
            tab_item_table = tabs,
            last_index = math.min(start_tab or 1, #tabs - 1),
            show_parent = container,
        }
        menu.close_callback = close
        container[1] = menu
        track("więcej", "open")
        UIManager:show(container)
    end)
    if not ok then
        logger.warn("ReadingOS: openMore failed:", err)
        UIManager:show(InfoMessage:new {
            text = _("WIĘCEJ nie chce się otworzyć: ") .. tostring(err),
        })
    end
end

--- The one settings screen (Q212): full-size, in the current orientation. With
--- no token (the dashboard cannot open) the menu entry lands on its INNE tab,
--- where the server and the token are. The old list is WIĘCEJ → Zaawansowane
--- (openMore(nil, 1) without a dashboard).
function ReadingOS:openSettings(tab)
    return ReadingOS._Kitchen.openSettings(self, tab)
end

function ReadingOS:openScreen(dashboard, screen)
    local d = dashboard.data or {}

    if screen == "help" then
        return self:showHelp()

    elseif screen == "tasks" then
        return self:openZadania(dashboard)

    elseif screen == "foood" then
        return self:openFoood(dashboard)

    elseif screen == "kitchen" then
        return self:openKitchen(dashboard)

    elseif screen == "house" then
        local src = d.house or {}
        local items = {}
        -- One flat run of thirty rows is why the full list was unpleasant to
        -- open: nothing told you where "overdue" stopped and "tomorrow" began,
        -- so the whole thing had to be read to find the part you wanted. The
        -- server already sorts by bucket, so a header per change of bucket is
        -- the entire fix.
        local BUCKETS = { past = "ZALEGŁE", today = "DZIŚ", tmrw = "JUTRO" }
        local bucket = nil
        for _i, it in ipairs(src) do
            if it.bucket and it.bucket ~= bucket then
                bucket = it.bucket
                if #items > 0 then items[#items + 1] = { text = "", inert = true } end
                items[#items + 1] = { text = BUCKETS[bucket] or bucket, bold = true, inert = true }
            end
            -- Title on the left, why-it-is-here on the right. Menu's
            -- `mandatory` column keeps the two from colliding for free.
            local extra = it.meta or ""
            if it.detail and it.detail ~= "" then extra = extra .. "  ·  " .. it.detail end
            items[#items + 1] = { text = rowText(it), mandatory = extra, row = it }
        end
        if #items == 0 then
            items = { { text = _("Pusto. To jest dobry wynik."), inert = true } }
        end
        self:showList("DOM", items, function(item, menu)
            if not item.row then return end
            local function mark()
                item.text = "✓  " .. rowText(item.row)
                item.dim = true          -- genuinely spent, so genuinely greyed
                item.row = nil
                menu:updateItems()
            end
            self:restockMenu(dashboard, item.row, mark)
        end)

    elseif screen == "shopping" then
        -- Read-only: ReadingOS has no toggle/mutation for shopping items (that
        -- stays in Foood's own UI), so every row is inert — Rule 4, no marker
        -- on a row that reacts to nothing.
        local names = (d.shopping or {}).items or {}
        local items = {}
        for _i, name in ipairs(names) do
            items[#items + 1] = { text = name, inert = true }
        end
        if #items == 0 then
            items = { { text = _("Lista pusta."), inert = true } }
        end
        self:showList("ZAKUPY", items, nil)

    elseif screen == "bills" then
        -- Read-only, same reason as Zakupy: no mutation from ReadingOS, so
        -- both rows are inert.
        local bills = d.bills or {}
        local items = {}
        if (bills.count or 0) == 0 then
            items = { { text = _("Brak rachunków w tym miesiącu."), inert = true } }
        else
            local mnum = tonumber(tostring(bills.month or ""):match("%-(%d+)$"))
            items = {
                { text = formatPln(bills.spent or 0), inert = true },
                { text = string.format("%d płatności · %s", bills.count,
                    (mnum and MONTHS[mnum]) or ""), inert = true },
            }
        end
        self:showList("RACHUNKI", items, nil)

    elseif screen == "notes" then
        -- Read-only glance, not a browser: capped at 3, same as the design
        -- calls for everywhere else. No tap action — Minifolio is where a
        -- note is actually opened/edited, not here.
        local notes = notesList()
        local items = {}
        for i = 1, math.min(3, #notes) do
            items[#items + 1] = { text = notes[i].name, inert = true }
        end
        if #items == 0 then
            items = { { text = _("Brak notatek."), inert = true } }
        end
        self:showList("NOTATKI", items, nil)

    elseif screen == "articles" then
        local articles = articlesList()
        local preview = articlesPreview(articles)
        local items = {}
        for _i, a in ipairs(preview) do
            items[#items + 1] = { text = a.title, mandatory = a.status, inert = true }
        end
        if #items == 0 then
            items = { { text = _("Brak artykułów."), inert = true } }
        end
        local title = #articles > 0 and string.format("ARTYKUŁY   %d", #articles) or "ARTYKUŁY"
        self:showList(title, items, nil)

    elseif screen == "crafts" then
        local items = {}
        for _i, it in ipairs(d.crafts or {}) do
            items[#items + 1] = { text = it.sym .. "  " .. it.text, mandatory = it.meta or "", craft = it }
        end
        if #items == 0 then
            items = { { text = _("Nic nie wysłane. Wyślij wzór z Craftsss w przeglądarce."), inert = true } }
        end
        self:showList("ROBÓTKI", items, function(item, menu)
            if not item.craft then return end
            UIManager:close(menu)
            self:openPattern(item.craft.id)
        end)

    elseif screen == "learn" then
        self:showCard(dashboard)
    end
end

-- ---------------------------------------------------------------- jedzenie
--
-- The kitchen screen: what we eat, what to use up, every recipe readable at
-- the stove. Built to hang on a wall, so: read from across the room (faceFull,
-- the density setting does not shrink it), refetched every quarter of an hour
-- while it is open, and kept awake while it is on the charger. Read-only —
-- Foood is where things are edited. The server sends finished text; this only
-- lays it out and pages it.

-- One block: main.lua sits at Lua's 200-locals ceiling, so this screen's
-- locals live in their own scope.
do
local FOOOD_CACHE_FILE = DataStorage:getDataDir() .. "/cache/readingos-foood.json"
local FOOOD_REFRESH_S = 15 * 60
local FOOOD_TABS = {
    { key = "today", label = "DZIŚ" },
    { key = "pantry", label = "SPIŻARNIA" },
    { key = "recipes", label = "PRZEPISY" },
    { key = "shopping", label = "ZAKUPY" },
}

local function fooodPayloadOk(p)
    return type(p) == "table" and type(p.days) == "table" and type(p.recipes) == "table"
        and type(p.pantry) == "table"
end

local function fooodCacheSave(p)
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local encoded = encode({ timestamp = os.time(), data = p })
    if not encoded then return end
    local f = io.open(FOOOD_CACHE_FILE, "w")
    if not f then return end
    f:write(encoded)
    f:close()
end

local function fooodCacheLoad()
    local f = io.open(FOOOD_CACHE_FILE, "r")
    if not f then return nil end
    local content = f:read("*all")
    f:close()
    local cached = decode(content)
    if type(cached) ~= "table" or not fooodPayloadOk(cached.data) then return nil end
    return cached.data
end

--- Fresh when online; otherwise the last copy, whatever its age — a recipe
--- from last week is still the recipe. No request at all without a
--- connection: request() would block for its socket timeout.
--- @return table|nil data, boolean offline
function ReadingOS:fetchFoood()
    local ok_conn, connected = pcall(function() return NetworkMgr:isConnected() end)
    if ok_conn and connected then
        local body, err = request("GET", baseUrl() .. "/api/readingos/foood")
        local data = body and decode(body)
        if fooodPayloadOk(data) then
            fooodCacheSave(data)
            return data, false
        end
        logger.warn("ReadingOS: foood fetch failed:", err or "bad JSON")
    end
    return fooodCacheLoad(), true
end

--- What a refetch compares, so an unchanged quarter-hour costs no e-ink flash.
local function fooodSignature(p)
    return encode({ p.days, p.pantry, p.recipes, p.today }) or ""
end

local FooodView = InputContainer:extend {
    plugin = nil,
    dashboard = nil,
    data = nil,
    offline = false,
    tab = "today",
    page = 1,
    recipe = nil,    -- an open recipe replaces the tab's list
    back_page = 1,   -- the list page to return to from a recipe
}

function FooodView:init()
    self.opened_at = os.time()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "foood" -- Phone Companion V2: identifies this widget to executeRemoteCommand
    self.hit = {}
    self.sig = fooodSignature(self.data)
    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            Swipe = { GestureRange:new { ges = "swipe", range = self.dimen } },
        }
    end
    self.refresh_cb = function() self:refresh() end
    UIManager:scheduleIn(FOOOD_REFRESH_S, self.refresh_cb)
    self:syncAwake()
    self[1] = self:build()
end

FooodView.targetAt = Dashboard.targetAt

--- On the charger it is a wall display and stays on; on battery it sleeps as
--- usual, so a Kindle left on this screen in a bag does not drain flat.
function FooodView:syncAwake()
    local ok_c, chg = pcall(function() return Device:getPowerDevice():isCharging() end)
    local want = ok_c and chg and true or false
    if want == (self.awake or false) then return end
    local ok, PluginShare = pcall(require, "pluginshare")
    if want then
        if ok and type(PluginShare) == "table" then
            self.prev_auto_suspend = PluginShare.pause_auto_suspend
            PluginShare.pause_auto_suspend = true
        end
        UIManager:preventStandby()
    else
        if ok and type(PluginShare) == "table" then
            PluginShare.pause_auto_suspend = self.prev_auto_suspend
        end
        UIManager:allowStandby()
    end
    self.awake = want
end

function FooodView:onCharging() self:syncAwake() end
function FooodView:onNotCharging() self:syncAwake() end

function FooodView:refresh()
    UIManager:scheduleIn(FOOOD_REFRESH_S, self.refresh_cb)
    self:syncAwake()
    local data, offline = self.plugin:fetchFoood()
    if not data then return end
    local sig = fooodSignature(data)
    local changed = sig ~= self.sig or offline ~= self.offline
    self.data, self.offline, self.sig = data, offline, sig
    if self.recipe then
        -- the open recipe follows its own update, or stays as it was if gone
        for _i, r in ipairs(data.recipes) do
            if r.id == self.recipe.id then self.recipe = r end
        end
    end
    if changed then self:redraw() end
end

--- Every row of the current tab (or of the open recipe) as { widget,
--- target?, sticky? }. `sticky` keeps a header on the page of its first row.
-- ---- type: three reading distances, one shared A−/A+ step
--
-- DZIŚ is read from across the kitchen, the lists are scanned at arm's
-- length, a recipe is read over a pot. One size cannot serve all three, so
-- each keeps its own base size; the step on top is the shared A± value.
-- Sizes go through faceFull (PW3-tuned by eye
-- on 2026-11-03: the recipe size is right at the stove, the others smaller).
local FOOOD_SIZES = {
    today = { big = 13, row = 11, small = 10 }, -- a five-meal day on one page
    lists = { big = 13, row = 13, small = 11 },
    recipe = { big = 19, row = 16, small = 12 },
}

-- a no-break space keeps the chevron on the title's last line
local NBSP_CHEVRON = "\u{00A0}\u{00A0}›"

--- string.upper is bytewise: it would leave "DRUGIE śNIADANIE".
local PL_UPPER = { ["ą"] = "Ą", ["ć"] = "Ć", ["ę"] = "Ę", ["ł"] = "Ł", ["ń"] = "Ń",
    ["ó"] = "Ó", ["ś"] = "Ś", ["ź"] = "Ź", ["ż"] = "Ż" }
local function plUpper(s)
    return (tostring(s or ""):upper():gsub("[\195\196\197][\128-\191]", function(c) return PL_UPPER[c] or c end))
end
ReadingOS.plUpper = plUpper -- the kitchen block below needs it too; a field costs no outer local

function FooodView:fontKind()
    if self.recipe then return "recipe" end
    return self.tab == "today" and "today" or "lists"
end

-- The step is the one shared A± value (readingos_kitchen_font); the kitchen
-- block is defined further down, so it is reached through ReadingOS._Kitchen at call time.
function FooodView:fontStep()
    return ReadingOS._Kitchen.fontStep()
end

function FooodView:setFontStep(delta)
    local K = ReadingOS._Kitchen
    local n = math.max(K.ZOOM_MIN, math.min(K.ZOOM_MAX, K.fontStep() + delta))
    if n == K.fontStep() then return end
    set("readingos_kitchen_font", n)
    track("jedzenie", "font", self:fontKind() .. " " .. n)
    self.page = 1
    self:redraw()
end

--- The faces for the current view at its current step.
function FooodView:faces()
    local base = FOOOD_SIZES[self:fontKind()]
    local k = 1 + 0.15 * self:fontStep()
    local function sz(n) return math.max(7, math.floor(n * k + 0.5)) end
    return { big = faceFull(sz(base.big)), row = faceFull(sz(base.row)), small = faceFull(sz(base.small)),
        head = faceFull(sz(base.small + 1)) }
end

--- Every row of the current tab (or of the open recipe) as { widget,
--- target?, sticky? } at inner width `iw`. `sticky` keeps a header on the
--- page of its first row. Hierarchy is weight and size, not light gray:
--- thin gray strokes are what breaks up first on e-ink, so secondary text
--- is a dark gray at a smaller size, never a pale one.
function FooodView:entries(iw)
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local soft = Blitbuffer.COLOR_GRAY_3
    local f = self:faces()
    local d = self.data or {}
    local out = {}
    local col_gap = Screen:scaleBySize(12)

    local function box(text, face, w, opts)
        opts = opts or {}
        return TextBoxWidget:new { text = text, face = face, width = w or iw, bold = opts.bold,
            alignment = opts.right and "right" or nil, fgcolor = opts.soft and soft or nil }
    end
    local function space(px) return VerticalSpan:new { width = Screen:scaleBySize(px) } end
    local function push(widgets, target, sticky)
        out[#out + 1] = { widget = VerticalGroup:new { align = "left", unpack(widgets) },
            target = target, sticky = sticky }
    end
    --- Two columns, top-aligned: a fixed left (label, number) and the rest.
    local function cols(left_w, left, right)
        return HorizontalGroup:new { align = "top", left, HorizontalSpan:new { width = col_gap }, right }
    end
    --- A section: caps on the left, a count or status on the right, a rule.
    local function header(text, right, first)
        local l = TextWidget:new { text = plUpper(text), face = f.head, bold = true, max_width = math.floor(iw * 0.7) }
        local r = right and right ~= "" and TextWidget:new { text = right, face = f.small, fgcolor = soft,
            max_width = math.floor(iw * 0.4) } or nil
        -- measured before the group exists: an OverlapGroup sizes itself at
        -- init, and one born 0 px tall let the next row draw over the header
        local rh = l:getSize().h
        local row = OverlapGroup:new { dimen = Geom:new { w = iw, h = rh },
            LeftContainer:new { dimen = Geom:new { w = iw, h = rh }, l } }
        if r then table.insert(row, RightContainer:new { dimen = Geom:new { w = iw, h = rh }, r }) end
        push({ space(first and 0 or 18), row, space(4), rule(iw), space(10) }, nil, true)
    end
    local function note(text)
        push({ box(text, f.small, nil, { soft = true }), space(8) })
    end

    if self.recipe then
        local r = self.recipe
        push({ box(r.title or "", f.big, nil, { bold = true }), space(6) })
        local meta = r.meta or ""
        if r.planned then meta = r.planned .. " · " .. meta end
        if meta ~= "" then push({ box(meta, f.small, nil, { soft = true }), space(4) }) end
        local ings = type(r.ingredients) == "table" and r.ingredients or {}
        if #ings > 0 then
            header("Składniki", (r.missing or 0) > 0 and string.format("○ brakuje %d", r.missing) or "wszystko jest")
            -- wide enough for ○ at the stove size and at A+3 (PW3: at 16 the
            -- glyph did not fit and the box drew nothing)
            local mark_w = math.ceil(f.row.size * 1.1)
            local amt_w = math.floor(iw * 0.3)
            local name_w = iw - mark_w - amt_w - 2 * col_gap
            for _i, ing in ipairs(ings) do
                -- "name — amount" → name left, amount right-aligned in its own column
                local text = ing.text or ""
                local name, amount = text:match("^(.-) — (.+)$")
                name, amount = name or text, amount or ""
                local strong = not ing.have -- missing is what you act on
                local row = HorizontalGroup:new { align = "top",
                    box(ing.have and "✓" or "○", f.row, mark_w),
                    HorizontalSpan:new { width = col_gap },
                    box(name, f.row, name_w, { bold = strong }),
                    HorizontalSpan:new { width = col_gap },
                    box(amount, f.row, amt_w, { right = true, bold = strong }),
                }
                local w = { row }
                if ing.note then w[#w + 1] = box(ing.note, f.small, nil, { soft = true }) end
                w[#w + 1] = space(8)
                push(w)
            end
        end
        local steps = type(r.steps) == "table" and r.steps or {}
        if #steps > 0 then
            header("Przygotowanie", string.format("%d kroków", #steps))
            local num_w = Screen:scaleBySize(26)
            for i, s in ipairs(steps) do
                push({ cols(num_w, box(tostring(i), f.row, num_w, { bold = true }), box(s, f.row, iw - num_w - col_gap)),
                    space(14) })
            end
        end
        return out
    end

    if self.tab == "today" then
        local days = d.days or {}
        local label_w = math.floor(iw * 0.29) -- "PODWIECZOREK" in one piece
        local text_w = iw - label_w - col_gap
        for di, day in ipairs(days) do
            local meals = type(day.meals) == "table" and day.meals or {}
            header(day.label or "", di == 1 and string.format("%d posiłków", #meals) or nil, di == 1)
            if #meals == 0 then note("Nic nie zaplanowano.") end
            for _i, m in ipairs(meals) do
                -- a menu card: when on the left, what in bold on the right;
                -- today is read from across the room, later days are a preview
                local text, note = m.text or "", m.note
                if di == 1 and not m.recipe_id and not note then
                    -- a free-text entry is often a paragraph: its first phrase
                    -- is the dish, the rest is the kind of hint a note is
                    local head, sep, rest = text:match("^(.-[^%d])([%.,;(]) *(.+)$")
                    if head and #head >= 12 and #text > 48 then
                        text, note = head, (sep == "(" and "(" or "") .. rest
                    end
                end
                local title = text .. (m.recipe_id and NBSP_CHEVRON or "")
                local right = { box(title, di == 1 and f.big or f.row, text_w, { bold = di == 1 }) }
                if di == 1 and note then
                    -- one line: on the wall it is a hint; the recipe has room
                    right[#right + 1] = space(2)
                    right[#right + 1] = TextWidget:new { text = note, face = f.small, fgcolor = soft, max_width = text_w }
                end
                push({ cols(label_w, box(plUpper(m.label or ""), f.small, label_w, { soft = true }),
                        VerticalGroup:new { align = "left", unpack(right) }),
                    space(di == 1 and 14 or 8) },
                    m.recipe_id and { kind = "recipe", id = m.recipe_id } or nil)
            end
            local pantry = d.pantry or {}
            local first = type(pantry.use_first) == "table" and pantry.use_first or {}
            if di == 1 and #first > 0 then
                header("Zużyj najpierw", string.format("%d  ›", pantry.use_first_total or #first))
                -- three short lines: on the wall this is a nudge, SPIŻARNIA has the rest
                local lines = {}
                for k = 1, math.min(3, #first) do
                    lines[#lines + 1] = TextWidget:new { text = string.format("%s  %s", first[k].sym or "●", first[k].text or ""),
                        face = f.row, max_width = iw }
                end
                lines[#lines + 1] = space(6)
                push(lines, { kind = "tab", tab = "pantry" })
            end
        end
        if #days == 0 then note("Brak planu.") end

    elseif self.tab == "pantry" then
        local p = d.pantry or {}
        local meta_w = math.floor(iw * 0.34)
        local name_w = iw - meta_w - col_gap
        --- A pantry row: what (+ brand, then amount · date · otwarte N dni) on the
        --- left; why and where right-aligned. `brand`/`info` are absent on an old server.
        local function item(r)
            local title = string.format("%s  %s", r.sym or "●", r.text or "")
            if type(r.brand) == "string" and r.brand ~= "" then title = title .. " · " .. r.brand end
            local left = { box(title, f.row, name_w) }
            if type(r.info) == "string" and r.info ~= "" then
                left[#left + 1] = box(r.info, f.small, name_w, { soft = true })
            end
            push({ cols(name_w, VerticalGroup:new { align = "left", unpack(left) },
                    VerticalGroup:new { align = "right",
                        box(r.meta or "", f.small, meta_w, { right = true, bold = r.sym == "▲" }),
                        box(r.where or "", f.small, meta_w, { right = true, soft = true }) }),
                space(10) })
        end
        local first = type(p.use_first) == "table" and p.use_first or {}
        local low = type(p.low) == "table" and p.low or {}
        header("Zużyj najpierw", tostring(p.use_first_total or #first), true)
        if #first == 0 then note("Nic się nie psuje.") end
        for _i, r in ipairs(first) do item(r) end
        if (p.use_first_total or 0) > #first then note(string.format("+%d w Foood", p.use_first_total - #first)) end
        header("Kończy się", tostring(p.low_total or #low))
        if #low == 0 then note("Niczego nie brakuje.") end
        for _i, r in ipairs(low) do item(r) end
        if (p.low_total or 0) > #low then note(string.format("+%d w Foood", p.low_total - #low)) end
        push({ space(10), box(string.format("W spiżarni %d pozycji.", p.total or 0), f.small, nil, { soft = true }) })

    elseif self.tab == "recipes" then
        local section
        for _i, r in ipairs(d.recipes or {}) do
            local want = r.planned and "W planie" or "Książka"
            if want ~= section then
                header(want, nil, section == nil)
                section = want
            end
            local meta = r.meta or ""
            local w = { box((r.title or "") .. NBSP_CHEVRON, f.row) }
            if r.planned then
                w[#w + 1] = box(r.planned .. (meta ~= "" and " · " .. meta or ""), f.small, nil, { soft = true })
            elseif meta ~= "" then
                w[#w + 1] = box(meta, f.small, nil, { soft = true })
            end
            w[#w + 1] = space(10)
            push(w, { kind = "recipe", id = r.id })
        end
        if #(d.recipes or {}) == 0 then note("Brak przepisów.") end

    elseif self.tab == "shopping" then
        local names = (((self.dashboard or {}).data or {}).shopping or {}).items or {}
        header("Do kupienia", tostring(#names), true)
        if #names == 0 then note("Lista pusta.") end
        for _i, n in ipairs(names) do push({ box("•  " .. tostring(n), f.row), space(8) }) end
    end
    return out
end

--- Splits entries into pages that fit `avail` px; a sticky header never ends a page.
local function fooodPages(entries, avail)
    local pages, cur, used = {}, {}, 0
    for i, e in ipairs(entries) do
        local h = e.widget:getSize().h
        local need = h
        if e.sticky and entries[i + 1] then need = need + entries[i + 1].widget:getSize().h end
        if #cur > 0 and used + need > avail then
            pages[#pages + 1] = cur
            cur, used = {}, 0
        end
        cur[#cur + 1] = e
        used = used + h
    end
    if #cur > 0 then pages[#pages + 1] = cur end
    if #pages == 0 then pages[1] = {} end
    return pages
end

function FooodView:build()
    self.hit = {}
    local W, H = Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(18)
    local cw = W - 2 * pad
    local bord = Screen:scaleBySize(1)
    local ipad = Screen:scaleBySize(14)
    local iw = cw - 2 * (bord + ipad)
    local soft = Blitbuffer.COLOR_GRAY_3
    local f_bar, f_bar_b = faceFull(SIZE_META), faceFull(SIZE_HEAD)
    local bar_h = math.max(MIN_TAP, Screen:scaleBySize(40))
    local tab_h = math.max(MIN_TAP, Screen:scaleBySize(SIZE_META * 2.6))
    local pager_h = math.max(MIN_TAP, Screen:scaleBySize(34))
    local out, y = {}, pad

    local function add(widget, h)
        out[#out + 1] = widget
        y = y + (h or widget:getSize().h)
    end
    local function gap(px)
        out[#out + 1] = VerticalSpan:new { width = px }
        y = y + px
    end
    local function vline(h)
        return LineWidget:new { background = Blitbuffer.COLOR_BLACK, dimen = Geom:new { w = bord, h = h } }
    end

    -- ---- bar: the dashboard's boxed header. [× or ‹] [title] [A−] [A+] [time]
    local d = self.data or {}
    local stamp = isoUtcToHM(d.generated_at or "") or ""
    if self.offline then stamp = "offline " .. stamp end
    local step = self:fontStep()
    local lead_w = math.floor(bar_h * 1.25)
    local font_w = math.floor(bar_h * 1.25)
    local time_w = Screen:scaleBySize(self.offline and 120 or 70)
    local title_w = cw - 2 * bord - lead_w - 2 * font_w - time_w - 4 * bord
    local inner_h = bar_h - 2 * bord
    local function cell(w, widget) return CenterContainer:new { dimen = Geom:new { w = w, h = inner_h }, widget } end
    local lead = self.recipe and TextWidget:new { text = "‹", face = faceFull(SIZE_TITLE), bold = true }
        or icon("close", math.floor(inner_h * 0.5))
    local title = self.recipe and plUpper(self:tabLabel()) or "JEDZENIE"
    local bar = FrameContainer:new { bordersize = bord, padding = 0, margin = 0, radius = 0,
        HorizontalGroup:new { align = "center",
            cell(lead_w, lead), vline(inner_h),
            LeftContainer:new { dimen = Geom:new { w = title_w, h = inner_h },
                HorizontalGroup:new { HorizontalSpan:new { width = Screen:scaleBySize(12) },
                    TextWidget:new { text = title, face = f_bar_b, bold = true, max_width = title_w - Screen:scaleBySize(16) } } },
            vline(inner_h),
            cell(font_w, TextWidget:new { text = "A−", face = faceFull(SIZE_META), bold = true,
                fgcolor = step <= ReadingOS._Kitchen.ZOOM_MIN and Blitbuffer.COLOR_GRAY_9 or nil }), vline(inner_h),
            cell(font_w, TextWidget:new { text = "A+", face = faceFull(SIZE_HEAD), bold = true,
                fgcolor = step >= ReadingOS._Kitchen.ZOOM_MAX and Blitbuffer.COLOR_GRAY_9 or nil }), vline(inner_h),
            cell(time_w, TextWidget:new { text = stamp, face = f_bar, fgcolor = soft, max_width = time_w }),
        } }
    local x0 = pad + bord
    local function hitX(x1, x2, target)
        target.x1, target.x2, target.y1, target.y2 = x1, x2, y, y + bar_h
        self.hit[#self.hit + 1] = target
    end
    hitX(pad, x0 + lead_w, { kind = self.recipe and "back" or "close" })
    local xa = x0 + lead_w + bord + title_w + bord
    if self.recipe then hitX(x0 + lead_w, xa, { kind = "back" }) end
    hitX(xa, xa + font_w, { kind = "font", delta = -1 })
    hitX(xa + font_w + bord, xa + 2 * font_w + bord, { kind = "font", delta = 1 })
    add(bar, bar_h)
    gap(Screen:scaleBySize(10))

    -- ---- tabs: one segmented control, the chosen one black
    if not self.recipe then
        local seg = math.floor(cw / #FOOOD_TABS)
        local row = HorizontalGroup:new {}
        for i, t in ipairs(FOOOD_TABS) do
            local sel = t.key == self.tab
            table.insert(row, FrameContainer:new { bordersize = bord, padding = 0, margin = 0, radius = 0,
                background = sel and Blitbuffer.COLOR_BLACK or nil,
                CenterContainer:new { dimen = Geom:new { w = seg - 2 * bord, h = tab_h - 2 * bord },
                    TextWidget:new { text = t.label, face = f_bar, bold = true, max_width = seg - 2 * bord,
                        fgcolor = sel and Blitbuffer.COLOR_WHITE or nil } } })
            self.hit[#self.hit + 1] = { kind = "tab", tab = t.key, x1 = pad + (i - 1) * seg, x2 = pad + i * seg,
                y1 = y, y2 = y + tab_h }
        end
        add(row, tab_h)
        gap(Screen:scaleBySize(10))
    end

    -- ---- the card: one bordered box down to the pager, as on the dashboard
    local card_h = H - pad - y - pager_h - Screen:scaleBySize(6)
    local avail = card_h - 2 * (bord + ipad)
    local entries = self:entries(iw)
    local pages = fooodPages(entries, avail)
    if self.page > #pages then self.page = #pages end
    self.pages = #pages
    local body, by = {}, y + bord + ipad
    local shown = {}
    for _i, e in ipairs(pages[self.page]) do
        shown[e] = true
        body[#body + 1] = e.widget
        local h = e.widget:getSize().h
        if e.target then
            e.target.y1, e.target.y2 = by, by + h
            self.hit[#self.hit + 1] = e.target
        end
        by = by + h
    end
    for _i, e in ipairs(entries) do
        if not shown[e] and e.widget.free then pcall(function() e.widget:free() end) end
    end
    -- The frame reports its content's height, not `height` (PW3: the pager
    -- slid up into a short card), so the body is padded to the full box.
    if avail - (by - (y + bord + ipad)) > 0 then
        body[#body + 1] = VerticalSpan:new { width = avail - (by - (y + bord + ipad)) }
    end
    add(FrameContainer:new { bordersize = bord, padding = ipad, margin = 0, radius = 0,
        width = cw,
        VerticalGroup:new { align = "left", unpack(body) } }, card_h)
    self.card_bottom = y

    -- ---- pager: arrows and where you are; absent on a single page
    gap(Screen:scaleBySize(6))
    if #pages > 1 then
        local third = math.floor(cw / 3)
        local function pcell(s, enabled, bold)
            return CenterContainer:new { dimen = Geom:new { w = third, h = pager_h },
                TextWidget:new { text = s, face = bold and faceFull(SIZE_HEAD) or f_bar, bold = enabled,
                    fgcolor = not enabled and Blitbuffer.COLOR_GRAY_9 or nil } }
        end
        local top = y
        add(HorizontalGroup:new {
            pcell("‹", self.page > 1, true),
            pcell(string.format("%d / %d", self.page, #pages), false),
            pcell("›", self.page < #pages, true),
        }, pager_h)
        if self.page > 1 then
            self.hit[#self.hit + 1] = { kind = "page", delta = -1, x1 = pad, x2 = pad + third, y1 = top, y2 = y }
        end
        if self.page < #pages then
            self.hit[#self.hit + 1] = { kind = "page", delta = 1, x1 = pad + 2 * third, x2 = pad + cw, y1 = top, y2 = y }
        end
    end

    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = pad,
        width = W, height = H,
        VerticalGroup:new { align = "left", unpack(out) },
    }
end

function FooodView:tabLabel()
    for _i, t in ipairs(FOOOD_TABS) do
        if t.key == self.tab then return t.label end
    end
    return "PRZEPISY"
end

function FooodView:redraw()
    local old = self[1]
    self[1] = nil
    if old and old.free then pcall(function() old:free() end) end
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end

function FooodView:openRecipe(id)
    for _i, r in ipairs((self.data or {}).recipes or {}) do
        if r.id == id then
            track("jedzenie", "recipe", tostring(id))
            self.recipe, self.back_page, self.page = r, self.page, 1
            return self:redraw()
        end
    end
end

function FooodView:back()
    if not self.recipe then return self:onClose() end
    self.recipe, self.page = nil, self.back_page or 1
    self:redraw()
    return true
end

function FooodView:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end
    if t.kind == "close" then return self:onClose() end
    if t.kind == "back" then return self:back() end
    if t.kind == "page" then return t.delta > 0 and self:onNextPage() or self:onPrevPage() end
    if t.kind == "recipe" then self:openRecipe(t.id); return true end
    if t.kind == "font" then self:setFontStep(t.delta); return true end
    if t.kind == "tab" then
        if t.tab ~= self.tab then
            track("jedzenie", "tab", t.tab)
            self.tab, self.page = t.tab, 1
            self:redraw()
        end
        return true
    end
    return true
end

function FooodView:onSwipe(_arg, ges)
    if ges.direction == "west" then return self:onNextPage() end
    if ges.direction == "east" then
        if self.page > 1 then return self:onPrevPage() end
        return self:back()
    end
    return true
end

function FooodView:onNextPage()
    if self.page < (self.pages or 1) then self.page = self.page + 1; self:redraw() end
    return true
end

function FooodView:onPrevPage()
    if self.page > 1 then self.page = self.page - 1; self:redraw() end
    return true
end

function FooodView:onClose()
    track("jedzenie", "back", nil, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

function FooodView:onCloseWidget()
    UIManager:unschedule(self.refresh_cb)
    if self.awake then
        local ok, PluginShare = pcall(require, "pluginshare")
        if ok and type(PluginShare) == "table" then PluginShare.pause_auto_suspend = self.prev_auto_suspend end
        UIManager:allowStandby()
        self.awake = false
    end
    UIManager:setDirty(nil, "full")
end

function ReadingOS:openFoood(dashboard)
    local data, offline = self:fetchFoood()
    if not data then
        track("jedzenie", "open", "no data")
        UIManager:show(InfoMessage:new { text = _("Brak danych o jedzeniu. Połącz się z Wi-Fi i spróbuj jeszcze raz.") })
        return
    end
    track("jedzenie", "open", offline and "offline" or nil)
    UIManager:show(FooodView:new { plugin = self, dashboard = dashboard, data = data, offline = offline }, "full")
end
ReadingOS._FooodView = FooodView -- test_foood_layout.lua
ReadingOS._fooodPages = fooodPages
end -- jedzenie

-- ----------------------------------------------------------------- kuchnia
--
-- KUCHNIA (design row E, Leo "q42 ok", 2026-11-14): the Kindle on the kitchen
-- wall, sideways. A 56-px rail on the left picks the screen (Zadania, Gotuj,
-- Spiżarnia, Plan, Czytaj); everything is drawn against the 724×536 mockup and
-- scaled by the short side (×2 on the PW3). One table, not a pile of locals:
-- main.lua sits at LuaJIT's 200-local ceiling.
--
-- It turns the screen itself and turns it back only if it did — not through
-- ssEnterLandscape, whose saved mode belongs to the sleep screen. The sleep
-- screen closes it first (closeOpenTeraz), so its restore never lands on a
-- half-drawn sleep page.
local Kitchen = {}
do
local CACHE_FILE = DataStorage:getDataDir() .. "/cache/readingos-kitchen.json"
local UNDO_S = 120 -- Q61: COFNIJ stays in the footer for two minutes
ReadingOS.UNDO_S = UNDO_S -- home reads it at call time
local RAIL = {
    { key = "cook", icon = "k_cook" },
    { key = "pantry", icon = "k_pantry" },
    { key = "plan", icon = "k_plan" },
    { key = "recipes", icon = "k_recipes" }, -- 2.19 PRZEPISY
    { key = "read", icon = "k_read" },
}

-- Phosphor (MIT) bold glyphs from the mockup; white twins for the selected rail cell.
local function phosphor(d)
    return [[<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 256 256"><path fill="#000000" d="]] .. d .. [["/></svg>]]
end
ICON_SVG.k_tasks = phosphor("M228,128a12,12,0,0,1-12,12H128a12,12,0,0,1,0-24h88A12,12,0,0,1,228,128ZM128,76h88a12,12,0,0,0,0-24H128a12,12,0,0,0,0,24Zm88,104H128a12,12,0,0,0,0,24h88a12,12,0,0,0,0-24ZM79.51,39.51,56,63l-7.51-7.52a12,12,0,0,0-17,17l16,16a12,12,0,0,0,17,0l32-32a12,12,0,0,0-17-17Zm0,64L56,127l-7.51-7.52a12,12,0,1,0-17,17l16,16a12,12,0,0,0,17,0l32-32a12,12,0,0,0-17-17Zm0,64L56,191l-7.51-7.52a12,12,0,1,0-17,17l16,16a12,12,0,0,0,17,0l32-32a12,12,0,0,0-17-17Z")
ICON_SVG.k_cook = phosphor("M253.76,93A12,12,0,0,0,237,90.24l-9,6.44V80a12,12,0,0,0-12-12H40A12,12,0,0,0,28,80V96.68l-9-6.44A12,12,0,1,0,5,109.76l23,16.42V184a36,36,0,0,0,36,36H192a36,36,0,0,0,36-36V126.18l23-16.42A12,12,0,0,0,253.76,93ZM204,184a12,12,0,0,1-12,12H64a12,12,0,0,1-12-12V92H204ZM76,40V16a12,12,0,0,1,24,0V40a12,12,0,0,1-24,0Zm40,0V16a12,12,0,0,1,24,0V40a12,12,0,0,1-24,0Zm40,0V16a12,12,0,0,1,24,0V40a12,12,0,0,1-24,0Z")
ICON_SVG.k_pantry = phosphor("M188,49.68V32a20,20,0,0,0-20-20H88A20,20,0,0,0,68,32V49.68A44.06,44.06,0,0,0,36,92V200a44.05,44.05,0,0,0,44,44h96a44.05,44.05,0,0,0,44-44V92A44.06,44.06,0,0,0,188,49.68ZM164,48H140V36h24ZM116,36V48H92V36Zm80,164a20,20,0,0,1-20,20H80a20,20,0,0,1-20-20V92A20,20,0,0,1,80,72h96a20,20,0,0,1,20,20Z")
ICON_SVG.k_plan = phosphor("M208,28H188V24a12,12,0,0,0-24,0v4H92V24a12,12,0,0,0-24,0v4H48A20,20,0,0,0,28,48V208a20,20,0,0,0,20,20H208a20,20,0,0,0,20-20V48A20,20,0,0,0,208,28ZM68,52a12,12,0,0,0,24,0h72a12,12,0,0,0,24,0h16V76H52V52ZM52,204V100H204V204Zm92-76a16,16,0,1,1-16-16A16,16,0,0,1,144,128Zm48,0a16,16,0,1,1-16-16A16,16,0,0,1,192,128ZM96,176a16,16,0,1,1-16-16A16,16,0,0,1,96,176Zm48,0a16,16,0,1,1-16-16A16,16,0,0,1,144,176Zm48,0a16,16,0,1,1-16-16A16,16,0,0,1,192,176Z")
ICON_SVG.k_read = phosphor("M232,44H160a43.86,43.86,0,0,0-32,13.85A43.86,43.86,0,0,0,96,44H24A12,12,0,0,0,12,56V200a12,12,0,0,0,12,12H96a20,20,0,0,1,20,20,12,12,0,0,0,24,0,20,20,0,0,1,20-20h72a12,12,0,0,0,12-12V56A12,12,0,0,0,232,44ZM96,188H36V68H96a20,20,0,0,1,20,20V192.81A43.79,43.79,0,0,0,96,188Zm124,0H160a43.71,43.71,0,0,0-20,4.83V88a20,20,0,0,1,20-20h60Z")
-- 2.19 PRZEPISY: Phosphor Notebook bold (MIT). BookOpen is k_read's already.
ICON_SVG.k_recipes = phosphor("M108,108a12,12,0,0,1,12-12h56a12,12,0,0,1,0,24H120A12,12,0,0,1,108,108Zm68,28H120a12,12,0,0,0,0,24h56a12,12,0,0,0,0-24Zm52-88V208a20,20,0,0,1-20,20H48a20,20,0,0,1-20-20V48A20,20,0,0,1,48,28H208A20,20,0,0,1,228,48ZM52,204H68V52H52ZM204,52H92V204H204Z")
-- Q93 (2.16.2): the rail's first cell goes back to the ReadingOS dashboard.
ICON_SVG.k_home = phosphor("M222.14,105.85l-80-80a20,20,0,0,0-28.28,0l-80,80A19.86,19.86,0,0,0,28,120v96a12,12,0,0,0,12,12h64a12,12,0,0,0,12-12V164h24v52a12,12,0,0,0,12,12h64a12,12,0,0,0,12-12V120A19.86,19.86,0,0,0,222.14,105.85ZM204,204H164V152a12,12,0,0,0-12-12H104a12,12,0,0,0-12,12v52H52V121.65l76-76,76,76Z")
for _i, r in ipairs(RAIL) do
    ICON_SVG[r.icon .. "_w"] = ICON_SVG[r.icon]:gsub("#000000", "#FFFFFF")
end

-- ---- geometry: mockup px → device px, mockup font px → a cfont face

local function px(n)
    return math.floor(n * math.min(Screen:getWidth(), Screen:getHeight()) / 536 + 0.5)
end
Kitchen.px = px

--- A−/A+ on the rail (Q65, Q67): one text size for every kitchen screen.
--- Text and the rows that hold it grow together; columns, buttons and the
--- rail keep their drawn size, so a bigger size means fewer rows to a page.
Kitchen.ZOOM_MIN, Kitchen.ZOOM_MAX = -2, 3
function Kitchen.fontStep()
    local n = math.floor(tonumber(get("readingos_kitchen_font")) or 0)
    return math.max(Kitchen.ZOOM_MIN, math.min(Kitchen.ZOOM_MAX, n))
end
function Kitchen.zoom() return 1 + 0.1 * Kitchen.fontStep() end
--- A height that holds text: grows and shrinks with A−/A+.
local function zpx(n) return px(n * Kitchen.zoom()) end

local function kface(n, raw)
    -- Font:getFace scales by DPI itself; hand it the size that lands on px(n).
    -- `raw` = the rail's own labels, which stay put while A−/A+ move the rest.
    local dpi = Screen:scaleBySize(1000) / 1000
    local size = raw and px(n) or zpx(n)
    return Font:getFace("cfont", math.max(1, math.floor(size / dpi + 0.5)))
end
Kitchen.zpx, Kitchen.kface = zpx, kface -- reachable from the screens above and below this block

local function ktext(s, n, bold, max_w, white)
    return TextWidget:new {
        text = tostring(s or ""), face = kface(n), bold = bold or nil, max_width = max_w,
        fgcolor = white and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
    }
end

local function hline(w, n)
    return LineWidget:new { dimen = Geom:new { w = w, h = px(n or 1) }, background = Blitbuffer.COLOR_BLACK }
end

local function vline(h, n)
    return LineWidget:new { dimen = Geom:new { w = px(n or 3), h = h }, background = Blitbuffer.COLOR_BLACK }
end

--- A fixed w×h cell, content left (after `pad`) or centred.
local function cell(w, h, child, pad, center)
    if center then return CenterContainer:new { dimen = Geom:new { w = w, h = h }, child } end
    return LeftContainer:new { dimen = Geom:new { w = w, h = h },
        HorizontalGroup:new { align = "center", HorizontalSpan:new { width = pad or 0 }, child } }
end

--- The black strip that heads a column: MOŻESZ TERAZ · 4.
local function band(w, label)
    return FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, padding = 0, margin = 0,
        width = w, height = zpx(24),
        cell(w, zpx(24), ktext(label, 12, true, w - 2 * px(14), true), px(14)),
    }
end

--- A bordered button; `on` = filled black (selected chip, GOTUJ).
local function button(w, h, label, n, on)
    return FrameContainer:new {
        background = on and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        bordersize = px(3), radius = px(8), padding = 0, margin = 0, width = w, height = h,
        cell(w - 2 * px(3), h - 2 * px(3), ktext(label, n, true, w - 2 * px(10), on), 0, true),
    }
end

local function checkbox(n)
    -- FrameContainer measures its content, not width/height (those only paint), so the
    -- box gets content of its own size or it draws over the title (1252, PW3 photo).
    local inner = px(n) - 2 * px(3)
    return FrameContainer:new { bordersize = px(3), radius = px(5), padding = 0, margin = 0,
        width = px(n), height = px(n),
        CenterContainer:new { dimen = Geom:new { w = inner, h = inner }, HorizontalSpan:new { width = 0 } } }
end

local function plural(n, one, few, many)
    if n == 1 then return one end
    local d, h = n % 10, n % 100
    if d >= 2 and d <= 4 and (h < 12 or h > 14) then return few end
    return many
end
Kitchen.plural = plural

-- BEGIN quiet-pure (test_kitchen_quiet.lua runs this region on its own)
-- Quiet hours (Q78–Q80, Q83–Q86): hand-set windows in which the kitchen does
-- not refresh by itself. A window is { days = all|wd|we, from, to } in minutes
-- after midnight, 30-min steps; to < from runs past midnight. It belongs to
-- the day it STARTS on: Fri 22:30–Sat 6:30 is a pon–pt window. Windows that
-- overlap or touch chain into one quiet span. Edges come from os.time on
-- local fields, never from adding seconds, so a DST night lands right.
local Quiet = {}
Quiet.MAX = 3
Quiet.DAYS = { "all", "wd", "we" }
Quiet.DAY_LABEL = { all = "codziennie", wd = "pon–pt", we = "sob–nd" }
Quiet.EVERY = { 5, 10, 15, 30, 60 }
Quiet.DEFAULT = { { days = "all", from = 22 * 60 + 30, to = 6 * 60 + 30 } }
Quiet.HORIZON = 8 * 86400

--- 390 → "6:30" (no leading zero).
function Quiet.hm(m)
    m = math.floor(tonumber(m) or 0) % 1440
    return string.format("%d:%02d", math.floor(m / 60), m % 60)
end

--- CO ILE: one of 5/10/15/30/60 minutes, anything else → 15.
function Quiet.every(n)
    n = tonumber(n)
    for _i, e in ipairs(Quiet.EVERY) do if e == n then return e end end
    return 15
end

--- codziennie → pon–pt → sob–nd → codziennie (Q79).
function Quiet.nextDays(d)
    for i, k in ipairs(Quiet.DAYS) do
        if k == d then return Quiet.DAYS[i % #Quiet.DAYS + 1] end
    end
    return Quiet.DAYS[1]
end

--- ±30 min, 23:30 + 30 → 0:00; never onto `other` (from == to means nothing).
function Quiet.step(m, delta, other)
    local n = (m + delta) % 1440
    if n == other then return m end
    return n
end

--- A fresh, valid list: new tables (the settings store keeps a reference to
--- whatever it was handed), 30-min steps, from ≠ to, at most MAX.
function Quiet.clean(list)
    local out = {}
    if type(list) ~= "table" then return out end
    for _i, w in ipairs(list) do
        local f = type(w) == "table" and tonumber(w.from)
        local t = type(w) == "table" and tonumber(w.to)
        if f and t and f % 30 == 0 and t % 30 == 0 and f >= 0 and f < 1440 and t >= 0 and t < 1440
            and f ~= t and #out < Quiet.MAX then
            out[#out + 1] = { days = Quiet.DAY_LABEL[w.days] and w.days or "all", from = f, to = t }
        end
    end
    return out
end

local function dayOk(days, wday) -- wday: 1 = Sunday
    if days == "wd" then return wday >= 2 and wday <= 6 end
    if days == "we" then return wday == 1 or wday == 7 end
    return true
end

local function at(t, minutes, plus_day)
    return os.time { year = t.year, month = t.month, day = t.day + (plus_day and 1 or 0),
        hour = math.floor(minutes / 60), min = minutes % 60, sec = 0 }
end

--- Merged quiet spans { s, e } from yesterday to 8 days ahead of `now`.
function Quiet.spans(windows, now)
    local base = os.date("*t", now)
    local raw = {}
    for dd = -1, 8 do
        local t = os.date("*t", os.time { year = base.year, month = base.month, day = base.day + dd, hour = 12 })
        for _i, w in ipairs(windows or {}) do
            if dayOk(w.days, t.wday) then
                local s, e = at(t, w.from), at(t, w.to, w.to < w.from)
                if e > s then raw[#raw + 1] = { s, e } end
            end
        end
    end
    table.sort(raw, function(a, b) return a[1] < b[1] end)
    local out = {}
    for _i, r in ipairs(raw) do
        local last = out[#out]
        if last and r[1] <= last[2] then
            out[#out] = { last[1], math.max(last[2], r[2]) }
        else
            out[#out + 1] = r
        end
    end
    return out
end

--- The quiet span `now` is in: start, end — end nil when it never ends
--- within the horizon (windows chained round the clock). nil when not quiet.
function Quiet.span(windows, now)
    for _i, sp in ipairs(Quiet.spans(windows, now)) do
        if sp[1] <= now and now < sp[2] then
            return sp[1], (sp[2] - now < Quiet.HORIZON) and sp[2] or nil
        end
    end
    return nil
end

--- The next quiet start after `now` (outside the span `now` may be in).
function Quiet.nextStart(windows, now)
    for _i, sp in ipairs(Quiet.spans(windows, now)) do
        if sp[1] > now then return sp[1] end
    end
    return nil
end

--- What the kitchen does next by itself: { at, kind } with kind
--- refresh | quiet_start | quiet_end, or nil for nothing at all.
--- auto off: only quiet starts (the light goes off, Q83), never an end.
function Quiet.next(now, auto, every, windows)
    local s, e = Quiet.span(windows, now)
    if s and auto then return e and { at = e, kind = "quiet_end" } or nil end
    local qs = Quiet.nextStart(windows, now)
    if not auto then return qs and { at = qs, kind = "quiet_start" } or nil end
    local r = now + Quiet.every(every) * 60
    if qs and qs <= r then return { at = qs, kind = "quiet_start" } end
    return { at = r, kind = "refresh" }
end
-- END quiet-pure
Kitchen.Quiet = Quiet

--- The refresh settings (D1), read fresh every time; the windows list is a copy.
function Kitchen.cfg()
    local q = get("readingos_kitchen_quiet")
    return {
        auto = get("readingos_kitchen_auto") ~= false,
        every = Quiet.every(get("readingos_kitchen_every")),
        windows = Quiet.clean(q == nil and Quiet.DEFAULT or q),
        light_on = get("readingos_kitchen_quiet_light") == true, -- default WYŁ: dark in quiet
    }
end

--- The one planner for every screen that refreshes by itself (Q211): the next
--- { at, kind } from the shared settings, and what to do when it is due.
function Kitchen.plan(now)
    local cfg = Kitchen.cfg()
    return Quiet.next(now, cfg.auto, cfg.every, cfg.windows)
end

--- A due event on home or TERAZ (KUCHNIA has its own View:quietEvent): the
--- light follows the quiet window (Q80/Q83/Q85, same functions as KUCHNIA).
--- Returns true when the screen should refetch now.
function Kitchen.onEvent(plugin, ev, cfg)
    if ev.kind == "quiet_start" then
        if not cfg.light_on then Kitchen.lightOff(plugin) end
        return cfg.auto -- Q84: quiet starts with one last fetch
    elseif ev.kind == "quiet_end" then
        Kitchen.lightBack(plugin)
    end
    return true
end

--- The header's state, one wording for E1/E3/E4/D1 (mockup D2):
---   stan na 14:30 · następne 14:45          (automatycznie)
---   stan na 22:30 · cisza do 6:30           (a quiet window)
---   stan na 14:30 · odświeżanie wyłączone   (SAMO SIĘ ODŚWIEŻA = WYŁ)
---   stan na 13:10 · brak sieci, spróbuję 14:45
--- Off beats quiet beats the network; offline in quiet or off says both.
--- `at` = the time the shown data is from (E4 on another week); offline it
--- is the cache's own time, never the open time. No "›" — callers add it.
function Kitchen.status(v, at)
    local shown = at or (v.offline and v.saved_at or (not v.offline and v.fetched_at)) or nil
    local head = _("stan na ") .. (shown and Kitchen.clock(shown) or "?")
    local cfg = Kitchen.cfg()
    local net = v.offline and _("brak sieci") or nil
    local tail
    if not cfg.auto then
        tail = _("odświeżanie wyłączone")
    else
        local qs, qe = Quiet.span(cfg.windows, os.time())
        if qs then
            tail = qe and (_("cisza do ") .. Kitchen.clock(qe)) or _("cisza")
        elseif net then
            local ev = v.next_event
            return head .. " · " .. net .. (ev and (_(", spróbuję ") .. Kitchen.clock(ev.at)) or "")
        else
            local ev = v.next_event
            tail = ev and (_("następne ") .. Kitchen.clock(ev.at)) or nil
        end
    end
    if net and tail then tail = net .. " · " .. tail end
    return head .. (tail and (" · " .. tail) or "")
end

-- ---- data: GET /api/readingos/kitchen, the default week cached like Foood

local function payloadOk(p)
    return type(p) == "table" and type(p.tasks) == "table" and type(p.pantry) == "table"
end
Kitchen.payloadOk = payloadOk

local function cacheSave(p)
    util.makePath(DataStorage:getDataDir() .. "/cache/")
    local encoded = encode({ timestamp = os.time(), data = p })
    if not encoded then return end
    local f = io.open(CACHE_FILE, "w")
    if not f then return end
    f:write(encoded)
    f:close()
end

local function cacheLoad()
    local f = io.open(CACHE_FILE, "r")
    if not f then return nil end
    local content = f:read("*all")
    f:close()
    local cached = decode(content)
    if type(cached) ~= "table" or not payloadOk(cached.data) then return nil end
    return cached.data, tonumber(cached.timestamp)
end

--- @return table|nil data, boolean offline, number|nil saved_at (when offline)
--- "?q=mutti&loc=3&cat=Sosy" — empty parts dropped, values url-encoded; "" when nothing is set.
function Kitchen.query(parts)
    local out = {}
    for _i, kv in ipairs(parts or {}) do
        local v = kv[2]
        if v ~= nil and tostring(v) ~= "" then
            out[#out + 1] = kv[1] .. "=" .. (tostring(v):gsub("[^%w%-_%.~]", function(c)
                return string.format("%%%02X", c:byte())
            end))
        end
    end
    return #out > 0 and ("?" .. table.concat(out, "&")) or ""
end

--- `search` = the pantry's q/loc/cat as a Kitchen.query string. A filtered
--- answer is never cached, and offline it is nil — the old list stays.
function Kitchen.fetch(from, search)
    local ok_conn, connected = pcall(function() return NetworkMgr:isConnected() end)
    if ok_conn and connected then
        local qs = search or Kitchen.query { { "from", from } }
        local url = baseUrl() .. "/api/readingos/kitchen" .. qs
        local body, err = request("GET", url)
        local data = body and decode(body)
        if payloadOk(data) then
            if not from and not search then cacheSave(data) end
            return data, false, nil
        end
        logger.warn("ReadingOS: kitchen fetch failed:", err or "bad JSON")
    end
    if from or search then return nil, true, nil end
    local data, saved_at = cacheLoad()
    return data, true, saved_at
end

--- A copy of the payload without task `id` (just done) and with ZROBIONE + 1.
--- The refetch right after confirms it; offline, the row is gone anyway.
function Kitchen.without(data, id)
    local t = data.tasks or {}
    local function keep(rows)
        local out = {}
        for _i, r in ipairs(rows or {}) do if r.id ~= id then out[#out + 1] = r end end
        return out
    end
    local tasks = {}
    for k, v in pairs(t) do tasks[k] = v end
    tasks.now, tasks.later = keep(t.now), keep(t.later)
    tasks.done = (tonumber(t.done) or 0) + 1
    local out = {}
    for k, v in pairs(data) do out[k] = v end
    out.tasks = tasks
    return out
end

--- E1's meta line under a task: "porządki · zaległe".
local WHEN_WORD = { ["wcześniej"] = "zaległe" }
function Kitchen.taskMeta(r)
    local chip = lowerKey(tostring(r.chip or "")) -- UTF-8 aware: "PORZĄDKI" → "porządki"
    local when = WHEN_WORD[r.when] or r.when
    if chip == "" then return when or "" end
    return when and (chip .. " · " .. when) or chip
end

local function chipFilter(rows, chip)
    if not chip then return rows or {} end
    local out = {}
    for _i, r in ipairs(rows or {}) do if r.chip == chip then out[#out + 1] = r end end
    return out
end

--- Rows that fit in `avail` px at `row_h` each; past that the last slot is a
--- pager ("WIĘCEJ · 1/3 ›"). @return slice, page, pages, per_page
function Kitchen.pageOf(rows, avail, row_h, page)
    local fit = math.max(1, math.floor(avail / row_h))
    if #rows <= fit then return rows, 1, 1, fit end
    local per = math.max(1, fit - 1)
    local pages = math.ceil(#rows / per)
    page = math.min(math.max(1, page or 1), pages)
    local out = {}
    for i = (page - 1) * per + 1, math.min(#rows, page * per) do out[#out + 1] = rows[i] end
    return out, page, pages, per
end

-- ---- the view

local View = InputContainer:extend {
    plugin = nil,
    dashboard = nil,
    data = nil,
    offline = false,
    saved_at = nil,
    screen = "cook",  -- 2.19: KUCHNIA opens on GOTUJ; ZADANIA is tasks_only below
    tasks_only = false, -- true = the standalone ZADANIA view: no rail, own ✕, screen "tasks"
    chip = nil,       -- nil = WSZYSTKO
    now_page = 1,
    later_page = 1,
}
-- the footer's COFNIJ (Q61) is the plugin's shared last_act record, not a field here
Kitchen.View = View
View.targetAt = Dashboard.targetAt

function View:init()
    self.opened_at = os.time()
    self.opened_step = Kitchen.fontStep() -- leaving with another A± step rebuilds home
    -- Turn first, then measure: every row sizes itself off Screen:getWidth().
    local ok, mode = pcall(function() return Screen:getRotationMode() end)
    if ok and type(mode) == "number" and mode % 2 == 0 then
        self.saved_rotation = mode
        pcall(function() Screen:setRotationMode(Screen.DEVICE_ROTATED_CLOCKWISE) end)
    end
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "kitchen" -- Phone Companion V2: back/home close it like any screen
    Kitchen.open = self
    self.hit = {}
    self.fetched_at = os.time()
    if Device:isTouchDevice() then
        self.ges_events = { Tap = { GestureRange:new { ges = "tap", range = self.dimen } } }
    end
    self.refresh_cb = function() self:refresh() end -- post-action refetch: manual, leaves a recipe
    self.event_cb = function() self:quietEvent() end
    self.undo_cb = function() if not self.closed then self:redraw() end end
    self:schedule()
    self:syncAwake()
    self[1] = self:build()
end

--- On the charger it is a wall display and stays on (FooodView's rule).
function View:syncAwake()
    local ok_c, chg = pcall(function() return Device:getPowerDevice():isCharging() end)
    self.awake = ok_c and chg and true or false
    Kitchen.hold("charger", self.awake)
end
function View:onCharging() self:syncAwake() end
function View:onNotCharging() self:syncAwake() end

--- The one thing the kitchen does next by itself (D1 settings, quiet
--- windows), in one slot. Set again after every refresh, so a tap or
--- ODŚWIEŻ TERAZ in quiet points it at the quiet end, not +15 min.
function View:schedule()
    UIManager:unschedule(self.event_cb)
    self.next_event = nil
    if self.closed then return end
    local cfg, now = Kitchen.cfg(), os.time()
    local ev = Quiet.next(now, cfg.auto, cfg.every, cfg.windows)
    self.next_event = ev
    if ev then UIManager:scheduleIn(math.max(1, ev.at - now), self.event_cb) end
end

function View:quietEvent()
    local ev = self.next_event
    if self.closed or not ev then return end
    local now = os.time()
    if now < ev.at then -- the timer runs on its own clock; a second early is not yet
        return UIManager:scheduleIn(ev.at - now, self.event_cb)
    end
    local cfg = Kitchen.cfg()
    if ev.kind == "quiet_start" then
        if not cfg.light_on then Kitchen.lightOff(self.plugin) end -- Q80/Q83
        if not cfg.auto then return self:schedule() end
        track("kuchnia", "quiet", "start")
    elseif ev.kind == "quiet_end" then
        Kitchen.lightBack(self.plugin) -- Q85: auto WŁ gives the level back at the end
        track("kuchnia", "quiet", "end")
    end
    return self:refresh(true) -- Q84: quiet starts with one last fetch, the frozen view
end

--- On schedule, and right after a tap. Always redraws: the header's
--- "stan na" is part of what the screen says.
function View:refresh(scheduled)
    if self.closed then return end
    if self.recipe_mode then
        -- a timer never pulls today's data under a recipe being cooked; ⟳ does
        if scheduled then return self:schedule() end
        self:leaveRecipe(true)
    end
    self:syncAwake()
    local data, offline, saved_at = Kitchen.fetch(nil, self:pantrySearchQuery())
    if data then
        self.data, self.offline, self.saved_at = data, offline, saved_at
        if not offline then self.fetched_at = os.time() end
    end
    self:schedule()
    self:redraw()
end

function View:redraw()
    local old = self[1]
    self[1] = nil
    if old and old.free then pcall(function() old:free() end) end
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end

function View:claim(x1, y1, x2, y2, target)
    target.x1, target.y1, target.x2, target.y2 = x1, y1, x2, y2
    self.hit[#self.hit + 1] = target
end

function View:build()
    self.hit = {}
    local W, H = self.dimen.w, self.dimen.h
    local rail_w = self.tasks_only and 0 or px(56)
    local body
    if self.screen == "tasks" then
        body = self:buildTasks(rail_w, W - rail_w, H)
    elseif self.screen == "cook" then
        body = self:buildCook(rail_w, W - rail_w, H)
    elseif self.screen == "pantry" then
        body = self:buildUsed(rail_w, W - rail_w, H) or self:buildPantry(rail_w, W - rail_w, H)
    elseif self.screen == "plan" then
        body = self:buildPlan(rail_w, W - rail_w, H)
    elseif self.screen == "recipes" then
        body = self:buildRecipes(rail_w, W - rail_w, H)
    elseif self.screen == "settings" then
        body = self:buildSettings(rail_w, W - rail_w, H)
    else
        body = cell(W - rail_w, H, ktext(_("Wkrótce."), 18, true), 0, true)
    end
    if self.tasks_only then -- no rail to hold the height: a short body (settings) is padded down to the edge
        local bh = body:getSize().h
        if bh < H then body = VerticalGroup:new { align = "left", body, VerticalSpan:new { width = H - bh } } end
    end
    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0, width = W, height = H,
        HorizontalGroup:new { align = "top", self.tasks_only and body or self:buildRail(rail_w, H), (not self.tasks_only) and body or nil },
    }
end

function View:buildRail(w, H)
    local inner = w - px(3)
    local cells = { { icon = "k_home", target = { kind = "home" } } } -- Q93: back to the dashboard
    self.light_text, self.light_region, self.light_cells = nil, nil, nil
    for i, r in ipairs(RAIL) do
        cells[#cells + 1] = { icon = r.icon, on = r.key == self.screen, rule = i == 1 and 3 or nil,
            target = { kind = "rail", key = r.key } }
    end
    -- Q65: text size and light, the same spot on every kitchen screen
    local step = Kitchen.fontStep()
    cells[#cells + 1] = { label = "A−", off = step <= Kitchen.ZOOM_MIN, rule = 3, target = { kind = "zoom", delta = -1 } }
    cells[#cells + 1] = { label = "A+", off = step >= Kitchen.ZOOM_MAX, target = { kind = "zoom", delta = 1 } }
    local level = self.plugin.lightLevel and self.plugin:lightLevel()
    if level then -- no front light, no ☼ cells
        local max = self.plugin.lightMax and self.plugin:lightMax()
        local label, sun = lightLabel(level, "k_sun", max)
        -- Q101: ☼− greys at 0 and ☼+ at the top, like A−/A+
        cells[#cells + 1] = { icon = "k_sun", label = "−", off = level <= 0, rule = 3, light = "down",
            target = { kind = "light", delta = -LIGHT_STEP } }
        cells[#cells + 1] = { icon = sun, label = label, level = true } -- Q94/Q100: where the light is now
        cells[#cells + 1] = { icon = "k_sun", label = "+", off = max and level >= max or false, light = "up",
            target = { kind = "light", delta = LIGHT_STEP } }
    end
    local col = VerticalGroup:new { align = "left" }
    local y = 0
    for i, c in ipairs(cells) do
        local h = (i == #cells) and (H - y) or math.floor(H / #cells)
        local line = i > 1 and px(c.rule or 1) or 0
        if line > 0 then table.insert(col, hline(inner, c.rule)) end
        local face
        if c.label then
            local text = TextWidget:new { text = c.label, face = kface(18, true), bold = true,
                fgcolor = c.off and Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_BLACK }
            local glyph = c.icon and ((c.off and c.icon == "k_sun") and "k_sun_g" or c.icon)
            local gap = (c.level and c.label == "") and 0 or px(2)
            face = c.icon and HorizontalGroup:new { align = "center",
                icon(glyph, (c.level and c.label == "") and px(30) or px(22)),
                HorizontalSpan:new { width = gap }, text } or text
            if c.level or c.light then
                -- Q100/Q101: a ☼ tap rebuilds just these three cells in place
                self.light_cells = self.light_cells or {}
                self.light_cells[c.light or "level"] = { group = face, text = text, icon = glyph }
            end
            if c.level then
                self.light_text = text
                self.light_icon = glyph
            end
            if c.light == "down" then self.light_top = y + line end
            if c.light == "up" then
                self.light_region = Geom:new { x = 0, y = self.light_top, w = inner, h = y + h - self.light_top }
            end
        else
            face = icon(c.on and (c.icon .. "_w") or c.icon, px(28))
        end
        table.insert(col, FrameContainer:new {
            background = c.on and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            bordersize = 0, padding = 0, margin = 0, width = inner, height = h - line,
            cell(inner, h - line, face, 0, true),
        })
        if c.target then self:claim(0, y, w, y + h, c.target) end
        y = y + h
    end
    return HorizontalGroup:new { align = "top", col, vline(H) }
end

--- Q100/Q101: after a ☼ tap — the sun and number in the middle cell, ☼− grey
--- at 0, ☼+ grey at the top — then one repaint of those three cells.
function View:paintLight(level)
    local max = self.plugin.lightMax and self.plugin:lightMax()
    local label, sun = lightLabel(level, "k_sun", max)
    local cells = self.light_cells
    local function set(c, glyph, size, text, grey, gap)
        if not c then return end
        if c.icon ~= glyph then c.group[1] = icon(glyph, size); c.icon = glyph end
        c.text:setText(text)
        c.text.fgcolor = grey and Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_BLACK
        c.group[2].width = gap
        if c.group.resetLayout then c.group:resetLayout() end
    end
    set(cells.level, sun, label == "" and px(30) or px(22), label, false, label == "" and 0 or px(2))
    local down_off, up_off = level <= 0, max and level >= max or false
    set(cells.down, down_off and "k_sun_g" or "k_sun", px(22), "−", down_off, px(2))
    set(cells.up, up_off and "k_sun_g" or "k_sun", px(22), "+", up_off, px(2))
    self.light_text, self.light_icon = cells.level and cells.level.text, sun
    UIManager:setDirty(self, "ui", self.light_region)
end

--- Header: "piątek, 13 listopada  stan na 14:30 · następne 14:45"  ⚙ ⟳
function View:buildHeader(x0, w)
    local d = self.data or {}
    local h = px(56)
    local gap = px(8)
    local close_w = self.tasks_only and (px(46) + gap) or 0 -- standalone ZADANIA: ✕ after ⟳
    local btn_w = 2 * px(46) + gap + close_w
    local status = Kitchen.status(self)
    local title = d.today_label or ""
    if d.today and d.today ~= os.date("%Y-%m-%d") then title = _("NIEAKTUALNE · ") .. title end
    local left_w = w - 2 * px(14) - btn_w - px(12)
    local title_w = ktext(title, 22, true, left_w):getSize().w
    local left = HorizontalGroup:new { align = "center",
        ktext(title, 22, true, left_w),
        HorizontalSpan:new { width = px(12) },
        ktext(status, 14, false, math.max(1, left_w - title_w - px(12))),
    }
    local row = HorizontalGroup:new { align = "center",
        cell(w - btn_w - px(14), h - px(3), left, px(14)),
        Kitchen.settingsBtn(), HorizontalSpan:new { width = gap }, Kitchen.refreshBtn(),
        self.tasks_only and HorizontalSpan:new { width = gap } or HorizontalSpan:new { width = 0 },
        self.tasks_only and Kitchen.iconBtn("close") or HorizontalSpan:new { width = 0 },
    }
    local bx = x0 + w - btn_w - px(14)
    self:claim(x0, 0, bx + px(46) + math.floor(gap / 2), h, { kind = "settings" })
    if self.tasks_only then
        local cx = bx + 2 * px(46) + gap + math.floor(gap / 2)
        self:claim(bx + px(46) + math.floor(gap / 2), 0, cx, h, { kind = "refresh" })
        self:claim(cx, 0, x0 + w, h, { kind = "close" })
    else
        self:claim(bx + px(46) + math.floor(gap / 2), 0, x0 + w, h, { kind = "refresh" })
    end
    return VerticalGroup:new { align = "left", row, hline(w, 3) }, h
end

--- WSZYSTKO · 7 | PORZĄDKI · 4 | JEDZENIE · 1 | PRADA · 2
function View:buildChips(x0, y0, w)
    local t = (self.data or {}).tasks or {}
    local chips = { { label = _("WSZYSTKO · ") .. tostring(t.total or 0), chip = nil } }
    for _i, c in ipairs(t.chips or {}) do
        chips[#chips + 1] = { label = tostring(c.name) .. " · " .. tostring(c.n or 0), chip = c.name }
    end
    local pad, gap, ch = px(14), px(6), px(48)
    local cw = math.floor((w - 2 * pad - (#chips - 1) * gap) / #chips)
    local row = HorizontalGroup:new { align = "center", HorizontalSpan:new { width = pad } }
    local x = x0 + pad
    for i, c in ipairs(chips) do
        if i > 1 then table.insert(row, HorizontalSpan:new { width = gap }) end
        table.insert(row, button(cw, ch, c.label, 12, c.chip == self.chip))
        self:claim(x, y0, x + cw, y0 + ch + 2 * px(8), { kind = "chip", chip = c.chip })
        x = x + cw + gap
    end
    local h = ch + 2 * px(8)
    return cell(w, h, row, 0), h
end

--- A column's rows, paged when they run past `avail`. Each row is
--- { widget, target? }; returns the group and its height.
function View:column(x0, y0, w, rows, row_h, avail, key, build_row)
    local slice, page, pages = Kitchen.pageOf(rows, avail, row_h, self[key])
    self[key] = page
    local g = VerticalGroup:new { align = "left" }
    local y = y0
    for _i, r in ipairs(slice) do
        table.insert(g, build_row(r, w, row_h))
        if r.id ~= nil then
            self:claim(x0, y, x0 + w, y + row_h, { kind = "task", id = r.id, label = r.text })
        end
        y = y + row_h
    end
    if pages > 1 then
        local label = string.format(_("WIĘCEJ · %d/%d ›"), page, pages)
        table.insert(g, VerticalGroup:new { align = "left",
            cell(w, row_h - px(1), ktext(label, 14, true, w - 2 * px(14)), px(14)), hline(w) })
        self:claim(x0, y, x0 + w, y + row_h, { kind = "page", key = key, next = page % pages + 1 })
        y = y + row_h
    end
    return g, y - y0
end

local function nowRow(r, w, h)
    local text_w = w - 2 * px(14) - px(30) - px(12)
    return VerticalGroup:new { align = "left",
        cell(w, h - px(1), HorizontalGroup:new { align = "center",
            checkbox(30), HorizontalSpan:new { width = px(12) },
            VerticalGroup:new { align = "left",
                ktext(r.text, 18, true, text_w),
                ktext(Kitchen.taskMeta(r), 12, false, text_w),
            },
        }, px(14)),
        hline(w),
    }
end

local function laterRow(r, w, h)
    local text_w = w - 2 * px(14) - px(44) - px(24) - 2 * px(10)
    return VerticalGroup:new { align = "left",
        cell(w, h - px(1), HorizontalGroup:new { align = "center",
            cell(px(44), h - px(1), ktext(r.time or "", 14, true, px(44)), 0),
            HorizontalSpan:new { width = px(10) },
            checkbox(24), HorizontalSpan:new { width = px(10) },
            ktext(r.text, 14, false, text_w),
        }, px(14)),
        hline(w),
    }
end

--- The footer of MOŻESZ TERAZ: ZROBIONE DZIŚ · 3 ›, or for two minutes
--- after a tap "✓ Wynieść śmieci · COFNIJ" in the same place (Q61).
function View:footer(x0, y0, w, h)
    local t = (self.data or {}).tasks or {}
    local last = self.plugin.last_act
    local fresh = last and (os.time() - last.at) < UNDO_S
    local left, right, target
    if fresh and not last.undone then
        left, right, target = "✓ " .. tostring(last.label), _("COFNIJ"), { kind = "undo" }
    elseif fresh then
        left, right, target = _("Cofnięte: ") .. tostring(last.label), "", { kind = "none" }
    else
        left, right, target = _("ZROBIONE DZIŚ · ") .. tostring(tonumber(t.done) or 0), "›", { kind = "done_list" }
    end
    -- COFNIJ is a black button (2.18.2), the other rights stay plain text
    local right_w_, right_widget
    if target.kind == "undo" then
        local bh = math.min(px(44), h - px(1) - px(4))
        local bw = Kitchen.btnW(right, 14, px(70))
        right_w_, right_widget = bw + px(10), HorizontalGroup:new { button(bw, bh, right, 14, true), HorizontalSpan:new { width = px(10) } }
    else
        right_w_ = ktext(right, 14, true):getSize().w
        right_widget = ktext(right, 14, true)
    end
    local right_w = right_w_
    local row = HorizontalGroup:new { align = "center",
        cell(w - right_w - px(14), h - px(1), ktext(left, 14, true, w - right_w - 3 * px(14)), px(14)),
        right_widget,
    }
    self:claim(x0, y0, x0 + w, y0 + h, target)
    return VerticalGroup:new { align = "left", hline(w), row }
end

--- DZIŚ JEMY: "OBIAD · 35 min", the title, what is missing, GOTUJ ›.
function View:mealBlock(x0, y0, w, h)
    local d = self.data or {}
    local m = d.meal
    if type(m) ~= "table" then
        return cell(w, h, ktext(_("Dziś nic z przepisem."), 14, false, w - 2 * px(14)), px(14))
    end
    local missing = {}
    for _i, ing in ipairs((d.cook or {}).ingredients or {}) do
        if not ing.have then missing[#missing + 1] = lowerKey(tostring(ing.name)) end
    end
    local third = #missing > 0 and (_("brak: ") .. table.concat(missing, ", ")) or ((d.cook or {}).meta or "")
    local first = ReadingOS.plUpper(m.label) -- "Drugie śniadanie" → "DRUGIE ŚNIADANIE"
    if (tonumber(m.minutes) or 0) > 0 then first = first .. " · " .. tostring(m.minutes) .. " min" end
    local btn_label = _("GOTUJ ›")
    local btn_w = ktext(btn_label, 14, true):getSize().w + 2 * px(16)
    local text_w = w - 2 * px(14) - btn_w - px(10)
    local btn = FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, radius = px(8), padding = 0, margin = 0,
        width = btn_w, height = px(52), cell(btn_w, px(52), ktext(btn_label, 14, true, nil, true), 0, true),
    }
    self:claim(x0, y0, x0 + w, y0 + h, { kind = "cook" })
    return cell(w, h, HorizontalGroup:new { align = "center",
        cell(text_w + px(10), h, VerticalGroup:new { align = "left",
            ktext(first, 12, true, text_w),
            ktext(m.title, 18, true, text_w),
            ktext(third, 12, false, text_w),
        }, 0),
        btn,
    }, px(14))
end

function View:buildTasks(x0, w, H)
    local d = self.data or {}
    local t = d.tasks or {}
    local header, hh = self:buildHeader(x0, w)
    local chips, chh = self:buildChips(x0, hh, w)
    local top = hh + chh
    local ch = H - top - px(3)            -- the two columns, under their top rule
    local y0 = top + px(3)
    local lw = math.floor((w - px(3)) / 2)
    local rw = w - px(3) - lw
    local bh = zpx(24)

    -- left: MOŻESZ TERAZ
    local left = VerticalGroup:new { align = "left" }
    local now_rows = chipFilter(t.now, self.chip)
    table.insert(left, band(lw, _("MOŻESZ TERAZ · ") .. #now_rows))
    local foot_h = zpx(46)
    local used = bh
    if t.ok == false then
        table.insert(left, cell(lw, zpx(62), ktext(_("Tasksss nie odpowiada."), 14, false, lw - 2 * px(14)), px(14)))
        used = used + zpx(62)
    elseif #now_rows == 0 then
        table.insert(left, cell(lw, zpx(62), ktext(_("Nic na teraz."), 14, false, lw - 2 * px(14)), px(14)))
        used = used + zpx(62)
    else
        local g, gh = self:column(x0, y0 + bh, lw, now_rows, zpx(62), ch - bh - foot_h, "now_page", nowRow)
        table.insert(left, g)
        used = used + gh
    end
    table.insert(left, VerticalSpan:new { width = ch - used - foot_h })
    table.insert(left, self:footer(x0, y0 + ch - foot_h, lw, foot_h))

    -- right: PÓŹNIEJ DZIŚ, JUTRO, DZIŚ JEMY
    local rx = x0 + lw + px(3)
    local right = VerticalGroup:new { align = "left" }
    local later_rows = chipFilter(t.later, self.chip)
    local tomorrow = chipFilter(t.tomorrow, self.chip)
    local jut_h, meal_h = zpx(46), zpx(84)
    table.insert(right, band(rw, _("PÓŹNIEJ DZIŚ · ") .. #later_rows))
    local used_r = bh
    local avail = ch - bh - jut_h - bh - meal_h
    if #later_rows > 0 then
        local g, gh = self:column(rx, y0 + bh, rw, later_rows, zpx(48), avail, "later_page", laterRow)
        table.insert(right, g)
        used_r = used_r + gh
    end
    local n = #tomorrow
    local jut = string.format("%s · %d %s", _("JUTRO"), n, plural(n, _("zadanie"), _("zadania"), _("zadań")))
    table.insert(right, VerticalGroup:new { align = "left",
        HorizontalGroup:new { align = "center",
            cell(rw - px(30), jut_h - px(1), ktext(jut, 14, true, rw - px(60)), px(14)),
            ktext("›", 14, true) },
        hline(rw) })
    self:claim(rx, y0 + used_r, rx + rw, y0 + used_r + jut_h, { kind = "tomorrow" })
    used_r = used_r + jut_h
    table.insert(right, VerticalSpan:new { width = ch - used_r - bh - meal_h })
    table.insert(right, band(rw, _("DZIŚ JEMY")))
    table.insert(right, self:mealBlock(rx, y0 + ch - meal_h, rw, meal_h))

    return VerticalGroup:new { align = "left",
        header, chips, hline(w, 3),
        HorizontalGroup:new { align = "top",
            FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = lw, height = ch, left },
            vline(ch),
            FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = rw, height = ch, right },
        },
    }
end

-- ---- taps

function View:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end
    return self:tap(t)
end

local function listOf(rows, empty)
    local items = {}
    for _i, r in ipairs(rows or {}) do
        local text = tostring(r.text or "")
        if r.time and r.time ~= "" then text = r.time .. "  " .. text end
        items[#items + 1] = { text = text, inert = true }
    end
    if #items == 0 then items = { { text = empty, inert = true } } end
    return items
end

function View:tap(t)
    local d = self.data or {}
    if self:cookTap(t) then return true end
    if self:pantryTap(t) then return true end
    if self:planTap(t) then return true end
    if self:recipesTap(t) then return true end
    if self:settingsTap(t) then return true end
    if t.kind == "zoom" then
        local n = math.max(Kitchen.ZOOM_MIN, math.min(Kitchen.ZOOM_MAX, Kitchen.fontStep() + t.delta))
        if n ~= Kitchen.fontStep() then
            set("readingos_kitchen_font", n)
            track("kuchnia", "font", tostring(n))
            self:redraw()
        end
    elseif t.kind == "light" then
        -- the light is the feedback; only the level cell between ☼− and ☼+ changes.
        -- In quiet it is Leo's choice from here: nothing to give back (Q80).
        Kitchen.quiet_light = nil
        local level = self.plugin:stepLight(t.delta)
        track("kuchnia", "light", tostring(level))
        -- Q94/Q100: only ☼− · sun · ☼+ repaint, the way the dashboard's light box does
        if level and self.light_cells then self:paintLight(level) end
    elseif t.kind == "close" then
        track("zadania", "close")
        return self:onClose() -- same close hook (home_stale → refreshInto / rebuildForUndo)
    elseif t.kind == "home" then
        track("kuchnia", "home")
        return self:onClose() -- the dashboard is still under it; the screen turns back upright
    elseif t.kind == "rail" then
        if t.key == "read" then return self:toBook() end
        local was_recipe = self.recipe_mode
        if was_recipe then self:leaveRecipe() end
        if t.key ~= self.screen or self.pantry_used or was_recipe then
            track("kuchnia", "screen", t.key)
            self.screen, self.pantry_used = t.key, nil -- the rail leaves Co zeszło without saving
            self:redraw()
        end
    elseif t.kind == "chip" then
        if t.chip ~= self.chip then
            self.chip, self.now_page, self.later_page = t.chip, 1, 1
            self:redraw()
        end
    elseif t.kind == "page" then
        self[t.key] = t.next
        self:redraw()
    elseif t.kind == "task" then
        self:taskDone(t)
    elseif t.kind == "undo" then
        self:undo()
    elseif t.kind == "done_list" then
        self.plugin:showList(_("ZROBIONE DZIŚ"), listOf((d.tasks or {}).done_rows, _("Jeszcze nic.")))
    elseif t.kind == "tomorrow" then
        self.plugin:showList(_("JUTRO"), listOf(chipFilter((d.tasks or {}).tomorrow, self.chip), _("Jutro nic.")))
    elseif t.kind == "cook" then
        self.tasks_only, self.screen = false, "cook" -- the meal block in ZADANIA leads into KUCHNIA
        self:redraw()
    elseif t.kind == "refresh" then
        track("kuchnia", "refresh")
        self:refresh()
    end
    return true
end

local function actError(err)
    if err == "HTTP 409" then return _("Zadanie ma otwarte kroki. Dokończ je w tasksss.") end
    if err == "HTTP 404" then return _("Zadania już nie ma.") end
    return _("Nie zapisano — brak połączenia.")
end
Kitchen.actError = actError

function View:taskDone(t)
    -- A queued double tap must not finish the row that slid into this place.
    local now = os.time()
    if self.busy or now - (self.acted_at or 0) <= 1 then return end
    self.busy = true
    track("kuchnia", "done", tostring(t.id))
    local res, err = self.plugin:act("task", t.id, { op = "done", label = t.label })
    if res or err == "HTTP 404" then
        self.data = Kitchen.without(self.data or {}, t.id)
        self.home_stale = true -- home holds the old list (and no COFNIJ): refetch it on the way out
    end
    if res then
        self.plugin:noteAct(t.label)
        UIManager:unschedule(self.undo_cb)
        UIManager:scheduleIn(UNDO_S + 1, self.undo_cb)
    else
        UIManager:show(InfoMessage:new { text = actError(err) })
    end
    self:redraw()
    if res or err == "HTTP 404" then UIManager:nextTick(self.refresh_cb) end
    self.acted_at = os.time()
    self.busy = false
end

function View:undo()
    if self.busy or not self.plugin.last_act then return end
    self.busy = true
    track("kuchnia", "undo")
    local res = self.plugin:act("undo")
    if res and res.ok then
        self.plugin.last_act.undone = true
        self.home_stale = true
        self.busy = false
        return self:refresh()
    end
    UIManager:show(InfoMessage:new { text = _("Nie da się cofnąć. Za stare, już cofnięte gdzie indziej, albo brak połączenia.") })
    self.busy = false
end

--- Czytaj (Q62): back to the book — the kitchen and the dashboard under it close.
function View:toBook()
    local dash = self.dashboard
    self.to_book = true -- home closes right after: nothing to rebuild
    self:onClose()
    if dash and dash.onClose then dash:onClose() end
    return true
end

function View:onClose()
    if self.closed then return true end -- the sleep screen may have closed it already
    self.closed = true
    track("kuchnia", "back", nil, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

--- A power-button sleep closes it: the rotation is back before the sleep page draws.
function View:onSuspend()
    self.sleeping = true
    return self:onClose()
end

function View:onCloseWidget()
    self.closed = true
    if Kitchen.open == self then Kitchen.open = nil end
    UIManager:unschedule(self.refresh_cb)
    UIManager:unschedule(self.event_cb)
    UIManager:unschedule(self.undo_cb)
    self.next_event = nil
    Kitchen.lightBack(self.plugin, self.sleeping) -- Q86; asleep: the plugin's resume restores it
    Kitchen.hold("charger", false) -- a running timer keeps its own hold
    self.awake = false
    if self.saved_rotation then
        local mode = self.saved_rotation
        self.saved_rotation = nil
        pcall(function() Screen:setRotationMode(mode) end)
    end
    -- P8 (2026-11-16): home under KUCHNIA was built before anything here, so a
    -- repaint alone shows the old list, no COFNIJ, the old A± size. Upright first.
    local dash = self.dashboard
    if dash and not self.sleeping and not self.to_book and not dash.closed then
        local fresh = self.home_stale and self.plugin.refreshInto and self.plugin:refreshInto(dash)
        -- no radio: at least the COFNIJ row and the size, from the data home holds
        if not fresh and (self.home_stale or Kitchen.fontStep() ~= self.opened_step) and dash.rebuildForUndo then
            dash:rebuildForUndo()
        end
    end
    UIManager:setDirty(nil, "full")
end

-- ---- E2 Gotuj: ingredients on the left (tap = in the pot), one step on the right

ICON_SVG.k_sun = phosphor("M88,128a40,40,0,1,0,80,0a40,40,0,1,0,-80,0ZM118,16h20v36h-20ZM118,204h20v36h-20ZM16,118h36v20h-36ZM204,118h36v20h-36ZM42,56L56,42L81,67L67,81ZM214,56L200,42L175,67L189,81ZM42,200L56,214L81,189L67,175ZM214,200L200,214L175,189L189,175Z")
-- Q100: Phosphor SunDim (bold, MIT) for a low light, the sun crossed out for
-- none (white gap round the slash), and a grey sun for ☼− / ☼+ at the end (Q101).
ICON_SVG.k_sun_dim = phosphor("M116,36V32a12,12,0,0,1,24,0v4a12,12,0,0,1-24,0Zm80,92a68,68,0,1,1-68-68A68.07,68.07,0,0,1,196,128Zm-24,0a44,44,0,1,0-44,44A44.05,44.05,0,0,0,172,128ZM51.51,68.49a12,12,0,1,0,17-17l-4-4a12,12,0,0,0-17,17Zm0,119-4,4a12,12,0,0,0,17,17l4-4a12,12,0,1,0-17-17ZM196,72a12,12,0,0,0,8.49-3.51l4-4a12,12,0,0,0-17-17l-4,4A12,12,0,0,0,196,72Zm8.49,115.51a12,12,0,0,0-17,17l4,4a12,12,0,0,0,17-17ZM48,128a12,12,0,0,0-12-12H32a12,12,0,0,0,0,24h4A12,12,0,0,0,48,128Zm80,80a12,12,0,0,0-12,12v4a12,12,0,0,0,24,0v-4A12,12,0,0,0,128,208Zm96-92h-4a12,12,0,0,0,0,24h4a12,12,0,0,0,0-24Z")
ICON_SVG.k_sun_off = ICON_SVG.k_sun:gsub("</svg>$", [[<path d="M36,36L220,220" stroke="#FFFFFF" stroke-width="52" stroke-linecap="round"/><path d="M36,36L220,220" stroke="#000000" stroke-width="22" stroke-linecap="round"/></svg>]])
ICON_SVG.k_sun_g = ICON_SVG.k_sun:gsub("#000000", "#999999")
ICON_SVG.k_refresh = phosphor("M228,48V96a12,12,0,0,1-12,12H168a12,12,0,0,1,0-24h19l-7.8-7.8a75.55,75.55,0,0,0-53.32-22.26h-.43A75.49,75.49,0,0,0,72.39,75.57,12,12,0,1,1,55.61,58.41a99.38,99.38,0,0,1,69.87-28.47H126A99.42,99.42,0,0,1,196.2,59.23L204,67V48a12,12,0,0,1,24,0ZM183.61,180.43a75.49,75.49,0,0,1-53.09,21.63h-.43A75.55,75.55,0,0,1,76.77,179.8L69,172H88a12,12,0,0,0,0-24H40a12,12,0,0,0-12,12v48a12,12,0,0,0,24,0V189l7.8,7.8A99.42,99.42,0,0,0,130,226.06h.56a99.38,99.38,0,0,0,69.87-28.47,12,12,0,0,0-16.78-17.16Z")
ICON_SVG.k_gear = phosphor("M128,76a52,52,0,1,0,52,52A52.06,52.06,0,0,0,128,76Zm0,80a28,28,0,1,1,28-28A28,28,0,0,1,128,156Zm113.86-49.57A12,12,0,0,0,236,98.34L208.21,82.49l-.11-31.31a12,12,0,0,0-4.25-9.12,116,116,0,0,0-38-21.41,12,12,0,0,0-9.68.89L128,37.27,99.83,21.53a12,12,0,0,0-9.7-.9,116.06,116.06,0,0,0-38,21.47,12,12,0,0,0-4.24,9.1l-.14,31.34L20,98.35a12,12,0,0,0-5.85,8.11,110.7,110.7,0,0,0,0,43.11A12,12,0,0,0,20,157.66l27.82,15.85.11,31.31a12,12,0,0,0,4.25,9.12,116,116,0,0,0,38,21.41,12,12,0,0,0,9.68-.89L128,218.73l28.14,15.74a12,12,0,0,0,9.7.9,116.06,116.06,0,0,0,38-21.47,12,12,0,0,0,4.24-9.1l.14-31.34,27.81-15.81a12,12,0,0,0,5.85-8.11A110.7,110.7,0,0,0,241.86,106.43Zm-22.63,33.18-26.88,15.28a11.94,11.94,0,0,0-4.55,4.59c-.54,1-1.11,1.93-1.7,2.88a12,12,0,0,0-1.83,6.31L184.13,199a91.83,91.83,0,0,1-21.07,11.87l-27.15-15.19a12,12,0,0,0-5.86-1.53h-.29c-1.14,0-2.3,0-3.44,0a12.08,12.08,0,0,0-6.14,1.51L93,210.82A92.27,92.27,0,0,1,71.88,199l-.11-30.24a12,12,0,0,0-1.83-6.32c-.58-.94-1.16-1.91-1.7-2.88A11.92,11.92,0,0,0,63.7,155L36.8,139.63a86.53,86.53,0,0,1,0-23.24l26.88-15.28a12,12,0,0,0,4.55-4.58c.54-1,1.11-1.94,1.7-2.89a12,12,0,0,0,1.83-6.31L71.87,57A91.83,91.83,0,0,1,92.94,45.17l27.15,15.19a11.92,11.92,0,0,0,6.15,1.52c1.14,0,2.3,0,3.44,0a12.08,12.08,0,0,0,6.14-1.51L163,45.18A92.27,92.27,0,0,1,184.12,57l.11,30.24a12,12,0,0,0,1.83,6.32c.58.94,1.16,1.91,1.7,2.88A11.92,11.92,0,0,0,192.3,101l26.9,15.33A86.53,86.53,0,0,1,219.23,139.61Z") -- Phosphor GearSix bold, MIT (2.18.2)
ICON_SVG.k_check_w = phosphor("M232.49,80.49l-128,128a12,12,0,0,1-17,0l-56-56a12,12,0,1,1,17-17L96,183,215.51,63.51a12,12,0,0,1,17,17Z"):gsub("#000000", "#FFFFFF")

--- One stay-awake hold for the whole kitchen. The charger and a running
--- timer both ask for it; whoever lets go last gives the sleep rules back —
--- two separate saves of pause_auto_suspend would restore each other's value.
Kitchen.holds = {}
function Kitchen.held()
    for _reason in pairs(Kitchen.holds) do return true end
    return false
end
function Kitchen.hold(reason, on)
    local had = Kitchen.held()
    Kitchen.holds[reason] = on and true or nil
    local has = Kitchen.held()
    if has == had then return end
    local ok, PluginShare = pcall(require, "pluginshare")
    if has then
        if ok and type(PluginShare) == "table" then
            Kitchen.prev_auto_suspend = PluginShare.pause_auto_suspend
            PluginShare.pause_auto_suspend = true
        end
        UIManager:preventStandby()
    else
        if ok and type(PluginShare) == "table" then PluginShare.pause_auto_suspend = Kitchen.prev_auto_suspend end
        UIManager:allowStandby()
    end
end

--- Light in quiet (Q80, Q83–Q86): off when a quiet window starts with the
--- kitchen open, Leo's level kept here on the module (like Kitchen.timer) so
--- no close path can lose it. It comes back only while the light is still at
--- 0 — a ☼ tap or KOReader's own light gesture since then is Leo's choice.
function Kitchen.lightOff(plugin)
    local level = plugin and plugin.lightLevel and plugin:lightLevel()
    if not level or level <= 0 then return end -- already dark: keep what was saved
    Kitchen.quiet_light = level
    pcall(function() Device:getPowerDevice():setIntensity(0) end)
end

--- `sleeping`: the sleep screen is next — never light the panel under it;
--- the plugin's own onResume puts the level back on a human wake (an RTC
--- wake skips that). Its onSuspend may have run first and saved our 0.
function Kitchen.lightBack(plugin, sleeping)
    local level = Kitchen.quiet_light
    if not level then return end
    Kitchen.quiet_light = nil
    if not plugin or (plugin.lightLevel and plugin:lightLevel()) ~= 0 then return end
    if sleeping then
        if not plugin.saved_frontlight or plugin.saved_frontlight == 0 then plugin.saved_frontlight = level end
        return
    end
    pcall(function() Device:getPowerDevice():setIntensity(level) end)
end

--- 600 → "10 MIN", 45 → "45 S", 90 → "1 MIN 30 S", 5400 → "1 H 30 MIN".
function Kitchen.durLabel(s)
    s = math.max(0, math.floor(tonumber(s) or 0))
    if s < 60 then return s .. " S" end
    local h, m, sec = math.floor(s / 3600), math.floor(s % 3600 / 60), s % 60
    local out = {}
    if h > 0 then out[#out + 1] = h .. " H" end
    if m > 0 then out[#out + 1] = m .. " MIN" end
    if sec > 0 and h == 0 then out[#out + 1] = sec .. " S" end
    return table.concat(out, " ")
end

--- "sprawdź, maks. 50 min" for a 40–50 range (Q58), "" for a single length.
function Kitchen.timerCheck(tm)
    if (tm.hi_s or 0) <= tm.lo_s then return "" end
    return _("sprawdź, maks. ") .. Kitchen.durLabel(tm.hi_s):lower()
end

--- Q60: the whole screen goes black and back `times` times, then `after`.
--- An e-ink panel has no sound; this is what catches the eye from the stove.
function Kitchen.flash(times, after)
    local black = FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, padding = 0, margin = 0,
        width = Screen:getWidth(), height = Screen:getHeight(), HorizontalSpan:new { width = 0 },
    }
    local function round(n)
        UIManager:show(black, "full")
        UIManager:scheduleIn(0.4, function()
            UIManager:close(black, "full")
            if n > 1 then
                UIManager:scheduleIn(0.4, function() round(n - 1) end)
            else
                after()
            end
        end)
    end
    round(times)
end

--- One timer at a time. It lives on the module, not the view: Czytaj or the
--- power button close the kitchen, and a pot on the stove must not lose its
--- timer to that. While it runs the Kindle does not auto-sleep (Q60).
--- Fire and forget (Tasksss 1328): Hooome mirrors the timer to the phone and the
--- HomePod. Deferred to the next tick and pcall'd — a dead radio or a refused
--- write costs the kitchen nothing, and no dialog ever says so.
function Kitchen.timerSend(plugin, extra)
    if not plugin or not plugin.act then return end
    UIManager:nextTick(function()
        local ok, err = pcall(function() return plugin:act("timer", nil, extra) end)
        if not ok then logger.warn("ReadingOS: timer call failed:", err) end
    end)
end

--- `user` = ZATRZYMAJ or a new START replacing it: only then does Hooome hear
--- of it, and only for a timer that has not run out. GOTOWE, OK and the
--- natural end send nothing — the server ignores a stop after ends_at anyway.
function Kitchen.timerStop(user)
    local tm = Kitchen.timer
    if not tm then return end
    Kitchen.timer = nil
    UIManager:unschedule(tm.cb)
    Kitchen.hold("timer", false)
    if user and not tm.done and tm.timer_id then
        Kitchen.timerSend(tm.plugin, { op = "stop", timer_id = tm.timer_id })
    end
end

--- `plugin` and `meta` ({ label, recipe_id }) are what the server call needs;
--- without a plugin the timer still runs on the Kindle alone.
function Kitchen.timerStart(lo_s, hi_s, step, plugin, meta)
    Kitchen.timerStop(true)
    lo_s = math.floor(tonumber(lo_s) or 0)
    if lo_s <= 0 then return end
    local tm = { lo_s = lo_s, hi_s = math.max(lo_s, math.floor(tonumber(hi_s) or lo_s)), step = step,
        ends_at = os.time() + lo_s, key = (Kitchen.cook_state or {}).key, plugin = plugin }
    tm.cb = function() Kitchen.timerFire(tm) end
    Kitchen.timer = tm
    Kitchen.hold("timer", true)
    UIManager:scheduleIn(lo_s, tm.cb)
    if plugin then
        tm.timer_id = os.time() .. "-" .. math.random(1000, 9999)
        meta = meta or {}
        Kitchen.timerSend(plugin, { op = "start", timer_id = tm.timer_id, seconds = lo_s,
            label = meta.label, recipe_id = meta.recipe_id })
    end
    return tm
end

function Kitchen.timerFire(tm)
    if Kitchen.timer ~= tm or tm.done then return end
    tm.done = true
    Kitchen.hold("timer", false) -- from here the usual sleep rules are back
    Kitchen.flash(2, function()
        local v = Kitchen.open
        if v and not v.closed then
            -- GOTOWE over the step it was started on
            local st = Kitchen.cook_state
            if st and st.key == tm.key and tm.step then st.step = tm.step end
            v.screen = "cook"
            return v:redraw()
        end
        if Kitchen.timer == tm then Kitchen.timer = nil end
        local text = _("Minutnik: gotowe · ") .. Kitchen.durLabel(tm.lo_s):lower()
        local check = Kitchen.timerCheck(tm)
        if check ~= "" then text = text .. "\n" .. check end
        UIManager:show(InfoMessage:new { text = text })
    end)
end

--- What survives a rail tap and a refresh and dies with the recipe or the
--- day: the step on screen, the ingredient page, what is already in the pot.
function Kitchen.cookState(cook)
    local key = tostring(cook.id) .. "|" .. os.date("%Y-%m-%d")
    local st = Kitchen.cook_state
    if not st or st.key ~= key then
        st = { key = key, step = 1, ing_page = 1, pot = {} }
        Kitchen.cook_state = st
    end
    return st
end

--- A line through a widget: "already in the pot".
function Kitchen.strike(widget, lines)
    local s = widget:getSize()
    lines = math.max(1, lines or 1)
    local g = OverlapGroup:new { dimen = Geom:new { w = s.w, h = s.h }, widget }
    for k = 1, lines do -- one rule through the middle of each wrapped line
        local line = hline(s.w, 2)
        line.overlap_offset = { 0, math.floor((k - 0.5) * s.h / lines) }
        g[#g + 1] = line
    end
    return g
end

--- `s` in at most `max_h`: one line at sizes[1] when it fits, else wrapped at
--- each size in turn (2.21, Q71: wrap before "…"). Only when even the last size
--- runs over is the text cut, and then `cut` = true so a tap can show it whole.
--- @return widget, cut, lines
function Kitchen.fitText(s, sizes, bold, w, max_h)
    local TextBoxWidget = require("ui/widget/textboxwidget")
    s = tostring(s or "")
    local one = ktext(s, sizes[1], bold)
    if one:getSize().w <= w and one:getSize().h <= max_h then return one, false, 1 end
    local box
    for _i, n in ipairs(sizes) do
        if box and box.free then pcall(function() box:free() end) end
        box = TextBoxWidget:new { text = s, face = kface(n), bold = bold or nil, width = w, alignment = "left" }
        local h = box:getSize().h
        if h <= max_h then
            return box, false, math.max(1, math.floor(h / ktext("x", n, bold):getSize().h + 0.5))
        end
    end
    if box and box.free then pcall(function() box:free() end) end
    local n = sizes[#sizes]
    local lines = math.max(1, math.floor(max_h / ktext("x", n, bold):getSize().h))
    return TextBoxWidget:new { text = s, face = kface(n), bold = bold or nil, width = w, alignment = "left",
        height = max_h, height_overflow_show_ellipsis = true }, true, lines
end

--- "Żurek" and "zurek" are the same word to a search typed on the Kindle.
local FOLD = { ["ą"] = "a", ["ć"] = "c", ["ę"] = "e", ["ł"] = "l", ["ń"] = "n", ["ó"] = "o", ["ś"] = "s", ["ź"] = "z",
    ["ż"] = "z", ["Ą"] = "a", ["Ć"] = "c", ["Ę"] = "e", ["Ł"] = "l", ["Ń"] = "n", ["Ó"] = "o", ["Ś"] = "s", ["Ź"] = "z",
    ["Ż"] = "z" }
function Kitchen.fold(s)
    return (lowerKey(tostring(s or "")):gsub("[\195\196\197][\128-\191]", FOLD))
end

--- "TERAZ · Zmywarka — rozładować   +3 ›": the first thing waiting, one tap
--- from Zadania. Nothing waiting → no strip, the screen gets the room.
function View:nowStrip(x0, y0, w)
    local now = ((self.data or {}).tasks or {}).now
    if type(now) ~= "table" or #now == 0 then return VerticalSpan:new { width = 0 }, 0 end
    local h = zpx(40)
    local right = (#now > 1 and ("+" .. (#now - 1) .. " ") or "") .. "›"
    local right_w = ktext(right, 14, true):getSize().w
    self:claim(x0, y0, x0 + w, y0 + h, { kind = "strip" })
    return FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, padding = 0, margin = 0, width = w, height = h,
        HorizontalGroup:new { align = "center",
            cell(w - right_w - px(14), h, ktext(_("TERAZ · ") .. tostring(now[1].text or ""), 14, true,
                w - right_w - 3 * px(14), true), px(14)),
            ktext(right, 14, true, nil, true),
        },
    }, h
end

--- "Curry z ciecierzycą  2 porcje · 35 min" and refresh. (A−/A+ sit on the
--- rail since Q65, for every screen.)
function View:cookHeader(x0, y0, w, c)
    local h, pad = px(54), px(14)
    local rw = px(46)
    local left_w = w - 2 * pad - rw - px(10)
    local notes = type(c.notes) == "table" and #c.notes > 0
    local meta = tostring(c.meta or "")
    if notes then meta = meta .. (meta ~= "" and " · " or "") .. _("uwagi ›") end
    local meta_w = ktext(meta, 14, true):getSize().w
    -- a long title wraps to two smaller lines (Q71); cut only past that, and then a tap shows it whole
    local title, cut = Kitchen.fitText(c.title, { 22, 18, 16 }, true, math.max(px(160), left_w - meta_w - px(12)), h - px(4))
    local left = HorizontalGroup:new { align = "center", title, HorizontalSpan:new { width = px(12) },
        ktext(meta, 14, true, math.max(1, left_w - title:getSize().w - px(12))) }
    local refresh = Kitchen.refreshBtn()
    local bx = x0 + pad + left_w + px(5)
    self:claim(x0, y0, bx, y0 + h, notes and { kind = "notes" }
        or (cut and { kind = "full_text", text = tostring(c.title or "") } or { kind = "none" }))
    self:claim(bx, y0, x0 + w, y0 + h, { kind = "refresh" })
    return VerticalGroup:new { align = "left",
        HorizontalGroup:new { align = "center", cell(pad + left_w + px(10), h, left, pad), refresh },
        hline(w, 3),
    }, h + px(3)
end

--- One ingredient: ○ brak (not tappable) / ☐ still to go / ■ in the pot.
function View:ingRow(ing, w, h, in_pot)
    local pad, mark_w, gap = px(14), px(24), px(10)
    local mark
    if not ing.have then
        local inner = mark_w - 2 * px(3) -- sized content, see checkbox() (1252)
        mark = FrameContainer:new { bordersize = px(3), radius = px(12), padding = 0, margin = 0,
            width = mark_w, height = mark_w,
            CenterContainer:new { dimen = Geom:new { w = inner, h = inner }, HorizontalSpan:new { width = 0 } } }
    elseif in_pot then
        mark = FrameContainer:new { background = Blitbuffer.COLOR_BLACK, bordersize = 0, radius = px(5),
            padding = 0, margin = 0, width = mark_w, height = mark_w,
            cell(mark_w, mark_w, icon("k_check_w", px(14)), 0, true) }
    else
        mark = checkbox(24)
    end
    local bold = not in_pot
    local room = w - 2 * pad - mark_w - 2 * gap
    local amount_txt = Kitchen.str(ing.amount)
    local amount
    if ing.have then
        amount = ktext(amount_txt, 14, bold, math.floor(room * 0.45))
    elseif amount_txt ~= "" then -- Q71: how much is missing, "brak" small under it
        amount = VerticalGroup:new { align = "right", ktext(amount_txt, 14, true, math.floor(room * 0.45)),
            ktext(_("brak"), 12, false, math.floor(room * 0.45)) }
    else
        amount = ktext(_("brak"), 14, true, math.floor(room * 0.45))
    end
    local name_w = room - amount:getSize().w
    -- the name wraps to two smaller lines before anything is cut (Q71); a row
    -- with a note ("zamiast: szalotka") gives the note its line first
    local note = ing.note and ktext(ing.note, 12, false, name_w) or nil
    local name_h = h - px(1) - (note and note:getSize().h or 0)
    local name, cut, lines = Kitchen.fitText(lowerKey(tostring(ing.name or "")),
        note and { 14 } or { 18, 16, 14 }, bold, name_w, name_h)
    if note and ktext(ing.note, 12, false):getSize().w > name_w then cut = true end -- the note's end is cut: tap shows it
    if in_pot then name = Kitchen.strike(name, lines) end
    local text = name
    if note then
        text = VerticalGroup:new { align = "left", name, note }
    end
    return VerticalGroup:new { align = "left",
        cell(w, h - px(1), HorizontalGroup:new { align = "center",
            mark, HorizontalSpan:new { width = gap },
            cell(name_w, h - px(1), text, 0), HorizontalSpan:new { width = gap },
            amount,
        }, pad),
        hline(w),
    }, cut
end

--- Everything an ingredient row knows, for the tap that shows it whole.
function Kitchen.ingFull(ing)
    local lines = { Kitchen.str(ing.name) }
    local amount = Kitchen.str(ing.amount)
    if amount ~= "" then lines[#lines + 1] = amount end
    if ing.note then lines[#lines + 1] = Kitchen.str(ing.note) end
    if not ing.have then lines[#lines + 1] = _("brak w spiżarni") end
    return table.concat(lines, "\n")
end

--- SKŁADNIKI 1–6 Z 10 · BRAK 1, six to a page, ‹ 1 z 2 › under them.
function View:cookIngredients(x0, y0, w, h, c, st)
    local ings = type(c.ingredients) == "table" and c.ingredients or {}
    local n, missing = #ings, 0
    for _i, ing in ipairs(ings) do if not ing.have then missing = missing + 1 end end
    local bh, row_h, pager_h = zpx(24), zpx(48), px(69)
    -- six to a page as drawn (more when A− makes them smaller); a list that
    -- fits whole gets no pager at all
    local fit = math.max(1, math.min(math.floor(6 / Kitchen.zoom() + 0.5), math.floor((h - bh - pager_h) / row_h)))
    if n * row_h <= h - bh then fit = math.max(1, n) end
    local pages = math.max(1, math.ceil(n / fit))
    st.ing_page = math.min(math.max(1, st.ing_page or 1), pages)
    local first = (st.ing_page - 1) * fit + 1
    local last = math.min(n, first + fit - 1)
    local label = pages > 1 and string.format(_("SKŁADNIKI %d–%d Z %d"), first, last, n) or (_("SKŁADNIKI · ") .. n)
    if missing > 0 then label = label .. _(" · BRAK ") .. missing end
    local g = VerticalGroup:new { align = "left", band(w, label) }
    local y, used = y0 + bh, bh
    for i = first, last do
        local ing = ings[i]
        local row, cut = self:ingRow(ing, w, row_h, st.pot[ing.name])
        table.insert(g, row)
        -- Q77: a row you have stays one tap into the pot (+ the full text when it was cut);
        -- a missing row shows its full text
        if ing.have then
            self:claim(x0, y, x0 + w, y + row_h, { kind = "pot", name = ing.name, full = cut and Kitchen.ingFull(ing) or nil })
        else
            self:claim(x0, y, x0 + w, y + row_h, { kind = "full_text", text = Kitchen.ingFull(ing) })
        end
        y, used = y + row_h, used + row_h
    end
    if n == 0 then
        table.insert(g, cell(w, row_h, ktext(_("Bez listy składników."), 14, false, w - 2 * px(14)), px(14)))
        used = used + row_h
    end
    if pages > 1 then
        table.insert(g, VerticalSpan:new { width = h - used - pager_h })
        local bw, mid = px(64), w - 2 * px(14) - 2 * px(64)
        table.insert(g, hline(w))
        table.insert(g, cell(w, pager_h - px(1), HorizontalGroup:new { align = "center",
            button(bw, px(50), "‹", 22, false),
            cell(mid, px(50), ktext(string.format(_("%d z %d"), st.ing_page, pages), 14, true, mid), 0, true),
            button(bw, px(50), "›", 22, true),
        }, px(14)))
        local py, half = y0 + h - pager_h, x0 + math.floor(w / 2)
        self:claim(x0, py, half, y0 + h, { kind = "ing_page", to = (st.ing_page - 2) % pages + 1 })
        self:claim(half, py, x0 + w, y0 + h, { kind = "ing_page", to = st.ing_page % pages + 1 })
    else
        table.insert(g, VerticalSpan:new { width = h - used })
    end
    return FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = w, height = h, g }
end

--- The minute-timer line under a step: START per length in the text, then
--- "MINUTNIK · 10 MIN / gotowe o 15:22" with ZATRZYMAJ — an end time, nothing
--- ticking — then GOTOWE until it is tapped away.
--- @return widget|nil, height, { { x1, x2, target }, … } with x inside the row
function View:timerRow(w, step, st)
    local tm = Kitchen.timer
    local h = zpx(46)
    if tm and tm.done then
        local hd, ok_w = zpx(60), px(64)
        local text_w = w - ok_w - 3 * px(12)
        local text = VerticalGroup:new { align = "left",
            ktext(_("GOTOWE · ") .. Kitchen.durLabel(tm.lo_s), 18, true, text_w, true) }
        local check = Kitchen.timerCheck(tm)
        if check ~= "" then table.insert(text, ktext(check, 14, true, text_w, true)) end
        return FrameContainer:new {
            background = Blitbuffer.COLOR_BLACK, bordersize = 0, radius = px(8), padding = 0, margin = 0,
            width = w, height = hd,
            HorizontalGroup:new { align = "center",
                cell(w - ok_w - px(12), hd, text, px(12)),
                button(ok_w, px(44), _("OK"), 14, false),
            },
        }, hd, { { 0, w, { kind = "timer_ok" } } }
    end
    if tm then
        local stop = _("ZATRZYMAJ")
        local bw = ktext(stop, 14, true):getSize().w + 2 * px(14) + 2 * px(3)
        local text_w = w - bw - px(10)
        local line2 = _("gotowe o ") .. os.date("%H:%M", tm.ends_at)
        local check = Kitchen.timerCheck(tm)
        if check ~= "" then line2 = line2 .. " · " .. check end
        local two = VerticalGroup:new { align = "left",
            ktext(_("MINUTNIK · ") .. Kitchen.durLabel(tm.lo_s), 14, true, text_w),
            ktext(line2, 14, false, text_w),
        }
        h = math.max(h, two:getSize().h) -- two lines of text set the row, not the drawn 46
        return HorizontalGroup:new { align = "center",
            cell(text_w + px(10), h, two, 0),
            button(bw, zpx(46), stop, 14, false),
        }, h, { { text_w, w, { kind = "timer_stop" } } }
    end
    -- one START per length (Q58); a range starts at its low end
    local btns, seen, used = {}, {}, 0
    for _i, t in ipairs(type(step.timers) == "table" and step.timers or {}) do
        local lo, hi = tonumber(t.lo_s) or 0, tonumber(t.hi_s) or 0
        local id = lo .. "-" .. hi
        if lo > 0 and not seen[id] then
            seen[id] = true
            local label = _("START ") .. Kitchen.durLabel(lo)
            local bw = ktext(label, 14, true):getSize().w + 2 * px(14) + 2 * px(3)
            local gap = #btns > 0 and px(8) or 0
            if used + gap + bw > w then break end
            btns[#btns + 1] = { label = label, w = bw, gap = gap, lo = lo, hi = hi }
            used = used + gap + bw
        end
    end
    if #btns == 0 then return nil, 0, {} end
    local row = HorizontalGroup:new { align = "center" }
    local claims = {}
    local note_w = w - used - px(10)
    local l1, l2 = _("Minutnik pokaże godzinę końca,"), _("bez tykania na ekranie.")
    if note_w >= ktext(l1, 14, false):getSize().w then
        local two = VerticalGroup:new { align = "left", ktext(l1, 14, false, note_w), ktext(l2, 14, false, note_w) }
        h = math.max(h, two:getSize().h)
        table.insert(row, cell(note_w + px(10), h, two, 0))
    else
        table.insert(row, HorizontalSpan:new { width = w - used })
    end
    local x = w - used
    for _i, b in ipairs(btns) do
        if b.gap > 0 then table.insert(row, HorizontalSpan:new { width = b.gap }) end
        table.insert(row, button(b.w, zpx(46), b.label, 14, false))
        claims[#claims + 1] = { x + math.floor(b.gap / 2), x + b.gap + b.w + px(4),
            { kind = "timer_start", lo_s = b.lo, hi_s = b.hi, step = st.step } }
        x = x + b.gap + b.w
    end
    claims[#claims][2] = w
    return row, h, claims
end

--- KROK 4 Z 5: the step in type read from the stove, what goes in at this
--- step, the timer line, and ‹ KROK 3 | KROK 5 ›. The text shrinks before
--- anything is cut; the ingredient lines go before the text does.
function View:cookStep(x0, y0, w, h, c, st)
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local steps = type(c.steps) == "table" and c.steps or {}
    local n = #steps
    st.step = math.min(math.max(1, st.step or 1), math.max(1, n))
    local i = st.step
    local bh, nav_h, pad = zpx(24), px(69), px(14)
    local iw = w - 2 * pad
    local done = ""
    if i > 1 then
        local nums = {}
        for k = 1, i - 1 do nums[k] = tostring(k) end
        done = _("GOTOWE: ") .. (i - 1 <= 5 and table.concat(nums, " · ") or ("1–" .. (i - 1)))
    end
    local done_w = done ~= "" and ktext(done, 12, true):getSize().w or 0
    local head = FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, padding = 0, margin = 0, width = w, height = bh,
        HorizontalGroup:new { align = "center",
            cell(w - done_w - pad, bh, ktext(n > 0 and string.format(_("KROK %d Z %d"), i, n) or _("KROKI"),
                12, true, w - done_w - 3 * pad, true), pad),
            ktext(done, 12, true, nil, true),
        },
    }
    if n == 0 then
        return FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = w, height = h,
            VerticalGroup:new { align = "left", head,
                cell(w, h - bh, ktext(_("Ten przepis nie ma kroków."), 18, true, iw), 0, true) } }
    end
    local step = steps[i]
    local mh = h - bh - nav_h
    local trow, th, tclaims = self:timerRow(iw, step, st)
    local lines = {}
    for _k, idx in ipairs(type(step.ings) == "table" and step.ings or {}) do
        local ing = (c.ingredients or {})[(tonumber(idx) or -1) + 1] -- the server counts from 0
        if ing and #lines < 4 then lines[#lines + 1] = ing end
    end
    local gap, lh = px(14), zpx(34)
    local function listH(k) return k == 0 and 0 or (gap + 2 * px(3) + k * lh + (k - 1) * px(1)) end
    local fixed = (th > 0 and (gap + th) or 0) + 2 * px(8)
    local size, keep = 28, #lines
    local box, text_h
    while true do
        box = TextBoxWidget:new { text = tostring(step.text or ""), face = kface(size), bold = true,
            width = iw, alignment = "left" }
        text_h = box:getSize().h
        if text_h + listH(keep) + fixed <= mh then break end
        if box.free then pcall(function() box:free() end) end
        if size > 18 then
            size = math.max(18, size - 2)
        elseif keep > 0 then
            keep = keep - 1
        else
            text_h = mh - fixed
            box = TextBoxWidget:new { text = tostring(step.text or ""), face = kface(size), bold = true,
                width = iw, alignment = "left", height = text_h, height_overflow_show_ellipsis = true }
            break
        end
    end
    local col = VerticalGroup:new { align = "left", box }
    local used = text_h
    if keep > 0 then
        table.insert(col, VerticalSpan:new { width = gap })
        table.insert(col, hline(iw, 3))
        for k = 1, keep do
            if k > 1 then table.insert(col, hline(iw)) end
            local a = Kitchen.str(lines[k].amount)
            local amount = ktext(lines[k].have and a or ((a ~= "" and (a .. " · ") or "") .. _("brak")), 18, true, math.floor(iw * 0.4))
            local name_w = iw - amount:getSize().w - px(10)
            table.insert(col, HorizontalGroup:new { align = "center",
                cell(name_w + px(10), lh, ktext(lowerKey(tostring(lines[k].name or "")), 18, false, name_w), 0),
                amount })
        end
        table.insert(col, hline(iw, 3))
        used = used + listH(keep)
    end
    local top_pad = math.floor((mh - used - (trow and (gap + th) or 0)) / 2)
    if trow then
        table.insert(col, VerticalSpan:new { width = gap })
        table.insert(col, trow)
        local ty = y0 + bh + top_pad + used + gap
        for _k, cl in ipairs(tclaims) do
            self:claim(x0 + pad + cl[1], ty - px(6), x0 + pad + cl[2], ty + th + px(6), cl[3])
        end
        used = used + gap + th
    end
    local prev_w = i > 1 and px(116) or 0
    local split = x0 + pad + prev_w + px(4)
    local nav = HorizontalGroup:new { align = "center" }
    local ny = y0 + h - nav_h
    if i > 1 then
        table.insert(nav, button(prev_w, px(50), string.format(_("‹ KROK %d"), i - 1), 14, false))
        table.insert(nav, HorizontalSpan:new { width = px(8) })
        self:claim(x0, ny, split, y0 + h, { kind = "step", to = i - 1 })
    end
    table.insert(nav, button(iw - (i > 1 and (prev_w + px(8)) or 0), px(50),
        i == n and _("UGOTOWANE ›") or string.format(_("KROK %d ›"), i + 1), 18, true))
    self:claim(i > 1 and split or x0, ny, x0 + w, y0 + h, i == n and { kind = "cook_end" } or { kind = "step", to = i + 1 })
    return FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = w, height = h,
        VerticalGroup:new { align = "left",
            head,
            VerticalSpan:new { width = top_pad },
            HorizontalGroup:new { align = "top", HorizontalSpan:new { width = pad }, col },
            VerticalSpan:new { width = mh - used - top_pad },
            hline(w),
            cell(w, nav_h - px(1), nav, pad),
        } }
end

function View:buildCook(x0, w, H)
    local c = (self.data or {}).cook
    local strip, sh
    if self.recipe_mode then strip, sh = self:recipeStrip(x0, 0, w) else strip, sh = self:nowStrip(x0, 0, w) end
    if type(c) ~= "table" then
        return VerticalGroup:new { align = "left", strip,
            cell(w, H - sh, VerticalGroup:new { align = "center",
                ktext(_("Dziś nic z przepisem."), 22, true, w - 2 * px(14)),
                ktext(_("Przepis na inny dzień wybierzesz w Planie."), 14, false, w - 2 * px(14)),
            }, 0, true) }
    end
    local st = Kitchen.cookState(c)
    local header, hh = self:cookHeader(x0, sh, w, c)
    local top = sh + hh
    local lw = px(276) - px(3)
    return VerticalGroup:new { align = "left",
        strip, header,
        HorizontalGroup:new { align = "top",
            self:cookIngredients(x0, top, lw, H - top, c, st),
            vline(H - top),
            self:cookStep(x0 + lw + px(3), top, w - lw - px(3), H - top, c, st),
        },
    }
end

--- Taps of Gotuj; true when the tap was one of them.
function View:cookTap(t)
    local st = Kitchen.cook_state
    if t.kind == "pot" and st then
        st.pot[t.name] = (not st.pot[t.name]) or nil
        if t.full then UIManager:show(InfoMessage:new { text = t.full, timeout = 3 }) end
    elseif t.kind == "full_text" then
        UIManager:show(InfoMessage:new { text = t.text })
        return true
    elseif t.kind == "ing_page" and st then
        st.ing_page = t.to
    elseif t.kind == "step" and st then
        st.step = t.to
        track("kuchnia", "step", tostring(t.to))
    elseif t.kind == "timer_start" then
        local cook = type((self.data or {}).cook) == "table" and self.data.cook or {}
        local label = Kitchen.str(cook.title)
        if label ~= "" and tonumber(t.step) then label = label .. " · krok " .. tostring(t.step) end
        Kitchen.timerStart(t.lo_s, t.hi_s, t.step, self.plugin, { label = label ~= "" and label or nil, recipe_id = cook.id })
        track("kuchnia", "timer", tostring(t.lo_s))
    elseif t.kind == "timer_stop" then
        Kitchen.timerStop(true)
    elseif t.kind == "timer_ok" then
        Kitchen.timerStop()
    elseif t.kind == "notes" then
        local items = {}
        for _i, note in ipairs(((self.data or {}).cook or {}).notes or {}) do
            items[#items + 1] = { text = tostring(note), inert = true }
        end
        self.plugin:showList(_("UWAGI"), items)
        return true
    elseif t.kind == "strip" then
        self:toZadania()
        track("kuchnia", "screen", "tasks")
    elseif t.kind == "cook_end" then
        self.screen, self.pantry_used = "pantry", true
        track("kuchnia", "cooked")
    else
        return false
    end
    self:redraw()
    return true
end

-- ---- E3 Spiżarnia: what today's meal needs, what runs low, the rest — ZUŻYTE never shops

ICON_SVG.k_check = phosphor("M232.49,80.49l-128,128a12,12,0,0,1-17,0l-56-56a12,12,0,1,1,17-17L96,183,215.51,63.51a12,12,0,0,1,17,17Z")
ICON_SVG.k_x = phosphor("M208.49,191.51a12,12,0,0,1-17,17L128,145,64.49,208.49a12,12,0,0,1-17-17L111,128,47.51,64.49a12,12,0,0,1,17-17L128,111l63.51-63.52a12,12,0,0,1,17,17L145,128Z")

function Kitchen.copy(t)
    local out = {}
    for k, v in pairs(t or {}) do out[k] = v end
    return out
end

--- Only real strings and numbers: KOReader decodes JSON null as a truthy sentinel.
function Kitchen.str(x)
    if type(x) == "string" then return x end
    if type(x) == "number" then return tostring(x) end
    return ""
end

--- 2.5 → "2,5", 4 → "4", 0.333 → "0,33" (the server's decimal comma).
function Kitchen.num(x)
    local s = string.format("%.2f", tonumber(x) or 0):gsub("0+$", ""):gsub("%.$", "")
    return (s:gsub("%.", ","))
end

--- "8:05", not "08:05" — the way the server writes `at`.
function Kitchen.clock(t)
    return (os.date("%H:%M", t or os.time()):gsub("^0(%d)", "%1"))
end

--- A copy of the payload whose pantry `fn` may change in place.
function Kitchen.withPantry(data, fn)
    local out = Kitchen.copy(data)
    out.pantry = Kitchen.copy(type((data or {}).pantry) == "table" and data.pantry or {})
    fn(out.pantry)
    return out
end

--- A button as wide as its label needs, never under the drawn `min_w`:
--- A+ makes the words bigger, so the buttons grow rather than cut them.
function Kitchen.btnW(label, n, min_w)
    return math.max(min_w or 0, ktext(label, n, true):getSize().w + 2 * px(10) + 2 * px(3))
end

--- `bh` = a shorter button for a strip that is not 44 tall (home / TERAZ header);
--- same 46 : 44 frame, border and icon scale with it.
function Kitchen.iconBtn(name, bh)
    local h = bh or px(44)
    local w = math.floor(h * 46 / 44 + 0.5)
    local b = bh and math.max(2, math.floor(px(3) * h / px(44) + 0.5)) or px(3)
    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = b, radius = bh and math.floor(px(8) * h / px(44)) or px(8),
        padding = 0, margin = 0, width = w, height = h,
        cell(w - 2 * b, h - 2 * b, icon(name, bh and math.floor(px(18) * h / px(44) + 0.5) or px(18)), 0, true),
    }
end
function Kitchen.refreshBtn() return Kitchen.iconBtn("k_refresh") end
--- The outlined ⚙ next to ⟳ (2.18.2): the tappable face of "Ustawienia".
function Kitchen.settingsBtn(bh) return Kitchen.iconBtn("k_gear", bh) end

--- −1 only where one less is a thing you can take out: 2 puszki, 6 szt.
--- Not 500 g (minus one gram) and not the last one (that is ZUŻYTE).
Kitchen.WEIGHED = { g = true, dag = true, ml = true }
function Kitchen.minusOne(r)
    if (tonumber(r.qty) or -1) <= 1 then return false end
    local unit = lowerKey(Kitchen.str(r.amount)):match("^[%d,%.]+%s*(.-)%s*$") or ""
    return not Kitchen.WEIGHED[unit]
end

Kitchen.MEAL_GEN = { obiad = "OBIADU", kolacja = "KOLACJI", ["śniadanie"] = "ŚNIADANIA",
    ["drugie śniadanie"] = "DRUGIEGO ŚNIADANIA" }

--- Sections → columns of { band = label } / { row = entry }. A column ends
--- when the next row does not fit; a section that runs on repeats its band,
--- and a band never sits alone at the foot of a column.
function Kitchen.flow(sections, col_h, band_h, row_h)
    local cols, cur, left, banded = {}, nil, 0, false
    for _i, s in ipairs(sections) do
        banded = false
        for _k, r in ipairs(s.rows) do
            if not cur or (#cur > 0 and left < row_h + (banded and 0 or band_h)) then
                cur = {}
                cols[#cols + 1] = cur
                left, banded = col_h, false
            end
            if not banded then
                cur[#cur + 1] = { band = s.label }
                left, banded = left - band_h, true
            end
            cur[#cur + 1] = { row = r }
            left = left - row_h
        end
    end
    return cols
end

--- Left: POTRZEBNE DZIŚ DO OBIADU. Right: KOŃCZY SIĘ, RESZTA. What was used
--- today heads its section (struck, COFNIJ, + ZAKUPY); a −1 that can no longer
--- be undone has nothing left to offer and stays off the screen.
function View:pantrySections()
    local d = self.data or {}
    local p = type(d.pantry) == "table" and d.pantry or {}
    local place = self.place
    local function here(x) return not place or x.place == place end
    local for_meal = {}
    local ings = type(d.cook) == "table" and d.cook.ingredients
    for _i, ing in ipairs(type(ings) == "table" and ings or {}) do
        if tonumber(ing.item_id) then for_meal[ing.item_id] = true end
    end
    local need, rest = {}, {}
    for _i, u in ipairs(type(p.consumed) == "table" and p.consumed or {}) do
        if here(u) and not (u.partial and not u.undoable) then
            local into = (u.needed == true or for_meal[u.item_id]) and need or rest
            into[#into + 1] = { used = u }
        end
    end
    local function live(rows, out)
        local n = 0
        for _i, r in ipairs(type(rows) == "table" and rows or {}) do
            if here(r) then out[#out + 1] = r; n = n + 1 end
        end
        return out, n
    end
    -- Q258: no KOŃCZY SIĘ block; low rows lead RESZTA, nothing hidden
    local _l, n_low = live(p.low, rest)
    local _r, n_rest = live(p.rest, rest)
    n_rest = n_rest + n_low
    live(p.needed, need)
    local gen = Kitchen.MEAL_GEN[lowerKey(Kitchen.str((d.meal or {}).label))]
    local label = gen and (_("POTRZEBNE DZIŚ DO ") .. gen) or _("POTRZEBNE DZIŚ")
    return { { label = label, rows = need } },
        { { label = _("RESZTA · ") .. n_rest, rows = rest } }
end

--- "Spiżarnia  stan na 14:30 · zużyte dziś: 2 ›"   ZAKUPY · 4 ›   ⚙ ⟳
function View:pantryHeader(x0, y0, w, p)
    local h, pad, gap = px(54), px(14), px(8)
    local shop = _("ZAKUPY · ") .. tostring(tonumber(p.shopping_open) or 0) .. " ›"
    local sw = Kitchen.btnW(shop, 14, 0)
    local n_used = #(type(p.consumed) == "table" and p.consumed or {})
    local left_w = w - pad - sw - gap - 2 * px(46) - gap - pad
    local title = ktext(_("Spiżarnia"), 22, true, left_w - pad)
    -- two targets (rule 6): "stan na …" → settings, "zużyte dziś: n ›" → the list
    local room = math.max(1, left_w - pad - title:getSize().w - px(12))
    local used = n_used > 0 and ktext(_("zużyte dziś: ") .. n_used .. " ›", 14, true, math.floor(room / 2)) or nil
    local used_w = used and (used:getSize().w + px(12)) or 0
    local status = ktext(Kitchen.status(self), 14, false, math.max(1, room - used_w))
    local left = HorizontalGroup:new { align = "center", title, HorizontalSpan:new { width = px(12) }, status }
    if used then
        table.insert(left, HorizontalSpan:new { width = px(12) })
        table.insert(left, used)
    end
    local bx = x0 + left_w
    local split = used and (x0 + pad + title:getSize().w + px(12) + status:getSize().w + math.floor(px(12) / 2)) or bx
    self:claim(x0, y0, split, y0 + h, { kind = "settings" })
    if used then self:claim(split, y0, bx, y0 + h, { kind = "used_list" }) end
    local half = math.floor(gap / 2)
    self:claim(bx, y0, bx + sw + half, y0 + h, { kind = "shopping" })
    self:claim(bx + sw + half, y0, bx + sw + gap + px(46) + half, y0 + h, { kind = "settings" })
    self:claim(bx + sw + gap + px(46) + half, y0, x0 + w, y0 + h, { kind = "refresh" })
    return HorizontalGroup:new { align = "center",
        cell(left_w, h, left, pad),
        button(sw, px(44), shop, 14, false), HorizontalSpan:new { width = gap },
        Kitchen.settingsBtn(), HorizontalSpan:new { width = gap },
        Kitchen.refreshBtn(),
    }, h
end

--- The q/loc/cat the list is asked with, as a query string; nil when nothing is set.
function View:pantrySearchQuery()
    local qs = Kitchen.query { { "q", self.pq }, { "loc", self.ploc }, { "cat", self.pcat } }
    return qs ~= "" and qs or nil
end

--- The server's filters block (kept from the last answer that had one).
function View:pantryFilters()
    local d = self.data or {}
    local p = type(d.pantry) == "table" and d.pantry or {}
    local f = type(p.filters) == "table" and p.filters or (type(d.filters) == "table" and d.filters or nil)
    if f then self.pfilters = f end
    return self.pfilters or {}
end

--- Name of the chosen location (the server sends ids), for its chip.
function View:pantryLocName()
    for _i, l in ipairs(type(self:pantryFilters().locations) == "table" and self.pfilters.locations or {}) do
        if tostring(l.id) == tostring(self.ploc) then return Kitchen.str(l.name) end
    end
    return tostring(self.ploc)
end

--- DZIAŁ ▾ · KATEGORIA ▾ · SZUKAJ, then a chip with ✕ per active filter.
function View:pantrySearchRow(x0, y0, w)
    local chips = {
        { _("DZIAŁ ▾"), self.ploc ~= nil, { kind = "ps_pick", which = "loc" } },
        { _("KATEGORIA ▾"), self.pcat ~= nil, { kind = "ps_pick", which = "cat" } },
        { _("SZUKAJ"), self.pq ~= nil, { kind = "ps_q" } },
    }
    if self.ploc then chips[#chips + 1] = { self:pantryLocName() .. " ✕", false, { kind = "ps_clear", which = "loc" } } end
    if self.pcat then chips[#chips + 1] = { tostring(self.pcat) .. " ✕", false, { kind = "ps_clear", which = "cat" } } end
    if self.pq then chips[#chips + 1] = { "„" .. self.pq .. "” ✕", false, { kind = "ps_clear", which = "q" } } end
    return self:chipRow(x0, y0, w, chips, self.psearch_note)
end

--- A row of { label, on, target } chips, then an optional note in what is left.
function View:chipRow(x0, y0, w, chips, note)
    local pad, gap, ch = px(14), px(6), px(44)
    local h = ch + px(8)
    local row = HorizontalGroup:new { align = "center" }
    local x = x0 + pad
    local function put(label, on, target)
        local g = x > x0 + pad and gap or 0
        local cw = Kitchen.btnW(label, 12, px(64)) + 2 * px(6)
        local room = x0 + w - pad - x - g
        if cw > room then -- a long chip is shortened (its text is cut), never lost: its ✕ must stay tappable
            if room < px(64) then return false end
            cw = room
        end
        if g > 0 then table.insert(row, HorizontalSpan:new { width = g }) end
        table.insert(row, button(cw, ch, label, 12, on))
        self:claim(x + g - math.floor(g / 2), y0, x + g + cw + math.floor(gap / 2), y0 + h, target)
        x = x + g + cw
        return true
    end
    for _i, c in ipairs(chips) do put(c[1], c[2], c[3]) end
    if note then
        table.insert(row, HorizontalSpan:new { width = px(12) })
        table.insert(row, ktext(note, 12, false, math.max(1, x0 + w - pad - x - px(12))))
    end
    return VerticalGroup:new { align = "left", cell(w, ch, row, pad), VerticalSpan:new { width = px(8) } }, h
end

--- Set (or, with nil, clear) one filter and ask the server. Offline: the old
--- list and the old filters stay, with a one-line note.
function View:pantrySet(which, value)
    local keep = { self.pq, self.ploc, self.pcat }
    if which == "q" then self.pq = value
    elseif which == "loc" then self.ploc = value
    else self.pcat = value end
    local data, offline = Kitchen.fetch(nil, self:pantrySearchQuery())
    if data and not offline then
        self.data, self.offline, self.fetched_at = data, false, os.time()
        self.psearch_note, self.place, self.pantry_page = nil, nil, 1
    else
        self.pq, self.ploc, self.pcat = keep[1], keep[2], keep[3]
        self.psearch_note = _("Brak połączenia — lista bez zmian.")
    end
    self:redraw()
end

--- DZIAŁ / KATEGORIA: a plain list, "wszystkie" on top.
function View:pantryPick(which)
    local f = self:pantryFilters()
    local rows = which == "loc" and f.locations or f.categories
    local items = { { text = which == "loc" and _("Wszystkie działy") or _("Wszystkie kategorie"), all = true } }
    for _i, r in ipairs(type(rows) == "table" and rows or {}) do
        local name = Kitchen.str(r.name)
        if name ~= "" then
            local n = tonumber(r.count)
            items[#items + 1] = { text = n and (name .. " · " .. n) or name,
                value = which == "loc" and r.id or name }
        end
    end
    self.plugin:showList(which == "loc" and _("DZIAŁ") or _("KATEGORIA"), items, function(item, menu)
        UIManager:close(menu)
        self:pantrySet(which, (not item.all) and item.value or nil)
    end)
end

function View:pantryAsk()
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new {
        title = _("Szukaj w spiżarni"),
        input = self.pq or "",
        buttons = { {
            { text = _("Anuluj"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("SZUKAJ"), is_enter_default = true, callback = function()
                local q = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                UIManager:close(dialog)
                self:pantrySet("q", q ~= "" and q or nil)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- WSZYSTKO | LODÓWKA | SZAFKA | MROŻONE, as wide as their words.
function View:pantryChips(x0, y0, w, p)
    local chips = { { label = _("WSZYSTKO") } }
    for _i, pl in ipairs(type(p.places) == "table" and p.places or {}) do
        if Kitchen.str(pl.name) ~= "" then chips[#chips + 1] = { label = pl.name, place = pl.name } end
    end
    local pad, gap, ch = px(14), px(6), px(44)
    local h = ch + px(8)
    local row = HorizontalGroup:new { align = "center" }
    local x = x0 + pad
    for i, c in ipairs(chips) do
        local cw = Kitchen.btnW(c.label, 12, px(64)) + 2 * px(6)
        local g = i > 1 and gap or 0
        if x + g + cw > x0 + w - pad then break end
        if g > 0 then table.insert(row, HorizontalSpan:new { width = g }) end
        table.insert(row, button(cw, ch, c.label, 12, c.place == self.place))
        self:claim(x + g - math.floor(g / 2), y0, x + g + cw + math.floor(gap / 2), y0 + h,
            { kind = "place", place = c.place })
        x = x + g + cw
    end
    return VerticalGroup:new { align = "left", cell(w, ch, row, pad), VerticalSpan:new { width = px(8) } }, h
end

--- One pantry line: name + amount, −1 and ZUŻYTE; or what was used today,
--- struck, with COFNIJ and + ZAKUPY.
function View:pantryRow(x0, y, w, h, e)
    local pad, gap, bh = px(12), px(6), px(44)
    local btns = {}
    local name, line2, mark, brand
    local u = e.used
    if u then
        name = lowerKey(Kitchen.str(u.name))
        local at = Kitchen.str(u.at)
        line2 = u.partial and (_("odjęte ") .. at .. _(" · było ") .. Kitchen.str(u.amount)) or (_("zużyte ") .. at)
        if u.on_list == true then
            line2 = line2 .. _(" · jest na ZAKUPACH")
            mark = true
        end
        if u.undoable == true then
            btns[#btns + 1] = { label = _("COFNIJ"), min = px(70), t = { kind = "p_undo", undo_id = u.undo_id, name = name } }
        end
        if not u.partial and u.on_list ~= true then
            btns[#btns + 1] = { label = _("+ ZAKUPY"), min = px(86), on = true,
                t = { kind = "p_shop", undo_id = u.undo_id, name = name } }
        end
    else
        name = lowerKey(Kitchen.str(e.name))
        brand = Kitchen.str(e.brand)
        -- Q33: amount · meta · extra (the date when meta is about something else, otwarte N dni)
        local parts = {}
        for _i, s in ipairs { Kitchen.str(e.amount), Kitchen.str(e.meta), Kitchen.str(e.extra) } do
            if s ~= "" then parts[#parts + 1] = s end
        end
        line2 = table.concat(parts, " · ")
        if Kitchen.minusOne(e) then
            btns[#btns + 1] = { label = "−1", min = px(46), t = { kind = "p_use", id = e.id, amount = 1, name = name } }
        end
        btns[#btns + 1] = { label = _("ZUŻYTE"), min = px(78), t = { kind = "p_use", id = e.id, name = name } }
    end
    local bw = 0
    for _i, b in ipairs(btns) do
        b.w = Kitchen.btnW(b.label, 12, b.min)
        bw = bw + gap + b.w
    end
    local text_w = math.max(px(40), w - 2 * pad - bw)
    local nw = ktext(name, 14, not u, text_w)
    if u and not u.partial then nw = Kitchen.strike(nw) end
    -- Q37: the brand shares line 1 (regular weight) so the row keeps its two lines
    local room = text_w - nw:getSize().w
    if brand and brand ~= "" and room > px(30) then
        nw = HorizontalGroup:new { align = "center", nw, ktext(" · " .. brand, 14, false, room) }
    end
    local text = VerticalGroup:new { align = "left", nw }
    if line2 ~= "" then
        local mw = mark and px(14) + px(4) or 0
        local l2 = ktext(line2, 12, u and true or false, text_w - mw)
        if mark then l2 = HorizontalGroup:new { align = "center", icon("k_check", px(14)), HorizontalSpan:new { width = px(4) }, l2 } end
        table.insert(text, l2)
    end
    local row = HorizontalGroup:new { align = "center", cell(text_w, h - px(1), text, 0) }
    local x = x0 + pad + text_w
    for i, b in ipairs(btns) do
        table.insert(row, HorizontalSpan:new { width = gap })
        table.insert(row, button(b.w, bh, b.label, 12, b.on))
        local x2 = i == #btns and (x0 + w) or (x + gap + b.w + math.floor(gap / 2))
        self:claim(x + math.floor(gap / 2), y, x2, y + h, b.t)
        x = x + gap + b.w
    end
    return VerticalGroup:new { align = "left", cell(w, h - px(1), row, pad), hline(w) }
end

function View:pantryColumn(x0, y0, w, h, col, row_h)
    local g = VerticalGroup:new { align = "left" }
    local y = y0
    for _i, it in ipairs(col or {}) do
        if it.band then
            table.insert(g, band(w, it.band))
            y = y + zpx(24)
        else
            table.insert(g, self:pantryRow(x0, y, w, row_h, it.row))
            y = y + row_h
        end
    end
    return FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = w, height = h, g }
end

--- "strona 1 z 3 · ZUŻYTE nie dopisuje nic do zakupów — robi to dopiero + ZAKUPY"  ‹ ›
--- For two minutes after + ZAKUPY: "✓ pasta curry na ZAKUPACH  COFNIJ" (Q61).
function View:pantryFooter(x0, y0, w, h, page, pages)
    local pad = px(14)
    local nav_w = pages > 1 and (2 * px(60) + px(8)) or 0
    local text_w = w - 2 * pad - nav_w - (nav_w > 0 and px(12) or 0)
    local last = self.shop_last
    local left
    if last and (os.time() - last.at) < UNDO_S then
        if last.undone then
            left = ktext(_("Cofnięte: ") .. last.name, 14, true, text_w)
        else
            local cw = Kitchen.btnW(_("COFNIJ"), 12, px(70))
            left = HorizontalGroup:new { align = "center",
                ktext("✓ " .. last.name .. _(" na ZAKUPACH"), 14, true, text_w - cw - px(10)),
                HorizontalSpan:new { width = px(10) },
                button(cw, px(44), _("COFNIJ"), 12, true) }
            self:claim(x0, y0, x0 + pad + text_w + math.floor(px(12) / 2), y0 + h, { kind = "p_shop_undo" })
        end
    else
        local pg = pages > 1 and string.format(_("strona %d z %d"), page, pages) or ""
        local sep = pg ~= "" and (pg .. " · ") or ""
        local text = pg
        for _i, s in ipairs { sep .. _("ZUŻYTE nie dopisuje nic do zakupów — robi to dopiero + ZAKUPY"),
                sep .. _("ZUŻYTE nie dopisuje do zakupów") } do
            if ktext(s, 12, false):getSize().w <= text_w then text = s; break end
        end
        left = ktext(text, 12, false, text_w)
    end
    local row = HorizontalGroup:new { align = "center", cell(text_w, h, left, 0) }
    if pages > 1 then
        table.insert(row, HorizontalSpan:new { width = px(12) })
        table.insert(row, button(px(60), px(44), "‹", 18, false))
        table.insert(row, HorizontalSpan:new { width = px(8) })
        table.insert(row, button(px(60), px(44), "›", 18, true))
        local nx = x0 + pad + text_w + px(12)
        local mid = nx + px(60) + math.floor(px(8) / 2)
        self:claim(nx - math.floor(px(12) / 2), y0, mid, y0 + h, { kind = "p_page", to = (page - 2) % pages + 1 })
        self:claim(mid, y0, x0 + w, y0 + h, { kind = "p_page", to = page % pages + 1 })
    end
    return cell(w, h, row, pad)
end

function View:buildPantry(x0, w, H)
    local d = self.data or {}
    local p = type(d.pantry) == "table" and d.pantry or {}
    if self.place then -- a place that emptied out since the tap
        local ok = false
        for _i, pl in ipairs(type(p.places) == "table" and p.places or {}) do
            if pl.name == self.place then ok = true end
        end
        if not ok then self.place = nil end
    end
    local strip, sh = self:nowStrip(x0, 0, w)
    local header, hh = self:pantryHeader(x0, sh, w, p)
    local find, fh = self:pantrySearchRow(x0, sh + hh, w)
    local chips, chh = self:pantryChips(x0, sh + hh + fh, w, p)
    local top = sh + hh + fh + chh
    local foot_h = px(58)
    local ch = H - top - 2 * px(3) - foot_h
    local y0 = top + px(3)
    local lw = math.floor((w - px(3)) / 2)
    local rw = w - px(3) - lw
    local row_h = math.max(zpx(54), px(48))
    local a, b = self:pantrySections()
    local ca, cb = Kitchen.flow(a, ch, zpx(24), row_h), Kitchen.flow(b, ch, zpx(24), row_h)
    -- page 1 = POTRZEBNE | the start of the right side; once POTRZEBNE runs
    -- out, the right side fills both columns
    local pages = math.max(1, #ca, math.ceil((#ca + #cb) / 2))
    local page = math.min(math.max(1, self.pantry_page or 1), pages)
    self.pantry_page = page
    local skip = 2 * (page - 1) - math.min(page - 1, #ca)
    local left, right = ca[page], cb[skip + 1]
    if not left then left, right = cb[skip + 1], cb[skip + 2] end
    local body
    if #ca + #cb == 0 then
        local none = (self.pq or self.ploc or self.pcat) and _("Nic nie pasuje.")
            or (self.place and _("Nic w tym miejscu.") or _("Spiżarnia jest pusta."))
        body = cell(w, ch, ktext(none, 18, true, w - 2 * px(14)), 0, true)
    else
        body = HorizontalGroup:new { align = "top",
            self:pantryColumn(x0, y0, lw, ch, left, row_h),
            vline(ch),
            self:pantryColumn(x0 + lw + px(3), y0, rw, ch, right, row_h),
        }
    end
    return VerticalGroup:new { align = "left", strip, header, find, chips, hline(w, 3), body, hline(w, 3),
        self:pantryFooter(x0, y0 + ch + px(3), w, foot_h, page, pages) }
end

-- ---- pantry acts: the server answers, the screen changes at once, the refetch confirms

--- After ZUŻYTE / −1. `c` = the server's `consumed`; nil after a 404 (the row is gone).
function Kitchen.afterConsume(data, id, c)
    return Kitchen.withPantry(data, function(p)
        local before, was_needed
        local keep = c and not c.finished and tonumber(c.quantity)
        local function pass(rows, needed)
            local out = {}
            for _i, r in ipairs(type(rows) == "table" and rows or {}) do
                if r.id ~= id then
                    out[#out + 1] = r
                else
                    before = before or r
                    was_needed = was_needed or needed
                    if keep then
                        local q = Kitchen.copy(r)
                        q.qty = keep
                        q.amount = (Kitchen.str(r.amount):gsub("^[%d,%.]+", Kitchen.num(keep)))
                        out[#out + 1] = q
                    end
                end
            end
            return out
        end
        p.needed, p.low, p.rest = pass(p.needed, true), pass(p.low), pass(p.rest)
        if before and not keep then p.total = math.max(0, (tonumber(p.total) or 1) - 1) end
        if not c then return end
        local e = { undo_id = c.undo_id, item_id = id, name = Kitchen.str(c.name) ~= "" and c.name or (before or {}).name,
            amount = (before or {}).amount, place = (before or {}).place, partial = not c.finished,
            at = Kitchen.clock(), on_list = false, undoable = true, needed = was_needed or nil }
        local list = { e }
        for _i, u in ipairs(type(p.consumed) == "table" and p.consumed or {}) do
            if u.item_id == id and u.undoable == true then
                u = Kitchen.copy(u)
                u.undoable = false -- the newer −1 makes it stale (the server's 409)
            end
            list[#list + 1] = u
        end
        p.consumed = list
    end)
end

--- The consumed entry `undo_id` with `fields` merged in; fields = nil drops it.
function Kitchen.markUsed(data, undo_id, fields)
    return Kitchen.withPantry(data, function(p)
        local list = {}
        for _i, u in ipairs(type(p.consumed) == "table" and p.consumed or {}) do
            if u.undo_id ~= undo_id then
                list[#list + 1] = u
            elseif fields then
                u = Kitchen.copy(u)
                for k, v in pairs(fields) do u[k] = v end
                list[#list + 1] = u
            end
        end
        p.consumed = list
    end)
end

--- ZAKUPY · n and its list, one name in (+1) or out (−1).
function Kitchen.shopDelta(data, name, delta)
    return Kitchen.withPantry(data, function(p)
        p.shopping_open = math.max(0, (tonumber(p.shopping_open) or 0) + delta)
        local list, gone = {}, false
        if delta > 0 then list[1] = name end
        for _i, s in ipairs(type(p.shopping) == "table" and p.shopping or {}) do
            if delta < 0 and not gone and lowerKey(Kitchen.str(s)) == lowerKey(Kitchen.str(name)) then
                gone = true
            else
                list[#list + 1] = s
            end
        end
        p.shopping = list
    end)
end

function Kitchen.pantryError(kind, err)
    if err == "HTTP 409" then
        if kind == "p_shop_undo" then return _("Już kupione albo zdjęte z listy.") end
        return _("Zmienione po drodze. Cofnij w Foood.")
    end
    if err == "HTTP 404" then
        if kind == "p_use" then return _("Tego już nie ma w spiżarni.") end
        if kind == "p_shop" then return _("Nie da się dopisać. Dopisz w Foood.") end
        if kind == "p_shop_undo" then return _("Już kupione albo zdjęte z listy.") end
        return _("Nie ma już czego cofać.")
    end
    return _("Nie zapisano — brak połączenia.")
end

function View:pantryAct(t)
    -- a queued double tap must not use up the row that slid into this place
    local now = os.time()
    if self.busy or now - (self.acted_at or 0) <= 1 then return end
    local last = self.shop_last
    if t.kind == "p_shop_undo" and (not last or last.undone) then return end
    self.busy = true
    local res, err, msg
    if t.kind == "p_use" then
        track("kuchnia", t.amount and "minus" or "used", tostring(t.id))
        res, err = self.plugin:act("consume", t.id, { amount = t.amount, label = t.name })
        if res and type(res.consumed) == "table" then
            self.data = Kitchen.afterConsume(self.data, t.id, res.consumed)
        elseif err == "HTTP 404" then
            self.data = Kitchen.afterConsume(self.data, t.id, nil)
        end
    elseif t.kind == "p_undo" then
        track("kuchnia", "used_undo")
        res, err = self.plugin:act("consume_undo", nil, { undo_id = t.undo_id, label = t.name })
        if res or err == "HTTP 404" then
            self.data = Kitchen.markUsed(self.data, t.undo_id, nil)
        elseif err == "HTTP 409" then
            self.data = Kitchen.markUsed(self.data, t.undo_id, { undoable = false })
        end
    elseif t.kind == "p_shop" then
        track("kuchnia", "shop")
        res, err = self.plugin:act("shop_add", nil, { undo_id = t.undo_id, name = t.name, label = t.name })
        local s = res and res.shopping
        if type(s) == "table" then
            local name = Kitchen.str(s.name) ~= "" and lowerKey(s.name) or t.name
            self.data = Kitchen.markUsed(self.data, t.undo_id, { on_list = true })
            if s.inserted == true then
                self.data = Kitchen.shopDelta(self.data, name, 1)
                self.shop_last = { name = name, shopping_id = s.shopping_id, undo_id = t.undo_id, at = os.time() }
                UIManager:scheduleIn(UNDO_S + 1, self.undo_cb)
            else
                msg = name .. _(" już jest na ZAKUPACH.")
            end
        end
    elseif t.kind == "p_shop_undo" then
        track("kuchnia", "shop_undo")
        res, err = self.plugin:act("shop_undo", nil, { shopping_id = last.shopping_id, label = last.name })
        if res then
            self.data = Kitchen.markUsed(self.data, last.undo_id, { on_list = false })
            self.data = Kitchen.shopDelta(self.data, last.name, -1)
            self.shop_last = { name = last.name, at = os.time(), undone = true }
            UIManager:scheduleIn(UNDO_S + 1, self.undo_cb)
        elseif err == "HTTP 404" or err == "HTTP 409" then
            self.shop_last = nil -- nothing of ours left to take back
        end
    end
    if not res then msg = Kitchen.pantryError(t.kind, err) end
    if msg then UIManager:show(InfoMessage:new { text = msg }) end
    self:redraw()
    if res or err == "HTTP 404" or err == "HTTP 409" then UIManager:nextTick(self.refresh_cb) end
    self.acted_at = os.time()
    self.busy = false
end

-- ---- E5 Co zeszło: after UGOTOWANE ›, only what the recipe took

--- One row per pantry item the recipe used. A row the recipe takes whole
--- comes first and starts on ZUŻYTE (Q59); the rest start on ZOSTAŁO.
function Kitchen.usedRows(cook, st)
    st.pick = st.pick or {}
    st.done_ids = st.done_ids or {}
    local whole, part, seen = {}, {}, {}
    for _i, ing in ipairs(type(cook.ingredients) == "table" and cook.ingredients or {}) do
        local id = tonumber(ing.item_id)
        if ing.have == true and id and not seen[id] and not st.done_ids[id] then
            seen[id] = true
            local qty, have = tonumber(ing.qty) or -1, tonumber(ing.item_qty) or -1
            local unit = Kitchen.str(ing.item_unit)
            local same = qty > 0 and have > 0 and lowerKey(Kitchen.str(ing.unit)) == lowerKey(unit)
            local all = same and qty >= have
            local r = { id = id, name = lowerKey(Kitchen.str(ing.item_name) ~= "" and ing.item_name or Kitchen.str(ing.name)),
                was = Kitchen.str(ing.item_amount) ~= "" and ing.item_amount or Kitchen.str(ing.amount),
                all = all, take = (same and not all) and qty or nil, have = have, unit = unit }
            local into = all and whole or part
            into[#into + 1] = r
        end
    end
    for _i, r in ipairs(part) do whole[#whole + 1] = r end
    return whole
end

function Kitchen.usedPick(st, r)
    local p = st.pick[r.id]
    if p == nil then return r.all end
    return p
end

--- "było: 1 puszka" / "zostaną 2 szt." / "bez zmian · jest: 0,5 l".
function Kitchen.usedNote(r, used)
    if used then return _("było: ") .. r.was end
    if r.take then
        local left = r.have - r.take
        local verb = (left == math.floor(left)) and plural(left, _("zostanie"), _("zostaną"), _("zostanie")) or _("zostanie")
        return verb .. " " .. Kitchen.num(left) .. (r.unit ~= "" and (" " .. r.unit) or "")
    end
    return _("bez zmian · jest: ") .. r.was
end

function View:usedRow(x0, y, w, h, r, used)
    local pad, gap, bh = px(12), px(8), px(48)
    local l1, l2 = _("ZOSTAŁO"), _("ZUŻYTE")
    local w1, w2 = Kitchen.btnW(l1, 12, px(76)), Kitchen.btnW(l2, 12, px(76))
    local text_w = w - 2 * pad - gap - w1 - w2
    local text = VerticalGroup:new { align = "left",
        ktext(r.name, 14, used, text_w), ktext(Kitchen.usedNote(r, used), 12, false, text_w) }
    local bx = x0 + pad + text_w + gap
    self:claim(bx - math.floor(gap / 2), y, bx + w1, y + h, { kind = "u_pick", id = r.id, used = false })
    self:claim(bx + w1, y, x0 + w, y + h, { kind = "u_pick", id = r.id, used = true })
    return VerticalGroup:new { align = "left",
        cell(w, h - px(1), HorizontalGroup:new { align = "center",
            cell(text_w, h - px(1), text, 0), HorizontalSpan:new { width = gap },
            button(w1, bh, l1, 12, not used), button(w2, bh, l2, 12, used),
        }, pad),
        hline(w) }
end

--- nil when there is nothing to ask: no recipe, already saved, nothing from
--- the pantry in it — then Spiżarnia shows as usual.
function View:buildUsed(x0, w, H)
    if not self.pantry_used then return nil end
    local c = (self.data or {}).cook
    local st = type(c) == "table" and Kitchen.cookState(c)
    local rows = (st and not st.saved) and Kitchen.usedRows(c, st) or {}
    if #rows == 0 then
        self.pantry_used = nil
        return nil
    end
    local pad = px(14)
    -- header: the question, the recipe, X = back to Gotuj with nothing saved
    local xw = px(48)
    local tw = w - 2 * pad - xw - px(10)
    local head = VerticalGroup:new { align = "left",
        ktext(_("Ugotowane. Co zeszło?"), 28, true, tw),
        ktext(Kitchen.str(c.title) .. _(" · popraw tylko to, co się nie zgadza"), 14, false, tw) }
    local hh = math.max(zpx(70), head:getSize().h + px(8))
    local xbtn = FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = px(3), radius = px(8), padding = 0, margin = 0,
        width = xw, height = xw, cell(xw - 2 * px(3), xw - 2 * px(3), icon("k_x", px(22)), 0, true) }
    self:claim(x0 + w - pad - xw - px(10), 0, x0 + w, hh, { kind = "u_close" })
    local header = HorizontalGroup:new { align = "center", cell(w - xw - pad, hh, head, pad), xbtn }
    -- footer: what goes, then NIE TERAZ | ZAPISZ + N NA ZAKUPY | ZAPISZ
    local names = {}
    for _i, r in ipairs(rows) do if Kitchen.usedPick(st, r) then names[#names + 1] = r.name end end
    local n = #names
    local summary = n > 0 and (n .. " " .. plural(n, _("zużyty"), _("zużyte"), _("zużytych")) .. ": " .. table.concat(names, ", "))
        or _("Nic nie zeszło do końca.")
    local sum_h = math.max(zpx(20), ktext(summary, 14, false):getSize().h)
    local bh = px(58)
    local foot_h = px(3) + px(10) + sum_h + px(8) + bh + px(12)
    -- the rows, top to bottom, left column first
    local area = H - hh - px(3) - foot_h
    local row_h = math.max(zpx(68), px(56))
    local fit = math.max(1, math.floor(area / row_h))
    local pages = math.ceil(#rows / (2 * fit))
    st.used_page = math.min(math.max(1, st.used_page or 1), pages)
    local first = (st.used_page - 1) * 2 * fit
    local lw = math.floor((w - px(3)) / 2)
    local rw = w - px(3) - lw
    local y0 = hh + px(3)
    local cols = {}
    for k = 0, 1 do
        local cx, cw = x0 + k * (lw + px(3)), k == 0 and lw or rw
        local g = VerticalGroup:new { align = "left" }
        for i = 1, fit do
            local r = rows[first + k * fit + i]
            if r then table.insert(g, self:usedRow(cx, y0 + (i - 1) * row_h, cw, row_h, r, Kitchen.usedPick(st, r))) end
        end
        cols[k + 1] = FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = cw, height = area, g }
    end
    local iw = w - 2 * pad
    local pager = pages > 1 and string.format(_("%d z %d ›"), st.used_page, pages) or ""
    local pager_w = pager ~= "" and (ktext(pager, 14, true):getSize().w + px(12)) or 0
    local sum_row = HorizontalGroup:new { align = "center", cell(iw - pager_w, sum_h, ktext(summary, 14, false, iw - pager_w), 0) }
    local fy = y0 + area
    if pages > 1 then
        table.insert(sum_row, cell(pager_w, sum_h, ktext(pager, 14, true), px(12)))
        self:claim(x0 + pad + iw - pager_w, fy, x0 + w, fy + px(3) + px(10) + sum_h + px(4),
            { kind = "u_page", to = st.used_page % pages + 1 })
    end
    local later = _("NIE TERAZ")
    local later_w = Kitchen.btnW(later, 14, px(116))
    local gap = px(8)
    local rest = iw - later_w - gap
    local btns = HorizontalGroup:new { align = "center", button(later_w, bh, later, 14, false), HorizontalSpan:new { width = gap } }
    local by = fy + px(3) + px(10) + sum_h + px(8)
    local bx = x0 + pad
    self:claim(x0, by - px(4), bx + later_w + math.floor(gap / 2), y0 + area + foot_h, { kind = "u_later" })
    bx = bx + later_w + gap
    local save_w = rest
    if n > 0 then
        local shop = string.format(_("ZAPISZ + %d NA ZAKUPY"), n)
        local shop_w = math.max(Kitchen.btnW(shop, 14, 0), math.floor((rest - gap) * 14 / 36))
        save_w = rest - gap - shop_w
        table.insert(btns, button(shop_w, bh, shop, 14, false))
        table.insert(btns, HorizontalSpan:new { width = gap })
        self:claim(bx - math.floor(gap / 2), by - px(4), bx + shop_w + math.floor(gap / 2), y0 + area + foot_h,
            { kind = "u_save", shop = true })
        bx = bx + shop_w + gap
    end
    table.insert(btns, button(save_w, bh, _("ZAPISZ"), 22, true))
    self:claim(bx - math.floor(gap / 2), by - px(4), x0 + w, y0 + area + foot_h, { kind = "u_save" })
    return VerticalGroup:new { align = "left",
        header, hline(w, 3),
        HorizontalGroup:new { align = "top", cols[1], vline(area), cols[2] },
        hline(w, 3), VerticalSpan:new { width = px(10) },
        cell(w, sum_h, sum_row, pad), VerticalSpan:new { width = px(8) },
        cell(w, bh, btns, pad), VerticalSpan:new { width = px(12) },
    }
end

--- ZAPISZ: one consume per row that changed, then (with + N NA ZAKUPY) the
--- used-up ones onto the list. A row written once is never written again,
--- so ZAPISZ after a dropped connection finishes the job without doubling it.
function View:usedSave(shop)
    local c = (self.data or {}).cook
    if self.busy or type(c) ~= "table" then return end
    self.busy = true
    local st = Kitchen.cookState(c)
    local failed, shop_failed, wrote = false, false, false
    track("kuchnia", "used_save", shop and "shop" or nil)
    for _i, r in ipairs(Kitchen.usedRows(c, st)) do
        local used = Kitchen.usedPick(st, r)
        if used or r.take then
            local res, err = self.plugin:act("consume", r.id, { label = r.name, amount = (not used) and r.take or nil })
            if not res and err ~= "HTTP 404" then
                failed = true
                break
            end
            st.done_ids[r.id] = true
            wrote = true
            local cons = res and type(res.consumed) == "table" and res.consumed
            if cons then
                self.data = Kitchen.afterConsume(self.data, r.id, cons)
            elseif err == "HTTP 404" then
                self.data = Kitchen.afterConsume(self.data, r.id, nil)
            end
            if shop and used and cons and cons.finished then
                local s = self.plugin:act("shop_add", nil, { undo_id = cons.undo_id, name = r.name, label = r.name })
                if type(s) == "table" and type(s.shopping) == "table" then
                    self.data = Kitchen.markUsed(self.data, cons.undo_id, { on_list = true })
                    if s.shopping.inserted == true then self.data = Kitchen.shopDelta(self.data, r.name, 1) end
                else
                    shop_failed = true -- the row keeps its + ZAKUPY in Spiżarnia
                end
            end
        end
    end
    if failed then
        UIManager:show(InfoMessage:new { text = _("Nie zapisano wszystkiego — brak połączenia. ZAPISZ jeszcze raz dokończy.") })
    else
        st.saved = true
        self.pantry_used, self.place, self.pantry_page = nil, nil, 1
        if shop_failed then
            UIManager:show(InfoMessage:new { text = _("Nie wszystko trafiło na ZAKUPY. Dopisz w Spiżarni: + ZAKUPY.") })
        end
    end
    self:redraw()
    if wrote then UIManager:nextTick(self.refresh_cb) end
    self.acted_at = os.time()
    self.busy = false
end

--- Taps of Spiżarnia and Co zeszło; true when the tap was one of them.
function View:pantryTap(t)
    local k = t.kind
    local st = Kitchen.cook_state
    local p = type((self.data or {}).pantry) == "table" and self.data.pantry or {}
    if k == "place" then
        if t.place == self.place then return true end
        self.place, self.pantry_page = t.place, 1
    elseif k == "p_page" then
        self.pantry_page = t.to
    elseif k == "ps_pick" then
        self:pantryPick(t.which)
        return true
    elseif k == "ps_q" then
        self:pantryAsk()
        return true
    elseif k == "ps_clear" then
        self:pantrySet(t.which, nil)
        return true
    elseif k == "p_use" or k == "p_undo" or k == "p_shop" or k == "p_shop_undo" then
        self:pantryAct(t)
        return true
    elseif k == "shopping" then
        local items = {}
        for _i, s in ipairs(type(p.shopping) == "table" and p.shopping or {}) do
            items[#items + 1] = { text = Kitchen.str(s), inert = true }
        end
        if #items == 0 then items[1] = { text = _("Lista jest pusta."), inert = true } end
        self.plugin:showList(_("ZAKUPY"), items)
        return true
    elseif k == "used_list" then
        local items = {}
        for _i, u in ipairs(type(p.consumed) == "table" and p.consumed or {}) do
            local text = Kitchen.str(u.at) .. "  " .. lowerKey(Kitchen.str(u.name))
            if u.partial then text = text .. _(" · było ") .. Kitchen.str(u.amount) end
            items[#items + 1] = { text = text, inert = true }
        end
        self.plugin:showList(_("ZUŻYTE DZIŚ"), items)
        return true
    elseif k == "u_pick" and st and st.pick then
        st.pick[t.id] = t.used
    elseif k == "u_page" and st then
        st.used_page = t.to
    elseif k == "u_later" then
        self.pantry_used = nil
        self:toZadania()
    elseif k == "u_close" then
        self.screen, self.pantry_used = "cook", nil
    elseif k == "u_save" then
        self:usedSave(t.shop)
        return true
    else
        return false
    end
    self:redraw()
    return true
end

-- ---- E4 Plan posiłków (Tasksss 1250): today on the left, the other days on
-- the right, ‹ › for other weeks (online only). No clock (Q54): "OBIAD · 35 min".

Kitchen.DAY_SHORT = { ["PONIEDZIAŁEK"] = "pon", ["WTOREK"] = "wt", ["ŚRODA"] = "śr", ["CZWARTEK"] = "czw",
    ["PIĄTEK"] = "pt", ["SOBOTA"] = "sob", ["NIEDZIELA"] = "nd" }

--- "2026-11-14" ± n days. Noon, so a DST night never skips or repeats a date.
function Kitchen.addDays(iso, n)
    local y, m, d = Kitchen.str(iso):match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
    if not y then return nil end
    return os.date("%Y-%m-%d", os.time { year = tonumber(y), month = tonumber(m), day = tonumber(d) + n, hour = 12 })
end

--- The meal a day is about: obiad, else the first with a recipe, else the first.
function Kitchen.mainMeal(day)
    local meals = type(day.meals) == "table" and day.meals or {}
    local first
    for _i, m in ipairs(meals) do
        if m.meal == "obiad" then return m end
        if not first and m.recipe_id then first = m end
    end
    return first or meals[1]
end

--- "OBIAD · 35 min"
function Kitchen.mealHead(m)
    local s = ReadingOS.plUpper(Kitchen.str(m.label))
    if (tonumber(m.minutes) or 0) > 0 then s = s .. " · " .. tostring(m.minutes) .. " min" end
    return s
end

--- The week on screen: one fetched with ‹ ›, else the payload's own.
function View:plan()
    local p = self.week or (self.data or {}).plan
    if type(p) ~= "table" or type(p.days) ~= "table" or #p.days == 0 then return nil end
    return p
end

--- The day on the left: the tapped one, else today, else the week's first
--- (a refresh past midnight or another week drops a tapped date).
function View:planDay(p)
    local today
    for _i, day in ipairs(p.days) do
        if self.plan_day and day.date == self.plan_day then return day end
        if day.today == true then today = day end
    end
    return today or p.days[1]
end

--- "Plan posiłków  13–19 listopada · stan na 14:30"   ‹  ›  ⟳
function View:planHeader(x0, y0, w, p)
    local h, pad, gap, bw = px(54), px(14), px(8), px(46)
    local status = Kitchen.status(self, self.week and self.week_at or nil)
    if Kitchen.str(p.range) ~= "" then status = p.range .. " · " .. status end
    local left_w = w - pad - 4 * bw - 3 * gap - pad
    local title = ktext(_("Plan posiłków"), 22, true, left_w - pad)
    local left = HorizontalGroup:new { align = "center", title, HorizontalSpan:new { width = px(12) },
        ktext(status, 14, false, math.max(1, left_w - pad - title:getSize().w - px(12))) }
    local bx, half = x0 + left_w, math.floor(gap / 2)
    self:claim(x0, y0, bx, y0 + h, { kind = "settings" })
    self:claim(bx, y0, bx + bw + half, y0 + h, { kind = "p_week", delta = -7 })
    self:claim(bx + bw + half, y0, bx + 2 * bw + gap + half, y0 + h, { kind = "p_week", delta = 7 })
    self:claim(bx + 2 * bw + gap + half, y0, bx + 3 * bw + 2 * gap + half, y0 + h, { kind = "settings" })
    self:claim(bx + 3 * bw + 2 * gap + half, y0, x0 + w, y0 + h, { kind = "refresh" })
    return HorizontalGroup:new { align = "center",
        cell(left_w, h, left, pad),
        button(bw, px(44), "‹", 18, false), HorizontalSpan:new { width = gap },
        button(bw, px(44), "›", 18, false), HorizontalSpan:new { width = gap },
        Kitchen.settingsBtn(), HorizontalSpan:new { width = gap },
        Kitchen.refreshBtn(),
    }, h
end

--- The black card: "OBIAD · 35 min", the title, what is missing, GOTUJ ›
--- (today's own recipe only — Q74: another day shows, it does not cook).
function View:planCard(x0, y0, w, day, m)
    local d = self.data or {}
    local margin, pad = px(10), px(12)
    local iw = w - 2 * (margin + pad)
    local meta
    local cook = type(d.cook) == "table" and d.cook or nil
    local here = day.today == true and cook and m.recipe_id and m.recipe_id == cook.id and not self.week
    if here then
        local missing = {}
        for _i, ing in ipairs(type(cook.ingredients) == "table" and cook.ingredients or {}) do
            if ing.have == false then missing[#missing + 1] = lowerKey(Kitchen.str(ing.name)) end
        end
        meta = #missing > 0 and (_("brak: ") .. table.concat(missing, ", ")) or _("wszystko w spiżarni")
    elseif m.recipe_id then
        local n = tonumber(m.missing) or 0
        meta = n > 0 and (_("brak ") .. n) or _("wszystko w spiżarni")
    end
    local g = VerticalGroup:new { align = "left",
        ktext(Kitchen.mealHead(m), 12, true, iw, true),
        ktext(Kitchen.str(m.text), 22, true, iw, true) }
    if meta then table.insert(g, ktext(meta, 14, false, iw, true)) end
    if here then
        local top = g:getSize().h
        table.insert(g, VerticalSpan:new { width = px(10) })
        table.insert(g, button(iw, px(50), _("GOTUJ ›"), 14, false))
        local by = y0 + margin + pad + top + px(10)
        self:claim(x0, y0, x0 + w, by + px(50) + pad + margin, { kind = "cook" })
    end
    return FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, radius = px(8), padding = pad, margin = margin,
        width = w, g,
    }
end

--- One meal line: "KOLACJA · 20 min" over what it is, struck once it is over.
function Kitchen.planRow(m, w, h)
    local tw = w - 2 * px(14)
    local text = ktext(Kitchen.str(m.text), 14, false, tw)
    if m.over == true then text = Kitchen.strike(text) end
    return VerticalGroup:new { align = "left",
        cell(w, h - px(1), VerticalGroup:new { align = "left", ktext(Kitchen.mealHead(m), 12, true, tw), text }, px(14)),
        hline(w) }
end

--- DZIŚ · PIĄTEK 13 (or "‹ DZIŚ · NIEDZIELA 15"), the meals, the notes.
function View:planLeft(x0, y0, w, h, day)
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local label = Kitchen.str(day.day) .. " " .. Kitchen.str(day.num)
    local g = VerticalGroup:new { align = "left" }
    if day.today == true then
        table.insert(g, band(w, _("DZIŚ · ") .. label))
    else
        table.insert(g, band(w, _("‹ DZIŚ  ·  ") .. label))
        self:claim(x0, y0, x0 + w, y0 + zpx(24), { kind = "plan_today" })
    end
    local y, bottom = y0 + zpx(24), y0 + h
    local meals = type(day.meals) == "table" and day.meals or {}
    local main = Kitchen.mainMeal(day)
    local row_h = zpx(50)
    local more_h = ktext("x", 12, true):getSize().h + px(8)
    local left_out, notes = {}, {}
    for i, m in ipairs(meals) do
        local n_hit = #self.hit
        local item = m == main and self:planCard(x0, y, w, day, m) or Kitchen.planRow(m, w, row_h)
        local ih = m == main and item:getSize().h or row_h
        local room = bottom - y - (i < #meals and more_h or 0)
        if #left_out == 0 and ih <= room then
            table.insert(g, item)
            -- 2.19.1 (Tasksss 1351): a planned meal opens its recipe, as in PRZEPISY. Claimed AFTER the card's own
            -- GOTUJ claim (first hit wins), so today's cooked meal keeps going to the cook screen.
            if m.recipe_id then self:claim(x0, y, x0 + w, y + ih, { kind = "recipe", id = m.recipe_id }) end
            y = y + ih
        else
            for j = #self.hit, n_hit + 1, -1 do self.hit[j] = nil end -- a card left out leaves no GOTUJ behind
            left_out[#left_out + 1] = lowerKey(Kitchen.str(m.label))
        end
        if Kitchen.str(m.note) ~= "" then notes[#notes + 1] = lowerKey(Kitchen.str(m.label)) .. ": " .. m.note end
    end
    if #meals == 0 then
        table.insert(g, cell(w, row_h, ktext(_("Nic w planie."), 14, false, w - 2 * px(14)), px(14)))
        y = y + row_h
    end
    local tw = w - 2 * px(14)
    if #left_out > 0 then
        table.insert(g, cell(w, more_h, ktext(_("też: ") .. table.concat(left_out, ", "), 12, true, tw), px(14)))
    elseif #notes > 0 then
        local room = bottom - y - px(16)
        local text = table.concat(notes, "\n")
        local box = TextBoxWidget:new { text = text, face = kface(14), width = tw }
        if box:getSize().h > room then
            box = room >= ktext("x", 14):getSize().h and TextBoxWidget:new { text = text, face = kface(14), width = tw,
                height = room, height_adjust = true, height_overflow_show_ellipsis = true } or nil
        end
        if box then
            table.insert(g, VerticalSpan:new { width = px(8) })
            table.insert(g, cell(w, box:getSize().h, box, px(14)))
        end
    end
    return FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = w, height = h, g }
end

--- NASTĘPNE DNI: "sob 14  Pierogi ruskie / kolacja: sałatka grecka · brak 2  ›".
function View:planRight(x0, y0, w, h, p, shown)
    local rows = {}
    for _i, day in ipairs(p.days) do
        if day ~= shown then rows[#rows + 1] = day end
    end
    local row_h = zpx(58)
    local dw = ktext("czw 30", 14, true):getSize().w + px(10)
    local tw = w - 2 * px(14) - dw - px(24)
    local y = y0 + zpx(24)
    local function dayRow(day)
        local main = Kitchen.mainMeal(day)
        local rest = {}
        for _i, m in ipairs(type(day.meals) == "table" and day.meals or {}) do
            if m ~= main then rest[#rest + 1] = lowerKey(Kitchen.str(m.label)) .. ": " .. Kitchen.str(m.text) end
        end
        local note = table.concat(rest, " · ")
        if (tonumber(day.missing) or 0) > 0 then note = note ~= "" and (note .. _(" · brak ") .. day.missing) or (_("brak ") .. day.missing) end
        local short = day.today == true and _("DZIŚ")
            or ((Kitchen.DAY_SHORT[Kitchen.str(day.day)] or lowerKey(Kitchen.str(day.day))) .. " " .. Kitchen.str(day.num))
        local text = VerticalGroup:new { align = "left",
            main and ktext(Kitchen.str(main.text), 18, true, tw) or ktext(_("nic w planie"), 14, false, tw) }
        if note ~= "" then table.insert(text, ktext(note, 12, false, tw)) end
        self:claim(x0, y, x0 + w, y + row_h, { kind = "plan_day", date = day.date })
        y = y + row_h
        return VerticalGroup:new { align = "left",
            cell(w, row_h - px(1), HorizontalGroup:new { align = "center",
                cell(dw, row_h - px(1), ktext(short, 14, true, dw), 0),
                cell(tw, row_h - px(1), text, 0),
                cell(px(24), row_h - px(1), ktext("›", 18, true), 0, true),
            }, px(14)),
            hline(w) }
    end
    local list = self:column(x0, y, w, rows, row_h, h - zpx(24), "plan_page", dayRow)
    return FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = w, height = h,
        VerticalGroup:new { align = "left", band(w, shown.today == true and _("NASTĘPNE DNI") or _("INNE DNI")), list } }
end

--- BRAKUJE NA TEN TYDZIEŃ · 3                                   ZAKUPY ›
function View:planFooter(x0, y0, w, h, p)
    local n = tonumber(p.missing_week) or 0
    local last = p.days[#p.days] or {}
    local left = ""
    if n > 0 then
        left = _("BRAKUJE NA TEN TYDZIEŃ · ") .. n
    elseif Kitchen.str(last.date) >= os.date("%Y-%m-%d") then
        left = _("NA TEN TYDZIEŃ JEST WSZYSTKO")
    end
    local right = _("ZAKUPY ›")
    local right_w = ktext(right, 14, true):getSize().w
    self:claim(x0, y0, x0 + w, y0 + h, { kind = "shopping" })
    return HorizontalGroup:new { align = "center",
        cell(w - right_w - px(14), h, ktext(left, 14, true, w - right_w - 3 * px(14)), px(14)),
        ktext(right, 14, true) }
end

-- ---- 2.19 PRZEPISY: every Foood recipe, tap = cook it (even off-plan)

--- Black band over a recipe's Gotuj: ‹ PRZEPISY (or ‹ PLAN when opened from the plan) back, PRZEPIS marker.
function View:recipeStrip(x0, y0, w)
    local h = zpx(40)
    local right = _("PRZEPIS")
    local right_w = ktext(right, 14, true):getSize().w
    self:claim(x0, y0, x0 + w - right_w - 2 * px(14), y0 + h, { kind = "r_back" })
    return FrameContainer:new {
        background = Blitbuffer.COLOR_BLACK, bordersize = 0, padding = 0, margin = 0, width = w, height = h,
        HorizontalGroup:new { align = "center",
            cell(w - right_w - px(14), h, ktext("‹ " .. (self.recipe_from == "plan" and _("PLAN") or _("PRZEPISY")), 14, true, w - right_w - 3 * px(14), true), px(14)),
            ktext(right, 14, true, nil, true),
        },
    }, h
end

--- The recipe list lives on today's payload, also while a recipe is open.
function View:recipeList()
    local d = self.today_data or self.data or {}
    return type(d.recipes) == "table" and d.recipes or nil
end

--- The list as SZUKAJ narrows it: case and Polish letters ignored, on the
--- Kindle itself (the whole list is already here, so it works offline).
function View:recipeMatches(list)
    if not self.rq or not list then return list end
    local q, out = Kitchen.fold(self.rq), {}
    for _i, r in ipairs(list) do
        if Kitchen.fold(r.title):find(q, 1, true) then out[#out + 1] = r end
    end
    return out
end

function View:recipeAsk()
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new {
        title = _("Szukaj przepisu"),
        input = self.rq or "",
        buttons = { {
            { text = _("Anuluj"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("SZUKAJ"), is_enter_default = true, callback = function()
                local q = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                UIManager:close(dialog)
                self.rq, self.recipe_page = q ~= "" and q or nil, 1
                track("kuchnia", "recipe_search")
                self:redraw()
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function View:buildRecipes(x0, w, H)
    local strip, sh = self:nowStrip(x0, 0, w)
    local all = self:recipeList()
    local list = self:recipeMatches(all)
    local h, pad, gap, bw = px(54), px(14), px(8), px(46)
    local left_w = w - pad - 2 * bw - gap - pad
    local count = list and #list or 0
    local of = (self.rq and all) and (" z " .. #all) or ""
    local title = ktext(_("Przepisy") .. (list and (" · " .. count .. of) or ""), 22, true, left_w - pad)
    local status = ktext(Kitchen.status(self), 14, false, math.max(1, left_w - pad - title:getSize().w - px(12)))
    local bx = x0 + left_w
    self:claim(x0, sh, bx + bw + math.floor(gap / 2), sh + h, { kind = "settings" })
    self:claim(bx + bw + math.floor(gap / 2), sh, x0 + w, sh + h, { kind = "refresh" })
    local header = HorizontalGroup:new { align = "center",
        cell(left_w, h, HorizontalGroup:new { align = "center", title, HorizontalSpan:new { width = px(12) }, status }, pad),
        Kitchen.settingsBtn(), HorizontalSpan:new { width = gap }, Kitchen.refreshBtn() }
    local top = sh + h + px(3)
    local foot_h = px(58) -- holds the 44 px ‹ › buttons at every A± step, as Spiżarnia's footer
    if not all or #all == 0 then
        local note = all and _("Brak przepisów w Foood.") or _("Zaktualizuj serwer Hooome, żeby zobaczyć przepisy.")
        return VerticalGroup:new { align = "left", strip, header, hline(w, 3),
            cell(w, H - top, ktext(note, 18, true, w - 2 * pad), 0, true) }
    end
    -- SZUKAJ, then „żurek” ✕ — the row Spiżarnia has (Q78)
    local chips = { { _("SZUKAJ"), self.rq ~= nil, { kind = "r_q" } } }
    if self.rq then chips[2] = { "„" .. self.rq .. "” ✕", false, { kind = "r_clear" } } end
    local search, srh = self:chipRow(x0, top, w, chips)
    top = top + srh
    local ch = H - top - foot_h
    if #list == 0 then
        return VerticalGroup:new { align = "left", strip, header, hline(w, 3), search,
            cell(w, H - top, ktext(string.format(_("Nic nie pasuje do „%s”."), self.rq), 18, true, w - 2 * pad), 0, true) }
    end
    local row_h = math.max(zpx(56), MIN_TAP + px(2))
    local per = math.max(1, math.floor(ch / row_h))
    local pages = math.max(1, math.ceil(#list / per))
    local page = math.max(1, math.min(self.recipe_page or 1, pages))
    self.recipe_page = page
    local rows = VerticalGroup:new { align = "left" }
    for i = (page - 1) * per + 1, math.min(#list, page * per) do
        local r = list[i]
        local mins = tonumber(r.minutes)
        local meta = mins and (mins .. " min") or ""
        local mt = ktext(meta, 14, true)
        local mw = meta ~= "" and mt:getSize().w or 0
        local y = top + (i - (page - 1) * per - 1) * row_h
        table.insert(rows, VerticalGroup:new { align = "left",
            HorizontalGroup:new { align = "center",
                cell(w - mw - 2 * pad, row_h - px(1), ktext(Kitchen.str(r.title), 18, true, w - mw - 3 * pad), pad),
                cell(mw + pad, row_h - px(1), mt, 0) },
            hline(w) })
        self:claim(x0, y, x0 + w, y + row_h, { kind = "recipe", id = r.id })
    end
    local used = math.min(#list - (page - 1) * per, per) * row_h
    local fy = top + ch
    local pg = pages > 1 and string.format(_("strona %d z %d"), page, pages) or ""
    local nav_w = pages > 1 and (2 * px(60) + px(8)) or 0
    local frow = HorizontalGroup:new { align = "center",
        cell(w - 2 * pad - nav_w - (nav_w > 0 and px(12) or 0), foot_h, ktext(pg, 12, false, w), 0) }
    if pages > 1 then
        table.insert(frow, HorizontalSpan:new { width = px(12) })
        table.insert(frow, button(px(60), px(44), "‹", 18, false))
        table.insert(frow, HorizontalSpan:new { width = px(8) })
        table.insert(frow, button(px(60), px(44), "›", 18, true))
        local nx = x0 + w - pad - nav_w
        local mid = nx + px(60) + math.floor(px(8) / 2)
        self:claim(nx - math.floor(px(12) / 2), fy, mid, fy + foot_h, { kind = "r_page", to = (page - 2) % pages + 1 })
        self:claim(mid, fy, x0 + w, fy + foot_h, { kind = "r_page", to = page % pages + 1 })
    end
    -- not unpack(head): mid-list it keeps ONE value, and the header + rule vanished while the claims still counted them (2.19.0 live: › dead)
    return VerticalGroup:new { align = "left", strip, header, hline(w, 3), search, rows,
        VerticalSpan:new { width = ch - used }, cell(w, foot_h, frow, pad) }
end

--- Back to today's cook/meal/pantry. `quiet` = the caller refetches anyway.
function View:leaveRecipe(quiet)
    if not self.recipe_mode then return end
    local acted = self.acted_at ~= self.recipe_acted0
    self.data, self.today_data, self.recipe_mode, self.recipe_acted0 = self.today_data or self.data, nil, nil, nil
    self.recipe_from = nil
    if acted and not quiet then self:refresh() end -- ZUŻYTE/ticks changed the pantry: today's copy is stale
end

function View:openRecipe(id)
    local data = Kitchen.fetch(nil, Kitchen.query { { "cook", id } }) -- a search path: never cached
    if type(data) ~= "table" or type(data.cook) ~= "table" then
        UIManager:show(InfoMessage:new { text = _("Brak połączenia — przepis otworzysz po odświeżeniu."), timeout = 4 })
        return true
    end
    local today = self.today_data or self.data or {}
    local merged = {}
    for k, v in pairs(today) do merged[k] = v end
    merged.cook, merged.meal, merged.pantry = data.cook, data.meal, data.pantry
    if not self.today_data then self.today_data, self.recipe_acted0 = today, self.acted_at end
    if self.screen == "plan" or self.screen == "recipes" then self.recipe_from = self.screen end -- where ‹ goes back to (Q266)
    self.data, self.recipe_mode, self.screen, self.pantry_used = merged, true, "cook", nil
    track("kuchnia", "recipe", tostring(id))
    self:redraw()
    return true
end

function View:recipesTap(t)
    local k = t.kind
    if k == "r_page" then
        self.recipe_page = t.to
    elseif k == "r_q" then
        self:recipeAsk()
        return true
    elseif k == "r_clear" then
        self.rq, self.recipe_page = nil, 1
    elseif k == "recipe" then
        return self:openRecipe(t.id)
    elseif k == "r_back" then
        local back = self.recipe_from == "plan" and "plan" or "recipes"
        self:leaveRecipe()
        self.screen = back
    else
        return false
    end
    self:redraw()
    return true
end

function View:buildPlan(x0, w, H)
    local strip, sh = self:nowStrip(x0, 0, w)
    local p = self:plan()
    local header, hh = self:planHeader(x0, sh, w, p or {})
    if not p then
        return VerticalGroup:new { align = "left", strip, header, hline(w, 3),
            cell(w, H - sh - hh - px(3), ktext(_("Brak planu posiłków."), 18, true, w - 2 * px(14)), 0, true) }
    end
    local day = self:planDay(p)
    local foot_h = zpx(46)
    local top = sh + hh
    local ch = H - top - 2 * px(3) - foot_h
    local y0 = top + px(3)
    local lw = math.floor((w - px(3)) * 44 / 100) -- 296 of 724 drawn, the rail aside
    local rw = w - px(3) - lw
    return VerticalGroup:new { align = "left", strip, header, hline(w, 3),
        HorizontalGroup:new { align = "top",
            self:planLeft(x0, y0, lw, ch, day),
            vline(ch),
            self:planRight(x0 + lw + px(3), y0, rw, ch, p, day) },
        hline(w, 3),
        self:planFooter(x0, y0 + ch + px(3), w, foot_h, p) }
end

--- ‹ › : the default week needs no fetch; any other is online only, and the
--- server's own clamp (8 weeks either way, else today) means "no further".
function View:planWeek(delta)
    local p = self:plan()
    local to = p and Kitchen.addDays(p.from, delta)
    if not to then return true end
    local base = (self.data or {}).plan
    if type(base) == "table" and base.from == to then
        self.week, self.week_at = nil, nil
    else
        local data = Kitchen.fetch(to)
        local wk = type(data) == "table" and data.plan
        if type(wk) ~= "table" or type(wk.days) ~= "table" then
            UIManager:show(InfoMessage:new { text = _("Inne tygodnie tylko z siecią."), timeout = 3 })
            return true
        end
        if wk.from ~= to then
            UIManager:show(InfoMessage:new { text = _("Dalej plan nie sięga: 8 tygodni w przód i wstecz."), timeout = 3 })
            return true
        end
        self.week, self.week_at = wk, os.time()
    end
    track("kuchnia", "week", to)
    self.plan_day, self.plan_page = nil, 1
    self:redraw()
    return true
end

function View:planTap(t)
    local k = t.kind
    if k == "p_week" then return self:planWeek(t.delta) end
    if k == "plan_day" then
        self.plan_day = t.date
    elseif k == "plan_today" then
        self.plan_day, self.plan_page, self.week, self.week_at = nil, 1, nil, nil
    else
        return false
    end
    self:redraw()
    return true
end

-- ---- D1 Odświeżanie (Q78–Q80): landscape, two columns beside the rail.
-- Left: state, ODŚWIEŻ TERAZ, SAMO SIĘ ODŚWIEŻA, CO ILE, light in quiet.
-- Right: up to three quiet windows, each on two lines (days ›  ✕ / − od + do − do +).

--- A WŁ | WYŁ pair (or any row of choices) across `w`; the picked one black.
function View:choices(x0, y0, w, h, items, pick, mk)
    local gap = px(6)
    local bw = math.floor((w - (#items - 1) * gap) / #items)
    local row = HorizontalGroup:new { align = "center" }
    local x = x0
    for i, it in ipairs(items) do
        if i > 1 then table.insert(row, HorizontalSpan:new { width = gap }) end
        table.insert(row, button(bw, h - px(8), it.label, 14, it.value == pick))
        self:claim(x, y0, x + bw, y0 + h, mk(it.value))
        x = x + bw + gap
    end
    return cell(w, h, row, 0)
end

-- ---- Ustawienia (Q212): one builder for KUCHNIA and for the full-screen
-- opener (home, TERAZ). Four tabs under the header; the tab you open on is
-- ODŚWIEŻANIE. It lays itself out for how the Kindle is held: wider than tall
-- = two columns, else one. A tab's content is a list of blocks flowed into the
-- columns; what does not fit goes to a next page (‹ n/m ›), so no control is
-- ever off the screen at any A± step.
Kitchen.STABS = {
    { key = "screen", label = "EKRAN" }, { key = "refresh", label = "ODŚWIEŻANIE" },
    { key = "show", label = "POKAZUJ" }, { key = "other", label = "INNE" },
}

--- A button that cannot be tapped (A− at the minimum): same shape, grey.
local function offButton(w, h, label, n)
    return FrameContainer:new { bordersize = px(3), radius = px(8), padding = 0, margin = 0,
        width = w, height = h, color = Blitbuffer.COLOR_GRAY_9,
        cell(w - 2 * px(3), h - 2 * px(3), TextWidget:new { text = label, face = kface(n), bold = true,
            fgcolor = Blitbuffer.COLOR_GRAY_9 }, 0, true) }
end

function Kitchen.settingsBuild(host, x0, w, H)
    local cfg = Kitchen.cfg()
    local plugin = host.plugin
    local pad = px(14)
    local ncols = w > H and 2 or 1
    host.ncols = ncols
    local sep = ncols == 2 and px(3) or 0
    -- sideways the left column keeps its drawn 280 and the right one the rest,
    -- as KUCHNIA's refresh screen always had it (the CISZA rows need the width)
    local colws = ncols == 2 and { px(280), w - sep - px(280) } or { w }
    local bh, ch = zpx(24), zpx(56)
    local tab = host.stab or "refresh"

    -- ---- header + tab strip
    local hh, xw = px(56), px(48)
    local head = VerticalGroup:new { align = "left",
        HorizontalGroup:new { align = "center",
            cell(w - xw - pad, hh - px(3), ktext(_("Ustawienia"), 22, true, w - xw - 2 * pad), pad),
            FrameContainer:new { bordersize = px(3), radius = px(8), padding = 0, margin = 0, width = xw, height = xw,
                cell(xw - 2 * px(3), xw - 2 * px(3), icon("k_x", px(20)), 0, true) },
        },
        hline(w, 3) }
    host:claim(x0 + w - xw - pad, 0, x0 + w, hh, { kind = "s_close" })
    local th = math.max(zpx(40), px(36))
    local tgap = px(6)
    local tw = math.floor((w - 2 * pad - (#Kitchen.STABS - 1) * tgap) / #Kitchen.STABS)
    local strip = HorizontalGroup:new { align = "center" }
    local sx = x0 + pad
    for i, st in ipairs(Kitchen.STABS) do
        if i > 1 then table.insert(strip, HorizontalSpan:new { width = tgap }) end
        table.insert(strip, button(tw, th - px(6), _(st.label), 12, st.key == tab))
        host:claim(sx, hh, sx + tw + (i < #Kitchen.STABS and tgap or 0), hh + th, { kind = "s_tab", tab = st.key })
        sx = sx + tw + tgap
    end
    local top = hh + th

    -- ---- blocks: { h, draw(x, y, w) -> widget of that width and height, newcol }
    local function onoff(label, pick, mk)
        return { h = bh + ch, draw = function(x, y, bw)
            return VerticalGroup:new { align = "left", band(bw, label),
                cell(bw, ch, host:choices(x + pad, y + bh, bw - 2 * pad, ch,
                    { { label = _("WŁ"), value = true }, { label = _("WYŁ"), value = false } }, pick, mk), pad) }
        end }
    end
    local function toggle(label, key, pick)
        return onoff(label, pick and true or false, function(v) return { kind = "s_toggle", key = key, on = v } end)
    end
    --- band + [−] value [+]; `mk(delta)` makes the target, nil = not tappable
    local function stepper(label, text, mk_minus, mk_plus, icon_name)
        return { h = bh + ch, draw = function(x, y, bw)
            local bwid, gap = px(90), px(6)
            local iw = bw - 2 * pad
            local mid = iw - 2 * bwid - 2 * gap
            local function one(label_, mk, bx)
                if mk then
                    host:claim(bx, y + bh, bx + bwid, y + bh + ch, mk)
                    return button(bwid, ch - px(8), label_, 18, false)
                end
                return offButton(bwid, ch - px(8), label_, 18)
            end
            local row = HorizontalGroup:new { align = "center",
                one("−", mk_minus, x + pad), HorizontalSpan:new { width = gap },
                cell(mid, ch, ktext(text, 18, true, mid), 0, true), HorizontalSpan:new { width = gap },
                one("+", mk_plus, x + pad + bwid + gap + mid + gap) }
            return VerticalGroup:new { align = "left", band(bw, label), cell(bw, ch, row, pad) }
        end }
    end
    local function action(label, target, black, h)
        return { h = h or zpx(64), draw = function(x, y, bw)
            local bh2 = (h or zpx(64)) - px(10)
            host:claim(x, y, x + bw, y + (h or zpx(64)), target)
            return cell(bw, h or zpx(64), black and FrameContainer:new {
                background = Blitbuffer.COLOR_BLACK, bordersize = 0, radius = px(8), padding = 0, margin = 0,
                width = bw - 2 * pad, height = bh2,
                cell(bw - 2 * pad, bh2, ktext(label, 18, true, bw - 2 * pad - px(16), true), 0, true) }
                or button(bw - 2 * pad, bh2, label, 14, false), pad)
        end }
    end
    local function lines(list, n, h)
        return { h = h or zpx(60), draw = function(_x, _y, bw)
            local g = VerticalGroup:new { align = "left" }
            for i, l in ipairs(list) do
                table.insert(g, ktext(l, i == 1 and 22 or n or 12, i == 1, bw - 2 * pad))
            end
            return cell(bw, h or zpx(60), g, pad)
        end }
    end

    local blocks = {}
    local function add(b) blocks[#blocks + 1] = b end

    if tab == "screen" then
        local step = Kitchen.fontStep()
        add(stepper(_("TEKST · A−  A+"), tostring(step > 0 and ("+" .. step) or step),
            step > Kitchen.ZOOM_MIN and { kind = "s_zoom", delta = -1 } or nil,
            step < Kitchen.ZOOM_MAX and { kind = "s_zoom", delta = 1 } or nil))
        local level = plugin.lightLevel and plugin:lightLevel()
        if level then
            local max = plugin.lightMax and plugin:lightMax()
            add(stepper(_("PODŚWIETLENIE"), level <= 0 and _("WYŁ") or tostring(level),
                level > 0 and { kind = "s_sun", delta = -LIGHT_STEP } or nil,
                not (max and level >= max) and { kind = "s_sun", delta = LIGHT_STEP } or nil))
        end
        add(toggle(_("PODŚWIETLENIE W CISZY"), "readingos_kitchen_quiet_light", cfg.light_on))
    elseif tab == "refresh" then
        local shown = host.offline and host.saved_at or (not host.offline and host.fetched_at) or nil
        local line2 = Kitchen.status(host):gsub("^[^·]*· ?", "")
        if cfg.auto and line2:find(_("następne"), 1, true) == 1 then
            line2 = string.format(_("co %d min · "), cfg.every) .. line2
        end
        add(lines({ shown and (_("Stan na ") .. Kitchen.clock(shown)) or _("Odświeżanie"), line2 }, 12, zpx(60)))
        add(action(_("ODŚWIEŻ TERAZ"), { kind = "s_refresh" }, true))
        add(toggle(_("SAMO SIĘ ODŚWIEŻA"), "readingos_kitchen_auto", cfg.auto))
        local every = {}
        for _i, n in ipairs(Quiet.EVERY) do every[#every + 1] = { label = tostring(n), value = n } end
        add({ h = bh + ch, draw = function(x, y, bw)
            return VerticalGroup:new { align = "left", band(bw, _("CO ILE · MIN")),
                cell(bw, ch, host:choices(x + pad, y + bh, bw - 2 * pad, ch, every, cfg.every,
                    function(v) return { kind = "s_every", n = v } end), pad) }
        end })
        add({ h = bh, newcol = true, draw = function(_x, _y, bw)
            return band(bw, _("CISZA · W TYCH GODZINACH NIE ODŚWIEŻA"))
        end })
        local lh = math.max(zpx(46), px(40)) -- 18 pt times have a floor too
        local bth = lh - px(8)
        local tbw, sw = Kitchen.btnW("22:30", 18, px(64)), px(34)
        local do_w = ktext(_("do"), 14, true):getSize().w + 2 * px(8)
        for i, win in ipairs(cfg.windows) do
            local days = (Quiet.DAY_LABEL[win.days] or "") .. " ›"
            local dw = Kitchen.btnW(days, 12, px(110))
            local xbtn = px(44)
            -- all on one line when the column is wide enough (upright), else two
            local one = dw + 2 * (2 * sw + tbw) + do_w + xbtn + px(12) <= colws[ncols] - 2 * pad
            add({ h = one and lh or 2 * lh, draw = function(x, y, bw)
                local iw = bw - 2 * pad
                local fx = x + pad
                local function field(row, key, value, fy)
                    local other = key == "from" and win.to or win.from
                    local cx = fx
                    for _j, part in ipairs { { "−", -30 }, { "t" }, { "+", 30 } } do
                        if part[1] == "t" then
                            table.insert(row, button(tbw, bth, Quiet.hm(value), 18, true))
                            cx = cx + tbw
                        else
                            table.insert(row, button(sw, bth, part[1], 18, false))
                            if Quiet.step(value, part[2], other) ~= value then
                                host:claim(cx, fy, cx + sw, fy + lh, { kind = "s_time", i = i, key = key, delta = part[2] })
                            end
                            cx = cx + sw
                        end
                    end
                    return cx
                end
                local function dayBtn(row, dy)
                    table.insert(row, button(dw, bth, days, 12, false))
                    host:claim(x + pad, dy, x + pad + dw, dy + lh, { kind = "s_days", i = i })
                end
                local function delBtn(dy)
                    host:claim(x + bw - pad - xbtn, dy, x + bw, dy + lh, { kind = "s_del", i = i })
                    return cell(xbtn, bth, icon("k_x", px(18)), 0, true)
                end
                if one then
                    local row = HorizontalGroup:new { align = "center" }
                    dayBtn(row, y)
                    fx = x + pad + dw + px(6)
                    table.insert(row, HorizontalSpan:new { width = px(6) })
                    fx = field(row, "from", win.from, y)
                    table.insert(row, cell(do_w, bth, ktext(_("do"), 14, true), 0, true))
                    fx = fx + do_w
                    field(row, "to", win.to, y)
                    table.insert(row, HorizontalSpan:new { width = math.max(0, iw - (fx - x - pad) - (2 * sw + tbw) - xbtn) })
                    table.insert(row, delBtn(y))
                    return VerticalGroup:new { align = "left", cell(bw, lh - px(1), row, pad), hline(bw) }
                end
                local r1 = HorizontalGroup:new { align = "center" }
                dayBtn(r1, y)
                table.insert(r1, HorizontalSpan:new { width = iw - dw - xbtn })
                table.insert(r1, delBtn(y))
                local r2 = HorizontalGroup:new { align = "center" }
                fx = field(r2, "from", win.from, y + lh)
                table.insert(r2, cell(do_w, bth, ktext(_("do"), 14, true), 0, true))
                fx = fx + do_w
                field(r2, "to", win.to, y + lh)
                return VerticalGroup:new { align = "left", cell(bw, lh, r1, pad), cell(bw, lh - px(1), r2, pad), hline(bw) }
            end })
        end
        if #cfg.windows == 0 then
            add({ h = 2 * lh, draw = function(_x, _y, bw)
                return cell(bw, 2 * lh, ktext(_("Brak — odświeża też w nocy."), 14, false, bw - 2 * pad), pad)
            end })
        end
        local full = #cfg.windows >= Quiet.MAX
        local addl = _("+ DODAJ OKNO")
        local aw = Kitchen.btnW(addl, 14, 0)
        local add_h = zpx(56)
        add({ h = add_h, draw = function(x, y, bw)
            local hint = full and _("najwyżej 3 okna") or _("krok 30 min · bez klawiatury")
            if not full then host:claim(x + pad, y, x + pad + aw, y + add_h, { kind = "s_add" }) end
            return cell(bw, add_h, HorizontalGroup:new { align = "center",
                full and offButton(aw, add_h - px(10), addl, 14) or button(aw, add_h - px(10), addl, 14, false),
                HorizontalSpan:new { width = px(12) },
                ktext(hint, 12, false, math.max(1, bw - 2 * pad - aw - px(12))) }, pad)
        end })
        local nl = { _("ODŚWIEŻ TERAZ działa zawsze —"), _("także w ciszy i przy wyłączonym.") }
        local _qs, qe = Quiet.span(cfg.windows, os.time())
        local ends = qe or (function()
            local st = Quiet.nextStart(cfg.windows, os.time())
            local _s2, e2 = st and Quiet.span(cfg.windows, st)
            return e2
        end)()
        if not cfg.auto then
            nl[3] = _("WYŁ: ekran zmienia się tylko po ODŚWIEŻ TERAZ.")
        elseif ends then
            nl[3] = _("Po ciszy ekran odświeża się sam o ") .. Kitchen.clock(ends) .. "."
        end
        local nh = math.max(zpx(22), px(20))
        add({ h = 3 * nh, draw = function(_x, _y, bw)
            local g = VerticalGroup:new { align = "left" }
            for _i, l in ipairs(nl) do
                table.insert(g, cell(bw, nh, TextWidget:new { text = l, face = kface(12), max_width = bw - 2 * pad,
                    fgcolor = Blitbuffer.COLOR_GRAY_5 or Blitbuffer.COLOR_BLACK }, pad))
            end
            return g
        end })
    elseif tab == "show" then
        add(toggle(_("POGODA"), "readingos_show_weather", get("readingos_show_weather")))
        add(toggle(_("OKŁADKA KSIĄŻKI"), "readingos_show_cover", get("readingos_show_cover")))
        add(toggle(_("LICZNIKI ZAKUPY"), "readingos_show_counts", get("readingos_show_counts")))
    else
        local mins = math.max(1, tonumber(get("readingos_lock_minutes")) or 30)
        add(stepper(_("BLOKADA ODBLOKUJE SIĘ PO"), mins .. " min",
            mins > 5 and { kind = "s_lock", delta = -5 } or nil,
            mins < 120 and { kind = "s_lock", delta = 5 } or nil))
        add(onoff(_("EKRAN SNU READINGOS"), G_reader_settings:readSetting("screensaver_type") == ReadingOS._ssType,
            function(v) return { kind = "s_ss", on = v } end))
        add(action(_("Sprawdź aktualizacje") .. "  (v" .. plugin:localVersion() .. ")", { kind = "s_update" }, false, ch))
        add(action(_("Serwer: ") .. tostring(get("readingos_url")),
            { kind = "s_edit", key = "readingos_url", title = _("Adres serwera") }, false, ch))
        -- the token itself is never drawn, only whether there is one
        add(action(_("Token API: ") .. (getToken() ~= "" and _("ustawiony") or _("BRAK")),
            { kind = "s_edit", key = "readingos_token", title = _("Token API") }, false, ch))
    end

    -- ---- flow the blocks into columns, then pages
    local function flow(avail)
        local pages = { { {} } }
        for c = 2, ncols do pages[1][c] = {} end
        local pg, col, used = 1, 1, 0
        for _i, b in ipairs(blocks) do
            local cur = pages[pg][col]
            if b.newcol and ncols > 1 and #cur > 0 then
                col, used = col + 1, 0
            elseif used + b.h > avail and #cur > 0 then
                col, used = col + 1, 0
            end
            if col > ncols then
                pg, col, used = pg + 1, 1, 0
                pages[pg] = {}
                for c = 1, ncols do pages[pg][c] = {} end
            end
            local list = pages[pg][col]
            list[#list + 1] = b
            used = used + b.h
        end
        return pages
    end
    local avail = H - top
    local pages = flow(avail)
    local pager_h = zpx(44)
    if #pages > 1 then
        avail = H - top - pager_h
        pages = flow(avail)
    end
    host.spages = #pages
    local pn = math.max(1, math.min(host.spage or 1, #pages))
    host.spage = pn

    local cols = HorizontalGroup:new { align = "top" }
    for c = 1, ncols do
        local colw = colws[c]
        local cx = x0 + (c > 1 and colws[1] + sep or 0)
        local g = VerticalGroup:new { align = "left" }
        local y = top
        for _i, b in ipairs(pages[pn][c]) do
            table.insert(g, b.draw(cx, y, colw))
            y = y + b.h
        end
        if c > 1 then table.insert(cols, vline(avail)) end
        table.insert(cols, FrameContainer:new { bordersize = 0, padding = 0, margin = 0, width = colw, height = avail, g })
    end
    local out = VerticalGroup:new { align = "left", head, strip, hline(w, 3), cols }
    if #pages > 1 then
        local pw = math.floor((w - 2 * pad) / 3)
        local function pbtn(label, delta, ok, px0)
            if ok then host:claim(px0, H - pager_h, px0 + pw, H, { kind = "s_page", delta = delta }) end
            return ok and button(pw, pager_h - px(8), label, 18, false) or offButton(pw, pager_h - px(8), label, 18)
        end
        table.insert(out, cell(w, pager_h, HorizontalGroup:new { align = "center",
            pbtn("‹", -1, pn > 1, x0 + pad),
            cell(pw, pager_h, ktext(pn .. "/" .. #pages, 16, true), 0, true),
            pbtn("›", 1, pn < #pages, x0 + pad + 2 * pw) }, pad))
    end
    return out
end

function View:buildSettings(x0, w, H)
    return Kitchen.settingsBuild(self, x0, w, H)
end

--- Saves one change to the refresh settings, then re-plans what comes next.
function View:settingsSave(key, value)
    set(key, value)
    track("kuchnia", "settings", key)
    self:schedule()
    self:redraw()
    return true
end

--- 2.19: ZADANIA is no KUCHNIA tab; a jump to it turns this view into the
--- standalone one (no rail, own ✕), same data, same close hook.
function View:toZadania()
    self.tasks_only, self.screen, self.pantry_used = true, "tasks", nil
end

--- ✕ in KUCHNIA: back to the screen it was opened from.
function View:settingsClose()
    self.screen, self.prev_screen = self.prev_screen or (self.tasks_only and "tasks" or "cook"), nil
    self:redraw()
    return true
end

function View:settingsRefresh()
    track("kuchnia", "refresh")
    self:refresh()
    return true
end

function View:settingsTap(t)
    local k = t.kind
    if k == "settings" then
        if self.screen ~= "settings" then
            self.prev_screen, self.screen = self.screen, "settings"
            self.stab, self.spage = "refresh", 1 -- opens on ODŚWIEŻANIE
            track("kuchnia", "screen", "settings")
            self:redraw()
        end
        return true
    end
    if k == "s_close" then return self:settingsClose() end
    if k == "s_refresh" then return self:settingsRefresh() end
    if k == "s_tab" then
        if self.stab ~= t.tab then self.stab, self.spage = t.tab, 1; self:redraw() end
        return true
    end
    if k == "s_page" then
        self.spage = math.max(1, math.min((self.spage or 1) + t.delta, self.spages or 1))
        self:redraw()
        return true
    end
    if k == "s_zoom" then
        local n = math.max(Kitchen.ZOOM_MIN, math.min(Kitchen.ZOOM_MAX, Kitchen.fontStep() + t.delta))
        if n ~= Kitchen.fontStep() then
            set("readingos_kitchen_font", n)
            track("kuchnia", "font", tostring(n))
            self:redraw()
        end
        return true
    end
    if k == "s_sun" then
        Kitchen.quiet_light = nil -- from here the level is Leo's choice (Q80)
        track("kuchnia", "light", tostring(self.plugin:stepLight(t.delta)))
        self:redraw()
        return true
    end
    if k == "s_toggle" then return self:settingsSave(t.key, t.on) end
    if k == "s_lock" then
        local mins = math.max(1, tonumber(get("readingos_lock_minutes")) or 30)
        return self:settingsSave("readingos_lock_minutes", math.max(5, math.min(120, mins + t.delta)))
    end
    if k == "s_ss" then
        G_reader_settings:saveSetting("screensaver_type", t.on and ReadingOS._ssType or "cover")
        G_reader_settings:flush()
        self:redraw()
        return true
    end
    if k == "s_update" then self.plugin:checkForUpdate(false); return true end
    if k == "s_edit" then
        self.plugin:editText(t.key, t.title, { updateItems = function() self:redraw() end })
        return true
    end
    if k == "s_every" then return self:settingsSave("readingos_kitchen_every", t.n) end
    if k ~= "s_days" and k ~= "s_time" and k ~= "s_del" and k ~= "s_add" then return false end
    -- rule 5: a fresh copy of the list, edited, then handed to set()
    local wins = Kitchen.cfg().windows
    local w = wins[t.i]
    if k == "s_add" then
        if #wins >= Quiet.MAX then return true end
        wins[#wins + 1] = { days = "wd", from = 9 * 60, to = 16 * 60 }
    elseif not w then
        return true
    elseif k == "s_days" then
        w.days = Quiet.nextDays(w.days)
    elseif k == "s_del" then
        table.remove(wins, t.i)
    else
        local other = t.key == "from" and w.to or w.from
        w[t.key] = Quiet.step(w[t.key], t.delta, other)
    end
    return self:settingsSave("readingos_kitchen_quiet", wins)
end

-- The same screen full-size, in whatever orientation the Kindle is in (home,
-- TERAZ, Tools → ReadingOS). It never rotates. It borrows View's tap
-- handling and widgets; there is no rail and no data of its own.
local SettingsView = InputContainer:extend { plugin = nil, stab = "refresh", spage = 1 }
Kitchen.SettingsView = SettingsView
SettingsView.targetAt = Dashboard.targetAt
SettingsView.claim = View.claim
SettingsView.choices = View.choices
SettingsView.settingsTap = View.settingsTap
SettingsView.settingsSave = View.settingsSave

function SettingsView:init()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "settings"
    self.hit = {}
    if Device:isTouchDevice() then
        self.ges_events = { Tap = { GestureRange:new { ges = "tap", range = self.dimen } } }
    end
    self[1] = self:build()
end

function SettingsView:build()
    self.hit = {}
    local W, H = self.dimen.w, self.dimen.h
    return FrameContainer:new { background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0,
        width = W, height = H, Kitchen.settingsBuild(self, 0, W, H) }
end

function SettingsView:redraw()
    local old = self[1]
    self[1] = nil
    if old and old.free then pcall(function() old:free() end) end
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end

function SettingsView:schedule() end -- the screen under it re-plans when this closes

function SettingsView:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end
    return self:settingsTap(t)
end

function SettingsView:settingsClose() return self:onClose() end

--- Closing re-plans what is underneath: home's timer, or TERAZ's next event.
function SettingsView:onClose()
    if self.closed then return true end
    self.closed = true
    UIManager:close(self)
    local top = UIManager:getTopmostVisibleWidget()
    if top and top ~= self then
        if top.scheduleAuto then top:scheduleAuto() elseif top.teraz then top.next_event = nil end
    end
    return true
end
SettingsView.onSuspend = SettingsView.onClose

--- ODŚWIEŻ TERAZ from the full-screen settings: close it, refresh what is under it.
function SettingsView:settingsRefresh()
    self:onClose()
    local top = UIManager:getTopmostVisibleWidget()
    track("ustawienia", "refresh")
    if top and top.scheduleAuto then
        self.plugin:refreshInto(top)
    elseif top and top.teraz and top.terazRefresh then
        top:terazRefresh("full")
    end
    return true
end

--- Shows it; `tab` = screen | refresh | show | other (default ODŚWIEŻANIE).
function Kitchen.openSettings(plugin, tab)
    track("ustawienia", "open", tab)
    UIManager:show(SettingsView:new { plugin = plugin, stab = tab or "refresh" })
end

function ReadingOS:openKitchen(dashboard, opts)
    local tasks_only = type(opts) == "table" and opts.tasks_only == true
    local data, offline, saved_at = Kitchen.fetch()
    if not data then
        track("kuchnia", "open", "no data")
        UIManager:show(InfoMessage:new { text = _("Brak danych kuchni. Połącz się z Wi-Fi i spróbuj jeszcze raz.") })
        return
    end
    track(tasks_only and "zadania" or "kuchnia", "open", offline and "offline" or nil)
    UIManager:show(View:new { plugin = self, dashboard = dashboard, data = data, offline = offline,
        saved_at = saved_at, tasks_only = tasks_only or nil, screen = tasks_only and "tasks" or "cook" }, "full")
end

--- 2.19 standalone ZADANIA: KUCHNIA's task view, full width, ✕ back home.
function ReadingOS:openZadania(dashboard)
    return self:openKitchen(dashboard, { tasks_only = true })
end
ReadingOS._Kitchen = Kitchen -- test_kitchen_layout.lua
end -- kuchnia

-- ------------------------------------------------------------------- learn
--
-- One screen for a whole session. The queue arrives with the dashboard, so
-- grading a card never waits for the radio — the POST is fired and forgotten
-- while the next card is already on screen.

local LearnView = InputContainer:extend {
    plugin = nil,
    dashboard = nil,
    learn = nil,     -- the summary block from the payload
    queue = nil,     -- { {id, front, back} }
    cursor = 1,
    shown = false,   -- is the answer revealed
    graded = 0,      -- cards graded in this sitting
    again = nil,     -- cards answered "nie umiem", replayed at the end
    opened_at = nil,
}

function LearnView:init()
    self.opened_at = os.time()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "learn" -- Phone Companion V2: identifies this widget to executeRemoteCommand
    self.hit = {}
    self.again = {}
    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            SwipeBack = { GestureRange:new { ges = "swipe", range = self.dimen } },
        }
    end
    self[1] = self:build()
end

function LearnView:claim(y, height, target)
    target.y1, target.y2 = y, y + height
    self.hit[#self.hit + 1] = target
    return y + height
end

function LearnView:build()
    local W, H = Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(18)
    local cw = W - 2 * pad
    local rows, y = {}, pad
    -- Like the craft screen and unlike the dashboard, this is read at a glance
    -- from a distance, so the density setting does not shrink it.
    local h_meta = Screen:scaleBySize(SIZE_META * 1.7)
    local h_row = Screen:scaleBySize(SIZE_ROW * 1.8)
    local h_big = Screen:scaleBySize(SIZE_TITLE * 2.2)

    local function add(w, h, target)
        rows[#rows + 1] = w
        local ok, size = pcall(function() return w:getSize() end)
        local real = (ok and size and size.h and size.h > 0) and size.h or h
        if target then y = self:claim(y, real, target) else y = y + real end
    end
    local function gap(px)
        local h = Screen:scaleBySize(px)
        rows[#rows + 1] = VerticalSpan:new { width = h }
        y = y + h
    end
    local function button(label, height, target, filled)
        local bh = height + Screen:scaleBySize(20)
        add(FrameContainer:new {
            bordersize = Screen:scaleBySize(1), padding = Screen:scaleBySize(10),
            width = cw, radius = 0,
            background = filled and Blitbuffer.COLOR_BLACK or nil,
            CenterContainer:new { dimen = { w = cw - Screen:scaleBySize(22), h = height },
                TextWidget:new { text = label, face = faceFull(SIZE_ROW),
                    fgcolor = filled and Blitbuffer.COLOR_WHITE or nil } },
        }, bh, target)
    end

    local card = self.queue[self.cursor]
    local left = #self.queue - self.cursor + 1 + #self.again

    -- header: where you are, and everything the start screen would have said
    add(lrRow(cw, h_meta, "NAUKA",
        card and string.format("%d / %d", self.cursor, #self.queue) or "koniec",
        faceFull(SIZE_META), faceFull(SIZE_META), true, true), h_meta, { kind = "back" })
    local l = self.learn or {}
    add(LeftContainer:new { dimen = { w = cw, h = h_meta },
        TextWidget:new {
            text = string.format("%d na dziś · %d min · seria %d dni",
                l.due or 0, l.minutes or 1, l.streak or 0),
            face = faceFull(SIZE_META), fgcolor = Blitbuffer.COLOR_GRAY_5, max_width = cw,
        } }, h_meta)
    add(rule(cw), Screen:scaleBySize(2))

    if not card then
        -- end of the sitting: what was done, and one way onward each
        gap(40)
        add(CenterContainer:new { dimen = { w = cw, h = h_big },
            TextWidget:new { text = _("Koniec na dziś"), face = faceFull(SIZE_TITLE), max_width = cw } }, h_big)
        gap(10)
        add(CenterContainer:new { dimen = { w = cw, h = h_meta },
            TextWidget:new {
                text = string.format(_("powtórzone: %d"), self.graded),
                face = faceFull(SIZE_META), fgcolor = Blitbuffer.COLOR_GRAY_5 } }, h_meta)
        gap(30)
        if (l.due or 0) > #self.queue then
            button(_("NASTĘPNE ") .. tostring((l.due or 0) - #self.queue), h_row, { kind = "more" })
            gap(10)
        end
        button(_("ZAMKNIJ"), h_row, { kind = "back" })
    else
        -- the card itself: front always, back only once asked for
        gap(60)
        add(CenterContainer:new { dimen = { w = cw, h = h_big },
            TextWidget:new { text = card.front, face = faceFull(SIZE_TITLE), max_width = cw } },
            h_big, { kind = "reveal" }) -- the word itself flips it, not only the button
        gap(20)

        if self.shown then
            add(rule(cw, true), Screen:scaleBySize(1))
            gap(20)
            add(CenterContainer:new { dimen = { w = cw, h = h_big },
                TextWidget:new { text = card.back or "", face = faceFull(SIZE_TITLE), max_width = cw } }, h_big)
            gap(40)
            button(_("UMIEM"), h_row, { kind = "grade", grade = "good" }, true)
            gap(10)
            button(_("PRAWIE UMIEM"), h_row, { kind = "grade", grade = "hard" })
            gap(10)
            button(_("NIE UMIEM"), h_row, { kind = "grade", grade = "again" })
        else
            gap(60)
            button(_("POKAŻ ODPOWIEDŹ"), h_row, { kind = "reveal" })
            gap(20)
            add(CenterContainer:new { dimen = { w = cw, h = h_meta },
                TextWidget:new {
                    text = string.format(_("zostało %d · zrobione %d"), left, self.graded),
                    face = faceFull(SIZE_META), fgcolor = Blitbuffer.COLOR_GRAY_5 } }, h_meta)
        end
    end

    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = pad,
        width = W, height = H,
        VerticalGroup:new { align = "left", unpack(rows) },
    }
end

function LearnView:targetAt(y)
    for _i, t in ipairs(self.hit) do
        if y >= t.y1 and y < t.y2 then return t end
    end
    return nil
end

function LearnView:redraw()
    self.hit = {}
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end

function LearnView:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.y)
    if not t then return true end

    if t.kind == "back" then
        return self:onClose()

    elseif t.kind == "reveal" then
        if not self.shown then
            self.shown = true
            self:redraw()
        end
        return true

    elseif t.kind == "grade" then
        local card = self.queue[self.cursor]
        if not card then return true end
        track("learn", "grade", t.grade)
        -- "Nie umiem" comes back before the sitting ends: the server will also
        -- schedule it for today, but that only helps on the next fetch.
        if t.grade == "again" then self.again[#self.again + 1] = card end
        self.graded = self.graded + 1
        self.cursor = self.cursor + 1
        if self.cursor > #self.queue and #self.again > 0 then
            self.queue = self.again
            self.again = {}
            self.cursor = 1
        end
        self.shown = false
        self:redraw() -- optimistic: the answer is already known, the POST can lag
        self.plugin:act("card", card.id, { grade = t.grade, label = card.front })
        return true

    elseif t.kind == "more" then
        -- a fresh fetch brings the next queue of 20
        self.plugin:refreshInto(self.dashboard)
        return self:onClose()
    end
    return true
end

function LearnView:onSwipeBack(_arg, ges)
    if ges.direction == "east" then return self:onClose() end
    return true
end

function LearnView:onClose()
    track("learn", "close", nil, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    if self.graded > 0 then self.plugin:refreshInto(self.dashboard) end
    return true
end

function LearnView:onCloseWidget()
    UIManager:setDirty(nil, "full")
end

--- Open the session. A tap on NAUKA lands on the first card, not on a start
--- screen: every screen between the intent and the first card is a place to
--- decide not to bother. The numbers that would have filled a start screen ride
--- along in the session's own header instead.
function ReadingOS:showCard(dashboard)
    local learn = (dashboard.data or {}).learn or {}
    local queue = type(learn.queue) == "table" and learn.queue or {}
    -- A JSON null decodes to a truthy sentinel here, not nil, so `not card` was
    -- false when no card was due and the next line crashed the whole reader.
    -- The server no longer sends null; this guard means it cannot recur.
    if #queue == 0 or type(queue[1]) ~= "table" or type(queue[1].front) ~= "string" then
        track("learn", "open", "none due")
        UIManager:show(InfoMessage:new { text = _("Nie ma fiszek na dziś. Następne jutro.") })
        return
    end
    track("learn", "open")
    UIManager:show(LearnView:new { plugin = self, dashboard = dashboard, learn = learn, queue = queue })
end

-- ------------------------------------------------------------------ crafts
--
-- Working a pattern with both hands busy. Everything here follows from that:
-- one enormous button instead of a list to aim at, the current row in a frame
-- so the eye finds it without reading, and the screen kept awake because
-- stopping mid-round to wake a Kindle is how you lose your place.

--- A QR code on a white sheet, big enough for a phone camera to read off
--- e-ink from a hand's length away. Any tap closes it. The code itself is
--- KOReader's own QRWidget (libqrencode over a blitbuffer, the same widget
--- the Phone Companion pairing uses); the frame around it is the quiet zone.
local CraftQR = InputContainer:extend {
    title = nil,
    url = nil,
}

function CraftQR:init()
    local W, H = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new { x = 0, y = 0, w = W, h = H }
    self.covers_fullscreen = true
    if Device:isTouchDevice() then
        self.ges_events = { TapClose = { GestureRange:new { ges = "tap", range = self.dimen } } }
    end
    local QRWidget = require("ui/widget/qrwidget")
    -- Quiet zone: the spec wants four modules of white around the code; a
    -- 33-module code at this size has ~20 px modules, so this is generous
    -- on purpose rather than computed — white is free on this panel.
    local quiet = Screen:scaleBySize(48)
    local side = math.min(W - 2 * quiet, Screen:scaleBySize(400))
    -- Same X, same corner as every other ReadingOS screen (the whole sheet
    -- still closes on any tap). "COFNIJ" was dropped: it is CraftView's undo.
    local pad = Screen:scaleBySize(16)
    local x_size = Screen:scaleBySize(36)
    self[1] = FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, width = W, height = H,
        OverlapGroup:new { dimen = Geom:new { w = W, h = H },
            CenterContainer:new { dimen = Geom:new { w = W, h = H },
                VerticalGroup:new { align = "center",
                    TextWidget:new { text = self.title or "", face = faceFull(SIZE_ROW), max_width = W - 2 * quiet },
                    VerticalSpan:new { width = quiet },
                    -- scale_factor = 1, as QRMessage does: the modules are drawn
                    -- at an integer size and centred in the box, never resampled
                    -- to fit it — a smoothed QR is grey at the edges on e-ink.
                    FrameContainer:new { background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = quiet,
                        QRWidget:new { text = self.url, width = side, height = side, scale_factor = 1 } },
                    VerticalSpan:new { width = quiet },
                    TextWidget:new { text = _("dotknij w dowolnym miejscu, żeby zamknąć"), face = faceFull(SIZE_META),
                        fgcolor = Blitbuffer.COLOR_GRAY_5, max_width = W - 2 * quiet },
                } },
            RightContainer:new { dimen = Geom:new { w = W - pad, h = x_size + 2 * pad }, icon("close", x_size) },
        },
    }
end

function CraftQR:onTapClose()
    UIManager:close(self)
    return true
end
CraftQR.onClose = CraftQR.onTapClose

function CraftQR:onCloseWidget()
    -- The QR's blitbuffer is C memory: release it here, not when the GC gets
    -- round to it. ImageWidget:free is idempotent, so the CloseWidget event
    -- reaching the QRWidget as well costs nothing.
    if self[1] and self[1].free then
        local ok, err = pcall(function() self[1]:free() end)
        if not ok then logger.warn("ReadingOS: craft QR free failed:", err) end
    end
    -- A sheet of black modules leaves ghosts; the pattern gets a full refresh.
    UIManager:setDirty(nil, "full")
end

local CraftView = InputContainer:extend {
    plugin = nil,
    send_id = nil,   -- which send this is, so its cache can be refreshed on a tick
    stale = nil,     -- hours old when the rows came from disk instead of the server
    pattern = nil,   -- { id, title, size, rows = { {id, key, n, label, section, text, count, kind, flags, done, repeat} } }
    cursor = 1,      -- 1-based index of the row being worked
    awake_until = nil,
    awake_task = nil,
    opened_at = nil,
}

-- The instruction's size is the one thing on this screen a reader adjusts:
-- steps three points apart, around the size the screen was tuned at. The step
-- is the shared A± value (readingos_kitchen_font, -2..+3), read on every build.
local CRAFT_FONT_MIN, CRAFT_FONT_MAX, CRAFT_FONT_STEP = -2, 3, 3

local function craftFontLevel()
    return math.max(CRAFT_FONT_MIN, math.min(CRAFT_FONT_MAX, ReadingOS._Kitchen.fontStep()))
end

--- Step the instruction size and redraw in place. The cursor, the done flags
--- and the pattern itself are not touched: this is a change of glasses, not
--- of place.
function CraftView:setFontLevel(level)
    level = math.max(CRAFT_FONT_MIN, math.min(CRAFT_FONT_MAX, level))
    if level == craftFontLevel() then return end
    set("readingos_kitchen_font", level)
    track("craft", "font", tostring(level))
    self:redraw()
end

function CraftView:init()
    self.opened_at = os.time()
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.readingos_screen = "craft" -- Phone Companion V2: identifies this widget to executeRemoteCommand
    self.hit = {}
    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            SwipeBack = { GestureRange:new { ges = "swipe", range = self.dimen } },
        }
    end
    -- Resume where the work actually stopped, not at row 1.
    self.cursor = 1
    for i, r in ipairs(self.pattern.rows or {}) do
        if not r.done then self.cursor = i break end
        self.cursor = math.min(i + 1, #self.pattern.rows)
    end
    self[1] = self:build()
end

function CraftView:claim(y, height, target)
    target.y1, target.y2 = y, y + height
    self.hit[#self.hit + 1] = target
    return y + height
end

-- Polish plural for stitches: 1 oczko, 2–4 oczka, the rest oczek (12–14 too).
local function oczka(n)
    local t, u = n % 100, n % 10
    if n == 1 then return "1 oczko" end
    if u >= 2 and u <= 4 and not (t >= 12 and t <= 14) then return n .. " oczka" end
    return n .. " oczek"
end

-- Which side of the work a row is on — only when the row itself says so
-- ("Row 3 (RS):", "RS: k all", "with wrong side facing"). Never inferred
-- from row parity: flat, circular and turned work number rows differently,
-- and a guessed side is worse than none. Both sides named → none shown.
local function rowSide(r)
    local function find(t)
        t = " " .. tostring(t or "") .. " "
        local rs = t:find("%f[%w]RS%f[%W]") or t:lower():find("right side", 1, true)
        local ws = t:find("%f[%w]WS%f[%W]") or t:lower():find("wrong side", 1, true)
        if rs and not ws then return "RS" end
        if ws and not rs then return "WS" end
        return nil
    end
    return find(r.label) or find(r.text)
end

local function rowFlag(r, name)
    for _i, f in ipairs(r.flags or {}) do if f == name then return true end end
    return false
end

--- One context line: "Round 12  Ch-1, turn, sc…" — label, then the start of
--- the instruction. Context is allowed to truncate; the current row never is.
local function contextText(r)
    local head, body = r.label or "", r.text or ""
    if head ~= "" and body ~= "" then return head .. "  " .. body end
    return head ~= "" and head or body
end

local function materialText(m)
    return (m.detail and m.detail ~= "") and (m.name .. " · " .. m.detail) or (m.name or "")
end
function CraftView:hasInfo()
    local p = self.pattern
    return (type(p.materials) == "table" and #p.materials > 0)
        or (type(p.notes) == "string" and p.notes ~= "")
        or (type(p.info_notes) == "table" and #p.info_notes > 0)
end

--- Everything about the pattern that is read, not worked: materials in
--- full, the pattern's notes, and the note rows the sequence left out.
--- KOReader's own TextViewer pages any length; closing it lands back on
--- this view untouched — no fetch, no redraw of the rows.
function CraftView:showInfo()
    local p, parts = self.pattern, {}
    if type(p.materials) == "table" and #p.materials > 0 then
        parts[#parts + 1] = "PRZYBORY"
        for _i, m in ipairs(p.materials) do parts[#parts + 1] = "• " .. materialText(m) end
        parts[#parts + 1] = ""
    end
    if p.size then parts[#parts + 1] = "ROZMIAR: " .. tostring(p.size); parts[#parts + 1] = "" end
    if type(p.notes) == "string" and p.notes ~= "" then
        parts[#parts + 1] = "NOTATKI"; parts[#parts + 1] = p.notes; parts[#parts + 1] = ""
    end
    for _i, r in ipairs(p.info_notes or {}) do
        parts[#parts + 1] = string.upper(r.label or "notatka")
        parts[#parts + 1] = r.text or ""
        parts[#parts + 1] = ""
    end
    if #parts == 0 then parts[1] = _("Brak przyborów i notatek w Craftsss dla tego wzoru.") end
    track("craft", "info", p.title)
    -- One button per chart of the pattern, above KOReader's own close.
    local buttons = {}
    for _i, c in ipairs(type(p.charts) == "table" and p.charts or {}) do
        buttons[#buttons + 1] = { {
            text = "SCHEMAT" .. ((c.size or c.name) and (": " .. tostring(c.size or c.name)) or ""),
            callback = function() self:showChart(c) end,
        } }
    end
    local TextViewer = require("ui/widget/textviewer")
    UIManager:show(TextViewer:new {
        title = p.title or "", text = table.concat(parts, "\n"),
        buttons_table = #buttons > 0 and buttons or nil,
        add_default_buttons = #buttons > 0 or nil,
    })
    return true
end

local function craftChartFile(send_id, chart_id)
    return DataStorage:getDataDir() .. "/cache/readingos-chart-" .. tostring(send_id) .. "-" .. tostring(chart_id) .. ".svg"
end

--- A chart of the pattern, full screen, with KOReader's own zoom and pan.
--- Fetched once and kept in the cache, so it opens without Wi-Fi after that.
--- Drawn by MuPDF, not NanoSVG: the chart's row numbers are <text>, which
--- NanoSVG leaves out. Anything that fails says so and points to the QR.
function CraftView:showChart(c)
    local file = craftChartFile(self.send_id, c.id)
    local body = request("GET", baseUrl() .. "/api/readingos/crafts/" .. tostring(self.send_id)
        .. "/charts/" .. tostring(c.id) .. ".svg")
    if body and body:find("<svg", 1, true) then
        local tmp = file .. ".new"
        local f = io.open(tmp, "w")
        if f then f:write(body); f:close(); os.remove(file); os.rename(tmp, file) end
    end
    local bb
    local cached = io.open(file, "r")
    if cached then
        cached:close()
        local ok, res = pcall(function()
            return require("ui/renderimage"):renderSVGImageFileWithMupdf(file, Screen:getWidth())
        end)
        if ok then bb = res else logger.warn("ReadingOS: chart render failed:", res) end
    end
    if not bb then
        UIManager:show(InfoMessage:new {
            text = _("Nie udało się pokazać schematu. Zeskanuj QR — schemat jest na stronie wzoru."),
        })
        return true
    end
    track("craft", "chart", tostring(c.id))
    local ImageViewer = require("ui/widget/imageviewer")
    UIManager:show(ImageViewer:new {
        image = bb, image_disposable = true, -- the viewer frees the blitbuffer on close
        title_text = c.name or c.size or _("Schemat"),
        with_title_bar = true, fullscreen = true,
    })
    return true
end

function CraftView:build()
    local W, H = Screen:getWidth(), Screen:getHeight()
    local pad = Screen:scaleBySize(18)
    local cw = W - 2 * pad
    local rows, y = {}, pad
    -- Deliberately NOT scaled by FONT_SCALE. The dashboard is scanned up close;
    -- this screen is read at arm's length with a hook in both hands, so it
    -- stays large no matter how dense the dashboard is set.
    local h_meta = Screen:scaleBySize(SIZE_META * 1.7)
    local h_row = Screen:scaleBySize(SIZE_ROW * 1.8)
    local h_big = Screen:scaleBySize(SIZE_TITLE * 1.5)
    local TextBoxWidget = require("ui/widget/textboxwidget")

    -- Every hit region is claimed from the widget's MEASURED height, never
    -- from the height it was asked for: a wrapped instruction is taller than
    -- any guess, and guessed heights drift the tap targets below it.
    local function add(w, target)
        rows[#rows + 1] = w
        local h = w:getSize().h
        if target then y = self:claim(y, h, target) else y = y + h end
    end
    local function gap(px)
        local h = Screen:scaleBySize(px)
        rows[#rows + 1] = VerticalSpan:new { width = h }
        y = y + h
    end

    local list = self.pattern.rows or {}
    local total = #list
    local doneCount = 0
    for _i, r in ipairs(list) do if r.done then doneCount = doneCount + 1 end end
    local cur = list[self.cursor]

    -- header: what this is, and the count that answers "how much is left"
    local head = self.pattern.title
    if self.pattern.size then head = head .. " · " .. tostring(self.pattern.size) end
    -- Rows from disk, not from the server: say so once, in the header, where
    -- the dashboard already says it. Nothing else changes — an offline
    -- pattern is fully usable, and the ticks are journalled.
    if self.stale then head = head .. " · offline" end
    add(lrRow(cw, h_meta, head,
        string.format("%d / %d", math.min(self.cursor, total), total),
        faceFull(SIZE_META), faceFull(SIZE_META), true, true), { kind = "back" })
    add(ProgressWidget:new {
        width = cw, height = Screen:scaleBySize(7),
        percentage = total > 0 and (doneCount / total) or 0,
        margin_h = 0, margin_v = 0, bordersize = Screen:scaleBySize(1),
    })
    gap(6)

    -- What to work WITH, behind one row: KOReader's tools icon + PRZYBORY.
    -- The tap opens the sheet, materials first, word for word from Craftsss
    -- (Leo, 2026-09-22: out of the way until wanted, but obviously there).
    -- A pattern with notes and no materials gets the info icon instead.
    if self:hasInfo() then
        local has_tools = type(self.pattern.materials) == "table" and #self.pattern.materials > 0
        local igap = Screen:scaleBySize(10)
        add(HorizontalGroup:new { align = "center",
            icon(has_tools and "appbar.tools" or "info", h_meta),
            HorizontalSpan:new { width = igap },
            lrRow(cw - h_meta - igap, h_meta, has_tools and "PRZYBORY" or "NOTATKI DO WZORU", "›",
                faceFull(SIZE_META), faceFull(SIZE_META), false),
        }, { kind = "info" })
        gap(6)
    end

    -- where am I: the section and my place inside it
    if cur and cur.section then
        local i_in, n_in = 0, 0
        for i, r in ipairs(list) do
            if r.section == cur.section then
                n_in = n_in + 1
                if i <= self.cursor then i_in = i_in + 1 end
            end
        end
        add(lrRow(cw, h_meta, string.upper(tostring(cur.section)), string.format("%d / %d", i_in, n_in),
            faceFull(SIZE_META), faceFull(SIZE_META), true))
        add(rule(cw))
    end
    gap(6)

    -- The current row is the only thing on the screen meant to be read from a
    -- distance while your hands are working. It is built first so that the
    -- context around it can yield to it, never the other way round.
    local iw = cw - Screen:scaleBySize(26)
    local function currentBox(face, maxh)
        if not cur then
            return CenterContainer:new { dimen = { w = cw, h = h_big },
                TextWidget:new { text = "gotowe — cały wzór zrobiony", face = faceFull(SIZE_ROW) } }
        end
        local inner = {}
        local title = cur.label or string.format("krok %d", cur.n or self.cursor)
        if cur.kind == "note" then title = title .. " · notatka" end
        if cur.repeat_of then
            title = title .. string.format(" · powtórzenie %d z %d", cur.repeat_i, cur.repeat_of)
        end
        inner[#inner + 1] = LeftContainer:new { dimen = { w = iw, h = h_meta },
            TextWidget:new { text = title, face = faceFull(SIZE_META), fgcolor = Blitbuffer.COLOR_GRAY_5, max_width = iw } }
        -- Knitting: the side you are looking at, in black, above the row.
        local side = rowSide(cur)
        if side then
            inner[#inner + 1] = LeftContainer:new { dimen = { w = iw, h = h_meta },
                TextWidget:new { text = side == "RS" and "PRAWA STRONA (RS)" or "LEWA STRONA (WS)",
                    face = faceFull(SIZE_META), bold = true, max_width = iw } }
        end
        inner[#inner + 1] = VerticalSpan:new { width = Screen:scaleBySize(6) }
        -- Long instructions wrap instead of being cut: a truncated round is a
        -- ruined round. `maxh` is only ever set as a last resort (see below).
        inner[#inner + 1] = TextBoxWidget:new {
            text = cur.text or "", face = face, width = iw, alignment = "left",
            height = maxh, height_overflow_show_ellipsis = maxh ~= nil,
        }
        if cur.count then
            inner[#inner + 1] = VerticalSpan:new { width = Screen:scaleBySize(8) }
            inner[#inner + 1] = RightContainer:new { dimen = { w = iw, h = h_meta },
                TextWidget:new { text = "→ " .. oczka(cur.count), face = faceFull(SIZE_ROW) } }
        end
        if rowFlag(cur, "size_unresolved") then
            inner[#inner + 1] = VerticalSpan:new { width = Screen:scaleBySize(8) }
            inner[#inner + 1] = LeftContainer:new { dimen = { w = iw, h = h_meta },
                TextWidget:new { text = "UWAGA: rozmiar nierozstrzygnięty — popraw w Craftsss",
                    face = faceFull(SIZE_META), max_width = iw } }
        end
        return FrameContainer:new {
            bordersize = Screen:scaleBySize(2), padding = Screen:scaleBySize(11),
            width = cw, radius = 0,
            VerticalGroup:new { align = "left", unpack(inner) },
        }
    end

    -- Budget: what the fixed chrome below the box will take, so the buttons
    -- always land on screen. Then shrink the context before the instruction,
    -- and the instruction's face before its text.
    local h_buttons = h_row + Screen:scaleBySize(22)
    local reserved = Screen:scaleBySize(10) + h_buttons + Screen:scaleBySize(8)
        + Screen:scaleBySize(2) + h_meta + pad
    local avail = H - y - reserved

    local level = craftFontLevel()
    local function sizeAt(l) return SIZE_TITLE + CRAFT_FONT_STEP * l end
    local box = currentBox(faceFull(sizeAt(level)))
    local n_behind, n_ahead
    local function fits()
        return box:getSize().h + (n_behind + n_ahead) * h_row + Screen:scaleBySize(18) <= avail
    end
    local function trim()
        n_behind = math.min(2, self.cursor - 1)
        n_ahead = math.min(3, total - self.cursor)
        while not fits() and (n_behind + n_ahead) > 0 do
            -- Ahead goes first; the row just finished stays longest, because
            -- "did my tap register?" is answered by seeing it marked OK.
            if n_ahead >= n_behind and n_ahead > 0 then n_ahead = n_ahead - 1 else n_behind = n_behind - 1 end
        end
    end
    trim()
    -- A row too long for the chosen size steps down one level at a time —
    -- the biggest size that still shows the whole instruction, with as much
    -- context as that size leaves room for. The 176-character round of the
    -- Jewelry Saver needs this at +2 on the PW3; every shorter row gets the
    -- full size. Never smaller than the smallest level a reader can choose.
    while not fits() and level > CRAFT_FONT_MIN do
        level = level - 1
        box = currentBox(faceFull(sizeAt(level)))
        trim()
    end
    if not fits() then
        -- A single row longer than the screen. Clip with an ellipsis rather
        -- than push ZROBIONE off the panel — and flag it for craftsss (P2).
        box = currentBox(faceFull(sizeAt(level)), math.max(h_row, avail - 4 * h_meta - Screen:scaleBySize(60)))
    end

    -- behind: enough to know where you are, greyed, tappable to jump back
    for i = self.cursor - n_behind, self.cursor - 1 do
        local r = list[i]
        if r then
            add(lrRow(cw, h_row, "  " .. contextText(r), r.done and "OK" or "",
                faceFull(SIZE_META), faceFull(SIZE_META), true), { kind = "goto", index = i })
        end
    end

    add(box)

    -- ahead: what is coming, inert
    gap(8)
    for i = self.cursor + 1, self.cursor + n_ahead do
        local r = list[i]
        if r then
            add(LeftContainer:new { dimen = { w = cw, h = h_row },
                TextWidget:new { text = "  " .. contextText(r), face = faceFull(SIZE_META),
                    fgcolor = Blitbuffer.COLOR_GRAY_5, max_width = cw } })
        end
    end

    -- Anchor the buttons to the bottom: a layout that floats reads as
    -- unresolved, and a thumb learns one place for ZROBIONE.
    local slack = H - y - reserved
    if slack > 0 then
        rows[#rows + 1] = VerticalSpan:new { width = slack }
        y = y + slack
    end
    gap(10)
    -- ZROBIONE | QR | COFNIJ. The QR square is exactly one button tall and
    -- sits dead centre; the two big buttons split what is left, so ZROBIONE
    -- keeps its place under the thumb.
    local bgap = Screen:scaleBySize(10)
    local qw = h_buttons
    local bw = math.floor((cw - qw - 2 * bgap) / 2)
    local buttons = OverlapGroup:new { dimen = { w = cw, h = h_buttons } }
    table.insert(buttons, LeftContainer:new { dimen = { w = cw, h = h_buttons },
        FrameContainer:new { bordersize = Screen:scaleBySize(1), padding = Screen:scaleBySize(10),
            width = bw, radius = 0, background = Blitbuffer.COLOR_BLACK,
            CenterContainer:new { dimen = { w = bw - Screen:scaleBySize(22), h = h_row },
                TextWidget:new { text = "ZROBIONE", face = faceFull(SIZE_ROW), fgcolor = Blitbuffer.COLOR_WHITE } } } })
    -- QR dims when the server sent no page URL for this pattern (an old
    -- cached copy, or a pattern deleted in Craftsss); it stays put, like COFNIJ.
    table.insert(buttons, CenterContainer:new { dimen = { w = cw, h = h_buttons },
        FrameContainer:new { bordersize = Screen:scaleBySize(1), padding = Screen:scaleBySize(10),
            width = qw, radius = 0,
            CenterContainer:new { dimen = { w = qw - Screen:scaleBySize(22), h = h_row },
                TextWidget:new { text = "QR", face = faceFull(SIZE_ROW),
                    fgcolor = self.pattern.url and nil or Blitbuffer.COLOR_GRAY_5 } } } })
    -- COFNIJ dims when there is nothing to undo; it never disappears, so the
    -- layout holds still and the thumb keeps its map of the screen.
    table.insert(buttons, RightContainer:new { dimen = { w = cw, h = h_buttons },
        FrameContainer:new { bordersize = Screen:scaleBySize(1), padding = Screen:scaleBySize(10),
            width = bw, radius = 0,
            CenterContainer:new { dimen = { w = bw - Screen:scaleBySize(22), h = h_row },
                TextWidget:new { text = "COFNIJ", face = faceFull(SIZE_ROW),
                    fgcolor = self.cursor > 1 and nil or Blitbuffer.COLOR_GRAY_5 } } } })
    -- Three tap targets side by side; the gaps go to the QR, which is the
    -- smallest thing to aim at.
    local by = y
    add(buttons)
    local qx1, qx2 = pad + bw, pad + bw + 2 * bgap + qw
    self.hit[#self.hit + 1] = { y1 = by, y2 = y, x2 = qx1, kind = "done" }
    self.hit[#self.hit + 1] = { y1 = by, y2 = y, x1 = qx1, x2 = qx2, kind = "qr" }
    self.hit[#self.hit + 1] = { y1 = by, y2 = y, x1 = qx2, kind = "undo_row" }

    -- how long the screen will stay awake, so it is never a mystery
    gap(8)
    add(rule(cw))
    local awake = "ekran gaśnie normalnie · dotknij, by zmienić"
    if self.awake_until then
        local left = math.max(0, math.floor((self.awake_until - os.time()) / 60))
        awake = string.format("ekran nie gaśnie · %d min", left)
    end
    add(CenterContainer:new { dimen = { w = cw, h = h_meta },
        TextWidget:new { text = awake, face = faceFull(SIZE_META), fgcolor = Blitbuffer.COLOR_GRAY_5 } },
        { kind = "awake" })

    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = pad,
        width = W, height = H,
        VerticalGroup:new { align = "left", unpack(rows) },
    }
end

function CraftView:targetAt(x, y)
    for _i, t in ipairs(self.hit) do
        if y >= t.y1 and y < t.y2
            and (not t.x1 or x >= t.x1)
            and (not t.x2 or x < t.x2) then
            return t
        end
    end
    return nil
end

function CraftView:redraw()
    self.hit = {}
    -- Same rule as the dashboard's refreshInto: release the tree being
    -- replaced before dropping it. This one redraws on every tick — 54 times
    -- in a Jewelry Saver session — and each tree holds a TextBoxWidget, whose
    -- free() releases C-allocated XText and blitbuffers and cancels any
    -- scheduled image update. Reference nil'd first so nothing can be freed
    -- twice, pcall'd so a stubborn widget costs a log line, not the redraw.
    local stale_root = self[1]
    self[1] = nil
    if stale_root and stale_root.free then
        local ok_free, err = pcall(function() stale_root:free() end)
        if not ok_free then logger.warn("ReadingOS: craft view free failed:", err) end
    end
    self[1] = self:build()
    UIManager:setDirty(self, "ui")
end

--- Send a tick, and never lose it. The screen has already moved on (the
--- hands are busy; an e-ink round trip before the redraw would be felt), so
--- this runs after the redraw and its only job is that the intention
--- survives: the server takes it now, or the journal holds it until the next
--- call succeeds. The local cache is updated either way, so reopening
--- offline resumes where the work actually stopped rather than where the
--- server last heard about.
function CraftView:commit(row, done)
    -- Ticks journalled while the radio was down go first, oldest first, so
    -- the newest intention for any row always lands last — and the server
    -- (and the phone) catch up the moment the radio is back, not only on the
    -- next open. A replay that fails means the radio is still down: journal
    -- this tick too instead of waiting out a second timeout.
    local _flushed, remaining = self.plugin:flushCraftTicks()
    local res = remaining == 0 and self.plugin:act("craft_row", row.id, { done = done }) or nil
    if not (res and res.ok ~= false) then
        craftJournalAdd(row.id, done)
    end
    if self.send_id then craftCacheSave(self.send_id, self.pattern) end
end

function CraftView:onTap(_arg, ges)
    local t = self:targetAt(ges.pos.x, ges.pos.y)
    if not t then return true end

    if t.kind == "back" then
        return self:onClose()

    elseif t.kind == "awake" then
        return self:askAwake()

    elseif t.kind == "qr" then
        return self:showQR()

    elseif t.kind == "info" then
        return self:showInfo()

    elseif t.kind == "goto" then
        self.cursor = t.index
        self:redraw()
        return true

    elseif t.kind == "done" then
        local row = self.pattern.rows[self.cursor]
        if not row then return true end
        track("craft", "row_done", tostring(row.n))
        row.done = true
        self.cursor = math.min(self.cursor + 1, #self.pattern.rows + 1)
        self:redraw() -- optimistic: the hands are busy, the network can catch up
        self:commit(row, true)
        return true

    elseif t.kind == "undo_row" then
        local i = math.max(1, self.cursor - 1)
        local row = self.pattern.rows[i]
        if not row then return true end
        track("craft", "row_undo", tostring(row.n))
        row.done = false
        self.cursor = i
        self:redraw()
        self:commit(row, false)
        return true
    end
    return true
end

function CraftView:onSwipeBack(_arg, ges)
    if ges.direction == "east" then self:onClose() end
    return true
end

--- The pattern's settings, behind the one line at the bottom that was already
--- tappable: the instruction size, and how long to keep the screen on. Bounded
--- because a pattern left open overnight would otherwise drain the battery to
--- nothing by morning. One dialog, so a second tap target never had to exist.
function CraftView:askAwake()
    local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
    local dialog
    local function pick(minutes)
        return function()
            UIManager:close(dialog)
            -- Remembered: the next pattern opens with the same choice, so a
            -- forgotten tap never lets the screen sleep mid-round. "wyłącz"
            -- is remembered too.
            set("readingos_craft_awake", minutes)
            self:setAwake(minutes)
        end
    end
    local level = craftFontLevel()
    local function font(delta)
        return function()
            UIManager:close(dialog)
            self:setFontLevel(level + delta)
        end
    end
    dialog = ButtonDialogTitle:new {
        title = string.format(_("Czcionka instrukcji: %s\nNie gaś ekranu przez:"),
            level > 0 and ("+" .. level) or (level < 0 and ("−" .. -level) or "0")),
        title_align = "center",
        buttons = {
            { { text = "A−  ZMNIEJSZ", callback = font(-1), enabled = level > CRAFT_FONT_MIN },
              { text = "A+  ZWIĘKSZ", callback = font(1), enabled = level < CRAFT_FONT_MAX } },
            { { text = "30 min", callback = pick(30) }, { text = "1 h", callback = pick(60) } },
            { { text = "2 h", callback = pick(120) }, { text = _("wyłącz"), callback = pick(0) } },
        },
    }
    UIManager:show(dialog)
    return true
end

--- The pattern's page in Craftsss, as a QR for the phone. It encodes
--- `pattern.url` exactly as the server sent it: the plugin knows no hostname
--- of its own, and the address it talks to is a LAN IP the phone may not be
--- on. Shown on top of this view, which is left exactly as it is — nothing
--- fetched, nothing redrawn underneath, the cursor where it was when the
--- sheet closes.
function CraftView:showQR()
    local url = self.pattern.url
    if type(url) ~= "string" or url == "" then
        UIManager:show(InfoMessage:new {
            text = _("Brak linku do tego wzoru — wyślij go ponownie z Craftsss."),
        })
        return true
    end
    track("craft", "qr_open", self.pattern.title)
    UIManager:show(CraftQR:new { title = self.pattern.title, url = url }, "full")
    return true
end

function CraftView:setAwake(minutes)
    self:releaseAwake()
    if minutes and minutes > 0 then
        self.awake_until = os.time() + minutes * 60
        UIManager:preventStandby()
        self.awake_task = function()
            if not self.awake_until then return end
            if os.time() >= self.awake_until then
                self:releaseAwake()
                self:redraw()
            else
                UIManager:scheduleIn(60, self.awake_task)
                self:redraw() -- the countdown on screen has to move
            end
        end
        UIManager:scheduleIn(60, self.awake_task)
        track("craft", "awake", tostring(minutes))
    end
    self:redraw()
end

function CraftView:releaseAwake()
    if self.awake_task then
        UIManager:unschedule(self.awake_task)
        self.awake_task = nil
    end
    if self.awake_until then
        self.awake_until = nil
        UIManager:allowStandby()
    end
end

function CraftView:onClose()
    -- Releasing the wake lock on every exit path is the whole reason this is a
    -- method: a forgotten lock is a flat battery.
    self:releaseAwake()
    track("craft", "close", self.pattern.title, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

function CraftView:onCloseWidget()
    self:releaseAwake()
    UIManager:setDirty(nil, "full")
end

--- Open a sent pattern. Fresh from the server when it answers, otherwise the
--- last copy of that same pattern from disk — the radio is off most of the
--- time while you crochet, and a pattern you already received is not a good
--- reason to refuse to show it. Any ticks the network ate earlier go out
--- first, so the server's `done` flags (which decide where you resume) are
--- current before they are read back.
function ReadingOS:openPattern(id)
    pcall(function() self:flushCraftTicks() end)
    local data = decode(request("GET", baseUrl() .. "/api/readingos/crafts/" .. tostring(id)))
    local from_cache, cache_age = false, nil
    if not craftPayloadOk(data) then
        data, cache_age = craftCacheLoad(id)
        from_cache = data ~= nil
    end
    if not craftPayloadOk(data) then
        UIManager:show(InfoMessage:new { text = _("Nie udało się pobrać wzoru.") })
        return
    end
    -- Anything the flush above could not deliver is still true here: the row
    -- was crocheted, the server just has not heard yet. Lay those intentions
    -- over whatever arrived, so a half-failed flush can never drag the
    -- resume point back over work already done.
    local pending = craftJournal()
    if #pending > 0 then
        local by_id = {}
        for _i, t in ipairs(pending) do by_id[t.id] = t.done end
        for _i, r in ipairs(data.rows) do
            if by_id[r.id] ~= nil then r.done = by_id[r.id] end
        end
    end
    if not from_cache then craftCacheSave(id, data) end
    -- Flatten the repeat marker: nested tables in a hot redraw path are a
    -- needless indirection on a 1 GHz CPU.
    for _i, r in ipairs(data.rows) do
        if type(r.repeat_) == "table" then r.repeat_i, r.repeat_of = r.repeat_.i, r.repeat_.of end
        if type(r["repeat"]) == "table" then r.repeat_i, r.repeat_of = r["repeat"].i, r["repeat"].of end
        -- A row is never blank on screen: an older server sends title-only
        -- rows, and the label is then the only thing there is to show.
        if (r.text == nil or r.text == "") then r.text = r.label or "" end
    end
    -- Note rows (sizes, gauge, "US terms") are read once, not worked: they
    -- leave the sequence for the info sheet, so the cursor, the counts and
    -- ZROBIONE only ever deal with rows you actually crochet. Kept on the
    -- pattern as `info_notes`, so the copy CraftView re-saves to the cache
    -- still has them offline. A pattern that is nothing but notes stays as sent.
    local steps, notes = {}, data.info_notes or {}
    for _i, r in ipairs(data.rows) do
        if r.kind == "note" then notes[#notes + 1] = r else steps[#steps + 1] = r end
    end
    if #steps > 0 then data.rows, data.info_notes = steps, notes end
    track("craft", "open", from_cache and "cached" or data.title)
    local view = CraftView:new {
        plugin = self, pattern = data, send_id = id,
        stale = from_cache and math.floor((cache_age or 0) / 3600) or nil,
    }
    UIManager:show(view, "full")
    -- The last "nie gaś ekranu" choice, again for this session. Still
    -- bounded: it runs out after those minutes and on close, like a tap.
    local awake = tonumber(get("readingos_craft_awake")) or 0
    if awake > 0 then view:setAwake(awake) end
end

--- The manual. Generated server-side from the same constants the code runs on,
--- so it cannot drift out of date the way a hand-written help file would.
function ReadingOS:showHelp()
    track("help", "open")
    local data = decode(request("GET", baseUrl() .. "/api/readingos/help"))
    if type(data) ~= "table" or type(data.sections) ~= "table" then
        UIManager:show(InfoMessage:new { text = _("Offline — instrukcja jest na serwerze.") })
        return
    end
    -- Every line here is `inert`, never `dim`: this screen is prose to be read,
    -- and grey 34-point text on e-ink under a reading light is not.
    local items = {}
    for _i, sec in ipairs(data.sections) do
        if #items > 0 then items[#items + 1] = { text = "", inert = true } end
        items[#items + 1] = { text = tostring(sec.title), bold = true, inert = true }
        items[#items + 1] = { text = string.rep("-", 34), inert = true }
        for _j, line in ipairs(sec.lines or {}) do
            items[#items + 1] = { text = tostring(line), inert = true }
        end
    end
    self:showList("JAK TO DZIAŁA", items, nil)
end

-- ------------------------------------------------------------- self-update
--
-- Updating over Wi-Fi instead of over a USB cable. The plugin overwrites its
-- own source, so the whole design is about never leaving a half-written file
-- behind: a truncated main.lua would stop KOReader loading the plugin at all,
-- and the only way back would be the very cable this feature exists to avoid.
--
-- Hence the order: download everything, prove every file both arrived whole
-- and COMPILES, and only then move any of them into place. If anything fails,
-- the staged files are dropped and nothing has changed.

--- Compare "0.6" against "0.10" numerically. As strings, "0.10" sorts first.
local function versionNewer(remote, local_v)
    local function parts(v)
        local out = {}
        for n in tostring(v or ""):gmatch("%d+") do out[#out + 1] = tonumber(n) end
        return out
    end
    local a, b = parts(remote), parts(local_v)
    for i = 1, math.max(#a, #b) do
        local x, y = a[i] or 0, b[i] or 0
        if x ~= y then return x > y end
    end
    return false
end
ReadingOS._versionNewer = versionNewer -- exercised by test_version.lua

function ReadingOS:localVersion()
    local f = io.open((self.path or "") .. "/VERSION", "r")
    if not f then return "0.0" end
    local v = f:read("*line") or "0.0"
    f:close()
    return (v:gsub("%s+", ""))
end

--- @return table|nil manifest {version, files}, string|nil err
function ReadingOS:updateManifest()
    -- Keep request()'s reason: "no manifest" made a Kindle with Wi-Fi off look
    -- like a broken server.
    local body, err = request("GET", baseUrl() .. "/api/readingos/plugin/manifest")
    if not body then return nil, err end
    local data = decode(body)
    if type(data) ~= "table" or type(data.files) ~= "table" or not data.version then
        return nil, "no manifest"
    end
    return data
end

function ReadingOS:performUpdate(manifest)
    local dir = self.path
    if not dir or dir == "" then return false, "plugin path unknown" end

    -- Phase 1: fetch and validate everything. Nothing is installed yet.
    local staged = {}
    for _i, f in ipairs(manifest.files) do
        local body = request("GET", baseUrl() .. "/api/readingos/plugin/file/" .. f.name)
        if not body then return false, "download failed: " .. f.name end
        if f.size and #body ~= f.size then
            return false, string.format("%s truncated (%d of %d bytes)", f.name, #body, f.size)
        end
        -- The real check. A Lua file that does not compile would break the
        -- plugin on next start, and a size match alone cannot catch that.
        if f.name:match("%.lua$") then
            local loader = loadstring or load
            local chunk, err = loader(body)
            if not chunk then
                return false, "would not compile: " .. f.name .. " (" .. tostring(err) .. ")"
            end
        end
        staged[#staged + 1] = { name = f.name, body = body }
    end
    if #staged == 0 then return false, "manifest listed no files" end

    -- Phase 2: write the staged copies. Still nothing live has changed.
    for _i, s in ipairs(staged) do
        local fh = io.open(dir .. "/" .. s.name .. ".new", "w")
        if not fh then return false, "cannot write in " .. dir end
        fh:write(s.body)
        fh:close()
    end

    -- Phase 3: swap. Keeping a .bak of each file is what makes a bad release
    -- recoverable from the device itself rather than from a cable.
    for _i, s in ipairs(staged) do
        os.remove(dir .. "/" .. s.name .. ".bak")
        os.rename(dir .. "/" .. s.name, dir .. "/" .. s.name .. ".bak")
        local ok = os.rename(dir .. "/" .. s.name .. ".new", dir .. "/" .. s.name)
        if not ok then
            os.rename(dir .. "/" .. s.name .. ".bak", dir .. "/" .. s.name) -- put it back
            return false, "install failed: " .. s.name
        end
    end
    return true, manifest.version
end

--- @param silent true when called on dashboard open — say nothing when there
--- is nothing to say, because an unasked-for popup on e-ink is an interruption.
function ReadingOS:checkForUpdate(silent)
    local manifest, err = self:updateManifest()
    if not manifest then
        if not silent then
            UIManager:show(InfoMessage:new { text = _("Sprawdzanie aktualizacji nie powiodło się: ") .. tostring(err or "?") })
        end
        return
    end

    local here = self:localVersion()
    if not versionNewer(manifest.version, here) then
        if not silent then
            UIManager:show(InfoMessage:new { text = string.format(_("Wszystko aktualne (v%s)."), here) })
        end
        return
    end

    track("update", "offered", manifest.version)
    UIManager:show(ConfirmBox:new {
        text = string.format(_("Jest ReadingOS v%s.\nMasz v%s.\n\nZainstalować teraz?"),
            manifest.version, here),
        ok_text = _("Zainstaluj"),
        cancel_text = _("Później"),
        ok_callback = function()
            local ok, result = self:performUpdate(manifest)
            if not ok then
                track("update", "failed", tostring(result))
                UIManager:show(InfoMessage:new {
                    text = _("Aktualizacja nie powiodła się, nic nie zmieniono:\n") .. tostring(result),
                })
                return
            end
            track("update", "installed", tostring(result))
            -- The new code is on disk but the old one is still in memory, so a
            -- restart is not cosmetic — it is when the update takes effect.
            local restarted = pcall(function() UIManager:askForRestart() end)
            if not restarted then
                UIManager:show(InfoMessage:new {
                    text = string.format(_("Zainstalowano v%s. Zrestartuj KOReader, żeby zadziałało."), tostring(result)),
                })
            end
        end,
    })
end

-- ------------------------------------------------------------ screensaver
--
-- The sleep screen: what is on us today, grouped by category and then by who
-- owns it, with a horizontal rule between owners, plus a lab band (traffic
-- overhead and the next visible ISS passes).
--
-- Every line measures itself before it is placed. The old tasksss lockscreen
-- sized its rows from the font size it *asked for*, which is not the height the
-- face renders at, so its rows ran into each other on the device. Nothing here
-- may reintroduce a guessed height.

local SS_TYPE = "readingos"
ReadingOS._ssType = SS_TYPE -- the settings screen toggles it
local SS_CACHE_FILE = DataStorage:getDataDir() .. "/cache/readingos-screensaver.json"

-- One knob for the whole sleep screen, in KOReader font units (DPI scaling
-- happens inside ssFace). Far smaller than the dashboard: nothing here is a tap
-- target, so density costs nothing and buys a whole day on one page.
-- 7 put every right-hand column at floor(7 * 0.85) = 5 px, in GRAY_5, on a
-- panel being read from across the room — the meta column was the part that
-- could not be read at all. 9 costs a couple of rows on a busy day, and the
-- "drop a whole category, count it in the footer" rule already handles that.
local SS_FONT = 6

local function ssFace(mult)
    return Font:getFace("cfont", Screen:scaleBySize(math.max(1, math.floor(SS_FONT * (mult or 1)))))
end

local function ssText(text, f, gray, max_width)
    return TextWidget:new {
        text = text,
        face = f,
        fgcolor = gray and Blitbuffer.COLOR_GRAY_5 or nil,
        max_width = max_width,
        -- TextWidget adds Size.padding.small above and below every line by
        -- default (8 px per line on a PW3); on a page that must fit whole
        -- categories that air cost SPRZĄTANIE its column.
        padding = 0,
    }
end

--- One line, left and right, sized to what the two widgets actually render as.
--- @return table widget, number height
local function ssLine(width, left, right, lface, rface, rgray)
    local gap = Screen:scaleBySize(8)
    local right_widget, rw = nil, 0
    if right and right ~= "" then
        right_widget = ssText(right, rface or lface, rgray, math.floor(width * 0.5))
        rw = right_widget:getSize().w
    end
    local left_widget = ssText(left, lface, false,
        math.max(Screen:scaleBySize(40), width - rw - gap))
    local h = left_widget:getSize().h
    if right_widget then h = math.max(h, right_widget:getSize().h) end

    local group = OverlapGroup:new { dimen = { w = width, h = h } }
    table.insert(group, LeftContainer:new { dimen = { w = width, h = h }, left_widget })
    if right_widget then
        table.insert(group, RightContainer:new { dimen = { w = width, h = h }, right_widget })
    end
    return group, h
end

--- @return table|nil data, boolean stale
function ReadingOS:ssFetch()
    local body = request("GET", baseUrl() .. "/api/readingos/screensaver")
    if body then
        local data = decode(body)
        if data then
            local encoded = encode({ timestamp = os.time(), data = data })
            if encoded then
                util.makePath(DataStorage:getDataDir() .. "/cache/")
                local f = io.open(SS_CACHE_FILE, "w")
                if f then f:write(encoded) f:close() end
            end
            return data, false
        end
    end
    -- Sleeping out of Wi-Fi range is the normal case, not an error: yesterday's
    -- duties with a stale marker beat a blank screen.
    local f = io.open(SS_CACHE_FILE, "r")
    if not f then return nil, false end
    local cached = decode(f:read("*all"))
    f:close()
    if not cached or not cached.data then return nil, false end
    if os.time() - (cached.timestamp or 0) > (tonumber(get("readingos_cache_max_age")) or 0) then
        return nil, false
    end
    -- When the cached copy was fetched, for the status line's "dane HH:MM".
    cached.data._cached_at = cached.timestamp
    return cached.data, true
end

--- Left and right widgets on one line, sized to what they actually render as.
--- ssLine's twin for rows that carry an icon or a stacked cell.
--- @return table widget, number height
local function ssPair(width, left_w, right_w)
    local h = left_w:getSize().h
    if right_w then h = math.max(h, right_w:getSize().h) end
    local group = OverlapGroup:new { dimen = { w = width, h = h } }
    table.insert(group, LeftContainer:new { dimen = { w = width, h = h }, left_w })
    if right_w then
        table.insert(group, RightContainer:new { dimen = { w = width, h = h }, right_w })
    end
    return group, h
end

--- Icon in front of a widget, sized to the widget's measured height, so an
--- icon can never make a row taller than its own text.
local function ssIconed(name, widget)
    return HorizontalGroup:new {
        align = "center",
        icon(name, widget:getSize().h),
        HorizontalSpan:new { width = Screen:scaleBySize(6) },
        widget,
    }
end

--- The v2.0 bottom band: KALENDARZ | NAD DOMEM | ISS, header + at most two
--- rows each (the server already cut them to two). Built and measured before
--- the task columns, so its height is reserved and the columns can never push
--- it off the screen. Planes and ISS still obey the "Pasek LAB" setting; the
--- calendar panel does not, it is task-adjacent information.
--- @return table|nil widget, number height
local function ssBand(cw, d, with_lab)
    local cal = type(d) == "table" and type(d.calendar) == "table" and d.calendar or nil
    local lab = with_lab and type(d) == "table" and type(d.lab) == "table" and d.lab or nil
    if not cal and not lab then return nil, 0 end

    local f_cat, f_row, f_meta = ssFace(1), ssFace(1), ssFace(0.85)
    local col_gap, sep_w = Screen:scaleBySize(14), Screen:scaleBySize(1)
    local pw = math.floor((cw - 2 * (2 * col_gap + sep_w)) / 3)
    local icon_w = Screen:scaleBySize(26) -- room an ssIconed prefix takes, for max_width
    local panels = {}

    local function panel(name, title)
        local p = { rows = {}, h = 0 }
        function p.put(w, h)
            p.rows[#p.rows + 1] = w
            p.h = p.h + h
        end
        p.put(ssPair(pw, ssIconed(name, ssText(title, f_cat, false, pw - icon_w))))
        p.put(VerticalSpan:new { width = Screen:scaleBySize(4) }, Screen:scaleBySize(4))
        panels[#panels + 1] = p
        return p
    end
    local function note(p, text)
        p.put(ssLine(pw, text, "", f_meta, nil, false))
    end

    if cal then
        local list = type(cal.rows) == "table" and cal.rows or {}
        local p = panel("calendar", string.format("KALENDARZ  (%d)", tonumber(cal.total) or #list))
        if #list == 0 then note(p, "brak wydarzeń") end
        for _, r in ipairs(list) do
            local meta = ssText(tostring(r.meta or ""), f_meta, false)
            local room = pw - meta:getSize().w - icon_w - Screen:scaleBySize(8)
            local timed = r.time and r.time ~= ""
            -- All-day rows carry no clock: nothing about them happens at a time.
            local body = ssText((timed and (r.time .. "  ") or "") .. tostring(r.text or "?"), f_row, false, room)
            p.put(ssPair(pw, ssIconed(timed and "clock" or "calendar", body), meta))
        end
    end

    if lab then
        local planes = type(lab.planes) == "table" and lab.planes or {}
        local p = panel("plane", string.format("NAD DOMEM  (%d)", tonumber(lab.overhead) or #planes))
        if #planes == 0 then note(p, "pusto") end
        for _, pl in ipairs(planes) do
            local route = (pl.route and pl.route ~= "") and ("  " .. pl.route) or ""
            p.put(ssPair(pw, ssIconed("plane",
                ssText(tostring(pl.flight or "?") .. route, f_row, false, pw - icon_w))))
            local detail = tostring(pl.dist or "")
            if pl.alt and pl.alt ~= "" then detail = detail .. "  |  " .. pl.alt end
            local indent = HorizontalGroup:new {
                HorizontalSpan:new { width = icon_w },
                ssText(detail, f_meta, true, pw - icon_w),
            }
            p.put(ssPair(pw, indent))
        end

        local iss = type(lab.iss) == "table" and lab.iss or {}
        local more = tonumber(lab.iss_more_today) or 0
        -- Passes printed in this panel; later ones are their own line below.
        local q = panel("satellite", string.format("ISS  (%d)", #iss))
        if #iss == 0 then note(q, "brak przelotów") end
        for _, s in ipairs(iss) do
            local when = (s.day and s.day ~= "dziś") and (s.day .. " ") or ""
            local el = ssText(tostring(s.el or ""), f_meta, false)
            local body = ssText(when .. tostring(s.time or "") .. "  " .. tostring(s.eta or ""), f_row, false,
                pw - el:getSize().w - icon_w - Screen:scaleBySize(8))
            q.put(ssPair(pw, ssIconed("satellite", body), el))
        end
        -- Only when the feed really has more passes later today.
        if more > 0 then note(q, string.format("kolejne dziś: %d", more)) end
    end

    local tallest = 0
    for _, p in ipairs(panels) do tallest = math.max(tallest, p.h) end
    local row = HorizontalGroup:new { align = "top" }
    for i, p in ipairs(panels) do
        if i > 1 then
            table.insert(row, HorizontalSpan:new { width = col_gap })
            table.insert(row, LineWidget:new {
                dimen = Geom:new { w = sep_w, h = tallest },
                background = Blitbuffer.COLOR_GRAY_5,
            })
            table.insert(row, HorizontalSpan:new { width = col_gap })
        end
        table.insert(row, VerticalGroup:new { align = "left", unpack(p.rows) })
    end
    local top = Screen:scaleBySize(6)
    return VerticalGroup:new {
        align = "left",
        rule(cw),
        VerticalSpan:new { width = top },
        row,
    }, Screen:scaleBySize(2) + top + tallest
end

--- Turn the screen sideways for the sleep/lock screen, remembering what it was.
---
--- The restore path is KOReader's own: ScreenSaverWidget:onCloseWidget puts
--- Device.orig_rotation_mode back on wake, so a redraw on an RTC wake (which
--- re-enters this while already sideways) must not overwrite it — hence the
--- "only when currently upright" test. LockView restores it by hand.
--- @return boolean rotated
local function ssEnterLandscape()
    if not get("readingos_ss_landscape") then return false end
    local ok, rotated = pcall(function()
        local mode = Screen:getRotationMode()
        if mode % 2 == 1 then return false end -- already in some landscape
        Device.orig_rotation_mode = mode
        Screen:setRotationMode(Screen.DEVICE_ROTATED_CLOCKWISE)
        return true
    end)
    return ok and rotated or false
end

local function ssRestoreRotation()
    if not Device.orig_rotation_mode then return end
    pcall(function() Screen:setRotationMode(Device.orig_rotation_mode) end)
    Device.orig_rotation_mode = nil
end

-- The TERAZ view on screen, if any (set in LockView:init, cleared when it
-- closes). The sleep screen closes it before drawing: TERAZ's own onSuspend
-- runs only after the sleep page is up, and its rotation restore then turned
-- that landscape page upright, half drawn over TERAZ (PW3, 2026-10-21).
local open_teraz = nil
local function closeOpenTeraz()
    if open_teraz then open_teraz:onClose() end
    -- KUCHNIA holds the screen sideways the same way (its own saved mode).
    -- Asleep, it must not light the panel under the sleep page (Q86).
    if Kitchen.open then
        Kitchen.open.sleeping = true
        Kitchen.open:onClose()
    end
end

--- One category column: JEDZENIE / SPRZĄTANIE / PRADA at the top, owner
--- sub-sections below it separated by a dashed rule. Leo picked design A's
--- boxes with design C's split, so the box is the page's own frame and the
--- vertical rules between columns — not a card floating per category.
--- @return table[] rows { widget, height }, number height
local function ssColumn(width, g, f)
    local out, h = {}, 0
    local function put(widget, height)
        out[#out + 1] = { widget, height }
        h = h + height
    end

    local title = string.format("%s  (%s)", tostring(g.cat or "?"), tostring(g.total or ""))
    local head = ssText(title, f.cat, false, width - Screen:scaleBySize(40))
    put(ssPair(width, (g.icon and g.icon ~= "") and ssIconed(g.icon, head) or head))
    put(rule(width), Screen:scaleBySize(2))
    put(VerticalSpan:new { width = Screen:scaleBySize(5) }, Screen:scaleBySize(5))

    for i, person in ipairs(g.people or {}) do
        -- A blank line between owners, not a dashed rule. The name is already a
        -- heading; the rule was a second separator drawn over the first one.
        if i > 1 then
            put(VerticalSpan:new { width = Screen:scaleBySize(9) }, Screen:scaleBySize(9))
        end
        -- No per-owner "(2)": the category total is in the column head, and a
        -- count of the rows printed directly underneath it is not information.
        put(ssLine(width, tostring(person.who or ""), "", f.who))
        for _, r in ipairs(person.rows or {}) do
            local left = string.format("  %s %s %s", tostring(r.sym or "\u{00B7}"),
                (r.time and r.time ~= "") and r.time or "     ", tostring(r.text or "?"))
            -- Meta in black: this column says "2 dni po terminie", which is the
            -- reason the row is on the screen at all.
            put(ssLine(width, left, tostring(r.meta or ""), f.row, f.meta, false))
        end
    end
    return out, h
end

--- Sleep screen v3: a face in the same size steps as ssFace, but bold. Like
--- ssFace it hands Font:getFace an already-scaled size, and getFace scales it
--- again, so every height built from it is measured, never computed.
local function ssFaceBold(mult)
    return Font:getFace("tfont", Screen:scaleBySize(math.max(1, math.floor(SS_FONT * (mult or 1)))))
end

--- Payload strings only: KOReader's JSON decoder turns null into a truthy
--- sentinel table, which must read as "absent", not as text.
local function ssStr(v)
    if type(v) == "string" then return v end
    if type(v) == "number" then return tostring(v) end
    return ""
end

--- A task id from the payload, or nil: numbers and strings only, so the JSON
--- null sentinel (a truthy table) can never become a tappable row.
local function ssId(v)
    if type(v) == "number" or (type(v) == "string" and v ~= "") then return v end
    return nil
end

--- Text that wraps to at most `lines` lines and ends in an ellipsis when it
--- had to be cut. Measured off a free-height widget first: the real line height
--- is whatever TextBoxWidget says it is, never a number computed here.
local function ssBox(text, face, width, fg, lines)
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local function make(h)
        return TextBoxWidget:new {
            text = text, face = face, width = width, line_height = 0.1,
            fgcolor = fg, height = h, height_overflow_show_ellipsis = h ~= nil,
        }
    end
    local tw = make(nil)
    local lh = tw.line_height_px or tw:getSize().h
    if tw:getSize().h > lines * lh + math.floor(lh / 2) then
        if tw.free then tw:free() end
        tw = make(lines * lh)
    end
    return tw
end

--- One category card's content, laid out inside iw x ih (the card's inner box).
--- Top-down, each widget measured before it is added; the first section that
--- does not fit stops everything after it, and the rows left out are counted
--- into the strip pinned to the card's bottom. The strip's height is reserved
--- up front whenever it will be needed (another person's task, or an overflow
--- found on the first pass), so content can never push it out of the card.
--- @return table widget exactly ih tall, table stats { rows, hidden, strip }
local function ssCardBody(iw, ih, c, f, hits, ox, oy)
    local sp = function(px) return Screen:scaleBySize(px) end
    local mine = tonumber(c.mine) or 0
    local now = type(c.now) == "table" and c.now or {}
    local later = type(c.later) == "table" and c.later or {}
    local other = type(c.other) == "table" and c.other or nil
    local other_line = other and ssStr(other.line) ~= "" and
        (ssStr(other.who) .. ": " .. ssStr(other.line)) or nil

    -- ---- fixed head
    local count = mine > 0 and ssText(string.format("%d dziś", mine), f.meta, false) or nil
    local cat = ssText(ssStr(c.cat), f.cat, false,
        math.max(sp(40), iw - (count and count:getSize().w or 0) - sp(8) - sp(30)))
    local head_left = cat
    if ssStr(c.icon) ~= "" then head_left = ssIconed(c.icon, cat) end
    local head, head_h = ssPair(iw, head_left, count)
    local fixed = { { head, head_h }, { VerticalSpan:new { width = sp(4) }, sp(4) } }
    if mine == 0 then
        local ok = ssIconed("check", ssText("nic na Ciebie", f.zero, false, iw - sp(40)))
        local oh = ok:getSize().h
        fixed[#fixed + 1] = { ok, oh }
    end

    -- ---- sections: { head widgets, rows }, rows = { widget, height }
    local sections = {}
    local row_gap = sp(4)
    if #now > 0 then
        local label = ssText("MOŻESZ TERAZ", f.label, true, iw)
        local rows = {}
        for _, r in ipairs(now) do
            local when = ssText(ssStr(r.when), f.when, false, math.floor(iw * 0.4))
            local wide = ssStr(r.when) ~= "" and (when:getSize().w + sp(10)) or 0
            local side = ssText("0", f.now, false):getSize().h
            local bs = sp(2)
            local box = FrameContainer:new {
                bordersize = bs, radius = sp(3), padding = 0, margin = 0,
                background = Blitbuffer.COLOR_WHITE,
                LineWidget:new {
                    dimen = Geom:new { w = side - 2 * bs, h = side - 2 * bs },
                    background = Blitbuffer.COLOR_WHITE,
                },
            }
            local text = ssBox(ssStr(r.text), f.now, math.max(sp(60), iw - side - sp(8) - wide), nil, 2)
            local left = HorizontalGroup:new { align = "top", box, HorizontalSpan:new { width = sp(8) }, text }
            local w, h = ssPair(iw, left, ssStr(r.when) ~= "" and when or nil)
            rows[#rows + 1] = { w, h, ssId(r.id), ssStr(r.text) }
        end
        sections[#sections + 1] = { head = { { label, label:getSize().h } }, rows = rows }
    end
    if #later > 0 then
        local label = ssText("PÓŹNIEJ", f.label, true, iw)
        local lead = { { VerticalSpan:new { width = sp(4) }, sp(4) },
                       { rule(iw, true), sp(1) },
                       { VerticalSpan:new { width = sp(4) }, sp(4) },
                       { label, label:getSize().h } }
        local timew = ssText("00:00", f.later, false):getSize().w + sp(8)
        local rows = {}
        for _, r in ipairs(later) do
            local tag, tagw = nil, 0
            if r.both == true then
                tag = FrameContainer:new {
                    bordersize = sp(1), radius = sp(2), padding = sp(1), margin = 0,
                    background = Blitbuffer.COLOR_WHITE,
                    ssText("OBOJE", f.meta, false),
                }
                tagw = tag:getSize().w + sp(8)
            end
            local text = ssBox(ssStr(r.text), f.later, math.max(sp(60), iw - timew - tagw), nil, 2)
            -- Fixed-width time column: the time padded out to the widest "00:00".
            local time = ssText(ssStr(r.time), f.later, false, timew)
            local left = HorizontalGroup:new { align = "top", time,
                HorizontalSpan:new { width = math.max(0, timew - time:getSize().w) }, text }
            local w, h = ssPair(iw, left, tag)
            rows[#rows + 1] = { w, h, ssId(r.id), ssStr(r.text) }
        end
        sections[#sections + 1] = { head = lead, rows = rows }
    end

    -- ---- the strip: built for its height, text filled in per pass
    local strip_pad = sp(3)
    local function makeStrip(parts)
        local t = TextWidget:new {
            text = table.concat(parts, "  \u{00B7}  "), face = f.meta,
            fgcolor = Blitbuffer.COLOR_WHITE, max_width = iw - 2 * strip_pad, padding = 0,
        }
        return FrameContainer:new {
            background = Blitbuffer.COLOR_BLACK, bordersize = 0, margin = 0,
            padding = strip_pad, width = iw, t,
        }
    end
    local strip_probe = makeStrip({ "JESZCZE +0" })
    local strip_h = strip_probe:getSize().h
    local strip_gap = sp(6)

    local function fill(reserve)
        local used, out, shown, hidden, stopped = 0, {}, 0, 0, false
        local rects = {} -- y of every row drawn, off the same measured heights as `used`
        for _, e in ipairs(fixed) do
            out[#out + 1] = e[1]; used = used + e[2]
        end
        local avail = ih - reserve
        for _, s in ipairs(sections) do
            if stopped then
                hidden = hidden + #s.rows
            else
                local heads = 0
                for _, e in ipairs(s.head) do heads = heads + e[2] end
                local first = s.rows[1] and s.rows[1][2] or 0
                if used + heads + row_gap + first > avail then
                    stopped = true
                    hidden = hidden + #s.rows
                else
                    for _, e in ipairs(s.head) do out[#out + 1] = e[1]; used = used + e[2] end
                    for _, r in ipairs(s.rows) do
                        if not stopped and used + row_gap + r[2] <= avail then
                            out[#out + 1] = VerticalSpan:new { width = row_gap }
                            out[#out + 1] = r[1]
                            rects[#rects + 1] = { y = used + row_gap, h = r[2], id = r[3], label = r[4] }
                            used = used + row_gap + r[2]
                            shown = shown + 1
                        else
                            stopped = true
                            hidden = hidden + 1
                        end
                    end
                end
            end
        end
        return out, used, shown, hidden, rects
    end

    local reserve = other_line and (strip_h + strip_gap) or 0
    local out, used, shown, hidden, rects = fill(reserve)
    if hidden > 0 and reserve == 0 then
        reserve = strip_h + strip_gap
        out, used, shown, hidden, rects = fill(reserve)
    end
    -- TERAZ hit regions: the row's measured box, stretched by half the gap on
    -- each side so neighbours touch but never overlap (y2 is exclusive).
    if hits then
        for _, r in ipairs(rects) do
            if r.id ~= nil then
                hits[#hits + 1] = {
                    kind = "task", id = r.id, label = r.label,
                    x1 = ox, x2 = ox + iw,
                    y1 = oy + r.y - math.floor(row_gap / 2),
                    y2 = oy + r.y + r.h + math.floor(row_gap / 2),
                }
            end
        end
    end
    local stats = { rows = shown, hidden = hidden, strip = reserve > 0 }
    if reserve > 0 then
        local parts = {}
        if hidden > 0 then parts[#parts + 1] = string.format("JESZCZE +%d", hidden) end
        if other_line then parts[#parts + 1] = other_line end
        local pad_h = ih - used - strip_h
        if pad_h > 0 then out[#out + 1] = VerticalSpan:new { width = pad_h } end
        out[#out + 1] = makeStrip(parts)
    elseif ih - used > 0 then
        -- Every card is the full height of its cell, so the borders line up.
        out[#out + 1] = VerticalSpan:new { width = ih - used }
    end
    return VerticalGroup:new { align = "left", unpack(out) }, stats
end

--- Sleep screen v3 layout B: the categories as a 2x2 grid of bordered cards
--- filling grid_h. Landscape or portrait, always two by two.
--- @return table widget, number height
local function ssCards(cw, grid_h, cards, hits, gx, gy)
    local sp = function(px) return Screen:scaleBySize(px) end
    local gap, bs, pd = sp(10), sp(2), sp(8)
    local card_w = math.floor((cw - gap) / 2)
    local card_h = math.floor((grid_h - gap) / 2)
    local iw, ih = card_w - 2 * (bs + pd), card_h - 2 * (bs + pd)
    local f = {
        cat = ssFace(1.1), meta = ssFace(0.8), label = ssFace(0.8),
        now = ssFaceBold(1.4) or ssFace(1.4), when = ssFace(0.85),
        later = ssFace(1.0), zero = ssFaceBold(1.2) or ssFace(1.2),
    }
    local grid = VerticalGroup:new { align = "left" }
    for r = 0, 1 do
        local line = HorizontalGroup:new { align = "top" }
        for col = 0, 1 do
            local c = cards[r * 2 + col + 1]
            if col == 1 then table.insert(line, HorizontalSpan:new { width = gap }) end
            local body = VerticalSpan:new { width = ih }
            if type(c) == "table" then
                body = ssCardBody(iw, ih, c, f, hits,
                    (gx or 0) + col * (card_w + gap) + bs + pd,
                    (gy or 0) + r * (card_h + gap) + bs + pd)
            end
            table.insert(line, FrameContainer:new {
                bordersize = bs, radius = sp(8), padding = pd, margin = 0,
                background = Blitbuffer.COLOR_WHITE,
                body,
            })
        end
        table.insert(grid, line)
        if r == 0 then table.insert(grid, VerticalSpan:new { width = gap }) end
    end
    return grid, 2 * card_h + gap
end

--- @param lock_label string|nil replaces the footer's right-hand text when the
---   screen is being held open on purpose (see LockView).
--- @param opts table|nil TERAZ only: { teraz = true, hits = {} (filled with tap
---   regions in screen coordinates), strip = { prefix, label, time, dim } }.
---   Adds the X top right and the undo line; the line's height comes out of
---   the card grid, never out of the type.
function ReadingOS:ssWidget(d, stale, lock_label, opts)
    local W, H = Screen:getWidth(), Screen:getHeight()
    local teraz = type(opts) == "table" and opts.teraz == true
    local hits = teraz and opts.hits or nil
    if hits then for i = #hits, 1, -1 do hits[i] = nil end end
    local pad = Screen:scaleBySize(14)
    local box = Screen:scaleBySize(2)      -- the page's own frame, design A
    local cw = W - 2 * (pad + box)
    local f_big, f_head, f_cat, f_who = ssFace(1.5), ssFace(1.3), ssFace(1.1), ssFace(1)
    local f_row, f_meta = ssFace(1), ssFace(0.8)
    local sep_w = Screen:scaleBySize(1)
    -- v3 payload: one card per category. Absent in a cached v2 payload, which
    -- keeps the column layout below exactly as it was.
    local cards = type(d) == "table" and type(d.cards) == "table" and d.cards or nil
    local rows, used = {}, 0
    local function add(widget, height)
        rows[#rows + 1] = widget
        used = used + height
    end
    local function gap(px)
        local h = Screen:scaleBySize(px)
        add(VerticalSpan:new { width = h }, h)
    end
    local function hspan(px) return HorizontalSpan:new { width = Screen:scaleBySize(px) } end
    local function vrule(h)
        return LineWidget:new { dimen = Geom:new { w = sep_w, h = h }, background = Blitbuffer.COLOR_GRAY_5 }
    end
    --- Items side by side; widths summed by hand so nothing re-measures a group
    --- after it was built.
    local function strip(items)
        local w = 0
        for _, it in ipairs(items) do w = w + it:getSize().w end
        return HorizontalGroup:new { align = "center", unpack(items) }, w
    end

    -- ---- header: date | clock | weather cells ... battery.
    local clock = os.date("%H:%M")
    local batt = ""
    local ok_b, cap = pcall(function() return Device:getPowerDevice():getCapacity() end)
    if ok_b and type(cap) == "number" then batt = string.format("\u{26A1} %d%%", cap) end
    local batt_w = ssText(batt ~= "" and batt or " ", f_head)
    local date_w = ssText(plDate():upper(), f_big)
    local dh = date_w:getSize().h
    local head = { date_w, hspan(12), vrule(dh), hspan(12), ssText(clock, f_big) }
    local head_w = 0
    for _, it in ipairs(head) do head_w = head_w + it:getSize().w end
    local head_right = batt_w
    local x_w, status_w = 0, 0
    local gear, gear_w = nil, 0
    if teraz then
        -- The one close control every ReadingOS screen shares, top right.
        local x_icon = icon("close", dh)
        x_w = x_icon:getSize().w
        -- "stan na HH:MM" (S4) + the ⚙ button (2.18.2): both open the one settings screen
        local at = opts.status_at or os.time()
        local status = ssText("stan na " .. ReadingOS._Kitchen.clock(at), f_head)
        gear = ReadingOS._Kitchen.settingsBtn(dh)
        gear_w = gear:getSize().w
        status_w = status:getSize().w + hspan(14):getSize().w
        head_right = HorizontalGroup:new { align = "center", status, hspan(14), gear, hspan(14), batt_w, hspan(14), x_icon }
    end
    local room = cw - head_right:getSize().w - Screen:scaleBySize(16)
    local weather = get("readingos_show_weather") and type(d) == "table" and type(d.weather) == "table" and d.weather or nil
    -- Cells drop from the right when the panel runs out of width — wind first,
    -- temperature last. Never a guessed or partial number.
    for i, c in ipairs(weather and weather.cells or {}) do
        local big = tostring(c.big or "")
        if i == 1 and weather.stale then big = big .. " \u{00B7}" end -- same marker as the dashboard
        local stack = { ssText(big, f_who) }
        if c.small and c.small ~= "" then stack[2] = ssText(c.small, f_meta, true) end
        local cell = HorizontalGroup:new {
            align = "center",
            icon(tostring(c.icon or "cloud"), dh),
            hspan(6),
            VerticalGroup:new { align = "left", unpack(stack) },
        }
        local extra = Screen:scaleBySize(28) + sep_w + cell:getSize().w
        if head_w + extra > room then break end
        for _, it in ipairs({ hspan(14), vrule(dh), hspan(14), cell }) do head[#head + 1] = it end
        head_w = head_w + extra
    end
    local head_row, head_row_h = ssPair(cw, (strip(head)), head_right)
    add(head_row, head_row_h)
    if hits then
        -- Generous: nothing else lives in the top 14 px below the header.
        hits[#hits + 1] = {
            kind = "close",
            x1 = W - (pad + box) - x_w - Screen:scaleBySize(36), x2 = W,
            y1 = 0, y2 = pad + box + head_row_h + Screen:scaleBySize(14),
        }
        local sx2 = W - (pad + box) - x_w - Screen:scaleBySize(36)
        local hy2 = pad + box + head_row_h + Screen:scaleBySize(14)
        -- ⚙ sits left of the battery: [status][⚙][battery][X] (head_right's order)
        local R, g14 = W - (pad + box), Screen:scaleBySize(14)
        local gear_r = R - x_w - g14 - batt_w:getSize().w - g14
        local gear_x1 = gear_r - gear_w - Screen:scaleBySize(7)
        local gear_x2 = math.min(gear_r + Screen:scaleBySize(7), sx2)
        hits[#hits + 1] = { kind = "settings", label = "gear", x1 = gear_x1, x2 = gear_x2, y1 = 0, y2 = hy2 }
        hits[#hits + 1] = {
            kind = "settings",
            x1 = W - (pad + box) - head_right:getSize().w - Screen:scaleBySize(8), x2 = gear_x1,
            y1 = 0, y2 = hy2,
        }
    end
    gap(4)
    add(rule(cw), Screen:scaleBySize(2))
    gap(5)

    -- ---- status: DZIŚ summary | nearest event ... cache marker.
    local totals = (d and d.totals) or {}
    local summary = d and d.summary
    if cards and type(d.head) == "string" and d.head ~= "" then summary = d.head end
    if not summary then -- a pre-v2.0 payload still sitting in the cache file
        local n = tonumber(totals.tasks) or 0
        local m10, m100 = n % 10, n % 100
        summary = string.format("%d %s", n, n == 1 and "zadanie"
            or (m10 >= 2 and m10 <= 4 and not (m100 >= 12 and m100 <= 14)) and "zadania" or "zadań")
        if (tonumber(totals.past) or 0) > 0 then
            summary = summary .. string.format(" \u{00B7} %d po terminie", totals.past)
        end
    end
    local right_w
    if stale then
        local at = d and tonumber(d._cached_at)
        local marker = ssText("cache", f_meta)
        right_w = HorizontalGroup:new {
            align = "center",
            icon("warn", marker:getSize().h * 2),
            hspan(6),
            VerticalGroup:new {
                align = "left",
                marker,
                ssText(at and ("dane " .. os.date("%H:%M", at)) or "dane ?", f_meta, true),
            },
        }
    end
    local status, status_w = { ssText("DZIŚ", f_head), hspan(12), ssText(summary, f_row) }, 0
    for _, it in ipairs(status) do status_w = status_w + it:getSize().w end
    local nx = type(d) == "table" and type(d.calendar) == "table" and d.calendar.next or nil
    if type(nx) == "table" and nx.line then
        local label = ssText("NAJBLIŻSZE", f_meta)
        local lh = ssText(nx.line, f_row):getSize().h
        local fixed = Screen:scaleBySize(28) + sep_w + lh + Screen:scaleBySize(6)
            + label:getSize().w + Screen:scaleBySize(8)
        local avail = cw - status_w - fixed - (right_w and right_w:getSize().w + Screen:scaleBySize(16) or 0)
        -- Too narrow to say anything useful → leave it to the KALENDARZ panel.
        if avail > Screen:scaleBySize(120) then
            for _, it in ipairs({ hspan(14), vrule(lh), hspan(14), icon("clock", lh), hspan(6),
                label, hspan(8), ssText(nx.line, f_row, false, avail) }) do
                status[#status + 1] = it
            end
        end
    end
    add(ssPair(cw, (strip(status)), right_w))
    gap(5)
    add(rule(cw), Screen:scaleBySize(2))
    gap(6)

    -- The bottom band is measured up front and its height reserved, so a long
    -- task list pushes rows out of itself rather than pushing the band off.
    local band, band_h = nil, 0
    if not cards then band, band_h = ssBand(cw, d, get("readingos_ss_lab")) end
    local footer_h = ssText("readingos", f_who):getSize().h + Screen:scaleBySize(1) + Screen:scaleBySize(4)
    -- TERAZ: "ostatnio ... COFNIJ", always present (dimmed when nothing can be
    -- undone). Built now so its measured height comes off the card grid.
    local undo_row, undo_h
    if teraz and type(opts.strip) == "table" then
        local st = opts.strip
        local dim = st.dim == true
        -- live = the black button (2.18.2), same size as the outlined one; dim stays outlined grey
        local btn = not dim and ReadingOS.blackBtn("COFNIJ", f_who, Screen:scaleBySize(6), Screen:scaleBySize(6))
            or FrameContainer:new {
            bordersize = Screen:scaleBySize(2), radius = Screen:scaleBySize(4),
            padding = Screen:scaleBySize(4), margin = 0, background = Blitbuffer.COLOR_WHITE,
            color = dim and Blitbuffer.COLOR_GRAY_5 or nil,
            ssText("COFNIJ", f_who, dim),
        }
        local prefix = ssText(ssStr(st.prefix), f_row, dim)
        local tm = ssStr(st.time) ~= "" and ssText(ssStr(st.time), f_meta, true) or nil
        local avail = cw - btn:getSize().w - prefix:getSize().w - Screen:scaleBySize(40)
            - (tm and tm:getSize().w + Screen:scaleBySize(8) or 0)
        local left = { prefix }
        if ssStr(st.label) ~= "" and avail > Screen:scaleBySize(60) then
            left[#left + 1] = hspan(8)
            left[#left + 1] = ssText(ssStr(st.label), f_row, dim, avail)
        end
        if tm then left[#left + 1] = hspan(8); left[#left + 1] = tm end
        undo_row, undo_h = ssPair(cw, (strip(left)), btn)
    end
    local undo_block = undo_row and (undo_h + Screen:scaleBySize(8)) or 0
    local budget = H - 2 * (pad + box) - used - band_h - footer_h - undo_block
    local skipped = 0
    -- One column per category, side by side, the way both mockups read it. On a
    -- portrait screen there is no room for that, so the categories stack and the
    -- page is the old single column.
    local groups = cards and {} or (d and d.groups) or {}
    local ncols = W > H and math.max(1, math.min(3, #groups)) or 1
    local col_gap = Screen:scaleBySize(14)
    local sep_w = Screen:scaleBySize(1)
    local cat_gap = Screen:scaleBySize(10)
    local colw = math.floor((cw - (ncols - 1) * (2 * col_gap + sep_w)) / ncols)
    local cols, col_h = {}, {}
    for i = 1, ncols do cols[i] = {}; col_h[i] = 0 end
    local faces = { cat = f_cat, who = f_who, row = f_row, meta = f_meta }

    for gi, g in ipairs(groups) do
        local widgets, ch = ssColumn(colw, g, faces)
        -- Category i goes to column i, so the page reads left-to-right in the
        -- order the server sent. Past the third (there are three categories by
        -- design) they stack under the shortest column.
        local pick = gi <= ncols and gi or 1
        for i = 2, ncols do
            if gi > ncols and col_h[i] < col_h[pick] then pick = i end
        end
        local lead = #cols[pick] > 0 and cat_gap or 0
        -- Whole categories in or out: half a category on a screen that cannot
        -- scroll reads as data loss, not as a cut.
        if col_h[pick] + lead + ch <= budget then
            if lead > 0 then table.insert(cols[pick], VerticalSpan:new { width = lead }) end
            for _, w in ipairs(widgets) do table.insert(cols[pick], w[1]) end
            col_h[pick] = col_h[pick] + lead + ch
        else
            -- v2.0 counts categories, matching "+N kategoria dalej".
            skipped = skipped + 1
        end
    end

    local tallest = 0
    for i = 1, ncols do tallest = math.max(tallest, col_h[i]) end

    if cards then
        local grid_h = budget - Screen:scaleBySize(6)
        local grid, gh = ssCards(cw, grid_h, cards, hits, pad + box, pad + box + used)
        add(grid, gh)
        gap(6)
        if undo_row then
            if hits then
                hits[#hits + 1] = {
                    kind = "undo",
                    x1 = math.floor(W / 2), x2 = W,
                    y1 = pad + box + used - Screen:scaleBySize(4),
                    y2 = pad + box + used + undo_h + Screen:scaleBySize(4),
                }
            end
            add(undo_row, undo_h)
            gap(2)
        end
    elseif #groups == 0 then
        add(ssLine(cw, "nic na dziś", "", f_cat))
        gap(6)
    elseif tallest > 0 then
        local row = HorizontalGroup:new { align = "top" }
        for i = 1, ncols do
            if i > 1 then
                table.insert(row, HorizontalSpan:new { width = col_gap })
                -- The rule runs the full height of the tallest column, so the
                -- three categories read as one table and not as three lists
                -- that happen to be next to each other.
                table.insert(row, LineWidget:new {
                    dimen = Geom:new { w = sep_w, h = tallest },
                    background = Blitbuffer.COLOR_GRAY_5,
                })
                table.insert(row, HorizontalSpan:new { width = col_gap })
            end
            table.insert(row, VerticalGroup:new { align = "left", unpack(cols[i]) })
        end
        add(row, tallest)
        gap(6)
    end

    if band then add(band, band_h) end

    -- ---- footer, pinned to the bottom by whatever space is left over.
    local slack = H - 2 * (pad + box) - used - footer_h
    if slack > 0 then add(VerticalSpan:new { width = slack }, slack) end
    add(rule(cw, true), Screen:scaleBySize(1))
    gap(4)
    local ok_v, ver = pcall(function() return self:localVersion() end)
    local mid = "v" .. (ok_v and tostring(ver) or "?") .. " \u{00B7} " .. clock
    if skipped > 0 then
        local word = skipped == 1 and "kategoria" or (skipped <= 4 and "kategorie" or "kategorii")
        mid = mid .. string.format(" \u{00B7} +%d %s dalej", skipped, word)
    end
    local left_w = HorizontalGroup:new { align = "center", ssText("readingos", f_who), hspan(12), ssText(mid, f_meta, true) }
    local footer_right
    if lock_label then
        footer_right = ssText(lock_label, f_who)
    elseif teraz then
        footer_right = ssText("TERAZ", f_who)
    else
        local rtc = tonumber(get("readingos_ss_refresh_rtc")) or 0
        if rtc > 0 then
            footer_right = ssIconed("refresh", ssText("odśwież za " .. math.floor(rtc / 60) .. " min", f_meta, true))
        end
    end
    add(ssPair(cw, left_w, footer_right))

    -- The page is one box: header band, ruled columns, bottom band, all inside
    -- a single frame (design A). Margin, not padding, keeps the border off the
    -- very edge of the panel, where a Kindle bezel eats a hairline.
    return FrameContainer:new {
        background = Blitbuffer.COLOR_WHITE,
        bordersize = box,
        margin = 0,
        radius = 0,
        padding = pad,
        width = W,
        height = H,
        VerticalGroup:new { align = "left", unpack(rows) },
    }
end

--- Take over KOReader's sleep screen when it is set to ours. Screensaver and
--- RTC-wakeup plumbing follows tasksss.koplugin, which is proven on this device.
function ReadingOS:patchScreensaver()
    local plugin = self
    local Screensaver = require("ui/screensaver")
    if Screensaver._orig_show_before_readingos then return end
    Screensaver._orig_show_before_readingos = Screensaver.show

    Screensaver.show = function(ss)
        -- TERAZ and KUCHNIA first, before ANY sleep page — ours, the cover
        -- fallback below, or another sleep type: they hold the screen sideways,
        -- and KOReader's own page would save "sideways" as the mode to wake
        -- into (PW3 2026-11-15: dashboard drawn sideways on wake).
        closeOpenTeraz()
        if G_reader_settings:readSetting("screensaver_type") ~= SS_TYPE then
            return Screensaver._orig_show_before_readingos(ss)
        end
        ss.screensaver_type = SS_TYPE
        plugin:scheduleScreensaverRefresh()

        if ss.screensaver_widget then
            UIManager:close(ss.screensaver_widget)
            ss.screensaver_widget = nil
        end
        Device.screen_saver_mode = true

        local function draw()
            local data, is_stale = plugin:ssFetch()
            if not data then
                -- Nothing to say is not a reason to leave a half-drawn page:
                -- hand the screen back to KOReader's own cover screensaver.
                logger.warn("ReadingOS: no screensaver data, falling back to cover")
                Device.screen_saver_mode = false
                G_reader_settings:saveSetting("screensaver_type", "cover")
                Screensaver:setup()
                Screensaver._orig_show_before_readingos(ss)
                G_reader_settings:saveSetting("screensaver_type", SS_TYPE)
                return
            end
            -- Sideways before the widget is built: every row measures itself
            -- against Screen:getWidth(), which is only 1448 once we are turned.
            ssEnterLandscape()
            local ScreenSaverWidget = require("ui/widget/screensaverwidget")
            ss.screensaver_widget = ScreenSaverWidget:new {
                widget = plugin:ssWidget(data, is_stale),
                background = Blitbuffer.COLOR_WHITE,
                covers_fullscreen = true,
            }
            ss.screensaver_widget.modal = true
            ss.screensaver_widget.dithered = true
            UIManager:show(ss.screensaver_widget, "full")
        end

        local NetworkMgr = require("ui/network/manager")
        if NetworkMgr:isOnline() then
            draw()
        elseif (G_reader_settings:readSetting("wifi_enable_action") or "prompt") == "turn_on" then
            local ok = pcall(function() NetworkMgr:goOnlineToRun(draw) end)
            if not ok then draw() end
        else
            draw() -- cache path
        end
    end
end

--- Inject "Ekran ReadingOS podczas snu" into KOReader's wallpaper submenu.
function ReadingOS:patchDofile()
    if _G._orig_dofile_before_readingos then return end
    local orig_dofile = dofile
    _G._orig_dofile_before_readingos = orig_dofile

    _G.dofile = function(filepath)
        local result = orig_dofile(filepath)
        if filepath and filepath:match("screensaver_menu%.lua$") then
            if result and result[1] and result[1].sub_item_table then
                table.insert(result[1].sub_item_table, 6, {
                    text = _("Ekran ReadingOS podczas snu"),
                    checked_func = function()
                        return G_reader_settings:readSetting("screensaver_type") == SS_TYPE
                    end,
                    callback = function()
                        G_reader_settings:saveSetting("screensaver_type", SS_TYPE)
                    end,
                    radio = true,
                })
            end
            _G.dofile = orig_dofile
            _G._orig_dofile_before_readingos = nil
        end
        return result
    end
end

-- ------------------------------------------------------------ lock screen
--
-- The sleep screen on demand: the same widget, awake, with every gesture
-- swallowed except the padlock in the bottom-right corner.
--
-- Leo's hard condition is that it must be impossible to lock yourself out of
-- the device, so all four escape hatches stay open:
--   1. the padlock unlocks with one tap,
--   2. the lock auto-expires (readingos_lock_minutes),
--   3. the state is never persisted — a reboot always comes up unlocked,
--   4. the physical power button is untouched (hardware suspend).

-- TERAZ (mode = "teraz") reuses this class: same widget, same keep-awake and
-- tick, but live and tappable (a task row = done, COFNIJ, X top right) and it
-- stays up until closed, until readingos_teraz_minutes, or the battery guard.
-- mode = nil is the lock above and behaves exactly as before.

local LockView = InputContainer:extend {
    plugin = nil,
    data = nil,
    stale = nil,
    mode = nil,
    hist = nil,   -- TERAZ: last GET /history payload, nil when offline
    last = nil,   -- TERAZ: { label, at, undone } of this session's last action
    until_ts = nil,   -- runtime only, deliberately never written to settings
    tick = nil,
}

function LockView:init()
    ssEnterLandscape() -- before dimen: the hit region is measured off the turned screen
    self.dimen = Geom:new { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true
    self.modal = true
    -- Phone Companion V2: tagged "lock", not a generic screen — executeRemoteCommand
    -- refuses every command outright while this is on top. The lock screen exists to
    -- hide content until an on-device unlock; a remote command bypassing it from a
    -- merely-paired phone (no on-device proof at command time) would defeat that.
    self.teraz = self.mode == "teraz"
    self.readingos_screen = self.teraz and "teraz" or "lock"
    if self.teraz then open_teraz = self end
    self.opened_at = os.time()
    if self.teraz then
        local limit = tonumber(get("readingos_teraz_minutes")) or 0
        self.until_ts = limit > 0 and (os.time() + limit * 60) or nil -- nil = no limit
    else
        local minutes = math.max(1, tonumber(get("readingos_lock_minutes")) or 30)
        self.until_ts = os.time() + minutes * 60
    end

    if Device:isTouchDevice() then
        -- Every gesture is caught and dropped; only onTap looks at where it
        -- landed. Nothing here ever returns false, so nothing reaches the
        -- reader underneath.
        self.ges_events = {
            Tap = { GestureRange:new { ges = "tap", range = self.dimen } },
            Hold = { GestureRange:new { ges = "hold", range = self.dimen } },
            Swipe = { GestureRange:new { ges = "swipe", range = self.dimen } },
            Pan = { GestureRange:new { ges = "pan", range = self.dimen } },
            MultiSwipe = { GestureRange:new { ges = "multiswipe", range = self.dimen } },
        }
    end
    if Device:hasKeys() then
        -- A hardware Back unlocks rather than being swallowed: on a device that
        -- has the key, "cannot lock yourself out" outranks a tighter lock. On a
        -- PW3 this branch is inert anyway.
        self.key_events = { Close = { { Device.input.group.Back } } }
    end

    self:keepAwake()
    self:schedule()
    self[1] = self:build()
end

function LockView:build()
    if self.teraz then
        self.hits = {}
        return self.plugin:ssWidget(self.data, self.stale, nil, {
            teraz = true, hits = self.hits, strip = self.plugin:terazStrip(self.hist, self.last),
            status_at = self.fetched_at or self.opened_at,
        })
    end
    return self.plugin:ssWidget(self.data, self.stale, "\u{1F512}  ODBLOKUJ")
end

--- The padlock's hit region: the bottom-right corner, where the footer draws
--- it. Generous on purpose — nothing else on this screen is tappable, so a
--- sloppy tap costs nothing and a missed unlock costs trust.
function LockView:onTap(_arg, ges)
    if self.teraz then return self:terazTap(ges.pos.x, ges.pos.y) end
    if ges.pos.x >= self.dimen.w * 0.6 and ges.pos.y >= self.dimen.h * 0.9 then
        return self:onClose()
    end
    return true
end

function LockView:onHold() return true end
function LockView:onSwipe() return true end
function LockView:onPan() return true end
function LockView:onMultiSwipe() return true end

--- Kindle's t1 timer keeps the frontlight on as long as we are not suspending,
--- so blocking auto-suspend is all the "stay lit" this needs.
function LockView:keepAwake()
    if self.awake then return end
    self.awake = true
    local ok, PluginShare = pcall(require, "pluginshare")
    if ok and type(PluginShare) == "table" then
        self.prev_auto_suspend = PluginShare.pause_auto_suspend
        PluginShare.pause_auto_suspend = true
    end
    UIManager:preventStandby()
end

function LockView:releaseAwake()
    if not self.awake then return end
    self.awake = false
    local ok, PluginShare = pcall(require, "pluginshare")
    if ok and type(PluginShare) == "table" then
        PluginShare.pause_auto_suspend = self.prev_auto_suspend
    end
    UIManager:allowStandby()
end

--- One minute tick: expire the lock, and refresh the content every fifth pass.
--- Fifth, not every pass — a radio wake a minute would cost more battery than
--- the lit screen it is drawn on.
function LockView:schedule()
    self.ticks = 0
    self.tick = function()
        if not self.awake then return end -- already closed
        if self.teraz then return self:terazTick() end
        if os.time() >= (self.until_ts or 0) then
            self:onClose()
            return
        end
        self.ticks = self.ticks + 1
        if self.ticks % 5 == 0 then
            local data, stale = self.plugin:ssFetch()
            if data then self.data, self.stale = data, stale end
        end
        self[1] = self:build()
        UIManager:setDirty(self, "ui")
        UIManager:scheduleIn(60, self.tick)
    end
    UIManager:scheduleIn(60, self.tick)
end

function LockView:onClose()
    if self.closed then return true end -- the sleep screen may have closed it already
    self.closed = true
    if self.tick then UIManager:unschedule(self.tick) end
    self:releaseAwake()
    track(self.teraz and "teraz" or "lock", "close", nil, (os.time() - (self.opened_at or os.time())) * 1000)
    UIManager:close(self)
    return true
end

function LockView:onCloseWidget()
    if open_teraz == self then open_teraz = nil end
    if self.tick then UIManager:unschedule(self.tick) end
    self:releaseAwake()
    ssRestoreRotation() -- the book goes back to the orientation it was read in
    UIManager:setDirty(nil, "full")
end

-- ------------------------------------------------------------------ TERAZ

local OP_WORDS = {
    done = "zrobione", skip = "pominięte", move = "przeniesione", give = "oddane",
    archive = "zarchiwizowane", restock = "uzupełnione", card = "fiszka",
}

--- Which hit region a screen point falls in. Regions are { x1, x2, y1, y2 }
--- with x2/y2 exclusive, so rows that touch never both claim a point.
local function terazHit(hits, x, y)
    for _, h in ipairs(hits or {}) do
        if x >= h.x1 and x < h.x2 and y >= h.y1 and y < h.y2 then return h end
    end
    return nil
end

--- What the user reads when a write was refused (taskAct's wording).
local function terazActError(err)
    if err == "HTTP 409" then return _("Zadanie ma otwarte kroki. Dokończ je w tasksss.") end
    if err == "HTTP 404" then return _("Zadania już nie ma. Odśwież ekran.") end
    return _("Nie zapisano — brak połączenia.")
end

--- GET /api/readingos/history -> { items, undo } or nil (offline / bad body).
function ReadingOS:fetchHistory()
    local body, err = request("GET", baseUrl() .. "/api/readingos/history")
    local data = body and decode(body)
    if type(data) ~= "table" or type(data.items) ~= "table" then
        return nil, err
    end
    return data
end

--- The undoable item of a history payload as { label, op, at } or nil. `undo`
--- may be null (a truthy sentinel table after decode), so it needs a label or
--- an id that matches a row.
local function histUndo(hist)
    local u = type(hist) == "table" and hist.undo
    if type(u) ~= "table" then return nil end
    local label, op, at = ssStr(u.label), ssStr(u.op), ssStr(u.at)
    if label == "" or at == "" then
        for _, it in ipairs(hist.items or {}) do
            if u.id ~= nil and it.id == u.id then
                if label == "" then label = ssStr(it.label) end
                if op == "" then op = ssStr(it.op) end
                if at == "" then at = ssStr(it.at) end
            end
        end
    end
    if label == "" then return nil end
    return { label = label, op = op, at = at }
end

--- The TERAZ undo line: { prefix, label, time, dim }. The server's history is
--- the truth when we have it; offline, this session's own last action.
function ReadingOS:terazStrip(hist, last)
    local u = histUndo(hist)
    if u then
        local mark = (u.op == "" or u.op == "done") and "\u{2713}" or (OP_WORDS[u.op] or u.op)
        return { prefix = "ostatnio: " .. mark, label = u.label, time = isoUtcToHM(u.at), dim = false }
    end
    if not hist and last and not last.undone then
        return { prefix = "ostatnio: \u{2713}", label = last.label, time = os.date("%H:%M", last.at), dim = false }
    end
    return { prefix = "ostatnio: \u{2014}", label = "", time = "", dim = true }
end

function LockView:redraw(mode)
    local old = self[1]
    self[1] = self:build()
    if old and old.free then pcall(function() old:free() end) end
    UIManager:setDirty(self, mode or "ui")
end

--- Refetch the card payload and the history, battery sample, redraw.
function LockView:terazRefresh(mode)
    local data, stale = self.plugin:ssFetch()
    if data then self.data, self.stale = data, stale; if not stale then self.fetched_at = os.time() end end
    self.hist = self.plugin:fetchHistory()
    battSample("awake")
    self:redraw(mode)
end

function LockView:lowBattery()
    local ok, cap = pcall(function() return Device:getPowerDevice():getCapacity() end)
    if not ok or type(cap) ~= "number" then return false end
    local ok_c, chg = pcall(function() return Device:getPowerDevice():isCharging() end)
    if ok_c and chg then return false end
    return cap < (tonumber(get("readingos_ss_min_battery")) or 20)
end

--- One minute: auto-close, battery guard, and on the shared refresh schedule a
--- refetch with a full e-ink refresh (clears ghosting; "ui" is for taps).
function LockView:terazTick()
    if self.until_ts and os.time() >= self.until_ts then
        self:onClose()
        return
    end
    if self:lowBattery() then
        self:onClose()
        UIManager:show(InfoMessage:new { text = _("Słaba bateria — TERAZ wyłączony") })
        return
    end
    -- Same planner and settings as home and KUCHNIA (Q211); checked once a minute.
    local K = ReadingOS._Kitchen
    local ev = self.next_event or K.plan(os.time())
    if ev and os.time() >= ev.at then
        if K.onEvent(self.plugin, ev, K.cfg()) then self:terazRefresh("full") end
        ev = K.plan(os.time())
    end
    self.next_event = ev
    UIManager:scheduleIn(60, self.tick)
end

function LockView:terazTap(x, y)
    local now = os.time()
    -- A queued double tap must not hit the row that slid up into the place of
    -- the one just finished.
    if self.busy or now - (self.acted_at or 0) <= 1 then return true end
    local t = terazHit(self.hits, x, y)
    if not t then return true end
    if t.kind == "close" then return self:onClose() end
    if t.kind == "settings" then
        track("teraz", "settings")
        self.plugin:openSettings()
        return true
    end
    self.busy = true
    if t.kind == "task" then
        track("teraz", "done", tostring(t.id))
        local res, err = self.plugin:act("task", t.id, { op = "done", label = t.label })
        if res then
            self.last = self.plugin:noteAct(t.label)
        else
            UIManager:show(InfoMessage:new { text = terazActError(err) })
        end
        -- Refetch even on a refusal: a 404 means the row is already gone.
        if res or err == "HTTP 404" then self:terazRefresh("ui") end
    elseif t.kind == "undo" then
        track("teraz", "undo")
        local res = self.plugin:act("undo")
        if res and res.ok then
            if self.last then self.last.undone = true end
        else
            UIManager:show(InfoMessage:new { text = _("Nie da się cofnąć. Za stare, już cofnięte gdzie indziej, albo brak połączenia.") })
        end
        self:terazRefresh("ui")
    end
    self.acted_at = os.time()
    self.busy = false
    return true
end

--- A power-button sleep closes TERAZ rather than keeping it: the lock is
--- released before the device suspends, the rotation is restored before the
--- sleep screen turns the panel itself (the plugin's own onSuspend runs before
--- Screensaver.show), and nothing can wake into a half-armed screen.
function LockView:onSuspend()
    if self.teraz then self:onClose() end
end

function ReadingOS:showTeraz()
    local data, stale = self:ssFetch()
    if not data then
        UIManager:show(InfoMessage:new {
            text = _("Brak danych na TERAZ — sprawdź połączenie z serwerem."),
        })
        return
    end
    track("teraz", "open", stale and "cached" or "fresh")
    battSample("awake")
    UIManager:show(LockView:new { plugin = self, data = data, stale = stale,
        mode = "teraz", hist = self:fetchHistory() }, "full")
end

-- ----------------------------------------------------------------- HISTORIA

local function historyItems(hist)
    local rows = {}
    for _, it in ipairs(hist.items or {}) do rows[#rows + 1] = it end
    table.sort(rows, function(a, b) return ssStr(a.at) > ssStr(b.at) end) -- newest first
    local out = {}
    local u = histUndo(hist)
    if u then out[#out + 1] = { text = "COFNIJ: " .. u.label, kind = "undo", bold = true } end
    for _, it in ipairs(rows) do
        local word = OP_WORDS[ssStr(it.op)] or OP_WORDS[ssStr(it.kind)] or ssStr(it.op)
        local text = string.format("%s  %s: %s", isoUtcToHM(ssStr(it.at)), word, ssStr(it.label))
        if it.undone == true then
            out[#out + 1] = { text = text .. "  (cofnięte)", dim = true }
        else
            out[#out + 1] = { text = text, inert = true }
        end
    end
    if #rows == 0 then out[#out + 1] = { text = "Dziś jeszcze nic.", inert = true } end
    return out
end

function ReadingOS:showHistory()
    local hist = self:fetchHistory()
    if not hist then
        UIManager:show(InfoMessage:new { text = _("Brak połączenia — historia niedostępna.") })
        return
    end
    self:showList("HISTORIA", historyItems(hist), function(item, menu)
        if item.kind ~= "undo" then return end
        track("historia", "undo")
        local res = self:act("undo")
        if not (res and res.ok) then
            UIManager:show(InfoMessage:new { text = _("Nie da się cofnąć. Za stare, już cofnięte gdzie indziej, albo brak połączenia.") })
        end
        local fresh = self:fetchHistory()
        if fresh then menu:switchItemTable("HISTORIA", historyItems(fresh)) end
    end)
end

function ReadingOS:showLockScreen()
    local data, stale = self:ssFetch()
    if not data then
        UIManager:show(InfoMessage:new {
            text = _("Brak danych na ekran blokady — sprawdź połączenie z serwerem."),
        })
        return
    end
    track("lock", "open", stale and "cached" or "fresh")
    UIManager:show(LockView:new { plugin = self, data = data, stale = stale }, "full")
end

-- ------------------------------------------------ Phone Companion presence
--
-- One heartbeat for the whole plugin, not tied to any screen: every
-- `readingos_presence_seconds` (60 s) while the Kindle is awake and already on
-- Wi-Fi, every PRESENCE_FAST_SECONDS while the server says a paired phone has
-- its page open. It says what is on screen, and while a phone is looking the
-- next remote command rides back in the same response.
--
-- Battery: UIManager schedules on CLOCK_MONOTONIC, which stops in suspend, so
-- nothing runs while the Kindle sleeps; the overdue tick that fires on the
-- 15-minute RTC bounce is skipped by the same asleep test the dashboard's
-- rev poll uses. It never turns Wi-Fi on (NetworkMgr:isConnected() first —
-- request() would otherwise block for its socket timeout), and a Kindle that
-- has never opened TELEFON (no device id) sends nothing at all.
local PRESENCE_FAST_SECONDS = 8
local PRESENCE_OFF_RECHECK = 300 -- setting at 0 or never paired: re-read, no network
-- KOReader builds one plugin instance per FileManager/ReaderUI; only the newest
-- one ticks, so a book opened from the file browser never doubles the rate.
local presence_owner = nil

local function heartbeat(id, screen, detail, interval)
    local res = request("POST", baseUrl() .. "/api/readingos/phone/heartbeat",
        encode({ device_id = id, name = "Kindle", screen = screen, detail = detail, interval = interval }))
    local data = res and decode(res)
    return type(data) == "table" and data or nil
end

--- What the phone shows as "Na ekranie": the topmost ReadingOS screen by its
--- `readingos_screen` tag, else the open book, else KOReader itself. A name
--- and, for CraftView/lists, a title — never the screen's contents.
local function currentScreen(plugin)
    local ok, stack = pcall(function() return UIManager._window_stack end)
    for i = #((ok and stack) or {}), 1, -1 do
        local w = stack[i].widget
        if w and w.readingos_screen then
            local detail
            if w.readingos_screen == "craft" and type(w.pattern) == "table" then
                detail = { title = w.pattern.title, row = w.cursor, total = #(w.pattern.rows or {}) }
            elseif w.readingos_screen == "menu" and type(w.title) == "string" then
                detail = { title = w.title }
            end
            return w.readingos_screen, detail
        end
    end
    if plugin.ui and plugin.ui.document then return "reader" end
    return "other"
end

-- ------------------------------------------------------ V2: BASIC REMOTE
--
-- Peek-then-ack-then-execute, one command at a time — see hooome's
-- src/readingos/remoteCommands.js for the server side of this same state
-- machine (queued -> acked -> done|failed, or queued -> expired). The peek is
-- the heartbeat response's `command` (presence tick below).

--- @return boolean won true only if this tick is the one that gets to execute
--- the command — a 409 (already acked/expired by a retried poll, or owned by
--- a different device) means no. `deviceId` lets the server verify this
--- command actually belongs to the caller, not just that the caller holds
--- the shared bearer token.
local function ackCommand(cmdId, deviceId)
    local res = request("POST", baseUrl() .. "/api/readingos/phone/command/" .. tostring(cmdId) .. "/ack?device=" .. deviceId)
    return res ~= nil
end

local function postCommandResult(cmdId, deviceId, status, result)
    request("POST", baseUrl() .. "/api/readingos/phone/command/" .. tostring(cmdId) .. "/result?device=" .. deviceId,
        encode({ status = status, result = result }))
end

-- Fixed six-command allowlist, mirrored by hooome's own ALLOWED_COMMANDS in
-- src/readingos/remoteCommands.js — keep both in sync if this ever changes.
-- Open and Scroll were deliberately cut for V2 (no safe mapping exists for
-- Open on a touch-only PW3 — KOReader's Menu never tracks a selected item
-- outside a real tap there; no scroll primitive exists anywhere in this
-- file's screens) — never re-add either under another name.
local REMOTE_BLOCKED_SCREENS = {
    -- LockView exists to hide content until an on-device unlock. A remote
    -- command only proves the phone still holds a paired session, not that
    -- anything happened on the device just now — so every command refuses
    -- outright here rather than opening a way to bypass the lock remotely.
    lock = true,
}

--- Runs one remote command against whatever ReadingOS screen is currently on
--- top of the UIManager stack. Only ever touches widgets tagged
--- `readingos_screen` (set in each screen's :init(), see Dashboard/TaskDetail/
--- LearnView/CraftView/LockView/showList's Menu above) — the book reader,
--- KOReader's own dialogs, and anything else underneath are never reached.
--- "done" means: the operation this command maps to actually happened, by
--- whatever signal that operation already exposes — not merely "the dispatch
--- call didn't throw". back/close/next/prev are synchronous, in-memory,
--- KOReader UI-stack operations with no network step and no failure mode
--- this codebase exposes, so a non-throwing call already IS the strongest
--- available proof they ran. home/refresh both go through self:fetch()'s
--- network call, which already has a real success/failure signal (fresh or
--- acceptably-cached data vs nil) — that signal is what decides done/failed
--- for them, never assumed.
--- @return string status "done" or "failed"
--- @return string|nil result short label, nil on a plain success
local function executeRemoteCommand(plugin, cmd)
    local top = UIManager:getTopmostVisibleWidget()
    if top and top.readingos_screen and REMOTE_BLOCKED_SCREENS[top.readingos_screen] then
        return "failed", "locked"
    end

    if cmd == "home" then
        -- Unwind every ReadingOS widget stacked above (Dashboard -> WIĘCEJ ->
        -- CraftView is a real depth this codebase reaches), reusing each
        -- screen's own :onClose() so telemetry/cleanup still runs exactly as
        -- it would for a real swipe-back. Idempotent: already-on-Dashboard is
        -- a no-op, never a redundant refetch+redraw.
        local guard = 0
        while true do
            guard = guard + 1
            if guard > 20 then return "failed", "error" end -- stack never settled; give up rather than loop forever
            local w = UIManager:getTopmostVisibleWidget()
            -- Defensive: no current call site ever nests LockView beneath
            -- another ReadingOS screen (it's only ever opened standalone),
            -- but if that ever changed, Home must stop and refuse right
            -- here — never fall through to showDashboard() below, which
            -- would otherwise paint Dashboard over/instead of a screen this
            -- loop deliberately didn't close.
            if w and w.readingos_screen and REMOTE_BLOCKED_SCREENS[w.readingos_screen] then
                return "failed", "locked"
            end
            if not w or not w.readingos_screen then break end
            if w.readingos_screen == "dashboard" then return "done", "noop" end
            if w.onClose then w:onClose() else UIManager:close(w) end
        end
        -- showDashboard() returns false without showing anything when its
        -- own fetch fails — that's a real failure, not a thrown error, so
        -- pcall alone would never have caught it.
        if not plugin:showDashboard() then return "failed", "network_error" end
        return "done", nil
    end

    if cmd == "back" or cmd == "close" then
        -- Same one-level unwind for both — Close never falls back to Home's
        -- multi-level behavior, per the V2 spec.
        if not top or not top.readingos_screen then return "done", "noop" end -- nothing of ours on screen: safe result, not an error
        if top.onClose then top:onClose() else UIManager:close(top) end
        return "done", nil
    end

    if cmd == "next" or cmd == "prev" then
        -- Only a real KOReader Menu (showList) has page
        -- navigation. Dashboard/TaskDetail/LearnView/CraftView/LockView have
        -- no pagination or scroll of any kind — confirmed by reading this
        -- file, not assumed — so every other screen is unsupported_on_screen.
        if top and top.readingos_screen == "more" and top[1] and top[1].onNextPage then
            if cmd == "next" then top[1]:onNextPage() else top[1]:onPrevPage() end
            return "done", nil
        end
        if not top or top.readingos_screen ~= "menu" then return "failed", "unsupported_on_screen" end
        if cmd == "next" then top:onNextPage() else top:onPrevPage() end
        return "done", nil
    end

    if cmd == "refresh" then
        -- V2 scope: Dashboard only, via its own existing refreshInto().
        if not top or top.readingos_screen ~= "dashboard" then return "failed", "unsupported_on_screen" end
        -- Same real signal as home above: refreshInto() returns false
        -- without touching the widget when its own fetch fails.
        if not plugin:refreshInto(top) then return "failed", "network_error" end
        return "done", nil
    end

    return "failed", "unknown_command" -- unreachable in practice: hooome validates against this same allowlist first
end

--- Runs one presence tick; see the block comment above `heartbeat`.
function ReadingOS:presenceTick()
    if presence_owner ~= self then return end
    local idle = tonumber(get("readingos_presence_seconds")) or 60
    local id = tostring(get("readingos_device_id") or "")
    local active = idle > 0 and id ~= "" and getToken() ~= ""
    local next_in = active and idle or PRESENCE_OFF_RECHECK
    if active then
        local asleep = Device.screen_saver_mode or self.simulated_wakeup
        local ok, connected = pcall(function() return NetworkMgr:isConnected() end)
        if not asleep and ok and connected then
            local screen, detail = currentScreen(self)
            local res = heartbeat(id, screen, detail, self.presence_fast and PRESENCE_FAST_SECONDS or idle)
            self.presence_fast = res ~= nil and res.phone_active == true
            local cmd = res and res.command
            -- Ack first: only the tick that wins the ack (not a 409 from an
            -- already-acked/expired row) executes, so nothing runs twice.
            if type(cmd) == "table" and cmd.id and cmd.cmd and ackCommand(cmd.id, id) then
                -- pcall: a bad screen state must never take the tick down.
                local ok_x, status, result = pcall(executeRemoteCommand, self, cmd.cmd)
                local cmd_id = cmd.id
                -- Next UI tick, so the repaint the command queued runs first;
                -- then the new screen goes out at once instead of 8 s later.
                UIManager:scheduleIn(0, function()
                    if ok_x then
                        postCommandResult(cmd_id, id, status, result)
                    else
                        postCommandResult(cmd_id, id, "failed", "error")
                    end
                    local s2, d2 = currentScreen(self)
                    heartbeat(id, s2, d2, PRESENCE_FAST_SECONDS)
                end)
            end
        end
    else
        self.presence_fast = false
    end
    if self.presence_fast then next_in = PRESENCE_FAST_SECONDS end
    UIManager:scheduleIn(next_in, self.presence_task)
end

function ReadingOS:startPresence(delay)
    presence_owner = self
    if self.presence_task then UIManager:unschedule(self.presence_task) end
    self.presence_task = function() self:presenceTick() end
    UIManager:scheduleIn(delay or PRESENCE_FAST_SECONDS, self.presence_task)
end

function ReadingOS:stopPresence()
    if self.presence_task then UIManager:unschedule(self.presence_task) end
    if presence_owner == self then presence_owner = nil end
end

-- Shows a QR the phone scans, then polls whether it's been consumed while the
-- QR is on screen (every 8 s, only while the QR is up). Once paired, the
-- phone opens its own page and the presence tick above takes over — status,
-- screen name and the remote no longer depend on this screen staying open.
function ReadingOS:showPhone()
    local id = deviceId()
    local body = encode({ device_id = id, name = "Kindle" })
    local res, err = request("POST", baseUrl() .. "/api/readingos/phone/pair", body)
    if not res then
        track("phone", "pair_request_failed", err)
        UIManager:show(InfoMessage:new {
            text = _("Brak połączenia z serwerem — spróbuj ponownie."),
        })
        return
    end
    local pairing = decode(res)
    if not pairing or not pairing.pair_url or not pairing.token then
        UIManager:show(InfoMessage:new { text = _("Nieprawidłowa odpowiedź serwera.") })
        return
    end
    track("phone", "pair_request", nil)

    -- Wake lock while the QR is up, same shape as CraftView:setAwake: nobody
    -- touches the Kindle while scanning, and idle power management would
    -- otherwise freeze the poll below. `preventStandby`/`allowStandby` are a
    -- refcounted pair — an unmatched allowStandby() is a hard assert crash in
    -- UIManager, so `locked` guards against releasing twice.
    local locked = false
    local function releaseStandby()
        if not locked then return end
        locked = false
        UIManager:allowStandby()
    end

    local token = pairing.token
    local poll_task
    local qr = QRMessage:new {
        text = pairing.pair_url,
        width = Screen:scaleBySize(420),
        height = Screen:scaleBySize(420),
        timeout = 90,
        dismiss_callback = function()
            -- user dismiss, the 90 s timeout, or our own close on success
            if poll_task then UIManager:unschedule(poll_task) end
            releaseStandby()
        end,
    }

    poll_task = function()
        local status_res = request("GET", baseUrl() .. "/api/readingos/phone/pair/" .. token .. "/status")
        local status = status_res and decode(status_res)
        if status and status.consumed then
            track("phone", "paired", nil)
            UIManager:close(qr)
            UIManager:show(InfoMessage:new {
                text = _("✓ Telefon sparowany. Panel ReadingOS jest teraz na telefonie."),
                timeout = 5,
            })
            self:startPresence(0)
            return
        end
        if status and status.expired then
            return -- let the QR's own timeout close it; that release path already covers this
        end
        UIManager:scheduleIn(8, poll_task)
    end

    locked = true
    UIManager:preventStandby()
    UIManager:show(qr)
    UIManager:scheduleIn(8, poll_task)
end

-- ----------------------------------------------------------- active sleep

local function toggleSuspend()
    local powerd = Device:getPowerDevice()
    if powerd and powerd.toggleSuspend then
        powerd:toggleSuspend()
    elseif Device.suspend then
        Device:suspend()
    end
end

--- Wake on the RTC, redraw, sleep again. Skipped on a low battery: a lock
--- screen is not worth the last 20 % of a charge.
function ReadingOS:scheduleScreensaverRefresh()
    if self.rtc_scheduled and self.wakeup_mgr then
        self.wakeup_mgr:removeTasks(nil, self.rtcRefreshCallback)
        self.rtc_scheduled = false
    end
    local interval = tonumber(get("readingos_ss_refresh_rtc")) or 0
    if interval <= 0 or not self.wakeup_mgr then return end
    -- CISZA (Q210): a wake that would land inside a quiet window waits for its end.
    local K, now = ReadingOS._Kitchen, os.time()
    local qs, qe = K.Quiet.span(K.cfg().windows, now + interval)
    if qs then
        if not qe then return end -- quiet with no end in sight: no wake at all
        interval = math.max(interval, qe - now)
    end

    local min_batt = tonumber(get("readingos_ss_min_battery")) or 0
    if min_batt > 0 then
        local ok, capacity = pcall(function() return Device:getPowerDevice():getCapacity() end)
        if ok and type(capacity) == "number" and capacity < min_batt then
            logger.info("ReadingOS: skipping active sleep, battery", capacity)
            return
        end
    end
    self.wakeup_mgr:addTask(interval, self.rtcRefreshCallback)
    self.rtc_scheduled = true
end

-- ------------------------------------------------------------------- entry

--- @return boolean true only if Dashboard was actually shown (a real fetch
--- succeeded, per self:fetch()'s own fresh-or-acceptably-cached definition).
--- executeRemoteCommand's "home" reports done/failed off this — every
--- existing caller (menu callback, onShowReadingOS, the Dispatcher action)
--- already discards the return value, so this is not a behavior change for
--- any of them.
function ReadingOS:showDashboard()
    if getToken() == "" then
        UIManager:show(InfoMessage:new {
            text = _("Brak tokenu API. Wrzuć readingos-token.txt do folderu koreader albo ustaw go w ustawieniach, które otworzą się teraz."),
        })
        return false
    end

    local data, age, err = self:fetch()
    if not data then
        UIManager:show(InfoMessage:new { text = _("ReadingOS nieosiągalny: ") .. tostring(err or "?") })
        return false
    end

    -- The radio is already up from the fetch above, so noticing a new version
    -- here is free. Checked once a day: this is a reading device, not a
    -- package manager.
    if not age and get("readingos_update_on_open") then
        local last = tonumber(get("readingos_update_checked")) or 0
        if os.time() - last > 86400 then
            set("readingos_update_checked", os.time())
            local manifest = self:updateManifest()
            if manifest and versionNewer(manifest.version, self:localVersion()) then
                self.update_ready = manifest.version
            else
                self.update_ready = nil
            end
        end
    end

    track("home", "open", age and "cached" or "fresh")
    battSample("awake")
    UIManager:show(Dashboard:new { data = data, age = age, plugin = self }, "full")
    return true
end

function ReadingOS:onShowReadingOS()
    self:showDashboard()
    return true
end

-- ------------------------------------------------------ reading session time
--
-- Reading minutes are logged server-side, so this has to be honest. The clock
-- runs from opening a book to closing or suspending it — never from page turns, which would cost a radio wake each.

function ReadingOS:onReaderReady()
    self.session_start = os.time()
end

function ReadingOS:endSession()
    if not self.session_start then return end
    local minutes = math.floor((os.time() - self.session_start) / 60)
    self.session_start = nil
    if minutes < 1 then return end
    track("reader", "session", nil, minutes * 60000)
    self:act("read", nil, { minutes = minutes })
end

function ReadingOS:onCloseDocument() self:endSession() end

-- Going to sleep. The frontlight is dropped to 0 *before* the sleep screen is
-- drawn and stays there across every RTC redraw — a device that lights itself
-- up every 15 minutes on a bedside table is worse than no lock screen at all.
-- The level is put back on a real, human resume (onResume below).
function ReadingOS:onSuspend()
    self:endSession()
    battSample("suspend")
    if get("readingos_ss_light_off") and Device:hasFrontlight() and not self.saved_frontlight then
        local ok, level = pcall(function() return Device:getPowerDevice():frontlightIntensity() end)
        if ok and type(level) == "number" then
            self.saved_frontlight = level
            pcall(function() Device:getPowerDevice():setIntensity(0) end)
        end
    end
end

-- An RTC wake is not a resume: it redraws and goes straight back to sleep, so
-- the light stays off and the RTC task is left in place for the next one.
function ReadingOS:onResume()
    battSample("resume")
    if self.simulated_wakeup then
        self.simulated_wakeup = false
        logger.info("ReadingOS: RTC wake, re-suspending in 10 s")
        UIManager:scheduleIn(10, toggleSuspend)
        return
    end
    if self.rtc_scheduled and self.wakeup_mgr then
        self.wakeup_mgr:removeTasks(nil, self.rtcRefreshCallback)
        self.rtc_scheduled = false
    end
    if self.saved_frontlight then
        pcall(function() Device:getPowerDevice():setIntensity(self.saved_frontlight) end)
        self.saved_frontlight = nil
    end
end

function ReadingOS:onCloseWidget()
    self:stopPresence()
    if self.rtc_scheduled and self.wakeup_mgr then
        self.wakeup_mgr:removeTasks(nil, self.rtcRefreshCallback)
        self.rtc_scheduled = false
    end
end

-- -------------------------------------------------------------------- menu

function ReadingOS:editText(key, title, touchmenu)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new {
        title = title,
        input = tostring(get(key)),
        buttons = { {
            { text = _("Anuluj"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Zapisz"),
                is_enter_default = true,
                callback = function()
                    set(key, dialog:getInputText())
                    UIManager:close(dialog)
                    if touchmenu then touchmenu:updateItems() end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Tapping ReadingOS in KOReader's menu opens the dashboard — the one thing
--- it is opened for. Everything else lives on the dashboard: actions and
--- screens under WIĘCEJ, and these settings under WIĘCEJ → USTAWIENIA. When
--- the dashboard cannot open (no token yet, server down and no cache), the
--- settings open instead, so the server address and token are never out of
--- reach.
---
--- The temporary "ReadingOS – ustawienia (awaryjnie)" entry was dropped in
--- 2.7.1 after WIĘCEJ → USTAWIENIA was confirmed on the PW3 (2026-09-22).
function ReadingOS:addToMainMenu(menu_items)
    menu_items.readingos = {
        text = _("ReadingOS"),
        sorting_hint = "tools",
        callback = function()
            if not self:showDashboard() then self:openSettings("other") end
        end,
    }
end

--- One "<label>: tak/nie" switch for a boolean setting (2.13 toggles).
local function onOffItem(key, label, separator)
    return {
        text_func = function() return label .. ": " .. (get(key) and "tak" or "nie") end,
        keep_menu_open = true,
        callback = function(touchmenu)
            set(key, not get(key))
            if touchmenu then touchmenu:updateItems() end
        end,
        separator = separator,
    }
end

--- The settings list shown under WIĘCEJ → USTAWIENIA.
function ReadingOS:settingsItems()
    return {
            {
                text = _("Ustawienia ekranu ›"),
                callback = function(touchmenu)
                    if touchmenu and touchmenu.close_callback then touchmenu.close_callback() end
                    self:openSettings()
                end,
                separator = true,
            },
            {
                text_func = function()
                    local left = tonumber(get("readingos_hints_left")) or 0
                    return "Podpowiedzi: " .. (left > 0 and ("jeszcze " .. left) or "wyłączone")
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    set("readingos_hints_left", (tonumber(get("readingos_hints_left")) or 0) > 0 and 0 or 10)
                    if touchmenu then touchmenu:updateItems() end
                end,
                separator = true,
            },
            {
                text_func = function()
                    local s = tonumber(get("readingos_ss_refresh_rtc")) or 0
                    return "Odświeżanie we śnie: " .. (s <= 0 and "wyłączone" or (math.floor(s / 60) .. " min"))
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    local SpinWidget = require("ui/widget/spinwidget")
                    UIManager:show(SpinWidget:new {
                        title_text = _("Odświeżaj co (minut, 0 = nigdy)"),
                        value = math.floor((tonumber(get("readingos_ss_refresh_rtc")) or 0) / 60),
                        value_min = 0,
                        value_max = 120,
                        value_step = 5,
                        callback = function(spin)
                            set("readingos_ss_refresh_rtc", spin.value * 60)
                            if touchmenu then touchmenu:updateItems() end
                        end,
                    })
                end,
            },
            {
                text_func = function()
                    return "Podświetlenie przy odświeżaniu: " ..
                        (get("readingos_ss_light_off") and "gaś" or "bez zmian")
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    set("readingos_ss_light_off", not get("readingos_ss_light_off"))
                    if touchmenu then touchmenu:updateItems() end
                end,
            },
            {
                text_func = function()
                    return "Ekran snu poziomo: " .. (get("readingos_ss_landscape") and "tak" or "nie")
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    set("readingos_ss_landscape", not get("readingos_ss_landscape"))
                    if touchmenu then touchmenu:updateItems() end
                end,
            },
            {
                text_func = function()
                    local m = tonumber(get("readingos_teraz_minutes")) or 0
                    return "TERAZ wyłącza się po: " .. (m > 0 and (m .. " min") or "bez limitu")
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    local SpinWidget = require("ui/widget/spinwidget")
                    UIManager:show(SpinWidget:new {
                        title_text = _("TERAZ wyłącz po (minut, 0 = bez limitu)"),
                        value = tonumber(get("readingos_teraz_minutes")) or 0,
                        value_min = 0,
                        value_max = 480,
                        value_step = 15,
                        callback = function(spin)
                            set("readingos_teraz_minutes", spin.value)
                            if touchmenu then touchmenu:updateItems() end
                        end,
                    })
                end,
            },
            {
                text_func = function() return batteryText(batteryDrain(battLoad(), os.time())) end,
                keep_menu_open = true,
                callback = function()
                    UIManager:show(InfoMessage:new { text = batteryText(batteryDrain(battLoad(), os.time())) })
                end,
                separator = true,
            },
            onOffItem("readingos_show_tasks_preview", "Podgląd ZADANIA"),
            onOffItem("readingos_update_on_open", "Sprawdzanie aktualizacji przy otwarciu"),
            onOffItem("readingos_telemetry", "Telemetria"),
            onOffItem("readingos_battery_log", "Dziennik baterii", true),
            {
                text_func = function()
                    return "Pasek LAB (samoloty, ISS): " .. (get("readingos_ss_lab") and "tak" or "nie")
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    set("readingos_ss_lab", not get("readingos_ss_lab"))
                    if touchmenu then touchmenu:updateItems() end
                end,
                separator = true,
            },
            {
                -- Phone Companion presence tick (see presenceTick): off = the
                -- phone shows "uśpiony" and the remote waits; on costs one
                -- small request a minute, only while awake and already on Wi-Fi.
                text_func = function()
                    local sec = tonumber(get("readingos_presence_seconds")) or 60
                    return "Widoczność na telefonie: " .. (sec > 0 and ("co " .. sec .. " s") or "wyłączona")
                end,
                keep_menu_open = true,
                callback = function(touchmenu)
                    local sec = tonumber(get("readingos_presence_seconds")) or 60
                    set("readingos_presence_seconds", sec > 0 and 0 or 60)
                    if touchmenu then touchmenu:updateItems() end
                end,
                separator = true,
            },
            {
                text = _("Testuj połączenie"),
                keep_menu_open = true,
                callback = function()
                    local data, age, err = self:fetch()
                    local msg
                    if not data then
                        msg = "BŁĄD: " .. tostring(err or "?")
                    else
                        msg = string.format("OK%s\n%d zadań · %d dom",
                            age and " (z cache)" or "",
                            #(data.tasks or {}), #(data.house or {}))
                    end
                    UIManager:show(InfoMessage:new { text = msg })
                end,
            },
    }
end

-- -------------------------------------------------------------------- init

function ReadingOS:onDispatcherRegisterActions()
    Dispatcher:registerAction("readingos_dashboard", {
        category = "none",
        event = "ShowReadingOS",
        title = _("Pulpit ReadingOS"),
        general = true,
    })
end

function ReadingOS:init()
    local changed = false
    for k, v in pairs(DEFAULTS) do
        if G_reader_settings:readSetting(k) == nil then
            G_reader_settings:saveSetting(k, v)
            changed = true
        end
    end
    if changed then G_reader_settings:flush() end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)

    self:patchDofile()
    self:patchScreensaver()
    self:startPresence(PRESENCE_FAST_SECONDS)
    self.wakeup_mgr = Device.wakeup_mgr
    if not self.wakeup_mgr then
        logger.info("ReadingOS: no WakeupMgr, sleep-screen refresh unavailable")
    end
    self.rtcRefreshCallback = function() self:rtcWake() end
end

--- The RTC woke the device for the sleep screen. Inside a CISZA window it must
--- not redraw (Q210); scheduleScreensaverRefresh already aims the wake at the
--- quiet end, so this is the backstop for a window that moved after arming.
function ReadingOS:rtcWake()
    local K = ReadingOS._Kitchen
    if K.Quiet.span(K.cfg().windows, os.time()) then
        self.rtc_scheduled = false
        return self:scheduleScreensaverRefresh()
    end
    if Device:isKobo() then
        UIManager:scheduleIn(0, function()
            local Screensaver = require("ui/screensaver")
            if Device.screen_saver_mode
                and G_reader_settings:readSetting("screensaver_type") == SS_TYPE then
                Screensaver:show()
            end
        end)
    else
        -- Kindle: bounce out of suspend so the screensaver redraws, then
        -- straight back down (see onResume).
        toggleSuspend()
        self.simulated_wakeup = true
    end
end

-- Exposed for test_dash_layout.lua only. The dashboard's vertical budget is the
-- one piece of layout arithmetic here that can silently push ZAMKNIJ off the
-- bottom of a screen that cannot scroll, so it gets a check.
ReadingOS._Dashboard = Dashboard
ReadingOS._TaskDetail = TaskDetail
ReadingOS._TasksView = TasksView
ReadingOS._taskView = taskView -- test_tasks_view.lua
ReadingOS._taskCount = taskCount
ReadingOS._taskGroups = taskGroups
ReadingOS._CraftView = CraftView
ReadingOS._CraftQR = CraftQR
ReadingOS._LockView = LockView -- test_ss_layout.lua (lock + TERAZ paths)
ReadingOS._closeOpenTeraz = closeOpenTeraz -- test_ss_layout.lua (sleep closes TERAZ first)
ReadingOS._terazHit = terazHit

return ReadingOS
