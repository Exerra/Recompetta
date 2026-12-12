# Recompetta

A native Apple Silicon port of **Bayonetta** (Steam, App ID `460790`), built by static
recompilation of the original 32-bit x86 `Bayonetta.exe` into C, with a hand-written
macOS runtime:

> **Status: early work in progress.** This is a playable but incomplete port - it boots,
> runs the game, renders through Metal and reads/writes saves, but full parity with the
> original PC release is still a long way off. Several effects and shaders are still
> being fixed, some engine dispatch paths are incomplete, save interoperability needs
> verification, and crashes or visual glitches should be expected. Contributions and
> bug reports are welcome; see the open issues for the current list.

- **Rendering:** Direct3D 9Ex → Apple Metal (all 568 SM3.0 shaders AOT-compiled to Metal)
- **Audio:** WASAPI → CoreAudio (CRI AtomEx BGM/SFX)
- **Input:** XInput/DirectInput → SDL3 (keyboard, mouse, Xbox and DualSense controllers)
- **Platform:** Win32/CRT/Steam shims so the recompiled game runs unmodified
- **Controller prompts:** live Xbox ↔ PS5 DualSense icon override (`F8`)

No game data is included. You must own Bayonetta and supply your own files.

---

## For players (running the .app)

Build the bundle with `tools/package_app.sh`, or make a shareable zip with
`tools/make_dist.sh` (writes `dist/Recompetta-macOS.zip` with the app plus a
`HOW TO RUN` file).

1. **Game files:** put them in a folder named `GameFile` next to `Recompetta.app`,
   or simply launch the app - it asks you to pick the folder containing
   `Bayonetta.exe` the first time and remembers it
   (`~/Library/Application Support/Bayonetta/game_dir.txt`).
   Relaunch with `--setup` to choose a different folder.
2. **First launch:** ad-hoc signed builds are quarantined by Gatekeeper -
   right-click `Recompetta.app` → Open, or run once:
   `xattr -dr com.apple.quarantine Recompetta.app`
3. **Saves, settings and logs:** `~/Library/Application Support/Bayonetta/`
   (crash/debug output is mirrored to `bayo.log` there).

---

## 1. Requirements

- Apple Silicon Mac (M1 or newer), macOS 14+ (developed on macOS 27, M5)
- Xcode Command Line Tools (provides the Metal compiler and macOS SDK)
- Homebrew packages:
  ```sh
  brew install cmake ninja sdl3
  ```
