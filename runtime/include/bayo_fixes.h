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

/* Called once per presented frame on the guest render thread. */
void bayo_fixes_on_present(XCtx *c);

#ifdef __cplusplus
}
#endif

#endif /* BAYO_FIXES_H */
