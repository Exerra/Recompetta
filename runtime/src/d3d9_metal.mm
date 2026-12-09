/* d3d9_metal.mm - Lean, Bayonetta-focused Direct3D 9Ex -> Native Apple Silicon Metal Renderer!
 *
 * Architecture:
 *   - Direct Metal backend (MTLDevice, CAMetalLayer, MTLCommandQueue, cached MTLRenderPipelineState
 *     & MTLDepthStencilState, native BC1/BC2/BC3/RGBA/FP16 textures & render targets).
 *   - All 362 Bayonetta SM3.0 shaders loaded directly from build/bayonetta_shaders.metal into a
 *     native Apple Silicon MTLLibrary on startup, resolved in O(1) via 64-bit FNV-1a bytecode hash!
 *   - Non-destructive dynamic texture-override hook for live Xbox / PS5 DualSense controller icons!
 */
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <ImageIO/ImageIO.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <mutex>
#include <vector>
#include <unordered_map>
#include "bayo_rt.h"
#include "bayonetta_shaders_index.h"

extern SDL_Window    *g_sdl_window;
extern SDL_MetalView  g_metal_view;
extern int            g_win_width;
extern int            g_win_height;
extern void           bayo_pump_sdl_events(void);

/* Optional hook from icons_override.mm for dynamic Xbox/PS5 controller prompt texture swapping */
extern id<MTLTexture> bayo_icons_maybe_override(id<MTLDevice> dev, uint64_t tex_hash, uint32_t w, uint32_t h, id<MTLTexture> orig_tex);

static uint64_t fnv1a_64(const u8 *data, size_t len) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < len; i++) {
        h ^= data[i];
        h *= 0x100000001b3ull;
    }
    return h;
}

static uint64_t bayo_hash_tex_mip0(const u8 *data, size_t mip0_bytes, u32 w, u32 h) {
    uint64_t hash = 0xcbf29ce484222325ull;
    auto mix = [&](u64 v) {
        for (int i = 0; i < 8; i++) { hash ^= ((v >> (i * 8)) & 0xFFu); hash *= 0x100000001b3ull; }
    };
    mix(w); mix(h); mix(mip0_bytes);
    if (!data || mip0_bytes == 0) return hash;
    /* Stride-sample up to 1024 chunks of 64 bytes across the entire mip0 (0.02 ms, zero collisions!) */
    size_t step = mip0_bytes / 1024;
    if (step < 64) step = 64;
    for (size_t off = 0; off < mip0_bytes; off += step) {
        size_t chunk = (mip0_bytes - off < 64) ? (mip0_bytes - off) : 64;
        for (size_t i = 0; i < chunk; i++) {
            hash ^= data[off + i];
            hash *= 0x100000001b3ull;
        }
    }
    return hash;
}

static size_t dx9_shader_bytecode_len(const u32 *words) {
    if (!words) return 0;
    size_t i = 1;
    while (i < 65536) {
        u32 tok = words[i];
        u32 op = tok & 0xFFFFu;
        if (op == 0xFFFFu) return (i + 1) * 4;
        if (op == 0xFFFEu) { i += 1 + ((tok >> 16) & 0x7FFFu); continue; }
        i += 1 + ((tok >> 24) & 0xFu);
    }
    return i * 4;
}

/* ============================================================================
 * D3D9 Format -> Metal PixelFormat Mapping
 * ============================================================================ */
enum {
    D3DFMT_R8G8B8      = 20,
    D3DFMT_A8R8G8B8    = 21,
    D3DFMT_X8R8G8B8    = 22,
    D3DFMT_R5G6B5      = 23,
    D3DFMT_A1R5G5B5    = 25,
    D3DFMT_A4R4G4B4    = 26,
    D3DFMT_A8          = 28,
    D3DFMT_A2B10G10R10 = 31,
    D3DFMT_A8B8G8R8    = 32,
    D3DFMT_X8B8G8R8    = 33,
    D3DFMT_G16R16      = 34,
    D3DFMT_A2R10G10B10 = 35,
    D3DFMT_A16B16G16R16= 36,
    D3DFMT_L8          = 50,
    D3DFMT_A8L8        = 51,
    D3DFMT_D16         = 80,
    D3DFMT_D24S8       = 75,
    D3DFMT_D24X8       = 77,
    D3DFMT_R16F        = 111,
    D3DFMT_G16R16F     = 112,
    D3DFMT_A16B16G16R16F = 113,
    D3DFMT_R32F        = 114,
    D3DFMT_G32R32F     = 115,
    D3DFMT_A32B32G32R32F = 116,
    D3DFMT_DXT1        = 0x31545844,
    D3DFMT_DXT3        = 0x33545844,
    D3DFMT_DXT5        = 0x35545844,
    D3DFMT_NULL        = 0x4C4C554E,
};

static MTLPixelFormat d3d9_fmt_to_mtl(u32 fmt) {
    switch (fmt) {
        case D3DFMT_A8R8G8B8:
        case D3DFMT_X8R8G8B8:      return MTLPixelFormatBGRA8Unorm;
        case D3DFMT_A8B8G8R8:
        case D3DFMT_X8B8G8R8:      return MTLPixelFormatRGBA8Unorm;
        case D3DFMT_A8:            return MTLPixelFormatA8Unorm;
        case D3DFMT_L8:            return MTLPixelFormatR8Unorm;
        case D3DFMT_A8L8:          return MTLPixelFormatRG8Unorm;
        case D3DFMT_G16R16:        return MTLPixelFormatRG16Unorm;
        case D3DFMT_A16B16G16R16:  return MTLPixelFormatRGBA16Unorm;
        case D3DFMT_A2B10G10R10:   return MTLPixelFormatRGB10A2Unorm;
        case D3DFMT_A2R10G10B10:   return MTLPixelFormatBGR10A2Unorm;
        case D3DFMT_R16F:          return MTLPixelFormatR16Float;
        case D3DFMT_G16R16F:       return MTLPixelFormatRG16Float;
        case D3DFMT_A16B16G16R16F: return MTLPixelFormatRGBA16Float;
        case D3DFMT_R32F:          return MTLPixelFormatR32Float;
        case D3DFMT_G32R32F:       return MTLPixelFormatRG32Float;
        case D3DFMT_A32B32G32R32F: return MTLPixelFormatRGBA32Float;
        case D3DFMT_DXT1:          return MTLPixelFormatBC1_RGBA;
        case D3DFMT_DXT3:          return MTLPixelFormatBC2_RGBA;
        case D3DFMT_DXT5:          return MTLPixelFormatBC3_RGBA;
        case D3DFMT_D24S8:
        case D3DFMT_D24X8:         return MTLPixelFormatDepth32Float_Stencil8;
        case D3DFMT_D16:           return MTLPixelFormatDepth16Unorm;
        default:                   return MTLPixelFormatBGRA8Unorm;
    }
}

static bool d3d9_fmt_is_bc(u32 fmt) {
    return fmt == D3DFMT_DXT1 || fmt == D3DFMT_DXT3 || fmt == D3DFMT_DXT5;
}

static u32 d3d9_fmt_pitch(u32 fmt, u32 w) {
    if (fmt == D3DFMT_DXT1) return ((w + 3) / 4) * 8;
    if (fmt == D3DFMT_DXT3 || fmt == D3DFMT_DXT5) return ((w + 3) / 4) * 16;
    switch (fmt) {
        case D3DFMT_A8: case D3DFMT_L8: return w;
        case D3DFMT_A8L8: case D3DFMT_R16F: case D3DFMT_R5G6B5: case D3DFMT_A1R5G5B5: case D3DFMT_A4R4G4B4: return w * 2;
        case D3DFMT_A16B16G16R16: case D3DFMT_A16B16G16R16F: case D3DFMT_G32R32F: return w * 8;
        case D3DFMT_A32B32G32R32F: return w * 16;
        default: return w * 4;
    }
}

static u32 d3d9_fmt_surface_bytes(u32 fmt, u32 w, u32 h) {
    if (d3d9_fmt_is_bc(fmt)) return d3d9_fmt_pitch(fmt, w) * ((h + 3) / 4);
    return d3d9_fmt_pitch(fmt, w) * h;
}

/* ============================================================================
 * D3D9 Resource Objects (backed by native Metal objects)
 * ============================================================================ */
struct D3D9Buf {
    u32 guest_va;
    u32 size;
    u32 fmt;
    u32 usage;
    u32 staging_va;
    id<MTLBuffer> mtl;
    bool dirty;
    bool is_dynamic;
    u64 last_lock_frame;
    u32 locks_this_frame;
};

struct D3D9VertElem {
    u16 stream, offset;
    u8  type, method, usage, usage_idx;
};

struct D3D9VertDecl {
    u32 guest_va;
    D3D9VertElem elems[24];
    int count;
    uint64_t hash;
};

struct D3D9Shader {
    u32 guest_va;
    bool is_ps;
    uint64_t hash;
    id<MTLFunction> fn;
    const char *debug_name;
    std::vector<u32> bytecode;
};

struct D3D9Texture;
struct D3D9Surface {
    u32 guest_va;
    u32 w, h, fmt;
    u32 level, slice;
    D3D9Texture *parent;
    id<MTLTexture> mtl;
    u32 staging_va;
    u32 pitch;
    bool is_backbuffer;
    bool is_depth;
};

struct D3D9Texture {
    u32 guest_va;
    u32 w, h, levels, fmt, usage;
    bool is_cube;
    uint64_t content_hash;
    id<MTLTexture> mtl;
    D3D9Surface *surfaces[16][6]; /* [level][face] */
};

struct BayoVSConsts {
    float c[256][4];
    int   ci[16][4];
    int   cb[16];
};

struct BayoPSConsts {
    float c[224][4];
    int   ci[16][4];
    int   cb[16];
};

struct D3D9Device {
    u32 guest_va;
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    CAMetalLayer *layer;
    id<MTLLibrary> shader_lib;
    id<MTLFunction> ff_vs, ff_ps;

    /* Current frame Metal state */
    id<CAMetalDrawable> cur_drawable;
    id<MTLCommandBuffer> cur_cmd;
    id<MTLRenderCommandEncoder> cur_enc;
    bool in_scene;
    bool pass_dirty;
    bool clear_color_pending, clear_depth_pending, clear_stencil_pending;
    MTLClearColor clear_color;
    double clear_depth;
    u32 clear_stencil;

    /* Default backbuffer & depth-stencil */
    D3D9Surface *backbuffer;
    D3D9Surface *default_depth;
    D3D9Surface *cur_rt[4];
    D3D9Surface *cur_ds;

    /* Bound pipeline state */
    D3D9Shader   *cur_vs;
    D3D9Shader   *cur_ps;
    D3D9VertDecl *cur_vdecl;
    D3D9VertDecl  fvf_vdecl;
    u32           cur_fvf;
    D3D9Buf      *cur_vb[8];
    u32           cur_vb_off[8];
    u32           cur_vb_stride[8];
    D3D9Buf      *cur_ib;
    D3D9Texture  *cur_tex[20]; /* 0..15 PS, 16..19 VS (257..260 mapped) */
    id<MTLTexture> dummy_white_tex;
    id<MTLBuffer>  dummy_attr_buf; /* {0,0,0,1} for missing D3D9 vertex attributes */
    id<MTLSamplerState> default_sampler;
    std::unordered_map<uint64_t, id<MTLSamplerState>> sampler_cache;

    /* Per-frame transient upload buffer ring (prevents CPU/GPU overwrite on dynamic VBs) */
    id<MTLBuffer> ring_buf[3];
    u32           ring_off;
    u32           ring_idx;
    u32           bb_req_w, bb_req_h;

    u32 rs[256];       /* D3DRENDERSTATE values */
    u32 samp[20][16];  /* D3DSAMPLERSTATE values */
    u32 vp_x, vp_y, vp_w, vp_h;
    float vp_minz, vp_maxz;
    u32 sc_l, sc_t, sc_r, sc_b;

    BayoVSConsts vs_consts;
    BayoPSConsts ps_consts;

    std::mutex res_mtx;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> pso_cache;
    std::unordered_map<uint64_t, id<MTLDepthStencilState>>   dss_cache;
    std::unordered_map<u32, D3D9Buf*>      bufs;
    std::unordered_map<u32, D3D9VertDecl*> decls;
    std::unordered_map<u32, D3D9Shader*>   shaders;
    std::unordered_map<u32, D3D9Texture*>  textures;
    std::unordered_map<u32, D3D9Surface*>  surfaces;

    u64 frame_count;
    u64 draw_calls_frame;
};

static D3D9Device *g_dev = NULL;
volatile uint64_t g_bayo_frame_count = 0;

/* ============================================================================
 * Metal Helper: Vertex Descriptor, PSO Cache, DSS Cache, Pass Management
 * ============================================================================ */
static int d3d9_usage_to_attr_slot(u8 usage, u8 uidx) {
    if (usage == 0 || usage == 9) return 0 + (uidx < 2 ? uidx : 1); /* POSITION / POSITIONT */
    if (usage == 1)  return 2;
    if (usage == 2)  return 3;
    if (usage == 3)  return 4;
    if (usage == 6)  return 5;
    if (usage == 7)  return 6;
    if (usage == 10) return 7 + (uidx < 2 ? uidx : 1);
    if (usage == 5)  return 9 + (uidx < 10 ? uidx : 9);
    return 19;
}

static MTLVertexFormat d3d9_decltype_to_mtl(u8 dt) {
    switch (dt) {
        case 0:  return MTLVertexFormatFloat;
        case 1:  return MTLVertexFormatFloat2;
        case 2:  return MTLVertexFormatFloat3;
        case 3:  return MTLVertexFormatFloat4;
        case 4:  return MTLVertexFormatUChar4Normalized_BGRA; /* D3DCOLOR */
        case 5:  return MTLVertexFormatUChar4;               /* UBYTE4 */
        case 6:  return MTLVertexFormatShort2;
        case 7:  return MTLVertexFormatShort4;
        case 8:  return MTLVertexFormatUChar4Normalized;     /* UBYTE4N */
        case 9:  return MTLVertexFormatShort2Normalized;
        case 10: return MTLVertexFormatShort4Normalized;
        case 11: return MTLVertexFormatUShort2Normalized;
        case 12: return MTLVertexFormatUShort4Normalized;
        case 15: return MTLVertexFormatHalf2;
        case 16: return MTLVertexFormatHalf4;
        default: return MTLVertexFormatFloat4;
    }
}

