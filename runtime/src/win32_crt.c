/* win32_crt.c - MSVCR100.dll (148), MSVCP100.dll (38), WS2_32.dll (29),
 * WLDAP32.dll (16), CRYPT32.dll (1), OLEPRO32.DLL (1).
 * Careful 32-bit guest ABI <-> 64-bit native macOS libc/libm bridge.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <math.h>
#include <errno.h>
#include <time.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <fnmatch.h>
#include <pthread.h>
#include <sys/stat.h>
#include "bayo_rt.h"
#include "bayo_fixes.h"

extern u32 bayo_spawn_guest_thread(u32 entry_va, u32 param, int suspended, u32 *out_tid);

/* ============================================================================
 * 1. Guest FILE* Table (32-bit guest _iobuf structs <-> host FILE*)
 * ============================================================================ */
#define MAX_GFILE 256
#define GFILE_SZ  32u /* MSVC 2010 sizeof(FILE) = 32 */

static FILE *g_files[MAX_GFILE];
static u32   g_iob_base = 0; /* guest array of GFILE_SZ * MAX_GFILE */
static pthread_mutex_t g_file_mtx = PTHREAD_MUTEX_INITIALIZER;

static void ensure_iob(void) {
    if (g_iob_base) return;
    pthread_mutex_lock(&g_file_mtx);
    if (!g_iob_base) {
        g_iob_base = bayo_alloc_com(GFILE_SZ * MAX_GFILE);
        g_files[0] = stdin;
        g_files[1] = stdout;
        g_files[2] = stderr;
    }
    pthread_mutex_unlock(&g_file_mtx);
}

static u32 alloc_gfile(FILE *fp) {
    ensure_iob();
    pthread_mutex_lock(&g_file_mtx);
    for (int i = 3; i < MAX_GFILE; i++) {
        if (!g_files[i]) {
            g_files[i] = fp;
            pthread_mutex_unlock(&g_file_mtx);
            return g_iob_base + (u32)i * GFILE_SZ;
        }
    }
    pthread_mutex_unlock(&g_file_mtx);
    return 0;
}

static FILE *get_gfile(u32 va) {
    ensure_iob();
    if (va < g_iob_base || va >= g_iob_base + GFILE_SZ * MAX_GFILE) return NULL;
    int idx = (int)((va - g_iob_base) / GFILE_SZ);
    return g_files[idx];
}

static void free_gfile(u32 va) {
    ensure_iob();
    if (va < g_iob_base || va >= g_iob_base + GFILE_SZ * MAX_GFILE) return;
    int idx = (int)((va - g_iob_base) / GFILE_SZ);
    if (idx >= 3) {
        pthread_mutex_lock(&g_file_mtx);
        g_files[idx] = NULL;
        pthread_mutex_unlock(&g_file_mtx);
    }
}

/* ============================================================================
 * 2. 32-bit Guest printf / vsprintf / vswprintf / sscanf Engine
 *    Reads arguments directly from a 32-bit guest stack / va_list!
 * ============================================================================ */
static int guest_vsnprintf(char *out, size_t cap, const char *fmt, u32 va_addr) {
    if (!fmt) { if (out && cap) out[0] = '\0'; return 0; }
    size_t pos = 0;
    u32 ap = va_addr;
    const char *p = fmt;

    while (*p) {
        if (*p != '%') {
            if (out && pos + 1 < cap) out[pos] = *p;
            pos++; p++;
            continue;
        }
        const char *spec_start = p++;
        if (*p == '%') {
            if (out && pos + 1 < cap) out[pos] = '%';
            pos++; p++;
            continue;
        }
        /* Parse flags */
        while (*p && strchr("-+ #0", *p)) p++;
        /* Width */
        int dyn_w = 0, w_val = 0;
        if (*p == '*') { dyn_w = 1; w_val = (int)M32(ap); ap += 4; p++; }
        else { while (isdigit((unsigned char)*p)) p++; }
        /* Precision */
        int dyn_p = 0, p_val = 0;
        if (*p == '.') {
            p++;
            if (*p == '*') { dyn_p = 1; p_val = (int)M32(ap); ap += 4; p++; }
            else { while (isdigit((unsigned char)*p)) p++; }
        }
        /* Length modifier */
        int is_64 = 0, is_long = 0, is_short = 0;
        if (p[0] == 'I' && p[1] == '6' && p[2] == '4') { is_64 = 1; p += 3; }
        else if (p[0] == 'l' && p[1] == 'l') { is_64 = 1; p += 2; }
        else if (*p == 'l') { is_long = 1; p++; }
        else if (*p == 'h') { is_short = 1; p++; if (*p == 'h') p++; }
        else if (*p == 'z' || *p == 't') { p++; }

        char conv = *p ? *p++ : '\0';
        /* Rebuild clean C format spec for host snprintf */
        char subfmt[64];
        size_t sl = (size_t)(p - spec_start);
        if (sl >= sizeof(subfmt) - 4) sl = sizeof(subfmt) - 4;
        /* Rewrite %I64 -> %ll and strip dynamic '*' */
        char *sf = subfmt;
        *sf++ = '%';
        for (const char *q = spec_start + 1; q < p - 1; q++) {
            if (*q == '*') continue;
            if (q[0] == 'I' && q[1] == '6' && q[2] == '4') { *sf++ = 'l'; *sf++ = 'l'; q += 2; continue; }
            if (dyn_w && *q == '.') { sf += sprintf(sf, "%d", w_val); dyn_w = 0; }
            *sf++ = *q;
        }
        if (dyn_w) { sf = subfmt + 1; sf += sprintf(sf, "%d", w_val); }
        (void)dyn_p; (void)p_val; (void)is_long; (void)is_short;
        *sf++ = conv;
        *sf = '\0';

        char tmp[512];
        int n = 0;
        switch (conv) {
        case 'd': case 'i':
            if (is_64) { s64 v = (s64)M64(ap); ap += 8; n = snprintf(tmp, sizeof(tmp), "%lld", (long long)v); }
            else { s32 v = (s32)M32(ap); ap += 4; n = snprintf(tmp, sizeof(tmp), subfmt, v); }
            break;
        case 'u': case 'x': case 'X': case 'o':
            if (is_64) { u64 v = M64(ap); ap += 8; n = snprintf(tmp, sizeof(tmp), conv == 'u' ? "%llu" : (conv == 'X' ? "%llX" : "%llx"), (unsigned long long)v); }
            else { u32 v = M32(ap); ap += 4; n = snprintf(tmp, sizeof(tmp), subfmt, v); }
            break;
        case 'p': {
            u32 v = M32(ap); ap += 4;
            n = snprintf(tmp, sizeof(tmp), "%08X", v);
            break;
        }
        case 'c': {
            int v = (int)M32(ap); ap += 4;
            n = snprintf(tmp, sizeof(tmp), "%c", v);
            break;
        }
        case 's': {
            u32 sva = M32(ap); ap += 4;
            const char *s = sva ? gstr(sva) : "(null)";
            n = snprintf(tmp, sizeof(tmp), subfmt, s);
            break;
        }
        case 'f': case 'F': case 'e': case 'E': case 'g': case 'G': {
            double v = MF64(ap); ap += 8;
            n = snprintf(tmp, sizeof(tmp), subfmt, v);
            break;
        }
        default:
            tmp[0] = conv; tmp[1] = '\0'; n = 1;
            break;
        }
        for (int i = 0; i < n; i++) {
            if (out && pos + 1 < cap) out[pos] = tmp[i];
            pos++;
        }
    }
    if (out && cap) out[pos < cap ? pos : cap - 1] = '\0';
    return (int)pos;
}

