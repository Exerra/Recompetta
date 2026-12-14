#!/usr/bin/env bash
# Build a clean, redistributable macOS GitHub Release package:
#   - dist/Recompetta Installer.app
#   - dist/Recompetta-Installer-macOS.dmg
#   - dist/Recompetta-Installer-macOS.zip
#
# Contains ZERO copyrighted Bayonetta code, shaders, function maps, or textures.
# On the end user's Mac, Recompetta Installer.app locally recompiles their own
# Bayonetta (Steam) files and outputs a complete Recompetta.app straight into
# /Applications (or a custom folder to drag into Applications).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
APP="$DIST/Recompetta Installer.app"
DMG_STAGE="$DIST/_dmg_stage"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/recompetta_rel_XXXXXX")"
trap 'rm -rf "$WORK" "$DMG_STAGE"' EXIT

# Locate prerequisites
XRC_BIN="$ROOT/third_party/XRC/xrc"
if [ ! -x "$XRC_BIN" ]; then
    echo "[release] $XRC_BIN not found; building XRC via tools/build_xrc.sh..."
    "$ROOT/tools/build_xrc.sh"
fi

RAW_VERSION="${RECOMPETTA_VERSION:-1.0}"
APP_VERSION="${RAW_VERSION#v}"
if [ -z "$APP_VERSION" ]; then
    APP_VERSION="1.0"
fi

SDL_INC=""
SDL_DYLIB=""
SDL_CANDIDATES=()
if [ -n "${SDL3_PREFIX:-}" ]; then
    SDL_CANDIDATES+=("$SDL3_PREFIX")
fi
SDL_CANDIDATES+=(/opt/homebrew /usr/local)
for prefix in "${SDL_CANDIDATES[@]}"; do
    if [ -f "$prefix/include/SDL3/SDL.h" ] && [ -f "$prefix/lib/libSDL3.0.dylib" ]; then
        SDL_INC="$prefix/include"
        SDL_DYLIB="$prefix/lib/libSDL3.0.dylib"
        break
    fi
done
if [ -z "$SDL_INC" ] || [ -z "$SDL_DYLIB" ]; then
    echo "Error: Homebrew SDL3 not found. Install with: brew install sdl3" >&2
    exit 1
fi

unset SDKROOT
SDK="$(xcrun -sdk macosx --show-sdk-path)"
CLANG="$(xcrun -sdk macosx --find clang)"
CLANGXX="$(xcrun -sdk macosx --find clang++)"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

echo "[release] Building clean runtime static library (libbayo_runtime.a)..."
OBJ_DIR="$WORK/rt_obj"
mkdir -p "$OBJ_DIR"

COMMON_FLAGS=(
    -arch arm64
    -mmacosx-version-min=14.0
    -isysroot "$SDK"
    -O2
    -fno-strict-aliasing
    -DXRC_NO_FIXED_BASE
    -DBAYO_RUNTIME_SHADER_INDEX
    "-I$ROOT/runtime/include"
    "-I$ROOT/third_party/XRC/include"
    "-I$SDL_INC"
)

C_SRCS=(
    runtime/src/xrc_core.c
    runtime/src/win32_kernel.c
    runtime/src/win32_crt.c
    runtime/src/steam_shim.c
    runtime/src/d3dx9_math.c
)
CXX_SRCS=(
    runtime/src/hrr_timing.cpp
    runtime/src/bayo_fixes.cpp
)
OBJCXX_SRCS=(
    runtime/src/main.mm
    runtime/src/win32_user.mm
    runtime/src/audio_wasapi.mm
    runtime/src/input_sdl3.mm
    runtime/src/dualsense_sdl3.mm
    runtime/src/icons_override.mm
    runtime/src/d3d9_metal.mm
    runtime/src/overlay_ui.mm
)

RT_OBJS=()
PIDS=()

for src in "${C_SRCS[@]}"; do
    obj="$OBJ_DIR/$(basename "$src").o"
    RT_OBJS+=("$obj")
    "$CLANG" -std=gnu11 "${COMMON_FLAGS[@]}" -c "$ROOT/$src" -o "$obj" &
    PIDS+=($!)
done
for src in "${CXX_SRCS[@]}"; do
    obj="$OBJ_DIR/$(basename "$src").o"
    RT_OBJS+=("$obj")
    "$CLANGXX" -std=c++20 "${COMMON_FLAGS[@]}" -c "$ROOT/$src" -o "$obj" &
    PIDS+=($!)
