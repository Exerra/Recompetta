#!/usr/bin/env python3
"""
Bayonetta DX9 SM3.0 (.vso / .pso) -> Native Apple Metal Shading Language (MSL) AOT Compiler.
Translates all 284 vertex shaders + 284 pixel shaders extracted from shader.dat directly
into a single native Apple Silicon Metal library (bayonetta_shaders.metallib) keyed by
the FNV-1a 64-bit hash of the DX9 shader bytecode!
"""
import glob
import os
import struct
import subprocess
import sys

ROOT = os.environ.get("BAYO_WORK_DIR") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHADER_DIR = os.path.join(ROOT, "build", "shaders_dxbc")
OUT_METAL  = os.path.join(ROOT, "build", "bayonetta_shaders.metal")
OUT_AIR    = os.path.join(ROOT, "build", "bayonetta_shaders.air")
OUT_LIB    = os.path.join(ROOT, "build", "bayonetta_shaders.metallib")
OUT_INDEX  = os.path.join(ROOT, "build", "bayonetta_shaders_index.h")
OUT_TSV    = os.path.join(ROOT, "build", "bayonetta_shaders_index.tsv")

def fnv1a_64(data: bytes) -> int:
    h = 0xcbf29ce484222325
    for b in data:
        h ^= b
        h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h

# D3D9 Register Types
REG_TEMP        = 0   # r#
REG_INPUT       = 1   # v#
REG_CONST       = 2   # c#
REG_ADDR        = 3   # a0 (VS) / t# (PS)
REG_RASTOUT     = 4   # oPos/oFog/oPts
REG_ATTROUT     = 5   # oD#
REG_OUTPUT      = 6   # o# (SM3 VS)
REG_CONSTINT    = 7   # i#
REG_COLOROUT    = 8   # oC#
REG_DEPTHOUT    = 9   # oDepth
REG_SAMPLER     = 10  # s#
REG_CONST2      = 11
REG_CONST3      = 12
REG_CONST4      = 13
REG_CONSTBOOL   = 14  # b#
REG_LOOP        = 15  # aL
REG_MISCTYPE    = 17  # vPos (0) / vFace (1)
REG_PREDICATE   = 19

CH = "xyzw"

def reg_type(tok):
    return ((tok >> 28) & 0x7) | (((tok >> 11) & 0x3) << 3)

def reg_num(tok):
    return tok & 0x7FF

def decode_swizzle(tok):
    s = (tok >> 16) & 0xFF
    return CH[s & 3] + CH[(s >> 2) & 3] + CH[(s >> 4) & 3] + CH[(s >> 6) & 3]

def decode_writemask(tok):
    m = (tok >> 16) & 0xF
    if m == 0 or m == 0xF:
        return "xyzw", 4
    s = "".join(CH[i] for i in range(4) if (m & (1 << i)))
    return s, len(s)

def float_lit(v: float) -> str:
    if v != v: return "0.0f"
    if v == float('inf'): return "1e38f"
    if v == float('-inf'): return "-1e38f"
    s = f"{v:.8g}"
    if '.' not in s and 'e' not in s and 'E' not in s:
        s += ".0"
    return s + "f"

