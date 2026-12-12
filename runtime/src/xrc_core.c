/* xrc_core.c - Guest 4 GB memory arena, thread-safe 32-bit guest heap,
 * PE32 loader & IAT binder, COM thunk dispatcher, and XRC runtime hooks.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <errno.h>
#include <pthread.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include "bayo_rt.h"

/* XRC required globals */
u8 *xrc_mem = NULL;
volatile int xrc_gil_waiters = 0;
XRC_THREAD XrcTls xrc_tls_v;
XRC_THREAD u32 xrc_seg_fs = 0;
XRC_THREAD u32 xrc_seg_gs = 0;

/* Runtime paths and trace flags */
char g_game_dir[1024] = ".";
char g_save_dir[1024] = ".";
int  g_trace_imports = 0;
int  g_trace_d3d9 = 0;

/* Manual overrides table from ovr_crt.c */
typedef struct XrcManual {
    u32 addr;
    XFn fn;
    const char *name;
} XrcManual;
extern const XrcManual xrc_manual_crt[];
extern const unsigned xrc_manual_crt_count;

/* ============================================================================
 * 1. Thread-safe 32-bit guest heap allocator (dlmalloc-style boundary tags)
 *    Operates entirely inside xrc_mem[BAYO_HEAP_BASE .. +BAYO_HEAP_SIZE].
 * ============================================================================ */
typedef struct HeapHdr {
    u32 size;      /* payload size in bytes (16-byte aligned), bit 0 = used */
    u32 prev_size; /* previous block total size (hdr + payload) */
    u32 next_free; /* guest VA of next free block in bin */
    u32 prev_free; /* guest VA of prev free block in bin */
} HeapHdr;         /* 16 bytes, ensures 16-byte SSE alignment for all payloads! */

#define HEAP_HDR_SZ   16u
#define HEAP_USED_BIT 1u
#define HEAP_SIZE_MSK (~15u)
#define HEAP_NBINS    32

static pthread_mutex_t g_heap_mtx = PTHREAD_MUTEX_INITIALIZER;
static u32 g_heap_bump = BAYO_HEAP_BASE;
static u32 g_heap_end  = BAYO_HEAP_BASE + BAYO_HEAP_SIZE;
static u32 g_heap_bins[HEAP_NBINS];
static u32 g_com_bump  = BAYO_COM_BASE;

static inline int heap_bin_index(u32 sz) {
    if (sz <= 32) return 0;
    int b = 0;
    u32 v = sz >> 5;
    while (v > 1 && b < HEAP_NBINS - 1) { v >>= 1; b++; }
    return b;
}

static inline HeapHdr *heap_hdr(u32 block_va) {
    return (HeapHdr *)(xrc_mem + block_va);
}

static void heap_bin_insert(u32 block_va, u32 payload_sz) {
    int b = heap_bin_index(payload_sz);
    HeapHdr *h = heap_hdr(block_va);
    u32 head = g_heap_bins[b];
    h->prev_free = 0;
    h->next_free = head;
    if (head) heap_hdr(head)->prev_free = block_va;
    g_heap_bins[b] = block_va;
}

static void heap_bin_remove(u32 block_va, u32 payload_sz) {
    int b = heap_bin_index(payload_sz);
    HeapHdr *h = heap_hdr(block_va);
    if (h->prev_free) heap_hdr(h->prev_free)->next_free = h->next_free;
    else g_heap_bins[b] = h->next_free;
    if (h->next_free) heap_hdr(h->next_free)->prev_free = h->prev_free;
    h->prev_free = h->next_free = 0;
}

void bayo_heap_init(void) {
    pthread_mutex_lock(&g_heap_mtx);
    g_heap_bump = BAYO_HEAP_BASE;
    g_com_bump  = BAYO_COM_BASE;
    memset(g_heap_bins, 0, sizeof(g_heap_bins));
    pthread_mutex_unlock(&g_heap_mtx);
}

