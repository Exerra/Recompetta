/* overlay_ui.mm - Native Apple Silicon Metal in-game Settings Overlay + recompetta.ini config.
 *
 * Renders a Retina-crisp Bayonetta-themed translucent settings panel via CoreGraphics / AppKit
 * into a cached MTLTexture (redrawn only on state change or 0.5s FPS tick -> 0.00ms when closed),
 * composited with premultiplied alpha directly onto the Metal drawable before Present.
 *
 * Open/Close:
 *   - Keyboard: F1 or Cmd+, (Esc closes)
 *   - Gamepad:  L1 + R1 + Options (LB + RB + Start); Circle / B closes
 * Navigate:
 *   - D-Pad / Left Stick / Arrow keys / W-S / Mouse hover & click
 */
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <mach/mach_time.h>

#include "bayo_rt.h"
#include "bayo_hrr.h"
#include "bayo_overlay.h"

/* External runtime accessors from input_sdl3.mm & win32_user.mm */
extern SDL_Window *g_sdl_window;
extern int         g_win_width;
extern int         g_win_height;
extern int         g_display_w;
extern int         g_display_h;
extern int         g_display_hz;
extern bool        g_is_fullscreen;
extern void        bayo_apply_window_mode(bool fullscreen, int req_w, int req_h);
extern void        bayo_set_start_windowed(bool windowed);
extern void        bayo_set_icon_style_override(int mode);
extern int         bayo_get_icon_style_override(void);
extern int         bayo_get_detected_icon_style(void);
extern void        bayo_update_window_title(void);
extern "C" int     bayo_god_mode(void);
extern "C" void    bayo_set_god_mode(int enabled);
extern "C" int     bayo_hit_kill(void);
extern "C" void    bayo_set_hit_kill(int enabled);

namespace {

constexpr int kCardW = 1120;
constexpr int kCardH = 820;

enum RowId {
    ROW_FPS = 0,
    ROW_ICONS,
    ROW_DISPLAY,
    ROW_GOD,
    ROW_OHK,
    ROW_CLOSE,
    ROW_COUNT
};

/* Available Frame Rate presets (0 = Auto native display Hz, 60 = Stock 60 FPS) */
static const int kFpsPresets[] = { 0, 60, 90, 120, 144, 165, 240 };
static constexpr int kFpsPresetCount = (int)(sizeof(kFpsPresets) / sizeof(kFpsPresets[0]));

bool     g_open = false;
bool     g_dirty = true;
int      g_sel = 0;
int      g_fps_preset_idx = 0; /* 0 -> Auto (Display Hz) */
double   g_live_fps = 0.0;
uint64_t g_last_fps_redraw_ms = 0;
uint64_t g_close_debounce_until_ms = 0;

/* Cached card layout in window points for mouse hit-testing */
float g_card_win_x = 0, g_card_win_y = 0, g_card_win_w = 0, g_card_win_h = 0;

/* Cached Metal resources for overlay compositing */
id<MTLRenderPipelineState> g_overlay_pso = nil;
id<MTLTexture>             g_dim_tex = nil;
id<MTLTexture>             g_card_tex = nil;
uint8_t                   *g_card_pixels = NULL;

/* Gamepad navigation repeat / combo latch */
bool     g_combo_latched = false;
int      g_stick_y_dir = 0;
int      g_stick_x_dir = 0;
uint64_t g_stick_y_next_ms = 0;
uint64_t g_stick_x_next_ms = 0;
bool     g_prev_up = false, g_prev_down = false, g_prev_left = false, g_prev_right = false;
bool     g_prev_south = false, g_prev_east = false;

static uint64_t now_ms() {
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom / 1000000ull);
}

static int find_fps_preset_idx(int fps, bool enabled) {
    if (!enabled) return 1; /* 60 (Stock) */
    for (int i = 0; i < kFpsPresetCount; i++) {
        if (kFpsPresets[i] == fps) return i;
    }
    return 0; /* Auto */
}

