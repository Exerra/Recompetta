/* bayo_hrr.h - Native High Refresh Rate / Display FPS timing runtime for Recompetta.
 *
 * Adapted from Bayonetta High Refresh Rate / FPS Fix 1.2.0 (0BSD License).
 * Allows Bayonetta gameplay to update and render at native macOS display refresh
 * rates (e.g. 120 Hz ProMotion, up to 480 Hz) at exact 1.0x speed while keeping
 * cutscenes, menus, QTEs, audio sync, and frame-locked sequences at stock pace.
 */
#ifndef BAYO_HRR_H
#define BAYO_HRR_H

#include <stdint.h>
#include <math.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Hot-path pass state read directly by patched recompiled functions */
extern float   g_bayo_hrr_step;       /* Frame step in 60 Hz units (1.0f stock, ~0.5f at 120 FPS) */
extern uint8_t g_bayo_hrr_native;     /* 1 when running native high-FPS gameplay pass */
extern uint8_t g_bayo_hrr_tick;       /* 1 when a 60 Hz frame boundary ends on this pass */
extern uint8_t g_bayo_hrr_owns;       /* 1 when HRR owns timing (stock 30/60 limiters bypassed) */
extern uint8_t g_bayo_hrr_buf_reload; /* 1 when player input buffers reload from stock lengths */

/* Inline float scalers & 60 Hz tick-gate for patched recomp sites */
static inline float bayo_hrr_lin(float stock) {
    return g_bayo_hrr_native ? (stock * g_bayo_hrr_step) : stock;
}
static inline float bayo_hrr_fac(float stock) {
    return (g_bayo_hrr_native && g_bayo_hrr_step != 1.0f) ? powf(stock, g_bayo_hrr_step) : stock;
}
static inline int bayo_hrr_held(void) {
    return (int)(g_bayo_hrr_native && !g_bayo_hrr_tick);
}

/* Runtime configuration & lifecycle */
void bayo_hrr_set_display_hz(int display_hz, int display_hz_milli, int vsync_enabled);
void bayo_hrr_set_requested(int enabled);
void bayo_hrr_set_target_fps(int fps); /* 0 = auto (match display refresh), >=60 = explicit cap */
void bayo_hrr_toggle(void);
int  bayo_hrr_is_enabled(void);
int  bayo_hrr_is_native(void);
int  bayo_hrr_target_fps(void);
int  bayo_hrr_active_fps(void);
void bayo_hrr_restart_pacing(void);
void bayo_hrr_pace_frame(void);

/* Core engine hooks (invoked from patched page_*.c) */
void bayo_hrr_plan_pass(void);
int  bayo_hrr_should_run_payload(void);
int  bayo_hrr_should_run_worker_two(void);
int  bayo_hrr_on_event_thirty_start(void);
void bayo_hrr_on_event_thirty_end(uint32_t event_va);
int  bayo_hrr_on_thirty_fps_request(void);
void bayo_hrr_note_bg_event(uint32_t type, uint32_t number);

/* Specialized gameplay fix hooks (Hooks.cpp) */
void  bayo_hrr_reset_countdown(uint32_t player_va, uint32_t index);
void  bayo_hrr_tick_countdown(uint32_t player_va, uint32_t index, int32_t delta);
void  bayo_hrr_tick_prompt(uint32_t slot_va, uint32_t field_off);
void  bayo_hrr_track_trap_tail(uint32_t motion_va);
float bayo_hrr_floor_plate_sub(float v);
void  bayo_hrr_camera_merge(uint32_t cam_va);

/* General helper hooks for HRR fix modules */
float bayo_hrr_coast_damp(float cur_rate, float stock_damp);
void  bayo_hrr_step_blend_timer(uint32_t obj_va, uint32_t off, float step_amt);

#ifdef __cplusplus
}
#endif

#endif /* BAYO_HRR_H */
