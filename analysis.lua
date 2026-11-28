-- analysis.lua: the "music brain" of the REAPER AI Co-Producer.
--
-- Pure Lua with no REAPER calls, so it can be unit tested outside REAPER
-- (see tests/test_analysis.lua). The panel feeds it plain note tables:
--   note = {pitch = 0..127, measure = 1-based bar number, dur = length in beats,
--           start_qn = start in beats, track = track number, channel = 0..15}
--
-- Everything here is explanation and suggestion: it describes what the user made
-- and offers options. It never writes music by itself.

local M = {}

local NAMES = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
M.NAMES = NAMES

function M.note_name(pc) return NAMES[(pc % 12) + 1] end

-- ---------------------------------------------------------------------------
-- Key estimation (Krumhansl-Schmuckler profiles)
local MAJOR_PROFILE = {6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88}
local MINOR_PROFILE = {6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17}

local function correlation(a, b)
    local mean_a, mean_b = 0, 0
    for i = 1, 12 do mean_a = mean_a + a[i]; mean_b = mean_b + b[i] end
    mean_a, mean_b = mean_a / 12, mean_b / 12
    local numerator, da, db = 0, 0, 0
    for i = 1, 12 do
        local x, y = a[i] - mean_a, b[i] - mean_b
        numerator = numerator + x * y
        da, db = da + x * x, db + y * y
    end
    if da == 0 or db == 0 then return 0 end
    return numerator / math.sqrt(da * db)
end

-- weights[1..12] = how much of each pitch class (C..B) is played.
-- Returns {tonic = 0..11, minor = bool, score = correlation} or nil (not enough notes).
function M.estimate_key(weights)
    local total = 0
    for i = 1, 12 do total = total + (weights[i] or 0) end
    if total <= 0 then return nil end
    local best, second
    for tonic = 0, 11 do
        local rotated_major, rotated_minor = {}, {}
        for i = 1, 12 do
            rotated_major[i] = MAJOR_PROFILE[((i - 1 - tonic) % 12) + 1]
            rotated_minor[i] = MINOR_PROFILE[((i - 1 - tonic) % 12) + 1]
        end
        local w = {}
        for i = 1, 12 do w[i] = weights[i] or 0 end
        for _, candidate in ipairs({
            {tonic = tonic, minor = false, score = correlation(w, rotated_major)},
            {tonic = tonic, minor = true, score = correlation(w, rotated_minor)},
        }) do
            if not best or candidate.score > best.score then best, second = candidate, best
            elseif not second or candidate.score > second.score then second = candidate end
        end
    end
    best.margin = second and (best.score - second.score) or 0
    return best
end

function M.key_label(key)
    if not key then return "unknown" end
    return M.note_name(key.tonic) .. (key.minor and " minor" or " major")
end

-- ---------------------------------------------------------------------------
-- Chords
local TEMPLATES = {
    {suffix = "",     quality = "maj",  tones = {0, 4, 7}},
    {suffix = "m",    quality = "min",  tones = {0, 3, 7}},
    {suffix = "dim",  quality = "dim",  tones = {0, 3, 6}},
    {suffix = "7",    quality = "dom7", tones = {0, 4, 7, 10}},
    {suffix = "maj7", quality = "maj7", tones = {0, 4, 7, 11}},
    {suffix = "m7",   quality = "min7", tones = {0, 3, 7, 10}},
}
local QUALITY_TONES, QUALITY_SUFFIX = {}, {}
for _, template in ipairs(TEMPLATES) do
    QUALITY_TONES[template.quality] = template.tones
    QUALITY_SUFFIX[template.quality] = template.suffix
end

function M.chord_name(root, quality)
    return M.note_name(root) .. (QUALITY_SUFFIX[quality] or "")
end

