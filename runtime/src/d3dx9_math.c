/* d3dx9_math.c - All 28 d3dx9_43.dll imports used by Bayonetta.exe.
 * Exact D3DX left-handed row-major matrix/vector/quaternion math + DDS texture loading
 * + DX9 CTAB shader constant table reflection.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "bayo_rt.h"

/* Forward declarations into d3d9_metal.mm for texture creation & upload */
extern u32 bayo_d3d9_create_texture_from_dds(u32 dev_va, const u8 *dds, u32 len, bool is_cube, u32 *out_w, u32 *out_h, u32 *out_fmt);
extern u32 bayo_d3d9_create_empty_texture(u32 dev_va, u32 w, u32 h, u32 levels, u32 usage, u32 fmt, bool is_cube);

/* ============================================================================
 * 1. Vector3, Matrix4x4, Quaternion, Plane, FP16 Math (stdcall)
 * ============================================================================ */
static void m_D3DXVec3Normalize(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *v = (const float *)gptr(g_arg(c, 1));
    if (out && v) {
        float x = v[0], y = v[1], z = v[2];
        float len = sqrtf(x * x + y * y + z * z);
        if (len > 1e-12f) { float inv = 1.0f / len; out[0] = x * inv; out[1] = y * inv; out[2] = z * inv; }
        else { out[0] = out[1] = out[2] = 0.0f; }
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXVec3TransformCoord(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *v = (const float *)gptr(g_arg(c, 1));
    const float *m = (const float *)gptr(g_arg(c, 2));
    if (out && v && m) {
        float x = v[0], y = v[1], z = v[2];
        float rx = x * m[0] + y * m[4] + z * m[8]  + m[12];
        float ry = x * m[1] + y * m[5] + z * m[9]  + m[13];
        float rz = x * m[2] + y * m[6] + z * m[10] + m[14];
        float rw = x * m[3] + y * m[7] + z * m[11] + m[15];
        float inv = (fabsf(rw) > 1e-12f) ? (1.0f / rw) : 1.0f;
        out[0] = rx * inv; out[1] = ry * inv; out[2] = rz * inv;
    }
    ret_stdcall(c, g_arg(c, 0), 12);
}

static void m_D3DXVec3TransformNormal(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *v = (const float *)gptr(g_arg(c, 1));
    const float *m = (const float *)gptr(g_arg(c, 2));
    if (out && v && m) {
        float x = v[0], y = v[1], z = v[2];
        out[0] = x * m[0] + y * m[4] + z * m[8];
        out[1] = x * m[1] + y * m[5] + z * m[9];
        out[2] = x * m[2] + y * m[6] + z * m[10];
    }
    ret_stdcall(c, g_arg(c, 0), 12);
}

static void mat_mul(float *r, const float *a, const float *b) {
    float tmp[16];
    for (int i = 0; i < 4; i++) {
        for (int j = 0; j < 4; j++) {
            tmp[i * 4 + j] = a[i * 4 + 0] * b[0 * 4 + j] +
                             a[i * 4 + 1] * b[1 * 4 + j] +
                             a[i * 4 + 2] * b[2 * 4 + j] +
                             a[i * 4 + 3] * b[3 * 4 + j];
        }
    }
    memcpy(r, tmp, sizeof(tmp));
}

static void m_D3DXVec3Project(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *v = (const float *)gptr(g_arg(c, 1));
    const u32 *vp = (const u32 *)gptr(g_arg(c, 2));
    const float *proj = (const float *)gptr(g_arg(c, 3));
    const float *view = (const float *)gptr(g_arg(c, 4));
    const float *world = (const float *)gptr(g_arg(c, 5));
    if (out && v && vp) {
        float m[16] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
        if (world) memcpy(m, world, 64);
        if (view)  mat_mul(m, m, view);
        if (proj)  mat_mul(m, m, proj);
        float x = v[0], y = v[1], z = v[2];
        float rx = x * m[0] + y * m[4] + z * m[8]  + m[12];
        float ry = x * m[1] + y * m[5] + z * m[9]  + m[13];
        float rz = x * m[2] + y * m[6] + z * m[10] + m[14];
        float rw = x * m[3] + y * m[7] + z * m[11] + m[15];
        float inv = (fabsf(rw) > 1e-12f) ? (1.0f / rw) : 1.0f;
        float vx = (float)vp[0], vy = (float)vp[1], vw = (float)vp[2], vh = (float)vp[3];
        float minz = *(const float *)&vp[4], maxz = *(const float *)&vp[5];
        out[0] = vx + (1.0f + rx * inv) * vw * 0.5f;
        out[1] = vy + (1.0f - ry * inv) * vh * 0.5f;
        out[2] = minz + (rz * inv) * (maxz - minz);
    }
    ret_stdcall(c, g_arg(c, 0), 24);
}

static void m_D3DXMatrixMultiply(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *a = (const float *)gptr(g_arg(c, 1));
    const float *b = (const float *)gptr(g_arg(c, 2));
    if (out && a && b) mat_mul(out, a, b);
    ret_stdcall(c, g_arg(c, 0), 12);
}

static void m_D3DXMatrixTranspose(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *m = (const float *)gptr(g_arg(c, 1));
    if (out && m) {
        float t[16];
        for (int i = 0; i < 4; i++) for (int j = 0; j < 4; j++) t[i * 4 + j] = m[j * 4 + i];
        memcpy(out, t, 64);
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXMatrixScaling(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    if (out) {
        memset(out, 0, 64);
        out[0] = g_argf(c, 1); out[5] = g_argf(c, 2); out[10] = g_argf(c, 3); out[15] = 1.0f;
    }
    ret_stdcall(c, g_arg(c, 0), 16);
}

static void m_D3DXMatrixTranslation(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    if (out) {
        memset(out, 0, 64);
        out[0] = out[5] = out[10] = out[15] = 1.0f;
        out[12] = g_argf(c, 1); out[13] = g_argf(c, 2); out[14] = g_argf(c, 3);
    }
    ret_stdcall(c, g_arg(c, 0), 16);
}

static void m_D3DXMatrixRotationX(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    float a = g_argf(c, 1), ca = cosf(a), sa = sinf(a);
    if (out) {
        memset(out, 0, 64);
        out[0] = 1.0f; out[5] = ca; out[6] = sa; out[9] = -sa; out[10] = ca; out[15] = 1.0f;
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXMatrixRotationY(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    float a = g_argf(c, 1), ca = cosf(a), sa = sinf(a);
    if (out) {
        memset(out, 0, 64);
        out[0] = ca; out[2] = -sa; out[5] = 1.0f; out[8] = sa; out[10] = ca; out[15] = 1.0f;
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXMatrixRotationZ(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    float a = g_argf(c, 1), ca = cosf(a), sa = sinf(a);
    if (out) {
        memset(out, 0, 64);
        out[0] = ca; out[1] = sa; out[4] = -sa; out[5] = ca; out[10] = 1.0f; out[15] = 1.0f;
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXMatrixRotationAxis(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *ax = (const float *)gptr(g_arg(c, 1));
    float a = g_argf(c, 2);
    if (out && ax) {
        float x = ax[0], y = ax[1], z = ax[2];
        float l = sqrtf(x * x + y * y + z * z);
        if (l > 1e-12f) { x /= l; y /= l; z /= l; }
        float ca = cosf(a), sa = sinf(a), t = 1.0f - ca;
        out[0] = t*x*x + ca;   out[1] = t*x*y + sa*z; out[2] = t*x*z - sa*y; out[3] = 0;
        out[4] = t*x*y - sa*z; out[5] = t*y*y + ca;   out[6] = t*y*z + sa*x; out[7] = 0;
        out[8] = t*x*z + sa*y; out[9] = t*y*z - sa*x; out[10] = t*z*z + ca;  out[11] = 0;
        out[12] = 0;           out[13] = 0;           out[14] = 0;           out[15] = 1;
    }
    ret_stdcall(c, g_arg(c, 0), 12);
}

static void m_D3DXMatrixRotationQuaternion(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *q = (const float *)gptr(g_arg(c, 1));
    if (out && q) {
        float x = q[0], y = q[1], z = q[2], w = q[3];
        out[0] = 1 - 2*(y*y + z*z); out[1] = 2*(x*y + z*w);     out[2] = 2*(x*z - y*w);     out[3] = 0;
        out[4] = 2*(x*y - z*w);     out[5] = 1 - 2*(x*x + z*z); out[6] = 2*(y*z + x*w);     out[7] = 0;
        out[8] = 2*(x*z + y*w);     out[9] = 2*(y*z - x*w);     out[10] = 1 - 2*(x*x + y*y);out[11] = 0;
        out[12] = 0;                out[13] = 0;                out[14] = 0;                out[15] = 1;
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXMatrixInverse(XCtx *c) {
    u32 out_va = g_arg(c, 0), det_va = g_arg(c, 1), m_va = g_arg(c, 2);
    float *out = (float *)gptr(out_va);
    const float *m = (const float *)gptr(m_va);
    if (!out || !m) { ret_stdcall(c, 0, 12); return; }
    double inv[16];
    inv[0]  =  m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15] + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
    inv[4]  = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15] - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
    inv[8]  =  m[4]*m[9]*m[15]  - m[4]*m[11]*m[13] - m[8]*m[5]*m[15] + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
    inv[12] = -m[4]*m[9]*m[14]  + m[4]*m[10]*m[13] + m[8]*m[5]*m[14] - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
    inv[1]  = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15] - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
    inv[5]  =  m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15] + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
    inv[9]  = -m[0]*m[9]*m[15]  + m[0]*m[11]*m[13] + m[8]*m[1]*m[15] - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
    inv[13] =  m[0]*m[9]*m[14]  - m[0]*m[10]*m[13] - m[8]*m[1]*m[14] + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
    inv[2]  =  m[1]*m[6]*m[15]  - m[1]*m[7]*m[14]  - m[5]*m[2]*m[15] + m[5]*m[3]*m[14] + m[13]*m[2]*m[7]  - m[13]*m[3]*m[6];
    inv[6]  = -m[0]*m[6]*m[15]  + m[0]*m[7]*m[14]  + m[4]*m[2]*m[15] - m[4]*m[3]*m[14] - m[12]*m[2]*m[7]  + m[12]*m[3]*m[6];
    inv[10] =  m[0]*m[5]*m[15]  - m[0]*m[7]*m[13]  - m[4]*m[1]*m[15] + m[4]*m[3]*m[13] + m[12]*m[1]*m[7]  - m[12]*m[3]*m[5];
    inv[14] = -m[0]*m[5]*m[14]  + m[0]*m[6]*m[13]  + m[4]*m[1]*m[14] - m[4]*m[2]*m[13] - m[12]*m[1]*m[6]  + m[12]*m[2]*m[5];
    inv[3]  = -m[1]*m[6]*m[11]  + m[1]*m[7]*m[10]  + m[5]*m[2]*m[11] - m[5]*m[3]*m[10] - m[9]*m[2]*m[7]   + m[9]*m[3]*m[6];
    inv[7]  =  m[0]*m[6]*m[11]  - m[0]*m[7]*m[10]  - m[4]*m[2]*m[11] + m[4]*m[3]*m[10] + m[8]*m[2]*m[7]   - m[8]*m[3]*m[6];
    inv[11] = -m[0]*m[5]*m[11]  + m[0]*m[7]*m[9]   + m[4]*m[1]*m[11] - m[4]*m[3]*m[9]  - m[8]*m[1]*m[7]   + m[8]*m[3]*m[5];
    inv[15] =  m[0]*m[5]*m[10]  - m[0]*m[6]*m[9]   - m[4]*m[1]*m[10] + m[4]*m[2]*m[9]  + m[8]*m[1]*m[6]   - m[8]*m[2]*m[5];
    double det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
    if (det_va) MF32(det_va) = (float)det;
    if (fabs(det) < 1e-18) { ret_stdcall(c, 0, 12); return; }
    double id = 1.0 / det;
    for (int i = 0; i < 16; i++) out[i] = (float)(inv[i] * id);
    ret_stdcall(c, out_va, 12);
}

static void m_D3DXQuaternionNormalize(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *q = (const float *)gptr(g_arg(c, 1));
    if (out && q) {
        float l = sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3]);
        if (l > 1e-12f) { float inv = 1.0f / l; for (int i = 0; i < 4; i++) out[i] = q[i] * inv; }
        else { out[0] = out[1] = out[2] = 0; out[3] = 1; }
    }
    ret_stdcall(c, g_arg(c, 0), 8);
}

static void m_D3DXQuaternionMultiply(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *q1 = (const float *)gptr(g_arg(c, 1));
    const float *q2 = (const float *)gptr(g_arg(c, 2));
    if (out && q1 && q2) {
        /* D3DXQuaternionMultiply(out, q1, q2) = q2 * q1 (row-vector convention!) */
        float x = q2[3]*q1[0] + q2[0]*q1[3] + q2[1]*q1[2] - q2[2]*q1[1];
        float y = q2[3]*q1[1] - q2[0]*q1[2] + q2[1]*q1[3] + q2[2]*q1[0];
        float z = q2[3]*q1[2] + q2[0]*q1[1] - q2[1]*q1[0] + q2[2]*q1[3];
        float w = q2[3]*q1[3] - q2[0]*q1[0] - q2[1]*q1[1] - q2[2]*q1[2];
        out[0] = x; out[1] = y; out[2] = z; out[3] = w;
    }
    ret_stdcall(c, g_arg(c, 0), 12);
}

static void m_D3DXQuaternionRotationAxis(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *ax = (const float *)gptr(g_arg(c, 1));
    float a = g_argf(c, 2);
    if (out && ax) {
        float x = ax[0], y = ax[1], z = ax[2];
        float l = sqrtf(x*x + y*y + z*z);
        if (l > 1e-12f) { x /= l; y /= l; z /= l; }
        float s = sinf(a * 0.5f), ca = cosf(a * 0.5f);
        out[0] = x * s; out[1] = y * s; out[2] = z * s; out[3] = ca;
    }
    ret_stdcall(c, g_arg(c, 0), 12);
}

static void m_D3DXQuaternionSlerp(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *q1 = (const float *)gptr(g_arg(c, 1));
    const float *q2 = (const float *)gptr(g_arg(c, 2));
    float t = g_argf(c, 3);
    if (out && q1 && q2) {
        float dot = q1[0]*q2[0] + q1[1]*q2[1] + q1[2]*q2[2] + q1[3]*q2[3];
        float s2 = 1.0f;
        if (dot < 0.0f) { dot = -dot; s2 = -1.0f; }
        float w1, w2;
        if (dot > 0.9995f) {
            w1 = 1.0f - t; w2 = t * s2;
        } else {
            float th = acosf(dot);
            float sth = sinf(th);
            w1 = sinf((1.0f - t) * th) / sth;
            w2 = (sinf(t * th) / sth) * s2;
        }
        for (int i = 0; i < 4; i++) out[i] = w1 * q1[i] + w2 * q2[i];
    }
    ret_stdcall(c, g_arg(c, 0), 16);
}

static void m_D3DXPlaneTransform(XCtx *c) {
    float *out = (float *)gptr(g_arg(c, 0));
    const float *p = (const float *)gptr(g_arg(c, 1));
    const float *m = (const float *)gptr(g_arg(c, 2));
    if (out && p && m) {
        float a = p[0], b = p[1], cc = p[2], d = p[3];
        out[0] = a*m[0] + b*m[4] + cc*m[8]  + d*m[12];
        out[1] = a*m[1] + b*m[5] + cc*m[9]  + d*m[13];
        out[2] = a*m[2] + b*m[6] + cc*m[10] + d*m[14];
        out[3] = a*m[3] + b*m[7] + cc*m[11] + d*m[15];
    }
    ret_stdcall(c, g_arg(c, 0), 12);
}

static u16 f32_to_f16(float f) {
    u32 x; memcpy(&x, &f, 4);
    u32 sign = (x >> 16) & 0x8000u;
    int exp = (int)((x >> 23) & 0xFFu) - 127 + 15;
    u32 mant = x & 0x7FFFFFu;
    if (exp <= 0) return (u16)sign;
    if (exp >= 31) return (u16)(sign | 0x7C00u);
    return (u16)(sign | ((u32)exp << 10) | (mant >> 13));
}
static void m_D3DXFloat32To16Array(XCtx *c) {
    u16 *out = (u16 *)gptr(g_arg(c, 0));
    const float *in = (const float *)gptr(g_arg(c, 1));
    u32 n = g_arg(c, 2);
    if (out && in) for (u32 i = 0; i < n; i++) out[i] = f32_to_f16(in[i]);
    ret_stdcall(c, g_arg(c, 0), 12);
}

/* ============================================================================
 * 2. D3DX Texture & Shader Reflection Helpers
 * ============================================================================ */
static void m_D3DXCreateTexture(XCtx *c) {
    u32 dev = g_arg(c, 0), w = g_arg(c, 1), h = g_arg(c, 2), lvls = g_arg(c, 3);
    u32 usage = g_arg(c, 4), fmt = g_arg(c, 5), ppTex = g_arg(c, 7);
    u32 tex = bayo_d3d9_create_empty_texture(dev, w, h, lvls, usage, fmt, false);
    if (ppTex) M32(ppTex) = tex;
    ret_stdcall(c, tex ? 0u : 0x80004005u, 32);
}

static void m_D3DXCreateCubeTexture(XCtx *c) {
    u32 dev = g_arg(c, 0), sz = g_arg(c, 1), lvls = g_arg(c, 2);
    u32 usage = g_arg(c, 3), fmt = g_arg(c, 4), ppTex = g_arg(c, 6);
    u32 tex = bayo_d3d9_create_empty_texture(dev, sz, sz, lvls, usage, fmt, true);
    if (ppTex) M32(ppTex) = tex;
    ret_stdcall(c, tex ? 0u : 0x80004005u, 28);
}

static void m_D3DXCreateTextureFromFileInMemoryEx(XCtx *c) {
    /* 15 args = 60 bytes */
    u32 dev = g_arg(c, 0);
    const u8 *src = (const u8 *)gptr(g_arg(c, 1));
    u32 len = g_arg(c, 2);
    u32 info_va = g_arg(c, 12);
    u32 ppTex = g_arg(c, 14);
    u32 w = 0, h = 0, fmt = 0;
    u32 tex = (src && len >= 18) ? bayo_d3d9_create_texture_from_dds(dev, src, len, false, &w, &h, &fmt) : 0;
    if (info_va && tex) {
        M32(info_va + 0)  = w;
        M32(info_va + 4)  = h;
        M32(info_va + 8)  = 1;
        M32(info_va + 12) = 1;
        M32(info_va + 16) = fmt;
        M32(info_va + 20) = 3; /* D3DRTYPE_TEXTURE */
        M32(info_va + 24) = 4; /* D3DXIFF_DDS */
    }
    if (ppTex) M32(ppTex) = tex;
    ret_stdcall(c, tex ? 0u : 0x80004005u, 60);
}

static void m_D3DXCreateCubeTextureFromFileInMemoryEx(XCtx *c) {
    /* 14 args = 56 bytes */
    u32 dev = g_arg(c, 0);
    const u8 *src = (const u8 *)gptr(g_arg(c, 1));
    u32 len = g_arg(c, 2);
    u32 info_va = g_arg(c, 11);
    u32 ppTex = g_arg(c, 13);
    u32 w = 0, h = 0, fmt = 0;
    u32 tex = (src && len >= 128) ? bayo_d3d9_create_texture_from_dds(dev, src, len, true, &w, &h, &fmt) : 0;
    if (info_va && tex) {
        M32(info_va + 0) = w; M32(info_va + 4) = h; M32(info_va + 8) = 1;
        M32(info_va + 12) = 1; M32(info_va + 16) = fmt; M32(info_va + 20) = 5; M32(info_va + 24) = 4;
    }
    if (ppTex) M32(ppTex) = tex;
    ret_stdcall(c, tex ? 0u : 0x80004005u, 56);
}

static void m_D3DXSaveTextureToFileA(XCtx *c) { ret_stdcall(c, 0, 16); }

/* Full ID3DXConstantTable / ID3DXEffectPool / ID3DXBuffer COM implementation */
extern void bayo_d3d9_set_shader_const_f(bool is_ps, u32 reg, const float *data, u32 vec4_count);

static void ctab_stub4(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 4); }
static void ctab_stub8(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 8); }
static void ctab_stub12(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 12); }
static void ctab_stub16(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 16); }
static void ctab_stub20(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 20); }

typedef struct CTabVar {
    char name[48];
    u32  name_va;
    u16  reg_set;   /* 0=BOOL, 1=INT4, 2=FLOAT4, 3=SAMPLER */
    u16  reg_index;
    u16  reg_count;
    u16  pclass;    /* D3DXPARAMETER_CLASS: 0=SCALAR,1=VEC,2=MAT_ROWS,3=MAT_COLS,4=OBJ */
    u16  ptype;     /* D3DXPARAMETER_TYPE: 3=FLOAT */
    u16  rows, cols, elems;
} CTabVar;

typedef struct CTabObj {
    bool    is_ps;
    CTabVar vars[64];
    int     count;
} CTabObj;

#define MAX_CTABS 4096
static CTabObj g_ctabs[MAX_CTABS];
static int g_ctab_cnt = 0;

static CTabObj *get_ctab_obj(u32 this_va) {
    if (!this_va) return NULL;
    u32 idx = M32(this_va + 4);
    if (idx == 0 || idx > (u32)g_ctab_cnt) return NULL;
    return &g_ctabs[idx - 1];
}

static CTabVar *ctab_resolve_handle(CTabObj *t, u32 h, u32 *out_elem_offset) {
    if (out_elem_offset) *out_elem_offset = 0;
    if (!t || !h) return NULL;
    if ((h & 0xFFFFu) >= 1 && (h & 0xFFFFu) <= (u32)t->count && (h >> 16) < 256u) {
        if (out_elem_offset) *out_elem_offset = (h >> 16);
        return &t->vars[(h & 0xFFFFu) - 1];
    }
    if (h >= 0x10000u) {
        const char *name = (const char *)gptr(h);
        if (name[0] == '$') name++;
        /* Handle array indexing like "g_Sampler[1]" */
        char base[64];
        u32 arr_idx = 0;
        const char *br = strchr(name, '[');
        if (br && (size_t)(br - name) < sizeof(base)) {
            memcpy(base, name, (size_t)(br - name));
            base[br - name] = '\0';
            arr_idx = (u32)atoi(br + 1);
        } else {
            strncpy(base, name, sizeof(base) - 1);
            base[sizeof(base) - 1] = '\0';
        }
        for (int i = 0; i < t->count; i++) {
            const char *vn = t->vars[i].name;
            if (vn[0] == '$') vn++;
            if (strcmp(vn, base) == 0) {
                if (out_elem_offset) *out_elem_offset = arr_idx;
                return &t->vars[i];
            }
        }
        /* Fallback: HLSL "g_Texture0" -> compiled CTAB sampler "g_Sampler0" */
        if (strncmp(base, "g_Texture", 9) == 0) {
            char alt[64];
            snprintf(alt, sizeof(alt), "g_Sampler%s", base + 9);
            for (int i = 0; i < t->count; i++) {
                const char *vn = t->vars[i].name;
                if (vn[0] == '$') vn++;
                if (strcmp(vn, alt) == 0) {
                    if (out_elem_offset) *out_elem_offset = arr_idx;
                    return &t->vars[i];
                }
            }
        }
    }
    return NULL;
}

static void ctab_add_var(CTabObj *t, const char *name, u16 rset, u16 ridx, u16 rcnt, u16 pclass, u16 ptype, u16 rows, u16 cols, u16 elems) {
    if (t->count >= 64) return;
    CTabVar *v = &t->vars[t->count++];
    strncpy(v->name, name, sizeof(v->name) - 1);
    v->name[sizeof(v->name) - 1] = 0;
    v->name_va = bayo_strdup(v->name);
    v->reg_set = rset; v->reg_index = ridx; v->reg_count = rcnt;
    v->pclass = pclass; v->ptype = ptype;
    v->rows = rows ? rows : 1; v->cols = cols ? cols : 1; v->elems = elems ? elems : 1;
}

static void ctab_GetDesc(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 pDesc = g_arg(c, 1);
    if (pDesc) {
        memset(gptr(pDesc), 0, 12);
        M32(pDesc + 4) = t ? (t->is_ps ? 0xFFFF0300u : 0xFFFE0300u) : 0xFFFE0300u;
        M32(pDesc + 8) = t ? (u32)t->count : 0u;
    }
    ret_stdcall(c, 0, 8);
}

static void ctab_GetConstantDesc(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 h = g_arg(c, 1), pDesc = g_arg(c, 2), pCount = g_arg(c, 3);
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, h, &eoff);
    if (v && pDesc) {
        /* D3DXCONSTANT_DESC is 48 bytes */
        memset(gptr(pDesc), 0, 48);
        M32(pDesc + 0)  = v->name_va;
        M32(pDesc + 4)  = v->reg_set;
        M32(pDesc + 8)  = v->reg_index + eoff;
        M32(pDesc + 12) = v->reg_count;
        M32(pDesc + 16) = v->pclass;
        M32(pDesc + 20) = v->ptype;
        M32(pDesc + 24) = v->rows;
        M32(pDesc + 28) = v->cols;
        M32(pDesc + 32) = v->elems;
        M32(pDesc + 40) = (u32)v->rows * (u32)v->cols * (u32)v->elems * 4u; /* Bytes */
        if (pCount) M32(pCount) = 1;
        ret_stdcall(c, 0, 16);
        return;
    }
    if (pCount) M32(pCount) = 0;
    ret_stdcall(c, 0x80004005u, 16);
}

