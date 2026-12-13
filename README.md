# Recompetta

A native Apple Silicon port of **Bayonetta** (Steam, App ID `460790`), built by static
recompilation of the original 32-bit x86 `Bayonetta.exe` into C, with a hand-written
macOS runtime:

> **Status: work in progress (playable).** Most of the game should work end-to-end —
> gameplay, Metal rendering, audio, controllers, and saves are all up and running —
> though you should still expect a few visual bugs and occasional rough edges while
> remaining shader effects and edge cases are polished. Contributions and bug reports are
> welcome; see the open issues for what's currently tracked.

- **Rendering:** Direct3D 9Ex → Apple Metal (all 568 SM3.0 shaders AOT-compiled to Metal)
- **Audio:** WASAPI → CoreAudio (CRI AtomEx BGM/SFX)
- **Input:** XInput/DirectInput → SDL3 (keyboard, mouse, Xbox, DualShock 4, and native PS5 DualSense)
- **Platform:** Win32/CRT/Steam shims so the recompiled game runs unmodified
- **Controller prompts:** live Xbox ↔ PS5 DualSense icon override (`F8`)

No game data is included. You must own Bayonetta and supply your own files.

---

## Enhancements over the base PC release

Because Recompetta compiles `Bayonetta.exe` natively to ARM64 and owns the rendering, timing, and input runtime, it goes beyond the original 2017 PC release in several ways:

- **Native High Refresh Rate (up to 480 Hz / 120 Hz ProMotion):** Gameplay runs natively at your display's refresh rate at true 1.0× speed (with corrected dodge/combo/prompt timers and sub-millisecond frame pacing), while cutscenes, QTEs, and audio keep exact original sync. The base PC game is capped at 60 FPS. Switch live anytime with `F2` or the `F1` menu.
- **Full PS5 DualSense & DualSense Edge support (USB & Bluetooth):**
  - **Adaptive triggers (L2/R2):** Tactile dodge & weapon-set clicks, stiffer resistance before the 5th-dodge recovery penalty, Bat Within snap detent, Witch Time activation snap-release + resonant pulse, progressive heavy/weapon charge resistance, Torture/Climax QTE trigger vibration, and gentle menu guards — with `Off / Light / Medium / Strong` scaling and automatic fallback to Xbox One/Series impulse trigger rumble.
  - **Dynamic lightbar & player LEDs:** Reacts live to Witch Time (lavender-white flash → Umbran violet), low health (red pulse), active combat, Torture/Climax QTEs, cutscenes (dimmed), pause, and menus — plus `Health` gradient, `Fixed Color` presets, brightness control, 5-dot player slot LEDs, and automatic neutral reset on exit/disconnect.
  - **Tuned rumble & controller diagnostics:** Custom DualSense actuator rumble curve + `0%–100%` strength slider, plus live battery percentage, charging state, USB/Bluetooth indicator, and capability badges in the overlay.
- **Dynamic PS5 / Xbox button prompts:** Automatically switches in-game HUD and QTE prompts to Retina PS5 DualSense glyphs when a PlayStation pad is connected (or toggle live with `F8`), without modifying any game archives.
- **Native Metal in-game settings overlay (`F1`, `Cmd+,`, or `L1+R1+Options`):** Three-tab (`General` | `Controller` | `Steam`) Retina UI rendered directly in Metal with zero overhead when closed, auto-saved to `recompetta.ini`, including live FPS/battery status, achievement unlock toasts, and practice cheats (`God Mode`, `One-Hit Kill`).
- **Optional native macOS Steam achievements:** Opt-in integration (`F1` → `Steam` or `BAYO_STEAM_ACHIEVEMENTS=1`, default off) that talks directly to your running macOS Steam client for Bayonetta (App ID `460790`), plus an automatic offline achievement ledger (`achievements.tsv`) with one-click backlog sync.
- **Native Apple Silicon + Metal without translation layers:** No Wine, CrossOver, DXVK, or Rosetta overhead; all 568 shaders are AOT-compiled to Metal (no shader-compilation stutter), with native macOS Fullscreen Spaces and automatic cross-account Windows save adoption.