u32 bayo_malloc(u32 size) {
    if (size == 0) size = 16;
    u32 want = (size + 15u) & ~15u;
    if (want < 16u) want = 16u;

    pthread_mutex_lock(&g_heap_mtx);

    /* Search free bins starting at want's bin */
    int start_bin = heap_bin_index(want);
    for (int b = start_bin; b < HEAP_NBINS; b++) {
        u32 cur = g_heap_bins[b];
        int steps = 0;
        while (cur && steps < 64) {
            HeapHdr *h = heap_hdr(cur);
            u32 bsz = h->size & HEAP_SIZE_MSK;
            if (bsz >= want) {
                heap_bin_remove(cur, bsz);
                /* Split if large remainder */
                if (bsz >= want + HEAP_HDR_SZ + 32u) {
                    u32 rem_va = cur + HEAP_HDR_SZ + want;
                    u32 rem_sz = bsz - want - HEAP_HDR_SZ;
                    HeapHdr *rh = heap_hdr(rem_va);
                    rh->size = rem_sz;
                    rh->prev_size = HEAP_HDR_SZ + want;
                    rh->next_free = rh->prev_free = 0;
                    u32 after_va = rem_va + HEAP_HDR_SZ + rem_sz;
                    if (after_va < g_heap_bump) {
                        heap_hdr(after_va)->prev_size = HEAP_HDR_SZ + rem_sz;
                    }
                    heap_bin_insert(rem_va, rem_sz);
                    h->size = want | HEAP_USED_BIT;
                } else {
                    h->size = bsz | HEAP_USED_BIT;
                }
                pthread_mutex_unlock(&g_heap_mtx);
                return cur + HEAP_HDR_SZ;
            }
            cur = h->next_free;
            steps++;
        }
    }

    /* Bump allocate new block */
    u32 total = HEAP_HDR_SZ + want;
    if (g_heap_bump + total > g_heap_end) {
        pthread_mutex_unlock(&g_heap_mtx);
        fprintf(stderr, "[bayo] FATAL: guest heap exhausted (requested %u bytes)\n", size);
        return 0;
    }
    u32 blk = g_heap_bump;
    g_heap_bump += total;
    HeapHdr *h = heap_hdr(blk);
    h->size = want | HEAP_USED_BIT;
    h->prev_size = 0;
    h->next_free = h->prev_free = 0;
    pthread_mutex_unlock(&g_heap_mtx);
    return blk + HEAP_HDR_SZ;
}

u32 bayo_calloc(u32 count, u32 size) {
    u64 tot = (u64)count * (u64)size;
    if (tot > 0x7FFFFFFFu) return 0;
    u32 p = bayo_malloc((u32)tot);
    if (p) memset(xrc_mem + p, 0, (size_t)tot);
    return p;
}

u32 bayo_msize(u32 ptr) {
    if (ptr < BAYO_HEAP_BASE + HEAP_HDR_SZ || ptr >= g_heap_end) return 0;
    return heap_hdr(ptr - HEAP_HDR_SZ)->size & HEAP_SIZE_MSK;
}

void bayo_free(u32 ptr) {
    if (!ptr) return;
    if (ptr < BAYO_HEAP_BASE + HEAP_HDR_SZ || ptr >= g_heap_end) return;
    pthread_mutex_lock(&g_heap_mtx);
    u32 blk = ptr - HEAP_HDR_SZ;
    HeapHdr *h = heap_hdr(blk);
    if (!(h->size & HEAP_USED_BIT)) {
        /* Double free guard */
        pthread_mutex_unlock(&g_heap_mtx);
        return;
    }
    u32 sz = h->size & HEAP_SIZE_MSK;
    h->size = sz;

    /* Forward coalesce with next block if free */
    u32 next_va = blk + HEAP_HDR_SZ + sz;
    if (next_va < g_heap_bump) {
        HeapHdr *nh = heap_hdr(next_va);
        if (!(nh->size & HEAP_USED_BIT)) {
            u32 nsz = nh->size & HEAP_SIZE_MSK;
            heap_bin_remove(next_va, nsz);
            sz += HEAP_HDR_SZ + nsz;
            h->size = sz;
            u32 nn_va = blk + HEAP_HDR_SZ + sz;
            if (nn_va < g_heap_bump) heap_hdr(nn_va)->prev_size = HEAP_HDR_SZ + sz;
        }
    }
    heap_bin_insert(blk, sz);
    pthread_mutex_unlock(&g_heap_mtx);
}

u32 bayo_realloc(u32 ptr, u32 new_size) {
    if (!ptr) return bayo_malloc(new_size);
    if (new_size == 0) { bayo_free(ptr); return 0; }
    u32 old_sz = bayo_msize(ptr);
    if (old_sz >= new_size) return ptr;
    u32 np = bayo_malloc(new_size);
    if (!np) return 0;
    memcpy(xrc_mem + np, xrc_mem + ptr, old_sz);
    bayo_free(ptr);
    return np;
}