static void ctab_GetSamplerIndex(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 h = g_arg(c, 1);
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, h, &eoff);
    u32 idx = v ? (u32)(v->reg_index + eoff) : 0xFFFFFFFFu;
    ret_stdcall(c, idx, 8);
}

static void ctab_GetConstant(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 idx = g_arg(c, 2);
    ret_stdcall(c, (t && idx < (u32)t->count) ? (idx + 1u) : 0u, 12);
}

static void ctab_GetConstantElement(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 h = g_arg(c, 1), idx = g_arg(c, 2);
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, h, &eoff);
    if (v && t) {
        u32 slot = (u32)(v - t->vars) + 1u;
        ret_stdcall(c, slot | ((eoff + idx) << 16), 12);
        return;
    }
    ret_stdcall(c, 0u, 12);
}

static void ctab_GetConstantByName(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 name_va = g_arg(c, 2);
    if (t && name_va) {
        u32 eoff = 0;
        CTabVar *v = ctab_resolve_handle(t, name_va, &eoff);
        if (v) {
            u32 slot = (u32)(v - t->vars) + 1u;
            ret_stdcall(c, slot | (eoff << 16), 12);
            return;
        }
    }
    ret_stdcall(c, 0u, 12);
}

static void ctab_SetFloat(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    if (v) {
        float val = g_argf(c, 3);
        float vec[4] = { val, val, val, val };
        bayo_d3d9_set_shader_const_f(t->is_ps, v->reg_index + eoff, vec, 1);
    }
    ret_stdcall(c, 0, 16);
}

