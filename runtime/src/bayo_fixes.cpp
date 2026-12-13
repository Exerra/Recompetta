/* bayo_fixes.cpp - Graphics & PC port fixes runtime module for Recompetta.
 *
 * Adapted in part from Scarborough (GPL-3.0-or-later).
 */
#include "bayo_fixes.h"
#include "bayo_rt.h"

#include <atomic>
#include <stdio.h>
#include <string.h>
#include <strings.h>

namespace {

constexpr u32 VA_GAMEDATA       = 0x05A97ED0u; /* Primary cGameData (all Options tabs except Graphics) */
constexpr u32 VA_GAMEDATA_2     = 0x05AA9AB0u; /* Secondary cGameData (Graphics tab +0x150..+0x188) */
constexpr u32 VA_SAVE_BUSY      = 0x05BB1AC8u; /* Save manager busy flag (0 = idle) */
constexpr u32 SYSTEM_DATA_MAGIC = 0x20090217u; /* Loaded cGameData header magic */

constexpr u32 VA_CAM_MANAGER         = 0x05B29050u;
constexpr u32 VA_CAM_GET_ACTIVE_FN   = 0x00AAA2C0u; /* thiscall(0x5b29050) -> cCamera* */
constexpr u32 VA_CAM_REBUILD_PROJ_FN = 0x00AAB900u; /* thiscall(cCamera*) */
constexpr u32 VA_FLAG_GRAPHIC        = 0x051ADE54u; /* PlatinumGames GRAPHIC flags */
constexpr u32 FLAG_GRAPHIC_NO_HUD    = 0x00000004u; /* GRAPHIC_NO_DISP_HUD */
constexpr u32 VA_FLAG_SYSTEM         = 0x051ADE24u; /* PlatinumGames SYSTEM flags */
constexpr u32 VA_FPS_PENDING         = 0x051ADEFCu; /* Pending 30/60 FPS transition request */
constexpr u32 FLAG_SYSTEM_30FPS      = 0x00200000u; /* 30 FPS cutscene/struggle lock bit */

std::atomic<int>  g_dof_mode{ BAYO_DOF_AUTO };
std::atomic<int>  g_shadow_filter{ BAYO_SHADOW_SHARP };
std::atomic<bool> g_rt_scale_dirty{ false };
std::atomic<bool> g_skip_intro{ true };
std::atomic<int>  g_fov_deg{ 0 }; /* 0 = Game Default, else 45..90 */
std::atomic<bool> g_hide_hud{ false };
std::atomic<int>  g_disable_gradient{ 0 };
std::atomic<bool> g_cutscenes_60fps{ false };

static inline bool is_valid_guest_ptr(u32 va) {
    return va >= 0x00400000u && va < 0x7F000000u && (va & 3u) == 0u;
}

static void sync_system_data_copies(void) {
    if (!xrc_mem) return;
    if (M32(VA_GAMEDATA) != SYSTEM_DATA_MAGIC ||
        M32(VA_GAMEDATA_2) != SYSTEM_DATA_MAGIC ||
        M32(VA_SAVE_BUSY) != 0u) {
        return;
    }

    /* One-time repair if an older Graphics-tab save previously zeroed volumes / camera speed. */
    static bool repaired = false;
    if (!repaired) {
        repaired = true;
        bool all_zero = true;
        for (u32 off = 0xF0u; off < 0x150u; off += 4u) {
            if (M32(VA_GAMEDATA + off) != 0u) {
                all_zero = false;
                break;
            }
        }
        if (all_zero) {
            MF32(VA_GAMEDATA + 0xF0u)  = 5.0f / 17.0f; /* Native camera speed default (0x5026b0) */
            MF32(VA_GAMEDATA + 0x11Cu) = 1.0f;         /* SE volume */
            MF32(VA_GAMEDATA + 0x120u) = 1.0f;         /* BGM volume */
            fprintf(stderr, "[fixes] Restored zeroed sound/camera options in system_data\n");
        }
        float cam = MF32(VA_GAMEDATA + 0xF0u);
        if (!(cam >= 0.0f && cam <= 1.0f)) {
            MF32(VA_GAMEDATA + 0xF0u) = 1.0f;
        }
    }

    /* Keep both cGameData copies synchronized across their disjointly edited ranges
     * so saving from Graphics never clobbers audio/camera/controls (and vice versa). */
    memcpy(xrc_mem + VA_GAMEDATA_2 + 0x004u, xrc_mem + VA_GAMEDATA + 0x004u, 0x150u - 0x004u);
    memcpy(xrc_mem + VA_GAMEDATA   + 0x150u, xrc_mem + VA_GAMEDATA_2 + 0x150u, 0x188u - 0x150u);
    memcpy(xrc_mem + VA_GAMEDATA_2 + 0x188u, xrc_mem + VA_GAMEDATA + 0x188u, 0x690u - 0x188u);
}

static void apply_camera_fov(XCtx *c) {
    if (!c || !xrc_mem) return;
    static u32   fov_cam     = 0;
    static float fov_game    = 0.0f;
    static float fov_written = 0.0f;

    int deg = g_fov_deg.load(std::memory_order_relaxed);
    if (deg > 0) {
        u32 cam = bayo_call_guest_thiscall(c, VA_CAM_MANAGER, VA_CAM_GET_ACTIVE_FN, 0, NULL);
        if (is_valid_guest_ptr(cam)) {
            float want = (float)deg * (3.14159265f / 180.0f);
            float cur  = MF32(cam + 0x94u);
            if (cam != fov_cam || cur != fov_written) {
                fov_cam = cam;
                fov_game = cur;
            }
            if (cur != want) {
                MF32(cam + 0x94u) = want;
                bayo_call_guest_thiscall(c, cam, VA_CAM_REBUILD_PROJ_FN, 0, NULL);
            }
            fov_written = want;
        }
    } else if (fov_cam != 0u) {
        u32 cam = bayo_call_guest_thiscall(c, VA_CAM_MANAGER, VA_CAM_GET_ACTIVE_FN, 0, NULL);
        if (cam == fov_cam && MF32(cam + 0x94u) == fov_written) {
            MF32(cam + 0x94u) = fov_game;
            bayo_call_guest_thiscall(c, cam, VA_CAM_REBUILD_PROJ_FN, 0, NULL);
        }
        fov_cam = 0u;
    }
}

static void apply_hide_hud(void) {
    if (!xrc_mem) return;
    static bool hud_forced = false;
    static bool hud_was_set = false;
    if (g_hide_hud.load(std::memory_order_relaxed)) {
        u32 f = M32(VA_FLAG_GRAPHIC);
        if (!hud_forced) {
            hud_was_set = (f & FLAG_GRAPHIC_NO_HUD) != 0u;
            hud_forced = true;
        }
        M32(VA_FLAG_GRAPHIC) = f | FLAG_GRAPHIC_NO_HUD;
    } else if (hud_forced) {
        if (!hud_was_set) {
            M32(VA_FLAG_GRAPHIC) = M32(VA_FLAG_GRAPHIC) & ~FLAG_GRAPHIC_NO_HUD;
        }
        hud_forced = false;
    }
}

static void apply_cutscenes_60fps(void) {
    if (!xrc_mem || !g_cutscenes_60fps.load(std::memory_order_relaxed)) return;
    if (M32(VA_FLAG_SYSTEM) & FLAG_SYSTEM_30FPS) {
        __atomic_fetch_and((volatile u32 *)(xrc_mem + VA_FLAG_SYSTEM), ~FLAG_SYSTEM_30FPS, __ATOMIC_SEQ_CST);
    }
    if (M32(VA_FPS_PENDING) != 0u) {
        M32(VA_FPS_PENDING) = 0u;
    }
}

} // namespace