u32 bayo_strdup(const char *s) {
    if (!s) return 0;
    size_t n = strlen(s) + 1;
    u32 p = bayo_malloc((u32)n);
    if (p) memcpy(xrc_mem + p, s, n);
    return p;
}

u32 bayo_alloc_com(u32 size) {
    size = (size + 15u) & ~15u;
    pthread_mutex_lock(&g_heap_mtx);
    u32 va = g_com_bump;
    g_com_bump += size;
    pthread_mutex_unlock(&g_heap_mtx);
    memset(xrc_mem + va, 0, size);
    return va;
}

/* ============================================================================
 * 2. Guest Thread Stacks & TEBs
 * ============================================================================ */
static pthread_mutex_t g_thr_alloc_mtx = PTHREAD_MUTEX_INITIALIZER;
static u32 g_next_thread_slot = 0;

u32 bayo_alloc_thread_stack(u32 *out_base, u32 *out_top) {
    pthread_mutex_lock(&g_thr_alloc_mtx);
    u32 slot = g_next_thread_slot++;
    pthread_mutex_unlock(&g_thr_alloc_mtx);
    u32 base = BAYO_STACK_BASE + slot * BAYO_STACK_STRIDE;
    u32 top  = base + BAYO_STACK_STRIDE - 0x1000u; /* 4 KB guard at top */
    if (out_base) *out_base = base;
    if (out_top)  *out_top  = top;
    return slot;
}

u32 bayo_init_thread_teb(u32 tid, u32 stack_base, u32 stack_top) {
    pthread_mutex_lock(&g_thr_alloc_mtx);
    u32 slot = tid & 0xFFu;
    u32 teb = BAYO_TEB_BASE + slot * BAYO_TEB_STRIDE;
    pthread_mutex_unlock(&g_thr_alloc_mtx);

    memset(xrc_mem + teb, 0, BAYO_TEB_STRIDE);
    M32(teb + 0x00u) = 0xFFFFFFFFu; /* SEH ExceptionList end */
    M32(teb + 0x04u) = stack_top;   /* StackBase (high address) */
    M32(teb + 0x08u) = stack_base;  /* StackLimit (low address) */
    M32(teb + 0x18u) = teb;         /* Self pointer (fs:[0x18]) */
    M32(teb + 0x20u) = 0x1000u;     /* UniqueProcess (PID) */
    M32(teb + 0x24u) = tid;         /* UniqueThread (TID) */
    M32(teb + 0x2Cu) = teb + 0x1000u; /* ThreadLocalStoragePointer */
    M32(teb + 0x30u) = teb + 0x2000u; /* PEB pointer (minimal) */
    M32(teb + 0x34u) = 0u;          /* LastErrorValue */

    /* Minimal PEB at teb + 0x2000 */
    u32 peb = teb + 0x2000u;
    M8(peb + 0x02u)  = 0u;          /* BeingDebugged = 0 */
    M32(peb + 0x08u) = BAYO_IMAGE_BASE;
    M32(peb + 0x18u) = 0x00010000u; /* ProcessHeap */

    xrc_tls_v.teb = teb;
    xrc_seg_fs = teb;
    xrc_seg_gs = 0;
    return teb;
}

/* ============================================================================
 * 3. Import Registry & COM Thunk Registry
 * ============================================================================ */
#define MAX_IMPORTS    1024
#define MAX_COM_THUNKS 16384

typedef struct ImportEntry {
    char dll[64];
    char name[128];
    BayoImportFn fn;
} ImportEntry;

static ImportEntry g_reg_imports[MAX_IMPORTS];
static int g_reg_import_cnt = 0;

typedef struct BoundImport {
    char dll[64];
    char name[128];
    BayoImportFn fn;
    u32 iat_va;
} BoundImport;

static BoundImport g_bound_imports[MAX_IMPORTS];
static int g_bound_import_cnt = 0;

typedef struct ComThunk {
    BayoComFn fn;
    void *user_data;
    const char *name;
} ComThunk;

static ComThunk g_com_thunks[MAX_COM_THUNKS];
static int g_com_thunk_cnt = 0;
static pthread_mutex_t g_com_mtx = PTHREAD_MUTEX_INITIALIZER;

static int strcasecmp_ascii(const char *a, const char *b) {
    while (*a && *b) {
        int ca = tolower((unsigned char)*a++);
        int cb = tolower((unsigned char)*b++);
        if (ca != cb) return ca - cb;
    }
    return tolower((unsigned char)*a) - tolower((unsigned char)*b);
}

