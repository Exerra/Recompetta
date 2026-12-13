/* input_sdl3.mm - SDL3 Gamepad + Keyboard/Mouse -> XINPUT1_3.dll + DINPUT8.dll.
 * Tracks active controller family (Xbox vs PS5 DualSense / DualShock vs Keyboard)
 * so the dynamic icon override system switches prompts live!
 */
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "bayo_rt.h"
#include "bayo_hrr.h"
#include "bayo_overlay.h"
#include "bayo_dualsense.h"

typedef enum BayoIconStyle {
    ICON_STYLE_AUTO = 0,
    ICON_STYLE_XBOX = 1,
    ICON_STYLE_PS5  = 2,
} BayoIconStyle;

static BayoIconStyle g_icon_override = ICON_STYLE_AUTO;
static BayoIconStyle g_detected_style = ICON_STYLE_XBOX;
static SDL_Gamepad  *g_gamepad = NULL;
static u32           g_xinput_packet = 1;
static u8            g_di_keys[256];
static float         g_mouse_dx = 0, g_mouse_dy = 0, g_mouse_wheel = 0;
static u8            g_mouse_btns[4];
static volatile int  g_god_mode = -1;   /* -1 = not initialised (env/default) */
static volatile int  g_hit_kill = -1;

void bayo_update_window_title(void);

/* Read by the recompiled game code (patched at xf_008ba080 / 0x8bcba7). */
extern "C" int bayo_god_mode(void) {
    if (g_god_mode < 0) g_god_mode = getenv("BAYO_GOD_MODE") ? 1 : 0;
    return g_god_mode;
}
extern "C" void bayo_set_god_mode(int enabled) {
    g_god_mode = enabled ? 1 : 0;
    fprintf(stderr, "[cheat] God mode %s\n", g_god_mode ? "ON" : "OFF");
    bayo_update_window_title();
}

/* Read by the recompiled game code (patched at 0x4572b2). */
extern "C" int bayo_hit_kill(void) {
    if (g_hit_kill < 0) g_hit_kill = getenv("BAYO_HIT_KILL") ? 1 : 0;
    return g_hit_kill;
}
extern "C" void bayo_set_hit_kill(int enabled) {
    g_hit_kill = enabled ? 1 : 0;
    fprintf(stderr, "[cheat] Hit kill %s\n", g_hit_kill ? "ON" : "OFF");
    bayo_update_window_title();
}

extern "C" void bayo_d3d9_cycle_hide_shader(void);
extern "C" const char *bayo_d3d9_hidden_shader(void);
extern "C" void bayo_d3d9_toggle_force_white(void);
extern "C" int bayo_d3d9_force_white(void);
extern "C" void bayo_d3d9_toggle_force_ndc(void);
extern "C" int bayo_d3d9_force_ndc(void);
extern "C" void bayo_d3d9_toggle_force_opaque(void);
extern "C" int bayo_d3d9_force_opaque(void);

extern SDL_Window *g_sdl_window;
extern volatile uint64_t g_bayo_frame_count;
extern "C" void bayo_d3d9_request_frame_dump(void);

BayoIconStyle bayo_get_active_icon_style(void) {
    if (g_icon_override != ICON_STYLE_AUTO) return g_icon_override;
    return g_detected_style;
}

void bayo_update_window_title(void) {
    if (!g_sdl_window) return;
    BayoIconStyle active = bayo_get_active_icon_style();
    const char *mode_s = (g_icon_override == ICON_STYLE_AUTO) ? "Auto" : (g_icon_override == ICON_STYLE_PS5 ? "PS5" : "Xbox");
    const char *icon_s = (active == ICON_STYLE_PS5) ? "PS5 DualSense" : "Xbox";
    char title[256];
    snprintf(title, sizeof(title), "Recompetta — [F1 Settings] FPS:%d%s [F2] Icons:%s [%s|F8] God:%s [F10] 1Hit:%s [F6]",
             bayo_hrr_target_fps(), bayo_hrr_is_enabled() ? "" : "(Stock)",
             icon_s, mode_s, bayo_god_mode() ? "ON" : "OFF", bayo_hit_kill() ? "ON" : "OFF");
    SDL_SetWindowTitle(g_sdl_window, title);
}

int bayo_get_icon_style_override(void) { return (int)g_icon_override; }
int bayo_get_detected_icon_style(void) { return (int)g_detected_style; }