static void sync_fps_idx_from_runtime() {
    if (!bayo_hrr_is_enabled()) {
        g_fps_preset_idx = 1; /* 60 FPS (Stock) */
    } else {
        int tgt = bayo_hrr_target_fps();
        int dhz = g_display_hz > 0 ? g_display_hz : 60;
        if (g_fps_preset_idx == 0 && tgt == dhz) return; /* keep Auto */
        g_fps_preset_idx = find_fps_preset_idx(tgt, true);
    }
}

static void apply_fps_preset(int idx) {
    idx = (idx % kFpsPresetCount + kFpsPresetCount) % kFpsPresetCount;
    g_fps_preset_idx = idx;
    int val = kFpsPresets[idx];
    if (val == 0) {
        bayo_hrr_set_target_fps(0); /* Auto display Hz */
    } else if (val == 60) {
        bayo_hrr_set_target_fps(60); /* Stock 60 FPS */
    } else {
        bayo_hrr_set_target_fps(val);
    }
    bayo_update_window_title();
    bayo_config_save();
    g_dirty = true;
}

static void row_adjust(int row, int dir) {
    switch (row) {
        case ROW_FPS:
            apply_fps_preset(g_fps_preset_idx + dir);
            break;
        case ROW_ICONS: {
            int cur = bayo_get_icon_style_override();
            int nxt = (cur + dir + 3) % 3;
            bayo_set_icon_style_override(nxt);
            bayo_config_save();
            g_dirty = true;
            break;
        }
        case ROW_DISPLAY: {
            bool want_fs = !g_is_fullscreen;
            bayo_apply_window_mode(want_fs,
                                   want_fs ? g_display_w : (int)(g_display_w * 0.75),
                                   want_fs ? g_display_h : (int)(g_display_h * 0.75));
            bayo_config_save();
            g_dirty = true;
            break;
        }
        case ROW_GOD:
            bayo_set_god_mode(bayo_god_mode() ? 0 : 1);
            bayo_config_save();
            g_dirty = true;
            break;
        case ROW_OHK:
            bayo_set_hit_kill(bayo_hit_kill() ? 0 : 1);
            bayo_config_save();
            g_dirty = true;
            break;
        case ROW_CLOSE:
            bayo_overlay_set_open(false);
            break;
        default: break;
    }
}

/* ============================================================================
 * CoreGraphics / AppKit Retina Card Renderer
 * ============================================================================ */
static void cg_fill_rounded_rect(CGContextRef ctx, CGRect r, CGFloat rad,
                                 CGFloat cr, CGFloat cg, CGFloat cb, CGFloat ca) {
    CGPathRef p = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
    CGContextSetRGBFillColor(ctx, cr, cg, cb, ca);
    CGContextAddPath(ctx, p);
    CGContextFillPath(ctx);
    CGPathRelease(p);
}

static void cg_stroke_rounded_rect(CGContextRef ctx, CGRect r, CGFloat rad, CGFloat lw,
                                   CGFloat cr, CGFloat cg, CGFloat cb, CGFloat ca) {
    CGPathRef p = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
    CGContextSetRGBStrokeColor(ctx, cr, cg, cb, ca);
    CGContextSetLineWidth(ctx, lw);
    CGContextAddPath(ctx, p);
    CGContextStrokePath(ctx);
    CGPathRelease(p);
}

static void draw_text_ns(NSString *str, CGRect rect, NSFont *font, NSColor *color, NSTextAlignment align) {
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color,
        NSParagraphStyleAttributeName: ps,
    };
    [str drawInRect:rect withAttributes:attrs];
}