- Python 3
- [Odin](https://odin-lang.org/) only if you want to build the recompiler from source
  (a prebuilt `xrc` binary also works)

## 2. Your game files

Install Bayonetta from Steam (or copy your existing install, **without** any DRM
wrapper) and put it in `GameFile/` next to this README:

```
GameFile/
├── Bayonetta.exe          # the 32-bit Windows executable (unpacked)
└── data/                  # .cpk archives, movies, se/, bgm/ ...
```

`GameFile/` is git-ignored and is never modified by the build or by the port.

### Getting the files with DepotDownloader

If you own Bayonetta on Steam you can fetch the files without the Steam client
using [DepotDownloader](https://github.com/SteamRE/DepotDownloader):

```sh
brew install steamre/tools/depotdownloader
DepotDownloader -app 460790 -depot 460792 -username <your-steam-username> -remember-password -dir GameFile
```

- Replace `<your-steam-username>` with your own Steam account name; you will be
  prompted for your password (and a Steam Guard code if enabled).
- Only download content you actually own. Drop `-depot 460792` to download every
  depot of the app.
- The result is a `GameFile/` folder with `Bayonetta.exe` and `data/` in it.

## 3. Get the recompiler

The static recompiler ([XRC](https://github.com/ps4star/XRC)) is not vendored:

```sh
git clone https://github.com/ps4star/XRC.git third_party/XRC
```

Use the prebuilt `third_party/XRC/xrc` if present, or build it:

```sh
third_party/XRC/build.sh          # needs Odin on PATH
```

## 4. Generate the recompiled game source

```sh
# Function map + XRC config for Bayonetta.exe
python3 tools/gen_func_map.py

# Translate every function (writes recomp/gen/src/page_*.c and xrc_table.c)
cd recomp
ulimit -s 16384                  # the translator recurses deeply
../third_party/XRC/xrc --exe ../GameFile/Bayonetta.exe --override Bayonetta --all \
    --out gen/src --table gen/xrc_table.c --report coverage.tsv
cd ..

# REQUIRED post-processing of the generated code
python3 tools/patch_recomp_gen.py
```

> `patch_recomp_gen.py` must be re-run **after every regeneration**. XRC only emits the
> first 512 cases of Bayonetta's 5,245-entry boot dispatcher jump table; the script reads
> the real table from `Bayonetta.exe` and completes it (labels, MSVC error thunks and
> three special targets). Without it the game crashes on startup/menus.

`recomp/gen/` is generated and git-ignored; `recomp/overrides/Bayonetta/` holds the
hand-written overrides (`ovr_crt.c`, `xrc.cfg`, `overrides.tsv`) that XRC copies into the
output.

## 5. Compile the shaders

```sh
python3 tools/extract_assets.py        # shader.dat from data13.cpk -> build/shaders_dxbc
python3 tools/compile_shaders_msl.py   # DX9 SM3.0 -> build/bayonetta_shaders.metal
```

## 6. Build

```sh
cmake -S . -B build -G Ninja
ninja -C build
```

## 7. Run

```sh
# Direct
./build/BayonettaMac --game-dir=./GameFile

# Self-contained .app bundle (ad-hoc signed, bundles SDL3 + shaders + icons)
tools/package_app.sh
open Recompetta.app
```

### Command-line options

| Option | Meaning |
|---|---|
| `--game-dir=DIR` | Game data directory (default: `GameFile` beside the app, else this repo) |
| `--windowed` / `--fullscreen` | Start windowed or fullscreen (fullscreen is the default) |
| `--icons=auto\|ps5\|xbox` | Controller prompt style (default: auto-detect) |
| `--trace-imports` | Log every Win32/CRT import call |
| `--log-icons` | Log UI texture hashes considered for icon overrides |

### Environment variables

| Variable | Meaning |
|---|---|
| `BAYO_STEAM_ID` | SteamID64 (decimal or `0x…`) to use; defaults to the ID found in your saves |
| `BAYO_STRETCH=1` | Stretch the 16:9 image to the whole backbuffer instead of letterboxing |
| `BAYO_WINDOWED=1` | Same as `--windowed` |
| `BAYO_GOD_MODE=1` | Start with god mode enabled (toggle in game with `F10`) |
| `BAYO_HIT_KILL=1` | Start with one-hit kills enabled (toggle in game with `F6`) |
| `BAYO_SCREENSHOT=path` | Save a screenshot of the next frame |
| `BAYO_TRACE_FRAME=N` | Verbose D3D9 draw-call trace for one frame |

### Hotkeys

| Key | Action |
|---|---|
| `Alt+Enter`, `Cmd+Ctrl+F`, `F11` | Toggle fullscreen |
| `F8` | Cycle controller icon style (Auto → PS5 → Xbox) |
| `F9` | Dump one frame of D3D9 diagnostics + screenshot (to `/tmp`) |
| `F10` | Toggle god mode (infinite health) |
| `F6` | Toggle one-hit kills |
| `F7` | Cycle which effect shader is hidden (graphics debugging) |
| `F5` | Toggle white-texture rendering of the selected effect shader (shows its raw quad geometry) |

## 8. Saves

- **macOS:** `~/Library/Application Support/Bayonetta/` (`system_data`, `data00`–`data99`,
  plus `bayo.log`)
- **Windows (Steam):** `…/Steam/userdata/<SteamID3>/460790/remote/` or
  `%USERPROFILE%\Documents\Bayonetta\`

Just copy your Windows save files into the macOS folder. The port reads the SteamID
embedded in the saves and adopts it automatically, so saves from another account load
too (originals are backed up before any re-signing).

## 9. Controller icons

Button-prompt atlases are generated from the game's own UI textures (never modifying
`GameFile`) by `tools/gen_controller_icons.m` into `assets/icons/ps5/`. These PNGs are
git-ignored; without them the game simply shows the original Xbox prompts.

## 10. Debugging

- Every launch mirrors stderr to `~/Library/Application Support/Bayonetta/bayo.log`.
- Crash reports land in `~/Library/Logs/DiagnosticReports/`.
- `F9` in-game dumps the current frame's draw calls, shaders, textures and a screenshot.

## Repository layout

```
runtime/               macOS runtime (D3D9→Metal, Win32/CRT/Steam shims, audio, input)
recomp/overrides/      XRC game folder (config, overrides, function map output)
recomp/gen/            XRC output (generated, ignored)
tools/                 map/XRC post-processing, shader compiler, asset extraction, packaging
third_party/XRC/       the static recompiler (clone separately)
GameFile/              your own game install (ignored)
```

---

**Legal:** This project contains no copyrighted game assets or code from Bayonetta.
You must own a legitimate copy of the game to use it. Do not distribute game files.
