# Beginner user test (5 people)

Question: **can someone with no music background make a short beat plus melody in 20 minutes, and does the Coach help?**

## Who
5 people who say they cannot make music: no instrument training, no DAW experience. Avoid friends who produce.

## Setup (before each session, 5 minutes)
- Fresh REAPER project, panel docked, Insights turned ON (the log records timestamps and failures automatically).
- Headphones on the participant. A quiet room.
- Do not demo features. Read the task cards aloud and say nothing else unless they are stuck for more than 2 minutes.

## Task cards (read one at a time)
1. "Make a drum beat that you like."
2. "Add a melody. Hum something."
3. "Add chords that go with your melody."
4. "Change one thing you don't like."
5. "Tell me what you would do next to finish the song."

## Measure
| Measure | How |
|---|---|
| Time to first beat | My Stats shows minutes from opening the panel to the first beat. Cross-check with a stopwatch. |
| Tasks finished without help | Observer tally, 0 to 5. |
| Where they got stuck | Observer notes. The Insights summary lists the most common failure. |
| Did they understand the Coach | After task 5 ask: "In your own words, why did it suggest that?" Note whether the answer is right. |
| Felt it was their music | 1 to 5: "How much of this song feels like yours?" (the design goal is a 4 or 5). |
| Ease | 1 to 5: "How easy was this?" |

## Results (fill in)
| Person | First beat (min) | Tasks done | Stuck on | Coach understood | "Feels mine" | Ease |
|---|---|---|---|---|---|---|
| 1 | | | | | | |
| 2 | | | | | | |
| 3 | | | | | | |
| 4 | | | | | | |
| 5 | | | | | | |
| Average | | | | | | |

## Optional: real-voice accuracy (5 extra minutes, only with consent)
After task 5, ask if they will record a few test takes for the accuracy table. With headphones on:
`python3 eval/record_real.py hum --singer p1 --takes 2` (use `--shift -12` or `12` if the melody is out of their range), then
`python3 eval/record_real.py beatbox --singer p1 --sound kick` (and `snare`, `hat`). Afterwards run `bash eval/run_eval.sh`.

## After the study
- Fix the top 3 stuck points and re-run with 2 new people to see if they improved.
- Put the averages in the README (a line like "5 non-musicians reached a first beat in a median of X minutes") and keep this file as the evidence.
- Ask for permission before quoting anyone, and do not record their voice without consent.
