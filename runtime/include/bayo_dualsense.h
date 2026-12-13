/* bayo_dualsense.h - Native PS5 DualSense / PlayStation controller support via SDL3 HIDAPI.
 *
 * Provides:
 *   - Hardware capability probing (DualSense, DualSense Edge, DS4, Xbox, generic)
 *   - Battery / connection diagnostics for the F1 overlay
 *   - Per-actuator rumble strength scaling (DualSense VCA vs Xbox ERM)
 *   - Game-state driven lightbar & player LEDs with deduplicated HID writes
 *   - Adaptive triggers via SDL_SendGamepadEffect() (47-byte DS5EffectsState_t over USB & BT)
 *     plus SDL_RumbleGamepadTriggers() fallback for Xbox One/Series impulse triggers
 *   - Guaranteed neutral restoration on disconnect, focus loss, and process exit
 */
#ifndef BAYO_DUALSENSE_H
#define BAYO_DUALSENSE_H

#include <stdbool.h>
#include <stdint.h>
#include <SDL3/SDL.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum BayoLightbarMode {
    BAYO_LIGHTBAR_DYNAMIC = 0, /* Game state: Witch Time, low HP, combat, cutscene, pause, menu */
    BAYO_LIGHTBAR_HEALTH  = 1, /* Health gradient + low-HP pulse + Witch Time flash */
    BAYO_LIGHTBAR_FIXED   = 2, /* User-chosen fixed color preset */
    BAYO_LIGHTBAR_OFF     = 3, /* Lightbar disabled (zero LED HID traffic) */
    BAYO_LIGHTBAR_MODE_COUNT
} BayoLightbarMode;

typedef enum BayoFixedColor {
    BAYO_COLOR_UMBRAN_PURPLE   = 0,
    BAYO_COLOR_SCARBOROUGH_RED = 1,
    BAYO_COLOR_WITCH_GOLD      = 2,
    BAYO_COLOR_MOONLIGHT_BLUE  = 3,
    BAYO_COLOR_EMERALD         = 4,
    BAYO_COLOR_WHITE           = 5,
    BAYO_COLOR_COUNT
} BayoFixedColor;

typedef enum BayoTriggerStrength {
    BAYO_TRIGGERS_OFF    = 0,
    BAYO_TRIGGERS_LIGHT  = 1,
    BAYO_TRIGGERS_MEDIUM = 2,
    BAYO_TRIGGERS_STRONG = 3,
    BAYO_TRIGGERS_COUNT
} BayoTriggerStrength;

typedef struct BayoControllerDiag {
    bool     connected;
    char     name[128];
    uint16_t vendor_id;
    uint16_t product_id;
    int      gamepad_type;          /* SDL_GamepadType */
    bool     is_dualsense;          /* Sony 0x054C:0x0CE6 or 0x0DF2 */
    bool     is_dualsense_edge;     /* Sony 0x054C:0x0DF2 */
    bool     cap_rgb_led;
    bool     cap_player_led;
    bool     cap_rumble;
    bool     cap_trigger_rumble;    /* Xbox One/Series impulse triggers */
    bool     cap_adaptive_triggers; /* DualSense DS5EffectsState_t via SDL_SendGamepadEffect */
    bool     cap_touchpad;
    bool     cap_gyro;
    float    gyro_rate_hz;
    int      connection_state;      /* SDL_JoystickConnectionState */
    int      power_state;           /* SDL_PowerState */
    int      battery_percent;       /* 0..100 or -1 if unknown */
} BayoControllerDiag;

/* Call before SDL_Init() so HIDAPI claims DualSense on macOS while keeping MFi for other pads. */
void bayo_ds_set_sdl_hints(void);

/* Register atexit() neutral-state restoration once at startup. */
void bayo_ds_init(void);

/* Lifecycle callbacks from input_sdl3.mm & win32_user.mm. */
void bayo_ds_on_connect(SDL_Gamepad *gp);
void bayo_ds_on_disconnect(SDL_Gamepad *gp);
void bayo_ds_on_focus_changed(bool focused);
void bayo_ds_tick(SDL_Gamepad *gp);
void bayo_ds_shutdown(void);

/* Scaled rumble dispatch from XInputSetState. */
void bayo_ds_apply_rumble(SDL_Gamepad *gp, uint16_t lo, uint16_t hi);

/* Diagnostics snapshot for F1 overlay (power info is rate-limited internally). */
void bayo_ds_get_diagnostics(BayoControllerDiag *out, bool refresh_power);

/* Persistent settings accessors (read/written by overlay_ui.mm recompetta.ini). */
int  bayo_ds_get_rumble_pct(void);
void bayo_ds_set_rumble_pct(int pct);

int  bayo_ds_get_lightbar_mode(void);
void bayo_ds_set_lightbar_mode(int mode);

int  bayo_ds_get_lightbar_color(void);
void bayo_ds_set_lightbar_color(int preset);

int  bayo_ds_get_lightbar_brightness(void);
void bayo_ds_set_lightbar_brightness(int pct);

bool bayo_ds_get_player_led(void);
void bayo_ds_set_player_led(bool enabled);

bool bayo_ds_get_restore_on_exit(void);
void bayo_ds_set_restore_on_exit(bool enabled);

int  bayo_ds_get_trigger_strength(void);
void bayo_ds_set_trigger_strength(int level);

/* Display helpers for overlay UI. */
const char *bayo_ds_lightbar_mode_name(int mode);
const char *bayo_ds_fixed_color_name(int preset);
const char *bayo_ds_trigger_strength_name(int level);

#ifdef __cplusplus
}
#endif

#endif /* BAYO_DUALSENSE_H */
