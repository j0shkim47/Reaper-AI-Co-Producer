# AI Co-Producer for REAPER

A panel inside the REAPER digital audio workstation that helps people **with no music background** make their own music. You type, speak, hum or beatbox, and the panel edits your project. It also explains what you made and suggests what to try next.

**Design rule: the AI guides, it does not compose.** It places the notes you ask for, turns your own hum and beatbox into MIDI, and gives options with reasons. Every creative choice stays with the user.

<!-- Demo video: add the link here once recorded (docs/DEMO_SCRIPT.md), e.g. [▶ 90-second demo](https://youtu.be/...) -->

<p align="center"><img src="docs/images/panel.jpg" width="560" alt="The AI Co-Producer panel in REAPER: a request box, buttons for Speak, Hum Notes, beatbox drums, Analyze, Suggest Chords and Roadmap, and a Coach reply suggesting three ways to start a melody."></p>

**At a glance**
- Type, speak, hum or beatbox; the panel turns it into notes and drums in your REAPER project, each change one undo step.
- Setting the key lifts correct hummed notes from 62% to 83% for a poorly pitched (synthetic) singer; beatbox hits are found at 100% with headphones ([full results](eval/RESULTS.md)).
- Claude can only return one schema-checked command, which is validated before REAPER is touched.
- 16 Python tests and 46 Lua checks; every panel feature checked by hand in a live REAPER session.
<!-- Add after the user test: "5 non-musicians reached a first beat in a median of X minutes." -->

> Status: working prototype built by one person, macOS only. Checked with automated tests, in live REAPER, and with accuracy measurements on synthetic recordings (below). Next: real-voice accuracy (`eval/record_real.py`) and a 5-person beginner test (`docs/USER_TEST.md`).

## What it does

| Area | What you can do |
|---|---|
| Ask in plain language | "make an A minor chord on track 2 for 4 beats", "change the second note on measure 1 to a B", "move the third note a beat forward", "give me a trap beat for 4 bars", "set the key to A minor". Type it or press Speak. |
| Hum Notes | Count-in and metronome in sync with REAPER's tempo and time signature, then your hum becomes MIDI. Notes are rounded to a semitone and snapped to the project key so an out-of-tune hum still lands on the notes you meant. |
| Beatbox | Pick a drum (kick, 808, snare, clap, hi-hat, open hat), record that one sound, and the hits are placed on the grid with velocity from how hard you hit. Layer drums one pass at a time. |
| Understand your song | **Analyze** names the key and chords in each bar and spots notes outside the key. **Suggest Chords** offers three chord options for a hummed melody, each with a reason; you pick one. **Roadmap** ticks off beat, bass, chords, melody and arrangement from what is in the project. |
| Coach and learning | Open-ended questions ("I want to make an R&B beat", "beats like Kanye") go to a Coach that gives a starter map (tempo range, drum feel, chord ideas, song shape) and one first step. It adapts to the user's level, defines new words, and never writes the part for them. |
| Insights (opt-in) | A local log of which features were used and where things failed, with a summary view. Off by default. |

## How it works

```mermaid
flowchart LR
    U[User: typing, voice, hum, beatbox] --> P[REAPER panel<br/>Lua + gfx]
    P -->|request + project context| A[assistant.py]
    A -->|claude -p, JSON schema| C[Claude Code CLI]
    C -->|one structured command| A
    A -->|validated command file| P
    P -->|REAPER API| R[(REAPER project)]
    P -.-> V[VoiceCapture.app<br/>Swift, Apple Speech]
    P -.-> H[HummingCapture.app<br/>Swift, pitch + onset analysis]
    P --> M[analysis.lua<br/>key, chords, roadmap]
```

Choices worth knowing about:

- **The AI never touches REAPER directly.** Claude returns one JSON command that must match a fixed schema; `assistant.py` validates every field (track range, note range, tempo limits, drum names) before the panel runs it inside an undo block.
- **Audio analysis is local and deterministic.** Hum pitch uses YIN with octave correction and steady-note rounding; beatbox uses onset detection with the metronome's leak measured during the count-in and subtracted. No model is involved, so results are repeatable and measurable.
- **Music theory is plain code** (`analysis.lua`, pure Lua, unit tested). The language model is used for understanding requests and for coaching, not for facts the code can compute.
- **Small, explicit data flow.** Panel and helper apps talk through status files, so each piece can be tested alone.

## Measured accuracy

The real `HummingCapture` analysis code was run on synthetic recordings with a known right answer (`eval/make_data.py`, `eval/run_eval.sh`, full table in `eval/RESULTS.md`). The synthetic singer is off-pitch on purpose (random per-note error, vibrato, scoops into notes). These numbers describe synthetic voices, not people; real recordings are the next measurement.

**Humming: notes with the right pitch (64 notes per row)**

| Singer error | Round to semitone | + auto-detected key | + key set by the user |
|---|---|---|---|
| ±25 cents (mild) | 92% | 95% | 98% |
| ±40 cents | 81% | 89% | 95% |
| ±55 cents (harsh) | 62% | 69% | 83% |

**Beatbox: hits found within 35 ms (all drums, 3 tempos)**

| Metronome leaking into the mic | Hits found | Extra hits |
|---|---|---|
| None (headphones) | 100% | 0 |
| Realistic | 100% | 0 |
| Loud (nearly as loud as the beatboxing) | 88–100% (kick 100%, snare 88%, hat 89%) | 0 |

Takeaways: setting the key is worth about 20 points of accuracy for a poor singer, and headphones remove the beatbox leak problem completely.

## Privacy

What leaves your computer: the text of your request plus a short project summary (tempo, time signature, key, note names per bar) go to Claude through the Claude Code CLI you are signed in to. Hum and beatbox audio is analysed on your Mac and deleted afterwards. Speech recognition uses Apple's on-device recognizer when the Mac supports it, with Apple's server recognizer only as a fallback. The optional usage log stays in a local file and holds feature names and times only. See `docs/PRIVACY.md`.

## Install (macOS)

1. Install [REAPER](https://www.reaper.fm/) and [Claude Code](https://docs.claude.com/en/docs/claude-code/overview), then sign in once by running `claude` in Terminal.
2. Run `setup.command` (double-click it). It checks Python, Claude and the Swift compiler (Xcode Command Line Tools) and builds the two helper apps.
3. In REAPER: **Actions > Show action list > ReaScript: Load**, choose `assistant_panel.lua`, and run it. Optional: add it to the main toolbar as "AI Co-Producer".
4. Allow microphone and speech access the first time you use Speak, Hum or Beatbox.

## Tests

```
lua tests/test_analysis.lua                  # key, chord, roadmap, insights logic (46 checks)
python3 -m unittest discover -s tests -v     # command validation and request handling (16 tests)
bash eval/run_eval.sh                        # accuracy of the real Swift analysis on synthetic audio
python3 eval/record_real.py hum --singer p1  # record a real-voice take with a known answer (also: beatbox --sound kick)
```

## Limits and next steps

- macOS only today: the voice and audio helpers are Swift. Windows would need equivalent helpers.
- Drum patterns assume 4/4. Drums use REAPER's ReaSynth as a placeholder, so load a drum kit plugin for real drum sounds.
- Beatbox does not tell a kick from a snare by sound; the drum button decides. Classifying sounds is a natural next step.
- Accuracy numbers are from synthetic audio. Next: record real hums and beatboxes with `eval/record_real.py` (run_eval.sh then adds a "Real voices" table to `eval/RESULTS.md`), and run the beginner study in `docs/USER_TEST.md`.
- Ideas: arrangement helper (suggest where a section should change), reference-style matching, ReaPack packaging.

## Files

```
assistant_panel.lua   the REAPER panel (UI, command execution)
analysis.lua          key/chord/roadmap/insights logic, no REAPER calls
assistant.py          Claude Code CLI wrapper, schema, validation, Coach prompt
VoiceCapture/         Swift speech helper
HummingCapture/       Swift hum + beatbox analysis (also has an --eval mode)
eval/                 synthetic data generator, real-voice recorder, scorer, results
tests/                unit tests
docs/                 demo script, user-test plan, privacy notes
```

## License

MIT, see [LICENSE](LICENSE).
