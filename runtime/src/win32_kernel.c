/* win32_kernel.c - KERNEL32.dll (94), ADVAPI32.dll (13), SHELL32.dll (1), WINMM.dll (3)
 * Native macOS implementation over pthreads, mach_absolute_time, POSIX files, CommonCrypto.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <fnmatch.h>
#include <time.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/sysctl.h>
#include <mach/mach_time.h>
#include <CommonCrypto/CommonDigest.h>
#include "bayo_rt.h"
#include "bayo_fixes.h"

/* ============================================================================
 * Win32 Handle Table (Files, Events, Semaphores, Threads, FindFirst)
 * ============================================================================ */
typedef enum HandleKind {
    HK_NONE = 0,
    HK_FILE,
    HK_EVENT,
    HK_SEMAPHORE,
    HK_THREAD,
    HK_FIND,
    HK_HEAP,
} HandleKind;

typedef struct WinEvent {
    pthread_mutex_t mtx;
    pthread_cond_t  cond;
    int manual_reset;
    int signaled;
} WinEvent;

typedef struct WinSem {
    pthread_mutex_t mtx;
    pthread_cond_t  cond;
    int count;
    int max_count;
} WinSem;

typedef struct WinThread {
    pthread_t pt;
    u32 tid;
    u32 entry_va;
    u32 param;
    u32 exit_code;
    volatile int finished;
    volatile int suspended;
    pthread_mutex_t mtx;
    pthread_cond_t  cond;
} WinThread;

typedef struct WinFind {
    DIR *dir;
    char pattern[256];
    char dir_path[1024];
} WinFind;

typedef struct WinHandle {
    HandleKind kind;
    u32 overlapped;   /* opened with FILE_FLAG_OVERLAPPED */
    union {
        int fd;
        WinEvent *ev;
        WinSem *sem;
        WinThread *thr;
        WinFind *fnd;
    } u;
} WinHandle;

#define MAX_HANDLES 16384
#define MAX_TIDS    4096
#define HANDLE_BASE 0x1000u
static WinHandle g_handles[MAX_HANDLES];
static WinThread *g_threads_by_tid[MAX_TIDS];
static pthread_mutex_t g_handle_mtx = PTHREAD_MUTEX_INITIALIZER;
static u32 g_next_tid = 2;

static XRC_THREAD u32 g_last_error = 0;
static void set_last_err(u32 e) {
    g_last_error = e;
    if (xrc_tls_v.teb) M32(xrc_tls_v.teb + 0x34u) = e;
}

static u32 alloc_handle(HandleKind k) {
    pthread_mutex_lock(&g_handle_mtx);
    for (int i = 1; i < MAX_HANDLES; i++) {
        if (g_handles[i].kind == HK_NONE) {
            memset(&g_handles[i], 0, sizeof(WinHandle));
            g_handles[i].kind = k;
            pthread_mutex_unlock(&g_handle_mtx);
            return HANDLE_BASE + (u32)i * 4u;
        }
    }
    pthread_mutex_unlock(&g_handle_mtx);
    return 0;
}

static WinHandle *get_handle(u32 h) {
    if (h < HANDLE_BASE) return NULL;
    u32 idx = (h - HANDLE_BASE) >> 2;
    if (idx == 0 || idx >= MAX_HANDLES) return NULL;
    if (g_handles[idx].kind == HK_NONE) return NULL;
    return &g_handles[idx];
}

/* ============================================================================
 * Critical Sections (maps guest 24-byte RTL_CRITICAL_SECTION -> pthread_mutex)
 * ============================================================================ */
#define MAX_CS 16384
typedef struct CsSlot {
    u32 guest_va;
    u8  inited;
    u8  in_use;
    int next_free;
    pthread_mutex_t mtx;
} CsSlot;

static CsSlot g_cs_table[MAX_CS];
static int g_cs_cnt = 0;
static int g_cs_free_head = -1;
static pthread_mutex_t g_cs_alloc_mtx = PTHREAD_MUTEX_INITIALIZER;

static pthread_mutex_t *cs_get(u32 cs_va, bool create) {
    /* Store 1-based slot index inside guest CRITICAL_SECTION->DebugInfo (offset 0) */
    u32 tag = M32(cs_va);
    if (tag >= 0xC5000001u && tag < 0xC5000001u + (u32)MAX_CS) {
        u32 idx = tag - 0xC5000001u;
        if (g_cs_table[idx].in_use && g_cs_table[idx].guest_va == cs_va) return &g_cs_table[idx].mtx;
    }
    if (!create) return NULL;
    pthread_mutex_lock(&g_cs_alloc_mtx);
    /* Double-check under lock */
    tag = M32(cs_va);
    if (tag >= 0xC5000001u && tag < 0xC5000001u + (u32)MAX_CS) {
        u32 idx = tag - 0xC5000001u;
        if (g_cs_table[idx].in_use && g_cs_table[idx].guest_va == cs_va) {
            pthread_mutex_unlock(&g_cs_alloc_mtx);
            return &g_cs_table[idx].mtx;
        }
    }
    int idx = -1;
    if (g_cs_free_head >= 0) {
        idx = g_cs_free_head;
        g_cs_free_head = g_cs_table[idx].next_free;
    } else if (g_cs_cnt < MAX_CS) {
        idx = g_cs_cnt++;
    } else {
        pthread_mutex_unlock(&g_cs_alloc_mtx);
        fprintf(stderr, "[bayo] FATAL: MAX_CS exceeded (%d active)\n", MAX_CS);
        abort();
    }
    if (!g_cs_table[idx].inited) {
        pthread_mutexattr_t attr;
        pthread_mutexattr_init(&attr);
        pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&g_cs_table[idx].mtx, &attr);
        pthread_mutexattr_destroy(&attr);
        g_cs_table[idx].inited = 1;
    }
    g_cs_table[idx].guest_va = cs_va;
    g_cs_table[idx].in_use = 1;
    M32(cs_va) = 0xC5000001u + (u32)idx;
    pthread_mutex_unlock(&g_cs_alloc_mtx);
    return &g_cs_table[idx].mtx;
}

static void k32_InitializeCriticalSection(XCtx *c) {
    u32 cs = g_arg(c, 0);
    memset(gptr(cs), 0, 24);
    cs_get(cs, true);
    ret_stdcall(c, 1, 4);
}
static void k32_InitializeCriticalSectionAndSpinCount(XCtx *c) {
    u32 cs = g_arg(c, 0);
    memset(gptr(cs), 0, 24);
    cs_get(cs, true);
    ret_stdcall(c, 1, 8);
}
static void k32_SetCriticalSectionSpinCount(XCtx *c) { ret_stdcall(c, 0, 8); }
static void k32_DeleteCriticalSection(XCtx *c) {
    u32 cs = g_arg(c, 0);
    if (cs) {
        u32 tag = M32(cs);
        M32(cs) = 0;
        if (tag >= 0xC5000001u && tag < 0xC5000001u + (u32)MAX_CS) {
            u32 idx = tag - 0xC5000001u;
            pthread_mutex_lock(&g_cs_alloc_mtx);
            if (g_cs_table[idx].in_use && g_cs_table[idx].guest_va == cs) {
                g_cs_table[idx].guest_va = 0;
                g_cs_table[idx].in_use = 0;
                g_cs_table[idx].next_free = g_cs_free_head;
                g_cs_free_head = (int)idx;
            }
            pthread_mutex_unlock(&g_cs_alloc_mtx);
        }
    }
    ret_stdcall(c, 0, 4);
}
static void k32_EnterCriticalSection(XCtx *c) {
    u32 cs = g_arg(c, 0);
    pthread_mutex_t *m = cs_get(cs, true);
    pthread_mutex_lock(m);
    ret_stdcall(c, 0, 4);
}
static void k32_LeaveCriticalSection(XCtx *c) {
    u32 cs = g_arg(c, 0);
    pthread_mutex_t *m = cs_get(cs, false);
    if (m) pthread_mutex_unlock(m);
    ret_stdcall(c, 0, 4);
}