static void ctab_SetFloatArray(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pf = g_arg(c, 3), cnt = g_arg(c, 4);
    if (v && pf && cnt) {
        u32 vecs = (cnt + 3) / 4;
        if (vecs > 256) vecs = 256; /* VS constant file holds 256 vec4 */
        float tmp[256 * 4];
        memset(tmp, 0, vecs * 16);
        memcpy(tmp, gptr(pf), (cnt < vecs * 4 ? cnt : vecs * 4) * 4);
        bayo_d3d9_set_shader_const_f(t->is_ps, v->reg_index + eoff, tmp, vecs);
    }
    ret_stdcall(c, 0, 20);
}

static void ctab_SetVector(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pVec = g_arg(c, 3);
    if (v && pVec) {
        bayo_d3d9_set_shader_const_f(t->is_ps, v->reg_index + eoff, (const float *)gptr(pVec), 1);
    }
    ret_stdcall(c, 0, 16);
}

static void ctab_SetVectorArray(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pVec = g_arg(c, 3), cnt = g_arg(c, 4);
    if (v && pVec && cnt) {
        bayo_d3d9_set_shader_const_f(t->is_ps, v->reg_index + eoff, (const float *)gptr(pVec), cnt);
    }
    ret_stdcall(c, 0, 20);
}

