#!/bin/bash
# Rebuilds the voice and humming helper apps used by assistant_panel.lua.
# Run from Terminal:  bash ~/Desktop/"Reaper Project"/build_helpers.sh
set -e
cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "Swift compiler not found. Install Apple's Command Line Tools first:"
    echo "    xcode-select --install"
    echo "then run this script again."
    exit 1
fi

build() {
    local name="$1"
    local app="$name.app"
    echo "Building $app ..."
    # Build and sign outside the Desktop: iCloud sync keeps tagging bundles here
    # with Finder info, which codesign rejects.
    local tmp
    tmp="$(mktemp -d)"
    mkdir -p "$tmp/$app/Contents/MacOS"
    cp "$name/Info.plist" "$tmp/$app/Contents/Info.plist"
    swiftc -O -o "$tmp/$app/Contents/MacOS/$name" "$name/$name.swift"
    codesign --force --sign - "$tmp/$app"
    rm -rf "$app"
    cp -R "$tmp/$app" "$app"
    rm -rf "$tmp"
    echo "  done."
}

build VoiceCapture
build HummingCapture
echo
echo "All set. Restart the AI panel in REAPER. macOS may ask for microphone /"
echo "speech permission again the first time, because the apps were rebuilt."