/* ============================================================================
 * Threads, Events, Semaphores, Waiting
 * ============================================================================ */
void bayo_mark_current_thread_finished(u32 exit_code) {
    u32 tid = xrc_tls_v.teb ? M32(xrc_tls_v.teb + 0x24u) : 0u;
    if (tid < MAX_TIDS && g_threads_by_tid[tid]) {
        WinThread *wt = g_threads_by_tid[tid];
        pthread_mutex_lock(&wt->mtx);
        wt->exit_code = exit_code;
        wt->finished = 1;
        pthread_cond_broadcast(&wt->cond);
        pthread_mutex_unlock(&wt->mtx);
    }
}

static void *guest_thread_trampoline(void *arg) {
    WinThread *wt = (WinThread *)arg;
    pthread_mutex_lock(&wt->mtx);
    while (wt->suspended) {
        pthread_cond_wait(&wt->cond, &wt->mtx);
    }
    pthread_mutex_unlock(&wt->mtx);

    u32 sb = 0, st = 0;
    bayo_alloc_thread_stack(&sb, &st);
    bayo_init_thread_teb(wt->tid, sb, st);

    XCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.esp = st - 64u;
    ctx.fcw = 0x037fu;
    ctx.mxcsr = 0x1f80u;
    /* Push parameter & return sentinel */
    ctx.esp -= 4u; M32(ctx.esp) = wt->param;
    ctx.esp -= 4u; M32(ctx.esp) = BAYO_TRAMP_RET;

    xrc_dispatch(&ctx, wt->entry_va);

    pthread_mutex_lock(&wt->mtx);
    wt->exit_code = ctx.eax;
    wt->finished = 1;
    pthread_cond_broadcast(&wt->cond);
    pthread_mutex_unlock(&wt->mtx);
    return NULL;
}

u32 bayo_spawn_guest_thread(u32 entry_va, u32 param, int suspended, u32 *out_tid) {
    u32 h = alloc_handle(HK_THREAD);
    if (!h) return 0;
    WinThread *wt = (WinThread *)calloc(1, sizeof(WinThread));
    pthread_mutex_init(&wt->mtx, NULL);
    pthread_cond_init(&wt->cond, NULL);
    pthread_mutex_lock(&g_handle_mtx);
    wt->tid = g_next_tid++;
    if (wt->tid < MAX_TIDS) g_threads_by_tid[wt->tid] = wt;
    pthread_mutex_unlock(&g_handle_mtx);
    wt->entry_va = entry_va;
    wt->param = param;
    wt->suspended = suspended ? 1 : 0;
    get_handle(h)->u.thr = wt;
    if (out_tid) *out_tid = wt->tid;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8 * 1024 * 1024); /* 8 MB native stack for recompiled C */
    pthread_create(&wt->pt, &attr, guest_thread_trampoline, wt);
    pthread_attr_destroy(&attr);
    return h;
}

static void k32_CreateEventA(XCtx *c) {
    u32 manual = g_arg(c, 1);
    u32 init   = g_arg(c, 2);
    u32 h = alloc_handle(HK_EVENT);
    WinEvent *ev = (WinEvent *)calloc(1, sizeof(WinEvent));
    pthread_mutex_init(&ev->mtx, NULL);
    pthread_cond_init(&ev->cond, NULL);
    ev->manual_reset = manual ? 1 : 0;
    ev->signaled = init ? 1 : 0;
    get_handle(h)->u.ev = ev;
    ret_stdcall(c, h, 16);
}
static void k32_SetEvent(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    if (wh && wh->kind == HK_EVENT) {
        WinEvent *ev = wh->u.ev;
        pthread_mutex_lock(&ev->mtx);
        ev->signaled = 1;
        if (ev->manual_reset) pthread_cond_broadcast(&ev->cond);
        else pthread_cond_signal(&ev->cond);
        pthread_mutex_unlock(&ev->mtx);
        ret_stdcall(c, 1, 4);
        return;
    }
    ret_stdcall(c, 0, 4);
}
static void k32_ResetEvent(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    if (wh && wh->kind == HK_EVENT) {
        WinEvent *ev = wh->u.ev;
        pthread_mutex_lock(&ev->mtx);
        ev->signaled = 0;
        pthread_mutex_unlock(&ev->mtx);
        ret_stdcall(c, 1, 4);
        return;
    }
    ret_stdcall(c, 0, 4);
}

static void k32_CreateSemaphoreA(XCtx *c) {
    int init_cnt = (int)g_arg(c, 1);
    int max_cnt  = (int)g_arg(c, 2);
    u32 h = alloc_handle(HK_SEMAPHORE);
    WinSem *s = (WinSem *)calloc(1, sizeof(WinSem));
    pthread_mutex_init(&s->mtx, NULL);
    pthread_cond_init(&s->cond, NULL);
    s->count = init_cnt;
    s->max_count = max_cnt > 0 ? max_cnt : 1;
    get_handle(h)->u.sem = s;
    ret_stdcall(c, h, 16);
}
static void k32_ReleaseSemaphore(XCtx *c) {
    u32 h = g_arg(c, 0);
    WinHandle *wh = get_handle(h);
    int rel = (int)g_arg(c, 1);
    u32 prev_va = g_arg(c, 2);
    if (wh && wh->kind == HK_SEMAPHORE) {
        WinSem *s = wh->u.sem;
        pthread_mutex_lock(&s->mtx);
        if (prev_va) M32(prev_va) = (u32)s->count;
        s->count += rel;
        if (s->count > s->max_count) s->count = s->max_count;
        pthread_cond_broadcast(&s->cond);
        pthread_mutex_unlock(&s->mtx);
        ret_stdcall(c, 1, 12);
        return;
    }
    ret_stdcall(c, 0, 12);
}