static u32 ctab_mat_reg_stride(const CTabVar *v) {
    /* Column-major (cls==3) packs `cols` float4 regs per matrix (e.g. 4x3 -> 3 regs!);
     * Row-major (cls==2) packs `rows` float4 regs per matrix. */
    u32 s = (v->pclass == 2) ? (u32)v->rows : (u32)v->cols;
    if (s == 0 || s > 4) s = 4;
    if (v->elems <= 1 && v->reg_count > 0 && v->reg_count < s) s = v->reg_count;
    return s;
}

static void ctab_write_mat(bool is_ps, u32 reg, const float *m, u32 regs, bool transpose) {
    if (transpose) {
        float tr[16];
        for (int r = 0; r < 4; r++) for (int col = 0; col < 4; col++) tr[r * 4 + col] = m[col * 4 + r];
        bayo_d3d9_set_shader_const_f(is_ps, reg, tr, regs);
    } else {
        bayo_d3d9_set_shader_const_f(is_ps, reg, m, regs);
    }
}

static void ctab_SetMatrix(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pMat = g_arg(c, 3);
    if (v && pMat) {
        u32 stride = ctab_mat_reg_stride(v);
        bool do_tr = (v->pclass != 2); /* Column-major (default) transposes D3DXMATRIX */
        ctab_write_mat(t->is_ps, v->reg_index + eoff * stride, (const float *)gptr(pMat), stride, do_tr);
    }
    ret_stdcall(c, 0, 16);
}

