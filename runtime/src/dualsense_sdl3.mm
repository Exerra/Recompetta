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

/* Verified Bayonetta.exe (Steam, TS=0x591AD330) guest RAM addresses */
constexpr u32 kAddrPlayer        = 0x00EF5A60u;
constexpr u32 kAddrSceneState    = 0x00EF5A70u;
constexpr u32 kAddrEnemyLockedOn = 0x00F2B744u;
constexpr u32 kAddrStateFlags    = 0x051ADE24u; /* STA  */
constexpr u32 kAddrStateFlags2   = 0x051ADE28u; /* STA2 */
constexpr u32 kAddrPlayerMagic   = 0x05AA74ACu; /* float, 800.0f = 1 full orb */
constexpr u32 kAddrFocusPause    = 0x05BB941Cu;

constexpr u32 kScenePlayed       = 3u;
/* STA flags */
constexpr u32 kStaScenario       = 0x80000000u;
constexpr u32 kStaEvent          = 0x40000000u;
constexpr u32 kStaDieDemo        = 0x20000000u;
constexpr u32 kStaContinueStart  = 0x10000000u;
constexpr u32 kStaContinue       = 0x08000000u;
constexpr u32 kStaIdOnly         = 0x04000000u;
constexpr u32 kStaSuspend        = 0x01000000u;
constexpr u32 kStaSoftEvent      = 0x00400000u;
constexpr u32 kStaItemSelect     = 0x00008000u;
constexpr u32 kStaRoomReading    = 0x00002000u;
constexpr u32 kStaPause          = 0x00000200u;
constexpr u32 kStaGameLoad       = 0x00000001u;
/* STA2 flags */
constexpr u32 kSta2MovieOnly     = 0x80000000u;
constexpr u32 kSta2ShopPause     = 0x10000000u;

/* Pl0000 (LocalPlayer) offsets verified against recomp/gen/src/page_008b.c */
constexpr u32 kPlMoveId          = 0x0034Cu;
constexpr u32 kPlMovePart        = 0x00350u;
constexpr u32 kPlHp              = 0x006B4u;
constexpr u32 kPlHpMax           = 0x006BCu;
constexpr u32 kPlRapidType       = 0x93A1Cu;
constexpr u32 kPlLimbRHandShoot  = 0x93AC0u + 0x74u;
constexpr u32 kPlLimbLHandShoot  = 0x93C50u + 0x74u;
constexpr u32 kPlLimbRLegShoot   = 0x93DE0u + 0x74u;
constexpr u32 kPlLimbLLegShoot   = 0x93F70u + 0x74u;
constexpr u32 kPlDodgeCount      = 0x94794u;
constexpr u32 kPlBatWithinFrames = 0x94878u;
constexpr u32 kPlWitchTimeDur    = 0x95D5Cu;
constexpr u32 kPlWitchTimeMax    = 0x95D60u;
constexpr u32 kPlEnemyCount      = 0x96B34u;
constexpr u32 kPlMinStructSpan   = 0x96D00u;

struct GameStateSnap {
    bool    in_gameplay;
    bool    paused;
    bool    cutscene;
    bool    menu_or_load;
    bool    death_screen;
    bool    in_combat;
    bool    hp_valid;
    int32_t hp;
    int32_t hp_max;
    float   witch_time;
    float   witch_time_max;
    float   bat_within;
    int32_t dodge_count;
    int32_t rapid_type;
    int32_t move_id;
    int32_t move_part;
    bool    limb_shooting;
    float   magic;
};

/* SDL3 HIDAPI PS5 47-byte effects payload (matches SDL_hidapi_ps5.c DS5EffectsState_t). */
#pragma pack(push, 1)
struct DS5EffectsPacket {
    uint8_t ucEnableBits1;              /* 0: 0x01 rumble, 0x02 disable audio haptics, 0x04 R trig, 0x08 L trig */
    uint8_t ucEnableBits2;              /* 1: 0x01 mic LED, 0x04 lightbar, 0x08 LED reset, 0x10 player LEDs */
    uint8_t ucRumbleRight;              /* 2 */
    uint8_t ucRumbleLeft;               /* 3 */
    uint8_t ucHeadphoneVolume;          /* 4 */
    uint8_t ucSpeakerVolume;            /* 5 */
    uint8_t ucMicrophoneVolume;         /* 6 */
    uint8_t ucAudioEnableBits;          /* 7 */
    uint8_t ucMicLightMode;             /* 8 */
    uint8_t ucAudioMuteBits;            /* 9 */
    uint8_t rgucRightTriggerEffect[11]; /* 10 */
    uint8_t rgucLeftTriggerEffect[11];  /* 21 */
    uint8_t rgucUnknown1[6];            /* 32 */
    uint8_t ucEnableBits3;              /* 38 */
    uint8_t rgucUnknown2[2];            /* 39 */
    uint8_t ucLedAnim;                  /* 41 */
    uint8_t ucLedBrightness;            /* 42 */
    uint8_t ucPadLights;                /* 43 */
    uint8_t ucLedRed;                   /* 44 */
    uint8_t ucLedGreen;                 /* 45 */
    uint8_t ucLedBlue;                  /* 46 */
};
#pragma pack(pop)
static_assert(sizeof(DS5EffectsPacket) == 47, "DS5EffectsPacket must be 47 bytes");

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
uint64_t           g_connect_time_ms     = 0;
bool               g_bt_post_connect_sync = false;
uint16_t           g_last_rumble_lo      = 0;
uint16_t           g_last_rumble_hi      = 0;
uint64_t           g_last_rumble_sent_ms = 0;

