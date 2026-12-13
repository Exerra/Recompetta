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
#include <mach/mach_time.h>
#include <mutex>
#include <vector>
#include <unordered_map>
#include <string>
#include "bayo_rt.h"
#include "bayo_hrr.h"
#include "bayo_fixes.h"
#include "bayo_overlay.h"
#include "bayo_steam.h"
#ifndef BAYO_RUNTIME_SHADER_INDEX
#include "bayonetta_shaders_index.h"
#endif

struct BayoRuntimeShaderEntry {
    uint64_t    hash;
    int         is_ps;
    std::string fn_name;
    std::string orig_name;
    uint16_t    cube_mask;
};
static std::vector<BayoRuntimeShaderEntry> g_runtime_shader_index;
static bool g_runtime_shader_index_loaded = false;

static void bayo_load_shader_index_tsv(const char *path) {
    if (!path || g_runtime_shader_index_loaded) return;
    FILE *f = fopen(path, "r");
    if (!f) return;
    std::vector<BayoRuntimeShaderEntry> loaded;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#' || line[0] == '\n' || line[0] == '\r') continue;
        unsigned long long h = 0;
        int is_ps = 0;
        char fn[128] = {0}, orig[256] = {0};
        unsigned int cmask = 0;
        if (sscanf(line, "%llx\t%d\t%127[^\t]\t%255[^\t]\t%x", &h, &is_ps, fn, orig, &cmask) == 5) {
            BayoRuntimeShaderEntry e;
            e.hash      = (uint64_t)h;
            e.is_ps     = is_ps;
            e.fn_name   = fn;
            e.orig_name = orig;
            e.cube_mask = (uint16_t)cmask;
            loaded.push_back(std::move(e));
        }
    }
    fclose(f);
    if (!loaded.empty()) {
        g_runtime_shader_index = std::move(loaded);
        g_runtime_shader_index_loaded = true;
        fprintf(stderr, "[d3d9] Loaded %zu shader index entries from %s\n",
                g_runtime_shader_index.size(), path);
    }
}

extern SDL_Window    *g_sdl_window;
extern SDL_MetalView  g_metal_view;
extern int            g_win_width;
extern int            g_win_height;
extern int            g_display_w;
extern int            g_display_h;
extern int            g_display_hz;
extern int            g_display_hz_milli;
extern bool           g_is_fullscreen;
extern bool           g_guest_borderless;
extern bool           g_start_windowed;
extern void           bayo_pump_sdl_events(void);
extern void           bayo_probe_native_display(void);
extern void           bayo_apply_window_mode(bool fullscreen, int req_w, int req_h);

/* Optional hook from icons_override.mm for dynamic Xbox/PS5 controller prompt texture swapping */
extern "C" bool       bayo_icons_has_override_for_hash(id<MTLDevice> dev, uint64_t tex_hash, uint32_t w, uint32_t h);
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
    bool ever_drawn;
    u64 last_lock_frame;
    u32 locks_this_frame;
    u64 lock_gen;
    u64 ring_snap_frame;
    u64 ring_snap_gen;
    id<MTLBuffer> ring_snap_buf;
    u32 ring_snap_off;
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
    uint16_t cube_mask;
    id<MTLFunction> fn;
    const char *debug_name;
    std::vector<u32> bytecode;
    struct DefC { u16 reg; float v[4]; };
    struct DefI { u16 reg; int v[4]; };
    std::vector<DefC> def_c;
    std::vector<DefI> def_i;
    std::vector<std::pair<u16, u32>> def_b;
    u64 last_seen_frame;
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
    bool staging_valid;
    bool locked_readonly;
};

struct D3D9Texture {
    u32 guest_va;
    u32 w, h, levels, fmt, usage;
    u32 rt_scale;
    bool is_cube;
    bool is_dof_rt;
    bool is_shadow_filter_rt;
    uint64_t content_hash;
    uint64_t icon_checked_hash;
    bool has_icon_override;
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
    id<MTLFunction> blit_vs, blit_ps;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> blit_pso_cache;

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
    id<MTLTexture> dummy_cube_tex;
    id<MTLBuffer>  dummy_attr_buf; /* {0,0,0,1} for missing D3D9 vertex attributes */
    id<MTLSamplerState> default_sampler;
    std::unordered_map<uint64_t, id<MTLSamplerState>> sampler_cache;

    /* Per-frame transient upload buffer ring (prevents CPU/GPU overwrite on dynamic VBs) */
    id<MTLBuffer> ring_buf[3];
    u32           ring_off;
    u32           ring_idx;
    u32           bb_req_w, bb_req_h;
    bool          bb_cleared_this_frame;

    u32 rs[256];       /* D3DRENDERSTATE values */
    float clip_plane0[4]; /* SetClipPlane(0), active while D3DRS_CLIPPLANEENABLE (152) bit 0 is set */
    u32 samp[20][16];  /* D3DSAMPLERSTATE values */
    u32 vp_x, vp_y, vp_w, vp_h;
    float vp_minz, vp_maxz;
    u32 sc_l, sc_t, sc_r, sc_b;

    BayoVSConsts vs_consts;
    BayoPSConsts ps_consts;

    /* Per-encoder redundant Metal state cache (eliminates redundant ObjC/memcpy overhead in high-draw cutscenes) */
    id<MTLRenderPipelineState> enc_pso;
    id<MTLDepthStencilState>   enc_dss;
    id<MTLTexture>             enc_frag_tex[16];
    id<MTLSamplerState>        enc_frag_samp[16];
    id<MTLTexture>             enc_vert_tex[4];
    id<MTLSamplerState>        enc_vert_samp[4];
    id<MTLBuffer>              enc_vb[8];
    NSUInteger                 enc_vb_off[8];
    id<MTLSamplerState>        samp_slot_cache[20][2]; /* [slot][force_point] */
    u32                        enc_cull;
    u32                        enc_stencil_ref;
    u64                        enc_bf;
    MTLViewport                enc_vp;
    MTLScissorRect             enc_sc;
    float                      enc_vs_fixup[8]; /* [0..3]=half_px, [4..7]=clip_plane0 */
    float                      enc_depth_bias;
    float                      enc_slope_bias;
    bool                       enc_vp_valid;
    bool                       enc_vs_fixup_valid;
    bool                       enc_depth_bias_valid;
    bool                       enc_sc_valid;
    bool                       enc_dummy_bound;
    bool                       enc_vs_consts_clean;
    bool                       enc_ps_consts_clean;
    D3D9Shader                *enc_vs_consts_shader;
    D3D9Shader                *enc_ps_consts_shader;

    u64                        stat_win_ns;
    u64                        stat_prev_ns;
    u64                        stat_max_ns;
    u64                        stat_frames;

    std::mutex res_mtx;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> pso_cache;
    std::unordered_map<uint64_t, id<MTLDepthStencilState>>   dss_cache;
    std::unordered_map<uint64_t, id<MTLTexture>>             auto_depth_cache;
    std::unordered_map<u32, D3D9Buf*>      bufs;
    std::unordered_map<u32, D3D9VertDecl*> decls;
    std::unordered_map<u32, D3D9Shader*>   shaders;
    std::unordered_map<u32, D3D9Texture*>  textures;
    std::unordered_map<u32, D3D9Surface*>  surfaces;
    std::vector<D3D9Texture*>              scaled_rt_textures;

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
        case 5:  return MTLVertexFormatUChar4Normalized;      /* UBYTE4 -> scaled by 255 in VS (valid float4 format!) */
        case 6:  return MTLVertexFormatShort2;
        case 7:  return MTLVertexFormatShort4;
        case 8:  return MTLVertexFormatUChar4Normalized;      /* UBYTE4N */
        case 9:  return MTLVertexFormatShort2Normalized;
        case 10: return MTLVertexFormatShort4Normalized;
        case 11: return MTLVertexFormatUShort2Normalized;
        case 12: return MTLVertexFormatUShort4Normalized;
        case 13: return MTLVertexFormatUInt1010102Normalized; /* UDEC3 */
        case 14: return MTLVertexFormatInt1010102Normalized;  /* DEC3N */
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

static void dev_resize_default_depth(D3D9Device *d, u32 w, u32 h) {
    if (!d || !d->default_depth || !w || !h) return;
    if (d->default_depth->mtl && d->default_depth->mtl.width == w && d->default_depth->mtl.height == h) return;
    MTLTextureDescriptor *dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                   width:(NSUInteger)w
                                                                                  height:(NSUInteger)h mipmapped:NO];
    dtd.storageMode = MTLStorageModePrivate;
    dtd.usage = MTLTextureUsageRenderTarget;
    d->default_depth->mtl = [d->dev newTextureWithDescriptor:dtd];
    d->default_depth->w = w;
    d->default_depth->h = h;
}

static void dev_backbuffer_fit(D3D9Device *d, u32 rt_w, u32 rt_h, double *out_s, double *out_ox, double *out_oy) {
    double s = 1.0, ox = 0.0, oy = 0.0;
    if (d && d->bb_req_w && d->bb_req_h && rt_w && rt_h) {
        double sx = (double)rt_w / (double)d->bb_req_w;
        double sy = (double)rt_h / (double)d->bb_req_h;
        s = (sx < sy) ? sx : sy;
        ox = ((double)rt_w - (double)d->bb_req_w * s) * 0.5;
        oy = ((double)rt_h - (double)d->bb_req_h * s) * 0.5;
    }
    *out_s = s; *out_ox = ox; *out_oy = oy;
}

static void dev_ensure_cmd(D3D9Device *d) {
    if (!d->cur_cmd) {
        d->cur_cmd = [d->queue commandBuffer];
    }
    if (!d->cur_drawable && d->layer) {
        if (g_sdl_window) {
            int pw = 0, ph = 0;
            SDL_GetWindowSizeInPixels(g_sdl_window, &pw, &ph);
            if (pw > 0 && ph > 0) {
                g_win_width = pw; g_win_height = ph;
                if (d->layer.drawableSize.width != (CGFloat)pw || d->layer.drawableSize.height != (CGFloat)ph) {
                    d->layer.drawableSize = CGSizeMake((CGFloat)pw, (CGFloat)ph);
                }
            }
        }
        d->cur_drawable = [d->layer nextDrawable];
        if (d->cur_drawable) {
            d->backbuffer->mtl = d->cur_drawable.texture;
            d->backbuffer->w = (u32)d->cur_drawable.texture.width;
            d->backbuffer->h = (u32)d->cur_drawable.texture.height;
            dev_resize_default_depth(d, d->backbuffer->w, d->backbuffer->h);
        }
    }
}

static void dev_ensure_encoder(D3D9Device *d) {
    dev_ensure_cmd(d);
    if (d->cur_enc && !d->pass_dirty) return;
    dev_end_encoder(d);

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> rt0_tex = nil;
    bool hitting_bb = false;
    for (int i = 0; i < 4; i++) {
        D3D9Surface *rt = d->cur_rt[i];
        if (!rt || !rt->mtl) continue;
        if (i == 0) { rt0_tex = rt->mtl; hitting_bb = rt->is_backbuffer; }
        rpd.colorAttachments[i].texture = rt->mtl;
        rpd.colorAttachments[i].level   = rt->level;
        rpd.colorAttachments[i].slice   = rt->slice;
        bool force_bb_black = (i == 0 && rt->is_backbuffer && !d->bb_cleared_this_frame && !d->clear_color_pending);
        rpd.colorAttachments[i].loadAction = (d->clear_color_pending || force_bb_black) ? MTLLoadActionClear : MTLLoadActionLoad;
        rpd.colorAttachments[i].clearColor = force_bb_black ? MTLClearColorMake(0.0, 0.0, 0.0, 1.0) : d->clear_color;
        rpd.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    if (hitting_bb) d->bb_cleared_this_frame = true;
    if (d->cur_ds && d->cur_ds->mtl) {
        if (d->cur_ds == d->default_depth && rt0_tex) {
            dev_resize_default_depth(d, (u32)rt0_tex.width, (u32)rt0_tex.height);
        }
        id<MTLTexture> depth_tex = d->cur_ds->mtl;
        if (rt0_tex && (depth_tex.width != rt0_tex.width || depth_tex.height != rt0_tex.height)) {
            /* D3D9 requires the depth-stencil surface to match the render target.
             * Bayonetta binds a full-screen depth to smaller targets; use a
             * matching internal depth buffer so occlusion is correct. */
            uint64_t k = ((uint64_t)rt0_tex.width << 32) | (uint64_t)rt0_tex.height;
            k ^= (uint64_t)depth_tex.pixelFormat * 0x9E3779B97F4A7C15ull;
            auto it = d->auto_depth_cache.find(k);
            if (it == d->auto_depth_cache.end()) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth_tex.pixelFormat
                                                                                            width:rt0_tex.width height:rt0_tex.height mipmapped:NO];
                td.storageMode = MTLStorageModePrivate;
                td.usage = MTLTextureUsageRenderTarget;
                id<MTLTexture> t = [d->dev newTextureWithDescriptor:td];
                it = d->auto_depth_cache.emplace(k, t).first;
                fprintf(stderr, "[d3d9] auto depth %ux%u (fmt=%lu) for mismatched render target\n",
                        (unsigned)t.width, (unsigned)t.height, (unsigned long)t.pixelFormat);
            }
            depth_tex = it->second;
        }
        rpd.depthAttachment.texture = depth_tex;
        rpd.depthAttachment.loadAction = d->clear_depth_pending ? MTLLoadActionClear : MTLLoadActionLoad;
        rpd.depthAttachment.clearDepth = d->clear_depth;
        rpd.depthAttachment.storeAction = MTLStoreActionStore;
        if (depth_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            rpd.stencilAttachment.texture = depth_tex;
            rpd.stencilAttachment.loadAction = d->clear_stencil_pending ? MTLLoadActionClear : MTLLoadActionLoad;
            rpd.stencilAttachment.clearStencil = d->clear_stencil;
            rpd.stencilAttachment.storeAction = MTLStoreActionStore;
        }
    }
    d->clear_color_pending = d->clear_depth_pending = d->clear_stencil_pending = false;
    d->pass_dirty = false;

    if (!rpd.colorAttachments[0].texture && !rpd.depthAttachment.texture) return;
    d->cur_enc = [d->cur_cmd renderCommandEncoderWithDescriptor:rpd];
    /* Reset per-encoder Metal state cache for the new render pass */
    d->enc_pso = nil;
    d->enc_dss = nil;
    for (int i = 0; i < 16; i++) { d->enc_frag_tex[i] = nil; d->enc_frag_samp[i] = nil; }
    for (int i = 0; i < 4;  i++) { d->enc_vert_tex[i] = nil; d->enc_vert_samp[i] = nil; }
    for (int i = 0; i < 8;  i++) { d->enc_vb[i] = nil; d->enc_vb_off[i] = (NSUInteger)-1; }
    d->enc_cull = 0xFFu;
    d->enc_stencil_ref = 0xFFFFFFFFu;
    d->enc_bf = 0x100000000ull;
    d->enc_vp_valid = false;
    d->enc_vs_fixup_valid = false;
    d->enc_depth_bias_valid = false;
    d->enc_sc_valid = false;
    d->enc_dummy_bound = false;
    d->enc_vs_consts_clean = false;
    d->enc_ps_consts_clean = false;
    d->enc_vs_consts_shader = NULL;
    d->enc_ps_consts_shader = NULL;
    [d->cur_enc setFrontFacingWinding:MTLWindingClockwise];
}

static bool force_opaque(D3D9Device *d);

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
    uint64_t blend_key = ((d->rs[27] && !force_opaque(d)) ? 1ull : 0ull)
                       | ((uint64_t)(d->rs[19] & 0x1Fu) << 1)
                       | ((uint64_t)(d->rs[20] & 0x1Fu) << 6)
                       | ((uint64_t)(d->rs[171] & 0xFu) << 11)
                       | ((uint64_t)(d->rs[168] & 0xFu) << 15)
                       | ((uint64_t)(d->rs[190] & 0xFu) << 19)
                       | ((uint64_t)(d->rs[191] & 0xFu) << 23)
                       | ((uint64_t)(d->rs[192] & 0xFu) << 27);
    if (d->rs[206]) {
        blend_key |= (1ull << 31)
                   | ((uint64_t)(d->rs[207] & 0x1Fu) << 32)
                   | ((uint64_t)(d->rs[208] & 0x1Fu) << 37)
                   | ((uint64_t)(d->rs[209] & 0xFu)  << 42);
    }
    key = (key * 0x100000001b3ull) ^ blend_key;
    for (int s = 0; s < 4; s++) key = (key * 31ull) ^ (uint64_t)d->cur_vb_stride[s];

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
        if (d->rs[27] && !force_opaque(d)) { /* D3DRS_ALPHABLENDENABLE */
            pd.colorAttachments[i].blendingEnabled = YES;
            pd.colorAttachments[i].sourceRGBBlendFactor = d3d9_blend_to_mtl(d->rs[19]);
            pd.colorAttachments[i].destinationRGBBlendFactor = d3d9_blend_to_mtl(d->rs[20]);
            pd.colorAttachments[i].rgbBlendOperation = d3d9_blendop_to_mtl(d->rs[171]);
            pd.colorAttachments[i].sourceAlphaBlendFactor = d->rs[206] ? d3d9_blend_to_mtl(d->rs[207]) : pd.colorAttachments[i].sourceRGBBlendFactor;
            pd.colorAttachments[i].destinationAlphaBlendFactor = d->rs[206] ? d3d9_blend_to_mtl(d->rs[208]) : pd.colorAttachments[i].destinationRGBBlendFactor;
            pd.colorAttachments[i].alphaBlendOperation = d->rs[206] ? d3d9_blendop_to_mtl(d->rs[209]) : pd.colorAttachments[i].rgbBlendOperation;
        }
        u32 cw = (i == 0) ? d->rs[168] : d->rs[189 + i]; /* 190, 191, 192 */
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

static bool mtl_fmt_is_32f(MTLPixelFormat pf) {
    return pf == MTLPixelFormatR32Float || pf == MTLPixelFormatRG32Float || pf == MTLPixelFormatRGBA32Float;
}

