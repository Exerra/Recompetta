#!/usr/bin/env python3
"""Post-process the XRC output for Bayonetta's jump-table dispatcher.

Run after regenerating recomp/gen and before building:

    python3 tools/patch_recomp_gen.py && ninja -C build

Why: xf_008cc3c0 dispatches through a 0x147d-entry jump table at 0x8cce8c.
XRC only emits switch cases for the first 512 slots (and skips targets it did
not lift), so every later slot fell into a fallback that *called* the table
target as if it were a function. Most targets are labels inside the same
function or MSVC error thunks (push A; push B; push ERR; jmp 0x8cce1d), which
produced "call to unknown guest address 0x008cca37" and later NULL-callback
crashes.

This script reads the real table from Bayonetta.exe and extends the switch:
  * targets that exist as labels  -> goto that label
  * error thunks                  -> push their arguments, goto 0x8cce1d
  * the three remaining targets   -> hand-written equivalents
The patch is idempotent and only touches generated code.
"""
import os
import pathlib
import re
import struct
import sys

ROOT = pathlib.Path(os.environ.get("BAYO_WORK_DIR") or pathlib.Path(__file__).resolve().parent.parent)
GAME_DIR = pathlib.Path(os.environ.get("BAYO_GAME_DIR") or (ROOT / "GameFile"))
EXE = GAME_DIR / "Bayonetta.exe"
PATH = ROOT / "recomp/gen/src/page_008c.c"

TABLE_VA = 0x8C_CE8C
TABLE_N = 0x147D
HANDLER = 0x8C_CE1D
IMAGE_BASE = 0x400000

CASES_MARK = "/* extended jump-table cases */"
THUNK_MARK = "/* Unlifted targets are MSVC error thunks"


# --------------------------------------------------------------------------- PE
def pe_sections(data):
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    nsec = struct.unpack_from("<H", data, pe + 6)[0]
    opt = struct.unpack_from("<H", data, pe + 20)[0]
    base = pe + 24 + opt
    secs = []
    for i in range(nsec):
        o = base + i * 40
        vsz, va, rsz, raw = struct.unpack_from("<IIII", data, o + 8)
        secs.append((va, vsz, raw, rsz))
    return secs


def rva2off(secs, rva):
    for va, vsz, raw, rsz in secs:
        if va <= rva < va + max(vsz, rsz):
            return raw + (rva - va)
    return None


def read_table(data, secs):
    off = rva2off(secs, TABLE_VA - IMAGE_BASE)
    if off is None:
        raise SystemExit("jump table not found in exe")
    return list(struct.unpack_from("<%dI" % TABLE_N, data, off))


def decode_thunk(data, secs, va):
    """Return the three pushed dwords if va is 'push; push; push; jmp handler'."""
    off = rva2off(secs, va - IMAGE_BASE)
    if off is None:
        return None
    p, vals = off, []
    for _ in range(3):
        op = data[p]
        if op == 0x6A:
            vals.append(data[p + 1])
            p += 2
        elif op == 0x68:
            vals.append(struct.unpack_from("<I", data, p + 1)[0])
            p += 5
        else:
            return None
    if data[p] != 0xE9:
        return None
    rel = struct.unpack_from("<i", data, p + 1)[0]
    if va + (p - off) + 5 + rel != HANDLER:
        return None
    return vals