static u32 wait_one_handle(u32 h, u32 timeout_ms) {
    WinHandle *wh = get_handle(h);
    if (!wh) {
        fprintf(stderr, "[k32] WARN: WaitForSingleObject on invalid handle 0x%08x (timeout=%u)\n", h, timeout_ms);
        return 0xFFFFFFFFu; /* WAIT_FAILED */
    }

    struct timespec ts;
    bool has_timeout = (timeout_ms != 0xFFFFFFFFu);
    if (has_timeout) {
        struct timeval tv;
        gettimeofday(&tv, NULL);
        u64 ns = (u64)tv.tv_usec * 1000ull + (u64)(timeout_ms % 1000u) * 1000000ull;
        ts.tv_sec = tv.tv_sec + (time_t)(timeout_ms / 1000u) + (time_t)(ns / 1000000000ull);
        ts.tv_nsec = (long)(ns % 1000000000ull);
    }

    if (wh->kind == HK_EVENT) {
        WinEvent *ev = wh->u.ev;
        pthread_mutex_lock(&ev->mtx);
        int rc = 0;
        while (!ev->signaled && rc == 0) {
            if (!has_timeout) pthread_cond_wait(&ev->cond, &ev->mtx);
            else if (timeout_ms == 0) { rc = ETIMEDOUT; break; }
            else rc = pthread_cond_timedwait(&ev->cond, &ev->mtx, &ts);
        }
        if (ev->signaled) {
            if (!ev->manual_reset) ev->signaled = 0;
            pthread_mutex_unlock(&ev->mtx);
            return 0; /* WAIT_OBJECT_0 */
        }
        pthread_mutex_unlock(&ev->mtx);
        return 0x102u; /* WAIT_TIMEOUT */
    }
    if (wh->kind == HK_SEMAPHORE) {
        WinSem *s = wh->u.sem;
        pthread_mutex_lock(&s->mtx);
        int rc = 0;
        while (s->count <= 0 && rc == 0) {
            if (!has_timeout) pthread_cond_wait(&s->cond, &s->mtx);
            else if (timeout_ms == 0) { rc = ETIMEDOUT; break; }
            else rc = pthread_cond_timedwait(&s->cond, &s->mtx, &ts);
        }
        if (s->count > 0) {
            s->count--;
            pthread_mutex_unlock(&s->mtx);
            return 0;
        }
        pthread_mutex_unlock(&s->mtx);
        return 0x102u;
    }
    if (wh->kind == HK_THREAD) {
        WinThread *wt = wh->u.thr;
        pthread_mutex_lock(&wt->mtx);
        int rc = 0;
        while (!wt->finished && rc == 0) {
            if (!has_timeout) pthread_cond_wait(&wt->cond, &wt->mtx);
            else if (timeout_ms == 0) { rc = ETIMEDOUT; break; }
            else rc = pthread_cond_timedwait(&wt->cond, &wt->mtx, &ts);
        }
        u32 res = wt->finished ? 0u : 0x102u;
        pthread_mutex_unlock(&wt->mtx);
        return res;
    }
    return 0;
}

static void k32_WaitForSingleObject(XCtx *c) {
    u32 res = wait_one_handle(g_arg(c, 0), g_arg(c, 1));
    ret_stdcall(c, res, 8);
}

static void k32_WaitForMultipleObjects(XCtx *c) {
    u32 count = g_arg(c, 0);
    u32 arr   = g_arg(c, 1);
    u32 wait_all = g_arg(c, 2);
    u32 timeout  = g_arg(c, 3);
    if (count == 0) { ret_stdcall(c, 0, 16); return; }
    if (count == 1) {
        ret_stdcall(c, wait_one_handle(M32(arr), timeout), 16);
        return;
    }
    if (wait_all) {
        for (u32 i = 0; i < count; i++) {
            u32 r = wait_one_handle(M32(arr + i * 4), timeout);
            if (r != 0) { ret_stdcall(c, r, 16); return; }
        }
        ret_stdcall(c, 0, 16);
        return;
    }
    /* WaitAny: poll with short backoff */
    u64 start = mach_absolute_time();
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    while (1) {
        for (u32 i = 0; i < count; i++) {
            if (wait_one_handle(M32(arr + i * 4), 0) == 0) {
                ret_stdcall(c, i, 16);
                return;
            }
        }
        if (timeout == 0) { ret_stdcall(c, 0x102u, 16); return; }
        if (timeout != 0xFFFFFFFFu) {
            u64 elapsed_ms = ((mach_absolute_time() - start) * tb.numer / tb.denom) / 1000000ull;
            if (elapsed_ms >= timeout) { ret_stdcall(c, 0x102u, 16); return; }
        }
        usleep(500);
    }
}

static void k32_ResumeThread(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    if (wh && wh->kind == HK_THREAD) {
        WinThread *wt = wh->u.thr;
        pthread_mutex_lock(&wt->mtx);
        int prev = wt->suspended;
        wt->suspended = 0;
        pthread_cond_broadcast(&wt->cond);
        pthread_mutex_unlock(&wt->mtx);
        ret_stdcall(c, (u32)prev, 4);
        return;
    }
    ret_stdcall(c, 0, 4);
}
static void k32_SuspendThread(XCtx *c) { ret_stdcall(c, 0, 4); }
static void k32_TerminateThread(XCtx *c) { ret_stdcall(c, 1, 8); }
static void k32_GetExitCodeThread(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    u32 out_va = g_arg(c, 1);
    if (wh && wh->kind == HK_THREAD) {
        if (out_va) M32(out_va) = wh->u.thr->finished ? wh->u.thr->exit_code : 259u; /* STILL_ACTIVE */
        ret_stdcall(c, 1, 8);
        return;
    }
    if (out_va) M32(out_va) = 0;
    ret_stdcall(c, 1, 8);
}
static void k32_OpenThread(XCtx *c) {
    u32 tid = g_arg(c, 2);
    if (tid < MAX_TIDS && g_threads_by_tid[tid]) {
        u32 h = alloc_handle(HK_THREAD);
        if (h) get_handle(h)->u.thr = g_threads_by_tid[tid];
        ret_stdcall(c, h, 12);
        return;
    }
    fprintf(stderr, "[k32] OpenThread(tid=%u) NOT FOUND\n", tid);
    ret_stdcall(c, 0, 12);
}
static void k32_GetCurrentThread(XCtx *c) { ret_stdcall(c, 0xFFFFFFFEu, 0); }
static void k32_GetCurrentProcess(XCtx *c) { ret_stdcall(c, 0xFFFFFFFFu, 0); }
static void k32_GetCurrentThreadId(XCtx *c) {
    u32 tid = xrc_tls_v.teb ? M32(xrc_tls_v.teb + 0x24u) : 1u;
    ret_stdcall(c, tid, 0);
}
static void k32_GetCurrentProcessId(XCtx *c) { ret_stdcall(c, 0x1000u, 0); }
static void k32_GetThreadPriority(XCtx *c) { ret_stdcall(c, 0, 4); }
static void k32_SetThreadPriority(XCtx *c) { ret_stdcall(c, 1, 8); }
static void k32_SetThreadPriorityBoost(XCtx *c) { ret_stdcall(c, 1, 8); }
static void k32_SetThreadAffinityMask(XCtx *c) { ret_stdcall(c, 1, 8); }
static void k32_GetProcessAffinityMask(XCtx *c) {
    u32 pm = g_arg(c, 1), sm = g_arg(c, 2);
    if (pm) M32(pm) = 0xFFu;
    if (sm) M32(sm) = 0xFFu;
    ret_stdcall(c, 1, 12);
}

/* ============================================================================
 * File I/O
 * ============================================================================ */
