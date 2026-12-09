/* ovr_crt.c - The 6 hand-written manual overrides for Bayonetta.exe (100% XRC coverage).
 *   00d77e30  __ftol2_sse (st0 -> edx:eax truncated 64-bit int)
 *   00d77e66  __ftol2     (st0 -> edx:eax truncated 64-bit int)
 *   00d77f00  _CIpow      (st1 ^ st0 -> st0)
 *   00d77f1e  _CIfmod     (fmod(st1, st0) -> st0)
 *   00d78644  _CIcos      (cos(st0) -> st0)
 *   00d026f0  CRI M2V MMX block fill (pinsrw/pshufw fallback)
 */
#include <math.h>
#include "xrc.h"

typedef struct XrcManual {
    u32 addr;
    XFn fn;
    const char *name;
} XrcManual;

static void xrc_ret0(XCtx *c) {
    c->eip = M32(c->esp);
    c->esp += 4;
}

static void XRC_CC m_ftol2(XCtx *c) {
    u64 v = xrc_i64(xrc_rint(c->fa[0], 3));
    c->eax = (u32)v;
    c->edx = (u32)(v >> 32);
    xrc_ret0(c);
}

static void XRC_CC m_CIpow(XCtx *c) {
    /* MSVC _CIpow: st(1) = base (fa[1]), st(0) = exp (fa[0]) */
    c->st0 = pow(c->fa[1], c->fa[0]);
    xrc_ret0(c);
}

static void XRC_CC m_CIfmod(XCtx *c) {
    /* MSVC _CIfmod: st(1) = x (fa[1]), st(0) = y (fa[0]) */
    c->st0 = fmod(c->fa[1], c->fa[0]);
    xrc_ret0(c);
}

static void XRC_CC m_CIcos(XCtx *c) {
    c->st0 = cos(c->fa[0]);
    xrc_ret0(c);
}

static void XRC_CC m_m2v_mmx_fill(XCtx *c) {
    /* 00d026f0: CRI M2V MMX DC fill; xrc_cpuid hides MMX so normally unused,
     * implemented safely in C matching 00d026f0's cdecl (dst, dc_val) signature. */
    u32 dst = M32(c->esp + 8);
    s32 val = (s32)M32(c->esp + 12);
    u16 w = (u16)((val < 0) ? -((-val + 4) >> 3) : ((val + 4) >> 3));
    if (dst) {
        for (int i = 0; i < 64; i++) {
            M16(dst + (u32)(i * 2)) = w;
        }
    }
    xrc_ret0(c);
}

const XrcManual xrc_manual_crt[] = {
    {0x00d77e30u, m_ftol2,      "__ftol2_sse"},
    {0x00d77e66u, m_ftol2,      "__ftol2"},
    {0x00d77f00u, m_CIpow,      "_CIpow"},
    {0x00d77f1eu, m_CIfmod,     "_CIfmod"},
    {0x00d78644u, m_CIcos,      "_CIcos"},
    {0x00d026f0u, m_m2v_mmx_fill, "cri_m2v_mmx_fill"},
};

const unsigned xrc_manual_crt_count = (unsigned)(sizeof(xrc_manual_crt) / sizeof(xrc_manual_crt[0]));
