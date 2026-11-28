#!/bin/bash
# One-time setup for the AI Co-Producer: checks the tools it needs and builds the helper apps.
# Double-click this file in Finder (or run:  bash setup.command).
cd "$(dirname "$0")"

ok=1
echo "Checking your Mac..."

if command -v python3 >/dev/null 2>&1; then
    echo "  [ok] python3 found"
else
    echo "  [missing] python3. Install the Xcode Command Line Tools:  xcode-select --install"
    ok=0
fi

if command -v claude >/dev/null 2>&1 || [ -x "$HOME/.local/bin/claude" ] || [ -x "$HOME/.claude/local/claude" ]; then
    echo "  [ok] Claude Code found"
else
    echo "  [missing] Claude Code. Install it from https://docs.claude.com/en/docs/claude-code/overview"
    echo "            then run 'claude' once in Terminal to sign in."
    ok=0
fi

if command -v swiftc >/dev/null 2>&1; then
    echo "  [ok] Swift compiler found"
else
    echo "  [missing] Swift compiler. Run:  xcode-select --install   (then run this setup again)"
    ok=0
fi

if [ -d "/Applications/REAPER.app" ] || [ -d "$HOME/Applications/REAPER.app" ] || [ -d "REAPER.app" ]; then
    echo "  [ok] REAPER found"
else
    echo "  [note] REAPER.app not found in the usual places. Install it from https://www.reaper.fm/"
fi

if [ "$ok" -ne 1 ]; then
    echo
    echo "Fix the missing items above, then run this setup again."
    exit 1
fi

echo
echo "Building the helper apps..."
bash build_helpers.sh || exit 1

echo
echo "Running the self-tests..."
if command -v python3 >/dev/null 2>&1; then
    python3 -m unittest discover -s tests 2>&1 | tail -3
fi

cat <<'EOF'

Setup finished. Next, in REAPER:
  1. Actions > Show action list > ReaScript: Load...
  2. Choose assistant_panel.lua from this folder and run it.
  3. Optional: add it to the toolbar as "AI Co-Producer".
The first time you use Speak, Hum or Beatbox, macOS will ask for microphone and speech access. Allow both.
EOF