def translate_shader(blob: bytes, is_ps: bool, fn_name: str):
    words = struct.unpack(f"<{len(blob)//4}I", blob)
    # Parse instructions
    insns = []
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
        ins_len = (tok >> 24) & 0xF
        args = words[i + 1 : i + 1 + ins_len]
        insns.append((op, tok, args))
        i += 1 + ins_len

    # First pass: collect declarations (dcl inputs, outputs, samplers), defs, max temp/const
    vs_inputs = {}    # v# -> (usage, usage_idx)
    vs_outputs = {}   # o# -> (usage, usage_idx)
    ps_inputs = {}    # v# -> (usage, usage_idx)
    samplers = {}     # s# -> tex_type (2=2D, 3=Cube, 4=3D)
    defs_f = {}       # c# -> (x,y,z,w)
    defs_i = {}       # i# -> (x,y,z,w)
    used_temps = set()
    used_colorouts = set()
    writes_depth = False
    uses_vpos = False
    uses_vface = False
    uses_addr = False
    uses_loop = False

    def parse_operands(args, has_dst):
        res = []
        idx = 0
        while idx < len(args):
            t = args[idx]
            rel = None
            idx += 1
            if (t & 0x00002000) != 0 and idx < len(args):
                rel = args[idx]
                idx += 1
            res.append((t, rel))
        return res

    for op, tok, args in insns:
        if op == 31:  # dcl
            sem = args[0]
            dst = args[1]
            rt = reg_type(dst)
            rn = reg_num(dst)
            usage = sem & 0x1F
            uidx  = (sem >> 16) & 0xF
            if rt == REG_SAMPLER:
                ttype = (sem >> 27) & 0xF
                samplers[rn] = ttype
            elif not is_ps and rt == REG_INPUT:
                vs_inputs[rn] = (usage, uidx)
            elif not is_ps and rt == REG_OUTPUT:
                vs_outputs[rn] = (usage, uidx)
            elif is_ps and rt == REG_INPUT:
                ps_inputs[rn] = (usage, uidx)
            elif is_ps and rt == REG_MISCTYPE:
                if rn == 0: uses_vpos = True
                elif rn == 1: uses_vface = True
        elif op == 81:  # def c#, f0, f1, f2, f3
            rn = reg_num(args[0])
            vals = struct.unpack("<4f", struct.pack("<4I", *args[1:5]))
            defs_f[rn] = vals
        elif op == 48:  # defi i#, i0, i1, i2, i3
            rn = reg_num(args[0])
            vals = struct.unpack("<4i", struct.pack("<4I", *args[1:5]))
            defs_i[rn] = vals
        else:
            ops = parse_operands(args, True)
            for t, rel in ops:
                rt, rn = reg_type(t), reg_num(t)
                if rt == REG_TEMP: used_temps.add(rn)
                elif rt == REG_COLOROUT: used_colorouts.add(rn)
                elif rt == REG_DEPTHOUT: writes_depth = True
                elif rt == REG_ADDR and not is_ps: uses_addr = True
                elif rt == REG_LOOP: uses_loop = True
                elif rt == REG_MISCTYPE:
                    if rn == 0: uses_vpos = True
                    elif rn == 1: uses_vface = True
                if rel is not None:
                    rrt = reg_type(rel)
                    if rrt == REG_ADDR: uses_addr = True
                    elif rrt == REG_LOOP: uses_loop = True

    if is_ps and not used_colorouts:
        used_colorouts.add(0)

    # Canonical attribute index mapping for Bayonetta D3D9 vertex elements & VS->PS varyings:
    # We map (usage, usage_idx) -> fixed varying/attribute slot 0..15 so VS and PS ALWAYS match!
    # Usage codes: 0=POS, 1=BLENDWEIGHT, 2=BLENDINDICES, 3=NORMAL, 4=PSIZE, 5=TEXCOORD,
    #              6=TANGENT, 7=BINORMAL, 10=COLOR
    def attr_slot(usage, uidx):
        if usage == 0:  return 0 + min(uidx, 1)    # POSITION0..1 -> 0..1
        if usage == 1:  return 2                   # BLENDWEIGHT -> 2
        if usage == 2:  return 3                   # BLENDINDICES -> 3
        if usage == 3:  return 4                   # NORMAL -> 4
        if usage == 6:  return 5                   # TANGENT -> 5
        if usage == 7:  return 6                   # BINORMAL -> 6
        if usage == 10: return 7 + min(uidx, 1)    # COLOR0..1 -> 7..8
        if usage == 5:  return 9 + min(uidx, 9)    # TEXCOORD0..9 -> 9..18
        if usage == 4:  return 19                  # PSIZE -> 19
        return 19

    def var_slot(usage, uidx):
        # VS->PS varying slot (max 16 user varyings in MSL)
        if usage == 5:  return min(uidx, 11)       # TEXCOORD0..11 -> user(v0..v11)
        if usage == 10: return 12 + min(uidx, 1)   # COLOR0..1 -> user(v12..v13)
        if usage == 3:  return 14                  # NORMAL -> user(v14)
        return 15

    def src_expr(t, rel, swz_override=None):
        rt = reg_type(t)
        rn = reg_num(t)
        mod = (t >> 24) & 0xF
        swz = swz_override if swz_override else decode_swizzle(t)

        idx_str = str(rn)
        if rel is not None:
            rrt = reg_type(rel)
            rsw = CH[(rel >> 16) & 3]
            if rrt == REG_ADDR:
                idx_str = f"clamp({rn} + int(a0.{rsw}), 0, 255)"
            elif rrt == REG_LOOP:
                idx_str = f"clamp({rn} + aL, 0, 255)"

        if rt == REG_TEMP:
            base = f"r{rn}"
        elif rt == REG_INPUT:
            base = f"v{rn}"
        elif rt == REG_CONST:
            if rel is None and rn in defs_f:
                d = defs_f[rn]
                base = f"float4({float_lit(d[0])}, {float_lit(d[1])}, {float_lit(d[2])}, {float_lit(d[3])})"
            else:
                base = f"u.c[{idx_str}]"
        elif rt == REG_CONSTINT:
            if rn in defs_i:
                d = defs_i[rn]
                base = f"int4({d[0]}, {d[1]}, {d[2]}, {d[3]})"
            else:
                base = f"u.ci[{rn}]"
        elif rt == REG_CONSTBOOL:
            base = f"u.cb[{rn}]"
        elif rt == REG_ADDR:
            base = "float4(a0)"
        elif rt == REG_LOOP:
            base = "float4(float(aL))"
        elif rt == REG_MISCTYPE:
            base = "vPos" if rn == 0 else "vFace"
        elif rt == REG_SAMPLER:
            return f"s{rn}"
        else:
            base = "float4(0.0f)"

        expr = f"({base}).{swz}"
        if mod == 1:   expr = f"(-({expr}))"          # _neg
        elif mod == 11: expr = f"abs({expr})"          # _abs
        elif mod == 12: expr = f"(-abs({expr}))"       # _abs_neg
        elif mod == 2:  expr = f"(({expr}) - 0.5f)"    # _bias
        elif mod == 3:  expr = f"(-(({expr}) - 0.5f))"
        elif mod == 4:  expr = f"(({expr}) * 2.0f - 1.0f)"  # _bx2
        elif mod == 5:  expr = f"(-(({expr}) * 2.0f - 1.0f))"
        return expr

    def dst_name(t):
        rt, rn = reg_type(t), reg_num(t)
        if rt == REG_TEMP: return f"r{rn}"
        if rt == REG_OUTPUT: return f"o{rn}"
        if rt == REG_COLOROUT: return f"oC{rn}"
        if rt == REG_DEPTHOUT: return "oDepth"
        if rt == REG_ADDR: return "a0"
        if rt == REG_RASTOUT: return "oPos" if rn == 0 else ("oFog" if rn == 1 else "oPts")
        return f"r0"

    def emit_assign(dst_tok, rhs, is_int=False):
        dn = dst_name(dst_tok)
        wm, wlen = decode_writemask(dst_tok)
        sat = ((dst_tok >> 20) & 0x1) != 0
        if dn == "oDepth":
            return f"    oDepth = {rhs}.x;"
        if is_int:
            return f"    {dn}.{wm} = ({rhs}).{wm};"
        val = f"saturate({rhs})" if sat else f"({rhs})"
        if wlen == 4:
            return f"    {dn} = {val};"
        return f"    {dn}.{wm} = ({val}).{wm};"

    lines = []
    if not is_ps:
        # Vertex shader signature
        lines.append(f"vertex BayoVSOut {fn_name}(")
        lines.append("    BayoVSIn in [[stage_in]],")
        lines.append("    constant BayoVSFixup &d3d9_fixup [[buffer(13)]],")
        lines.append("    constant BayoVSConsts &u [[buffer(15)]],")
        # VS samplers (if texldl used)
        if samplers:
            for srn in sorted(samplers.keys()):
                tt = samplers[srn]
                tcls = "texturecube<float>" if tt == 3 else ("texture3d<float>" if tt == 4 else "texture2d<float>")
                lines.append(f"    {tcls} tex_vs_{srn} [[texture({srn})]],")
                lines.append(f"    sampler samp_vs_{srn} [[sampler({srn})]],")
        # Trim trailing comma on last parameter
        lines[-1] = lines[-1].rstrip(",")
        lines.append(") {")
        lines.append("    BayoVSOut out = {};")
        for rn in sorted(used_temps):
            lines.append(f"    float4 r{rn} = float4(0.0f);")
        if uses_addr:
            lines.append("    int4 a0 = int4(0);")
        if uses_loop:
            lines.append("    int aL = 0;")
        for rn, (u, ui) in sorted(vs_inputs.items()):
            sl = attr_slot(u, ui)
            if u == 2:
                # BLENDINDICES (D3DDECLTYPE_UBYTE4 -> MTLVertexFormatUChar4Normalized): exact 0..255 float4!
                lines.append(f"    float4 v{rn} = rint(in.a{sl} * 255.0f);")
            else:
                lines.append(f"    float4 v{rn} = in.a{sl};")
        for rn in sorted(vs_outputs.keys()):
            lines.append(f"    float4 o{rn} = float4(0.0f);")
    else:
        # Pixel shader signature
        ret_ty = "BayoPSOutDepth" if writes_depth else "BayoPSOut"
        lines.append(f"fragment {ret_ty} {fn_name}(")
        lines.append("    BayoPSIn in [[stage_in]],")
        lines.append("    bool front_facing [[front_facing]],")
        lines.append("    constant BayoPSConsts &u [[buffer(15)]],")
        for srn in sorted(samplers.keys()):
            tt = samplers[srn]
            tcls = "texturecube<float>" if tt == 3 else ("texture3d<float>" if tt == 4 else "texture2d<float>")
            lines.append(f"    {tcls} tex_{srn} [[texture({srn})]],")
            lines.append(f"    sampler samp_{srn} [[sampler({srn})]],")
        lines[-1] = lines[-1].rstrip(",")
        lines.append(") {")
        lines.append(f"    {ret_ty} out = {{}};")
        for rn in sorted(used_temps):
            lines.append(f"    float4 r{rn} = float4(0.0f);")
        for rn in sorted(used_colorouts):
            lines.append(f"    float4 oC{rn} = float4(0.0f);")
        if writes_depth:
            lines.append("    float oDepth = in.pos.z;")
        if uses_vpos:
            lines.append("    float4 vPos = float4(in.pos.xy - 0.5f, in.pos.zw);")
        if uses_vface:
            lines.append("    float4 vFace = float4(front_facing ? 1.0f : -1.0f);")
        if uses_loop:
            lines.append("    int aL = 0;")
        for rn, (u, ui) in sorted(ps_inputs.items()):
            sl = var_slot(u, ui)
            lines.append(f"    float4 v{rn} = in.v{sl};")

    # Emit instructions
    cmp_ops = {1: ">", 2: "==", 3: ">=", 4: "<", 5: "!=", 6: "<="}
    rep_id = 0
    for op, tok, args in insns:
        if op in (0, 31, 81, 48, 47):  # nop, dcl, def, defi, defb
            continue
        ops = parse_operands(args, True)
        if op == 1:  # mov
            lines.append(emit_assign(ops[0][0], src_expr(*ops[1])))
        elif op == 2:  # add
            lines.append(emit_assign(ops[0][0], f"{src_expr(*ops[1])} + {src_expr(*ops[2])}"))
        elif op == 3:  # sub
            lines.append(emit_assign(ops[0][0], f"{src_expr(*ops[1])} - {src_expr(*ops[2])}"))
        elif op == 4:  # mad
            lines.append(emit_assign(ops[0][0], f"fma({src_expr(*ops[1])}, {src_expr(*ops[2])}, {src_expr(*ops[3])})"))
        elif op == 5:  # mul
            lines.append(emit_assign(ops[0][0], f"{src_expr(*ops[1])} * {src_expr(*ops[2])}"))
        elif op == 6:  # rcp (scalar replicate)
            s = src_expr(*ops[1])
            lines.append(emit_assign(ops[0][0], f"float4(1.0f / ({s}).x)"))
        elif op == 7:  # rsq (scalar replicate)
            s = src_expr(*ops[1])
            lines.append(emit_assign(ops[0][0], f"float4(rsqrt(max(abs(({s}).x), 1e-20f)))"))
        elif op == 8:  # dp3
            lines.append(emit_assign(ops[0][0], f"float4(dot(({src_expr(*ops[1])}).xyz, ({src_expr(*ops[2])}).xyz))"))
        elif op == 9:  # dp4
            lines.append(emit_assign(ops[0][0], f"float4(dot({src_expr(*ops[1])}, {src_expr(*ops[2])}))"))
        elif op == 10: # min
            lines.append(emit_assign(ops[0][0], f"min({src_expr(*ops[1])}, {src_expr(*ops[2])})"))
        elif op == 11: # max
            lines.append(emit_assign(ops[0][0], f"max({src_expr(*ops[1])}, {src_expr(*ops[2])})"))
        elif op == 12: # slt
            lines.append(emit_assign(ops[0][0], f"select(float4(0.0f), float4(1.0f), {src_expr(*ops[1])} < {src_expr(*ops[2])})"))
        elif op == 13: # sge
            lines.append(emit_assign(ops[0][0], f"select(float4(0.0f), float4(1.0f), {src_expr(*ops[1])} >= {src_expr(*ops[2])})"))
        elif op == 14: # exp (exp2)
            s = src_expr(*ops[1])
            lines.append(emit_assign(ops[0][0], f"float4(exp2(({s}).x))"))
        elif op == 15: # log (log2)
            s = src_expr(*ops[1])
            lines.append(emit_assign(ops[0][0], f"float4(log2(max(abs(({s}).x), 1e-20f)))"))
        elif op == 18: # lrp
            lines.append(emit_assign(ops[0][0], f"mix({src_expr(*ops[3])}, {src_expr(*ops[2])}, {src_expr(*ops[1])})"))
        elif op == 19: # frc
            lines.append(emit_assign(ops[0][0], f"fract({src_expr(*ops[1])})"))
        elif op == 32: # pow
            s1, s2 = src_expr(*ops[1]), src_expr(*ops[2])
            lines.append(emit_assign(ops[0][0], f"float4(pow(max(abs(({s1}).x), 1e-20f), ({s2}).x))"))
        elif op == 35: # abs
            lines.append(emit_assign(ops[0][0], f"abs({src_expr(*ops[1])})"))
        elif op == 36: # nrm
            s = src_expr(*ops[1])
            lines.append(emit_assign(ops[0][0], f"float4(({s}).xyz * rsqrt(max(dot(({s}).xyz, ({s}).xyz), 1e-20f)), 0.0f)"))
        elif op == 37: # sincos (x = cos, y = sin)
            s = src_expr(*ops[1])
            lines.append(emit_assign(ops[0][0], f"float4(cos(({s}).x), sin(({s}).x), 0.0f, 1.0f)"))
        elif op == 46: # mova (round to nearest int)
            lines.append(emit_assign(ops[0][0], f"int4(rint({src_expr(*ops[1])}))", is_int=True))
        elif op == 88: # cmp (src0 >= 0 ? src1 : src2)
            lines.append(emit_assign(ops[0][0], f"select({src_expr(*ops[3])}, {src_expr(*ops[2])}, {src_expr(*ops[1])} >= float4(0.0f))"))
        elif op == 90: # dp2add
            s1, s2, s3 = src_expr(*ops[1]), src_expr(*ops[2]), src_expr(*ops[3])
            lines.append(emit_assign(ops[0][0], f"float4(dot(({s1}).xy, ({s2}).xy) + ({s3}).x)"))
        elif op == 65: # texkill (SM3.0: discard if any component x,y,z,w < 0; no swizzle)
            s = src_expr(*ops[0], swz_override="xyzw")
            lines.append(f"    if (any({s} < float4(0.0f))) discard_fragment();")
        elif op == 66: # texld (2D / Cube / 3D, plus texldp if control bit 16 == 1, texldb if 2)
            coord = src_expr(*ops[1])
            srn = reg_num(ops[2][0])
            ctrl = (tok >> 16) & 0xFF
            tt = samplers.get(srn, 2)
            pfx = "vs_" if not is_ps else ""
            if tt == 3:
                lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xyz)"))
            elif tt == 4:
                lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xyz)"))
            else:
                if ctrl == 1: # texldp
                    lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xy / ({coord}).w)"))
                elif ctrl == 2: # texldb
                    lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xy, bias(({coord}).w))"))
                else:
                    lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xy)"))
        elif op == 95: # texldl
            coord = src_expr(*ops[1])
            srn = reg_num(ops[2][0])
            tt = samplers.get(srn, 2)
            pfx = "vs_" if not is_ps else ""
            if tt == 3:
                lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xyz, level(({coord}).w))"))
            else:
                lines.append(emit_assign(ops[0][0], f"tex_{pfx}{srn}.sample(samp_{pfx}{srn}, ({coord}).xy, level(({coord}).w))"))
        elif op == 41: # ifc
            cc = (tok >> 16) & 0x7
            cop = cmp_ops.get(cc, "==")
            lines.append(f"    if (({src_expr(*ops[0])}).x {cop} ({src_expr(*ops[1])}).x) {{")
        elif op == 40: # if b#
            lines.append(f"    if (({src_expr(*ops[0])}).x != 0) {{")
        elif op == 42: # else
            lines.append("    } else {")
        elif op == 43: # endif
            lines.append("    }")
        elif op == 38: # rep i#
            rep_id += 1
            cnt = src_expr(*ops[0])
            lines.append(f"    for (int _rep{rep_id} = 0; _rep{rep_id} < ({cnt}).x; _rep{rep_id}++) {{")
        elif op == 39: # endrep
            lines.append("    }")
        else:
            raise RuntimeError(f"Unhandled SM3.0 opcode {op} in {fn_name}")

    # Finalize outputs
    if not is_ps:
        pos_emitted = False
        for rn, (u, ui) in sorted(vs_outputs.items()):
            if u == 0 and ui == 0:
                # D3D9 NDC Z is already [0, 1] (matches Metal!), Y is +up (matches Metal!).
                # D3D9 user clip plane 0 (SetClipPlane + D3DRS_CLIPPLANEENABLE): tested in clip space
                # before half-pixel shift so mirrors/windows cut away geometry behind the mirror plane.
                lines.append(f"    out.clip0[0] = dot(o{rn}, d3d9_fixup.clip_plane);")
                # Compensate for D3D9 integer pixel centers (0..W-1) vs Metal half-integer centers (0.5..W-0.5).
                lines.append(f"    o{rn}.xy += o{rn}.w * d3d9_fixup.half_px.xy;")
                lines.append(f"    out.pos = o{rn};")
                pos_emitted = True
            else:
                sl = var_slot(u, ui)
                lines.append(f"    out.v{sl} = o{rn};")
        if not pos_emitted:
            lines.append("    out.pos = float4(0.0f, 0.0f, 0.0f, 1.0f);")
        lines.append("    return out;")
    else:
        for rn in sorted(used_colorouts):
            if rn < 4:
                lines.append(f"    out.c{rn} = oC{rn};")
        if writes_depth:
            lines.append("    out.depth = oDepth;")
        lines.append("    return out;")
    lines.append("}\n")
    cube_mask = 0
    if is_ps:
        for srn, tt in samplers.items():
            if tt == 3 and srn < 16:
                cube_mask |= (1 << srn)
    return "\n".join(lines), cube_mask

