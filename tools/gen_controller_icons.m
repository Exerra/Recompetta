/* gen_controller_icons.m - Non-destructive PS5 DualSense UI atlas generator for BayonettaMac.
 *
 * Reads the extracted read-only core_5 & core_6 DDS atlases from /tmp/bayo_ui_dds/ (extracted from
 * GameFile/data/data00_us.cpk without ever modifying GameFile), computes the exact mip0 FNV-1a
 * hashes matching d3d9_metal.mm, clears ONLY the exact 24 Xbox controller button bounding boxes,
 * and renders crisp, anti-aliased PS5 DualSense glyphs using native CoreGraphics + CoreText.
 */
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <sys/stat.h>

static uint64_t bayo_hash_tex_mip0(const uint8_t *data, size_t mip0_bytes, uint32_t w, uint32_t h) {
    uint64_t hash = 0xcbf29ce484222325ull;
    uint64_t hdr[3] = { w, h, mip0_bytes };
    for (int k = 0; k < 3; k++) {
        for (int i = 0; i < 8; i++) {
            hash ^= ((hdr[k] >> (i * 8)) & 0xFFu);
            hash *= 0x100000001b3ull;
        }
    }
    size_t step = mip0_bytes / 1024;
    if (step < 64) step = 64;
    for (size_t off = 0; off < mip0_bytes; off += step) {
        size_t chunk = (mip0_bytes - off < 64) ? (mip0_bytes - off) : 64;
        for (size_t i = 0; i < chunk; i++) {
            hash ^= data[off + i];
            hash *= 0x100000001b3ull;
        }
    }
    return hash;
}

static void decode_rgb565(uint16_t c, uint8_t *r, uint8_t *g, uint8_t *b) {
    *r = (uint8_t)(((c >> 11) & 31) * 255 / 31);
    *g = (uint8_t)(((c >> 5) & 63) * 255 / 63);
    *b = (uint8_t)((c & 31) * 255 / 31);
}

static void decode_dxt5_premul(const uint8_t *src, uint8_t *rgba, uint32_t w, uint32_t h) {
    uint32_t bw = (w + 3) / 4, bh = (h + 3) / 4;
    const uint8_t *p = src;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            uint8_t a_vals[8];
            a_vals[0] = p[0]; a_vals[1] = p[1];
            if (a_vals[0] > a_vals[1]) {
                for (int i = 1; i <= 6; i++) a_vals[1+i] = (uint8_t)(((7-i)*a_vals[0] + i*a_vals[1]) / 7);
            } else {
                for (int i = 1; i <= 4; i++) a_vals[1+i] = (uint8_t)(((5-i)*a_vals[0] + i*a_vals[1]) / 5);
                a_vals[6] = 0; a_vals[7] = 255;
            }
            uint64_t a_bits = 0;
            for (int i = 0; i < 6; i++) a_bits |= ((uint64_t)p[2+i]) << (8*i);
            p += 8;
            uint16_t c0 = p[0] | (p[1] << 8), c1 = p[2] | (p[3] << 8);
            uint32_t cbits = p[4] | (p[5] << 8) | (p[6] << 16) | (p[7] << 24);
            p += 8;
            uint8_t col[4][3];
            decode_rgb565(c0, &col[0][0], &col[0][1], &col[0][2]);
            decode_rgb565(c1, &col[1][0], &col[1][1], &col[1][2]);
            for (int k = 0; k < 3; k++) {
                col[2][k] = (uint8_t)((2*col[0][k] + col[1][k]) / 3);
                col[3][k] = (uint8_t)((col[0][k] + 2*col[1][k]) / 3);
            }
            for (int py = 0; py < 4; py++) {
                for (int px = 0; px < 4; px++) {
                    uint32_t x = bx*4 + px, y = by*4 + py;
                    if (x >= w || y >= h) continue;
                    int idx = py*4 + px;
                    int ci = (cbits >> (2*idx)) & 3;
                    uint8_t a = a_vals[(a_bits >> (3*idx)) & 7];
                    uint8_t *dst = rgba + (y * w + x) * 4;
                    /* Premultiply for CGBitmapContext */
                    dst[0] = (uint8_t)((col[ci][0] * a + 127) / 255);
                    dst[1] = (uint8_t)((col[ci][1] * a + 127) / 255);
                    dst[2] = (uint8_t)((col[ci][2] * a + 127) / 255);
                    dst[3] = a;
                }
            }
        }
    }
}

