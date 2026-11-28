-- Unit tests for analysis.lua. Run from the project folder with any Lua 5.3+:
--     lua tests/test_analysis.lua
package.path = "./?.lua;../?.lua;" .. package.path
local A = require("analysis")

local failures, total = 0, 0
local function check(name, condition, detail)
    total = total + 1
    if not condition then
        failures = failures + 1
        print("FAIL: " .. name .. (detail and (" -> " .. tostring(detail)) or ""))
    end
end

local function chord_notes(measure, pitches, dur)
    local notes = {}
    for _, p in ipairs(pitches) do notes[#notes + 1] = {pitch = p, measure = measure, dur = dur or 4, channel = 0, start_qn = (measure - 1) * 4, track = 1} end
    return notes
end
local function concat(...)
    local out = {}
    for _, list in ipairs({...}) do for _, n in ipairs(list) do out[#out + 1] = n end end
    return out
end

-- chord detection
local function weights_of(pcs) local w = {} for i = 1, 12 do w[i] = 0 end for _, pc in ipairs(pcs) do w[pc + 1] = w[pc + 1] + 1 end return w end
check("C major triad", A.detect_chord(weights_of({0, 4, 7})).name == "C")
check("A minor triad", A.detect_chord(weights_of({9, 0, 4})).name == "Am")
check("G7", A.detect_chord(weights_of({7, 11, 2, 5})).name == "G7")
check("Cmaj7", A.detect_chord(weights_of({0, 4, 7, 11})).name == "Cmaj7")
check("B dim", A.detect_chord(weights_of({11, 2, 5})).name == "Bdim")
check("single note has no chord", A.detect_chord(weights_of({0, 0, 0})) == nil)
check("chord pitches", table.concat(A.chord_pitches(0, "maj"), ",") == "48,52,55")

-- roman numerals
local c_major, a_minor = {tonic = 0, minor = false}, {tonic = 9, minor = true}
check("V in C", A.roman(7, "maj", c_major) == "V")
check("vi in C", A.roman(9, "min", c_major) == "vi")
check("VI in Am", A.roman(5, "maj", a_minor) == "VI", A.roman(5, "maj", a_minor))
check("III in Am", A.roman(0, "maj", a_minor) == "III", A.roman(0, "maj", a_minor))
check("vii dim in C", A.roman(11, "dim", c_major) == "vii°")

-- key estimation
local scale_weights = weights_of({0, 2, 4, 5, 7, 9, 11, 0, 4, 7, 0, 7})
local key = A.estimate_key(scale_weights)
check("estimates C major", key and key.tonic == 0 and not key.minor, A.key_label(key))
local minor_weights = weights_of({9, 11, 0, 2, 4, 5, 7, 9, 0, 4, 9, 4, 9})
key = A.estimate_key(minor_weights)
check("estimates A minor", key and key.tonic == 9 and key.minor, A.key_label(key))
check("no notes, no key", A.estimate_key(weights_of({})) == nil)

-- analysis of a I V vi IV progression in C
local notes = concat(chord_notes(1, {60, 64, 67}), chord_notes(2, {67, 71, 74}),
                     chord_notes(3, {69, 72, 76}), chord_notes(4, {65, 69, 72}))
local result = A.analyze(notes, {key = c_major})
local text = A.format_analysis(result)
check("progression detected", result.loop == "I V vi IV", result.loop)
check("names chords", text:find("bar 2: G") ~= nil and text:find("bar 3: Am") ~= nil, text)
check("fits key", text:find("Every note fits the key") ~= nil, text)

-- out-of-key note is reported
local with_clash = concat(notes, {{pitch = 61, measure = 2, dur = 1, channel = 0, start_qn = 4, track = 1}})
local clash = A.analyze(with_clash, {key = c_major})
check("out of key found", #clash.out_of_key == 1 and clash.out_of_key[1].pc == 1)
check("drums ignored in analysis", A.analyze({{pitch = 36, measure = 1, dur = 1, channel = 9}}).note_count == 0)
check("empty analysis message", A.format_analysis(A.analyze({})):find("nothing to analyse") ~= nil)

-- chord suggestions for a melody (C E G / D F# no: stay in key)
local melody = {
    {pitch = 64, measure = 1, dur = 2, channel = 0}, {pitch = 67, measure = 1, dur = 2, channel = 0},
    {pitch = 62, measure = 2, dur = 2, channel = 0}, {pitch = 67, measure = 2, dur = 2, channel = 0},
    {pitch = 64, measure = 3, dur = 2, channel = 0}, {pitch = 69, measure = 3, dur = 2, channel = 0},
    {pitch = 65, measure = 4, dur = 2, channel = 0}, {pitch = 69, measure = 4, dur = 2, channel = 0},
}
local options, err = A.suggest_chords(melody, c_major)
check("suggestions exist", options ~= nil and #options >= 2, err)
check("option 1 is the best fit", options[1].fit >= options[2].fit - 0.2)
check("option 1 first chord is C", options[1].chords[1].name == "C", options[1].chords[1].name)
check("option fit in range", options[1].fit > 0.8, options[1].fit)
check("options differ", table.concat(options[1].romans, " ") ~= table.concat(options[2].romans, " "))
check("bars cover melody", #options[1].bars == 4)
check("formatted text mentions choice", A.format_options(options):find("You choose") ~= nil)
check("needs a key", select(2, A.suggest_chords(melody, nil)) ~= nil)
check("needs a melody", select(2, A.suggest_chords({}, c_major)) ~= nil)
local minor_options = A.suggest_chords(melody, a_minor)
check("minor key works", minor_options and #minor_options >= 1)

-- roadmap
local empty = A.roadmap({})
check("empty project starts at beat", empty.next and empty.next.id == "beat")
local project = {}
for i = 1, 8 do project[#project + 1] = {pitch = 36, channel = 9, measure = 1, start_qn = i * 0.5, track = 3, dur = 0.2} end
check("drums tick the beat step", A.roadmap(project).steps[1].done and A.roadmap(project).next.id == "bass")
for i = 1, 4 do project[#project + 1] = {pitch = 36, channel = 0, measure = i, start_qn = (i - 1) * 4, track = 2, dur = 2} end
check("low notes tick bass", A.roadmap(project).steps[2].done)
for _, n in ipairs(chord_notes(1, {60, 64, 67})) do n.track = 4; project[#project + 1] = n end
check("chord ticks chords", A.roadmap(project).steps[3].done)
for i = 1, 6 do project[#project + 1] = {pitch = 72, channel = 0, measure = 1, start_qn = 8 + i, track = 5, dur = 1} end
check("lone high notes tick melody", A.roadmap(project).steps[4].done)
project[#project + 1] = {pitch = 60, channel = 0, measure = 17, start_qn = 64, track = 5, dur = 1}
check("16 bars ticks arrangement", A.roadmap(project).steps[5].done and A.roadmap(project).next == nil)
check("roadmap text", A.format_roadmap(empty):find("%[ %] Beat") ~= nil)

-- insights
local log = table.concat({
    "1000,session_start,", "1060,coach,", "1100,command_ok,draw_chord", "1110,draw_chord,",
    "1200,command_fail,Track 9 does not exist.", "1500,draw_drums,trap", "1510,command_ok,draw_drums",
}, "\n")
local events = A.parse_log(log)
check("parses log", #events == 7, #events)
local summary = A.summarize_log(events)
check("summary has session", summary:find("opened the panel 1 time") ~= nil, summary)
check("summary has first beat time", summary:find("8.3 minutes") ~= nil, summary)
check("summary has success rate", summary:find("2 of 3") ~= nil, summary)
check("beginner level", A.learner_level(events) == "beginner")
local many = {}
for i = 1, 70 do
    local names = {"draw_chord", "draw_drums", "edit_note", "set_key", "hum_ok", "beatbox_ok", "analyze", "chords"}
    many[#many + 1] = {t = i, event = names[(i % #names) + 1], detail = ""}
end
check("comfortable level", A.learner_level(many) == "comfortable")
check("empty log message", A.summarize_log({}):find("No usage data") ~= nil)
check("clean detail", A.clean_detail("a,b\nc") == "a b c")

print(string.format("%d checks, %d failed", total, failures))
if failures > 0 then os.exit(1) end
