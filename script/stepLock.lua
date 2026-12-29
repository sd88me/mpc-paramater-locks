-- Step Lock: hold a step, move a Q-Link, and that value is locked for that step only.
-- It writes MPC's own pair of program-automation events into the selected clip: the new value at the
-- step start and the value from before you grabbed the knob at the next step start.
-- Clear the locks made on this track and clip: hold steps 15 and 16 together for 2 seconds.
--
-- Which automation number belongs to a Q-Link: MPC keeps each plugin track's Q-Link layout (name and
-- automation number of every parameter) in the track. The script saves the track to /tmp with
-- mpc.project.SaveTrack, the native helper steplock_native_N.so (next to this file) unpacks it into a
-- Lua file, and the script reads the table from it. So it works for any plugin, with no lists.
-- Saving shows MPC's "Progress" box, so the track is read only when a knob is turned with a step held, and only
-- if it (or its clip) changed since the last read. What is turned during the read is kept and written after it.
--
-- On the Force the step pads (the top four rows, 32 steps) are the step buttons. A script can't ask which pad mode is
-- on, but in a step mode pressing a step pad adds or removes a note, so the clip's event count changes; in Note and
-- Launch mode it doesn't. Only such a press counts as a held step. A note removed that way is put back with Undo.
--
-- Limits: the first page of 16 steps only (any step size); plugin tracks only; the lock list lives in
-- memory (lost when the script reloads; the events stay in the clip).
local T = "stepLock"
local VERSION = "v26"
stepLock = stepLock or {}
local P = stepLock

local BAR_OFFSET   = 0        -- pulses before the first step button (the first page = 0)
local GRID         = 20       -- every step size MPC offers, triplets too, is a multiple of this (960 PPQ)
local SETTLE_MS    = 350      -- write once the knob has been still this long
local RESTORE_LIVE = true     -- put the live parameter back to its old value after the lock is written
local CLEAR_MS     = 2000
local LOCK_WHILE_PLAYING = true   -- playback moves the knobs too; changes equal to a value we wrote are taken as playback
local EPS = 0.002                 -- how close counts as 'the same value'
local SNAP = 0.02                 -- a lock turned back to within this of the unlocked value is removed
-- true: like Elektron parameter locks, a lock holds until the next step with a note (or the next lock), so a long
-- note keeps its locked sound and a lock on a step without a note changes whatever is still sounding.
-- false: a lock lasts exactly one step. Without the clip's notes (clip not read) it is one step either way.
local HOLD_UNTIL_NEXT_NOTE = true
local WRITE_DELAY_MS = 150   -- wait after restoring the live value, before writing events
local TRACK_POLL_MS = 500    -- how often to check whether the selected track or clip changed
local TEST_HOOK = false        -- developer switch: MIDI channel 16 notes 0-15 = hold step 1-16, CC 0-15 = set Q-Link 1-16
local DEBUG = false            -- log every step pad press and clip change (Force)
local BURST_MAX = 3          -- more Q-Link changes than this at once are not a person turning knobs
local ID_BASE = 4096         -- plugin parameter automation id = 4096 + automation index

local SRC = (debug and debug.getinfo and debug.getinfo(1, "S").source) or ""
local DIR = SRC:gsub("^@", ""):match("^(.*)/[^/]*$") or "."
-- The helper, built for 64-bit and 32-bit ARM; the one that doesn't match the device fails to load.
-- The number is the helper version: MPC keeps an already loaded library by path, so a changed helper gets a new name.
local NATIVES = { DIR .. "/steplock_native_2_arm64.so", DIR .. "/steplock_native_2_armhf.so", DIR .. "/steplock_native_2.so" }
local NATIVE = nil   -- the one that loaded
local TRACK_XTK = "/tmp/steplock-track.xtk"   -- fixed in steplock_native.c too
local TRACK_LUA = "/tmp/steplock-track.lua"

local FORCE = DIR:find("/Force Documents/", 1, true) ~= nil   -- the Force also has an mpc.controlSurface, so go by the folder
local NSTEPS = FORCE and 32 or 16

local held, nHeld, nQ = {}, 0, 0
local snap = {}               -- Q-Link raw values taken when the first step goes down
local pending = {}            -- "step:pid" -> edit waiting for the knob to settle
local locksByKey = {}         -- track/clip key -> { pid -> lock }
local locks = {}              -- the current key's table: pid -> { name, qi, steps = {[step] = {value, base}}, ev = {} }
local ignoreUntil = 0
local clearSince = nil
local warned = {}

local unpackFn, nativeErr = nil, nil
local paramMap = {}           -- Q-Link target name -> automation index, for the current track
local mapKey, mapPlugin = nil, nil
local curKey = nil
local lastPoll = 0
local vheld = {}   -- test hook: steps held through MIDI
local testQ = {}   -- test hook: Q-Links set through MIDI, handled once MPC has applied the value

local function log(msg) print("STEPLOCK " .. msg) end
local function dbg(msg) if DEBUG then log("  " .. msg) end end
local function now() return P.timer.Now() end
local function since(t) return (now() - t) & 0xFFFFFFFF end
local function events() return mpc.clipMatrix.selectedClip.events end
local function try(f, ...) local ok, v = pcall(f, ...) if ok then return v end return nil end
-- MPC models expose the panel as mpc.controlSurface, the Force as mpc.force
local function surface()
    local cs = mpc.controlSurface
    if cs and cs.qlinks then return cs end
    return mpc.force
end

local function currentKey()
    local tr = mpc.tracks.currentTrack
    local idx = try(tr.GetIndex)
    local name = try(function() return tr.Name.value end)
    local row = try(mpc.clipMatrix.GetSelectedClipRow)
    return tostring(idx) .. "|" .. tostring(name) .. "|" .. tostring(row), name
end

