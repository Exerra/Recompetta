/* bayo_fixes.cpp - Graphics & PC port fixes runtime module for Recompetta.
 *
 * Adapted in part from Scarborough (GPL-3.0-or-later).
 */
#include "bayo_fixes.h"
#include "bayo_rt.h"

#include <stdio.h>
#include <string.h>

namespace {

constexpr u32 VA_GAMEDATA       = 0x05A97ED0u; /* Primary cGameData (all Options tabs except Graphics) */
constexpr u32 VA_GAMEDATA_2     = 0x05AA9AB0u; /* Secondary cGameData (Graphics tab +0x150..+0x188) */
constexpr u32 VA_SAVE_BUSY      = 0x05BB1AC8u; /* Save manager busy flag (0 = idle) */
constexpr u32 SYSTEM_DATA_MAGIC = 0x20090217u; /* Loaded cGameData header magic */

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

} // namespace

extern "C" void bayo_fixes_on_present(XCtx *c) {
    (void)c;
    sync_system_data_copies();
}