static id<MTLSamplerState> dev_get_sampler(D3D9Device *d, int stage, id<MTLTexture> tex) {
    /* Apple Silicon Metal cannot linearly filter 32-bit float textures (R32F/RG32F/RGBA32F). */
    int fp = (tex && mtl_fmt_is_32f(tex.pixelFormat)) ? 1 : 0;
    if (d->samp_slot_cache[stage][fp]) return d->samp_slot_cache[stage][fp];
    u32 u = d->samp[stage][1]; /* D3DSAMP_ADDRESSU */
    u32 v = d->samp[stage][2]; /* D3DSAMP_ADDRESSV */
    u32 w = d->samp[stage][3]; /* D3DSAMP_ADDRESSW */
    u32 mag = d->samp[stage][5]; /* MAGFILTER */
    u32 min = d->samp[stage][6]; /* MINFILTER */
    u32 mip = d->samp[stage][7]; /* MIPFILTER */
    u32 aniso = d->samp[stage][10]; /* MAXANISOTROPY */
    bool force_point = (fp != 0);
    bool mag_lin = !force_point && (mag >= 2);
    bool min_lin = !force_point && (min >= 2);
    u32 mip_mode = (mip == 0) ? 0u : ((force_point || mip == 1) ? 1u : 2u);
    u32 max_aniso = (!force_point && aniso > 1 && aniso <= 16) ? aniso : 1u;
    uint64_t key = (u & 7) | ((v & 7) << 3) | ((w & 7) << 6)
                 | ((uint64_t)(mag_lin ? 1 : 0) << 9)
                 | ((uint64_t)(min_lin ? 1 : 0) << 10)
                 | ((uint64_t)(mip_mode & 3) << 11)
                 | ((uint64_t)(max_aniso & 31) << 13);
    auto it = d->sampler_cache.find(key);
    if (it != d->sampler_cache.end()) {
        d->samp_slot_cache[stage][fp] = it->second;
        return it->second;
    }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = d3d9_addr_to_mtl(u);
    sd.tAddressMode = d3d9_addr_to_mtl(v);
    sd.rAddressMode = d3d9_addr_to_mtl(w);
    sd.magFilter = mag_lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.minFilter = min_lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.mipFilter = (mip_mode == 0) ? MTLSamplerMipFilterNotMipmapped
                 : (mip_mode == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear);
    sd.maxAnisotropy = max_aniso;
    id<MTLSamplerState> ss = [d->dev newSamplerStateWithDescriptor:sd];
    d->sampler_cache[key] = ss;
    d->samp_slot_cache[stage][fp] = ss;
    return ss;
}

static volatile int g_dump_next_frame = 0;
static uint64_t g_dump_target_frame = UINT64_MAX;

extern "C" void bayo_d3d9_request_frame_dump(void) {
    g_dump_next_frame = 1;
    fprintf(stderr, "[d3d9] F9 pressed: capturing next full frame draw log + screenshot...\n");
}

static bool trace_this_frame(D3D9Device *d) {
    static u64 want[32];
    static int nwant = -1;
    if (nwant < 0) {
        nwant = 0;
        const char *e = getenv("BAYO_TRACE_FRAME");
        if (e) {
            char buf[256];
            snprintf(buf, sizeof(buf), "%s", e);
            for (char *tok = strtok(buf, ","); tok && nwant < 32; tok = strtok(NULL, ","))
                want[nwant++] = (u64)strtoll(tok, NULL, 0);
        }
    }
    if (d->frame_count == g_dump_target_frame) return true;
    for (int i = 0; i < nwant; i++) if (want[i] == d->frame_count) return true;
    return false;
}

/* --- Effect isolation for debugging -------------------------------------
 * F7 cycles through every vertex shader drawn in the last frame (in draw
 * order) and hides its draws, so a visual glitch can be attributed to one
 * shader by elimination. */
static std::mutex g_esp_mtx;
static std::vector<std::string> g_frame_vs;       /* unique VS names, current frame */
static std::vector<std::string> g_last_frame_vs;  /* snapshot from the last presented frame */
static std::string g_hide_name;

static void register_esp_shader(D3D9Device *d) {
    if (!d->cur_vs || !d->cur_vs->debug_name) return;
    /* Fast path: O(1) lock-free check once a VS has already been recorded this frame */
    if (d->cur_vs->last_seen_frame == d->frame_count + 1ull) return;
    d->cur_vs->last_seen_frame = d->frame_count + 1ull;
    std::lock_guard<std::mutex> lk(g_esp_mtx);
    for (auto &s : g_frame_vs) if (s == d->cur_vs->debug_name) return;
    g_frame_vs.push_back(d->cur_vs->debug_name);
}

static void snapshot_frame_shaders(void) {
    std::lock_guard<std::mutex> lk(g_esp_mtx);
    if (!g_frame_vs.empty()) g_last_frame_vs = g_frame_vs;
    g_frame_vs.clear();
}

extern "C" void bayo_d3d9_cycle_hide_shader(void) {
    std::lock_guard<std::mutex> lk(g_esp_mtx);
    if (g_last_frame_vs.empty()) { fprintf(stderr, "[hide] no shaders seen yet\n"); return; }
    static int idx = -1;
    idx = (idx + 1) % (int)g_last_frame_vs.size();
    g_hide_name = g_last_frame_vs[idx];
    fprintf(stderr, "[hide] hiding shader %d/%d: %s\n", idx + 1, (int)g_last_frame_vs.size(), g_hide_name.c_str());
}

extern "C" const char *bayo_d3d9_hidden_shader(void) {
    return g_hide_name.empty() ? "" : g_hide_name.c_str();
}

static int g_force_white = 0;
static int g_force_ndc = 0;
static int g_force_opaque = 0;

static bool draw_hidden(D3D9Device *d) {
    if (d->cur_rt[0] && d->cur_rt[0]->parent && d->cur_rt[0]->parent->is_dof_rt && bayo_fixes_is_dof_disabled()) {
        return true;
    }
    if (g_hide_name.empty() || !d->cur_vs || !d->cur_vs->debug_name) return false;
    if (g_force_white || g_force_ndc || g_force_opaque) return false;   /* debug modes draw it instead of hiding */
    return g_hide_name == d->cur_vs->debug_name;
}

/* F5: draw the selected effect shader with a plain white texture instead of
 * hiding it, so its actual quad geometry is visible. */
extern "C" void bayo_d3d9_toggle_force_white(void) {
    g_force_white = !g_force_white;
    fprintf(stderr, "[hide] force white texture %s\n", g_force_white ? "ON" : "OFF");
}
extern "C" int bayo_d3d9_force_white(void) { return g_force_white; }
static bool force_white(D3D9Device *d) {
    if (!g_force_white || g_hide_name.empty() || !d->cur_vs || !d->cur_vs->debug_name) return false;
    return g_hide_name == d->cur_vs->debug_name;
}

/* F4: force c24..27 to a plain [0,1]->NDC transform for the selected shader,
 * to test whether its clip matrix is the source of stretched geometry. */
extern "C" void bayo_d3d9_toggle_force_ndc(void) {
    g_force_ndc = !g_force_ndc;
    fprintf(stderr, "[hide] force NDC matrix %s\n", g_force_ndc ? "ON" : "OFF");
}
extern "C" int bayo_d3d9_force_ndc(void) { return g_force_ndc; }
static bool force_ndc(D3D9Device *d) {
    if (!g_force_ndc || g_hide_name.empty() || !d->cur_vs || !d->cur_vs->debug_name) return false;
    return g_hide_name == d->cur_vs->debug_name;
}

/* F3: force the selected effect shader to render opaque (blending off), to
 * test whether a ghosted/transparent look comes from alpha blending. */
extern "C" void bayo_d3d9_toggle_force_opaque(void) {
    g_force_opaque = !g_force_opaque;
    fprintf(stderr, "[hide] force opaque %s\n", g_force_opaque ? "ON" : "OFF");
}
extern "C" int bayo_d3d9_force_opaque(void) { return g_force_opaque; }
static bool force_opaque(D3D9Device *d) {
    if (!g_force_opaque || g_hide_name.empty() || !d->cur_vs || !d->cur_vs->debug_name) return false;
    return g_hide_name == d->cur_vs->debug_name;
}

static void dump_texture_raw(D3D9Device *d, id<MTLTexture> tex, const char *path);

