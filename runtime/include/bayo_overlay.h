/* bayo_overlay.h - Native Metal in-game settings overlay + persistent recompetta.ini config. */
#ifndef BAYO_OVERLAY_H
#define BAYO_OVERLAY_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Persistent settings (~/Library/Application Support/Bayonetta/recompetta.ini) */
void bayo_config_load(void);
void bayo_config_save(void);

/* Overlay open/close state & input handling */
bool bayo_overlay_is_open(void);
bool bayo_overlay_needs_render(void);  /* True while overlay is open OR an achievement toast is active */
bool bayo_overlay_input_blocked(void); /* True while open or during brief post-close debounce */
void bayo_overlay_toggle(void);
void bayo_overlay_set_open(bool open);
void bayo_overlay_mark_dirty(void);
void bayo_overlay_set_live_fps(double fps);

#ifdef __cplusplus
}
#endif

#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <SDL3/SDL.h>

bool bayo_overlay_handle_sdl_event(const SDL_Event *ev);
void bayo_overlay_poll_gamepad(SDL_Gamepad *gp);
void bayo_overlay_render(id<MTLDevice> dev,
                         id<MTLCommandBuffer> cmd,
                         id<MTLTexture> dst_tex,
                         id<MTLFunction> blit_vs,
                         id<MTLFunction> blit_ps,
                         id<MTLSamplerState> sampler);
#endif

#endif /* BAYO_OVERLAY_H */
