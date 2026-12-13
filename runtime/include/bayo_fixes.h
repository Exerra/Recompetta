/* bayo_fixes.h - Graphics & PC port fixes runtime module for Recompetta.
 *
 * Adapted in part from Scarborough (GPL-3.0-or-later).
 */
#ifndef BAYO_FIXES_H
#define BAYO_FIXES_H

#include <stdbool.h>
#include <stdint.h>
#include "xrc_rt.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    BAYO_DOF_AUTO     = 0, /* Matches display resolution (1x@720p, 2x@1080p/1440p, 3x@4K) */
    BAYO_DOF_ORIGINAL = 1, /* 1x original 720p 320x176 pyramid */
    BAYO_DOF_2X       = 2, /* 2x (640x352) */
    BAYO_DOF_3X       = 3, /* 3x (960x528) */
    BAYO_DOF_4X       = 4, /* 4x (1280x704) */
    BAYO_DOF_OFF      = 5, /* Disable DoF/Bloom pyramid draws */
    BAYO_DOF_COUNT
} BayoDofMode;

typedef enum {
    BAYO_SHADOW_SHARP    = 0, /* 2x shadow filter RT resolution */
    BAYO_SHADOW_STANDARD = 1, /* 1x original shadow filter blur */
    BAYO_SHADOW_COUNT
} BayoShadowFilterMode;

/* Called once per presented frame on the guest render thread. */
void bayo_fixes_on_present(XCtx *c);

/* DoF/Bloom & Shadow Filter RT resolution scaling */
int         bayo_fixes_get_dof_mode(void);
void        bayo_fixes_set_dof_mode(int mode);
const char *bayo_fixes_dof_mode_name(int mode);
uint32_t    bayo_fixes_get_effective_dof_scale(uint32_t fb_h);
bool        bayo_fixes_is_dof_disabled(void);

int         bayo_fixes_get_shadow_filter(void);
void        bayo_fixes_set_shadow_filter(int mode);
const char *bayo_fixes_shadow_filter_name(int mode);
uint32_t    bayo_fixes_get_effective_shadow_scale(void);

bool        bayo_fixes_consume_rt_scale_dirty(void);

/* Skip Intro Movies (hides B_US_0000.sfd, PlatinumGames.sfd, syukyaku_A.sfd from file open/stat) */
bool        bayo_fixes_get_skip_intro(void);
void        bayo_fixes_set_skip_intro(bool enabled);
bool        bayo_fixes_should_hide_file(const char *path);

/* Camera Field of View override (0 = Game Default, else 45..90 degrees) */
int         bayo_fixes_get_fov_deg(void);
void        bayo_fixes_set_fov_deg(int deg);

/* Hide Gameplay HUD (GRAPHIC_NO_DISP_HUD bit 0x4 at 0x051ADE54) */
bool        bayo_fixes_get_hide_hud(void);
void        bayo_fixes_set_hide_hud(bool enabled);

/* Disable Gradient (BayoHook: zeroes scene colour gradient strength at [ecx+0x70] in 0x0043ad90) */
int         bayo_fixes_get_disable_gradient(void);
void        bayo_fixes_set_disable_gradient(int enabled);

/* 60 FPS Cutscenes (BayoHook: prevents Bayonetta from setting FLAG_SYSTEM_30FPS 0x200000) */
bool        bayo_fixes_get_cutscenes_60fps(void);
void        bayo_fixes_set_cutscenes_60fps(bool enabled);

#ifdef __cplusplus
}
#endif

#endif /* BAYO_FIXES_H */