void bayo_register_import(const char *dll_name, const char *func_name, BayoImportFn fn) {
    /* Overwrite if already registered */
    for (int i = 0; i < g_reg_import_cnt; i++) {
        if (strcasecmp_ascii(g_reg_imports[i].dll, dll_name) == 0 &&
            strcmp(g_reg_imports[i].name, func_name) == 0) {
            g_reg_imports[i].fn = fn;
            return;
        }
    }
    if (g_reg_import_cnt >= MAX_IMPORTS) {
        fprintf(stderr, "[bayo] FATAL: MAX_IMPORTS exceeded\n");
        abort();
    }
    ImportEntry *e = &g_reg_imports[g_reg_import_cnt++];
    strncpy(e->dll, dll_name, sizeof(e->dll) - 1);
    strncpy(e->name, func_name, sizeof(e->name) - 1);
    e->fn = fn;
}

static BayoImportFn find_registered_import(const char *dll, const char *name) {
    for (int i = 0; i < g_reg_import_cnt; i++) {
        if (strcasecmp_ascii(g_reg_imports[i].dll, dll) == 0 &&
            strcmp(g_reg_imports[i].name, name) == 0) {
            return g_reg_imports[i].fn;
        }
    }
    return NULL;
}

static void imp_unimplemented(XCtx *c) {
    /* Handled in xrc_dispatch using BoundImport index */
    fprintf(stderr, "[bayo] FATAL: unimplemented import called (esp=%08x)\n", c->esp);
    exit(127);
}

u32 bayo_resolve_dynamic_import(const char *dll_name, const char *func_name) {
    /* Check if already bound */
    for (int i = 0; i < g_bound_import_cnt; i++) {
        if (strcasecmp_ascii(g_bound_imports[i].dll, dll_name) == 0 &&
            strcmp(g_bound_imports[i].name, func_name) == 0) {
            return BAYO_IMP_BASE + (u32)i * 16u;
        }
    }
    BayoImportFn fn = find_registered_import(dll_name, func_name);
    if (!fn) {
        fprintf(stderr, "[bayo] GetProcAddress MISS: %s!%s\n", dll_name, func_name);
        return 0;
    }
    if (g_bound_import_cnt >= MAX_IMPORTS) return 0;
    int slot = g_bound_import_cnt++;
    strncpy(g_bound_imports[slot].dll, dll_name, 63);
    strncpy(g_bound_imports[slot].name, func_name, 127);
    g_bound_imports[slot].fn = fn;
    g_bound_imports[slot].iat_va = 0;
    return BAYO_IMP_BASE + (u32)slot * 16u;
}

u32 bayo_register_com_fn(BayoComFn fn, void *user_data, const char *debug_name) {
    pthread_mutex_lock(&g_com_mtx);
    if (g_com_thunk_cnt >= MAX_COM_THUNKS) {
        pthread_mutex_unlock(&g_com_mtx);
        fprintf(stderr, "[bayo] FATAL: MAX_COM_THUNKS exceeded\n");
        abort();
    }
    int id = g_com_thunk_cnt++;
    g_com_thunks[id].fn = fn;
    g_com_thunks[id].user_data = user_data;
    g_com_thunks[id].name = debug_name;
    pthread_mutex_unlock(&g_com_mtx);
    return BAYO_COM_THUNK + (u32)id * 16u;
}

u32 bayo_create_com_vtable(const BayoComFn *methods, int count, void *user_data, const char *iface_name) {
    u32 vt_va = bayo_alloc_com((u32)(count * 4));
    for (int i = 0; i < count; i++) {
        u32 thunk_va = bayo_register_com_fn(methods[i], user_data, iface_name);
        M32(vt_va + (u32)(i * 4)) = thunk_va;
    }
    return vt_va;
}

/* ============================================================================
 * 4. XRC Dispatcher & Host->Guest Call Trampoline
 * ============================================================================ */
static XFn translation_of(u32 a) {
    /* Check manual overrides first (only 6 entries!) */
    for (unsigned i = 0; i < xrc_manual_crt_count; i++) {
        if (xrc_manual_crt[i].addr == a) return xrc_manual_crt[i].fn;
    }
    unsigned lo = 0, hi = xrc_nfns;
    while (lo < hi) {
        unsigned m = (lo + hi) >> 1;
        if (xrc_fns[m].addr == a) return xrc_fns[m].fn;
        if (xrc_fns[m].addr < a) lo = m + 1;
        else hi = m;
    }
    return NULL;
}

