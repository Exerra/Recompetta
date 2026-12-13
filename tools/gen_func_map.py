#!/usr/bin/env python3
"""
Generate a clean, accurate function_map.csv and xrc.cfg for Bayonetta.exe (Steam PE32).
- Uses strict function boundary validation (never splitting mid-instruction on 0xCC inside displacements).
- Automatically names all IAT jump thunks (FF 25 <iat_va>) from the PE import table so XRC
  recognizes CRT x87 helpers (_CIpow, _CIfmod, _CIcos, etc.).
- Identifies MSVC 2010 CRT frame/x87 helpers (__SEH_prolog4, __security_check_cookie, __ftol2, __ftol2_sse).
"""
import os
import struct

ROOT = os.environ.get("BAYO_WORK_DIR") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GAME_DIR = os.environ.get("BAYO_GAME_DIR") or os.path.join(ROOT, "GameFile")
EXE_PATH = os.path.join(GAME_DIR, "Bayonetta.exe")
OUT_DIR = os.path.join(ROOT, "recomp", "overrides", "Bayonetta")

def main():
    with open(EXE_PATH, "rb") as f:
        data = f.read()

    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    _, num_sec, _, _, _, opt_sz, _ = struct.unpack_from("<HHIIIHH", data, e_lfanew + 4)
    opt_off = e_lfanew + 24
    entry_rva, _, _, image_base = struct.unpack_from("<IIII", data, opt_off + 16)
    entry_va = image_base + entry_rva

    sec_off = opt_off + opt_sz
    secs = {}
    sec_list = []
    for i in range(num_sec):
        o = sec_off + i * 40
        name = data[o:o+8].rstrip(b'\x00').decode('latin1')
        vsize, vaddr, rsize, rptr = struct.unpack_from("<IIII", data, o + 8)
        secs[name] = (image_base + vaddr, vsize, rptr, rsize)
        sec_list.append((name, vaddr, vsize, rptr, rsize))

    def rva_to_off(rva):
        for _, vaddr, vsize, rptr, rsize in sec_list:
            if vaddr <= rva < vaddr + max(vsize, rsize):
                return rptr + (rva - vaddr)
        return None

    def read_cstr(off):
        return data[off:data.find(b'\x00', off)].decode('latin1', errors='replace')

    # Parse IAT: iat_va -> (dll, name)
    imp_rva, _ = struct.unpack_from("<II", data, opt_off + 96 + 8)
    imp_off = rva_to_off(imp_rva)
    va_to_imp = {}
    while True:
        of, _, _, nr, ft = struct.unpack_from("<IIIII", data, imp_off)
        if not nr and not ft:
            break
        dll = read_cstr(rva_to_off(nr))
        to = rva_to_off(of if of else ft)
        idx = 0
        while True:
            v = struct.unpack_from("<I", data, to + idx * 4)[0]
            if v == 0:
                break
            fn = f"Ord_{v & 0xFFFF}" if (v & 0x80000000) else read_cstr(rva_to_off(v) + 2)
            va_to_imp[image_base + ft + idx * 4] = (dll, fn)
            idx += 1
        imp_off += 20

    t_va, t_vsz, t_ptr, t_rsz = secs['.text']
    t_end = t_va + t_vsz
    text = data[t_ptr : t_ptr + t_vsz]

    def is_clean_padding_before(off):
        if off == 0:
            return True
        if text[off] == 0xCC:
            return False
        if off >= 2 and text[off - 1] == 0xCC and text[off - 2] == 0xCC:
            return True
        if off >= 2 and text[off - 1] == 0xCC and text[off - 2] == 0xC3:
            return True
        if off >= 4 and text[off - 1] == 0xCC and text[off - 4] == 0xC2 and text[off - 2] == 0x00:
            return True
        return False

    def looks_like_prologue(off):
        if off < 0 or off + 4 >= len(text):
            return False
        b0, b1, b2 = text[off], text[off+1], text[off+2]
        if b0 == 0xCC:
            return False
        if b0 == 0x55 and b1 == 0x8B and b2 == 0xEC: return True
        if b0 in (0x83, 0x81) and b1 == 0xEC: return True
        if 0x50 <= b0 <= 0x57 or b0 in (0x6A, 0x68): return True
        if b0 in (0x8B, 0x8A, 0x88, 0x89, 0x8D, 0xA0, 0xA1, 0xA2, 0xA3, 0x33, 0x31, 0x39, 0x3B,
                  0x2B, 0xD9, 0xDD, 0xF3, 0xF2, 0xF6, 0xF7, 0x85, 0x66, 0x0F, 0x64,
                  0x80, 0x83, 0x81, 0xC6, 0xC7, 0xE9, 0xFF, 0xC3, 0xC2):
            return True
        if 0xB0 <= b0 <= 0xBF: return True
        return False

    funcs = {}  # va -> (name, source, is_thunk)

    # 1. Entry point & .text start
    funcs[entry_va] = ("entry", "pe_entry", 0)
    funcs[t_va] = (f"sub_{t_va:08x}", "text_start", 0)

    # 2. 16-byte aligned starts after genuine MSVC 0xCC padding
    for off in range(16, len(text), 16):
        if is_clean_padding_before(off) and looks_like_prologue(off):
            va = t_va + off
            funcs[va] = (f"sub_{va:08x}", "cc_align16", 0)

    # 2b. Direct E8 call targets & E9 tail-jmp targets preceded by C3/C2/CC/90
    #     (catches 16-byte aligned 0-pad functions AND non-aligned /Os CRT/CRI functions!)
    call_tgts = set()
    for off in range(len(text) - 5):
        if text[off] in (0xE8, 0xE9):
            rel = struct.unpack_from("<i", text, off + 1)[0]
            tgt = off + 5 + rel
            if 0 <= tgt < len(text) and text[tgt] != 0xCC:
                call_tgts.add(tgt)
    added_zero_pad = 0
    for tgt in call_tgts:
        va = t_va + tgt
        if va in funcs:
            continue
        prev = text[tgt - 1] if tgt > 0 else 0xCC
        prev3 = text[tgt - 3] if tgt >= 3 else 0
        # For non-16-aligned targets (e.g. /Os libcurl/CRI), require strict C3 + standard prologue (push ebp/reg/sub esp)
        if tgt % 16 == 0:
            if (prev in (0xCC, 0x90, 0xC3) or (prev3 == 0xC2 and prev == 0x00)) and looks_like_prologue(tgt):
                funcs[va] = (f"sub_{va:08x}", "call_align16", 0)
                added_zero_pad += 1
        else:
            b0, b1, b2 = text[tgt], text[tgt+1], text[tgt+2]
            strict_prolog = (b0 == 0x55 and b1 == 0x8B and b2 == 0xEC) or (b0 in (0x83, 0x81) and b1 == 0xEC)
            if (prev == 0xC3 or (prev3 == 0xC2 and prev == 0x00)) and strict_prolog:
                funcs[va] = (f"sub_{va:08x}", "call_compact", 0)
                added_zero_pad += 1

    # 2c. Scan entire .text for compact /Os functions (CRI AtomEx, CRI MvCore, libcurl):
    #     strict `push ebp; mov ebp, esp` (55 8B EC) immediately preceded by ret (C3) or ret imm16 (C2 xx 00) or CC
    added_os_prolog = 0
    pos = 1
    while True:
        idx = text.find(b'\x55\x8B\xEC', pos)
        if idx == -1:
            break
        va = t_va + idx
        if va not in funcs:
            prev = text[idx - 1]
            prev3 = text[idx - 3] if idx >= 3 else 0
            if prev in (0xC3, 0xCC) or (prev3 == 0xC2 and prev == 0x00):
                funcs[va] = (f"sub_{va:08x}", "os_prolog", 0)
                added_os_prolog += 1
        pos = idx + 1

    # 3. All IAT jump thunks (FF 25 <iat_va>) in .text
    x87_helpers = []  # (va, takes, gives, name)
    pos = 0
    while True:
        idx = text.find(b'\xFF\x25', pos)
        if idx == -1 or idx + 6 > len(text):
            break
        target = struct.unpack_from("<I", text, idx + 2)[0]
        if target in va_to_imp:
            va = t_va + idx
            dll, fn = va_to_imp[target]
            # Name with underscore prefix so XRC matches __CI* patterns if applicable
            label = "_" + fn if fn.startswith("_CI") else f"imp_{fn}"
            funcs[va] = (label, "iat_thunk", 1)
            if fn in ("_CIcos", "_CIsin", "_CItan", "_CIsqrt", "_CIlog", "_CIlog10", "_CIexp", "_CIasin", "_CIacos", "_CIatan"):
                x87_helpers.append((va, 1, 1, fn))
            elif fn in ("_CIpow", "_CIfmod", "_CIatan2"):
                x87_helpers.append((va, 2, 1, fn))
        pos = idx + 1

    # 4. Scan .rdata and .data for code pointers (vtables, CRI callback tables, etc.)
    added_from_data = 0
    for sname in ('.rdata', '.data'):
        sva, svsz, sptr, srsz = secs[sname]
        sec_bytes = data[sptr : sptr + srsz]
        for off in range(0, len(sec_bytes) - 4, 4):
            ptr = struct.unpack_from("<I", sec_bytes, off)[0]
            if t_va <= ptr < t_end and ptr not in funcs:
                toff = ptr - t_va
                prev = text[toff - 1] if toff > 0 else 0xCC
                prev3 = text[toff - 3] if toff >= 3 else 0
                if (toff % 16 == 0) and (
                    is_clean_padding_before(toff) or
                    prev == 0xC3 or (prev3 == 0xC2 and prev == 0x00)
                ) and looks_like_prologue(toff):
                    funcs[ptr] = (f"sub_{ptr:08x}", f"ptr_{sname[1:]}", 0)
                    added_from_data += 1
                elif (prev == 0xC3 or (prev3 == 0xC2 and prev == 0x00) or is_clean_padding_before(toff)) and (
                    toff + 3 < len(text) and text[toff:toff+3] == b'\x55\x8B\xEC'
                ):
                    funcs[ptr] = (f"sub_{ptr:08x}", f"ptr_os_{sname[1:]}", 0)
                    added_from_data += 1

    # 4b. Explicit CRT __xi_a..__xi_z (0xd9d6b8..0xd9d6c8) and __xc_a..__xc_z (0xd9c760..0xd9d6b4)
    #     C/C++ static initializer tables in .rdata!
    r_va_i, _, r_ptr_i, _ = secs['.rdata']
    init_added = 0
    for tbl_start, tbl_end in ((0x00d9c760, 0x00d9d6b4), (0x00d9d6b8, 0x00d9d6c8)):
        for va_slot in range(tbl_start, tbl_end, 4):
            foff = r_ptr_i + (va_slot - r_va_i)
            fn_va = struct.unpack_from("<I", data, foff)[0]
            if t_va <= fn_va < t_end and fn_va not in funcs:
                funcs[fn_va] = (f"crt_init_{fn_va:08x}", "crt_init", 0)
                init_added += 1

    # 5. LoadConfig SEH handlers
    lc_rva, _ = struct.unpack_from("<II", data, opt_off + 96 + 10 * 8)
    r_va, r_vsz, r_ptr, r_rsz = secs['.rdata']
    lc_off = r_ptr + (image_base + lc_rva - r_va)
    _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, sec_cookie, seh_tbl_va, seh_cnt = struct.unpack_from("<18I", data, lc_off)
    seh_off = r_ptr + (seh_tbl_va - r_va)
    for k in range(seh_cnt):
        hrva = struct.unpack_from("<I", data, seh_off + k * 4)[0]
        hva = image_base + hrva
        if t_va <= hva < t_end:
            funcs[hva] = (f"seh_handler_{hva:08x}", "seh", 0)

    # 6. Known MSVC 2010 CRT helpers in Bayonetta.exe
    # __security_check_cookie
    pat_cookie = b'\x3B\x0D' + struct.pack("<I", sec_cookie)
    pos = 0
    while True:
        idx = text.find(pat_cookie, pos)
        if idx == -1: break
        if text[idx+6:idx+7] == b'\x75':
            funcs[t_va + idx] = ("__security_check_cookie", "sig", 0)
        pos = idx + 1

    # __SEH_prolog4 (standalone CRT helper)
    seh_prolog_vas = []
    for pat in (b'\x64\xFF\x35\x00\x00\x00\x00', b'\x64\xA1\x00\x00\x00\x00\x50'):
        pos = 0
        while True:
            idx = text.find(pat, pos)
            if idx == -1: break
            if idx >= 5 and text[idx - 5] == 0x68 and b'\x8B\x44\x24\x10' in text[idx:idx+24]:
                va = t_va + idx - 5
                funcs[va] = ("__SEH_prolog4", "sig", 0)
                seh_prolog_vas.append(va)
            pos = idx + 1

    # __ftol2_sse (0x00d77e30) and __ftol2 (0x00d77e66)
    ftol2_sse_va = 0x00d77e30
    ftol2_va = 0x00d77e66
    funcs[ftol2_sse_va] = ("__ftol2_sse", "sig", 0)
    funcs[ftol2_va] = ("__ftol2", "sig", 0)
    x87_helpers.append((ftol2_sse_va, 1, 0, "__ftol2_sse"))
    x87_helpers.append((ftol2_va, 1, 0, "__ftol2"))

    # Known indirect float-returning dispatchers in Bayonetta.exe
    for va, desc in (
        (0x004b7e10, "indirect float dispatcher 1"),
        (0x004b7e50, "indirect float dispatcher 2"),
        (0x004b7a10, "indirect float dispatcher 3"),
        (0x004b7ae0, "indirect float dispatcher 4"),
    ):
        x87_helpers.append((va, 0, 1, desc))

    # Known 0-pad tail-call targets preceded by unconditional jmp
    for va in (0x00a3ce50, 0x00a3d2d0):
        funcs[va] = (f"sub_{va:08x}", "tail_align16", 0)

    # Remove known false mid-function chunk splits discovered by XRC stack audit
    for bad_va in (0x00d40000, 0x004bc2d0):
        funcs.pop(bad_va, None)

    sorted_vas = sorted(funcs.keys())
    os.makedirs(os.path.join(OUT_DIR, "data"), exist_ok=True)
    csv_path = os.path.join(OUT_DIR, "data", "function_map.csv")
    with open(csv_path, "w") as out:
        out.write("address,name,size,thunk,size_source\n")
        for idx, va in enumerate(sorted_vas):
            name, src, is_thunk = funcs[va]
            nxt = sorted_vas[idx + 1] if idx + 1 < len(sorted_vas) else t_end
            end_off = nxt - t_va
            start_off = va - t_va
            while end_off > start_off + 1 and text[end_off - 1] == 0xCC:
                end_off -= 1
            sz = 6 if is_thunk else (end_off - start_off)
            out.write(f"{va:08x},{name},{sz},{is_thunk},{src}\n")

    cfg_path = os.path.join(OUT_DIR, "xrc.cfg")
    with open(cfg_path, "w") as out:
        out.write("# Bayonetta.exe XRC configuration\n")
        for va in sorted(set(seh_prolog_vas)):
            out.write(f"frame_prolog {va:08x} 4\n")
        for va, takes, gives, nm in sorted(set(x87_helpers)):
            out.write(f"x87_helper {va:08x} {takes} {gives} # {nm}\n")

    print(f"Wrote {len(sorted_vas):,} functions to {csv_path} (added_from_data={added_from_data})")
    print(f"  x87_helpers: {[(hex(v), t, g, n) for v, t, g, n in sorted(set(x87_helpers))]}")
    print(f"  __SEH_prolog4: {[hex(x) for x in seh_prolog_vas]}")

if __name__ == "__main__":
    main()
