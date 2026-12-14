#!/usr/bin/env bash
# Compile assets/icons/Recompetta.icon into macOS Assets.car + Recompetta.icns
# using Xcode's actool (macOS 26+ Liquid Glass Icon Composer format, with
# backwards-compatible renditions for macOS 14+). Falls back to generating
# Recompetta.icns from assets/icons/Recompetta.png if actool is unavailable or
# does not support .icon bundles.
set -euo pipefail

if [ $# -lt 1 ]; then
    echo "Usage: $0 <output-resources-dir> [icon-name]" >&2
    exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$1"
ICON_NAME="${2:-Recompetta}"
ICON_BUNDLE="$ROOT/assets/icons/${ICON_NAME}.icon"
PNG_FALLBACK="$ROOT/assets/icons/${ICON_NAME}.png"

mkdir -p "$OUT_DIR"

compile_with_actool() {
    local dev_dir="${1:-}"
    local tmp_dir
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/recompetta_icon_XXXXXX")"
    local partial_plist="$tmp_dir/assetcatalog_generated_info.plist"
    local rc=0

    if [ -n "$dev_dir" ]; then
        env -u SDKROOT DEVELOPER_DIR="$dev_dir" xcrun actool "$ICON_BUNDLE" \
            --compile "$tmp_dir" \
            --output-format human-readable-text \
            --notices --warnings --errors \
            --output-partial-info-plist "$partial_plist" \
            --app-icon "$ICON_NAME" \
            --include-all-app-icons \
            --enable-on-demand-resources NO \
            --development-region en \
            --target-device mac \
            --minimum-deployment-target 14.0 \
            --platform macosx >/dev/null || rc=$?
    else
        env -u SDKROOT xcrun actool "$ICON_BUNDLE" \
            --compile "$tmp_dir" \
            --output-format human-readable-text \
            --notices --warnings --errors \
            --output-partial-info-plist "$partial_plist" \
            --app-icon "$ICON_NAME" \
            --include-all-app-icons \
            --enable-on-demand-resources NO \
            --development-region en \
            --target-device mac \
            --minimum-deployment-target 14.0 \
            --platform macosx >/dev/null || rc=$?
    fi

    if [ "$rc" -eq 0 ] && [ -f "$tmp_dir/Assets.car" ]; then
        cp "$tmp_dir/Assets.car" "$OUT_DIR/Assets.car"
        if [ -f "$tmp_dir/${ICON_NAME}.icns" ]; then
            cp "$tmp_dir/${ICON_NAME}.icns" "$OUT_DIR/${ICON_NAME}.icns"
        fi
        rm -rf "$tmp_dir"
        return 0
    fi

    rm -rf "$tmp_dir"
    return 1
}

if [ -d "$ICON_BUNDLE" ]; then
    ACTOOL_OK=0
    if env -u SDKROOT xcrun --find actool >/dev/null 2>&1; then
        if compile_with_actool ""; then
            ACTOOL_OK=1
        fi
    fi

    if [ "$ACTOOL_OK" -ne 1 ]; then
        shopt -s nullglob
        for xcode_app in /Applications/Xcode*.app; do
            if [ -x "$xcode_app/Contents/Developer/usr/bin/actool" ]; then
                if compile_with_actool "$xcode_app/Contents/Developer"; then
                    ACTOOL_OK=1
                    break
                fi
            fi
        done
        shopt -u nullglob
    fi

    if [ "$ACTOOL_OK" -eq 1 ]; then
        echo "[icon] Compiled $ICON_BUNDLE -> Assets.car + ${ICON_NAME}.icns"
        exit 0
    fi

    echo "[icon] Warning: actool could not compile $ICON_BUNDLE (requires Xcode 26+); falling back to PNG." >&2
fi

if [ -f "$PNG_FALLBACK" ]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recompetta_icns_XXXXXX")"
    ICONSET="$TMP_DIR/${ICON_NAME}.iconset"
    mkdir -p "$ICONSET"
    for sz in 16 32 128 256 512; do
        sips -z "$sz" "$sz" "$PNG_FALLBACK" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
        sz2=$((sz * 2))
        sips -z "$sz2" "$sz2" "$PNG_FALLBACK" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$OUT_DIR/${ICON_NAME}.icns"
    rm -rf "$TMP_DIR"
    echo "[icon] Generated ${ICON_NAME}.icns from $PNG_FALLBACK"
else
    echo "[icon] Warning: neither $ICON_BUNDLE nor $PNG_FALLBACK found; packaging without app icon." >&2
fi