static MTLBlendFactor d3d9_blend_to_mtl(u32 b) {
    switch (b) {
        case 1:  return MTLBlendFactorZero;
        case 2:  return MTLBlendFactorOne;
        case 3:  return MTLBlendFactorSourceColor;
        case 4:  return MTLBlendFactorOneMinusSourceColor;
        case 5:  return MTLBlendFactorSourceAlpha;
        case 6:  return MTLBlendFactorOneMinusSourceAlpha;
        case 7:  return MTLBlendFactorDestinationAlpha;
        case 8:  return MTLBlendFactorOneMinusDestinationAlpha;
        case 9:  return MTLBlendFactorDestinationColor;
        case 10: return MTLBlendFactorOneMinusDestinationColor;
        case 11: return MTLBlendFactorSourceAlphaSaturated;
        case 14: return MTLBlendFactorBlendColor;
        case 15: return MTLBlendFactorOneMinusBlendColor;
        default: return MTLBlendFactorOne;
    }
}

static MTLBlendOperation d3d9_blendop_to_mtl(u32 op) {
    switch (op) {
        case 2: return MTLBlendOperationSubtract;
        case 3: return MTLBlendOperationReverseSubtract;
        case 4: return MTLBlendOperationMin;
        case 5: return MTLBlendOperationMax;
        default: return MTLBlendOperationAdd;
    }
}

static MTLCompareFunction d3d9_cmp_to_mtl(u32 f) {
    switch (f) {
        case 1: return MTLCompareFunctionNever;
        case 2: return MTLCompareFunctionLess;
        case 3: return MTLCompareFunctionEqual;
        case 4: return MTLCompareFunctionLessEqual;
        case 5: return MTLCompareFunctionGreater;
        case 6: return MTLCompareFunctionNotEqual;
        case 7: return MTLCompareFunctionGreaterEqual;
        default: return MTLCompareFunctionAlways;
    }
}

static void dev_end_encoder(D3D9Device *d) {
    if (d->cur_enc) {
        [d->cur_enc endEncoding];
        d->cur_enc = nil;
    }
}

static void dev_ensure_cmd(D3D9Device *d) {
    if (!d->cur_cmd) {
        d->cur_cmd = [d->queue commandBuffer];
    }
    if (!d->cur_drawable && d->layer) {
        d->cur_drawable = [d->layer nextDrawable];
        if (d->cur_drawable) {
            d->backbuffer->mtl = d->cur_drawable.texture;
            d->backbuffer->w = (u32)d->cur_drawable.texture.width;
            d->backbuffer->h = (u32)d->cur_drawable.texture.height;
        }
    }
}

static void dev_ensure_encoder(D3D9Device *d) {
    dev_ensure_cmd(d);
    if (d->cur_enc && !d->pass_dirty) return;
    dev_end_encoder(d);

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 4; i++) {
        D3D9Surface *rt = d->cur_rt[i];
        if (!rt || !rt->mtl) continue;
        rpd.colorAttachments[i].texture = rt->mtl;
        rpd.colorAttachments[i].level   = rt->level;
        rpd.colorAttachments[i].slice   = rt->slice;
        rpd.colorAttachments[i].loadAction = (i == 0 && d->clear_color_pending) ? MTLLoadActionClear : MTLLoadActionLoad;
        rpd.colorAttachments[i].clearColor = d->clear_color;
        rpd.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    if (d->cur_ds && d->cur_ds->mtl) {
        rpd.depthAttachment.texture = d->cur_ds->mtl;
        rpd.depthAttachment.loadAction = d->clear_depth_pending ? MTLLoadActionClear : MTLLoadActionLoad;
        rpd.depthAttachment.clearDepth = d->clear_depth;
        rpd.depthAttachment.storeAction = MTLStoreActionStore;
        if (d->cur_ds->mtl.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            rpd.stencilAttachment.texture = d->cur_ds->mtl;
            rpd.stencilAttachment.loadAction = d->clear_stencil_pending ? MTLLoadActionClear : MTLLoadActionLoad;
            rpd.stencilAttachment.clearStencil = d->clear_stencil;
            rpd.stencilAttachment.storeAction = MTLStoreActionStore;
        }
    }
    d->clear_color_pending = d->clear_depth_pending = d->clear_stencil_pending = false;
    d->pass_dirty = false;

    if (!rpd.colorAttachments[0].texture && !rpd.depthAttachment.texture) return;
    d->cur_enc = [d->cur_cmd renderCommandEncoderWithDescriptor:rpd];
}

static id<MTLRenderPipelineState> dev_get_pso(D3D9Device *d) {
    id<MTLFunction> vs_fn = (d->cur_vs && d->cur_vs->fn) ? d->cur_vs->fn : d->ff_vs;
    id<MTLFunction> ps_fn = (d->cur_ps && d->cur_ps->fn) ? d->cur_ps->fn : d->ff_ps;
    if (!vs_fn || !ps_fn) return nil;

    D3D9VertDecl *active_vd = d->cur_vdecl ? d->cur_vdecl : (d->cur_fvf ? &d->fvf_vdecl : NULL);
    uint64_t key = (d->cur_vs ? d->cur_vs->hash : 1ull) ^ ((d->cur_ps ? d->cur_ps->hash : 2ull) * 0x9E3779B97F4A7C15ull);
    key ^= (active_vd ? active_vd->hash : 0ull) * 0x517CC1B727220A95ull;
    for (int i = 0; i < 4; i++) {
        MTLPixelFormat pf = (d->cur_rt[i] && d->cur_rt[i]->mtl) ? d->cur_rt[i]->mtl.pixelFormat : MTLPixelFormatInvalid;
        key = (key * 31ull) ^ (uint64_t)pf;
    }
    MTLPixelFormat dpf = (d->cur_ds && d->cur_ds->mtl) ? d->cur_ds->mtl.pixelFormat : MTLPixelFormatInvalid;
    key = (key * 31ull) ^ (uint64_t)dpf;
    u32 blend_bits = (d->rs[27] ? 1u : 0u) | (d->rs[19] << 1) | (d->rs[20] << 6) | (d->rs[171] << 11) | (d->rs[168] << 16);
    key ^= ((uint64_t)blend_bits << 32);
    if (d->rs[206]) key ^= ((uint64_t)(d->rs[207] | (d->rs[208] << 5) | (d->rs[209] << 10)) << 48);
    for (int s = 0; s < 4; s++) key ^= ((uint64_t)d->cur_vb_stride[s] << (s * 8));

    auto it = d->pso_cache.find(key);
    if (it != d->pso_cache.end()) return it->second;

    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vs_fn;
    pd.fragmentFunction = ps_fn;

    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    bool stream_used[8] = {false};
    bool attr_bound[32] = {false};
    if (active_vd) {
        for (int i = 0; i < active_vd->count; i++) {
            const D3D9VertElem &e = active_vd->elems[i];
            if (e.stream >= 8) continue;
            int slot = d3d9_usage_to_attr_slot(e.usage, e.usage_idx);
            if (slot < 0 || slot >= 31) continue;
            vd.attributes[slot].format = d3d9_decltype_to_mtl(e.type);
            vd.attributes[slot].offset = e.offset;
            vd.attributes[slot].bufferIndex = e.stream;
            stream_used[e.stream] = true;
            attr_bound[slot] = true;
        }
        for (int s = 0; s < 8; s++) {
            if (stream_used[s]) {
                vd.layouts[s].stride = d->cur_vb_stride[s] ? d->cur_vb_stride[s] : 32;
                vd.layouts[s].stepFunction = MTLVertexStepFunctionPerVertex;
            }
        }
    }
    /* Fill any active vertex shader stage_in attribute missing from the D3D9 vertex declaration
     * with D3D9 default {0,0,0,1} via constant bufferIndex 14! */
    bool need_dummy = false;
    for (MTLVertexAttribute *va in vs_fn.vertexAttributes) {
        if (!va.active) continue;
        NSUInteger idx = va.attributeIndex;
        if (idx < 31 && !attr_bound[idx]) {
            vd.attributes[idx].format = MTLVertexFormatFloat4;
            vd.attributes[idx].offset = 0;
            vd.attributes[idx].bufferIndex = 14;
            attr_bound[idx] = true;
            need_dummy = true;
        }
    }
    if (need_dummy) {
        vd.layouts[14].stride = 16;
        vd.layouts[14].stepFunction = MTLVertexStepFunctionConstant;
        vd.layouts[14].stepRate = 0;
    }
    pd.vertexDescriptor = vd;

    for (int i = 0; i < 4; i++) {
        if (!d->cur_rt[i] || !d->cur_rt[i]->mtl) continue;
        pd.colorAttachments[i].pixelFormat = d->cur_rt[i]->mtl.pixelFormat;
        if (i == 0 && d->rs[27]) { /* D3DRS_ALPHABLENDENABLE */
            pd.colorAttachments[i].blendingEnabled = YES;
            pd.colorAttachments[i].sourceRGBBlendFactor = d3d9_blend_to_mtl(d->rs[19]);
            pd.colorAttachments[i].destinationRGBBlendFactor = d3d9_blend_to_mtl(d->rs[20]);
            pd.colorAttachments[i].rgbBlendOperation = d3d9_blendop_to_mtl(d->rs[171]);
            pd.colorAttachments[i].sourceAlphaBlendFactor = d->rs[206] ? d3d9_blend_to_mtl(d->rs[207]) : pd.colorAttachments[i].sourceRGBBlendFactor;
            pd.colorAttachments[i].destinationAlphaBlendFactor = d->rs[206] ? d3d9_blend_to_mtl(d->rs[208]) : pd.colorAttachments[i].destinationRGBBlendFactor;
            pd.colorAttachments[i].alphaBlendOperation = d->rs[206] ? d3d9_blendop_to_mtl(d->rs[209]) : pd.colorAttachments[i].rgbBlendOperation;
        }
        u32 cw = (i == 0) ? d->rs[168] : 0xFu;
        MTLColorWriteMask m = MTLColorWriteMaskNone;
        if (cw & 1) m |= MTLColorWriteMaskRed;
        if (cw & 2) m |= MTLColorWriteMaskGreen;
        if (cw & 4) m |= MTLColorWriteMaskBlue;
        if (cw & 8) m |= MTLColorWriteMaskAlpha;
        pd.colorAttachments[i].writeMask = m;
    }
    if (d->cur_ds && d->cur_ds->mtl) {
        pd.depthAttachmentPixelFormat = d->cur_ds->mtl.pixelFormat;
        if (d->cur_ds->mtl.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        }
    }

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [d->dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        fprintf(stderr, "[d3d9] PSO creation failed: %s\n", err.localizedDescription.UTF8String);
    }
    d->pso_cache[key] = pso;
    return pso;
}

static MTLStencilOperation d3d9_st_op(u32 op) {
    switch (op) {
        case 2: return MTLStencilOperationZero;
        case 3: return MTLStencilOperationReplace;
        case 4: return MTLStencilOperationIncrementClamp;
        case 5: return MTLStencilOperationDecrementClamp;
        case 6: return MTLStencilOperationInvert;
        case 7: return MTLStencilOperationIncrementWrap;
        case 8: return MTLStencilOperationDecrementWrap;
        default: return MTLStencilOperationKeep;
    }
}

static id<MTLDepthStencilState> dev_get_dss(D3D9Device *d) {
    uint64_t key = (d->rs[7] ? 1ull : 0ull) | ((d->rs[14] ? 1ull : 0ull) << 1) | ((uint64_t)(d->rs[23] & 0xF) << 2);
    if (d->rs[52]) { /* D3DRS_STENCILENABLE */
        key |= (1ull << 8) | ((uint64_t)(d->rs[53] & 0xF) << 9) | ((uint64_t)(d->rs[54] & 0xF) << 13)
             | ((uint64_t)(d->rs[55] & 0xF) << 17) | ((uint64_t)(d->rs[56] & 0xF) << 21)
             | ((uint64_t)(d->rs[58] & 0xFF) << 25) | ((uint64_t)(d->rs[59] & 0xFF) << 33);
        if (d->rs[185]) { /* TWOSIDEDSTENCILMODE */
            key |= (1ull << 41) | ((uint64_t)(d->rs[186] & 0xF) << 42) | ((uint64_t)(d->rs[187] & 0xF) << 46)
                 | ((uint64_t)(d->rs[188] & 0xF) << 50) | ((uint64_t)(d->rs[189] & 0xF) << 54);
        }
    }
    auto it = d->dss_cache.find(key);
    if (it != d->dss_cache.end()) return it->second;
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = d->rs[7] ? d3d9_cmp_to_mtl(d->rs[23]) : MTLCompareFunctionAlways;
    dd.depthWriteEnabled = (d->rs[7] && d->rs[14]) ? YES : NO;
    if (d->rs[52]) {
        MTLStencilDescriptor *f = [MTLStencilDescriptor new];
        f.stencilFailureOperation = d3d9_st_op(d->rs[53]);
        f.depthFailureOperation   = d3d9_st_op(d->rs[54]);
        f.depthStencilPassOperation = d3d9_st_op(d->rs[55]);
        f.stencilCompareFunction  = d3d9_cmp_to_mtl(d->rs[56]);
        f.readMask  = d->rs[58] ? (d->rs[58] & 0xFFu) : 0xFFu;
        f.writeMask = d->rs[59] ? (d->rs[59] & 0xFFu) : 0xFFu;
        dd.frontFaceStencil = f;
        if (d->rs[185]) {
            MTLStencilDescriptor *b = [MTLStencilDescriptor new];
            b.stencilFailureOperation = d3d9_st_op(d->rs[186]);
            b.depthFailureOperation   = d3d9_st_op(d->rs[187]);
            b.depthStencilPassOperation = d3d9_st_op(d->rs[188]);
            b.stencilCompareFunction  = d3d9_cmp_to_mtl(d->rs[189]);
            b.readMask  = f.readMask;
            b.writeMask = f.writeMask;
            dd.backFaceStencil = b;
        } else {
            dd.backFaceStencil = f;
        }
    }
    id<MTLDepthStencilState> dss = [d->dev newDepthStencilStateWithDescriptor:dd];
    d->dss_cache[key] = dss;
    return dss;
}

