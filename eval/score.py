#!/usr/bin/env python3
"""Score the analyser output against the known truth and write eval/RESULTS.md.

Run after run_eval.command has produced eval/data/out/*.json:
    python3 eval/score.py
"""
import glob
import json
import os
import statistics
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "data")
OUT = os.path.join(DATA, "out")
REAL = os.path.join(HERE, "real")            # real-voice takes from eval/record_real.py
REAL_OUT = os.path.join(REAL, "out")
# A real person's timing wobbles, so a real hit counts if it lands within 120 ms of the
# intended beat (still less than half of the shortest gap, an eighth note at 90 BPM).
REAL_TOLERANCE = 0.120


def load(path):
    with open(path) as handle:
        return json.load(handle)


def score_hum(truth_notes, found):
    """A truth note is right if a found note has the same pitch and overlaps it by at least half."""
    matched_found = set()
    correct = 0
    right_time = 0
    for t in truth_notes:
        t_len = t["end"] - t["start"]
        best = None
        for index, f in enumerate(found):
            overlap = min(t["end"], f["end"]) - max(t["start"], f["start"])
            if overlap >= 0.5 * t_len and index not in matched_found:
                best = index
                if f["pitch"] == t["pitch"]:
                    break
        if best is not None:
            matched_found.add(best)
            right_time += 1
            if found[best]["pitch"] == t["pitch"]:
                correct += 1
    return correct, len(truth_notes), len(found), right_time


def score_beats(truth_hits, found, tolerance=0.035):
    used = set()
    hit, errors = 0, []
    for t in truth_hits:
        best, best_err = None, None
        for index, f in enumerate(found):
            err = abs(f["start"] - t["time"])
            if err <= tolerance and index not in used and (best_err is None or err < best_err):
                best, best_err = index, err
        if best is not None:
            used.add(best)
            hit += 1
            errors.append(best_err * 1000)
    return hit, len(truth_hits), len(found), errors


def in_singers_octave(truth_notes, outs):
    """Real people hum the melody in whatever octave suits their voice (often one lower than
    the reference). Move the answer key by whole octaves to the singer's register, judged from
    the median pitch they produced, so an octave choice is not scored as every note wrong."""
    found = [n["pitch"] for path in outs for n in load(path).get("notes", [])]
    if not found:
        return truth_notes
    gap = statistics.median(found) - statistics.median(n["pitch"] for n in truth_notes)
    octaves = max(-2, min(2, int(round(gap / 12.0))))
    return [dict(n, pitch=n["pitch"] + 12 * octaves) for n in truth_notes]


def collect(data_dir, out_dir, tolerance):
    hum = defaultdict(lambda: [0, 0, 0, 0])          # (level, config) -> correct, truth, found, timed
    beat = defaultdict(lambda: [0, 0, 0, []])        # (leak, kind) -> hit, truth, found, errors
    singers = defaultdict(set)                       # mode -> singer ids (real takes only)
    takes = defaultdict(int)
    for truth_path in sorted(glob.glob(os.path.join(data_dir, "*.truth.json"))):
        case = os.path.basename(truth_path).replace(".truth.json", "")
        truth = load(truth_path)
        outs = sorted(glob.glob(os.path.join(out_dir, case + ".*.json")))
        if outs and "singer" in truth:
            singers[truth["mode"]].add(truth["singer"])
            takes[truth["mode"]] += 1
            if truth["mode"] == "hum":
                truth = dict(truth, notes=in_singers_octave(truth["notes"], outs))
        for out_path in outs:
            config = os.path.basename(out_path)[len(case) + 1:-5]
            found = load(out_path).get("notes", [])
            if truth["mode"] == "hum":
                c, n, f, timed = score_hum(truth["notes"], found)
                row = hum[(truth["level"], config)]
                row[0] += c; row[1] += n; row[2] += f; row[3] += timed
            else:
                h, n, f, errs = score_beats(truth["hits"], found, tolerance)
                row = beat[(truth["leak"], truth["kind"])]
                row[0] += h; row[1] += n; row[2] += f; row[3].extend(errs)
    return hum, beat, singers, takes


