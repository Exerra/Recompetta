#!/usr/bin/env python3
"""
Self-contained Recompetta.app builder invoked by Recompetta Installer.app.

Takes the user's legally owned Bayonetta (Steam) game directory and the clean
runtime/tooling resources bundled inside Recompetta Installer.app, runs the full
static recompilation + shader/icon pipeline in an isolated temporary workspace,
compiles and links the native Apple Silicon executable, and installs a signed,
self-contained Recompetta.app to the chosen destination (default: /Applications).

Emits machine-readable progress lines to stdout:
    PROGRESS:<0..100>:<status text>
"""
import argparse
import concurrent.futures
import glob
import os
import plistlib
import resource
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time


def emit_progress(pct: int, msg: str) -> None:
    pct = max(0, min(100, int(pct)))
    print(f"PROGRESS:{pct}:{msg}", flush=True)


def log(msg: str) -> None:
    print(msg, flush=True)


def validate_game_dir(game_dir: str) -> None:
    exe_path = os.path.join(game_dir, "Bayonetta.exe")
    if not os.path.isfile(exe_path):
        raise RuntimeError(f"Bayonetta.exe was not found in:\n{game_dir}")

    with open(exe_path, "rb") as f:
        hdr = f.read(0x200)
    if len(hdr) < 0x40 or hdr[:2] != b"MZ":
        raise RuntimeError("Bayonetta.exe does not appear to be a valid Windows executable (missing MZ header).")
    e_lfanew = struct.unpack_from("<I", hdr, 0x3C)[0]
    with open(exe_path, "rb") as f:
        f.seek(e_lfanew)
        pe_hdr = f.read(24)
    if len(pe_hdr) < 24 or pe_hdr[:4] != b"PE\x00\x00":
        raise RuntimeError("Bayonetta.exe has an invalid PE header.")
    machine = struct.unpack_from("<H", pe_hdr, 4)[0]
    if machine != 0x014C:
        raise RuntimeError(f"Expected 32-bit x86 Bayonetta.exe (machine 0x014C), found 0x{machine:04X}.")

    shader_cpk = os.path.join(game_dir, "data", "data13.cpk")
    if not os.path.isfile(shader_cpk):
        raise RuntimeError(
            f"Missing game archive: {shader_cpk}\n"
            "Make sure you selected the Bayonetta folder containing both Bayonetta.exe and the data/ subfolder."
        )


def find_toolchain():
    # Strip any stale SDKROOT from the environment and pass `-sdk macosx` so
    # xcrun always resolves clang, ld, and the macOS SDK from the SAME active
    # developer directory (preventing Xcode clang + newer CLT SDK tapi mismatches).
    xcrun_env = os.environ.copy()
    xcrun_env.pop("SDKROOT", None)

    def xcrun_find(tool):
        for args in (["xcrun", "-sdk", "macosx", "--find", tool], ["xcrun", "--find", tool]):
            try:
                out = subprocess.check_output(args, stderr=subprocess.DEVNULL, text=True, env=xcrun_env).strip()
                if out and os.path.isfile(out):
                    return out
            except Exception:
                pass
        p = shutil.which(tool)
        return p

    clang = xcrun_find("clang")
    clangxx = xcrun_find("clang++")
    ar = xcrun_find("ar")
    codesign = shutil.which("codesign") or "/usr/bin/codesign"
    install_name_tool = xcrun_find("install_name_tool") or "/usr/bin/install_name_tool"

    if not clang or not clangxx:
        raise RuntimeError(
            "Apple Command Line Tools (clang) are not installed.\n"
            "Please install Xcode Command Line Tools first and try again."
        )

    sdk = None
    for args in (["xcrun", "-sdk", "macosx", "--show-sdk-path"], ["xcrun", "--show-sdk-path"]):
        try:
            cand = subprocess.check_output(args, stderr=subprocess.DEVNULL, text=True, env=xcrun_env).strip()
            if cand and os.path.isdir(cand):
                sdk = cand
                break
        except Exception:
            pass
    if not sdk or not os.path.isdir(sdk):
        raise RuntimeError(
            "macOS SDK not found. Please finish installing Xcode Command Line Tools and try again."
        )

    return {
        "clang": clang,
        "clangxx": clangxx,
        "ar": ar or "/usr/bin/ar",
        "codesign": codesign,
        "install_name_tool": install_name_tool,
        "sdk": sdk,
    }