/* Lightbar deduplication & animation state */
bool               g_led_has_sent        = false;
uint8_t            g_last_led_r          = 0;
uint8_t            g_last_led_g          = 0;
uint8_t            g_last_led_b          = 0;
uint64_t           g_last_led_sent_ms    = 0;
bool               g_led_force_sync      = true;
bool               g_prev_witch_time     = false;
uint64_t           g_wt_flash_until_ms   = 0;
uint64_t           g_last_tick_ms        = 0;

/* Adaptive trigger deduplication & action tracking state */
bool               g_trig_has_sent       = false;
uint8_t            g_last_trig_l[11]     = {};
uint8_t            g_last_trig_r[11]     = {};
uint64_t           g_wt_trig_start_ms    = 0;
uint64_t           g_wt_trig_snap_until  = 0;
uint64_t           g_charge_hold_start   = 0;
uint16_t           g_last_xtrig_l        = 0;
uint16_t           g_last_xtrig_r        = 0;
uint64_t           g_last_xtrig_sent_ms  = 0;

static uint64_t now_ms() {
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom / 1000000ull);
}

static int clamp_int(int v, int lo, int hi) {
    return (v < lo) ? lo : ((v > hi) ? hi : v);
}

static uint8_t clamp_u8(float v) {
    int i = (int)lroundf(v);
    if (i < 0) return 0;
    if (i > 255) return 255;
    return (uint8_t)i;
}

static void lerp_rgb(float t, float r0, float g0, float b0,
                     float r1, float g1, float b1,
                     float *or_, float *og_, float *ob_) {
    if (t < 0.0f) t = 0.0f;
    if (t > 1.0f) t = 1.0f;
    *or_ = r0 + (r1 - r0) * t;
    *og_ = g0 + (g1 - g0) * t;
    *ob_ = b0 + (b1 - b0) * t;
}

static GameStateSnap read_game_state() {
    GameStateSnap s = {};
    if (!xrc_mem) return s;

    u32 pl     = M32(kAddrPlayer);
    u32 scene  = M32(kAddrSceneState);
    u32 sta    = M32(kAddrStateFlags);
    u32 sta2   = M32(kAddrStateFlags2);
    u32 fpause = M32(kAddrFocusPause);

    s.paused       = ((sta & (kStaPause | kStaItemSelect)) != 0) ||
                     ((sta2 & kSta2ShopPause) != 0) ||
                     (fpause != 0) ||
                     bayo_overlay_is_open();
    s.cutscene     = ((sta & (kStaEvent | kStaScenario | kStaSoftEvent)) != 0) ||
                     ((sta2 & kSta2MovieOnly) != 0);
    s.death_screen = ((sta & (kStaDieDemo | kStaContinueStart | kStaContinue)) != 0);
    s.menu_or_load = (scene != kScenePlayed) || (pl == 0) ||
                     ((sta & (kStaIdOnly | kStaSuspend | kStaGameLoad | kStaRoomReading)) != 0);

    bool pl_valid = (pl >= BAYO_HEAP_BASE) &&
                    (pl < (BAYO_STACK_BASE - kPlMinStructSpan)) &&
                    ((pl & 3u) == 0);
    s.in_gameplay = pl_valid && (scene == kScenePlayed) &&
                    !s.menu_or_load && !s.cutscene && !s.death_screen;

    if (pl_valid) {
        int32_t hp     = (int32_t)M32(pl + kPlHp);
        int32_t hp_max = (int32_t)M32(pl + kPlHpMax);
        if (hp_max > 0 && hp_max <= 30000 && hp >= 0 && hp <= hp_max * 2) {
            s.hp_valid = true;
            s.hp = hp;
            s.hp_max = hp_max;
        }
        float wt = MF32(pl + kPlWitchTimeDur);
        float wt_max = MF32(pl + kPlWitchTimeMax);
        if (isfinite(wt) && wt > 0.0f && wt < 36000.0f) {
            s.witch_time = wt;
            s.witch_time_max = (isfinite(wt_max) && wt_max > 1.0f && wt_max < 36000.0f) ? wt_max : 180.0f;
        }
        float bw = MF32(pl + kPlBatWithinFrames);
        if (isfinite(bw) && bw > 0.0f && bw < 600.0f) {
            s.bat_within = bw;
        }
        int32_t dc = (int32_t)M32(pl + kPlDodgeCount);
        if (dc >= 0 && dc <= 16) s.dodge_count = dc;

        s.rapid_type = (int32_t)M32(pl + kPlRapidType);
        s.move_id    = (int32_t)M32(pl + kPlMoveId);
        s.move_part  = (int32_t)M32(pl + kPlMovePart);
        s.limb_shooting = (M8(pl + kPlLimbRHandShoot) != 0) ||
                          (M8(pl + kPlLimbLHandShoot) != 0) ||
                          (M8(pl + kPlLimbRLegShoot)  != 0) ||
                          (M8(pl + kPlLimbLLegShoot)  != 0);

        int32_t enemies = (int32_t)M32(pl + kPlEnemyCount);
        u32 locked = M32(kAddrEnemyLockedOn);
        s.in_combat = (enemies > 0 && enemies < 256) || (locked != 0);

        float mag = MF32(kAddrPlayerMagic);
        if (isfinite(mag) && mag >= 0.0f && mag <= 10000.0f) {
            s.magic = mag;
        }
    }
    return s;
}

