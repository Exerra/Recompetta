#!/usr/bin/env python3
"""
Extract Bayonetta's shader.dat (284 .vso + 284 .pso + 4 .fx) from data13.cpk
and analyze all SM3.0 opcodes/registers/constant tables used across the entire game.
Also inspect UI icon textures inside actbutton000.idd / core.idd from data00_us.cpk.
"""
import collections
import os
import struct

ROOT = os.environ.get("BAYO_WORK_DIR") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GAME_DIR = os.environ.get("BAYO_GAME_DIR") or os.path.join(ROOT, "GameFile")
GAME_DATA = os.path.join(GAME_DIR, "data")
SHADER_OUT = os.path.join(ROOT, "build", "shaders_dxbc")
UI_DDS_OUT = os.path.join(ROOT, "build", "ui_dds")

def parse_utf_table(buf, offset):
    table_size = struct.unpack_from(">I", buf, offset + 4)[0]
    t = buf[offset + 8 : offset + 8 + table_size]
    rows_off, strings_off, data_off, table_name_off, num_cols, row_len, num_rows = struct.unpack_from(">IIIIHHI", t, 0)
    def get_str(so):
        end = t.find(b'\x00', strings_off + so)
        return t[strings_off + so : end].decode('latin1', errors='replace')
    def read_val(pos, ctype):
        if ctype in (0, 1): return (t[pos], pos + 1)
        if ctype in (2, 3): return (struct.unpack_from(">H", t, pos)[0], pos + 2)
        if ctype in (4, 5): return (struct.unpack_from(">I", t, pos)[0], pos + 4)
        if ctype in (6, 7): return (struct.unpack_from(">Q", t, pos)[0], pos + 8)
        if ctype == 8: return (struct.unpack_from(">f", t, pos)[0], pos + 4)
        if ctype == 9: return (struct.unpack_from(">d", t, pos)[0], pos + 8)
        if ctype == 10: return (get_str(struct.unpack_from(">I", t, pos)[0]), pos + 4)
        if ctype == 11:
            do, dl = struct.unpack_from(">II", t, pos)
            return (t[data_off + do : data_off + do + dl], pos + 8)
        return (None, pos)
    cols = []
    pos = 24
    for _ in range(num_cols):
        flags = t[pos]
        name_off = struct.unpack_from(">I", t, pos + 1)[0]
        pos += 5
        storage, ctype = flags & 0xF0, flags & 0x0F
        cv = None
        if storage == 0x30: cv, pos = read_val(pos, ctype)
        cols.append((get_str(name_off), storage, ctype, cv))
    rows = []
    for r in range(num_rows):
        rpos = rows_off + r * row_len
        row = {}
        for cname, storage, ctype, cv in cols:
            if storage == 0x50: val, rpos = read_val(rpos, ctype); row[cname] = val
            elif storage == 0x30: row[cname] = cv
        rows.append(row)
    return rows

def decompress_crilayla(src):
    if src[:8] != b'CRILAYLA':
        return src
    uncomp_size, header_offset = struct.unpack_from("<II", src, 8)
    raw_hdr = src[16 + header_offset : 16 + header_offset + 0x100]
    out = bytearray(0x100 + uncomp_size)
    out[:0x100] = raw_hdr
    in_pos = 16 + header_offset - 1
    bit_pool = 0
    bits_left = 0
    def get_bits(n):
        nonlocal in_pos, bit_pool, bits_left
        res = 0
        while n > 0:
            if bits_left == 0:
                bit_pool = src[in_pos]
                in_pos -= 1
                bits_left = 8
            take = min(n, bits_left)
            res = (res << take) | ((bit_pool >> (bits_left - take)) & ((1 << take) - 1))
            bits_left -= take
            n -= take
        return res
    out_end = 0x100 + uncomp_size - 1
    written = 0
    for_vle = (2, 3, 5, 8)
    while written < uncomp_size:
        if get_bits(1) == 1:
            backref_off = out_end - written + get_bits(13) + 3
            backref_len = 3
            for vl in for_vle:
                v = get_bits(vl)
                backref_len += v
                if v != (1 << vl) - 1:
                    break
            else:
                while True:
                    v = get_bits(8)
                    backref_len += v
                    if v != 0xFF:
                        break
            for _ in range(backref_len):
                out[out_end - written] = out[backref_off]
                backref_off -= 1
                written += 1
        else:
            out[out_end - written] = get_bits(8)
            written += 1
    return bytes(out)

def read_cpk_file(cpk_name, target):
    with open(os.path.join(GAME_DATA, cpk_name), "rb") as f:
        h = parse_utf_table(f.read(0x800), 0x10)[0]
        toc_off, toc_sz, content_off = h['TocOffset'], h['TocSize'], h['ContentOffset']
        f.seek(toc_off)
        toc = parse_utf_table(f.read(toc_sz), 0x10)
        base_off = min(toc_off, content_off)
        for r in toc:
            full = f"{r.get('DirName','')}/{r.get('FileName','')}" if r.get('DirName') else r.get('FileName','')
            if full == target:
                f.seek(base_off + r['FileOffset'])
                return decompress_crilayla(f.read(r['FileSize']))
    return None