void xrc_dispatch(XCtx *c, u32 t) {
    if (t == 0) {
        fprintf(stderr, "[bayo] FATAL: NULL function call (ret=%08x esp=%08x)\n", M32(c->esp), c->esp);
        abort();
    }
    /* 1. Synthetic PE Import stub */
    if (t >= BAYO_IMP_BASE && t < BAYO_IMP_BASE + (u32)g_bound_import_cnt * 16u) {
        int slot = (int)((t - BAYO_IMP_BASE) >> 4);
        BoundImport *bi = &g_bound_imports[slot];
        if (g_trace_imports) {
            fprintf(stderr, "[imp] %s!%s (ret=%08x a0=%08x a1=%08x a2=%08x)\n",
                    bi->dll, bi->name, M32(c->esp), g_arg(c, 0), g_arg(c, 1), g_arg(c, 2));
        }
        if (bi->fn) {
            bi->fn(c);
            return;
        }
        fprintf(stderr, "[bayo] FATAL: UNIMPLEMENTED IMPORT %s!%s called from %08x (a0=%08x a1=%08x a2=%08x a3=%08x)\n",
                bi->dll, bi->name, M32(c->esp), g_arg(c, 0), g_arg(c, 1), g_arg(c, 2), g_arg(c, 3));
        exit(126);
    }
    /* 2. Synthetic COM method thunk */
    if (t >= BAYO_COM_THUNK && t < BAYO_COM_THUNK + (u32)g_com_thunk_cnt * 16u) {
        int id = (int)((t - BAYO_COM_THUNK) >> 4);
        ComThunk *ct = &g_com_thunks[id];
        if (ct->fn) {
            ct->fn(c, ct->user_data);
            return;
        }
        fprintf(stderr, "[bayo] FATAL: NULL COM method in %s (id=%d ret=%08x)\n",
                ct->name ? ct->name : "?", id, M32(c->esp));
        exit(125);
    }
    /* 3. Translated Bayonetta.exe function */
    XFn f = translation_of(t);
    if (f) {
        f(c);
        return;
    }
    fprintf(stderr, "[bayo] FATAL: call to unknown guest address 0x%08x (ret=0x%08x esp=0x%08x)\n",
            t, M32(c->esp), c->esp);
    exit(127);
}

void xrc_dispatch_ic(XCtx *c, u32 t, XIc *ic) {
    u32 ra = M32(c->esp);
    XFn f = translation_of(t);
    if (f) {
        /* Thread-safe publication on ARM64: write fn BEFORE releasing addr! */
        if (__atomic_load_n(&ic->addr, __ATOMIC_RELAXED) == 0xffffffffu) {
            ic->imp = 0;
            ic->fn = f;
            __atomic_thread_fence(__ATOMIC_RELEASE);
            __atomic_store_n(&ic->addr, t, __ATOMIC_RELEASE);
        }
    }
    xrc_dispatch(c, t);
    if (c->eip != ra) xrc_bad_return(c, t);
}

void xrc_imp_enter(u32 slot) { (void)slot; }
void xrc_preempt(void) {}
void xrc_preempt_n(XCtx *c) { c->pre_n = 0; }
void xrc_spin_yield(void) { sched_yield(); }
void xrc_bad_return(XCtx *c, u32 t) {
    fprintf(stderr, "[bayo] FATAL: function 0x%08x returned to unexpected eip=0x%08x (esp=0x%08x)\n",
            t, c->eip, c->esp);
    exit(124);
}
void xrc_stack_bad(XCtx *c, u32 t, u32 esp, u32 want) {
    fprintf(stderr, "[bayo] FATAL: stack mismatch after 0x%08x: esp=0x%08x want=0x%08x\n", t, esp, want);
    exit(123);
}
void xrc_ud(XCtx *c, u32 a) {
    fprintf(stderr, "[bayo] FATAL: undefined instruction at 0x%08x (esp=0x%08x)\n", a, c->esp);
    exit(122);
}
void xrc_int(XCtx *c, u32 n) {
    fprintf(stderr, "[bayo] FATAL: unexpected int 0x%02x at eip=0x%08x\n", n, c->eip);
    exit(121);
}
void xrc_set_seg(XCtx *c, u32 seg, u32 sel) {
    (void)c; (void)seg; (void)sel;
}
void xrc_flbad(u32 addr) {
    fprintf(stderr, "[bayo] flag verify mismatch at 0x%08x\n", addr);
}