/* ============================================================================
 * 3. CRT Startup, Globals, Memory, Strings, Math, Stdio, Threads
 * ============================================================================ */
static u32 g_commode_va = 0, g_fmode_va = 0, g_acmdln_va = 0;
static u32 g_errno_va = 0, g_sys_nerr_va = 0;
static u32 g_atexit_fns[256];
static int g_atexit_cnt = 0;

static void ensure_crt_globals(void) {
    if (g_commode_va) return;
    g_commode_va  = bayo_alloc_com(16);
    g_fmode_va    = bayo_alloc_com(16);
    g_acmdln_va   = bayo_alloc_com(16);
    g_errno_va    = bayo_alloc_com(16);
    g_sys_nerr_va = bayo_alloc_com(16);
    M32(g_acmdln_va) = bayo_strdup("Bayonetta.exe");
    M32(g_sys_nerr_va) = 43u;
}

/* Note: data imports (_acmdln, _commode, _fmode, __sys_nerr) are actually read as
 * IAT pointer values (pointers to variables in MSVCR100.dll), NOT called!
 * We patch their IAT slots directly after PE load, AND provide fallback functions. */
static void crt_nop0(XCtx *c) { ret_cdecl(c, 0); }
static void crt_ret1(XCtx *c) { ret_cdecl(c, 1); }

static void crt_getmainargs(XCtx *c) {
    u32 pargc = g_arg(c, 0), pargv = g_arg(c, 1), penv = g_arg(c, 2);
    u32 argv_arr = bayo_alloc_com(16);
    u32 env_arr  = bayo_alloc_com(16);
    M32(argv_arr + 0) = bayo_strdup("Bayonetta.exe");
    M32(argv_arr + 4) = 0;
    M32(env_arr + 0)  = 0;
    if (pargc) M32(pargc) = 1u;
    if (pargv) M32(pargv) = argv_arr;
    if (penv)  M32(penv)  = env_arr;
    ret_cdecl(c, 0);
}

static void crt_initterm(XCtx *c) {
    u32 pfbegin = g_arg(c, 0), pfend = g_arg(c, 1);
    for (u32 p = pfbegin; p < pfend; p += 4) {
        u32 fn = M32(p);
        if (fn) bayo_call_guest_cdecl(c, fn, 0, NULL);
    }
    ret_cdecl(c, 0);
}
static void crt_initterm_e(XCtx *c) {
    u32 pfbegin = g_arg(c, 0), pfend = g_arg(c, 1);
    for (u32 p = pfbegin; p < pfend; p += 4) {
        u32 fn = M32(p);
        if (fn) {
            u32 r = bayo_call_guest_cdecl(c, fn, 0, NULL);
            if (r != 0) { ret_cdecl(c, r); return; }
        }
    }
    ret_cdecl(c, 0);
}
static void crt_onexit(XCtx *c) {
    u32 fn = g_arg(c, 0);
    if (g_atexit_cnt < 256) g_atexit_fns[g_atexit_cnt++] = fn;
    ret_cdecl(c, fn);
}
static void crt_exit(XCtx *c) { exit((int)g_arg(c, 0)); }
static void crt_cexit(XCtx *c) { ret_cdecl(c, 0); }
static void crt_errno(XCtx *c) { ensure_crt_globals(); M32(g_errno_va) = (u32)errno; ret_cdecl(c, g_errno_va); }
static void crt_iob_func(XCtx *c) { ensure_iob(); ret_cdecl(c, g_iob_base); }

/* Heap */
static void crt_malloc(XCtx *c)  { ret_cdecl(c, bayo_malloc(g_arg(c, 0))); }
static void crt_calloc(XCtx *c)  { ret_cdecl(c, bayo_calloc(g_arg(c, 0), g_arg(c, 1))); }
static void crt_realloc(XCtx *c) { ret_cdecl(c, bayo_realloc(g_arg(c, 0), g_arg(c, 1))); }
static void crt_free(XCtx *c)    { bayo_free(g_arg(c, 0)); ret_cdecl(c, 0); }
static void crt_strdup(XCtx *c)  { ret_cdecl(c, bayo_strdup(gstr(g_arg(c, 0)))); }