done
for src in "${OBJCXX_SRCS[@]}"; do
    obj="$OBJ_DIR/$(basename "$src").o"
    RT_OBJS+=("$obj")
    "$CLANGXX" -std=c++20 -fobjc-arc "${COMMON_FLAGS[@]}" -c "$ROOT/$src" -o "$obj" &
    PIDS+=($!)
done

for pid in "${PIDS[@]}"; do
    wait "$pid"
done

RT_LIB="$WORK/libbayo_runtime.a"
ar rcs "$RT_LIB" "${RT_OBJS[@]}"
echo "[release] Built $RT_LIB ($(du -sh "$RT_LIB" | awk '{print $1}'))"

echo "[release] Compiling PS5 controller icon helper..."
ICONS_BIN="$WORK/gen_controller_icons"
"$CLANG" -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" -O2 -fobjc-arc \
    "$ROOT/tools/gen_controller_icons.m" \
    -framework Cocoa -framework CoreGraphics -framework CoreText -framework ImageIO \
    -o "$ICONS_BIN"

echo "[release] Assembling $APP..."
mkdir -p "$DIST"
rm -rf "$APP"
mkdir -p \
    "$APP/Contents/MacOS" \
    "$APP/Contents/Resources/bin" \
    "$APP/Contents/Resources/lib" \
    "$APP/Contents/Resources/include/runtime" \
    "$APP/Contents/Resources/include/xrc" \
    "$APP/Contents/Resources/overrides/Bayonetta" \
    "$APP/Contents/Resources/pipeline"

echo "[release] Compiling native Cocoa Installer UI..."
"$CLANGXX" -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" -O2 -fobjc-arc \
    "$ROOT/tools/installer/installer_main.mm" \
    -framework Cocoa -framework Foundation \
    -o "$APP/Contents/MacOS/RecompettaInstaller"

# Copy clean binaries & libraries
cp "$XRC_BIN" "$APP/Contents/Resources/bin/xrc"
chmod 755 "$APP/Contents/Resources/bin/xrc"

cp "$ICONS_BIN" "$APP/Contents/Resources/bin/gen_controller_icons"
chmod 755 "$APP/Contents/Resources/bin/gen_controller_icons"

cp "$RT_LIB" "$APP/Contents/Resources/lib/libbayo_runtime.a"

cp -L "$SDL_DYLIB" "$APP/Contents/Resources/lib/libSDL3.0.dylib"
chmod 755 "$APP/Contents/Resources/lib/libSDL3.0.dylib"
install_name_tool -id "@executable_path/../Frameworks/libSDL3.0.dylib" \
    "$APP/Contents/Resources/lib/libSDL3.0.dylib"

# Copy clean headers & hand-written overrides (never function_map.csv or xrc.cfg)
cp "$ROOT/runtime/include/"*.h "$APP/Contents/Resources/include/runtime/"
cp "$ROOT/third_party/XRC/include/"*.h "$APP/Contents/Resources/include/xrc/"
cp "$ROOT/recomp/overrides/Bayonetta/overrides.tsv" "$APP/Contents/Resources/overrides/Bayonetta/"
cp "$ROOT/recomp/overrides/Bayonetta/ovr_crt.c" "$APP/Contents/Resources/overrides/Bayonetta/"

# Copy pipeline scripts
for py in \
    tools/installer/build_recompetta.py \
    tools/installer/steam_download.py \
    tools/gen_func_map.py \
    tools/patch_recomp_gen.py \
    tools/apply_hrr_patches.py \
    tools/hrr_tables.py \
    tools/extract_assets.py \
    tools/compile_shaders_msl.py
do
    cp "$ROOT/$py" "$APP/Contents/Resources/pipeline/"
done
chmod 755 "$APP/Contents/Resources/pipeline/build_recompetta.py"
chmod 755 "$APP/Contents/Resources/pipeline/steam_download.py"

# Compile Recompetta.icon into Assets.car + Recompetta.icns (falls back to Recompetta.png)
"$ROOT/tools/compile_app_icon.sh" "$APP/Contents/Resources" Recompetta

printf '%s\n' "$APP_VERSION" > "$APP/Contents/Resources/VERSION"

