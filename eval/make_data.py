#!/usr/bin/env python3
"""Create synthetic test recordings for the hum and beatbox analysers.

Why synthetic? Because then the right answer is known exactly, so accuracy can be
measured instead of guessed. The singer model is deliberately imperfect: every note is
a little sharp or flat, there is vibrato, many notes start with a scoop, and the whole
performance can be off-pitch. Beatbox takes include metronome leakage into the mic.

Pure Python (no numpy). Run from the project folder:   python3 eval/make_data.py
Writes eval/data/*.raw (8 kHz, 16-bit little-endian mono, like the helper app records),
eval/data/*.truth.json and eval/data/manifest.tsv.
"""
import json
import math
import os
import random
import struct
import zlib

RATE = 8000
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "data")

MAJOR = [0, 2, 4, 5, 7, 9, 11]
MINOR = [0, 2, 3, 5, 7, 8, 10]


def write_raw(path, samples):
    clipped = [max(-32767, min(32767, int(round(s * 32767)))) for s in samples]
    with open(path, "wb") as handle:
        handle.write(struct.pack("<%dh" % len(clipped), *clipped))


# --------------------------------------------------------------------------- hum
def make_melody(rng):
    tonic = rng.choice([0, 2, 5, 7, 9])
    minor = rng.random() < 0.4
    scale = [(tonic + step) % 12 for step in (MINOR if minor else MAJOR)]
    pool = []
    for octave in (4, 5):               # MIDI 48..83 region, singable around 55..72
        for pc in scale:
            midi = 12 * octave + pc
            if 55 <= midi <= 72:
                pool.append(midi)
    pool.sort()
    index = rng.randrange(len(pool))
    notes, time = [], 0.4
    for _ in range(8):
        duration = rng.uniform(0.35, 0.8)
        notes.append({"start": round(time, 3), "end": round(time + duration, 3), "pitch": pool[index]})
        time += duration + rng.uniform(0.14, 0.28)
        index = max(0, min(len(pool) - 1, index + rng.choice([-2, -1, -1, 1, 1, 2])))
        # no repeated notes: they are ambiguous without a gap, which is fine, but keep it simple
        if notes and pool[index] == notes[-1]["pitch"]:
            index = min(len(pool) - 1, index + 1) if index < len(pool) - 1 else index - 1
    return tonic, minor, notes


def synth_voice(notes, sigma_cents, global_offset, rng, total):
    samples = [0.0] * int(total * RATE)
    for note in notes:
        detune = rng.gauss(0, sigma_cents) + global_offset
        scoop = rng.random() < 0.5
        start, end = int(note["start"] * RATE), int(note["end"] * RATE)
        phase = 0.0
        vib_phase = rng.uniform(0, 6.28)
        for n in range(start, min(end, len(samples))):
            t = (n - start) / RATE
            cents = detune + 20 * math.sin(2 * math.pi * 5.5 * t + vib_phase)
            if scoop and t < 0.08:
                cents -= 100 * (1 - t / 0.08)
            frequency = 440.0 * 2 ** ((note["pitch"] - 69 + cents / 100.0) / 12)
            phase += 2 * math.pi * frequency / RATE
            tone = 0.0
            for harmonic, weight in enumerate((1.0, 0.6, 0.4, 0.25, 0.15, 0.1), start=1):
                tone += weight * math.sin(harmonic * phase)
            attack = min(1.0, t / 0.03)
            release = min(1.0, (end - n) / (0.06 * RATE))
            samples[n] += 0.14 * tone * attack * release
    noise = random.Random(rng.random())
    return [s + noise.gauss(0, 0.003) for s in samples]


def make_hum_files(manifest):
    levels = {"mild": 25, "medium": 40, "harsh": 55}
    for name, sigma in levels.items():
        for index in range(8):
            rng = random.Random(1000 * sigma + index)
            tonic, minor, notes = make_melody(rng)
            offset = rng.uniform(-30, 30)
            total = notes[-1]["end"] + 0.5
            samples = synth_voice(notes, sigma, offset, rng, total)
            case = "hum_%s_%d" % (name, index)
            write_raw(os.path.join(DATA, case + ".raw"), samples)
            with open(os.path.join(DATA, case + ".truth.json"), "w") as handle:
                json.dump({"mode": "hum", "level": name, "tonic": tonic, "minor": minor, "notes": notes}, handle)
            key_args = "%d %s" % (tonic, "minor" if minor else "major")
            manifest.append((case, "hum", case + ".raw", "semitone", "0 -1 major"))
            manifest.append((case, "hum", case + ".raw", "autokey", "1 -1 major"))
            manifest.append((case, "hum", case + ".raw", "setkey", "1 " + key_args))