extern "C" void bayo_fixes_on_present(XCtx *c) {
    sync_system_data_copies();
    apply_camera_fov(c);
    apply_hide_hud();
    apply_cutscenes_60fps();
}

extern "C" int bayo_fixes_get_dof_mode(void) {
    return g_dof_mode.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_dof_mode(int mode) {
    if (mode < 0 || mode >= BAYO_DOF_COUNT) mode = BAYO_DOF_AUTO;
    if (g_dof_mode.exchange(mode, std::memory_order_relaxed) != mode) {
        g_rt_scale_dirty.store(true, std::memory_order_relaxed);
    }
}

extern "C" const char *bayo_fixes_dof_mode_name(int mode) {
    switch (mode) {
        case BAYO_DOF_AUTO:     return "Auto (Native)";
        case BAYO_DOF_ORIGINAL: return "1x (Original)";
        case BAYO_DOF_2X:       return "2x";
        case BAYO_DOF_3X:       return "3x";
        case BAYO_DOF_4X:       return "4x";
        case BAYO_DOF_OFF:      return "Off";
        default:                return "Auto (Native)";
    }
}

extern "C" uint32_t bayo_fixes_get_effective_dof_scale(uint32_t fb_h) {
    switch (g_dof_mode.load(std::memory_order_relaxed)) {
        case BAYO_DOF_AUTO: {
            uint32_t s = (fb_h + 360u) / 720u; /* 720p->1x, 1080p/1440p->2x, 2160p->3x */
            if (s < 1u) s = 1u;
            if (s > 4u) s = 4u;
            return s;
        }
        case BAYO_DOF_ORIGINAL: return 1u;
        case BAYO_DOF_2X:       return 2u;
        case BAYO_DOF_3X:       return 3u;
        case BAYO_DOF_4X:       return 4u;
        case BAYO_DOF_OFF:      return 1u;
        default:                return 1u;
    }
}

extern "C" bool bayo_fixes_is_dof_disabled(void) {
    return g_dof_mode.load(std::memory_order_relaxed) == BAYO_DOF_OFF;
}

extern "C" int bayo_fixes_get_shadow_filter(void) {
    return g_shadow_filter.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_shadow_filter(int mode) {
    if (mode < 0 || mode >= BAYO_SHADOW_COUNT) mode = BAYO_SHADOW_SHARP;
    if (g_shadow_filter.exchange(mode, std::memory_order_relaxed) != mode) {
        g_rt_scale_dirty.store(true, std::memory_order_relaxed);
    }
}

extern "C" const char *bayo_fixes_shadow_filter_name(int mode) {
    return (mode == BAYO_SHADOW_STANDARD) ? "Standard (1x)" : "Sharp (2x)";
}

extern "C" uint32_t bayo_fixes_get_effective_shadow_scale(void) {
    return (g_shadow_filter.load(std::memory_order_relaxed) == BAYO_SHADOW_SHARP) ? 2u : 1u;
}

extern "C" bool bayo_fixes_consume_rt_scale_dirty(void) {
    return g_rt_scale_dirty.exchange(false, std::memory_order_relaxed);
}

extern "C" bool bayo_fixes_get_skip_intro(void) {
    return g_skip_intro.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_skip_intro(bool enabled) {
    g_skip_intro.store(enabled, std::memory_order_relaxed);
}

extern "C" bool bayo_fixes_should_hide_file(const char *path) {
    if (!path || !path[0] || !g_skip_intro.load(std::memory_order_relaxed)) return false;
    const char *base = path;
    for (const char *p = path; *p; p++) {
        if (*p == '/' || *p == '\\') base = p + 1;
    }
    static const char *const kIntroMovies[] = {
        "B_US_0000.sfd",
        "PlatinumGames.sfd",
        "syukyaku_A.sfd",
    };
    for (size_t i = 0; i < sizeof(kIntroMovies) / sizeof(kIntroMovies[0]); i++) {
        if (strcasecmp(base, kIntroMovies[i]) == 0) return true;
    }
    return false;
}

extern "C" int bayo_fixes_get_fov_deg(void) {
    return g_fov_deg.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_fov_deg(int deg) {
    if (deg != 0) {
        if (deg < 45) deg = 45;
        if (deg > 90) deg = 90;
    }
    g_fov_deg.store(deg, std::memory_order_relaxed);
}

extern "C" bool bayo_fixes_get_hide_hud(void) {
    return g_hide_hud.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_hide_hud(bool enabled) {
    g_hide_hud.store(enabled, std::memory_order_relaxed);
}

extern "C" int bayo_fixes_get_disable_gradient(void) {
    return g_disable_gradient.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_disable_gradient(int enabled) {
    g_disable_gradient.store(enabled ? 1 : 0, std::memory_order_relaxed);
}

extern "C" bool bayo_fixes_get_cutscenes_60fps(void) {
    return g_cutscenes_60fps.load(std::memory_order_relaxed);
}

extern "C" void bayo_fixes_set_cutscenes_60fps(bool enabled) {
    g_cutscenes_60fps.store(enabled, std::memory_order_relaxed);
}