static void redraw_card_texture(id<MTLDevice> dev) {
    if (!g_card_pixels) {
        g_card_pixels = (uint8_t *)calloc((size_t)kCardW * (size_t)kCardH * 4u, 1);
    } else {
        memset(g_card_pixels, 0, (size_t)kCardW * (size_t)kCardH * 4u);
    }
    if (!g_card_tex) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:kCardW height:kCardH mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        g_card_tex = [dev newTextureWithDescriptor:td];
    }

    sync_fps_idx_from_runtime();

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(g_card_pixels, kCardW, kCardH, 8, kCardW * 4, cs,
                                             (uint32_t)kCGBitmapByteOrder32Little | (uint32_t)kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(cs);

    /* Flip to top-left origin for AppKit/NSString drawing */
    CGContextTranslateCTM(ctx, 0, kCardH);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    NSGraphicsContext *nsgc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:nsgc];

    /* Outer glow / drop shadow border */
    cg_fill_rounded_rect(ctx, CGRectMake(8, 8, kCardW - 16, kCardH - 16), 28, 0.05, 0.04, 0.09, 0.94);
    /* Subtle purple-gold inner top accent wash */
    cg_fill_rounded_rect(ctx, CGRectMake(12, 12, kCardW - 24, 146), 24, 0.13, 0.08, 0.20, 0.42);
    /* Outer antique gold frame */
    cg_stroke_rounded_rect(ctx, CGRectMake(10, 10, kCardW - 20, kCardH - 20), 26, 2.5, 0.85, 0.70, 0.36, 0.82);
    cg_stroke_rounded_rect(ctx, CGRectMake(18, 18, kCardW - 36, kCardH - 36), 20, 1.0, 0.85, 0.70, 0.36, 0.25);

    NSFont *titleFont  = [NSFont systemFontOfSize:34 weight:NSFontWeightBold];
    NSFont *subFont    = [NSFont monospacedDigitSystemFontOfSize:20 weight:NSFontWeightMedium];
    NSFont *labelFont  = [NSFont systemFontOfSize:26 weight:NSFontWeightSemibold];
    NSFont *valFont    = [NSFont monospacedDigitSystemFontOfSize:24 weight:NSFontWeightSemibold];
    NSFont *descFont   = [NSFont systemFontOfSize:19 weight:NSFontWeightRegular];
    NSFont *footerFont = [NSFont systemFontOfSize:18 weight:NSFontWeightMedium];

    NSColor *goldCol   = [NSColor colorWithRed:0.93 green:0.79 blue:0.46 alpha:1.0];
    NSColor *textCol   = [NSColor colorWithRed:0.95 green:0.94 blue:0.97 alpha:1.0];
    NSColor *mutedCol  = [NSColor colorWithRed:0.70 green:0.68 blue:0.77 alpha:1.0];
    NSColor *onCol     = [NSColor colorWithRed:0.42 green:0.92 blue:0.65 alpha:1.0];
    NSColor *offCol    = [NSColor colorWithRed:0.75 green:0.73 blue:0.80 alpha:1.0];

    /* Header */
    draw_text_ns(@"RECOMPETTA SETTINGS", CGRectMake(52, 34, 620, 44), titleFont, goldCol, NSTextAlignmentLeft);

    const char *hrr_state = bayo_hrr_is_native() ? "Native HRR" : (bayo_hrr_is_enabled() ? "HRR Paced" : "Stock 60 Hz");
    NSString *statusStr = [NSString stringWithFormat:@"%.1f FPS  ·  %s  ·  %dx%d@%dHz",
                           g_live_fps > 0.5 ? g_live_fps : (double)bayo_hrr_target_fps(),
                           hrr_state, g_win_width, g_win_height, g_display_hz];
    draw_text_ns(statusStr, CGRectMake(52, 86, kCardW - 104, 30), subFont, mutedCol, NSTextAlignmentLeft);

    /* Divider line */
    CGContextSetRGBFillColor(ctx, 0.85, 0.70, 0.36, 0.32);
    CGContextFillRect(ctx, CGRectMake(48, 134, kCardW - 96, 1.5));

    /* Build row labels & current values */
    int dhz = g_display_hz > 0 ? g_display_hz : 60;
    NSString *fpsVal = nil;
    int fpv = kFpsPresets[g_fps_preset_idx];
    if (fpv == 0)       fpsVal = [NSString stringWithFormat:@"Auto (%d Hz)", dhz];
    else if (fpv == 60) fpsVal = @"60 FPS (Stock)";
    else                fpsVal = [NSString stringWithFormat:@"%d FPS", fpv];

    int ic_ovr = bayo_get_icon_style_override();
    int ic_det = bayo_get_detected_icon_style();
    NSString *iconVal = nil;
    if (ic_ovr == 0)      iconVal = [NSString stringWithFormat:@"Auto (%s)", ic_det == 2 ? "PS5" : "Xbox"];
    else if (ic_ovr == 2) iconVal = @"PS5 DualSense";
    else                  iconVal = @"Xbox";

    NSString *dispVal = g_is_fullscreen ? @"Fullscreen" : @"Windowed";
    NSString *godVal  = bayo_god_mode() ? @"ON" : @"OFF";
    NSString *ohkVal  = bayo_hit_kill() ? @"ON" : @"OFF";

    NSString *labels[ROW_COUNT] = {
        @"Frame Rate Limit",
        @"Controller Icons",
        @"Display Mode",
        @"God Mode",
        @"One-Hit Kill",
        @"Resume Game",
    };
    NSString *values[ROW_COUNT] = {
        fpsVal, iconVal, dispVal, godVal, ohkVal, nil
    };
    bool is_on[ROW_COUNT] = {
        fpv != 60, ic_ovr == 2 || (ic_ovr == 0 && ic_det == 2), g_is_fullscreen,
        bayo_god_mode() != 0, bayo_hit_kill() != 0, false
    };

    const CGFloat rowStartY = 158;
    const CGFloat rowH = 74;
    const CGFloat rowGap = 12;

    for (int r = 0; r < ROW_COUNT; r++) {
        CGFloat y = rowStartY + r * (rowH + rowGap);
        CGRect rr = CGRectMake(48, y, kCardW - 96, rowH);
        bool sel = (r == g_sel);
        if (sel) {
            cg_fill_rounded_rect(ctx, rr, 14, 0.25, 0.17, 0.36, 0.78);
            cg_stroke_rounded_rect(ctx, rr, 14, 2.0, 0.93, 0.79, 0.46, 0.95);
            /* Left gold selection bar */
            cg_fill_rounded_rect(ctx, CGRectMake(54, y + 12, 6, rowH - 24), 3, 0.95, 0.80, 0.44, 1.0);
        } else {
            cg_fill_rounded_rect(ctx, rr, 14, 0.10, 0.09, 0.16, 0.65);
            cg_stroke_rounded_rect(ctx, rr, 14, 1.0, 1.0, 1.0, 1.0, 0.08);
        }

        if (r == ROW_CLOSE) {
            draw_text_ns(labels[r], CGRectMake(rr.origin.x, y + 20, rr.size.width, 34),
                         labelFont, sel ? goldCol : textCol, NSTextAlignmentCenter);
        } else {
            draw_text_ns(labels[r], CGRectMake(78, y + 20, 480, 34),
                         labelFont, sel ? goldCol : textCol, NSTextAlignmentLeft);

            /* Value pill on the right */
            CGRect pill = CGRectMake(kCardW - 404, y + 13, 336, 48);
            cg_fill_rounded_rect(ctx, pill, 10, sel ? 0.14 : 0.07, sel ? 0.10 : 0.06, sel ? 0.22 : 0.12, 0.92);
            cg_stroke_rounded_rect(ctx, pill, 10, 1.2, 0.85, 0.70, 0.36, sel ? 0.75 : 0.25);

            NSColor *vc = (r == ROW_GOD || r == ROW_OHK) ? (is_on[r] ? onCol : offCol) : (sel ? goldCol : textCol);
            NSString *valDisplay = [NSString stringWithFormat:@"‹   %@   ›", values[r]];
            draw_text_ns(valDisplay, CGRectMake(pill.origin.x + 8, y + 21, pill.size.width - 16, 32),
                         valFont, vc, NSTextAlignmentCenter);
        }
    }

    /* Contextual description box */
    NSString *descs[ROW_COUNT] = {
        @"Runs gameplay natively up to display refresh rate (120 Hz) at 1.0× speed. Cutscenes keep original audio sync.",
        @"Dynamically swaps in-game HUD & QTE button prompts between PS5 DualSense and Xbox icons without modifying game files.",
        @"Switches between native macOS Fullscreen and centered Windowed mode. Saved automatically.",
        @"Infinite health for testing and practice. Can also be toggled live with F10.",
        @"Enemies die in a single hit for fast chapter testing. Can also be toggled live with F6.",
        @"Close this menu and return to Bayonetta. All changes are saved to recompetta.ini automatically.",
    };
    CGRect descBox = CGRectMake(48, 682, kCardW - 96, 62);
    cg_fill_rounded_rect(ctx, descBox, 12, 0.08, 0.07, 0.13, 0.80);
    draw_text_ns(descs[g_sel], CGRectMake(66, 694, kCardW - 132, 44), descFont, mutedCol, NSTextAlignmentLeft);

    /* Footer controls hint */
    NSString *footer = (ic_det == 2 && ic_ovr != 1)
        ? @"D-Pad / Arrows: Move    ·    ✕ / ◀▶ / Enter: Change    ·    ◯ / Esc: Close    ·    Open: F1, Cmd+, or L1+R1+Options"
        : @"D-Pad / Arrows: Move    ·    A / ◀▶ / Enter: Change    ·    B / Esc: Close    ·    Open: F1, Cmd+, or LB+RB+Start";
    draw_text_ns(footer, CGRectMake(48, 764, kCardW - 96, 28), footerFont, goldCol, NSTextAlignmentCenter);

    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(ctx);

    [g_card_tex replaceRegion:MTLRegionMake2D(0, 0, kCardW, kCardH)
                  mipmapLevel:0
                    withBytes:g_card_pixels
                  bytesPerRow:kCardW * 4u];
    g_dirty = false;
    g_last_fps_redraw_ms = now_ms();
}

