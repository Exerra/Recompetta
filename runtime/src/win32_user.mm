/* win32_user.mm - USER32.dll (51), GDI32.dll (2), IMM32.dll (3) bridged to SDL3 + Metal view. */
#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "bayo_rt.h"
#include "bayo_hrr.h"
#include "bayo_overlay.h"
#include "bayo_dualsense.h"

extern void bayo_input_process_sdl_event(const SDL_Event *ev);
extern void bayo_input_poll_sdl(void);
extern void bayo_update_window_title(void);

/* Shared SDL3 window, Metal layer & native macOS display state accessed by d3d9_metal.mm */
SDL_Window    *g_sdl_window       = NULL;
SDL_MetalView  g_metal_view       = NULL;
int            g_win_width        = 1920;
int            g_win_height       = 1080;
int            g_display_w        = 1920;
int            g_display_h        = 1080;
int            g_display_hz       = 60;
int            g_display_hz_milli = 60000;
float          g_display_scale    = 1.0f;
bool           g_is_fullscreen    = true;
bool           g_guest_borderless = true;
bool           g_start_windowed   = false;
static bool    g_display_probed   = false;
static u32     g_wndproc_va       = 0;
static u32     g_main_hwnd        = 0x00010001u;
static bool    g_quit_req         = false;

void bayo_set_start_windowed(bool windowed) {
    g_start_windowed = windowed;
}

void bayo_probe_native_display(void) {
    if (!SDL_WasInit(SDL_INIT_VIDEO)) {
        SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
        bayo_ds_set_sdl_hints();
        SDL_SetHint(SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "1");
        SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD | SDL_INIT_EVENTS);
        bayo_ds_init();
    }
    SDL_DisplayID did = g_sdl_window ? SDL_GetDisplayForWindow(g_sdl_window) : SDL_GetPrimaryDisplay();
    if (!did) did = SDL_GetPrimaryDisplay();
    const SDL_DisplayMode *dm = did ? SDL_GetDesktopDisplayMode(did) : NULL;
    if (dm && dm->w > 0 && dm->h > 0) {
        float dens = dm->pixel_density > 0.0f ? dm->pixel_density : 1.0f;
        g_display_w = (int)lroundf((float)dm->w * dens);
        g_display_h = (int)lroundf((float)dm->h * dens);
        g_display_hz = dm->refresh_rate > 0.0f ? (int)lroundf(dm->refresh_rate) : 60;
        g_display_hz_milli = dm->refresh_rate > 0.0f ? (int)lroundf(dm->refresh_rate * 1000.0f) : 60000;
        g_display_scale = dens;
        g_display_probed = true;
        bayo_hrr_set_display_hz(g_display_hz, g_display_hz_milli, -1);
    }
}

void bayo_apply_window_mode(bool fullscreen, int req_w, int req_h) {
    if (!g_sdl_window) return;
    bayo_probe_native_display();
    g_is_fullscreen = fullscreen;
    if (fullscreen) {
        SDL_SetWindowFullscreenMode(g_sdl_window, NULL); /* Native desktop fullscreen */
        SDL_SetWindowFullscreen(g_sdl_window, true);
        SDL_SyncWindow(g_sdl_window);
        SDL_GetWindowSizeInPixels(g_sdl_window, &g_win_width, &g_win_height);
        if (g_win_width > 0 && g_win_height > 0) {
            /* Keep native display dimensions aligned with actual fullscreen Metal drawable */
            g_display_w = g_win_width;
            g_display_h = g_win_height;
        }
    } else {
        SDL_SetWindowFullscreen(g_sdl_window, false);
        SDL_SyncWindow(g_sdl_window);
        float scale = g_display_scale > 0.0f ? g_display_scale : 1.0f;
        int pt_w = (req_w > 0) ? (int)lroundf((float)req_w / scale) : 1280;
        int pt_h = (req_h > 0) ? (int)lroundf((float)req_h / scale) : 720;
        if (pt_w < 640) pt_w = 640;
        if (pt_h < 360) pt_h = 360;
        SDL_DisplayID did = SDL_GetDisplayForWindow(g_sdl_window);
        SDL_Rect usable = { 0, 0, 0, 0 };
        if (did && SDL_GetDisplayUsableBounds(did, &usable) && usable.w > 0 && usable.h > 0) {
            int max_w = usable.w - 32;
            int max_h = usable.h - 48;
            if (max_w > 320 && max_h > 200 && (pt_w > max_w || pt_h > max_h)) {
                double sx = (double)max_w / (double)pt_w;
                double sy = (double)max_h / (double)pt_h;
                double s = (sx < sy) ? sx : sy;
                pt_w = (int)lround((double)pt_w * s);
                pt_h = (int)lround((double)pt_h * s);
            }
        }
        SDL_SetWindowSize(g_sdl_window, pt_w, pt_h);
        SDL_SetWindowPosition(g_sdl_window, SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED);
        SDL_SyncWindow(g_sdl_window);
        SDL_GetWindowSizeInPixels(g_sdl_window, &g_win_width, &g_win_height);
    }
    fprintf(stderr, "[win] Applied %s mode (req=%dx%d -> drawable=%dx%d, native=%dx%d@%dHz)\n",
            fullscreen ? "FULLSCREEN" : "WINDOWED", req_w, req_h, g_win_width, g_win_height,
            g_display_w, g_display_h, g_display_hz);
}

