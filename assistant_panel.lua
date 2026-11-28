-- Dockable REAPER AI panel. Load from Actions > ReaScript: Load.

local source = debug.getinfo(1, "S").source
local script_path = source:sub(1, 1) == "@" and source:sub(2) or source
local script_dir = script_path:match("^(.*)[/\\]") or "."
local assistant_path = script_dir .. "/assistant.py"

local resource_path = reaper.GetResourcePath()
local command_file = resource_path .. "/ai_command.json"
local request_file = resource_path .. "/ai_request.txt"
local status_file = resource_path .. "/ai_status.txt"
local response_file = resource_path .. "/ai_last_response.json"
local voice_app = script_dir .. "/VoiceCapture.app"
local voice_transcript_file = resource_path .. "/ai_voice_transcript.txt"
local voice_status_file = resource_path .. "/ai_voice_status.txt"
local voice_stop_file = resource_path .. "/ai_voice_stop"
local humming_app = script_dir .. "/HummingCapture.app"
local humming_result_file = resource_path .. "/ai_humming_notes.json"
local humming_status_file = resource_path .. "/ai_humming_status.txt"
local humming_stop_file = resource_path .. "/ai_humming_stop"

local function read_file(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local value = file:read("*a")
    file:close()
    return value
end

local function write_file(path, value)
    local file, err = io.open(path, "w")
    if not file then return false, err end
    file:write(value)
    file:close()
    return true
end

local function trim(value)
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Music-analysis helpers live in analysis.lua beside this script (pure Lua, unit tested).
local analysis_loaded, analysis = pcall(dofile, script_dir .. "/analysis.lua")
if not analysis_loaded or type(analysis) ~= "table" then analysis = nil end

-- Opt-in usage insights. Off by default. When on, one line per feature use goes into a
-- local file (time, feature name, short detail). Never audio, never what you typed.
local usage_log_file = resource_path .. "/ai_usage_log.csv"
local insights_on = reaper.GetExtState("REAPER AI Assistant", "insights") == "1"
local function log_event(event, detail)
    if not insights_on or not analysis then return end
    local file = io.open(usage_log_file, "a")
    if not file then return end
    file:write(string.format("%d,%s,%s\n", os.time(), event, analysis.clean_detail(detail or "")))
    file:close()
end
log_event("session_start")

local function split_status(value)
    if not value then return nil, nil, nil end
    return value:match("^([^\r\n]*)[\r\n]+([^\r\n]*)[\r\n]*(.*)$")
end

local function wrap_text(text, max_width)
    local lines = {}
    for paragraph in (text .. "\n"):gmatch("(.-)\n") do
        local line = ""
        for word in paragraph:gmatch("%S+") do
            local candidate = line == "" and word or (line .. " " .. word)
            if gfx.measurestr(candidate) <= max_width then
                line = candidate
            else
                if line ~= "" then lines[#lines + 1] = line end
                line = word
                while gfx.measurestr(line) > max_width and #line > 1 do
                    local cut = #line
                    while cut > 1 and gfx.measurestr(line:sub(1, cut)) > max_width do cut = cut - 1 end
                    lines[#lines + 1] = line:sub(1, cut)
                    line = line:sub(cut + 1)
                end
            end
        end
        if line ~= "" or paragraph == "" then lines[#lines + 1] = line end
    end
    return lines
end

local function prompt_lines(text, max_width)
    local result, search_from = {}, 1
    for _, line in ipairs(wrap_text(text, max_width)) do
        local first = text:find(line, search_from, true)
        if first then
            result[#result + 1] = {text = line, first = first - 1, last = first - 1 + #line}
            search_from = first + #line
        else
            result[#result + 1] = {text = line, first = #text, last = #text}
        end
    end
    return result
end

local function utf8_boundaries(text)
    local boundaries, index = {0}, 1
    while index <= #text do
        local byte = text:byte(index)
        local size = byte < 0x80 and 1 or (byte < 0xE0 and 2 or (byte < 0xF0 and 3 or 4))
        index = math.min(#text + 1, index + size)
        boundaries[#boundaries + 1] = index - 1
    end
    return boundaries
end

-- Returns the number of wrapped lines and how many fit, so callers can scroll.
-- scroll (only with from_top) skips that many lines from the top.
local function draw_wrapped(text, x, y, width, max_height, color, font_size, from_top, scroll)
    gfx.setfont(1, "Helvetica Neue", font_size or 14)
    gfx.set(color[1], color[2], color[3], color[4] or 1)
    local lines = wrap_text(text, width)
    local line_height = gfx.texth + 3
    local max_lines = math.max(1, math.floor(max_height / line_height))
    local first_line = from_top and 1 + (scroll or 0) or math.max(1, #lines - max_lines + 1)
    for index = first_line, math.min(#lines, first_line + max_lines - 1) do
        gfx.x, gfx.y = x, y
        gfx.drawstr(lines[index])
        y = y + line_height
    end
    return #lines, max_lines
end

local function draw_selected_wrapped(text, x, y, width, max_height)
    gfx.setfont(1, "Helvetica Neue", 14)
    local lines = wrap_text(text, width)
    local line_height = gfx.texth + 3
    local max_lines = math.max(1, math.floor(max_height / line_height))
    local first_line = math.max(1, #lines - max_lines + 1)
    for index = first_line, #lines do
        local line = lines[index]
        local line_width = gfx.measurestr(line)
        if line_width > 0 then
            gfx.set(0.11, 0.45, 0.24, 1)
            gfx.rect(x - 3, y - 1, line_width + 6, gfx.texth + 2, 1)
        end
        gfx.set(0.98, 0.99, 1, 1)
        gfx.x, gfx.y = x, y
        gfx.drawstr(line)
        y = y + line_height
    end
end

local prompt_focused
local select_all_chord_was_down = false
local last_command_or_control_time = -1
local prompt_caret_byte = 0
local function draw_prompt_caret(text, x, y, width, height)
    if not prompt_focused or math.floor(reaper.time_precise() * 2) % 2 == 1 then return end
    gfx.setfont(1, "Helvetica Neue", 14)
    local lines = prompt_lines(text, width)
    local line_height = gfx.texth + 3
    local max_lines = math.max(1, math.floor(height / line_height))
    local first_line = math.max(1, #lines - max_lines + 1)
    local caret_line, caret_prefix
    for index = first_line, #lines do
        local line = lines[index]
        if prompt_caret_byte >= line.first and prompt_caret_byte <= line.last then
            caret_line = index
            caret_prefix = text:sub(line.first + 1, prompt_caret_byte)
            break
        end
    end
    if not caret_line then
        caret_line = #lines
        local line = lines[caret_line]
        caret_prefix = line and line.text or ""
    end
    local caret_x = x + gfx.measurestr(caret_prefix or "")
    local caret_y = y + (caret_line - first_line) * line_height
    gfx.set(0.118, 0.843, 0.376, 1)
    gfx.rect(caret_x, caret_y + 1, 2, gfx.texth, 1)
end

-- Sharp text on Retina screens. With gfx.ext_retina set before gfx.init, REAPER
-- draws at the screen's real pixel density and reports sizes in real pixels.
-- The layout below is written in points, so these wrappers multiply positions
-- and sizes by the scale on the way in and divide measurements on the way out.
local function ui_scale() return math.max(1, gfx.ext_retina or 1) end
local function ui_mouse_x() return gfx.mouse_x / ui_scale() end
local function ui_mouse_y() return gfx.mouse_y / ui_scale() end
local function ui_size() local s = ui_scale(); return gfx.w / s, gfx.h / s end
do
    local raw = {rect = gfx.rect, circle = gfx.circle, line = gfx.line, roundrect = gfx.roundrect,
        drawstr = gfx.drawstr, measurestr = gfx.measurestr, setfont = gfx.setfont}
    gfx.rect = function(x, y, w, h, filled)
        local s = ui_scale(); return raw.rect(x * s, y * s, w * s, h * s, filled)
    end
    gfx.circle = function(x, y, r, filled, aa)
        local s = ui_scale(); return raw.circle(x * s, y * s, r * s, filled, aa)
    end
    gfx.line = function(x1, y1, x2, y2, aa)
        local s = ui_scale(); return raw.line(x1 * s, y1 * s, x2 * s, y2 * s, aa)
    end
    gfx.roundrect = function(x, y, w, h, r, aa)
        local s = ui_scale(); return raw.roundrect(x * s, y * s, w * s, h * s, r * s, aa)
    end
    gfx.setfont = function(index, face, size, flags)
        local result = raw.setfont(index, face, size and size * ui_scale() or size, flags)
        gfx.texth = gfx.texth / ui_scale()
        return result
    end
    gfx.measurestr = function(text)
        local w, h = raw.measurestr(text)
        local s = ui_scale()
        return w / s, h / s
    end
    gfx.drawstr = function(text, flags, right, bottom)
        local s = ui_scale()
        gfx.x, gfx.y = gfx.x * s, gfx.y * s
        -- Pass only the arguments the caller gave: an explicit nil clip bound
        -- is read as 0 and clips the text away.
        local result
        if right then
            result = raw.drawstr(text, flags or 0, right * s, (bottom or (gfx.y / s + 1000)) * s)
        elseif flags then
            result = raw.drawstr(text, flags)
        else
            result = raw.drawstr(text)
        end
        gfx.x, gfx.y = gfx.x / s, gfx.y / s
        return result
    end
end

-- Minimal black-and-green theme. Every colour the panel uses lives here.
local UI = {
    bg        = {0.071, 0.071, 0.071},  -- window background
    surface   = {0.157, 0.157, 0.157},  -- buttons, input box
    hover     = {0.200, 0.200, 0.200},
    field     = {0.118, 0.118, 0.118},  -- inside of the input box
    divider   = {0.157, 0.157, 0.157},
    text      = {1.000, 1.000, 1.000},
    subtext   = {0.702, 0.702, 0.702},
    muted     = {0.450, 0.450, 0.450},
    green     = {0.114, 0.725, 0.329},
    green_hi  = {0.118, 0.843, 0.376},
    green_dim = {0.075, 0.200, 0.118},  -- fill behind a toggle that is on
    red       = {0.945, 0.369, 0.369},
}
local function set_color(c, alpha) gfx.set(c[1], c[2], c[3], alpha or 1) end

-- Filled rounded rectangle (gfx.roundrect only draws an outline).
local function fill_round(x, y, w, h, r)
    r = math.max(0, math.min(r, h / 2, w / 2))
    if r >= h / 2 - 0.5 then
        -- Pill: one circle at each end, centred vertically, joined by a rectangle.
        local rad = (h - 1) / 2
        gfx.circle(x + rad, y + rad, rad, 1, 1)
        gfx.circle(x + w - 1 - rad, y + rad, rad, 1, 1)
        gfx.rect(x + rad, y, w - 2 * rad, h, 1)
        return
    end
    gfx.rect(x + r, y, w - 2 * r, h, 1)
    gfx.rect(x, y + r, r, h - 2 * r, 1)
    gfx.rect(x + w - r, y + r, r, h - 2 * r, 1)
    gfx.circle(x + r, y + r, r, 1, 1)
    gfx.circle(x + w - r - 1, y + r, r, 1, 1)
    gfx.circle(x + r, y + h - r - 1, r, 1, 1)
    gfx.circle(x + w - r - 1, y + h - r - 1, r, 1, 1)
end

-- style: nil (plain), "primary" (solid green), "on" (toggle that is on),
-- "accent" (plain with green text), "danger" (plain with red text), "ghost" (text only).
local function draw_button(x, y, width, height, label, enabled, style)
    local mx, my = ui_mouse_x(), ui_mouse_y()
    local hover = enabled and mx >= x and mx <= x + width and my >= y and my <= y + height
    local fill, text = hover and UI.hover or UI.surface, UI.text
    if not enabled then
        fill, text = UI.field, UI.muted
    elseif style == "primary" then
        fill, text = hover and UI.green_hi or UI.green, {0, 0, 0}
    elseif style == "on" then
        fill, text = UI.green_dim, UI.green_hi
    elseif style == "accent" then
        text = UI.green_hi
    elseif style == "danger" then
        text = UI.red
    end
    if style ~= "ghost" then
        set_color(fill)
        fill_round(x, y, width, height, height / 2)
    end
    gfx.setfont(2, "Helvetica Neue", 13, "b")
    set_color(text)
    gfx.x, gfx.y = x, y + (height - gfx.texth) / 2
    gfx.drawstr(label, 1, x + width, y + height)
    return x, y, x + width, y + height
end

local function shift_notes(track, semitones)
    for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
        local item = reaper.GetTrackMediaItem(track, item_index)
        local take = item and reaper.GetActiveTake(item)
        if take and reaper.TakeIsMIDI(take) then
            local _, note_count = reaper.MIDI_CountEvts(take)
            for note_index = 0, note_count - 1 do
                local _, selected, muted, start_pos, end_pos, channel, pitch, velocity = reaper.MIDI_GetNote(take, note_index)
                local new_pitch = math.max(0, math.min(127, pitch + semitones))
                reaper.MIDI_SetNote(take, note_index, selected, muted, start_pos, end_pos, channel, new_pitch, velocity, false)
            end
            reaper.MIDI_Sort(take)
            reaper.UpdateItemInProject(item)
        end
    end
    reaper.UpdateArrange()
end

-- Speech recognition mishears music words ("cord"/"quote" for chord, "sea" for
-- the note C). Fix the common ones before the text is shown or sent.
local NOTE_QUALIFIERS = {
    major = true, minor = true, sharp = true, flat = true, chord = true, chords = true,
    note = true, notes = true, seventh = true, ["7"] = true, ["7th"] = true, maj = true,
    min = true, dim = true, diminished = true, aug = true, augmented = true, sus = true,
    sus2 = true, sus4 = true, scale = true, key = true, triad = true, power = true, bass = true,
}
local SOUNDS_LIKE_NOTE = {
    sea = "C", see = "C", si = "C", c = "C",
    dee = "D", d = "D",
    e = "E",
    eff = "F", f = "F",
    gee = "G", jee = "G", g = "G",
    eh = "A", ay = "A",
    bee = "B", be = "B", b = "B",
}
local WORD_FIXES = {
    cord = "chord", cords = "chords", chorde = "chord", court = "chord", courts = "chords",
    quote = "chord", quotes = "chords", core = "chord", chore = "chord",
    miner = "minor", mayor = "major", mager = "major",
    sharpe = "sharp", octet = "octave", rever = "reverb",
    temple = "tempo", tempe = "tempo",
    bt = "beat", beets = "beats", beet = "beat",
    midi = "MIDI", bpm = "BPM", symbol = "cymbal", symbols = "cymbals",
}
local NUMBER_WORDS = {
    one = "1", won = "1", two = "2", to = "2", too = "2", three = "3", tree = "3",
    four = "4", ["for"] = "4", fore = "4", five = "5", six = "6", seven = "7",
    eight = "8", ate = "8", nine = "9", ten = "10",
}
local NUMBER_CONTEXT_BEFORE = { track = true, bar = true, measure = true }
local NUMBER_CONTEXT_AFTER = { beat = true, beats = true, bar = true, bars = true, octave = true, octaves = true }

local function normalize_music_text(text)
    local words = {}
    for word in text:gmatch("%S+") do words[#words + 1] = word end
    local function bare(word) return ((word or ""):lower():gsub("[%p]", "")) end
    for i, word in ipairs(words) do
        local lower = bare(word)
        local trailing = word:match("[%.,!%?;:]+$") or ""
        local fixed = WORD_FIXES[lower]
        if fixed then words[i] = fixed .. trailing; lower = bare(fixed) end
        local next_word = bare(words[i + 1])
        next_word = WORD_FIXES[next_word] and bare(WORD_FIXES[next_word]) or next_word
        local previous = bare(words[i - 1])
        local note = SOUNDS_LIKE_NOTE[lower]
        local after_to = previous == "to" or previous == "a" or previous == "an"
        if note and (lower == "sea" or NOTE_QUALIFIERS[next_word] or
            (after_to and (lower == "bee" or lower == "dee" or lower == "gee" or lower == "jee" or lower == "eff")) or
            (previous == "of" and bare(words[i - 2]) == "key")) then
            words[i] = note .. trailing
        elseif NUMBER_WORDS[lower] and (NUMBER_CONTEXT_BEFORE[previous] or NUMBER_CONTEXT_AFTER[next_word]) then
            words[i] = NUMBER_WORDS[lower] .. trailing
        end
    end
    local result = table.concat(words, " ")
    result = result:gsub("[Hh]igh[ %-]?[Hh]at", "hi-hat"):gsub("[Bb]eats per minute", "BPM")
    return result
end

-- Hummed notes are snapped to this grid (in beats). 0.25 = sixteenth notes.
-- Set to nil to keep the exact timing you hummed.
local HUM_QUANTIZE_BEATS = 0.25

local function import_hummed_notes(track_number, cursor_position, json_text)
    local duration = tonumber((json_text or ""):match('"duration"%s*:%s*([%d%.]+)')) or 0
    local notes = {}
    for confidence_text, end_text, pitch_text, start_text in (json_text or ""):gmatch(
        '{%s*"confidence"%s*:%s*([%d%.]+)%s*,%s*"end"%s*:%s*([%d%.]+)%s*,%s*"pitch"%s*:%s*(%d+)%s*,%s*"start"%s*:%s*([%d%.]+)%s*}'
    ) do
        notes[#notes + 1] = {
            start_time = tonumber(start_text),
            end_time = tonumber(end_text),
            pitch = tonumber(pitch_text),
            confidence = tonumber(confidence_text),
        }
    end
    if #notes == 0 then return false, "No clear notes were detected. Try humming one melody with less background noise." end

    local track = reaper.GetTrack(0, track_number - 1)
    if not track then return false, "Track " .. track_number .. " does not exist." end

    local item_length = math.max(duration, 0.1)
    for _, note in ipairs(notes) do item_length = math.max(item_length, note.end_time + 0.03) end
    if HUM_QUANTIZE_BEATS then
        local _, _, bpm = reaper.TimeMap_GetTimeSigAtTime(0, cursor_position)
        item_length = item_length + 60 / math.max(1, bpm or 120) * HUM_QUANTIZE_BEATS
    end

    reaper.Undo_BeginBlock()
    local item = reaper.CreateNewMIDIItemInProj(track, cursor_position, cursor_position + item_length, false)
    local take = item and reaper.GetActiveTake(item)
    if not take then
        reaper.Undo_EndBlock("AI: add hummed MIDI", -1)
        return false, "REAPER could not create a MIDI item for the humming." 
    end
    local cursor_qn = reaper.TimeMap2_timeToQN(0, cursor_position)
    local function snap(seconds)
        if not HUM_QUANTIZE_BEATS then return cursor_position + seconds end
        local qn = reaper.TimeMap2_timeToQN(0, cursor_position + seconds) - cursor_qn
        qn = math.floor(qn / HUM_QUANTIZE_BEATS + 0.5) * HUM_QUANTIZE_BEATS
        return reaper.TimeMap2_QNToTime(0, cursor_qn + qn)
    end
    for _, note in ipairs(notes) do
        local start_time = snap(note.start_time)
        local end_time = snap(math.max(note.end_time, note.start_time + 0.04))
        if HUM_QUANTIZE_BEATS and end_time <= start_time then
            end_time = reaper.TimeMap2_QNToTime(0, reaper.TimeMap2_timeToQN(0, start_time) + HUM_QUANTIZE_BEATS)
        end
        local note_start = reaper.MIDI_GetPPQPosFromProjTime(take, start_time)
        local note_end = reaper.MIDI_GetPPQPosFromProjTime(take, end_time)
        local velocity = math.max(50, math.min(112, math.floor(70 + (note.confidence or 0.5) * 40)))
        reaper.MIDI_InsertNote(take, false, false, note_start, note_end, 0, note.pitch, velocity, false)
    end
    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    reaper.UpdateArrange()
    reaper.Undo_EndBlock("AI: add hummed MIDI", -1)
    return true, "Added " .. #notes .. " hummed MIDI notes to Track " .. track_number .. "."
end

local function remove_space_effects(track)
    for fx_index = reaper.TrackFX_GetCount(track) - 1, 0, -1 do
        local _, fx_name = reaper.TrackFX_GetFXName(track, fx_index, "")
        if fx_name:find("ReaVerbate", 1, true) or fx_name:find("ReaDelay", 1, true) then
            reaper.TrackFX_Delete(track, fx_index)
        end
    end
end

local function clamp_bpm(bpm)
    return math.max(1, math.min(960, bpm))
end

local function format_bpm(bpm)
    return (string.format("%.2f", bpm):gsub("0+$", ""):gsub("%.$", ""))
end

local function change_project_tempo(target_bpm, delta)
    local project = 0
    local _, _, current_bpm = reaper.TimeMap_GetTimeSigAtTime(project, reaper.GetCursorPosition())
    if not current_bpm or current_bpm <= 0 then
        return false, "Could not read the current project tempo."
    end

    if delta then
        if delta == 0 or math.abs(delta) > 950 then
            return false, "Choose a tempo step between 1 and 950 BPM."
        end
        target_bpm = clamp_bpm(current_bpm + delta)
    elseif not target_bpm or target_bpm < 1 or target_bpm > 960 then
        return false, "Choose a tempo between 1 and 960 BPM."
    end

    local marker_count = reaper.CountTempoTimeSigMarkers(project)
    local zero_numerator, zero_denominator, tempo_at_zero = reaper.TimeMap_GetTimeSigAtTime(project, 0)
    local marker_at_or_before_zero = marker_count > 0 and reaper.FindTempoTimeSigMarker(project, 0) >= 0
    local updated = true

    reaper.Undo_BeginBlock()
    if marker_count == 0 then
        updated = reaper.SetTempoTimeSigMarker(project, -1, 0, -1, -1, target_bpm, 0, 0, false)
    else
        for marker_index = 0, marker_count - 1 do
            local exists, time_pos, _, _, marker_bpm, numerator, denominator, linear_tempo =
                reaper.GetTempoTimeSigMarker(project, marker_index)
            if exists then
                local next_bpm = delta and clamp_bpm(marker_bpm + delta) or target_bpm
                if not reaper.SetTempoTimeSigMarker(project, marker_index, time_pos, -1, -1,
                    next_bpm, numerator, denominator, linear_tempo) then
                    updated = false
                end
            end
        end

        if not marker_at_or_before_zero then
            local start_bpm = delta and clamp_bpm(tempo_at_zero + delta) or target_bpm
            if not reaper.SetTempoTimeSigMarker(project, -1, 0, -1, -1, start_bpm,
                zero_numerator, zero_denominator, false) then
                updated = false
            end
        end
    end
    reaper.UpdateTimeline()
    reaper.UpdateArrange()
    reaper.Undo_EndBlock("AI: change project tempo", -1)

    if not updated then return false, "REAPER could not update the project tempo map." end
    if delta then
        return true, string.format("Changed project tempo by %s BPM (%s → %s BPM).",
            format_bpm(target_bpm - current_bpm), format_bpm(current_bpm), format_bpm(target_bpm))
    end
    return true, "Set project tempo to " .. format_bpm(target_bpm) .. " BPM."
end

local function get_or_create_track(track_num)
    local count = reaper.CountTracks(0)
    if track_num > count then
        if track_num > 128 then return nil end
        for index = count, track_num - 1 do reaper.InsertTrackAtIndex(index, true) end
        reaper.TrackList_AdjustWindows(false)
    end
    return reaper.GetTrack(0, track_num - 1)
end

-- Give a MIDI track something to play with so beginners hear their notes.
local function ensure_instrument(track)
    if reaper.TrackFX_GetInstrument(track) < 0 then
        reaper.TrackFX_AddByName(track, "ReaSynth", false, -1)
    end
end

-- Length of one beat in quarter notes at a project time (1 in x/4, 0.5 in x/8).
local function beat_qn_at(position)
    local _, _, _, _, denominator = reaper.TimeMap2_timeToBeats(0, position)
    if not denominator or denominator <= 0 then denominator = 4 end
    return 4 / denominator
end

-- Start/end time for a span of beats, starting at a 1-based bar or the edit cursor.
local function beat_span(json_text)
    local beats = tonumber(json_text:match('"beats"%s*:%s*([%d%.]+)')) or 4
    local bar = tonumber(json_text:match('"bar"%s*:%s*(%d+)'))
    local start_time = bar and reaper.TimeMap2_beatsToTime(0, 0, bar - 1) or reaper.GetCursorPosition()
    local start_qn = reaper.TimeMap2_timeToQN(0, start_time)
    local end_time = reaper.TimeMap2_QNToTime(0, start_qn + beats * beat_qn_at(start_time))
    return start_time, end_time, beats, bar
end

-- Find a MIDI item on the track that fully covers [start_time, end_time], or make one.
local function midi_take_for_span(track, start_time, end_time)
    for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
        local item = reaper.GetTrackMediaItem(track, item_index)
        local take = item and reaper.GetActiveTake(item)
        if take and reaper.TakeIsMIDI(take) then
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            if pos <= start_time + 1e-9 and pos + len >= end_time - 1e-9 then return item, take end
        end
    end
    local item = reaper.CreateNewMIDIItemInProj(track, start_time, end_time, false)
    return item, item and reaper.GetActiveTake(item)
end

local NOTE_NAMES = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
local function note_name(pitch)
    return NOTE_NAMES[pitch % 12 + 1] .. (math.floor(pitch / 12) - 1)
end

local function format_number(value)
    return (string.format("%.2f", value):gsub("0+$", ""):gsub("%.$", ""))
end

-- All notes on a track in time order (lowest pitch first when they start together).
local function collect_notes(track)
    local notes = {}
    for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
        local item = reaper.GetTrackMediaItem(track, item_index)
        local take = item and reaper.GetActiveTake(item)
        if take and reaper.TakeIsMIDI(take) then
            local _, note_count = reaper.MIDI_CountEvts(take)
            for note_index = 0, note_count - 1 do
                local _, _, _, start_ppq, end_ppq, channel, pitch, velocity = reaper.MIDI_GetNote(take, note_index)
                if channel ~= 9 then -- channel 10 is drum hits; note edits and context skip them
                notes[#notes + 1] = {
                    item = item, take = take, index = note_index,
                    start_ppq = start_ppq, end_ppq = end_ppq, channel = channel,
                    pitch = pitch, velocity = velocity,
                    start_time = reaper.MIDI_GetProjTimeFromPPQPos(take, start_ppq),
                }
                end
            end
        end
    end
    table.sort(notes, function(a, b)
        if math.abs(a.start_time - b.start_time) > 1e-6 then return a.start_time < b.start_time end
        return a.pitch < b.pitch
    end)
    return notes
end

-- "Change the second note on measure 1 to a B", "move the third note a beat forward".
local function edit_one_note(track, track_num, json_text, action)
    local measure = tonumber(json_text:match('"measure"%s*:%s*(%d+)'))
    local wanted = tonumber(json_text:match('"note_index"%s*:%s*(-?%d+)'))
    if not wanted or wanted == 0 then return false, "Say which note to change (for example, the second note)." end

    local notes = collect_notes(track)
    if #notes == 0 then return false, "Track " .. track_num .. " has no notes yet." end
    local pool, where = notes, "on Track " .. track_num
    if measure then
        local measure_start = reaper.TimeMap2_beatsToTime(0, 0, measure - 1)
        local measure_end = reaper.TimeMap2_beatsToTime(0, 0, measure)
        pool = {}
        for _, note in ipairs(notes) do
            if note.start_time >= measure_start - 1e-4 and note.start_time < measure_end - 1e-4 then
                pool[#pool + 1] = note
            end
        end
        where = "in measure " .. measure
    end
    local position = wanted > 0 and wanted or (#pool + wanted + 1)
    local note = pool[position]
    if not note then
        return false, string.format("There %s only %d note%s %s.", #pool == 1 and "is" or "are", #pool,
            #pool == 1 and "" or "s", where)
    end
    local label = string.format("note %d (%s)", position, note_name(note.pitch))
    local take, item = note.take, note.item

    if action == "delete_note" then
        reaper.MIDI_DeleteNote(take, note.index)
        reaper.MIDI_Sort(take)
        reaper.UpdateItemInProject(item)
        reaper.UpdateArrange()
        return true, "Deleted " .. label .. " " .. where .. "."
    end

    local new_pitch = tonumber(json_text:match('"new_pitch"%s*:%s*(%d+)'))
    local pitch_class = tonumber(json_text:match('"pitch_class"%s*:%s*(%d+)'))
    local transpose = tonumber(json_text:match('"transpose"%s*:%s*(-?%d+)'))
    local beat_shift = tonumber(json_text:match('"beat_shift"%s*:%s*(-?[%d%.]+)'))
    local length_beats = tonumber(json_text:match('"length_beats"%s*:%s*([%d%.]+)'))

    local pitch = note.pitch
    if new_pitch then
        pitch = new_pitch
    elseif pitch_class then
        -- the note with that letter name that is closest to the old note
        pitch = note.pitch + ((pitch_class - note.pitch + 6) % 12) - 6
    end
    if transpose then pitch = pitch + transpose end
    pitch = math.max(0, math.min(127, pitch))

    local beat_qn = beat_qn_at(note.start_time)
    local start_qn = reaper.MIDI_GetProjQNFromPPQPos(take, note.start_ppq)
    local end_qn = reaper.MIDI_GetProjQNFromPPQPos(take, note.end_ppq)
    local new_start_qn, new_end_qn = start_qn, end_qn
    if beat_shift then
        new_start_qn = start_qn + beat_shift * beat_qn
        new_end_qn = end_qn + beat_shift * beat_qn
    end
    if length_beats then new_end_qn = new_start_qn + length_beats * beat_qn end

    local new_start_time = reaper.TimeMap2_QNToTime(0, new_start_qn)
    local new_end_time = reaper.TimeMap2_QNToTime(0, new_end_qn)
    local item_start = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_end = item_start + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    if new_start_time < item_start - 1e-6 then
        return false, "That would move " .. label .. " before the start of its MIDI clip."
    end
    if new_end_time > item_end + 1e-6 then   -- moved/stretched past the end: grow the clip
        reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
        reaper.SetMediaItemInfo_Value(item, "D_LENGTH", new_end_time - item_start)
    end

    local new_start_ppq = reaper.MIDI_GetPPQPosFromProjQN(take, new_start_qn)
    local new_end_ppq = reaper.MIDI_GetPPQPosFromProjQN(take, new_end_qn)
    reaper.MIDI_SetNote(take, note.index, nil, nil, new_start_ppq, new_end_ppq, nil, pitch, nil, false)
    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    reaper.UpdateArrange()

    local parts = {}
    if pitch ~= note.pitch then parts[#parts + 1] = "to " .. note_name(pitch) end
    if beat_shift then
        parts[#parts + 1] = string.format("%s beat%s %s", format_number(math.abs(beat_shift)),
            math.abs(beat_shift) == 1 and "" or "s", beat_shift > 0 and "later" or "earlier")
    end
    if length_beats then parts[#parts + 1] = "length " .. format_number(length_beats) .. " beats" end
    if #parts == 0 then return true, "Left " .. label .. " as it was." end
    return true, "Changed " .. label .. " " .. where .. ": " .. table.concat(parts, ", ") .. "."
end

-- ---------------------------------------------------------------------------
-- Project key (saved inside the REAPER project) -----------------------------
local KEY_SECTION = "REAPER AI Assistant"
local KEY_NAMES = {"C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"}
local LETTER_PITCH_CLASS = {c = 0, d = 2, e = 4, f = 5, g = 7, a = 9, b = 11}

local function get_key()
    local _, value = reaper.GetProjExtState(0, KEY_SECTION, "key")
    local tonic, mode = (value or ""):match("^(%d+)%s+(%a+)$")
    if tonic then return {tonic = tonumber(tonic), minor = mode == "minor"} end
    return nil
end

local function set_key(tonic, minor)
    local value = tonic and string.format("%d %s", tonic, minor and "minor" or "major") or ""
    reaper.SetProjExtState(0, KEY_SECTION, "key", value)
end

local function key_label(key)
    if not key then return "none" end
    return KEY_NAMES[key.tonic % 12 + 1] .. (key.minor and " minor" or " major")
end

-- "A minor", "f# major", "Bb", "c sharp minor", "none" -> key table / nil, cleared?
local function parse_key(text)
    local lowered = trim(text or ""):lower()
    if lowered == "" or lowered == "none" or lowered == "off" or lowered == "clear" or lowered == "no key" then
        return nil, true
    end
    local letter, accidental, rest = lowered:match("^([a-g])([#b]?)%s*(.*)$")
    if not letter then return nil, false end
    local tonic = LETTER_PITCH_CLASS[letter]
    if accidental == "#" then tonic = tonic + 1 elseif accidental == "b" then tonic = tonic - 1 end
    if rest:find("^sharp") then tonic = tonic + 1 elseif rest:find("^flat") then tonic = tonic - 1 end
    local minor = rest:find("min", 1, true) ~= nil or rest == "m" or rest:find("^m%s") ~= nil
    return {tonic = tonic % 12, minor = minor}, false
end

-- ---------------------------------------------------------------------------
-- Drum grooves (General MIDI drums, 16 steps per bar in 4/4) -----------------
local KICK, SNARE, CLAP, HAT, OPEN_HAT = 36, 38, 39, 42, 46
local EIGHTHS = {1, 3, 5, 7, 9, 11, 13, 15}
local SIXTEENTHS = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
local DRUM_PATTERNS = {
    rock = {
        {note = KICK, steps = {1, 9}}, {note = SNARE, steps = {5, 13}},
        {note = HAT, steps = EIGHTHS, hat = true},
    },
    house = {
        {note = KICK, steps = {1, 5, 9, 13}}, {note = CLAP, steps = {5, 13}},
        {note = OPEN_HAT, steps = {3, 7, 11, 15}, velocity = 90},
    },
    hiphop = {
        {note = KICK, steps = {1, 8, 11}}, {note = SNARE, steps = {5, 13}},
        {note = HAT, steps = EIGHTHS, hat = true},
    },
    trap = {
        {note = KICK, steps = {1, 4, 11}}, {note = SNARE, steps = {9}},
        {note = HAT, steps = SIXTEENTHS, hat = true},
    },
    reggaeton = {
        {note = KICK, steps = {1, 5, 9, 13}}, {note = SNARE, steps = {4, 7, 12, 15}},
        {note = HAT, steps = EIGHTHS, hat = true},
    },
}
local DRUM_CHANNEL = 9   -- MIDI channel 10 (0-based 9), where General MIDI drums live

local function draw_drums(track, track_num, json_text)
    local pattern_name = json_text:match('"pattern"%s*:%s*"(%a+)"')
    local pattern = pattern_name and DRUM_PATTERNS[pattern_name]
    if not pattern then return false, "I don't know that drum pattern yet." end
    local bars = tonumber(json_text:match('"bars"%s*:%s*(%d+)')) or 2
    local bar = tonumber(json_text:match('"bar"%s*:%s*(%d+)'))
    local start_time = bar and reaper.TimeMap2_beatsToTime(0, 0, bar - 1) or reaper.GetCursorPosition()
    local _, _, numerator, _, denominator = reaper.TimeMap2_timeToBeats(0, start_time)
    numerator, denominator = math.floor((numerator or 4) + 0.5), math.floor((denominator or 4) + 0.5)
    if numerator ~= 4 or denominator ~= 4 then
        return false, string.format("Drum patterns only work in 4/4 for now (this spot is %d/%d).", numerator, denominator)
    end

    local start_qn = reaper.TimeMap2_timeToQN(0, start_time)
    local end_time = reaper.TimeMap2_QNToTime(0, start_qn + bars * 4)

    -- reuse a clip that already starts here (growing it if needed) instead of stacking a new one
    local item, take
    for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
        local candidate = reaper.GetTrackMediaItem(track, item_index)
        local candidate_take = candidate and reaper.GetActiveTake(candidate)
        if candidate_take and reaper.TakeIsMIDI(candidate_take) and
           math.abs(reaper.GetMediaItemInfo_Value(candidate, "D_POSITION") - start_time) < 0.001 then
            item, take = candidate, candidate_take
            if reaper.GetMediaItemInfo_Value(candidate, "D_LENGTH") < end_time - start_time - 1e-6 then
                reaper.SetMediaItemInfo_Value(candidate, "B_LOOPSRC", 0)
                reaper.SetMediaItemInfo_Value(candidate, "D_LENGTH", end_time - start_time)
            end
            break
        end
    end
    if not take then item, take = midi_take_for_span(track, start_time, end_time) end
    if not take then return false, "REAPER could not create a MIDI clip on Track " .. track_num .. "." end

    -- asking again replaces the earlier drum hits (channel 10) in these bars
    local span_start = reaper.MIDI_GetPPQPosFromProjTime(take, start_time)
    local span_end = reaper.MIDI_GetPPQPosFromProjTime(take, end_time)
    local _, note_count = reaper.MIDI_CountEvts(take)
    for index = note_count - 1, 0, -1 do
        local _, _, _, note_start, _, channel = reaper.MIDI_GetNote(take, index)
        if channel == DRUM_CHANNEL and note_start >= span_start - 1 and note_start < span_end - 1 then
            reaper.MIDI_DeleteNote(take, index)
        end
    end

    local hits = 0
    for bar_offset = 0, bars - 1 do
        for _, lane in ipairs(pattern) do
            for _, step in ipairs(lane.steps) do
                local qn = start_qn + bar_offset * 4 + (step - 1) * 0.25
                local velocity = lane.velocity or 110
                if lane.hat then
                    velocity = (step - 1) % 4 == 0 and 105 or ((step - 1) % 2 == 0 and 85 or 65)
                end
                reaper.MIDI_InsertNote(take, false, false, reaper.MIDI_GetPPQPosFromProjQN(take, qn),
                    reaper.MIDI_GetPPQPosFromProjQN(take, qn + 0.2), DRUM_CHANNEL, lane.note, velocity, true)
                hits = hits + 1
            end
        end
    end
    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    reaper.UpdateArrange()

    local message = string.format("Wrote a %s groove: %d bar%s on Track %d%s.", pattern_name, bars,
        bars == 1 and "" or "s", track_num, bar and (" from bar " .. bar) or " at the edit cursor")
    if reaper.TrackFX_GetInstrument(track) < 0 then
        reaper.TrackFX_AddByName(track, "ReaSynth", false, -1)
        message = message .. " ReaSynth is a placeholder sound; load a drum kit for real drums."
    end
    return true, message
end

-- ---------------------------------------------------------------------------
-- Beatbox: hits found in your recording are placed as the drum you picked.
-- Each drum is a separate pass, so you can layer kick, then snare, then hats.
local BEAT_DRUMS = {
    {id = "kick",  label = "Kick",     note = 36, channel = 9, grid = 0.25,  name = "kick"},
    {id = "808",   label = "808",      note = 24, channel = 0, grid = 0.25,  name = "808 bass", sustain = true},
    {id = "snare", label = "Snare",    note = 38, channel = 9, grid = 0.25,  name = "snare"},
    {id = "clap",  label = "Clap",     note = 39, channel = 9, grid = 0.25,  name = "clap"},
    {id = "hat",   label = "Hi-hat",   note = 42, channel = 9, grid = 0.125, name = "hi-hat"},
    {id = "open",  label = "Open hat", note = 46, channel = 9, grid = 0.25,  name = "open hi-hat"},
}
local function beat_drum_by_id(id)
    for _, drum in ipairs(BEAT_DRUMS) do if drum.id == id then return drum end end
    return BEAT_DRUMS[1]
end

local function import_beatbox_hits(track_number, cursor_position, json_text, drum)
    local duration = tonumber((json_text or ""):match('"duration"%s*:%s*([%d%.]+)')) or 0
    local hits = {}
    for confidence_text, start_text in (json_text or ""):gmatch(
        '{%s*"confidence"%s*:%s*([%d%.]+)%s*,%s*"end"%s*:%s*[%d%.]+%s*,%s*"pitch"%s*:%s*%d+%s*,%s*"start"%s*:%s*([%d%.]+)%s*}'
    ) do
        hits[#hits + 1] = {time = tonumber(start_text), strength = tonumber(confidence_text) or 0.7}
    end
    if #hits == 0 then
        return false, "I didn't hear any " .. drum.name .. " hits. Try hitting each sound clearly and closer to the mic (headphones keep the metronome out of it)."
    end

    local track = reaper.GetTrack(0, track_number - 1)
    if not track then return false, "Track " .. track_number .. " does not exist." end

    local _, numerator = reaper.TimeMap_GetTimeSigAtTime(0, cursor_position)
    local start_qn = reaper.TimeMap2_timeToQN(0, cursor_position)
    local end_time = reaper.TimeMap2_QNToTime(0, start_qn + math.max(duration * 2, 1) + 1)
    local last_hit_time = 0
    for _, hit in ipairs(hits) do last_hit_time = math.max(last_hit_time, hit.time) end
    end_time = math.max(end_time, cursor_position + last_hit_time + 0.6)

    reaper.Undo_BeginBlock()
    -- reuse a clip that starts at the cursor (growing it) so layers share one clip
    local item, take
    for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
        local candidate = reaper.GetTrackMediaItem(track, item_index)
        local candidate_take = candidate and reaper.GetActiveTake(candidate)
        if candidate_take and reaper.TakeIsMIDI(candidate_take) and
           math.abs(reaper.GetMediaItemInfo_Value(candidate, "D_POSITION") - cursor_position) < 0.001 then
            item, take = candidate, candidate_take
            if reaper.GetMediaItemInfo_Value(candidate, "D_LENGTH") < end_time - cursor_position - 1e-6 then
                reaper.SetMediaItemInfo_Value(candidate, "B_LOOPSRC", 0)
                reaper.SetMediaItemInfo_Value(candidate, "D_LENGTH", end_time - cursor_position)
            end
            break
        end
    end
    if not take then item, take = midi_take_for_span(track, cursor_position, end_time) end
    if not take then
        reaper.Undo_EndBlock("AI: beatbox", -1)
        return false, "REAPER could not create a MIDI clip on Track " .. track_number .. "."
    end

    -- snap to the grid, one hit per slot
    local slots, order = {}, {}
    for _, hit in ipairs(hits) do
        local qn = reaper.TimeMap2_timeToQN(0, cursor_position + hit.time) - start_qn
        qn = math.max(0, math.floor(qn / drum.grid + 0.5) * drum.grid)
        local key = string.format("%.4f", qn)
        if not slots[key] then slots[key] = {qn = qn, strength = hit.strength}; order[#order + 1] = key
        else slots[key].strength = math.max(slots[key].strength, hit.strength) end
    end
    table.sort(order, function(a, b) return slots[a].qn < slots[b].qn end)

    -- recording this drum again replaces the earlier hits of the SAME drum in the span
    local span_end_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, end_time)
    local span_start_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, cursor_position)
    local _, note_count = reaper.MIDI_CountEvts(take)
    for index = note_count - 1, 0, -1 do
        local _, _, _, note_start, _, channel, pitch = reaper.MIDI_GetNote(take, index)
        if channel == drum.channel and pitch == drum.note and note_start >= span_start_ppq - 1 and note_start < span_end_ppq then
            reaper.MIDI_DeleteNote(take, index)
        end
    end

    for position, key in ipairs(order) do
        local slot = slots[key]
        local length_qn = 0.2
        if drum.sustain then
            local next_slot = slots[order[position + 1] or ""]
            length_qn = next_slot and math.max(0.1, next_slot.qn - slot.qn - 0.02) or 1
            length_qn = math.min(length_qn, 2)
        end
        local velocity = math.max(50, math.min(120, math.floor(55 + slot.strength * 65)))
        reaper.MIDI_InsertNote(take, false, false, reaper.MIDI_GetPPQPosFromProjQN(take, start_qn + slot.qn),
            reaper.MIDI_GetPPQPosFromProjQN(take, start_qn + slot.qn + length_qn), drum.channel, drum.note, velocity, true)
    end
    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    reaper.UpdateArrange()

    local message = string.format("Placed %d %s hit%s on Track %d.", #order, drum.name, #order == 1 and "" or "s", track_number)
    if drum.sustain then
        message = message .. " The 808 is a low C; use ‘change the 1st note to F’ to move it."
    elseif reaper.TrackFX_GetInstrument(track) < 0 then
        reaper.TrackFX_AddByName(track, "ReaSynth", false, -1)
        message = message .. " ReaSynth is a placeholder sound; load a drum kit for real drums."
    end
    -- One undo step covers the notes and the placeholder synth.
    reaper.Undo_EndBlock("AI: beatbox " .. drum.name, -1)
    return true, message
end

local function process_command(json_text)
    local action = json_text:match('"action"%s*:%s*"([^"]+)"')
    if not action then return false, "The returned command has no action." end

    if action == "set_tempo" then
        local bpm = tonumber(json_text:match('"bpm"%s*:%s*(-?[%d%.]+)'))
        return change_project_tempo(bpm)
    elseif action == "adjust_tempo" then
        local delta = tonumber(json_text:match('"tempo_delta"%s*:%s*(-?[%d%.]+)'))
        return change_project_tempo(nil, delta)
    elseif action == "set_key" then
        local tonic = tonumber(json_text:match('"pitch_class"%s*:%s*(%d+)'))
        local mode = json_text:match('"key_mode"%s*:%s*"(%a+)"')
        if not tonic or tonic > 11 then return false, "Which key? For example: set the key to A minor." end
        set_key(tonic, mode == "minor")
        return true, "Key set to " .. key_label(get_key()) .. ". Hummed notes will snap to it."
    elseif action == "clear_key" then
        set_key(nil)
        return true, "Key cleared."
    end

    if action == "create_track" then
        reaper.Undo_BeginBlock()
        local count = reaper.GetNumTracks()
        reaper.InsertTrackAtIndex(count, true)
        reaper.TrackList_AdjustWindows(false)
        reaper.UpdateArrange()
        reaper.Undo_EndBlock("AI: create track", -1)
        return true, "Created Track " .. (count + 1) .. "."
    end

    local track_num = tonumber(json_text:match('"track"%s*:%s*(%d+)')) or 1
    local track
    if action == "draw_chord" or action == "add_midi" or action == "draw_drums" then
        reaper.Undo_BeginBlock()
        track = get_or_create_track(track_num)
        reaper.Undo_EndBlock("AI: create track", -1)
    else
        track = reaper.GetTrack(0, track_num - 1)
    end
    if not track then return false, "Track " .. track_num .. " does not exist." end

    reaper.Undo_BeginBlock()
    if action == "space_piano" then
        reaper.TrackFX_AddByName(track, "ReaVerbate", false, -1)
        reaper.TrackFX_AddByName(track, "ReaDelay", false, -1)
        shift_notes(track, 12)

    elseif action == "reset_notes" then
        remove_space_effects(track)
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local take = item and reaper.GetActiveTake(item)
            if take and reaper.TakeIsMIDI(take) then
                local _, note_count = reaper.MIDI_CountEvts(take)
                for note_index = note_count - 1, 0, -1 do
                    reaper.MIDI_DeleteNote(take, note_index)
                end
            end
        end
        reaper.UpdateArrange()

    elseif action == "reset_completely" then
        remove_space_effects(track)
        for item_index = reaper.CountTrackMediaItems(track) - 1, 0, -1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local take = item and reaper.GetActiveTake(item)
            if take and reaper.TakeIsMIDI(take) then reaper.DeleteTrackMediaItem(track, item) end
        end
        reaper.UpdateArrange()

    elseif action == "add_midi" then
        local start_time, end_time = beat_span(json_text)
        reaper.CreateNewMIDIItemInProj(track, start_time, end_time, false)
        ensure_instrument(track)
        reaper.UpdateArrange()

    elseif action == "shift_octave" then
        local octaves = tonumber(json_text:match('"octaves"%s*:%s*(-?%d+)')) or 1
        shift_notes(track, octaves * 12)

    elseif action == "draw_chord" then
        local notes = json_text:match('"notes"%s*:%s*"([^"]+)"')
        local start_time, end_time, beats, bar = beat_span(json_text)
        local item, take = midi_take_for_span(track, start_time, end_time)
        if not take then
            reaper.Undo_EndBlock("AI: draw chord", -1)
            return false, "REAPER could not create a MIDI item on Track " .. track_num .. "."
        end
        ensure_instrument(track)
        local start_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, start_time)
        local end_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, end_time)
        local count = 0
        for pitch_text in (notes or ""):gmatch("%d+") do
            reaper.MIDI_InsertNote(take, false, false, start_ppq, end_ppq, 0, tonumber(pitch_text), 100, true)
            count = count + 1
        end
        reaper.MIDI_Sort(take)
        reaper.UpdateItemInProject(item)
        reaper.UpdateArrange()
        reaper.Undo_EndBlock("AI: draw chord", -1)
        return true, string.format("Added %d note%s (%s) on Track %d for %s beats%s.",
            count, count == 1 and "" or "s", notes or "", track_num, format_bpm(beats),
            bar and (" from bar " .. bar) or " at the edit cursor")

    elseif action == "draw_drums" then
        local ok, message = draw_drums(track, track_num, json_text)
        reaper.Undo_EndBlock("AI: draw drums", -1)
        return ok, message

    elseif action == "edit_note" or action == "delete_note" then
        local ok, message = edit_one_note(track, track_num, json_text, action)
        reaper.Undo_EndBlock("AI: " .. action, -1)
        return ok, message

    else
        reaper.Undo_EndBlock("AI: unsupported command", -1)
        return false, "Unsupported action: " .. tostring(action)
    end

    reaper.Undo_EndBlock("AI: " .. action, -1)
    return true, "Completed " .. action .. " on Track " .. track_num .. "."
end

local python_path = os.getenv("REAPER_AI_PYTHON")
if not python_path or python_path == "" then
    for _, candidate in ipairs({
        "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3",
        "/opt/homebrew/bin/python3",
        "/usr/bin/python3",
    }) do
        if reaper.file_exists(candidate) then python_path = candidate; break end
    end
    python_path = python_path or "python3"
end

local function quote_arg(value)
    return '"' .. value:gsub('"', '\\"') .. '"'
end

local voice_running = false
local voice_prefix = ""
local last_voice_transcript = ""
local humming_running = false
local metronome_on = reaper.GetExtState("REAPER AI Assistant", "metronome") == "1"
local coach_on = reaper.GetExtState("REAPER AI Assistant", "coach") == "1"
local request_is_coach = false
local response_label = "LAST COMMAND"
local countdown_number = nil
local metronome_beat = nil

-- Length of one beat (seconds) and beats per bar at a project position,
-- taken from REAPER's tempo and time signature (e.g. 4/4, 3/4, 6/8).
local function beat_info(position)
    local _, _, beats_per_bar, _, denominator = reaper.TimeMap2_timeToBeats(0, position)
    beats_per_bar = math.max(1, math.floor((beats_per_bar or 4) + 0.5))
    if not denominator or denominator <= 0 then denominator = 4 end
    local qn = reaper.TimeMap2_timeToQN(0, position)
    local beat_seconds = reaper.TimeMap2_QNToTime(0, qn + 4 / denominator) - reaper.TimeMap2_QNToTime(0, qn)
    if not beat_seconds or beat_seconds <= 0 then beat_seconds = 0.5 end
    return beat_seconds, beats_per_bar, denominator
end
local humming_track_number = 1
local humming_cursor_position = 0
local prompt = ""
local prompt_select_all = false
local status_text = "Ready. Type a request and press Enter."

local function stop_voice()
    if voice_running then write_file(voice_stop_file, "stop") end
end

local function start_voice()
    if voice_running then
        stop_voice()
        status_text = "Finishing voice recognition…"
        return
    end
    if not reaper.file_exists(voice_app .. "/Contents/MacOS/VoiceCapture") then
        status_text = "Voice input helper is missing. Rebuild VoiceCapture.app from this project."
        return
    end

    if prompt_select_all then prompt = "" end
    prompt_select_all = false
    voice_prefix = prompt
    if voice_prefix ~= "" and not voice_prefix:match("%s$") then voice_prefix = voice_prefix .. " " end
    last_voice_transcript = ""
    prompt_focused = true
    prompt_caret_byte = #prompt
    os.remove(voice_transcript_file)
    os.remove(voice_status_file)
    os.remove(voice_stop_file)
    local command = table.concat({
        "/usr/bin/open -n", quote_arg(voice_app), "--args",
        quote_arg(voice_transcript_file), quote_arg(voice_status_file), quote_arg(voice_stop_file),
    }, " ")
    local result = reaper.ExecProcess(command, -1)
    if result == nil then
        status_text = "REAPER could not start voice input."
        return
    end
    voice_running = true
    status_text = "Requesting microphone and speech recognition access…"
end

local function selected_track_number()
    local track = reaper.GetSelectedTrack(0, 0)
    if not track then return 1 end
    return math.max(1, math.floor(reaper.GetMediaTrackInfo_Value(track, "IP_TRACKNUMBER")))
end

local function stop_humming()
    if humming_running then write_file(humming_stop_file, "stop") end
end

local humming_beat_seconds, humming_beats_per_bar = 0.5, 4

local humming_mode = "hum"   -- "hum" or "beatbox"
local beat_drum = beat_drum_by_id(reaper.GetExtState("REAPER AI Assistant", "beat_drum") ~= "" and reaper.GetExtState("REAPER AI Assistant", "beat_drum") or "kick")

local function start_humming(mode)
    if humming_running then
        stop_humming()
        status_text = humming_mode == "beatbox" and "Finding your drum hits…" or "Turning your humming into MIDI…"
        return
    end
    humming_mode = mode or "hum"
    if not reaper.file_exists(humming_app .. "/Contents/MacOS/HummingCapture") then
        status_text = "Humming input helper is missing. Rebuild HummingCapture.app from this project."
        return
    end

    humming_track_number = selected_track_number()
    humming_cursor_position = reaper.GetCursorPosition()
    humming_beat_seconds, humming_beats_per_bar = beat_info(humming_cursor_position)
    local hum_key = get_key()
    countdown_number = nil
    metronome_beat = nil
    os.remove(humming_result_file)
    os.remove(humming_status_file)
    os.remove(humming_stop_file)
    local command = table.concat({
        "/usr/bin/open -n", quote_arg(humming_app), "--args",
        quote_arg(resource_path .. "/ai_humming_audio.raw"), quote_arg(humming_result_file),
        quote_arg(humming_status_file), quote_arg(humming_stop_file),
        quote_arg(string.format("%.6f", humming_beat_seconds)), quote_arg(tostring(humming_beats_per_bar)),
        quote_arg(metronome_on and "1" or "0"),
        quote_arg(hum_key and tostring(hum_key.tonic) or "-1"),
        quote_arg(hum_key and hum_key.minor and "minor" or "major"),
        quote_arg(humming_mode == "beatbox" and "beatbox" or "hum"),
    }, " ")
    local result = reaper.ExecProcess(command, -1)
    if result == nil then
        status_text = "REAPER could not start humming input."
        return
    end
    humming_running = true
    status_text = "Requesting microphone access…"
end

-- ---------------------------------------------------------------------------
-- Song features built on analysis.lua: analyse, chord options, roadmap, stats.
local last_options, last_options_track = nil, nil

local function bar_of(time)
    local _, measures = reaper.TimeMap2_timeToBeats(0, time)
    local m = math.max(0, math.floor(measures or 0))
    while reaper.TimeMap2_beatsToTime(0, 0, m + 1) <= time + 1e-4 and m < 2000 do m = m + 1 end
    while m > 0 and reaper.TimeMap2_beatsToTime(0, 0, m) > time + 1e-4 do m = m - 1 end
    return m + 1
end

-- Every MIDI note in the project (or on one track) as plain tables for analysis.lua.
local function gather_notes(only_track)
    local notes = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        if not only_track or only_track == track_index + 1 then
            local track = reaper.GetTrack(0, track_index)
            for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
                local item = reaper.GetTrackMediaItem(track, item_index)
                local take = item and reaper.GetActiveTake(item)
                if take and reaper.TakeIsMIDI(take) then
                    local _, count = reaper.MIDI_CountEvts(take)
                    for index = 0, count - 1 do
                        local _, _, _, start_ppq, end_ppq, channel, pitch = reaper.MIDI_GetNote(take, index)
                        local start_time = reaper.MIDI_GetProjTimeFromPPQPos(take, start_ppq)
                        local end_time = reaper.MIDI_GetProjTimeFromPPQPos(take, end_ppq)
                        local start_qn = reaper.TimeMap2_timeToQN(0, start_time)
                        notes[#notes + 1] = {
                            track = track_index + 1, channel = channel, pitch = pitch,
                            measure = bar_of(start_time), start_qn = start_qn,
                            dur = math.max(0.05, reaper.TimeMap2_timeToQN(0, end_time) - start_qn),
                        }
                    end
                end
            end
        end
    end
    return notes
end

local function analyze_text(track_number)
    local result = analysis.analyze(gather_notes(track_number), {key = get_key()})
    return string.format("Track %d\n%s", track_number, analysis.format_analysis(result))
end

local function chord_options_text(track_number)
    local notes = gather_notes(track_number)
    local key, guessed = get_key(), nil
    if not key then
        local estimated = analysis.analyze(notes).estimated_key
        if estimated then key, guessed = estimated, estimated end
    end
    local options, err = analysis.suggest_chords(notes, key)
    if not options then return err end
    last_options, last_options_track = options, track_number
    local intro = string.format("Chord ideas for the melody on Track %d, in %s%s.\n\n", track_number,
        analysis.key_label(key), guessed and " (guessed from your notes; use the Key button to set it)" or "")
    return intro .. analysis.format_options(options)
end

local function apply_chord_option(number, target_track)
    local option = last_options and last_options[number]
    if not option then return false, "Ask for chord ideas first (the Suggest Chords button), then say ‘use option 1’." end
    target_track = target_track or ((last_options_track or selected_track_number()) + 1)
    if target_track == last_options_track then
        return false, "Choose a different track than your melody's, for example ‘use option 1 on track " .. (target_track + 1) .. "’."
    end
    -- One undo step covers new tracks, the chords and the placeholder synth,
    -- so "undo and try another option" really removes this option.
    reaper.Undo_BeginBlock()
    for _ = 1, 64 do
        if reaper.CountTracks(0) >= target_track then break end
        reaper.InsertTrackAtIndex(reaper.CountTracks(0), true)
    end
    local track = reaper.GetTrack(0, target_track - 1)
    local first_bar, last_bar = option.bars[1], option.bars[#option.bars]
    local start_time = reaper.TimeMap2_beatsToTime(0, 0, first_bar - 1)
    local end_time = reaper.TimeMap2_beatsToTime(0, 0, last_bar)
    local item, take = midi_take_for_span(track, start_time, end_time)
    if not take then
        reaper.Undo_EndBlock("AI: place chords", -1)
        return false, "REAPER could not create a MIDI clip on Track " .. target_track .. "."
    end
    local span_start = reaper.MIDI_GetPPQPosFromProjTime(take, start_time)
    local span_end = reaper.MIDI_GetPPQPosFromProjTime(take, end_time)
    local _, note_count = reaper.MIDI_CountEvts(take)
    for index = note_count - 1, 0, -1 do
        local _, _, _, note_start, _, channel = reaper.MIDI_GetNote(take, index)
        if channel ~= 9 and note_start >= span_start - 1 and note_start < span_end then reaper.MIDI_DeleteNote(take, index) end
    end
    local names = {}
    for _, bar in ipairs(option.bars) do
        local chord = option.chords[bar]
        names[#names + 1] = chord.name
        local bar_start = reaper.MIDI_GetPPQPosFromProjTime(take, reaper.TimeMap2_beatsToTime(0, 0, bar - 1))
        local bar_end = reaper.MIDI_GetPPQPosFromProjTime(take, reaper.TimeMap2_beatsToTime(0, 0, bar))
        for _, pitch in ipairs(analysis.chord_pitches(chord.root, chord.quality)) do
            reaper.MIDI_InsertNote(take, false, false, bar_start, bar_end - 1, 0, pitch, 90, true)
        end
    end
    reaper.MIDI_Sort(take)
    reaper.UpdateItemInProject(item)
    reaper.UpdateArrange()
    local message = string.format("Placed option %d on Track %d: %s. Edit any chord, or undo and try another option.",
        number, target_track, table.concat(names, " | "))
    if reaper.TrackFX_GetInstrument(track) < 0 then
        reaper.TrackFX_AddByName(track, "ReaSynth", false, -1)
        message = message .. " (ReaSynth added so you can hear it.)"
    end
    reaper.Undo_EndBlock("AI: place chords", -1)
    return true, message
end

local function roadmap_text()
    return analysis.format_roadmap(analysis.roadmap(gather_notes()))
end

local function stats_text()
    local text = analysis.summarize_log(analysis.parse_log(read_file(usage_log_file) or ""))
    if not insights_on then
        text = text .. "\nInsights is OFF, so nothing new is being recorded."
    end
    return text .. "\nThe log holds only feature names and times, never audio or what you typed, and stays in REAPER's resource folder (ai_usage_log.csv)."
end

local function learner_level()
    if not insights_on then return "beginner (assumed)" end
    return analysis.learner_level(analysis.parse_log(read_file(usage_log_file) or ""))
end

-- Short description of the project for Claude: tempo, key and the selected track's notes.
local function measure_of(time)
    local measure = 1
    while measure < 999 and time >= reaper.TimeMap2_beatsToTime(0, 0, measure) - 1e-4 do measure = measure + 1 end
    return measure
end

local function build_context(selected_track)
    local numerator, denominator, bpm = reaper.TimeMap_GetTimeSigAtTime(0, reaper.GetCursorPosition())
    local key = get_key()
    local lines = {string.format("Project: %s BPM, %d/%d. Key: %s.", format_bpm(bpm or 120),
        math.floor((numerator or 4) + 0.5), math.floor((denominator or 4) + 0.5),
        key and key_label(key) or "not set")}
    local track = reaper.GetTrack(0, selected_track - 1)
    local summary = "no notes yet"
    if track then
        local notes = collect_notes(track)
        if #notes > 0 then
            local order, by_measure = {}, {}
            for index, note in ipairs(notes) do
                if index > 40 then break end
                local measure = measure_of(note.start_time)
                if not by_measure[measure] then by_measure[measure] = {}; order[#order + 1] = measure end
                table.insert(by_measure[measure], note_name(note.pitch))
            end
            local parts = {}
            for _, measure in ipairs(order) do
                parts[#parts + 1] = "m" .. measure .. ": " .. table.concat(by_measure[measure], " ")
            end
            summary = table.concat(parts, " | ") .. (#notes > 40 and string.format(" ... (%d notes total)", #notes) or "")
        end
    end
    lines[#lines + 1] = string.format("Selected REAPER track: %d (notes: %s)", selected_track, summary)
    if analysis then
        pcall(function()
            local everything = gather_notes()
            lines[#lines + 1] = "Song progress: " .. analysis.roadmap_summary(analysis.roadmap(everything)) .. "."
            local mine = {}
            for _, note in ipairs(everything) do if note.track == selected_track then mine[#mine + 1] = note end end
            local result = analysis.analyze(mine, {key = get_key()})
            local chord_names = {}
            for _, bar in ipairs(result.measures) do
                if result.chords[bar] then chord_names[#chord_names + 1] = "bar " .. bar .. " " .. result.chords[bar].name end
            end
            if #chord_names > 0 then lines[#lines + 1] = "Chords detected on the selected track: " .. table.concat(chord_names, ", ") .. "." end
            lines[#lines + 1] = "Learner level: " .. learner_level() .. "."
        end)
    end
    return table.concat(lines, "\n")
end

prompt_focused = true
local busy = false
local request_id = nil
local request_started = 0
local command_ready = false
local latest_response = read_file(response_file) or "No Claude commands yet."
local response_scroll, response_scroll_text, response_hint_bounds = 0, nil, nil
local response_dragging, response_drag_offset = false, 0
local execution_text = ""
local last_mouse_cap = 0
local last_file_poll = 0

local saved_state, saved_id, saved_message = split_status(read_file(status_file))
if saved_state == "starting" or saved_state == "working" then
    busy = true
    request_id = saved_id
    request_started = reaper.time_precise()
    status_text = saved_message ~= "" and saved_message or "Claude is thinking…"
end

math.randomseed(os.time())

local force_coach = false

local function show_feature(label, text, changed)
    response_label = label
    latest_response = text
    status_text = label:sub(1, 1) .. label:sub(2):lower() .. (changed and " done." or " ready.")
    execution_text = changed and text or "Nothing in your project was changed."
end

-- Typed phrases and buttons both end up here. Returns true when the request was handled locally.
local function run_feature(name, arg1, arg2)
    if not analysis then
        status_text = "analysis.lua is missing beside the panel script, so this feature is unavailable."
        return true
    end
    local ok, err = pcall(function()
        if name == "analyze" then
            show_feature("ANALYSIS", analyze_text(selected_track_number())); log_event("analyze")
        elseif name == "chords" then
            show_feature("CHORD OPTIONS", chord_options_text(selected_track_number())); log_event("chords")
        elseif name == "option" then
            local success, message = apply_chord_option(arg1, arg2)
            show_feature("CHORD OPTIONS", message, success)
            log_event(success and "option_applied" or "option_failed")
        elseif name == "roadmap" then
            show_feature("ROADMAP", roadmap_text()); log_event("roadmap")
        elseif name == "stats" then
            show_feature("MY STATS", stats_text())
        end
    end)
    if not ok then
        status_text = "That feature hit a problem."
        execution_text = tostring(err):match("^[^\n]+") or "Unknown error."
    end
    return true
end

-- Open-ended "how do I make X?" / "I want beats like Kanye" questions are advice, not
-- commands: they go to the Coach (suggestions only) even when Coach mode is off.
local ADVICE_PHRASES = {"i want to make", "i wanna make", "i want to write", "i want to create",
    "i want to produce", "i want to start", "beats like", "music like", "song like", "songs like",
    "sound like", "sounds like", "in the style of", "style of", "vibe", "how do i", "how can i",
    "how to make", "what should i", "what do i", "where do i start", "help me make", "help me write",
    "ideas for", "give me ideas", "any tips", "any advice", "advice", "suggest", "i'm new", "i am new",
    "i don't know", "i dont know"}
local function looks_like_advice(text)
    local lowered = text:lower()
    -- anything naming a concrete place or length is a command, not a question
    if lowered:find("track%s*%d") or lowered:find("bar%s*%d") or lowered:find("%d+%s*beats?") or
       lowered:find("measure%s*%d") or lowered:find("bpm") then
        return false
    end
    for _, phrase in ipairs(ADVICE_PHRASES) do
        if lowered:find(phrase, 1, true) then return true end
    end
    return false
end

local function start_request()
    prompt = trim(prompt)
    prompt_caret_byte = #prompt
    if prompt == "" then status_text = "Type a request first."; return end
    if busy then status_text = "Claude is still working on the current request."; return end

    -- Analysis-style requests run locally (no AI needed).
    local typed = prompt:lower()
    local feature, feature_a, feature_b
    local option_number = typed:match("use option%s*(%d)")
    if option_number then
        feature, feature_a, feature_b = "option", tonumber(option_number), tonumber(typed:match("on track%s*(%d+)"))
    elseif typed:find("analy[sz]e") then feature = "analyze"
    elseif typed:find("suggest chords", 1, true) or typed:find("chords for my melody", 1, true) or
           typed:find("what chords fit", 1, true) then feature = "chords"
    elseif typed:find("roadmap", 1, true) or typed:find("song progress", 1, true) then feature = "roadmap"
    elseif typed:find("my stats", 1, true) or typed:find("my insights", 1, true) then feature = "stats"
    end
    if feature then
        prompt, prompt_caret_byte, prompt_select_all = "", 0, false
        run_feature(feature, feature_a, feature_b)
        return
    end

    -- In Coach mode a question like "should it be faster?" must not change the tempo.
    local use_coach = force_coach or coach_on or looks_like_advice(prompt)
    force_coach = false
    if use_coach then log_event("coach") end
    local lowered = use_coach and "" or prompt:lower()
    local exact_bpm = tonumber(lowered:match("([%d]+%.?[%d]*)%s*bpm") or lowered:match("bpm%s*([%d]+%.?[%d]*)"))
    local faster = lowered:find("faster", 1, true) ~= nil
    local slower = lowered:find("slower", 1, true) ~= nil
    local tempo_command
    if exact_bpm then
        tempo_command = string.format('{"action":"set_tempo","bpm":%.4f}', exact_bpm)
    elseif faster ~= slower then
        local multiplier = tonumber(lowered:match("[x×]%s*(%d+)") or
            lowered:match("(%d+)%s*[x×]")) or 1
        if multiplier > 0 and multiplier <= 95 then
            local delta = 10 * multiplier * (faster and 1 or -1)
            tempo_command = string.format('{"action":"adjust_tempo","tempo_delta":%.4f}', delta)
        end
    end
    if tempo_command then
        local ok, success, result = pcall(process_command, tempo_command)
        prompt = ""
        prompt_caret_byte = 0
        prompt_select_all = false
        if ok and success then
            latest_response = result
            status_text = result
            execution_text = result
        else
            local message = ok and result or success
            status_text = "Tempo change failed."
            execution_text = tostring(message)
        end
        return
    end

    if not reaper.file_exists(assistant_path) then
        status_text = "Could not find assistant.py beside this panel script."
        return
    end
    if python_path ~= "python3" and not reaper.file_exists(python_path) then
        status_text = "Python was not found. Set REAPER_AI_PYTHON to its path."
        return
    end

    local selected_track = selected_track_number()
    local request = string.format(
        "%s\nIf the user did not name a track, use this track.\n\nUser request:\n%s",
        build_context(selected_track), prompt
    )
    local ok, err = write_file(request_file, request)
    if not ok then status_text = "Could not write the request: " .. tostring(err); return end

    request_id = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999999))
    request_started = reaper.time_precise()
    busy = true
    command_ready = false
    status_text = "Starting Claude…"
    write_file(status_file, "starting\n" .. request_id .. "\nStarting Claude…")

    local command = table.concat({
        quote_arg(python_path), quote_arg(assistant_path),
        "--request-file", quote_arg(request_file),
        "--status-file", quote_arg(status_file),
        "--response-file", quote_arg(response_file),
        "--request-id", quote_arg(request_id),
        "--mode", use_coach and "coach" or "command",
    }, " ")
    request_is_coach = use_coach
    local result = reaper.ExecProcess(command, -1)
    if result == nil then
        busy = false
        status_text = "REAPER could not start the Python helper."
        write_file(status_file, "error\n" .. request_id .. "\nCould not start Python.")
        return
    end
    prompt = ""
    prompt_caret_byte = 0
    prompt_select_all = false
end

local function poll_files()
    local now = reaper.time_precise()
    if now - last_file_poll < (humming_running and 0 or 0.25) then return end
    last_file_poll = now

    if voice_running then
        local voice_state, voice_message = (read_file(voice_status_file) or ""):match("^([^\r\n]*)[\r\n]*(.*)$")
        local transcript = read_file(voice_transcript_file) or ""
        -- Apple sometimes sends an empty "final" result after you stop talking;
        -- never let that wipe out words we already heard.
        if trim(transcript) ~= "" and transcript ~= last_voice_transcript then
            last_voice_transcript = transcript
            prompt = voice_prefix .. normalize_music_text(transcript)
            prompt_caret_byte = #prompt
            prompt_select_all = false
        end
        if voice_state == "authorizing" then
            status_text = "Requesting microphone and speech recognition access…"
        elseif voice_state == "listening" then
            status_text = "Listening… speak your command. It sends when you stop talking."
        elseif voice_state == "processing" then
            status_text = "Finishing voice recognition…"
        elseif voice_state == "done" then
            voice_running = false
            local final_text = read_file(voice_transcript_file) or ""
            if trim(final_text) == "" then final_text = last_voice_transcript end
            prompt = voice_prefix .. normalize_music_text(final_text)
            if trim(prompt) ~= "" then
                start_request()   -- sends automatically; no need to press Enter
            else
                status_text = "No speech was recognized. Try again."
            end
        elseif voice_state == "error" then
            voice_running = false
            status_text = "Voice input failed."
            latest_response = "Voice input failed: " .. voice_message
        end
    end

    if humming_running then
        local humming_state, humming_message = (read_file(humming_status_file) or ""):match("^([^\r\n]*)[\r\n]*(.*)$")
        if humming_state ~= "countdown" then countdown_number = nil end
        if humming_state ~= "listening" then metronome_beat = nil end
        if humming_state == "authorizing" then
            status_text = "Requesting microphone access for humming…"
        elseif humming_state == "countdown" then
            countdown_number = tonumber(humming_message)
            status_text = string.format("Get ready… %s  (count-in: %d beats)", humming_message or "",
                humming_beats_per_bar)
        elseif humming_state == "listening" then
            metronome_beat = tonumber(humming_message)
            if humming_mode == "beatbox" then
                status_text = string.format("Recording %s… beatbox it, then click Stop Beat.", beat_drum.name)
                    .. (metronome_on and " (headphones help)" or "")
            else
                status_text = metronome_on and "Recording with metronome… hum, then click Stop Hum."
                    or "Recording… hum your melody, then click Stop Hum."
            end
        elseif humming_state == "processing" then
            status_text = humming_mode == "beatbox" and "Finding your drum hits…" or "Turning your humming into MIDI…"
        elseif humming_state == "done" then
            humming_running = false
            local ok, result
            if humming_mode == "beatbox" then
                ok, result = import_beatbox_hits(humming_track_number, humming_cursor_position,
                    read_file(humming_result_file) or "", beat_drum)
            else
                ok, result = import_hummed_notes(humming_track_number, humming_cursor_position,
                    read_file(humming_result_file) or "")
            end
            log_event(ok and (humming_mode == "beatbox" and "beatbox_ok" or "hum_ok") or "capture_fail",
                humming_mode == "beatbox" and beat_drum.id or "")
            latest_response = ok and result or ((humming_mode == "beatbox" and "Beatbox capture: " or "Humming capture: ") .. result)
            status_text = result
            execution_text = result
        elseif humming_state == "error" then
            humming_running = false
            status_text = "Humming input failed."
            latest_response = "Humming input failed: " .. (humming_message or "Unknown error.")
        end
    end

    if busy then
        local current_state, current_id, message = split_status(read_file(status_file))
        if current_id == request_id then
            if current_state == "working" or current_state == "starting" then
                status_text = message ~= "" and message or "Claude is thinking…"
            elseif current_state == "done" then
                latest_response = read_file(response_file) or "Command sent to REAPER."
                status_text = message ~= "" and message or "Command sent to REAPER."
                busy = false
                if request_is_coach then
                    response_label = "COACH"
                    execution_text = "Coach reply: nothing in your project was changed."
                else
                    response_label = "LAST COMMAND"
                    command_ready = true
                end
            elseif current_state == "error" then
                local detail = message ~= "" and message or "Claude could not complete the request."
                status_text = "Claude failed. See details below."
                latest_response = "Request failed: " .. detail
                busy = false
            end
        end
        if busy and now - request_started > 200 then
            status_text = "Timed out waiting for Claude. Make sure Claude Code is signed in and try again."
            busy = false
        end
    end

    if command_ready then
        local file = io.open(command_file, "r")
        if file then
            local contents = file:read("*a")
            file:close()
            os.remove(command_file)
            command_ready = false
            if contents and contents ~= "" then
                local ok, result = xpcall(function()
                    local success, message = process_command(contents)
                    if not success then error(message) end
                    return message
                end, debug.traceback)
                execution_text = ok and result or ("Command failed: " .. tostring(result):match("^[^\n]+"))
                local action = contents:match('"action"%s*:%s*"([^"]+)"') or "unknown"
                if ok then
                    log_event(action)
                    log_event("command_ok", action)
                else
                    log_event("command_fail", tostring(result):match("^[^\n]+"))
                end
            else
                execution_text = "Claude returned an empty command."
            end
        end
    end
end

local function utf8_encode(codepoint)
    if codepoint < 0x80 then return string.char(codepoint) end
    if codepoint < 0x800 then
        return string.char(0xC0 + math.floor(codepoint / 64), 0x80 + codepoint % 64)
    end
    if codepoint < 0x10000 then
        return string.char(0xE0 + math.floor(codepoint / 4096), 0x80 + math.floor(codepoint / 64) % 64, 0x80 + codepoint % 64)
    end
    return string.char(0xF0 + math.floor(codepoint / 262144), 0x80 + math.floor(codepoint / 4096) % 64, 0x80 + math.floor(codepoint / 64) % 64, 0x80 + codepoint % 64)
end

local function remove_last_character(value)
    local cut = #value
    while cut > 0 do
        local byte = value:byte(cut)
        if byte < 0x80 or byte >= 0xC0 then break end
        cut = cut - 1
    end
    return value:sub(1, math.max(0, cut - 1))
end

local function append_prompt(value)
    value = value:gsub("[\r\n]+", " ")
    if prompt_select_all then prompt = ""; prompt_caret_byte = 0; prompt_select_all = false end
    if #prompt + #value <= 4000 then
        prompt = prompt:sub(1, prompt_caret_byte) .. value .. prompt:sub(prompt_caret_byte + 1)
        prompt_caret_byte = prompt_caret_byte + #value
    end
end

local function previous_character_boundary(text, offset)
    local previous = 0
    for _, boundary in ipairs(utf8_boundaries(text)) do
        if boundary >= offset then return previous end
        previous = boundary
    end
    return previous
end

local function place_prompt_caret(mouse_x, mouse_y, x, y, width, height)
    gfx.setfont(1, "Helvetica Neue", 14)
    local lines = prompt_lines(prompt, width)
    local line_height = gfx.texth + 3
    local max_lines = math.max(1, math.floor(height / line_height))
    local first_line = math.max(1, #lines - max_lines + 1)
    local visible_index = math.floor((mouse_y - y) / line_height) + first_line
    visible_index = math.max(first_line, math.min(#lines, visible_index))
    local line = lines[visible_index]
    if not line then prompt_caret_byte = 0; return end
    local boundaries = utf8_boundaries(line.text)
    local best_boundary, best_distance = 0, math.huge
    for _, boundary in ipairs(boundaries) do
        local distance = math.abs(mouse_x - (x + gfx.measurestr(line.text:sub(1, boundary))))
        if distance < best_distance then best_boundary, best_distance = boundary, distance end
    end
    prompt_caret_byte = math.max(line.first, math.min(line.last, line.first + best_boundary))
end

local function handle_keyboard(first_key)
    local flags = gfx.getchar(65536)
    local has_focus = (flags & 2) ~= 0
    local modifiers = gfx.mouse_cap
    local command_or_control_down = (modifiers & 4) ~= 0 or (modifiers & 32) ~= 0
    local now = reaper.time_precise()
    if command_or_control_down then last_command_or_control_time = now end
    local recent_command_or_control = command_or_control_down or
        (last_command_or_control_time >= 0 and now - last_command_or_control_time <= 0.25)
    local a_key_down = gfx.getchar(string.byte("a")) ~= 0 or gfx.getchar(string.byte("A")) ~= 0
    local select_all_chord_down = prompt_focused and has_focus and recent_command_or_control and a_key_down
    if select_all_chord_down and not select_all_chord_was_down then
        prompt_select_all = prompt ~= ""
    end
    select_all_chord_was_down = select_all_chord_down

    local key = first_key
    while key ~= 0 and key ~= -1 do
        if prompt_focused and has_focus then
            local command_or_control_a = key == 1 or
                ((key == string.byte("a") or key == string.byte("A")) and
                 recent_command_or_control)
            if key == 13 then
                start_request()
            elseif key == 8 or key == 127 then
                if prompt_select_all then prompt = ""; prompt_caret_byte = 0; prompt_select_all = false
                elseif prompt_caret_byte > 0 then
                    local before = prompt:sub(1, prompt_caret_byte)
                    local new_caret = previous_character_boundary(before, prompt_caret_byte)
                    prompt = remove_last_character(before) .. prompt:sub(prompt_caret_byte + 1)
                    prompt_caret_byte = new_caret
                end
            elseif command_or_control_a then
                prompt_select_all = prompt ~= ""
            elseif key == 22 then
                local clipboard = reaper.ExecProcess("/usr/bin/pbpaste", 1000) or ""
                append_prompt(clipboard:match("^[^\n]*\n(.*)$") or clipboard)
            elseif key >= 32 and key <= 0x10FFFFFF then
                if key >= 0x01000000 then key = key - 0x01000000 end
                if key >= 32 and key <= 0x10FFFF then append_prompt(utf8_encode(key)) end
            end
        end
        key = gfx.getchar()
    end
end

local function draw_panel()
    local width, height = ui_size()
    set_color(UI.bg)
    gfx.rect(0, 0, width, height, 1)

    -- Header: green dot, title, quiet subtitle.
    set_color(busy and UI.green_hi or UI.green)
    gfx.circle(26, 26, 6, 1, 1)
    gfx.setfont(3, "Helvetica Neue", 20, "b")
    set_color(UI.text)
    gfx.x, gfx.y = 40, 14
    gfx.drawstr("AI Co-Producer")
    gfx.setfont(1, "Helvetica Neue", 12)
    set_color(UI.subtext)
    gfx.x, gfx.y = 21, 43
    gfx.drawstr("Track " .. selected_track_number() .. "  ·  Claude Code")

    -- Tempo: [-]  120 BPM · 4/4  [+]   (click the number to type a tempo)
    local tempo_num, tempo_den, tempo_bpm = reaper.TimeMap_GetTimeSigAtTime(0, reaper.GetCursorPosition())
    local tempo_label = string.format("%s BPM  ·  %d/%d", format_bpm(tempo_bpm or 120),
        math.floor((tempo_num or 4) + 0.5), math.floor((tempo_den or 4) + 0.5))
    local tempo_enabled = not humming_running
    local tempo_x = width - 20 - 200
    local key_now = get_key()
    local key_button_label = "Key: " .. (key_now and (KEY_NAMES[key_now.tonic % 12 + 1] .. (key_now.minor and "m" or "")) or "off")
    local key_bounds = {draw_button(tempo_x - 118, 16, 108, 32, key_button_label, true,
        key_now and "on" or nil)}
    local minus_bounds = {draw_button(tempo_x, 16, 32, 32, "–", tempo_enabled)}
    local tempo_bounds = {draw_button(tempo_x + 36, 16, 128, 32, tempo_label, tempo_enabled, "ghost")}
    local plus_bounds = {draw_button(tempo_x + 168, 16, 32, 32, "+", tempo_enabled)}

    -- Input box: dark field, green outline while typing.
    local input_x, input_y, input_w, input_h = 20, 72, width - 40, 120
    set_color(prompt_focused and UI.green or UI.surface)
    fill_round(input_x, input_y, input_w, input_h, 10)
    set_color(UI.field)
    fill_round(input_x + 1, input_y + 1, input_w - 2, input_h - 2, 9)
    local prompt_x, prompt_y = input_x + 12, input_y + 12
    local prompt_width, prompt_height = input_w - 24, input_h - 20
    if prompt == "" then
        local placeholder = coach_on
            and "Coach mode: ask for ideas, e.g. ‘what could follow my Am chord?’ Nothing will be changed."
            or "Type a request, e.g. ‘make a C major chord on track 1 for 4 beats’…"
        draw_wrapped(placeholder, prompt_x, prompt_y, prompt_width, prompt_height, UI.muted, 14)
        draw_prompt_caret("", prompt_x, prompt_y, prompt_width, prompt_height)
    elseif prompt_select_all then
        draw_selected_wrapped(prompt, prompt_x, prompt_y, prompt_width, prompt_height)
    else
        draw_wrapped(prompt, prompt_x, prompt_y, prompt_width, prompt_height, UI.text, 14)
        draw_prompt_caret(prompt, prompt_x, prompt_y, prompt_width, prompt_height)
    end

    local send_bounds = {draw_button(20, 207, 120, 38, busy and "Working…" or "Send", not busy, "primary")}
    local clear_bounds = {draw_button(150, 207, 70, 38, "Clear", true)}
    local voice_bounds = {draw_button(230, 207, 90, 38, voice_running and "Stop Voice" or "Speak", true,
        voice_running and "on" or nil)}
    local hum_active = humming_running and humming_mode == "hum"
    local humming_bounds = {draw_button(330, 207, 100, 38, hum_active and "Stop Hum" or "Hum Notes", true,
        hum_active and "on" or nil)}
    local metronome_bounds = {draw_button(440, 207, 100, 38, metronome_on and "Metro: On" or "Metro: Off", true,
        metronome_on and "on" or nil)}

    local coach_bounds = {draw_button(550, 207, 110, 38, coach_on and "Coach: On" or "Coach: Off", true,
        coach_on and "on" or nil)}
    -- Beatbox row: pick the drum, then record. One drum per pass; layers share one clip.
    gfx.setfont(2, "Helvetica Neue", 10, "b")
    set_color(UI.subtext)
    gfx.x, gfx.y = 20, 263
    gfx.drawstr("BEATBOX")
    local drum_bounds = {}
    local drum_x = 90
    for index, drum in ipairs(BEAT_DRUMS) do
        local button_width = 14 + #drum.label * 8
        local selected = drum.id == beat_drum.id
        drum_bounds[index] = {draw_button(drum_x, 252, button_width, 32, drum.label, not humming_running,
            selected and "on" or nil)}
        drum_x = drum_x + button_width + 6
    end
    local beatbox_bounds = {draw_button(drum_x + 8, 252, 112, 32,
        (humming_running and humming_mode == "beatbox") and "Stop Beat" or ("Record " .. beat_drum.label), true,
        "danger")}

    -- Row 3: understand and plan the song (suggestions only; nothing here writes music on its own).
    local feature_x = 20
    local function feature_button(label, width_px, style)
        local bounds = {draw_button(feature_x, 292, width_px, 32, label, true, style)}
        feature_x = feature_x + width_px + 6
        return bounds
    end
    local analyze_bounds = feature_button("Analyze", 86)
    local chords_bounds = feature_button("Suggest Chords", 130)
    local roadmap_bounds = feature_button("Roadmap", 90)
    local next_bounds = feature_button("Next step", 100, "accent")
    local insights_bounds = feature_button(insights_on and "Insights: On" or "Insights: Off", 110,
        insights_on and "on" or nil)
    local stats_bounds = feature_button("My Stats", 90)
    gfx.setfont(1, "Helvetica Neue", 12)
    set_color(busy and UI.green_hi or UI.subtext)
    gfx.x, gfx.y = 20, 336
    gfx.drawstr(status_text)

    set_color(UI.divider)
    gfx.rect(20, 359, width - 40, 1, 1)
    gfx.setfont(2, "Helvetica Neue", 10, "b")
    set_color(UI.subtext)
    gfx.x, gfx.y = 20, 375
    local recording_view = countdown_number ~= nil or metronome_beat ~= nil
    gfx.drawstr(recording_view and (countdown_number and "GET READY" or "RECORDING") or response_label)

    if recording_view then
        -- Count-in number, then one light per beat, centred in the reply area.
        response_hint_bounds = nil
        gfx.mouse_wheel = 0
        local area_top, area_h = 395, math.max(36, height - 437)
        local centre_y = area_top + area_h / 2
        if countdown_number then
            gfx.setfont(4, "Helvetica Neue", 64, "b")
            set_color(UI.green_hi)
            local label = tostring(countdown_number)
            gfx.x, gfx.y = (width - gfx.measurestr(label)) / 2, centre_y - gfx.texth / 2 - 12
            gfx.drawstr(label)
            gfx.setfont(1, "Helvetica Neue", 12)
            set_color(UI.subtext)
            local note = "Recording starts after the count-in"
            gfx.x, gfx.y = (width - gfx.measurestr(note)) / 2, centre_y + 34
            gfx.drawstr(note)
        else
            local beats = math.max(1, humming_beats_per_bar)
            local spacing = math.min(40, (width - 80) / beats)
            local start_x = (width - spacing * (beats - 1)) / 2
            for beat = 1, beats do
                local lit = beat == metronome_beat
                if lit then
                    if beat == 1 then set_color(UI.green_hi) else set_color(UI.text) end
                else
                    set_color(UI.surface)
                end
                gfx.circle(start_x + (beat - 1) * spacing, centre_y - 8, lit and 11 or 8, 1, 1)
            end
            gfx.setfont(1, "Helvetica Neue", 12)
            set_color(UI.subtext)
            local note = string.format("Beat %d of %d", metronome_beat, beats)
            gfx.x, gfx.y = (width - gfx.measurestr(note)) / 2, centre_y + 18
            gfx.drawstr(note)
        end
    else
        -- Long replies (Coach answers especially) can be taller than the area: scroll with the wheel.
        if latest_response ~= response_scroll_text then
            response_scroll, response_scroll_text = 0, latest_response
        end
        local response_top, response_height = 395, math.max(36, height - 437)
        local wheel = gfx.mouse_wheel
        gfx.mouse_wheel = 0
        if wheel ~= 0 and ui_mouse_y() >= response_top and ui_mouse_y() <= response_top + response_height then
            response_scroll = response_scroll + (wheel > 0 and -3 or 3)
        end
        gfx.setfont(1, "Helvetica Neue", 12)
        local text_width = width - 56  -- leaves room for the scroll bar on the right
        local total_lines = #wrap_text(latest_response, text_width)
        local visible_lines = math.max(1, math.floor(response_height / (gfx.texth + 3)))
        local max_scroll = math.max(0, total_lines - visible_lines)

        -- Scroll bar: drag the thumb, or click the track to jump there.
        local bar_x, bar_w = width - 26, 6
        local track_h = response_height
        local thumb_h = math.max(28, math.floor(track_h * visible_lines / math.max(total_lines, 1)))
        local mx, my = ui_mouse_x(), ui_mouse_y()
        local left_down = (gfx.mouse_cap & 1) ~= 0
        local over_bar = mx >= bar_x - 8 and mx <= bar_x + bar_w + 8
            and my >= response_top and my <= response_top + track_h
        if max_scroll > 0 and left_down and (last_mouse_cap & 1) == 0 and over_bar then
            local thumb_y = response_top + (track_h - thumb_h) * response_scroll / max_scroll
            response_drag_offset = (my >= thumb_y and my <= thumb_y + thumb_h) and (my - thumb_y) or thumb_h / 2
            response_dragging = true
        end
        if not left_down then response_dragging = false end
        if response_dragging and max_scroll > 0 then
            local fraction = (my - response_drag_offset - response_top) / math.max(1, track_h - thumb_h)
            response_scroll = math.floor(fraction * max_scroll + 0.5)
        end
        response_scroll = math.max(0, math.min(response_scroll, max_scroll))

        draw_wrapped(latest_response, 20, response_top, text_width, response_height,
            {0.86, 0.86, 0.86}, 12, true, response_scroll)
        if max_scroll > 0 then
            local thumb_y = response_top + (track_h - thumb_h) * response_scroll / max_scroll
            set_color(UI.surface)
            fill_round(bar_x, response_top, bar_w, track_h, bar_w / 2)
            set_color((response_dragging or over_bar) and UI.green_hi or UI.muted)
            fill_round(bar_x, thumb_y, bar_w, thumb_h, bar_w / 2)
        end
        response_hint_bounds = nil
        if max_scroll > 0 then
            local hint = response_scroll < max_scroll and "Scroll for more  ▼" or "▲  Back to top"
            gfx.setfont(1, "Helvetica Neue", 11)
            set_color(UI.green_hi)
            local hint_w = gfx.measurestr(hint)
            gfx.x, gfx.y = width - 20 - hint_w, 375
            gfx.drawstr(hint)
            -- Clicking the hint pages down (or jumps back to the top), for mice without a wheel.
            response_hint_bounds = {width - 24 - hint_w, 369, width - 16, 375 + gfx.texth + 6,
                response_scroll < max_scroll and math.min(max_scroll, response_scroll + visible_lines - 1) or 0}
        end
    end -- recording_view

    if execution_text ~= "" then
        gfx.setfont(1, "Helvetica Neue", 11)
        set_color(UI.green)
        gfx.x, gfx.y = 20, height - 23
        gfx.drawstr(execution_text)
    end

    local mouse_down = (gfx.mouse_cap & 1) ~= 0
    local clicked = mouse_down and (last_mouse_cap & 1) == 0
    if clicked then
        local mx, my = ui_mouse_x(), ui_mouse_y()
        if mx >= input_x and mx <= input_x + input_w and my >= input_y and my <= input_y + input_h then
            prompt_focused = true
            prompt_select_all = false
            place_prompt_caret(mx, my, prompt_x, prompt_y, prompt_width, prompt_height)
        else
            prompt_focused = false
            prompt_select_all = false
            local hint = response_hint_bounds
            if hint and mx >= hint[1] and mx <= hint[3] and my >= hint[2] and my <= hint[4] then
                response_scroll = hint[5]
            elseif mx >= send_bounds[1] and mx <= send_bounds[3] and my >= send_bounds[2] and my <= send_bounds[4] then
                start_request()
            elseif mx >= clear_bounds[1] and mx <= clear_bounds[3] and my >= clear_bounds[2] and my <= clear_bounds[4] then
                stop_voice()
                stop_humming()
                prompt, prompt_caret_byte, execution_text = "", 0, ""
                if not busy then status_text = "Ready. Type a request and press Enter." end
            elseif mx >= voice_bounds[1] and mx <= voice_bounds[3] and my >= voice_bounds[2] and my <= voice_bounds[4] then
                start_voice()
            elseif mx >= humming_bounds[1] and mx <= humming_bounds[3] and my >= humming_bounds[2] and my <= humming_bounds[4] then
                start_humming("hum")
            elseif mx >= beatbox_bounds[1] and mx <= beatbox_bounds[3] and my >= beatbox_bounds[2] and my <= beatbox_bounds[4] then
                start_humming("beatbox")
            elseif mx >= analyze_bounds[1] and mx <= analyze_bounds[3] and my >= analyze_bounds[2] and my <= analyze_bounds[4] then
                run_feature("analyze")
            elseif mx >= chords_bounds[1] and mx <= chords_bounds[3] and my >= chords_bounds[2] and my <= chords_bounds[4] then
                run_feature("chords")
            elseif mx >= roadmap_bounds[1] and mx <= roadmap_bounds[3] and my >= roadmap_bounds[2] and my <= roadmap_bounds[4] then
                run_feature("roadmap")
            elseif mx >= next_bounds[1] and mx <= next_bounds[3] and my >= next_bounds[2] and my <= next_bounds[4] then
                prompt = "Look at where my song is and what is already on my tracks, then tell me what to do next and why."
                prompt_caret_byte = #prompt
                force_coach = true
                start_request()
            elseif mx >= insights_bounds[1] and mx <= insights_bounds[3] and my >= insights_bounds[2] and my <= insights_bounds[4] then
                insights_on = not insights_on
                reaper.SetExtState("REAPER AI Assistant", "insights", insights_on and "1" or "0", true)
                if insights_on then log_event("session_start") end
                status_text = insights_on
                    and "Insights on: feature names and times are saved to a local file (never audio or what you type)."
                    or "Insights off: nothing is being recorded."
            elseif mx >= stats_bounds[1] and mx <= stats_bounds[3] and my >= stats_bounds[2] and my <= stats_bounds[4] then
                run_feature("stats")
            elseif (function()
                    if humming_running then return false end
                    for index, bounds in ipairs(drum_bounds) do
                        if mx >= bounds[1] and mx <= bounds[3] and my >= bounds[2] and my <= bounds[4] then
                            beat_drum = BEAT_DRUMS[index]
                            reaper.SetExtState("REAPER AI Assistant", "beat_drum", beat_drum.id, true)
                            status_text = "Beatbox drum: " .. beat_drum.name .. ". Click Record, then beatbox only that sound."
                            return true
                        end
                    end
                    return false
                end)() then
                -- drum choice handled above
            elseif tempo_enabled and mx >= minus_bounds[1] and mx <= minus_bounds[3] and my >= minus_bounds[2] and my <= minus_bounds[4] then
                local _, message = change_project_tempo(nil, -1)
                status_text = message
            elseif tempo_enabled and mx >= plus_bounds[1] and mx <= plus_bounds[3] and my >= plus_bounds[2] and my <= plus_bounds[4] then
                local _, message = change_project_tempo(nil, 1)
                status_text = message
            elseif tempo_enabled and mx >= tempo_bounds[1] and mx <= tempo_bounds[3] and my >= tempo_bounds[2] and my <= tempo_bounds[4] then
                local ok, typed = reaper.GetUserInputs("Set tempo", 1, "Tempo (BPM):", format_bpm(tempo_bpm or 120))
                local bpm = ok and tonumber((typed or ""):match("[%d%.]+"))
                if bpm then
                    local _, message = change_project_tempo(bpm)
                    status_text = message
                end
            elseif mx >= key_bounds[1] and mx <= key_bounds[3] and my >= key_bounds[2] and my <= key_bounds[4] then
                local ok, typed = reaper.GetUserInputs("Project key", 1, "Key (e.g. A minor, F# major, none):",
                    key_now and key_label(key_now) or "none")
                if ok then
                    local parsed, cleared = parse_key(typed)
                    if parsed then
                        set_key(parsed.tonic, parsed.minor)
                        status_text = "Key set to " .. key_label(parsed) .. ". Hummed notes will snap to it."
                    elseif cleared then
                        set_key(nil)
                        status_text = "Key cleared."
                    else
                        status_text = "I couldn't read that key. Try something like A minor or F# major."
                    end
                end
            elseif mx >= coach_bounds[1] and mx <= coach_bounds[3] and my >= coach_bounds[2] and my <= coach_bounds[4] then
                coach_on = not coach_on
                reaper.SetExtState("REAPER AI Assistant", "coach", coach_on and "1" or "0", true)
                status_text = coach_on and "Coach mode: I'll give ideas and explanations, and change nothing."
                    or "Coach off: I'll make the changes you ask for."
            elseif mx >= metronome_bounds[1] and mx <= metronome_bounds[3] and my >= metronome_bounds[2] and my <= metronome_bounds[4] then
                metronome_on = not metronome_on
                reaper.SetExtState("REAPER AI Assistant", "metronome", metronome_on and "1" or "0", true)
                if humming_running then
                    status_text = "Metronome change applies to your next hum."
                else
                    status_text = metronome_on and "Metronome on: it keeps clicking while you hum."
                        or "Metronome off: you'll hear only the count-in."
                end
            end
        end
    end
    last_mouse_cap = gfx.mouse_cap
end

local function main()
    local first_key = gfx.getchar()
    if first_key == -1 then
        stop_voice()
        stop_humming()
        reaper.SetExtState("REAPER AI Assistant", "dock_state", tostring(gfx.dock(-1)), true)
        return
    end
    handle_keyboard(first_key)
    poll_files()
    draw_panel()
    gfx.update()
    reaper.defer(main)
end

-- Toolbar button support: the button lights up while the panel is open, and
-- clicking it again while the panel is open closes it instead of opening a copy.
local _, _, toolbar_section, toolbar_command = reaper.get_action_context()
if reaper.set_action_options then reaper.set_action_options(1) end
local function set_toolbar_light(on)
    if toolbar_command and toolbar_command ~= 0 then
        reaper.SetToggleCommandState(toolbar_section, toolbar_command, on and 1 or 0)
        reaper.RefreshToolbar2(toolbar_section, toolbar_command)
    end
end
set_toolbar_light(true)
reaper.atexit(function()
    set_toolbar_light(false)
    stop_voice()
    stop_humming()
end)

-- Start as a floating window so the controls remain visible even when the
-- REAPER docker is collapsed to a thin tab strip.
local dock_state = 0
gfx.ext_retina = 1  -- ask for full-resolution drawing (see ui_scale)
gfx.init("REAPER AI Assistant", 680, 640, dock_state)
gfx.setfont(1, "Helvetica Neue", 14)
reaper.defer(main)