def parse_dat(raw):
    magic, num_files, off_tbl, ext_tbl, name_tbl, size_tbl, hash_tbl = struct.unpack_from("<4sIIIIII", raw, 0)
    name_stride = struct.unpack_from("<I", raw, name_tbl)[0]
    res = []
    for i in range(num_files):
        foff = struct.unpack_from("<I", raw, off_tbl + i * 4)[0]
        fsz = struct.unpack_from("<I", raw, size_tbl + i * 4)[0]
        fname = raw[name_tbl + 4 + i * name_stride : name_tbl + 4 + (i + 1) * name_stride].split(b'\x00')[0].decode('latin1')
        res.append((fname, raw[foff : foff + fsz]))
    return res

OP_NAMES = {
    0: "nop", 1: "mov", 2: "add", 3: "sub", 4: "mad", 5: "mul", 6: "rcp", 7: "rsq",
    8: "dp3", 9: "dp4", 10: "min", 11: "max", 12: "slt", 13: "sge", 14: "exp", 15: "log",
    16: "lit", 17: "dst", 18: "lrp", 19: "frc", 20: "m4x4", 21: "m4x3", 22: "m3x4",
    23: "m3x3", 24: "m3x2", 25: "call", 26: "callnz", 27: "loop", 28: "ret", 29: "endloop",
    30: "label", 31: "dcl", 32: "pow", 33: "crs", 34: "sgn", 35: "abs", 36: "nrm",
    37: "sincos", 38: "rep", 39: "endrep", 40: "if", 41: "ifc", 42: "else", 43: "endif",
    44: "break", 45: "breakc", 46: "mova", 47: "defb", 48: "defi", 65: "texkill",
    66: "texld", 67: "texbem", 68: "texbeml", 69: "texreg2ar", 70: "texreg2gb",
    71: "texm3x2pad", 72: "texm3x2tex", 73: "texm3x3pad", 74: "texm3x3tex",
    76: "texm3x3spec", 77: "texm3x3vspec", 78: "expp", 79: "logp", 80: "cnd",
    81: "def", 82: "texreg2rgb", 83: "texdp3tex", 84: "texm3x2depth", 85: "texdp3",
    86: "texm3x3", 87: "texdepth", 88: "cmp", 89: "bem", 90: "dp2add", 91: "dsx",
    92: "dsy", 93: "texldd", 94: "setp", 95: "texldl", 96: "breakp",
    0xFFFE: "comment", 0xFFFF: "end",
}

def main():
    os.makedirs(SHADER_OUT, exist_ok=True)
    sdat = read_cpk_file("data13.cpk", "shader.dat")
    items = parse_dat(sdat)
    ops = collections.Counter()
    max_c_vs = 0
    max_c_ps = 0
    for fn, blob in items:
        with open(os.path.join(SHADER_OUT, fn), "wb") as f:
            f.write(blob)
        if not fn.endswith(('.vso', '.pso')):
            continue
        is_ps = fn.endswith('.pso')
        words = struct.unpack(f"<{len(blob)//4}I", blob)
        i = 1
        while i < len(words):
            tok = words[i]
            op = tok & 0xFFFF
            if op == 0xFFFF:
                break
            if op == 0xFFFE:
                clen = (tok >> 16) & 0x7FFF
                i += 1 + clen
                continue
            ops[OP_NAMES.get(op, f"op_{op}")] += 1
            ins_len = (tok >> 24) & 0xF
            i += 1 + ins_len

    print(f"Extracted {len(items)} files from shader.dat to {SHADER_OUT}")
    print(f"Distinct SM3.0 opcodes used across ALL 568 shaders ({len(ops)} total):")
    for k, v in ops.most_common():
        print(f"  {k:12s}: {v:6d}")

    # Inspect and extract UI DDS atlases (core_5 / core_6) for optional PS5 controller prompts
    cpk_ui = os.path.join(GAME_DATA, "data00_us.cpk")
    if os.path.isfile(cpk_ui):
        os.makedirs(UI_DDS_OUT, exist_ok=True)
        for target in ("id/us/actbutton000.idd", "id/us/core.idd"):
            raw = read_cpk_file("data00_us.cpk", target)
            if not raw:
                continue
            pos = 0
            dds_list = []
            while True:
                idx = raw.find(b'DDS ', pos)
                if idx == -1: break
                if idx + 128 <= len(raw) and struct.unpack_from("<I", raw, idx + 4)[0] == 124:
                    dh, dw = struct.unpack_from("<II", raw, idx + 12)
                    fourcc = raw[idx + 84 : idx + 88]
                    bpp = struct.unpack_from("<I", raw, idx + 88)[0]
                    dds_list.append((idx, dw, dh, fourcc, bpp))
                pos = idx + 4
            print(f"\n{target}: found {len(dds_list)} embedded DDS textures:")
            for i, (idx, dw, dh, fc, bpp) in enumerate(dds_list[:15]):
                print(f"  off={hex(idx):10s} {dw:4d}x{dh:<4d} fourcc={fc} bpp={bpp}")
            if target == "id/us/core.idd":
                for want_idx in (5, 6):
                    if want_idx < len(dds_list):
                        start = dds_list[want_idx][0]
                        end = dds_list[want_idx + 1][0] if want_idx + 1 < len(dds_list) else len(raw)
                        out_dds = os.path.join(UI_DDS_OUT, f"core_{want_idx}.dds")
                        with open(out_dds, "wb") as f:
                            f.write(raw[start:end])
                        print(f"  Extracted {out_dds} ({end - start:,} bytes)")
    else:
        print("\ndata00_us.cpk not found; skipping PS5 controller icon DDS extraction.")

if __name__ == "__main__":
    main()