static id<MTLBuffer> dev_ring_alloc(D3D9Device *d, const void *src, u32 bytes, u32 *out_off) {
    const u32 RING_SZ = 32u * 1024u * 1024u;
    u32 aligned = (bytes + 15u) & ~15u;
    if (!d->ring_buf[d->ring_idx]) {
        d->ring_buf[d->ring_idx] = [d->dev newBufferWithLength:RING_SZ options:MTLResourceStorageModeShared];
    }
    if (d->ring_off + aligned > RING_SZ) {
        /* Fallback standalone buffer if a frame ever exceeds 32 MB dynamic uploads */
        *out_off = 0;
        return [d->dev newBufferWithBytes:src length:bytes options:MTLResourceStorageModeShared];
    }
    u32 off = d->ring_off;
    d->ring_off += aligned;
    memcpy((u8 *)[d->ring_buf[d->ring_idx] contents] + off, src, bytes);
    *out_off = off;
    return d->ring_buf[d->ring_idx];
}

static MTLSamplerAddressMode d3d9_addr_to_mtl(u32 a) {
    switch (a) {
        case 2: return MTLSamplerAddressModeMirrorRepeat;
        case 3: return MTLSamplerAddressModeClampToEdge;
        case 4: return MTLSamplerAddressModeClampToZero;
        case 5: return MTLSamplerAddressModeMirrorClampToEdge;
        default: return MTLSamplerAddressModeRepeat;
    }
}

static id<MTLSamplerState> dev_get_sampler(D3D9Device *d, int stage) {
    u32 u = d->samp[stage][1]; /* D3DSAMP_ADDRESSU */
    u32 v = d->samp[stage][2]; /* D3DSAMP_ADDRESSV */
    u32 w = d->samp[stage][3]; /* D3DSAMP_ADDRESSW */
    u32 mag = d->samp[stage][5]; /* MAGFILTER */
    u32 min = d->samp[stage][6]; /* MINFILTER */
    u32 mip = d->samp[stage][7]; /* MIPFILTER */
    u32 aniso = d->samp[stage][10]; /* MAXANISOTROPY */
    uint64_t key = (u & 7) | ((v & 7) << 3) | ((w & 7) << 6) | ((mag & 7) << 9) | ((min & 7) << 12) | ((mip & 7) << 15) | ((uint64_t)(aniso & 31) << 18);
    auto it = d->sampler_cache.find(key);
    if (it != d->sampler_cache.end()) return it->second;
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = d3d9_addr_to_mtl(u);
    sd.tAddressMode = d3d9_addr_to_mtl(v);
    sd.rAddressMode = d3d9_addr_to_mtl(w);
    sd.magFilter = (mag == 1) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    sd.minFilter = (min == 1) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    sd.mipFilter = (mip == 0) ? MTLSamplerMipFilterNotMipmapped : (mip == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear);
    sd.maxAnisotropy = (aniso > 1 && aniso <= 16) ? aniso : 1;
    id<MTLSamplerState> ss = [d->dev newSamplerStateWithDescriptor:sd];
    d->sampler_cache[key] = ss;
    return ss;
}

static bool trace_this_frame(D3D9Device *d) {
    static int tf = -2;
    if (tf == -2) { const char *e = getenv("BAYO_TRACE_FRAME"); tf = e ? atoi(e) : -1; }
    return tf >= 0 && (int)d->frame_count == tf;
}

static void dev_bind_draw_state(D3D9Device *d, u32 num_streams_used) {
    if (trace_this_frame(d)) {
        fprintf(stderr, "  [draw] RT0=%p(%ux%u bb=%d) VS=%s(0x%016llx) PS=%s(0x%016llx) VD=%p(n=%d) VP=(%u,%u,%u,%u) T0=%p(%ux%u fmt=0x%x) T1=%p T2=%p\n",
                d->cur_rt[0], d->cur_rt[0] ? d->cur_rt[0]->w : 0, d->cur_rt[0] ? d->cur_rt[0]->h : 0,
                d->cur_rt[0] ? (int)d->cur_rt[0]->is_backbuffer : 0,
                d->cur_vs && d->cur_vs->debug_name ? d->cur_vs->debug_name : "FALLBACK",
                (unsigned long long)(d->cur_vs ? d->cur_vs->hash : 0),
                d->cur_ps && d->cur_ps->debug_name ? d->cur_ps->debug_name : "FALLBACK",
                (unsigned long long)(d->cur_ps ? d->cur_ps->hash : 0),
                d->cur_vdecl, d->cur_vdecl ? d->cur_vdecl->count : 0,
                d->vp_x, d->vp_y, d->vp_w, d->vp_h,
                d->cur_tex[0], d->cur_tex[0] ? d->cur_tex[0]->w : 0, d->cur_tex[0] ? d->cur_tex[0]->h : 0,
                d->cur_tex[0] ? d->cur_tex[0]->fmt : 0,
                d->cur_tex[1], d->cur_tex[2]);
    }
    dev_ensure_encoder(d);
    if (!d->cur_enc) return;

    id<MTLRenderPipelineState> pso = dev_get_pso(d);
    if (!pso) return;
    [d->cur_enc setRenderPipelineState:pso];
    [d->cur_enc setDepthStencilState:dev_get_dss(d)];
    if (d->rs[52]) [d->cur_enc setStencilReferenceValue:d->rs[57] & 0xFFu];

    /* Cull mode (D3DRS_CULLMODE = 22: 1=NONE, 2=CW, 3=CCW) */
    MTLCullMode cull = MTLCullModeNone;
    if (d->rs[22] == 2) cull = MTLCullModeFront;
    else if (d->rs[22] == 3) cull = MTLCullModeBack;
    [d->cur_enc setFrontFacingWinding:MTLWindingClockwise];
    [d->cur_enc setCullMode:cull];

    /* Viewport (auto-scale if rendering to Retina backbuffer at logical size) */
    double sx = 1.0, sy = 1.0;
    u32 rt_w = d->cur_rt[0] && d->cur_rt[0]->mtl ? (u32)d->cur_rt[0]->mtl.width : (u32)g_win_width;
    u32 rt_h = d->cur_rt[0] && d->cur_rt[0]->mtl ? (u32)d->cur_rt[0]->mtl.height : (u32)g_win_height;
    if (d->cur_rt[0] && d->cur_rt[0]->is_backbuffer && d->bb_req_w && d->bb_req_h) {
        sx = (double)rt_w / (double)d->bb_req_w;
        sy = (double)rt_h / (double)d->bb_req_h;
    }
    MTLViewport vp = {
        (double)d->vp_x * sx, (double)d->vp_y * sy,
        (double)(d->vp_w ? d->vp_w : (d->bb_req_w ? d->bb_req_w : rt_w)) * sx,
        (double)(d->vp_h ? d->vp_h : (d->bb_req_h ? d->bb_req_h : rt_h)) * sy,
        (double)d->vp_minz, (double)d->vp_maxz
    };
    if (vp.width <= 0) vp.width = rt_w;
    if (vp.height <= 0) vp.height = rt_h;
    [d->cur_enc setViewport:vp];

    /* Scissor rect (D3DRS_SCISSORTESTENABLE = 174) */
    if (d->rs[174] && d->sc_r > d->sc_l && d->sc_b > d->sc_t) {
        NSUInteger sl = (NSUInteger)((double)d->sc_l * sx);
        NSUInteger st = (NSUInteger)((double)d->sc_t * sy);
        NSUInteger sr = (NSUInteger)((double)d->sc_r * sx);
        NSUInteger sb = (NSUInteger)((double)d->sc_b * sy);
        if (sl >= rt_w) sl = rt_w - 1;
        if (st >= rt_h) st = rt_h - 1;
        if (sr > rt_w) sr = rt_w;
        if (sb > rt_h) sb = rt_h;
        MTLScissorRect sc = { sl, st, sr > sl ? (sr - sl) : 1, sb > st ? (sb - st) : 1 };
        [d->cur_enc setScissorRect:sc];
    } else {
        MTLScissorRect sc = { 0, 0, rt_w, rt_h };
        [d->cur_enc setScissorRect:sc];
    }

    /* Bind vertex buffers (snapshot dynamic/multi-locked buffers into triple-buffered ring!) */
    for (u32 s = 0; s < num_streams_used && s < 8; s++) {
        D3D9Buf *vb = d->cur_vb[s];
        if (vb && vb->mtl) {
            if ((vb->is_dynamic || vb->locks_this_frame > 1) && vb->staging_va && vb->size) {
                u32 roff = 0;
                u32 base_off = d->cur_vb_off[s];
                u32 copy_len = (base_off < vb->size) ? (vb->size - base_off) : vb->size;
                if (copy_len > 256u * 1024u) copy_len = vb->size;
                id<MTLBuffer> rb = dev_ring_alloc(d, gptr(vb->staging_va + (copy_len == vb->size ? 0 : base_off)), copy_len, &roff);
                [d->cur_enc setVertexBuffer:rb offset:roff + (copy_len == vb->size ? base_off : 0) atIndex:s];
            } else {
                if (vb->dirty && vb->staging_va) {
                    memcpy([vb->mtl contents], gptr(vb->staging_va), vb->size);
                    vb->dirty = false;
                }
                [d->cur_enc setVertexBuffer:vb->mtl offset:d->cur_vb_off[s] atIndex:s];
            }
        }
    }
    /* Dummy constant buffer at index 14 for any missing D3D9 vertex attributes */
    [d->cur_enc setVertexBuffer:d->dummy_attr_buf offset:0 atIndex:14];

    /* Bind constant buffers */
    [d->cur_enc setVertexBytes:&d->vs_consts length:sizeof(d->vs_consts) atIndex:15];
    [d->cur_enc setFragmentBytes:&d->ps_consts length:sizeof(d->ps_consts) atIndex:15];

    /* Bind fragment textures & samplers (0..15) */
    for (int i = 0; i < 16; i++) {
        id<MTLTexture> t = d->dummy_white_tex;
        if (d->cur_tex[i] && d->cur_tex[i]->mtl) {
            t = bayo_icons_maybe_override(d->dev, d->cur_tex[i]->content_hash, d->cur_tex[i]->w, d->cur_tex[i]->h, d->cur_tex[i]->mtl);
        }
        [d->cur_enc setFragmentTexture:t atIndex:i];
        [d->cur_enc setFragmentSamplerState:dev_get_sampler(d, i) atIndex:i];
    }
    /* Also bind vertex textures (0..3 -> slots 16..19) */
    for (int i = 0; i < 4; i++) {
        if (d->cur_tex[16 + i] && d->cur_tex[16 + i]->mtl) {
            [d->cur_enc setVertexTexture:d->cur_tex[16 + i]->mtl atIndex:i];
            [d->cur_enc setVertexSamplerState:dev_get_sampler(d, 16 + i) atIndex:i];
        }
    }
}

static MTLPrimitiveType d3d9_prim_to_mtl(u32 pt, u32 pcnt, u32 *out_vtx) {
    switch (pt) {
        case 1: *out_vtx = pcnt; return MTLPrimitiveTypePoint;
        case 2: *out_vtx = pcnt * 2; return MTLPrimitiveTypeLine;
        case 3: *out_vtx = pcnt + 1; return MTLPrimitiveTypeLineStrip;
        case 5: *out_vtx = pcnt + 2; return MTLPrimitiveTypeTriangleStrip;
        case 4:
        default: *out_vtx = pcnt * 3; return MTLPrimitiveTypeTriangle;
    }
}

/* ============================================================================
 * Generic COM Helpers & Shared Per-Class Sub-Object Vtables
 * ============================================================================ */
static void c_qi(XCtx *c, void *u)    { (void)u; u32 p = g_arg(c, 2); if (p) M32(p) = g_arg(c, 0); ret_stdcall(c, 0, 12); }
static void c_ref(XCtx *c, void *u)   { (void)u; ret_stdcall(c, 2, 4); }
static void c_rel(XCtx *c, void *u)   { (void)u; ret_stdcall(c, 1, 4); }
static void c_getdev(XCtx *c, void *u){ (void)u; u32 p = g_arg(c, 1); if (p && g_dev) M32(p) = g_dev->guest_va; ret_stdcall(c, 0, 8); }
static void c_ok4(XCtx *c, void *u)   { (void)u; ret_stdcall(c, 0, 4); }
static void c_ok8(XCtx *c, void *u)   { (void)u; ret_stdcall(c, 0, 8); }
static void c_ok12(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 12); }
static void c_ok16(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 16); }
static void c_ok20(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 20); }
static void c_ok24(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 24); }
static void c_ok28(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 28); }
static void c_ok32(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 32); }
static void c_ok36(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 36); }
static void c_ok40(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 40); }

static D3D9Buf *lookup_buf(u32 va) {
    if (!g_dev) return NULL;
    std::lock_guard<std::mutex> lk(g_dev->res_mtx);
    auto it = g_dev->bufs.find(va);
    return (it != g_dev->bufs.end()) ? it->second : NULL;
}
static D3D9Surface *lookup_surf(u32 va) {
    if (!g_dev) return NULL;
    std::lock_guard<std::mutex> lk(g_dev->res_mtx);
    auto it = g_dev->surfaces.find(va);
    return (it != g_dev->surfaces.end()) ? it->second : NULL;
}
static D3D9Texture *lookup_tex(u32 va) {
    if (!g_dev) return NULL;
    std::lock_guard<std::mutex> lk(g_dev->res_mtx);
    auto it = g_dev->textures.find(va);
    return (it != g_dev->textures.end()) ? it->second : NULL;
}

/* Vertex/Index Buffer methods (shared vtable) */
static void buf_Lock(XCtx *c, void *u) {
    (void)u;
    D3D9Buf *b = lookup_buf(g_arg(c, 0));
    u32 off = g_arg(c, 1), ppData = g_arg(c, 3), flags = g_arg(c, 4);
    if (b) {
        if (!b->staging_va) b->staging_va = bayo_malloc(b->size ? b->size : 16);
        if (ppData) M32(ppData) = b->staging_va + off;
        b->dirty = true;
        if (flags & 0x2000u /* D3DLOCK_DISCARD */) b->is_dynamic = true;
        if (g_dev) {
            if (b->last_lock_frame == g_dev->frame_count) b->locks_this_frame++;
            else { b->last_lock_frame = g_dev->frame_count; b->locks_this_frame = 1; }
        }
    }
    ret_stdcall(c, 0, 20);
}
static void buf_Unlock(XCtx *c, void *u) {
    (void)u;
    D3D9Buf *b = lookup_buf(g_arg(c, 0));
    if (b && b->mtl && b->staging_va && b->size && !b->is_dynamic && b->locks_this_frame <= 1) {
        memcpy([b->mtl contents], gptr(b->staging_va), b->size);
        b->dirty = false;
    }
    ret_stdcall(c, 0, 4);
}
static void buf_GetDesc(XCtx *c, void *u) {
    (void)u;
    D3D9Buf *b = lookup_buf(g_arg(c, 0));
    u32 desc = g_arg(c, 1);
    if (desc && b) { memset(gptr(desc), 0, 32); M32(desc) = b->fmt; M32(desc + 16) = b->size; }
    ret_stdcall(c, 0, 8);
}