void bayo_set_icon_style_override(int mode) {
    if (mode >= 0 && mode <= 2) {
        g_icon_override = (BayoIconStyle)mode;
        fprintf(stderr, "[input] Controller icon mode set to %s\n",
                mode == 0 ? "Auto" : (mode == 1 ? "Xbox" : "PS5 DualSense"));
        bayo_update_window_title();
    }
}

static void detect_gamepad_type(SDL_Gamepad *gp) {
    if (!gp) return;
    SDL_GamepadType t = SDL_GetGamepadType(gp);
    const char *name = SDL_GetGamepadName(gp);
    if (t == SDL_GAMEPAD_TYPE_PS5 || t == SDL_GAMEPAD_TYPE_PS4 || t == SDL_GAMEPAD_TYPE_PS3 ||
        (name && (strstr(name, "DualSense") || strstr(name, "DualShock") || strstr(name, "PlayStation") || strstr(name, "PS5") || strstr(name, "PS4")))) {
        g_detected_style = ICON_STYLE_PS5;
    } else {
        g_detected_style = ICON_STYLE_XBOX;
    }
    fprintf(stderr, "[input] Connected gamepad: \"%s\" -> icon family: %s\n",
            name ? name : "Unknown", g_detected_style == ICON_STYLE_PS5 ? "PS5 DualSense" : "Xbox");
    bayo_update_window_title();
}

static u8 sdl_scancode_to_dik(SDL_Scancode sc) {
    switch (sc) {
        case SDL_SCANCODE_ESCAPE: return 0x01;
        case SDL_SCANCODE_1: return 0x02; case SDL_SCANCODE_2: return 0x03;
        case SDL_SCANCODE_3: return 0x04; case SDL_SCANCODE_4: return 0x05;
        case SDL_SCANCODE_5: return 0x06; case SDL_SCANCODE_6: return 0x07;
        case SDL_SCANCODE_7: return 0x08; case SDL_SCANCODE_8: return 0x09;
        case SDL_SCANCODE_9: return 0x0A; case SDL_SCANCODE_0: return 0x0B;
        case SDL_SCANCODE_BACKSPACE: return 0x0E;
        case SDL_SCANCODE_TAB: return 0x0F;
        case SDL_SCANCODE_Q: return 0x10; case SDL_SCANCODE_W: return 0x11;
        case SDL_SCANCODE_E: return 0x12; case SDL_SCANCODE_R: return 0x13;
        case SDL_SCANCODE_T: return 0x14; case SDL_SCANCODE_Y: return 0x15;
        case SDL_SCANCODE_U: return 0x16; case SDL_SCANCODE_I: return 0x17;
        case SDL_SCANCODE_O: return 0x18; case SDL_SCANCODE_P: return 0x19;
        case SDL_SCANCODE_RETURN: return 0x1C;
        case SDL_SCANCODE_LCTRL: return 0x1D;
        case SDL_SCANCODE_A: return 0x1E; case SDL_SCANCODE_S: return 0x1F;
        case SDL_SCANCODE_D: return 0x20; case SDL_SCANCODE_F: return 0x21;
        case SDL_SCANCODE_G: return 0x22; case SDL_SCANCODE_H: return 0x23;
        case SDL_SCANCODE_J: return 0x24; case SDL_SCANCODE_K: return 0x25;
        case SDL_SCANCODE_L: return 0x26;
        case SDL_SCANCODE_LSHIFT: return 0x2A;
        case SDL_SCANCODE_Z: return 0x2C; case SDL_SCANCODE_X: return 0x2D;
        case SDL_SCANCODE_C: return 0x2E; case SDL_SCANCODE_V: return 0x2F;
        case SDL_SCANCODE_B: return 0x30; case SDL_SCANCODE_N: return 0x31;
        case SDL_SCANCODE_M: return 0x32;
        case SDL_SCANCODE_RSHIFT: return 0x36;
        case SDL_SCANCODE_LALT: return 0x38;
        case SDL_SCANCODE_SPACE: return 0x39;
        case SDL_SCANCODE_UP: return 0xC8; case SDL_SCANCODE_LEFT: return 0xCB;
        case SDL_SCANCODE_RIGHT: return 0xCD; case SDL_SCANCODE_DOWN: return 0xD0;
        default: return 0;
    }
}

