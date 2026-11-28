#!/bin/bash
# Runs the REAL HummingCapture analysis on every synthetic recording (and any real-voice
# takes in eval/real from record_real.py), then scores it.
# Needs HummingCapture.app (build it first with build_helpers.sh).
cd "$(dirname "$0")"
BIN="../HummingCapture.app/Contents/MacOS/HummingCapture"
if [ ! -x "$BIN" ]; then
    echo "Build the helper first:  bash ../build_helpers.sh"
    exit 1
fi
[ -f data/manifest.tsv ] || python3 make_data.py
mkdir -p data/out
count=0
while IFS=$'\t' read -r id mode raw config args; do
    "$BIN" --eval "$mode" "data/$raw" "data/out/$id.$config.json" $args
    count=$((count + 1))
done < data/manifest.tsv
# Real-voice takes recorded with record_real.py, if there are any.
if [ -f real/manifest.tsv ]; then
    mkdir -p real/out
    while IFS=$'\t' read -r id mode raw config args; do
        "$BIN" --eval "$mode" "real/$raw" "real/out/$id.$config.json" $args
        count=$((count + 1))
    done < real/manifest.tsv
fi
echo "Analysed $count recordings."
python3 score.py