static void fixed_preset_rgb(int preset, float *r, float *g, float *b) {
    switch (preset) {
        case BAYO_COLOR_SCARBOROUGH_RED: *r = 235.0f; *g =  22.0f; *b =  32.0f; break;
        case BAYO_COLOR_WITCH_GOLD:      *r = 235.0f; *g = 175.0f; *b =  36.0f; break;
        case BAYO_COLOR_MOONLIGHT_BLUE:  *r =  36.0f; *g = 128.0f; *b = 255.0f; break;
        case BAYO_COLOR_EMERALD:         *r =  30.0f; *g = 225.0f; *b = 110.0f; break;
        case BAYO_COLOR_WHITE:           *r = 230.0f; *g = 232.0f; *b = 245.0f; break;
        case BAYO_COLOR_UMBRAN_PURPLE:
        default:                         *r = 148.0f; *g =  36.0f; *b = 240.0f; break;
    }
}

static void update_lightbar(SDL_Gamepad *gp, const GameStateSnap &gs,
                            bool wt_active, bool wt_just_started, uint64_t t_ms) {
    if (!gp || !g_diag.cap_rgb_led) return;

    /* OFF mode: extinguish once if we previously wrote to the LED, then stay silent. */
    if (g_lightbar_mode == BAYO_LIGHTBAR_OFF) {
        if (g_led_has_sent && (g_last_led_r != 0 || g_last_led_g != 0 || g_last_led_b != 0 || g_led_force_sync)) {
            SDL_SetGamepadLED(gp, 0, 0, 0);
            g_last_led_r = g_last_led_g = g_last_led_b = 0;
            g_last_led_sent_ms = t_ms;
            g_led_force_sync = false;
        }
        return;
    }

    bool urgent_edge = wt_just_started;

    float r = 74.0f, g = 28.0f, b = 130.0f;
    bool animated = false;

    if (!g_window_focused) {
        r = 10.0f; g = 8.0f; b = 18.0f;
    } else if (g_lightbar_mode == BAYO_LIGHTBAR_FIXED) {
        fixed_preset_rgb(g_lightbar_color, &r, &g, &b);
        if (gs.cutscene) {
            r *= 0.25f; g *= 0.25f; b *= 0.25f;
        } else if (gs.paused) {
            r *= 0.55f; g *= 0.55f; b *= 0.55f;
        }
    } else if (gs.paused) {
        /* Warm antique gold while paused or inside the F1 settings overlay */
        r = 115.0f; g = 84.0f; b = 26.0f;
    } else if (gs.cutscene) {
        /* Very dim violet during cutscenes so the bar doesn't distract */
        r = 22.0f; g = 10.0f; b = 38.0f;
    } else if (gs.death_screen) {
        /* Slow crimson pulse on death / continue screen */
        animated = true;
        float wave = 0.5f + 0.5f * sinf((float)t_ms * 0.005f);
        lerp_rgb(wave, 40.0f, 0.0f, 0.0f, 210.0f, 12.0f, 16.0f, &r, &g, &b);
    } else if (gs.menu_or_load || !gs.in_gameplay) {
        /* Calm Umbran purple in menus, title screen, and loading */
        r = 96.0f; g = 34.0f; b = 165.0f;
    } else if (wt_active) {
        /* Witch Time: bright lavender-white flash decaying into deep Umbran violet */
        animated = true;
        if (t_ms < g_wt_flash_until_ms) {
            float k = (float)(g_wt_flash_until_ms - t_ms) / 220.0f;
            lerp_rgb(k, 145.0f, 32.0f, 255.0f, 245.0f, 215.0f, 255.0f, &r, &g, &b);
        } else {
            float frac = gs.witch_time / (gs.witch_time_max > 1.0f ? gs.witch_time_max : 180.0f);
            if (frac > 1.0f) frac = 1.0f;
            lerp_rgb(frac, 75.0f, 16.0f, 180.0f, 150.0f, 36.0f, 255.0f, &r, &g, &b);
        }
    } else if (gs.hp_valid && gs.hp > 0 && (gs.hp * 4 < gs.hp_max)) {
        /* Low health (< 25%): pulsing crimson warning */
        animated = true;
        float wave = 0.5f + 0.5f * sinf((float)t_ms * 0.013f);
        lerp_rgb(wave, 45.0f, 0.0f, 0.0f, 255.0f, 12.0f, 12.0f, &r, &g, &b);
    } else if (g_lightbar_mode == BAYO_LIGHTBAR_HEALTH) {
        /* Pure health gradient: green (100%) -> gold (50%) -> crimson (25%) */
        float hp_frac = gs.hp_valid ? ((float)gs.hp / (float)gs.hp_max) : 1.0f;
        if (hp_frac >= 0.5f) {
            float k = (hp_frac - 0.5f) / 0.5f;
            lerp_rgb(k, 240.0f, 175.0f, 22.0f, 32.0f, 225.0f, 110.0f, &r, &g, &b);
        } else {
            float k = (hp_frac - 0.25f) / 0.25f;
            lerp_rgb(k, 255.0f, 24.0f, 18.0f, 240.0f, 175.0f, 22.0f, &r, &g, &b);
        }
    } else if (gs.rapid_type != 0) {
        /* Torture Attack / Climax mash QTE: high-energy magenta pulse */
        animated = true;
        float wave = 0.5f + 0.5f * sinf((float)t_ms * 0.022f);
        lerp_rgb(wave, 130.0f, 14.0f, 110.0f, 255.0f, 32.0f, 200.0f, &r, &g, &b);
    } else if (gs.in_combat) {
        /* Active combat: vibrant Umbran magenta-purple (tints warm amber as HP drops) */
        float hp_frac = gs.hp_valid ? ((float)gs.hp / (float)gs.hp_max) : 1.0f;
        if (hp_frac < 0.55f) {
            float k = (0.55f - hp_frac) / 0.30f;
            lerp_rgb(k, 185.0f, 36.0f, 195.0f, 240.0f, 95.0f, 22.0f, &r, &g, &b);
        } else if (gs.magic >= 800.0f) {
            /* Torture Attack orb ready: slightly richer royal magenta-gold shimmer */
            r = 210.0f; g = 46.0f; b = 185.0f;
        } else {
            r = 175.0f; g = 34.0f; b = 195.0f;
        }
    } else {
        /* Exploration / idle gameplay */
        r = 74.0f; g = 28.0f; b = 130.0f;
    }

    float bright = (float)g_lightbar_brightness / 100.0f;
    uint8_t qr = clamp_u8(r * bright);
    uint8_t qg = clamp_u8(g * bright);
    uint8_t qb = clamp_u8(b * bright);

    bool changed = !g_led_has_sent || g_led_force_sync ||
                   (qr != g_last_led_r || qg != g_last_led_g || qb != g_last_led_b);
    uint64_t elapsed = t_ms - g_last_led_sent_ms;

    /* Throttle continuous animation updates to ~30 Hz; send discrete edges immediately;
     * allow a slow 3s heartbeat to keep Bluetooth LED state synchronized. */
    if (!changed && elapsed < 3000ull) return;
    if (changed && animated && !urgent_edge && !g_led_force_sync && elapsed < 33ull) return;

    if (SDL_SetGamepadLED(gp, qr, qg, qb)) {
        g_led_has_sent = true;
        g_last_led_r = qr;
        g_last_led_g = qg;
        g_last_led_b = qb;
        g_last_led_sent_ms = t_ms;
        g_led_force_sync = false;
    }
}