-- MIDI pitches for a chord, with the root placed in the octave starting at `base` (default C3 = 48).
function M.chord_pitches(root, quality, base)
    base = base or 48
    local root_pitch = base + (root % 12)
    local pitches = {}
    for _, tone in ipairs(QUALITY_TONES[quality] or QUALITY_TONES.maj) do pitches[#pitches + 1] = root_pitch + tone end
    return pitches
end

-- Best-fitting chord for the pitch classes in `weights` (1..12). Returns nil for fewer than 2 pitch classes.
function M.detect_chord(weights)
    local total, distinct = 0, 0
    for i = 1, 12 do
        local w = weights[i] or 0
        total = total + w
        if w > 0 then distinct = distinct + 1 end
    end
    if distinct < 2 then return nil end
    local best
    for root = 0, 11 do
        for _, template in ipairs(TEMPLATES) do
            local in_chord = {}
            local covered, missing = 0, 0
            for _, tone in ipairs(template.tones) do
                local pc = (root + tone) % 12
                in_chord[pc] = true
                local w = weights[pc + 1] or 0
                covered = covered + w
                if w == 0 then missing = missing + 1 end
            end
            local outside = 0
            for pc = 0, 11 do if not in_chord[pc] then outside = outside + (weights[pc + 1] or 0) end end
            local score = covered - 0.8 * outside - 0.25 * total * missing + 0.15 * (weights[root + 1] or 0)
            if template.quality ~= "maj" and template.quality ~= "min" and template.quality ~= "dim" then
                score = score - 0.02 * total   -- prefer plain triads unless the 7th is really there
            end
            if not best or score > best.score then
                best = {root = root, quality = template.quality, score = score,
                        name = M.chord_name(root, template.quality), fit = covered / total}
            end
        end
    end
    return best
end

-- ---------------------------------------------------------------------------
-- Roman numerals relative to a key
local DEGREE_LABEL = {[0] = "I", "bII", "II", "bIII", "III", "IV", "bV", "V", "bVI", "VI", "bVII", "VII"}
function M.roman(root, quality, key)
    if not key then return nil end
    local interval = (root - key.tonic) % 12
    local label = DEGREE_LABEL[interval]
    if key.minor and (interval == 3 or interval == 8 or interval == 10) then
        label = label:gsub("^b", "")   -- III, VI, VII are the normal degrees in a minor key
    end
    if quality == "min" or quality == "min7" or quality == "dim" then label = label:lower() end
    if quality == "dim" then label = label .. "°"
    elseif quality == "dom7" or quality == "min7" then label = label .. "7"
    elseif quality == "maj7" then label = label .. "maj7" end
    return label
end

-- Diatonic triads of a key (plus the major V that minor keys borrow).
function M.diatonic_chords(key)
    local intervals = key.minor and {0, 2, 3, 5, 7, 8, 10} or {0, 2, 4, 5, 7, 9, 11}
    local qualities = key.minor and {"min", "dim", "maj", "min", "min", "maj", "maj"}
        or {"maj", "min", "min", "maj", "maj", "min", "dim"}
    local chords = {}
    for i = 1, 7 do
        local root = (key.tonic + intervals[i]) % 12
        chords[#chords + 1] = {root = root, quality = qualities[i], name = M.chord_name(root, qualities[i]),
                               roman = M.roman(root, qualities[i], key), degree = i}
    end
    if key.minor then
        local root = (key.tonic + 7) % 12
        chords[#chords + 1] = {root = root, quality = "maj", name = M.chord_name(root, "maj"),
                               roman = M.roman(root, "maj", key), degree = 5}
    end
    return chords
end

local function in_scale(pc, key)
    local scale = key.minor and {[0] = true, [2] = true, [3] = true, [5] = true, [7] = true, [8] = true, [10] = true}
        or {[0] = true, [2] = true, [4] = true, [5] = true, [7] = true, [9] = true, [11] = true}
    return scale[(pc - key.tonic) % 12] == true
end
M.in_scale = in_scale

-- Well-known loops, to name what the user has made.
local KNOWN_LOOPS = {
    {"I V vi IV",   "the classic four-chord pop loop"},
    {"vi IV I V",   "the four-chord pop loop, started from the minor chord"},
    {"I vi IV V",   "the 1950s-style loop"},
    {"I IV V IV",   "a rock/blues-flavoured loop"},
    {"I IV V I",    "the basic three-chord cadence"},
    {"i VI III VII","a common minor-key pop loop"},
    {"i VII VI VII","a common minor-key loop with a rock feel"},
    {"i iv V i",    "a classic minor-key cadence"},
    {"i iv VII III","a moody minor-key loop"},
    {"ii V I",      "the jazz ii-V-I cadence"},
}

local function loop_name(romans)
    local text = table.concat(romans, " ")
    for _, loop in ipairs(KNOWN_LOOPS) do
        if text == loop[1] then return loop[1], loop[2] end
    end
    if #romans >= 8 then   -- a 4-chord loop played twice
        local half = #romans // 2
        local first, second = table.concat(romans, " ", 1, half), table.concat(romans, " ", half + 1)
        if first == second then
            for _, loop in ipairs(KNOWN_LOOPS) do
                if first == loop[1] then return loop[1], loop[2] end
            end
        end
    end
    return nil
end
M.loop_name = loop_name

-- ---------------------------------------------------------------------------
-- Analyse a set of (non-drum) notes.
--   opts.key = user's key setting {tonic, minor} or nil
function M.analyze(notes, opts)
    opts = opts or {}
    local pitched, weights, by_measure, measures = {}, {}, {}, {}
    for i = 1, 12 do weights[i] = 0 end
    for _, note in ipairs(notes) do
        if note.channel ~= 9 then
            pitched[#pitched + 1] = note
            local pc = note.pitch % 12
            local dur = note.dur or 1
            weights[pc + 1] = weights[pc + 1] + dur
            local m = note.measure or 1
            if not by_measure[m] then by_measure[m] = {}; measures[#measures + 1] = m end
            by_measure[m][pc + 1] = (by_measure[m][pc + 1] or 0) + dur
        end
    end
    table.sort(measures)
    local result = {note_count = #pitched, measures = measures, chords = {}, out_of_key = {}}
    if #pitched == 0 then return result end

    result.estimated_key = M.estimate_key(weights)
    result.key = opts.key or result.estimated_key
    result.key_source = opts.key and "your Key setting" or "guessed from your notes"

    local romans = {}
    for _, m in ipairs(measures) do
        local distinct = 0
        for pc = 1, 12 do if (by_measure[m][pc] or 0) > 0 then distinct = distinct + 1 end end
        local chord = distinct >= 3 and M.detect_chord(by_measure[m]) or nil   -- two notes are not enough to call a chord
        if chord then
            chord.roman = M.roman(chord.root, chord.quality, result.key)
            result.chords[m] = chord
            romans[#romans + 1] = chord.roman or chord.name
        end
    end
    result.romans = romans
    result.loop, result.loop_description = loop_name(romans)

    if result.key then
        local seen = {}
        for _, note in ipairs(pitched) do
            if not in_scale(note.pitch % 12, result.key) then
                local tag = (note.measure or 1) .. ":" .. (note.pitch % 12)
                if not seen[tag] then
                    seen[tag] = true
                    result.out_of_key[#result.out_of_key + 1] = {measure = note.measure or 1, pc = note.pitch % 12}
                end
            end
        end
        table.sort(result.out_of_key, function(a, b)
            if a.measure ~= b.measure then return a.measure < b.measure end
            return a.pc < b.pc
        end)
    end
    return result
end

function M.format_analysis(result)
    if not result or result.note_count == 0 then
        return "There are no notes on that track yet, so there's nothing to analyse. Add a chord or hum a melody first."
    end
    local lines = {}
    lines[#lines + 1] = string.format("Key: %s (%s)", M.key_label(result.key), result.key_source)
    if result.estimated_key and result.key_source == "your Key setting" and
       (result.estimated_key.tonic ~= result.key.tonic or result.estimated_key.minor ~= result.key.minor) and
       result.estimated_key.margin > 0.05 then
        lines[#lines + 1] = string.format("Your notes lean toward %s, which differs from your Key setting.",
            M.key_label(result.estimated_key))
    end
    local parts = {}
    for _, m in ipairs(result.measures) do
        local chord = result.chords[m]
        if chord then
            parts[#parts + 1] = string.format("bar %d: %s%s", m, chord.name, chord.roman and (" (" .. chord.roman .. ")") or "")
        end
    end
    if #parts > 0 then lines[#lines + 1] = "Chords: " .. table.concat(parts, "  |  ") end
    if result.loop then
        lines[#lines + 1] = string.format("Pattern: %s is %s.", result.loop, result.loop_description)
    end
    if #result.out_of_key > 0 then
        local shown = {}
        for index, item in ipairs(result.out_of_key) do
            if index > 6 then shown[#shown + 1] = "…"; break end
            shown[#shown + 1] = string.format("%s in bar %d", M.note_name(item.pc), item.measure)
        end
        lines[#lines + 1] = "Outside the key: " .. table.concat(shown, ", ") ..
            ". That can sound tense. It's fine if you want that colour; otherwise nudge those notes into the key."
    else
        lines[#lines + 1] = "Every note fits the key, so nothing should sound clashing."
    end
    return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- Chord suggestions for a melody. The user chooses; nothing is written here.
local LOOPS = {
    major = {{"I", "V", "vi", "IV"}, {"vi", "IV", "I", "V"}, {"I", "vi", "IV", "V"}, {"I", "IV", "V", "IV"}},
    minor = {{"i", "VI", "III", "VII"}, {"i", "VII", "VI", "VII"}, {"i", "iv", "V", "i"}, {"i", "iv", "VII", "III"}},
}

local function fit_of(chord, bucket, total)
    if not bucket or total <= 0 then return 0.5 end   -- empty bar: any chord is fine
    local tones = {}
    for _, tone in ipairs(QUALITY_TONES[chord.quality]) do tones[(chord.root + tone) % 12] = true end
    local covered = 0
    for pc = 0, 11 do if tones[pc] then covered = covered + (bucket[pc + 1] or 0) end end
    return covered / total
end

local function option_summary(chords_by_bar, bars, melody_buckets, totals)
    local fit_sum, count = 0, 0
    local romans = {}
    for _, m in ipairs(bars) do
        fit_sum = fit_sum + fit_of(chords_by_bar[m], melody_buckets[m], totals[m] or 0)
        count = count + 1
        romans[#romans + 1] = chords_by_bar[m].roman
    end
    return count > 0 and fit_sum / count or 0, romans
end

function M.suggest_chords(melody, key)
    if not key then return nil, "Set a key first (the Key button), or analyse the track so I can guess one." end
    local buckets, totals, bars = {}, {}, {}
    local lowest, highest
    for _, note in ipairs(melody) do
        if note.channel ~= 9 then
            local m = note.measure or 1
            if not buckets[m] then buckets[m] = {}; totals[m] = 0 end
            local dur = note.dur or 1
            buckets[m][note.pitch % 12 + 1] = (buckets[m][note.pitch % 12 + 1] or 0) + dur
            totals[m] = totals[m] + dur
            lowest = math.min(lowest or m, m)
            highest = math.max(highest or m, m)
        end
    end
    if not lowest then return nil, "I don't see any melody notes on that track." end
    for m = lowest, highest do bars[#bars + 1] = m end

    local diatonic = M.diatonic_chords(key)
    local priority = {1, 5, 4, 6, 2, 3, 7}   -- tonic and its closest friends win ties
    local function degree_rank(chord)
        for rank, degree in ipairs(priority) do if chord.degree == degree then return rank end end
        return 8
    end

    local options = {}

    -- Option 1: best chord bar by bar, with a small bonus for starting/ending on the tonic.
    local closest = {}
    for index, m in ipairs(bars) do
        local best, best_score
        for _, chord in ipairs(diatonic) do
            local score = fit_of(chord, buckets[m], totals[m] or 0) - 0.001 * degree_rank(chord)
            if index == 1 and chord.degree == 1 then score = score + 0.08 end
            if index == #bars and chord.degree == 1 then score = score + 0.05 end
            if closest[index - 1] and closest[index - 1].root == chord.root and
               closest[index - 1].quality == chord.quality then score = score - 0.03 end  -- avoid a static sound
            if not best or score > best_score then best, best_score = chord, score end
        end
        closest[index] = best
    end
    local by_bar = {}
    for index, m in ipairs(bars) do by_bar[m] = closest[index] end
    local fit, romans = option_summary(by_bar, bars, buckets, totals)
    options[#options + 1] = {
        title = "Closest to your melody", chords = by_bar, bars = bars, fit = fit, romans = romans,
        why = string.format("In each bar, this picks the chord that shares the most notes with your melody (about %d%% of your melody time sits inside the chords).", math.floor(fit * 100 + 0.5)),
    }

    -- Options 2 and 3: familiar loops, ranked by how well they fit this melody.
    local lookup = {}
    for _, chord in ipairs(diatonic) do lookup[chord.roman] = chord end
    local scored = {}
    for _, loop in ipairs(LOOPS[key.minor and "minor" or "major"]) do
        local ok = true
        for _, roman in ipairs(loop) do if not lookup[roman] then ok = false end end
        if ok then
            local chords = {}
            for index, m in ipairs(bars) do chords[m] = lookup[loop[((index - 1) % #loop) + 1]] end
            local loop_fit, loop_romans = option_summary(chords, bars, buckets, totals)
            scored[#scored + 1] = {loop = loop, chords = chords, fit = loop_fit, romans = loop_romans}
        end
    end
    table.sort(scored, function(a, b) return a.fit > b.fit end)
    local first_signature = table.concat(options[1].romans, " ")
    for _, item in ipairs(scored) do
        if #options >= 3 then break end
        local signature = table.concat(item.romans, " ")
        if signature ~= first_signature then
            local _, description = loop_name(item.loop)
            options[#options + 1] = {
                title = "Familiar loop: " .. table.concat(item.loop, "–"),
                chords = item.chords, bars = bars, fit = item.fit, romans = item.romans,
                why = string.format("%s, repeated across your bars. About %d%% of your melody fits it.",
                    description and (description:gsub("^%l", string.upper)) or "A common progression",
                    math.floor(item.fit * 100 + 0.5)),
            }
        end
    end
    return options
end

function M.format_options(options)
    local lines = {}
    for index, option in ipairs(options) do
        local parts = {}
        for _, m in ipairs(option.bars) do
            parts[#parts + 1] = option.chords[m].name
        end
        lines[#lines + 1] = string.format("Option %d: %s", index, option.title)
        lines[#lines + 1] = "  " .. table.concat(parts, " | ") .. "   (" .. table.concat(option.romans, " ") .. ")"
        lines[#lines + 1] = "  " .. option.why
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "You choose. Type ‘use option 2’ (add ‘on track 3’ to pick the track) to place those chords, or ignore them and write your own."
    return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- Song roadmap: where is the song, and what would be a good next step?
local STEPS = {
    {id = "beat",    label = "Beat",        hint = "start with the drums. Try ‘give me a trap beat for 4 bars on track 3’ or beatbox your own groove."},
    {id = "bass",    label = "Bass",        hint = "add a low line that follows the kick. Try the 808 button in Beatbox, or ‘make a C minor chord on track 2’ and keep just the low note."},
    {id = "chords",  label = "Chords",      hint = "add chords on a new track. Pick a key first, then try ‘make an A minor chord on track 4 for 4 beats’."},
    {id = "melody",  label = "Melody",      hint = "hum a melody with Hum Notes. Rounding to your key keeps it from sounding shaky."},
    {id = "arrange", label = "Arrangement", hint = "stretch it into a full song: copy your 4-bar idea out to 16+ bars and change something every 4 bars."},
}

function M.roadmap(notes)
    local drum_hits, low_notes, melody_notes = 0, 0, 0
    local has_chord = false
    local starts = {}
    local first_bar, last_bar
    for _, note in ipairs(notes) do
        local m = note.measure or 1
        first_bar = math.min(first_bar or m, m)
        last_bar = math.max(last_bar or m, m)
        if note.channel == 9 then
            drum_hits = drum_hits + 1
        else
            local key = tostring(note.track or 0) .. "@" .. string.format("%.2f", note.start_qn or 0)
            starts[key] = starts[key] or {}
            table.insert(starts[key], note)
            if note.pitch < 55 then low_notes = low_notes + 1 end
        end
    end
    for _, group in pairs(starts) do
        if #group >= 3 then
            local pcs, distinct = {}, 0
            for _, note in ipairs(group) do
                if not pcs[note.pitch % 12] then pcs[note.pitch % 12] = true; distinct = distinct + 1 end
            end
            if distinct >= 3 then has_chord = true end
        elseif #group == 1 and group[1].pitch >= 60 then
            melody_notes = melody_notes + 1
        end
    end
    local done = {
        beat = drum_hits >= 8,
        bass = low_notes >= 3,
        chords = has_chord,
        melody = melody_notes >= 6,
        arrange = first_bar ~= nil and (last_bar - first_bar + 1) >= 16,
    }
    local steps, next_step = {}, nil
    for _, step in ipairs(STEPS) do
        local entry = {id = step.id, label = step.label, done = done[step.id], hint = step.hint}
        steps[#steps + 1] = entry
        if not entry.done and not next_step then next_step = entry end
    end
    return {steps = steps, next = next_step}
end

function M.format_roadmap(road)
    local lines = {"Song roadmap (it ticks off automatically from what's in your project):"}
    for _, step in ipairs(road.steps) do
        lines[#lines + 1] = string.format("  [%s] %s", step.done and "x" or " ", step.label)
    end
    if road.next then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "Next: " .. road.next.label .. ", " .. road.next.hint
        lines[#lines + 1] = "The order is only a suggestion; use the ‘Next step’ button to ask the Coach what fits YOUR song."
    else
        lines[#lines + 1] = ""
        lines[#lines + 1] = "Every step is ticked. Now it's about taste: change one thing every 4 bars, or ask the Coach how to make a section feel bigger."
    end
    return table.concat(lines, "\n")
end

function M.roadmap_summary(road)
    local done, todo = {}, {}
    for _, step in ipairs(road.steps) do
        if step.done then done[#done + 1] = step.label else todo[#todo + 1] = step.label end
    end
    return string.format("done: %s; not yet: %s", #done > 0 and table.concat(done, ", ") or "nothing",
        #todo > 0 and table.concat(todo, ", ") or "nothing")
end

-- ---------------------------------------------------------------------------
-- Usage insights (opt-in, local file). Log lines: epoch,event,detail
function M.parse_log(text)
    local events = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
        local t, event, detail = line:match("^(%d+),([%w_]+),?(.*)$")
        if t then events[#events + 1] = {t = tonumber(t), event = event, detail = detail or ""} end
    end
    return events
end

local FEATURE_EVENTS = {
    draw_chord = true, draw_drums = true, add_midi = true, edit_note = true, set_key = true,
    hum_ok = true, beatbox_ok = true, analyze = true, chords = true, roadmap = true, coach = true,
}

function M.learner_level(events)
    local kinds, total = {}, 0
    local count = 0
    for _, e in ipairs(events) do
        if FEATURE_EVENTS[e.event] then
            total = total + 1
            if not kinds[e.event] then kinds[e.event] = true; count = count + 1 end
        end
    end
    if count >= 8 and total >= 60 then return "comfortable" end
    if count >= 5 or total >= 20 then return "growing" end
    return "beginner"
end

function M.summarize_log(events)
    if #events == 0 then
        return "No usage data yet. Turn Insights on and use the panel for a while; everything stays in a file on your computer."
    end
    local counts, sessions, commands, failures = {}, 0, 0, 0
    local first_open, first_beat
    local fail_reasons = {}
    for _, e in ipairs(events) do
        counts[e.event] = (counts[e.event] or 0) + 1
        if e.event == "session_start" then
            sessions = sessions + 1
            first_open = first_open or e.t
        end
        if (e.event == "draw_drums" or e.event == "beatbox_ok") and first_open and not first_beat then first_beat = e.t end
        if e.event == "command_fail" then
            failures = failures + 1
            local reason = e.detail:match("^[^:]*") or "unknown"
            fail_reasons[reason] = (fail_reasons[reason] or 0) + 1
        end
        if e.event == "command_ok" then commands = commands + 1 end
    end
    local lines = {}
    lines[#lines + 1] = string.format("You've opened the panel %d time%s and used %d feature actions.", sessions,
        sessions == 1 and "" or "s", (function() local n = 0 for _, e in ipairs(events) do if FEATURE_EVENTS[e.event] then n = n + 1 end end return n end)())
    local attempts = commands + failures
    if attempts > 0 then
        lines[#lines + 1] = string.format("Typed/spoken commands that worked: %d of %d (%d%%).", commands, attempts,
            math.floor(100 * commands / attempts + 0.5))
    end
    local order = {"draw_chord", "draw_drums", "edit_note", "hum_ok", "beatbox_ok", "analyze", "chords", "roadmap", "coach"}
    local used = {}
    for _, name in ipairs(order) do if counts[name] then used[#used + 1] = name .. " x" .. counts[name] end end
    if #used > 0 then lines[#lines + 1] = "Most used: " .. table.concat(used, ", ") .. "." end
    local never = {}
    for _, name in ipairs({"hum_ok", "beatbox_ok", "analyze", "chords", "roadmap", "coach"}) do
        if not counts[name] then never[#never + 1] = name end
    end
    if #never > 0 then lines[#lines + 1] = "Not tried yet: " .. table.concat(never, ", ") .. "." end
    if first_open and first_beat then
        lines[#lines + 1] = string.format("Time from first opening the panel to your first beat: %.1f minutes.", (first_beat - first_open) / 60)
    end
    if failures > 0 then
        local worst, worst_count
        for reason, n in pairs(fail_reasons) do
            if not worst_count or n > worst_count then worst, worst_count = reason, n end
        end
        lines[#lines + 1] = string.format("Most common trouble: ‘%s’ (%d time%s).", worst, worst_count, worst_count == 1 and "" or "s")
    end
    lines[#lines + 1] = "Learning level: " .. M.learner_level(events) .. "."
    return table.concat(lines, "\n")
end

-- Keep log details to one safe line: no commas, newlines or long text.
function M.clean_detail(text)
    text = tostring(text or ""):gsub("[\r\n,]", " ")
    return text:sub(1, 80)
end

return M