static void dev_bind_draw_state(D3D9Device *d, u32 num_streams_used) {
    register_esp_shader(d);
    if (trace_this_frame(d)) {
        const char *vs_nm = d->cur_vs && d->cur_vs->debug_name ? d->cur_vs->debug_name : "FALLBACK";
        const char *ps_nm = d->cur_ps && d->cur_ps->debug_name ? d->cur_ps->debug_name : "FALLBACK";
        fprintf(stderr, "  [draw] RT0=%p(%ux%u bb=%d) DS=%p(%ux%u) VS=%s(0x%016llx) PS=%s(0x%016llx) BL=(en=%u %u/%u op=%u bf=0x%08x) Z=(en=%u wr=%u fn=%u at=%u) VP=(%u,%u,%u,%u) T0=%p(%ux%u fmt=0x%x)\n",
                d->cur_rt[0], d->cur_rt[0] ? d->cur_rt[0]->w : 0, d->cur_rt[0] ? d->cur_rt[0]->h : 0,
                d->cur_rt[0] ? (int)d->cur_rt[0]->is_backbuffer : 0,
                d->cur_ds, d->cur_ds ? d->cur_ds->w : 0, d->cur_ds ? d->cur_ds->h : 0,
                vs_nm, (unsigned long long)(d->cur_vs ? d->cur_vs->hash : 0),
                ps_nm, (unsigned long long)(d->cur_ps ? d->cur_ps->hash : 0),
                d->rs[27], d->rs[19], d->rs[20], d->rs[171], d->rs[193],
                d->rs[7], d->rs[14], d->rs[23], d->rs[15],
                d->vp_x, d->vp_y, d->vp_w, d->vp_h,
                d->cur_tex[0], d->cur_tex[0] ? d->cur_tex[0]->w : 0, d->cur_tex[0] ? d->cur_tex[0]->h : 0,
                d->cur_tex[0] ? d->cur_tex[0]->fmt : 0);
        if (d->cur_tex[0] && d->cur_tex[0]->mtl && getenv("BAYO_DUMP_TEX")) {
            static std::unordered_map<u32, bool> dumped;
            static uint64_t dumped_frame = UINT64_MAX;
            if (dumped_frame != d->frame_count) { dumped.clear(); dumped_frame = d->frame_count; }
            u32 gv = d->cur_tex[0]->guest_va;
            if (!dumped.count(gv)) {
                dumped[gv] = true;
                [[NSFileManager defaultManager] createDirectoryAtPath:@"/tmp/bayo_f9_tex"
                                          withIntermediateDirectories:YES attributes:nil error:nil];
                char path[128];
                snprintf(path, sizeof(path), "/tmp/bayo_f9_tex/%08x.raw", gv);
                dump_texture_raw(d, d->cur_tex[0]->mtl, path);
            }
        }
    }
    dev_ensure_encoder(d);
    if (!d->cur_enc) return;

    id<MTLRenderPipelineState> pso = dev_get_pso(d);
    if (!pso) return;
    if (pso != d->enc_pso) {
        [d->cur_enc setRenderPipelineState:pso];
        d->enc_pso = pso;
    }
    id<MTLDepthStencilState> dss = dev_get_dss(d);
    if (dss != d->enc_dss) {
        [d->cur_enc setDepthStencilState:dss];
        d->enc_dss = dss;
    }
    if (d->rs[52]) {
        u32 sref = d->rs[57] & 0xFFu;
        if (sref != d->enc_stencil_ref) {
            [d->cur_enc setStencilReferenceValue:sref];
            d->enc_stencil_ref = sref;
        }
    }
    if (d->rs[27]) {
        u32 bf = d->rs[193]; /* D3DRS_BLENDFACTOR (D3DCOLOR ARGB) */
        if ((u64)bf != d->enc_bf) {
            [d->cur_enc setBlendColorRed:((bf >> 16) & 0xFFu) / 255.0f
                                   green:((bf >> 8)  & 0xFFu) / 255.0f
                                    blue:(bf & 0xFFu) / 255.0f
                                   alpha:((bf >> 24) & 0xFFu) / 255.0f];
            d->enc_bf = (u64)bf;
        }
    }

    /* Cull mode (D3DRS_CULLMODE = 22: 1=NONE, 2=CW, 3=CCW) */
    MTLCullMode cull = MTLCullModeNone;
    if (d->rs[22] == 2) cull = MTLCullModeFront;
    else if (d->rs[22] == 3) cull = MTLCullModeBack;
    if ((u32)cull != d->enc_cull) {
        [d->cur_enc setCullMode:cull];
        d->enc_cull = (u32)cull;
    }

    /* Depth bias (D3DRS_DEPTHBIAS = 195, D3DRS_SLOPESCALEDEPTHBIAS = 175).
     * D3D9's DEPTHBIAS is in depth units, whereas Metal's setDepthBias expects multiples of
     * the depth format's minimum resolvable difference r (2^-23 for Depth32Float, 2^-16 for Depth16Unorm). */
    float db_raw = 0.0f, sb_raw = 0.0f;
    memcpy(&db_raw, &d->rs[195], 4);
    memcpy(&sb_raw, &d->rs[175], 4);
    float bias_scale = 8388608.0f; /* 2^23 for Depth32Float / Depth32Float_Stencil8 */
    if (d->cur_ds && d->cur_ds->mtl) {
        MTLPixelFormat dfmt = d->cur_ds->mtl.pixelFormat;
        if (dfmt == MTLPixelFormatDepth16Unorm) bias_scale = 65536.0f;
        else if (dfmt == MTLPixelFormatDepth24Unorm_Stencil8) bias_scale = 16777216.0f;
    }
    float db_scaled = db_raw * bias_scale;
    if (!d->enc_depth_bias_valid || db_scaled != d->enc_depth_bias || sb_raw != d->enc_slope_bias) {
        [d->cur_enc setDepthBias:db_scaled slopeScale:sb_raw clamp:0.0f];
        d->enc_depth_bias = db_scaled;
        d->enc_slope_bias = sb_raw;
        d->enc_depth_bias_valid = true;
    }

    /* Viewport (aspect-ratio preserving letterbox/pillarbox fit when backbuffer != drawable) */
    double sx = 1.0, sy = 1.0, ox = 0.0, oy = 0.0;
    u32 rt_w = d->cur_rt[0] && d->cur_rt[0]->mtl ? (u32)d->cur_rt[0]->mtl.width : (u32)g_win_width;
    u32 rt_h = d->cur_rt[0] && d->cur_rt[0]->mtl ? (u32)d->cur_rt[0]->mtl.height : (u32)g_win_height;
    if (d->cur_rt[0] && d->cur_rt[0]->is_backbuffer && d->bb_req_w && d->bb_req_h) {
        double s = 1.0;
        dev_backbuffer_fit(d, rt_w, rt_h, &s, &ox, &oy);
        sx = sy = s;
    } else if (d->cur_rt[0] && d->cur_rt[0]->parent && d->cur_rt[0]->parent->rt_scale > 1) {
        sx = sy = (double)d->cur_rt[0]->parent->rt_scale;
    }
    MTLViewport vp = {
        ox + (double)d->vp_x * sx, oy + (double)d->vp_y * sy,
        (double)(d->vp_w ? d->vp_w : (d->bb_req_w ? d->bb_req_w : rt_w)) * sx,
        (double)(d->vp_h ? d->vp_h : (d->bb_req_h ? d->bb_req_h : rt_h)) * sy,
        (double)d->vp_minz, (double)d->vp_maxz
    };
    if (vp.width <= 0) vp.width = rt_w;
    if (vp.height <= 0) vp.height = rt_h;
    if (!d->enc_vp_valid || memcmp(&vp, &d->enc_vp, sizeof(vp)) != 0) {
        [d->cur_enc setViewport:vp];
        d->enc_vp = vp;
        d->enc_vp_valid = true;
    }
    /* D3D9 pixel centers are at integers (0..W-1); Metal's are at half-integers (0.5..W-0.5).
     * Shifting clip-space XY by (+0.999/vp.w, -0.999/vp.h) * w aligns D3D9-offset quads (such as
     * 32x32 environment lighting cubemaps using -1.03125..+0.96875) so column W-1 & row H-1 are
     * covered instead of staying black, while keeping un-offset [-1, 1] quads safe from float
     * rounding dropping column 0 / row 0 under Metal's top-left fill rule.
     * Pack D3D9 user clip plane 0 (SetClipPlane + D3DRS_CLIPPLANEENABLE bit 0) alongside it. */
    float vs_fixup[8] = {
        vp.width  > 0.0 ? ( 0.999f / (float)vp.width)  : 0.0f,
        vp.height > 0.0 ? (-0.999f / (float)vp.height) : 0.0f,
        0.0f, 0.0f,
        0.0f, 0.0f, 0.0f, 0.0f
    };
    if (d->rs[152] & 1u) {
        memcpy(&vs_fixup[4], d->clip_plane0, sizeof(d->clip_plane0));
    }
    if (!d->enc_vs_fixup_valid || memcmp(vs_fixup, d->enc_vs_fixup, sizeof(vs_fixup)) != 0) {
        [d->cur_enc setVertexBytes:vs_fixup length:sizeof(vs_fixup) atIndex:13];
        memcpy(d->enc_vs_fixup, vs_fixup, sizeof(vs_fixup));
        d->enc_vs_fixup_valid = true;
    }

    /* Scissor rect (D3DRS_SCISSORTESTENABLE = 174) */
    MTLScissorRect sc;
    if (d->rs[174] && d->sc_r > d->sc_l && d->sc_b > d->sc_t) {
        NSUInteger sl = (NSUInteger)std::max(0.0, ox + (double)d->sc_l * sx);
        NSUInteger st = (NSUInteger)std::max(0.0, oy + (double)d->sc_t * sy);
        NSUInteger sr = (NSUInteger)std::max(0.0, ox + (double)d->sc_r * sx);
        NSUInteger sb = (NSUInteger)std::max(0.0, oy + (double)d->sc_b * sy);
        if (sl >= rt_w) sl = rt_w - 1;
        if (st >= rt_h) st = rt_h - 1;
        if (sr > rt_w) sr = rt_w;
        if (sb > rt_h) sb = rt_h;
        sc = { sl, st, sr > sl ? (sr - sl) : 1, sb > st ? (sb - st) : 1 };
    } else {
        sc = { 0, 0, rt_w, rt_h };
    }
    if (!d->enc_sc_valid || memcmp(&sc, &d->enc_sc, sizeof(sc)) != 0) {
        [d->cur_enc setScissorRect:sc];
        d->enc_sc = sc;
        d->enc_sc_valid = true;
    }

    /* Bind vertex buffers (snapshot dynamic/re-locked buffers into triple-buffered ring, cached per lock_gen!) */
    for (u32 s = 0; s < num_streams_used && s < 8; s++) {
        D3D9Buf *vb = d->cur_vb[s];
        if (vb && vb->mtl) {
            vb->ever_drawn = true;
            id<MTLBuffer> bind_buf = nil;
            NSUInteger bind_off = 0;
            if ((vb->is_dynamic || (vb->last_lock_frame == d->frame_count && vb->locks_this_frame > 1)) && vb->staging_va && vb->size) {
                if (vb->ring_snap_frame != d->frame_count || vb->ring_snap_gen != vb->lock_gen || !vb->ring_snap_buf) {
                    u32 roff = 0;
                    vb->ring_snap_buf = dev_ring_alloc(d, gptr(vb->staging_va), vb->size, &roff);
                    vb->ring_snap_off = roff;
                    vb->ring_snap_frame = d->frame_count;
                    vb->ring_snap_gen = vb->lock_gen;
                }
                bind_buf = vb->ring_snap_buf;
                bind_off = vb->ring_snap_off + d->cur_vb_off[s];
            } else {
                if (vb->dirty && vb->staging_va) {
                    memcpy([vb->mtl contents], gptr(vb->staging_va), vb->size);
                    vb->dirty = false;
                }
                bind_buf = vb->mtl;
                bind_off = d->cur_vb_off[s];
            }
            if (bind_buf != d->enc_vb[s] || bind_off != d->enc_vb_off[s]) {
                [d->cur_enc setVertexBuffer:bind_buf offset:bind_off atIndex:s];
                d->enc_vb[s] = bind_buf;
                d->enc_vb_off[s] = bind_off;
            }
        }
    }
    /* Dummy constant buffer at index 14 for any missing D3D9 vertex attributes */
    if (!d->enc_dummy_bound) {
        [d->cur_enc setVertexBuffer:d->dummy_attr_buf offset:0 atIndex:14];
        d->enc_dummy_bound = true;
    }

    /* Bind constant buffers (skip redundant 4 KB uploads when unchanged within the same pass,
     * including for shaders that carry DEF/DEFI/DEFB constants).
     * IMPORTANT: Never mutate d->vs_consts / d->ps_consts in-place! */
    bool ndc_ovr = force_ndc(d);
    if (!d->cur_vs || ndc_ovr || !d->enc_vs_consts_clean || d->enc_vs_consts_shader != d->cur_vs) {
        bool vs_has_def = d->cur_vs && (!d->cur_vs->def_c.empty() || !d->cur_vs->def_i.empty() || !d->cur_vs->def_b.empty());
        if (!d->cur_vs || vs_has_def || ndc_ovr) {
            BayoVSConsts vc = d->vs_consts;
            if (!d->cur_vs) {
                D3D9VertDecl *active_vd = d->cur_vdecl ? d->cur_vdecl : (d->cur_fvf ? &d->fvf_vdecl : NULL);
                bool is_rhw = false;
                if (active_vd) {
                    for (int i = 0; i < active_vd->count; i++) {
                        if (active_vd->elems[i].usage == 9) is_rhw = true;
                    }
                }
                float lw = (float)(d->vp_w ? d->vp_w : (d->bb_req_w ? d->bb_req_w : rt_w));
                float lh = (float)(d->vp_h ? d->vp_h : (d->bb_req_h ? d->bb_req_h : rt_h));
                vc.c[255][0] = is_rhw ? 1.0f : 0.0f;
                vc.c[255][1] = lw > 0 ? 2.0f / lw : 0.0f;
                vc.c[255][2] = lh > 0 ? 2.0f / lh : 0.0f;
                vc.c[255][3] = 0.0f;
            } else {
                for (auto &dc : d->cur_vs->def_c) if (dc.reg < 256) memcpy(vc.c[dc.reg], dc.v, 16);
                for (auto &di : d->cur_vs->def_i) if (di.reg < 16) memcpy(vc.ci[di.reg], di.v, 16);
                for (auto &db : d->cur_vs->def_b) if (db.first < 16) vc.cb[db.first] = (int)db.second;
                if (ndc_ovr) {
                    vc.c[24][0]=2.0f; vc.c[24][1]=0.0f; vc.c[24][2]=0.0f; vc.c[24][3]=-1.0f;
                    vc.c[25][0]=0.0f; vc.c[25][1]=-2.0f; vc.c[25][2]=0.0f; vc.c[25][3]=1.0f;
                    vc.c[26][0]=0.0f; vc.c[26][1]=0.0f; vc.c[26][2]=0.0f; vc.c[26][3]=0.0f;
                    vc.c[27][0]=0.0f; vc.c[27][1]=0.0f; vc.c[27][2]=0.0f; vc.c[27][3]=1.0f;
                }
            }
            [d->cur_enc setVertexBytes:&vc length:sizeof(vc) atIndex:15];
        } else {
            [d->cur_enc setVertexBytes:&d->vs_consts length:sizeof(d->vs_consts) atIndex:15];
        }
        d->enc_vs_consts_clean = (d->cur_vs != NULL && !ndc_ovr);
        d->enc_vs_consts_shader = d->cur_vs;
    }

    if (!d->cur_ps || !d->enc_ps_consts_clean || d->enc_ps_consts_shader != d->cur_ps) {
        bool ps_has_def = d->cur_ps && (!d->cur_ps->def_c.empty() || !d->cur_ps->def_i.empty() || !d->cur_ps->def_b.empty());
        /* Bayonetta passes the render size in PS c194 and steps DoF/blur/shadow-filter taps by
         * N / c194 (tuned for 720p). Report the 720p-equivalent size above 720p so blur width and
         * soft shadows stay proportional at Retina / 4K resolutions. */
        const u32 ref_w = d->bb_req_w ? d->bb_req_w : (u32)g_win_width;
        const u32 ref_h = d->bb_req_h ? d->bb_req_h : (u32)g_win_height;
        const float sw = d->ps_consts.c[194][0], sh = d->ps_consts.c[194][1];
        const bool fix_c194 = (d->cur_ps != NULL && sh > 720.0f && sw == (float)ref_w && sh == (float)ref_h);
        if (!d->cur_ps || ps_has_def) {
            BayoPSConsts pc = d->ps_consts;
            if (!d->cur_ps) {
                D3D9VertDecl *active_vd = d->cur_vdecl ? d->cur_vdecl : (d->cur_fvf ? &d->fvf_vdecl : NULL);
                bool has_col = false;
                if (active_vd) {
                    for (int i = 0; i < active_vd->count; i++) {
                        if (active_vd->elems[i].usage == 10) has_col = true;
                    }
                }
                pc.c[223][0] = (d->cur_tex[0] && d->cur_tex[0]->mtl) ? 1.0f : 0.0f;
                pc.c[223][1] = has_col ? 1.0f : 0.0f;
                pc.c[223][2] = 0.0f;
                pc.c[223][3] = 0.0f;
            } else {
                for (auto &dc : d->cur_ps->def_c) if (dc.reg < 224) memcpy(pc.c[dc.reg], dc.v, 16);
                for (auto &di : d->cur_ps->def_i) if (di.reg < 16) memcpy(pc.ci[di.reg], di.v, 16);
                for (auto &db : d->cur_ps->def_b) if (db.first < 16) pc.cb[db.first] = (int)db.second;
                if (fix_c194) { pc.c[194][0] = sw * 720.0f / sh; pc.c[194][1] = 720.0f; }
            }
            [d->cur_enc setFragmentBytes:&pc length:sizeof(pc) atIndex:15];
        } else {
            if (fix_c194) { d->ps_consts.c[194][0] = sw * 720.0f / sh; d->ps_consts.c[194][1] = 720.0f; }
            [d->cur_enc setFragmentBytes:&d->ps_consts length:sizeof(d->ps_consts) atIndex:15];
            if (fix_c194) { d->ps_consts.c[194][0] = sw; d->ps_consts.c[194][1] = sh; }
        }
        d->enc_ps_consts_clean = (d->cur_ps != NULL);
        d->enc_ps_consts_shader = d->cur_ps;
    }

    /* Bind fragment textures & samplers (0..15) — skip unchanged slots & skip icon mutex for non-icon textures */
    uint16_t cmask = d->cur_ps ? d->cur_ps->cube_mask : 0u;
    bool white = force_white(d);
    for (int i = 0; i < 16; i++) {
        bool want_cube = ((cmask >> i) & 1u) != 0;
        id<MTLTexture> t = want_cube ? d->dummy_cube_tex : d->dummy_white_tex;
        D3D9Texture *dt = d->cur_tex[i];
        if (!white && dt && dt->mtl) {
            bool is_cube = (dt->mtl.textureType == MTLTextureTypeCube);
            if (is_cube == want_cube) {
                t = dt->mtl;
                if (dt->content_hash) {
                    if (dt->icon_checked_hash != dt->content_hash) {
                        dt->icon_checked_hash = dt->content_hash;
                        dt->has_icon_override = bayo_icons_has_override_for_hash(d->dev, dt->content_hash, dt->w, dt->h);
                    }
                    if (dt->has_icon_override) {
                        t = bayo_icons_maybe_override(d->dev, dt->content_hash, dt->w, dt->h, dt->mtl);
                    }
                }
            }
        }
        if (t != d->enc_frag_tex[i]) {
            [d->cur_enc setFragmentTexture:t atIndex:i];
            d->enc_frag_tex[i] = t;
        }
        id<MTLSamplerState> ss = dev_get_sampler(d, i, t);
        if (ss != d->enc_frag_samp[i]) {
            [d->cur_enc setFragmentSamplerState:ss atIndex:i];
            d->enc_frag_samp[i] = ss;
        }
    }
    /* Also bind vertex textures (0..3 -> slots 16..19) */
    for (int i = 0; i < 4; i++) {
        id<MTLTexture> vt = (d->cur_tex[16 + i] && d->cur_tex[16 + i]->mtl) ? d->cur_tex[16 + i]->mtl : d->dummy_white_tex;
        if (vt != d->enc_vert_tex[i]) {
            [d->cur_enc setVertexTexture:vt atIndex:i];
            d->enc_vert_tex[i] = vt;
        }
        id<MTLSamplerState> vss = dev_get_sampler(d, 16 + i, vt);
        if (vss != d->enc_vert_samp[i]) {
            [d->cur_enc setVertexSamplerState:vss atIndex:i];
            d->enc_vert_samp[i] = vss;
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

/* Lock-free O(1) COM object lookup: each 16-byte COM stub stores
 * [0..3] vtable, [4..7] type magic, [8..15] native 64-bit pointer.
 * Eliminates ~30,000 mutex locks + unordered_map lookups per cutscene frame! */
#define COM_MAGIC_BUF   0x42554639u
#define COM_MAGIC_SURF  0x53524639u
#define COM_MAGIC_TEX   0x54455839u
#define COM_MAGIC_VDECL 0x56444339u
#define COM_MAGIC_SHAD  0x53484439u

static inline void com_stamp_ptr(u32 va, u32 magic, void *ptr) {
    M32(va + 4u) = magic;
    M64(va + 8u) = (u64)(uintptr_t)ptr;
}
static inline D3D9Buf *lookup_buf(u32 va) {
    if (va >= BAYO_COM_BASE && va < BAYO_COM_THUNK && M32(va + 4u) == COM_MAGIC_BUF)
        return (D3D9Buf *)(uintptr_t)M64(va + 8u);
    return NULL;
}
static inline D3D9Surface *lookup_surf(u32 va) {
    if (va >= BAYO_COM_BASE && va < BAYO_COM_THUNK && M32(va + 4u) == COM_MAGIC_SURF)
        return (D3D9Surface *)(uintptr_t)M64(va + 8u);
    return NULL;
}
static inline D3D9Texture *lookup_tex(u32 va) {
    if (va >= BAYO_COM_BASE && va < BAYO_COM_THUNK && M32(va + 4u) == COM_MAGIC_TEX)
        return (D3D9Texture *)(uintptr_t)M64(va + 8u);
    return NULL;
}
static inline D3D9VertDecl *lookup_vdecl(u32 va) {
    if (va >= BAYO_COM_BASE && va < BAYO_COM_THUNK && M32(va + 4u) == COM_MAGIC_VDECL)
        return (D3D9VertDecl *)(uintptr_t)M64(va + 8u);
    return NULL;
}
static inline D3D9Shader *lookup_shader(u32 va) {
    if (va >= BAYO_COM_BASE && va < BAYO_COM_THUNK && M32(va + 4u) == COM_MAGIC_SHAD)
        return (D3D9Shader *)(uintptr_t)M64(va + 8u);
    return NULL;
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
        b->lock_gen++;
        if ((flags & 0x2000u /* D3DLOCK_DISCARD */) || b->ever_drawn) b->is_dynamic = true;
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
    com_stamp_ptr(b->guest_va, COM_MAGIC_BUF, b);
    d->bufs[b->guest_va] = b;
    return b->guest_va;
}

/* Surface methods (shared vtable) */
static u32 d3d9_fmt_bpp(u32 fmt) {
    switch (fmt) {
        case D3DFMT_A8: case D3DFMT_L8: return 1;
        case D3DFMT_A8L8: case D3DFMT_R16F: case D3DFMT_R5G6B5: case D3DFMT_A1R5G5B5: case D3DFMT_A4R4G4B4: return 2;
        case D3DFMT_A16B16G16R16: case D3DFMT_A16B16G16R16F: case D3DFMT_G32R32F: return 8;
        case D3DFMT_A32B32G32R32F: return 16;
        default: return 4;
    }
}

static void surface_lock_rect_impl(D3D9Surface *s, u32 lr, u32 prect, u32 flags) {
    if (!s) return;
    u32 lw = s->w >> s->level; if (!lw) lw = 1;
    u32 lh = s->h >> s->level; if (!lh) lh = 1;
    s->pitch = d3d9_fmt_pitch(s->fmt, lw);
    u32 bytes = d3d9_fmt_surface_bytes(s->fmt, lw, lh);
    if (!s->staging_va) s->staging_va = bayo_malloc(bytes ? bytes : 16);
    /* Populate CPU staging buffer from Metal texture if it was initialized via DDS/TGA/GPU/blit.
     * Note: D3D9 ignores D3DLOCK_DISCARD on non-DYNAMIC / SYSTEMMEM textures (and Bayonetta's
     * ColorTableTexture updater locks its TGA-initialized 256x1 SYSTEMMEM LUT with D3DLOCK_DISCARD
     * and only copies 0x300 bytes = px[0..191], relying on px[192..255] preserving the original
     * TGA ramp 192..255). Always initialize a freshly allocated staging buffer from s->mtl. */
    if (!s->staging_valid && s->mtl && s->mtl.storageMode != MTLStorageModePrivate) {
        [s->mtl getBytes:gptr(s->staging_va) bytesPerRow:s->pitch bytesPerImage:bytes
              fromRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:s->level slice:s->slice];
        s->staging_valid = true;
    }
    s->locked_readonly = (flags & 0x10u /* D3DLOCK_READONLY */) != 0;
    u32 bits_va = s->staging_va;
    if (prect) {
        u32 rx = M32(prect + 0), ry = M32(prect + 4);
        if (d3d9_fmt_is_bc(s->fmt)) {
            u32 blk = (s->fmt == D3DFMT_DXT1) ? 8u : 16u;
            bits_va += (ry / 4u) * s->pitch + (rx / 4u) * blk;
        } else {
            bits_va += ry * s->pitch + rx * d3d9_fmt_bpp(s->fmt);
        }
    }
    if (lr) { M32(lr + 0) = s->pitch; M32(lr + 4) = bits_va; }
}

static void surface_unlock_rect_impl(D3D9Surface *s) {
    if (!s) return;
    if (s->locked_readonly) {
        s->locked_readonly = false;
        return; /* Never overwrite GPU texture after a D3DLOCK_READONLY lock! */
    }
    if (s->mtl && s->staging_va && s->mtl.storageMode != MTLStorageModePrivate) {
        u32 lw = s->w >> s->level; if (!lw) lw = 1;
        u32 lh = s->h >> s->level; if (!lh) lh = 1;
        u32 bytes = d3d9_fmt_surface_bytes(s->fmt, lw, lh);
        [s->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:s->level slice:s->slice
                    withBytes:gptr(s->staging_va) bytesPerRow:s->pitch bytesPerImage:bytes];
        s->staging_valid = true;
        if (s->parent && s->level == 0 && s->slice == 0) {
            s->parent->content_hash = bayo_hash_tex_mip0((const u8 *)gptr(s->staging_va), bytes, lw, lh);
        }
    }
}

static void surf_GetType(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1 /* D3DRTYPE_SURFACE */, 4); }
static void surf_GetContainer(XCtx *c, void *u) {
    (void)u;
    D3D9Surface *s = lookup_surf(g_arg(c, 0));
    u32 pp = g_arg(c, 2);
    if (pp && s && s->parent) { M32(pp) = s->parent->guest_va; ret_stdcall(c, 0, 12); return; }
    if (pp) M32(pp) = 0;
    ret_stdcall(c, 0x80004005u, 12);
}
static void surf_GetDesc(XCtx *c, void *u) {
    (void)u;
    D3D9Surface *s = lookup_surf(g_arg(c, 0));
    u32 desc = g_arg(c, 1);
    if (desc && s) {
        u32 lw = s->w >> s->level; if (!lw) lw = 1;
        u32 lh = s->h >> s->level; if (!lh) lh = 1;
        if (s->is_backbuffer && g_dev && g_dev->bb_req_w && g_dev->bb_req_h) {
            lw = g_dev->bb_req_w;
            lh = g_dev->bb_req_h;
        }
        memset(gptr(desc), 0, 32);
        M32(desc + 0)  = s->fmt;
        M32(desc + 4)  = 1; /* D3DRTYPE_SURFACE */
        M32(desc + 8)  = s->parent ? s->parent->usage : 0;
        M32(desc + 24) = lw;
        M32(desc + 28) = lh;
    }
    ret_stdcall(c, 0, 8);
}
static void surf_LockRect(XCtx *c, void *u) {
    (void)u;
    surface_lock_rect_impl(lookup_surf(g_arg(c, 0)), g_arg(c, 1), g_arg(c, 2), g_arg(c, 3));
    ret_stdcall(c, 0, 16);
}
static void surf_UnlockRect(XCtx *c, void *u) {
    (void)u;
    surface_unlock_rect_impl(lookup_surf(g_arg(c, 0)));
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
        vt[10] = surf_GetType; vt[11] = surf_GetContainer;
        vt[12] = surf_GetDesc; vt[13] = surf_LockRect; vt[14] = surf_UnlockRect;
        vt[15] = c_ok8; vt[16] = c_ok8;
        g_vt_surf = bayo_create_com_vtable(vt, 18, NULL, "IDirect3DSurface9");
    }
    s->guest_va = bayo_alloc_com(16); M32(s->guest_va) = g_vt_surf;
    com_stamp_ptr(s->guest_va, COM_MAGIC_SURF, s);
    d->surfaces[s->guest_va] = s;
    return s;
}

/* Texture & CubeTexture methods (shared vtables) */
static void tex_GetType(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    ret_stdcall(c, (t && t->is_cube) ? 5u /* D3DRTYPE_CUBETEXTURE */ : 3u /* D3DRTYPE_TEXTURE */, 4);
}
static void tex_GenerateMipSubLevels(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    if (t && t->mtl && t->mtl.mipmapLevelCount > 1 && g_dev) {
        dev_end_encoder(g_dev);
        dev_ensure_cmd(g_dev);
        id<MTLBlitCommandEncoder> blit = [g_dev->cur_cmd blitCommandEncoder];
        [blit generateMipmapsForTexture:t->mtl];
        if (t->mtl.storageMode == MTLStorageModeManaged) [blit synchronizeResource:t->mtl];
        [blit endEncoding];
        for (u32 l = 1; l < 16; l++) for (u32 f = 0; f < 6; f++)
            if (t->surfaces[l][f]) t->surfaces[l][f]->staging_valid = false;
    }
    ret_stdcall(c, 0, 4);
}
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
        M32(desc + 0) = t->fmt; M32(desc + 4) = 1; M32(desc + 8) = t->usage;
        M32(desc + 24) = lw; M32(desc + 28) = lh;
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
    u32 lvl = g_arg(c, 1), lr = g_arg(c, 2), prect = g_arg(c, 3), flags = g_arg(c, 4);
    if (t) {
        if (lvl >= 16) lvl = 0;
        if (!t->surfaces[lvl][0]) t->surfaces[lvl][0] = make_surface_com(g_dev, t->w, t->h, t->fmt, t->mtl, lvl, 0, t);
        surface_lock_rect_impl(t->surfaces[lvl][0], lr, prect, flags);
    }
    ret_stdcall(c, 0, 20);
}
static void tex_UnlockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 lvl = g_arg(c, 1);
    if (t && lvl < 16 && t->surfaces[lvl][0]) {
        surface_unlock_rect_impl(t->surfaces[lvl][0]);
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
    u32 face = g_arg(c, 1), lvl = g_arg(c, 2), lr = g_arg(c, 3), prect = g_arg(c, 4), flags = g_arg(c, 5);
    if (t) {
        if (face >= 6) face = 0;
        if (lvl >= 16) lvl = 0;
        if (!t->surfaces[lvl][face]) t->surfaces[lvl][face] = make_surface_com(g_dev, t->w, t->h, t->fmt, t->mtl, lvl, face, t);
        surface_lock_rect_impl(t->surfaces[lvl][face], lr, prect, flags);
    }
    ret_stdcall(c, 0, 24);
}
static void cube_UnlockRect(XCtx *c, void *u) {
    (void)u;
    D3D9Texture *t = lookup_tex(g_arg(c, 0));
    u32 face = g_arg(c, 1), lvl = g_arg(c, 2);
    if (t && face < 6 && lvl < 16 && t->surfaces[lvl][face]) {
        surface_unlock_rect_impl(t->surfaces[lvl][face]);
    }
    ret_stdcall(c, 0, 12);
}

