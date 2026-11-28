# AI DAW (REAPER panel): context for Claude Code

Principle: the AI helps and guides; it never composes for the user. Goal: a resume-ready project (README, tests, measured accuracy, demo, user test).
Architecture, file map and measured accuracy: README.md and eval/RESULTS.md. Project doc "claude/architecture.md" lives in the claude.ai Project "AI Daw".

## Run the tests (from this folder)
- Python: `python3 -m unittest discover -s tests -p test_assistant.py` (16 tests)
- Lua: `lua tests/test_analysis.lua` (46 checks). Lua 5.5 from Homebrew (`/opt/homebrew/bin/lua`); REAPER embeds its own Lua.
- Both passed on 2026-11-28.

## Live REAPER status (2026-11-28)
REAPER project "AI test". Script `assistant_panel.lua` is already in the Action list; run it, panel title is "REAPER AI Assistant".
Verified in live REAPER: panel loads; typed `analyze`, `roadmap`, `suggest chords`, `my stats`, `use option 2` give correct messages on an empty track and change nothing.
Also verified (later on 2026-11-28, after the CLI was logged in):
- Claude-backed "make a C major chord on track 1 for 4 beats" adds C-E-G on track 1 for 4 beats.
- "give me a trap beat on track 2 for 2 bars" creates track 2 with a 2-bar trap item (`draw_drums`).
- Coach mode answers "i want to make an rnb beat" with a starter map and changes nothing.
- Buttons work when the mouse button is held about 0.2 s (Clear and Coach toggle tested). The earlier "buttons don't respond" was the automation clicking within one gfx frame, not a panel bug.
Fixed on 2026-11-28:
- Long replies were cut off (the Coach's "next step" and example were hidden). The response area now scrolls with the mouse wheel, and an orange "Scroll for more" hint pages down when clicked. Scrolling confirmed by the user with a real mouse.
- The Coach prompt said "Do mode", which beginners won't recognise; it now says "with Coach off" (panel status text too).
- Chord option apply and beatbox added ReaSynth (and new tracks) outside the undo block, so one undo only removed the synth. Both now end the block after the synth; verified live: one "AI: place chords" undo step.
Also verified live on 2026-11-28: Next step (Coach reply, no changes), Key button (Key: Am, hum snaps to it), tempo + / – and typed tempo, Suggest Chords + "use option 1 on track 3" (new track, chords, ReaSynth), toolbar toggle (closes / reopens panel, button light follows). Hum Notes verified by the user (11 notes on Track 1; count-in / beat-light view confirmed).
Not a bug: the Key and Set tempo dialogs (reaper.GetUserInputs) report a position of y=-817 to automation, but the user confirmed they appear on screen. When automating, fill them through their own window (app_* tools by window_id).
NOT verified yet:
1. Beatbox needs the real microphone (HummingCapture.app / VoiceCapture.app, Swift, Mac only).
Automation tips: CLI login is checked with `claude auth status`. Background (app_*) clicks and keys don't reach the gfx panel; full-screen control works if REAPER stays in front (call open_application right before each batch; Safari kept taking the front). Type in short chunks with ~0.3 s pauses or characters get dropped (Shift may still be lost). Undo History rows only select on click; use Edit > Undo to step back.

## Real-voice accuracy (added 2026-11-28)
`eval/record_real.py` plays a melody (or names a drum pattern), records it through HummingCapture with the panel's count-in and metronome (env `AI_DAW_KEEP_RAW=1` keeps the raw take), and writes the answer key to `eval/real/`. `run_eval.sh` and `score.py` add a "Real voices" section (beatbox tolerance 120 ms, as people's timing wobbles). `--simulate` tests the pipeline without a mic; it was verified that way, and the synthetic table was unchanged. First real take (p1, real_hum_p1_0, 2026-11-28) is invalid; re-record it: the recorder counted each beat twice and stopped halfway (now stops by the clock and refuses takes under 90% length), the metronome played through the speakers (the recorder now warns), and the singer hummed an octave low (real hum scoring now moves the answer key by whole octaves to the singer's register).
Fixed 2026-11-28: HummingCapture crashed (force-unwrap of `roundedNotes.first!`) when a project key was set and no notes were detected; that also affected the panel's Hum Notes.
Fixed 2026-11-28: a beatbox hit 20 ms or more before the first downbeat after the count-in used to be dropped (panel too). `analyzeBeats` now accepts hits up to 80 ms early (less above ~300 BPM) and places them on beat 1. Tested at 90 and 160 BPM with and without loud click leak: no false hits; synthetic RESULTS.md unchanged. Not yet tried with a real mic.

## Remaining work for resume-readiness
Fix anything found above, record the demo (docs/DEMO_SCRIPT.md), run the 5-person beginner test (docs/USER_TEST.md), replace synthetic accuracy numbers with real-voice results, fill in the portfolio entry (claude.ai doc "AI DAW: Portfolio Entry (draft)").

## Notes
- Panel UI: black-and-green theme (colours in the `UI` table in assistant_panel.lua). It draws at Retina resolution (`gfx.ext_retina`); a wrapper near the top scales gfx calls, so layout code stays in points. User confirmed clicks, scroll bar and the recording view work at Retina resolution. Read the mouse and window size through `ui_mouse_x/ui_mouse_y/ui_size`, never `gfx.mouse_x`/`gfx.w` directly.
- Do not edit eval data or REAPER.app. Helpers are Swift, so rebuild with Rebuild_Helpers.command on a Mac.