static void k32_CreateFileA(XCtx *c) {
    const char *name = gstr(g_arg(c, 0));
    u32 access = g_arg(c, 1);
    u32 disp   = g_arg(c, 4);
    if (!name) { set_last_err(2); ret_stdcall(c, 0xFFFFFFFFu, 28); return; }

    bool want_write = (access & 0x40000000u) != 0; /* GENERIC_WRITE */
    char mac_path[1024];
    bayo_resolve_path(name, mac_path, sizeof(mac_path), want_write);
    if (!want_write && bayo_fixes_should_hide_file(mac_path)) {
        set_last_err(2); /* ERROR_FILE_NOT_FOUND */
        ret_stdcall(c, 0xFFFFFFFFu, 28);
        return;
    }

    int flags = want_write ? ((access & 0x80000000u) ? O_RDWR : O_WRONLY) : O_RDONLY;
    switch (disp) {
        case 1: flags |= O_CREAT | O_EXCL; break;  /* CREATE_NEW */
        case 2: flags |= O_CREAT | O_TRUNC; break; /* CREATE_ALWAYS */
        case 3: break;                             /* OPEN_EXISTING */
        case 4: flags |= O_CREAT; break;           /* OPEN_ALWAYS */
        case 5: flags |= O_TRUNC; break;           /* TRUNCATE_EXISTING */
    }
    int fd = open(mac_path, flags, 0644);
    if (fd < 0) {
        fprintf(stderr, "[k32] CreateFileA(\"%s\") -> \"%s\" FAILED (%s)\n", name, mac_path, strerror(errno));
        set_last_err(errno == ENOENT ? 2u : 5u);
        ret_stdcall(c, 0xFFFFFFFFu, 28);
        return;
    }
    fprintf(stderr, "[k32] CreateFileA(\"%s\") -> OK (fd=%d)\n", name, fd);
    u32 h = alloc_handle(HK_FILE);
    get_handle(h)->u.fd = fd;
    get_handle(h)->overlapped = (g_arg(c, 5) & 0x40000000u) ? 1u : 0u;
    set_last_err(0);
    ret_stdcall(c, h, 28);
}

static void signal_overlapped_event(u32 hEv) {
    if (!hEv) return;
    WinHandle *eh = get_handle(hEv);
    if (!eh || eh->kind != HK_EVENT) return;
    pthread_mutex_lock(&eh->u.ev->mtx);
    eh->u.ev->signaled = 1;
    pthread_cond_broadcast(&eh->u.ev->cond);
    pthread_mutex_unlock(&eh->u.ev->mtx);
}

static void k32_ReadFile(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    void *buf = gptr(g_arg(c, 1));
    u32 nbytes = g_arg(c, 2);
    u32 out_n  = g_arg(c, 3);
    u32 ovl_va = g_arg(c, 4);
    if (!wh || wh->kind != HK_FILE || !buf) { set_last_err(6); ret_stdcall(c, 0, 20); return; }
    ssize_t n;
    if (ovl_va) {
        u64 off = ((u64)M32(ovl_va + 12) << 32) | M32(ovl_va + 8);
        n = pread(wh->u.fd, buf, nbytes, (off_t)off);
        if (n >= 0) {
            M32(ovl_va + 0) = 0;       /* Internal = STATUS_SUCCESS */
            M32(ovl_va + 4) = (u32)n;  /* InternalHigh = bytes transferred */
            signal_overlapped_event(M32(ovl_va + 16));
        }
    } else {
        n = read(wh->u.fd, buf, nbytes);
    }
    if (n < 0) { set_last_err(5); ret_stdcall(c, 0, 20); return; }
    /* Windows async semantics: overlapped handle + OVERLAPPED => FALSE + ERROR_IO_PENDING.
     * The data is already in place and the event (if any) is signaled, so a later
     * GetOverlappedResult / wait sees the completed transfer. */
    if (ovl_va && wh->overlapped) { set_last_err(997); ret_stdcall(c, 0, 20); return; }
    if (out_n) M32(out_n) = (u32)n;
    ret_stdcall(c, 1, 20);
}

static void k32_WriteFile(XCtx *c) {
    u32 h = g_arg(c, 0);
    const void *buf = gptr(g_arg(c, 1));
    u32 nbytes = g_arg(c, 2);
    u32 out_n  = g_arg(c, 3);
    u32 ovl_va = g_arg(c, 4);
    int fd = -1;
    WinHandle *wh = get_handle(h);
    if (h == 0xFFFFFFF5u) fd = 1; /* STD_OUTPUT_HANDLE */
    else if (h == 0xFFFFFFF4u) fd = 2; /* STD_ERROR_HANDLE */
    else if (wh && wh->kind == HK_FILE) fd = wh->u.fd;
    if (fd < 0 || !buf) { set_last_err(6); ret_stdcall(c, 0, 20); return; }
    ssize_t n;
    if (ovl_va && wh && wh->kind == HK_FILE) {
        u64 off = ((u64)M32(ovl_va + 12) << 32) | M32(ovl_va + 8);
        n = pwrite(fd, buf, nbytes, (off_t)off);
        if (n >= 0) {
            M32(ovl_va + 0) = 0;
            M32(ovl_va + 4) = (u32)n;
            signal_overlapped_event(M32(ovl_va + 16));
        }
    } else {
        n = write(fd, buf, nbytes);
    }
    if (n < 0) { set_last_err(5); ret_stdcall(c, 0, 20); return; }
    if (ovl_va && wh && wh->kind == HK_FILE && wh->overlapped) { set_last_err(997); ret_stdcall(c, 0, 20); return; }
    if (out_n) M32(out_n) = (u32)n;
    ret_stdcall(c, 1, 20);
}

static void k32_GetOverlappedResult(XCtx *c) {
    u32 ovl_va = g_arg(c, 1);
    u32 out_n  = g_arg(c, 2);
    if (ovl_va && out_n) M32(out_n) = M32(ovl_va + 4);
    ret_stdcall(c, 1, 16);
}

static void k32_SetFilePointer(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    s32 lo = (s32)g_arg(c, 1);
    u32 hi_va = g_arg(c, 2);
    u32 method = g_arg(c, 3);
    if (!wh || wh->kind != HK_FILE) { set_last_err(6); ret_stdcall(c, 0xFFFFFFFFu, 16); return; }
    s64 dist = hi_va ? (((s64)(s32)M32(hi_va) << 32) | (u32)lo) : (s64)lo;
    int whence = (method == 1) ? SEEK_CUR : (method == 2 ? SEEK_END : SEEK_SET);
    off_t pos = lseek(wh->u.fd, (off_t)dist, whence);
    if (pos < 0) { set_last_err(131); ret_stdcall(c, 0xFFFFFFFFu, 16); return; }
    if (hi_va) M32(hi_va) = (u32)((u64)pos >> 32);
    set_last_err(0);
    ret_stdcall(c, (u32)pos, 16);
}

static void k32_GetFileSize(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    u32 hi_va = g_arg(c, 1);
    if (!wh || wh->kind != HK_FILE) { ret_stdcall(c, 0xFFFFFFFFu, 8); return; }
    struct stat st;
    if (fstat(wh->u.fd, &st) != 0) { ret_stdcall(c, 0xFFFFFFFFu, 8); return; }
    if (hi_va) M32(hi_va) = (u32)((u64)st.st_size >> 32);
    ret_stdcall(c, (u32)st.st_size, 8);
}

static void k32_SetEndOfFile(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    if (wh && wh->kind == HK_FILE) {
        off_t pos = lseek(wh->u.fd, 0, SEEK_CUR);
        if (pos >= 0 && ftruncate(wh->u.fd, pos) == 0) { ret_stdcall(c, 1, 4); return; }
    }
    ret_stdcall(c, 0, 4);
}

