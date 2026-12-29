-- Step Lock against a pretend MPC: when does it save the track, and does a lock made during the read still land?
--   lua5.4 tests/turns_test.lua   (from the repo root)
local clock, fails = 0, 0
local function check(ok, what) print((ok and "PASS " or "FAIL ") .. what) if not ok then fails = fails + 1 end end
local quiet = os.getenv("VERBOSE") == nil
local rawprint = print
print = function(m) if not (quiet and tostring(m):find("^STEPLOCK")) then rawprint(m) end end

local saves, readyAt, busyMs, broken = 0, 0, 800, false
local pressed, playing = {}, false
local division, clipLen = "1/16", 3840
local track, row, name = 0, 1, "Bass"
local clips = {}                       -- "track|row" -> list of events
local function clip() return clips[track .. "|" .. row] end
local links = {}
local asked = 0   -- how often a step button was asked about: each one holds up MPC's screen for about 3 ms
local function link(i, n, v)
    local L = { v = v, TargetName = { value = n }, cb = nil }
    L.GetValue = function() return L.v end
    L.SetValue = function(x) L.v = x if L.cb then L.cb() end end
    L.ValueString = { listen = function(_, f) L.cb = f end, stopListening = function() end }
    links[i] = L
end
local NAMES = { "VCF Freq", "VCF Res", "VCF Env", "VCF Mod", "Attack", "Decay" }
for i = 0, 15 do link(i, NAMES[i + 1] or "", 0.35) end
links.GetNumQLinks = function() return 16 end
local evs = {}
evs.GetSize = function() return #clip() end   -- raises without a clip, as MPC does
evs.CreateProgramAutomationEvent = function(id, _, t, v)
    for _, e in ipairs(clip()) do if e.id == id and e.t == t then e.v = v return id .. "@" .. t end end
    table.insert(clip(), { id = id, t = t, v = v }) return id .. "@" .. t