/* Host->Guest callback execution (e.g. WndProc, qsort comparator, thread start) */
u32 bayo_call_guest_stdcall(XCtx *parent, u32 func_va, int nargs, const u32 *args) {
    XCtx ctx;
    if (parent) {
        ctx = *parent;
    } else {
        memset(&ctx, 0, sizeof(ctx));
        u32 sb = 0, st = 0;
        bayo_alloc_thread_stack(&sb, &st);
        ctx.esp = st - 64u;
        ctx.fcw = 0x037fu;
        ctx.mxcsr = 0x1f80u;
    }
    /* Push arguments right-to-left */
    for (int i = nargs - 1; i >= 0; i--) {
        ctx.esp -= 4u;
        M32(ctx.esp) = args[i];
    }
    ctx.esp -= 4u;
    M32(ctx.esp) = BAYO_TRAMP_RET;
    xrc_dispatch(&ctx, func_va);
    if (parent) {
        parent->esp = ctx.esp;
        parent->eax = ctx.eax;
    }
    return ctx.eax;
}

u32 bayo_call_guest_thiscall(XCtx *parent, u32 this_va, u32 func_va, int nargs, const u32 *args) {
    XCtx ctx;
    if (parent) {
        ctx = *parent;
    } else {
        memset(&ctx, 0, sizeof(ctx));
        u32 sb = 0, st = 0;
        bayo_alloc_thread_stack(&sb, &st);
        ctx.esp = st - 64u;
        ctx.fcw = 0x037fu;
        ctx.mxcsr = 0x1f80u;
    }
    ctx.ecx = this_va;
    for (int i = nargs - 1; i >= 0; i--) {
        ctx.esp -= 4u;
        M32(ctx.esp) = args[i];
    }
    ctx.esp -= 4u;
    M32(ctx.esp) = BAYO_TRAMP_RET;
    xrc_dispatch(&ctx, func_va);
    return ctx.eax;
}

u32 bayo_call_guest_cdecl(XCtx *parent, u32 func_va, int nargs, const u32 *args) {
    u32 saved_esp = parent ? parent->esp : 0;
    u32 res = bayo_call_guest_stdcall(parent, func_va, nargs, args);
    if (parent) parent->esp = saved_esp;
    return res;
}

/* ============================================================================
 * 5. PE32 Loader (loads Bayonetta.exe at 0x00400000 and binds all 453 IAT slots)
 * ============================================================================ */
static u32 pe_rva_to_off(const u8 *pe, u32 rva, int nsec, u32 sec_off) {
    for (int i = 0; i < nsec; i++) {
        u32 o = sec_off + (u32)(i * 40);
        u32 vsz  = *(const u32 *)(pe + o + 8);
        u32 va   = *(const u32 *)(pe + o + 12);
        u32 rsz  = *(const u32 *)(pe + o + 16);
        u32 rptr = *(const u32 *)(pe + o + 20);
        u32 span = vsz > rsz ? vsz : rsz;
        if (rva >= va && rva < va + span) return rptr + (rva - va);
    }
    return 0;
}

