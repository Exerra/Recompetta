#!/usr/bin/env bash
# Build a user-facing distribution: Recompetta.app + a plain-English HOW TO RUN.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
STAGE="$DIST/Recompetta-macOS"

"$ROOT/tools/package_app.sh"

rm -rf "$DIST"
mkdir -p "$STAGE"
cp -R "$ROOT/Recompetta.app" "$STAGE/"

cat > "$STAGE/HOW TO RUN.txt" <<'EOF'
Bayonetta - native Apple Silicon (macOS)
========================================

This app does NOT include the game. You need your own copy of Bayonetta
(Steam, App ID 460790).

SETUP
-----
1. Put your Bayonetta game files either:
   - in a folder named "GameFile" next to Recompetta.app
     (it must contain Bayonetta.exe and the data folder), or
   - anywhere you like: the app asks you to pick the folder on first launch
     (and remembers it).

2. First launch after downloading: macOS blocks unsigned apps. Either
   - right-click Recompetta.app -> Open -> Open, or
   - run once in Terminal:  xattr -dr com.apple.quarantine Recompetta.app

RUNNING
-------
- Double-click Recompetta.app.
- If the game files are not found, a dialog lets you choose the folder
  (relaunch with --setup to choose again).
- Saves and settings: ~/Library/Application Support/Bayonetta
- Hotkeys:
    Alt+Enter / Cmd+Ctrl+F / F11   toggle fullscreen
    F8                            controller prompts (Auto / PS5 / Xbox)
    F10                           god mode
    F6                            one-hit kills
    F9                            debug frame capture
    F7 / F5 / F4                  effect-shader isolation (debugging)
- If something goes wrong, the log is at
  ~/Library/Application Support/Bayonetta/bayo.log
EOF

ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$DIST/Recompetta-macOS.zip"
echo "[dist] $DIST/Recompetta-macOS.zip"
ls -lh "$DIST/Recompetta-macOS.zip"