end
evs.DeleteEvent = function(h) for i, e in ipairs(clip()) do if e.id .. "@" .. e.t == h then table.remove(clip(), i) return end end end
evs.SetAutomationValue = function(h, v) for _, e in ipairs(clip()) do if e.id .. "@" .. e.t == h then e.v = v end end return h end
mpc = {
    controlSurface = { qlinks = links, stepSequencer = { IsPressed = function(n) asked = asked + 1 return pressed[n] == true end } },
    clipMatrix = { selectedClip = { events = evs }, GetSelectedClipRow = function() return row end },
    tracks = { currentTrack = { GetIndex = function() return track end, Name = setmetatable({}, { __index = function() return name end }) } },
    sequencer = { IsPlaying = function() return playing end, quantiser = { GetTimeDivision = function() return division end } },
    project = { SaveTrack = function() saves = saves + 1 readyAt = clock + busyMs return true end },
    ui = { ShowTUIFeedback = function() end },
}
JSON = { decode = function() -- the saved clip, as the script expects it
    local list = {}
    for _, e in ipairs(clip()) do list[#list + 1] = e.id == 1 and { type = 3, time = e.t } or { type = 2, time = e.t, automation = { note = 256, parameter = e.id, value = e.v } } end
    return { { key = row, value = { endPulses = clipLen, eventList = { events = list } } } }
end }
package.loadlib = function() return function() end end
local realLoadfile = loadfile
loadfile = function(p)
    if p ~= "/tmp/steplock-track.lua" then return realLoadfile(p) end
    return function()
        if broken or clock < readyAt then return nil, broken and "bad file" or "not ready" end
        local t = {}
        for i, n in ipairs(NAMES) do t[i] = string.format('{"parameterIndex": "%d", "automationIndex": %d, "value": 0.1, "name": "%s"}', i, 10 + i, n) end
        return '"description": {"version": 1, "name": "Mono-101"} ' .. table.concat(t) .. ' "sharedClipMap": [{}]'
    end
end
stepLock = { timer = { Start = function() end, Stop = function() end, Now = function() return clock end } }
assert(realLoadfile("script/stepLock.lua"))()
local P = stepLock
local function run(ms) for _ = 1, ms // 50 do clock = clock + 50 P.HandleTimer() end end
local function turn(i, v) links[i].v = v links[i].cb() end
local function flick(i, v) links[i].cb() links[i].v = v end     -- one report, and the new value only after it
local function at(i, t) for _, e in ipairs(clip()) do if e.id == 4096 + 11 + i and e.t == t then return e.v end end end
local function near(a, b) return a ~= nil and math.abs(a - b) < 1e-6 end

-- TESTS (force_test.lua uses everything above this line)
clips["0|1"], clips["1|1"], clips["1|2"] = {}, {}, {}
P.OnLoad() run(5000)
track, name = 1, "Pads" run(5000) track, name = 0, "Bass" run(5000)
check(saves == 0, "changing tracks saves nothing (" .. saves .. ")")
pressed[3] = true run(500) pressed[3] = nil run(500)
check(saves == 0, "pressing a step alone (a note) saves nothing")

pressed[5] = true run(200) turn(0, 0.6) run(100) turn(0, 0.9) run(100) pressed[5] = nil run(3000)
check(saves == 1, "the first turn reads the track once (" .. saves .. ")")
check(near(at(0, 960), 0.9), "step let go before the read was done: the lock is there, with the last value")
check(near(at(0, 1200), 0.35), "and the old value comes back at the next step")
check(near(links[0].v, 0.35), "the live knob is back")

pressed[9] = true run(200) turn(1, 0.7) run(1500) pressed[9] = nil run(1000)
check(saves == 1 and near(at(1, 1920), 0.7), "the next lock needs no read")

pressed[11] = true run(200) flick(1, 0.6) run(50) pressed[11] = nil run(1500)
check(near(at(1, 2400), 0.6), "a quick flick, reported once before its value is there, still locks")
track, name = 1, "Pads" run(1000)     -- two steps, one after another, during one read
pressed[1] = true run(100) turn(0, 0.8) run(100) pressed[1] = nil run(100)
pressed[4] = true run(100) turn(0, 0.2) run(100) pressed[4] = nil run(3000)
check(saves == 2 and near(at(0, 0), 0.8) and near(at(0, 720), 0.2), "two steps locked during one read: both are there")
check(near(at(0, 240), 0.35) and near(at(0, 960), 0.35), "both go back to the value from before the first turn")
row = 2 run(1000) pressed[2] = true run(100) turn(2, 0.6) run(1500) pressed[2] = nil run(1000)
check(saves == 2 and near(at(2, 240), 0.6), "an empty clip on a known track needs no read")

track, name, row = 0, "Bass", 1 run(1000)
pressed[7] = true run(100) turn(1, 0.1) run(1500) pressed[7] = nil run(1000)
check(saves == 2 and near(at(1, 1440), 0.1), "back on the first track: no read")

table.insert(clip(), { id = 1, t = 5, v = 0 }) run(4000)   -- a note was added
pressed[8] = true run(1000) check(saves == 2, "a changed clip alone is not read")
turn(1, 0.9) run(3000) pressed[8] = nil run(1000)
check(saves == 3 and near(at(1, 1680), 0.9) and near(at(1, 1440), 0.1), "it is read at the next turn, and old locks stay")

track, name = 5, "New" clips["5|1"] = {} run(1000) broken = true
pressed[1] = true run(100) for k = 1, 8 do turn(0, 0.4 + k / 20) run(300) end pressed[1] = nil run(1000)
check(saves == 4 and #clip() == 0, "a track that can't be read: one try per hold, nothing written")
broken = false links[0].v = 0.35
pressed[1] = true run(100) turn(0, 0.9) run(100) track, name = 0, "Bass" pressed[1] = nil run(3000)
check(#clips["5|1"] == 0 and near(at(0, 960), 0.9), "track changed during the read: nothing lands on the wrong track")

track, name, row = 6, "Empty slot", 1 run(1000) local before = saves
pressed[1] = true run(100) turn(3, 0.9) run(500) pressed[1] = nil run(500)
check(saves == before, "no clip selected: no read")

track, name = 1, "Pads" row = 1 run(1000) local n0 = #clip()
clips["7|1"] = {} for i, e in ipairs(clip()) do clips["7|1"][i] = { id = e.id, t = e.t, v = e.v } end
track, name = 7, "Copy" run(1000) for i = 0, 5 do links[i].v = 0.35 end
playing = true pressed[12] = true run(100) turn(0, 0.8) run(200) turn(0, 0.35) run(3000) pressed[12] = nil playing = false run(1000)
check(#clip() == n0, "while playing, knob moves made by existing locks don't become new locks")
pressed[15], pressed[16] = true, true run(5000) pressed[15], pressed[16] = nil, nil run(500)
check(#clip() == 0, "15+16 clears the locks")
track, name = 8, "Copy 2" clips["8|1"] = { { id = 4107, t = 0, v = 0.35 }, { id = 4107, t = 480, v = 0.9 }, { id = 4107, t = 720, v = 0.35 } } run(1000)
pressed[15], pressed[16] = true, true run(5000) pressed[15], pressed[16] = nil, nil run(500)
check(#clip() == 0, "15+16 on a track not read yet clears them too")
local function lock(step, i, v) pressed[step] = true run(200) turn(i, v) run(1500) pressed[step] = nil run(1000) end
local function fresh(n, div) track, name, row, division = n, "T" .. n, 1, div clips[n .. "|1"] = {} for i = 0, 5 do links[i].v = 0.35 end run(1000) end
-- not every button is asked about on every tick, so a turn can come before the step is seen
fresh(50, "1/16") asked = 0 run(5000)
check(asked <= 200, "with nothing touched few buttons are asked about (" .. asked .. " in 5 s, 1600 before)")
for step = 1, 16 do for i = 0, 5 do turn(i, 0.35) end run(1000)
    pressed[step] = true turn(0, 0.6) run(50) turn(0, 0.9) run(1500) pressed[step] = nil run(1000) end
local good = 0 for s = 1, 16 do if near(at(0, (s - 1) * 240), 0.9) then good = good + 1 end end
check(good == 16 and near(at(0, 3840), 0.35), "pressed and turned at once: the lock lands on every step (" .. good .. " of 16), with the value from before")
fresh(51, "1/16") lock(1, 0, 0.9) turn(1, 0.4) run(50) turn(1, 0.5) run(50) turn(1, 0.6) pressed[6] = true run(2000) pressed[6] = nil run(1000)
check(at(1, 1200) == nil, "a knob turned just before the press is not a lock")
turn(1, 0.65) run(50) turn(1, 0.7) run(100) pressed[6] = true run(400) turn(1, 0.9) run(1500) pressed[6] = nil run(1000)
check(near(at(1, 1200), 0.9) and near(at(1, 1440), 0.7), "still turning when the step goes down: back to the value at the press")
turn(1, 0.35) run(1000) pressed[3] = true run(500) pressed[8] = true turn(2, 0.8) run(1500) pressed[3] = nil pressed[8] = nil run(1000)
check(near(at(2, 480), 0.8) and near(at(2, 1680), 0.8), "a second step pressed as the knob turns gets the lock too")
-- step sizes: the step button's place in the clip follows MPC's time division
clipLen = 15360
for k, c in ipairs({ { "1/8", 13, 5760, 480 }, { "1/8T", 13, 3840, 320 }, { "1/16T", 5, 640, 160 }, { "1/32", 16, 1800, 120 }, { "1/4", 6, 4800, 960 }, { "1/64T", 4, 120, 40 }, { "1/2", 2, 1920, 1920 }, { "4/4 T", 2, 2560, 2560 } }) do
    fresh(20 + k, c[1]) lock(c[2], 0, 0.9)
    local back = at(0, c[3] + c[4])
    check(near(at(0, c[3]), 0.9) and near(back, 0.35) and at(0, (c[2] - 1) * 240) == (c[3] == (c[2] - 1) * 240 and 0.9 or nil),
        string.format("%s: step %d lands on pulse %d and ends at %d", c[1], c[2], c[3], c[3] + c[4]))
end
fresh(30, "1/8") lock(13, 0, 0.9) division = "1/16" lock(3, 0, 0.7)
check(near(at(0, 5760), 0.9) and near(at(0, 6240), 0.35) and near(at(0, 480), 0.7) and near(at(0, 720), 0.35), "1/8 and 1/16 locks live side by side")
local n1 = #clip() lock(3, 0, 0.8)
check(#clip() == n1 and near(at(0, 480), 0.8), "locking the same step again only changes its value")
-- the same clip read back from the saved track
clips["31|1"] = {} for i, e in ipairs(clip()) do clips["31|1"][i] = { id = e.id, t = e.t, v = e.v } end
track, name, division = 31, "T31", "1/8" for _, t in ipairs({ 0, 720, 6240 }) do table.insert(clip(), { id = 1, t = t, v = 0 }) end for i = 0, 5 do links[i].v = 0.35 end run(1000) lock(16, 0, 0.6)
check(near(at(0, 5760), 0.9) and near(at(0, 6240), 0.35) and near(at(0, 480), 0.8) and near(at(0, 720), 0.35) and near(at(0, 7200), 0.6),
    "locks read back from the clip keep their place and length, in bar 2 too")
pressed[15], pressed[16] = true, true run(5000) pressed[15], pressed[16] = nil, nil run(500)
check(#clip() == 3, "15+16 clears locks in both bars and leaves the notes")
fresh(34, "1/16") lock(16, 0, 0.9)
check(near(at(0, 3600), 0.9) and near(at(0, 3840), 0.35), "a lock on step 16 of an empty clip doesn't run on into bar 2")
track, name, clipLen = 35, "T35", 3840 clips["35|1"] = { { id = 1, t = 0, v = 0 }, { id = 1, t = 960, v = 0 } } run(1000)
lock(2, 0, 0.9) check(near(at(0, 240), 0.9) and at(0, 480) == nil and near(at(0, 960), 0.35), "a lock holds until the next note")
division = "1/8" lock(13, 0, 0.6) check(near(at(0, 5760), 0.6) and near(at(0, 960), 0.35), "a clip made longer since the read: bar 2 can be locked")
clipLen = 15360
fresh(36, "1/16") lock(4, 0, 0.9) lock(8, 1, 0.8) links[0].v = 0.9 links[1].v = 0.5   -- stopped on step 4; knob 2 moved by hand
pressed[15], pressed[16] = true, true run(5000) pressed[15], pressed[16] = nil, nil run(1500)
check(#clip() == 0 and near(links[0].v, 0.35), "clearing puts a knob left on a locked value back to normal, and writes no lock")
check(near(links[1].v, 0.5), "and leaves a knob set to another value alone")
fresh(32, "odd") lock(2, 0, 0.9)
check(near(at(0, 240), 0.9), "an unknown time division falls back to 1/16")
-- automation someone recorded is not on the grid: left alone
track, name, division = 33, "T33", "1/8" clips["33|1"] = { { id = 4107, t = 13, v = 0.2 }, { id = 4107, t = 471, v = 0.5 } } run(1000) lock(2, 0, 0.9)
check(#clip() == 2, "recorded automation is left alone")

-- a step mode where pressing a step enters a note (MPC adds it itself; undo takes it back)
local undoList = {}
mpc.commandManager = { CanUndo = function() return #undoList > 0 end, Redo = function() end,
    Undo = function() table.remove(undoList)() end }
local function press(n)
    local t, c = (n - 1) * 240, clip()
    pressed[n] = true
    for i, e in ipairs(c) do if e.id == 1 and e.t == t then
        local gone = table.remove(c, i) undoList[#undoList + 1] = function() table.insert(c, gone) end return end end
    local new = { id = 1, t = t, v = 0 } table.insert(c, new)
    undoList[#undoList + 1] = function() for i, e in ipairs(c) do if e == new then table.remove(c, i) return end end end
end
local function hasNote(n) for _, e in ipairs(clip()) do if e.id == 1 and e.t == (n - 1) * 240 then return true end end return false end
fresh(40, "1/16") local s1 = saves
press(2) run(200) turn(0, 0.9) run(2500) pressed[2] = nil run(500)
press(10) run(200) turn(1, 0.8) run(1500) pressed[10] = nil run(500)
check(saves == s1 + 1 and near(at(0, 240), 0.9) and near(at(1, 2160), 0.8), "steps that enter notes: one save for both locks (" .. saves - s1 .. ")")
check(near(at(0, 2160), 0.35) and at(0, 480) == nil, "the first lock now lasts until the new note on step 10")
press(6) run(200) turn(2, 0.7) run(1500) pressed[6] = nil run(500)
check(saves == s1 + 1 and near(at(0, 1200), 0.35) and at(0, 2160) == nil, "a note on step 6 in between: the first lock ends there")
check(near(at(2, 1200), 0.7) and near(at(2, 2160), 0.35), "and the lock on step 6 lasts until step 10")
press(6) run(200) turn(1, 0.6) run(1500) pressed[6] = nil run(500)
check(hasNote(6) and near(at(1, 1200), 0.6) and saves == s1 + 1, "a press that removes the note: the lock lands and the note is back")
pressed[4] = true run(200) turn(3, 0.9) run(1500) pressed[4] = nil run(500)
check(near(at(3, 720), 0.9) and not hasNote(4) and saves == s1 + 1, "a step mode that enters no notes still locks")
press(15) press(16) run(5000) pressed[15], pressed[16] = nil, nil run(500)
check(#clip() == 3 and hasNote(2) and hasNote(6) and hasNote(10), "15+16 clears the locks and leaves the notes (" .. #clip() .. " events)")
local s2 = saves
press(15) run(200) turn(0, 0.9) run(1500) pressed[15] = nil run(500)      -- step 15 now has a note
pressed[15] = true run(100) press(16) run(4000) pressed[15], pressed[16] = nil, nil run(500)
check(#clip() == 4 and hasNote(15) and not hasNote(16) and saves == s2, "clearing when only one of the two steps gets a note needs no save (" .. saves - s2 .. " saves, " .. #clip() .. " events)")
rawprint(fails == 0 and "PASSED" or "FAILED") os.exit(fails == 0 and 0 or 1)
