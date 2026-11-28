#!/usr/bin/env python3
"""Record real-voice test takes with a known right answer, for eval/RESULTS.md.

The synthetic takes in eval/data prove the analyser works on a model singer. This script
measures it on real people: it tells the singer exactly what to perform (a melody it plays
first, or a drum pattern), records them with the same HummingCapture helper the panel uses
(same count-in, same metronome), and saves the intended performance as the answer key.

So the score is end to end: "did the notes in REAPER match what the person meant to hum?"
It includes the singer's own pitch and timing mistakes, which is what a beginner would see.

Run from the project folder, with headphones on (the metronome must not reach the mic):
    python3 eval/record_real.py hum --singer p1               # next melody for singer p1
    python3 eval/record_real.py beatbox --singer p1 --sound kick
    python3 eval/record_real.py list                           # what has been recorded
Then score everything:   bash eval/run_eval.sh

Options: --shift N moves the melody N semitones (use -12 or +12 if it is too low or high).
--simulate makes a synthetic take instead of using the mic (for testing this script).

Takes are saved in eval/real/ (8 kHz raw audio + answer key). They are voice recordings:
only record people who agreed, use ids like p1 rather than names, and delete a person's
takes if they ask (see docs/PRIVACY.md).
"""
import argparse
import json
import math
import os
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
REAL = os.path.join(HERE, "real")
MANIFEST = os.path.join(REAL, "manifest.tsv")
HELPER = os.path.join(HERE, "..", "HummingCapture.app", "Contents", "MacOS", "HummingCapture")

BPM = 90
BEAT = 60.0 / BPM
BEATS_PER_BAR = 4
NOTE_BEATS = 2            # each hummed note lasts two clicks: easy to follow, clear to score
NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

# (tonic pitch class, minor?, scale degrees from the tonic in semitones). Eight notes each,
# sitting around G3 to G4 so most voices can hum them; --shift moves them.
MELODIES = [
    (0, False, [0, 2, 4, 5, 7, 5, 4, 2]),       # C major: up and back
    (7, False, [0, 4, 2, 5, 4, 2, -1, 0]),      # G major: small leaps
    (9, True, [0, 3, 2, 0, 3, 5, 7, 3]),        # A minor
    (2, False, [0, 2, 4, 2, 0, -3, -1, 0]),     # D major: dips below the tonic
    (4, True, [0, 2, 3, 7, 5, 3, 2, 0]),        # E minor
    (5, False, [0, 4, 7, 4, 5, 2, 4, 0]),       # F major: arpeggio
]

# Drum patterns over two bars, as positions in beats after the count-in.
PATTERNS = {
    "kick": [b for b in range(8)],                     # every beat
    "snare": [1, 3, 5, 7],                             # beats 2 and 4
    "hat": [b * 0.5 for b in range(16)],               # eighth notes
}
PATTERN_BEATS = 8


def melody_notes(index, shift):
    tonic, minor, degrees = MELODIES[index % len(MELODIES)]
    base = 60 + tonic if tonic <= 7 else 48 + tonic      # keep the tonic between G3 and G4
    notes = []
    for i, degree in enumerate(degrees):
        start = i * NOTE_BEATS * BEAT
        notes.append({"start": round(start, 3), "end": round(start + NOTE_BEATS * BEAT - 0.15, 3),
                      "pitch": base + degree + shift})
    return tonic, minor, notes