# --------------------------------------------------------------------------- beatbox
def drum_sound(kind, rng, strength):
    length = {"kick": 0.14, "snare": 0.11, "hat": 0.05}[kind]
    n = int(length * RATE)
    out = []
    for i in range(n):
        t = i / RATE
        if kind == "kick":
            # pitch sweeps from about 100 Hz down to 45 Hz
            value = math.sin(2 * math.pi * (45 * t + (55 / 25) * (1 - math.exp(-25 * t)))) * math.exp(-t * 30)
        elif kind == "snare":
            value = rng.gauss(0, 1) * math.exp(-t * 35)
        else:
            value = (rng.gauss(0, 1) - rng.gauss(0, 1)) * math.exp(-t * 90)
        out.append(value)
    peak = max(abs(v) for v in out) or 1.0
    return [v / peak * 0.5 * strength for v in out]


def make_beatbox_files(manifest):
    for kind in ("kick", "snare", "hat"):
        for bpm in (90, 120, 140):
            for leak_name, leak in (("noleak", 0.0), ("leak", 0.05), ("loudleak", 0.2)):
                rng = random.Random(zlib.crc32(('%s%d%s' % (kind, bpm, leak_name)).encode()))
                beat = 60.0 / bpm
                step = beat / 4 if kind != "hat" else beat / 4
                lead = 4 * beat                              # the count-in bar (you are quiet)
                steps = 32
                density = {"kick": 0.4, "snare": 0.25, "hat": 0.8}[kind]
                hits = []
                for s in range(steps):
                    # always hit on the beat now and then, so on-click hits are tested too
                    if s % 4 == 0 and kind == "kick":
                        chance = 0.9
                    else:
                        chance = density
                    if rng.random() < chance:
                        jitter = rng.uniform(-0.012, 0.012) if s else 0.0
                        hits.append({"time": round(max(0.0, s * step + jitter), 4), "strength": rng.uniform(0.55, 1.0)})
                total = lead + steps * step + 0.6
                samples = [rng.gauss(0, 0.004) for _ in range(int(total * RATE))]
                for hit in hits:
                    sound = drum_sound(kind, rng, hit["strength"])
                    base = int((lead + hit["time"]) * RATE)
                    for i, v in enumerate(sound):
                        if base + i < len(samples):
                            samples[base + i] += v
                if leak > 0:
                    click, k = 0.0, 0
                    while click < total - 0.05:
                        base = int((click + 0.012) * RATE)         # the click reaches the mic a few ms late
                        gain = leak * (1.0 if k % 4 == 0 else 0.7)
                        for i in range(int(0.04 * RATE)):
                            t = i / RATE
                            if base + i < len(samples):
                                samples[base + i] += gain * math.sin(2 * math.pi * 1500 * t) * math.exp(-t * 110)
                        click += beat
                        k += 1
                case = "beat_%s_%d_%s" % (kind, bpm, leak_name)
                write_raw(os.path.join(DATA, case + ".raw"), samples)
                with open(os.path.join(DATA, case + ".truth.json"), "w") as handle:
                    json.dump({"mode": "beatbox", "kind": kind, "bpm": bpm, "leak": leak_name, "hits": hits}, handle)
                clicked = leak > 0
                manifest.append((case, "beatbox", case + ".raw", "default",
                                 "%.6f %.6f 4" % (beat if clicked else 0.0, lead)))


def main():
    os.makedirs(os.path.join(DATA, "out"), exist_ok=True)
    manifest = []
    make_hum_files(manifest)
    make_beatbox_files(manifest)
    with open(os.path.join(DATA, "manifest.tsv"), "w") as handle:
        for row in manifest:
            handle.write("\t".join(row) + "\n")
    print("wrote %d recordings and %d analysis jobs to %s" % (len(set(r[0] for r in manifest)), len(manifest), DATA))


if __name__ == "__main__":
    main()