/* Pending synthetic Win32 message queue */
typedef struct WinMsg {
    u32 hwnd, msg, wparam, lparam, time, ptx, pty;
} WinMsg;
#define MSG_Q_CAP 256
static WinMsg g_msg_q[MSG_Q_CAP];
static int g_msg_head = 0, g_msg_tail = 0;

static void push_win_msg(u32 msg, u32 wp, u32 lp) {
    int nxt = (g_msg_tail + 1) % MSG_Q_CAP;
    if (nxt == g_msg_head) return;
    g_msg_q[g_msg_tail] = (WinMsg){ g_main_hwnd, msg, wp, lp, (u32)SDL_GetTicks(), 0, 0 };
    g_msg_tail = nxt;
}

static u32 sdl_key_to_vk(SDL_Scancode sc) {
    if (sc >= SDL_SCANCODE_A && sc <= SDL_SCANCODE_Z) return 'A' + (sc - SDL_SCANCODE_A);
    if (sc >= SDL_SCANCODE_1 && sc <= SDL_SCANCODE_9) return '1' + (sc - SDL_SCANCODE_1);
    if (sc == SDL_SCANCODE_0) return '0';
    switch (sc) {
        case SDL_SCANCODE_RETURN: return 0x0D;
        case SDL_SCANCODE_ESCAPE: return 0x1B;
        case SDL_SCANCODE_BACKSPACE: return 0x08;
        case SDL_SCANCODE_TAB: return 0x09;
        case SDL_SCANCODE_SPACE: return 0x20;
        case SDL_SCANCODE_LEFT: return 0x25;
        case SDL_SCANCODE_UP: return 0x26;
        case SDL_SCANCODE_RIGHT: return 0x27;
        case SDL_SCANCODE_DOWN: return 0x28;
        case SDL_SCANCODE_LSHIFT: case SDL_SCANCODE_RSHIFT: return 0x10;
        case SDL_SCANCODE_LCTRL: case SDL_SCANCODE_RCTRL: return 0x11;
        case SDL_SCANCODE_LALT: case SDL_SCANCODE_RALT: return 0x12;
        default: return 0;
    }
}