def write_wav(path, samples, rate=44100):
    with wave.open(path, "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(rate)
        handle.writeframes(struct.pack("<%dh" % len(samples),
                                       *[max(-32767, min(32767, int(s * 32767))) for s in samples]))


def play_reference(notes):
    """Play the melody as soft tones so the singer knows what to hum."""
    rate, samples = 44100, []
    for note in notes:
        freq = 440.0 * 2 ** ((note["pitch"] - 69) / 12)
        length = int(0.55 * rate)
        for n in range(length):
            t = n / rate
            env = min(1.0, t / 0.02) * min(1.0, (length - n) / (0.08 * rate))
            samples.append(0.25 * env * (math.sin(2 * math.pi * freq * t) + 0.3 * math.sin(4 * math.pi * freq * t)))
        samples.extend([0.0] * int(0.12 * rate))
    path = os.path.join(tempfile.mkdtemp(), "reference.wav")
    write_wav(path, samples)
    subprocess.run(["afplay", path], check=False)
    shutil.rmtree(os.path.dirname(path), ignore_errors=True)


def record_with_helper(raw_path, beatbox, tonic, minor, total_beats):
    """Run the panel's own helper: count-in bar, metronome, then stop after total_beats."""
    if not os.access(HELPER, os.X_OK):
        sys.exit("HummingCapture.app is missing. Build it first:  bash build_helpers.sh")
    work = tempfile.mkdtemp()
    result, status, stop = (os.path.join(work, name) for name in ("result.json", "status.txt", "stop"))
    args = [HELPER, raw_path, result, status, stop, "%.6f" % BEAT, str(BEATS_PER_BAR), "1",
            str(tonic if tonic is not None else -1), "minor" if minor else "major"]
    if beatbox:
        args.append("beatbox")
    env = dict(os.environ, AI_DAW_KEEP_RAW="1")
    process = subprocess.Popen(args, env=env)
    # Stop by the clock, one spare beat after the last note, measured from the moment the
    # helper reports the first beat. (Counting status changes was unreliable: a read can
    # land mid-update, which counted beats twice and cut takes off halfway.)
    last, go_time, deadline = "", None, time.time() + 60 + total_beats * BEAT
    try:
        while process.poll() is None and time.time() < deadline:
            try:
                with open(status) as handle:
                    text = handle.read().strip()
            except OSError:
                text = ""
            if text and text != last:
                last = text
                if text.startswith("countdown"):
                    print("  count-in:", text.split("\n")[-1], flush=True)
                elif text.startswith("listening") and go_time is None:
                    go_time = time.time()
                    print("  go!", flush=True)
                elif text.startswith("error"):
                    print("  helper:", text.replace("\n", " "))
            if go_time is not None and time.time() - go_time >= (total_beats + 1) * BEAT:
                if not os.path.exists(stop):
                    open(stop, "w").close()
            time.sleep(0.005)
        if process.poll() is None:
            open(stop, "w").close()
        process.wait(timeout=30)
    finally:
        if process.poll() is None:
            process.kill()
        shutil.rmtree(work, ignore_errors=True)
    if not os.path.exists(raw_path) or os.path.getsize(raw_path) < 640:
        sys.exit("No audio was recorded. Check microphone access for Terminal in System Settings.")
    seconds = os.path.getsize(raw_path) / 2 / 8000.0
    expected = total_beats * BEAT + (BEATS_PER_BAR * BEAT if beatbox else 0)
    if seconds < expected * 0.9:
        os.remove(raw_path)
        sys.exit("The take was cut short (%.1f s of %.1f s), so it was not saved. Please try again." % (seconds, expected))


def output_is_speakers():
    """True when sound plays through the Mac's own speakers, so the click would reach the mic."""
    try:
        text = subprocess.run(["system_profiler", "SPAudioDataType"], capture_output=True,
                              text=True, timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    device = ""
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.endswith(":") and not stripped.startswith(("Audio", "Devices")):
            device = stripped
        if "Default Output Device: Yes" in stripped:
            return "Speakers" in device
    return False


def simulate(raw_path, truth):
    """A synthetic stand-in for the mic, so the whole pipeline can be tested without a singer."""
    sys.path.insert(0, HERE)
    import make_data
    rng = random.Random(raw_path + str(time.time_ns()))
    if truth["mode"] == "hum":
        notes = truth["notes"]
        samples = make_data.synth_voice(notes, 30, 0, rng, notes[-1]["end"] + 0.6)
    else:
        lead = BEATS_PER_BAR * BEAT
        samples = [rng.gauss(0, 0.004) for _ in range(int((lead + PATTERN_BEATS * BEAT + 0.6) * make_data.RATE))]
        for hit in truth["hits"]:
            sound = make_data.drum_sound(truth["kind"], rng, 0.8)
            base = int((lead + hit["time"] + rng.uniform(-0.02, 0.02)) * make_data.RATE)
            for i, v in enumerate(sound):
                if 0 <= base + i < len(samples):
                    samples[base + i] += v
    make_data.write_raw(raw_path, samples)


def next_case(prefix):
    os.makedirs(REAL, exist_ok=True)
    taken = {name.split(".")[0] for name in os.listdir(REAL)}
    n = 0
    while "%s_%d" % (prefix, n) in taken:
        n += 1
    return "%s_%d" % (prefix, n), n


def add_manifest(rows):
    with open(MANIFEST, "a") as handle:
        for row in rows:
            handle.write("\t".join(row) + "\n")


def record_hum(singer, shift, simulated):
    case, n = next_case("real_hum_%s" % singer)
    tonic, minor, notes = melody_notes(n, shift)
    key = "%s %s" % (NAMES[tonic], "minor" if minor else "major")
    print("\nTake %s: melody %d in %s, %d notes, %d BPM." % (case, n % len(MELODIES) + 1, key, len(notes), BPM))
    truth = {"mode": "hum", "level": "real", "singer": singer, "tonic": tonic, "minor": minor,
             "bpm": BPM, "shift": shift, "notes": notes}
    raw = os.path.join(REAL, case + ".raw")
    if simulated:
        simulate(raw, truth)
    else:
        input("Press Enter to hear the melody.")
        play_reference(notes)
        while input("Hear it again? [y/N] ").strip().lower() == "y":
            play_reference(notes)
        input("After 4 count-in clicks, hum it back: one note every 2 clicks, in whatever octave is\n"
              "comfortable for you. Press Enter to start.")
        record_with_helper(raw, False, tonic, minor, len(notes) * NOTE_BEATS)
    with open(os.path.join(REAL, case + ".truth.json"), "w") as handle:
        json.dump(truth, handle)
    key_args = "%d %s" % (tonic, "minor" if minor else "major")
    add_manifest([(case, "hum", case + ".raw", "semitone", "0 -1 major"),
                  (case, "hum", case + ".raw", "autokey", "1 -1 major"),
                  (case, "hum", case + ".raw", "setkey", "1 " + key_args)])
    print("Saved %s." % case)


def record_beatbox(singer, sound, simulated):
    case, _ = next_case("real_beat_%s_%s" % (singer, sound))
    hits = [{"time": round(b * BEAT, 4)} for b in PATTERNS[sound]]
    describe = {"kick": "a kick on every click", "snare": "a snare on clicks 2 and 4",
                "hat": "a hi-hat on every click and halfway between"}[sound]
    print("\nTake %s: %s for 2 bars at %d BPM (%d hits)." % (case, describe, BPM, len(hits)))
    truth = {"mode": "beatbox", "kind": sound, "singer": singer, "bpm": BPM, "leak": "real", "hits": hits}
    raw = os.path.join(REAL, case + ".raw")
    if simulated:
        simulate(raw, truth)
    else:
        input("After 4 count-in clicks, beatbox %s. Press Enter to start." % describe)
        record_with_helper(raw, True, None, False, PATTERN_BEATS)
    with open(os.path.join(REAL, case + ".truth.json"), "w") as handle:
        json.dump(truth, handle)
    add_manifest([(case, "beatbox", case + ".raw", "default",
                   "%.6f %.6f %d" % (BEAT, BEATS_PER_BAR * BEAT, BEATS_PER_BAR))])
    print("Saved %s." % case)


def list_takes():
    if not os.path.isdir(REAL):
        print("No real takes yet.")
        return
    counts = {}
    for name in sorted(os.listdir(REAL)):
        if name.endswith(".truth.json"):
            truth = json.load(open(os.path.join(REAL, name)))
            label = (truth["singer"], "hum" if truth["mode"] == "hum" else truth["kind"])
            counts[label] = counts.get(label, 0) + 1
    for (singer, kind), count in sorted(counts.items()):
        print("%-6s %-6s %d take(s)" % (singer, kind, count))


def main():
    parser = argparse.ArgumentParser(description="Record real-voice test takes for the accuracy table.")
    parser.add_argument("mode", choices=["hum", "beatbox", "list"])
    parser.add_argument("--singer", default="p1", help="an id such as p1, never a name")
    parser.add_argument("--sound", choices=sorted(PATTERNS), default="kick")
    parser.add_argument("--shift", type=int, default=0, help="semitones to move the melody (e.g. -12)")
    parser.add_argument("--takes", type=int, default=1, help="how many takes to record in a row")
    parser.add_argument("--simulate", action="store_true", help="synthetic take instead of the mic (testing)")
    args = parser.parse_args()
    if args.mode == "list":
        list_takes()
        return
    if not args.singer.replace("_", "").isalnum():
        sys.exit("Use a short id such as p1 for --singer.")
    if not args.simulate and output_is_speakers():
        print("Sound is playing through the Mac's speakers, so the metronome will leak into the mic.")
        if input("Plug in headphones first. Continue anyway? [y/N] ").strip().lower() != "y":
            return
    for _ in range(args.takes):
        if args.mode == "hum":
            record_hum(args.singer, args.shift, args.simulate)
        else:
            record_beatbox(args.singer, args.sound, args.simulate)
    print("\nScore all takes with:  bash eval/run_eval.sh")


if __name__ == "__main__":
    main()
