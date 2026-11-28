# Privacy notes

Plain answers to "what happens to my data?" for the AI Co-Producer.

## What stays on your computer

- **Hum and beatbox audio.** Recorded to a temporary file, analysed by `HummingCapture.app` on your Mac, then deleted. It is never uploaded. The one exception is the accuracy test script `eval/record_real.py`, which keeps its takes in `eval/real/` on purpose; use it only with people who agree, label them p1, p2 rather than by name, and delete their files if they ask. Only the detected notes or hits (times and loudness) are kept briefly in REAPER's resource folder.
- **Your project.** REAPER files are never sent anywhere. Claude only receives the short summary described below.
- **Insights log (optional, off by default).** `ai_usage_log.csv` in REAPER's resource folder. One line per feature use: time, feature name, a short detail such as an action name or a drum name. It never contains audio or the text you typed. Turn Insights off any time and delete the file to erase it.

## What is sent to Claude

When you send a typed or spoken request, or ask the Coach, `assistant.py` runs the Claude Code CLI you are signed in to. Its input is:

1. The text of your request.
2. A short summary: tempo, time signature, the project key if you set one, the note names on the selected track grouped by bar (capped at 40 notes), a one-line song-progress summary, detected chord names, and a learner level.

Nothing else from the project is included. How Anthropic handles that data follows the terms of your Claude account.

## Speech

Speak uses Apple's speech recognizer. When the Mac supports on-device recognition, the helper requires it, so audio stays on the Mac. If a Mac cannot do on-device recognition, the helper falls back to Apple's server-based recognizer, which sends audio to Apple. You can check support in System Settings under Keyboard > Dictation.

## Permissions

macOS asks for microphone and speech-recognition access the first time a helper app runs. The helper apps are built on your Mac by `build_helpers.sh` and signed ad hoc, so you can read every line of what they do.