void bayo_pump_sdl_events(void) {
    SDL_Event ev;
    while (SDL_PollEvent(&ev)) {
        bayo_input_process_sdl_event(&ev);
        switch (ev.type) {
            case SDL_EVENT_QUIT:
                g_quit_req = true;
                bayo_ds_shutdown();
                push_win_msg(0x0012u /* WM_QUIT */, 0, 0);
                break;
            case SDL_EVENT_WINDOW_RESIZED:
            case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
                SDL_GetWindowSizeInPixels(g_sdl_window, &g_win_width, &g_win_height);
                push_win_msg(0x0005u /* WM_SIZE */, 0, ((u32)g_win_height << 16) | (u32)g_win_width);
                break;
            case SDL_EVENT_KEY_DOWN: {
                bool alt_enter = (ev.key.scancode == SDL_SCANCODE_RETURN) && (ev.key.mod & SDL_KMOD_ALT) && !ev.key.repeat;
                bool cmd_ctrl_f = (ev.key.scancode == SDL_SCANCODE_F) && (ev.key.mod & SDL_KMOD_GUI) && (ev.key.mod & SDL_KMOD_CTRL) && !ev.key.repeat;
                bool f11 = (ev.key.scancode == SDL_SCANCODE_F11) && !ev.key.repeat;
                if (alt_enter || cmd_ctrl_f || f11) {
                    bayo_apply_window_mode(!g_is_fullscreen, g_is_fullscreen ? (int)(g_display_w * 0.75) : g_display_w,
                                           g_is_fullscreen ? (int)(g_display_h * 0.75) : g_display_h);
                    bayo_config_save();
                    bayo_overlay_mark_dirty();
                    push_win_msg(0x0005u /* WM_SIZE */, 0, ((u32)g_win_height << 16) | (u32)g_win_width);
                    break;
                }
                if (bayo_overlay_input_blocked()) break;
                u32 vk = sdl_key_to_vk(ev.key.scancode);
                if (vk) push_win_msg(0x0100u /* WM_KEYDOWN */, vk, 1);
                break;
            }
            case SDL_EVENT_KEY_UP: {
                if (bayo_overlay_input_blocked()) break;
                u32 vk = sdl_key_to_vk(ev.key.scancode);
                if (vk) push_win_msg(0x0101u /* WM_KEYUP */, vk, 0xC0000001u);
                break;
            }
            case SDL_EVENT_WINDOW_FOCUS_GAINED:
                bayo_ds_on_focus_changed(true);
                push_win_msg(0x0006u /* WM_ACTIVATE */, 1, 0);
                push_win_msg(0x001Cu /* WM_ACTIVATEAPP */, 1, 0);
                push_win_msg(0x0007u /* WM_SETFOCUS */, 0, 0);
                break;
            case SDL_EVENT_WINDOW_FOCUS_LOST:
                bayo_ds_on_focus_changed(false);
                push_win_msg(0x0006u /* WM_ACTIVATE */, 0, 0);
                push_win_msg(0x001Cu /* WM_ACTIVATEAPP */, 0, 0);
                break;
            default: break;
        }
    }
    bayo_input_poll_sdl();
}

static void u32_RegisterClassExA(XCtx *c) {
    u32 wc = g_arg(c, 0);
    if (wc) g_wndproc_va = M32(wc + 8); /* lpfnWndProc */
    ret_stdcall(c, 0xC001u, 4);
}
static void u32_UnregisterClassA(XCtx *c) { ret_stdcall(c, 1, 8); }

static void u32_CreateWindowExA(XCtx *c) {
    const char *title = gstr(g_arg(c, 2));
    int w = (int)g_arg(c, 6);
    int h = (int)g_arg(c, 7);
    bayo_probe_native_display();

    if (!g_sdl_window) {
        bool start_fs = !g_start_windowed;
        float scale = g_display_scale > 0.0f ? g_display_scale : 1.0f;
        int init_w = start_fs ? (int)lroundf((float)g_display_w / scale) : ((w > 0 && w != (int)0x80000000u) ? w : 1280);
        int init_h = start_fs ? (int)lroundf((float)g_display_h / scale) : ((h > 0 && h != (int)0x80000000u) ? h : 720);
        if (init_w <= 0) init_w = 1280;
        if (init_h <= 0) init_h = 720;

        SDL_WindowFlags flags = SDL_WINDOW_METAL | SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (start_fs) flags |= SDL_WINDOW_FULLSCREEN;

        g_sdl_window = SDL_CreateWindow(
            title && title[0] ? title : "Recompetta (Apple Silicon Metal)",
            init_w, init_h, flags
        );
        if (g_sdl_window) {
            g_is_fullscreen = start_fs;
            g_guest_borderless = start_fs;
            g_metal_view = SDL_Metal_CreateView(g_sdl_window);
            SDL_SyncWindow(g_sdl_window);
            SDL_GetWindowSizeInPixels(g_sdl_window, &g_win_width, &g_win_height);
            if (start_fs && g_win_width > 0 && g_win_height > 0) {
                g_display_w = g_win_width;
                g_display_h = g_win_height;
            }
            bayo_update_window_title();
            fprintf(stderr, "[win] Created SDL3 Metal window %dx%d %s (drawable %dx%d, native %dx%d@%dHz scale=%.1fx)\n",
                    init_w, init_h, start_fs ? "FULLSCREEN" : "WINDOWED",
                    g_win_width, g_win_height, g_display_w, g_display_h, g_display_hz, g_display_scale);
        }
    }
    /* Dispatch WM_CREATE to guest WndProc if registered */
    if (g_wndproc_va) {
        u32 args[4] = { g_main_hwnd, 0x0001u /* WM_CREATE */, 0, 0 };
        bayo_call_guest_stdcall(c, g_wndproc_va, 4, args);
    }
    ret_stdcall(c, g_main_hwnd, 48);
}