def run_step(cmd, cwd=None, env=None, raise_stack=False):
    log(f"$ {' '.join(shlex.quote(str(c)) for c in cmd)}")

    def preexec():
        if raise_stack:
            try:
                soft, hard = resource.getrlimit(resource.RLIMIT_STACK)
                target = 16 * 1024 * 1024
                if hard != resource.RLIM_INFINITY:
                    target = min(target, hard)
                if soft < target:
                    resource.setrlimit(resource.RLIMIT_STACK, (target, hard))
            except Exception:
                pass

    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
        preexec_fn=preexec if raise_stack else None,
    )
    assert proc.stdout is not None
    for line in proc.stdout:
        print(line, end="", flush=True)
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"Command failed with exit code {rc}: {cmd[0]}")


def write_info_plist(plist_path: str, version: str = "1.0", has_asset_catalog: bool = False) -> None:
    info = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "BayonettaMac",
        "CFBundleIconFile": "Recompetta",
        "CFBundleIdentifier": "com.recompetta.recomp",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "Recompetta",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": version,
        "LSMinimumSystemVersion": "14.0",
        "LSApplicationCategoryType": "public.app-category.action-games",
        "NSHighResolutionCapable": True,
        "NSSupportsAutomaticGraphicsSwitching": True,
        "GCSupportsControllerUserInteraction": True,
    }
    if has_asset_catalog:
        info["CFBundleIconName"] = "Recompetta"
    with open(plist_path, "wb") as f:
        plistlib.dump(info, f)