-- ------------------------------------------------------------ reading the track's Q-Link table
local function ensureHelper()
    if not unpackFn and not nativeErr then
        local errs = {}
        for _, path in ipairs(NATIVES) do
            local f, err = package.loadlib(path, "steplock_unpack")
            if f then unpackFn, NATIVE = f, path break end
            errs[#errs + 1] = tostring(err)
        end
        if unpackFn then log("helper " .. NATIVE)
        else nativeErr = table.concat(errs, " | ") log("cannot load the helper: " .. nativeErr) end
    end
    return unpackFn ~= nil
end

local function parseMap(text)
    local map, byIndex, n = {}, {}, 0
    for aidx, name in text:gmatch('"parameterIndex"%s*:%s*"[^"]*"%s*,%s*"automationIndex"%s*:%s*(%-?%d+)%s*,'
            .. '%s*"value"%s*:%s*[^,]-,%s*"name"%s*:%s*"([^"]*)"') do
        local i = tonumber(aidx)
        if map[name] == nil then map[name] = i n = n + 1 end
        if byIndex[i] == nil then byIndex[i] = name end
    end
    local plugin = text:match('"description"%s*:%s*{%s*"version"%s*:%s*%d+%s*,%s*"name"%s*:%s*"([^"]*)"')
    return map, n, plugin, byIndex
end

-- The JSON array stored under "name" (first occurrence), cut out by bracket matching so only that part
-- has to go through the (pure Lua) JSON decoder.
local function extractArray(text, name)
    local s = text:find('"' .. name .. '"%s*:%s*%[')
    if not s then return nil end
    local i = text:find("[", s, true)
    local depth, pos = 0, i
    while true do
        local j = text:find('[%[%]{}"]', pos)
        if not j then return nil end
        local c = text:sub(j, j)
        if c == '"' then
            local k = j + 1
            while true do
                local q = text:find('["\\]', k)
                if not q then return nil end
                if text:sub(q, q) == "\\" then k = q + 2 else pos = q + 1 break end
            end
        else
            depth = depth + ((c == "[" or c == "{") and 1 or -1)
            pos = j + 1
            if depth == 0 then return text:sub(i, j) end
        end
    end
end

-- Which saved clip is the selected one: it must have as many events as the selected clip has now, and
-- its key must match the selected row (logged, so the key/row relation can be checked).
local function chooseClip(clips, row, size)
    local match, keys = {}, {}
    for _, c in ipairs(clips) do
        local evs = (c.value and c.value.eventList and c.value.eventList.events) or {}
        keys[#keys + 1] = tostring(c.key) .. ":" .. #evs
        if #evs == size then match[#match + 1] = c end
    end
    local info = "row=" .. tostring(row) .. " size=" .. tostring(size) .. " clips=" .. table.concat(keys, ",")
    for _, c in ipairs(match) do if row ~= nil and c.key == row then return c, info .. " -> key=row" end end
    for _, c in ipairs(match) do if row ~= nil and c.key == row + 1 then return c, info .. " -> key=row+1" end end
    if row == nil and #match == 1 then return match[1], info .. " -> only match" end
    return nil, info .. " -> no match"
end

-- Turn the clip's program-automation events into locks. A parameter is taken over only if all its events sit
-- on MPC's step grid; anything else is automation someone recorded, and the parameter is left alone ("foreign").
local function noteTimes(evs)
    local list = {}
    for _, e in ipairs(evs) do
        if e.type == 3 and type(e.time) == "number" then list[#list + 1] = e.time end
    end
    table.sort(list)
    return list
end

-- Pulses per step button: the step sequencer follows MPC's time division (TC).
local badDivision, lastStepSize = nil, nil
local function stepPulses()
    local div = try(function() return mpc.sequencer.quantiser.GetTimeDivision() end)
    local n, d, rest = tostring(div):match("^(%d+)/(%d+)%s*(.*)$")
    if n and (rest == "" or rest == "T") then
        local p = 3840 * tonumber(n) / tonumber(d)
        if rest == "T" then p = p * 2 / 3 end
        if p >= GRID and p % GRID == 0 then
            p = math.floor(p)
            if p ~= lastStepSize then lastStepSize = p log("step size " .. tostring(div) .. " = " .. p .. " pulses") end
            return p, div
        end
    end
    if badDivision ~= tostring(div) then
        badDivision = tostring(div)
        log("unknown time division '" .. badDivision .. "': using 1/16 steps")
    end
    return 240, "1/16"
end

-- time -> value the clip should hold for one parameter's locks (L.steps: start time -> lock).
-- notes: sorted start times of the clip's notes, or nil (unknown); clipEnd: in pulses
-- (math.huge if unknown: then every lock gets its end; one at the very end of the clip is never played).
local function computeWant(L, notes, clipEnd, hold)
    local times = {}
    for t in pairs(L.steps) do times[#times + 1] = t end
    table.sort(times)
    local want = {}
    if times[1] and times[1] > 0 then want[0] = L.steps[times[1]].base end
    for i, t0 in ipairs(times) do
        local st = L.steps[t0]
        want[t0] = st.value
        local len = st.len or 240
        local b = t0 + len                             -- where the normal value comes back
        if hold and notes and #notes > 0 then          -- no notes at all (yet): one step
            b = nil
            for _, n in ipairs(notes) do
                -- a note a little late still belongs to this step; the value is back just before the next one
                if n >= t0 + math.min(len, 240) / 2 then b = n // GRID * GRID break end
            end
        end
        local nextLock = times[i + 1]
        -- no later note: the value at time 0 brings it back when the clip loops
        if b and (b < clipEnd or t0 >= clipEnd) and not (nextLock and nextLock <= b) then want[b] = st.base end
    end
    return want
end

local function buildLocks(evs, byIndex, clipEnd)
    local per = {}
    for _, e in ipairs(evs) do
        local a = e.type == 2 and e.automation
        if a and a.note == 256 and a.parameter >= ID_BASE then
            local pid = a.parameter - ID_BASE
            per[pid] = per[pid] or {}
            table.insert(per[pid], { t = e.time, v = a.value })
        end
    end
    local out, nLocks, nForeign = {}, 0, 0
    for pid, list in pairs(per) do
        table.sort(list, function(x, y) return x.t < y.t end)
        local name = byIndex[pid] or ("parameter " .. pid)
        local ok = true
        for _, x in ipairs(list) do
            if x.t % GRID ~= 0 or x.t < 0 then ok = false end
        end
        -- base = the most common value (it sits at time 0 and after every run of locks); a tie goes to the
        -- last event, which is always a restore
        local counts, base, best = {}, list[#list].v, 0
        for _, x in ipairs(list) do
            local k = string.format("%.4f", x.v)
            counts[k] = (counts[k] or 0) + 1
            if counts[k] > best then best, base = counts[k], x.v end
        end
        if counts[string.format("%.4f", list[#list].v)] == best then base = list[#list].v end
        local L = { name = name, steps = {}, ev = {} }
        for i, x in ipairs(list) do
            L.ev[x.t] = { value = x.v }           -- no handle yet: taken over when first changed
            if math.abs(x.v - base) >= EPS then
                local after = list[i + 1]              -- the lock lasts until the next event
                L.steps[x.t] = { value = x.v, base = base, len = after and after.t > x.t and after.t - x.t or nil }
            end
        end
        if not ok then L = { name = name, foreign = true, steps = {}, ev = {} } nForeign = nForeign + 1
        else for _ in pairs(L.steps) do nLocks = nLocks + 1 end end
        out[pid] = L
    end
    return out, nLocks, nForeign
end

-- MPC writes the saved track in the background, so reading is two steps: save, then ask the helper
-- every READ_RETRY_MS until the file is complete.
local READ_RETRY_MS, READ_TRIES = 100, 30
local REREAD_MS = 3000       -- a changed clip is read again only if the last read is older than this
local reading = nil
-- Saving a track flashes MPC's "Progress" pop-up (~0.7 s). It cannot be closed (MPC reopens it), so save rarely.
local lastRead = 0
local clipInfo = {}   -- track/clip key -> { notes = start times of the notes, clipEnd }
local notesChanged = nil     -- the clip whose note list step presses changed: its locks may have to end elsewhere
local rebuild         -- defined with the lock code below; the clip reader calls it
local knownSize = nil   -- event count of the clip when the lock list last matched it (nil = not in step)
local pressSize       -- event count at the last look (defined here, used by the step press code below)
local function noteSize() pressSize = nil if knownSize ~= nil then knownSize = try(function() return events().GetSize() end) end end

-- Per track/clip memory, so switching back to a track does not save it again (saving flashes a box).
-- An entry is trusted only if every Q-Link name (at least 4) is in its table and the clip's event count is
-- unchanged. Kept while the script runs.
local mapCache = {}   -- key -> { map, byIndex, plugin, size }
local trackMaps = {}  -- track (index and name, any clip) -> the same, for a clip with nothing in it to read
local function namesFit(map)
    local qs = surface().qlinks
    local n, found = 0, 0
    for i = 0, nQ - 1 do
        local name = try(function() return qs[i].TargetName.value end)
        if name and name ~= "" then
            n = n + 1
            if map[name] then found = found + 1 end
        end
    end
    -- a page can hold a few names that are not plugin parameters (PLAYHEAD ...): allow up to 2 of those
    -- none of the names is a parameter of this plugin: the Q-Links show another page (Mixer ...), so the names say
    -- nothing; the track key and the clip size decide. A swapped plugin is caught by the first unknown name.
    return (found >= 4 and n - found <= 2) or found == 0, found .. "/" .. n
end

local function trackOf(key) return (tostring(key):gsub("|[^|]*$", "")) end

-- Knob turns made while the track is being read, written once the parameter numbers are known.
local turns, turnBase = {}, {}   -- list of turns; Q-Link name -> its value before the first of them
local triedRead = false          -- one read per step hold, so a track that can't be read doesn't flash the box again and again
local clearAfterRead = false
local function dropTurns(why)
    if #turns > 0 or clearAfterRead then log("dropped " .. #turns .. " knob turns: " .. why) end
    turns, turnBase, clearAfterRead = {}, {}, false
end

-- Why the track has to be read before a lock can be written, or nil.
local function needsRead()
    if mapKey ~= curKey then return "track not read yet" end
    local size = try(function() return events().GetSize() end)
    if size ~= knownSize and since(lastRead) >= REREAD_MS then
        return "clip size " .. tostring(size) .. " differs from " .. tostring(knownSize)
    end
    return nil
end

local function startRead(why)
    local key, trackName = currentKey()
    if not ensureHelper() then return end
    -- saving makes MPC re-send every Q-Link value; onQLink drops values that did not change
    local size = try(function() return events().GetSize() end)
    local row = try(mpc.clipMatrix.GetSelectedClipRow)
    log("saving track '" .. tostring(trackName) .. "' (" .. why .. ")")
    local ok, res = pcall(mpc.project.SaveTrack, trackName, TRACK_XTK)
    if not ok or res == false then log("SaveTrack failed: " .. tostring(res)) return end
    reading = { key = key, name = trackName, t0 = now(), tries = 0, at = now(), size = size, row = row }
end

-- Replace this clip's lock list with what the clip holds, keeping the handles of events we made.
local function adoptLocks(r, text, byIndex)
    local t0 = now()
    local arr = extractArray(text, "sharedClipMap")
    if not arr then log("no clips found in the saved track") return end
    local ok, clips = pcall(JSON.decode, arr)
    if not ok or type(clips) ~= "table" then log("clip list unreadable: " .. tostring(clips)) return end
    if r.size == nil then
        locksByKey[r.key] = {}; locks = locksByKey[r.key]
        log("no clip in the selected slot on this track: nothing to read")
        return
    end
    if r.size == 0 then
        locksByKey[r.key] = {}; locks = locksByKey[r.key]
        clipInfo[r.key] = { notes = {} }
        log("the selected clip is empty: no locks yet")
        return
    end
    local clip, info = chooseClip(clips, r.row, r.size)
    if not clip then log("existing locks not read: " .. info) return end
    local evs = (clip.value.eventList and clip.value.eventList.events) or {}
    local clipEnd = tonumber(clip.value.endPulses) or 3840
    local notes = noteTimes(evs)
    local prevInfo = clipInfo[r.key]
    clipInfo[r.key] = { notes = notes, clipEnd = clipEnd }
    local new, nLocks, nForeign = buildLocks(evs, byIndex, clipEnd)
    local old = locks
    for pid, L in pairs(new) do
        local o = old[pid]
        if o and not L.foreign then
            L.qi = o.qi
            L.mine = o.mine
            for t, e in pairs(L.ev) do
                local oe = o.ev[t]
                if L.steps[t] and o.steps[t] then L.steps[t].len = o.steps[t].len end
                if oe and oe.enc and math.abs(oe.value - e.value) < 1e-6 then e.enc = oe.enc end
            end
        end
    end
    locksByKey[r.key] = new
    locks = new
    knownSize, notesChanged = r.size, nil
    log(string.format("clip read: %d locks, %d notes, %d parameters with recorded automation left alone (%s, %d ms)",
        nLocks, #notes, nForeign, info, since(t0)))
    -- notes changed since the last read: move the restore points of the locks this script made
    if HOLD_UNTIL_NEXT_NOTE and prevInfo then
        local moved = 0
        for pid, L in pairs(new) do
            if L.mine and not L.foreign and next(L.steps) then rebuild(pid) moved = moved + 1 end
        end
        if moved > 0 then noteSize() log("restore points updated for " .. moved .. " parameters") end
    end
end

local function pollRefresh()
    local r = reading
    if since(r.at) < READ_RETRY_MS then return end
    r.tries = r.tries + 1
    unpackFn()
    local chunk, err = loadfile(TRACK_LUA)
    local text, msg
    if chunk then text, msg = chunk() else msg = "helper output unreadable: " .. tostring(err) end
    if not text then
        if tostring(msg):find("^not ready") and r.tries < READ_TRIES then r.at = now() return end
        reading = nil
        log("could not read track '" .. tostring(r.name) .. "': " .. tostring(msg) .. " (" .. r.tries .. " tries)")
        return
    end
    reading = nil
    if r.key ~= curKey then return end   -- the track changed meanwhile
    local map, n, plugin, byIndex = parseMap(text)
    paramMap, mapKey, mapPlugin = map, r.key, plugin
    mapCache[r.key] = { map = map, byIndex = byIndex, plugin = plugin }
    trackMaps[trackOf(r.key)] = mapCache[r.key]
    lastRead = now()
    log(string.format("track '%s' plugin=%s parameters=%d (%d ms, %d tries, %d KB)", tostring(r.name),
        tostring(plugin), n, since(r.t0), r.tries, #text // 1024))
    knownSize = r.size   -- even if the clip can't be matched: don't save again until the clip changes
    local ok, err = pcall(adoptLocks, r, text, byIndex)
    if not ok then log("reading the clip failed: " .. tostring(err)) end
end

-- ------------------------------------------------------------ locks
-- Playback sets the knob to the exact values we wrote (lock values and the base), so a change that lands on
-- one of them is playback, not you.
local function isOurValue(pid, v)
    local L = locks[pid]
    if not L then return false end
    for _, st in pairs(L.steps) do
        if math.abs(st.value - v) < EPS or math.abs(st.base - v) < EPS then return true end
    end
    return false
end

local function paramBase(pid)
    local L = locks[pid]
    if L then for _, st in pairs(L.steps) do return st.base end end
    return nil
end

-- An event read from the saved track has no handle. Creating the same event again gives one: MPC keeps a
-- single event per parameter and time. If MPC made a second event instead, undo that and leave the
-- parameter alone.
local function handleFor(pid, L, t, e)
    if e.enc then return e.enc end
    local ev = events()
    local before = ev.GetSize()
    local ok, enc = pcall(function() return ev.CreateProgramAutomationEvent(ID_BASE + pid, L.name, t, e.value) end)
    if not ok or not enc or enc == "" then log("taking over the event at t=" .. t .. " failed: " .. tostring(enc)) return nil end
    local after = ev.GetSize()
    if after ~= before then
        pcall(function() ev.DeleteEvent(enc) end)
        log(string.format("taking over %s t=%d made a second event (%d -> %d, now %d); leaving it alone",
            L.name, t, before, after, ev.GetSize()))
        L.foreign = true
        return nil
    end
    e.enc = enc
    return enc
end

local function removeEvents(pid, L)
    for t, e in pairs(L.ev) do
        local enc = handleFor(pid, L, t, e)
        if L.foreign then return end
        if enc then
            local ok, err = pcall(function() events().DeleteEvent(enc) end)
            if not ok then log("DeleteEvent failed " .. tostring(err)) end
        end
        L.ev[t] = nil
    end
end

-- Bring the clip's events for one parameter in line with its locks, touching only what changed:
-- MPC treats two events with the same parameter and time as one, so rewriting everything deletes the
-- events that were just recreated.
function rebuild(pid)   -- assigns the local declared above
    local L = locks[pid]
    local info = clipInfo[curKey or ""] or {}
    -- time -> value (no steps left: nothing wanted, every event goes)
    local want = computeWant(L, info.notes, info.clipEnd or math.huge, HOLD_UNTIL_NEXT_NOTE)
    for t, e in pairs(L.ev) do                       -- 1. drop times no longer wanted
        if want[t] == nil then
            local enc = handleFor(pid, L, t, e)
            if L.foreign then return end
            if enc then
                local ok, err = pcall(function() events().DeleteEvent(enc) end)
                if not ok then log("DeleteEvent failed " .. tostring(err)) end
            end
            L.ev[t] = nil
        end
    end
    local times = {}
    for t in pairs(want) do times[#times + 1] = t end
    table.sort(times)                                -- time 0 first
    for _, t in ipairs(times) do
        local v, e = want[t], L.ev[t]
        if e and math.abs(e.value - v) < 1e-6 then
            -- unchanged: leave it alone
        elseif e then                                -- 2. same time, new value: change it in place
            local h = handleFor(pid, L, t, e)
            if L.foreign then return end
            local ok, enc = pcall(function() return events().SetAutomationValue(h, v) end)
            if h and ok and enc and enc ~= "" then L.ev[t] = { enc = enc, value = v }
            else log("SetAutomationValue failed t=" .. t .. " " .. tostring(enc)) end
        else                                         -- 3. new time: create it
            local ok, enc = pcall(function()
                return events().CreateProgramAutomationEvent(ID_BASE + pid, L.name, t, v)
            end)
            if ok and enc and enc ~= "" then L.ev[t] = { enc = enc, value = v }
            else log("Create failed t=" .. t .. " " .. tostring(enc)) end
        end
    end
end

local noClipWarned = {}
local function noClip()
    log("no clip in the selected slot: lock not written")
    if not noClipWarned[curKey] then
        noClipWarned[curKey] = true
        pcall(mpc.ui.ShowTUIFeedback, "Step Lock", "Create or select a clip first")
    end
end

local function where(e)
    return string.format("pulse %d (step %d of %d pulses)", e.time, (e.time - BAR_OFFSET) // e.len + 1, e.len)
end

-- After step presses changed the notes: move the ends of the other locks to match.
local function followNotes()
    if notesChanged ~= curKey then return end
    notesChanged = nil
    for pid, L in pairs(locks) do
        if L.mine and not L.foreign and next(L.steps) then rebuild(pid) end
    end
    noteSize()
end

local function commit(e)
    if e.key ~= curKey then log("track or clip changed before the lock was written; dropped") return end
    if try(function() return events().GetSize() end) == nil then
        noClip()
        return
    end
    local L = locks[e.pid]
    if not L then L = { name = e.name, qi = e.qi, steps = {}, ev = {} } locks[e.pid] = L end
    if L.foreign then log(e.name .. " has recorded automation in this clip; not touching it") return end
    local base = paramBase(e.pid) or e.base
    if math.abs(e.value - base) < SNAP then          -- turned back to the unlocked value: remove the lock
        if not L.steps[e.time] then return end
        L.steps[e.time] = nil
        rebuild(e.pid)
        followNotes()
        noteSize()
        log("removed " .. e.name .. " at " .. where(e) .. " clip events=" .. tostring(events().GetSize()))
        return
    end
    L.steps[e.time] = { value = e.value, base = base, len = e.len }
    L.mine = true
    rebuild(e.pid)
    followNotes()
    noteSize()
    log("locked " .. e.name .. " (id " .. (ID_BASE + e.pid) .. ") at " .. where(e) .. " = " ..
        string.format("%.3f", e.value) .. " (base " .. string.format("%.3f", base) ..
        ") clip events=" .. tostring(events().GetSize()))
end

-- Put the live parameter back first: MPC writes a starting event at time 0 holding the live value
-- the first time a parameter is automated in a clip, so it must be the old value by then.
local writes = {}
local function startCommit(e)
    local base = paramBase(e.pid) or e.base
    ignoreUntil = now() + 900
    if RESTORE_LIVE then
        pcall(function() surface().qlinks[e.qi].SetValue(base) end)
    end
    writes[#writes + 1] = { e = e, at = now() }
end

-- Playback stopped on a locked step leaves the knob at the locked value: put the normal value back when the locks go.
local function restoreKnobs()
    local qs = surface().qlinks
    for i = 0, nQ - 1 do
        local name = try(function() return qs[i].TargetName.value end)
        local live = try(function() return qs[i].GetValue() end)
        for _, L in pairs(locks) do
            if live and name and name ~= "" and L.name == name and not L.foreign then
                for _, st in pairs(L.steps) do
                    if math.abs(live - st.value) < SNAP then
                        ignoreUntil = now() + 900
                        pcall(function() qs[i].SetValue(st.base) end)
                        if snap[i] then snap[i] = st.base end
                        break
                    end
                end
            end
        end
    end
end

local function clearAll()
    local n = 0
    restoreKnobs()
    for pid, L in pairs(locks) do
        if not L.foreign then for _ in pairs(L.ev) do n = n + 1 end removeEvents(pid, L) end
    end
    local keep = {}
    for pid, L in pairs(locks) do if L.foreign then keep[pid] = L end end
    locksByKey[curKey or ""] = keep
    locks, pending = keep, {}
    noteSize()
    log("cleared the locks on this track and clip (" .. n .. " events)")
end

local function addPending(pid, name, idx, val, base, steps, t)
    for at, len in pairs(steps) do
        pending[at .. ":" .. pid] = { time = at, len = len, pid = pid, name = name, qi = idx, value = val,
                                     base = paramBase(pid) or base or val, t = t, key = curKey }
    end
end

-- start time -> step length, for the step buttons held now
local function heldSteps()
    local set, len = {}, stepPulses()
    for s in pairs(held) do set[BAR_OFFSET + (s - 1) * len] = len end
    return set
end

local function sameSteps(a, b)
    for s in pairs(a) do if not b[s] then return false end end
    for s in pairs(b) do if not a[s] then return false end end
    return true
end

local function keepTurn(idx, name, val)
    if turnBase[name] == nil then turnBase[name] = snap[idx] or val end
    local playing, steps = try(mpc.sequencer.IsPlaying) == true, heldSteps()
    if not playing then          -- only the last value counts; while playing, some may turn out to be playback
        for _, q in ipairs(turns) do
            if q.name == name and not q.playing and sameSteps(q.steps, steps) then q.value, q.t = val, now() return end
        end
    end
    turns[#turns + 1] = { idx = idx, name = name, value = val, steps = steps, playing = playing, t = now() }
end

-- The track has been read: turn what was kept into locks.
local function useTurns()
    local list, bases = turns, turnBase
    turns, turnBase = {}, {}
    local lastOf = {}
    for _, q in ipairs(list) do lastOf[q.name] = q end
    for name, q in pairs(lastOf) do      -- the knob may have moved on while the box was on screen
        local link = surface().qlinks[q.idx]
        local still = nHeld > 0 and sameSteps(q.steps, heldSteps())
        if still and try(function() return link.TargetName.value end) == name then
            local v = try(link.GetValue)
            if v and math.abs(v - q.value) >= EPS then
                list[#list + 1] = { idx = q.idx, name = name, value = v, steps = q.steps, playing = q.playing, t = now() }
            end
        end
    end
    for _, q in ipairs(list) do
        local pid = paramMap[q.name]
        if not pid then
            log("no automation number for '" .. q.name .. "' on this track (plugin " .. tostring(mapPlugin) .. ")")
        elseif not (q.playing and isOurValue(pid, q.value)) then
            addPending(pid, q.name, q.idx, q.value, bases[q.name], q.steps, q.t)
        end
    end
    if #list > 0 then log("used " .. #list .. " knob turns made during the read") end
end

-- What the held steps did to the clip: pressing a step can add or remove a note. The script keeps its note list in
-- step with that, so the track needs no new save, and puts a removed note back when a knob turns.
local presses = {}       -- step -> { at = start time, d = nil | 1 | -1 }
local confirmed = false  -- Force: the clip changed when a pad went down, so the pads are in a step mode
local early = {}         -- Q-Links turned before that was known
local undone = false
local recheck = {}       -- Q-Link -> when it moved: MPC reports a move a moment before GetValue has the new value
local pressKey = nil     -- the clip at the last look
local stirred = {}       -- MPC: Q-Links that moved with no step known to be down
local rest = {}          -- MPC: Q-Link -> its value when no step was held
local function readRest(idx) local v = try(surface().qlinks[idx].GetValue) if v then rest[idx] = v end end
local knobLook = nil     -- true = a knob moved in this hold, look at all pads; false = done
local idleChange = nil   -- the clip changed with no pad down: MPC can report the note before the pad
local onQLink

local function clipSize() return try(function() return events().GetSize() end) end

local function recording()
    if try(mpc.sequencer.IsRecording) == true then return true end
    return try(function() return mpc.clipMatrix.TrackIsRecording(mpc.tracks.currentTrack.GetIndex()) end) == true
end

local function hasNote(at)
    local info = clipInfo[curKey or ""]
    for _, t in ipairs(info and info.notes or {}) do if math.abs(t - at) < GRID then return true end end
    return false
end

local function addNote(at, d)     -- keep the note list in step with a step press
    local info = clipInfo[curKey or ""]
    if not info or not info.notes then return end
    notesChanged = curKey
    if d > 0 then info.notes[#info.notes + 1] = at table.sort(info.notes) return end
    for i, t in ipairs(info.notes) do
        if math.abs(t - at) < GRID then table.remove(info.notes, i) return end
    end
end

-- Called every tick, before and after the pads are read.
local function watchClip()
    local size = clipSize()
    local was = pressSize
    pressSize = size
    local key = currentKey()
    local moved = key ~= pressKey            -- Launch mode: the pad selected another clip
    pressKey = key
    if moved then for _, p in pairs(presses) do p.other = true end end
    if size ~= was then dbg("clip size " .. tostring(was) .. " -> " .. tostring(size) .. " held=" .. nHeld .. " known=" .. tostring(knownSize) .. " reading=" .. tostring(reading ~= nil)) end
    if was == nil or size == nil or size == was then return end
    if moved then idleChange = nil return end
    if nHeld == 0 then idleChange = { was = was, t = now() } return end
    local new = {}
    for _, p in pairs(presses) do if p.d == nil and not p.other then new[#new + 1] = p end end
    local d = size - was
    if knownSize == was and #new > math.abs(d) then      -- several steps: a note can only be added where there was none
        local fit = {}
        for _, p in ipairs(new) do if hasNote(p.at) == (d < 0) then fit[#fit + 1] = p end end
        if #fit > 0 then new = fit end
    end
    if #new == 0 or math.abs(d) > #new or recording() then return end
    local clean = math.abs(d) == #new
    for _, p in ipairs(new) do
        p.d = d > 0 and 1 or -1
        if clean and knownSize == was then addNote(p.at, p.d) end
        if not clean then p.mixed = true end
    end
    if clean and knownSize == was then knownSize = size end
    confirmed = true
    local list = early
    early = {}
    for idx in pairs(list) do pcall(onQLink, idx) end
end

-- Put back the notes the held pads removed (all = true: also take away the ones they added).
local function undoPresses(all)
    if undone or currentKey() ~= curKey then return end
    local adds, removes = 0, 0
    for _, p in pairs(presses) do
        if p.mixed then return end
        if p.d == 1 then adds = adds + 1 elseif p.d == -1 then removes = removes + 1 end
    end
    if adds > 0 and (removes > 0 or not all) then return end      -- only a clean case is undone
    local n = adds + removes
    if n == 0 then return end
    undone = true
    local before = clipSize()
    local target, count = before + removes - adds, 0
    for _ = 1, n + 2 do                                            -- a knob move may sit on top of the list
        if clipSize() == target or try(mpc.commandManager.CanUndo) ~= true then break end
        pcall(mpc.commandManager.Undo)
        count = count + 1
    end
    if clipSize() == target then
        if knownSize == before then
            knownSize = target
            for _, p in pairs(presses) do if p.d then addNote(p.at, -p.d) end end
        end
        log("put back what the step pads changed (" .. count .. " undo)")
    else
        for _ = 1, count do pcall(mpc.commandManager.Redo) end
        log("could not put back what the step pads changed: size " .. tostring(before) .. " -> " .. tostring(clipSize()) .. ", wanted " .. target)
    end
    pressSize = nil
end

function onQLink(idx, again)   -- assigns the local declared above
    if nHeld == 0 then if not FORCE then stirred[idx] = true end return end
    if not again then recheck[idx] = now() if knobLook == nil then knobLook = true end end
    dbg("knob " .. idx .. " moved; confirmed=" .. tostring(confirmed) .. " reading=" .. tostring(reading ~= nil))
    if FORCE and not confirmed then early[idx] = true dbg("knob " .. idx .. " before the clip changed") return end
    local playing = try(mpc.sequencer.IsPlaying) == true
    if not LOCK_WHILE_PLAYING and playing then return end
    if ((ignoreUntil - now()) & 0xFFFFFFFF) < 1000 then return end   -- our own SetValue echo
    local q = surface().qlinks[idx]
    local name = q.TargetName.value
    if name == nil or name == "" or name == "PLAYHEAD" then return end   -- PLAYHEAD moves by itself during playback
    local val = q.GetValue()
    -- MPC re-sends every Q-Link's value at times without anything moving
    if snap[idx] and math.abs(val - snap[idx]) < EPS then return end
    if not undone and not reading and not (playing and mapKey == curKey and paramMap[name] and isOurValue(paramMap[name], val)) then undoPresses(false) end
    if reading then keepTurn(idx, name, val) return end
    -- while playing, the knob also moves to lock values and the base by itself: ignore exactly those values
    -- (to remove a lock while playing, stop just short of the old value; SNAP catches it)
    local pid = mapKey == curKey and paramMap[name] or nil
    if pid and playing and isOurValue(pid, val) then return end
    local why = needsRead()
    if not why and not pid then      -- the plugin may have been swapped on this track
        local w = tostring(mapKey) .. "|" .. name
        if warned[w] then return end
        warned[w] = true
        why = "no automation number for '" .. name .. "'"
    end
    if why and not triedRead then
        triedRead = true
        if try(function() return events().GetSize() end) == nil then noClip() return end
        startRead(why)
        if reading then keepTurn(idx, name, val) return end
    end
    if pid then addPending(pid, name, idx, val, snap[idx], heldSteps(), now()) end
end

local function checkTrack()
    local key = currentKey()
    if key ~= curKey then
        if curKey and mapCache[curKey] then mapCache[curKey].size = knownSize end
        log("track changed to " .. tostring(key))
        dropTurns("the track changed")
        curKey = key
        knownSize = nil
        locksByKey[key] = locksByKey[key] or {}
        locks, pending = locksByKey[key], {}
        paramMap, mapKey, mapPlugin = {}, nil, nil     -- read when the first knob is turned with a step held
        local c = mapCache[key]
        if c and c.size ~= nil then
            local fit, how = namesFit(c.map)
            local size = try(function() return events().GetSize() end)
            if not (fit and size == c.size) then
                log("track not from memory: names " .. how .. ", clip size " .. tostring(size) .. " vs " .. tostring(c.size))
            end
            if fit and size == c.size then
                paramMap, mapKey, mapPlugin = c.map, key, c.plugin
                knownSize = c.size
                log("track from memory: plugin=" .. tostring(c.plugin) .. " (names " .. how .. "), no save")
                return
            end
        end
        c = trackMaps[trackOf(key)]
        if c and try(function() return events().GetSize() end) == 0 then   -- an empty clip on a track read before
            local fit, how = namesFit(c.map)
            if fit then
                locksByKey[key] = {} locks = locksByKey[key]
                clipInfo[key] = { notes = {} }
                paramMap, mapKey, mapPlugin, knownSize = c.map, key, c.plugin, 0
                mapCache[key] = { map = c.map, byIndex = c.byIndex, plugin = c.plugin, size = 0 }
                log("empty clip on a known track: plugin=" .. tostring(c.plugin) .. " (names " .. how .. "), no save")
            end
        end
    end
end

function P.OnLoad()
    local qs = surface().qlinks
    nQ = qs.GetNumQLinks()
    for i = 0, nQ - 1 do
        local idx = i
        pcall(function() qs[idx].ValueString:listen(function() onQLink(idx) end, T) end)
    end
    if TEST_HOOK then
        pcall(function()
            for n = 0, 15 do
                P.mappings.script.AddNoteToScript(15, n)
                P.mappings.script.AddCCToScript(15, n)
            end
        end)
        log("TEST HOOK on: channel 16 notes 0-15 hold steps, CC 0-15 set Q-Links")
    end
    if not FORCE then for i = 0, nQ - 1 do readRest(i) end end
    P.timer.Start(50)
    log("loaded " .. VERSION .. " surface=" .. (surface() == mpc.controlSurface and "controlSurface" or "force") ..
        " steps=" .. (FORCE and "Force pads" or surface().stepSequencer and "buttons" or "none") .. " qlinks=" .. tostring(nQ))
end

function P.OnUnload()
    pcall(function() P.timer.Stop() end)
    local qs = surface().qlinks
    for i = 0, nQ - 1 do pcall(function() qs[i].ValueString:stopListening(T) end) end
    log("unloaded (locks already written stay in the clip)")
end

-- Is step n down? Force pads count from 1 at the bottom left; the steps start at the top left (57).
local function stepDown(n)
    local ok, p
    if FORCE then ok, p = pcall(mpc.force.pads.IsPressed, 57 - 8 * ((n - 1) // 8) + (n - 1) % 8)
    else ok, p = pcall(surface().stepSequencer.IsPressed, n) end
    return ok and p == true
end

-- Asking about a pad or step button makes MPC's screen wait for one audio block (about 3 ms), so asking about all of them
-- on every tick made the whole device slow. The clip's size costs nothing to read, and a step press often changes it. So
-- they are all looked at when that changes, once more a moment later (the note can come before the pad), and at the first
-- knob turn of a hold. In between only the held ones are asked about.
-- On the Force a press only counts if it changes the clip. On an MPC it always counts, so there a few buttons are also
-- asked about on each tick in turn, and all of them when a Q-Link moves (stirKnobs).
local SWEEP = 2             -- buttons per tick: all 16 in 0.4 s
local STIR_MS = 250         -- while a Q-Link keeps moving with no step held, look this often
local sweepAt = 0
local AGAIN_MS = 120
local lookAgain = nil

-- The pads that are down. want: stop at this many new ones.
local function lookAtPads(want)
    local down, new = {}, 0
    local function ask(n)
        if down[n] == nil then
            down[n] = stepDown(n)
            if down[n] and not held[n] then new = new + 1 end
        end
    end
    for n in pairs(held) do ask(n) end
    local last = FORCE and try(mpc.force.pads.LastHitPad)      -- most likely the one: saves asking about the rest
    if math.type(last) == "integer" and last >= 33 and last <= 64 then ask(8 * (7 - (last - 1) // 8) + (last - 1) % 8 + 1) end
    for n = 1, NSTEPS do
        if want and new >= want then break end
        ask(n)
    end
    return down, new
end

local function padsDown()
    local size, was = clipSize(), pressSize
    if was and size and size ~= was and currentKey() == pressKey and not recording() then
        local want = math.abs(size - was)
        local down, new = lookAtPads(want)
        lookAgain = new < want and { at = now(), want = want - new } or nil
        return down
    end
    if lookAgain and since(lookAgain.at) >= AGAIN_MS then
        local want = lookAgain.want
        lookAgain = nil
        return (lookAtPads(want))
    end
    local down = {}
    for n in pairs(held) do down[n] = stepDown(n) end
    if not FORCE then
        for _ = 1, SWEEP do
            sweepAt = sweepAt % NSTEPS + 1
            if down[sweepAt] == nil then down[sweepAt] = stepDown(sweepAt) end
        end
    end
    return down
end

local function goesDown(n)
    held[n] = true nHeld = nHeld + 1
    dbg("step " .. n .. " down")
    if nHeld == 1 and idleChange and since(idleChange.t) <= 200 then pressSize = idleChange.was end
    idleChange = nil
    presses[n] = { at = BAR_OFFSET + (n - 1) * stepPulses() }
end

-- MPC: a Q-Link moved and no step is known to be down. The value from before the turn is the last one read at rest.
local freeAt = {}           -- Q-Link -> when it last moved with no step held: it was moving before the press
local settle = {}           -- Q-Link -> when a hold ended: its value at rest has to be read again
local stirAt = nil
local function stirKnobs()
    for idx, t in pairs(freeAt) do        -- GetValue follows the report by a moment, so read it again once it is still
        if since(t) >= 300 and not stirred[idx] then freeAt[idx] = nil readRest(idx) end
    end
    for idx, t in pairs(settle) do
        if since(t) >= 300 and not stirred[idx] then settle[idx] = nil readRest(idx) end
    end
    if not next(stirred) or (stirAt and since(stirAt) < STIR_MS) then return end
    stirAt = now()
    local down, new = lookAtPads()
    if new == 0 then
        for idx in pairs(stirred) do freeAt[idx] = now() readRest(idx) end
        stirred = {}
        return
    end
    for n = 1, NSTEPS do if down[n] and not held[n] then goesDown(n) end end
    knobLook = false
end

function P.HandleTimer()
    local before = nHeld
    if not FORCE and nHeld == 0 then stirKnobs() end
    if nHeld > 0 and knobLook then      -- before the turn is read again below, so it counts for every pad that is down
        knobLook = false
        local down = lookAtPads()
        for n = 1, NSTEPS do if down[n] and not held[n] then goesDown(n) end end
    end
    for idx, t in pairs(recheck) do          -- before the pads are read, so a step let go just now still counts
        if since(t) >= 30 then recheck[idx] = nil pcall(onQLink, idx, true) end
    end
    local was = before
    local down = padsDown()
    for n = 1, NSTEPS do
        local p = down[n] == true or vheld[n] == true
        if p and not held[n] then goesDown(n)
        elseif not p and held[n] then held[n] = nil nHeld = nHeld - 1 dbg("step " .. n .. " up") end
    end
    if nHeld == 0 and was > 0 then presses, early, confirmed, undone, knobLook = {}, {}, false, false, nil
        if not FORCE then for i = 0, nQ - 1 do settle[i] = now() end end
    end
    for i = #testQ, 1, -1 do   -- test hook: MPC reports a script-set Q-Link value a moment later
        if since(testQ[i].t) >= 250 then
            local idx = testQ[i].idx
            table.remove(testQ, i)
            pcall(onQLink, idx)
        end
    end
    if was == 0 and nHeld > 0 then   -- first step down: remember every Q-Link's value
        triedRead = false
        if not reading then pcall(checkTrack) end
        local qs = surface().qlinks
        for i = 0, nQ - 1 do local ok, v = pcall(qs[i].GetValue) if ok then snap[i] = v end end
        for idx in pairs(stirred) do          -- turned before the step was seen
            if not freeAt[idx] then
                if rest[idx] then snap[idx] = rest[idx] end
                pcall(onQLink, idx)
            end
        end
        stirred, freeAt = {}, {}
    end
    watchClip()
    if nHeld == 0 and since(lastPoll) >= TRACK_POLL_MS then
        lastPoll = now()
        pcall(checkTrack)
    end
    if reading then
        local ok, err = pcall(pollRefresh)
        if not ok then reading = nil mapKey = nil log("reading the track failed: " .. tostring(err)) end
        if not reading then
            if mapKey == curKey and mapCache[curKey] then
                local ok2, err2 = pcall(useTurns)
                if not ok2 then log("using the kept turns failed: " .. tostring(err2)) end
                if clearAfterRead then clearAfterRead = false clearAll() end
            else dropTurns("the track could not be read") end
        end
    end
    if not reading then   -- the lock list is being replaced while a read runs: wait for it
        -- one hand moves one knob, maybe two: many Q-Links changing together is MPC re-sending its values (a
        -- plugin swap, a save), not a lock. Drop them and take a fresh snapshot.
        local cnt, parts, seen = 0, {}, {}
        for key, e in pairs(pending) do
            if not seen[e.pid] then seen[e.pid] = true cnt = cnt + 1 end
            if #parts < 6 then parts[#parts + 1] = e.name .. " " .. string.format("%.3f", e.base) .. "->" .. string.format("%.3f", e.value) end
        end
        if cnt > BURST_MAX then
            pending = {}
            local qs = surface().qlinks
            for i = 0, nQ - 1 do local ok, v = pcall(qs[i].GetValue) if ok then snap[i] = v end end
            log("ignored " .. cnt .. " Q-Link changes at once (MPC re-sending values): " .. table.concat(parts, ", "))
        end
        for key, e in pairs(pending) do
            if since(e.t) >= SETTLE_MS then pending[key] = nil startCommit(e) end
        end
    end
    for i = #writes, 1, -1 do
        local w = writes[i]
        if since(w.at) >= WRITE_DELAY_MS then table.remove(writes, i) commit(w.e) end
    end
    if held[15] and held[16] and (confirmed or not FORCE) then
        clearSince = clearSince or now()
        if since(clearSince) >= CLEAR_MS and not reading then
            clearSince = nil
            undoPresses(true)
            local why = needsRead()
            if why and try(function() return events().GetSize() end) then
                startRead(why)
                clearAfterRead = reading ~= nil
            end
            if not clearAfterRead then clearAll() end
        end
    else
        clearSince = nil
    end
end

function P.HandleMIDINoteOn(ch, note, vel)
    if TEST_HOOK and ch == 15 and note >= 0 and note < 16 then vheld[note + 1] = true log("TEST step " .. (note + 1) .. " down") end
end
function P.HandleMIDINoteOff(ch, note, vel)
    if TEST_HOOK and ch == 15 and note >= 0 and note < 16 then vheld[note + 1] = nil log("TEST step " .. (note + 1) .. " up") end
end
function P.HandleMIDICC(ch, cc, val)
    if TEST_HOOK and ch == 15 and cc >= 0 and cc < 16 then
        local ok, err = pcall(function() surface().qlinks[cc].SetValue(val / 127) end)
        testQ[#testQ + 1] = { idx = cc, t = now() }
        log("TEST Q-Link " .. (cc + 1) .. " -> " .. string.format("%.3f", val / 127) .. (ok and "" or (" failed: " .. tostring(err))))
    end
end
function P.HandleMIDISysex() end