static u32 g_vt_buf = 0;
static u32 make_buf_com(D3D9Device *d, u32 size, u32 fmt, u32 usage) {
    D3D9Buf *b = new D3D9Buf{};
    b->size = size ? size : 16;
    b->fmt = fmt;
    b->usage = usage;
    b->is_dynamic = (usage & 0x200u /* D3DUSAGE_DYNAMIC */) != 0;
    b->mtl = [d->dev newBufferWithLength:b->size options:MTLResourceStorageModeShared];
    std::lock_guard<std::mutex> lk(d->res_mtx);
    if (!g_vt_buf) {
        BayoComFn vt[14];
        for (int i = 0; i < 14; i++) vt[i] = c_ok4;
        vt[0] = c_qi; vt[1] = c_ref; vt[2] = c_rel; vt[3] = c_getdev;
        vt[4] = c_ok20; vt[5] = c_ok16; vt[6] = c_ok8; vt[7] = c_ok8;
        vt[11] = buf_Lock; vt[12] = buf_Unlock; vt[13] = buf_GetDesc;
        g_vt_buf = bayo_create_com_vtable(vt, 14, NULL, "IDirect3DBuffer9");
    }
    b->guest_va = bayo_alloc_com(16); M32(b->guest_va) = g_vt_buf;
    d->bufs[b->guest_va] = b;
    return b->guest_va;
}

/* Surface methods (shared vtable) */
static void surf_GetDesc(XCtx *c, void *u) {
    (void)u;
    D3D9Surface *s = lookup_surf(g_arg(c, 0));
    u32 desc = g_arg(c, 1);
    if (desc && s) {
        memset(gptr(desc), 0, 32);
        M32(desc + 0)  = s->fmt;
        M32(desc + 4)  = 1; /* D3DRTYPE_SURFACE */
        M32(desc + 24) = s->w;
        M32(desc + 28) = s->h;
    }
    ret_stdcall(c, 0, 8);
}
static void surf_LockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Surface *s = lookup_surf(g_arg(c, 0));
    u32 lr = g_arg(c, 1);
    if (s) {
        u32 lw = s->w >> s->level; if (!lw) lw = 1;
        u32 lh = s->h >> s->level; if (!lh) lh = 1;
        s->pitch = d3d9_fmt_pitch(s->fmt, lw);
        u32 bytes = d3d9_fmt_surface_bytes(s->fmt, lw, lh);
        if (!s->staging_va) s->staging_va = bayo_malloc(bytes ? bytes : 16);
        if (lr) { M32(lr + 0) = s->pitch; M32(lr + 4) = s->staging_va; }
    }
    ret_stdcall(c, 0, 16);
}
static void surf_UnlockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Surface *s = lookup_surf(g_arg(c, 0));
    if (s && s->mtl && s->staging_va && s->mtl.storageMode != MTLStorageModePrivate) {
        u32 lw = s->w >> s->level; if (!lw) lw = 1;
        u32 lh = s->h >> s->level; if (!lh) lh = 1;
        MTLRegion reg = MTLRegionMake2D(0, 0, lw, lh);
        [s->mtl replaceRegion:reg mipmapLevel:s->level slice:s->slice
                    withBytes:gptr(s->staging_va) bytesPerRow:s->pitch bytesPerImage:0];
        if (s->parent && s->level == 0 && s->slice == 0) {
            u32 mip0_bytes = d3d9_fmt_surface_bytes(s->fmt, lw, lh);
            s->parent->content_hash = bayo_hash_tex_mip0((const u8 *)gptr(s->staging_va), mip0_bytes, lw, lh);
        }
    }
    ret_stdcall(c, 0, 4);
}

static u32 g_vt_surf = 0;
static D3D9Surface *make_surface_com(D3D9Device *d, u32 w, u32 h, u32 fmt, id<MTLTexture> mtl, u32 lvl, u32 slc, D3D9Texture *parent) {
    D3D9Surface *s = new D3D9Surface{};
    s->w = w; s->h = h; s->fmt = fmt; s->mtl = mtl; s->level = lvl; s->slice = slc; s->parent = parent;
    std::lock_guard<std::mutex> lk(d->res_mtx);
    if (!g_vt_surf) {
        BayoComFn vt[18];
        for (int i = 0; i < 18; i++) vt[i] = c_ok4;
        vt[0] = c_qi; vt[1] = c_ref; vt[2] = c_rel; vt[3] = c_getdev;
        vt[4] = c_ok20; vt[5] = c_ok16; vt[6] = c_ok8; vt[7] = c_ok8;
        vt[11] = c_ok12; vt[12] = surf_GetDesc; vt[13] = surf_LockRect; vt[14] = surf_UnlockRect;
        vt[15] = c_ok8; vt[16] = c_ok8;
        g_vt_surf = bayo_create_com_vtable(vt, 18, NULL, "IDirect3DSurface9");
    }
    s->guest_va = bayo_alloc_com(16); M32(s->guest_va) = g_vt_surf;
    d->surfaces[s->guest_va] = s;
    return s;
}

/* Texture & CubeTexture methods (shared vtables) */
static void tex_GetLevelCount(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    ret_stdcall(c, t ? t->levels : 1u, 4);
}
static void tex_GetLevelDesc(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 lvl = g_arg(c, 1), desc = g_arg(c, 2);
    if (desc && t) {
        u32 lw = t->w >> lvl; if (!lw) lw = 1;
        u32 lh = t->h >> lvl; if (!lh) lh = 1;
        memset(gptr(desc), 0, 32);
        M32(desc + 0) = t->fmt; M32(desc + 24) = lw; M32(desc + 28) = lh;
    }
    ret_stdcall(c, 0, 12);
}
static void tex_GetSurfaceLevel(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 lvl = g_arg(c, 1), ppSurf = g_arg(c, 2);
    if (t) {
        if (lvl >= 16) lvl = 0;
        if (!t->surfaces[lvl][0]) {
            t->surfaces[lvl][0] = make_surface_com(g_dev, t->w, t->h, t->fmt, t->mtl, lvl, 0, t);
        }
        if (ppSurf) M32(ppSurf) = t->surfaces[lvl][0]->guest_va;
    }
    ret_stdcall(c, 0, 12);
}
static void tex_LockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 lvl = g_arg(c, 1), lr = g_arg(c, 2);
    if (t) {
        if (lvl >= 16) lvl = 0;
        if (!t->surfaces[lvl][0]) t->surfaces[lvl][0] = make_surface_com(g_dev, t->w, t->h, t->fmt, t->mtl, lvl, 0, t);
        D3D9Surface *s = t->surfaces[lvl][0];
        u32 lw = t->w >> lvl; if (!lw) lw = 1;
        u32 lh = t->h >> lvl; if (!lh) lh = 1;
        s->pitch = d3d9_fmt_pitch(t->fmt, lw);
        u32 bytes = d3d9_fmt_surface_bytes(t->fmt, lw, lh);
        if (!s->staging_va) s->staging_va = bayo_malloc(bytes ? bytes : 16);
        if (lr) { M32(lr + 0) = s->pitch; M32(lr + 4) = s->staging_va; }
    }
    ret_stdcall(c, 0, 20);
}
static void tex_UnlockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 lvl = g_arg(c, 1);
    if (t && lvl < 16 && t->surfaces[lvl][0]) {
        D3D9Surface *s = t->surfaces[lvl][0];
        if (s->mtl && s->staging_va && s->mtl.storageMode != MTLStorageModePrivate) {
            u32 lw = t->w >> lvl; if (!lw) lw = 1;
            u32 lh = t->h >> lvl; if (!lh) lh = 1;
            [s->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:lvl slice:0
                        withBytes:gptr(s->staging_va) bytesPerRow:s->pitch bytesPerImage:0];
            if (lvl == 0) {
                u32 mip0_bytes = d3d9_fmt_surface_bytes(t->fmt, lw, lh);
                t->content_hash = bayo_hash_tex_mip0((const u8 *)gptr(s->staging_va), mip0_bytes, lw, lh);
            }
        }
    }
    ret_stdcall(c, 0, 8);
}

static void cube_GetCubeMapSurface(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 face = g_arg(c, 1), lvl = g_arg(c, 2), ppSurf = g_arg(c, 3);
    if (t) {
        if (face >= 6) face = 0;
        if (lvl >= 16) lvl = 0;
        if (!t->surfaces[lvl][face]) {
            t->surfaces[lvl][face] = make_surface_com(g_dev, t->w, t->h, t->fmt, t->mtl, lvl, face, t);
        }
        if (ppSurf) M32(ppSurf) = t->surfaces[lvl][face]->guest_va;
    }
    ret_stdcall(c, 0, 16);
}
static void cube_LockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 face = g_arg(c, 1), lvl = g_arg(c, 2), lr = g_arg(c, 3);
    if (t) {
        if (face >= 6) face = 0;
        if (lvl >= 16) lvl = 0;
        if (!t->surfaces[lvl][face]) t->surfaces[lvl][face] = make_surface_com(g_dev, t->w, t->h, t->fmt, t->mtl, lvl, face, t);
        D3D9Surface *s = t->surfaces[lvl][face];
        u32 lw = t->w >> lvl; if (!lw) lw = 1;
        u32 lh = t->h >> lvl; if (!lh) lh = 1;
        s->pitch = d3d9_fmt_pitch(t->fmt, lw);
        u32 bytes = d3d9_fmt_surface_bytes(t->fmt, lw, lh);
        if (!s->staging_va) s->staging_va = bayo_malloc(bytes ? bytes : 16);
        if (lr) { M32(lr + 0) = s->pitch; M32(lr + 4) = s->staging_va; }
    }
    ret_stdcall(c, 0, 24);
}
static void cube_UnlockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 face = g_arg(c, 1), lvl = g_arg(c, 2);
    if (t && face < 6 && lvl < 16 && t->surfaces[lvl][face]) {
        D3D9Surface *s = t->surfaces[lvl][face];
        if (s->mtl && s->staging_va && s->mtl.storageMode != MTLStorageModePrivate) {
            u32 lw = t->w >> lvl; if (!lw) lw = 1;
            u32 lh = t->h >> lvl; if (!lh) lh = 1;
            [s->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:lvl slice:face
                        withBytes:gptr(s->staging_va) bytesPerRow:s->pitch bytesPerImage:0];
        }
    }
    ret_stdcall(c, 0, 12);
}

static u32 g_vt_tex = 0, g_vt_cube = 0;
static D3D9Texture *create_texture_obj(D3D9Device *d, u32 w, u32 h, u32 levels, u32 usage, u32 fmt, bool is_cube) {
    if (!w) w = 1; if (!h) h = 1;
    u32 max_lvls = 1;
    for (u32 mw = w, mh = h; mw > 1 || mh > 1; mw = (mw > 1 ? mw >> 1 : 1), mh = (mh > 1 ? mh >> 1 : 1)) max_lvls++;
    if (levels == 0 || levels > max_lvls) levels = max_lvls;

    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = is_cube ? MTLTextureTypeCube : MTLTextureType2D;
    td.pixelFormat = d3d9_fmt_to_mtl(fmt);
    td.width = w;
    td.height = h;
    td.mipmapLevelCount = levels;
    td.storageMode = MTLStorageModeManaged;
    MTLTextureUsage mu = MTLTextureUsageShaderRead;
    if (usage & 1u /* D3DUSAGE_RENDERTARGET */) { mu |= MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; }
    if (usage & 2u /* D3DUSAGE_DEPTHSTENCIL */) { mu |= MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; }
    td.usage = mu;

    D3D9Texture *t = new D3D9Texture{};
    t->w = w; t->h = h; t->levels = levels; t->fmt = fmt; t->usage = usage; t->is_cube = is_cube;
    t->mtl = [d->dev newTextureWithDescriptor:td];

    std::lock_guard<std::mutex> lk(d->res_mtx);
    u32 v = 0;
    if (is_cube) {
        if (!g_vt_cube) {
            BayoComFn vt[24];
            for (int i = 0; i < 24; i++) vt[i] = c_ok8;
            vt[0] = c_qi; vt[1] = c_ref; vt[2] = c_rel; vt[3] = c_getdev;
            vt[4] = c_ok20; vt[5] = c_ok16; vt[8] = c_ok4; vt[9] = c_ok4; vt[10] = c_ok4;
            vt[12] = c_ok4; vt[13] = tex_GetLevelCount; vt[15] = c_ok4; vt[16] = c_ok4;
            vt[17] = tex_GetLevelDesc;
            vt[18] = cube_GetCubeMapSurface;
            vt[19] = cube_LockRect;
            vt[20] = cube_UnlockRect;
            vt[21] = c_ok12;
            g_vt_cube = bayo_create_com_vtable(vt, 24, NULL, "IDirect3DCubeTexture9");
        }
        v = g_vt_cube;
    } else {
        if (!g_vt_tex) {
            BayoComFn vt[24];
            for (int i = 0; i < 24; i++) vt[i] = c_ok8;
            vt[0] = c_qi; vt[1] = c_ref; vt[2] = c_rel; vt[3] = c_getdev;
            vt[4] = c_ok20; vt[5] = c_ok16; vt[8] = c_ok4; vt[9] = c_ok4; vt[10] = c_ok4;
            vt[12] = c_ok4; vt[13] = tex_GetLevelCount; vt[15] = c_ok4; vt[16] = c_ok4;
            vt[17] = tex_GetLevelDesc;
            vt[18] = tex_GetSurfaceLevel;
            vt[19] = tex_LockRect;
            vt[20] = tex_UnlockRect;
            vt[21] = c_ok8;
            g_vt_tex = bayo_create_com_vtable(vt, 24, NULL, "IDirect3DTexture9");
        }
        v = g_vt_tex;
    }
    t->guest_va = bayo_alloc_com(16); M32(t->guest_va) = v;
    d->textures[t->guest_va] = t;
    return t;
}

