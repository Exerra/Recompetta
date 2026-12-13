#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/Recompetta.app"
BIN="$ROOT/build/BayonettaMac"
SDL_DYLIB="/opt/homebrew/lib/libSDL3.0.dylib"

if [ ! -f "$BIN" ]; then
    echo "Error: $BIN not found. Run 'cmake --build build -j' first." >&2
    exit 1
fi

echo "[pkg] Building native Apple Silicon macOS bundle: $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources/assets/icons/ps5"

cp "$BIN" "$APP/Contents/MacOS/BayonettaMac"
cp "$ROOT/build/bayonetta_shaders.metal" "$APP/Contents/Resources/bayonetta_shaders.metal"
if [ -f "$ROOT/build/bayonetta_shaders_index.tsv" ]; then
    cp "$ROOT/build/bayonetta_shaders_index.tsv" "$APP/Contents/Resources/bayonetta_shaders_index.tsv"
fi
shopt -s nullglob
PS5_ICONS=("$ROOT/assets/icons/ps5/"*.png)
if [ ${#PS5_ICONS[@]} -gt 0 ]; then
    cp "${PS5_ICONS[@]}" "$APP/Contents/Resources/assets/icons/ps5/"
fi
shopt -u nullglob

# Bundle libSDL3.0.dylib so Recompetta.app is self-contained
if [ -f "$SDL_DYLIB" ]; then
    cp -L "$SDL_DYLIB" "$APP/Contents/Frameworks/libSDL3.0.dylib"
    chmod 755 "$APP/Contents/Frameworks/libSDL3.0.dylib"
    install_name_tool -id "@executable_path/../Frameworks/libSDL3.0.dylib" "$APP/Contents/Frameworks/libSDL3.0.dylib"
    OLD_SDL="$(otool -L "$APP/Contents/MacOS/BayonettaMac" | awk '/libSDL3/{print $1; exit}')"
    if [ -n "$OLD_SDL" ]; then
        install_name_tool -change "$OLD_SDL" "@executable_path/../Frameworks/libSDL3.0.dylib" "$APP/Contents/MacOS/BayonettaMac"
    fi
fi

# Generate Recompetta.icns from the 1024x1024 macOS app icon
ICON_SRC="$ROOT/assets/icons/Recompetta.png"
if [ -f "$ICON_SRC" ]; then
    ICON_TMP="$(mktemp -d)"
    ICONSET="$ICON_TMP/Recompetta.iconset"
    mkdir -p "$ICONSET"
    for sz in 16 32 128 256 512; do
        sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
        sz2=$((sz * 2))
        sips -z "$sz2" "$sz2" "$ICON_SRC" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Recompetta.icns"
    rm -rf "$ICON_TMP"
else
    echo "Warning: $ICON_SRC not found; packaging without app icon." >&2
fi

cat << 'EOF' > "$APP/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>BayonettaMac</string>
    <key>CFBundleIconFile</key><string>Recompetta</string>
    <key>CFBundleIdentifier</key><string>com.recompetta.recomp</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Recompetta</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.action-games</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>GCSupportsControllerUserInteraction</key><true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP"
echo "[pkg] Packaged & signed $APP successfully!"
du -sh "$APP"
