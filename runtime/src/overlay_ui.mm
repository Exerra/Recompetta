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
#include <pthread.h>
#include <mach/mach_time.h>

#include "bayo_rt.h"
#include "bayo_hrr.h"
#include "bayo_overlay.h"
#include "bayo_dualsense.h"
#include "bayo_steam.h"
#include "bayo_fixes.h"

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
constexpr int kCardH = 860;

enum OverlayTab {
    TAB_GENERAL = 0,
    TAB_GRAPHICS = 1,
    TAB_CONTROLLER = 2,
    TAB_STEAM = 3,
    TAB_COUNT
};

enum GfxRowId {
    GROW_DOF = 0,
    GROW_SHADOW,
    GROW_SKIP_INTRO,
    GROW_FOV,
    GROW_HIDE_HUD,
    GROW_DISABLE_GRADIENT,
    GROW_CUTSCENES_60FPS,
    GFX_ROW_COUNT
};

enum GeneralRowId {
    ROW_FPS = 0,
    ROW_ICONS,
    ROW_DISPLAY,
    ROW_GOD,
    ROW_OHK,
    ROW_CLOSE,
    GENERAL_ROW_COUNT
};

enum CtrlRowId {
    CROW_RUMBLE = 0,
    CROW_LIGHTBAR_MODE,
    CROW_LIGHTBAR_COLOR,
    CROW_LIGHTBAR_BRIGHT,
    CROW_TRIGGERS,
    CROW_PLAYER_LED,
    CROW_RESTORE_EXIT,
    CTRL_ROW_COUNT
};

enum SteamRowId {
    SROW_ENABLE = 0,
    SROW_CLOUD,
    SROW_RECONNECT,
    SROW_SYNC,
    SROW_TOASTS,
    STEAM_ROW_COUNT
};

/* Available Frame Rate presets (0 = Auto native display Hz, 60 = Stock 60 FPS) */
static const int kFpsPresets[] = { 0, 60, 90, 120, 144, 165, 240 };
static constexpr int kFpsPresetCount = (int)(sizeof(kFpsPresets) / sizeof(kFpsPresets[0]));

bool     g_open = false;
bool     g_dirty = true;
int      g_tab = TAB_GENERAL;
int      g_sel = 0;
bool     g_steam_sync_armed = false;
int      g_fps_preset_idx = 0; /* 0 -> Auto (Display Hz) */
double   g_live_fps = 0.0;
uint64_t g_last_fps_redraw_ms = 0;
uint64_t g_close_debounce_until_ms = 0;

/* Achievement unlock toast notification queue */
constexpr int      kToastW = 680;
constexpr int      kToastH = 136;
constexpr uint64_t kToastDurationMs = 4500;
struct ToastItem {
    char title[128];
    char subtitle[160];
    bool on_steam;
};
pthread_mutex_t g_toast_mtx = PTHREAD_MUTEX_INITIALIZER;
ToastItem       g_toast_q[8];
int             g_toast_q_cnt = 0;
bool            g_toast_active = false;
ToastItem       g_toast_cur = {};
uint64_t        g_toast_start_ms = 0;
bool            g_toast_tex_dirty = true;
id<MTLTexture>  g_toast_tex = nil;
uint8_t        *g_toast_pixels = NULL;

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
bool     g_prev_l1 = false, g_prev_r1 = false;

static int current_row_count() {
    if (g_tab == TAB_GENERAL)    return (int)GENERAL_ROW_COUNT;
    if (g_tab == TAB_GRAPHICS)   return (int)GFX_ROW_COUNT;
    if (g_tab == TAB_CONTROLLER) return (int)CTRL_ROW_COUNT;
    return (int)STEAM_ROW_COUNT;
}