extern "C" void bayo_d3d9_set_shader_const_f(bool is_ps, u32 reg, const float *data, u32 vec4_count) {
    if (!g_dev || !data) return;
    if (is_ps) {
        if (reg < 224) {
            if (reg + vec4_count > 224) vec4_count = 224 - reg;
            memcpy(g_dev->ps_consts.c[reg], data, vec4_count * 16);
        }
    } else {
        if (reg < 256) {
            if (reg + vec4_count > 256) vec4_count = 256 - reg;
            memcpy(g_dev->vs_consts.c[reg], data, vec4_count * 16);
        }
    }
}

/* C API bridges called by d3dx9_math.c */
extern "C" u32 bayo_d3d9_create_empty_texture(u32 dev_va, u32 w, u32 h, u32 levels, u32 usage, u32 fmt, bool is_cube) {
    (void)dev_va;
    if (!g_dev) return 0;
    return create_texture_obj(g_dev, w, h, levels, usage, fmt, is_cube)->guest_va;
}

extern "C" u32 bayo_d3d9_create_texture_from_dds(u32 dev_va, const u8 *dds, u32 len, bool is_cube, u32 *out_w, u32 *out_h, u32 *out_fmt) {
    (void)dev_va;
    if (!g_dev || len < 128 || memcmp(dds, "DDS ", 4) != 0) return 0;
    u32 h = *(const u32 *)(dds + 12);
    u32 w = *(const u32 *)(dds + 16);
    u32 mips = *(const u32 *)(dds + 28);
    if (mips == 0) mips = 1;
    u32 pf_flags = *(const u32 *)(dds + 80);
    u32 fourcc   = *(const u32 *)(dds + 84);
    u32 rgb_bits = *(const u32 *)(dds + 88);
    u32 fmt = D3DFMT_A8R8G8B8;
    if (pf_flags & 4u /* DDPF_FOURCC */) fmt = fourcc;
    else if (rgb_bits == 8) fmt = D3DFMT_L8;
    else if (rgb_bits == 16) fmt = D3DFMT_A8L8;

    D3D9Texture *t = create_texture_obj(g_dev, w, h, mips, 0, fmt, is_cube);
    u32 mip0_bytes = d3d9_fmt_surface_bytes(fmt, w, h);
    if (mip0_bytes > len - 128) mip0_bytes = len - 128;
    t->content_hash = bayo_hash_tex_mip0(dds + 128, mip0_bytes, w, h);

    u32 off = 128;
    u32 faces = is_cube ? 6 : 1;
    for (u32 face = 0; face < faces; face++) {
        u32 lw = w, lh = h;
        for (u32 lvl = 0; lvl < t->levels; lvl++) {
            u32 pitch = d3d9_fmt_pitch(fmt, lw);
            u32 bytes = d3d9_fmt_surface_bytes(fmt, lw, lh);
            if (off + bytes <= len) {
                [t->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:lvl slice:face
                            withBytes:dds + off bytesPerRow:pitch bytesPerImage:0];
            }
            off += bytes;
            lw = lw > 1 ? lw >> 1 : 1;
            lh = lh > 1 ? lh >> 1 : 1;
        }
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    if (out_fmt) *out_fmt = fmt;
    return t->guest_va;
}

/* ============================================================================
 * IDirect3DDevice9Ex Methods (119 D3D9 + 15 Ex slots)
 * ============================================================================ */
static void save_texture_png(id<MTLTexture> tex, const char *path) {
    if (!tex || !path) return;
    NSUInteger w = tex.width, h = tex.height;
    std::vector<u8> bgra(w * h * 4);
    [tex getBytes:bgra.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    /* Convert BGRA -> RGBA */
    for (size_t i = 0; i < w * h; i++) {
        u8 b = bgra[i*4 + 0];
        bgra[i*4 + 0] = bgra[i*4 + 2];
        bgra[i*4 + 2] = b;
        bgra[i*4 + 3] = 255;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(bgra.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        CGImageDestinationFinalize(dst);
        CFRelease(dst);
        fprintf(stderr, "[d3d9] Saved screenshot %lux%lu -> %s\n", (unsigned long)w, (unsigned long)h, path);
    }
    CGImageRelease(img);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
}

static void dev_Present(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    dev_end_encoder(d);
    const char *ss_path = getenv("BAYO_SCREENSHOT");
    bool do_ss = (ss_path && (d->frame_count == 500 || d->frame_count == 660 || d->frame_count == 820));
    id<MTLTexture> ss_tex = do_ss && d->cur_drawable ? d->cur_drawable.texture : nil;
    if (d->cur_cmd && d->cur_drawable) {
        [d->cur_cmd presentDrawable:d->cur_drawable];
        [d->cur_cmd commit];
        if (do_ss) [d->cur_cmd waitUntilCompleted];
    } else if (d->cur_cmd) {
        [d->cur_cmd commit];
    }
    if (do_ss && ss_tex) {
        char buf[512];
        snprintf(buf, sizeof(buf), "%s_%llu.png", ss_path, (unsigned long long)d->frame_count);
        save_texture_png(ss_tex, buf);
    }
    d->cur_cmd = nil;
    d->cur_drawable = nil;
    d->ring_idx = (d->ring_idx + 1) % 3;
    d->ring_off = 0;
    d->frame_count++;
    g_bayo_frame_count = d->frame_count;
    if (d->frame_count <= 5 || (d->frame_count % 60) == 0) {
        fprintf(stderr, "[d3d9] Frame #%llu presented (%llu draw calls, %zu PSOs)\n",
                (unsigned long long)d->frame_count, (unsigned long long)d->draw_calls_frame, d->pso_cache.size());
    }
    d->draw_calls_frame = 0;
    if ([NSThread isMainThread]) bayo_pump_sdl_events();
    ret_stdcall(c, 0, 20);
}
static void dev_PresentEx(XCtx *c, void *u) {
    /* PresentEx has 1 extra arg (dwFlags) -> 24 bytes */
    D3D9Device *d = (D3D9Device *)u;
    dev_end_encoder(d);
    if (d->cur_cmd && d->cur_drawable) { [d->cur_cmd presentDrawable:d->cur_drawable]; [d->cur_cmd commit]; }
    else if (d->cur_cmd) { [d->cur_cmd commit]; }
    d->cur_cmd = nil; d->cur_drawable = nil;
    d->frame_count++;
    g_bayo_frame_count = d->frame_count;
    if (d->frame_count <= 5 || (d->frame_count % 60) == 0) {
        fprintf(stderr, "[d3d9] PresentEx Frame #%llu (%llu draw calls, %zu PSOs)\n",
                (unsigned long long)d->frame_count, (unsigned long long)d->draw_calls_frame, d->pso_cache.size());
    }
    d->draw_calls_frame = 0;
    if ([NSThread isMainThread]) bayo_pump_sdl_events();
    ret_stdcall(c, 0, 24);
}
static void dev_GetBackBuffer(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 ppBB = g_arg(c, 4);
    if (ppBB) M32(ppBB) = d->backbuffer->guest_va;
    ret_stdcall(c, 0, 20);
}
static void dev_UpdateTexture(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    D3D9Texture *src = lookup_tex(g_arg(c, 1));
    D3D9Texture *dst = lookup_tex(g_arg(c, 2));
    if (src && dst && src->mtl && dst->mtl) {
        u32 lvls = src->levels < dst->levels ? src->levels : dst->levels;
        for (u32 l = 0; l < lvls; l++) {
            D3D9Surface *ss = src->surfaces[l][0];
            if (ss && ss->staging_va && dst->mtl.storageMode != MTLStorageModePrivate) {
                u32 lw = dst->w >> l; if (!lw) lw = 1;
                u32 lh = dst->h >> l; if (!lh) lh = 1;
                [dst->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:l slice:0
                              withBytes:gptr(ss->staging_va) bytesPerRow:d3d9_fmt_pitch(dst->fmt, lw) bytesPerImage:0];
            }
        }
        dst->content_hash = src->content_hash;
    }
    ret_stdcall(c, 0, 12);
}

static void dev_CreateTexture(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 w = g_arg(c, 1), h = g_arg(c, 2), lvls = g_arg(c, 3), usage = g_arg(c, 4), fmt = g_arg(c, 5), ppTex = g_arg(c, 7);
    D3D9Texture *t = create_texture_obj(d, w, h, lvls, usage, fmt, false);
    if (ppTex) M32(ppTex) = t->guest_va;
    ret_stdcall(c, 0, 36);
}
static void dev_CreateCubeTexture(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 sz = g_arg(c, 1), lvls = g_arg(c, 2), usage = g_arg(c, 3), fmt = g_arg(c, 4), ppTex = g_arg(c, 6);
    D3D9Texture *t = create_texture_obj(d, sz, sz, lvls, usage, fmt, true);
    if (ppTex) M32(ppTex) = t->guest_va;
    ret_stdcall(c, 0, 32);
}
static void dev_CreateVertexBuffer(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 len = g_arg(c, 1), usage = g_arg(c, 2), ppVB = g_arg(c, 5);
    if (ppVB) M32(ppVB) = make_buf_com(d, len, 0, usage);
    ret_stdcall(c, 0, 28);
}
static void dev_CreateIndexBuffer(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 len = g_arg(c, 1), usage = g_arg(c, 2), fmt = g_arg(c, 3), ppIB = g_arg(c, 5);
    if (ppIB) M32(ppIB) = make_buf_com(d, len, fmt, usage);
    ret_stdcall(c, 0, 28);
}
static void dev_CreateRenderTarget(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 w = g_arg(c, 1), h = g_arg(c, 2), fmt = g_arg(c, 3), ppSurf = g_arg(c, 7);
    D3D9Texture *t = create_texture_obj(d, w, h, 1, 1u, fmt, false);
    D3D9Surface *s = make_surface_com(d, w, h, fmt, t->mtl, 0, 0, t);
    if (ppSurf) M32(ppSurf) = s->guest_va;
    ret_stdcall(c, 0, 36);
}
static void dev_CreateDepthStencilSurface(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 w = g_arg(c, 1), h = g_arg(c, 2), fmt = g_arg(c, 3), ppSurf = g_arg(c, 7);
    D3D9Texture *t = create_texture_obj(d, w, h, 1, 2u, fmt, false);
    D3D9Surface *s = make_surface_com(d, w, h, fmt, t->mtl, 0, 0, t);
    s->is_depth = true;
    if (ppSurf) M32(ppSurf) = s->guest_va;
    ret_stdcall(c, 0, 36);
}
static void dev_SetRenderTarget(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 idx = g_arg(c, 1), surf_va = g_arg(c, 2);
    if (idx < 4) {
        d->cur_rt[idx] = lookup_surf(surf_va);
        d->pass_dirty = true;
    }
    ret_stdcall(c, 0, 12);
}
static void dev_GetRenderTarget(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 idx = g_arg(c, 1), pp = g_arg(c, 2);
    if (pp && idx < 4) M32(pp) = d->cur_rt[idx] ? d->cur_rt[idx]->guest_va : 0;
    ret_stdcall(c, 0, 12);
}
static void dev_SetDepthStencilSurface(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 surf_va = g_arg(c, 1);
    d->cur_ds = lookup_surf(surf_va);
    d->pass_dirty = true;
    ret_stdcall(c, 0, 8);
}
static void dev_GetDepthStencilSurface(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pp = g_arg(c, 1);
    if (pp) M32(pp) = d->cur_ds ? d->cur_ds->guest_va : 0;
    ret_stdcall(c, 0, 8);
}
static void dev_BeginScene(XCtx *c, void *u) { ((D3D9Device *)u)->in_scene = true; ret_stdcall(c, 0, 4); }
static void dev_EndScene(XCtx *c, void *u)   { dev_end_encoder((D3D9Device *)u); ((D3D9Device *)u)->in_scene = false; ret_stdcall(c, 0, 4); }

static void dev_Clear(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 flags = g_arg(c, 3), col = g_arg(c, 4);
    float z = g_argf(c, 5);
    u32 st = g_arg(c, 6);
    if (trace_this_frame(d)) {
        fprintf(stderr, "  [clear] RT0=%p(bb=%d) flags=0x%x col=0x%08x z=%.2f\n",
                d->cur_rt[0], d->cur_rt[0] ? (int)d->cur_rt[0]->is_backbuffer : 0, flags, col, z);
    }
    if (flags & 1u) {
        d->clear_color = MTLClearColorMake(((col >> 16) & 0xFF) / 255.0, ((col >> 8) & 0xFF) / 255.0, (col & 0xFF) / 255.0, ((col >> 24) & 0xFF) / 255.0);
        d->clear_color_pending = true;
    }
    if (flags & 2u) { d->clear_depth = (double)z; d->clear_depth_pending = true; }
    if (flags & 4u) { d->clear_stencil = st; d->clear_stencil_pending = true; }
    d->pass_dirty = true;
    dev_ensure_encoder(d);
    ret_stdcall(c, 0, 28);
}

static void dev_SetViewport(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 vp = g_arg(c, 1);
    if (vp) {
        d->vp_x = M32(vp + 0); d->vp_y = M32(vp + 4);
        d->vp_w = M32(vp + 8); d->vp_h = M32(vp + 12);
        d->vp_minz = MF32(vp + 16); d->vp_maxz = MF32(vp + 20);
    }
    ret_stdcall(c, 0, 8);
}
static void dev_GetViewport(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 vp = g_arg(c, 1);
    if (vp) {
        M32(vp + 0) = d->vp_x; M32(vp + 4) = d->vp_y; M32(vp + 8) = d->vp_w; M32(vp + 12) = d->vp_h;
        MF32(vp + 16) = d->vp_minz; MF32(vp + 20) = d->vp_maxz;
    }
    ret_stdcall(c, 0, 8);
}
static void dev_SetRenderState(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 st = g_arg(c, 1), val = g_arg(c, 2);
    if (st < 256) d->rs[st] = val;
    ret_stdcall(c, 0, 12);
}
static void dev_GetRenderState(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 st = g_arg(c, 1), out = g_arg(c, 2);
    if (out && st < 256) M32(out) = d->rs[st];
    ret_stdcall(c, 0, 12);
}
static void dev_SetTexture(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 stage = g_arg(c, 1), tex_va = g_arg(c, 2);
    u32 slot = (stage >= 257 && stage <= 260) ? (16 + stage - 257) : stage;
    if (slot < 20) {
        d->cur_tex[slot] = lookup_tex(tex_va);
        if (trace_this_frame(d)) {
            fprintf(stderr, "  [SetTexture] stage=%u va=0x%08x -> %p\n", stage, tex_va, d->cur_tex[slot]);
        }
    }
    ret_stdcall(c, 0, 12);
}
static void dev_SetSamplerState(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 s = g_arg(c, 1), t = g_arg(c, 2), v = g_arg(c, 3);
    if (s < 20 && t < 16) d->samp[s][t] = v;
    ret_stdcall(c, 0, 16);
}
static void dev_SetScissorRect(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 r = g_arg(c, 1);
    if (r) { d->sc_l = M32(r); d->sc_t = M32(r + 4); d->sc_r = M32(r + 8); d->sc_b = M32(r + 12); }
    ret_stdcall(c, 0, 8);
}

static void dev_CreateVolumeTexture(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 w = g_arg(c, 1), h = g_arg(c, 2), lvls = g_arg(c, 4), usage = g_arg(c, 5), fmt = g_arg(c, 6), ppTex = g_arg(c, 8);
    D3D9Texture *t = create_texture_obj(d, w, h, lvls, usage, fmt, false);
    if (ppTex) M32(ppTex) = t->guest_va;
    ret_stdcall(c, 0, 40);
}
static void dev_CreateOffscreenPlainSurface(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 w = g_arg(c, 1), h = g_arg(c, 2), fmt = g_arg(c, 3), ppSurf = g_arg(c, 5);
    D3D9Texture *t = create_texture_obj(d, w, h, 1, 0, fmt, false);
    D3D9Surface *s = make_surface_com(d, w, h, fmt, t->mtl, 0, 0, t);
    if (ppSurf) M32(ppSurf) = s->guest_va;
    ret_stdcall(c, 0, 28);
}
static void dev_GetAvailableTextureMem(XCtx *c, void *u) { (void)u; ret_stdcall(c, 512u * 1024u * 1024u, 4); }

static u32 g_vt_vdecl = 0;
static void dev_CreateVertexDeclaration(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 elems_va = g_arg(c, 1), ppDecl = g_arg(c, 2);
    D3D9VertDecl *vd = new D3D9VertDecl{};
    if (elems_va) {
        for (int i = 0; i < 24; i++) {
            const u8 *e = (const u8 *)gptr(elems_va + (u32)(i * 8));
            u16 stream = *(const u16 *)(e + 0);
            if (stream == 0xFF || e[4] == 17 /* D3DDECLTYPE_UNUSED */) break;
            vd->elems[vd->count++] = { stream, *(const u16 *)(e + 2), e[4], e[5], e[6], e[7] };
        }
    }
    vd->hash = fnv1a_64((const u8 *)vd->elems, (size_t)vd->count * sizeof(D3D9VertElem));
    {
        std::lock_guard<std::mutex> lk(d->res_mtx);
        if (!g_vt_vdecl) {
            BayoComFn vt[6] = { c_qi, c_ref, c_rel, c_getdev, c_ok12, c_ok4 };
            g_vt_vdecl = bayo_create_com_vtable(vt, 6, NULL, "IDirect3DVertexDeclaration9");
        }
        vd->guest_va = bayo_alloc_com(16); M32(vd->guest_va) = g_vt_vdecl;
        d->decls[vd->guest_va] = vd;
    }
    if (ppDecl) M32(ppDecl) = vd->guest_va;
    ret_stdcall(c, 0, 12);
}
static void dev_SetFVF(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 fvf = g_arg(c, 1);
    d->cur_fvf = fvf;
    d->cur_vdecl = NULL;
    memset(&d->fvf_vdecl, 0, sizeof(d->fvf_vdecl));
    u16 off = 0;
    int n = 0;
    u32 pos = fvf & 0xEu;
    if (pos == 0x2u) { d->fvf_vdecl.elems[n++] = {0, off, 2 /*FLOAT3*/, 0, 0 /*POS*/, 0}; off += 12; }
    else if (pos == 0x4u) { d->fvf_vdecl.elems[n++] = {0, off, 3 /*FLOAT4*/, 0, 9 /*POST*/, 0}; off += 16; }
    if (fvf & 0x10u) { d->fvf_vdecl.elems[n++] = {0, off, 2 /*FLOAT3*/, 0, 3 /*NORM*/, 0}; off += 12; }
    if (fvf & 0x40u) { d->fvf_vdecl.elems[n++] = {0, off, 4 /*D3DCOLOR*/, 0, 10 /*COLOR*/, 0}; off += 4; }
    if (fvf & 0x80u) { d->fvf_vdecl.elems[n++] = {0, off, 4 /*D3DCOLOR*/, 0, 10 /*COLOR*/, 1}; off += 4; }
    u32 tcnt = (fvf >> 8) & 0xFu;
    for (u32 t = 0; t < tcnt && n < 24; t++) {
        d->fvf_vdecl.elems[n++] = {0, off, 1 /*FLOAT2*/, 0, 5 /*TEXCOORD*/, (u8)t}; off += 8;
    }
    d->fvf_vdecl.count = n;
    d->fvf_vdecl.hash = 0xF00F000000000000ull ^ (uint64_t)fvf;
    ret_stdcall(c, 0, 8);
}

static void dev_SetVertexDeclaration(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    std::lock_guard<std::mutex> lk(d->res_mtx);
    auto it = d->decls.find(g_arg(c, 1));
    d->cur_vdecl = (it != d->decls.end()) ? it->second : NULL;
    ret_stdcall(c, 0, 8);
}

static void sh_GetFunction(XCtx *c, void *u) {
    (void)u;
    u32 this_va = g_arg(c, 0), pData = g_arg(c, 1), pSize = g_arg(c, 2);
    D3D9Shader *sh = NULL;
    if (g_dev) {
        std::lock_guard<std::mutex> lk(g_dev->res_mtx);
        auto it = g_dev->shaders.find(this_va);
        if (it != g_dev->shaders.end()) sh = it->second;
    }
    u32 bytes = sh ? (u32)(sh->bytecode.size() * 4) : 0u;
    if (pSize) M32(pSize) = bytes;
    if (pData && sh && bytes) memcpy(gptr(pData), sh->bytecode.data(), bytes);
    ret_stdcall(c, 0, 12);
}

static u32 g_vt_vs = 0, g_vt_ps = 0;
static D3D9Shader *create_shader_obj(D3D9Device *d, u32 bc_va, bool is_ps) {
    D3D9Shader *sh = new D3D9Shader{};
    sh->is_ps = is_ps;
    if (bc_va) {
        const u32 *words = (const u32 *)gptr(bc_va);
        size_t len = dx9_shader_bytecode_len(words);
        sh->bytecode.assign(words, words + (len / 4));
        sh->hash = fnv1a_64((const u8 *)words, len);
        for (int i = 0; i < g_bayo_aot_shader_count; i++) {
            if (g_bayo_aot_shaders[i].hash == sh->hash) {
                NSString *fn = [NSString stringWithUTF8String:g_bayo_aot_shaders[i].fn_name];
                sh->fn = [d->shader_lib newFunctionWithName:fn];
                sh->debug_name = g_bayo_aot_shaders[i].orig_name;
                break;
            }
        }
    }
    if (!sh->fn) sh->fn = is_ps ? d->ff_ps : d->ff_vs;
    std::lock_guard<std::mutex> lk(d->res_mtx);
    u32 &vt_slot = is_ps ? g_vt_ps : g_vt_vs;
    if (!vt_slot) {
        BayoComFn vt[6] = { c_qi, c_ref, c_rel, c_getdev, sh_GetFunction, c_ok4 };
        vt_slot = bayo_create_com_vtable(vt, 6, NULL, is_ps ? "IDirect3DPixelShader9" : "IDirect3DVertexShader9");
    }
    sh->guest_va = bayo_alloc_com(16); M32(sh->guest_va) = vt_slot;
    d->shaders[sh->guest_va] = sh;
    return sh;
}

static void dev_CreateVertexShader(XCtx *c, void *u) {
    D3D9Shader *sh = create_shader_obj((D3D9Device *)u, g_arg(c, 1), false);
    u32 pp = g_arg(c, 2); if (pp) M32(pp) = sh->guest_va;
    ret_stdcall(c, 0, 12);
}
static void dev_SetVertexShader(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    std::lock_guard<std::mutex> lk(d->res_mtx);
    auto it = d->shaders.find(g_arg(c, 1));
    d->cur_vs = (it != d->shaders.end()) ? it->second : NULL;
    ret_stdcall(c, 0, 8);
}
static void dev_CreatePixelShader(XCtx *c, void *u) {
    D3D9Shader *sh = create_shader_obj((D3D9Device *)u, g_arg(c, 1), true);
    u32 pp = g_arg(c, 2); if (pp) M32(pp) = sh->guest_va;
    ret_stdcall(c, 0, 12);
}
static void dev_SetPixelShader(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    std::lock_guard<std::mutex> lk(d->res_mtx);
    auto it = d->shaders.find(g_arg(c, 1));
    d->cur_ps = (it != d->shaders.end()) ? it->second : NULL;
    ret_stdcall(c, 0, 8);
}

static void dev_SetVertexShaderConstantF(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 256) {
        if (reg + cnt > 256) cnt = 256 - reg;
        memcpy(d->vs_consts.c[reg], gptr(src), cnt * 16);
    }
    ret_stdcall(c, 0, 16);
}
static void dev_SetVertexShaderConstantI(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(d->vs_consts.ci[reg], gptr(src), cnt * 16); }
    ret_stdcall(c, 0, 16);
}
static void dev_SetVertexShaderConstantB(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(&d->vs_consts.cb[reg], gptr(src), cnt * 4); }
    ret_stdcall(c, 0, 16);
}
static void dev_SetPixelShaderConstantF(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 224) {
        if (reg + cnt > 224) cnt = 224 - reg;
        memcpy(d->ps_consts.c[reg], gptr(src), cnt * 16);
    }
    ret_stdcall(c, 0, 16);
}
static void dev_SetPixelShaderConstantI(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(d->ps_consts.ci[reg], gptr(src), cnt * 16); }
    ret_stdcall(c, 0, 16);
}
static void dev_SetPixelShaderConstantB(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(&d->ps_consts.cb[reg], gptr(src), cnt * 4); }
    ret_stdcall(c, 0, 16);
}