bool bayo_load_pe(const char *exe_path) {
    FILE *f = fopen(exe_path, "rb");
    if (!f) {
        fprintf(stderr, "[bayo] cannot open %s: %s\n", exe_path, strerror(errno));
        return false;
    }
    fseek(f, 0, SEEK_END);
    long fsz = ftell(f);
    fseek(f, 0, SEEK_SET);
    u8 *pe = (u8 *)malloc((size_t)fsz);
    if (!pe || fread(pe, 1, (size_t)fsz, f) != (size_t)fsz) {
        fclose(f);
        free(pe);
        return false;
    }
    fclose(f);

    u32 lfanew = *(u32 *)(pe + 0x3C);
    u16 nsec   = *(u16 *)(pe + lfanew + 6);
    u16 optsz  = *(u16 *)(pe + lfanew + 20);
    u32 optoff = lfanew + 24;
    u32 imgbase = *(u32 *)(pe + optoff + 28);
    u32 hdrsz   = *(u32 *)(pe + optoff + 60);
    u32 secoff  = optoff + optsz;

    /* Copy PE headers */
    memcpy(xrc_mem + imgbase, pe, hdrsz);

    /* Map all PE sections (.text, .rdata, .data, .rsrc) */
    for (int i = 0; i < nsec; i++) {
        u32 o = secoff + (u32)(i * 40);
        u32 vsz  = *(u32 *)(pe + o + 8);
        u32 va   = *(u32 *)(pe + o + 12);
        u32 rsz  = *(u32 *)(pe + o + 16);
        u32 rptr = *(u32 *)(pe + o + 20);
        memset(xrc_mem + imgbase + va, 0, vsz);
        u32 copy_sz = rsz < vsz ? rsz : vsz;
        if (copy_sz && rptr + copy_sz <= (u32)fsz) {
            memcpy(xrc_mem + imgbase + va, pe + rptr, copy_sz);
        }
    }

    /* Bind PE Import Address Table (IAT) */
    u32 imp_rva = *(u32 *)(pe + optoff + 96 + 8);
    u32 imp_off = pe_rva_to_off(pe, imp_rva, nsec, secoff);
    int implemented = 0, missing = 0;
    while (1) {
        u32 orig_first = *(u32 *)(pe + imp_off + 0);
        u32 name_rva   = *(u32 *)(pe + imp_off + 12);
        u32 first_thunk = *(u32 *)(pe + imp_off + 16);
        if (!name_rva && !first_thunk) break;

        const char *dll = (const char *)(pe + pe_rva_to_off(pe, name_rva, nsec, secoff));
        u32 thunk_off = pe_rva_to_off(pe, orig_first ? orig_first : first_thunk, nsec, secoff);
        u32 idx = 0;
        while (1) {
            u32 val = *(u32 *)(pe + thunk_off + idx * 4);
            if (val == 0) break;
            char fname[128];
            if (val & 0x80000000u) {
                snprintf(fname, sizeof(fname), "Ord#%u", val & 0xFFFFu);
            } else {
                u32 hoff = pe_rva_to_off(pe, val, nsec, secoff);
                strncpy(fname, (const char *)(pe + hoff + 2), sizeof(fname) - 1);
                fname[sizeof(fname) - 1] = '\0';
            }
            BayoImportFn fn = find_registered_import(dll, fname);
            int slot = g_bound_import_cnt++;
            strncpy(g_bound_imports[slot].dll, dll, 63);
            strncpy(g_bound_imports[slot].name, fname, 127);
            g_bound_imports[slot].fn = fn;
            g_bound_imports[slot].iat_va = imgbase + first_thunk + idx * 4;

            /* Data imports (dereferenced as variables, not called as functions) */
            if (strcmp(fname, "_acmdln") == 0) {
                u32 var = bayo_alloc_com(8);
                M32(var) = bayo_strdup("Bayonetta.exe");
                M32(g_bound_imports[slot].iat_va) = var;
                implemented++;
            } else if (strcmp(fname, "_commode") == 0 || strcmp(fname, "_fmode") == 0 ||
                       strcmp(fname, "__sys_nerr") == 0 || strstr(fname, "_BADOFF") != NULL ||
                       strncmp(fname, "??_7", 4) == 0) {
                u32 var = bayo_alloc_com(64);
                if (strcmp(fname, "__sys_nerr") == 0) M32(var) = 43u;
                M32(g_bound_imports[slot].iat_va) = var;
                implemented++;
            } else {
                M32(g_bound_imports[slot].iat_va) = BAYO_IMP_BASE + (u32)slot * 16u;
                if (fn) implemented++;
                else missing++;
            }
            idx++;
        }
        imp_off += 20;
    }

    fprintf(stderr, "[bayo] Loaded %s at 0x%08x (%d sections, %d/%d imports implemented, %d stubs pending)\n",
            exe_path, imgbase, nsec, implemented, implemented + missing, missing);
    free(pe);
    return true;
}

/* ============================================================================
 * 6. Case-Insensitive Windows -> macOS Path Resolver
 * ============================================================================ */
static bool resolve_ci_component(const char *dir_path, const char *comp, char *out_name, size_t out_sz) {
    DIR *d = opendir(dir_path);
    if (!d) return false;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcasecmp_ascii(ent->d_name, comp) == 0) {
            strncpy(out_name, ent->d_name, out_sz - 1);
            out_name[out_sz - 1] = '\0';
            closedir(d);
            return true;
        }
    }
    closedir(d);
    return false;
}

