/* dualsense_sdl3.mm - Native PS5 DualSense / PlayStation controller support via SDL3 HIDAPI.
 *
 * Phase 1: SDL3 HIDAPI hints, capability probing, battery/connection diagnostics,
 *          per-actuator rumble strength scaling, and guaranteed neutral-state cleanup.
 */
#include <SDL3/SDL.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bayo_rt.h"
#include "bayo_overlay.h"
#include "bayo_dualsense.h"

namespace {

constexpr uint16_t kSonyVendorId        = 0x054Cu;
constexpr uint16_t kDualSensePid        = 0x0CE6u;
constexpr uint16_t kDualSenseEdgePid    = 0x0DF2u;

/* Persistent user settings (loaded/saved by overlay_ui.mm recompetta.ini) */
int  g_rumble_pct          = 70;  /* 0..100 (DualSense VCA feels strong at 100%) */
int  g_lightbar_mode       = BAYO_LIGHTBAR_DYNAMIC;
int  g_lightbar_color      = BAYO_COLOR_UMBRAN_PURPLE;
int  g_lightbar_brightness = 80;  /* 10..100 */
bool g_player_led          = true;
bool g_restore_on_exit     = true;
int  g_trigger_strength    = BAYO_TRIGGERS_MEDIUM;

/* Live device & runtime state */
SDL_Gamepad       *g_active_gp           = NULL;
BayoControllerDiag g_diag                = {};
bool               g_window_focused      = true;
bool               g_atexit_registered   = false;
bool               g_shutdown_done       = false;
uint64_t           g_last_power_poll_ms  = 0;
uint16_t           g_last_rumble_lo      = 0;
uint16_t           g_last_rumble_hi      = 0;
uint64_t           g_last_rumble_sent_ms = 0;

static uint64_t now_ms() {
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom / 1000000ull);
}

static int clamp_int(int v, int lo, int hi) {
    return (v < lo) ? lo : ((v > hi) ? hi : v);
}

static const char *conn_state_str(SDL_JoystickConnectionState cs) {
    switch (cs) {
        case SDL_JOYSTICK_CONNECTION_WIRED:    return "Wired USB";
        case SDL_JOYSTICK_CONNECTION_WIRELESS: return "Bluetooth";
        default:                               return "Unknown";
    }
}

static const char *power_state_str(SDL_PowerState ps) {
    switch (ps) {
        case SDL_POWERSTATE_ON_BATTERY: return "On Battery";
        case SDL_POWERSTATE_NO_BATTERY: return "Wired (No Battery)";
        case SDL_POWERSTATE_CHARGING:   return "Charging";
        case SDL_POWERSTATE_CHARGED:    return "Charged";
        default:                        return "Unknown";
    }
}

static void refresh_power_locked(SDL_Gamepad *gp, bool force) {
    if (!gp || !g_diag.connected) return;
    uint64_t t = now_ms();
    if (!force && (t - g_last_power_poll_ms) < 2500ull) return;
    g_last_power_poll_ms = t;

    int pct = -1;
    SDL_PowerState ps = SDL_GetGamepadPowerInfo(gp, &pct);
    SDL_JoystickConnectionState cs = SDL_GetGamepadConnectionState(gp);
    g_diag.power_state = (int)ps;
    g_diag.battery_percent = pct;
    g_diag.connection_state = (int)cs;
}

static void reset_controller_neutral(SDL_Gamepad *gp, bool restoring_exit) {
    if (!gp) return;
    /* Stop any active rumble immediately. */
    if (g_diag.cap_rumble && (g_last_rumble_lo || g_last_rumble_hi)) {
        SDL_RumbleGamepad(gp, 0, 0, 0);
        g_last_rumble_lo = 0;
        g_last_rumble_hi = 0;
        g_last_rumble_sent_ms = 0;
    }
    if (g_diag.cap_trigger_rumble) {
        SDL_RumbleGamepadTriggers(gp, 0, 0, 0);
    }
    /* Restore neutral lightbar color if requested and supported. */
    if (g_diag.cap_rgb_led && (!restoring_exit || g_restore_on_exit)) {
        /* Standard PlayStation P1 blue on exit/disconnect; dim off on focus loss. */
        if (restoring_exit) {
            SDL_SetGamepadLED(gp, 0x00, 0x00, 0x40);
        }
    }
}

} /* anonymous namespace */