/* Memory & String ops */
static void crt_memcpy(XCtx *c) {
    u32 d = g_arg(c, 0), s = g_arg(c, 1), n = g_arg(c, 2);
    if (d && s && n) memcpy(gptr(d), gptr(s), n);
    ret_cdecl(c, d);
}
static void crt_memcpy_s(XCtx *c) {
    u32 d = g_arg(c, 0), dsz = g_arg(c, 1), s = g_arg(c, 2), n = g_arg(c, 3);
    if (!d || !s || n > dsz) { ret_cdecl(c, 22); return; }
    if (n) memcpy(gptr(d), gptr(s), n);
    ret_cdecl(c, 0);
}
static void crt_memmove(XCtx *c) {
    u32 d = g_arg(c, 0), s = g_arg(c, 1), n = g_arg(c, 2);
    if (d && s && n) memmove(gptr(d), gptr(s), n);
    ret_cdecl(c, d);
}
static void crt_memset(XCtx *c) {
    u32 d = g_arg(c, 0), v = g_arg(c, 1), n = g_arg(c, 2);
    if (d && n) memset(gptr(d), (int)v, n);
    ret_cdecl(c, d);
}
static void crt_memcmp(XCtx *c) {
    ret_cdecl(c, (u32)memcmp(gptr(g_arg(c, 0)), gptr(g_arg(c, 1)), g_arg(c, 2)));
}
static void crt_memchr(XCtx *c) {
    u32 b = g_arg(c, 0), ch = g_arg(c, 1), n = g_arg(c, 2);
    void *r = memchr(gptr(b), (int)ch, n);
    ret_cdecl(c, r ? (u32)((u8 *)r - xrc_mem) : 0u);
}
static void crt_strlen(XCtx *c) { const char *s = gstr(g_arg(c, 0)); ret_cdecl(c, s ? (u32)strlen(s) : 0u); }
static void crt_strcmp(XCtx *c) { ret_cdecl(c, (u32)strcmp(gstr(g_arg(c, 0)), gstr(g_arg(c, 1)))); }
static void crt_strncmp(XCtx *c) { ret_cdecl(c, (u32)strncmp(gstr(g_arg(c, 0)), gstr(g_arg(c, 1)), g_arg(c, 2))); }
static void crt_stricmp(XCtx *c) { ret_cdecl(c, (u32)strcasecmp(gstr(g_arg(c, 0)), gstr(g_arg(c, 1)))); }
static void crt_strnicmp(XCtx *c) { ret_cdecl(c, (u32)strncasecmp(gstr(g_arg(c, 0)), gstr(g_arg(c, 1)), g_arg(c, 2))); }
static void crt_strcpy_s(XCtx *c) {
    u32 d = g_arg(c, 0), sz = g_arg(c, 1), s = g_arg(c, 2);
    if (!d || !s || !sz) { ret_cdecl(c, 22); return; }
    strncpy((char *)gptr(d), gstr(s), sz - 1);
    M8(d + sz - 1) = 0;
    ret_cdecl(c, 0);
}
static void crt_strncpy(XCtx *c) {
    u32 d = g_arg(c, 0), s = g_arg(c, 1), n = g_arg(c, 2);
    strncpy((char *)gptr(d), gstr(s), n);
    ret_cdecl(c, d);
}
static void crt_strncpy_s(XCtx *c) {
    u32 d = g_arg(c, 0), dsz = g_arg(c, 1), s = g_arg(c, 2), cnt = g_arg(c, 3);
    if (!d || !s || !dsz) { ret_cdecl(c, 22); return; }
    u32 n = (cnt == 0xFFFFFFFFu || cnt >= dsz) ? (dsz - 1) : cnt;
    strncpy((char *)gptr(d), gstr(s), n);
    M8(d + n) = 0;
    ret_cdecl(c, 0);
}
static void crt_strcat_s(XCtx *c) {
    u32 d = g_arg(c, 0), dsz = g_arg(c, 1), s = g_arg(c, 2);
    if (!d || !s || !dsz) { ret_cdecl(c, 22); return; }
    char *dst = (char *)gptr(d);
    size_t cur = strlen(dst);
    if (cur < dsz) strncat(dst, gstr(s), dsz - cur - 1);
    ret_cdecl(c, 0);
}
static void crt_strncat_s(XCtx *c) {
    u32 d = g_arg(c, 0), dsz = g_arg(c, 1), s = g_arg(c, 2), cnt = g_arg(c, 3);
    if (!d || !s || !dsz) { ret_cdecl(c, 22); return; }
    char *dst = (char *)gptr(d);
    size_t cur = strlen(dst);
    size_t rem = cur < dsz ? dsz - cur - 1 : 0;
    if (cnt != 0xFFFFFFFFu && cnt < rem) rem = cnt;
    strncat(dst, gstr(s), rem);
    ret_cdecl(c, 0);
}
static void crt_strchr(XCtx *c) {
    const char *s = gstr(g_arg(c, 0));
    const char *r = s ? strchr(s, (int)g_arg(c, 1)) : NULL;
    ret_cdecl(c, r ? (u32)((const u8 *)r - xrc_mem) : 0u);
}
static void crt_strrchr(XCtx *c) {
    const char *s = gstr(g_arg(c, 0));
    const char *r = s ? strrchr(s, (int)g_arg(c, 1)) : NULL;
    ret_cdecl(c, r ? (u32)((const u8 *)r - xrc_mem) : 0u);
}
static void crt_strstr(XCtx *c) {
    const char *s = gstr(g_arg(c, 0)), *n = gstr(g_arg(c, 1));
    const char *r = (s && n) ? strstr(s, n) : NULL;
    ret_cdecl(c, r ? (u32)((const u8 *)r - xrc_mem) : 0u);
}
static void crt_strpbrk(XCtx *c) {
    const char *s = gstr(g_arg(c, 0)), *a = gstr(g_arg(c, 1));
    const char *r = (s && a) ? strpbrk(s, a) : NULL;
    ret_cdecl(c, r ? (u32)((const u8 *)r - xrc_mem) : 0u);
}
static void crt_strtok(XCtx *c) {
    u32 sva = g_arg(c, 0);
    const char *delim = gstr(g_arg(c, 1));
    char *r = strtok(sva ? (char *)gptr(sva) : NULL, delim);
    ret_cdecl(c, r ? (u32)((u8 *)r - xrc_mem) : 0u);
}
static void crt_strlwr_s(XCtx *c) {
    char *s = (char *)gptr(g_arg(c, 0));
    if (s) for (; *s; s++) *s = (char)tolower((unsigned char)*s);
    ret_cdecl(c, 0);
}
static void crt_mbsnbcpy(XCtx *c) {
    u32 d = g_arg(c, 0), s = g_arg(c, 1), n = g_arg(c, 2);
    strncpy((char *)gptr(d), gstr(s), n);
    ret_cdecl(c, d);
}
static void crt_wcscpy_s(XCtx *c) {
    u16 *d = (u16 *)gptr(g_arg(c, 0));
    u32 sz = g_arg(c, 1);
    const u16 *s = (const u16 *)gptr(g_arg(c, 2));
    if (d && s && sz) {
        u32 i = 0;
        for (; i + 1 < sz && s[i]; i++) d[i] = s[i];
        d[i] = 0;
    }
    ret_cdecl(c, 0);
}
static void crt_wcstombs(XCtx *c) {
    char *d = (char *)gptr(g_arg(c, 0));
    const u16 *s = (const u16 *)gptr(g_arg(c, 1));
    u32 n = g_arg(c, 2);
    u32 i = 0;
    if (s) {
        while (s[i] && (!d || i < n)) {
            if (d) d[i] = (char)(s[i] & 0x7F);
            i++;
        }
        if (d && i < n) d[i] = '\0';
    }
    ret_cdecl(c, i);
}
static void crt_splitpath_s(XCtx *c) {
    const char *path = gstr(g_arg(c, 0));
    u32 drv = g_arg(c, 1), drvn = g_arg(c, 2);
    u32 dir = g_arg(c, 3), dirn = g_arg(c, 4);
    u32 fn  = g_arg(c, 5), fnn  = g_arg(c, 6);
    u32 ext = g_arg(c, 7), extn = g_arg(c, 8);
    if (drv && drvn) M8(drv) = 0;
    if (dir && dirn) M8(dir) = 0;
    if (fn  && fnn)  M8(fn)  = 0;
    if (ext && extn) M8(ext) = 0;
    if (path) {
        const char *p = path;
        if (isalpha((unsigned char)p[0]) && p[1] == ':') {
            if (drv && drvn > 2) { memcpy(gptr(drv), p, 2); M8(drv + 2) = 0; }
            p += 2;
        }
        const char *slash = NULL;
        for (const char *q = p; *q; q++) if (*q == '/' || *q == '\\') slash = q;
        const char *base = slash ? slash + 1 : p;
        if (slash && dir && dirn) {
            size_t dl = (size_t)(slash - p + 1);
            if (dl >= dirn) dl = dirn - 1;
            memcpy(gptr(dir), p, dl); M8(dir + (u32)dl) = 0;
        }
        const char *dot = strrchr(base, '.');
        size_t fl = dot ? (size_t)(dot - base) : strlen(base);
        if (fn && fnn) {
            if (fl >= fnn) fl = fnn - 1;
            memcpy(gptr(fn), base, fl); M8(fn + (u32)fl) = 0;
        }
        if (dot && ext && extn) {
            strncpy((char *)gptr(ext), dot, extn - 1); M8(ext + extn - 1) = 0;
        }
    }
    ret_cdecl(c, 0);
}