def main():
    vso_files = sorted(glob.glob(os.path.join(SHADER_DIR, "*.vso")))
    pso_files = sorted(glob.glob(os.path.join(SHADER_DIR, "*.pso")))

    header = """#include <metal_stdlib>
using namespace metal;

struct BayoVSIn {
    float4 a0  [[attribute(0)]];
    float4 a1  [[attribute(1)]];
    float4 a2  [[attribute(2)]];
    float4 a3  [[attribute(3)]];
    float4 a4  [[attribute(4)]];
    float4 a5  [[attribute(5)]];
    float4 a6  [[attribute(6)]];
    float4 a7  [[attribute(7)]];
    float4 a8  [[attribute(8)]];
    float4 a9  [[attribute(9)]];
    float4 a10 [[attribute(10)]];
    float4 a11 [[attribute(11)]];
    float4 a12 [[attribute(12)]];
    float4 a13 [[attribute(13)]];
    float4 a14 [[attribute(14)]];
    float4 a15 [[attribute(15)]];
    float4 a16 [[attribute(16)]];
    float4 a17 [[attribute(17)]];
    float4 a18 [[attribute(18)]];
    float4 a19 [[attribute(19)]];
};

struct BayoVSFixup {
    float4 half_px;
    float4 clip_plane;
};

struct BayoVSOut {
    float4 pos [[position]];
    float  clip0 [[clip_distance]][1];
    float4 v0;
    float4 v1;
    float4 v2;
    float4 v3;
    float4 v4;
    float4 v5;
    float4 v6;
    float4 v7;
    float4 v8;
    float4 v9;
    float4 v10;
    float4 v11;
    float4 v12;
    float4 v13;
    float4 v14;
    float4 v15;
};

struct BayoPSIn {
    float4 pos [[position]];
    float4 v0;
    float4 v1;
    float4 v2;
    float4 v3;
    float4 v4;
    float4 v5;
    float4 v6;
    float4 v7;
    float4 v8;
    float4 v9;
    float4 v10;
    float4 v11;
    float4 v12;
    float4 v13;
    float4 v14;
    float4 v15;
};

struct BayoPSOut {
    float4 c0 [[color(0)]];
    float4 c1 [[color(1)]];
    float4 c2 [[color(2)]];
    float4 c3 [[color(3)]];
};

struct BayoPSOutDepth {
    float4 c0 [[color(0)]];
    float4 c1 [[color(1)]];
    float4 c2 [[color(2)]];
    float4 c3 [[color(3)]];
    float  depth [[depth(any)]];
};

struct BayoVSConsts {
    float4 c[256];
    int4   ci[16];
    int    cb[16];
};

struct BayoPSConsts {
    float4 c[224];
    int4   ci[16];
    int    cb[16];
};

// Built-in fixed-function / fallback passthrough shaders for screen quads & UI
vertex BayoVSOut bayo_ff_vs(
    BayoVSIn in [[stage_in]],
    constant BayoVSFixup &d3d9_fixup [[buffer(13)]],
    constant BayoVSConsts &u [[buffer(15)]]
) {
    BayoVSOut out = {};
    // Pre-transformed RHW or clip-space quad (u.c[255].yz = 2 / viewport size when RHW mode)
    float4 p = in.a0;
    if (u.c[255].x > 0.5f) {
        out.pos = float4(p.x * u.c[255].y - 1.0f, 1.0f - p.y * u.c[255].z, p.z, 1.0f);
    } else {
        out.pos = p;
    }
    out.clip0[0] = dot(out.pos, d3d9_fixup.clip_plane);
    out.pos.xy += out.pos.w * d3d9_fixup.half_px.xy;
    out.v0  = in.a9;
    out.v12 = in.a7;
    return out;
}

fragment BayoPSOut bayo_ff_ps(
    BayoPSIn in [[stage_in]],
    constant BayoPSConsts &u [[buffer(15)]],
    texture2d<float> tex_0 [[texture(0)]],
    sampler samp_0 [[sampler(0)]]
) {
    BayoPSOut out = {};
    float4 col = (u.c[223].x > 0.5f) ? tex_0.sample(samp_0, in.v0.xy) : float4(1.0f);
    out.c0 = col * ((u.c[223].y > 0.5f) ? in.v12 : float4(1.0f));
    return out;
}

// Hardware-accelerated StretchRect blit shaders (supports arbitrary scale, rects, and pixel formats)
struct BayoBlitOut {
    float4 pos [[position]];
    float2 uv;
};

vertex BayoBlitOut bayo_blit_vs(uint vid [[vertex_id]], constant float4 &uv_rect [[buffer(0)]]) {
    const float2 pos[4] = { float2(-1, 1), float2(1, 1), float2(-1, -1), float2(1, -1) };
    const float2 uv[4]  = { float2(uv_rect.x, uv_rect.y), float2(uv_rect.z, uv_rect.y),
                            float2(uv_rect.x, uv_rect.w), float2(uv_rect.z, uv_rect.w) };
    BayoBlitOut o;
    o.pos = float4(pos[vid], 0.0f, 1.0f);
    o.uv  = uv[vid];
    return o;
}

fragment float4 bayo_blit_ps(BayoBlitOut in [[stage_in]],
                             texture2d<float> src_tex [[texture(0)]],
                             sampler src_samp [[sampler(0)]]) {
    return src_tex.sample(src_samp, in.uv);
}

static inline float4 bayo_mul_mat(float4 v, constant float4 *m) {
    return float4(dot(v, m[0]), dot(v, m[1]), dot(v, m[2]), dot(v, m[3]));
}

// HwShaderPF.fx (flat polygon / full-screen fade & tint overlay: c54=ViewProj, c58=World, c62=MatrialColor)
vertex BayoVSOut fx_pf_vs(
    BayoVSIn in [[stage_in]],
    constant BayoVSFixup &d3d9_fixup [[buffer(13)]],
    constant BayoVSConsts &u [[buffer(15)]]
) {
    BayoVSOut out = {};
    float4 wp = bayo_mul_mat(in.a0, &u.c[58]);
    out.pos   = bayo_mul_mat(wp, &u.c[54]);
    out.clip0[0] = dot(out.pos, d3d9_fixup.clip_plane);
    out.pos.xy += out.pos.w * d3d9_fixup.half_px.xy;
    return out;
}

fragment BayoPSOut fx_pf_ps(BayoPSIn in [[stage_in]], constant BayoPSConsts &u [[buffer(15)]]) {
    BayoPSOut out = {};
    out.c0 = u.c[62];
    return out;
}

// HwShaderPFV.fx (flat polygon with barycentric wireframe outline: c54=ViewProj, c58=World, c62=MatrialColor, c63=OutLineColor)
vertex BayoVSOut fx_pfv_vs(
    BayoVSIn in [[stage_in]],
    constant BayoVSFixup &d3d9_fixup [[buffer(13)]],
    constant BayoVSConsts &u [[buffer(15)]]
) {
    BayoVSOut out = {};
    float4 tp = float4(in.a0.xyz, 1.0f);
    float4 wp = bayo_mul_mat(tp, &u.c[58]);
    out.pos   = bayo_mul_mat(wp, &u.c[54]);
    out.clip0[0] = dot(out.pos, d3d9_fixup.clip_plane);
    out.pos.xy += out.pos.w * d3d9_fixup.half_px.xy;
    out.v1    = out.pos;
    if (in.a0.w > 1.5f)      out.v0 = float4(0.0f, 0.0f, 1.0f, 1.0f);
    else if (in.a0.w > 0.5f) out.v0 = float4(0.0f, 1.0f, 0.0f, 1.0f);
    else                     out.v0 = float4(1.0f, 0.0f, 0.0f, 1.0f);
    return out;
}

fragment BayoPSOut fx_pfv_ps(BayoPSIn in [[stage_in]], constant BayoPSConsts &u [[buffer(15)]]) {
    BayoPSOut out = {};
    float a = in.v0.r + in.v0.g;
    float b = in.v0.g + in.v0.b;
    float c = in.v0.b + in.v0.r;
    float v_max = max(max(a, b), c);
    float o_line = (v_max > u.c[63].a) ? 0.0f : 1.0f;
    float2 v1 = dfdx(in.v0.xy);
    float2 v2 = dfdy(in.v0.xy);
    float cull = (v1.x * v2.y - v2.x * v1.y > 0.0f) ? 0.0f : -1.0f;
    if (o_line * cull < 0.0f) discard_fragment();
    out.c0 = (o_line == 0.0f) ? float4(u.c[63].rgb, 1.0f) : float4(u.c[62].rgb, 1.0f);
    return out;
}

// HwShaderPFT.fx (textured flat polygon: c54=ViewProj, c58=World, c62=MatrialColor, s0=g_Sampler0)
vertex BayoVSOut fx_pft_vs(
    BayoVSIn in [[stage_in]],
    constant BayoVSFixup &d3d9_fixup [[buffer(13)]],
    constant BayoVSConsts &u [[buffer(15)]]
) {
    BayoVSOut out = {};
    float4 wp = bayo_mul_mat(in.a0, &u.c[58]);
    out.pos   = bayo_mul_mat(wp, &u.c[54]);
    out.clip0[0] = dot(out.pos, d3d9_fixup.clip_plane);
    out.pos.xy += out.pos.w * d3d9_fixup.half_px.xy;
    out.v0    = in.a9;
    return out;
}

fragment BayoPSOut fx_pft_ps(
    BayoPSIn in [[stage_in]],
    constant BayoPSConsts &u [[buffer(15)]],
    texture2d<float> tex_0 [[texture(0)]],
    sampler samp_0 [[sampler(0)]]
) {
    BayoPSOut out = {};
    out.c0 = tex_0.sample(samp_0, in.v0.xy) * u.c[62];
    return out;
}

// HwShaderCharacter.fx (textured glyph/font quad: c54=ViewProj, c58=World, c62=MatrialColor, c63=UVPos)
vertex BayoVSOut fx_char_vs(
    BayoVSIn in [[stage_in]],
    constant BayoVSFixup &d3d9_fixup [[buffer(13)]],
    constant BayoVSConsts &u [[buffer(15)]]
) {
    BayoVSOut out = {};
    float4 wp = bayo_mul_mat(in.a0, &u.c[58]);
    out.pos   = bayo_mul_mat(wp, &u.c[54]);
    out.clip0[0] = dot(out.pos, d3d9_fixup.clip_plane);
    out.pos.xy += out.pos.w * d3d9_fixup.half_px.xy;
    out.v0    = float4(u.c[63].x + u.c[63].z * in.a0.x, u.c[63].y + u.c[63].w * in.a0.y, 0.0f, 1.0f);
    return out;
}

fragment BayoPSOut fx_char_ps(
    BayoPSIn in [[stage_in]],
    constant BayoPSConsts &u [[buffer(15)]],
    texture2d<float> tex_0 [[texture(0)]],
    sampler samp_0 [[sampler(0)]]
) {
    BayoPSOut out = {};
    out.c0 = tex_0.sample(samp_0, in.v0.xy) * u.c[62];
    return out;
}

"""
    msl_parts = [header]
    index_entries = [
        # Bayonetta's 4 runtime-compiled .fx HLSL shaders (matched via BYFX tag hash)
        (0x706a30d496c27440, 0, "fx_pf_vs",   "HwShaderPF.fx:VS", 0),
        (0x707e38d496d32ae2, 1, "fx_pf_ps",   "HwShaderPF.fx:PS", 0),
        (0x56a78a2288b900ae, 0, "fx_pfv_vs",  "HwShaderPFV.fx:VS", 0),
        (0x56aed22288bf99b4, 1, "fx_pfv_ps",  "HwShaderPFV.fx:PS", 0),
        (0xa30eb2ed91687429, 0, "fx_pft_vs",  "HwShaderPFT.fx:VS", 0),
        (0xa32372ed917a6373, 1, "fx_pft_ps",  "HwShaderPFT.fx:PS", 0),
        (0xf8daaff0ef47623c, 0, "fx_char_vs", "HwShaderCharacter.fx:VS", 0),
        (0xf8d3e7f0ef41a2b6, 1, "fx_char_ps", "HwShaderCharacter.fx:PS", 0),
    ]
    seen_hashes = {e[0] for e in index_entries}

    for path in vso_files:
        with open(path, "rb") as f:
            blob = f.read()
        h = fnv1a_64(blob)
        if h in seen_hashes:
            continue
        seen_hashes.add(h)
        fn = f"vs_{h:016x}"
        src, cmask = translate_shader(blob, False, fn)
        msl_parts.append(f"// {os.path.basename(path)}\n" + src)
        index_entries.append((h, 0, fn, os.path.basename(path), cmask))

    for path in pso_files:
        with open(path, "rb") as f:
            blob = f.read()
        h = fnv1a_64(blob)
        if h in seen_hashes:
            continue
        seen_hashes.add(h)
        fn = f"ps_{h:016x}"
        src, cmask = translate_shader(blob, True, fn)
        msl_parts.append(f"// {os.path.basename(path)}\n" + src)
        index_entries.append((h, 1, fn, os.path.basename(path), cmask))

    with open(OUT_METAL, "w") as f:
        f.write("\n".join(msl_parts))

    with open(OUT_INDEX, "w") as f:
        f.write("/* Auto-generated Bayonetta AOT Metal shader index */\n")
        f.write("typedef struct BayoShaderEntry { uint64_t hash; int is_ps; const char *fn_name; const char *orig_name; uint16_t cube_mask; } BayoShaderEntry;\n")
        f.write("static const BayoShaderEntry g_bayo_aot_shaders[] = {\n")
        for h, is_ps, fn, orig, cmask in index_entries:
            f.write(f'    {{ 0x{h:016x}ull, {is_ps}, "{fn}", "{orig}", 0x{cmask:04x}u }},\n')
        f.write("};\n")
        f.write(f"static const int g_bayo_aot_shader_count = {len(index_entries)};\n")

    with open(OUT_TSV, "w") as f:
        f.write("# hash\tis_ps\tfn_name\torig_name\tcube_mask\n")
        for h, is_ps, fn, orig, cmask in index_entries:
            f.write(f"{h:016x}\t{is_ps}\t{fn}\t{orig}\t{cmask:04x}\n")

    print(f"Generated {OUT_METAL} with {len(index_entries)} unique shaders ({len(vso_files)} .vso, {len(pso_files)} .pso + 4 .fx)")
    skip_metallib = ("--no-metallib" in sys.argv) or (os.environ.get("BAYO_NO_METALLIB") == "1")
    if not skip_metallib and subprocess.call(["xcrun", "-sdk", "macosx", "metal", "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0:
        subprocess.check_call(["xcrun", "-sdk", "macosx", "metal", "-O2", "-c", OUT_METAL, "-o", OUT_AIR])
        subprocess.check_call(["xcrun", "-sdk", "macosx", "metallib", OUT_AIR, "-o", OUT_LIB])
        sz = os.path.getsize(OUT_LIB)
        print(f"SUCCESS! Compiled {OUT_LIB} ({sz:,} bytes)")
    else:
        print("Skipping offline metallib; shaders will compile in-process via Apple Metal framework.")

if __name__ == "__main__":
    main()