static void switch_tab(int tab) {
    int nxt = (tab % TAB_COUNT + TAB_COUNT) % TAB_COUNT;
    if (nxt != g_tab) {
        g_tab = nxt;
        g_sel = 0;
        g_steam_sync_armed = false;
        g_dirty = true;
    }
}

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
    if (g_tab == TAB_GRAPHICS) {
        switch (row) {
            case GROW_DOF: {
                int cur = bayo_fixes_get_dof_mode();
                int nxt = (cur + dir + BAYO_DOF_COUNT) % BAYO_DOF_COUNT;
                bayo_fixes_set_dof_mode(nxt);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case GROW_SHADOW: {
                int cur = bayo_fixes_get_shadow_filter();
                int nxt = (cur + dir + BAYO_SHADOW_COUNT) % BAYO_SHADOW_COUNT;
                bayo_fixes_set_shadow_filter(nxt);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case GROW_SKIP_INTRO:
                bayo_fixes_set_skip_intro(!bayo_fixes_get_skip_intro());
                bayo_config_save();
                g_dirty = true;
                break;
            case GROW_FOV: {
                static const int kFovs[] = { 0, 45, 50, 55, 60, 65, 70, 75, 80, 85, 90 };
                static constexpr int kNumFovs = (int)(sizeof(kFovs) / sizeof(kFovs[0]));
                int cur = bayo_fixes_get_fov_deg();
                int idx = 0;
                for (int i = 0; i < kNumFovs; i++) {
                    if (kFovs[i] == cur) { idx = i; break; }
                }
                idx = (idx + dir + kNumFovs) % kNumFovs;
                bayo_fixes_set_fov_deg(kFovs[idx]);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case GROW_HIDE_HUD:
                bayo_fixes_set_hide_hud(!bayo_fixes_get_hide_hud());
                bayo_config_save();
                g_dirty = true;
                break;
            case GROW_DISABLE_GRADIENT:
                bayo_fixes_set_disable_gradient(bayo_fixes_get_disable_gradient() ? 0 : 1);
                bayo_config_save();
                g_dirty = true;
                break;
            case GROW_CUTSCENES_60FPS:
                bayo_fixes_set_cutscenes_60fps(!bayo_fixes_get_cutscenes_60fps());
                bayo_config_save();
                g_dirty = true;
                break;
            default: break;
        }
        return;
    }

    if (g_tab == TAB_STEAM) {
        switch (row) {
            case SROW_ENABLE:
                g_steam_sync_armed = false;
                bayo_steam_set_enabled(!bayo_steam_get_enabled());
                bayo_config_save();
                g_dirty = true;
                break;
            case SROW_CLOUD:
                g_steam_sync_armed = false;
                bayo_steam_set_cloud_enabled(!bayo_steam_get_cloud_enabled());
                bayo_config_save();
                g_dirty = true;
                break;
            case SROW_RECONNECT:
                g_steam_sync_armed = false;
                if (!bayo_steam_get_enabled()) {
                    bayo_steam_set_enabled(true);
                    bayo_config_save();
                } else {
                    bayo_steam_reconnect();
                }
                g_dirty = true;
                break;
            case SROW_SYNC: {
                BayoSteamStatus st = {};
                bayo_steam_get_status(&st);
                if (st.state == BAYO_STEAM_STATE_CONNECTED && st.unsynced_count > 0) {
                    if (!g_steam_sync_armed) {
                        g_steam_sync_armed = true;
                    } else {
                        g_steam_sync_armed = false;
                        bayo_steam_sync_ledger();
                    }
                    g_dirty = true;
                } else {
                    g_steam_sync_armed = false;
                }
                break;
            }
            case SROW_TOASTS:
                g_steam_sync_armed = false;
                bayo_steam_set_toasts_enabled(!bayo_steam_get_toasts_enabled());
                bayo_config_save();
                g_dirty = true;
                break;
            default: break;
        }
        return;
    }

    if (g_tab == TAB_CONTROLLER) {
        switch (row) {
            case CROW_RUMBLE: {
                int cur = bayo_ds_get_rumble_pct();
                int nxt = cur + dir * 10;
                if (nxt < 0) nxt = 100;
                if (nxt > 100) nxt = 0;
                bayo_ds_set_rumble_pct(nxt);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case CROW_LIGHTBAR_MODE: {
                int cur = bayo_ds_get_lightbar_mode();
                int nxt = (cur + dir + BAYO_LIGHTBAR_MODE_COUNT) % BAYO_LIGHTBAR_MODE_COUNT;
                bayo_ds_set_lightbar_mode(nxt);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case CROW_LIGHTBAR_COLOR: {
                int cur = bayo_ds_get_lightbar_color();
                int nxt = (cur + dir + BAYO_COLOR_COUNT) % BAYO_COLOR_COUNT;
                bayo_ds_set_lightbar_color(nxt);
                if (bayo_ds_get_lightbar_mode() != BAYO_LIGHTBAR_FIXED) {
                    bayo_ds_set_lightbar_mode(BAYO_LIGHTBAR_FIXED);
                }
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case CROW_LIGHTBAR_BRIGHT: {
                int cur = bayo_ds_get_lightbar_brightness();
                int nxt = cur + dir * 10;
                if (nxt < 10) nxt = 100;
                if (nxt > 100) nxt = 10;
                bayo_ds_set_lightbar_brightness(nxt);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case CROW_TRIGGERS: {
                int cur = bayo_ds_get_trigger_strength();
                int nxt = (cur + dir + BAYO_TRIGGERS_COUNT) % BAYO_TRIGGERS_COUNT;
                bayo_ds_set_trigger_strength(nxt);
                bayo_config_save();
                g_dirty = true;
                break;
            }
            case CROW_PLAYER_LED:
                bayo_ds_set_player_led(!bayo_ds_get_player_led());
                bayo_config_save();
                g_dirty = true;
                break;
            case CROW_RESTORE_EXIT:
                bayo_ds_set_restore_on_exit(!bayo_ds_get_restore_on_exit());
                bayo_config_save();
                g_dirty = true;
                break;
            default: break;
        }
        return;
    }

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

    NSFont *titleFont  = [NSFont systemFontOfSize:30 weight:NSFontWeightBold];
    NSFont *tabFont    = [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold];
    NSFont *subFont    = [NSFont monospacedDigitSystemFontOfSize:19 weight:NSFontWeightMedium];
    NSFont *diagFont   = [NSFont monospacedDigitSystemFontOfSize:17 weight:NSFontWeightMedium];
    NSFont *labelFont  = [NSFont systemFontOfSize:24 weight:NSFontWeightSemibold];
    NSFont *valFont    = [NSFont monospacedDigitSystemFontOfSize:22 weight:NSFontWeightSemibold];
    NSFont *descFont   = [NSFont systemFontOfSize:19 weight:NSFontWeightRegular];
    NSFont *footerFont = [NSFont systemFontOfSize:17 weight:NSFontWeightMedium];

    NSColor *goldCol   = [NSColor colorWithRed:0.93 green:0.79 blue:0.46 alpha:1.0];
    NSColor *textCol   = [NSColor colorWithRed:0.95 green:0.94 blue:0.97 alpha:1.0];
    NSColor *mutedCol  = [NSColor colorWithRed:0.70 green:0.68 blue:0.77 alpha:1.0];
    NSColor *onCol     = [NSColor colorWithRed:0.42 green:0.92 blue:0.65 alpha:1.0];
    NSColor *offCol    = [NSColor colorWithRed:0.75 green:0.73 blue:0.80 alpha:1.0];
    NSColor *warnCol   = [NSColor colorWithRed:0.98 green:0.72 blue:0.32 alpha:1.0];

    /* Header + Tab pills */
    draw_text_ns(@"RECOMPETTA SETTINGS", CGRectMake(52, 36, 400, 42), titleFont, goldCol, NSTextAlignmentLeft);

    CGRect tabRects[TAB_COUNT] = {
        CGRectMake(460, 32, 140, 44),
        CGRectMake(612, 32, 144, 44),
        CGRectMake(768, 32, 156, 44),
        CGRectMake(936, 32, 136, 44),
    };
    NSString *tabNames[TAB_COUNT] = { @"General", @"Graphics", @"Controller", @"Steam" };
    for (int t = 0; t < TAB_COUNT; t++) {
        bool active = (t == g_tab);
        if (active) {
            cg_fill_rounded_rect(ctx, tabRects[t], 12, 0.28, 0.19, 0.40, 0.90);
            cg_stroke_rounded_rect(ctx, tabRects[t], 12, 2.0, 0.93, 0.79, 0.46, 0.95);
        } else {
            cg_fill_rounded_rect(ctx, tabRects[t], 12, 0.10, 0.08, 0.16, 0.70);
            cg_stroke_rounded_rect(ctx, tabRects[t], 12, 1.0, 1.0, 1.0, 1.0, 0.14);
        }
        draw_text_ns(tabNames[t],
                     CGRectMake(tabRects[t].origin.x, tabRects[t].origin.y + 9, tabRects[t].size.width, 28),
                     tabFont, active ? goldCol : mutedCol, NSTextAlignmentCenter);
    }

    const char *hrr_state = bayo_hrr_is_native() ? "Native HRR" : (bayo_hrr_is_enabled() ? "HRR Paced" : "Stock 60 Hz");
    BayoControllerDiag diag = {};
    bayo_ds_get_diagnostics(&diag, true);
    NSString *padSummary = @"No Pad";
    if (diag.connected) {
        const char *conn_s = (diag.connection_state == SDL_JOYSTICK_CONNECTION_WIRED) ? "USB"
                           : ((diag.connection_state == SDL_JOYSTICK_CONNECTION_WIRELESS) ? "BT" : "Pad");
        if (diag.power_state == SDL_POWERSTATE_CHARGING && diag.battery_percent >= 0) {
            padSummary = [NSString stringWithFormat:@"%s · Chg %d%%", conn_s, diag.battery_percent];
        } else if (diag.power_state == SDL_POWERSTATE_CHARGED) {
            padSummary = [NSString stringWithFormat:@"%s · Full", conn_s];
        } else if (diag.power_state == SDL_POWERSTATE_ON_BATTERY && diag.battery_percent >= 0) {
            padSummary = [NSString stringWithFormat:@"%s · %d%%", conn_s, diag.battery_percent];
        } else {
            padSummary = [NSString stringWithUTF8String:conn_s];
        }
    }
    NSString *statusStr = [NSString stringWithFormat:@"%.1f FPS  ·  %s  ·  %dx%d@%dHz  ·  %@",
                           g_live_fps > 0.5 ? g_live_fps : (double)bayo_hrr_target_fps(),
                           hrr_state, g_win_width, g_win_height, g_display_hz, padSummary];
    draw_text_ns(statusStr, CGRectMake(52, 88, kCardW - 104, 28), subFont, mutedCol, NSTextAlignmentLeft);

    /* Divider line */
    CGContextSetRGBFillColor(ctx, 0.85, 0.70, 0.36, 0.32);
    CGContextFillRect(ctx, CGRectMake(48, 132, kCardW - 96, 1.5));

    int ic_ovr = bayo_get_icon_style_override();
    int ic_det = bayo_get_detected_icon_style();
    NSString *descStr = @"";

    if (g_tab == TAB_GENERAL) {
        int dhz = g_display_hz > 0 ? g_display_hz : 60;
        NSString *fpsVal = nil;
        int fpv = kFpsPresets[g_fps_preset_idx];
        if (fpv == 0)       fpsVal = [NSString stringWithFormat:@"Auto (%d Hz)", dhz];
        else if (fpv == 60) fpsVal = @"60 FPS (Stock)";
        else                fpsVal = [NSString stringWithFormat:@"%d FPS", fpv];

        NSString *iconVal = nil;
        if (ic_ovr == 0)      iconVal = [NSString stringWithFormat:@"Auto (%s)", ic_det == 2 ? "PS5" : "Xbox"];
        else if (ic_ovr == 2) iconVal = @"PS5 DualSense";
        else                  iconVal = @"Xbox";

        NSString *dispVal = g_is_fullscreen ? @"Fullscreen" : @"Windowed";
        NSString *godVal  = bayo_god_mode() ? @"ON" : @"OFF";
        NSString *ohkVal  = bayo_hit_kill() ? @"ON" : @"OFF";

        NSString *labels[GENERAL_ROW_COUNT] = {
            @"Frame Rate Limit",
            @"Controller Icons",
            @"Display Mode",
            @"God Mode",
            @"One-Hit Kill",
            @"Resume Game",
        };
        NSString *values[GENERAL_ROW_COUNT] = {
            fpsVal, iconVal, dispVal, godVal, ohkVal, nil
        };
        bool is_on[GENERAL_ROW_COUNT] = {
            fpv != 60, ic_ovr == 2 || (ic_ovr == 0 && ic_det == 2), g_is_fullscreen,
            bayo_god_mode() != 0, bayo_hit_kill() != 0, false
        };

        const CGFloat rowStartY = 154;
        const CGFloat rowH = 74;
        const CGFloat rowGap = 12;

        for (int r = 0; r < GENERAL_ROW_COUNT; r++) {
            CGFloat y = rowStartY + r * (rowH + rowGap);
            CGRect rr = CGRectMake(48, y, kCardW - 96, rowH);
            bool sel = (r == g_sel);
            if (sel) {
                cg_fill_rounded_rect(ctx, rr, 14, 0.25, 0.17, 0.36, 0.78);
                cg_stroke_rounded_rect(ctx, rr, 14, 2.0, 0.93, 0.79, 0.46, 0.95);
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

                CGRect pill = CGRectMake(kCardW - 404, y + 13, 336, 48);
                cg_fill_rounded_rect(ctx, pill, 10, sel ? 0.14 : 0.07, sel ? 0.10 : 0.06, sel ? 0.22 : 0.12, 0.92);
                cg_stroke_rounded_rect(ctx, pill, 10, 1.2, 0.85, 0.70, 0.36, sel ? 0.75 : 0.25);

                NSColor *vc = (r == ROW_GOD || r == ROW_OHK) ? (is_on[r] ? onCol : offCol) : (sel ? goldCol : textCol);
                NSString *valDisplay = [NSString stringWithFormat:@"‹   %@   ›", values[r]];
                draw_text_ns(valDisplay, CGRectMake(pill.origin.x + 8, y + 21, pill.size.width - 16, 32),
                             valFont, vc, NSTextAlignmentCenter);
            }
        }

        NSString *descs[GENERAL_ROW_COUNT] = {
            @"Runs gameplay natively up to display refresh rate (120 Hz) at 1.0× speed. Cutscenes keep original audio sync.",
            @"Dynamically swaps in-game HUD & QTE button prompts between PS5 DualSense and Xbox icons without modifying game files.",
            @"Switches between native macOS Fullscreen and centered Windowed mode. Saved automatically.",
            @"Infinite health for testing and practice. Can also be toggled live with F10.",
            @"Enemies die in a single hit for fast chapter testing. Can also be toggled live with F6.",
            @"Close this menu and return to Bayonetta. All changes are saved to recompetta.ini automatically.",
        };
        descStr = descs[(g_sel >= 0 && g_sel < GENERAL_ROW_COUNT) ? g_sel : 0];
    } else if (g_tab == TAB_GRAPHICS) {
        int dof = bayo_fixes_get_dof_mode();
        int sh  = bayo_fixes_get_shadow_filter();
        bool skip_intro = bayo_fixes_get_skip_intro();
        int fov = bayo_fixes_get_fov_deg();
        bool hide_hud = bayo_fixes_get_hide_hud();
        bool no_grad = bayo_fixes_get_disable_gradient() != 0;
        bool cs60 = bayo_fixes_get_cutscenes_60fps();

        NSString *dofVal = [NSString stringWithUTF8String:bayo_fixes_dof_mode_name(dof)];
        NSString *shVal  = [NSString stringWithUTF8String:bayo_fixes_shadow_filter_name(sh)];
        NSString *skipVal = skip_intro ? @"ON" : @"OFF";
        NSString *fovVal = (fov == 0) ? @"Default" : [NSString stringWithFormat:@"%d°", fov];
        NSString *hudVal = hide_hud ? @"ON" : @"OFF";
        NSString *gradVal = no_grad ? @"ON" : @"OFF";
        NSString *cs60Val = cs60 ? @"ON" : @"OFF";

        NSString *labels[GFX_ROW_COUNT] = {
            @"DoF / Bloom Resolution",
            @"Shadow Filter Sharpness",
            @"Skip Intro Movies",
            @"Camera Field of View",
            @"Hide Gameplay HUD",
            @"Disable Scene Gradient",
            @"60 FPS Cutscenes",
        };
        NSString *values[GFX_ROW_COUNT] = {
            dofVal, shVal, skipVal, fovVal, hudVal, gradVal, cs60Val
        };

        const CGFloat rowStartY = 152;
        const CGFloat rowH = 66;
        const CGFloat rowGap = 10;

        for (int r = 0; r < GFX_ROW_COUNT; r++) {
            CGFloat y = rowStartY + r * (rowH + rowGap);
            CGRect rr = CGRectMake(48, y, kCardW - 96, rowH);
            bool sel = (r == g_sel);
            if (sel) {
                cg_fill_rounded_rect(ctx, rr, 12, 0.25, 0.17, 0.36, 0.78);
                cg_stroke_rounded_rect(ctx, rr, 12, 2.0, 0.93, 0.79, 0.46, 0.95);
                cg_fill_rounded_rect(ctx, CGRectMake(54, y + 10, 6, rowH - 20), 3, 0.95, 0.80, 0.44, 1.0);
            } else {
                cg_fill_rounded_rect(ctx, rr, 12, 0.10, 0.09, 0.16, 0.65);
                cg_stroke_rounded_rect(ctx, rr, 12, 1.0, 1.0, 1.0, 1.0, 0.08);
            }

            draw_text_ns(labels[r], CGRectMake(78, y + 17, 480, 32),
                         labelFont, sel ? goldCol : textCol, NSTextAlignmentLeft);

            CGRect pill = CGRectMake(kCardW - 404, y + 10, 336, 46);
            cg_fill_rounded_rect(ctx, pill, 10, sel ? 0.14 : 0.07, sel ? 0.10 : 0.06, sel ? 0.22 : 0.12, 0.92);
            cg_stroke_rounded_rect(ctx, pill, 10, 1.2, 0.85, 0.70, 0.36, sel ? 0.75 : 0.25);

            NSColor *vc = sel ? goldCol : textCol;
            if (r == GROW_DOF && dof == BAYO_DOF_OFF) vc = offCol;
            else if (r == GROW_SHADOW) vc = (sh == BAYO_SHADOW_SHARP) ? onCol : offCol;
            else if (r == GROW_SKIP_INTRO) vc = skip_intro ? onCol : offCol;
            else if (r == GROW_FOV && fov > 0) vc = onCol;
            else if (r == GROW_HIDE_HUD) vc = hide_hud ? onCol : offCol;
            else if (r == GROW_DISABLE_GRADIENT) vc = no_grad ? onCol : offCol;
            else if (r == GROW_CUTSCENES_60FPS) vc = cs60 ? onCol : offCol;

            NSString *valDisplay = [NSString stringWithFormat:@"‹   %@   ›", values[r]];
            draw_text_ns(valDisplay, CGRectMake(pill.origin.x + 8, y + 17, pill.size.width - 16, 30),
                         valFont, vc, NSTextAlignmentCenter);
        }

        NSString *descs[GFX_ROW_COUNT] = {
            @"Scales Bayonetta's hardcoded 720p DoF/Bloom pyramid (320×176 → 32×16) up to 4× for crisp Retina/4K visuals, or Off to disable DoF.",
            @"Sharp (2×) doubles the shadow blur filter render target resolution for cleaner shadow edges at high resolutions.",
            @"Skips the SEGA and PlatinumGames logo movies and opening video at boot, going straight to the title screen (takes effect next launch).",
            @"Overrides vertical gameplay camera FOV live (45°–90°). Set to Default to restore original Bayonetta camera framing.",
            @"Hides the in-game health bar, magic gauge, and combo HUD (GRAPHIC_NO_DISP_HUD) for clean screenshots or immersive play.",
            @"Removes the screen-space colour gradient overlay drawn over the 3D scene (BayoHook's Disable Gradient).",
            @"Prevents Bayonetta from dropping cutscenes to 30 FPS (also applies in Stock 60 FPS mode; HRR mode already paces cutscenes smoothly).",
        };
        descStr = descs[(g_sel >= 0 && g_sel < GFX_ROW_COUNT) ? g_sel : 0];
    } else if (g_tab == TAB_CONTROLLER) {
        /* Controller Diagnostics Banner */
        CGRect banner = CGRectMake(48, 146, kCardW - 96, 68);
        cg_fill_rounded_rect(ctx, banner, 12, 0.12, 0.09, 0.20, 0.82);
        cg_stroke_rounded_rect(ctx, banner, 12, 1.2, 0.85, 0.70, 0.36, 0.45);
        if (diag.connected) {
            const char *conn_s = (diag.connection_state == SDL_JOYSTICK_CONNECTION_WIRED) ? "Wired USB"
                               : ((diag.connection_state == SDL_JOYSTICK_CONNECTION_WIRELESS) ? "Bluetooth" : "Connected");
            NSString *battStr = @"Power: N/A";
            if (diag.power_state == SDL_POWERSTATE_CHARGING) {
                battStr = (diag.battery_percent >= 0) ? [NSString stringWithFormat:@"Charging (%d%%)", diag.battery_percent] : @"Charging";
            } else if (diag.power_state == SDL_POWERSTATE_CHARGED) {
                battStr = @"Battery Full (100%)";
            } else if (diag.power_state == SDL_POWERSTATE_ON_BATTERY) {
                battStr = (diag.battery_percent >= 0) ? [NSString stringWithFormat:@"Battery %d%%", diag.battery_percent] : @"On Battery";
            } else if (diag.power_state == SDL_POWERSTATE_NO_BATTERY) {
                battStr = @"Bus Powered";
            }
            NSString *line1 = [NSString stringWithFormat:@"%s  (%04X:%04X)   ·   %s   ·   %@",
                               diag.name, diag.vendor_id, diag.product_id, conn_s, battStr];
            draw_text_ns(line1, CGRectMake(66, 154, kCardW - 132, 24), diagFont, textCol, NSTextAlignmentLeft);

            NSMutableArray<NSString *> *caps = [NSMutableArray array];
            if (diag.cap_rgb_led)           [caps addObject:@"RGB LED"];
            if (diag.cap_player_led)        [caps addObject:@"Player LED"];
            if (diag.cap_adaptive_triggers) [caps addObject:@"Adaptive Triggers"];
            else if (diag.cap_trigger_rumble) [caps addObject:@"Trigger Rumble"];
            if (diag.cap_rumble)            [caps addObject:@"Rumble"];
            if (diag.cap_touchpad)          [caps addObject:@"Touchpad"];
            if (diag.cap_gyro)              [caps addObject:[NSString stringWithFormat:@"Gyro %.0fHz", diag.gyro_rate_hz]];
            NSString *capsLine = caps.count > 0
                ? [NSString stringWithFormat:@"Capabilities: %@", [caps componentsJoinedByString:@"  ·  "]]
                : @"Capabilities: Standard Gamepad";
            draw_text_ns(capsLine, CGRectMake(66, 182, kCardW - 132, 24), diagFont, goldCol, NSTextAlignmentLeft);
        } else {
            draw_text_ns(@"No Gamepad Connected", CGRectMake(66, 155, kCardW - 132, 24), diagFont, textCol, NSTextAlignmentLeft);
            draw_text_ns(@"Connect a PS5 DualSense, DualSense Edge, DualShock 4, or Xbox controller via USB or Bluetooth.",
                         CGRectMake(66, 182, kCardW - 132, 24), diagFont, mutedCol, NSTextAlignmentLeft);
        }

        int rpct = bayo_ds_get_rumble_pct();
        int lmode = bayo_ds_get_lightbar_mode();
        int lcol = bayo_ds_get_lightbar_color();
        int lbright = bayo_ds_get_lightbar_brightness();
        int tstr = bayo_ds_get_trigger_strength();
        bool pled = bayo_ds_get_player_led();
        bool rexit = bayo_ds_get_restore_on_exit();

        NSString *rumbleVal = (rpct == 0) ? @"OFF" : [NSString stringWithFormat:@"%d%%", rpct];
        NSString *lmodeVal  = [NSString stringWithUTF8String:bayo_ds_lightbar_mode_name(lmode)];
        NSString *lcolVal   = [NSString stringWithUTF8String:bayo_ds_fixed_color_name(lcol)];
        NSString *lbriVal   = [NSString stringWithFormat:@"%d%%", lbright];
        NSString *trigVal   = [NSString stringWithUTF8String:bayo_ds_trigger_strength_name(tstr)];
        NSString *pledVal   = pled ? @"ON" : @"OFF";
        NSString *rexitVal  = rexit ? @"ON" : @"OFF";

        NSString *labels[CTRL_ROW_COUNT] = {
            @"Rumble Strength",
            @"Lightbar Mode",
            @"Fixed Lightbar Color",
            @"Lightbar Brightness",
            @"Adaptive Triggers",
            @"Player LEDs",
            @"Restore LED on Exit",
        };
        NSString *values[CTRL_ROW_COUNT] = {
            rumbleVal, lmodeVal, lcolVal, lbriVal, trigVal, pledVal, rexitVal
        };

        const CGFloat rowStartY = 226;
        const CGFloat rowH = 58;
        const CGFloat rowGap = 8;

        for (int r = 0; r < CTRL_ROW_COUNT; r++) {
            CGFloat y = rowStartY + r * (rowH + rowGap);
            CGRect rr = CGRectMake(48, y, kCardW - 96, rowH);
            bool sel = (r == g_sel);
            if (sel) {
                cg_fill_rounded_rect(ctx, rr, 12, 0.25, 0.17, 0.36, 0.78);
                cg_stroke_rounded_rect(ctx, rr, 12, 2.0, 0.93, 0.79, 0.46, 0.95);
                cg_fill_rounded_rect(ctx, CGRectMake(54, y + 10, 6, rowH - 20), 3, 0.95, 0.80, 0.44, 1.0);
            } else {
                cg_fill_rounded_rect(ctx, rr, 12, 0.10, 0.09, 0.16, 0.65);
                cg_stroke_rounded_rect(ctx, rr, 12, 1.0, 1.0, 1.0, 1.0, 0.08);
            }

            draw_text_ns(labels[r], CGRectMake(78, y + 14, 480, 30),
                         labelFont, sel ? goldCol : textCol, NSTextAlignmentLeft);

            CGRect pill = CGRectMake(kCardW - 404, y + 8, 336, 42);
            cg_fill_rounded_rect(ctx, pill, 10, sel ? 0.14 : 0.07, sel ? 0.10 : 0.06, sel ? 0.22 : 0.12, 0.92);
            cg_stroke_rounded_rect(ctx, pill, 10, 1.2, 0.85, 0.70, 0.36, sel ? 0.75 : 0.25);

            NSColor *vc = sel ? goldCol : textCol;
            if (r == CROW_PLAYER_LED) vc = pled ? onCol : offCol;
            else if (r == CROW_RESTORE_EXIT) vc = rexit ? onCol : offCol;
            else if (r == CROW_RUMBLE && rpct == 0) vc = offCol;
            else if (r == CROW_LIGHTBAR_MODE && lmode == BAYO_LIGHTBAR_OFF) vc = offCol;
            else if (r == CROW_TRIGGERS && tstr == BAYO_TRIGGERS_OFF) vc = offCol;

            NSString *valDisplay = [NSString stringWithFormat:@"‹   %@   ›", values[r]];
            draw_text_ns(valDisplay, CGRectMake(pill.origin.x + 8, y + 14, pill.size.width - 16, 28),
                         valFont, vc, NSTextAlignmentCenter);
        }

        NSString *descs[CTRL_ROW_COUNT] = {
            @"Scales XInput rumble motors (applies a smoother curve on DualSense voice-coil actuators). Set OFF to mute vibration.",
            @"Dynamic tracks Witch Time, low health, combat, cutscenes & pause. Health shows an HP gradient. Off sends zero LED reports.",
            @"Preset color used when Lightbar Mode is Fixed Color. Adjusting this switches Lightbar Mode to Fixed Color.",
            @"Master brightness multiplier for the DualSense / DualShock 4 lightbar (10%–100%).",
            @"DualSense L2/R2 trigger resistance & tactile clicks for Dodge, Bat Within, Witch Time & heavy charge (no-op on unsupported pads).",
            @"Controls the 5-dot player slot indicator under the DualSense touchpad.",
            @"Restores the controller lightbar and adaptive triggers to a neutral state when quitting Recompetta.",
        };
        descStr = descs[(g_sel >= 0 && g_sel < CTRL_ROW_COUNT) ? g_sel : 0];
    } else {
        /* Steam Achievements Status Banner */
        BayoSteamStatus sst = {};
        bayo_steam_get_status(&sst);

        CGRect banner = CGRectMake(48, 146, kCardW - 96, 86);
        cg_fill_rounded_rect(ctx, banner, 12, 0.12, 0.09, 0.20, 0.82);
        cg_stroke_rounded_rect(ctx, banner, 12, 1.2, 0.85, 0.70, 0.36, 0.45);

        NSString *line1 = nil;
        NSColor *line1Col = textCol;
        if (sst.state == BAYO_STEAM_STATE_CONNECTED) {
            line1 = [NSString stringWithFormat:@"Connected to macOS Steam  ·  %s  (%llu)  ·  App 460790",
                     sst.persona[0] ? sst.persona : "Steam User", (unsigned long long)sst.steam_id];
            line1Col = onCol;
        } else if (!sst.opt_in) {
            line1 = @"Offline Shim Active  ·  Real Steam Achievements Disabled (Opt-In Off)";
            line1Col = textCol;
        } else {
            line1 = [NSString stringWithFormat:@"Steam Opt-In Active  ·  %s  (using offline ledger fallback)",
                     bayo_steam_state_name(sst.state)];
            line1Col = warnCol;
        }
        draw_text_ns(line1, CGRectMake(66, 154, kCardW - 132, 24), diagFont, line1Col, NSTextAlignmentLeft);

        NSString *steamCount = (sst.unlocked_steam >= 0)
            ? [NSString stringWithFormat:@"Steam: %d / %d", sst.unlocked_steam, sst.total_achievements]
            : @"Steam: —";
        NSString *line2 = [NSString stringWithFormat:@"%@   ·   Local Ledger: %d / %d   ·   Pending Sync: %d",
                           steamCount, sst.unlocked_local, sst.total_achievements, sst.unsynced_count];
        draw_text_ns(line2, CGRectMake(66, 180, kCardW - 132, 24), diagFont, goldCol, NSTextAlignmentLeft);

        NSString *cloudStatus = sst.cloud_active
            ? [NSString stringWithFormat:@"Steam Cloud: ACTIVE (acct=%s, app=%s)",
               sst.cloud_acct_enabled ? "ON" : "OFF", sst.cloud_app_enabled ? "ON" : "OFF"]
            : (sst.cloud_opt_in ? @"Steam Cloud: Armed (connect Steam to activate)" : @"Saves: Local only");
        NSString *line3 = sst.save_id_mismatch
            ? [NSString stringWithFormat:@"Save SteamID mismatch (saves=%llu) — saves kept untouched; set BAYO_STEAM_ID to override",
               (unsigned long long)sst.save_steam_id]
            : [NSString stringWithFormat:@"Status: %s   ·   %@",
               sst.last_store_status[0] ? sst.last_store_status : "Ready", cloudStatus];
        draw_text_ns(line3, CGRectMake(66, 204, kCardW - 132, 22), diagFont,
                     sst.save_id_mismatch ? warnCol : mutedCol, NSTextAlignmentLeft);

        NSString *enVal = sst.opt_in ? (sst.env_forced ? @"ON (env)" : @"ON") : @"OFF";
        NSString *cloudVal = sst.cloud_opt_in ? (sst.cloud_active ? @"ON (Cloud)" : @"ON (Offline)") : @"OFF (Local)";
        NSString *connVal = (sst.state == BAYO_STEAM_STATE_CONNECTED) ? @"Connected"
                          : (!sst.opt_in ? @"Offline" : @"Reconnect ↻");
        NSString *syncVal = nil;
        if (sst.state != BAYO_STEAM_STATE_CONNECTED) {
            syncVal = (sst.unsynced_count > 0)
                ? [NSString stringWithFormat:@"%d Queued (Offline)", sst.unsynced_count]
                : @"Offline";
        } else if (sst.unsynced_count == 0) {
            syncVal = @"All Synced";
        } else if (g_steam_sync_armed) {
            syncVal = [NSString stringWithFormat:@"Confirm Sync (%d)?", sst.unsynced_count];
        } else {
            syncVal = [NSString stringWithFormat:@"Sync %d Pending →", sst.unsynced_count];
        }
        NSString *toastVal = bayo_steam_get_toasts_enabled() ? @"ON" : @"OFF";

        NSString *labels[STEAM_ROW_COUNT] = {
            @"Steam Integration",
            @"Steam Cloud Saves",
            @"Steam Connection",
            @"Sync Offline Backlog",
            @"Achievement Toasts",
        };
        NSString *values[STEAM_ROW_COUNT] = {
            enVal, cloudVal, connVal, syncVal, toastVal
        };

        const CGFloat rowStartY = 248;
        const CGFloat rowH = 68;
        const CGFloat rowGap = 10;

        for (int r = 0; r < STEAM_ROW_COUNT; r++) {
            CGFloat y = rowStartY + r * (rowH + rowGap);
            CGRect rr = CGRectMake(48, y, kCardW - 96, rowH);
            bool sel = (r == g_sel);
            if (sel) {
                cg_fill_rounded_rect(ctx, rr, 12, 0.25, 0.17, 0.36, 0.78);
                cg_stroke_rounded_rect(ctx, rr, 12, 2.0, 0.93, 0.79, 0.46, 0.95);
                cg_fill_rounded_rect(ctx, CGRectMake(54, y + 10, 6, rowH - 20), 3, 0.95, 0.80, 0.44, 1.0);
            } else {
                cg_fill_rounded_rect(ctx, rr, 12, 0.10, 0.09, 0.16, 0.65);
                cg_stroke_rounded_rect(ctx, rr, 12, 1.0, 1.0, 1.0, 1.0, 0.08);
            }

            draw_text_ns(labels[r], CGRectMake(78, y + 18, 480, 32),
                         labelFont, sel ? goldCol : textCol, NSTextAlignmentLeft);

            CGRect pill = CGRectMake(kCardW - 404, y + 11, 336, 46);
            cg_fill_rounded_rect(ctx, pill, 10, sel ? 0.14 : 0.07, sel ? 0.10 : 0.06, sel ? 0.22 : 0.12, 0.92);
            cg_stroke_rounded_rect(ctx, pill, 10, 1.2, 0.85, 0.70, 0.36, sel ? 0.75 : 0.25);

            NSColor *vc = sel ? goldCol : textCol;
            if (r == SROW_ENABLE) vc = sst.opt_in ? onCol : offCol;
            else if (r == SROW_CLOUD) vc = sst.cloud_active ? onCol : (sst.cloud_opt_in ? warnCol : offCol);
            else if (r == SROW_RECONNECT) vc = (sst.state == BAYO_STEAM_STATE_CONNECTED) ? onCol : (sst.opt_in ? warnCol : offCol);
            else if (r == SROW_SYNC) vc = g_steam_sync_armed ? warnCol : ((sst.state == BAYO_STEAM_STATE_CONNECTED && sst.unsynced_count > 0) ? onCol : offCol);
            else if (r == SROW_TOASTS) vc = bayo_steam_get_toasts_enabled() ? onCol : offCol;

            NSString *valDisplay = (r == SROW_ENABLE || r == SROW_CLOUD || r == SROW_TOASTS)
                ? [NSString stringWithFormat:@"‹   %@   ›", values[r]]
                : values[r];
            draw_text_ns(valDisplay, CGRectMake(pill.origin.x + 8, y + 18, pill.size.width - 16, 30),
                         valFont, vc, NSTextAlignmentCenter);
        }

        NSString *descs[STEAM_ROW_COUNT] = {
            @"Unofficial opt-in. Uses your running macOS Steam client (App ID 460790) for achievements, stats, and leaderboards. Playtime and presence may update.",
            @"Opt-in Steam Cloud saves (ISteamRemoteStorage013). When ON and connected, saves read/write via Steam Cloud instead of local Application Support.",
            @"Connects directly to Steam.app's local steamclient.dylib (no extra files needed). Press Enter / A to retry if you just opened Steam.",
            @"Pushes achievements recorded offline in Recompetta to your real Steam profile (requires confirmation). Never clears or re-locks achievements.",
            @"Displays Recompetta's native Metal unlock toast when an achievement triggers (recommended since Steam's overlay does not attach).",
        };
        descStr = descs[(g_sel >= 0 && g_sel < STEAM_ROW_COUNT) ? g_sel : 0];
    }

    /* Contextual description box */
    CGRect descBox = CGRectMake(48, 704, kCardW - 96, 66);
    cg_fill_rounded_rect(ctx, descBox, 12, 0.08, 0.07, 0.13, 0.80);
    draw_text_ns(descStr, CGRectMake(66, 714, kCardW - 132, 48), descFont, mutedCol, NSTextAlignmentLeft);

    /* Footer controls hint */
    NSString *footer = (ic_det == 2 && ic_ovr != 1)
        ? @"L1/R1 / Tab: Tab   ·   D-Pad: Move   ·   ✕ / ◀▶: Change   ·   ◯ / Esc: Close   ·   F1 / L1+R1+Options"
        : @"LB/RB / Tab: Tab   ·   D-Pad: Move   ·   A / ◀▶: Change   ·   B / Esc: Close   ·   F1 / LB+RB+Start";
    draw_text_ns(footer, CGRectMake(48, 792, kCardW - 96, 28), footerFont, goldCol, NSTextAlignmentCenter);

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
        } else if (strcmp(k, "rumble_strength") == 0) {
            bayo_ds_set_rumble_pct(atoi(v));
        } else if (strcmp(k, "lightbar_mode") == 0) {
            if (strcmp(v, "health") == 0)     bayo_ds_set_lightbar_mode(BAYO_LIGHTBAR_HEALTH);
            else if (strcmp(v, "fixed") == 0) bayo_ds_set_lightbar_mode(BAYO_LIGHTBAR_FIXED);
            else if (strcmp(v, "off") == 0)   bayo_ds_set_lightbar_mode(BAYO_LIGHTBAR_OFF);
            else                              bayo_ds_set_lightbar_mode(BAYO_LIGHTBAR_DYNAMIC);
        } else if (strcmp(k, "lightbar_color") == 0) {
            bayo_ds_set_lightbar_color(atoi(v));
        } else if (strcmp(k, "lightbar_brightness") == 0) {
            bayo_ds_set_lightbar_brightness(atoi(v));
        } else if (strcmp(k, "player_led") == 0) {
            bayo_ds_set_player_led(atoi(v) != 0);
        } else if (strcmp(k, "restore_led_on_exit") == 0) {
            bayo_ds_set_restore_on_exit(atoi(v) != 0);
        } else if (strcmp(k, "adaptive_triggers") == 0) {
            if (strcmp(v, "off") == 0)         bayo_ds_set_trigger_strength(BAYO_TRIGGERS_OFF);
            else if (strcmp(v, "light") == 0)  bayo_ds_set_trigger_strength(BAYO_TRIGGERS_LIGHT);
            else if (strcmp(v, "strong") == 0) bayo_ds_set_trigger_strength(BAYO_TRIGGERS_STRONG);
            else                               bayo_ds_set_trigger_strength(BAYO_TRIGGERS_MEDIUM);
        } else if (strcmp(k, "steam_achievements") == 0) {
            bayo_steam_set_enabled_from_config(atoi(v) != 0);
        } else if (strcmp(k, "steam_cloud_saves") == 0) {
            bayo_steam_set_cloud_enabled_from_config(atoi(v) != 0);
        } else if (strcmp(k, "achievement_toasts") == 0) {
            bayo_steam_set_toasts_enabled(atoi(v) != 0);
        } else if (strcmp(k, "dof_scale") == 0) {
            bayo_fixes_set_dof_mode(atoi(v));
        } else if (strcmp(k, "shadow_filter") == 0) {
            bayo_fixes_set_shadow_filter(atoi(v));
        } else if (strcmp(k, "skip_intro_movies") == 0) {
            bayo_fixes_set_skip_intro(atoi(v) != 0);
        } else if (strcmp(k, "fov_deg") == 0) {
            bayo_fixes_set_fov_deg(atoi(v));
        } else if (strcmp(k, "hide_hud") == 0) {
            bayo_fixes_set_hide_hud(atoi(v) != 0);
        } else if (strcmp(k, "disable_gradient") == 0) {
            bayo_fixes_set_disable_gradient(atoi(v) != 0 ? 1 : 0);
        } else if (strcmp(k, "cutscenes_60fps") == 0) {
            bayo_fixes_set_cutscenes_60fps(atoi(v) != 0);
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
    int lm = bayo_ds_get_lightbar_mode();
    const char *lm_s = (lm == BAYO_LIGHTBAR_HEALTH) ? "health"
                     : ((lm == BAYO_LIGHTBAR_FIXED) ? "fixed"
                     : ((lm == BAYO_LIGHTBAR_OFF) ? "off" : "dynamic"));
    int ts = bayo_ds_get_trigger_strength();
    const char *ts_s = (ts == BAYO_TRIGGERS_OFF) ? "off"
                     : ((ts == BAYO_TRIGGERS_LIGHT) ? "light"
                     : ((ts == BAYO_TRIGGERS_STRONG) ? "strong" : "medium"));
    fprintf(f, "god_mode=%d\n", bayo_god_mode());
    fprintf(f, "one_hit_kill=%d\n", bayo_hit_kill());
    fprintf(f, "rumble_strength=%d\n", bayo_ds_get_rumble_pct());
    fprintf(f, "lightbar_mode=%s\n", lm_s);
    fprintf(f, "lightbar_color=%d\n", bayo_ds_get_lightbar_color());
    fprintf(f, "lightbar_brightness=%d\n", bayo_ds_get_lightbar_brightness());
    fprintf(f, "player_led=%d\n", bayo_ds_get_player_led() ? 1 : 0);
    fprintf(f, "restore_led_on_exit=%d\n", bayo_ds_get_restore_on_exit() ? 1 : 0);
    fprintf(f, "adaptive_triggers=%s\n", ts_s);
    fprintf(f, "steam_achievements=%d\n", bayo_steam_get_enabled() ? 1 : 0);
    fprintf(f, "steam_cloud_saves=%d\n", bayo_steam_get_cloud_enabled() ? 1 : 0);
    fprintf(f, "achievement_toasts=%d\n", bayo_steam_get_toasts_enabled() ? 1 : 0);
    fprintf(f, "dof_scale=%d\n", bayo_fixes_get_dof_mode());
    fprintf(f, "shadow_filter=%d\n", bayo_fixes_get_shadow_filter());
    fprintf(f, "skip_intro_movies=%d\n", bayo_fixes_get_skip_intro() ? 1 : 0);
    fprintf(f, "fov_deg=%d\n", bayo_fixes_get_fov_deg());
    fprintf(f, "hide_hud=%d\n", bayo_fixes_get_hide_hud() ? 1 : 0);
    fprintf(f, "disable_gradient=%d\n", bayo_fixes_get_disable_gradient() ? 1 : 0);
    fprintf(f, "cutscenes_60fps=%d\n", bayo_fixes_get_cutscenes_60fps() ? 1 : 0);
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

extern "C" void bayo_overlay_show_achievement_toast(const char *title, const char *subtitle, bool on_steam) {
    if (!title || !title[0]) return;
    pthread_mutex_lock(&g_toast_mtx);
    if (g_toast_q_cnt < 8) {
        ToastItem *it = &g_toast_q[g_toast_q_cnt++];
        snprintf(it->title, sizeof(it->title), "%s", title);
        snprintf(it->subtitle, sizeof(it->subtitle), "%s", subtitle ? subtitle : "");
        it->on_steam = on_steam;
    }
    pthread_mutex_unlock(&g_toast_mtx);
}

static bool toast_has_active_or_queued(void) {
    if (g_toast_active) return true;
    pthread_mutex_lock(&g_toast_mtx);
    bool any = (g_toast_q_cnt > 0);
    pthread_mutex_unlock(&g_toast_mtx);
    return any;
}

extern "C" bool bayo_overlay_needs_render(void) {
    return bayo_overlay_is_open() || toast_has_active_or_queued();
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
        int rcnt = current_row_count();
        switch (ev->key.scancode) {
            case SDL_SCANCODE_ESCAPE:
                bayo_overlay_set_open(false);
                return true;
            case SDL_SCANCODE_TAB:
                switch_tab(g_tab + ((ev->key.mod & SDL_KMOD_SHIFT) ? -1 : +1));
                return true;
            case SDL_SCANCODE_Q:
                switch_tab(g_tab - 1);
                return true;
            case SDL_SCANCODE_E:
                switch_tab(g_tab + 1);
                return true;
            case SDL_SCANCODE_UP:
            case SDL_SCANCODE_W:
                g_sel = (g_sel - 1 + rcnt) % rcnt;
                g_steam_sync_armed = false;
                g_dirty = true;
                return true;
            case SDL_SCANCODE_DOWN:
            case SDL_SCANCODE_S:
                g_sel = (g_sel + 1) % rcnt;
                g_steam_sync_armed = false;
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

    /* Mouse hover & click on overlay tabs & rows */
    if (ev->type == SDL_EVENT_MOUSE_MOTION || ev->type == SDL_EVENT_MOUSE_BUTTON_DOWN) {
        float mx = (ev->type == SDL_EVENT_MOUSE_MOTION) ? ev->motion.x : ev->button.x;
        float my = (ev->type == SDL_EVENT_MOUSE_MOTION) ? ev->motion.y : ev->button.y;
        if (g_card_win_w > 1.0f && g_card_win_h > 1.0f) {
            float cx = (mx - g_card_win_x) * ((float)kCardW / g_card_win_w);
            float cy = (my - g_card_win_y) * ((float)kCardH / g_card_win_h);
            bool inside = (cx >= 0 && cx <= kCardW && cy >= 0 && cy <= kCardH);
            if (inside && ev->type == SDL_EVENT_MOUSE_BUTTON_DOWN && ev->button.button == 1 && cy >= 32.0f && cy <= 76.0f) {
                if (cx >= 460.0f && cx <= 600.0f)  { switch_tab(TAB_GENERAL); return true; }
                if (cx >= 612.0f && cx <= 756.0f)  { switch_tab(TAB_GRAPHICS); return true; }
                if (cx >= 768.0f && cx <= 924.0f)  { switch_tab(TAB_CONTROLLER); return true; }
                if (cx >= 936.0f && cx <= 1072.0f) { switch_tab(TAB_STEAM); return true; }
            }
            if (inside && cx >= 48 && cx <= kCardW - 48) {
                int rcnt = current_row_count();
                float rowStartY = (g_tab == TAB_GENERAL) ? 154.0f
                                : ((g_tab == TAB_GRAPHICS) ? 152.0f
                                : ((g_tab == TAB_CONTROLLER) ? 226.0f : 248.0f));
                float rowH      = (g_tab == TAB_GRAPHICS) ? 66.0f
                                : ((g_tab == TAB_CONTROLLER) ? 58.0f
                                : ((g_tab == TAB_STEAM) ? 68.0f : 74.0f));
                float rowStride = (g_tab == TAB_GRAPHICS) ? 76.0f
                                : ((g_tab == TAB_CONTROLLER) ? 66.0f
                                : ((g_tab == TAB_STEAM) ? 78.0f : 86.0f));
                for (int r = 0; r < rcnt; r++) {
                    float ry = rowStartY + r * rowStride;
                    if (cy >= ry && cy <= ry + rowH) {
                        if (g_sel != r) { g_sel = r; g_steam_sync_armed = false; g_dirty = true; }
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
        int rcnt = current_row_count();
        int ly = SDL_GetGamepadAxis(gp, SDL_GAMEPAD_AXIS_LEFTY);
        int lx = SDL_GetGamepadAxis(gp, SDL_GAMEPAD_AXIS_LEFTX);
        int sy = (ly < -16000) ? -1 : ((ly > 16000) ? +1 : 0);
        int sx = (lx < -16000) ? -1 : ((lx > 16000) ? +1 : 0);

        /* L1 / R1 switches tabs (ignore while Start or both shoulders are held for the toggle combo) */
        if (!st && !(l1 && r1)) {
            if (l1 && !g_prev_l1) switch_tab(g_tab - 1);
            if (r1 && !g_prev_r1) switch_tab(g_tab + 1);
        }

        if ((up && !g_prev_up) || (sy == -1 && (g_stick_y_dir != -1 || t >= g_stick_y_next_ms))) {
            g_sel = (g_sel - 1 + rcnt) % rcnt;
            g_steam_sync_armed = false;
            g_dirty = true;
            g_stick_y_next_ms = t + (g_stick_y_dir != -1 ? 300 : 140);
        } else if ((down && !g_prev_down) || (sy == +1 && (g_stick_y_dir != +1 || t >= g_stick_y_next_ms))) {
            g_sel = (g_sel + 1) % rcnt;
            g_steam_sync_armed = false;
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
    g_prev_l1 = l1; g_prev_r1 = r1;
}

static void redraw_toast_texture(id<MTLDevice> dev, float alpha) {
    if (!g_toast_pixels) {
        g_toast_pixels = (uint8_t *)calloc((size_t)kToastW * (size_t)kToastH * 4u, 1);
    } else {
        memset(g_toast_pixels, 0, (size_t)kToastW * (size_t)kToastH * 4u);
    }
    if (!g_toast_tex) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:kToastW height:kToastH mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        g_toast_tex = [dev newTextureWithDescriptor:td];
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(g_toast_pixels, kToastW, kToastH, 8, kToastW * 4, cs,
                                             (uint32_t)kCGBitmapByteOrder32Little | (uint32_t)kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(cs);

    CGContextSetAlpha(ctx, alpha);
    CGContextTranslateCTM(ctx, 0, kToastH);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    NSGraphicsContext *nsgc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:nsgc];

    cg_fill_rounded_rect(ctx, CGRectMake(6, 6, kToastW - 12, kToastH - 12), 18, 0.06, 0.05, 0.11, 0.94);
    cg_stroke_rounded_rect(ctx, CGRectMake(8, 8, kToastW - 16, kToastH - 16), 16, 2.2, 0.90, 0.74, 0.38, 0.92);
    /* Left trophy badge */
    cg_fill_rounded_rect(ctx, CGRectMake(20, 22, 88, 92), 14, 0.24, 0.16, 0.36, 0.92);
    cg_stroke_rounded_rect(ctx, CGRectMake(20, 22, 88, 92), 14, 1.5, 0.93, 0.79, 0.46, 0.85);

    NSFont *iconFont   = [NSFont systemFontOfSize:44 weight:NSFontWeightBold];
    NSFont *kickerFont = [NSFont systemFontOfSize:15 weight:NSFontWeightBold];
    NSFont *tTitleFont = [NSFont systemFontOfSize:24 weight:NSFontWeightBold];
    NSFont *tSubFont   = [NSFont systemFontOfSize:17 weight:NSFontWeightMedium];

    NSColor *goldCol  = [NSColor colorWithRed:0.95 green:0.80 blue:0.45 alpha:1.0];
    NSColor *textCol  = [NSColor colorWithRed:0.96 green:0.95 blue:0.98 alpha:1.0];
    NSColor *mutedCol = [NSColor colorWithRed:0.74 green:0.72 blue:0.81 alpha:1.0];
    NSColor *steamCol = [NSColor colorWithRed:0.42 green:0.92 blue:0.65 alpha:1.0];

    draw_text_ns(@"★", CGRectMake(20, 36, 88, 56), iconFont, goldCol, NSTextAlignmentCenter);

    NSString *kicker = g_toast_cur.on_steam ? @"ACHIEVEMENT UNLOCKED  ·  STEAM" : @"ACHIEVEMENT UNLOCKED  ·  LOCAL";
    draw_text_ns(kicker, CGRectMake(126, 22, kToastW - 150, 22), kickerFont,
                 g_toast_cur.on_steam ? steamCol : goldCol, NSTextAlignmentLeft);

    NSString *titleNs = [NSString stringWithUTF8String:g_toast_cur.title];
    draw_text_ns(titleNs ? titleNs : @"Achievement", CGRectMake(126, 46, kToastW - 150, 34),
                 tTitleFont, textCol, NSTextAlignmentLeft);

    NSString *subNs = [NSString stringWithUTF8String:g_toast_cur.subtitle];
    draw_text_ns(subNs ? subNs : @"", CGRectMake(126, 84, kToastW - 150, 28),
                 tSubFont, mutedCol, NSTextAlignmentLeft);

    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(ctx);

    [g_toast_tex replaceRegion:MTLRegionMake2D(0, 0, kToastW, kToastH)
                   mipmapLevel:0
                     withBytes:g_toast_pixels
                   bytesPerRow:kToastW * 4u];
    g_toast_tex_dirty = false;
}

/* ============================================================================
 * Metal Overlay & Achievement Toast Compositor (0.00 ms when idle)
 * ============================================================================ */
void bayo_overlay_render(id<MTLDevice> dev,
                         id<MTLCommandBuffer> cmd,
                         id<MTLTexture> dst_tex,
                         id<MTLFunction> blit_vs,
                         id<MTLFunction> blit_ps,
                         id<MTLSamplerState> sampler) {
    if (!dev || !cmd || !dst_tex || !blit_vs || !blit_ps || !sampler) return;

    uint64_t t = now_ms();

    /* Advance toast queue */
    if (g_toast_active && (t - g_toast_start_ms >= kToastDurationMs)) {
        g_toast_active = false;
    }
    if (!g_toast_active) {
        pthread_mutex_lock(&g_toast_mtx);
        if (g_toast_q_cnt > 0) {
            g_toast_cur = g_toast_q[0];
            if (g_toast_q_cnt > 1) {
                memmove(&g_toast_q[0], &g_toast_q[1], sizeof(ToastItem) * (size_t)(g_toast_q_cnt - 1));
            }
            g_toast_q_cnt--;
            g_toast_active = true;
            g_toast_start_ms = t;
            g_toast_tex_dirty = true;
        }
        pthread_mutex_unlock(&g_toast_mtx);
    }

    if (!g_open && !g_toast_active) return;

    ensure_overlay_metal(dev, blit_vs, blit_ps, dst_tex.pixelFormat);
    if (!g_overlay_pso || !g_dim_tex) return;

    double dw = (double)dst_tex.width;
    double dh = (double)dst_tex.height;

    if (g_open && (g_dirty || !g_card_tex || (t - g_last_fps_redraw_ms >= 500))) {
        redraw_card_texture(dev);
    }

    float toast_alpha = 1.0f;
    double toast_slide = 0.0;
    if (g_toast_active) {
        uint64_t elapsed = t - g_toast_start_ms;
        if (elapsed < 260) {
            float p = (float)elapsed / 260.0f;
            toast_alpha = p;
            toast_slide = (1.0 - (double)p) * (1.0 - (double)p);
            g_toast_tex_dirty = true;
        } else if (elapsed > kToastDurationMs - 450) {
            float p = (float)(kToastDurationMs - elapsed) / 450.0f;
            toast_alpha = p < 0.0f ? 0.0f : p;
            g_toast_tex_dirty = true;
        }
        if (g_toast_tex_dirty || !g_toast_tex) {
            redraw_toast_texture(dev, toast_alpha);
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

    if (g_open) {
        /* Fit card cleanly at ~68% screen height (clamped to <= 88% width) */
        double target_h = dh * 0.68;
        if (target_h > (double)kCardH * 1.35) target_h = (double)kCardH * 1.35;
        double scale = target_h / (double)kCardH;
        if ((double)kCardW * scale > dw * 0.88) scale = (dw * 0.88) / (double)kCardW;
        double cw = (double)kCardW * scale;
        double ch = (double)kCardH * scale;
        double cx = (dw - cw) * 0.5;
        double cy = (dh - ch) * 0.5;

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
    }

    if (g_toast_active && g_toast_tex) {
        double tscale = (dh * 0.095) / (double)kToastH;
        if (tscale > 1.05) tscale = 1.05;
        if (tscale < 0.55) tscale = 0.55;
        double tw = (double)kToastW * tscale;
        double th = (double)kToastH * tscale;
        double margin = 28.0 * tscale;
        double tx = dw - tw - margin + toast_slide * (tw * 0.25);
        double ty = dh - th - margin;
        MTLViewport vp_toast = { tx, ty, tw, th, 0.0, 1.0 };
        [enc setViewport:vp_toast];
        [enc setFragmentTexture:g_toast_tex atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }

    [enc endEncoding];
}
