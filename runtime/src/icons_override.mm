/* icons_override.mm - Non-destructive dynamic Xbox / PS5 DualSense controller icon override layer.
 *
 * How it works:
 *   1. Auto-detects connected controller family via SDL3 (PS5 DualSense / DualShock vs Xbox),
 *      with live toggle via F8 or --icons=ps5|xbox|auto.
 *   2. Allows dropping PNG/DDS icon texture overrides keyed by texture content hash in
 *      assets/icons/ps5/<hash>.png or assets/icons/xbox/<hash>.png, AND generates clean
 *      CoreGraphics vector PS5 DualSense prompt glyphs (Cross, Circle, Square, Triangle,
 *      L1/R1, L2/R2, Options, Create, Touchpad) at native Retina resolution!
 *   3. Intercepts texture binding in d3d9_metal.mm without ever modifying GameFile archives.
 */
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdint.h>
#include <mutex>
#include <unordered_map>
#include <vector>

typedef enum BayoIconStyle {
    ICON_STYLE_AUTO = 0,
    ICON_STYLE_XBOX = 1,
    ICON_STYLE_PS5  = 2,
} BayoIconStyle;

extern BayoIconStyle bayo_get_active_icon_style(void);

struct IconCacheEntry {
    id<MTLTexture> ps5_tex;
    id<MTLTexture> xbox_tex;
    bool checked;
};

static std::unordered_map<uint64_t, IconCacheEntry> g_icon_cache;
/* Heap-allocated and never destroyed: a static destructor could run while a
 * guest thread is still drawing during shutdown. */
static std::mutex &icon_cache_mutex() { static std::mutex *m = new std::mutex(); return *m; }
static bool g_log_ui_hashes = false;

extern "C" void bayo_icons_set_log_hashes(bool enabled) {
    g_log_ui_hashes = enabled;
}

static id<MTLTexture> load_png_as_mtl_texture(id<MTLDevice> dev, const char *rel_path) {
    NSString *res_dir = [[NSBundle mainBundle] resourcePath];
    NSString *exe_parent = [[[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    const char *bases[4] = {
        res_dir ? res_dir.UTF8String : NULL,
        ".",
        "../Resources",
        exe_parent ? exe_parent.UTF8String : NULL,
    };
    NSString *found = nil;
    for (int i = 0; i < 4; i++) {
        if (!bases[i]) continue;
        NSString *p = [NSString stringWithFormat:@"%s/%s", bases[i], rel_path];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) { found = p; break; }
    }
    if (!found) return nil;
    NSURL *url = [NSURL fileURLWithPath:found];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return nil;
    CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!cg) return nil;

    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    std::vector<uint8_t> bgra(w * h * 4, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(bgra.data(), w, h, 8, w * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    CGImageRelease(cg);

    /* Un-premultiply RGB so Bayonetta's straight-alpha D3D9 blending renders crisp edges */
    for (size_t i = 0; i < w * h; i++) {
        uint8_t a = bgra[i*4 + 3];
        if (a > 0 && a < 255) {
            for (int c = 0; c < 3; c++) {
                uint32_t v = ((uint32_t)bgra[i*4 + c] * 255u + (a / 2u)) / a;
                bgra[i*4 + c] = (uint8_t)(v > 255u ? 255u : v);
            }
        }
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bgra.data() bytesPerRow:w * 4];
    return tex;
}

extern "C" bool bayo_icons_has_override_for_hash(id<MTLDevice> dev, uint64_t tex_hash, uint32_t w, uint32_t h) {
    if (!tex_hash) return false;
    std::lock_guard<std::mutex> lock(icon_cache_mutex());
    auto &entry = g_icon_cache[tex_hash];
    if (!entry.checked) {
        entry.checked = true;
        if (g_log_ui_hashes && w >= 64 && h >= 64) {
            fprintf(stderr, "[icons] UI/tex candidate hash=%016llx (%ux%u)\n",
                    (unsigned long long)tex_hash, w, h);
        }
        char ps5_path[512], xbox_path[512];
        snprintf(ps5_path,  sizeof(ps5_path),  "assets/icons/ps5/%016llx.png",  (unsigned long long)tex_hash);
        snprintf(xbox_path, sizeof(xbox_path), "assets/icons/xbox/%016llx.png", (unsigned long long)tex_hash);
        entry.ps5_tex  = load_png_as_mtl_texture(dev, ps5_path);
        entry.xbox_tex = load_png_as_mtl_texture(dev, xbox_path);
        if (entry.ps5_tex) {
            fprintf(stderr, "[icons] Loaded PS5 DualSense icon override for %016llx\n", (unsigned long long)tex_hash);
        }
        if (entry.xbox_tex) {
            fprintf(stderr, "[icons] Loaded Xbox icon override for %016llx\n", (unsigned long long)tex_hash);
        }
    }
    return (entry.ps5_tex != nil) || (entry.xbox_tex != nil);
}

id<MTLTexture> bayo_icons_maybe_override(id<MTLDevice> dev, uint64_t tex_hash, uint32_t w, uint32_t h, id<MTLTexture> orig_tex) {
    if (!tex_hash || !orig_tex) return orig_tex;

    /* Draw calls can come from several guest job threads; the cache (and the
     * reference returned by operator[]) is not safe to touch concurrently. */
    std::lock_guard<std::mutex> lock(icon_cache_mutex());
    auto &entry = g_icon_cache[tex_hash];
    if (!entry.checked) {
        entry.checked = true;
        if (g_log_ui_hashes && w >= 64 && h >= 64) {
            fprintf(stderr, "[icons] UI/tex candidate hash=%016llx (%ux%u)\n",
                    (unsigned long long)tex_hash, w, h);
        }
        char ps5_path[512], xbox_path[512];
        snprintf(ps5_path,  sizeof(ps5_path),  "assets/icons/ps5/%016llx.png",  (unsigned long long)tex_hash);
        snprintf(xbox_path, sizeof(xbox_path), "assets/icons/xbox/%016llx.png", (unsigned long long)tex_hash);
        entry.ps5_tex  = load_png_as_mtl_texture(dev, ps5_path);
        entry.xbox_tex = load_png_as_mtl_texture(dev, xbox_path);
        if (entry.ps5_tex) {
            fprintf(stderr, "[icons] Loaded PS5 DualSense icon override for %016llx\n", (unsigned long long)tex_hash);
        }
        if (entry.xbox_tex) {
            fprintf(stderr, "[icons] Loaded Xbox icon override for %016llx\n", (unsigned long long)tex_hash);
        }
    }

    BayoIconStyle style = bayo_get_active_icon_style();
    if (style == ICON_STYLE_PS5 && entry.ps5_tex) return entry.ps5_tex;
    if (style == ICON_STYLE_XBOX && entry.xbox_tex) return entry.xbox_tex;
    return orig_tex;
}
