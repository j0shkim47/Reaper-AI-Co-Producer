# Accuracy results

Measured by running the real HummingCapture analysis code on synthetic recordings with a
known right answer (`eval/make_data.py`). The synthetic singer is off-pitch on purpose.

## Humming: notes with the right pitch

A note counts as correct when a detected note overlaps it by at least half and has the same pitch.

| Singer | Method | Correct notes | Recall | Precision | Extra notes |
|---|---|---|---|---|---|
| mild (±25 cents) | Round to nearest semitone only | 59 / 64 | 92% | 92% | 0 |
| mild (±25 cents) | + auto-detected key snapping | 61 / 64 | 95% | 95% | 0 |
| mild (±25 cents) | + key set by the user | 63 / 64 | 98% | 98% | 0 |
| medium (±40 cents) | Round to nearest semitone only | 52 / 64 | 81% | 81% | 0 |
| medium (±40 cents) | + auto-detected key snapping | 57 / 64 | 89% | 89% | 0 |
| medium (±40 cents) | + key set by the user | 61 / 64 | 95% | 95% | 0 |
| harsh (±55 cents) | Round to nearest semitone only | 40 / 64 | 62% | 62% | 0 |
| harsh (±55 cents) | + auto-detected key snapping | 44 / 64 | 69% | 69% | 0 |
| harsh (±55 cents) | + key set by the user | 53 / 64 | 83% | 83% | 0 |

## Beatbox: drum hits found

A hit is found when a detection lands within 35 ms of the real hit. ‘Loud leak’ means the metronome
click reaches the mic nearly as loudly as the beatboxing.

| Metronome leak | Sound | Hits found | Recall | Precision | Median timing error |
|---|---|---|---|---|---|
| none (headphones) | kick | 45 / 45 | 100% | 100% | 1.2 ms |
| none (headphones) | snare | 24 / 24 | 100% | 100% | 1.0 ms |
| none (headphones) | hat | 77 / 77 | 100% | 100% | 1.1 ms |
| realistic | kick | 49 / 49 | 100% | 100% | 1.0 ms |
| realistic | snare | 25 / 25 | 100% | 100% | 1.2 ms |
| realistic | hat | 74 / 74 | 100% | 100% | 1.3 ms |
| loud | kick | 54 / 54 | 100% | 100% | 1.2 ms |
| loud | snare | 23 / 26 | 88% | 100% | 1.4 ms |
| loud | hat | 73 / 82 | 89% | 100% | 1.2 ms |

