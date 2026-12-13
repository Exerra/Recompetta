#!/usr/bin/env bash
# Clone (if missing) and build third_party/XRC/xrc using stock Odin plus XRC's
# i386 rexcode patch (applied to a temporary copy of Odin's core/rexcode so we
# never modify the installed Odin compiler or dirty third_party/XRC).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
XRC_DIR="${XRC_DIR:-$ROOT/third_party/XRC}"
XRC_REPO="${XRC_REPO:-https://github.com/ps4star/XRC.git}"
XRC_COMMIT="${XRC_COMMIT:-2a2967aae105e9f4f9d1159ba37796e318c2b80f}"
ODIN="${ODIN:-odin}"
MIN_MACOS="${MIN_MACOS:-14.0}"

if ! command -v "$ODIN" >/dev/null 2>&1; then
    echo "Error: Odin compiler ('$ODIN') not found. Install with: brew install odin" >&2
    exit 1
fi

if [ ! -d "$XRC_DIR/src" ]; then
    echo "[xrc] Cloning $XRC_REPO @ $XRC_COMMIT into $XRC_DIR..."
    mkdir -p "$XRC_DIR"
    git -C "$XRC_DIR" init -q
    git -C "$XRC_DIR" remote add origin "$XRC_REPO"
    git -C "$XRC_DIR" fetch --depth 1 origin "$XRC_COMMIT"
    git -C "$XRC_DIR" checkout --detach -q FETCH_HEAD
fi

ODIN_ROOT="$("$ODIN" root)"
REXCODE_SRC="$ODIN_ROOT/core/rexcode"
if [ ! -d "$REXCODE_SRC" ]; then
    echo "Error: Odin core/rexcode not found at $REXCODE_SRC" >&2
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/xrc_build_XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

cp -R "$REXCODE_SRC" "$WORK/patched_rexcode"
PATCH_FILE="$XRC_DIR/patches/odin-rexcode-i386.patch"
if [ -f "$PATCH_FILE" ]; then
    if patch --batch --dry-run -p3 -d "$WORK/patched_rexcode" < "$PATCH_FILE" >/dev/null 2>&1; then
        echo "[xrc] Applying patches/odin-rexcode-i386.patch to temporary rexcode copy..."
        patch --batch -p3 -d "$WORK/patched_rexcode" < "$PATCH_FILE"
    elif patch --batch --dry-run -R -p3 -d "$WORK/patched_rexcode" < "$PATCH_FILE" >/dev/null 2>&1; then
        echo "[xrc] i386 rexcode patch already present in Odin's core/rexcode."
    else
        echo "Error: $PATCH_FILE did not apply cleanly to $REXCODE_SRC." >&2
        exit 1
    fi
fi

cp -R "$XRC_DIR/src" "$WORK/src"
python3 - "$WORK/src" <<'PY'
import glob, os, sys
src_dir = sys.argv[1]
for path in glob.glob(os.path.join(src_dir, "*.odin")):
    with open(path, "r", encoding="utf-8") as f:
        text = f.read()
    updated = text.replace('import x86 "core:rexcode/isa/x86"', 'import x86 "rxp:isa/x86"')
    if updated != text:
        with open(path, "w", encoding="utf-8") as f:
            f.write(updated)
PY

EXTRA_FLAGS=()
case "$(uname -s)" in
    Darwin)
        STACK="-Wl,-stack_size,0x1000000"
        EXTRA_FLAGS+=("-minimum-os-version:$MIN_MACOS")
        ;;
    *)
        STACK="-Wl,-z,stacksize=16777216"
        ;;
esac

echo "[xrc] Building $XRC_DIR/xrc with $("$ODIN" version)..."
"$ODIN" build "$WORK/src" \
    "-collection:rxp=$WORK/patched_rexcode" \
    "-out:$XRC_DIR/xrc" \
    -o:speed \
    "${EXTRA_FLAGS[@]}" \
    "-extra-linker-flags:$STACK"

chmod 755 "$XRC_DIR/xrc"
echo "[xrc] Built $XRC_DIR/xrc ($(du -sh "$XRC_DIR/xrc" | awk '{print $1}'))"