# ------------------------------------------------------------------ patch steps
def patch_cases(src, data, secs):
    if CASES_MARK in src:
        return src
    table = read_table(data, secs)
    all_cases = set(int(m, 16) for m in re.findall(r"case (0x[0-9a-f]+)u: goto", src))
    slots = [TABLE_VA + i * 4 for i in range(TABLE_N)]
    cased = set(s for s in slots if s in all_cases)
    todo = [s for s in slots if s not in cased]

    labels = set(int(m, 16) for m in re.findall(r"L_([0-9a-f]{8}):", src))
    by_target = {}
    for s in todo:
        by_target.setdefault(table[(s - TABLE_VA) // 4], []).append(s)

    out = ["    " + CASES_MARK + "\n"]
    for target in sorted(by_target):
        for s in by_target[target]:
            out.append("    case 0x%xu:\n" % s)
        if target in labels:
            out.append("        goto L_%08x;\n" % target)
            continue
        vals = decode_thunk(data, secs, target)
        if vals:
            for v in vals:
                out.append("        r_esp -= 4; MX32(r_esp) = 0x%xu;\n" % v)
            out.append("        goto L_008cce1d;\n")
            continue
        # Three hand-checked targets that read a field before reporting.
        if target in (0x8CCA24, 0x8CC7A5, 0x8CC947):
            out.append("        { u32 v = M32(r_esi + 0x354);\n")
            out.append("          r_esp -= 4; MX32(r_esp) = v;\n")
            out.append("          r_esp -= 4; MX32(r_esp) = 0;\n")
            out.append("          r_esp -= 4; MX32(r_esp) = 0xbd;\n")
            if target == 0x8CC947:
                out.append("          r_ecx = r_esi; }\n")
            else:
                out.append("        }\n")
            out.append("        goto L_008cce1d;\n")
            continue
        out.append('        fprintf(stderr, "[8cc3c0] unhandled target %08x\\n", 0x%xu);\n' % (target, target))
        out.append("        goto L_008cce6f;\n")

    anchor = "    case 0x8cd688u: goto L_008cce6f;\n    }\n    { u32 _t = M32(_ea);\n"
    if anchor not in src:
        raise SystemExit("switch anchor not found - update the patch")
    return src.replace(anchor, "    case 0x8cd688u: goto L_008cce6f;\n" + "".join(out) + "    }\n    { u32 _t = M32(_ea);\n", 1)


def patch_thunks(src):
    if THUNK_MARK in src:
        return src
    old = """\
    { u32 _t = M32(_ea);
    { u32 x_ip_ = MX32(r_esp); r_esp += 4;
    x_ra_ = x_ip_;
    XCALL(_t);
    r_esp -= 4; MX32(r_esp) = x_ip_; }
    XRC_RETURN(0);
    }
"""
    new = """\
    { u32 _t = M32(_ea);
    u32 x_ip_ = MX32(r_esp); r_esp += 4;
    /* Unlifted targets are MSVC error thunks: push A; push B; push ERR; jmp 0x8cce1d.
     * Decode and emulate them faithfully on the guest stack. */
    u32 p = _t, a[3];
    for (int k = 0; k < 3; k++) {
        u8 op = M8(p);
        if (op == 0x6a) { a[k] = M8(p + 1); p += 2; }
        else if (op == 0x68) { a[k] = M32(p + 1); p += 5; }
        else { a[k] = 0; break; }
    }
    u32 jt = (M8(p) == 0xe9) ? (p + 5u + M32(p + 1)) : 0;
    r_esp -= 4; MX32(r_esp) = x_ip_;
    if (jt == 0x8cce1du) {
        r_esp -= 4; MX32(r_esp) = a[0];
        r_esp -= 4; MX32(r_esp) = a[1];
        r_esp -= 4; MX32(r_esp) = a[2];
        goto L_008cce1d;
    }
    XCALL(_t);
    XRC_RETURN(0);
    }
"""
    start = src.find(CASES_MARK)
    if start == -1:
        start = src.find("void XRC_CC xf_008cc3c0(")
    if start == -1:
        raise SystemExit("xf_008cc3c0 not found - update the patch")
    pos = src.find(old, start)
    if pos == -1:
        raise SystemExit("fallback anchor not found - update the patch")
    return src[:pos] + new + src[pos + len(old):]


def patch_god_mode():
    """Wire F10 god mode into the two spots the Windows trainer patches.

    Trainer GodMode.lua: 008bcba7 -> 0xEB (always take the branch) and
    008ba080 -> 0xC3 (return immediately). Both are mirrored here by asking
    the runtime's bayo_god_mode() flag.
    """
    path = ROOT / "recomp/gen/src/page_008b.c"
    src = path.read_text()
    if "god mode" in src:
        return False
    if '#include "xrc.h"\n' in src and "bayo_god_mode" not in src:
        src = src.replace('#include "xrc.h"\n', '#include "xrc.h"\nextern int bayo_god_mode(void);\n', 1)

    entry_anchor = """\
    XRC_FN_ENTER(0x8ba080u)
    XRC_XENTRY
"""
    entry_patch = """\
    XRC_FN_ENTER(0x8ba080u)
    XRC_XENTRY
    /* god mode: the trainer patches 008ba080 with C3 (ret) */
    if (bayo_god_mode()) { c->eip = M32(c->esp); c->esp += 4; return; }
"""
    if entry_anchor not in src:
        raise SystemExit("god mode entry anchor not found")
    src = src.replace(entry_anchor, entry_patch, 1)

    jne_anchor = """\
    /* 008bcba7 jne jne -0x53 */
    if (((u32)cc_r != 0)) goto L_008bcb56;
"""
    jne_patch = """\
    /* 008bcba7 jne jne -0x53 (god mode forces the jump, like the 0xEB patch) */
    if (bayo_god_mode() || ((u32)cc_r != 0)) goto L_008bcb56;
"""
    if jne_anchor not in src:
        raise SystemExit("god mode jne anchor not found")
    src = src.replace(jne_anchor, jne_patch, 1)
    path.write_text(src)
    print("patched %s (god mode)" % path)
    return True


def patch_hit_kill():
    """Trainer HitKill.lua: patch 004572b2 from `mov [esi+0x6B8], eax` to
    `mov edi, [esi+0x6B8]` (enemy HP is no longer written, old HP goes to edi)."""
    path = ROOT / "recomp/gen/src/page_0045.c"
    src = path.read_text()
    if "hit kill" in src:
        return False
    if "bayo_hit_kill" not in src:
        src = src.replace('#include "xrc.h"\n', '#include "xrc.h"\nextern int bayo_hit_kill(void);\n', 1)
    anchor = """\
    /* 004572b2 mov mov.d [esi + 0x6b8], eax */
    { XEA_T _ea = (XEA_T)(r_esi) + 0x6b8u;
    MX32(_ea) = (r_eax);
    }
"""
    patch = """\
    /* 004572b2 mov mov.d [esi + 0x6b8], eax (hit kill: load old HP into edi) */
    { XEA_T _ea = (XEA_T)(r_esi) + 0x6b8u;
    if (bayo_hit_kill()) r_edi = (MX32(_ea)); else MX32(_ea) = (r_eax);
    }
"""
    if anchor not in src:
        raise SystemExit("hit kill anchor not found")
    path.write_text(src.replace(anchor, patch, 1))
    print("patched %s (hit kill)" % path)
    return True


def patch_disable_gradient():
    """BayoHook Disable Gradient: zero the scene colour gradient float at
    [ecx+0x70] stored at 0043b073 inside xf_0043ad90."""
    path = ROOT / "recomp/gen/src/page_0043.c"
    src = path.read_text()
    if "disable gradient" in src:
        return False
    if "bayo_fixes_get_disable_gradient" not in src:
        src = src.replace('#include "xrc.h"\n',
                          '#include "xrc.h"\nextern int bayo_fixes_get_disable_gradient(void);\n', 1)
    anchor = """\
    /* 0043b073 movss movss.d [ecx + 0x70], xmm2 */
    { XEA_T _ea = (XEA_T)(r_ecx) + 0x70u;
    MX32(_ea) = X[2].u[0];
    }
"""
    patch = """\
    /* 0043b073 movss movss.d [ecx + 0x70], xmm2 (disable gradient: store 0.0f) */
    { XEA_T _ea = (XEA_T)(r_ecx) + 0x70u;
    MX32(_ea) = bayo_fixes_get_disable_gradient() ? 0u : X[2].u[0];
    }
"""
    if anchor not in src:
        raise SystemExit("disable gradient anchor not found")
    path.write_text(src.replace(anchor, patch, 1))
    print("patched %s (disable gradient)" % path)
    return True


def main():
    if not PATH.exists():
        print("%s not found - generate the recomp output first" % PATH, file=sys.stderr)
        return 1
    data = EXE.read_bytes()
    secs = pe_sections(data)
    src = PATH.read_text()
    orig = src
    src = patch_cases(src, data, secs)
    src = patch_thunks(src)
    if "#include <stdio.h>" not in src:
        src = src.replace('#include "xrc.h"\n', '#include "xrc.h"\n#include <stdio.h>\n', 1)
    if src != orig:
        PATH.write_text(src)
        print("patched %s" % PATH)
    else:
        print("already patched")
    patch_god_mode()
    patch_hit_kill()
    patch_disable_gradient()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