static void dev_SetStreamSource(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 stream = g_arg(c, 1), vb = g_arg(c, 2), off = g_arg(c, 3), stride = g_arg(c, 4);
    if (stream < 8) {
        d->cur_vb[stream] = lookup_buf(vb);
        d->cur_vb_off[stream] = off;
        d->cur_vb_stride[stream] = stride;
    }
    ret_stdcall(c, 0, 20);
}
static void dev_SetIndices(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    d->cur_ib = lookup_buf(g_arg(c, 1));
    ret_stdcall(c, 0, 8);
}

static void dev_DrawPrimitive(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1), start = g_arg(c, 2), pcnt = g_arg(c, 3);
    if (pcnt == 0) { ret_stdcall(c, 0, 16); return; }
    u32 vcnt = 0;
    MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &vcnt);
    dev_bind_draw_state(d, 4);
    if (d->cur_enc) {
        [d->cur_enc drawPrimitives:mpt vertexStart:start vertexCount:vcnt];
        d->draw_calls_frame++;
    }
    ret_stdcall(c, 0, 16);
}

static void dev_DrawIndexedPrimitive(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1); s32 base_vtx = (s32)g_arg(c, 2);
    u32 start_idx = g_arg(c, 5), pcnt = g_arg(c, 6);
    if (pcnt == 0 || !d->cur_ib || !d->cur_ib->mtl) { ret_stdcall(c, 0, 28); return; }
    u32 icnt = 0;
    MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &icnt);
    dev_bind_draw_state(d, 4);
    if (d->cur_enc) {
        bool is32 = (d->cur_ib->fmt == 102 /* D3DFMT_INDEX32 */);
        MTLIndexType itype = is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        u32 ib_off = start_idx * (is32 ? 4u : 2u);
        id<MTLBuffer> ib_mtl = d->cur_ib->mtl;
        if ((d->cur_ib->is_dynamic || d->cur_ib->locks_this_frame > 1) && d->cur_ib->staging_va && d->cur_ib->size) {
            u32 roff = 0;
            u32 copy_bytes = icnt * (is32 ? 4u : 2u);
            if (ib_off + copy_bytes <= d->cur_ib->size) {
                ib_mtl = dev_ring_alloc(d, gptr(d->cur_ib->staging_va + ib_off), copy_bytes, &roff);
                ib_off = roff;
            }
        } else if (d->cur_ib->dirty && d->cur_ib->staging_va) {
            memcpy([d->cur_ib->mtl contents], gptr(d->cur_ib->staging_va), d->cur_ib->size);
            d->cur_ib->dirty = false;
        }
        [d->cur_enc drawIndexedPrimitives:mpt indexCount:icnt indexType:itype
                              indexBuffer:ib_mtl indexBufferOffset:ib_off
                            instanceCount:1 baseVertex:base_vtx baseInstance:0];
        d->draw_calls_frame++;
    }
    ret_stdcall(c, 0, 28);
}

static void dev_DrawPrimitiveUP(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1), pcnt = g_arg(c, 2), data_va = g_arg(c, 3), stride = g_arg(c, 4);
    if (pcnt == 0 || !data_va || !stride) { ret_stdcall(c, 0, 20); return; }
    u32 vcnt = 0;
    MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &vcnt);
    d->cur_vb_stride[0] = stride;
    dev_bind_draw_state(d, 0);
    if (d->cur_enc) {
        u32 bytes = vcnt * stride;
        if (bytes <= 4096) {
            [d->cur_enc setVertexBytes:gptr(data_va) length:bytes atIndex:0];
        } else {
            id<MTLBuffer> tmp = [d->dev newBufferWithBytes:gptr(data_va) length:bytes options:MTLResourceStorageModeShared];
            [d->cur_enc setVertexBuffer:tmp offset:0 atIndex:0];
        }
        [d->cur_enc drawPrimitives:mpt vertexStart:0 vertexCount:vcnt];
        d->draw_calls_frame++;
    }
    ret_stdcall(c, 0, 20);
}