static void k32_FlushFileBuffers(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    if (wh && wh->kind == HK_FILE) fsync(wh->u.fd);
    ret_stdcall(c, 1, 4);
}

static void k32_GetFileAttributesA(XCtx *c) {
    const char *p = gstr(g_arg(c, 0));
    char mac[1024];
    struct stat st;
    if (!p || !bayo_resolve_path(p, mac, sizeof(mac), false) ||
        bayo_fixes_should_hide_file(mac) || stat(mac, &st) != 0) {
        set_last_err(2);
        ret_stdcall(c, 0xFFFFFFFFu, 4);
        return;
    }
    ret_stdcall(c, S_ISDIR(st.st_mode) ? 0x10u : 0x80u, 4);
}

static void k32_CreateDirectoryA(XCtx *c) {
    const char *p = gstr(g_arg(c, 0));
    char mac[1024];
    if (p && bayo_resolve_path(p, mac, sizeof(mac), true)) {
        if (mkdir(mac, 0755) == 0 || errno == EEXIST) { ret_stdcall(c, 1, 8); return; }
    }
    ret_stdcall(c, 0, 8);
}
static void k32_DeleteFileA(XCtx *c) {
    const char *p = gstr(g_arg(c, 0));
    char mac[1024];
    if (p && bayo_resolve_path(p, mac, sizeof(mac), true) && unlink(mac) == 0) {
        ret_stdcall(c, 1, 4); return;
    }
    ret_stdcall(c, 0, 4);
}
static void k32_MoveFileA(XCtx *c) {
    const char *a = gstr(g_arg(c, 0)), *b = gstr(g_arg(c, 1));
    char ma[1024], mb[1024];
    if (a && b && bayo_resolve_path(a, ma, sizeof(ma), false) &&
        bayo_resolve_path(b, mb, sizeof(mb), true) && rename(ma, mb) == 0) {
        ret_stdcall(c, 1, 8); return;
    }
    ret_stdcall(c, 0, 8);
}

static bool fill_find_data(WinFind *wf, u32 fd_va) {
    struct dirent *ent;
    while ((ent = readdir(wf->dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (bayo_fixes_should_hide_file(ent->d_name)) continue;
        if (fnmatch(wf->pattern, ent->d_name, FNM_CASEFOLD) == 0) {
            memset(gptr(fd_va), 0, 320);
            char full[1280];
            snprintf(full, sizeof(full), "%s/%s", wf->dir_path, ent->d_name);
            struct stat st;
            if (stat(full, &st) == 0) {
                M32(fd_va + 0)  = S_ISDIR(st.st_mode) ? 0x10u : 0x80u;
                M32(fd_va + 28) = (u32)((u64)st.st_size >> 32);
                M32(fd_va + 32) = (u32)st.st_size;
            }
            strncpy((char *)gptr(fd_va + 44), ent->d_name, 259);
            return true;
        }
    }
    return false;
}

static void k32_FindFirstFileA(XCtx *c) {
    const char *pat = gstr(g_arg(c, 0));
    u32 fd_va = g_arg(c, 1);
    if (!pat || !fd_va) { set_last_err(2); ret_stdcall(c, 0xFFFFFFFFu, 8); return; }
    char norm[1024];
    strncpy(norm, pat, sizeof(norm) - 1); norm[sizeof(norm) - 1] = '\0';
    for (char *q = norm; *q; q++) if (*q == '\\') *q = '/';
    char *slash = strrchr(norm, '/');
    char dir_part[1024], pat_part[256];
    if (slash) {
        *slash = '\0';
        bayo_resolve_path(norm, dir_part, sizeof(dir_part), false);
        strncpy(pat_part, slash + 1, sizeof(pat_part) - 1);
    } else {
        snprintf(dir_part, sizeof(dir_part), "%s", g_game_dir);
        strncpy(pat_part, norm, sizeof(pat_part) - 1);
    }
    pat_part[sizeof(pat_part) - 1] = '\0';
    if (strcmp(pat_part, "*.*") == 0) strcpy(pat_part, "*");

    DIR *d = opendir(dir_part);
    if (!d) {
        fprintf(stderr, "[k32] FindFirstFileA(\"%s\") -> opendir(\"%s\") FAILED\n", pat, dir_part);
        set_last_err(2); ret_stdcall(c, 0xFFFFFFFFu, 8); return;
    }
    WinFind *wf = (WinFind *)calloc(1, sizeof(WinFind));
    wf->dir = d;
    strncpy(wf->pattern, pat_part, sizeof(wf->pattern) - 1);
    strncpy(wf->dir_path, dir_part, sizeof(wf->dir_path) - 1);
    if (!fill_find_data(wf, fd_va)) {
        fprintf(stderr, "[k32] FindFirstFileA(\"%s\") -> no match in \"%s\" for \"%s\"\n", pat, dir_part, pat_part);
        closedir(d); free(wf);
        set_last_err(2);
        ret_stdcall(c, 0xFFFFFFFFu, 8);
        return;
    }
    fprintf(stderr, "[k32] FindFirstFileA(\"%s\") -> FOUND \"%s\"\n", pat, (char *)gptr(fd_va + 44));
    u32 h = alloc_handle(HK_FIND);
    get_handle(h)->u.fnd = wf;
    ret_stdcall(c, h, 8);
}

static void k32_FindNextFileA(XCtx *c) {
    WinHandle *wh = get_handle(g_arg(c, 0));
    u32 fd_va = g_arg(c, 1);
    if (wh && wh->kind == HK_FIND && fd_va && fill_find_data(wh->u.fnd, fd_va)) {
        ret_stdcall(c, 1, 8);
        return;
    }
    set_last_err(18); /* ERROR_NO_MORE_FILES */
    ret_stdcall(c, 0, 8);
}

static void k32_FindClose(XCtx *c) {
    u32 h = g_arg(c, 0);
    WinHandle *wh = get_handle(h);
    if (wh && wh->kind == HK_FIND) {
        closedir(wh->u.fnd->dir);
        free(wh->u.fnd);
        wh->kind = HK_NONE;
    }
    ret_stdcall(c, 1, 4);
}

static void k32_CloseHandle(XCtx *c) {
    u32 h = g_arg(c, 0);
    WinHandle *wh = get_handle(h);
    if (wh) {
        switch (wh->kind) {
            case HK_FILE: close(wh->u.fd); break;
            case HK_EVENT: pthread_cond_destroy(&wh->u.ev->cond); pthread_mutex_destroy(&wh->u.ev->mtx); free(wh->u.ev); break;
            case HK_SEMAPHORE: pthread_cond_destroy(&wh->u.sem->cond); pthread_mutex_destroy(&wh->u.sem->mtx); free(wh->u.sem); break;
            case HK_FIND: closedir(wh->u.fnd->dir); free(wh->u.fnd); break;
            default: break;
        }
        wh->kind = HK_NONE;
    }
    ret_stdcall(c, 1, 4);
}

/* ============================================================================
 * Memory, Timing, System Info, Modules, Atomics, Misc
 * ============================================================================ */
static void k32_HeapCreate(XCtx *c) { ret_stdcall(c, 0x00010000u, 12); }
static void k32_HeapDestroy(XCtx *c) { ret_stdcall(c, 1, 4); }
static void k32_HeapSetInformation(XCtx *c) { ret_stdcall(c, 1, 16); }
static void k32_HeapAlloc(XCtx *c) {
    u32 flags = g_arg(c, 1);
    u32 sz    = g_arg(c, 2);
    u32 p = (flags & 8u) ? bayo_calloc(1, sz) : bayo_malloc(sz); /* HEAP_ZERO_MEMORY = 8 */
    ret_stdcall(c, p, 12);
}
static void k32_HeapFree(XCtx *c) {
    bayo_free(g_arg(c, 2));
    ret_stdcall(c, 1, 12);
}
static void k32_GlobalAlloc(XCtx *c) {
    u32 flags = g_arg(c, 0), sz = g_arg(c, 1);
    u32 p = (flags & 0x40u) ? bayo_calloc(1, sz) : bayo_malloc(sz);
    ret_stdcall(c, p, 8);
}
static void k32_GlobalFree(XCtx *c) { bayo_free(g_arg(c, 0)); ret_stdcall(c, 0, 4); }
static void k32_GlobalSize(XCtx *c) { ret_stdcall(c, bayo_msize(g_arg(c, 0)), 4); }

static u64 mach_ticks_ns(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom) mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom;
}
static void k32_QueryPerformanceCounter(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) M64(out) = mach_ticks_ns() / 100ull; /* 10 MHz tick */
    ret_stdcall(c, 1, 4);
}
static void k32_QueryPerformanceFrequency(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) M64(out) = 10000000ull; /* 10 MHz */
    ret_stdcall(c, 1, 4);
}
static void k32_GetTickCount(XCtx *c) {
    ret_stdcall(c, (u32)(mach_ticks_ns() / 1000000ull), 0);
}
static void k32_GetSystemTimeAsFileTime(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) {
        struct timeval tv; gettimeofday(&tv, NULL);
        u64 ft = ((u64)tv.tv_sec + 11644473600ull) * 10000000ull + (u64)tv.tv_usec * 10ull;
        M64(out) = ft;
    }
    ret_stdcall(c, 0, 4);
}
static void k32_GetLocalTime(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) {
        time_t now = time(NULL);
        struct tm t; localtime_r(&now, &t);
        M16(out + 0)  = (u16)(t.tm_year + 1900);
        M16(out + 2)  = (u16)(t.tm_mon + 1);
        M16(out + 4)  = (u16)t.tm_wday;
        M16(out + 6)  = (u16)t.tm_mday;
        M16(out + 8)  = (u16)t.tm_hour;
        M16(out + 10) = (u16)t.tm_min;
        M16(out + 12) = (u16)t.tm_sec;
        M16(out + 14) = 0;
    }
    ret_stdcall(c, 0, 4);
}
static void k32_Sleep(XCtx *c) {
    u32 ms = g_arg(c, 0);
    if (ms == 0) {
        sched_yield();
    } else if (ms <= 50) {
        /* Precision wake via mach_wait_until to avoid macOS usleep timer coalescing spikes */
        static mach_timebase_info_data_t tb = {0, 0};
        if (!tb.denom) mach_timebase_info(&tb);
        u64 ns = (u64)ms * 1000000ull;
        u64 dt = ns * tb.denom / tb.numer;
        mach_wait_until(mach_absolute_time() + dt);
    } else {
        usleep((useconds_t)ms * 1000u);
    }
    ret_stdcall(c, 0, 4);
}
static void k32_SleepEx(XCtx *c) {
    u32 ms = g_arg(c, 0);
    if (ms == 0) {
        sched_yield();
    } else if (ms <= 50) {
        static mach_timebase_info_data_t tb = {0, 0};
        if (!tb.denom) mach_timebase_info(&tb);
        u64 ns = (u64)ms * 1000000ull;
        u64 dt = ns * tb.denom / tb.numer;
        mach_wait_until(mach_absolute_time() + dt);
    } else {
        usleep((useconds_t)ms * 1000u);
    }
    ret_stdcall(c, 0, 8);
}