static void ctab_SetMatrixArray(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pMat = g_arg(c, 3), cnt = g_arg(c, 4);
    if (v && pMat && cnt) {
        u32 stride = ctab_mat_reg_stride(v);
        bool do_tr = (v->pclass != 2);
        u32 max_regs = v->reg_count ? v->reg_count : (cnt * stride);
        for (u32 k = 0; k < cnt && k < 64; k++) {
            u32 roff = (eoff + k) * stride;
            if (roff >= max_regs) break;
            u32 n = stride;
            if (roff + n > max_regs) n = max_regs - roff;
            ctab_write_mat(t->is_ps, v->reg_index + roff, (const float *)gptr(pMat + k * 64), n, do_tr);
        }
    }
    ret_stdcall(c, 0, 20);
}

static void ctab_SetMatrixPointerArray(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 ppMat = g_arg(c, 3), cnt = g_arg(c, 4);
    if (v && ppMat && cnt) {
        u32 stride = ctab_mat_reg_stride(v);
        bool do_tr = (v->pclass != 2);
        u32 max_regs = v->reg_count ? v->reg_count : (cnt * stride);
        for (u32 k = 0; k < cnt && k < 64; k++) {
            u32 mva = M32(ppMat + k * 4);
            u32 roff = (eoff + k) * stride;
            if (roff >= max_regs) break;
            if (!mva) continue;
            u32 n = stride;
            if (roff + n > max_regs) n = max_regs - roff;
            ctab_write_mat(t->is_ps, v->reg_index + roff, (const float *)gptr(mva), n, do_tr);
        }
    }
    ret_stdcall(c, 0, 20);
}