static void ensure_overlay_metal(id<MTLDevice> dev, id<MTLFunction> blit_vs, id<MTLFunction> blit_ps, MTLPixelFormat fmt) {
    if (!g_dim_tex) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:1 height:1 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        g_dim_tex = [dev newTextureWithDescriptor:td];
        /* Premultiplied rgba(6, 4, 12, 0.56) in BGRA8 */
        u8 px[4] = { 7, 2, 3, 143 };
        [g_dim_tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:px bytesPerRow:4];
    }
    if (!g_overlay_pso && blit_vs && blit_ps) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = blit_vs;
        pd.fragmentFunction = blit_ps;
        pd.colorAttachments[0].pixelFormat = fmt;
        pd.colorAttachments[0].blendingEnabled = YES;
        /* Premultiplied alpha blending (matches CoreGraphics PremultipliedFirst) */
        pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
        g_overlay_pso = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
    }
}

} /* anonymous namespace */

/* ============================================================================
 * Persistent Config (~/Library/Application Support/Bayonetta/recompetta.ini)
 * ============================================================================ */
extern "C" void bayo_config_load(void) {
    if (!g_save_dir[0]) return;
    char path[1280];
    snprintf(path, sizeof(path), "%s/recompetta.ini", g_save_dir);
    FILE *f = fopen(path, "r");
    if (!f) return;

    char line[256];
    int hrr_en = 1;
    int tgt_fps = 0;
    while (fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!line[0] || line[0] == '#' || line[0] == ';') continue;
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = 0;
        const char *k = line;
        const char *v = eq + 1;
        if (strcmp(k, "hrr_enabled") == 0) {
            hrr_en = atoi(v) != 0 ? 1 : 0;
        } else if (strcmp(k, "target_fps") == 0) {
            tgt_fps = atoi(v);
        } else if (strcmp(k, "controller_icons") == 0) {
            if (strcmp(v, "ps5") == 0) bayo_set_icon_style_override(2);
            else if (strcmp(v, "xbox") == 0) bayo_set_icon_style_override(1);
            else bayo_set_icon_style_override(0);
        } else if (strcmp(k, "window_mode") == 0) {
            bayo_set_start_windowed(strcmp(v, "windowed") == 0);
        } else if (strcmp(k, "god_mode") == 0) {
            bayo_set_god_mode(atoi(v) != 0 ? 1 : 0);
        } else if (strcmp(k, "one_hit_kill") == 0) {
            bayo_set_hit_kill(atoi(v) != 0 ? 1 : 0);
        }
    }
    fclose(f);

    if (!hrr_en || tgt_fps == 60) {
        g_fps_preset_idx = 1;
        bayo_hrr_set_target_fps(60);
    } else {
        g_fps_preset_idx = find_fps_preset_idx(tgt_fps, true);
        bayo_hrr_set_target_fps(kFpsPresets[g_fps_preset_idx]);
    }
    fprintf(stderr, "[cfg] Loaded %s (hrr=%d target_fps=%d icons=%d)\n",
            path, bayo_hrr_is_enabled(), kFpsPresets[g_fps_preset_idx], bayo_get_icon_style_override());
}