static void k32_GetLastError(XCtx *c) { ret_stdcall(c, g_last_error, 0); }
static void k32_SetLastError(XCtx *c) { set_last_err(g_arg(c, 0)); ret_stdcall(c, 0, 4); }
static void k32_EncodePointer(XCtx *c) { ret_stdcall(c, g_arg(c, 0) ^ 0xA55A1234u, 4); }
static void k32_DecodePointer(XCtx *c) { ret_stdcall(c, g_arg(c, 0) ^ 0xA55A1234u, 4); }
static void k32_IsDebuggerPresent(XCtx *c) { ret_stdcall(c, 0, 0); }
static void k32_IsProcessorFeaturePresent(XCtx *c) {
    u32 feat = g_arg(c, 0);
    /* PF_XMMI_INSTRUCTIONS_AVAILABLE=6, PF_XMMI64_INSTRUCTIONS_AVAILABLE=10, PF_COMPARE_EXCHANGE_DOUBLE=2 */
    u32 ok = (feat == 2 || feat == 6 || feat == 10 || feat == 12) ? 1u : 0u;
    ret_stdcall(c, ok, 4);
}
static void k32_GetSystemInfo(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) {
        memset(gptr(out), 0, 36);
        M32(out + 4)  = 4096u;      /* dwPageSize */
        M32(out + 8)  = 0x00010000u;
        M32(out + 12) = 0x7FFEFFFFu;
        M32(out + 16) = 0xFFu;
        M32(out + 20) = 8u;         /* dwNumberOfProcessors */
        M32(out + 24) = 586u;
        M32(out + 28) = 65536u;
    }
    ret_stdcall(c, 0, 4);
}
static void k32_GlobalMemoryStatusEx(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) {
        M32(out + 4)  = 25u;                   /* dwMemoryLoad */
        M64(out + 8)  = 16ull * 1024 * 1024 * 1024; /* ullTotalPhys */
        M64(out + 16) = 12ull * 1024 * 1024 * 1024; /* ullAvailPhys */
        M64(out + 24) = 16ull * 1024 * 1024 * 1024;
        M64(out + 32) = 12ull * 1024 * 1024 * 1024;
        M64(out + 40) = 0x80000000ull;         /* ullTotalVirtual (2GB) */
        M64(out + 48) = 0x70000000ull;         /* ullAvailVirtual */
    }
    ret_stdcall(c, 1, 4);
}