/* ============================================================================
 * DualSense Adaptive Trigger 10-Zone Encoders (Official Sony Modes 0x05/21/25/26)
 * ============================================================================ */
static int scale_trig_force(int base_force) {
    if (base_force <= 0 || g_trigger_strength == BAYO_TRIGGERS_OFF) return 0;
    int scaled = base_force;
    if (g_trigger_strength == BAYO_TRIGGERS_LIGHT)       scaled = (base_force + 1) / 2;
    else if (g_trigger_strength == BAYO_TRIGGERS_STRONG) scaled = base_force + 2;
    return clamp_int(scaled, 1, 8);
}

static void trig_encode_off(uint8_t out[11]) {
    memset(out, 0, 11);
    out[0] = 0x05u; /* Official Off: cleanly retracts actuator */
}

static void trig_encode_feedback(uint8_t out[11], int start_zone, int strength) {
    memset(out, 0, 11);
    int s = scale_trig_force(strength);
    if (s <= 0 || start_zone > 9) { out[0] = 0x05u; return; }
    start_zone = clamp_int(start_zone, 0, 9);
    uint32_t fv = (uint32_t)(s - 1) & 0x7u;
    uint16_t active = 0;
    uint32_t forces = 0;
    for (int z = start_zone; z < 10; z++) {
        active |= (uint16_t)(1u << z);
        forces |= (fv << (3 * z));
    }
    out[0] = 0x21u; /* Official Feedback */
    out[1] = (uint8_t)(active & 0xFFu);
    out[2] = (uint8_t)((active >> 8) & 0xFFu);
    out[3] = (uint8_t)(forces & 0xFFu);
    out[4] = (uint8_t)((forces >> 8) & 0xFFu);
    out[5] = (uint8_t)((forces >> 16) & 0xFFu);
    out[6] = (uint8_t)((forces >> 24) & 0xFFu);
}

