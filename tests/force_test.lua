-- Step Lock on a pretend Force: step pads that add or remove notes, Note mode, recording, Undo.
--   lua5.4 tests/force_test.lua [0 | -1]   (from the repo root; 0 and -1: what LastHitPad answers, see hint)
local f = assert(io.open("tests/turns_test.lua")) local head = f:read("a"):match("^(.-)%-%- TESTS") f:close()
head = head:gsub('assert%(realLoadfile%("script/stepLock.lua"%)%)%(%)', function()
    return [[do local h = assert(io.open("script/stepLock.lua")) local src = h:read("a") h:close()
        assert(load(src, "@/sdcard/Force Documents/Devices/StepLock/stepLock.lua"))() end]] end)
local body = ([==[
local lastHit = nil asked = 0
local hint = HINT   -- nil: LastHitPad gives nothing; 0: the pad; -1: counted from 0
local pads, padMode, recordingNow, undo, redo = {}, "step", false, {}, {}
local function copy() local c = {} for i, e in ipairs(clip()) do c[i] = { id = e.id, t = e.t, v = e.v } end return c end
local function put(c) clips[track .. "|" .. row] = c end
mpc.force = { qlinks = links, pads = { IsPressed = function(n) asked = asked + 1 return pads[n] == true end, LastHitPad = function() return lastHit end } }
mpc.sequencer.IsRecording = function() return recordingNow end
mpc.commandManager = {
    CanUndo = function() return #undo > 0 end,
    Undo = function() redo[#redo + 1] = copy() put(table.remove(undo)) end,
    Redo = function() undo[#undo + 1] = copy() put(table.remove(redo)) end,
}
local PAD = {} for n = 1, 32 do PAD[n] = 57 - 8 * ((n - 1) // 8) + (n - 1) % 8 end
local STEP = { ["1/16"] = 240, ["1/8"] = 480 }
local function notesAt(t) local k = 0 for _, e in ipairs(clip()) do if e.id == 1 and e.t == t then k = k + 1 end end return k end
local function down(n)
    pads[PAD[n]] = true
    if hint then lastHit = PAD[n] + hint end
    if padMode == "step" then
        undo[#undo + 1] = copy()
        local t = (n - 1) * STEP[division]
        for i, e in ipairs(clip()) do if e.id == 1 and e.t == t then table.remove(clip(), i) return end end
        table.insert(clip(), { id = 1, t = t, v = 0 })
    elseif padMode == "note" and recordingNow then table.insert(clip(), { id = 1, t = 333, v = 0 }) end
end
local function up(n) pads[PAD[n]] = nil end
clipLen = 7680
clips["0|1"] = {} P.OnLoad() run(1000)
asked = 0 run(5000) check(asked == 0, "with no pad touched the pads are not asked about (" .. asked .. ")")

down(1) run(300) turn(0, 0.9) run(2500) up(1) run(500)
check(saves == 1 and near(at(0, 0), 0.9) and notesAt(0) == 1, "an empty step: the note is added and the lock lands")
asked = 0
down(10) run(300) turn(0, 0.8) run(1000) up(10) run(500)
check(asked < 150, "one lock asks about few pads (" .. asked .. ", 1152 before)")
check(saves == 1 and near(at(0, 2160), 0.8) and notesAt(2160) == 1, "row 2, pad 2 is step 10; the next lock needs no save (" .. saves .. ")")
down(32) run(300) turn(1, 0.7) run(1000) up(32) run(500)
check(near(at(1, 7440), 0.7) and notesAt(7440) == 1, "row 4, last pad is step 32")
down(10) run(300) check(notesAt(2160) == 0, "(holding a step with a note removes it)") turn(1, 0.6) run(1000) up(10) run(500)
check(notesAt(2160) == 1 and near(at(1, 2160), 0.6) and near(at(0, 2160), 0.8), "turning a knob puts the note back, locks both ways stay")
check(saves == 1, "still one save (" .. saves .. ")")
down(10) run(1500) up(10) run(500) check(notesAt(2160) == 0, "holding without a knob removes the note as usual")
down(10) run(300) up(10) run(500)
local n = #clip()
padMode = "note" down(5) run(300) turn(2, 0.9) run(1500) up(5) run(500) links[2].v = 0.35
check(#clip() == n, "Note mode: holding a pad and turning a knob writes nothing")
recordingNow = true down(5) run(300) turn(2, 0.9) run(1500) up(5) run(500) links[2].v = 0.35 recordingNow = false
check(#clip() == n + 1 and at(2, 960) == nil, "recording in Note mode: the note only, no lock")
padMode = "step" down(20) run(200) flick(5, 0.8) run(1500) up(20) run(500)
check(near(at(5, 19 * 240), 0.8), "a quick flick, reported once before its value is there, still locks")
n = #clip()
padMode = "launch"      -- the pad selects another clip, with one event less
clips["0|2"] = {} for i = 1, #clip() - 1 do clips["0|2"][i] = { id = 1, t = i, v = 0 } end
n = #clip() local u, m = #undo, #clips["0|2"]
down(1) row = 2 run(300) turn(2, 0.9) run(1500) up(1) run(500) links[2].v = 0.35
check(#undo == u and #clips["0|2"] == m, "Launch mode: selecting a clip of nearly the same size is not a step")
row = 1 run(1000) check(#clip() == n, "and the first clip is as it was")
padMode = "step"
down(5) run(50) turn(3, 0.9) run(1500) up(5) run(500)
check(near(at(3, 960), 0.9), "a knob turned right after the press still counts")
down(7) pads[PAD[7]] = nil run(100) pads[PAD[7]] = true run(200) turn(3, 0.8) run(1500) up(7) run(500)
check(near(at(3, 1440), 0.8), "the note is reported just before the pad: the lock still lands")
down(3) down(4) run(200) turn(4, 0.9) run(1500) up(3) up(4) run(500)
check(near(at(4, 480), 0.9) and near(at(4, 720), 0.9) and notesAt(480) == 1 and notesAt(720) == 1, "two steps held together")
down(3) run(200) turn(4, 0.36) run(1500) up(3) run(500)
check(near(at(4, 480) or 0.35, 0.35) and near(at(4, 720), 0.9) and notesAt(480) == 1, "turning back to normal removes one lock and keeps the note")
down(22) run(200) down(24) table.remove(clip(), 1) run(200)      -- a press that leaves the event count as it was
turn(2, 0.9) run(1500) up(22) up(24) run(500)
check(near(at(2, 21 * 240), 0.9) and near(at(2, 23 * 240), 0.9), "a second step the event count did not show still locks")
division = "1/8" down(9) run(300) turn(0, 0.6) run(2500) up(9) run(500) division = "1/16"
check(near(at(0, 3840), 0.6), "1/8: pad 9 is the start of bar 2")
local before15, before16 = notesAt(14 * 240), notesAt(15 * 240)
down(15) run(100) down(16) run(4000) up(15) up(16) run(500)
local locksLeft = 0 for _, e in ipairs(clip()) do if e.id ~= 1 then locksLeft = locksLeft + 1 end end
check(locksLeft == 0, "steps 15+16 clear the locks (" .. locksLeft .. " left)")
check(notesAt(14 * 240) == before15 and notesAt(15 * 240) == before16, "and the notes of 15 and 16 are as before")
local s0 = saves track, name = 9, "Main" clips["9|1"] = {} run(1000) links[0].TargetName.value = "PLAYHEAD"
playing = true down(1) run(200) for i = 1, 5 do turn(0, i / 10) run(100) end up(1) run(500) playing = false
check(saves == s0, "the moving PLAYHEAD Q-Link never saves the track") links[0].TargetName.value = NAMES[1]
rawprint(fails == 0 and "PASSED" or "FAILED") os.exit(fails == 0 and 0 or 1)
]==])
for _, h in ipairs(arg[1] and { arg[1] } or { "nil" }) do assert(load(head .. body:gsub("HINT", h, 1), "=force_test"))() end