static void k32_GetModuleHandleA(XCtx *c) {
    const char *name = gstr(g_arg(c, 0));
    if (!name || !name[0]) { ret_stdcall(c, BAYO_IMAGE_BASE, 4); return; }
    /* Return a synthetic handle tagging the DLL name */
    u32 h = bayo_strdup(name);
    ret_stdcall(c, h, 4);
}
static void k32_LoadLibraryA(XCtx *c) {
    const char *name = gstr(g_arg(c, 0));
    if (!name) { ret_stdcall(c, 0, 4); return; }
    fprintf(stderr, "[k32] LoadLibraryA(\"%s\")\n", name);
    /* Return synthetic module handle holding the DLL name */
    ret_stdcall(c, bayo_strdup(name), 4);
}
static void k32_LoadLibraryExA(XCtx *c) {
    const char *name = gstr(g_arg(c, 0));
    fprintf(stderr, "[k32] LoadLibraryExA(\"%s\")\n", name ? name : "NULL");
    ret_stdcall(c, name ? bayo_strdup(name) : 0, 12);
}
static void k32_FreeLibrary(XCtx *c) { ret_stdcall(c, 1, 4); }
static void k32_GetProcAddress(XCtx *c) {
    u32 hmod = g_arg(c, 0);
    const char *proc = gstr(g_arg(c, 1));
    const char *dll = (hmod == BAYO_IMAGE_BASE || !hmod) ? "Bayonetta.exe" : gstr(hmod);
    if (!proc) { ret_stdcall(c, 0, 8); return; }
    u32 va = bayo_resolve_dynamic_import(dll ? dll : "kernel32.dll", proc);
    ret_stdcall(c, va, 8);
}
static void k32_GetModuleFileNameA(XCtx *c) {
    u32 buf = g_arg(c, 1), sz = g_arg(c, 2);
    const char *path = "C:\\Bayonetta\\Bayonetta.exe";
    u32 n = (u32)strlen(path);
    if (n >= sz && sz > 0) n = sz - 1;
    if (buf && sz) { memcpy(gptr(buf), path, n); M8(buf + n) = 0; }
    ret_stdcall(c, n, 12);
}
static void k32_GetCurrentDirectoryA(XCtx *c) {
    u32 sz = g_arg(c, 0), buf = g_arg(c, 1);
    const char *dir = "C:\\Bayonetta";
    u32 n = (u32)strlen(dir);
    if (buf && sz > n) { memcpy(gptr(buf), dir, n + 1); ret_stdcall(c, n, 8); }
    else ret_stdcall(c, n + 1, 8);
}
static void k32_SetCurrentDirectoryA(XCtx *c) {
    const char *p = gstr(g_arg(c, 0));
    if (p) {
        char mac[1024];
        if (bayo_resolve_path(p, mac, sizeof(mac), false)) chdir(mac);
    }
    ret_stdcall(c, 1, 4);
}
static void k32_GetSystemDirectoryA(XCtx *c) {
    u32 buf = g_arg(c, 0), sz = g_arg(c, 1);
    const char *s = "C:\\Windows\\System32";
    u32 n = (u32)strlen(s);
    if (buf && sz > n) memcpy(gptr(buf), s, n + 1);
    ret_stdcall(c, n, 8);
}
static void k32_ExpandEnvironmentStringsA(XCtx *c) {
    const char *src = gstr(g_arg(c, 0));
    u32 dst = g_arg(c, 1), sz = g_arg(c, 2);
    if (!src) { ret_stdcall(c, 0, 12); return; }
    u32 n = (u32)strlen(src);
    if (dst && sz > n) memcpy(gptr(dst), src, n + 1);
    ret_stdcall(c, n + 1, 12);
}
static void k32_lstrlenA(XCtx *c) {
    const char *s = gstr(g_arg(c, 0));
    ret_stdcall(c, s ? (u32)strlen(s) : 0u, 4);
}
static void k32_GetStartupInfoW(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) { memset(gptr(out), 0, 68); M32(out) = 68; }
    ret_stdcall(c, 0, 4);
}
static void k32_GetStdHandle(XCtx *c) { ret_stdcall(c, g_arg(c, 0), 4); }
static void k32_GetFileType(XCtx *c) { ret_stdcall(c, 1u /* FILE_TYPE_DISK */, 4); }
static void k32_PeekNamedPipe(XCtx *c) { ret_stdcall(c, 0, 24); }
static void k32_CreateProcessA(XCtx *c) { ret_stdcall(c, 0, 40); }
static void k32_GetExitCodeProcess(XCtx *c) {
    u32 out = g_arg(c, 1); if (out) M32(out) = 0;
    ret_stdcall(c, 1, 8);
}
static void k32_TerminateProcess(XCtx *c) { exit((int)g_arg(c, 1)); }
static void k32_SetUnhandledExceptionFilter(XCtx *c) { ret_stdcall(c, 0, 4); }
static void k32_UnhandledExceptionFilter(XCtx *c) { ret_stdcall(c, 0, 4); }
static void k32_RaiseException(XCtx *c) {
    u32 code = g_arg(c, 0), flags = g_arg(c, 1);
    /* 0x406D1388 is the benign MSVC SetThreadName debugger notification exception */
    if (code != 0x406D1388u) {
        fprintf(stderr, "[k32] RaiseException(code=0x%08x flags=0x%08x)\n", code, flags);
    }
    ret_stdcall(c, 0, 16);
}
static void k32_FormatMessageA(XCtx *c) { ret_stdcall(c, 0, 28); }
static void k32_VerSetConditionMask(XCtx *c) { ret_stdcall(c, 0, 16); }
static void k32_VerifyVersionInfoA(XCtx *c) { ret_stdcall(c, 1, 12); }