static void trig_encode_weapon(uint8_t out[11], int start_zone, int end_zone, int strength) {
    memset(out, 0, 11);
    int s = scale_trig_force(strength);
    if (s <= 0) { out[0] = 0x05u; return; }
    start_zone = clamp_int(start_zone, 2, 7);
    end_zone   = clamp_int(end_zone, start_zone + 1, 8);
    uint16_t zones = (uint16_t)((1u << start_zone) | (1u << end_zone));
    out[0] = 0x25u; /* Official Weapon (tactile break/click) */
    out[1] = (uint8_t)(zones & 0xFFu);
    out[2] = (uint8_t)((zones >> 8) & 0xFFu);
    out[3] = (uint8_t)((s - 1) & 0x7u);
}

static void trig_encode_vibration(uint8_t out[11], int start_zone, int amplitude, uint8_t freq_hz) {
    memset(out, 0, 11);
    int a = scale_trig_force(amplitude);
    if (a <= 0 || freq_hz == 0 || start_zone > 9) { out[0] = 0x05u; return; }
    start_zone = clamp_int(start_zone, 0, 9);
    uint32_t av = (uint32_t)(a - 1) & 0x7u;
    uint16_t active = 0;
    uint32_t amps = 0;
    for (int z = start_zone; z < 10; z++) {
        active |= (uint16_t)(1u << z);
        amps   |= (av << (3 * z));
    }
    out[0] = 0x26u; /* Official Vibration */
    out[1] = (uint8_t)(active & 0xFFu);
    out[2] = (uint8_t)((active >> 8) & 0xFFu);
    out[3] = (uint8_t)(amps & 0xFFu);
    out[4] = (uint8_t)((amps >> 8) & 0xFFu);
    out[5] = (uint8_t)((amps >> 16) & 0xFFu);
    out[6] = (uint8_t)((amps >> 24) & 0xFFu);
    out[9] = freq_hz;
}

static void send_dualsense_triggers(SDL_Gamepad *gp, const uint8_t left[11], const uint8_t right[11], bool force) {
    if (!gp || !g_diag.cap_adaptive_triggers) return;
    if (!force && g_trig_has_sent &&
        memcmp(left, g_last_trig_l, 11) == 0 &&
        memcmp(right, g_last_trig_r, 11) == 0) {
        return;
    }

    DS5EffectsPacket pkt = {};
    /* Only set trigger enable bits (0x04 = right, 0x08 = left); leaving rumble & LED bits
     * zero ensures DualSense firmware keeps current rumble & lightbar state untouched. */
    pkt.ucEnableBits1 = 0x04u | 0x08u;
    memcpy(pkt.rgucRightTriggerEffect, right, 11);
    memcpy(pkt.rgucLeftTriggerEffect,  left,  11);

    if (SDL_SendGamepadEffect(gp, &pkt, (int)sizeof(pkt))) {
        memcpy(g_last_trig_l, left,  11);
        memcpy(g_last_trig_r, right, 11);
        g_trig_has_sent = true;
    } else {
        fprintf(stderr, "[dualsense] SDL_SendGamepadEffect failed (%s); disabling adaptive triggers for this pad\n",
                SDL_GetError());
        g_diag.cap_adaptive_triggers = false;
        bayo_overlay_mark_dirty();
    }
}