void bayo_input_process_sdl_event(const SDL_Event *ev) {
    if (ev->type == SDL_EVENT_GAMEPAD_ADDED) {
        if (!g_gamepad) {
            g_gamepad = SDL_OpenGamepad(ev->gdevice.which);
            detect_gamepad_type(g_gamepad);
            bayo_ds_on_connect(g_gamepad);
            bayo_overlay_mark_dirty();
        }
        return;
    }
    if (ev->type == SDL_EVENT_GAMEPAD_REMOVED) {
        if (g_gamepad && SDL_GetGamepadID(g_gamepad) == ev->gdevice.which) {
            bayo_ds_on_disconnect(g_gamepad);
            SDL_CloseGamepad(g_gamepad);
            g_gamepad = NULL;
            bayo_overlay_mark_dirty();
        }
        return;
    }
    if (bayo_overlay_handle_sdl_event(ev)) {
        memset(g_di_keys, 0, sizeof(g_di_keys));
        memset(g_mouse_btns, 0, sizeof(g_mouse_btns));
        g_mouse_dx = g_mouse_dy = g_mouse_wheel = 0;
        return;
    }
    switch (ev->type) {
        case SDL_EVENT_KEY_DOWN: {
            /* F2 toggles Display FPS (HRR) vs Stock 60 FPS live! */
            if (ev->key.scancode == SDL_SCANCODE_F2 && !ev->key.repeat) {
                bayo_hrr_toggle();
                bayo_config_save();
                bayo_overlay_mark_dirty();
                bayo_update_window_title();
            }
            /* F8 cycles controller icons live: Auto -> PS5 -> Xbox! */
            if (ev->key.scancode == SDL_SCANCODE_F8 && !ev->key.repeat) {
                bayo_set_icon_style_override(((int)g_icon_override + 1) % 3);
                bayo_config_save();
                bayo_overlay_mark_dirty();
            }
            /* F9 dumps one full frame of D3D9 draw calls + screenshot for live debugging */
            if (ev->key.scancode == SDL_SCANCODE_F9 && !ev->key.repeat) {
                bayo_d3d9_request_frame_dump();
            }
            /* F10 toggles god mode (infinite health) */
            if (ev->key.scancode == SDL_SCANCODE_F10 && !ev->key.repeat) {
                bayo_set_god_mode(bayo_god_mode() ? 0 : 1);
                bayo_config_save();
                bayo_overlay_mark_dirty();
            }
            /* F6 toggles one-hit kills */
            if (ev->key.scancode == SDL_SCANCODE_F6 && !ev->key.repeat) {
                bayo_set_hit_kill(bayo_hit_kill() ? 0 : 1);
                bayo_config_save();
                bayo_overlay_mark_dirty();
            }
            /* F7 cycles which effect shader is hidden (graphics debugging) */
            if (ev->key.scancode == SDL_SCANCODE_F7 && !ev->key.repeat) {
                bayo_d3d9_cycle_hide_shader();
                bayo_update_window_title();
            }
            /* F5 toggles white-texture rendering of the selected effect shader */
            if (ev->key.scancode == SDL_SCANCODE_F5 && !ev->key.repeat) {
                bayo_d3d9_toggle_force_white();
                bayo_update_window_title();
            }
            /* F4 forces c24..27 to an NDC transform for the selected shader */
            if (ev->key.scancode == SDL_SCANCODE_F4 && !ev->key.repeat) {
                bayo_d3d9_toggle_force_ndc();
                bayo_update_window_title();
            }
            /* F3 forces the selected effect shader to render opaque */
            if (ev->key.scancode == SDL_SCANCODE_F3 && !ev->key.repeat) {
                bayo_d3d9_toggle_force_opaque();
                bayo_update_window_title();
            }
            u8 dik = sdl_scancode_to_dik(ev->key.scancode);
            if (dik) g_di_keys[dik] = 0x80;
            break;
        }
        case SDL_EVENT_KEY_UP: {
            u8 dik = sdl_scancode_to_dik(ev->key.scancode);
            if (dik) g_di_keys[dik] = 0x00;
            break;
        }
        case SDL_EVENT_MOUSE_MOTION:
            g_mouse_dx += ev->motion.xrel;
            g_mouse_dy += ev->motion.yrel;
            break;
        case SDL_EVENT_MOUSE_WHEEL:
            g_mouse_wheel += ev->wheel.y * 120.0f;
            break;
        case SDL_EVENT_MOUSE_BUTTON_DOWN:
            if (ev->button.button >= 1 && ev->button.button <= 4) g_mouse_btns[ev->button.button - 1] = 0x80;
            break;
        case SDL_EVENT_MOUSE_BUTTON_UP:
            if (ev->button.button >= 1 && ev->button.button <= 4) g_mouse_btns[ev->button.button - 1] = 0x00;
            break;
        default: break;
    }
}