extern "C" void bayo_ds_set_sdl_hints(void) {
    /* Let SDL3's HIDAPI driver claim DualSense / DualSense Edge directly on macOS
     * (HIDAPI has highest priority in SDL3) while keeping MFi enabled for Xbox/BLE pads. */
    SDL_SetHint(SDL_HINT_JOYSTICK_HIDAPI, "1");
    SDL_SetHint(SDL_HINT_JOYSTICK_HIDAPI_PS5, "1");
    SDL_SetHint(SDL_HINT_JOYSTICK_HIDAPI_PS5_PLAYER_LED, g_player_led ? "1" : "0");
    SDL_SetHint(SDL_HINT_JOYSTICK_ENHANCED_REPORTS, "1");
}

extern "C" void bayo_ds_init(void) {
    if (!g_atexit_registered) {
        g_atexit_registered = true;
        atexit(bayo_ds_shutdown);
    }
}

extern "C" void bayo_ds_on_connect(SDL_Gamepad *gp) {
    if (!gp) return;
    g_active_gp = gp;
    g_shutdown_done = false;
    g_last_rumble_lo = 0;
    g_last_rumble_hi = 0;
    g_last_rumble_sent_ms = 0;
    memset(&g_diag, 0, sizeof(g_diag));
    g_diag.connected = true;
    g_diag.battery_percent = -1;

    const char *name = SDL_GetGamepadName(gp);
    snprintf(g_diag.name, sizeof(g_diag.name), "%s", name ? name : "Unknown Gamepad");
    g_diag.vendor_id    = SDL_GetGamepadVendor(gp);
    g_diag.product_id   = SDL_GetGamepadProduct(gp);
    g_diag.gamepad_type = (int)SDL_GetGamepadType(gp);

    g_diag.is_dualsense_edge = (g_diag.vendor_id == kSonyVendorId && g_diag.product_id == kDualSenseEdgePid);
    g_diag.is_dualsense      = (g_diag.vendor_id == kSonyVendorId &&
                                (g_diag.product_id == kDualSensePid || g_diag.product_id == kDualSenseEdgePid));

    SDL_PropertiesID props = SDL_GetGamepadProperties(gp);
    if (props) {
        g_diag.cap_rgb_led        = SDL_GetBooleanProperty(props, SDL_PROP_GAMEPAD_CAP_RGB_LED_BOOLEAN, false);
        g_diag.cap_player_led     = SDL_GetBooleanProperty(props, SDL_PROP_GAMEPAD_CAP_PLAYER_LED_BOOLEAN, false);
        g_diag.cap_rumble         = SDL_GetBooleanProperty(props, SDL_PROP_GAMEPAD_CAP_RUMBLE_BOOLEAN, false);
        g_diag.cap_trigger_rumble = SDL_GetBooleanProperty(props, SDL_PROP_GAMEPAD_CAP_TRIGGER_RUMBLE_BOOLEAN, false);
    }
    g_diag.cap_adaptive_triggers = g_diag.is_dualsense;
    g_diag.cap_touchpad          = SDL_GetNumGamepadTouchpads(gp) > 0;
    g_diag.cap_gyro              = SDL_GamepadHasSensor(gp, SDL_SENSOR_GYRO);
    if (g_diag.cap_gyro) {
        g_diag.gyro_rate_hz = SDL_GetGamepadSensorDataRate(gp, SDL_SENSOR_GYRO);
    }

    refresh_power_locked(gp, true);

    /* Ensure player slot 0 LED matches preference on DualSense. */
    if (g_diag.cap_player_led) {
        SDL_SetHint(SDL_HINT_JOYSTICK_HIDAPI_PS5_PLAYER_LED, g_player_led ? "1" : "0");
        SDL_SetGamepadPlayerIndex(gp, 0);
    }

    fprintf(stderr,
            "[dualsense] Connected \"%s\" (VID:PID=%04X:%04X, conn=%s, power=%s %d%%) "
            "caps=[rgb=%d pled=%d rumble=%d trig_rumble=%d adaptive=%d touchpad=%d gyro=%d(%.0fHz)]\n",
            g_diag.name, g_diag.vendor_id, g_diag.product_id,
            conn_state_str((SDL_JoystickConnectionState)g_diag.connection_state),
            power_state_str((SDL_PowerState)g_diag.power_state), g_diag.battery_percent,
            g_diag.cap_rgb_led, g_diag.cap_player_led, g_diag.cap_rumble,
            g_diag.cap_trigger_rumble, g_diag.cap_adaptive_triggers,
            g_diag.cap_touchpad, g_diag.cap_gyro, g_diag.gyro_rate_hz);
}