extern "C" void bayo_config_save(void) {
    if (!g_save_dir[0]) return;
    char path[1280], tmp[1300];
    snprintf(path, sizeof(path), "%s/recompetta.ini", g_save_dir);
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "w");
    if (!f) return;

    sync_fps_idx_from_runtime();
    int ic = bayo_get_icon_style_override();
    const char *ic_s = (ic == 2) ? "ps5" : (ic == 1 ? "xbox" : "auto");
    fprintf(f, "# Recompetta Settings (auto-saved from F1 / L1+R1+Options in-game menu)\n");
    fprintf(f, "hrr_enabled=%d\n", bayo_hrr_is_enabled());
    fprintf(f, "target_fps=%d\n", kFpsPresets[g_fps_preset_idx]);
    fprintf(f, "controller_icons=%s\n", ic_s);
    fprintf(f, "window_mode=%s\n", g_is_fullscreen ? "fullscreen" : "windowed");
    fprintf(f, "god_mode=%d\n", bayo_god_mode());
    fprintf(f, "one_hit_kill=%d\n", bayo_hit_kill());
    fclose(f);
    rename(tmp, path);
}

/* ============================================================================
 * Overlay State & Event / Gamepad Handling
 * ============================================================================ */
extern "C" bool bayo_overlay_is_open(void) {
    static int test_open = -1;
    if (test_open < 0) {
        test_open = getenv("BAYO_TEST_OPEN_OVERLAY") ? 1 : 0;
        if (test_open) g_open = true;
    }
    return g_open;
}