void bayo_input_poll_sdl(void) {
    if (!g_gamepad) {
        int cnt = 0;
        SDL_JoystickID *ids = SDL_GetGamepads(&cnt);
        if (ids && cnt > 0) {
            g_gamepad = SDL_OpenGamepad(ids[0]);
            detect_gamepad_type(g_gamepad);
            bayo_ds_on_connect(g_gamepad);
            bayo_overlay_mark_dirty();
        }
        SDL_free(ids);
    }
    bayo_overlay_poll_gamepad(g_gamepad);
    bayo_ds_tick(g_gamepad);
}

/* ============================================================================
 * XINPUT1_3.dll (Ord#2 = XInputGetState, Ord#3 = XInputSetState)
 * ============================================================================ */
static void xinp_GetState(XCtx *c) {
    u32 user = g_arg(c, 0);
    u32 state_va = g_arg(c, 1);
    static int auto_skip = -1;
    if (auto_skip == -1) auto_skip = getenv("BAYO_AUTO_SKIP") ? 1 : 0;
    if (user != 0 || !state_va || (!g_gamepad && !auto_skip)) {
        ret_stdcall(c, 1167u /* ERROR_DEVICE_NOT_CONNECTED */, 8);
        return;
    }
    u16 btns = 0;
    s16 lx = 0, ly = 0, rx = 0, ry = 0;
    u8 lt = 0, rt = 0;
    if (g_gamepad && !bayo_overlay_input_blocked()) {
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_DPAD_UP))        btns |= 0x0001;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_DPAD_DOWN))      btns |= 0x0002;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_DPAD_LEFT))      btns |= 0x0004;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_DPAD_RIGHT))     btns |= 0x0008;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_START))          btns |= 0x0010;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_BACK) ||
            SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_TOUCHPAD))       btns |= 0x0020;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_LEFT_STICK))     btns |= 0x0040;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_RIGHT_STICK))    btns |= 0x0080;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_LEFT_SHOULDER))  btns |= 0x0100;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER)) btns |= 0x0200;
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_SOUTH))          btns |= 0x1000; /* A / Cross */
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_EAST))           btns |= 0x2000; /* B / Circle */
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_WEST))           btns |= 0x4000; /* X / Square */
        if (SDL_GetGamepadButton(g_gamepad, SDL_GAMEPAD_BUTTON_NORTH))          btns |= 0x8000; /* Y / Triangle */

        lx = SDL_GetGamepadAxis(g_gamepad, SDL_GAMEPAD_AXIS_LEFTX);
        int raw_ly = -(int)SDL_GetGamepadAxis(g_gamepad, SDL_GAMEPAD_AXIS_LEFTY);
        if (raw_ly > 32767) raw_ly = 32767;
        ly = (s16)raw_ly;
        rx = SDL_GetGamepadAxis(g_gamepad, SDL_GAMEPAD_AXIS_RIGHTX);
        int raw_ry = -(int)SDL_GetGamepadAxis(g_gamepad, SDL_GAMEPAD_AXIS_RIGHTY);
        if (raw_ry > 32767) raw_ry = 32767;
        ry = (s16)raw_ry;
        lt = (u8)(SDL_GetGamepadAxis(g_gamepad, SDL_GAMEPAD_AXIS_LEFT_TRIGGER) >> 7);
        rt = (u8)(SDL_GetGamepadAxis(g_gamepad, SDL_GAMEPAD_AXIS_RIGHT_TRIGGER) >> 7);
    }
    if (auto_skip) {
        /* Test harness: pulse Start/A at key frames to skip intros -> Title -> Main Menu! */
        uint64_t f = g_bayo_frame_count;
        if ((f >= 150 && f <= 156) || (f >= 230 && f <= 236) || (f >= 310 && f <= 316) ||
            (f >= 420 && f <= 426) || (f >= 560 && f <= 566)) {
            btns |= 0x1010; /* Start + A */
        }
    }

    M32(state_va + 0)  = g_xinput_packet++;
    M16(state_va + 4)  = btns;
    M8 (state_va + 6)  = lt;
    M8 (state_va + 7)  = rt;
    M16(state_va + 8)  = (u16)lx;
    M16(state_va + 10) = (u16)ly;
    M16(state_va + 12) = (u16)rx;
    M16(state_va + 14) = (u16)ry;
    ret_stdcall(c, 0, 8);
}