static u32 g_vt_tex = 0, g_vt_cube = 0;
static D3D9Texture *create_texture_obj(D3D9Device *d, u32 w, u32 h, u32 levels, u32 usage, u32 fmt, bool is_cube) {
    if (!w) w = 1; if (!h) h = 1;

    /* Detect Bayonetta's hardcoded 720p DoF/Bloom pyramid RTs (320x176 -> 32x16) and shadow
     * filter blur RTs (256x256 / 128x128 R32F/RGBA16F) and scale their backing Metal texture. */
    bool is_dof_rt = false;
    bool is_shadow_filter_rt = false;
    u32 rt_scale = 1;
    bool is_depth_fmt = (fmt == D3DFMT_D24S8 || fmt == D3DFMT_D24X8 || fmt == D3DFMT_D16);
    if (!is_cube && (usage & 1u /* D3DUSAGE_RENDERTARGET */) && !is_depth_fmt) {
        if ((w == 320 && h == 176) ||
            (w == 160 && h == 80)  ||
            (w == 80  && h == 48)  ||
            (w == 48  && h == 32)  ||
            (w == 32  && h == 16)) {
            is_dof_rt = true;
            u32 fb_h = d->bb_req_h ? d->bb_req_h : (u32)(g_win_height > 0 ? g_win_height : 720);
            rt_scale = bayo_fixes_get_effective_dof_scale(fb_h);
        } else if ((fmt == D3DFMT_R32F || fmt == D3DFMT_A16B16G16R16F) &&
                   ((w == 256 && h == 256) || (w == 128 && h == 128))) {
            is_shadow_filter_rt = true;
            rt_scale = bayo_fixes_get_effective_shadow_scale();
        }
    }

    u32 phys_w = w * rt_scale;
    u32 phys_h = h * rt_scale;
    u32 max_lvls = 1;
    for (u32 mw = phys_w, mh = phys_h; mw > 1 || mh > 1; mw = (mw > 1 ? mw >> 1 : 1), mh = (mh > 1 ? mh >> 1 : 1)) max_lvls++;
    /* D3D9: DYNAMIC textures without AUTOGENMIPMAP have only 1 level (prevents uninitialized mip1 reads on VTF bone textures). */
    if (levels == 0 && (usage & 0x200u /* D3DUSAGE_DYNAMIC */) && !(usage & 0x400u /* D3DUSAGE_AUTOGENMIPMAP */)) {
        levels = 1;
    }
    if (levels == 0 && (usage & 3u) && !(usage & 0x400u)) {
        levels = 1;
    }
    if (levels == 0 || levels > max_lvls) levels = max_lvls;

    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = is_cube ? MTLTextureTypeCube : MTLTextureType2D;
    td.pixelFormat = d3d9_fmt_to_mtl(fmt);
    td.width = phys_w;
    td.height = phys_h;
    td.mipmapLevelCount = levels;
    td.storageMode = MTLStorageModeManaged;
    MTLTextureUsage mu = MTLTextureUsageShaderRead;
    if (usage & 1u /* D3DUSAGE_RENDERTARGET */) { mu |= MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; }
    if (usage & 2u /* D3DUSAGE_DEPTHSTENCIL */) { mu |= MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; }
    td.usage = mu;

    D3D9Texture *t = new D3D9Texture{};
    t->w = w; t->h = h; t->levels = levels; t->fmt = fmt; t->usage = usage; t->is_cube = is_cube;
    t->rt_scale = rt_scale;
    t->is_dof_rt = is_dof_rt;
    t->is_shadow_filter_rt = is_shadow_filter_rt;
    t->mtl = [d->dev newTextureWithDescriptor:td];

    std::lock_guard<std::mutex> lk(d->res_mtx);
    if (is_dof_rt || is_shadow_filter_rt) {
        d->scaled_rt_textures.push_back(t);
    }
    u32 v = 0;
    if (is_cube) {
        if (!g_vt_cube) {
            BayoComFn vt[24];
            for (int i = 0; i < 24; i++) vt[i] = c_ok8;
            vt[0] = c_qi; vt[1] = c_ref; vt[2] = c_rel; vt[3] = c_getdev;
            vt[4] = c_ok20; vt[5] = c_ok16; vt[8] = c_ok4; vt[9] = c_ok4; vt[10] = tex_GetType;
            vt[12] = c_ok4; vt[13] = tex_GetLevelCount; vt[15] = c_ok4; vt[16] = tex_GenerateMipSubLevels;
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
            vt[4] = c_ok20; vt[5] = c_ok16; vt[8] = c_ok4; vt[9] = c_ok4; vt[10] = tex_GetType;
            vt[12] = c_ok4; vt[13] = tex_GetLevelCount; vt[15] = c_ok4; vt[16] = tex_GenerateMipSubLevels;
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
    com_stamp_ptr(t->guest_va, COM_MAGIC_TEX, t);
    d->textures[t->guest_va] = t;
    return t;
}

extern "C" void bayo_d3d9_set_shader_const_f(bool is_ps, u32 reg, const float *data, u32 vec4_count) {
    if (!g_dev || !data) return;
    if (!is_ps && reg < 40 && vec4_count && trace_this_frame(g_dev))
        fprintf(stderr, "    [setc-ctab] reg=%u cnt=%u v0=(%.4f %.4f %.4f %.4f)\n", reg, vec4_count,
                data[0], data[1], data[2], data[3]);
    if (is_ps) {
        if (reg < 224) {
            if (reg + vec4_count > 224) vec4_count = 224 - reg;
            memcpy(g_dev->ps_consts.c[reg], data, vec4_count * 16);
            g_dev->enc_ps_consts_clean = false;
        }
    } else {
        if (reg < 256) {
            if (reg + vec4_count > 256) vec4_count = 256 - reg;
            memcpy(g_dev->vs_consts.c[reg], data, vec4_count * 16);
            g_dev->enc_vs_consts_clean = false;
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
    if (!g_dev || !dds || len < 18) return 0;

    /* 1. DirectDraw Surface ("DDS ") */
    if (len >= 128 && memcmp(dds, "DDS ", 4) == 0) {
        u32 h = *(const u32 *)(dds + 12);
        u32 w = *(const u32 *)(dds + 16);
        u32 mips = *(const u32 *)(dds + 28);
        if (mips == 0) mips = 1;
        u32 pf_flags = *(const u32 *)(dds + 80);
        u32 fourcc   = *(const u32 *)(dds + 84);
        u32 rgb_bits = *(const u32 *)(dds + 88);
        u32 fmt = D3DFMT_A8R8G8B8;
        bool expand_24 = false;
        if (pf_flags & 4u /* DDPF_FOURCC */) fmt = fourcc;
        else if (rgb_bits == 24) { fmt = D3DFMT_A8R8G8B8; expand_24 = true; }
        else if (rgb_bits == 8) fmt = D3DFMT_L8;
        else if (rgb_bits == 16) fmt = D3DFMT_A8L8;

        D3D9Texture *t = create_texture_obj(g_dev, w, h, mips, 0, fmt, is_cube);
        u32 mip0_bytes = expand_24 ? (w * h * 3u) : d3d9_fmt_surface_bytes(fmt, w, h);
        if (mip0_bytes > len - 128) mip0_bytes = len - 128;
        t->content_hash = bayo_hash_tex_mip0(dds + 128, mip0_bytes, w, h);

        u32 off = 128;
        u32 faces = is_cube ? 6 : 1;
        for (u32 face = 0; face < faces; face++) {
            u32 lw = w, lh = h;
            for (u32 lvl = 0; lvl < t->levels; lvl++) {
                if (expand_24) {
                    u32 src_bytes = lw * lh * 3u;
                    if (off + src_bytes <= len) {
                        std::vector<u8> bgra(lw * lh * 4u);
                        const u8 *sp = dds + off;
                        for (u32 i = 0; i < lw * lh; i++) {
                            bgra[i * 4 + 0] = sp[i * 3 + 0];
                            bgra[i * 4 + 1] = sp[i * 3 + 1];
                            bgra[i * 4 + 2] = sp[i * 3 + 2];
                            bgra[i * 4 + 3] = 255;
                        }
                        [t->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:lvl slice:face
                                    withBytes:bgra.data() bytesPerRow:lw * 4u bytesPerImage:lw * lh * 4u];
                    }
                    off += src_bytes;
                } else {
                    u32 pitch = d3d9_fmt_pitch(fmt, lw);
                    u32 bytes = d3d9_fmt_surface_bytes(fmt, lw, lh);
                    if (off + bytes <= len) {
                        [t->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:lvl slice:face
                                    withBytes:dds + off bytesPerRow:pitch bytesPerImage:bytes];
                    }
                    off += bytes;
                }
                lw = lw > 1 ? lw >> 1 : 1;
                lh = lh > 1 ? lh >> 1 : 1;
            }
        }
        if (out_w) *out_w = w;
        if (out_h) *out_h = h;
        if (out_fmt) *out_fmt = fmt;
        return t->guest_va;
    }

    /* 2. Truevision TGA (used by Bayonetta's runtime 256x1 ColorTableTexture gamma LUT & UI!) */
    u8 tga_id_len = dds[0], tga_cmap = dds[1], tga_type = dds[2], tga_bpp = dds[16], tga_desc = dds[17];
    u32 tga_w = (u32)dds[12] | ((u32)dds[13] << 8);
    u32 tga_h = (u32)dds[14] | ((u32)dds[15] << 8);
    if (!is_cube && tga_cmap == 0 && (tga_type == 2 || tga_type == 3 || tga_type == 10) &&
        tga_w > 0 && tga_h > 0 && tga_w <= 8192 && tga_h <= 8192 &&
        (tga_bpp == 8 || tga_bpp == 24 || tga_bpp == 32)) {
        u32 pix_off = 18u + (u32)tga_id_len;
        u32 bpp_bytes = (u32)tga_bpp / 8u;
        u32 npix = tga_w * tga_h;
        std::vector<u8> bgra(npix * 4u, 255);
        bool ok = false;
        if ((tga_type == 2 || tga_type == 3) && pix_off + npix * bpp_bytes <= len) {
            const u8 *sp = dds + pix_off;
            bool top_down = (tga_desc & 0x20u) != 0;
            for (u32 y = 0; y < tga_h; y++) {
                u32 dy = top_down ? y : (tga_h - 1u - y);
                const u8 *row = sp + y * tga_w * bpp_bytes;
                u8 *dst = bgra.data() + dy * tga_w * 4u;
                for (u32 x = 0; x < tga_w; x++) {
                    if (bpp_bytes == 4) {
                        dst[x*4+0] = row[x*4+0]; dst[x*4+1] = row[x*4+1];
                        dst[x*4+2] = row[x*4+2]; dst[x*4+3] = row[x*4+3];
                    } else if (bpp_bytes == 3) {
                        dst[x*4+0] = row[x*3+0]; dst[x*4+1] = row[x*3+1];
                        dst[x*4+2] = row[x*3+2]; dst[x*4+3] = 255;
                    } else {
                        u8 v = row[x];
                        dst[x*4+0] = v; dst[x*4+1] = v; dst[x*4+2] = v; dst[x*4+3] = 255;
                    }
                }
            }
            ok = true;
        } else if (tga_type == 10 && pix_off < len) {
            /* RLE true-color TGA */
            std::vector<u8> raw(npix * 4u, 255);
            u32 p = pix_off, idx = 0;
            while (idx < npix && p < len) {
                u8 hdr = dds[p++];
                u32 cnt = (hdr & 0x7Fu) + 1u;
                if (hdr & 0x80u) {
                    if (p + bpp_bytes > len) break;
                    u8 b = dds[p], g = (bpp_bytes >= 3 ? dds[p+1] : b), r = (bpp_bytes >= 3 ? dds[p+2] : b), a = (bpp_bytes == 4 ? dds[p+3] : 255);
                    p += bpp_bytes;
                    for (u32 k = 0; k < cnt && idx < npix; k++, idx++) {
                        raw[idx*4+0] = b; raw[idx*4+1] = g; raw[idx*4+2] = r; raw[idx*4+3] = a;
                    }
                } else {
                    for (u32 k = 0; k < cnt && idx < npix && p + bpp_bytes <= len; k++, idx++, p += bpp_bytes) {
                        raw[idx*4+0] = dds[p];
                        raw[idx*4+1] = (bpp_bytes >= 3 ? dds[p+1] : dds[p]);
                        raw[idx*4+2] = (bpp_bytes >= 3 ? dds[p+2] : dds[p]);
                        raw[idx*4+3] = (bpp_bytes == 4 ? dds[p+3] : 255);
                    }
                }
            }
            bool top_down = (tga_desc & 0x20u) != 0;
            for (u32 y = 0; y < tga_h; y++) {
                u32 dy = top_down ? y : (tga_h - 1u - y);
                memcpy(bgra.data() + dy * tga_w * 4u, raw.data() + y * tga_w * 4u, tga_w * 4u);
            }
            ok = (idx == npix);
        }
        if (ok) {
            D3D9Texture *t = create_texture_obj(g_dev, tga_w, tga_h, 1, 0, D3DFMT_A8R8G8B8, false);
            t->content_hash = bayo_hash_tex_mip0(bgra.data(), bgra.size(), tga_w, tga_h);
            [t->mtl replaceRegion:MTLRegionMake2D(0, 0, tga_w, tga_h) mipmapLevel:0 slice:0
                        withBytes:bgra.data() bytesPerRow:tga_w * 4u bytesPerImage:0];
            if (out_w) *out_w = tga_w;
            if (out_h) *out_h = tga_h;
            if (out_fmt) *out_fmt = D3DFMT_A8R8G8B8;
            return t->guest_va;
        }
    }

    /* 3. Generic ImageIO fallback (PNG / BMP / JPG / TIFF) */
    if (!is_cube) {
        NSData *nsd = [NSData dataWithBytesNoCopy:(void *)dds length:len freeWhenDone:NO];
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)nsd, NULL);
        CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        if (img) {
            u32 w = (u32)CGImageGetWidth(img), h = (u32)CGImageGetHeight(img);
            std::vector<u8> bgra(w * h * 4u, 0);
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(bgra.data(), w, h, 8, w * 4u, cs,
                                                     (uint32_t)kCGBitmapByteOrder32Little | (uint32_t)kCGImageAlphaPremultipliedFirst);
            CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
            CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            CGImageRelease(img);
            CFRelease(src);
            D3D9Texture *t = create_texture_obj(g_dev, w, h, 1, 0, D3DFMT_A8R8G8B8, false);
            t->content_hash = bayo_hash_tex_mip0(bgra.data(), bgra.size(), w, h);
            [t->mtl replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 slice:0
                        withBytes:bgra.data() bytesPerRow:w * 4u bytesPerImage:0];
            if (out_w) *out_w = w;
            if (out_h) *out_h = h;
            if (out_fmt) *out_fmt = D3DFMT_A8R8G8B8;
            return t->guest_va;
        }
        if (src) CFRelease(src);
    }

    fprintf(stderr, "[d3d9] WARNING: unrecognized texture in D3DXCreateTextureFromFileInMemoryEx (len=%u, magic=%02x %02x %02x %02x)\n",
            len, dds[0], dds[1], dds[2], dds[3]);
    return 0;
}

/* ============================================================================
 * IDirect3DDevice9Ex Methods (119 D3D9 + 15 Ex slots)
 * ============================================================================ */
/* Debug helper: write a texture's mip0 as raw bytes + a text header so it can
 * be inspected offline (works for compressed BC formats too). */
static void dump_texture_raw(D3D9Device *d, id<MTLTexture> tex, const char *path) {
    if (!tex || !path) return;
    NSUInteger w = tex.width, h = tex.height;
    id<MTLTexture> readable = tex;
    if (tex.storageMode == MTLStorageModePrivate && d) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tex.pixelFormat width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tmp = [d->dev newTextureWithDescriptor:td];
        id<MTLCommandBuffer> cb = [d->queue commandBuffer];
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        [bl copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                 sourceSize:MTLSizeMake(w, h, 1) toTexture:tmp destinationSlice:0 destinationLevel:0
          destinationOrigin:MTLOriginMake(0,0,0)];
        [bl endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        readable = tmp;
    }
    NSUInteger bpr;
    bool compressed = false;
    switch (readable.pixelFormat) {
        case MTLPixelFormatBC1_RGBA: case MTLPixelFormatBC1_RGBA_sRGB:
        case MTLPixelFormatBC4_RUnorm: bpr = (w + 3) / 4 * 8; compressed = true; break;
        case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC3_RGBA:
        case MTLPixelFormatBC5_RGUnorm: case MTLPixelFormatBC7_RGBAUnorm:
        case MTLPixelFormatBC2_RGBA_sRGB: case MTLPixelFormatBC3_RGBA_sRGB:
        case MTLPixelFormatBC7_RGBAUnorm_sRGB: bpr = (w + 3) / 4 * 16; compressed = true; break;
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: bpr = w * 4; break;
        default: bpr = w * 4; break;
    }
    NSUInteger rows = compressed ? (h + 3) / 4 : h;
    std::vector<u8> data(bpr * rows);
    [readable getBytes:data.data() bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "BAYOTEX %lu %lu %lu\n", (unsigned long)w, (unsigned long)h, (unsigned long)readable.pixelFormat);
    fwrite(data.data(), 1, data.size(), f);
    fclose(f);
}

static void save_texture_png(D3D9Device *d, id<MTLTexture> tex, const char *path) {
    if (!tex || !path) return;
    NSUInteger w = tex.width, h = tex.height;
    id<MTLTexture> readable = tex;
    if (tex.storageMode == MTLStorageModePrivate && d) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tex.pixelFormat width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tmp = [d->dev newTextureWithDescriptor:td];
        id<MTLCommandBuffer> cb = [d->queue commandBuffer];
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        [bl copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                 sourceSize:MTLSizeMake(w, h, 1) toTexture:tmp destinationSlice:0 destinationLevel:0
          destinationOrigin:MTLOriginMake(0,0,0)];
        [bl endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        readable = tmp;
    }
    if (readable.pixelFormat != MTLPixelFormatBGRA8Unorm && readable.pixelFormat != MTLPixelFormatRGBA8Unorm) {
        fprintf(stderr, "[d3d9] Skip PNG save for %s (fmt=%lu)\n", path, (unsigned long)readable.pixelFormat);
        return;
    }
    std::vector<u8> bgra(w * h * 4);
    [readable getBytes:bgra.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    bool is_bgra = (readable.pixelFormat == MTLPixelFormatBGRA8Unorm);
    for (size_t i = 0; i < w * h; i++) {
        if (is_bgra) {
            u8 b = bgra[i*4 + 0];
            bgra[i*4 + 0] = bgra[i*4 + 2];
            bgra[i*4 + 2] = b;
        }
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

static u64 d3d9_now_ns(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom) mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom;
}

static void dev_log_frame_stats(D3D9Device *d, const char *tag) {
    u64 now = d3d9_now_ns();
    if (d->stat_prev_ns) {
        u64 dt = now - d->stat_prev_ns;
        if (dt > d->stat_max_ns) d->stat_max_ns = dt;
    } else {
        d->stat_win_ns = now;
    }
    d->stat_prev_ns = now;
    d->stat_frames++;
    u64 log_every = bayo_hrr_target_fps() > 60 ? 120u : 60u;
    if (d->frame_count <= 5 || (d->frame_count % log_every) == 0) {
        double win_s = (now > d->stat_win_ns) ? (double)(now - d->stat_win_ns) / 1e9 : 0.0;
        double fps = (win_s > 0.01 && d->stat_frames > 0) ? ((double)d->stat_frames / win_s) : 0.0;
        double max_ms = (double)d->stat_max_ns / 1e6;
        if (fps > 0.5) bayo_overlay_set_live_fps(fps);
        fprintf(stderr, "[d3d9] %s #%llu (%.1f FPS, max=%.1fms, %llu draws, %zu PSOs, hrr=%s)\n",
                tag, (unsigned long long)d->frame_count, fps, max_ms,
                (unsigned long long)d->draw_calls_frame, d->pso_cache.size(),
                bayo_hrr_is_native() ? "native" : (bayo_hrr_is_enabled() ? "paced" : "off"));
        d->stat_win_ns = now;
        d->stat_max_ns = 0;
        d->stat_frames = 0;
    }
}

static void dev_rebuild_scaled_rts_if_dirty(D3D9Device *d) {
    if (!bayo_fixes_consume_rt_scale_dirty()) return;
    u32 fb_h = d->bb_req_h ? d->bb_req_h : (u32)(g_win_height > 0 ? g_win_height : 720);
    std::lock_guard<std::mutex> lk(d->res_mtx);
    int rebuilt = 0;
    for (D3D9Texture *t : d->scaled_rt_textures) {
        if (!t || !t->mtl) continue;
        u32 new_scale = t->is_dof_rt ? bayo_fixes_get_effective_dof_scale(fb_h)
                                     : bayo_fixes_get_effective_shadow_scale();
        if (new_scale == t->rt_scale) continue;
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = t->mtl.textureType;
        td.pixelFormat = t->mtl.pixelFormat;
        td.width = t->w * new_scale;
        td.height = t->h * new_scale;
        td.mipmapLevelCount = t->levels;
        td.storageMode = MTLStorageModePrivate;
        td.usage = t->mtl.usage;
        id<MTLTexture> new_mtl = [d->dev newTextureWithDescriptor:td];
        if (!new_mtl) continue;
        t->mtl = new_mtl;
        t->rt_scale = new_scale;
        for (int lvl = 0; lvl < 16; lvl++) {
            for (int f = 0; f < 6; f++) {
                if (t->surfaces[lvl][f]) t->surfaces[lvl][f]->mtl = new_mtl;
            }
        }
        rebuilt++;
    }
    if (rebuilt > 0) {
        d->pass_dirty = true;
        fprintf(stderr, "[d3d9] Rebuilt %d scaled DoF/Shadow RT(s) (dof=%ux, shadow=%ux)\n",
                rebuilt, bayo_fixes_get_effective_dof_scale(fb_h), bayo_fixes_get_effective_shadow_scale());
    }
}

static void dev_Present(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    dev_end_encoder(d);
    const char *ss_path = getenv("BAYO_SCREENSHOT");
    bool do_f9 = (d->frame_count == g_dump_target_frame);
    bool do_ss = do_f9 || (ss_path && (d->frame_count == 500 || d->frame_count == 660 || d->frame_count == 820 || trace_this_frame(d)));
    id<MTLTexture> ss_tex = do_ss && d->cur_drawable ? d->cur_drawable.texture : nil;
    if (d->cur_cmd && d->cur_drawable) {
        if (bayo_overlay_needs_render()) {
            bayo_overlay_render(d->dev, d->cur_cmd, d->cur_drawable.texture, d->blit_vs, d->blit_ps, d->default_sampler);
        }
        [d->cur_cmd presentDrawable:d->cur_drawable];
        [d->cur_cmd commit];
        if (do_ss) [d->cur_cmd waitUntilCompleted];
    } else if (d->cur_cmd) {
        [d->cur_cmd commit];
    }
    if (do_ss && ss_tex) {
        char buf[512];
        if (do_f9) {
            snprintf(buf, sizeof(buf), "/tmp/bayo_f9_%llu.png", (unsigned long long)d->frame_count);
            g_dump_target_frame = UINT64_MAX;
            save_texture_png(d, ss_tex, buf);
        } else {
            snprintf(buf, sizeof(buf), "%s_%llu.png", ss_path, (unsigned long long)d->frame_count);
            save_texture_png(d, ss_tex, buf);
        }
    }
    d->cur_cmd = nil;
    d->cur_drawable = nil;
    d->bb_cleared_this_frame = false;
    d->ring_idx = (d->ring_idx + 1) % 3;
    d->ring_off = 0;
    snapshot_frame_shaders();
    d->frame_count++;
    g_bayo_frame_count = d->frame_count;
    if (g_dump_next_frame) {
        g_dump_next_frame = 0;
        g_dump_target_frame = d->frame_count;
        fprintf(stderr, "[d3d9] === F9 FRAME #%llu DUMP BEGIN ===\n", (unsigned long long)d->frame_count);
    }
    bayo_hrr_pace_frame();
    bayo_fixes_on_present(c);
    dev_rebuild_scaled_rts_if_dirty(d);
    bayo_steam_tick();
    dev_log_frame_stats(d, "Frame");
    d->draw_calls_frame = 0;
    if ([NSThread isMainThread]) bayo_pump_sdl_events();
    ret_stdcall(c, 0, 20);
}
static void dev_PresentEx(XCtx *c, void *u) {
    /* PresentEx has 1 extra arg (dwFlags) -> 24 bytes */
    D3D9Device *d = (D3D9Device *)u;
    dev_end_encoder(d);
    if (d->cur_cmd && d->cur_drawable) {
        if (bayo_overlay_needs_render()) {
            bayo_overlay_render(d->dev, d->cur_cmd, d->cur_drawable.texture, d->blit_vs, d->blit_ps, d->default_sampler);
        }
        [d->cur_cmd presentDrawable:d->cur_drawable];
        [d->cur_cmd commit];
    }
    else if (d->cur_cmd) { [d->cur_cmd commit]; }
    d->cur_cmd = nil; d->cur_drawable = nil;
    d->bb_cleared_this_frame = false;
    d->ring_idx = (d->ring_idx + 1) % 3;
    d->ring_off = 0;
    d->frame_count++;
    g_bayo_frame_count = d->frame_count;
    bayo_hrr_pace_frame();
    bayo_fixes_on_present(c);
    dev_rebuild_scaled_rts_if_dirty(d);
    bayo_steam_tick();
    dev_log_frame_stats(d, "PresentEx Frame");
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
        u32 faces = (src->is_cube && dst->is_cube) ? 6u : 1u;
        bool need_blit = false;
        for (u32 f = 0; f < faces; f++) {
            for (u32 l = 0; l < lvls; l++) {
                D3D9Surface *ss = src->surfaces[l][f];
                if (ss && ss->staging_va && dst->mtl.storageMode != MTLStorageModePrivate) {
                    u32 lw = dst->w >> l; if (!lw) lw = 1;
                    u32 lh = dst->h >> l; if (!lh) lh = 1;
                    u32 bytes = d3d9_fmt_surface_bytes(dst->fmt, lw, lh);
                    [dst->mtl replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:l slice:f
                                  withBytes:gptr(ss->staging_va) bytesPerRow:d3d9_fmt_pitch(dst->fmt, lw) bytesPerImage:bytes];
                    if (dst->surfaces[l][f]) dst->surfaces[l][f]->staging_valid = false;
                } else {
                    need_blit = true;
                }
            }
        }
        if (need_blit && src->mtl.pixelFormat == dst->mtl.pixelFormat) {
            dev_end_encoder(d);
            dev_ensure_cmd(d);
            id<MTLBlitCommandEncoder> blit = [d->cur_cmd blitCommandEncoder];
            for (u32 f = 0; f < faces; f++) {
                for (u32 l = 0; l < lvls; l++) {
                    u32 lw = dst->w >> l; if (!lw) lw = 1;
                    u32 lh = dst->h >> l; if (!lh) lh = 1;
                    u32 sw = src->w >> l; if (!sw) sw = 1;
                    u32 sh = src->h >> l; if (!sh) sh = 1;
                    u32 cw = lw < sw ? lw : sw, ch = lh < sh ? lh : sh;
                    [blit copyFromTexture:src->mtl sourceSlice:f sourceLevel:l
                             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1)
                                toTexture:dst->mtl destinationSlice:f destinationLevel:l
                        destinationOrigin:MTLOriginMake(0, 0, 0)];
                    if (dst->surfaces[l][f]) dst->surfaces[l][f]->staging_valid = false;
                }
            }
            if (dst->mtl.storageMode == MTLStorageModeManaged) [blit synchronizeResource:dst->mtl];
            [blit endEncoding];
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
        D3D9Surface *s = lookup_surf(surf_va);
        if (d->cur_rt[idx] != s) {
            d->cur_rt[idx] = s;
            d->pass_dirty = true;
        }
        if (idx == 0 && s) {
            /* D3D9 spec: SetRenderTarget(0, pRT) resets the viewport to the full render target dimensions */
            u32 w = (s->is_backbuffer && d->bb_req_w) ? d->bb_req_w : (s->w >> s->level);
            u32 h = (s->is_backbuffer && d->bb_req_h) ? d->bb_req_h : (s->h >> s->level);
            if (!w) w = 1;
            if (!h) h = 1;
            d->vp_x = 0; d->vp_y = 0; d->vp_w = w; d->vp_h = h;
            d->vp_minz = 0.0f; d->vp_maxz = 1.0f;
        }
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
    D3D9Surface *s = lookup_surf(surf_va);
    if (d->cur_ds != s) {
        d->cur_ds = s;
        d->pass_dirty = true;
    }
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
static void dev_SetClipPlane(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 idx = g_arg(c, 1), plane_va = g_arg(c, 2);
    if (d && plane_va && idx == 0) {
        memcpy(d->clip_plane0, gptr(plane_va), sizeof(d->clip_plane0));
    }
    ret_stdcall(c, 0, 12);
}
static void dev_GetClipPlane(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 idx = g_arg(c, 1), out_va = g_arg(c, 2);
    if (d && out_va && idx == 0) {
        memcpy(gptr(out_va), d->clip_plane0, sizeof(d->clip_plane0));
    }
    ret_stdcall(c, 0, 12);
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
    u32 slot = (s >= 257 && s <= 260) ? (16 + s - 257) : s;
    if (slot < 20 && t < 16 && d->samp[slot][t] != v) {
        d->samp[slot][t] = v;
        d->samp_slot_cache[slot][0] = nil;
        d->samp_slot_cache[slot][1] = nil;
    }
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
        com_stamp_ptr(vd->guest_va, COM_MAGIC_VDECL, vd);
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
    d->cur_vdecl = lookup_vdecl(g_arg(c, 1));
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
        /* Collect DEF/DEFI/DEFB constants: D3D9 bakes them into the shader and
         * they override whatever the application later writes to those
         * registers (many effect shaders put their particle tables here). */
        {
            const u32 *w = sh->bytecode.data();
            size_t n = sh->bytecode.size(), i = 1;
            while (i < n) {
                u32 tok = w[i], op = tok & 0xFFFFu;
                if (op == 0xFFFFu) break;
                if (op == 0xFFFEu) { i += 1 + ((tok >> 16) & 0x7FFFu); continue; }
                u32 ilen = (tok >> 24) & 0xFu;
                if (op == 81 && ilen >= 5 && ((w[i+1] >> 28) & 7) == 2) {
                    D3D9Shader::DefC dc; dc.reg = (u16)(w[i+1] & 0x7FF);
                    memcpy(dc.v, &w[i+2], 16); sh->def_c.push_back(dc);
                } else if (op == 48 && ilen >= 5 && ((w[i+1] >> 28) & 7) == 7) {
                    D3D9Shader::DefI di; di.reg = (u16)(w[i+1] & 0x7FF);
                    memcpy(di.v, &w[i+2], 16); sh->def_i.push_back(di);
                } else if (op == 47 && ilen >= 2) {
                    sh->def_b.push_back({ (u16)(w[i+1] & 0x7FF), w[i+2] });
                }
                i += 1 + ilen;
            }
        }
        /* Check for our BYFX comment tag from D3DXCompileShader */
        if (sh->bytecode.size() >= 6 && words[1] == 0x0003FFFEu && words[2] == 0x58465942u) {
            sh->hash = ((uint64_t)words[4] << 32) | (uint64_t)words[3];
        } else {
            sh->hash = fnv1a_64((const u8 *)words, len);
        }
        if (!g_runtime_shader_index.empty()) {
            for (const auto &entry : g_runtime_shader_index) {
                if (entry.hash == sh->hash) {
                    NSString *fn = [NSString stringWithUTF8String:entry.fn_name.c_str()];
                    sh->fn = [d->shader_lib newFunctionWithName:fn];
                    sh->debug_name = entry.orig_name.c_str();
                    sh->cube_mask  = entry.cube_mask;
                    break;
                }
            }
        }
#ifndef BAYO_RUNTIME_SHADER_INDEX
        else {
            for (int i = 0; i < g_bayo_aot_shader_count; i++) {
                if (g_bayo_aot_shaders[i].hash == sh->hash) {
                    NSString *fn = [NSString stringWithUTF8String:g_bayo_aot_shaders[i].fn_name];
                    sh->fn = [d->shader_lib newFunctionWithName:fn];
                    sh->debug_name = g_bayo_aot_shaders[i].orig_name;
                    sh->cube_mask  = g_bayo_aot_shaders[i].cube_mask;
                    break;
                }
            }
        }
#endif
        if (!sh->fn) {
            fprintf(stderr, "[d3d9] WARNING: unmapped %s shader hash=0x%016llx (len=%zu)\n",
                    is_ps ? "PS" : "VS", (unsigned long long)sh->hash, len);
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
    com_stamp_ptr(sh->guest_va, COM_MAGIC_SHAD, sh);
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
    u32 va = g_arg(c, 1);
    if ((d->cur_vs ? d->cur_vs->guest_va : 0u) != va) {
        d->cur_vs = lookup_shader(va);
    }
    ret_stdcall(c, 0, 8);
}
static void dev_CreatePixelShader(XCtx *c, void *u) {
    D3D9Shader *sh = create_shader_obj((D3D9Device *)u, g_arg(c, 1), true);
    u32 pp = g_arg(c, 2); if (pp) M32(pp) = sh->guest_va;
    ret_stdcall(c, 0, 12);
}
static void dev_SetPixelShader(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 va = g_arg(c, 1);
    if ((d->cur_ps ? d->cur_ps->guest_va : 0u) != va) {
        d->cur_ps = lookup_shader(va);
    }
    ret_stdcall(c, 0, 8);
}

static void dev_SetVertexShaderConstantF(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (trace_this_frame(d) && src && reg < 40)
        fprintf(stderr, "    [setc] reg=%u cnt=%u v0=(%.4f %.4f %.4f %.4f) v1=(%.4f %.4f %.4f %.4f)\n", reg, cnt,
                MF32(src), MF32(src + 4), MF32(src + 8), MF32(src + 12),
                MF32(src + 16), MF32(src + 20), MF32(src + 24), MF32(src + 28));
    if (src && reg < 256) {
        if (reg + cnt > 256) cnt = 256 - reg;
        memcpy(d->vs_consts.c[reg], gptr(src), cnt * 16);
        d->enc_vs_consts_clean = false;
    }
    ret_stdcall(c, 0, 16);
}
static void dev_SetVertexShaderConstantI(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(d->vs_consts.ci[reg], gptr(src), cnt * 16); d->enc_vs_consts_clean = false; }
    ret_stdcall(c, 0, 16);
}
static void dev_SetVertexShaderConstantB(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(&d->vs_consts.cb[reg], gptr(src), cnt * 4); d->enc_vs_consts_clean = false; }
    ret_stdcall(c, 0, 16);
}
static void dev_SetPixelShaderConstantF(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 224) {
        if (reg + cnt > 224) cnt = 224 - reg;
        memcpy(d->ps_consts.c[reg], gptr(src), cnt * 16);
        d->enc_ps_consts_clean = false;
    }
    ret_stdcall(c, 0, 16);
}
static void dev_SetPixelShaderConstantI(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(d->ps_consts.ci[reg], gptr(src), cnt * 16); d->enc_ps_consts_clean = false; }
    ret_stdcall(c, 0, 16);
}
static void dev_SetPixelShaderConstantB(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 reg = g_arg(c, 1), src = g_arg(c, 2), cnt = g_arg(c, 3);
    if (src && reg < 16) { if (reg + cnt > 16) cnt = 16 - reg; memcpy(&d->ps_consts.cb[reg], gptr(src), cnt * 4); d->enc_ps_consts_clean = false; }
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

/* F9 diagnostics: for effect draws, log primitive info and decode a few
 * vertices (position / texcoord0 / vertex colour) from the bound buffers. */
static float half_to_float(u16 h) {
    u32 sign = (u32)(h >> 15) & 1u, exp = (u32)(h >> 10) & 0x1fu, man = (u32)h & 0x3ffu, f;
    if (exp == 0) {
        if (man == 0) f = sign << 31;
        else {
            int e = 127 - 15 + 1;
            while (!(man & 0x400u)) { man <<= 1; e--; }
            man &= 0x3ffu;
            f = (sign << 31) | ((u32)e << 23) | (man << 13);
        }
    } else if (exp == 31) {
        f = (sign << 31) | 0x7f800000u | (man << 13);
    } else {
        f = (sign << 31) | ((exp - 15u + 127u) << 23) | (man << 13);
    }
    float out; memcpy(&out, &f, 4); return out;
}

static void dump_draw_geometry(D3D9Device *d, u32 pt, s32 base_vtx, u32 start, u32 count,
                               bool indexed, const u8 *vb0_override, const u8 *ibdata, bool is32, u32 stride0_override) {
    if (!trace_this_frame(d)) return;
    D3D9VertDecl *vd = d->cur_vdecl ? d->cur_vdecl : (d->cur_fvf ? &d->fvf_vdecl : NULL);
    if (!vd) return;
    u64 ch = 0xcbf29ce484222325ull;
    {
        const u8 *cb = (const u8 *)d->vs_consts.c;
        for (size_t i = 0; i < sizeof(d->vs_consts.c); i++) { ch ^= cb[i]; ch *= 0x100000001b3ull; }
    }
    fprintf(stderr, "    [geom] pt=%u base=%d start=%u count=%u idx=%d vb0=%08x ib=%08x ch=%016llx\n",
            pt, base_vtx, start, count, (int)indexed,
            vb0_override ? 0x55555555u : (d->cur_vb[0] ? d->cur_vb[0]->guest_va : 0),
            vb0_override ? 0x55555555u : (d->cur_ib ? d->cur_ib->guest_va : 0),
            (unsigned long long)ch);
    if (!d->cur_vs || !d->cur_vs->debug_name || strncmp(d->cur_vs->debug_name, "esp", 3) != 0) {
        if (d->cur_ps && d->cur_ps->debug_name && strncmp(d->cur_ps->debug_name, "modelshader", 11) == 0) {
            const float *pc = (const float *)d->ps_consts.c;
            fprintf(stderr, "      [psc] c46.w=%.4f c49=(%.3f %.3f %.3f %.3f) c53=(%.3f %.3f %.3f %.3f) c54=(%.3f %.3f %.3f %.3f) c55.w=%.4f\n",
                    pc[46*4+3], pc[49*4], pc[49*4+1], pc[49*4+2], pc[49*4+3],
                    pc[53*4], pc[53*4+1], pc[53*4+2], pc[53*4+3],
                    pc[54*4], pc[54*4+1], pc[54*4+2], pc[54*4+3], pc[55*4+3]);
        }
        return;
    }
    auto stream_data = [&](int s) -> const u8 * {
        if (s == 0 && vb0_override) return vb0_override;
        D3D9Buf *b = d->cur_vb[s];
        if (!b) return NULL;
        return b->staging_va ? (const u8 *)gptr(b->staging_va) : (b->mtl ? (const u8 *)[b->mtl contents] : NULL);
    };
    auto stream_stride = [&](int s) -> u32 { return (s == 0 && stride0_override) ? stride0_override : d->cur_vb_stride[s]; };
    fprintf(stderr, "    [geom] pt=%u base=%d start=%u count=%u idx=%d decl=%d\n",
            pt, base_vtx, start, count, (int)indexed, vd->count);
    for (int s = 0; s < 8; s++) {
        if (!d->cur_vb[s]) continue;
        fprintf(stderr, "      [stream] %d va=%08x off=%u stride=%u\n", s,
                d->cur_vb[s]->guest_va, d->cur_vb_off[s], stream_stride(s));
    }
    for (int i = 0; i < vd->count; i++) {
        const D3D9VertElem &e = vd->elems[i];
        fprintf(stderr, "      [decl] stream=%u off=%u type=%u usage=%u idx=%u\n", e.stream, e.offset, e.type, e.usage, e.usage_idx);
    }
    u32 vcount = count;
    switch (pt) {
        case 1: vcount = count; break;
        case 2: vcount = count * 2; break;
        case 3: vcount = count + 1; break;
        case 4: vcount = count * 3; break;
        case 5: case 6: vcount = count + 2; break;
        default: break;
    }
    if (d->cur_vs && d->cur_vs->debug_name && (strstr(d->cur_vs->debug_name, "multiparticle") || strstr(d->cur_vs->debug_name, "espshaderalmask"))) {
        for (int i = 0; i < 20; i++)
            fprintf(stderr, "      c[%d]=(%.4f %.4f %.4f %.4f)\n", i,
                    d->vs_consts.c[i][0], d->vs_consts.c[i][1], d->vs_consts.c[i][2], d->vs_consts.c[i][3]);
        for (int i = 24; i < 28; i++)
            fprintf(stderr, "      c[%d]=(%.4f %.4f %.4f %.4f)\n", i,
                    d->vs_consts.c[i][0], d->vs_consts.c[i][1], d->vs_consts.c[i][2], d->vs_consts.c[i][3]);
        for (int i = 184; i < 190; i++)
            fprintf(stderr, "      c[%d]=(%.4f %.4f %.4f %.4f)\n", i,
                    d->vs_consts.c[i][0], d->vs_consts.c[i][1], d->vs_consts.c[i][2], d->vs_consts.c[i][3]);
    }
    for (u32 k = 0; k < vcount && k < 8; k++) {
        u32 vi = (indexed && ibdata) ? (is32 ? ((const u32 *)ibdata)[start + k] : ((const u16 *)ibdata)[start + k])
                                    : start + k;
        fprintf(stderr, "      v[%u]", vi);
        for (int i = 0; i < vd->count; i++) {
            const D3D9VertElem &e = vd->elems[i];
            if (!((e.usage == 0 || e.usage == 9) || e.usage == 5 || e.usage == 10 || e.usage == 7)) continue;
            const u8 *sd = stream_data(e.stream);
            u32 st = stream_stride(e.stream);
            if (!sd || !st) { fprintf(stderr, " u%d=(nostream)", e.usage); continue; }
            const u8 *vp = sd + (size_t)d->cur_vb_off[e.stream] + (size_t)(base_vtx + (s32)vi) * st + e.offset;
            if (e.type >= 1 && e.type <= 3) {
                float f[4] = {0, 0, 0, 0};
                for (int j = 0; j <= (e.type - 1) && j < 4; j++) memcpy(&f[j], vp + j * 4, 4);
                fprintf(stderr, " %s%d=(%.3f %.3f %.3f %.3f)", e.usage == 5 ? "uv" : (e.usage == 10 || e.usage == 7 ? "col" : "pos"), e.usage_idx, f[0], f[1], f[2], f[3]);
            } else if (e.type == 16) { /* HALF4 */
                u16 hh[4]; memcpy(hh, vp, 8);
                fprintf(stderr, " %s%d=(%.4f %.4f %.4f %.4f)", e.usage == 5 ? "uv" : (e.usage == 10 || e.usage == 7 ? "col" : "pos"), e.usage_idx,
                        half_to_float(hh[0]), half_to_float(hh[1]), half_to_float(hh[2]), half_to_float(hh[3]));
            } else {
                u32 raw = 0; memcpy(&raw, vp, 4);
                fprintf(stderr, " %s%d=%08x(t%u)", e.usage == 5 ? "uv" : "pos", e.usage_idx, raw, e.type);
            }
        }
        fprintf(stderr, "\n");
    }
}

static void dev_DrawPrimitive(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1), start = g_arg(c, 2), pcnt = g_arg(c, 3);
    if (pcnt == 0) { ret_stdcall(c, 0, 16); return; }
    {
        const u8 *vbd = (d->cur_vb[0] && d->cur_vb[0]->staging_va) ? (const u8 *)gptr(d->cur_vb[0]->staging_va)
                      : (d->cur_vb[0] && d->cur_vb[0]->mtl) ? (const u8 *)[d->cur_vb[0]->mtl contents] : NULL;
        if (vbd) dump_draw_geometry(d, pt, 0, start, pcnt, false, vbd, NULL, false, d->cur_vb_stride[0]);
    }
    if (trace_this_frame(d) && (pt == 6 || (d->cur_ps && d->cur_ps->debug_name && strstr(d->cur_ps->debug_name, "espshaderline")))) {
        fprintf(stderr, "    [DP] pt=%u start=%u pcnt=%u stride0=%u\n", pt, start, pcnt, d->cur_vb_stride[0]);
    }
    dev_bind_draw_state(d, 4);
    if (draw_hidden(d)) { ret_stdcall(c, 0, 16); return; }
    if (d->cur_enc) {
        if (pt == 6 /* D3DPT_TRIANGLEFAN */) {
            std::vector<u32> idx(pcnt * 3u);
            for (u32 i = 0; i < pcnt; i++) { idx[i*3+0] = start; idx[i*3+1] = start + i + 1u; idx[i*3+2] = start + i + 2u; }
            u32 roff = 0;
            id<MTLBuffer> ib = dev_ring_alloc(d, idx.data(), (u32)(idx.size() * 4u), &roff);
            [d->cur_enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:pcnt * 3u
                                    indexType:MTLIndexTypeUInt32 indexBuffer:ib indexBufferOffset:roff];
        } else {
            u32 vcnt = 0;
            MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &vcnt);
            [d->cur_enc drawPrimitives:mpt vertexStart:start vertexCount:vcnt];
        }
        d->draw_calls_frame++;
    }
    ret_stdcall(c, 0, 16);
}

static void dev_DrawIndexedPrimitive(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1); s32 base_vtx = (s32)g_arg(c, 2);
    u32 start_idx = g_arg(c, 5), pcnt = g_arg(c, 6);
    if (pcnt == 0 || !d->cur_ib || !d->cur_ib->mtl) { ret_stdcall(c, 0, 28); return; }
    {
        const u8 *vbd = (d->cur_vb[0] && d->cur_vb[0]->staging_va) ? (const u8 *)gptr(d->cur_vb[0]->staging_va)
                      : (d->cur_vb[0] && d->cur_vb[0]->mtl) ? (const u8 *)[d->cur_vb[0]->mtl contents] : NULL;
        const u8 *ibd = d->cur_ib->staging_va ? (const u8 *)gptr(d->cur_ib->staging_va) : (const u8 *)[d->cur_ib->mtl contents];
        if (vbd) dump_draw_geometry(d, pt, base_vtx, start_idx, pcnt, true, vbd, ibd, d->cur_ib->fmt == 102, d->cur_vb_stride[0]);
    }
    if (trace_this_frame(d) && (pt == 6 || (d->cur_ps && d->cur_ps->debug_name && strstr(d->cur_ps->debug_name, "espshaderline")))) {
        fprintf(stderr, "    [DIP] pt=%u base=%d start=%u pcnt=%u stride0=%u\n", pt, base_vtx, start_idx, pcnt, d->cur_vb_stride[0]);
    }
    dev_bind_draw_state(d, 4);
    if (draw_hidden(d)) { ret_stdcall(c, 0, 28); return; }
    if (d->cur_enc) {
        d->cur_ib->ever_drawn = true;
        bool is32 = (d->cur_ib->fmt == 102 /* D3DFMT_INDEX32 */);
        if (pt == 6 /* D3DPT_TRIANGLEFAN */) {
            const u8 *src_raw = d->cur_ib->staging_va ? (const u8 *)gptr(d->cur_ib->staging_va) : (const u8 *)[d->cur_ib->mtl contents];
            std::vector<u32> idx(pcnt * 3u);
            auto rd = [&](u32 k) -> u32 {
                return is32 ? ((const u32 *)src_raw)[start_idx + k] : (u32)((const u16 *)src_raw)[start_idx + k];
            };
            u32 i0 = rd(0);
            for (u32 i = 0; i < pcnt; i++) { idx[i*3+0] = i0; idx[i*3+1] = rd(i + 1u); idx[i*3+2] = rd(i + 2u); }
            u32 roff = 0;
            id<MTLBuffer> ib = dev_ring_alloc(d, idx.data(), (u32)(idx.size() * 4u), &roff);
            [d->cur_enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:pcnt * 3u
                                    indexType:MTLIndexTypeUInt32 indexBuffer:ib indexBufferOffset:roff
                                instanceCount:1 baseVertex:base_vtx baseInstance:0];
        } else {
            u32 icnt = 0;
            MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &icnt);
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
        }
        d->draw_calls_frame++;
    }
    ret_stdcall(c, 0, 28);
}

