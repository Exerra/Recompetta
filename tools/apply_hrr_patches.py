#!/usr/bin/env python3
"""Apply Bayonetta High Refresh Rate / Display FPS patches to XRC-lifted recomp/gen/src/page_*.c.

Adapted from Bayonetta High Refresh Rate / FPS Fix 1.2.0 (0BSD License) for Recompetta's
static ARM64 recompilation. Idempotent: safe to re-run after regenerating recomp/gen/.

Usage:
    python3 tools/apply_hrr_patches.py && cmake --build build -j
"""
import glob
import os
import pathlib
import re
import sys

ROOT = pathlib.Path(os.environ.get("BAYO_WORK_DIR") or pathlib.Path(__file__).resolve().parent.parent)
GEN_DIR = ROOT / "recomp" / "gen" / "src"
MARKER = "/* BAYO_HRR_PATCHED_V1 */"

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from hrr_tables import (
    HELD_TICK_RANGES,
    REDIRECT_BIKE_GROUND,
    REDIRECT_FACTOR,
    REDIRECT_LINEAR,
)

BG_EVENT_SITES = {
    0x006044F1, 0x005B8BDE, 0x005B9357, 0x005B9B18,
    0x005B9332, 0x005AC792, 0x005AC521, 0x005E1FCC,
    0x005B1660, 0x00609716, 0x00606F76, 0x005E8309,
}

# Reload hooks: va -> (countdown_idx, stock_len_off, dst_off, reg)
RELOAD_HOOKS = {
    0x008BE2BF: (0, 0x9398C, 0x93980, "r_ecx"),
    0x008BE390: (1, 0x93990, 0x93984, "r_edx"),
    0x008BE477: (2, 0x93994, 0x93988, "r_eax"),
    0x008BE561: (3, 0x9398C, 0x93998, "r_ecx"),
}

# Countdown tick hooks: va -> countdown_idx (all operate on [r_ebx + off] += r_edi)
TICK_HOOKS = {
    0x008BE60E: 0,
    0x008BE61C: 1,
    0x008BE62A: 2,
    0x008BE638: 3,
    0x008BE572: 4,
    0x008BE580: 5,
    0x008BE646: 6,
}

FLOOR_PLATE_VAS = {0x00B67E24, 0x00BA5DE9, 0x00BA5F6E}
KBD_TURN_VAS = {0x00A902C3, 0x00A902FB, 0x00A9053C}

VA_LINE_RE = re.compile(r"^\s*/\*\s+([0-9a-f]{8})\s+([a-z]+)\b")
LABEL_RE = re.compile(r"^\s*L_[0-9a-f]+")
HEX_CONST_RE = re.compile(r"(_s\.u\[0\]|X\[\d+\]\.u\[0\])\s*=\s*(0x[0-9a-f]+u);")


def find_insn_end(lines, start_idx, end_va=None):
    """Return index of first line belonging to the next instruction (>= end_va if given) or label."""
    j = start_idx + 1
    while j < len(lines):
        m = VA_LINE_RE.match(lines[j])
        if m:
            if end_va is None or int(m.group(1), 16) >= end_va:
                break
        if LABEL_RE.match(lines[j]):
            break
        if lines[j].startswith("}"):
            break
        j += 1
    return j


def find_call_or_inline_end(lines, start_idx):
    """Find the end line (exclusive) of either an XCALL* block or an inlined {{ ... LX_... }} block."""
    if start_idx + 1 < len(lines) and "/* inlined " in lines[start_idx + 1]:
        for j in range(start_idx + 2, min(start_idx + 200, len(lines))):
            if ": ; }}" in lines[j]:
                return j + 1
        raise RuntimeError(f"Unclosed inlined block at line {start_idx + 1}")
    # Direct XCALL block: ends at 'if (r_esp >= x_s_) ... }'
    for j in range(start_idx + 1, min(start_idx + 12, len(lines))):
        if "if (r_esp >= x_s_)" in lines[j] and lines[j].rstrip().endswith("}"):
            return j + 1
    raise RuntimeError(f"Unclosed XCALL block at line {start_idx + 1}")