bool bayo_resolve_path(const char *win_path, char *out_mac_path, size_t out_sz, bool for_write) {
    if (!win_path || !win_path[0]) return false;

    /* Copy and normalize backslashes to forward slashes */
    char norm[1024];
    size_t len = strlen(win_path);
    if (len >= sizeof(norm)) len = sizeof(norm) - 1;
    for (size_t i = 0; i < len; i++) {
        norm[i] = (win_path[i] == '\\') ? '/' : win_path[i];
    }
    norm[len] = '\0';

    /* Strip leading "./" */
    const char *p = norm;
    while (p[0] == '.' && p[1] == '/') p += 2;

    /* If it already starts with our macOS save/game dir, use directly */
    if (p[0] == '/' && (strncmp(p, g_game_dir, strlen(g_game_dir)) == 0 ||
                        strncmp(p, g_save_dir, strlen(g_save_dir)) == 0 ||
                        strncmp(p, "/Users/", 7) == 0 ||
                        strncmp(p, "/tmp/", 5) == 0)) {
        strncpy(out_mac_path, p, out_sz - 1);
        out_mac_path[out_sz - 1] = '\0';
        return true;
    }

    /* Strip Windows drive letter (e.g. C:/Bayonetta/... -> relative under g_game_dir) */
    if (isalpha((unsigned char)p[0]) && p[1] == ':') {
        p += 2;
        while (*p == '/') p++;
        if (strncasecmp(p, "Bayonetta/", 10) == 0) p += 10;
        else if (strcasecmp(p, "Bayonetta") == 0) p += 9;
    }

    /* Walk path components case-insensitively under a base dir */
    const char *bases[2] = { g_game_dir, NULL };
    char data_dir[1024];
    if (!for_write && strncasecmp(p, "data/", 5) != 0) {
        snprintf(data_dir, sizeof(data_dir), "%s/data", g_game_dir);
        bases[1] = data_dir;
    }

    char cur[1024];
    cur[0] = '\0';
    for (int bi = 0; bi < 2 && bases[bi]; bi++) {
        snprintf(cur, sizeof(cur), "%s", bases[bi]);
        char tmp[1024];
        strncpy(tmp, p, sizeof(tmp) - 1);
        tmp[sizeof(tmp) - 1] = '\0';

        char *tok = tmp;
        while (*tok) {
            while (*tok == '/') tok++;
            if (!*tok) break;
            char *slash = strchr(tok, '/');
            if (slash) *slash = '\0';

            char matched[256];
            if (resolve_ci_component(cur, tok, matched, sizeof(matched))) {
                size_t cl = strlen(cur);
                snprintf(cur + cl, sizeof(cur) - cl, "/%s", matched);
            } else {
                size_t cl = strlen(cur);
                snprintf(cur + cl, sizeof(cur) - cl, "/%s", tok);
            }
            if (!slash) break;
            tok = slash + 1;
        }
        struct stat st;
        if (stat(cur, &st) == 0) {
            strncpy(out_mac_path, cur, out_sz - 1);
            out_mac_path[out_sz - 1] = '\0';
            return true;
        }
        if (bi == 0) {
            /* Save primary path in case neither exists */
            strncpy(out_mac_path, cur, out_sz - 1);
            out_mac_path[out_sz - 1] = '\0';
        }
    }

    return true;
}

/* ============================================================================
 * 7. Runtime Entry
 * ============================================================================ */
int bayo_runtime_run(const char *exe_path) {
    /* 1. Reserve 4 GB flat guest address space + 64 KB safety guard */
    xrc_mem = (u8 *)mmap(NULL, (1ull << 32) + 0x10000ull,
                         PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (xrc_mem == MAP_FAILED) {
        fprintf(stderr, "[bayo] FATAL: failed to reserve 4 GB guest memory arena\n");
        return 1;
    }

    bayo_heap_init();

    /* 2. Register all native macOS subsystem shims */
    bayo_register_kernel32();
    bayo_register_crt();
    bayo_register_user32();
    bayo_register_steam();
    bayo_register_audio();
    bayo_register_input();
    bayo_register_d3d9();
    bayo_register_d3dx9();

    /* 3. Load Bayonetta.exe into guest memory at 0x00400000 and bind IAT */
    if (!bayo_load_pe(exe_path)) {
        return 1;
    }

    /* 4. Set up main thread stack + TEB */
    u32 sb = 0, st = 0;
    bayo_alloc_thread_stack(&sb, &st);
    bayo_init_thread_teb(1u, sb, st);

    XCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.esp = st - 64u;
    M32(ctx.esp) = BAYO_TRAMP_RET;
    ctx.fcw = 0x037fu;
    ctx.mxcsr = 0x1f80u;

    fprintf(stderr, "[bayo] Launching Bayonetta.exe entry point 0x%08x (native ARM64)...\n", xrc_entry);
    xrc_dispatch(&ctx, xrc_entry);
    fprintf(stderr, "[bayo] Entry point returned (eax=0x%08x)\n", ctx.eax);
    return (int)ctx.eax;
}