static void dev_DrawIndexedPrimitiveUP(XCtx *c, void *u) {
    /* (this, pt, minVtx, numVtx, pcnt, idxData, idxFmt, vtxData, vtxStride) = 36 bytes */
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1), min_vtx = g_arg(c, 2), num_vtx = g_arg(c, 3), pcnt = g_arg(c, 4);
    u32 idx_va = g_arg(c, 5), idx_fmt = g_arg(c, 6), vtx_va = g_arg(c, 7), stride = g_arg(c, 8);
    if (pcnt == 0 || !idx_va || !vtx_va || !stride) { ret_stdcall(c, 0, 36); return; }
    u32 icnt = 0;
    MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &icnt);
    d->cur_vb_stride[0] = stride;
    dev_bind_draw_state(d, 0);
    if (d->cur_enc) {
        u32 vbytes = (min_vtx + num_vtx) * stride;
        if (vbytes <= 4096) {
            [d->cur_enc setVertexBytes:gptr(vtx_va) length:vbytes atIndex:0];
        } else {
            id<MTLBuffer> vbuf = [d->dev newBufferWithBytes:gptr(vtx_va) length:vbytes options:MTLResourceStorageModeShared];
            [d->cur_enc setVertexBuffer:vbuf offset:0 atIndex:0];
        }
        bool is32 = (idx_fmt == 102);
        u32 ibytes = icnt * (is32 ? 4u : 2u);
        id<MTLBuffer> ibuf = [d->dev newBufferWithBytes:gptr(idx_va) length:ibytes options:MTLResourceStorageModeShared];
        [d->cur_enc drawIndexedPrimitives:mpt indexCount:icnt
                                indexType:(is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16)
                              indexBuffer:ibuf indexBufferOffset:0];
        d->draw_calls_frame++;
    }
    ret_stdcall(c, 0, 36);
}

static void dev_StretchRect(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    D3D9Surface *ss = lookup_surf(g_arg(c, 1));
    D3D9Surface *sd = lookup_surf(g_arg(c, 3));
    if (ss && sd && ss->mtl && sd->mtl) {
        if (ss->mtl.pixelFormat == sd->mtl.pixelFormat &&
            ss->w == sd->w && ss->h == sd->h) {
            dev_end_encoder(d);
            dev_ensure_cmd(d);
            id<MTLBlitCommandEncoder> blit = [d->cur_cmd blitCommandEncoder];
            [blit copyFromTexture:ss->mtl sourceSlice:ss->slice sourceLevel:ss->level
                     sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(ss->w, ss->h, 1)
                        toTexture:sd->mtl destinationSlice:sd->slice destinationLevel:sd->level
                destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
        }
    }
    ret_stdcall(c, 0, 24);
}

static void fill_d3d9_caps(u32 caps) {
    if (!caps) return;
    memset(gptr(caps), 0, 304);
    M32(caps + 0x00) = 1;           /* DeviceType = D3DDEVTYPE_HAL */
    M32(caps + 0x04) = 0;           /* AdapterOrdinal */
    M32(caps + 0x08) = 0x00020000u; /* Caps */
    M32(caps + 0x0C) = 0xE0020000u; /* Caps2 */
    M32(caps + 0x2C) = 0x001BBEF0u; /* DevCaps (HWTRANSFORMANDLIGHT | PUREDEVICE | ...) */
    M32(caps + 0x30) = 0x002FCCFFu; /* PrimitiveMiscCaps */
    M32(caps + 0x34) = 0x07732191u; /* RasterCaps */
    M32(caps + 0x38) = 0x000000FFu; /* ZCmpCaps */
    M32(caps + 0x3C) = 0x00003FFFu; /* SrcBlendCaps */
    M32(caps + 0x40) = 0x00003FFFu; /* DestBlendCaps */
    M32(caps + 0x44) = 0x000000FFu; /* AlphaCmpCaps */
    M32(caps + 0x4C) = 0x0001EC7Fu; /* TextureCaps */
    M32(caps + 0x50) = 0x07030700u; /* TextureFilterCaps */
    M32(caps + 0x54) = 0x07030700u; /* CubeTextureFilterCaps */
    M32(caps + 0x6C) = 16384;       /* MaxTextureWidth */
    M32(caps + 0x70) = 16384;       /* MaxTextureHeight */
    M32(caps + 0x74) = 2048;        /* MaxVolumeExtent */
    M32(caps + 0x78) = 16384;       /* MaxTextureRepeat */
    M32(caps + 0x7C) = 16384;       /* MaxTextureAspectRatio */
    M32(caps + 0x80) = 16;          /* MaxAnisotropy */
    M32(caps + 0x9C) = 8;           /* MaxTextureBlendStages */
    M32(caps + 0xA0) = 16;          /* MaxSimultaneousTextures */
    M32(caps + 0xB0) = 1048576;     /* MaxPrimitiveCount */
    M32(caps + 0xB4) = 1048576;     /* MaxVertexIndex */
    M32(caps + 0xB8) = 8;           /* MaxStreams */
    M32(caps + 0xBC) = 256;         /* MaxStreamStride */
    M32(caps + 0xC4) = 0xFFFE0300u; /* VertexShaderVersion = vs_3_0! */
    M32(caps + 0xC8) = 256;         /* MaxVertexShaderConst */
    M32(caps + 0xCC) = 0xFFFF0300u; /* PixelShaderVersion = ps_3_0! */
    MF32(caps + 0xD0)= 3.4e38f;     /* PixelShader1xMaxValue */
    M32(caps + 0xD4) = 0x00000051u; /* DevCaps2 */
    M32(caps + 0xE8) = 4;           /* NumSimultaneousRTs */
    M32(caps + 0x10C)= 0xFFFFFFFFu; /* VS20Caps */
    M32(caps + 0x11C)= 0xFFFFFFFFu; /* PS20Caps */
    M32(caps + 0x120)= 512;         /* MaxVShaderInstructionsExecuted */
    M32(caps + 0x124)= 512;         /* MaxPShaderInstructionsExecuted */
    M32(caps + 0x128)= 32768;       /* MaxVertexShader30InstructionSlots */
    M32(caps + 0x12C)= 32768;       /* MaxPixelShader30InstructionSlots */
}

static void dev_GetDeviceCaps(XCtx *c, void *u) {
    (void)u;
    fill_d3d9_caps(g_arg(c, 1));
    ret_stdcall(c, 0, 8);
}

static u32 g_vt_query = 0;
static void query_GetData(XCtx *c, void *u) {
    (void)u;
    u32 pData = g_arg(c, 1), sz = g_arg(c, 2);
    if (pData && sz) {
        memset(gptr(pData), 0, sz);
        if (sz >= 4) M32(pData) = 1u; /* Event query signaled / occlusion nonzero */
    }
    ret_stdcall(c, 0 /* S_OK */, 16);
}
static void dev_CreateQuery(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 ppQ = g_arg(c, 2);
    if (ppQ) {
        std::lock_guard<std::mutex> lk(d->res_mtx);
        if (!g_vt_query) {
            BayoComFn vt[8] = { c_qi, c_ref, c_rel, c_getdev, c_ok4, c_ok4, c_ok8, query_GetData };
            g_vt_query = bayo_create_com_vtable(vt, 8, NULL, "IDirect3DQuery9");
        }
        u32 obj = bayo_alloc_com(16); M32(obj) = g_vt_query;
        M32(ppQ) = obj;
    }
    ret_stdcall(c, 0, 12);
}

/* ============================================================================
 * IDirect3D9Ex & Direct3DCreate9Ex
 * ============================================================================ */
static void d3d9_GetAdapterCount(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 4); }
static void d3d9_GetAdapterIdentifier(XCtx *c, void *u) {
    (void)u; u32 id = g_arg(c, 3);
    if (id) {
        memset(gptr(id), 0, 1096);
        strncpy((char *)gptr(id + 0), "AppleMetalD3D9", 511);
        strncpy((char *)gptr(id + 512), "Apple Silicon GPU (Native Metal)", 511);
        M32(id + 1068) = 0x106Bu; /* Apple VendorId */
    }
    ret_stdcall(c, 0, 16);
}
static void d3d9_GetAdapterModeCount(XCtx *c, void *u) { (void)u; ret_stdcall(c, 3, 12); }
static void d3d9_EnumAdapterModes(XCtx *c, void *u) {
    (void)u; u32 mode = g_arg(c, 3), out = g_arg(c, 4);
    const u32 ws[3] = { (u32)g_win_width, 1920, 1280 };
    const u32 hs[3] = { (u32)g_win_height, 1080, 720 };
    if (mode < 3 && out) {
        M32(out + 0) = ws[mode]; M32(out + 4) = hs[mode]; M32(out + 8) = 60; M32(out + 12) = D3DFMT_X8R8G8B8;
        ret_stdcall(c, 0, 20); return;
    }
    ret_stdcall(c, 0x8876086Cu, 20);
}
static void d3d9_GetAdapterDisplayMode(XCtx *c, void *u) {
    (void)u; u32 out = g_arg(c, 2);
    if (out) { M32(out) = (u32)g_win_width; M32(out + 4) = (u32)g_win_height; M32(out + 8) = 60; M32(out + 12) = D3DFMT_X8R8G8B8; }
    ret_stdcall(c, 0, 12);
}
static void d3d9_CheckDeviceMultiSampleType(XCtx *c, void *u) {
    (void)u;
    u32 ms = g_arg(c, 5), pq = g_arg(c, 6);
    if (pq) M32(pq) = 1u;
    ret_stdcall(c, (ms == 0) ? 0u : 0x8876086Au /* D3DERR_NOTAVAILABLE */, 28);
}
static void d3d9_GetDeviceCaps(XCtx *c, void *u) {
    (void)u;
    fill_d3d9_caps(g_arg(c, 3));
    ret_stdcall(c, 0, 16);
}
static void d3d9_GetAdapterMonitor(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0x11110001u, 8); }