def patch_file(path, stats):
    text = path.read_text()
    if MARKER in text:
        return False

    lines = text.splitlines(keepends=True)
    out = []
    modified = False
    i = 0
    n = len(lines)

    while i < n:
        ln = lines[i]

        # 0. Stock 30 FPS / 60 FPS frame limiters (xf_00c54340 & xf_00c54430): early return when HRR owns timing
        if "XRC_FN_ENTER(0xc54340u)" in ln or "XRC_FN_ENTER(0xc54430u)" in ln:
            out.append(ln)
            i += 1
            if i < n and "XRC_XENTRY" in lines[i]:
                out.append(lines[i])
                i += 1
            out.append("    if (g_bayo_hrr_owns) { XRC_RETURNX(0); } /* HRR limiter bypass */\n")
            stats["limiter"] += 1
            modified = True
            continue

        m = VA_LINE_RE.match(ln)
        if not m:
            out.append(ln)
            i += 1
            continue

        va = int(m.group(1), 16)
        mnem = m.group(2)

        # 1. Core timing hooks (Ownership.cpp & Hooks.cpp)
        if va == 0x0049E65A:
            # LaunchWorkers: plan gameplay pass right before launching worker threads
            out.append("    bayo_hrr_plan_pass(); /* HRR PlanGameplayPass */\n")
            out.append(ln)
            stats["core"] += 1
            modified = True
            i += 1
            continue

        if va == 0x0049E552:
            # Main payload entry: skip gameplay/input update on intermediate frames in fixed-cadence mode
            out.append("    if (!bayo_hrr_should_run_payload()) { r_eax = 0; XRC_RETURN(0); } /* HRR PayloadThunk */\n")
            out.append(ln)
            stats["core"] += 1
            modified = True
            i += 1
            continue

        if va == 0x0049DFB5:
            # Worker 2 update: skip when payload is skipped
            end_i = find_call_or_inline_end(lines, i)
            out.append(ln)
            out.append("    if (bayo_hrr_should_run_worker_two()) {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR WorkerTwoThunk */\n")
            stats["core"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x0049E25D:
            # Skip game's internal frame-drop sleep path when HRR owns timing
            end_i = find_insn_end(lines, i)
            blk = "".join(lines[i:end_i])
            new_blk = blk.replace("if (((u32)cc_r == 0))", "if (g_bayo_hrr_owns || ((u32)cc_r == 0))", 1)
            assert new_blk != blk, f"Failed patching 0x49e25d in {path}"
            out.append(new_blk)
            stats["core"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x0053613C:
            # EventThirtyStart: intercept STA_THIRTY_FPS during cutscenes
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    if (!bayo_hrr_on_event_thirty_start()) {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR EventThirtyStart */\n")
            stats["core"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x005361CF:
            # EventThirtyEnd: clear cutscene/struggle records and notify background event end
            end_i = find_insn_end(lines, i)
            out.extend(lines[i:end_i])
            out.append("    bayo_hrr_on_event_thirty_end(r_esi - 8u); /* HRR EventThirtyEnd */\n")
            stats["core"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x0045B4BC:
            # ThirtyFpsRequest (struggle / paired camera action)
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    if (!bayo_hrr_on_thirty_fps_request()) {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR ThirtyFpsRequest */\n")
            stats["core"] += 1
            modified = True
            i = end_i
            continue

        if va in BG_EVENT_SITES:
            end_i = find_call_or_inline_end(lines, i)
            out.append("    { u32 _hrr_bt = MX32(r_esp), _hrr_bn = MX32(r_esp + 4u);\n")
            out.extend(lines[i:end_i])
            out.append("    if (r_eax) bayo_hrr_note_bg_event(_hrr_bt, _hrr_bn); } /* HRR BgEvent */\n")
            stats["bg_event"] += 1
            modified = True
            i = end_i
            continue

        # 2. Specialized Hooks.cpp gameplay fixes
        if va in RELOAD_HOOKS:
            idx, stock_off, dst_off, reg = RELOAD_HOOKS[va]
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append(f"    bayo_hrr_reset_countdown(r_ebx, {idx}u);\n")
            out.append(f"    if (g_bayo_hrr_buf_reload) {reg} = M32(r_ebx + 0x{stock_off:x}u);\n")
            out.append(f"    M32(r_ebx + 0x{dst_off:x}u) = {reg}; /* HRR Reload */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va in TICK_HOOKS:
            idx = TICK_HOOKS[va]
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append(f"    bayo_hrr_tick_countdown(r_ebx, {idx}u, (int32_t)r_edi); /* HRR Tick */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x008BDE6C:
            # Player frame counter increment: 60 Hz boundary only
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    if (!bayo_hrr_held()) {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR FrameCounter */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x008C05E2:
            # EffectParity: skip odd-frame spawns on held passes (ZF=1 -> cc_r=0)
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    if (bayo_hrr_held()) { cc_r = 0; } else {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR EffectParity */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x009CD115:
            # MashRise: add 0.01f * step instead of raw xmm1
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    X[0].f[0] += bayo_hrr_lin(0.01f); /* HRR MashRise */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x009D3F2F:
            # ModeLockTick (dec eax; mov [esi+0x96b2c], eax)
            end_i = find_insn_end(lines, i, 0x009D3F36)
            out.append(ln)
            out.append("    bayo_hrr_tick_countdown(r_esi, 7u, -1); r_eax = M32(r_esi + 0x96b2cu); /* HRR ModeLock */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va in FLOOR_PLATE_VAS:
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    X[0].f[0] = bayo_hrr_floor_plate_sub(X[0].f[0]); /* HRR FloorPlate */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x00513C6D:
            # SlowMotionEase: scale ease rate by step
            end_i = find_insn_end(lines, i)
            out.extend(lines[i:end_i])
            out.append("    if (g_bayo_hrr_native) X[0].f[0] *= g_bayo_hrr_step; /* HRR SlowMoEase */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x004A8C5B:
            # PromptLife countdown ([esi + 0x20] += -1)
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    bayo_hrr_tick_prompt(r_esi, 0x20u); /* HRR PromptLife */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x004A8F9B:
            # PromptClose countdown (dec [esi + 0x14])
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    bayo_hrr_tick_prompt(r_esi, 0x14u); /* HRR PromptClose */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x00A8FC31:
            # CameraMerge: scale [esi+0xC30] and [esi+0xC34] by step before check
            out.append("    bayo_hrr_camera_merge(r_esi); /* HRR CameraMerge */\n")
            out.append(ln)
            stats["hooks"] += 1
            modified = True
            i += 1
            continue

        if va in KBD_TURN_VAS:
            end_i = find_insn_end(lines, i)
            out.extend(lines[i:end_i])
            out.append("    if (g_bayo_hrr_native) X[0].f[0] *= g_bayo_hrr_step; /* HRR KbdTurn */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x00B7CC43:
            # Chapter X IslandRotor: scale xmm0 by step before storing to [esi+0x4c4]
            end_i = find_insn_end(lines, i)
            out.append("    if (g_bayo_hrr_native) X[0].f[0] *= g_bayo_hrr_step; /* HRR IslandRotor */\n")
            out.extend(lines[i:end_i])
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x006EA96B:
            # Action44: store g_bayo_hrr_step into [esi+0x6cc] and [esi+0x4c4]
            end_i = find_insn_end(lines, i, 0x006EA97B)
            out.append(ln)
            out.append("    MXF32((XEA_T)(r_esi) + 0x6ccu) = g_bayo_hrr_step;\n")
            out.append("    MXF32((XEA_T)(r_esi) + 0x4c4u) = g_bayo_hrr_step; /* HRR Action44 */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x00BA97C2:
            # TrapQueueCountdown: subss xmm0, [esi+8] * step
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    X[0].f[0] -= bayo_hrr_lin(MXF32((XEA_T)(r_esi) + 0x8u)); /* HRR TrapQueue */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x00BA9948:
            # TrapHoldCount: dec [edi+0x6148] only on 60 Hz ticks, preserving cc_r sign for jns
            end_i = find_insn_end(lines, i)
            out.append(ln)
            out.append("    if (bayo_hrr_held()) { cc_r = MX32((XEA_T)(r_edi) + 0x6148u); } else {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR TrapHold */\n")
            stats["hooks"] += 1
            modified = True
            i = end_i
            continue

        if va == 0x00BA9862:
            # TrapQueueTail: track motion tail before jumping to 0x4ad510
            out.append("    bayo_hrr_track_trap_tail(r_ecx); /* HRR TrapTail */\n")
            out.append(ln)
            stats["hooks"] += 1
            modified = True
            i += 1
            continue

        # 3. 744 Redirect float-constant scalers (linear / factor / bike_ground)
        if va in REDIRECT_LINEAR or va in REDIRECT_FACTOR or va in REDIRECT_BIKE_GROUND:
            end_i = find_insn_end(lines, i)
            blk = "".join(lines[i:end_i])
            if va in REDIRECT_BIKE_GROUND:
                repl = lambda m2: f"{m2.group(1).replace('.u[0]', '.f[0]')} = (1.0f - bayo_hrr_fac(0.95f));"
            elif va in REDIRECT_FACTOR:
                repl = lambda m2: f"{m2.group(1).replace('.u[0]', '.f[0]')} = bayo_hrr_fac(f32_of({m2.group(2)}));"
            else:
                repl = lambda m2: f"{m2.group(1).replace('.u[0]', '.f[0]')} = bayo_hrr_lin(f32_of({m2.group(2)}));"
            new_blk, cnt = HEX_CONST_RE.subn(repl, blk, count=1)
            if cnt == 1:
                out.append(new_blk)
                stats["redirect"] += 1
                stats["redirect_vas"].add(va)
                modified = True
                i = end_i
                continue

        # 4. 37 verified 100%-safe pure 60 Hz tick-gated counters
        if va in HELD_TICK_RANGES:
            end_va = HELD_TICK_RANGES[va]
            end_i = find_insn_end(lines, i, end_va)
            out.append(ln)
            out.append("    if (!bayo_hrr_held()) {\n")
            out.extend(lines[i + 1 : end_i])
            out.append("    } /* HRR TickGate */\n")
            stats["tick_gate"] += 1
            stats["tick_vas"].add(va)
            modified = True
            i = end_i
            continue

        out.append(ln)
        i += 1

    if not modified:
        return False

    # Prepend marker & #include "bayo_hrr.h" right after the first #include
    final = [MARKER + "\n"]
    inc_added = False
    for ln in out:
        final.append(ln)
        if not inc_added and ln.startswith("#include"):
            final.append('#include "bayo_hrr.h"\n')
            inc_added = True
    if not inc_added:
        final.insert(1, '#include "bayo_hrr.h"\n')

    path.write_text("".join(final))
    return True


def main():
    pages = sorted(GEN_DIR.glob("page_*.c"))
    if not pages:
        raise SystemExit(f"No page_*.c found in {GEN_DIR}")

    stats = {
        "files": 0,
        "limiter": 0,
        "core": 0,
        "bg_event": 0,
        "hooks": 0,
        "redirect": 0,
        "redirect_vas": set(),
        "tick_gate": 0,
        "tick_vas": set(),
    }

    for p in pages:
        if patch_file(p, stats):
            stats["files"] += 1

    if stats["files"] == 0:
        print("[hrr] All pages already patched (idempotent).")
        return

    print(
        f"[hrr] Patched {stats['files']} page files: "
        f"limiters={stats['limiter']}, core={stats['core']}, bg_events={stats['bg_event']}, "
        f"hooks={stats['hooks']}, redirects={stats['redirect']} ({len(stats['redirect_vas'])}/{len(REDIRECT_LINEAR)+len(REDIRECT_FACTOR)+len(REDIRECT_BIKE_GROUND)} unique), "
        f"tick_gates={stats['tick_gate']} ({len(stats['tick_vas'])}/{len(HELD_TICK_RANGES)} unique)"
    )

    expected_redirects = REDIRECT_LINEAR | REDIRECT_FACTOR | REDIRECT_BIKE_GROUND
    missing_r = expected_redirects - stats["redirect_vas"]
    missing_t = set(HELD_TICK_RANGES.keys()) - stats["tick_vas"]
    if missing_r:
        print(f"[hrr] WARNING: {len(missing_r)} missing redirects: {[hex(x) for x in sorted(missing_r)[:10]]}")
    if missing_t:
        print(f"[hrr] WARNING: {len(missing_t)} missing tick gates: {[hex(x) for x in sorted(missing_t)[:10]]}")
    assert stats["limiter"] == 2, f"Expected 2 stock limiters, got {stats['limiter']}"
    assert stats["core"] >= 7, f"Expected >=7 core hooks, got {stats['core']}"
    assert stats["hooks"] >= 28, f"Expected >=28 Hooks.cpp gameplay hooks, got {stats['hooks']}"
    assert len(missing_r) == 0, "Missing redirect sites!"
    assert len(missing_t) == 0, "Missing tick gate sites!"


if __name__ == "__main__":
    main()
