"""Run one REAPER AI request through the Claude Code CLI (`claude -p`)."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path


RESOURCE_PATH = Path.home() / "Library/Application Support/REAPER"
COMMAND_FILE = RESOURCE_PATH / "ai_command.json"
# Optional: set CLAUDE_MODEL (e.g. "haiku" for speed, "sonnet" for quality).
MODEL = os.getenv("CLAUDE_MODEL", "").strip()

# REAPER is usually launched from Finder, which gives child processes a tiny
# PATH. Add the common install locations so `claude` (and `node`, if Claude
# Code was installed through npm) can be found.
EXTRA_PATHS = [
    str(Path.home() / ".local/bin"),
    str(Path.home() / ".claude/local"),
    str(Path.home() / ".npm-global/bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
]

ACTIONS = [
    "space_piano",
    "reset_notes",
    "reset_completely",
    "shift_octave",
    "draw_chord",
    "create_track",
    "add_midi",
    "adjust_tempo",
    "set_tempo",
    "edit_note",
    "delete_note",
    "draw_drums",
    "set_key",
    "clear_key",
]

DRUM_PATTERNS = ["rock", "house", "hiphop", "trap", "reggaeton"]

TRACK_ACTIONS = {
    "draw_drums",
    "edit_note",
    "delete_note",
    "space_piano",
    "reset_notes",
    "reset_completely",
    "shift_octave",
    "draw_chord",
    "add_midi",
}

SYSTEM_PROMPT = """
You are the REAPER AI co-producer inside a music app for beginners. Turn the
user's request into exactly one JSON command from the supported actions below.
Do not explain, do not use markdown, do not use tools. Always include every
field in the schema; set fields that do not apply to null.

Supported commands:
- space_piano (track): add reverb + delay and raise the notes an octave.
- reset_notes (track): remove the space effects and MIDI notes, keep MIDI items.
- reset_completely (track): ONLY when the user explicitly asks to wipe or fully
  reset; removes space effects and MIDI items.
- shift_octave (track, octaves): e.g. octaves = -1 for "one octave down".
- draw_chord (track, notes, beats, bar): write the chord as comma-separated MIDI
  note numbers in "notes" (middle C = 60). Examples: C major = "60,64,67",
  A minor = "57,60,64", G7 = "55,59,62,65". "beats" is the length in beats
  (quarter notes); use 4 if the user does not say. "bar" is the 1-based bar to
  start on, or null to start at the edit cursor. Also use draw_chord for single
  notes (one MIDI number).