extern "C" bool bayo_overlay_input_blocked(void) {
    if (g_open) return true;
    return now_ms() < g_close_debounce_until_ms;
}

extern "C" void bayo_overlay_set_open(bool open) {
    if (g_open == open) return;
    g_open = open;
    g_dirty = true;
    if (open) {
        sync_fps_idx_from_runtime();
        SDL_ShowCursor();
    } else {
        g_close_debounce_until_ms = now_ms() + 180;
    }
    fprintf(stderr, "[ui] Settings overlay %s\n", open ? "OPENED" : "CLOSED");
}

extern "C" void bayo_overlay_toggle(void) {
    bayo_overlay_set_open(!g_open);
}

extern "C" void bayo_overlay_mark_dirty(void) {
    g_dirty = true;
}

extern "C" void bayo_overlay_set_live_fps(double fps) {
    g_live_fps = fps;
}

bool bayo_overlay_handle_sdl_event(const SDL_Event *ev) {
    if (!ev) return false;

    /* Global open/close hotkeys: F1 or Cmd+, */
    if (ev->type == SDL_EVENT_KEY_DOWN && !ev->key.repeat) {
        bool f1 = (ev->key.scancode == SDL_SCANCODE_F1);
        bool cmd_comma = (ev->key.scancode == SDL_SCANCODE_COMMA) && (ev->key.mod & SDL_KMOD_GUI);
        if (f1 || cmd_comma) {
            bayo_overlay_toggle();
            return true;
        }
    }

    if (!g_open) return false;

    if (ev->type == SDL_EVENT_KEY_DOWN) {
        switch (ev->key.scancode) {
            case SDL_SCANCODE_ESCAPE:
                bayo_overlay_set_open(false);
                return true;
            case SDL_SCANCODE_UP:
            case SDL_SCANCODE_W:
                g_sel = (g_sel - 1 + ROW_COUNT) % ROW_COUNT;
                g_dirty = true;
                return true;
            case SDL_SCANCODE_DOWN:
            case SDL_SCANCODE_S:
                g_sel = (g_sel + 1) % ROW_COUNT;
                g_dirty = true;
                return true;
            case SDL_SCANCODE_LEFT:
            case SDL_SCANCODE_A:
                row_adjust(g_sel, -1);
                return true;
            case SDL_SCANCODE_RIGHT:
            case SDL_SCANCODE_D:
            case SDL_SCANCODE_RETURN:
            case SDL_SCANCODE_SPACE:
                row_adjust(g_sel, +1);
                return true;
            default:
                return true; /* Consume all keys while overlay is open */
        }
    }
    if (ev->type == SDL_EVENT_KEY_UP) {
        return true;
    }

    /* Mouse hover & click on overlay rows */
    if (ev->type == SDL_EVENT_MOUSE_MOTION || ev->type == SDL_EVENT_MOUSE_BUTTON_DOWN) {
        float mx = (ev->type == SDL_EVENT_MOUSE_MOTION) ? ev->motion.x : ev->button.x;
        float my = (ev->type == SDL_EVENT_MOUSE_MOTION) ? ev->motion.y : ev->button.y;
        if (g_card_win_w > 1.0f && g_card_win_h > 1.0f) {
            float cx = (mx - g_card_win_x) * ((float)kCardW / g_card_win_w);
            float cy = (my - g_card_win_y) * ((float)kCardH / g_card_win_h);
            bool inside = (cx >= 0 && cx <= kCardW && cy >= 0 && cy <= kCardH);
            if (inside && cx >= 48 && cx <= kCardW - 48) {
                for (int r = 0; r < ROW_COUNT; r++) {
                    float ry = 158.0f + r * 86.0f;
                    if (cy >= ry && cy <= ry + 74.0f) {
                        if (g_sel != r) { g_sel = r; g_dirty = true; }
                        if (ev->type == SDL_EVENT_MOUSE_BUTTON_DOWN && ev->button.button == 1) {
                            /* Clicking left half of value pill decrements; right half / label increments */
                            float pill_l = (float)(kCardW - 404);
                            float pill_mid = pill_l + 168.0f;
                            int dir = (cx >= pill_l && cx < pill_mid) ? -1 : +1;
                            row_adjust(r, dir);
                        }
                        break;
                    }
                }
            } else if (!inside && ev->type == SDL_EVENT_MOUSE_BUTTON_DOWN && ev->button.button == 1) {
                bayo_overlay_set_open(false);
            }
        }
        return true;
    }
    if (ev->type == SDL_EVENT_MOUSE_BUTTON_UP || ev->type == SDL_EVENT_MOUSE_WHEEL) {
        return true;
    }

    return false;
}

