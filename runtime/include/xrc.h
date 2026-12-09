/* runtime/include/xrc.h - Extends third_party/XRC/include/xrc.h with copy-run helpers
 * and branch hints emitted by newer XRC builds.
 */
#ifndef BAYO_XRC_WRAPPER_H
#define BAYO_XRC_WRAPPER_H

#include <string.h>
#include_next "xrc.h"

#ifndef XRC_UNL
#define XRC_UNL(x) __builtin_expect(!!(x), 0)
#endif

#ifndef XRC_COPYN
#define XRC_COPYN(dst_, src_, n_) memcpy(XM + (u32)(dst_), XM + (u32)(src_), (size_t)(n_))
#endif

static inline void xrc_copy_dw_(u8 *xm_, u32 dst, u32 src, int n) {
    for (int i = 0; i < n; i++) {
        *(u32 *)(xm_ + (u32)(dst + (u32)(i * 4))) = *(u32 *)(xm_ + (u32)(src + (u32)(i * 4)));
    }
}
#define xrc_copy_dw(dst_, src_, n_) xrc_copy_dw_(XM, (u32)(dst_), (u32)(src_), (int)(n_))

#endif /* BAYO_XRC_WRAPPER_H */