/* Formatting & Parsing */
static void crt_sprintf(XCtx *c) {
    char *dst = (char *)gptr(g_arg(c, 0));
    const char *fmt = gstr(g_arg(c, 1));
    int n = guest_vsnprintf(dst, 65536, fmt, c->esp + 12u);
    ret_cdecl(c, (u32)n);
}
static void crt_sprintf_s(XCtx *c) {
    char *dst = (char *)gptr(g_arg(c, 0));
    u32 sz = g_arg(c, 1);
    const char *fmt = gstr(g_arg(c, 2));
    int n = guest_vsnprintf(dst, sz, fmt, c->esp + 16u);
    ret_cdecl(c, (u32)n);
}
static void crt_vsprintf_s(XCtx *c) {
    char *dst = (char *)gptr(g_arg(c, 0));
    u32 sz = g_arg(c, 1);
    const char *fmt = gstr(g_arg(c, 2));
    u32 ap = g_arg(c, 3);
    int n = guest_vsnprintf(dst, sz, fmt, ap);
    ret_cdecl(c, (u32)n);
}
static void crt_vswprintf_s(XCtx *c) {
    u16 *dst = (u16 *)gptr(g_arg(c, 0));
    u32 sz = g_arg(c, 1);
    const u16 *wfmt = (const u16 *)gptr(g_arg(c, 2));
    u32 ap = g_arg(c, 3);
    char fmt[512], tmp[1024];
    int i = 0;
    if (wfmt) { while (wfmt[i] && i < 511) { fmt[i] = (char)(wfmt[i] & 0x7F); i++; } }
    fmt[i] = '\0';
    int n = guest_vsnprintf(tmp, sizeof(tmp), fmt, ap);
    if (dst && sz) {
        int m = n < (int)sz - 1 ? n : (int)sz - 1;
        for (int k = 0; k < m; k++) dst[k] = (u16)(u8)tmp[k];
        dst[m] = 0;
    }
    ret_cdecl(c, (u32)n);
}
static void crt_sscanf(XCtx *c) {
    /* Support common formats (%d, %u, %x, %f, %s, %c, %ld, %lld) up to 8 output ptrs */
    const char *s = gstr(g_arg(c, 0));
    const char *f = gstr(g_arg(c, 1));
    void *a[8];
    for (int i = 0; i < 8; i++) a[i] = gptr(g_arg(c, 2 + i));
    int r = sscanf(s ? s : "", f ? f : "", a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
    ret_cdecl(c, (u32)r);
}

/* Numbers & ctype */
static void crt_atoi(XCtx *c)     { const char *s = gstr(g_arg(c, 0)); ret_cdecl(c, s ? (u32)atoi(s) : 0u); }
static void crt_strtol(XCtx *c)   {
    const char *s = gstr(g_arg(c, 0)); u32 end_va = g_arg(c, 1); int base = (int)g_arg(c, 2);
    char *end = NULL; long v = strtol(s ? s : "", &end, base);
    if (end_va) M32(end_va) = end ? (u32)((u8 *)end - xrc_mem) : 0u;
    ret_cdecl(c, (u32)v);
}
static void crt_strtoul(XCtx *c)  {
    const char *s = gstr(g_arg(c, 0)); u32 end_va = g_arg(c, 1); int base = (int)g_arg(c, 2);
    char *end = NULL; unsigned long v = strtoul(s ? s : "", &end, base);
    if (end_va) M32(end_va) = end ? (u32)((u8 *)end - xrc_mem) : 0u;
    ret_cdecl(c, (u32)v);
}
static void crt_strtoi64(XCtx *c) {
    const char *s = gstr(g_arg(c, 0)); u32 end_va = g_arg(c, 1); int base = (int)g_arg(c, 2);
    char *end = NULL; long long v = strtoll(s ? s : "", &end, base);
    if (end_va) M32(end_va) = end ? (u32)((u8 *)end - xrc_mem) : 0u;
    c->edx = (u32)((u64)v >> 32);
    ret_cdecl(c, (u32)v);
}
static void crt_strtod(XCtx *c) {
    const char *s = gstr(g_arg(c, 0)); u32 end_va = g_arg(c, 1);
    char *end = NULL; double v = strtod(s ? s : "", &end);
    if (end_va) M32(end_va) = end ? (u32)((u8 *)end - xrc_mem) : 0u;
    ret_cdecl_f(c, v);
}
static void crt_tolower(XCtx *c) { ret_cdecl(c, (u32)tolower((int)g_arg(c, 0))); }
static void crt_isalpha(XCtx *c) { ret_cdecl(c, (u32)isalpha((int)g_arg(c, 0))); }
static void crt_isdigit(XCtx *c) { ret_cdecl(c, (u32)isdigit((int)g_arg(c, 0))); }
static void crt_isalnum(XCtx *c) { ret_cdecl(c, (u32)isalnum((int)g_arg(c, 0))); }
static void crt_isupper(XCtx *c) { ret_cdecl(c, (u32)isupper((int)g_arg(c, 0))); }
static void crt_islower(XCtx *c) { ret_cdecl(c, (u32)islower((int)g_arg(c, 0))); }
static void crt_isprint(XCtx *c) { ret_cdecl(c, (u32)isprint((int)g_arg(c, 0))); }
static void crt_isgraph(XCtx *c) { ret_cdecl(c, (u32)isgraph((int)g_arg(c, 0))); }
static void crt_isspace(XCtx *c) { ret_cdecl(c, (u32)isspace((int)g_arg(c, 0))); }
static void crt_isxdigit(XCtx *c){ ret_cdecl(c, (u32)isxdigit((int)g_arg(c, 0))); }
static void crt_ismbblead(XCtx *c){ ret_cdecl(c, 0); }
static void crt_srand(XCtx *c)   { srand(g_arg(c, 0)); ret_cdecl(c, 0); }
static void crt_rand(XCtx *c)    { ret_cdecl(c, (u32)(rand() & 0x7FFF)); }
static void crt_div(XCtx *c)     {
    s32 n = (s32)g_arg(c, 0), d = (s32)g_arg(c, 1);
    c->edx = d ? (u32)(n % d) : 0;
    ret_cdecl(c, d ? (u32)(n / d) : 0);
}

/* Stdio */
static void crt_fopen(XCtx *c) {
    const char *p = gstr(g_arg(c, 0)), *m = gstr(g_arg(c, 1));
    if (!p || !m) { ret_cdecl(c, 0); return; }
    char mac[1024];
    bool wr = (strchr(m, 'w') || strchr(m, 'a') || strchr(m, '+'));
    bayo_resolve_path(p, mac, sizeof(mac), wr);
    if (!wr && bayo_fixes_should_hide_file(mac)) { ret_cdecl(c, 0); return; }
    FILE *fp = fopen(mac, m);
    if (!fp) fprintf(stderr, "[crt] fopen(\"%s\", \"%s\") -> \"%s\" FAILED\n", p, m, mac);
    else     fprintf(stderr, "[crt] fopen(\"%s\", \"%s\") -> OK\n", p, m);
    ret_cdecl(c, fp ? alloc_gfile(fp) : 0u);
}
static void crt_fclose(XCtx *c) {
    u32 va = g_arg(c, 0); FILE *fp = get_gfile(va);
    int r = fp ? fclose(fp) : -1;
    free_gfile(va);
    ret_cdecl(c, (u32)r);
}
static void crt_fread(XCtx *c) {
    void *buf = gptr(g_arg(c, 0)); u32 sz = g_arg(c, 1), cnt = g_arg(c, 2);
    FILE *fp = get_gfile(g_arg(c, 3));
    ret_cdecl(c, (fp && buf) ? (u32)fread(buf, sz, cnt, fp) : 0u);
}
static void crt_fwrite(XCtx *c) {
    const void *buf = gptr(g_arg(c, 0)); u32 sz = g_arg(c, 1), cnt = g_arg(c, 2);
    FILE *fp = get_gfile(g_arg(c, 3));
    ret_cdecl(c, (fp && buf) ? (u32)fwrite(buf, sz, cnt, fp) : 0u);
}
static void crt_fseek(XCtx *c) {
    FILE *fp = get_gfile(g_arg(c, 0));
    int r = fp ? fseek(fp, (s32)g_arg(c, 1), (int)g_arg(c, 2)) : -1;
    ret_cdecl(c, (u32)r);
}
static void crt_fgets(XCtx *c) {
    u32 buf = g_arg(c, 0); int n = (int)g_arg(c, 1); FILE *fp = get_gfile(g_arg(c, 2));
    char *r = (fp && buf) ? fgets((char *)gptr(buf), n, fp) : NULL;
    ret_cdecl(c, r ? buf : 0u);
}
static void crt_fputs(XCtx *c) {
    const char *s = gstr(g_arg(c, 0)); FILE *fp = get_gfile(g_arg(c, 1));
    ret_cdecl(c, (fp && s) ? (u32)fputs(s, fp) : (u32)-1);
}
static void crt_fputc(XCtx *c) {
    int ch = (int)g_arg(c, 0); FILE *fp = get_gfile(g_arg(c, 1));
    ret_cdecl(c, fp ? (u32)fputc(ch, fp) : (u32)-1);
}
static void crt_fflush(XCtx *c) {
    u32 va = g_arg(c, 0);
    ret_cdecl(c, (u32)fflush(va ? get_gfile(va) : NULL));
}
static void crt_feof(XCtx *c)   { FILE *fp = get_gfile(g_arg(c, 0)); ret_cdecl(c, fp ? (u32)feof(fp) : 1u); }
static void crt_ferror(XCtx *c) { FILE *fp = get_gfile(g_arg(c, 0)); ret_cdecl(c, fp ? (u32)ferror(fp) : 1u); }

/* Low-level POSIX I/O */
static void crt_open(XCtx *c) {
    const char *p = gstr(g_arg(c, 0)); u32 oflag = g_arg(c, 1);
    char mac[1024];
    int f = 0;
    if (oflag & 1) f |= O_WRONLY;
    else if (oflag & 2) f |= O_RDWR;
    else f |= O_RDONLY;
    if (oflag & 0x0100) f |= O_CREAT;
    if (oflag & 0x0200) f |= O_TRUNC;
    if (oflag & 0x0008) f |= O_APPEND;
    bayo_resolve_path(p, mac, sizeof(mac), (f != O_RDONLY));
    if (f == O_RDONLY && bayo_fixes_should_hide_file(mac)) { ret_cdecl(c, (u32)-1); return; }
    ret_cdecl(c, (u32)open(mac, f, 0644));
}
static void crt_close(XCtx *c) { ret_cdecl(c, (u32)close((int)g_arg(c, 0))); }
static void crt_read(XCtx *c)  { ret_cdecl(c, (u32)read((int)g_arg(c, 0), gptr(g_arg(c, 1)), g_arg(c, 2))); }
static void crt_write(XCtx *c) { ret_cdecl(c, (u32)write((int)g_arg(c, 0), gptr(g_arg(c, 1)), g_arg(c, 2))); }
static void crt_lseeki64(XCtx *c) {
    int fd = (int)g_arg(c, 0);
    s64 off = (s64)g_arg64(c, 1);
    int w = (int)g_arg(c, 3);
    off_t r = lseek(fd, (off_t)off, w);
    c->edx = (u32)((u64)r >> 32);
    ret_cdecl(c, (u32)r);
}
static void fill_stat64(u32 va, const struct stat *st) {
    memset(gptr(va), 0, 48);
    M16(va + 6)  = (u16)st->st_mode;
    M64(va + 16) = (u64)st->st_size;
    M64(va + 24) = (u64)st->st_atime;
    M64(va + 32) = (u64)st->st_mtime;
    M64(va + 40) = (u64)st->st_ctime;
}
static void crt_stat64(XCtx *c) {
    const char *p = gstr(g_arg(c, 0)); u32 va = g_arg(c, 1);
    char mac[1024]; struct stat st;
    if (p && bayo_resolve_path(p, mac, sizeof(mac), false) &&
        !bayo_fixes_should_hide_file(mac) && stat(mac, &st) == 0) {
        fill_stat64(va, &st); ret_cdecl(c, 0); return;
    }
    ret_cdecl(c, (u32)-1);
}
static void crt_fstat64(XCtx *c) {
    struct stat st;
    if (fstat((int)g_arg(c, 0), &st) == 0) { fill_stat64(g_arg(c, 1), &st); ret_cdecl(c, 0); return; }
    ret_cdecl(c, (u32)-1);
}
static void crt_findfirst64i32(XCtx *c) { ret_cdecl(c, (u32)-1); }
static void crt_findclose(XCtx *c)      { ret_cdecl(c, 0); }

/* Time & Environment */
static void crt_time64(XCtx *c) {
    u32 out = g_arg(c, 0);
    s64 t = (s64)time(NULL);
    if (out) M64(out) = (u64)t;
    c->edx = (u32)((u64)t >> 32);
    ret_cdecl(c, (u32)t);
}
static u32 g_tm_va = 0;
static void write_tm(u32 va, const struct tm *t) {
    M32(va + 0)  = (u32)t->tm_sec;
    M32(va + 4)  = (u32)t->tm_min;
    M32(va + 8)  = (u32)t->tm_hour;
    M32(va + 12) = (u32)t->tm_mday;
    M32(va + 16) = (u32)t->tm_mon;
    M32(va + 20) = (u32)t->tm_year;
    M32(va + 24) = (u32)t->tm_wday;
    M32(va + 28) = (u32)t->tm_yday;
    M32(va + 32) = (u32)t->tm_isdst;
}
static void crt_gmtime64(XCtx *c) {
    if (!g_tm_va) g_tm_va = bayo_alloc_com(64);
    time_t t = (time_t)M64(g_arg(c, 0));
    struct tm out; gmtime_r(&t, &out);
    write_tm(g_tm_va, &out);
    ret_cdecl(c, g_tm_va);
}
static void crt_gmtime64_s(XCtx *c) {
    u32 tm_va = g_arg(c, 0), t_va = g_arg(c, 1);
    time_t t = (time_t)M64(t_va);
    struct tm out; gmtime_r(&t, &out);
    if (tm_va) write_tm(tm_va, &out);
    ret_cdecl(c, 0);
}
static void crt_strftime(XCtx *c) {
    char *buf = (char *)gptr(g_arg(c, 0)); u32 maxsz = g_arg(c, 1);
    const char *fmt = gstr(g_arg(c, 2)); u32 tm_va = g_arg(c, 3);
    struct tm t; memset(&t, 0, sizeof(t));
    if (tm_va) {
        t.tm_sec = (int)M32(tm_va + 0); t.tm_min = (int)M32(tm_va + 4);
        t.tm_hour = (int)M32(tm_va + 8); t.tm_mday = (int)M32(tm_va + 12);
        t.tm_mon = (int)M32(tm_va + 16); t.tm_year = (int)M32(tm_va + 20);
        t.tm_wday = (int)M32(tm_va + 24); t.tm_yday = (int)M32(tm_va + 28);
        t.tm_isdst = (int)M32(tm_va + 32);
    }
    ret_cdecl(c, (u32)strftime(buf, maxsz, fmt, &t));
}
static void crt_getenv(XCtx *c) {
    const char *k = gstr(g_arg(c, 0));
    const char *v = k ? getenv(k) : NULL;
    ret_cdecl(c, v ? bayo_strdup(v) : 0u);
}
static void crt_strerror(XCtx *c) {
    ret_cdecl(c, bayo_strdup(strerror((int)g_arg(c, 0))));
}
static void crt_getpid(XCtx *c) { ret_cdecl(c, 0x1000u); }

/* qsort with guest cdecl comparator */
static XRC_THREAD XCtx *g_qsort_ctx = NULL;
static XRC_THREAD u32   g_qsort_cmp = 0;
static int qsort_bridge(const void *a, const void *b) {
    u32 args[2] = { (u32)((const u8 *)a - xrc_mem), (u32)((const u8 *)b - xrc_mem) };
    return (int)bayo_call_guest_cdecl(g_qsort_ctx, g_qsort_cmp, 2, args);
}
static void crt_qsort(XCtx *c) {
    void *base = gptr(g_arg(c, 0));
    u32 num = g_arg(c, 1), sz = g_arg(c, 2), cmp = g_arg(c, 3);
    if (base && num > 1 && sz && cmp) {
        XCtx *prev_ctx = g_qsort_ctx; u32 prev_cmp = g_qsort_cmp;
        g_qsort_ctx = c; g_qsort_cmp = cmp;
        qsort(base, num, sz, qsort_bridge);
        g_qsort_ctx = prev_ctx; g_qsort_cmp = prev_cmp;
    }
    ret_cdecl(c, 0);
}

/* Threads (_beginthread / _beginthreadex) */
static void crt_beginthread(XCtx *c) {
    u32 entry = g_arg(c, 0), param = g_arg(c, 2);
    u32 h = bayo_spawn_guest_thread(entry, param, 0, NULL);
    ret_cdecl(c, h ? h : 0xFFFFFFFFu);
}
static void crt_beginthreadex(XCtx *c) {
    u32 entry = g_arg(c, 2), param = g_arg(c, 3), flags = g_arg(c, 4), tid_va = g_arg(c, 5);
    u32 tid = 0;
    u32 h = bayo_spawn_guest_thread(entry, param, (flags & 4u) != 0, &tid);
    if (tid_va) M32(tid_va) = tid;
    ret_cdecl(c, h);
}
extern void bayo_mark_current_thread_finished(u32 exit_code);
static void crt_endthread(XCtx *c)   { (void)c; bayo_mark_current_thread_finished(0); pthread_exit(NULL); }
static void crt_endthreadex(XCtx *c) { bayo_mark_current_thread_finished(g_arg(c, 0)); pthread_exit(NULL); }

/* Math (cdecl x87 return + MSVC __libm_sse2_* register-passed xmm0/xmm1!) */
static void crt_sin(XCtx *c)   { ret_cdecl_f(c, sin(g_argd(c, 0))); }
static void crt_cos(XCtx *c)   { ret_cdecl_f(c, cos(g_argd(c, 0))); }
static void crt_tan(XCtx *c)   { ret_cdecl_f(c, tan(g_argd(c, 0))); }
static void crt_acos(XCtx *c)  { ret_cdecl_f(c, acos(g_argd(c, 0))); }
static void crt_atan2(XCtx *c) { ret_cdecl_f(c, atan2(g_argd(c, 0), g_argd(c, 2))); }
static void crt_exp(XCtx *c)   { ret_cdecl_f(c, exp(g_argd(c, 0))); }
static void crt_log(XCtx *c)   { ret_cdecl_f(c, log(g_argd(c, 0))); }
static void crt_log10(XCtx *c) { ret_cdecl_f(c, log10(g_argd(c, 0))); }
static void crt_pow(XCtx *c)   { ret_cdecl_f(c, pow(g_argd(c, 0), g_argd(c, 2))); }
static void crt_sqrt(XCtx *c)  { ret_cdecl_f(c, sqrt(g_argd(c, 0))); }
static void crt_ceil(XCtx *c)  { ret_cdecl_f(c, ceil(g_argd(c, 0))); }

/* MSVC __libm_sse2_* convention: inputs in xmm0 (and xmm1), output in xmm0! */
static void crt_sse2_cos(XCtx *c)    { c->x[0].d[0] = cos(c->x[0].d[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_pow(XCtx *c)    { c->x[0].d[0] = pow(c->x[0].d[0], c->x[1].d[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_atan2(XCtx *c)  { c->x[0].d[0] = atan2(c->x[0].d[0], c->x[1].d[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_sinf(XCtx *c)   { c->x[0].f[0] = sinf(c->x[0].f[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_cosf(XCtx *c)   { c->x[0].f[0] = cosf(c->x[0].f[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_tanf(XCtx *c)   { c->x[0].f[0] = tanf(c->x[0].f[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_asinf(XCtx *c)  { c->x[0].f[0] = asinf(c->x[0].f[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_acosf(XCtx *c)  { c->x[0].f[0] = acosf(c->x[0].f[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_log10f(XCtx *c) { c->x[0].f[0] = log10f(c->x[0].f[0]); ret_cdecl(c, c->eax); }
static void crt_sse2_powf(XCtx *c)   { c->x[0].f[0] = powf(c->x[0].f[0], c->x[1].f[0]); ret_cdecl(c, c->eax); }

/* C++ exception / thiscall stubs */
static void crt_vtable_nop(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 0); }
static u32 get_dummy_cpp_vtable(void) {
    static u32 vt = 0;
    if (!vt) {
        BayoComFn fns[32];
        for (int i = 0; i < 32; i++) fns[i] = crt_vtable_nop;
        vt = bayo_create_com_vtable(fns, 32, NULL, "msvc_dummy_vtable");
    }
    return vt;
}
static void crt_streambuf_ctor(XCtx *c) {
    if (c->ecx) {
        memset(gptr(c->ecx), 0, 60);
        M32(c->ecx) = get_dummy_cpp_vtable();
    }
    ret_stdcall(c, c->ecx, 0);
}
static void crt_basic_ios_ctor(XCtx *c) {
    if (c->ecx) {
        memset(gptr(c->ecx), 0, 64);
        M32(c->ecx) = get_dummy_cpp_vtable();
    }
    ret_stdcall(c, c->ecx, 0);
}
static void crt_basic_iostream_ctor(XCtx *c) {
    /* MSVC virtual-base ctor: (this in ecx, arg0 = streambuf*, arg1 = is_most_derived) */
    if (c->ecx && g_arg(c, 1)) {
        u32 vbptr = M32(c->ecx + 4);
        if (vbptr) {
            u32 ios_off = M32(vbptr + 4);
            if (ios_off < 256) {
                memset(gptr(c->ecx + ios_off), 0, 64);
                M32(c->ecx + ios_off) = get_dummy_cpp_vtable();
            }
        }
    }
    ret_stdcall(c, c->ecx, 8);
}

static void crt_thiscall_ret0_0(XCtx *c)  { ret_stdcall(c, c->ecx, 0); }
static void crt_thiscall_ret0_4(XCtx *c)  { ret_stdcall(c, c->ecx, 4); }
static void crt_thiscall_ret0_8(XCtx *c)  { ret_stdcall(c, c->ecx, 8); }
static void crt_thiscall_ret0_12(XCtx *c) { ret_stdcall(c, c->ecx, 12); }
static void crt_exc_what(XCtx *c)        { ret_stdcall(c, bayo_strdup("std::exception"), 0); }
static void crt_setw_cb(XCtx *c, void *u) { (void)u; ret_cdecl(c, 0); }
static void crt_setw(XCtx *c) {
    /* MSVC 2010: _Smanip<__int64> __cdecl std::setw(__int64) -> hidden sret ptr in arg0! */
    static u32 cb_va = 0;
    if (!cb_va) cb_va = bayo_register_com_fn(crt_setw_cb, NULL, "std::setw_pfun");
    u32 sret = g_arg(c, 0);
    if (sret) {
        M32(sret + 0)  = cb_va;
        M32(sret + 4)  = 0;
        M32(sret + 8)  = g_arg(c, 1);
        M32(sret + 12) = g_arg(c, 2);
    }
    ret_cdecl(c, sret);
}

static void crt_throw(XCtx *c) {
    fprintf(stderr, "[crt] C++ _CxxThrowException called (obj=%08x)\n", g_arg(c, 0));
    ret_stdcall(c, 0, 8);
}

/* Network stubs (WS2_32 / WLDAP32 / CRYPT32 - offline cleanly) */
static void net_stub_fail_std0(XCtx *c)  { ret_stdcall(c, (u32)-1, 0); }
static void net_stub_fail_std4(XCtx *c)  { ret_stdcall(c, (u32)-1, 4); }
static void net_stub_fail_std8(XCtx *c)  { ret_stdcall(c, (u32)-1, 8); }
static void net_stub_fail_std12(XCtx *c) { ret_stdcall(c, (u32)-1, 12); }
static void net_stub_fail_std16(XCtx *c) { ret_stdcall(c, (u32)-1, 16); }
static void net_stub_fail_std20(XCtx *c) { ret_stdcall(c, (u32)-1, 20); }
static void net_stub_ok_std8(XCtx *c)    { ret_stdcall(c, 0, 8); }
static void net_stub_ok_std4(XCtx *c)    { ret_stdcall(c, 0, 4); }

void bayo_register_crt(void) {
    ensure_crt_globals();
#define M(name, fn) bayo_register_import("MSVCR100.dll", name, fn)
    M("malloc", crt_malloc); M("calloc", crt_calloc); M("realloc", crt_realloc); M("free", crt_free);
    M("_strdup", crt_strdup);
    M("memcpy", crt_memcpy); M("memcpy_s", crt_memcpy_s); M("memmove", crt_memmove);
    M("memset", crt_memset); M("memcmp", crt_memcmp); M("memchr", crt_memchr);
    M("strlen", crt_strlen); M("strcmp", crt_strcmp); M("strncmp", crt_strncmp);
    M("_stricmp", crt_stricmp); M("_strnicmp", crt_strnicmp);
    M("strcpy_s", crt_strcpy_s); M("strncpy", crt_strncpy); M("strncpy_s", crt_strncpy_s);
    M("strcat_s", crt_strcat_s); M("strncat_s", crt_strncat_s);
    M("strchr", crt_strchr); M("strrchr", crt_strrchr); M("strstr", crt_strstr);
    M("strpbrk", crt_strpbrk); M("strtok", crt_strtok); M("_strlwr_s", crt_strlwr_s);
    M("_mbschr", crt_strchr); M("_mbspbrk", crt_strpbrk); M("_mbsnbcpy", crt_mbsnbcpy);
    M("wcscpy_s", crt_wcscpy_s); M("wcstombs", crt_wcstombs); M("_splitpath_s", crt_splitpath_s);
    M("sprintf", crt_sprintf); M("sprintf_s", crt_sprintf_s); M("vsprintf_s", crt_vsprintf_s);
    M("vswprintf_s", crt_vswprintf_s); M("sscanf", crt_sscanf);
    M("atoi", crt_atoi); M("strtol", crt_strtol); M("strtoul", crt_strtoul);
    M("_strtoi64", crt_strtoi64); M("strtod", crt_strtod);
    M("tolower", crt_tolower); M("isalpha", crt_isalpha); M("isdigit", crt_isdigit);
    M("isalnum", crt_isalnum); M("isupper", crt_isupper); M("islower", crt_islower);
    M("isprint", crt_isprint); M("isgraph", crt_isgraph); M("isspace", crt_isspace);
    M("isxdigit", crt_isxdigit); M("_ismbblead", crt_ismbblead);
    M("srand", crt_srand); M("rand", crt_rand); M("div", crt_div); M("ldiv", crt_div);
    M("fopen", crt_fopen); M("fclose", crt_fclose); M("fread", crt_fread); M("fwrite", crt_fwrite);
    M("fseek", crt_fseek); M("fgets", crt_fgets); M("fputs", crt_fputs); M("fputc", crt_fputc);
    M("fflush", crt_fflush); M("feof", crt_feof); M("ferror", crt_ferror); M("__iob_func", crt_iob_func);
    M("_open", crt_open); M("_close", crt_close); M("_read", crt_read); M("_write", crt_write);
    M("_lseeki64", crt_lseeki64); M("_stat64", crt_stat64); M("_fstat64", crt_fstat64);
    M("_findfirst64i32", crt_findfirst64i32); M("_findclose", crt_findclose);
    M("_time64", crt_time64); M("_gmtime64", crt_gmtime64); M("_gmtime64_s", crt_gmtime64_s);
    M("strftime", crt_strftime); M("getenv", crt_getenv); M("strerror", crt_strerror); M("_getpid", crt_getpid);
    M("qsort", crt_qsort);
    M("_beginthread", crt_beginthread); M("_beginthreadex", crt_beginthreadex);
    M("_endthread", crt_endthread); M("_endthreadex", crt_endthreadex);
    M("sin", crt_sin); M("cos", crt_cos); M("tan", crt_tan); M("acos", crt_acos);
    M("atan2", crt_atan2); M("exp", crt_exp); M("log", crt_log); M("log10", crt_log10);
    M("pow", crt_pow); M("sqrt", crt_sqrt); M("ceil", crt_ceil);
    M("__libm_sse2_cos", crt_sse2_cos); M("__libm_sse2_pow", crt_sse2_pow);
    M("__libm_sse2_atan2", crt_sse2_atan2); M("__libm_sse2_sinf", crt_sse2_sinf);
    M("__libm_sse2_cosf", crt_sse2_cosf); M("__libm_sse2_tanf", crt_sse2_tanf);
    M("__libm_sse2_asinf", crt_sse2_asinf); M("__libm_sse2_acosf", crt_sse2_acosf);
    M("__libm_sse2_log10f", crt_sse2_log10f); M("__libm_sse2_powf", crt_sse2_powf);
    M("_errno", crt_errno); M("__getmainargs", crt_getmainargs);
    M("_initterm", crt_initterm); M("_initterm_e", crt_initterm_e);
    M("_onexit", crt_onexit); M("__dllonexit", crt_onexit);
    M("_exit", crt_exit); M("exit", crt_exit); M("_cexit", crt_cexit);
    M("_lock", crt_nop0); M("_unlock", crt_nop0); M("_amsg_exit", crt_nop0);
    M("_XcptFilter", crt_nop0); M("_configthreadlocale", crt_nop0);
    M("__setusermatherr", crt_nop0); M("__set_app_type", crt_nop0);
    M("_except_handler4_common", crt_nop0); M("__CxxFrameHandler3", crt_nop0);
    M("_invoke_watson", crt_nop0); M("_controlfp_s", crt_nop0); M("_crt_debugger_hook", crt_nop0);
    M("_purecall", crt_nop0); M("?terminate@@YAXXZ", crt_nop0);
    M("?_type_info_dtor_internal_method@type_info@@QAEXXZ", crt_thiscall_ret0_0);
    M("??0exception@std@@QAE@ABQBD@Z", crt_thiscall_ret0_4);
    M("??0exception@std@@QAE@ABV01@@Z", crt_thiscall_ret0_4);
    M("??1exception@std@@UAE@XZ", crt_thiscall_ret0_0);
    M("?what@exception@std@@UBEPBDXZ", crt_exc_what);
    M("_CxxThrowException", crt_throw);
    M("_commode", crt_nop0); M("_fmode", crt_nop0); M("_acmdln", crt_nop0); M("__sys_nerr", crt_nop0);
    M("_CIcos", crt_nop0); M("_CIfmod", crt_nop0); M("_CIpow", crt_nop0);
#undef M

    /* MSVCP100.dll stubs (all 38 imports covered) */
#define P(name, fn) bayo_register_import("MSVCP100.dll", name, fn)
    P("?_Xout_of_range@std@@YAXPBD@Z", crt_nop0);
    P("?_Xlength_error@std@@YAXPBD@Z", crt_nop0);
    P("?_Orphan_all@_Container_base0@std@@QAEXXZ", crt_thiscall_ret0_0);
    P("??0?$basic_streambuf@DU?$char_traits@D@std@@@std@@IAE@XZ", crt_streambuf_ctor);
    P("??1?$basic_streambuf@DU?$char_traits@D@std@@@std@@UAE@XZ", crt_thiscall_ret0_0);
    P("?_Lock@?$basic_streambuf@DU?$char_traits@D@std@@@std@@UAEXXZ", crt_thiscall_ret0_0);
    P("?_Unlock@?$basic_streambuf@DU?$char_traits@D@std@@@std@@UAEXXZ", crt_thiscall_ret0_0);
    P("?showmanyc@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAE_JXZ", crt_thiscall_ret0_0);
    P("?uflow@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAEHXZ", crt_thiscall_ret0_0);
    P("?xsgetn@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAE_JPAD_J@Z", crt_thiscall_ret0_12);
    P("?xsputn@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAE_JPBD_J@Z", crt_thiscall_ret0_12);
    P("?sputn@?$basic_streambuf@DU?$char_traits@D@std@@@std@@QAE_JPBD_J@Z", crt_thiscall_ret0_12);
    P("?sputc@?$basic_streambuf@DU?$char_traits@D@std@@@std@@QAEHD@Z", crt_thiscall_ret0_4);
    P("?_Pninc@?$basic_streambuf@DU?$char_traits@D@std@@@std@@IAEPADXZ", crt_thiscall_ret0_0);
    P("?setbuf@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAEPAV12@PAD_J@Z", crt_thiscall_ret0_12);
    P("?sync@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAEHXZ", crt_thiscall_ret0_0);
    P("?imbue@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAEXABVlocale@2@@Z", crt_thiscall_ret0_4);
    P("?_BADOFF@std@@3_JB", crt_nop0);
    P("?clear@?$basic_ios@DU?$char_traits@D@std@@@std@@QAEXH_N@Z", crt_thiscall_ret0_8);
    P("?setstate@?$basic_ios@DU?$char_traits@D@std@@@std@@QAEXH_N@Z", crt_thiscall_ret0_8);
    P("??0?$basic_ios@DU?$char_traits@D@std@@@std@@IAE@XZ", crt_basic_ios_ctor);
    P("??1?$basic_ios@DU?$char_traits@D@std@@@std@@UAE@XZ", crt_thiscall_ret0_0);
    P("??0?$basic_iostream@DU?$char_traits@D@std@@@std@@QAE@PAV?$basic_streambuf@DU?$char_traits@D@std@@@1@@Z", crt_basic_iostream_ctor);
    P("??1?$basic_iostream@DU?$char_traits@D@std@@@std@@UAE@XZ", crt_thiscall_ret0_0);
    P("?flush@?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV12@XZ", crt_thiscall_ret0_0);
    P("?_Osfx@?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEXXZ", crt_thiscall_ret0_0);
    P("?_Ios_base_dtor@ios_base@std@@CAXPAV12@@Z", crt_nop0);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@H@Z", crt_thiscall_ret0_4);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@G@Z", crt_thiscall_ret0_4);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@K@Z", crt_thiscall_ret0_4);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@I@Z", crt_thiscall_ret0_4);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@_K@Z", crt_thiscall_ret0_8);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@P6AAAVios_base@1@AAV21@@Z@Z", crt_thiscall_ret0_4);
    P("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@P6AAAV01@AAV01@@Z@Z", crt_thiscall_ret0_4);
    P("?endl@std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@1@AAV21@@Z", crt_nop0);
    P("?setw@std@@YA?AU?$_Smanip@_J@1@_J@Z", crt_setw);
#undef P

    /* WS2_32.dll / WLDAP32.dll / CRYPT32.dll / OLEPRO32.DLL offline stubs */
    bayo_register_import("WS2_32.dll", "Ord#115", net_stub_ok_std8);   /* WSAStartup */
    bayo_register_import("WS2_32.dll", "Ord#116", net_stub_fail_std0); /* WSACleanup */
    bayo_register_import("WS2_32.dll", "Ord#111", net_stub_fail_std0); /* WSAGetLastError */
    bayo_register_import("WS2_32.dll", "Ord#112", net_stub_ok_std4);   /* WSASetLastError */
    bayo_register_import("WS2_32.dll", "getaddrinfo", net_stub_fail_std16);
    bayo_register_import("WS2_32.dll", "freeaddrinfo", net_stub_ok_std4);
    bayo_register_import("CRYPT32.dll", "CertFreeCertificateContext", crt_ret1);
    bayo_register_import("OLEPRO32.DLL", "Ord#251", net_stub_fail_std12);
}