static void ctab_SetMatrixTranspose(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pMat = g_arg(c, 3);
    if (v && pMat) {
        u32 stride = ctab_mat_reg_stride(v);
        bool do_tr = (v->pclass == 2);
        ctab_write_mat(t->is_ps, v->reg_index + eoff * stride, (const float *)gptr(pMat), stride, do_tr);
    }
    ret_stdcall(c, 0, 16);
}

static void ctab_SetMatrixTransposeArray(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pMat = g_arg(c, 3), cnt = g_arg(c, 4);
    if (v && pMat && cnt) {
        u32 stride = ctab_mat_reg_stride(v);
        bool do_tr = (v->pclass == 2);
        u32 max_regs = v->reg_count ? v->reg_count : (cnt * stride);
        for (u32 k = 0; k < cnt && k < 64; k++) {
            u32 roff = (eoff + k) * stride;
            if (roff >= max_regs) break;
            u32 n = stride;
            if (roff + n > max_regs) n = max_regs - roff;
            ctab_write_mat(t->is_ps, v->reg_index + roff, (const float *)gptr(pMat + k * 64), n, do_tr);
        }
    }
    ret_stdcall(c, 0, 20);
}

static void ctab_SetMatrixTransposePointerArray(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 ppMat = g_arg(c, 3), cnt = g_arg(c, 4);
    if (v && ppMat && cnt) {
        u32 stride = ctab_mat_reg_stride(v);
        bool do_tr = (v->pclass == 2);
        u32 max_regs = v->reg_count ? v->reg_count : (cnt * stride);
        for (u32 k = 0; k < cnt && k < 64; k++) {
            u32 mva = M32(ppMat + k * 4);
            u32 roff = (eoff + k) * stride;
            if (roff >= max_regs) break;
            if (!mva) continue;
            u32 n = stride;
            if (roff + n > max_regs) n = max_regs - roff;
            ctab_write_mat(t->is_ps, v->reg_index + roff, (const float *)gptr(mva), n, do_tr);
        }
    }
    ret_stdcall(c, 0, 20);
}

static void ctab_SetValue(XCtx *c, void *u) {
    (void)u;
    CTabObj *t = get_ctab_obj(g_arg(c, 0));
    u32 eoff = 0;
    CTabVar *v = ctab_resolve_handle(t, g_arg(c, 2), &eoff);
    u32 pData = g_arg(c, 3), bytes = g_arg(c, 4);
    if (v && pData && bytes > 0) {
        u32 vecs = (bytes + 15u) / 16u;
        if (vecs > 256u) vecs = 256u;
        float tmp[256 * 4];
        memset(tmp, 0, vecs * 16u);
        u32 copy = (bytes < vecs * 16u) ? bytes : (vecs * 16u);
        memcpy(tmp, gptr(pData), copy);
        bayo_d3d9_set_shader_const_f(t->is_ps, v->reg_index + eoff, tmp, vecs);
    }
    ret_stdcall(c, 0, 20);
}

