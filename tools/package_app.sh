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
cp "$ROOT/assets/icons/ps5/"*.png "$APP/Contents/Resources/assets/icons/ps5/"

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

# Generate Recompetta.icns from the Umbran Witch Moon emblem if available
ICONSET="/tmp/Bayonetta.iconset"
rm -rf "$ICONSET"
if [ -f "/tmp/bayo_ui_dds/core_3_99e317f3a157984d_2048x2048.dds.png" ]; then
    mkdir -p "$ICONSET"
    # Crop the Umbran Moon crest at (1070, 560, 380x380) into a clean 1024x1024 rounded macOS icon
    cat << 'EOF' > /tmp/make_icon.m
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
int main(int argc, char **argv) {
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    CGImageRef full = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CGImageRef crop = CGImageCreateWithImageInRect(full, CGRectMake(1080, 560, 340, 340));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, 1024, 1024, 8, 1024*4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddRoundedRect(path, NULL, CGRectMake(40, 40, 944, 944), 210, 210);
    CGContextAddPath(ctx, path); CGContextClip(ctx);
    CGFloat comps[] = { 0.16, 0.04, 0.22, 1.0,  0.03, 0.01, 0.06, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, NULL, 2);
    CGContextDrawRadialGradient(ctx, grad, CGPointMake(512, 580), 40, CGPointMake(512, 512), 540, kCGGradientDrawsAfterEndLocation);
    CGContextDrawImage(ctx, CGRectMake(132, 132, 760, 760), crop);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    NSURL *ourl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)ourl, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, out, NULL); CGImageDestinationFinalize(dst);
    return 0;
}
EOF
    clang -O2 -framework Cocoa -framework CoreGraphics -framework ImageIO /tmp/make_icon.m -o /tmp/make_icon
    /tmp/make_icon "/tmp/bayo_ui_dds/core_3_99e317f3a157984d_2048x2048.dds.png" /tmp/bayo_icon_1024.png
    for sz in 16 32 128 256 512; do
        sips -z $sz $sz /tmp/bayo_icon_1024.png --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
        sz2=$((sz * 2))
        sips -z $sz2 $sz2 /tmp/bayo_icon_1024.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Recompetta.icns"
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