static void dev_DrawPrimitiveUP(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1), pcnt = g_arg(c, 2), data_va = g_arg(c, 3), stride = g_arg(c, 4);
    if (pcnt == 0 || !data_va || !stride) { ret_stdcall(c, 0, 20); return; }
    if (trace_this_frame(d) && (pt == 6 || (d->cur_ps && d->cur_ps->debug_name && strstr(d->cur_ps->debug_name, "espshaderline")))) {
        const float *f = (const float *)gptr(data_va);
        const u32 *dw = (const u32 *)gptr(data_va);
        fprintf(stderr, "    [DPUP] pt=%u pcnt=%u stride=%u v0=(%.2f,%.2f,%.2f 0x%08x)\n",
                pt, pcnt, stride, f[0], f[1], f[2], stride >= 16 ? dw[3] : 0u);
    }
    u32 saved_stride = d->cur_vb_stride[0];
    d->cur_vb_stride[0] = stride;
    dump_draw_geometry(d, pt, 0, 0, pcnt, false, (const u8 *)gptr(data_va), NULL, false, stride);
    dev_bind_draw_state(d, 0);
    if (draw_hidden(d)) { d->cur_vb_stride[0] = saved_stride; ret_stdcall(c, 0, 20); return; }
    if (d->cur_enc) {
        u32 vcnt = 0;
        MTLPrimitiveType mpt = (pt == 6) ? MTLPrimitiveTypeTriangle : d3d9_prim_to_mtl(pt, pcnt, &vcnt);
        if (pt == 6) vcnt = pcnt + 2u;
        u32 bytes = vcnt * stride;
        if (bytes <= 4096) {
            [d->cur_enc setVertexBytes:gptr(data_va) length:bytes atIndex:0];
        } else {
            u32 roff = 0;
            id<MTLBuffer> tmp = dev_ring_alloc(d, gptr(data_va), bytes, &roff);
            [d->cur_enc setVertexBuffer:tmp offset:roff atIndex:0];
        }
        d->enc_vb[0] = nil; d->enc_vb_off[0] = (NSUInteger)-1;
        if (pt == 6 /* D3DPT_TRIANGLEFAN */) {
            std::vector<u32> idx(pcnt * 3u);
            for (u32 i = 0; i < pcnt; i++) { idx[i*3+0] = 0; idx[i*3+1] = i + 1u; idx[i*3+2] = i + 2u; }
            u32 roff = 0;
            id<MTLBuffer> ib = dev_ring_alloc(d, idx.data(), (u32)(idx.size() * 4u), &roff);
            [d->cur_enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:pcnt * 3u
                                    indexType:MTLIndexTypeUInt32 indexBuffer:ib indexBufferOffset:roff];
        } else {
            [d->cur_enc drawPrimitives:mpt vertexStart:0 vertexCount:vcnt];
        }
        d->draw_calls_frame++;
    }
    d->cur_vb_stride[0] = saved_stride;
    ret_stdcall(c, 0, 20);
}