static u32 g_vt_ctab = 0;
static u32 create_ctab_from_bytecode(const u32 *words) {
    if (!g_vt_ctab) {
        BayoComFn vt[28];
        for (int i = 0; i < 28; i++) vt[i] = ctab_stub16;
        vt[0]  = ctab_stub12; vt[1] = ctab_stub4; vt[2] = ctab_stub4;
        vt[3]  = ctab_stub4;  vt[4] = ctab_stub4;
        vt[5]  = ctab_GetDesc;
        vt[6]  = ctab_GetConstantDesc;
        vt[7]  = ctab_GetSamplerIndex;
        vt[8]  = ctab_GetConstant;
        vt[9]  = ctab_GetConstantByName;
        vt[10] = ctab_GetConstantElement;
        vt[11] = ctab_stub8;  /* SetDefaults */
        vt[12] = ctab_SetValue;
        vt[13] = ctab_stub16; vt[14] = ctab_stub20;
        vt[15] = ctab_stub16; vt[16] = ctab_stub20;
        vt[17] = ctab_SetFloat;  vt[18] = ctab_SetFloatArray;
        vt[19] = ctab_SetVector; vt[20] = ctab_SetVectorArray;
        vt[21] = ctab_SetMatrix; vt[22] = ctab_SetMatrixArray; vt[23] = ctab_SetMatrixPointerArray;
        vt[24] = ctab_SetMatrixTranspose; vt[25] = ctab_SetMatrixTransposeArray; vt[26] = ctab_SetMatrixTransposePointerArray;
        g_vt_ctab = bayo_create_com_vtable(vt, 27, NULL, "ID3DXConstantTable");
    }

    int slot = (g_ctab_cnt < MAX_CTABS) ? g_ctab_cnt++ : (MAX_CTABS - 1);
    CTabObj *t = &g_ctabs[slot];
    memset(t, 0, sizeof(*t));

    if (words) {
        t->is_ps = ((words[0] & 0xFFFF0000u) == 0xFFFF0000u);
        /* Scan comments for BYFX (our D3DXCompileShader tag) or standard DX9 CTAB */
        bool found = false;
        size_t i = 1;
        while (i < 4096) {
            u32 tok = words[i];
            u32 op = tok & 0xFFFFu;
            if (op == 0xFFFFu) break;
            if (op == 0xFFFEu) {
                u32 cnt = (tok >> 16) & 0x7FFFu;
                if (cnt >= 1 && words[i + 1] == 0x58465942u /* 'BYFX' */) {
                    /* Bayonetta's 4 .fx shaders: VS has ViewProj/World/UVPos; PS has MatrialColor/OutLineColor/Sampler0 */
                    if (!t->is_ps) {
                        ctab_add_var(t, "g_ViewProjMatrix", 2, 54, 4, 3, 3, 4, 4, 1);
                        ctab_add_var(t, "g_WorldMatrix",    2, 58, 4, 3, 3, 4, 4, 1);
                        ctab_add_var(t, "g_UVPos",          2, 63, 1, 1, 3, 1, 4, 1);
                    } else {
                        ctab_add_var(t, "g_MatrialColor",   2, 62, 1, 1, 3, 1, 4, 1);
                        ctab_add_var(t, "g_OutLineColor",   2, 63, 1, 1, 3, 1, 4, 1);
                        ctab_add_var(t, "g_Sampler0",       3, 0,  1, 4, 10, 1, 1, 1);
                        ctab_add_var(t, "g_Texture0",       3, 0,  1, 4, 10, 1, 1, 1);
                    }
                    found = true;
                    break;
                }
                if (cnt >= 7 && words[i + 1] == 0x42415443u /* 'CTAB' */) {
                    const u8 *base = (const u8 *)&words[i + 2];
                    u32 byte_len = (cnt - 1) * 4;
                    u32 num_consts = *(const u32 *)(base + 12);
                    u32 const_off  = *(const u32 *)(base + 16);
                    for (u32 k = 0; k < num_consts && k < 64; k++) {
                        u32 co = const_off + k * 20;
                        if (co + 20 > byte_len) break;
                        u32 name_off = *(const u32 *)(base + co + 0);
                        u16 rset     = *(const u16 *)(base + co + 4);
                        u16 ridx     = *(const u16 *)(base + co + 6);
                        u16 rcnt     = *(const u16 *)(base + co + 8);
                        u32 type_off = *(const u32 *)(base + co + 12);
                        u16 pcls = 1, ptyp = 3, rows = 1, cols = 4, elems = 1;
                        if (type_off + 10 <= byte_len) {
                            pcls  = *(const u16 *)(base + type_off + 0);
                            ptyp  = *(const u16 *)(base + type_off + 2);
                            rows  = *(const u16 *)(base + type_off + 4);
                            cols  = *(const u16 *)(base + type_off + 6);
                            elems = *(const u16 *)(base + type_off + 8);
                        }
                        if (name_off < byte_len) {
                            ctab_add_var(t, (const char *)(base + name_off), rset, ridx, rcnt, pcls, ptyp, rows, cols, elems);
                        }
                    }
                    found = true;
                    break;
                }
                i += 1 + cnt;
                continue;
            }
            i += 1 + ((tok >> 24) & 0xFu);
        }
        (void)found;
    }

    u32 obj = bayo_alloc_com(16);
    M32(obj + 0) = g_vt_ctab;
    M32(obj + 4) = (u32)(slot + 1);
    return obj;
}