extern "C" void bayo_ds_on_disconnect(SDL_Gamepad *gp) {
    if (!gp || gp != g_active_gp) return;
    reset_controller_neutral(gp, true);
    fprintf(stderr, "[dualsense] Disconnected \"%s\"\n", g_diag.name);
    g_active_gp = NULL;
    memset(&g_diag, 0, sizeof(g_diag));
    g_diag.battery_percent = -1;
}

extern "C" void bayo_ds_on_focus_changed(bool focused) {
    if (g_window_focused == focused) return;
    g_window_focused = focused;
    if (!focused && g_active_gp) {
        reset_controller_neutral(g_active_gp, false);
    }
}

extern "C" void bayo_ds_tick(SDL_Gamepad *gp) {
    if (!gp || !g_diag.connected) return;
    if (gp != g_active_gp) {
        bayo_ds_on_connect(gp);
    }
    /* Power info is only refreshed on demand when the overlay is visible. */
    if (bayo_overlay_is_open()) {
        refresh_power_locked(gp, false);
    }
}

extern "C" void bayo_ds_shutdown(void) {
    if (g_shutdown_done) return;
    g_shutdown_done = true;
    if (g_active_gp && SDL_WasInit(SDL_INIT_GAMEPAD)) {
        reset_controller_neutral(g_active_gp, true);
        /* Give SDL's async HIDAPI rumble/output worker thread a brief slice to flush. */
        SDL_Delay(20);
    }
    g_active_gp = NULL;
}

extern "C" void bayo_ds_apply_rumble(SDL_Gamepad *gp, uint16_t lo, uint16_t hi) {
    if (!gp || !g_diag.cap_rumble) return;

    uint16_t s_lo = 0, s_hi = 0;
    if (g_window_focused && g_rumble_pct > 0 && (lo || hi)) {
        float scale = (float)g_rumble_pct / 100.0f;
        float f_lo = (float)lo / 65535.0f;
        float f_hi = (float)hi / 65535.0f;

        /* DualSense voice-coil actuators engage much more strongly at low XInput motor
         * values than Xbox ERM motors; apply a gentle gamma curve (1.35) so light hit
         * confirms stay crisp without overpowering hands. */
        if (g_diag.is_dualsense) {
            f_lo = (f_lo > 0.0f) ? powf(f_lo, 1.35f) : 0.0f;
            f_hi = (f_hi > 0.0f) ? powf(f_hi, 1.35f) : 0.0f;
        }

        uint32_t v_lo = (uint32_t)lroundf(f_lo * scale * 65535.0f);
        uint32_t v_hi = (uint32_t)lroundf(f_hi * scale * 65535.0f);
        if (v_lo > 65535u) v_lo = 65535u;
        if (v_hi > 65535u) v_hi = 65535u;
        s_lo = (uint16_t)v_lo;
        s_hi = (uint16_t)v_hi;
    }

    /* Dedupe idle zero writes; only resend active rumble before the 250ms timeout. */
    uint64_t t = now_ms();
    if (s_lo == 0 && s_hi == 0) {
        if (g_last_rumble_lo == 0 && g_last_rumble_hi == 0) return;
        SDL_RumbleGamepad(gp, 0, 0, 0);
        g_last_rumble_lo = 0;
        g_last_rumble_hi = 0;
        g_last_rumble_sent_ms = t;
        return;
    }
    if (s_lo == g_last_rumble_lo && s_hi == g_last_rumble_hi &&
        (t - g_last_rumble_sent_ms) < 120ull) {
        return;
    }
    SDL_RumbleGamepad(gp, s_lo, s_hi, 250);
    g_last_rumble_lo = s_lo;
    g_last_rumble_hi = s_hi;
    g_last_rumble_sent_ms = t;
}