static void update_xbox_trigger_rumble(SDL_Gamepad *gp, const GameStateSnap &gs,
                                       int charge_step, uint64_t t_ms) {
    if (!gp || !g_diag.cap_trigger_rumble) return;

    uint16_t tl = 0, tr = 0;
    if (g_window_focused && g_trigger_strength != BAYO_TRIGGERS_OFF &&
        gs.in_gameplay && !gs.paused) {
        float mul = (g_trigger_strength == BAYO_TRIGGERS_LIGHT) ? 0.45f
                  : ((g_trigger_strength == BAYO_TRIGGERS_STRONG) ? 1.0f : 0.72f);
        if (t_ms < g_wt_trig_snap_until) {
            tl = (uint16_t)(28000.0f * mul);
            tr = (uint16_t)(42000.0f * mul);
        } else if (gs.rapid_type != 0) {
            tl = tr = (uint16_t)(30000.0f * mul);
        } else if (gs.bat_within > 0.0f) {
            tr = (uint16_t)(36000.0f * mul);
        } else if (charge_step > 0) {
            uint16_t v = (uint16_t)((12000.0f + 9000.0f * (float)charge_step) * mul);
            tl = tr = v;
        }
    }

    if (tl == 0 && tr == 0) {
        if (g_last_xtrig_l == 0 && g_last_xtrig_r == 0) return;
        SDL_RumbleGamepadTriggers(gp, 0, 0, 0);
        g_last_xtrig_l = g_last_xtrig_r = 0;
        g_last_xtrig_sent_ms = t_ms;
        return;
    }
    if (tl == g_last_xtrig_l && tr == g_last_xtrig_r && (t_ms - g_last_xtrig_sent_ms) < 100ull) {
        return;
    }
    SDL_RumbleGamepadTriggers(gp, tl, tr, 200);
    g_last_xtrig_l = tl;
    g_last_xtrig_r = tr;
    g_last_xtrig_sent_ms = t_ms;
}