static void u32_DestroyWindow(XCtx *c) { ret_stdcall(c, 1, 4); }
static void u32_ShowWindow(XCtx *c) {
    if (g_sdl_window) {
        SDL_ShowWindow(g_sdl_window);
        SDL_RaiseWindow(g_sdl_window);
        push_win_msg(0x0006u, 1, 0);
        push_win_msg(0x001Cu, 1, 0);
    }
    ret_stdcall(c, 1, 8);
}
static void u32_UpdateWindow(XCtx *c) { ret_stdcall(c, 1, 4); }
static void u32_SetWindowTextA(XCtx *c) {
    /* Preserve our native Apple Silicon Metal + active controller icon indicator in title bar */
    bayo_update_window_title();
    ret_stdcall(c, 1, 8);
}
static void u32_PeekMessageA(XCtx *c) {
    u32 msg_va = g_arg(c, 0);
    u32 remove = g_arg(c, 4);
    bayo_pump_sdl_events();
    if (g_msg_head != g_msg_tail) {
        WinMsg m = g_msg_q[g_msg_head];
        if (remove & 1u) g_msg_head = (g_msg_head + 1) % MSG_Q_CAP;
        if (msg_va) {
            M32(msg_va + 0)  = m.hwnd;
            M32(msg_va + 4)  = m.msg;
            M32(msg_va + 8)  = m.wparam;
            M32(msg_va + 12) = m.lparam;
            M32(msg_va + 16) = m.time;
            M32(msg_va + 20) = m.ptx;
            M32(msg_va + 24) = m.pty;
        }
        ret_stdcall(c, 1, 20);
        return;
    }
    ret_stdcall(c, 0, 20);
}
static void u32_TranslateMessage(XCtx *c) { ret_stdcall(c, 1, 4); }
static void u32_DispatchMessageA(XCtx *c) {
    u32 msg_va = g_arg(c, 0);
    u32 res = 0;
    if (msg_va && g_wndproc_va) {
        u32 args[4] = { M32(msg_va + 0), M32(msg_va + 4), M32(msg_va + 8), M32(msg_va + 12) };
        res = bayo_call_guest_stdcall(c, g_wndproc_va, 4, args);
    }
    ret_stdcall(c, res, 4);
}
static void u32_DefWindowProcA(XCtx *c) { ret_stdcall(c, 0, 16); }
static void u32_PostQuitMessage(XCtx *c) { g_quit_req = true; push_win_msg(0x0012u, g_arg(c, 0), 0); ret_stdcall(c, 0, 4); }
static void u32_SendMessageA(XCtx *c) { ret_stdcall(c, 0, 16); }