def real_section(hum, beat, singers, takes):
    lines = ["## Real voices", "",
             "Recorded with `eval/record_real.py`: each person hears a melody (or is given a drum pattern),",
             "then performs it with the panel's own count-in and metronome, wearing headphones. The answer",
             "key is what they were asked to perform, so these numbers include their own pitch and timing",
             "mistakes: it is what a beginner would see in REAPER. Humming in a different octave from the",
             "reference (common for lower voices) is not counted as wrong; the answer key moves by whole octaves.", ""]
    names = {"semitone": "Round to nearest semitone only", "autokey": "+ auto-detected key snapping",
             "setkey": "+ key set by the user"}
    if hum:
        lines += ["Humming: %d take(s) from %d person/people. A note is correct under the same rule as above." % (
                      takes["hum"], len(singers["hum"])), "",
                  "| Method | Correct notes | Recall | Precision | Extra notes |", "|---|---|---|---|---|"]
        for config in ("semitone", "autokey", "setkey"):
            row = hum.get(("real", config))
            if not row:
                continue
            c, n, f, timed = row
            lines.append("| %s | %d / %d | %.0f%% | %.0f%% | %d |" % (
                names[config], c, n, 100 * c / n if n else 0, 100 * c / f if f else 0, max(0, f - timed)))
        lines.append("")
    if beat:
        lines += ["Beatbox: %d take(s) from %d person/people. A hit is found when a detection lands within" % (
                      takes["beatbox"], len(singers["beatbox"])),
                  "%d ms of the intended beat. Timing error here is mostly the person, not the analyser." % (
                      REAL_TOLERANCE * 1000), "",
                  "| Sound | Hits found | Recall | Precision | Median timing error |", "|---|---|---|---|---|"]
        for kind in ("kick", "snare", "hat"):
            row = beat.get(("real", kind))
            if not row:
                continue
            h, n, f, errs = row
            lines.append("| %s | %d / %d | %.0f%% | %.0f%% | %s |" % (
                kind, h, n, 100 * h / n if n else 0, 100 * h / f if f else 0,
                ("%.0f ms" % statistics.median(errs)) if errs else "n/a"))
        lines.append("")
    return lines


def main():
    hum, beat, _, _ = collect(DATA, OUT, 0.035)
    real_hum, real_beat, singers, takes = collect(REAL, REAL_OUT, REAL_TOLERANCE)

    lines = ["# Accuracy results", "",
             "Measured by running the real HummingCapture analysis code on synthetic recordings with a",
             "known right answer (`eval/make_data.py`). The synthetic singer is off-pitch on purpose.", ""]
    if hum:
        lines += ["## Humming: notes with the right pitch", "",
                  "A note counts as correct when a detected note overlaps it by at least half and has the same pitch.", "",
                  "| Singer | Method | Correct notes | Recall | Precision | Extra notes |",
                  "|---|---|---|---|---|---|"]
        names = {"semitone": "Round to nearest semitone only", "autokey": "+ auto-detected key snapping",
                 "setkey": "+ key set by the user"}
        for level in ("mild", "medium", "harsh"):
            for config in ("semitone", "autokey", "setkey"):
                row = hum.get((level, config))
                if not row:
                    continue
                c, n, f, _ = row
                precision = c / f if f else 0
                lines.append("| %s (±%s cents) | %s | %d / %d | %.0f%% | %.0f%% | %d |" % (
                    level, {"mild": 25, "medium": 40, "harsh": 55}[level], names[config], c, n,
                    100 * c / n if n else 0, 100 * precision, max(0, f - row[3])))
        lines.append("")
    if beat:
        lines += ["## Beatbox: drum hits found", "",
                  "A hit is found when a detection lands within 35 ms of the real hit. ‘Loud leak’ means the metronome",
                  "click reaches the mic nearly as loudly as the beatboxing.", "",
                  "| Metronome leak | Sound | Hits found | Recall | Precision | Median timing error |",
                  "|---|---|---|---|---|---|"]
        for leak in ("noleak", "leak", "loudleak"):
            for kind in ("kick", "snare", "hat"):
                row = beat.get((leak, kind))
                if not row:
                    continue
                h, n, f, errs = row
                lines.append("| %s | %s | %d / %d | %.0f%% | %.0f%% | %s |" % (
                    {"noleak": "none (headphones)", "leak": "realistic", "loudleak": "loud"}[leak], kind, h, n,
                    100 * h / n if n else 0, 100 * h / f if f else 0,
                    ("%.1f ms" % statistics.median(errs)) if errs else "n/a"))
        lines.append("")
    if real_hum or real_beat:
        lines += real_section(real_hum, real_beat, singers, takes)
    if not hum and not beat and not real_hum and not real_beat:
        lines.append("No results found. Run eval/run_eval.sh first.")
    text = "\n".join(lines) + "\n"
    with open(os.path.join(HERE, "RESULTS.md"), "w") as handle:
        handle.write(text)
    print(text)


if __name__ == "__main__":
    main()