/* Note: CGContext has origin at bottom-left, while DDS/PNG coords have origin at top-left!
 * We flip the CGContext CTM vertically (y -> H - y) so all drawing uses exact top-left PNG coords! */
static void clear_rect_tl(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h) {
    CGContextClearRect(ctx, CGRectMake(x - 3, y - 3, w + 6, h + 6));
}

static void draw_centered_text(CGContextRef ctx, const char *txt, CGFloat cx, CGFloat cy,
                               CGFloat font_size, CGFloat r, CGFloat g, CGFloat b) {
    CGContextSaveGState(ctx);
    /* CoreText expects upright Y-up text matrix, so flip locally around (cx, cy) */
    CGContextTranslateCTM(ctx, cx, cy);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    NSFont *font = [NSFont systemFontOfSize:font_size weight:NSFontWeightHeavy];
    NSColor *color = [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];
    NSDictionary *attrs = @{
        (id)kCTFontAttributeName: font,
        (id)kCTForegroundColorAttributeName: (__bridge id)color.CGColor,
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:[NSString stringWithUTF8String:txt] attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    CGRect bounds = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
    CGContextSetTextPosition(ctx, -bounds.size.width * 0.5 - bounds.origin.x, -bounds.size.height * 0.5 - bounds.origin.y);
    CTLineDraw(line, ctx);
    CFRelease(line);
    CGContextRestoreGState(ctx);
}

static void draw_ps5_face_button(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, int kind) {
    /* kind: 0=Cross(A), 1=Circle(B), 2=Square(X), 3=Triangle(Y) */
    clear_rect_tl(ctx, x, y, w, h);
    CGFloat cx = x + w * 0.5, cy = y + h * 0.5;
    CGFloat rad = (w < h ? w : h) * 0.46;

    CGContextSaveGState(ctx);
    /* Soft outer shadow + glossy dark DualSense cap */
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[] = {
        0.24, 0.26, 0.31, 1.0,
        0.10, 0.11, 0.14, 1.0,
        0.04, 0.05, 0.07, 1.0
    };
    CGFloat locs[] = { 0.0, 0.65, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
    CGContextAddArc(ctx, cx, cy, rad, 0, M_PI * 2.0, 0);
    CGContextClip(ctx);
    CGContextDrawRadialGradient(ctx, grad, CGPointMake(cx, cy - rad * 0.35), rad * 0.05,
                                CGPointMake(cx, cy), rad, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(grad);
    CGContextRestoreGState(ctx);

    /* Metallic silver-slate outer rim */
    CGContextSaveGState(ctx);
    CGContextSetLineWidth(ctx, 4.5);
    CGContextSetRGBStrokeColor(ctx, 0.78, 0.82, 0.88, 0.95);
    CGContextAddArc(ctx, cx, cy, rad - 2.0, 0, M_PI * 2.0, 0);
    CGContextStrokePath(ctx);

    /* Crisp inner PlayStation symbol */
    CGFloat sr = rad * 0.46;
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineWidth(ctx, 9.5);
    if (kind == 0) {
        /* Cross (PlayStation Blue) */
        CGContextSetRGBStrokeColor(ctx, 0.42, 0.72, 1.00, 1.0);
        CGContextMoveToPoint(ctx, cx - sr, cy - sr);
        CGContextAddLineToPoint(ctx, cx + sr, cy + sr);
        CGContextMoveToPoint(ctx, cx + sr, cy - sr);
        CGContextAddLineToPoint(ctx, cx - sr, cy + sr);
        CGContextStrokePath(ctx);
    } else if (kind == 1) {
        /* Circle (PlayStation Coral Red) */
        CGContextSetRGBStrokeColor(ctx, 1.00, 0.42, 0.42, 1.0);
        CGContextAddArc(ctx, cx, cy, sr * 1.04, 0, M_PI * 2.0, 0);
        CGContextStrokePath(ctx);
    } else if (kind == 2) {
        /* Square (PlayStation Pink) */
        CGContextSetRGBStrokeColor(ctx, 0.94, 0.54, 0.86, 1.0);
        CGContextStrokeRect(ctx, CGRectMake(cx - sr * 0.92, cy - sr * 0.92, sr * 1.84, sr * 1.84));
    } else {
        /* Triangle (PlayStation Mint Teal) */
        CGContextSetRGBStrokeColor(ctx, 0.30, 0.92, 0.68, 1.0);
        CGContextMoveToPoint(ctx, cx, cy - sr * 1.06);
        CGContextAddLineToPoint(ctx, cx + sr * 1.04, cy + sr * 0.82);
        CGContextAddLineToPoint(ctx, cx - sr * 1.04, cy + sr * 0.82);
        CGContextClosePath(ctx);
        CGContextStrokePath(ctx);
    }
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);
}

static void draw_rounded_pill(CGContextRef ctx, CGRect r, CGFloat cr, int red_accent) {
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddRoundedRect(path, NULL, r, cr, cr);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextClip(ctx);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps_dark[] = { 0.25, 0.27, 0.32, 1.0,  0.07, 0.08, 0.11, 1.0 };
    CGFloat comps_red[]  = { 0.92, 0.20, 0.22, 1.0,  0.55, 0.05, 0.08, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, red_accent ? comps_red : comps_dark, NULL, 2);
    CGContextDrawLinearGradient(ctx, grad, CGPointMake(r.origin.x, r.origin.y),
                                CGPointMake(r.origin.x, r.origin.y + r.size.height), 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextSetLineWidth(ctx, 4.0);
    if (red_accent) CGContextSetRGBStrokeColor(ctx, 1.0, 0.82, 0.82, 1.0);
    else            CGContextSetRGBStrokeColor(ctx, 0.82, 0.85, 0.90, 0.95);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

static void draw_ps5_shoulder(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, const char *label) {
    clear_rect_tl(ctx, x, y, w, h);
    CGRect r = CGRectMake(x + 4, y + 6, w - 8, h - 12);
    draw_rounded_pill(ctx, r, 22.0, 0);
    draw_centered_text(ctx, label, x + w * 0.5, y + h * 0.5, 42.0, 0.96, 0.98, 1.0);
}

static void draw_ps5_trigger(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, const char *label, int red_burst) {
    clear_rect_tl(ctx, x, y, w, h);
    CGRect r = CGRectMake(x + 6, y + 6, w - 12, h - 12);
    draw_rounded_pill(ctx, r, 24.0, red_burst);
    draw_centered_text(ctx, label, x + w * 0.5, y + h * 0.5 + 4, 44.0, 1.0, 1.0, 1.0);
}

static void draw_ps5_stick(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, const char *label, int mode) {
    /* mode: 0=plain L/R, 1=click L3/R3 (down arrow), 2=rotate L */
    clear_rect_tl(ctx, x, y, w, h);
    CGFloat cx = x + w * 0.5, cy = y + h * 0.52;
    CGFloat rad = (w < h ? w : h) * 0.42;
    if (mode == 1) { cy = y + h * 0.58; rad = (w < h ? w : h) * 0.36; }

    /* DualSense stick base + inner concave ring */
    CGContextSaveGState(ctx);
    CGContextSetRGBFillColor(ctx, 0.12, 0.13, 0.17, 1.0);
    CGContextAddArc(ctx, cx, cy, rad, 0, M_PI * 2.0, 0);
    CGContextFillPath(ctx);
    CGContextSetLineWidth(ctx, 5.0);
    CGContextSetRGBStrokeColor(ctx, 0.80, 0.84, 0.90, 0.95);
    CGContextAddArc(ctx, cx, cy, rad - 2.0, 0, M_PI * 2.0, 0);
    CGContextStrokePath(ctx);
    CGContextSetLineWidth(ctx, 2.0);
    CGContextSetRGBStrokeColor(ctx, 0.45, 0.49, 0.55, 0.8);
    CGContextAddArc(ctx, cx, cy, rad * 0.78, 0, M_PI * 2.0, 0);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    if (mode == 1) {
        /* Downward press arrow above stick */
        CGContextSaveGState(ctx);
        CGContextSetRGBFillColor(ctx, 0.95, 0.97, 1.0, 1.0);
        CGContextMoveToPoint(ctx, cx - 14, y + 8);
        CGContextAddLineToPoint(ctx, cx + 14, y + 8);
        CGContextAddLineToPoint(ctx, cx, y + 24);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);
    } else if (mode == 2) {
        /* Circular rotation indicator arc */
        CGContextSaveGState(ctx);
        CGContextSetLineWidth(ctx, 4.0);
        CGContextSetRGBStrokeColor(ctx, 0.42, 0.85, 1.0, 0.95);
        CGContextAddArc(ctx, cx, cy, rad + 6.0, -M_PI * 0.85, -M_PI * 0.15, 0);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    }
    draw_centered_text(ctx, label, cx, cy, mode == 1 ? 34.0 : 42.0, 0.96, 0.98, 1.0);
}

static void draw_ps5_menu_btn(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, const char *label, int is_options) {
    clear_rect_tl(ctx, x, y, w, h);
    CGRect r = CGRectMake(x + 4, y + 10, w - 8, h - 20);
    draw_rounded_pill(ctx, r, 16.0, 0);
    if (is_options) {
        /* Three clean PS5 Options bars + tiny label */
        CGFloat cx = x + w * 0.5, cy = y + h * 0.36;
        CGContextSaveGState(ctx);
        CGContextSetLineWidth(ctx, 3.5);
        CGContextSetRGBStrokeColor(ctx, 0.95, 0.97, 1.0, 1.0);
        for (int i = -1; i <= 1; i++) {
            CGContextMoveToPoint(ctx, cx - 18, cy + i * 7);
            CGContextAddLineToPoint(ctx, cx + 18, cy + i * 7);
        }
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
        draw_centered_text(ctx, label, x + w * 0.5, y + h * 0.72, 16.0, 0.92, 0.95, 1.0);
    } else {
        /* DualSense Touchpad / Create icon */
        CGContextSaveGState(ctx);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextSetRGBStrokeColor(ctx, 0.95, 0.97, 1.0, 1.0);
        CGContextStrokeRect(ctx, CGRectMake(x + w * 0.5 - 20, y + h * 0.24, 40, 22));
        CGContextRestoreGState(ctx);
        draw_centered_text(ctx, label, x + w * 0.5, y + h * 0.72, 16.0, 0.92, 0.95, 1.0);
    }
}

static void save_cg_png(CGContextRef ctx, const char *path) {
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL);
    CGImageDestinationFinalize(dst);
    CFRelease(dst);
    CGImageRelease(img);
}

static int process_atlas(const char *dds_path, int is_core6, const char *out_dir) {
    FILE *f = fopen(dds_path, "rb");
    if (!f) { fprintf(stderr, "Cannot open %s\n", dds_path); return 1; }
    fseek(f, 0, SEEK_END); size_t sz = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *buf = malloc(sz); fread(buf, 1, sz, f); fclose(f);

    uint32_t h = *(uint32_t *)(buf + 12), w = *(uint32_t *)(buf + 16);
    size_t mip0_bytes = (size_t)((w + 3) / 4) * ((h + 3) / 4) * 16;
    if (mip0_bytes > sz - 128) mip0_bytes = sz - 128;
    uint64_t hash = bayo_hash_tex_mip0(buf + 128, mip0_bytes, w, h);

    uint8_t *rgba = calloc(w * h, 4);
    decode_dxt5_premul(buf + 128, rgba, w, h);
    free(buf);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, w, h, 8, w * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    /* Flip Y so drawing coordinates match exact top-left PNG pixel coordinates! */
    CGContextTranslateCTM(ctx, 0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    if (is_core6) {
        /* Exact measured bounding boxes in core_6 (2048x2048): */
        /* Face buttons: A->Cross, B->Circle, X->Square, Y->Triangle */
        draw_ps5_face_button(ctx, 266,  553, 124, 127, 0); /* A -> Cross */
        draw_ps5_face_button(ctx, 1285, 278, 123, 127, 1); /* B -> Circle */
        draw_ps5_face_button(ctx, 1153, 281, 123, 129, 2); /* X -> Square */
        draw_ps5_face_button(ctx, 1547, 281, 125, 129, 3); /* Y -> Triangle */
        /* Shoulders: LB->L1, RB->R1 */
        draw_ps5_shoulder(ctx, 844,  396, 126, 84, "L1");
        draw_ps5_shoulder(ctx, 1550, 568, 126, 84, "L1");
        draw_ps5_shoulder(ctx, 398,  444, 123, 84, "R1");
        draw_ps5_shoulder(ctx, 1020, 436, 123, 84, "R1");
        /* Triggers: LT->L2, RT->R2 (plus red Witch Time burst RT->R2) */
        draw_ps5_trigger(ctx, 1689, 283, 102, 121, "L2", 0);
        draw_ps5_trigger(ctx, 1689, 547, 102, 121, "L2", 0);
        draw_ps5_trigger(ctx, 1820, 283, 108, 121, "R2", 0);
        draw_ps5_trigger(ctx, 538,  423, 108, 121, "R2", 0);
        draw_ps5_trigger(ctx, 1813, 547, 121, 121, "R2", 1);
        /* Analog Sticks: LS->L, RS->R, LS-Click->L3, RS-Click->R3, LS-Rotate->L */
        draw_ps5_stick(ctx, 661,  425, 125, 119, "L",  0);
        draw_ps5_stick(ctx, 1415, 417, 125, 119, "L",  0);
        draw_ps5_stick(ctx, 1019, 285, 125, 119, "R",  0);
        draw_ps5_stick(ctx, 1283, 549, 125, 119, "R",  0);
        draw_ps5_stick(ctx, 1283, 417, 125, 117, "L3", 1);
        draw_ps5_stick(ctx, 1151, 417, 125, 117, "R3", 1);
        draw_ps5_stick(ctx, 1415, 549, 125, 117, "R3", 1);
        draw_ps5_stick(ctx, 841,  505, 125, 121, "L",  2);
    } else {
        /* core_5 (2048x2048): BACK -> PAD/CREATE, START -> OPTIONS */
        draw_ps5_menu_btn(ctx, 1921, 403,  119, 81, "TOUCH",   0);
        draw_ps5_menu_btn(ctx, 1918, 1847, 122, 81, "OPTIONS", 1);
    }

    char out_path[1024];
    snprintf(out_path, sizeof(out_path), "%s/%016llx.png", out_dir, (unsigned long long)hash);
    save_cg_png(ctx, out_path);
    printf("[gen_ps5_icons] Generated %s (%ux%u, hash=%016llx)\n",
           out_path, w, h, (unsigned long long)hash);

    /* Also save a cropped preview of the core_6 button strip to /tmp/ps5_buttons_preview.png */
    if (is_core6) {
        CGImageRef full = CGBitmapContextCreateImage(ctx);
        CGImageRef crop = CGImageCreateWithImageInRect(full, CGRectMake(0, 260, 2048, 490));
        NSURL *purl = [NSURL fileURLWithPath:@"/tmp/ps5_buttons_preview.png"];
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)purl, CFSTR("public.png"), 1, NULL);
        CGImageDestinationAddImage(dst, crop, NULL);
        CGImageDestinationFinalize(dst);
        CFRelease(dst); CGImageRelease(crop); CGImageRelease(full);
    }

    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    free(rgba);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 4) {
            fprintf(stderr, "Usage: %s <core_6.dds> <core_5.dds> <out_ps5_dir>\n", argv[0]);
            return 1;
        }
        mkdir("assets", 0755);
        mkdir("assets/icons", 0755);
        mkdir(argv[3], 0755);
        int rc = 0;
        rc |= process_atlas(argv[1], 1, argv[3]);
        rc |= process_atlas(argv[2], 0, argv[3]);
        return rc;
    }
}
