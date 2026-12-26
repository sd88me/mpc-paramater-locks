-- Step Lock: hold a step, move a Q-Link, and that value is locked for that step only.
-- It writes MPC's own pair of program-automation events into the selected clip: the new value at the
-- step start and the value from before you grabbed the knob at the next step start.
-- Clear the locks made on this track and clip: hold steps 15 and 16 together for 2 seconds.
--
-- Which automation number belongs to a Q-Link: MPC keeps each plugin track's Q-Link layout (name and
-- automation number of every parameter) in the track. The script saves the track to /tmp with
-- mpc.project.SaveTrack, the native helper steplock_native_N.so (next to this file) unpacks it into a
-- Lua file, and the script reads the table from it. So it works for any plugin, with no lists.
--
-- Limits: bar 1 only; 4/4 with 16 steps of 240 pulses; plugin tracks only; the lock list lives in
-- memory (lost when the script reloads; the events stay in the clip).
local T = "stepLock"
local VERSION = "v19"
stepLock = stepLock or {}
local P = stepLock

local PULSES       = 240      -- pulses per step (960 PPQ, 16 steps in 4/4)
local BAR_OFFSET   = 0        -- pulses before the bar being edited (bar 1 = 0)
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
local BURST_MAX = 3          -- more Q-Link changes than this at once are not a person turning knobs
local REFRESH_DELAY_MS = 2000 -- wait this long after a track change before saving it (a plugin that was just
                             -- created may still be starting: saving asks it for its state)
local ID_BASE = 4096         -- plugin parameter automation id = 4096 + automation index

local SRC = (debug and debug.getinfo and debug.getinfo(1, "S").source) or ""
local DIR = SRC:gsub("^@", ""):match("^(.*)/[^/]*$") or "."
-- The helper, built for 64-bit and 32-bit ARM; the one that doesn't match the device fails to load.
-- The number is the helper version: MPC keeps an already loaded library by path, so a changed helper gets a new name.
local NATIVES = { DIR .. "/steplock_native_2_arm64.so", DIR .. "/steplock_native_2_armhf.so", DIR .. "/steplock_native_2.so" }
local NATIVE = nil   -- the one that loaded
local TRACK_XTK = "/tmp/steplock-track.xtk"   -- fixed in steplock_native.c too
local TRACK_LUA = "/tmp/steplock-track.lua"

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
local lastPoll, refreshAt = 0, nil
local vheld = {}   -- test hook: steps held through MIDI
local testQ = {}   -- test hook: Q-Links set through MIDI, handled once MPC has applied the value

local function log(msg) print("STEPLOCK " .. msg) end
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