- create_track: add a new empty track at the end.
- add_midi (track, beats): add an empty MIDI item at the edit cursor (default 4 beats).
- edit_note (track, note_index, measure, + at least one change): change ONE existing
  note. Notes are counted in time order (lowest pitch first when notes start together),
  starting at 1. "measure" is the 1-based bar to count inside; use null to count across
  the whole track. note_index -1 means the last note. Changes (set only what was asked):
    pitch_class: 0-11 (C=0, C#/Db=1, D=2, D#/Eb=3, E=4, F=5, F#/Gb=6, G=7, G#/Ab=8,
      A=9, A#/Bb=10, B=11) when the user names a note without an octave ("to a B"); the
      app picks the octave closest to the old note.
    new_pitch: MIDI number, only if the user names an octave ("to B4" = 71).
    transpose: semitones up/down ("a half step higher" = 1, "an octave lower" = -12).
    beat_shift: move the note this many beats later (positive) or earlier (negative);
      "back half a beat" = -0.5.
    length_beats: new length in beats ("make it two beats long").
- delete_note (track, note_index, measure): remove one note (same counting as edit_note).
- draw_drums (track, pattern, bars, bar): write a drum groove as General MIDI drum notes.
  pattern is one of: rock, house (four-on-the-floor), hiphop (boom bap), trap,
  reggaeton. "bars" is how many bars (default 2). "bar" is the 1-based bar to start on,
  or null for the edit cursor. Only 4/4 is supported.
- set_key (pitch_class, key_mode): remember the project's key. pitch_class 0-11
  (C=0 ... B=11), key_mode "major" or "minor". Use for "set the key to A minor".
- clear_key: forget the key ("no key", "turn off the key").
- adjust_tempo (tempo_delta): faster/slower changes tempo by 10 BPM per step;
  "faster x2" is +20, "slower x5" is -50.
- set_tempo (bpm): set the project to an exact BPM.

Requests may come from speech recognition, so read homophones musically:
"sea"/"see" = the note C, "cord"/"quote" = chord, "for beats" = 4 beats,
"track to" = track 2, "bee"/"dee"/"gee" = the notes B/D/G.

The request may start with project context (tempo, time signature, key, and the
notes on the selected track). If a key is given, read scale degrees and roman numerals
in it: in C major "the V chord" is G major, "the vi chord" is A minor.

Use the selected REAPER track supplied with the request when no track number is
given. MIDI note numbers must be integers 0-127. Return only the command object.
""".strip()


def _nullable(kind: str, **extra) -> dict:
    return {"anyOf": [{"type": kind, **extra}, {"type": "null"}]}


SCHEMA = {
    "type": "object",
    "properties": {
        "action": {"type": "string", "enum": ACTIONS},
        "track": _nullable("integer", minimum=1),
        "octaves": _nullable("integer"),
        "notes": _nullable("string"),
        "beats": _nullable("number"),
        "bar": _nullable("integer", minimum=1),
        "measure": _nullable("integer", minimum=1),
        "note_index": _nullable("integer"),
        "pitch_class": _nullable("integer", minimum=0, maximum=11),
        "new_pitch": _nullable("integer", minimum=0, maximum=127),
        "transpose": _nullable("integer"),
        "beat_shift": _nullable("number"),
        "length_beats": _nullable("number"),
        "pattern": {"anyOf": [{"type": "string", "enum": DRUM_PATTERNS}, {"type": "null"}]},
        "bars": _nullable("integer", minimum=1, maximum=64),
        "key_mode": {"anyOf": [{"type": "string", "enum": ["major", "minor"]}, {"type": "null"}]},
        "tempo_delta": _nullable("number"),
        "bpm": _nullable("number"),
    },
    "required": ["action", "track", "octaves", "notes", "beats", "bar", "tempo_delta", "bpm",
                 "measure", "note_index", "pitch_class", "new_pitch", "transpose", "beat_shift",
                 "length_beats", "pattern", "bars", "key_mode"],
    "additionalProperties": False,
}


def atomic_write(path: Path, contents: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp_path = path.with_name(path.name + ".tmp")
    temp_path.write_text(contents, encoding="utf-8")
    os.replace(temp_path, path)


def write_status(path: Path, state: str, request_id: str, message: str = "") -> None:
    atomic_write(path, f"{state}\n{request_id}\n{message}")


def _is_number(value) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def validate_command(command) -> str:
    if isinstance(command, str):
        command = json.loads(command)
    if not isinstance(command, dict):
        raise ValueError("Claude did not return a JSON object.")

    action = command.get("action")
    if action not in ACTIONS:
        raise ValueError("Claude returned an unsupported REAPER action.")

    if action in TRACK_ACTIONS:
        track = command.get("track")
        if not isinstance(track, int) or isinstance(track, bool) or track < 1:
            raise ValueError("The command needs a positive track number.")
        if track > 128:
            raise ValueError("Track numbers above 128 are not supported.")

    if action == "shift_octave" and not isinstance(command.get("octaves"), int):
        raise ValueError("The octave command is missing an integer octave shift.")

    if action == "adjust_tempo":
        delta = command.get("tempo_delta")
        if not _is_number(delta) or delta == 0:
            raise ValueError("The tempo adjustment needs a non-zero BPM change.")
        if abs(delta) > 950:
            raise ValueError("The tempo change is too large.")
        if delta % 10 != 0:
            raise ValueError("Tempo adjustments must use 10 BPM steps.")

    if action == "set_tempo":
        bpm = command.get("bpm")
        if not _is_number(bpm) or not 1 <= bpm <= 960:
            raise ValueError("Choose a tempo between 1 and 960 BPM.")

    if action in ("draw_chord", "add_midi"):
        beats = command.get("beats")
        if beats is not None and (not _is_number(beats) or not 0 < beats <= 256):
            raise ValueError("Length must be between 0 and 256 beats.")

    if command.get("bar") is not None:
        bar = command["bar"]
        if not isinstance(bar, int) or isinstance(bar, bool) or bar < 1:
            raise ValueError("Bar numbers start at 1.")

    if action in ("edit_note", "delete_note"):
        index = command.get("note_index")
        if not isinstance(index, int) or isinstance(index, bool) or index == 0 or abs(index) > 512:
            raise ValueError("Say which note to change (1 = first note, -1 = last note).")
        measure = command.get("measure")
        if measure is not None and (not isinstance(measure, int) or isinstance(measure, bool) or measure < 1):
            raise ValueError("Measure numbers start at 1.")

    if action == "edit_note":
        changes = [command.get(key) for key in
                   ("pitch_class", "new_pitch", "transpose", "beat_shift", "length_beats")]
        if all(change is None for change in changes):
            raise ValueError("Say what to change about the note (pitch, position or length).")
        pitch_class, new_pitch, transpose, shift, length = changes
        if pitch_class is not None and not (isinstance(pitch_class, int) and 0 <= pitch_class <= 11):
            raise ValueError("Note names must be C through B.")
        if new_pitch is not None and not (isinstance(new_pitch, int) and 0 <= new_pitch <= 127):
            raise ValueError("MIDI notes must be between 0 and 127.")
        if transpose is not None and not (isinstance(transpose, int) and abs(transpose) <= 60):
            raise ValueError("Transpose between -60 and 60 semitones.")
        if shift is not None and (not _is_number(shift) or shift == 0 or abs(shift) > 64):
            raise ValueError("Move notes by a non-zero amount up to 64 beats.")
        if length is not None and (not _is_number(length) or not 0 < length <= 64):
            raise ValueError("Note length must be between 0 and 64 beats.")

    if action == "draw_drums":
        if command.get("pattern") not in DRUM_PATTERNS:
            raise ValueError("Choose a drum pattern: " + ", ".join(DRUM_PATTERNS) + ".")
        bars = command.get("bars")
        if bars is not None and (not isinstance(bars, int) or isinstance(bars, bool) or not 1 <= bars <= 64):
            raise ValueError("Drum patterns can be 1 to 64 bars long.")

    if action == "set_key":
        pitch_class = command.get("pitch_class")
        if not (isinstance(pitch_class, int) and not isinstance(pitch_class, bool) and 0 <= pitch_class <= 11):
            raise ValueError("Say which key (C through B).")
        if command.get("key_mode") not in ("major", "minor"):
            raise ValueError("Say whether the key is major or minor.")

    if action == "draw_chord":
        notes = command.get("notes")
        if not isinstance(notes, str) or not notes.strip():
            raise ValueError("The chord command is missing its MIDI notes.")
        try:
            pitches = [int(note.strip()) for note in notes.split(",")]
        except ValueError as exc:
            raise ValueError("Chord notes must be comma-separated MIDI numbers.") from exc
        if not pitches or any(pitch < 0 or pitch > 127 for pitch in pitches):
            raise ValueError("Chord MIDI notes must be between 0 and 127.")
        command["notes"] = ",".join(str(p) for p in pitches)

    for key in ("track", "octaves", "notes", "beats", "bar", "tempo_delta", "bpm", "measure", "note_index",
                "pitch_class", "new_pitch", "transpose", "beat_shift", "length_beats",
                "pattern", "bars", "key_mode"):
        if command.get(key) is None:
            command.pop(key, None)

    return json.dumps(command, separators=(",", ":"), ensure_ascii=False)


def find_claude() -> str:
    override = os.getenv("CLAUDE_CLI", "").strip()
    if override:
        if Path(override).is_file():
            return override
        raise RuntimeError(f"CLAUDE_CLI points to a missing file: {override}")
    search_path = os.pathsep.join(EXTRA_PATHS + [os.environ.get("PATH", "")])
    found = shutil.which("claude", path=search_path)
    if not found:
        raise RuntimeError(
            "Claude Code CLI was not found. Install it (https://claude.com/claude-code) "
            "and sign in by running `claude` once in Terminal, or set CLAUDE_CLI."
        )
    return found


def _extract_json_object(text: str):
    """Fallback for older Claude Code versions without --json-schema."""
    text = text.strip()
    start = text.find("{")
    while start >= 0:
        try:
            obj, _ = json.JSONDecoder().raw_decode(text[start:])
            return obj
        except json.JSONDecodeError:
            start = text.find("{", start + 1)
    raise ValueError("Claude did not return a JSON command.")


def run_claude(request: str) -> str:
    claude = find_claude()
    env = dict(os.environ)
    env["PATH"] = os.pathsep.join(EXTRA_PATHS + [env.get("PATH", "")])

    base_args = [
        claude,
        "-p",
        "--output-format", "json",
        "--system-prompt", SYSTEM_PROMPT,
        "--tools", "",
        "--no-session-persistence",
        "--max-turns", "3",
    ]
    if MODEL:
        base_args += ["--model", MODEL]

    attempts = [base_args + ["--json-schema", json.dumps(SCHEMA)], base_args]

    with tempfile.TemporaryDirectory(prefix="reaper-claude-") as temp_dir:
        last_error = ""
        for args in attempts:
            try:
                completed = subprocess.run(
                    args,
                    input=request.strip(),
                    text=True,
                    capture_output=True,
                    cwd=temp_dir,
                    env=env,
                    timeout=180,
                    check=False,
                )
            except subprocess.TimeoutExpired as exc:
                raise RuntimeError("Claude took too long to respond. Try again.") from exc

            stderr = (completed.stderr or "").strip()
            if completed.returncode != 0 and "unknown option" in stderr.lower():
                last_error = stderr  # older CLI: retry without the newer flag
                continue

            try:
                payload = json.loads(completed.stdout)
            except json.JSONDecodeError:
                detail = stderr or completed.stdout.strip() or f"Claude exited with status {completed.returncode}."
                raise RuntimeError(detail.splitlines()[-1][:500])

            if payload.get("is_error"):
                detail = payload.get("result") or payload.get("subtype") or "Claude reported an error."
                raise RuntimeError(str(detail)[:500])

            structured = payload.get("structured_output")
            if isinstance(structured, dict):
                return validate_command(structured)
            return validate_command(_extract_json_object(str(payload.get("result", ""))))

        raise RuntimeError((last_error or "Claude could not run.")[:500])


COACH_PROMPT = """
You are a friendly music-production coach inside REAPER for beginners. You do NOT
write or change the user's music, and you cannot touch the project: you help them
think, learn and decide so the music stays theirs.

The message starts with project context (tempo, time signature, key, and the notes
on the selected track), then the user's question. Answer it using that context:
- Give 2 to 4 short, concrete ideas or explanations. Name real chords, notes, beats
  or measures from their project when you can.
- Explain WHY something works in one plain sentence, without jargon you don't define.
- Offer choices rather than one "right" answer, and let them pick.
- End with one example they could type with Coach switched off, like:
  Try saying: "make an A minor chord on track 1 for 4 beats".
  With Coach off the panel only understands: chords or single notes on a track (for N beats, from a
  bar), changing / moving / deleting one note ("the second note on measure 1"), drum
  patterns (rock, house, hiphop, trap, reggaeton), tempo, key, octave shifts. Only
  suggest examples of those kinds, and tell them to switch Coach off to run them.
If they say what kind of music they want to make ("an R&B song", "beats like Kanye",
"something chill for studying", "a sad trap beat"), they are a beginner asking where to
start. Give a short starter map in plain words, then let THEM make the choices:
- Feel: a typical tempo range (BPM), and whether major (brighter) or minor (moodier)
  fits, with one plain sentence on why.
- Drums: the rhythm idea (for example "kick on 1, snare on 3, busy hi-hats" for trap),
  and tell them that with Coach off the panel can write rock, house, hiphop, trap and
  reggaeton patterns to start from. Never call it "Do mode"; say "with Coach off".
- Chords and sound: two or three chord ideas as degrees in their key if one is set
  (or suggest picking a key first), and the kinds of instruments or textures that define it.
- Shape: how songs in that style are usually organised (intro, verse, hook) in one line.
For "like <artist>", describe the general traits of that style and era (tempo, drum feel,
use of samples, chord colours, arrangement habits). Never write out melodies, lyrics or
note-for-note parts from real songs, and never present anything as that artist's music.
Say that the goal is a sound inspired by the style that ends up sounding like THEM.
Do not make the music and do not give a full finished arrangement. Give the first
small step for the user to try, and ask which direction they like. If you are unsure of a
fact about an artist or genre, say so rather than guessing.

The context may also include "Song progress" (which of beat, bass, chords, melody and
arrangement are done), "Chords detected on the selected track" and a "Learner level".
- Use them: when asked what to do next, point to the first missing step that suits THEIR
  song and say why, in one or two sentences. Name the chords they already have.
- Teach one idea per reply. Level "beginner": define every music word the first time
  (for example "a chord is 3 or more notes played together") and avoid jargon like
  "secondary dominant". Level "growing": short definitions only for new words. Level
  "comfortable": use normal terms, go a little deeper, and give them a small challenge to try.
- Never write the part for them. Offer 2 or 3 directions and let them choose.

Keep it under 130 words for normal questions and under 200 for style questions. Plain text only: no markdown, no headings, no bullet symbols
other than a leading "-".
""".strip()


def run_coach(request: str) -> str:
    claude = find_claude()
    env = dict(os.environ)
    env["PATH"] = os.pathsep.join(EXTRA_PATHS + [env.get("PATH", "")])
    args = [claude, "-p", "--output-format", "json", "--system-prompt", COACH_PROMPT,
            "--tools", "", "--no-session-persistence", "--max-turns", "3"]
    if MODEL:
        args += ["--model", MODEL]
    with tempfile.TemporaryDirectory(prefix="reaper-claude-") as temp_dir:
        try:
            completed = subprocess.run(args, input=request.strip(), text=True, capture_output=True,
                                       cwd=temp_dir, env=env, timeout=180, check=False)
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("Claude took too long to respond. Try again.") from exc
        try:
            payload = json.loads(completed.stdout)
        except json.JSONDecodeError:
            detail = (completed.stderr or completed.stdout).strip() or f"Claude exited with status {completed.returncode}."
            raise RuntimeError(detail.splitlines()[-1][:500])
        if payload.get("is_error"):
            raise RuntimeError(str(payload.get("result") or "Claude reported an error.")[:500])
        text = str(payload.get("result", "")).strip()
        if not text:
            raise RuntimeError("Claude did not send a reply.")
        return text


def process_request(request_path: Path, status_path: Path, response_path: Path, request_id: str,
                    mode: str = "command") -> int:
    write_status(status_path, "working", request_id, "Claude is thinking…")
    try:
        request = request_path.read_text(encoding="utf-8").strip()
        if not request:
            raise ValueError("Enter a request before sending it to Claude.")

        if mode == "coach":
            # Coach mode only talks: nothing is written to the command file.
            atomic_write(response_path, run_coach(request))
            write_status(status_path, "done", request_id, "Coach reply ready.")
            return 0

        command = run_claude(request)
        atomic_write(response_path, command)
        atomic_write(COMMAND_FILE, command)
        write_status(status_path, "done", request_id, "Command sent to REAPER.")
        return 0
    except Exception as exc:  # Surface setup and CLI errors inside the REAPER panel.
        write_status(status_path, "error", request_id, str(exc).replace("\n", " "))
        return 1


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--request-file", required=True, type=Path)
    parser.add_argument("--status-file", required=True, type=Path)
    parser.add_argument("--response-file", required=True, type=Path)
    parser.add_argument("--request-id", required=True)
    parser.add_argument("--mode", choices=["command", "coach"], default="command")
    args = parser.parse_args()
    return process_request(args.request_file, args.status_file, args.response_file, args.request_id,
                           args.mode)


if __name__ == "__main__":
    raise SystemExit(main())