void bayo_overlay_poll_gamepad(SDL_Gamepad *gp) {
    if (!gp) return;

    /* Combo to open/close from controller: L1 + R1 + Options (LB + RB + Start) */
    bool l1 = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_LEFT_SHOULDER);
    bool r1 = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER);
    bool st = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_START);
    bool combo = l1 && r1 && st;
    if (combo && !g_combo_latched) {
        g_combo_latched = true;
        bayo_overlay_toggle();
    } else if (!combo) {
        g_combo_latched = false;
    }

    bool up    = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_DPAD_UP);
    bool down  = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_DPAD_DOWN);
    bool left  = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_DPAD_LEFT);
    bool right = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_DPAD_RIGHT);
    bool south = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_SOUTH);
    bool east  = SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_EAST);

    if (g_open) {
        uint64_t t = now_ms();
        int ly = SDL_GetGamepadAxis(gp, SDL_GAMEPAD_AXIS_LEFTY);
        int lx = SDL_GetGamepadAxis(gp, SDL_GAMEPAD_AXIS_LEFTX);
        int sy = (ly < -16000) ? -1 : ((ly > 16000) ? +1 : 0);
        int sx = (lx < -16000) ? -1 : ((lx > 16000) ? +1 : 0);

        if ((up && !g_prev_up) || (sy == -1 && (g_stick_y_dir != -1 || t >= g_stick_y_next_ms))) {
            g_sel = (g_sel - 1 + ROW_COUNT) % ROW_COUNT;
            g_dirty = true;
            g_stick_y_next_ms = t + (g_stick_y_dir != -1 ? 300 : 140);
        } else if ((down && !g_prev_down) || (sy == +1 && (g_stick_y_dir != +1 || t >= g_stick_y_next_ms))) {
            g_sel = (g_sel + 1) % ROW_COUNT;
            g_dirty = true;
            g_stick_y_next_ms = t + (g_stick_y_dir != +1 ? 300 : 140);
        }
        g_stick_y_dir = sy;

        if ((left && !g_prev_left) || (sx == -1 && (g_stick_x_dir != -1 || t >= g_stick_x_next_ms))) {
            row_adjust(g_sel, -1);
            g_stick_x_next_ms = t + (g_stick_x_dir != -1 ? 320 : 160);
        } else if ((right && !g_prev_right) || (sx == +1 && (g_stick_x_dir != +1 || t >= g_stick_x_next_ms))) {
            row_adjust(g_sel, +1);
            g_stick_x_next_ms = t + (g_stick_x_dir != +1 ? 320 : 160);
        }
        g_stick_x_dir = sx;

        if (south && !g_prev_south) row_adjust(g_sel, +1);
        if (east  && !g_prev_east)  bayo_overlay_set_open(false);
    }

    g_prev_up = up; g_prev_down = down; g_prev_left = left; g_prev_right = right;
    g_prev_south = south; g_prev_east = east;
}