static void update_triggers(SDL_Gamepad *gp, const GameStateSnap &gs,
                            bool wt_just_started, uint64_t t_ms) {
    if (!gp || (!g_diag.cap_adaptive_triggers && !g_diag.cap_trigger_rumble)) return;

    if (wt_just_started) {
        g_wt_trig_start_ms   = t_ms;
        g_wt_trig_snap_until = t_ms + 260ull;
    }

    /* Detect heavy / weapon attack hold-charge (holding Punch/Triangle or Kick/Circle
     * or active Dodge-Offset limb shooting during gameplay). */
    int charge_step = 0;
    bool holding_atk = gs.in_gameplay && !gs.paused && g_window_focused &&
                       (SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_NORTH) ||
                        SDL_GetGamepadButton(gp, SDL_GAMEPAD_BUTTON_EAST)  ||
                        gs.limb_shooting);
    if (holding_atk) {
        if (g_charge_hold_start == 0) g_charge_hold_start = t_ms;
        uint64_t held = t_ms - g_charge_hold_start;
        if (held >= 900ull)      charge_step = 3;
        else if (held >= 520ull) charge_step = 2;
        else if (held >= 200ull) charge_step = 1;
    } else {
        g_charge_hold_start = 0;
    }

    if (!g_diag.cap_adaptive_triggers) {
        update_xbox_trigger_rumble(gp, gs, charge_step, t_ms);
        return;
    }

    uint8_t left[11], right[11];
    trig_encode_off(left);
    trig_encode_off(right);

    if (g_trigger_strength == BAYO_TRIGGERS_OFF || !g_window_focused ||
        bayo_overlay_is_open() || gs.cutscene || gs.death_screen) {
        /* Neutral zero-resistance triggers */
        if (g_trig_has_sent) {
            send_dualsense_triggers(gp, left, right, false);
        }
        return;
    }

    if (gs.paused || gs.menu_or_load || !gs.in_gameplay) {
        /* Gentle stiff guard in menus & pause screens */
        trig_encode_feedback(left,  2, 2);
        trig_encode_feedback(right, 2, 2);
    } else if (t_ms < g_wt_trig_snap_until) {
        /* Witch Time activation: 90ms crisp zero-resistance snap-release, then resonant pulse */
        if ((t_ms - g_wt_trig_start_ms) < 90ull) {
            trig_encode_off(left);
            trig_encode_off(right);
        } else {
            trig_encode_off(left);
            trig_encode_vibration(right, 1, 3, 22);
        }
    } else if (gs.rapid_type != 0) {
        /* Torture Attack / Climax mash QTE: rhythmic trigger vibration */
        trig_encode_vibration(left,  1, 4, 24);
        trig_encode_vibration(right, 1, 4, 24);
    } else if (charge_step > 0) {
        /* Heavy attack / weapon charge ramp (L2 + R2 so Dodge Offset feels weighty) */
        int force = 2 * charge_step; /* 2, 4, 6 */
        trig_encode_feedback(left,  2, force);
        trig_encode_feedback(right, 2, force);
    } else if (gs.bat_within > 0.0f) {
        /* Bat Within / perfect dodge timing window: crisp high-snap detent on R2 */
        trig_encode_weapon(left,  2, 4, 3);
        trig_encode_weapon(right, 2, 5, 6);
    } else if (gs.in_combat) {
        /* Combat: L2 = crisp weapon-set switch click; R2 = crisp dodge click,
         * stepping to firmer resistance at dodgeCount >= 4 (5th-dodge penalty warning). */
        trig_encode_weapon(left, 2, 4, (gs.magic >= 800.0f) ? 4 : 3);
        if (gs.dodge_count >= 4) {
            trig_encode_feedback(right, 2, 6);
        } else {
            trig_encode_weapon(right, 2, 4, 4);
        }
    } else {
        /* Exploration: light mechanical clicks on L2 (weapon swap) and R2 (dodge/panther) */
        trig_encode_weapon(left,  2, 4, 2);
        trig_encode_weapon(right, 2, 4, 2);
    }

    send_dualsense_triggers(gp, left, right, false);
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
    bool unknown = (g_diag.power_state == (int)SDL_POWERSTATE_UNKNOWN ||
                    g_diag.power_state == (int)SDL_POWERSTATE_ERROR);
    uint64_t min_interval = unknown ? 500ull : 2500ull;
    if (!force && (t - g_last_power_poll_ms) < min_interval) return;
    g_last_power_poll_ms = t;

    int pct = -1;
    SDL_PowerState ps = SDL_GetGamepadPowerInfo(gp, &pct);
    SDL_JoystickConnectionState cs = SDL_GetGamepadConnectionState(gp);
    bool changed = (g_diag.power_state != (int)ps) ||
                   (g_diag.battery_percent != pct) ||
                   (g_diag.connection_state != (int)cs);
    g_diag.power_state = (int)ps;
    g_diag.battery_percent = pct;
    g_diag.connection_state = (int)cs;
    if (changed) {
        bayo_overlay_mark_dirty();
    }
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
    if (g_diag.cap_trigger_rumble && (g_last_xtrig_l || g_last_xtrig_r)) {
        SDL_RumbleGamepadTriggers(gp, 0, 0, 0);
        g_last_xtrig_l = 0;
        g_last_xtrig_r = 0;
        g_last_xtrig_sent_ms = 0;
    }
    /* Release adaptive triggers (0x05 Off) and optionally restore PlayStation P1 blue
     * + center player LED in one atomic HID report so shutdown flushes reliably over BT.
     * Note: ucEnableBits2 bit 0x08 (LED reset) extinguishes the lightbar on DualSense;
     * setting 0x04 | 0x10 with P1 blue (0x00, 0x00, 0x40) + dot 0x04 restores idle blue. */
    bool need_trig_off = g_diag.cap_adaptive_triggers && g_trig_has_sent;
    bool need_led_rst  = g_diag.cap_rgb_led && restoring_exit && g_restore_on_exit;

    if (g_diag.is_dualsense && (need_trig_off || need_led_rst)) {
        DS5EffectsPacket pkt = {};
        uint8_t off_block[11];
        trig_encode_off(off_block);
        if (need_trig_off) {
            pkt.ucEnableBits1 = 0x04u | 0x08u;
            memcpy(pkt.rgucRightTriggerEffect, off_block, 11);
            memcpy(pkt.rgucLeftTriggerEffect,  off_block, 11);
        }
        if (need_led_rst) {
            pkt.ucEnableBits2 = 0x04u | (g_diag.cap_player_led ? 0x10u : 0x00u);
            pkt.ucLedRed      = 0x00u;
            pkt.ucLedGreen    = 0x00u;
            pkt.ucLedBlue     = 0x40u;
            pkt.ucPadLights   = 0x04u; /* Center 1-dot Player 1 LED */
        }
        bool ok = SDL_SendGamepadEffect(gp, &pkt, (int)sizeof(pkt));
        if (need_trig_off && ok) {
            memcpy(g_last_trig_l, off_block, 11);
            memcpy(g_last_trig_r, off_block, 11);
            if (restoring_exit) g_trig_has_sent = false;
        }
        if (need_led_rst) {
            if (!ok) SDL_SetGamepadLED(gp, 0x00, 0x00, 0x40);
            g_led_has_sent = false;
            g_led_force_sync = true;
        }
    } else if (need_led_rst) {
        SDL_SetGamepadLED(gp, 0x00, 0x00, 0x40);
        g_led_has_sent = false;
        g_led_force_sync = true;
    } else if (g_diag.cap_rgb_led && !restoring_exit) {
        g_led_force_sync = true;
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
    g_connect_time_ms = now_ms();
    g_bt_post_connect_sync = false;
    g_last_power_poll_ms = 0;
    g_last_rumble_lo = 0;
    g_last_rumble_hi = 0;
    g_last_rumble_sent_ms = 0;
    g_led_has_sent = false;
    g_led_force_sync = true;
    g_prev_witch_time = false;
    g_wt_flash_until_ms = 0;
    g_last_tick_ms = 0;
    g_trig_has_sent = false;
    memset(g_last_trig_l, 0, sizeof(g_last_trig_l));
    memset(g_last_trig_r, 0, sizeof(g_last_trig_r));
    g_wt_trig_start_ms = 0;
    g_wt_trig_snap_until = 0;
    g_charge_hold_start = 0;
    g_last_xtrig_l = 0;
    g_last_xtrig_r = 0;
    g_last_xtrig_sent_ms = 0;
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
    if (!gp || !g_diag.connected || g_shutdown_done) return;
    if (gp != g_active_gp) {
        bayo_ds_on_connect(gp);
    }
    uint64_t t = now_ms();
    /* Refresh power/battery when overlay is open, or briefly after connect until BT reports arrive. */
    if (bayo_overlay_is_open() || g_diag.power_state == (int)SDL_POWERSTATE_UNKNOWN) {
        refresh_power_locked(gp, false);
    }
    /* Over Bluetooth, DualSense takes ~300ms to finish its enhanced-report LED handshake;
     * force one clean resync at 600ms so lightbar & triggers latch immediately. */
    if (!g_bt_post_connect_sync && g_connect_time_ms != 0 && (t - g_connect_time_ms) >= 600ull) {
        g_bt_post_connect_sync = true;
        g_led_force_sync = true;
    }
    /* Zero HID output traffic when the attached pad has no RGB LED / trigger caps. */
    if (!g_diag.cap_rgb_led && !g_diag.cap_adaptive_triggers && !g_diag.cap_trigger_rumble) {
        return;
    }
    /* Sample game state at most ~60 Hz (even when HRR runs at 120-240 Hz). */
    if (!g_led_force_sync && (t - g_last_tick_ms) < 16ull) {
        return;
    }
    g_last_tick_ms = t;

    GameStateSnap gs = read_game_state();
    bool wt_active = gs.in_gameplay && !gs.paused && (gs.witch_time > 0.0f);
    bool wt_just_started = wt_active && !g_prev_witch_time;
    if (wt_just_started) {
        g_wt_flash_until_ms = t + 220ull;
    }
    g_prev_witch_time = wt_active;

    update_lightbar(gp, gs, wt_active, wt_just_started, t);
    update_triggers(gp, gs, wt_just_started, t);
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
    g_diag.connected = false;
}