static void dev_DrawIndexedPrimitiveUP(XCtx *c, void *u) {
    /* (this, pt, minVtx, numVtx, pcnt, idxData, idxFmt, vtxData, vtxStride) = 36 bytes */
    D3D9Device *d = (D3D9Device *)u;
    u32 pt = g_arg(c, 1), min_vtx = g_arg(c, 2), num_vtx = g_arg(c, 3), pcnt = g_arg(c, 4);
    u32 idx_va = g_arg(c, 5), idx_fmt = g_arg(c, 6), vtx_va = g_arg(c, 7), stride = g_arg(c, 8);
    if (pcnt == 0 || !idx_va || !vtx_va || !stride) { ret_stdcall(c, 0, 36); return; }
    u32 saved_stride = d->cur_vb_stride[0];
    d->cur_vb_stride[0] = stride;
    dump_draw_geometry(d, pt, (s32)min_vtx, 0, pcnt, true, (const u8 *)gptr(vtx_va), (const u8 *)gptr(idx_va), idx_fmt == 102, stride);
    dev_bind_draw_state(d, 0);
    if (draw_hidden(d)) { d->cur_vb_stride[0] = saved_stride; ret_stdcall(c, 0, 36); return; }
    if (d->cur_enc) {
        u32 vbytes = (min_vtx + num_vtx) * stride;
        if (vbytes <= 4096) {
            [d->cur_enc setVertexBytes:gptr(vtx_va) length:vbytes atIndex:0];
        } else {
            u32 roff = 0;
            id<MTLBuffer> vbuf = dev_ring_alloc(d, gptr(vtx_va), vbytes, &roff);
            [d->cur_enc setVertexBuffer:vbuf offset:roff atIndex:0];
        }
        d->enc_vb[0] = nil; d->enc_vb_off[0] = (NSUInteger)-1;
        bool is32 = (idx_fmt == 102);
        if (pt == 6 /* D3DPT_TRIANGLEFAN */) {
            const u8 *src_raw = (const u8 *)gptr(idx_va);
            std::vector<u32> idx(pcnt * 3u);
            auto rd = [&](u32 k) -> u32 { return is32 ? ((const u32 *)src_raw)[k] : (u32)((const u16 *)src_raw)[k]; };
            u32 i0 = rd(0);
            for (u32 i = 0; i < pcnt; i++) { idx[i*3+0] = i0; idx[i*3+1] = rd(i + 1u); idx[i*3+2] = rd(i + 2u); }
            u32 roff = 0;
            id<MTLBuffer> ibuf = dev_ring_alloc(d, idx.data(), (u32)(idx.size() * 4u), &roff);
            [d->cur_enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:pcnt * 3u
                                    indexType:MTLIndexTypeUInt32 indexBuffer:ibuf indexBufferOffset:roff];
        } else {
            u32 icnt = 0;
            MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, pcnt, &icnt);
            u32 ibytes = icnt * (is32 ? 4u : 2u);
            u32 iroff = 0;
            id<MTLBuffer> ibuf = dev_ring_alloc(d, gptr(idx_va), ibytes, &iroff);
            [d->cur_enc drawIndexedPrimitives:mpt indexCount:icnt
                                    indexType:(is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16)
                                  indexBuffer:ibuf indexBufferOffset:iroff];
        }
        d->draw_calls_frame++;
    }
    d->cur_vb_stride[0] = saved_stride;
    ret_stdcall(c, 0, 36);
}