static D3D9Device *create_metal_d3d9_device(void) {
    D3D9Device *d = new D3D9Device{};
    d->dev = MTLCreateSystemDefaultDevice();
    d->queue = [d->dev newCommandQueue];
    if (g_metal_view) {
        d->layer = (__bridge CAMetalLayer *)SDL_Metal_GetLayer(g_metal_view);
        d->layer.device = d->dev;
        d->layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        d->layer.framebufferOnly = NO;
        d->layer.displaySyncEnabled = YES;
    }

    /* Compile our 362 AOT-translated Bayonetta Metal shaders into an in-process MTLLibrary! */
    NSString *res_dir = [[NSBundle mainBundle] resourcePath];
    NSString *bundle_metal = res_dir ? [res_dir stringByAppendingPathComponent:@"bayonetta_shaders.metal"] : nil;
    const char *candidates[] = {
        bundle_metal ? bundle_metal.UTF8String : NULL,
        "/Users/savics/Desktop/Code/ReverseEng/BayonettaMac/build/bayonetta_shaders.metal",
        "bayonetta_shaders.metal",
        "../Resources/bayonetta_shaders.metal",
    };
    for (int i = 0; i < 4 && !d->shader_lib; i++) {
        if (!candidates[i]) continue;
        NSString *p = [NSString stringWithUTF8String:candidates[i]];
        NSError *err = nil;
        NSString *src = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&err];
        if (src) {
            MTLCompileOptions *opts = [MTLCompileOptions new];
            d->shader_lib = [d->dev newLibraryWithSource:src options:opts error:&err];
            if (d->shader_lib) {
                fprintf(stderr, "[d3d9] Loaded %lu native Apple Silicon Metal shaders from %s\n",
                        (unsigned long)d->shader_lib.functionNames.count, candidates[i]);
            }
        }
    }
    if (d->shader_lib) {
        d->ff_vs = [d->shader_lib newFunctionWithName:@"bayo_ff_vs"];
        d->ff_ps = [d->shader_lib newFunctionWithName:@"bayo_ff_ps"];
    }

    /* Create 1x1 white fallback texture + dummy {0,0,0,1} vertex attr buffer + linear sampler */
    MTLTextureDescriptor *wtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
    d->dummy_white_tex = [d->dev newTextureWithDescriptor:wtd];
    u32 white = 0xFFFFFFFFu;
    [d->dummy_white_tex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&white bytesPerRow:4];
    float dummy_attr[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    d->dummy_attr_buf = [d->dev newBufferWithBytes:dummy_attr length:16 options:MTLResourceStorageModeShared];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeRepeat;
    sd.tAddressMode = MTLSamplerAddressModeRepeat;
    d->default_sampler = [d->dev newSamplerStateWithDescriptor:sd];

    /* Default render states */
    d->rs[7]   = 1;    /* D3DRS_ZENABLE */
    d->rs[14]  = 1;    /* D3DRS_ZWRITEENABLE */
    d->rs[22]  = 3;    /* D3DRS_CULLMODE = CCW */
    d->rs[23]  = 4;    /* D3DRS_ZFUNC = LESSEQUAL */
    d->rs[168] = 0xFu; /* D3DRS_COLORWRITEENABLE = RGBA */
    d->vp_w = (u32)g_win_width; d->vp_h = (u32)g_win_height; d->vp_minz = 0.0f; d->vp_maxz = 1.0f;

    /* Backbuffer & default depth surface */
    d->backbuffer = make_surface_com(d, (u32)g_win_width, (u32)g_win_height, D3DFMT_A8R8G8B8, nil, 0, 0, NULL);
    d->backbuffer->is_backbuffer = true;

    MTLTextureDescriptor *dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                   width:(NSUInteger)g_win_width
                                                                                  height:(NSUInteger)g_win_height mipmapped:NO];
    dtd.storageMode = MTLStorageModePrivate;
    dtd.usage = MTLTextureUsageRenderTarget;
    d->default_depth = make_surface_com(d, (u32)g_win_width, (u32)g_win_height, D3DFMT_D24S8,
                                        [d->dev newTextureWithDescriptor:dtd], 0, 0, NULL);
    d->default_depth->is_depth = true;
    d->cur_rt[0] = d->backbuffer;
    d->cur_ds    = d->default_depth;

    /* Build IDirect3DDevice9Ex COM vtable (all 134 methods with exact stdcall stack sizes!) */
    static BayoComFn vt[140];
    for (int i = 0; i < 140; i++) vt[i] = c_ok8;
    vt[0]   = c_qi;   vt[1]   = c_ref;  vt[2]   = c_rel;
    vt[3]   = c_ok4;  /* TestCooperativeLevel */
    vt[4]   = dev_GetAvailableTextureMem;
    vt[5]   = c_ok4;  /* EvictManagedResources */
    vt[6]   = c_ok8;  /* GetDirect3D */
    vt[7]   = dev_GetDeviceCaps;
    vt[8]   = c_ok12; /* GetDisplayMode */
    vt[9]   = c_ok8;  /* GetCreationParameters */
    vt[10]  = c_ok16; /* SetCursorProperties */
    vt[11]  = c_ok16; /* SetCursorPosition */
    vt[12]  = c_ok8;  /* ShowCursor */
    vt[13]  = c_ok12; /* CreateAdditionalSwapChain */
    vt[14]  = c_ok12; /* GetSwapChain */
    vt[15]  = c_ok4;  /* GetNumberOfSwapChains */
    vt[16]  = c_ok8;  /* Reset */
    vt[17]  = dev_Present;
    vt[18]  = dev_GetBackBuffer;
    vt[19]  = c_ok12; /* GetRasterStatus */
    vt[20]  = c_ok8;  /* SetDialogBoxMode */
    vt[21]  = c_ok16; /* SetGammaRamp */
    vt[22]  = c_ok12; /* GetGammaRamp */
    vt[23]  = dev_CreateTexture;
    vt[24]  = dev_CreateVolumeTexture;
    vt[25]  = dev_CreateCubeTexture;
    vt[26]  = dev_CreateVertexBuffer;
    vt[27]  = dev_CreateIndexBuffer;
    vt[28]  = dev_CreateRenderTarget;
    vt[29]  = dev_CreateDepthStencilSurface;
    vt[30]  = c_ok20; /* UpdateSurface */
    vt[31]  = dev_UpdateTexture;
    vt[32]  = c_ok12; /* GetRenderTargetData */
    vt[33]  = c_ok12; /* GetFrontBufferData */
    vt[34]  = dev_StretchRect;
    vt[35]  = c_ok16; /* ColorFill */
    vt[36]  = dev_CreateOffscreenPlainSurface;
    vt[37]  = dev_SetRenderTarget;
    vt[38]  = dev_GetRenderTarget;
    vt[39]  = dev_SetDepthStencilSurface;
    vt[40]  = dev_GetDepthStencilSurface;
    vt[41]  = dev_BeginScene;
    vt[42]  = dev_EndScene;
    vt[43]  = dev_Clear;
    vt[44]  = c_ok12; /* SetTransform */
    vt[45]  = c_ok12; /* GetTransform */
    vt[46]  = c_ok12; /* MultiplyTransform */
    vt[47]  = dev_SetViewport;
    vt[48]  = dev_GetViewport;
    vt[49]  = c_ok8;  /* SetMaterial */
    vt[50]  = c_ok8;  /* GetMaterial */
    vt[51]  = c_ok12; /* SetLight */
    vt[52]  = c_ok12; /* GetLight */
    vt[53]  = c_ok12; /* LightEnable */
    vt[54]  = c_ok12; /* GetLightEnable */
    vt[55]  = c_ok12; /* SetClipPlane */
    vt[56]  = c_ok12; /* GetClipPlane */
    vt[57]  = dev_SetRenderState;
    vt[58]  = dev_GetRenderState;
    vt[59]  = c_ok12; /* CreateStateBlock */
    vt[60]  = c_ok4;  /* BeginStateBlock */
    vt[61]  = c_ok8;  /* EndStateBlock */
    vt[62]  = c_ok8;  /* SetClipStatus */
    vt[63]  = c_ok8;  /* GetClipStatus */
    vt[64]  = c_ok12; /* GetTexture */
    vt[65]  = dev_SetTexture;
    vt[66]  = c_ok16; /* GetTextureStageState */
    vt[67]  = c_ok16; /* SetTextureStageState */
    vt[68]  = c_ok16; /* GetSamplerState */
    vt[69]  = dev_SetSamplerState;
    vt[70]  = c_ok8;  /* ValidateDevice */
    vt[71]  = c_ok12; /* SetPaletteEntries */
    vt[72]  = c_ok12; /* GetPaletteEntries */
    vt[73]  = c_ok8;  /* SetCurrentTexturePalette */
    vt[74]  = c_ok8;  /* GetCurrentTexturePalette */
    vt[75]  = dev_SetScissorRect;
    vt[76]  = c_ok8;  /* GetScissorRect */
    vt[77]  = c_ok8;  /* SetSoftwareVertexProcessing */
    vt[78]  = c_ok4;  /* GetSoftwareVertexProcessing */
    vt[79]  = c_ok8;  /* SetNPatchMode */
    vt[80]  = c_ok4;  /* GetNPatchMode */
    vt[81]  = dev_DrawPrimitive;
    vt[82]  = dev_DrawIndexedPrimitive;
    vt[83]  = dev_DrawPrimitiveUP;
    vt[84]  = dev_DrawIndexedPrimitiveUP;
    vt[85]  = c_ok28; /* ProcessVertices */
    vt[86]  = dev_CreateVertexDeclaration;
    vt[87]  = dev_SetVertexDeclaration;
    vt[88]  = c_ok8;  /* GetVertexDeclaration */
    vt[89]  = dev_SetFVF;
    vt[90]  = c_ok8;  /* GetFVF */
    vt[91]  = dev_CreateVertexShader;
    vt[92]  = dev_SetVertexShader;
    vt[93]  = c_ok8;  /* GetVertexShader */
    vt[94]  = dev_SetVertexShaderConstantF;
    vt[95]  = c_ok16; /* GetVertexShaderConstantF */
    vt[96]  = dev_SetVertexShaderConstantI;
    vt[97]  = c_ok16; /* GetVertexShaderConstantI */
    vt[98]  = dev_SetVertexShaderConstantB;
    vt[99]  = c_ok16; /* GetVertexShaderConstantB */
    vt[100] = dev_SetStreamSource;
    vt[101] = c_ok20; /* GetStreamSource */
    vt[102] = c_ok12; /* SetStreamSourceFreq */
    vt[103] = c_ok12; /* GetStreamSourceFreq */
    vt[104] = dev_SetIndices;
    vt[105] = c_ok8;  /* GetIndices */
    vt[106] = dev_CreatePixelShader;
    vt[107] = dev_SetPixelShader;
    vt[108] = c_ok8;  /* GetPixelShader */
    vt[109] = dev_SetPixelShaderConstantF;
    vt[110] = c_ok16; /* GetPixelShaderConstantF */
    vt[111] = dev_SetPixelShaderConstantI;
    vt[112] = c_ok16; /* GetPixelShaderConstantI */
    vt[113] = dev_SetPixelShaderConstantB;
    vt[114] = c_ok16; /* GetPixelShaderConstantB */
    vt[115] = c_ok16; /* DrawRectPatch */
    vt[116] = c_ok16; /* DrawTriPatch */
    vt[117] = c_ok8;  /* DeletePatch */
    vt[118] = dev_CreateQuery;
    /* IDirect3DDevice9Ex additions (119..133) */
    vt[119] = c_ok16; /* SetConvolutionMonoKernel */
    vt[120] = c_ok36; /* ComposeRects */
    vt[121] = dev_PresentEx;
    vt[122] = c_ok8;  /* GetGPUThreadPriority */
    vt[123] = c_ok8;  /* SetGPUThreadPriority */
    vt[124] = c_ok8;  /* WaitForVBlank */
    vt[125] = c_ok12; /* CheckResourceResidency */
    vt[126] = c_ok8;  /* SetMaximumFrameLatency */
    vt[127] = c_ok8;  /* GetMaximumFrameLatency */
    vt[128] = c_ok8;  /* CheckDeviceState */
    vt[129] = c_ok40; /* CreateRenderTargetEx */
    vt[130] = c_ok32; /* CreateOffscreenPlainSurfaceEx */
    vt[131] = c_ok40; /* CreateDepthStencilSurfaceEx */
    vt[132] = c_ok12; /* ResetEx */
    vt[133] = c_ok16; /* GetDisplayModeEx */

    u32 v = bayo_create_com_vtable(vt, 134, d, "IDirect3DDevice9Ex");
    d->guest_va = bayo_alloc_com(16); M32(d->guest_va) = v;
    g_dev = d;
    fprintf(stderr, "[d3d9] Created native Metal IDirect3DDevice9Ex on %s (%dx%d)\n",
            d->dev.name.UTF8String, g_win_width, g_win_height);
    return d;
}

static void d3d9_GetAdapterDisplayModeEx(XCtx *c, void *u) {
    (void)u;
    /* (this, Adapter, pMode[D3DDISPLAYMODEEX: 24 bytes], pRotation) = 16 bytes */
    u32 out = g_arg(c, 2), rot = g_arg(c, 3);
    if (out) {
        M32(out + 0)  = 24; /* Size */
        M32(out + 4)  = (u32)g_win_width;
        M32(out + 8)  = (u32)g_win_height;
        M32(out + 12) = 60;
        M32(out + 16) = D3DFMT_X8R8G8B8;
        M32(out + 20) = 1; /* D3DSCANLINEORDERING_PROGRESSIVE */
    }
    if (rot) M32(rot) = 1; /* D3DDISPLAYROTATION_IDENTITY */
    ret_stdcall(c, 0, 16);
}
static void d3d9_EnumAdapterModesEx(XCtx *c, void *u) {
    /* (this, Adapter, pFilter, Mode, pMode[D3DDISPLAYMODEEX: 24 bytes]) = 20 bytes */
    (void)u; u32 mode = g_arg(c, 3), out = g_arg(c, 4);
    const u32 ws[3] = { (u32)g_win_width, 1920, 1280 };
    const u32 hs[3] = { (u32)g_win_height, 1080, 720 };
    if (mode < 3 && out) {
        M32(out + 0) = 24; M32(out + 4) = ws[mode]; M32(out + 8) = hs[mode];
        M32(out + 12) = 60; M32(out + 16) = D3DFMT_X8R8G8B8; M32(out + 20) = 1;
        ret_stdcall(c, 0, 20); return;
    }
    ret_stdcall(c, 0x8876086Cu, 20);
}

static void d3d9_CreateDevice(XCtx *c, void *u) {
    (void)u;
    u32 pp = g_arg(c, 5), ppDev = g_arg(c, 6);
    u32 req_w = pp ? M32(pp + 0) : (u32)g_win_width;
    u32 req_h = pp ? M32(pp + 4) : (u32)g_win_height;
    fprintf(stderr, "[d3d9] CreateDevice(ppDev=0x%08x, req=%ux%u)\n", ppDev, req_w, req_h);
    D3D9Device *d = g_dev ? g_dev : create_metal_d3d9_device();
    d->bb_req_w = req_w; d->bb_req_h = req_h;
    if (ppDev) M32(ppDev) = d->guest_va;
    ret_stdcall(c, 0, 28);
}
static void d3d9_CreateDeviceEx(XCtx *c, void *u) {
    (void)u;
    u32 pp = g_arg(c, 5), ppDev = g_arg(c, 7);
    u32 req_w = pp ? M32(pp + 0) : (u32)g_win_width;
    u32 req_h = pp ? M32(pp + 4) : (u32)g_win_height;
    fprintf(stderr, "[d3d9] CreateDeviceEx(ppDev=0x%08x, req=%ux%u)\n", ppDev, req_w, req_h);
    D3D9Device *d = g_dev ? g_dev : create_metal_d3d9_device();
    d->bb_req_w = req_w; d->bb_req_h = req_h;
    if (ppDev) M32(ppDev) = d->guest_va;
    ret_stdcall(c, 0, 32);
}

static void imp_Direct3DCreate9Ex(XCtx *c) {
    u32 ppD3D = g_arg(c, 1);
    BayoComFn vt[24];
    for (int i = 0; i < 24; i++) vt[i] = c_ok16;
    vt[0]  = c_qi; vt[1] = c_ref; vt[2] = c_rel;
    vt[4]  = d3d9_GetAdapterCount;
    vt[5]  = d3d9_GetAdapterIdentifier;
    vt[6]  = d3d9_GetAdapterModeCount;
    vt[7]  = d3d9_EnumAdapterModes;
    vt[8]  = d3d9_GetAdapterDisplayMode;
    vt[9]  = c_ok24; /* CheckDeviceType */
    vt[10] = c_ok24; /* CheckDeviceFormat */
    vt[11] = d3d9_CheckDeviceMultiSampleType;
    vt[12] = c_ok20; /* CheckDepthStencilMatch */
    vt[13] = c_ok20; /* CheckDeviceFormatConversion */
    vt[14] = d3d9_GetDeviceCaps;
    vt[15] = d3d9_GetAdapterMonitor;
    vt[16] = d3d9_CreateDevice;
    vt[17] = d3d9_GetAdapterModeCount;    /* GetAdapterModeCountEx (12 bytes) */
    vt[18] = d3d9_EnumAdapterModesEx;     /* EnumAdapterModesEx (20 bytes) */
    vt[19] = d3d9_GetAdapterDisplayModeEx;/* GetAdapterDisplayModeEx (16 bytes) */
    vt[20] = d3d9_CreateDeviceEx;         /* CreateDeviceEx (32 bytes) */
    u32 v = bayo_create_com_vtable(vt, 24, NULL, "IDirect3D9Ex");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    if (ppD3D) M32(ppD3D) = obj;
    fprintf(stderr, "[d3d9] Direct3DCreate9Ex() -> native Metal IDirect3D9Ex\n");
    ret_stdcall(c, 0, 8);
}

static void imp_D3DPERF_BeginEvent(XCtx *c) { ret_stdcall(c, 0, 8); }
static void imp_D3DPERF_EndEvent(XCtx *c)   { ret_stdcall(c, 0, 0); }

extern "C" void bayo_register_d3d9(void) {
    bayo_register_import("d3d9.dll", "Direct3DCreate9Ex", imp_Direct3DCreate9Ex);
    bayo_register_import("d3d9.dll", "D3DPERF_BeginEvent", imp_D3DPERF_BeginEvent);
    bayo_register_import("d3d9.dll", "D3DPERF_EndEvent", imp_D3DPERF_EndEvent);
}
