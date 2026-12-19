-- Step Lock: hold a step, move a Q-Link, and that value is locked for that step only.
-- It writes MPC's own pair of program-automation events into the selected clip: the new value at the
-- step start and the value from before you grabbed the knob at the next step start.
-- Clear all locks made this session: hold steps 15 and 16 together for 2 seconds.
-- Limits: bar 1 only, 4/4 with 16 steps of 240 pulses, Mono-101 parameters only (see PARAMS).
local T = "stepLock"
stepLock = stepLock or {}
local P = stepLock

local PULSES       = 240      -- pulses per step (960 PPQ, 16 steps in 4/4)
local BAR_OFFSET   = 0        -- pulses before the bar being edited (bar 1 = 0)
local SETTLE_MS    = 350      -- write once the knob has been still this long
local RESTORE_LIVE = true     -- put the live parameter back to its old value after the lock is written
local CLEAR_MS     = 2000
local LOCK_WHILE_PLAYING = true   -- playback moves the knobs too; changes equal to a value we wrote are taken as playback
local EPS = 0.002                 -- how close counts as 'the same value'
local WRITE_DELAY_MS = 150   -- wait after restoring the live value, before writing events
-- Q-Link target name -> automation id offset (id = 4096 + plugin parameter index). Mono-101 sliders.
local PARAMS = {
    ["LFO Rate"]=0, ["VCO Mod"]=2, ["Pulse Width"]=4, ["Pulse"]=6, ["Saw"]=7, ["Sub Osc"]=8, ["Noise"]=9,
    ["VCF Freq"]=11, ["VCF Res"]=12, ["VCF Env"]=13, ["VCF Mod"]=14, ["VCF Kybd"]=15,
    ["Attack"]=17, ["Decay"]=18, ["Sustain"]=19, ["Release"]=20, ["Volume"]=22, ["Tune"]=23,
    ["Portamento"]=24, ["Bend VCO"]=26, ["Bend VCF"]=27, ["Bend LFO"]=28, ["Overdrive"]=32, ["VCF FM Amount"]=37,
}
local ID_BASE = 4096

local held, nHeld, nQ = {}, 0, 0
local snap = {}               -- Q-Link raw values taken when the first step goes down
local pending = {}            -- "step:pid" -> edit waiting for the knob to settle
local locks = {}              -- pid -> { name, qi, steps = {[step] = {value, base}}, enc = {} }
local ignoreUntil = 0
local clearSince = nil
local warned = {}

local function log(msg) print("STEPLOCK " .. msg) end
local function now() return P.timer.Now() end
local function since(t) return (now() - t) & 0xFFFFFFFF end
local function events() return mpc.clipMatrix.selectedClip.events end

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

local function removeEvents(L)
    for t, e in pairs(L.ev) do
        local ok, err = pcall(function() events().DeleteEvent(e.enc) end)
        if not ok then log("DeleteEvent failed " .. tostring(err)) end
        L.ev[t] = nil
    end
end