def clone_or_copy(src: str, dst: str) -> None:
    """Copy a file or directory using APFS copy-on-write clone when on the same
    volume (instant, 0 extra bytes), falling back to ditto across volumes."""
    if os.path.exists(dst):
        if os.path.isdir(dst) and not os.path.islink(dst):
            shutil.rmtree(dst)
        else:
            os.unlink(dst)
    rc = subprocess.call(["/bin/cp", "-cR", src, dst], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if rc == 0:
        return
    if os.path.exists(dst):
        if os.path.isdir(dst) and not os.path.islink(dst):
            shutil.rmtree(dst)
        else:
            os.unlink(dst)
    run_step(["ditto", src, dst])


def path_is_inside(child: str, parent: str) -> bool:
    try:
        c = os.path.realpath(child)
        p = os.path.realpath(parent)
        return os.path.commonpath([c, p]) == p
    except ValueError:
        return False


def bundle_game_dir_into_app(game_dir: str, res_out: str) -> str:
    game_out = os.path.join(res_out, "GameFile")
    os.makedirs(game_out, exist_ok=True)
    for name in sorted(os.listdir(game_dir)):
        if name.startswith(".") or name.endswith(".app"):
            continue
        src = os.path.join(game_dir, name)
        dst = os.path.join(game_out, name)
        clone_or_copy(src, dst)
    if not os.path.isfile(os.path.join(game_out, "Bayonetta.exe")) or not os.path.isfile(os.path.join(game_out, "data", "data13.cpk")):
        raise RuntimeError("Bundled GameFile verification failed inside staged Recompetta.app.")
    return game_out


def install_bundle(stage_app: str, dest_app: str) -> None:
    dest_app = os.path.abspath(dest_app)
    dest_parent = os.path.dirname(dest_app)
    if not os.path.isdir(dest_parent) and os.access(os.path.dirname(dest_parent) or "/", os.W_OK):
        os.makedirs(dest_parent, exist_ok=True)

    if os.path.isdir(dest_parent) and os.access(dest_parent, os.W_OK):
        tmp_dest = os.path.join(dest_parent, f".Recompetta.installing.{os.getpid()}.app")
        if os.path.exists(tmp_dest):
            shutil.rmtree(tmp_dest)
        clone_or_copy(stage_app, tmp_dest)
        if os.path.exists(dest_app):
            shutil.rmtree(dest_app)
        os.rename(tmp_dest, dest_app)
        # Clear any quarantine flags on the freshly built local app
        subprocess.call(["xattr", "-dr", "com.apple.quarantine", dest_app],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return

    # Destination (such as /Applications on a non-admin account) requires admin privileges.
    # Copy to a sibling temp name first so existing dest_app is never deleted until the copy succeeds.
    log(f"Requesting administrator permission to install to {dest_app}...")
    tmp_dest = os.path.join(dest_parent, f".Recompetta.installing.{os.getpid()}.app")
    q_stage = shlex.quote(stage_app)
    q_tmp = shlex.quote(tmp_dest)
    q_dest = shlex.quote(dest_app)
    sh_cmd = (
        f"rm -rf {q_tmp} && "
        f"(/bin/cp -cR {q_stage} {q_tmp} 2>/dev/null || (rm -rf {q_tmp} && ditto {q_stage} {q_tmp})) && "
        f"rm -rf {q_dest} && mv {q_tmp} {q_dest} && "
        f"(xattr -dr com.apple.quarantine {q_dest} || true)"
    )
    applescript = f'do shell script "{sh_cmd.replace(chr(92), chr(92)*2).replace(chr(34), chr(92)+chr(34))}" with administrator privileges'
    rc = subprocess.call(["osascript", "-e", applescript])
    if rc != 0:
        raise RuntimeError(
            f"Could not write to {dest_app} (administrator permission was denied or failed).\n"
            "Try choosing a folder inside your home directory (such as Desktop or ~/Applications)."
        )


def save_game_dir_config(game_dir: str) -> None:
    home = os.path.expanduser("~")
    save_dir = os.path.join(home, "Library", "Application Support", "Bayonetta")
    os.makedirs(save_dir, exist_ok=True)
    cfg = os.path.join(save_dir, "game_dir.txt")
    with open(cfg, "w") as f:
        f.write(os.path.abspath(game_dir) + "\n")
    log(f"Saved game directory preference to {cfg}")


def build_all(game_dir: str, dest_app: str, res_dir: str, bundle_game: bool, save_cfg: bool, keep_work: bool) -> None:
    t0 = time.time()
    game_dir = os.path.abspath(game_dir)
    res_dir = os.path.abspath(res_dir)
    dest_app = os.path.abspath(dest_app)

    emit_progress(2, "Validating Bayonetta game files...")
    validate_game_dir(game_dir)

    # Upgrade safety: if the source game files live inside the destination app
    # we are about to replace, always preserve them inside the rebuilt bundle.
    if os.path.exists(dest_app) and path_is_inside(game_dir, dest_app) and not bundle_game:
        log("Source GameFile lives inside existing destination Recompetta.app; preserving bundled game files.")
        bundle_game = True

    emit_progress(4, "Checking Apple Silicon build toolchain...")
    tc = find_toolchain()
    log(f"Using clang: {tc['clang']}")
    log(f"Using SDK:   {tc['sdk']}")

    xrc_bin = os.path.join(res_dir, "bin", "xrc")
    icons_bin = os.path.join(res_dir, "bin", "gen_controller_icons")
    runtime_lib = os.path.join(res_dir, "lib", "libbayo_runtime.a")
    sdl_dylib = os.path.join(res_dir, "lib", "libSDL3.0.dylib")
    inc_runtime = os.path.join(res_dir, "include", "runtime")
    inc_xrc = os.path.join(res_dir, "include", "xrc")
    overrides_src = os.path.join(res_dir, "overrides", "Bayonetta")
    pipeline_dir = os.path.join(res_dir, "pipeline")
    icns_src = os.path.join(res_dir, "Recompetta.icns")
    assets_car_src = os.path.join(res_dir, "Assets.car")

    for req_path, label in [
        (xrc_bin, "xrc recompiler"),
        (runtime_lib, "libbayo_runtime.a"),
        (sdl_dylib, "libSDL3.0.dylib"),
        (inc_runtime, "runtime headers"),
        (inc_xrc, "XRC headers"),
        (overrides_src, "Bayonetta overrides"),
        (pipeline_dir, "pipeline scripts"),
    ]:
        if not os.path.exists(req_path):
            raise RuntimeError(f"Installer bundle is missing required resource ({label}): {req_path}")

    workdir = tempfile.mkdtemp(prefix="recompetta_build_")
    log(f"Working directory: {workdir}")

    try:
        recomp_dir = os.path.join(workdir, "recomp")
        ovr_dest = os.path.join(recomp_dir, "overrides", "Bayonetta")
        gen_src_dir = os.path.join(recomp_dir, "gen", "src")
        build_dir = os.path.join(workdir, "build")
        obj_dir = os.path.join(build_dir, "obj")
        os.makedirs(gen_src_dir, exist_ok=True)
        os.makedirs(obj_dir, exist_ok=True)
        shutil.copytree(overrides_src, ovr_dest)

        env = os.environ.copy()
        env["BAYO_WORK_DIR"] = workdir
        env["BAYO_GAME_DIR"] = game_dir
        env["BAYO_NO_METALLIB"] = "1"
        env["XRC_STACK"] = "0"
        env["XRC_DIRECT_ABI"] = "0"
        env["XRC_XMASK"] = "0"
        env["PYTHONUNBUFFERED"] = "1"

        py = sys.executable

        # Step 1: Function map
        emit_progress(7, "Analyzing Bayonetta.exe function map...")
        run_step([py, os.path.join(pipeline_dir, "gen_func_map.py")], env=env)

        # Step 2: Static recompilation with XRC
        emit_progress(12, "Translating x86 code to C with XRC...")
        run_step(
            [
                xrc_bin,
                "--exe", os.path.join(game_dir, "Bayonetta.exe"),
                "--override", "Bayonetta",
                "--all",
                "--out", "gen/src",
                "--table", "gen/xrc_table.c",
                "--report", "coverage.tsv",
            ],
            cwd=recomp_dir,
            env=env,
            raise_stack=True,
        )

        # Step 3: Post-process jump table, trainers, and High Refresh Rate patches
        emit_progress(18, "Applying jump-table and High Refresh Rate patches...")
        run_step([py, os.path.join(pipeline_dir, "patch_recomp_gen.py")], env=env)
        run_step([py, os.path.join(pipeline_dir, "apply_hrr_patches.py")], env=env)

        # Step 4: Extract shaders & UI textures, translate shaders to Metal
        emit_progress(22, "Extracting shaders and translating to Apple Metal...")
        run_step([py, os.path.join(pipeline_dir, "extract_assets.py")], env=env)
        run_step([py, os.path.join(pipeline_dir, "compile_shaders_msl.py"), "--no-metallib"], env=env)

        # Step 5: Generate PS5 DualSense icons (optional, non-fatal if non-US copy)
        ps5_icons_dir = os.path.join(build_dir, "ps5_icons")
        core6 = os.path.join(build_dir, "ui_dds", "core_6.dds")
        core5 = os.path.join(build_dir, "ui_dds", "core_5.dds")
        if os.path.isfile(icons_bin) and os.path.isfile(core6) and os.path.isfile(core5):
            emit_progress(26, "Generating PS5 DualSense controller icons...")
            try:
                run_step([icons_bin, core6, core5, ps5_icons_dir], env=env)
            except Exception as e:
                log(f"Warning: PS5 icon generation failed (falling back to Xbox prompts): {e}")

        # Step 6: Compile generated C sources in parallel across all Apple Silicon cores
        page_sources = sorted(glob.glob(os.path.join(gen_src_dir, "page_*.c")))
        extra_sources = [
            os.path.join(recomp_dir, "gen", "xrc_table.c"),
            os.path.join(gen_src_dir, "overrides", "ovr_crt.c"),
        ]
        all_sources = page_sources + extra_sources
        total_src = len(all_sources)
        if total_src < 10:
            raise RuntimeError(f"Expected ~156 generated C sources, found only {total_src}.")

        ncpu = os.cpu_count() or 4
        log(f"Compiling {total_src} generated C files using {ncpu} CPU cores...")
        emit_progress(28, f"Compiling game code (0 / {total_src})...")

        base_cflags = [
            tc["clang"],
            "-arch", "arm64",
            "-mmacosx-version-min=14.0",
            "-isysroot", tc["sdk"],
            "-std=gnu11",
            "-O2",
            "-fno-strict-aliasing",
            "-fwrapv",
            "-ffp-contract=off",
            "-DXRC_NO_FIXED_BASE",
            "-w",
            f"-I{inc_runtime}",
            f"-I{inc_xrc}",
        ]

        obj_paths = []
        compile_jobs = []
        for idx, src in enumerate(all_sources):
            obj = os.path.join(obj_dir, f"{idx:04d}_{os.path.basename(src)}.o")
            obj_paths.append(obj)
            compile_jobs.append((src, obj))

        def compile_one(pair):
            src, obj = pair
            cmd = base_cflags + ["-c", src, "-o", obj]
            res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            if res.returncode != 0:
                raise RuntimeError(f"Failed compiling {os.path.basename(src)}:\n{res.stdout}")
            return src

        completed = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=ncpu) as pool:
            futs = [pool.submit(compile_one, job) for job in compile_jobs]
            for fut in concurrent.futures.as_completed(futs):
                fut.result()
                completed += 1
                if completed % 4 == 0 or completed == total_src:
                    pct = 28 + int((completed / total_src) * 58)  # 28 -> 86
                    emit_progress(pct, f"Compiling game code ({completed} / {total_src})...")

        # Step 7: Archive recompiled objects and link final native Apple Silicon binary
        emit_progress(88, "Linking native Apple Silicon binary...")
        recomp_a = os.path.join(build_dir, "libbayo_recomp.a")
        # Create static archive in chunks to avoid any argv limit
        chunk = 64
        for i in range(0, len(obj_paths), chunk):
            run_step([tc["ar"], "rcs", recomp_a] + obj_paths[i : i + chunk])

        out_bin = os.path.join(build_dir, "BayonettaMac")
        link_cmd = [
            tc["clangxx"],
            "-arch", "arm64",
            "-mmacosx-version-min=14.0",
            "-isysroot", tc["sdk"],
            f"-Wl,-force_load,{runtime_lib}",
            recomp_a,
            sdl_dylib,
            "-framework", "Cocoa",
            "-framework", "Metal",
            "-framework", "QuartzCore",
            "-framework", "AudioToolbox",
            "-framework", "CoreGraphics",
            "-framework", "Foundation",
            "-lm",
            "-lpthread",
            "-Wl,-stack_size,0x1000000",
            "-Wl,-rpath,@executable_path/../Frameworks",
            "-o", out_bin,
        ]
        run_step(link_cmd)

        # Step 8: Assemble self-contained Recompetta.app bundle
        emit_progress(93, "Packaging and signing Recompetta.app...")
        stage_app = os.path.join(workdir, "stage", "Recompetta.app")
        macos_dir = os.path.join(stage_app, "Contents", "MacOS")
        fw_dir = os.path.join(stage_app, "Contents", "Frameworks")
        res_out = os.path.join(stage_app, "Contents", "Resources")
        icons_out = os.path.join(res_out, "assets", "icons", "ps5")
        os.makedirs(macos_dir, exist_ok=True)
        os.makedirs(fw_dir, exist_ok=True)
        os.makedirs(icons_out, exist_ok=True)

        app_bin = os.path.join(macos_dir, "BayonettaMac")
        shutil.copy2(out_bin, app_bin)
        os.chmod(app_bin, 0o755)

        app_sdl = os.path.join(fw_dir, "libSDL3.0.dylib")
        shutil.copy2(sdl_dylib, app_sdl)
        os.chmod(app_sdl, 0o755)

        # Ensure executable references bundled @executable_path/../Frameworks/libSDL3.0.dylib
        run_step([tc["install_name_tool"], "-id", "@executable_path/../Frameworks/libSDL3.0.dylib", app_sdl])
        otool_out = subprocess.check_output(["otool", "-L", app_bin], text=True)
        for line in otool_out.splitlines():
            tok = line.strip().split(" ")[0]
            if "libSDL3" in tok and tok != "@executable_path/../Frameworks/libSDL3.0.dylib":
                run_step([tc["install_name_tool"], "-change", tok, "@executable_path/../Frameworks/libSDL3.0.dylib", app_bin])

        shutil.copy2(os.path.join(build_dir, "bayonetta_shaders.metal"), os.path.join(res_out, "bayonetta_shaders.metal"))
        shutil.copy2(os.path.join(build_dir, "bayonetta_shaders_index.tsv"), os.path.join(res_out, "bayonetta_shaders_index.tsv"))

        if os.path.isdir(ps5_icons_dir):
            for png in glob.glob(os.path.join(ps5_icons_dir, "*.png")):
                shutil.copy2(png, icons_out)

        if os.path.isfile(icns_src):
            shutil.copy2(icns_src, os.path.join(res_out, "Recompetta.icns"))

        has_asset_catalog = False
        if os.path.isfile(assets_car_src):
            shutil.copy2(assets_car_src, os.path.join(res_out, "Assets.car"))
            has_asset_catalog = True

        if bundle_game:
            emit_progress(94, "Bundling Bayonetta game files into Recompetta.app...")
            t_clone = time.time()
            bundle_game_dir_into_app(game_dir, res_out)
            log(f"Bundled GameFile into staged app in {time.time() - t_clone:.1f}s")

        app_version = "1.0"
        version_file = os.path.join(res_dir, "VERSION")
        if os.path.isfile(version_file):
            with open(version_file, "r", encoding="utf-8") as vf:
                v = vf.read().strip()
                if v:
                    app_version = v

        write_info_plist(
            os.path.join(stage_app, "Contents", "Info.plist"),
            app_version,
            has_asset_catalog=has_asset_catalog,
        )
        emit_progress(95, "Signing Recompetta.app...")
        t_sign = time.time()
        run_step([tc["codesign"], "--force", "--deep", "--sign", "-", stage_app])
        log(f"Signed Recompetta.app in {time.time() - t_sign:.1f}s")

        # Step 9: Install to destination
        emit_progress(97, f"Installing to {dest_app}...")
        install_bundle(stage_app, dest_app)

        if save_cfg:
            final_game_dir = os.path.join(dest_app, "Contents", "Resources", "GameFile") if bundle_game else game_dir
            save_game_dir_config(final_game_dir)

        elapsed = time.time() - t0
        log(f"Build complete in {elapsed:.1f}s -> {dest_app}")
        emit_progress(100, f"Done! Installed Recompetta.app ({elapsed:.0f}s)")
    finally:
        if keep_work:
            log(f"Keeping working directory: {workdir}")
        else:
            shutil.rmtree(workdir, ignore_errors=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Build native Recompetta.app from local Bayonetta game files.")
    ap.add_argument("--game-dir", required=True, help="Directory containing Bayonetta.exe and data/")
    ap.add_argument("--dest-app", required=True, help="Destination path for Recompetta.app (e.g. /Applications/Recompetta.app)")
    ap.add_argument("--resources-dir", required=True, help="Path to Recompetta Installer.app/Contents/Resources")
    ap.add_argument("--bundle-game-files", dest="bundle_game_files", action="store_true", default=True,
                    help="Copy/clone Bayonetta game files into Recompetta.app/Contents/Resources/GameFile (default)")
    ap.add_argument("--no-bundle-game-files", dest="bundle_game_files", action="store_false",
                    help="Keep game files external instead of bundling them into Recompetta.app")
    ap.add_argument("--no-save-game-dir", action="store_true", help="Do not overwrite ~/Library/Application Support/Bayonetta/game_dir.txt")
    ap.add_argument("--keep-work", action="store_true", help="Keep temporary build directory for debugging")
    args = ap.parse_args()

    try:
        build_all(
            game_dir=args.game_dir,
            dest_app=args.dest_app,
            res_dir=args.resources_dir,
            bundle_game=args.bundle_game_files,
            save_cfg=not args.no_save_game_dir,
            keep_work=args.keep_work,
        )
        return 0
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