static void u32_GetClientRect(XCtx *c) {
    u32 r = g_arg(c, 1);
    if (r) { M32(r) = 0; M32(r + 4) = 0; M32(r + 8) = (u32)g_win_width; M32(r + 12) = (u32)g_win_height; }
    ret_stdcall(c, 1, 8);
}
static void u32_GetWindowRect(XCtx *c) { u32_GetClientRect(c); }
static void u32_AdjustWindowRect(XCtx *c) { ret_stdcall(c, 1, 12); }
static void u32_SetWindowPos(XCtx *c) {
    /* (hWnd, hWndInsertAfter, X, Y, cx, cy, uFlags) = 28 bytes */
    int cx = (int)g_arg(c, 4), cy = (int)g_arg(c, 5);
    u32 flags = g_arg(c, 6);
    if (g_sdl_window && !(flags & 0x0001u /* SWP_NOSIZE */) && cx > 0 && cy > 0) {
        /* When Bayonetta switches between Windowed (WS_CAPTION) and Borderless (WS_POPUP), apply it! */
        static int s_swp_fs_cnt = 0;
        if (g_guest_borderless && !g_is_fullscreen) {
            if (!g_start_windowed || ++s_swp_fs_cnt > 1) bayo_apply_window_mode(true, cx, cy);
        } else if (!g_guest_borderless && g_is_fullscreen && !g_start_windowed) {
            /* Only drop out of fullscreen if the guest explicitly switched to captioned Windowed mode
             * after initialization (avoid dropping fullscreen on initial startup before ResetEx). */
            static int s_swp_cnt = 0;
            if (++s_swp_cnt > 1) bayo_apply_window_mode(false, cx, cy);
        } else if (!g_is_fullscreen) {
            bayo_apply_window_mode(false, cx, cy);
        }
    }
    ret_stdcall(c, 1, 28);
}
static void u32_SetWindowLongA(XCtx *c) {
    /* (hWnd, nIndex, dwNewLong) = 12 bytes */
    s32 idx = (s32)g_arg(c, 1);
    u32 val = g_arg(c, 2);
    if (idx == -16 /* GWL_STYLE */) {
        bool is_popup = (val & 0x80000000u) != 0;
        bool has_caption = (val & 0x00C00000u) == 0x00C00000u;
        g_guest_borderless = is_popup && !has_caption;
    }
    ret_stdcall(c, 0, 12);
}
static void u32_SetClassLongA(XCtx *c) { ret_stdcall(c, 0, 12); }
static void u32_GetSystemMetrics(XCtx *c) {
    if (!g_display_probed) bayo_probe_native_display();
    u32 idx = g_arg(c, 0);
    u32 v = 0;
    if (idx == 0) v = (u32)g_display_w;  /* SM_CXSCREEN */
    if (idx == 1) v = (u32)g_display_h;  /* SM_CYSCREEN */
    if (idx == 78) v = (u32)g_display_w; /* SM_CXVIRTUALSCREEN */
    if (idx == 79) v = (u32)g_display_h; /* SM_CYVIRTUALSCREEN */
    if (idx == 80) v = 1u;               /* SM_CMONITORS */
    ret_stdcall(c, v, 4);
}
static void u32_GetDesktopWindow(XCtx *c) { ret_stdcall(c, g_main_hwnd, 0); }
static void u32_GetFocus(XCtx *c)         { ret_stdcall(c, g_main_hwnd, 0); }
static void u32_SetFocus(XCtx *c)         { ret_stdcall(c, g_main_hwnd, 4); }
static void u32_SetForegroundWindow(XCtx *c) { ret_stdcall(c, 1, 4); }
static void u32_IsIconic(XCtx *c)         { ret_stdcall(c, 0, 4); }
static void u32_FindWindowA(XCtx *c)      { ret_stdcall(c, 0, 8); }
static void u32_GetDC(XCtx *c)            { ret_stdcall(c, 0xDC000001u, 4); }
static void u32_BeginPaint(XCtx *c)       { ret_stdcall(c, 0xDC000001u, 8); }
static void u32_EndPaint(XCtx *c)         { ret_stdcall(c, 1, 8); }
static void u32_LoadIconA(XCtx *c)        { ret_stdcall(c, 0x1C000001u, 8); }
static void u32_LoadCursorA(XCtx *c)      { ret_stdcall(c, 0x1C000002u, 8); }
static void u32_LoadCursorFromFileA(XCtx *c) { ret_stdcall(c, 0x1C000002u, 4); }
static void u32_SetCursor(XCtx *c)        { ret_stdcall(c, 0x1C000002u, 4); }
static void u32_ShowCursor(XCtx *c)       { ret_stdcall(c, g_arg(c, 0) ? 1u : 0u, 4); }
static void u32_ClipCursor(XCtx *c)       { ret_stdcall(c, 1, 4); }
static void u32_GetCursorPos(XCtx *c) {
    u32 pt = g_arg(c, 0);
    float mx = 0, my = 0;
    SDL_GetMouseState(&mx, &my);
    int lw = 0, lh = 0;
    if (g_sdl_window) SDL_GetWindowSize(g_sdl_window, &lw, &lh);
    if (lw > 0 && lh > 0 && g_win_width > 0 && g_win_height > 0) {
        mx = mx * ((float)g_win_width / (float)lw);
        my = my * ((float)g_win_height / (float)lh);
    }
    if (pt) { M32(pt) = (u32)(s32)mx; M32(pt + 4) = (u32)(s32)my; }
    ret_stdcall(c, 1, 4);
}
static void u32_SetCursorPos(XCtx *c)     { ret_stdcall(c, 1, 8); }
static void u32_ClientToScreen(XCtx *c)   { ret_stdcall(c, 1, 8); }
static void u32_ScreenToClient(XCtx *c)   { ret_stdcall(c, 1, 8); }
static void u32_EnumDisplayDevicesA(XCtx *c) {
    u32 idx = g_arg(c, 1), dd = g_arg(c, 2);
    if (idx == 0 && dd) {
        strncpy((char *)gptr(dd + 4), "\\\\.\\DISPLAY1", 31);
        strncpy((char *)gptr(dd + 36), "Apple Silicon GPU (Metal)", 127);
        M32(dd + 164) = 5u; /* ACTIVE | PRIMARY */
        ret_stdcall(c, 1, 16);
        return;
    }
    ret_stdcall(c, 0, 16);
}
static void u32_GetMonitorInfoA(XCtx *c) {
    if (!g_display_probed) bayo_probe_native_display();
    u32 mi = g_arg(c, 1);
    if (mi) {
        M32(mi + 4) = 0; M32(mi + 8) = 0; M32(mi + 12) = (u32)g_display_w; M32(mi + 16) = (u32)g_display_h;
        M32(mi + 20) = 0; M32(mi + 24) = 0; M32(mi + 28) = (u32)g_display_w; M32(mi + 32) = (u32)g_display_h;
        M32(mi + 36) = 1u;
    }
    ret_stdcall(c, 1, 8);
}
static void u32_MessageBoxW(XCtx *c) {
    fprintf(stderr, "[user32] MessageBoxW called\n");
    ret_stdcall(c, 1u /* IDOK */, 16);
}
static void u32_GetKeyboardLayout(XCtx *c)   { ret_stdcall(c, 0x04090409u, 4); }
static void u32_MapVirtualKeyExA(XCtx *c)    { ret_stdcall(c, g_arg(c, 0), 12); }
static void u32_GetKeyNameTextA(XCtx *c)     { ret_stdcall(c, 0, 12); }
static void u32_GetKeyNameTextW(XCtx *c)     { ret_stdcall(c, 0, 12); }
static void u32_DialogBoxParamA(XCtx *c)     { ret_stdcall(c, 0, 20); }
static void u32_EndDialog(XCtx *c)           { ret_stdcall(c, 1, 8); }
static void u32_GetDlgItem(XCtx *c)          { ret_stdcall(c, 0, 8); }
static void u32_GetWindowTextA(XCtx *c)      { ret_stdcall(c, 0, 12); }
static void u32_SendDlgItemMessageA(XCtx *c) { ret_stdcall(c, 0, 20); }