-- Bring the clip's events for one parameter in line with its locks, touching only what changed:
-- MPC treats two events with the same parameter and time as one, so rewriting everything deletes the
-- events that were just recreated.
local function rebuild(pid)
    local L = locks[pid]
    local steps = {}
    for s in pairs(L.steps) do steps[#steps + 1] = s end
    table.sort(steps)
    local want = {}   -- time -> value
    if BAR_OFFSET + (steps[1] - 1) * PULSES > 0 then want[0] = L.steps[steps[1]].base end
    for _, s in ipairs(steps) do
        local t0 = BAR_OFFSET + (s - 1) * PULSES
        want[t0] = L.steps[s].value
        if not L.steps[s + 1] then want[t0 + PULSES] = L.steps[s].base end
    end
    for t, e in pairs(L.ev) do                       -- 1. drop times no longer wanted
        if want[t] == nil then
            local ok, err = pcall(function() events().DeleteEvent(e.enc) end)
            if not ok then log("DeleteEvent failed " .. tostring(err)) end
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
            local ok, enc = pcall(function() return events().SetAutomationValue(e.enc, v) end)
            if ok and enc and enc ~= "" then L.ev[t] = { enc = enc, value = v }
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

local function commit(key, e)
    local L = locks[e.pid]
    if not L then L = { name = e.name, qi = e.qi, steps = {}, ev = {} } locks[e.pid] = L end
    local prev = L.steps[e.step]
    L.steps[e.step] = { value = e.value, base = paramBase(e.pid) or e.base }
    rebuild(e.pid)
    log("locked " .. e.name .. " step " .. e.step .. " = " .. string.format("%.3f", e.value) ..
        " (base " .. string.format("%.3f", L.steps[e.step].base) .. ") clip events=" ..
        tostring(events().GetSize()))
end

-- Put the live parameter back first: MPC writes a starting event at time 0 holding the live value
-- the first time a parameter is automated in a clip, so it must be the old value by then.
local writes = {}
local function startCommit(e)
    local L = locks[e.pid]
    local prev = L and L.steps[e.step]
    local base = paramBase(e.pid) or e.base
    ignoreUntil = now() + 900
    if RESTORE_LIVE then
        pcall(function() mpc.controlSurface.qlinks[e.qi].SetValue(base) end)
    end
    writes[#writes + 1] = { e = e, at = now() }
end

local function clearAll()
    local n = 0
    for pid, L in pairs(locks) do for _ in pairs(L.ev) do n = n + 1 end removeEvents(L) end
    locks, pending = {}, {}
    log("cleared all locks (" .. n .. " events)")
end

local function onQLink(idx)
    if nHeld == 0 then return end
    if not LOCK_WHILE_PLAYING and mpc.sequencer.IsPlaying() then return end
    if ((ignoreUntil - now()) & 0xFFFFFFFF) < 1000 then return end   -- our own SetValue echo
    local q = mpc.controlSurface.qlinks[idx]
    local name = q.TargetName.value
    local pid = PARAMS[name]
    if not pid then
        if not warned[name] then warned[name] = true log("no automation id known for '" .. tostring(name) .. "'") end
        return
    end
    local val = q.GetValue()
    if isOurValue(pid, val) then return end
    for s = 1, 16 do
        if held[s] then
            local L = locks[pid]
            local base = paramBase(pid) or snap[idx] or val
            pending[s .. ":" .. pid] = { step = s, pid = pid, name = name, qi = idx, value = val, base = base, t = now() }
        end
    end
end

function P.OnLoad()
    local qs = mpc.controlSurface.qlinks
    nQ = qs.GetNumQLinks()
    for i = 0, nQ - 1 do
        local idx = i
        pcall(function() qs[idx].ValueString:listen(function() onQLink(idx) end, T) end)
    end
    P.timer.Start(50)
    log("loaded")
end

function P.OnUnload()
    pcall(function() P.timer.Stop() end)
    local qs = mpc.controlSurface.qlinks
    for i = 0, nQ - 1 do pcall(function() qs[i].ValueString:stopListening(T) end) end
    log("unloaded (locks already written stay in the clip)")
end

function P.HandleTimer()
    local ss = mpc.controlSurface.stepSequencer
    local was = nHeld
    for n = 1, 16 do
        local ok, p = pcall(ss.IsPressed, n)
        p = ok and p == true
        if p and not held[n] then held[n] = true nHeld = nHeld + 1
        elseif not p and held[n] then held[n] = nil nHeld = nHeld - 1 end
    end
    if was == 0 and nHeld > 0 then   -- first step down: remember every Q-Link's value
        local qs = mpc.controlSurface.qlinks
        for i = 0, nQ - 1 do local ok, v = pcall(qs[i].GetValue) if ok then snap[i] = v end end
    end
    for key, e in pairs(pending) do
        if since(e.t) >= SETTLE_MS then pending[key] = nil startCommit(e) end
    end
    for i = #writes, 1, -1 do
        local w = writes[i]
        if since(w.at) >= WRITE_DELAY_MS then table.remove(writes, i) commit(nil, w.e) end
    end
    if held[15] and held[16] then
        clearSince = clearSince or now()
        if since(clearSince) >= CLEAR_MS then clearSince = nil clearAll() end
    else
        clearSince = nil
    end
end

function P.HandleMIDINoteOn() end
function P.HandleMIDINoteOff() end
function P.HandleMIDICC() end
function P.HandleMIDISysex() end
