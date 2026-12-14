<div align="center">

<img src="assets/icons/Recompetta.png" width="112" alt="Recompetta icon">

# Recompetta

**A native Apple Silicon port of Bayonetta (Steam) for macOS.**

Statically recompiled from the original 32-bit x86 `Bayonetta.exe` into C and paired with a hand-written Apple Metal, CoreAudio, and SDL3 runtime — no Wine, CrossOver, DXVK, or Rosetta.

[Download Latest Release](https://github.com/Exerra/Recompetta/releases/latest) · [Quick Install](#quick-install) · [Features](#whats-new-over-the-pc-release) · [Steam Integration](#saves--native-steam-integration) · [Build from Source](#building-from-source)

</div>

---

> **Status: Playable.** Recompetta should work well on Apple Silicon, and in my testing it has worked well end-to-end — Metal rendering, high refresh rate gameplay, audio, DualSense & Xbox controllers, saves, and optional Steamworks features are all working. If you do run into any issues, bug reports and pull requests are always welcome.
>
> **No game data is included.** You must own a legitimate Steam copy of Bayonetta (App ID `460790`) and provide your own files.

---

## Quick Install

The fastest way to play is the **Recompetta Installer** from [GitHub Releases](https://github.com/Exerra/Recompetta/releases/latest) (`Recompetta-Installer-macOS.dmg` or `.zip`).

The installer contains **zero copyrighted game code or assets**. It ships the clean macOS runtime, SDL3, and XRC, then locally recompiles your own Bayonetta files into a native `Recompetta.app` in about a minute — no Homebrew, CMake, Ninja, or Odin required.

1. **Open `Recompetta Installer.app`.**
   Ad-hoc signed builds trigger macOS Gatekeeper on first launch: open **System Settings → Privacy & Security → Open Anyway**, or run once in Terminal:
   ```sh
   xattr -dr com.apple.quarantine "Recompetta Installer.app"
   ```
2. **Install Command Line Tools (if prompted).**
   If Apple's Command Line Tools aren't installed yet, click **Install Tools…** right in the installer window.
3. **Provide or download your Bayonetta files.**
   - **Download directly in the installer:** Click **Download from Steam…** to sign in with the **Steam Mobile App (QR code)** or your **Steam username & password** (with Steam Guard 2FA). The installer downloads the official native Apple Silicon [SteamRE/DepotDownloader](https://github.com/SteamRE/DepotDownloader) on demand (SHA-256 verified), fetches your owned Windows copy of Bayonetta (`460790` / depot `460792`, ~10.5 GB), and automatically cleans up the temporary cache after bundling.
   - **Or use an existing folder:** Drag your Steam `Bayonetta` folder (`Bayonetta.exe` + `data/`) onto the window or click **Choose Folder…**. Existing Steam, CrossOver, Whisky, and `GameFile` installs are detected automatically.
4. **Install `Recompetta.app`.**
   Install straight into `/Applications` or save to a folder of your choice. Keep **Copy game files into Recompetta.app** checked (uses instant zero-copy APFS cloning on the same drive) for a single self-contained app bundle.
5. **Upgrading later is effortless.**
   Run a newer `Recompetta Installer.app` anytime — it detects your existing `/Applications/Recompetta.app` and preserves its bundled game files automatically.

Saves, settings (`recompetta.ini`), offline achievements (`achievements.tsv`), and logs (`bayo.log`) live in `~/Library/Application Support/Bayonetta/`.

---

## What's New Over the PC Release

Because Recompetta compiles `Bayonetta.exe` natively to ARM64 and owns the graphics, timing, audio, and input layers, it fixes long-standing quirks of the 2017 PC release and adds modern macOS features on top.

### Native Apple Silicon & Metal Rendering
- **Direct3D 9Ex → Apple Metal** with all 568 Shader Model 3.0 shaders compiled ahead of time — zero shader-compilation stutter and no translation layers.
- **Rendering & accuracy fixes:**
  - Corrected D3D9 half-pixel center offset in Metal vertex shaders, eliminating cubemap seams on character skin.
  - Implemented **User Clip Plane 0** (`[[clip_distance]]`) so mirror and window reflections clip properly.
  - Implemented **D3D9 depth bias & slope-scaled depth bias** scaled to Metal's depth format to eliminate z-fighting on decals and shadows.
  - Scaled pixel-shader screen-size constants (`c194`) above 720p so Depth of Field and shadow filters keep their intended screen-space tap widths at high resolutions.
- **Native macOS Fullscreen Spaces** alongside crisp borderless/windowed modes.

### High Refresh Rate, Graphics & Quality-of-Life Fixes
- **Native High Refresh Rate (up to 480 Hz / 120 Hz ProMotion):** Gameplay runs natively at your display's refresh rate at true 1.0× speed — with corrected dodge, combo, and prompt timers plus sub-millisecond frame pacing — while QTEs and audio keep exact original sync. Switch between display Hz and stock 60 FPS live with `F2`.
- **60 FPS Cutscenes:** Optional toggle coordinated with the high refresh rate timer so real-time cutscenes play at a smooth 60 FPS.
- **Higher-Resolution Post-Processing:** Independently scale **DoF / Bloom** and **Shadow Filter** render targets so effects stay sharp above 720p.
- **Live Camera FOV Override:** Adjust gameplay field of view on the fly (`Default`, `45°`–`90°`).
- **Quality-of-Life Toggles:** **Skip Intro Movies** (enabled by default), **Hide Gameplay HUD** (`GRAPHIC_NO_DISP_HUD`), and **Disable Scene Gradient** (BayoHook patch).
- **Save Reliability Fix:** Keeps Bayonetta's duplicate `system_data` copies synchronized across Options tabs so in-game settings never desync or revert.

### PS5 DualSense & Controller Support
- Works out of the box over **USB and Bluetooth** via SDL3 with Xbox, DualShock 4, PS5 DualSense, DualSense Edge, keyboard, and mouse.
- **Adaptive Triggers (L2/R2):** Tactile dodge and weapon-set clicks, heavier resistance warning before the 5th-dodge recovery penalty, Bat Within snap detent, Witch Time snap-release + resonant pulse, progressive weapon-charge tension, Torture/Climax QTE trigger rumble, and gentle menu guards. Supports `Off / Light / Medium / Strong` scaling with automatic fallback to Xbox One/Series impulse trigger rumble.
- **Dynamic Lightbar & Player LEDs:** Reacts in real time to Witch Time (lavender-white flash → Umbran violet), low health (red pulse), active combat, QTEs, cutscenes, pause, and menus — plus a `Health` gradient mode, `Fixed Color` presets, brightness control, 5-dot player slot LEDs, and automatic restore to PlayStation Player 1 blue on exit or disconnect.
- **Tuned Rumble & Diagnostics:** Custom DualSense actuator curve with `0%–100%` strength slider, plus live battery percentage, charging indicator, USB/Bluetooth badge, and capability readouts in the overlay.
- **Retina PS5 / Xbox Button Prompts:** Automatically switches in-game HUD and QTE prompts to crisp PS5 DualSense glyphs when a PlayStation controller is connected (or cycle live with `F8`), generated locally from your own UI textures without modifying game archives.

### Four-Tab Metal Settings Overlay (`F1`, `Cmd+,`, or `L1+R1+Options`)
A Retina UI rendered straight into Metal with zero overhead when closed. Every change applies live and saves automatically to `recompetta.ini`:

| Tab | What's inside |
|---|---|
| **General** | Frame rate presets (`Auto` / `60`–`240`), controller icon style, fullscreen/windowed toggle, live FPS, and practice cheats (`God Mode`, `One-Hit Kill`) |
| **Graphics** | DoF/Bloom & Shadow Filter resolution scaling, Skip Intro Movies, live Camera FOV (`45°`–`90°`), Hide Gameplay HUD, Disable Scene Gradient, and 60 FPS Cutscenes |
| **Controller** | Rumble strength, DualSense lightbar mode/color/brightness, adaptive trigger intensity, player LEDs, exit LED restore, and live battery/connection telemetry |
| **Steam** | Opt-in Steam integration toggle, opt-in Steam Cloud Saves toggle, reconnect button, offline achievement backlog sync, and achievement unlock toast toggle |

### Opt-In Native macOS Steamworks
Recompetta runs **100% offline by default** and bundles zero Valve binaries or SDK headers. If you want native Steam integration, enable it in `F1` → **Steam** and it talks directly to your already-installed macOS Steam client (`steamclient.dylib`) — supporting **all 50 achievements** (with Metal unlock toasts and offline backlog sync), **native Steam Leaderboards**, and **opt-in Steam Cloud Saves** (off by default).

---

## Controls, Hotkeys & Options

### Hotkeys

| Key | Action |
|---|---|
| `F1`, `Cmd+,`, `L1+R1+Options` | Open / close the in-game Settings overlay (`General` · `Graphics` · `Controller` · `Steam`) |
| `F2` | Toggle High Refresh Rate (display Hz) vs. stock 60 FPS live |
| `Alt+Enter`, `Cmd+Ctrl+F`, `F11` | Toggle fullscreen |
| `F8` | Cycle controller button prompts (`Auto` → `PS5` → `Xbox`) |
| `F10` | Toggle God Mode (infinite health) |
| `F6` | Toggle One-Hit Kill |
| `F9` | Dump one frame of D3D9 diagnostics + screenshot to `/tmp` |
| `F7` | Cycle hidden effect shader (graphics debugging) |
| `F5` | Toggle white-texture rendering for the selected effect shader (raw quad geometry) |

### Command-Line Options

| Flag | Description |
|---|---|
| `--game-dir=DIR` | Path to game data (defaults to `GameFile` inside/beside the app, else repo root) |
| `--windowed` / `--fullscreen` | Start windowed or fullscreen (fullscreen is default) |
| `--fps=auto\|N` | Target gameplay frame rate (`auto` matches display Hz; `60` = stock 60 FPS) |
| `--no-hrr` | Disable High Refresh Rate and run at stock 60 FPS |
| `--icons=auto\|ps5\|xbox` | Controller prompt style (`auto` detects connected pad) |
| `--trace-imports` | Log Win32/CRT import calls |
| `--log-icons` | Log UI texture hashes considered for controller icon overrides |

### Environment Variables

| Variable | Description |
|---|---|
| `BAYO_GAME_DIR` | Override the game data directory (same as `--game-dir`) |
| `BAYO_STEAM_ACHIEVEMENTS=1` | Enable opt-in native macOS Steam integration (default `0`; also in `F1` → `Steam`) |
| `BAYO_STEAM_CLOUD=1` | Enable opt-in Steam Cloud Saves when Steam is connected (default `0`; also in `F1` → `Steam`) |
| `BAYO_STEAM_ID` | Force a specific SteamID64 (decimal or `0x…`); defaults to connected Steam account or save ID |
| `BAYO_STEAMCLIENT_DYLIB` | Custom path to `steamclient.dylib` if Steam is installed in a non-standard location |
| `BAYO_WINDOWED=1` | Start windowed (same as `--windowed`) |
| `BAYO_STRETCH=1` | Stretch the 16:9 image to fill the backbuffer instead of letterboxing |
| `BAYO_GOD_MODE=1` | Start with God Mode enabled (`F10`) |
| `BAYO_HIT_KILL=1` | Start with One-Hit Kill enabled (`F6`) |
| `BAYO_SCREENSHOT=path` | Capture the next frame to a file |
| `BAYO_TRACE_FRAME=N` | Dump a verbose D3D9 draw-call trace for frame `N` |

---

## Saves & Native Steam Integration

### Save Locations & Importing Windows Saves
- **macOS (Recompetta):** `~/Library/Application Support/Bayonetta/` (`system_data`, `data00`–`data99`, `achievements.tsv`, `recompetta.ini`, `bayo.log`)
- **Windows (Steam):** `…/Steam/userdata/<SteamID3>/460790/remote/` or `%USERPROFILE%\Documents\Bayonetta\`

To migrate a Windows save, copy your files straight into the macOS folder. Recompetta reads the SteamID embedded in the saves and adopts it automatically (backing up the originals before any re-signing). If you enable real Steam integration and your local saves belong to a *different* real Steam account, Recompetta warns you instead of silently re-signing them.

### Setting Up Native macOS Steamworks (Opt-In, Unofficial)
1. Launch the native macOS **Steam** app and sign into the account that owns Bayonetta (`460790`). You do **not** need to add Recompetta as a Non-Steam game or drop in `libsteam_api.dylib` — Recompetta loads Steam's own universal `steamclient.dylib` directly from `~/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamclient.dylib`.
2. Turn on **Steam Achievements** in `F1` → **Steam** (saved to `recompetta.ini`), or launch with `BAYO_STEAM_ACHIEVEMENTS=1`.
3. *(Optional)* Turn on **Steam Cloud Saves** in `F1` → **Steam** (or `BAYO_STEAM_CLOUD=1`) if you want `ISteamRemoteStorage` to sync saves with Steam Cloud.

**Good to know before opting in:**
- **Unofficial integration:** Runs an unofficial native macOS process as App ID `460790` against your local Steam client. Only achievements awarded by the game itself are forwarded; `ClearAchievement` and `ResetAllStats` are permanently blocked.
- **Presence & playtime:** While connected, Steam friends will see you playing Bayonetta and Steam may track playtime.
- **Leaderboards:** Score uploads and leaderboard queries work natively whenever Steam is connected.
- **Local saves by default:** Steam Cloud Saves are **off by default** so nothing touches your cloud storage unless you explicitly opt in.
- **Offline ledger & backlog sync:** Even offline or with Steam disabled, unlocked achievements are logged locally in `achievements.tsv` with Metal toast popups. Connect to Steam later and use `F1` → **Steam** → **Sync Offline Backlog** (with confirmation) to push missed unlocks without duplicates.

---

## Building from Source

### 1. Prerequisites
- Apple Silicon Mac (M1 or newer), macOS 14+
- Xcode Command Line Tools (provides `clang` and the macOS SDK)
- Python 3
- Homebrew packages:
  ```sh
  brew install cmake ninja sdl3
  ```
- [Odin](https://odin-lang.org/) — only needed if building XRC from source (a prebuilt `xrc` binary works too)

### 2. Supply Your Game Files
Copy your unpacked Steam Bayonetta installation into `GameFile/` at the repository root (git-ignored and never modified):

```text
GameFile/
├── Bayonetta.exe          # 32-bit Windows executable (unpacked)
└── data/                  # .cpk archives, movies, se/, bgm/, ...
```

<details>
<summary>Fetching your owned files directly with DepotDownloader (no Windows PC needed)</summary>

```sh
brew install steamre/tools/depotdownloader
DepotDownloader -app 460790 -depot 460792 -username <your-steam-username> -remember-password -dir GameFile
```

Replace `<your-steam-username>` with your Steam login; you'll be prompted for your password and Steam Guard code. Drop `-depot 460792` to fetch all depots for the app. Only download content you own.

</details>

### 3. Get XRC (Static Recompiler)
[XRC](https://github.com/ps4star/XRC) is cloned separately rather than vendored:

```sh
git clone https://github.com/ps4star/XRC.git third_party/XRC
third_party/XRC/build.sh          # requires Odin on PATH (or use tools/build_xrc.sh)
```

### 4. Recompile `Bayonetta.exe` to C
```sh
# Build the function map & XRC config
python3 tools/gen_func_map.py

# Lift all functions into recomp/gen/src/page_*.c and xrc_table.c
cd recomp
ulimit -s 16384                   # XRC recurses deeply
XRC_STACK=0 XRC_XMASK=0 ../third_party/XRC/xrc --exe ../GameFile/Bayonetta.exe \
    --override Bayonetta --all --out gen/src --table gen/xrc_table.c --report coverage.tsv
cd ..

# REQUIRED post-processing (jump-table completion, trainers/fixes, High Refresh Rate)
python3 tools/patch_recomp_gen.py
python3 tools/apply_hrr_patches.py
```

> **Important:** Re-run `patch_recomp_gen.py` and `apply_hrr_patches.py` after every regeneration. XRC only emits the first 512 cases of Bayonetta's 5,245-entry boot dispatcher jump table; `patch_recomp_gen.py` reads the full table from `Bayonetta.exe` to prevent startup/menu crashes and hooks the runtime toggles.

`recomp/gen/` is generated and git-ignored; `recomp/overrides/Bayonetta/` holds the hand-written overrides (`ovr_crt.c`, `xrc.cfg`, `overrides.tsv`).

### 5. Extract & Translate Shaders to Metal
```sh
python3 tools/extract_assets.py        # shader.dat from data13.cpk -> build/shaders_dxbc
python3 tools/compile_shaders_msl.py   # DX9 SM3.0 -> build/bayonetta_shaders.metal
```

*(Optional)* Generate Retina PS5 controller button prompts from your UI textures into `assets/icons/ps5/` using `tools/gen_controller_icons.m` (git-ignored; without them the game uses the original Xbox prompts).

### 6. Build & Run
```sh
cmake -S . -B build -G Ninja
ninja -C build

# Run directly
./build/BayonettaMac --game-dir=./GameFile

# Or package a local self-contained Recompetta.app
tools/package_app.sh
open Recompetta.app
```

### Building a Redistributable Release Installer
```sh
tools/make_release.sh
```
Compiles the clean runtime static library (`libbayo_runtime.a`, with zero generated game headers), bundles `xrc`, `libSDL3.0.dylib`, and the native Cocoa installer into `dist/Recompetta Installer.app`, audits the bundle to confirm zero copyrighted files are present, and produces `dist/Recompetta-Installer-macOS.dmg` and `.zip`.

---

## Debugging & Repository Layout

- **Runtime log:** Every run mirrors `stderr` to `~/Library/Application Support/Bayonetta/bayo.log`.
- **Crash logs:** Standard macOS reports in `~/Library/Logs/DiagnosticReports/`.
- **Frame capture:** Press `F9` in-game to dump draw calls, active shaders, textures, and a screenshot to `/tmp`.

```text
runtime/               macOS runtime (D3D9→Metal, CoreAudio, SDL3/DualSense, Win32/CRT/Steam shims, overlay, fixes)
recomp/overrides/      XRC game overrides (config, overrides.tsv, ovr_crt.c)
recomp/gen/            Generated C output from XRC (git-ignored)
tools/                 Function map, post-processing patches, shader compiler, asset extraction, installer & packaging
assets/                App icon and locally generated PS5 prompt atlases (PS5 PNGs git-ignored)
third_party/XRC/       Static recompiler (cloned separately)
GameFile/              Your own Bayonetta install (git-ignored)
```

---

## License & Credits

Recompetta is licensed under the **GNU General Public License v3.0 or later** ([`LICENSE`](LICENSE)), with an additional permission under GPLv3 Section 7 allowing runtime loading of Valve's `steamclient.dylib` from the user's own Steam installation. See [`NOTICE.md`](NOTICE.md) for the full Section 7 exception and third-party attributions, including:

- **[Scarborough](https://github.com/Zexyen/scarborough)** (GPL-3.0-or-later) — portions of the D3D9 rendering fixes, graphics/gameplay toggles, and Steamworks bridge are adapted from Scarborough.
- **Bayonetta High Refresh Rate / FPS Fix 1.2.0** (0BSD) — adapted for Recompetta's native high refresh rate timing runtime.
- **[XRC](https://github.com/ps4star/XRC)** (The Unlicense) — static x86-to-C recompiler.
- **[SDL3](https://libsdl.org/)** (zlib License) — input and DualSense controller backend.
- **[DepotDownloader](https://github.com/SteamRE/DepotDownloader)** (GPL-2.0) — optionally downloaded on demand by the installer (SHA-256 verified, not bundled) to fetch your owned Steam copy of Bayonetta.

> **Legal:** This repository contains no copyrighted game code, data, or assets from Bayonetta, and no binaries or SDK headers from Valve. Bayonetta is a trademark of SEGA. Recompetta is an independent fan project and is not affiliated with SEGA, PlatinumGames, or Valve.