static void xinp_SetState(XCtx *c) {
    u32 user = g_arg(c, 0);
    u32 vib_va = g_arg(c, 1);
    if (user == 0 && g_gamepad && vib_va) {
        u16 lo = M16(vib_va + 0);
        u16 hi = M16(vib_va + 2);
        bayo_ds_apply_rumble(g_gamepad, lo, hi);
        ret_stdcall(c, 0, 8);
        return;
    }
    ret_stdcall(c, 1167u, 8);
}

/* ============================================================================
 * DINPUT8.dll (DirectInput8Create + Keyboard/Mouse COM devices)
 * ============================================================================ */
static void di_ret0_4(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 4); }
static void di_ret0_8(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 8); }
static void di_ret0_12(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 12); }
static void di_ret0_16(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 16); }
static void di_ret0_20(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 20); }

static void didevice_GetDeviceState(XCtx *c, void *u) {
    int kind = (int)(intptr_t)u; /* 1=keyboard, 2=mouse */
    u32 cb = g_arg(c, 1), data_va = g_arg(c, 2);
    if (data_va && cb) {
        memset(gptr(data_va), 0, cb);
        if (bayo_overlay_input_blocked()) {
            g_mouse_dx = g_mouse_dy = g_mouse_wheel = 0;
        } else if (kind == 1 && cb >= 256) {
            memcpy(gptr(data_va), g_di_keys, 256);
        } else if (kind == 2 && cb >= 16) {
            M32(data_va + 0)  = (u32)(s32)g_mouse_dx; g_mouse_dx = 0;
            M32(data_va + 4)  = (u32)(s32)g_mouse_dy; g_mouse_dy = 0;
            M32(data_va + 8)  = (u32)(s32)g_mouse_wheel; g_mouse_wheel = 0;
            memcpy(gptr(data_va + 12), g_mouse_btns, 4);
        }
    }
    ret_stdcall(c, 0, 12);
}

static void di8_CreateDevice(XCtx *c, void *u) {
    (void)u;
    u32 guid_va = g_arg(c, 1);
    u32 ppDev   = g_arg(c, 2);
    u32 d1 = guid_va ? M32(guid_va) : 0;
    int kind = (d1 == 0x6f1d2b61u) ? 1 : 2; /* SysKeyboard vs SysMouse */
    BayoComFn vt[32];
    for (int i = 0; i < 32; i++) vt[i] = di_ret0_8;
    vt[0] = di_ret0_12; vt[1] = di_ret0_4; vt[2] = di_ret0_4;
    vt[7] = di_ret0_4;  vt[8] = di_ret0_4; /* Acquire / Unacquire */
    vt[9] = didevice_GetDeviceState;
    vt[11] = di_ret0_8; /* SetDataFormat */
    vt[13] = di_ret0_12;/* SetCooperativeLevel */
    vt[25] = di_ret0_4; /* Poll */
    u32 v = bayo_create_com_vtable(vt, 32, (void *)(intptr_t)kind, "IDirectInputDevice8A");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    if (ppDev) M32(ppDev) = obj;
    ret_stdcall(c, 0, 16);
}

static void di8_EnumDevices(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 20); }

static void dinput_DirectInput8Create(XCtx *c) {
    u32 ppv = g_arg(c, 3);
    BayoComFn vt[16];
    for (int i = 0; i < 16; i++) vt[i] = di_ret0_8;
    vt[0] = di_ret0_12; vt[1] = di_ret0_4; vt[2] = di_ret0_4;
    vt[3] = di8_CreateDevice;
    vt[4] = di8_EnumDevices;
    u32 v = bayo_create_com_vtable(vt, 16, NULL, "IDirectInput8A");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    if (ppv) M32(ppv) = obj;
    ret_stdcall(c, 0, 20);
}

void bayo_register_input(void) {
    bayo_register_import("XINPUT1_3.dll", "Ord#2", xinp_GetState);
    bayo_register_import("XINPUT1_3.dll", "Ord#3", xinp_SetState);
    bayo_register_import("XINPUT1_3.dll", "XInputGetState", xinp_GetState);
    bayo_register_import("XINPUT1_3.dll", "XInputSetState", xinp_SetState);
    bayo_register_import("DINPUT8.dll", "DirectInput8Create", dinput_DirectInput8Create);
}