static id<MTLRenderPipelineState> dev_get_blit_pso(D3D9Device *d, MTLPixelFormat fmt) {
    uint64_t key = (uint64_t)fmt;
    auto it = d->blit_pso_cache.find(key);
    if (it != d->blit_pso_cache.end()) return it->second;
    if (!d->blit_vs || !d->blit_ps) return nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = d->blit_vs;
    pd.fragmentFunction = d->blit_ps;
    pd.colorAttachments[0].pixelFormat = fmt;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [d->dev newRenderPipelineStateWithDescriptor:pd error:&err];
    d->blit_pso_cache[key] = pso;
    return pso;
}

static void dev_UpdateSurface(XCtx *c, void *u) {
    /* (this, pSourceSurface, pSourceRect, pDestinationSurface, pDestPoint) = 20 bytes */
    D3D9Device *d = (D3D9Device *)u;
    D3D9Surface *ss = lookup_surf(g_arg(c, 1));
    u32 srect_va = g_arg(c, 2);
    D3D9Surface *sd = lookup_surf(g_arg(c, 3));
    u32 dpt_va   = g_arg(c, 4);
    if (ss && sd) {
        if (ss->is_backbuffer || sd->is_backbuffer) dev_ensure_cmd(d);
        if (trace_this_frame(d)) {
            fprintf(stderr, "  [UpdateSurface] src=%p(%ux%u) -> dst=%p(%ux%u)\n", ss, ss->w, ss->h, sd, sd->w, sd->h);
        }
        u32 sx = 0, sy = 0, sw = ss->w >> ss->level, sh = ss->h >> ss->level;
        if (!sw) sw = 1;
        if (!sh) sh = 1;
        if (srect_va) {
            sx = M32(srect_va + 0); sy = M32(srect_va + 4);
            sw = M32(srect_va + 8) - sx; sh = M32(srect_va + 12) - sy;
        }
        u32 dx = dpt_va ? M32(dpt_va + 0) : 0;
        u32 dy = dpt_va ? M32(dpt_va + 4) : 0;
        if (ss->staging_va && sd->mtl && sd->mtl.storageMode != MTLStorageModePrivate && sx == 0 && sy == 0 && dx == 0 && dy == 0) {
            u32 pitch = ss->pitch ? ss->pitch : d3d9_fmt_pitch(sd->fmt, sw);
            u32 bytes = d3d9_fmt_surface_bytes(sd->fmt, sw, sh);
            [sd->mtl replaceRegion:MTLRegionMake2D(0, 0, sw, sh) mipmapLevel:sd->level slice:sd->slice
                         withBytes:gptr(ss->staging_va) bytesPerRow:pitch bytesPerImage:bytes];
            sd->staging_valid = false;
            if (sd->parent && sd->level == 0 && sd->slice == 0) {
                sd->parent->content_hash = bayo_hash_tex_mip0((const u8 *)gptr(ss->staging_va), bytes, sw, sh);
            }
        } else if (ss->mtl && sd->mtl && ss->mtl.pixelFormat == sd->mtl.pixelFormat) {
            u32 mw = (u32)sd->mtl.width >> sd->level; if (!mw) mw = 1;
            u32 mh = (u32)sd->mtl.height >> sd->level; if (!mh) mh = 1;
            if (dx + sw > mw) sw = (dx < mw) ? (mw - dx) : 0;
            if (dy + sh > mh) sh = (dy < mh) ? (mh - dy) : 0;
            if (sw && sh) {
                dev_end_encoder(d);
                dev_ensure_cmd(d);
                id<MTLBlitCommandEncoder> blit = [d->cur_cmd blitCommandEncoder];
                [blit copyFromTexture:ss->mtl sourceSlice:ss->slice sourceLevel:ss->level
                         sourceOrigin:MTLOriginMake(sx, sy, 0) sourceSize:MTLSizeMake(sw, sh, 1)
                            toTexture:sd->mtl destinationSlice:sd->slice destinationLevel:sd->level
                    destinationOrigin:MTLOriginMake(dx, dy, 0)];
                if (sd->mtl.storageMode == MTLStorageModeManaged) [blit synchronizeResource:sd->mtl];
                [blit endEncoding];
                sd->staging_valid = false;
            }
        }
    }
    ret_stdcall(c, 0, 20);
}

static void dev_StretchRect(XCtx *c, void *u) {
    /* (this, pSourceSurface, pSourceRect, pDestSurface, pDestRect, Filter) = 24 bytes */
    D3D9Device *d = (D3D9Device *)u;
    D3D9Surface *ss = lookup_surf(g_arg(c, 1));
    u32 srect_va = g_arg(c, 2);
    D3D9Surface *sd = lookup_surf(g_arg(c, 3));
    u32 drect_va = g_arg(c, 4);
    if (ss && sd) {
        if (ss->is_backbuffer || sd->is_backbuffer) dev_ensure_cmd(d);
        if (trace_this_frame(d)) {
            fprintf(stderr, "  [StretchRect] src=%p(%ux%u bb=%d) -> dst=%p(%ux%u bb=%d) sr=%x dr=%x\n",
                    ss, ss->w, ss->h, (int)ss->is_backbuffer, sd, sd->w, sd->h, (int)sd->is_backbuffer, srect_va, drect_va);
        }
    }
    if (ss && sd && ss->mtl && sd->mtl) {
        u32 sw = (u32)(ss->mtl.width  >> ss->level); if (!sw) sw = 1;
        u32 sh = (u32)(ss->mtl.height >> ss->level); if (!sh) sh = 1;
        u32 dw = (u32)(sd->mtl.width  >> sd->level); if (!dw) dw = 1;
        u32 dh = (u32)(sd->mtl.height >> sd->level); if (!dh) dh = 1;
        bool bb_scaled = (ss->is_backbuffer && d->bb_req_w && d->bb_req_h && (d->bb_req_w != sw || d->bb_req_h != sh)) ||
                         (sd->is_backbuffer && d->bb_req_w && d->bb_req_h && (d->bb_req_w != dw || d->bb_req_h != dh));
        if (!srect_va && !drect_va && !bb_scaled && ss->mtl.pixelFormat == sd->mtl.pixelFormat && sw == dw && sh == dh) {
            dev_end_encoder(d);
            dev_ensure_cmd(d);
            id<MTLBlitCommandEncoder> blit = [d->cur_cmd blitCommandEncoder];
            [blit copyFromTexture:ss->mtl sourceSlice:ss->slice sourceLevel:ss->level
                     sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(sw, sh, 1)
                        toTexture:sd->mtl destinationSlice:sd->slice destinationLevel:sd->level
                destinationOrigin:MTLOriginMake(0,0,0)];
            if (sd->mtl.mipmapLevelCount > 1 && sd->level == 0 &&
                (!sd->parent || !sd->parent->is_cube || sd->slice == 5)) {
                [blit generateMipmapsForTexture:sd->mtl];
            }
            if (sd->mtl.storageMode == MTLStorageModeManaged) [blit synchronizeResource:sd->mtl];
            [blit endEncoding];
            sd->staging_valid = false;
        } else {
            /* Full hardware-scaled Metal render-pass blit (handles downscale blur, format conversion, sub-rects, and non-RT targets!) */
            dev_end_encoder(d);
            dev_ensure_cmd(d);
            id<MTLRenderPipelineState> pso = dev_get_blit_pso(d, sd->mtl.pixelFormat);
            if (pso) {
                bool use_tmp = !(sd->mtl.usage & MTLTextureUsageRenderTarget);
                id<MTLTexture> rt_tex = sd->mtl;
                u32 rt_lvl = sd->level, rt_slc = sd->slice;
                if (use_tmp) {
                    MTLTextureDescriptor *ttd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sd->mtl.pixelFormat width:dw height:dh mipmapped:NO];
                    ttd.storageMode = MTLStorageModePrivate;
                    ttd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                    rt_tex = [d->dev newTextureWithDescriptor:ttd];
                    rt_lvl = 0; rt_slc = 0;
                }
                float u0 = 0.0f, v0 = 0.0f, u1 = 1.0f, v1 = 1.0f;
                if (ss->is_backbuffer && d->bb_req_w && d->bb_req_h) {
                    double s = 1.0, ox = 0.0, oy = 0.0;
                    dev_backbuffer_fit(d, sw, sh, &s, &ox, &oy);
                    double sl = srect_va ? (double)(s32)M32(srect_va + 0) : 0.0;
                    double st = srect_va ? (double)(s32)M32(srect_va + 4) : 0.0;
                    double sr = srect_va ? (double)(s32)M32(srect_va + 8) : (double)d->bb_req_w;
                    double sb = srect_va ? (double)(s32)M32(srect_va + 12) : (double)d->bb_req_h;
                    u0 = (float)((ox + sl * s) / (double)sw);
                    v0 = (float)((oy + st * s) / (double)sh);
                    u1 = (float)((ox + sr * s) / (double)sw);
                    v1 = (float)((oy + sb * s) / (double)sh);
                } else if (srect_va && sw && sh) {
                    u32 slw = (ss->w >> ss->level); if (!slw) slw = 1;
                    u32 slh = (ss->h >> ss->level); if (!slh) slh = 1;
                    u0 = (float)(s32)M32(srect_va + 0) / (float)slw;
                    v0 = (float)(s32)M32(srect_va + 4) / (float)slh;
                    u1 = (float)(s32)M32(srect_va + 8) / (float)slw;
                    v1 = (float)(s32)M32(srect_va + 12) / (float)slh;
                }
                bool force_bb_clear = (sd->is_backbuffer && !use_tmp && !d->bb_cleared_this_frame);
                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = rt_tex;
                rpd.colorAttachments[0].level   = rt_lvl;
                rpd.colorAttachments[0].slice   = rt_slc;
                rpd.colorAttachments[0].loadAction  = force_bb_clear ? MTLLoadActionClear : ((drect_va || sd->is_backbuffer) && !use_tmp ? MTLLoadActionLoad : MTLLoadActionDontCare);
                rpd.colorAttachments[0].clearColor  = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                if (sd->is_backbuffer && !use_tmp) d->bb_cleared_this_frame = true;
                id<MTLRenderCommandEncoder> enc = [d->cur_cmd renderCommandEncoderWithDescriptor:rpd];
                if (sd->is_backbuffer && d->bb_req_w && d->bb_req_h) {
                    double s = 1.0, ox = 0.0, oy = 0.0;
                    dev_backbuffer_fit(d, dw, dh, &s, &ox, &oy);
                    double dl = drect_va ? (double)(s32)M32(drect_va + 0) : 0.0;
                    double dt = drect_va ? (double)(s32)M32(drect_va + 4) : 0.0;
                    double dr = drect_va ? (double)(s32)M32(drect_va + 8) : (double)d->bb_req_w;
                    double db = drect_va ? (double)(s32)M32(drect_va + 12) : (double)d->bb_req_h;
                    MTLViewport vp = { ox + dl * s, oy + dt * s, (dr - dl) * s, (db - dt) * s, 0.0, 1.0 };
                    [enc setViewport:vp];
                } else if (drect_va) {
                    double ds = (sd->parent && sd->parent->rt_scale > 1) ? (double)sd->parent->rt_scale : 1.0;
                    double dl = (double)(s32)M32(drect_va + 0) * ds, dt = (double)(s32)M32(drect_va + 4) * ds;
                    double dr = (double)(s32)M32(drect_va + 8) * ds, db = (double)(s32)M32(drect_va + 12) * ds;
                    MTLViewport vp = { dl, dt, dr - dl, db - dt, 0.0, 1.0 };
                    [enc setViewport:vp];
                }
                float uv_rect[4] = { u0, v0, u1, v1 };
                [enc setRenderPipelineState:pso];
                [enc setVertexBytes:uv_rect length:sizeof(uv_rect) atIndex:0];
                [enc setFragmentTexture:ss->mtl atIndex:0];
                [enc setFragmentSamplerState:d->default_sampler atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                if (use_tmp || sd->mtl.storageMode == MTLStorageModeManaged) {
                    id<MTLBlitCommandEncoder> blit = [d->cur_cmd blitCommandEncoder];
                    if (use_tmp) {
                        [blit copyFromTexture:rt_tex sourceSlice:0 sourceLevel:0
                                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(dw, dh, 1)
                                    toTexture:sd->mtl destinationSlice:sd->slice destinationLevel:sd->level
                            destinationOrigin:MTLOriginMake(0, 0, 0)];
                        if (sd->mtl.mipmapLevelCount > 1 && sd->level == 0 &&
                            (!sd->parent || !sd->parent->is_cube || sd->slice == 5)) {
                            [blit generateMipmapsForTexture:sd->mtl];
                        }
                    }
                    if (sd->mtl.storageMode == MTLStorageModeManaged) [blit synchronizeResource:sd->mtl];
                    [blit endEncoding];
                }
                sd->staging_valid = false;
            }
        }
    }
    ret_stdcall(c, 0, 24);
}

static void dev_GetRenderTargetData(XCtx *c, void *u) {
    D3D9Device *d = (D3D9Device *)u;
    D3D9Surface *ss = lookup_surf(g_arg(c, 1));
    D3D9Surface *sd = lookup_surf(g_arg(c, 2));
    if (ss && sd && ss->mtl && sd->mtl && ss->mtl.pixelFormat == sd->mtl.pixelFormat) {
        u32 sw = (u32)(ss->mtl.width  >> ss->level); if (!sw) sw = 1;
        u32 sh = (u32)(ss->mtl.height >> ss->level); if (!sh) sh = 1;
        u32 dw = (u32)(sd->mtl.width  >> sd->level); if (!dw) dw = 1;
        u32 dh = (u32)(sd->mtl.height >> sd->level); if (!dh) dh = 1;
        u32 cw = sw < dw ? sw : dw, ch = sh < dh ? sh : dh;
        dev_end_encoder(d);
        dev_ensure_cmd(d);
        id<MTLBlitCommandEncoder> blit = [d->cur_cmd blitCommandEncoder];
        [blit copyFromTexture:ss->mtl sourceSlice:ss->slice sourceLevel:ss->level
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1)
                    toTexture:sd->mtl destinationSlice:sd->slice destinationLevel:sd->level
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        if (sd->mtl.storageMode == MTLStorageModeManaged) [blit synchronizeResource:sd->mtl];
        [blit endEncoding];
        sd->staging_valid = false;
    }
    ret_stdcall(c, 0, 12);
}