extern "C" void bayo_ds_get_diagnostics(BayoControllerDiag *out, bool refresh_power) {
    if (!out) return;
    if (refresh_power && g_active_gp) {
        refresh_power_locked(g_active_gp, false);
    }
    *out = g_diag;
}

/* ---- Persistent settings accessors -------------------------------------- */
extern "C" int  bayo_ds_get_rumble_pct(void) { return g_rumble_pct; }
extern "C" void bayo_ds_set_rumble_pct(int pct) {
    g_rumble_pct = clamp_int(pct, 0, 100);
    if (g_rumble_pct == 0 && g_active_gp && g_diag.cap_rumble) {
        SDL_RumbleGamepad(g_active_gp, 0, 0, 0);
    }
}

extern "C" int  bayo_ds_get_lightbar_mode(void) { return g_lightbar_mode; }
extern "C" void bayo_ds_set_lightbar_mode(int mode) {
    g_lightbar_mode = clamp_int(mode, 0, BAYO_LIGHTBAR_MODE_COUNT - 1);
}

extern "C" int  bayo_ds_get_lightbar_color(void) { return g_lightbar_color; }
extern "C" void bayo_ds_set_lightbar_color(int preset) {
    g_lightbar_color = clamp_int(preset, 0, BAYO_COLOR_COUNT - 1);
}

extern "C" int  bayo_ds_get_lightbar_brightness(void) { return g_lightbar_brightness; }
extern "C" void bayo_ds_set_lightbar_brightness(int pct) {
    g_lightbar_brightness = clamp_int(pct, 10, 100);
}

extern "C" bool bayo_ds_get_player_led(void) { return g_player_led; }
extern "C" void bayo_ds_set_player_led(bool enabled) {
    g_player_led = enabled;
    SDL_SetHint(SDL_HINT_JOYSTICK_HIDAPI_PS5_PLAYER_LED, enabled ? "1" : "0");
    if (g_active_gp && g_diag.cap_player_led) {
        SDL_SetGamepadPlayerIndex(g_active_gp, 0);
    }
}

extern "C" bool bayo_ds_get_restore_on_exit(void) { return g_restore_on_exit; }
extern "C" void bayo_ds_set_restore_on_exit(bool enabled) {
    g_restore_on_exit = enabled;
}

extern "C" int  bayo_ds_get_trigger_strength(void) { return g_trigger_strength; }
extern "C" void bayo_ds_set_trigger_strength(int level) {
    g_trigger_strength = clamp_int(level, 0, BAYO_TRIGGERS_COUNT - 1);
}

extern "C" const char *bayo_ds_lightbar_mode_name(int mode) {
    switch (mode) {
        case BAYO_LIGHTBAR_DYNAMIC: return "Dynamic";
        case BAYO_LIGHTBAR_HEALTH:  return "Health";
        case BAYO_LIGHTBAR_FIXED:   return "Fixed Color";
        case BAYO_LIGHTBAR_OFF:     return "Off";
        default:                    return "Dynamic";
    }
}

extern "C" const char *bayo_ds_fixed_color_name(int preset) {
    switch (preset) {
        case BAYO_COLOR_UMBRAN_PURPLE:   return "Umbran Purple";
        case BAYO_COLOR_SCARBOROUGH_RED: return "Scarborough Red";
        case BAYO_COLOR_WITCH_GOLD:      return "Witch Gold";
        case BAYO_COLOR_MOONLIGHT_BLUE:  return "Moonlight Blue";
        case BAYO_COLOR_EMERALD:         return "Emerald";
        case BAYO_COLOR_WHITE:           return "Moonlight White";
        default:                         return "Umbran Purple";
    }
}

extern "C" const char *bayo_ds_trigger_strength_name(int level) {
    switch (level) {
        case BAYO_TRIGGERS_OFF:    return "Off";
        case BAYO_TRIGGERS_LIGHT:  return "Light";
        case BAYO_TRIGGERS_MEDIUM: return "Medium";
        case BAYO_TRIGGERS_STRONG: return "Strong";
        default:                   return "Medium";
    }
}