/* Interlocked atomics */
static void k32_InterlockedIncrement(XCtx *c) {
    u32 *p = (u32 *)gptr(g_arg(c, 0));
    u32 r = __atomic_add_fetch(p, 1u, __ATOMIC_SEQ_CST);
    ret_stdcall(c, r, 4);
}
static void k32_InterlockedDecrement(XCtx *c) {
    u32 *p = (u32 *)gptr(g_arg(c, 0));
    u32 r = __atomic_sub_fetch(p, 1u, __ATOMIC_SEQ_CST);
    ret_stdcall(c, r, 4);
}
static void k32_InterlockedExchange(XCtx *c) {
    u32 *p = (u32 *)gptr(g_arg(c, 0));
    u32 v = g_arg(c, 1);
    u32 r = __atomic_exchange_n(p, v, __ATOMIC_SEQ_CST);
    ret_stdcall(c, r, 8);
}
static void k32_InterlockedExchangeAdd(XCtx *c) {
    u32 *p = (u32 *)gptr(g_arg(c, 0));
    u32 v = g_arg(c, 1);
    u32 r = __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST);
    ret_stdcall(c, r, 8);
}
static void k32_InterlockedCompareExchange(XCtx *c) {
    u32 *p = (u32 *)gptr(g_arg(c, 0));
    u32 exch = g_arg(c, 1);
    u32 comp = g_arg(c, 2);
    u32 expected = comp;
    __atomic_compare_exchange_n(p, &expected, exch, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    ret_stdcall(c, expected, 12);
}

/* ============================================================================
 * ADVAPI32 (Registry + WinCrypt), SHELL32, WINMM
 * ============================================================================ */
static void adv_RegOpenKeyExA(XCtx *c) {
    u32 out_hk = g_arg(c, 4);
    if (out_hk) M32(out_hk) = 0x5E6A0001u;
    ret_stdcall(c, 0, 20); /* ERROR_SUCCESS */
}
static void adv_RegCreateKeyExA(XCtx *c) {
    u32 out_hk = g_arg(c, 7);
    if (out_hk) M32(out_hk) = 0x5E6A0001u;
    ret_stdcall(c, 0, 36);
}
static void adv_RegQueryValueExA(XCtx *c) {
    const char *val = gstr(g_arg(c, 1));
    u32 type_va = g_arg(c, 3), data_va = g_arg(c, 4), cb_va = g_arg(c, 5);
    /* HKCU\Software\SEGA\Bayonetta\PreserveAspect (read by xf_00c56780).
     * The engine only has a 16:9 projection: with PreserveAspect = 0 it simply
     * stretches the 16:9 image over the whole backbuffer (circles become
     * ellipses on 16:10 Mac panels). Default to 1 = correct 16:9 aspect with
     * black bars, exactly like Windows; BAYO_STRETCH=1 restores the stretch. */
    if (val && strcasecmp(val, "PreserveAspect") == 0) {
        const char *st = getenv("BAYO_STRETCH");
        u32 preserve = (st && atoi(st) != 0) ? 0u : 1u;
        if (type_va) M32(type_va) = 4u; /* REG_DWORD */
        if (data_va && cb_va && M32(cb_va) >= 4) M32(data_va) = preserve;
        if (cb_va) M32(cb_va) = 4u;
        ret_stdcall(c, 0, 24);
        return;
    }
    ret_stdcall(c, 2u /* ERROR_FILE_NOT_FOUND */, 24);
}
static void adv_CryptAcquireContextA(XCtx *c) {
    u32 out = g_arg(c, 0); if (out) M32(out) = 0xC0DE0001u;
    ret_stdcall(c, 1, 20);
}
static void adv_CryptReleaseContext(XCtx *c) { ret_stdcall(c, 1, 8); }
static void adv_CryptGenRandom(XCtx *c) {
    u32 len = g_arg(c, 1); void *buf = gptr(g_arg(c, 2));
    if (buf && len) arc4random_buf(buf, len);
    ret_stdcall(c, 1, 12);
}
static void adv_CryptCreateHash(XCtx *c) {
    u32 out = g_arg(c, 4); if (out) M32(out) = 0xC0DE0002u;
    ret_stdcall(c, 1, 20);
}
static void adv_CryptHashData(XCtx *c) { ret_stdcall(c, 1, 16); }
static void adv_CryptGetHashParam(XCtx *c) { ret_stdcall(c, 1, 20); }
static void adv_CryptDestroyHash(XCtx *c) { ret_stdcall(c, 1, 4); }
static void adv_CryptImportKey(XCtx *c) { ret_stdcall(c, 1, 24); }
static void adv_CryptEncrypt(XCtx *c) { ret_stdcall(c, 1, 28); }
static void adv_CryptDestroyKey(XCtx *c) { ret_stdcall(c, 1, 4); }

static void sh32_SHGetSpecialFolderPathA(XCtx *c) {
    u32 buf = g_arg(c, 1);
    if (buf) {
        /* Bayonetta appends "\\Bayonetta\\..." so return the parent of g_save_dir */
        char parent[1024];
        strncpy(parent, g_save_dir, sizeof(parent) - 1);
        parent[sizeof(parent) - 1] = '\0';
        char *slash = strrchr(parent, '/');
        if (slash && slash != parent) *slash = '\0';
        strncpy((char *)gptr(buf), parent, 259);
    }
    ret_stdcall(c, 1, 16);
}

static void winmm_timeGetTime(XCtx *c) {
    ret_stdcall(c, (u32)(mach_ticks_ns() / 1000000ull), 0);
}
static void winmm_timeBeginPeriod(XCtx *c) { ret_stdcall(c, 0, 4); }
static void winmm_timeEndPeriod(XCtx *c)   { ret_stdcall(c, 0, 4); }

/* ============================================================================
 * Registration
 * ============================================================================ */
void bayo_register_kernel32(void) {
#define K(name) bayo_register_import("KERNEL32.dll", #name, k32_##name)
    K(DecodePointer); K(EncodePointer); K(ExpandEnvironmentStringsA);
    K(GetStdHandle); K(GetFileType); K(WaitForMultipleObjects); K(PeekNamedPipe);
    K(InterlockedCompareExchange); K(GetCurrentProcessId); K(FormatMessageA);
    K(GetSystemDirectoryA); K(VerSetConditionMask); K(VerifyVersionInfoA);
    K(SetLastError); K(WaitForSingleObject); K(SuspendThread); K(HeapSetInformation);
    K(GetStartupInfoW); K(SetUnhandledExceptionFilter); K(IsProcessorFeaturePresent);
    K(OpenThread); K(ResumeThread); K(GetCurrentThreadId); K(Sleep); K(WriteFile);
    K(GetSystemTimeAsFileTime); K(DeleteCriticalSection); K(InitializeCriticalSection);
    K(SetCriticalSectionSpinCount); K(GetModuleFileNameA); K(GetModuleHandleA);
    K(LoadLibraryA); K(GetProcAddress); K(SleepEx); K(InterlockedDecrement);
    K(InterlockedIncrement); K(IsDebuggerPresent); K(SetCurrentDirectoryA);
    K(GetCurrentDirectoryA); K(lstrlenA); K(CreateProcessA); K(GetExitCodeProcess);
    K(CloseHandle); K(LeaveCriticalSection); K(EnterCriticalSection);
    K(GlobalMemoryStatusEx); K(HeapDestroy); K(HeapAlloc); K(HeapFree);
    K(QueryPerformanceCounter); K(QueryPerformanceFrequency); K(TerminateProcess);
    K(UnhandledExceptionFilter); K(TerminateThread); K(SetThreadPriorityBoost);
    K(SetThreadPriority); K(FreeLibrary); K(GetExitCodeThread); K(GetSystemInfo);
    K(SetEndOfFile); K(MoveFileA); K(SetFilePointer); K(FlushFileBuffers);
    K(GetFileAttributesA); K(CreateEventA); K(SetEvent); K(ResetEvent);
    K(InterlockedExchange); K(InterlockedExchangeAdd); K(LoadLibraryExA);
    K(CreateFileA); K(SetThreadAffinityMask); K(GetCurrentThread);
    K(GetThreadPriority); K(GetCurrentProcess); K(GetProcessAffinityMask);
    K(RaiseException); K(GetTickCount); K(DeleteFileA); K(CreateDirectoryA);
    K(GetOverlappedResult); K(GetLastError); K(GetFileSize); K(GlobalAlloc);
    K(GlobalSize); K(ReadFile); K(GlobalFree); K(FindFirstFileA); K(FindNextFileA);
    K(FindClose); K(ReleaseSemaphore); K(CreateSemaphoreA); K(GetLocalTime);
    K(HeapCreate);
    /* Bonus dynamic lookup */
    K(InitializeCriticalSectionAndSpinCount);
#undef K

#define A(name) bayo_register_import("ADVAPI32.dll", #name, adv_##name)
    A(RegQueryValueExA); A(CryptReleaseContext); A(CryptGenRandom);
    A(RegOpenKeyExA); A(RegCreateKeyExA); A(CryptImportKey); A(CryptEncrypt);
    A(CryptDestroyKey); A(CryptGetHashParam); A(CryptDestroyHash);
    A(CryptHashData); A(CryptCreateHash); A(CryptAcquireContextA);
#undef A

    bayo_register_import("SHELL32.dll", "SHGetSpecialFolderPathA", sh32_SHGetSpecialFolderPathA);
    bayo_register_import("WINMM.dll", "timeGetTime", winmm_timeGetTime);
    bayo_register_import("WINMM.dll", "timeBeginPeriod", winmm_timeBeginPeriod);
    bayo_register_import("WINMM.dll", "timeEndPeriod", winmm_timeEndPeriod);
}