/* GDI32 & IMM32 */
static void gdi_GetDeviceCaps(XCtx *c) {
    u32 idx = g_arg(c, 1);
    u32 v = (idx == 88 || idx == 90) ? 96u : (idx == 116 ? 120u : 32u); /* DPI=96, VREFRESH=120 */
    ret_stdcall(c, v, 8);
}
static void gdi_GetObjectA(XCtx *c)      { ret_stdcall(c, 0, 12); }
static void imm_GetContext(XCtx *c)      { ret_stdcall(c, 0, 4); }
static void imm_ReleaseContext(XCtx *c)  { ret_stdcall(c, 1, 8); }
static void imm_NotifyIME(XCtx *c)       { ret_stdcall(c, 1, 16); }

void bayo_register_user32(void) {
#define U(name) bayo_register_import("USER32.dll", #name, u32_##name)
    U(SetWindowTextA); U(GetDlgItem); U(GetWindowTextA); U(EndDialog); U(DialogBoxParamA);
    U(MessageBoxW); U(IsIconic); U(GetKeyNameTextA); U(GetKeyNameTextW); U(MapVirtualKeyExA);
    U(GetKeyboardLayout); U(EndPaint); U(SendDlgItemMessageA); U(GetDC); U(LoadIconA);
    U(LoadCursorA); U(EnumDisplayDevicesA); U(GetMonitorInfoA); U(GetDesktopWindow);
    U(LoadCursorFromFileA); U(SendMessageA); U(FindWindowA); U(UnregisterClassA);
    U(BeginPaint); U(SetFocus); U(ShowWindow); U(CreateWindowExA); U(AdjustWindowRect);
    U(GetSystemMetrics); U(SetForegroundWindow); U(UpdateWindow); U(SetWindowPos);
    U(SetWindowLongA); U(GetWindowRect); U(SetCursorPos); U(ClientToScreen);
    U(GetClientRect); U(DispatchMessageA); U(TranslateMessage); U(PeekMessageA);
    U(DefWindowProcA); U(PostQuitMessage); U(ClipCursor); U(DestroyWindow);
    U(GetCursorPos); U(ScreenToClient); U(RegisterClassExA); U(SetCursor);
    U(ShowCursor); U(GetFocus); U(SetClassLongA);
#undef U
    bayo_register_import("GDI32.dll", "GetDeviceCaps", gdi_GetDeviceCaps);
    bayo_register_import("GDI32.dll", "GetObjectA", gdi_GetObjectA);
    bayo_register_import("IMM32.dll", "ImmGetContext", imm_GetContext);
    bayo_register_import("IMM32.dll", "ImmReleaseContext", imm_ReleaseContext);
    bayo_register_import("IMM32.dll", "ImmNotifyIME", imm_NotifyIME);
}