/* ============================================================================
 * Metal Overlay Compositor (0.00 ms when closed)
 * ============================================================================ */
void bayo_overlay_render(id<MTLDevice> dev,
                         id<MTLCommandBuffer> cmd,
                         id<MTLTexture> dst_tex,
                         id<MTLFunction> blit_vs,
                         id<MTLFunction> blit_ps,
                         id<MTLSamplerState> sampler) {
    if (!g_open || !dev || !cmd || !dst_tex || !blit_vs || !blit_ps || !sampler) return;

    ensure_overlay_metal(dev, blit_vs, blit_ps, dst_tex.pixelFormat);
    if (!g_overlay_pso || !g_dim_tex) return;

    uint64_t t = now_ms();
    if (g_dirty || !g_card_tex || (t - g_last_fps_redraw_ms >= 500)) {
        redraw_card_texture(dev);
    }

    double dw = (double)dst_tex.width;
    double dh = (double)dst_tex.height;
    /* Fit card cleanly at ~62% screen height (clamped to <= 88% width) */
    double target_h = dh * 0.68;
    if (target_h > (double)kCardH * 1.35) target_h = (double)kCardH * 1.35;
    double scale = target_h / (double)kCardH;
    if ((double)kCardW * scale > dw * 0.88) scale = (dw * 0.88) / (double)kCardW;
    double cw = (double)kCardW * scale;
    double ch = (double)kCardH * scale;
    double cx = (dw - cw) * 0.5;
    double cy = (dh - ch) * 0.5;

    /* Record card bounds in SDL window points for accurate mouse hit-testing */
    if (g_sdl_window && dw > 0 && dh > 0) {
        int ww = 0, wh = 0;
        SDL_GetWindowSize(g_sdl_window, &ww, &wh);
        if (ww > 0 && wh > 0) {
            g_card_win_x = (float)(cx * (double)ww / dw);
            g_card_win_y = (float)(cy * (double)wh / dh);
            g_card_win_w = (float)(cw * (double)ww / dw);
            g_card_win_h = (float)(ch * (double)wh / dh);
        }
    }

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture     = dst_tex;
    rpd.colorAttachments[0].loadAction  = MTLLoadActionLoad;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
    [enc setRenderPipelineState:g_overlay_pso];
    float uv_full[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    [enc setVertexBytes:uv_full length:sizeof(uv_full) atIndex:0];
    [enc setFragmentSamplerState:sampler atIndex:0];

    /* 1. Full-screen subtle dark vignette backdrop */
    MTLViewport vp_full = { 0.0, 0.0, dw, dh, 0.0, 1.0 };
    [enc setViewport:vp_full];
    [enc setFragmentTexture:g_dim_tex atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

    /* 2. Centered Retina settings card */
    MTLViewport vp_card = { cx, cy, cw, ch, 0.0, 1.0 };
    [enc setViewport:vp_card];
    [enc setFragmentTexture:g_card_tex atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

    [enc endEncoding];
}