---

## For players (Release Installer)

The easiest way to install Recompetta is the **Recompetta Installer** from GitHub Releases
(`Recompetta-Installer-macOS.dmg` or `Recompetta-Installer-macOS.zip`). It contains **no
copyrighted game code or assets** — it bundles the clean macOS runtime, SDL3, and XRC, and
builds `Recompetta.app` locally from your own Bayonetta (Steam) files in ~1 minute without
requiring Homebrew, CMake, Ninja, or Odin.

1. **Open `Recompetta Installer.app`** (ad-hoc signed builds are quarantined by Gatekeeper:
   open **System Settings → Privacy & Security → Open Anyway**, or run once in Terminal:
   `xattr -dr com.apple.quarantine "Recompetta Installer.app"`).
2. **Command Line Tools:** if Apple's Command Line Tools aren't installed yet, click
   **Install Tools…** in the window (one-click macOS prompt).
3. **Game files:** drag your Bayonetta folder (`Bayonetta.exe` + `data/`) onto the window or
   click **Choose Folder…** (the installer also auto-detects existing Steam / CrossOver /
   Whisky / `GameFile` installs).
4. **Install location & self-contained option:** choose either **Install automatically in
   Applications** (`/Applications/Recompetta.app`) or **Save to a folder** (so you can drag
   `Recompetta.app` into `/Applications` yourself). Leave **Copy game files into
   Recompetta.app** checked (uses instant APFS cloning on the same drive) to create a single
   self-contained app so you can delete your original `GameFile` folder afterward.
5. **Upgrading:** to update to a newer release later, just run the new
   `Recompetta Installer.app` — it auto-detects your existing `/Applications/Recompetta.app`
   and preserves its bundled game files automatically.
6. **Saves, settings and logs:** `~/Library/Application Support/Bayonetta/`
   (crash/debug output is mirrored to `bayo.log`).

### Building a Release Installer package (for maintainers)

```sh
tools/make_release.sh
```

This compiles the clean runtime (`libbayo_runtime.a` with no generated game headers), bundles
`third_party/XRC/xrc`, `libSDL3.0.dylib`, and the native Cocoa setup UI into
`dist/Recompetta Installer.app`, audits the bundle to confirm zero copyrighted files are
present, and writes `dist/Recompetta-Installer-macOS.dmg` and
`dist/Recompetta-Installer-macOS.zip`.

*(To package an already-compiled local build for personal use, `tools/package_app.sh` still
writes `Recompetta.app`.)*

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
XRC_STACK=0 XRC_XMASK=0 ../third_party/XRC/xrc --exe ../GameFile/Bayonetta.exe \
    --override Bayonetta --all --out gen/src --table gen/xrc_table.c --report coverage.tsv
cd ..

# REQUIRED post-processing of the generated code (jump table + High Refresh Rate)
python3 tools/patch_recomp_gen.py
python3 tools/apply_hrr_patches.py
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
| `--fps=auto\|N` | Target gameplay FPS (`auto` matches display Hz, `60` = stock 60 FPS) |
| `--no-hrr` | Disable High Refresh Rate and run at stock 60 FPS |
| `--icons=auto\|ps5\|xbox` | Controller prompt style (default: auto-detect) |
| `--trace-imports` | Log every Win32/CRT import call |
| `--log-icons` | Log UI texture hashes considered for icon overrides |

### Environment variables