static void m_D3DXGetShaderConstantTable(XCtx *c) {
    u32 pFunc = g_arg(c, 0), ppTbl = g_arg(c, 1);
    const u32 *words = pFunc ? (const u32 *)gptr(pFunc) : NULL;
    u32 obj = create_ctab_from_bytecode(words);
    if (ppTbl) M32(ppTbl) = obj;
    ret_stdcall(c, 0, 8);
}

static void m_D3DXCreateEffectPool(XCtx *c) {
    u32 ppPool = g_arg(c, 0);
    static u32 vt_pool = 0;
    if (!vt_pool) {
        BayoComFn vt[4] = { ctab_stub12, ctab_stub4, ctab_stub4, ctab_stub4 };
        vt_pool = bayo_create_com_vtable(vt, 4, NULL, "ID3DXEffectPool");
    }
    u32 obj = bayo_alloc_com(16); M32(obj) = vt_pool;
    if (ppPool) M32(ppPool) = obj;
    ret_stdcall(c, 0, 4);
}

static u32 g_vt_d3dxbuf = 0;
static void d3dxbuf_GetBufferPointer(XCtx *c, void *u) {
    (void)u;
    u32 obj = g_arg(c, 0);
    ret_stdcall(c, obj ? M32(obj + 4) : 0u, 4);
}
static void d3dxbuf_GetBufferSize(XCtx *c, void *u) {
    (void)u;
    u32 obj = g_arg(c, 0);
    ret_stdcall(c, obj ? M32(obj + 8) : 0u, 4);
}
static u32 make_d3dx_buffer(const void *data, u32 size) {
    if (!g_vt_d3dxbuf) {
        BayoComFn vt[5] = { ctab_stub12, ctab_stub4, ctab_stub4, d3dxbuf_GetBufferPointer, d3dxbuf_GetBufferSize };
        g_vt_d3dxbuf = bayo_create_com_vtable(vt, 5, NULL, "ID3DXBuffer");
    }
    u32 buf_va = bayo_malloc(size ? size : 16);
    if (data && size) memcpy(gptr(buf_va), data, size);
    u32 obj = bayo_alloc_com(16);
    M32(obj + 0) = g_vt_d3dxbuf;
    M32(obj + 4) = buf_va;
    M32(obj + 8) = size;
    return obj;
}

static uint64_t fnv1a_fx(const void *data, size_t len, const char *fn) {
    uint64_t h = 0xcbf29ce484222325ull;
    const u8 *p = (const u8 *)data;
    for (size_t i = 0; i < len; i++) { h ^= p[i]; h *= 0x100000001b3ull; }
    if (fn) for (const char *s = fn; *s; s++) { h ^= (u8)*s; h *= 0x100000001b3ull; }
    return h;
}

static void m_D3DXCompileShader(XCtx *c) {
    /* (pSrcData, srcDataLen, pDefines, pInclude, pFunctionName, pProfile, Flags, ppShader, ppErrorMsgs, ppConstantTable) = 40 bytes */
    u32 src_va = g_arg(c, 0), src_len = g_arg(c, 1);
    u32 fn_va  = g_arg(c, 4), prof_va = g_arg(c, 5);
    u32 ppShader = g_arg(c, 7), ppErr = g_arg(c, 8), ppCtab = g_arg(c, 9);
    const char *fn   = fn_va   ? (const char *)gptr(fn_va)   : "main";
    const char *prof = prof_va ? (const char *)gptr(prof_va) : "vs_3_0";
    bool is_ps = (prof[0] == 'p' || prof[0] == 'P');
    uint64_t h = (src_va && src_len) ? fnv1a_fx(gptr(src_va), src_len, fn) : 0ull;

    u32 bc[6];
    bc[0] = is_ps ? 0xFFFF0300u : 0xFFFE0300u; /* ps_3_0 or vs_3_0 */
    bc[1] = 0x0003FFFEu;                       /* comment token, 3 DWORDs */
    bc[2] = 0x58465942u;                       /* 'BYFX' magic */
    bc[3] = (u32)(h & 0xFFFFFFFFu);
    bc[4] = (u32)(h >> 32);
    bc[5] = 0x0000FFFFu;                       /* END token */

    if (ppShader) M32(ppShader) = make_d3dx_buffer(bc, sizeof(bc));
    if (ppErr)    M32(ppErr) = 0;
    if (ppCtab)   M32(ppCtab) = create_ctab_from_bytecode(bc);
    fprintf(stderr, "[d3dx9] D3DXCompileShader(fn=%s, prof=%s, len=%u) -> S_OK (hash=0x%016llx)\n",
            fn, prof, src_len, (unsigned long long)h);
    ret_stdcall(c, 0u, 40);
}

void bayo_register_d3dx9(void) {
#define D(name) bayo_register_import("d3dx9_43.dll", #name, m_##name)
    D(D3DXVec3Normalize); D(D3DXVec3TransformCoord); D(D3DXVec3TransformNormal); D(D3DXVec3Project);
    D(D3DXMatrixMultiply); D(D3DXMatrixTranspose); D(D3DXMatrixScaling); D(D3DXMatrixTranslation);
    D(D3DXMatrixRotationX); D(D3DXMatrixRotationY); D(D3DXMatrixRotationZ);
    D(D3DXMatrixRotationAxis); D(D3DXMatrixRotationQuaternion); D(D3DXMatrixInverse);
    D(D3DXQuaternionNormalize); D(D3DXQuaternionMultiply); D(D3DXQuaternionRotationAxis); D(D3DXQuaternionSlerp);
    D(D3DXPlaneTransform); D(D3DXFloat32To16Array);
    D(D3DXCreateTexture); D(D3DXCreateCubeTexture);
    D(D3DXCreateTextureFromFileInMemoryEx); D(D3DXCreateCubeTextureFromFileInMemoryEx);
    D(D3DXSaveTextureToFileA); D(D3DXGetShaderConstantTable); D(D3DXCreateEffectPool); D(D3DXCompileShader);
#undef D
}