extern "C" void bayo_ds_apply_rumble(SDL_Gamepad *gp, uint16_t lo, uint16_t hi) {
    if (!gp || !g_diag.cap_rumble || g_shutdown_done) return;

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
    g_led_force_sync = true;
}

extern "C" int  bayo_ds_get_lightbar_color(void) { return g_lightbar_color; }
extern "C" void bayo_ds_set_lightbar_color(int preset) {
    g_lightbar_color = clamp_int(preset, 0, BAYO_COLOR_COUNT - 1);
    g_led_force_sync = true;
}

extern "C" int  bayo_ds_get_lightbar_brightness(void) { return g_lightbar_brightness; }
extern "C" void bayo_ds_set_lightbar_brightness(int pct) {
    g_lightbar_brightness = clamp_int(pct, 10, 100);
    g_led_force_sync = true;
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
    if (g_trigger_strength == BAYO_TRIGGERS_OFF && g_active_gp) {
        if (g_diag.cap_adaptive_triggers && g_trig_has_sent) {
            uint8_t off_block[11];
            trig_encode_off(off_block);
            send_dualsense_triggers(g_active_gp, off_block, off_block, true);
        }
        if (g_diag.cap_trigger_rumble && (g_last_xtrig_l || g_last_xtrig_r)) {
            SDL_RumbleGamepadTriggers(g_active_gp, 0, 0, 0);
            g_last_xtrig_l = g_last_xtrig_r = 0;
        }
    }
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