ICON_NAME_XML=""
if [ -f "$APP/Contents/Resources/Assets.car" ]; then
    ICON_NAME_XML="    <key>CFBundleIconName</key><string>Recompetta</string>"
fi

cat << EOF > "$APP/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>RecompettaInstaller</string>
    <key>CFBundleIconFile</key><string>Recompetta</string>
${ICON_NAME_XML}
    <key>CFBundleIdentifier</key><string>com.recompetta.installer</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Recompetta Installer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
    <key>CFBundleVersion</key><string>${APP_VERSION}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

# Cleanliness audit: ensure ZERO copyrighted game files or generated game outputs snuck in
echo "[release] Auditing bundle for copyrighted/generated files..."
BAD_FILES="$(find "$APP" \( \
    -name 'function_map.csv' -o \
    -name 'bayonetta_shaders.*' -o \
    -name 'page_*.c' -o \
    -name 'Bayonetta.exe' -o \
    -name '*.cpk' -o \
    -name '*.dds' -o \
    -name '*.png' \
\) 2>/dev/null || true)"
if [ -n "$BAD_FILES" ]; then
    echo "ERROR: Prohibited game/generated files found inside release bundle:" >&2
    echo "$BAD_FILES" >&2
    exit 1
fi

codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "[release] Signed $APP ($(du -sh "$APP" | awk '{print $1}'))"

# Build DMG and ZIP release archives
rm -rf "$DMG_STAGE" "$DIST/Recompetta-Installer-macOS.dmg" "$DIST/Recompetta-Installer-macOS.zip"
mkdir -p "$DMG_STAGE"
cp -R "$APP" "$DMG_STAGE/"

cat > "$DMG_STAGE/README.txt" <<'EOF'
Recompetta Installer (Apple Silicon macOS)
==========================================

This installer contains NO game files or copyrighted assets. You need your own
copy of Bayonetta (Steam, App ID 460790) containing Bayonetta.exe and data/.

HOW TO INSTALL
--------------
1. Open "Recompetta Installer.app".
   (Because this release is ad-hoc signed, macOS may block it on first open:
    open System Settings -> Privacy & Security -> click "Open Anyway", or run:
    xattr -dr com.apple.quarantine "Recompetta Installer.app")

2. If prompted, click "Install Tools..." to install Apple's Command Line Tools
   (no Homebrew, CMake, Ninja, or Odin needed).

3. Point it at your Bayonetta folder (drag onto the window or click "Choose Folder..."),
   OR click "Download from Steam..." to sign in with the Steam Mobile App (QR code)
   or your Steam username & password and download your owned copy directly inside
   the installer (downloads official SteamRE DepotDownloader on demand).

4. Choose whether to install Recompetta.app automatically into /Applications
   or save it to a folder of your choice (so you can drag it to Applications).
   Leave "Copy game files into Recompetta.app" checked to build a single
   self-contained app (uses instant APFS cloning on the same drive, so you can
   safely delete your original GameFile folder afterward).

5. Click "Build & Install Recompetta" (~1-2 minutes on Apple Silicon) and then
   click "Launch Recompetta"!

UPDATING LATER
--------------
Download the newer Recompetta Installer.app and run it: it automatically finds
your existing /Applications/Recompetta.app and preserves its bundled game files.

Once Recompetta.app is built, you can delete Recompetta Installer.app.
EOF

echo "[release] Creating DMG: $DIST/Recompetta-Installer-macOS.dmg"
DMG_OK=0
for attempt in 1 2 3; do
    if hdiutil create \
        -volname "Recompetta Installer" \
        -srcfolder "$DMG_STAGE" \
        -ov -format UDZO \
        "$DIST/Recompetta-Installer-macOS.dmg" >/dev/null; then
        DMG_OK=1
        break
    fi
    echo "[release] hdiutil create attempt $attempt failed; retrying..." >&2
    sleep 2
done
if [ "$DMG_OK" -ne 1 ]; then
    echo "Error: hdiutil create failed after 3 attempts." >&2
    exit 1
fi

echo "[release] Creating ZIP: $DIST/Recompetta-Installer-macOS.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/Recompetta-Installer-macOS.zip"

echo "[release] Done!"
ls -lh "$DIST/Recompetta-Installer-macOS.dmg" "$DIST/Recompetta-Installer-macOS.zip"
du -sh "$APP"