-- Turn the clip's program-automation events into locks. A parameter is taken over only if all its events
-- sit on step starts inside bar 1 (plus the restore at the start of bar 2); anything else is automation
-- someone recorded, and the parameter is left alone ("foreign").
-- Steps (1-based, counted through the whole clip) that start a note; a note a little off the grid counts for the
-- nearest step.
local function noteSteps(evs)
    local set, n = {}, 0
    for _, e in ipairs(evs) do
        if e.type == 3 and type(e.time) == "number" then
            local st = (e.time + PULSES // 2) // PULSES + 1
            if not set[st] then set[st] = true n = n + 1 end
        end
    end
    return set, n
end

-- time -> value the clip should hold for one parameter's locks.
-- notes: set of steps with a note, or nil (unknown); lastStep: the clip's last step.
local function computeWant(L, notes, lastStep, hold)
    local steps = {}
    for st in pairs(L.steps) do steps[#steps + 1] = st end
    table.sort(steps)
    local want = {}
    if steps[1] and BAR_OFFSET + (steps[1] - 1) * PULSES > 0 then want[0] = L.steps[steps[1]].base end
    for _, st in ipairs(steps) do
        local t0 = BAR_OFFSET + (st - 1) * PULSES
        want[t0] = L.steps[st].value
        local b = st + 1                               -- where the normal value comes back
        if hold and notes then
            b = nil
            for c = st + 1, lastStep do
                if L.steps[c] or notes[c] then b = c break end
            end
        end
        -- no later note: the value at time 0 brings it back when the clip loops
        if b and b <= lastStep and not L.steps[b] then want[BAR_OFFSET + (b - 1) * PULSES] = L.steps[st].base end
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
    local last = math.max(BAR_OFFSET + 16 * PULSES, clipEnd or 0)
    for pid, list in pairs(per) do
        table.sort(list, function(x, y) return x.t < y.t end)
        local name = byIndex[pid] or ("parameter " .. pid)
        local ok = true
        for _, x in ipairs(list) do
            if x.t % PULSES ~= 0 or x.t < BAR_OFFSET or x.t > last then ok = false end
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
        for _, x in ipairs(list) do
            L.ev[x.t] = { value = x.v }           -- no handle yet: taken over when first changed
            if math.abs(x.v - base) >= EPS then
                local s = (x.t - BAR_OFFSET) // PULSES + 1
                if s > 16 then ok = false else L.steps[s] = { value = x.v, base = base } end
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
local REREAD_MS = 3000       -- on a step press, read the clip again if the last read is older than this
local reading = nil
-- Saving a track flashes MPC's "Progress" pop-up (~0.7 s). It cannot be closed (MPC reopens it), so save rarely.
local lastRead = 0
local clipInfo = {}   -- track/clip key -> { notes = set of note steps, lastStep = last step of the clip }
local rebuild         -- defined with the lock code below; the clip reader calls it
local knownSize = nil   -- event count of the clip when the lock list last matched it (nil = not in step)
local function noteSize() if knownSize ~= nil then knownSize = try(function() return events().GetSize() end) end end

-- Per track/clip memory, so switching back to a track does not save it again (saving flashes a box).
-- An entry is trusted only if every Q-Link name (at least 4) is in its table and the clip's event count is
-- unchanged. Kept while the script runs.
local mapCache = {}   -- key -> { map, byIndex, plugin, print, size }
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

local function startRefresh()
    local key, trackName = currentKey()
    if key ~= mapKey then paramMap, mapKey, mapPlugin = {}, key, nil end
    if not ensureHelper() then return end
    -- saving makes MPC re-send every Q-Link value; onQLink drops values that did not change
    local size = try(function() return events().GetSize() end)
    local row = try(mpc.clipMatrix.GetSelectedClipRow)
    log("saving track '" .. tostring(trackName) .. "'")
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
        log("the selected clip is empty: no locks yet")
        return
    end
    local clip, info = chooseClip(clips, r.row, r.size)
    if not clip then log("existing locks not read: " .. info) return end
    local evs = (clip.value.eventList and clip.value.eventList.events) or {}
    local clipEnd = tonumber(clip.value.endPulses) or (BAR_OFFSET + 16 * PULSES)
    local notes, nNotes = noteSteps(evs)
    local prevInfo = clipInfo[r.key]
    clipInfo[r.key] = { notes = notes, lastStep = math.max(16, clipEnd // PULSES) }
    local new, nLocks, nForeign = buildLocks(evs, byIndex, clipEnd)
    local old = locks
    for pid, L in pairs(new) do
        local o = old[pid]
        if o and not L.foreign then
            L.qi = o.qi
            L.mine = o.mine
            for t, e in pairs(L.ev) do
                local oe = o.ev[t]
                if oe and oe.enc and math.abs(oe.value - e.value) < 1e-6 then e.enc = oe.enc end
            end
        end
    end
    locksByKey[r.key] = new
    locks = new
    knownSize = r.size
    log(string.format("clip read: %d locks, %d notes, %d parameters with recorded automation left alone (%s, %d ms)",
        nLocks, nNotes, nForeign, info, since(t0)))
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
    if r.key ~= curKey then refreshAt = now() return end   -- the track changed meanwhile: read again
    local map, n, plugin, byIndex = parseMap(text)
    paramMap, mapKey, mapPlugin = map, r.key, plugin
    mapCache[r.key] = { map = map, byIndex = byIndex, plugin = plugin }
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
    local want = computeWant(L, info.notes, info.lastStep or 16, HOLD_UNTIL_NEXT_NOTE)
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
local function commit(e)
    if e.key ~= curKey then log("track or clip changed before the lock was written; dropped") return end
    if try(function() return events().GetSize() end) == nil then
        log("no clip in the selected slot: lock not written")
        if not noClipWarned[curKey] then
            noClipWarned[curKey] = true
            pcall(mpc.ui.ShowTUIFeedback, "Step Lock", "Create or select a clip first")
        end
        return
    end
    local L = locks[e.pid]
    if not L then L = { name = e.name, qi = e.qi, steps = {}, ev = {} } locks[e.pid] = L end
    if L.foreign then log(e.name .. " has recorded automation in this clip; not touching it") return end
    local base = paramBase(e.pid) or e.base
    if math.abs(e.value - base) < SNAP then          -- turned back to the unlocked value: remove the lock
        if not L.steps[e.step] then return end
        L.steps[e.step] = nil
        rebuild(e.pid)
        noteSize()
        log("removed " .. e.name .. " step " .. e.step .. " clip events=" .. tostring(events().GetSize()))
        return
    end
    L.steps[e.step] = { value = e.value, base = base }
    L.mine = true
    rebuild(e.pid)
    noteSize()
    log("locked " .. e.name .. " (id " .. (ID_BASE + e.pid) .. ") step " .. e.step .. " = " ..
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

local function clearAll()
    local n = 0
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

local function onQLink(idx)
    if nHeld == 0 then return end
    if not LOCK_WHILE_PLAYING and mpc.sequencer.IsPlaying() then return end
    if ((ignoreUntil - now()) & 0xFFFFFFFF) < 1000 then return end   -- our own SetValue / SaveTrack echo
    local q = surface().qlinks[idx]
    local name = q.TargetName.value
    if name == nil or name == "" then return end
    local val = q.GetValue()
    -- MPC re-sends every Q-Link's value at times without anything moving
    if snap[idx] and math.abs(val - snap[idx]) < EPS then return end
    local pid = paramMap[name]
    if not pid then
        local w = tostring(mapKey) .. "|" .. name
        if not warned[w] and not reading then
            warned[w] = true
            refreshAt = now()   -- the plugin may have changed on this track: read it again once the steps are up
            log("no automation number for '" .. name .. "' on this track (plugin " .. tostring(mapPlugin) .. ")")
        end
        return
    end
    -- while playing, the knob also moves to lock values and the base by itself: ignore exactly those values
    -- (to remove a lock while playing, stop just short of the old value; SNAP catches it)
    if try(mpc.sequencer.IsPlaying) and isOurValue(pid, val) then return end
    for s = 1, 16 do
        if held[s] then
            local base = paramBase(pid) or snap[idx] or val
            pending[s .. ":" .. pid] = { step = s, pid = pid, name = name, qi = idx, value = val, base = base,
                                         t = now(), key = curKey }
        end
    end
end

local function checkTrack()
    local key = currentKey()
    if key ~= curKey then
        if curKey and mapCache[curKey] then mapCache[curKey].size = knownSize end
        log("track changed to " .. tostring(key) .. " (saving in " .. REFRESH_DELAY_MS .. " ms unless known)")
        curKey = key
        knownSize = nil
        locksByKey[key] = locksByKey[key] or {}
        locks, pending = locksByKey[key], {}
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
        refreshAt = now()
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
    P.timer.Start(50)
    log("loaded " .. VERSION .. " surface=" .. (surface() == mpc.controlSurface and "controlSurface" or "force") ..
        " stepButtons=" .. tostring(surface().stepSequencer ~= nil) .. " qlinks=" .. tostring(nQ))
end

function P.OnUnload()
    pcall(function() P.timer.Stop() end)
    local qs = surface().qlinks
    for i = 0, nQ - 1 do pcall(function() qs[i].ValueString:stopListening(T) end) end
    log("unloaded (locks already written stay in the clip)")
end

function P.HandleTimer()
    local ss = surface().stepSequencer
    local was = nHeld
    for n = 1, 16 do
        local ok, p = pcall(ss.IsPressed, n)
        p = (ok and p == true) or vheld[n] == true
        if p and not held[n] then held[n] = true nHeld = nHeld + 1
        elseif not p and held[n] then held[n] = nil nHeld = nHeld - 1 end
    end
    for i = #testQ, 1, -1 do   -- test hook: MPC reports a script-set Q-Link value a moment later
        if since(testQ[i].t) >= 250 then
            local idx = testQ[i].idx
            table.remove(testQ, i)
            pcall(onQLink, idx)
        end
    end
    if was == 0 and nHeld > 0 then   -- first step down: remember every Q-Link's value
        local qs = surface().qlinks
        for i = 0, nQ - 1 do local ok, v = pcall(qs[i].GetValue) if ok then snap[i] = v end end
        -- and read the clip again if it changed behind our back (MPC's own editors, undo): saving the track
        -- shows a message on screen, so only when the event count differs from what we expect
        local size = try(function() return events().GetSize() end)
        if not reading and curKey == mapKey and since(lastRead) >= REREAD_MS and size ~= knownSize then
            log("clip size " .. tostring(size) .. " differs from " .. tostring(knownSize) .. ": re-reading")
            local ok, err = pcall(startRefresh)
            if not ok then log("saving the track failed: " .. tostring(err)) end
        end
    end
    if nHeld == 0 and since(lastPoll) >= TRACK_POLL_MS then
        lastPoll = now()
        pcall(checkTrack)
    end
    if reading then
        local ok, err = pcall(pollRefresh)
        if not ok then reading = nil log("reading the track failed: " .. tostring(err)) end
    elseif refreshAt and nHeld == 0 and since(refreshAt) >= REFRESH_DELAY_MS then
        refreshAt = nil
        local ok, err = pcall(startRefresh)
        if not ok then log("saving the track failed: " .. tostring(err)) end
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
    if held[15] and held[16] then
        clearSince = clearSince or now()
        if since(clearSince) >= CLEAR_MS then clearSince = nil clearAll() end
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