| Variable | Meaning |
|---|---|
| `BAYO_STEAM_ACHIEVEMENTS=1` | Enable opt-in native macOS Steam achievements (default `0`; also configurable in `F1` → `Steam`) |
| `BAYO_STEAM_ID` | SteamID64 (decimal or `0x…`) to use; defaults to the connected Steam account or the ID found in your saves |
| `BAYO_STRETCH=1` | Stretch the 16:9 image to the whole backbuffer instead of letterboxing |
| `BAYO_WINDOWED=1` | Same as `--windowed` |
| `BAYO_GOD_MODE=1` | Start with god mode enabled (toggle in game with `F10`) |
| `BAYO_HIT_KILL=1` | Start with one-hit kills enabled (toggle in game with `F6`) |
| `BAYO_SCREENSHOT=path` | Save a screenshot of the next frame |
| `BAYO_TRACE_FRAME=N` | Verbose D3D9 draw-call trace for one frame |

### Hotkeys

| Key | Action |
|---|---|
| `F1`, `Cmd+,`, `L1+R1+Options` | Open/close in-game Settings overlay (`General` / `Controller` / `Steam` tabs) |
| `F2` | Toggle High Refresh Rate (display Hz) vs stock 60 FPS live |
| `Alt+Enter`, `Cmd+Ctrl+F`, `F11` | Toggle fullscreen |
| `F8` | Cycle controller icon style (Auto → PS5 → Xbox) |
| `F9` | Dump one frame of D3D9 diagnostics + screenshot (to `/tmp`) |
| `F10` | Toggle god mode (infinite health) |
| `F6` | Toggle one-hit kills |
| `F7` | Cycle which effect shader is hidden (graphics debugging) |
| `F5` | Toggle white-texture rendering of the selected effect shader (shows its raw quad geometry) |

## 8. Saves & Steam Achievements

- **macOS:** `~/Library/Application Support/Bayonetta/` (`system_data`, `data00`–`data99`,
  `achievements.tsv`, `recompetta.ini`, plus `bayo.log`)
- **Windows (Steam):** `…/Steam/userdata/<SteamID3>/460790/remote/` or
  `%USERPROFILE%\Documents\Bayonetta\`

Just copy your Windows save files into the macOS folder. The port reads the SteamID
embedded in the saves and adopts it automatically, so saves from another account load
too (originals are backed up before any re-signing).

### Native macOS Steam Achievements (opt-in, unofficial)

Recompetta ships with an offline Steam shim by default — zero Valve binaries or SDK
headers are included in this repository. If you own Bayonetta on Steam and want
achievements earned in Recompetta to unlock on your real Steam profile:

1. Open the native macOS **Steam** app and log into the account that owns Bayonetta (`460790`).
   You do **not** need to add Recompetta as a Non-Steam game or copy `libsteam_api.dylib` —
   Recompetta loads Steam's own universal `steamclient.dylib` directly from your local
   Steam installation (`~/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamclient.dylib`).
2. Enable **Steam Achievements** in `F1` → **Steam** (saved to `recompetta.ini`), or launch
   with `BAYO_STEAM_ACHIEVEMENTS=1`.

**What to know before enabling:**
- **Unofficial integration:** This initializes an unofficial native macOS process as App ID
  `460790` against your local Steam client. Only achievements awarded by the game itself are
  forwarded; `ClearAchievement` and `ResetAllStats` are always blocked.
- **Presence & playtime:** While enabled and connected, Steam friends will see you playing
  Bayonetta and Steam may accrue playtime.
- **Saves stay local:** `ISteamRemoteStorage` is never forwarded to Steam Cloud. If existing
  saves carry a different real SteamID than your logged-in Steam account, Recompetta warns
  instead of silently re-signing them.
- **Offline ledger & backlog sync:** Even when Steam achievements are off or Steam is closed,
  game-awarded achievements are recorded in `~/Library/Application Support/Bayonetta/achievements.tsv`
  with an in-game Metal toast notification. Whenever you connect to Steam later, open
  `F1` → **Steam** → **Sync Offline Backlog** (with confirmation) to push earned offline
  achievements without double-unlocking or clearing anything.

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