static void dev_ColorFill(XCtx *c, void *u) {
    /* (this, pSurface, pRect, color) = 16 bytes */
    D3D9Device *d = (D3D9Device *)u;
    D3D9Surface *sd = lookup_surf(g_arg(c, 1));
    u32 col = g_arg(c, 3);
    if (sd && sd->is_backbuffer) dev_ensure_cmd(d);
    if (sd && sd->mtl && (sd->mtl.usage & MTLTextureUsageRenderTarget)) {
        dev_end_encoder(d);
        dev_ensure_cmd(d);
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = sd->mtl;
        rpd.colorAttachments[0].level   = sd->level;
        rpd.colorAttachments[0].slice   = sd->slice;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(
            ((col >> 16) & 0xFF) / 255.0, ((col >> 8) & 0xFF) / 255.0,
            (col & 0xFF) / 255.0, ((col >> 24) & 0xFF) / 255.0);
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [d->cur_cmd renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
    }
    ret_stdcall(c, 0, 16);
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
struct BayoDispMode { u32 w, h, hz; };
static const std::vector<BayoDispMode> &bayo_get_display_modes(void) {
    static std::vector<BayoDispMode> modes;
    static int cached_w = 0, cached_h = 0;
    bayo_probe_native_display();
    if (!modes.empty() && cached_w == g_display_w && cached_h == g_display_h) return modes;
    modes.clear();
    cached_w = g_display_w; cached_h = g_display_h;

    auto add_mode = [&](u32 w, u32 h) {
        if (w < 640 || h < 480) return;
        if (g_display_w > 0 && g_display_h > 0 && ((int)w > g_display_w || (int)h > g_display_h)) return;
        for (const auto &m : modes) if (m.w == w && m.h == h) return;
        modes.push_back({ w, h, (u32)(g_display_hz > 0 ? g_display_hz : 60) });
    };

    /* 1. Exact native Mac Retina display resolution first! */
    if (g_display_w > 0 && g_display_h > 0) {
        add_mode((u32)g_display_w, (u32)g_display_h);
        /* Also offer exact 16:9 at native display width/height if display isn't already 16:9 */
        u32 h169 = ((u32)((double)g_display_w * 9.0 / 16.0)) & ~1u;
        if (h169 <= (u32)g_display_h && h169 >= 720) add_mode((u32)g_display_w, h169);
        u32 w169 = ((u32)((double)g_display_h * 16.0 / 9.0)) & ~1u;
        if (w169 <= (u32)g_display_w && w169 >= 1280) add_mode(w169, (u32)g_display_h);
    }

    /* 2. Query real macOS SDL3 fullscreen display modes */
    SDL_DisplayID did = g_sdl_window ? SDL_GetDisplayForWindow(g_sdl_window) : SDL_GetPrimaryDisplay();
    if (!did) did = SDL_GetPrimaryDisplay();
    int cnt = 0;
    SDL_DisplayMode **sdl_modes = did ? SDL_GetFullscreenDisplayModes(did, &cnt) : NULL;
    if (sdl_modes) {
        for (int i = 0; i < cnt; i++) {
            if (!sdl_modes[i]) continue;
            float dens = sdl_modes[i]->pixel_density > 0.0f ? sdl_modes[i]->pixel_density : 1.0f;
            u32 pw = (u32)lroundf((float)sdl_modes[i]->w * dens);
            u32 ph = (u32)lroundf((float)sdl_modes[i]->h * dens);
            add_mode(pw, ph);
        }
        SDL_free(sdl_modes);
    }

    /* 3. Clean standard 16:9 and 16:10 presets up to native display size */
    static const u32 std_modes[][2] = {
        { 3840, 2160 }, { 3456, 2234 }, { 3456, 2160 },
        { 3024, 1964 }, { 3024, 1890 }, { 2560, 1600 }, { 2560, 1440 },
        { 1920, 1200 }, { 1920, 1080 }, { 1600, 900 }, { 1440, 900 },
        { 1280, 800 }, { 1280, 720 }
    };
    for (const auto &sm : std_modes) add_mode(sm[0], sm[1]);
    if (modes.empty()) modes.push_back({ 1280, 720, 60 });
    return modes;
}

static void dev_apply_present_params(D3D9Device *d, u32 pp_va, bool is_reset) {
    if (!d) return;
    bayo_probe_native_display();
    u32 req_w = pp_va ? M32(pp_va + 0) : 0;
    u32 req_h = pp_va ? M32(pp_va + 4) : 0;
    u32 windowed = pp_va ? M32(pp_va + 32) : 1;
    u32 interval = pp_va ? M32(pp_va + 52) : 1;
    if (!req_w) req_w = (u32)g_display_w;
    if (!req_h) req_h = (u32)g_display_h;

    /* On initial CreateDevice*, stay in our configured startup mode (native fullscreen by default).
     * On Reset/ResetEx (Display Settings menu changes), flush pending commands and honor Fullscreen / Borderless / Windowed! */
    if (is_reset) {
        dev_end_encoder(d);
        if (d->cur_cmd) {
            [d->cur_cmd commit];
            [d->cur_cmd waitUntilCompleted];
            d->cur_cmd = nil;
        }
        d->cur_drawable = nil;
        d->bb_cleared_this_frame = false;
        static int s_reset_cnt = 0;
        bool want_fs = (!windowed) || g_guest_borderless;
        if (++s_reset_cnt == 1 && g_start_windowed) want_fs = false;
        bayo_apply_window_mode(want_fs, (int)req_w, (int)req_h);
    }
    if (d->layer) {
        d->layer.displaySyncEnabled = (interval != 0x80000000u);
        if (g_win_width > 0 && g_win_height > 0) {
            d->layer.drawableSize = CGSizeMake((CGFloat)g_win_width, (CGFloat)g_win_height);
        }
    }
    bayo_hrr_set_display_hz(g_display_hz, g_display_hz_milli, (interval != 0x80000000u) ? 1 : 0);
    if (is_reset) bayo_hrr_restart_pacing();
    d->bb_req_w = req_w;
    d->bb_req_h = req_h;
    if (d->backbuffer) {
        d->backbuffer->w = (u32)g_win_width;
        d->backbuffer->h = (u32)g_win_height;
    }
    dev_resize_default_depth(d, (u32)g_win_width, (u32)g_win_height);
    if (is_reset) {
        dev_end_encoder(d);
        d->cur_rt[0] = d->backbuffer;
        d->cur_rt[1] = d->cur_rt[2] = d->cur_rt[3] = NULL;
        d->cur_ds = d->default_depth;
        d->vp_x = 0; d->vp_y = 0; d->vp_w = req_w; d->vp_h = req_h;
        d->pass_dirty = true;
        fprintf(stderr, "[d3d9] Reset(req=%ux%u, windowed=%u, borderless=%d, vsync=%d -> drawable=%dx%d)\n",
                req_w, req_h, windowed, (int)g_guest_borderless, (int)(interval != 0x80000000u), g_win_width, g_win_height);
    }
}

static void dev_GetDisplayMode(XCtx *c, void *u) {
    /* (this, iSwapChain, pMode[16 bytes]) = 12 bytes */
    (void)u; u32 out = g_arg(c, 2);
    bayo_probe_native_display();
    if (out) { M32(out + 0) = (u32)g_display_w; M32(out + 4) = (u32)g_display_h; M32(out + 8) = (u32)(g_display_hz > 0 ? g_display_hz : 60); M32(out + 12) = D3DFMT_X8R8G8B8; }
    ret_stdcall(c, 0, 12);
}
static void dev_GetDisplayModeEx(XCtx *c, void *u) {
    /* (this, iSwapChain, pMode[24 bytes], pRotation) = 16 bytes */
    (void)u; u32 out = g_arg(c, 2), rot = g_arg(c, 3);
    bayo_probe_native_display();
    if (out) {
        M32(out + 0) = 24; M32(out + 4) = (u32)g_display_w; M32(out + 8) = (u32)g_display_h;
        M32(out + 12) = (u32)(g_display_hz > 0 ? g_display_hz : 60); M32(out + 16) = D3DFMT_X8R8G8B8; M32(out + 20) = 1;
    }
    if (rot) M32(rot) = 1;
    ret_stdcall(c, 0, 16);
}
static void dev_Reset(XCtx *c, void *u) {
    /* (this, pPresentationParameters) = 8 bytes */
    dev_apply_present_params((D3D9Device *)u, g_arg(c, 1), true);
    ret_stdcall(c, 0, 8);
}
static void dev_ResetEx(XCtx *c, void *u) {
    /* (this, pPresentationParameters, pFullscreenDisplayMode) = 12 bytes */
    dev_apply_present_params((D3D9Device *)u, g_arg(c, 1), true);
    ret_stdcall(c, 0, 12);
}

static void d3d9_GetAdapterModeCount(XCtx *c, void *u) {
    (void)u;
    ret_stdcall(c, (u32)bayo_get_display_modes().size(), 12);
}
static void d3d9_EnumAdapterModes(XCtx *c, void *u) {
    (void)u; u32 mode = g_arg(c, 3), out = g_arg(c, 4);
    const auto &modes = bayo_get_display_modes();
    if (mode < modes.size() && out) {
        M32(out + 0) = modes[mode].w; M32(out + 4) = modes[mode].h;
        M32(out + 8) = modes[mode].hz; M32(out + 12) = D3DFMT_X8R8G8B8;
        ret_stdcall(c, 0, 20); return;
    }
    ret_stdcall(c, 0x8876086Cu, 20);
}
static void d3d9_GetAdapterDisplayMode(XCtx *c, void *u) {
    (void)u; u32 out = g_arg(c, 2);
    bayo_probe_native_display();
    if (out) { M32(out) = (u32)g_display_w; M32(out + 4) = (u32)g_display_h; M32(out + 8) = (u32)(g_display_hz > 0 ? g_display_hz : 60); M32(out + 12) = D3DFMT_X8R8G8B8; }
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

    /* Compile our AOT-translated Bayonetta Metal shaders into an in-process MTLLibrary! */
    NSString *res_dir = [[NSBundle mainBundle] resourcePath];
    NSString *exe_dir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
    NSString *bundle_metal = res_dir ? [res_dir stringByAppendingPathComponent:@"bayonetta_shaders.metal"] : nil;
    NSString *exe_metal    = exe_dir ? [exe_dir stringByAppendingPathComponent:@"bayonetta_shaders.metal"] : nil;
    NSString *exe_res_metal = exe_dir ? [[exe_dir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Resources/bayonetta_shaders.metal"] : nil;
    const char *candidates[] = {
        bundle_metal ? bundle_metal.UTF8String : NULL,
        exe_metal ? exe_metal.UTF8String : NULL,
        exe_res_metal ? exe_res_metal.UTF8String : NULL,
        "bayonetta_shaders.metal",
        "../Resources/bayonetta_shaders.metal",
    };
    for (int i = 0; i < 5 && !d->shader_lib; i++) {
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
                NSString *idx_path = [[p stringByDeletingLastPathComponent]
                                      stringByAppendingPathComponent:@"bayonetta_shaders_index.tsv"];
                bayo_load_shader_index_tsv(idx_path.UTF8String);
            }
        }
    }
    if (d->shader_lib) {
        d->ff_vs   = [d->shader_lib newFunctionWithName:@"bayo_ff_vs"];
        d->ff_ps   = [d->shader_lib newFunctionWithName:@"bayo_ff_ps"];
        d->blit_vs = [d->shader_lib newFunctionWithName:@"bayo_blit_vs"];
        d->blit_ps = [d->shader_lib newFunctionWithName:@"bayo_blit_ps"];
    }

    /* Create 1x1 white fallback 2D & Cube textures + dummy {0,0,0,1} vertex attr buffer + linear sampler */
    MTLTextureDescriptor *wtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
    d->dummy_white_tex = [d->dev newTextureWithDescriptor:wtd];
    u32 white = 0xFFFFFFFFu;
    [d->dummy_white_tex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&white bytesPerRow:4];
    MTLTextureDescriptor *ctd = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm size:1 mipmapped:NO];
    d->dummy_cube_tex = [d->dev newTextureWithDescriptor:ctd];
    for (NSUInteger face = 0; face < 6; face++) {
        [d->dummy_cube_tex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 slice:face withBytes:&white bytesPerRow:4 bytesPerImage:4];
    }
    float dummy_attr[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    d->dummy_attr_buf = [d->dev newBufferWithBytes:dummy_attr length:16 options:MTLResourceStorageModeShared];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeRepeat;
    sd.tAddressMode = MTLSamplerAddressModeRepeat;
    d->default_sampler = [d->dev newSamplerStateWithDescriptor:sd];

    /* Default sampler states (D3D9 spec: WRAP, POINT, POINT, MIP=NONE, ANISO=1) */
    for (int s = 0; s < 20; s++) {
        d->samp[s][1] = 1; /* ADDRESSU = WRAP */
        d->samp[s][2] = 1; /* ADDRESSV = WRAP */
        d->samp[s][3] = 1; /* ADDRESSW = WRAP */
        d->samp[s][5] = 1; /* MAGFILTER = POINT */
        d->samp[s][6] = 1; /* MINFILTER = POINT */
        d->samp[s][7] = 0; /* MIPFILTER = NONE */
        d->samp[s][10] = 1; /* MAXANISOTROPY = 1 */
    }
    /* Default render states */
    d->rs[7]   = 1;    /* D3DRS_ZENABLE */
    d->rs[14]  = 1;    /* D3DRS_ZWRITEENABLE */
    d->rs[22]  = 3;    /* D3DRS_CULLMODE = CCW */
    d->rs[23]  = 4;    /* D3DRS_ZFUNC = LESSEQUAL */
    d->rs[168] = 0xFu; /* D3DRS_COLORWRITEENABLE = RGBA */
    d->rs[190] = 0xFu; /* D3DRS_COLORWRITEENABLE1 */
    d->rs[191] = 0xFu; /* D3DRS_COLORWRITEENABLE2 */
    d->rs[192] = 0xFu; /* D3DRS_COLORWRITEENABLE3 */
    d->rs[193] = 0xFFFFFFFFu; /* D3DRS_BLENDFACTOR */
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
    vt[8]   = dev_GetDisplayMode;
    vt[9]   = c_ok8;  /* GetCreationParameters */
    vt[10]  = c_ok16; /* SetCursorProperties */
    vt[11]  = c_ok16; /* SetCursorPosition */
    vt[12]  = c_ok8;  /* ShowCursor */
    vt[13]  = c_ok12; /* CreateAdditionalSwapChain */
    vt[14]  = c_ok12; /* GetSwapChain */
    vt[15]  = c_ok4;  /* GetNumberOfSwapChains */
    vt[16]  = dev_Reset;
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
    vt[30]  = dev_UpdateSurface;
    vt[31]  = dev_UpdateTexture;
    vt[32]  = dev_GetRenderTargetData;
    vt[33]  = c_ok12; /* GetFrontBufferData */
    vt[34]  = dev_StretchRect;
    vt[35]  = dev_ColorFill;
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
    vt[55]  = dev_SetClipPlane;
    vt[56]  = dev_GetClipPlane;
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
    vt[132] = dev_ResetEx;
    vt[133] = dev_GetDisplayModeEx;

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
    bayo_probe_native_display();
    u32 out = g_arg(c, 2), rot = g_arg(c, 3);
    if (out) {
        M32(out + 0)  = 24; /* Size */
        M32(out + 4)  = (u32)g_display_w;
        M32(out + 8)  = (u32)g_display_h;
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
    const auto &modes = bayo_get_display_modes();
    if (mode < modes.size() && out) {
        M32(out + 0) = 24; M32(out + 4) = modes[mode].w; M32(out + 8) = modes[mode].h;
        M32(out + 12) = modes[mode].hz; M32(out + 16) = D3DFMT_X8R8G8B8; M32(out + 20) = 1;
        ret_stdcall(c, 0, 20); return;
    }
    ret_stdcall(c, 0x8876086Cu, 20);
}

static void d3d9_CreateDevice(XCtx *c, void *u) {
    (void)u;
    u32 pp = g_arg(c, 5), ppDev = g_arg(c, 6);
    u32 req_w = pp ? M32(pp + 0) : (u32)g_display_w;
    u32 req_h = pp ? M32(pp + 4) : (u32)g_display_h;
    bool is_probe = (g_dev != NULL);
    fprintf(stderr, "[d3d9] CreateDevice(ppDev=0x%08x, req=%ux%u%s)\n", ppDev, req_w, req_h, is_probe ? ", secondary probe" : "");
    D3D9Device *d = is_probe ? g_dev : create_metal_d3d9_device();
    /* Do not clobber the active primary device's backbuffer dimensions when the game creates a
     * temporary 800x600 probe device (e.g., VRAM/caps check upon opening Graphics Settings). */
    if (!is_probe) dev_apply_present_params(d, pp, false);
    if (ppDev) M32(ppDev) = d->guest_va;
    ret_stdcall(c, 0, 28);
}
static void d3d9_CreateDeviceEx(XCtx *c, void *u) {
    (void)u;
    u32 pp = g_arg(c, 5), ppDev = g_arg(c, 7);
    u32 req_w = pp ? M32(pp + 0) : (u32)g_display_w;
    u32 req_h = pp ? M32(pp + 4) : (u32)g_display_h;
    bool is_probe = (g_dev != NULL);
    fprintf(stderr, "[d3d9] CreateDeviceEx(ppDev=0x%08x, req=%ux%u%s)\n", ppDev, req_w, req_h, is_probe ? ", secondary probe" : "");
    D3D9Device *d = is_probe ? g_dev : create_metal_d3d9_device();
    if (!is_probe) dev_apply_present_params(d, pp, false);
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
