/* bayo_rt.h - Core Bayonetta macOS ARM64 static recompilation runtime.
 *
 * Guest 32-bit virtual address space layout inside 4 GB xrc_mem arena:
 *   0x00400000 .. 0x05DB8000 : Bayonetta.exe PE32 image (.text, .rdata, .data, .rsrc)
 *   0x06000000 .. 0xBFFFFFFF : Guest dynamic heap (bump + dlmalloc/freelist allocator)
 *   0xC0000000 .. 0xCFFFFFFF : Guest thread stacks & TEBs (each thread gets 2 MB stack + 4 KB TEB)
 *   0xD0000000 .. 0xDFFFFFFF : Guest COM vtable objects & shims (D3D9Ex, WASAPI, DInput8, Steam)
 *   0xE0000000 .. 0xEFFFFFFF : Guest synthetic thunks / COM method dispatch stubs
 *   0xFF000000 .. 0xFF0FFFFF : PE Import stubs (each IAT entry points to IMP_BASE + slot * 16)
 */
#ifndef BAYO_RT_H
#define BAYO_RT_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "xrc_rt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Address space constants */
#define BAYO_IMAGE_BASE    0x00400000u
#define BAYO_HEAP_BASE     0x08000000u
#define BAYO_HEAP_SIZE     0x78000000u  /* ~1.87 GB guest heap */
#define BAYO_STACK_BASE    0xC0000000u
#define BAYO_STACK_STRIDE  0x00200000u  /* 2 MB per guest thread */
#define BAYO_TEB_BASE      0xCE000000u
#define BAYO_TEB_STRIDE    0x00004000u  /* 16 KB per guest TEB + TLS */
#define BAYO_COM_BASE      0xD0000000u
#define BAYO_COM_THUNK     0xE0000000u
#define BAYO_IMP_BASE      0xFF000000u
#define BAYO_TRAMP_RET     0xFFFFF000u  /* Sentinel return address when host calls guest callback */

/* Global runtime paths */
extern char g_game_dir[1024];
extern char g_save_dir[1024];
extern int  g_trace_imports;
extern int  g_trace_d3d9;

/* Guest memory pointer helpers */
static inline void *gptr(u32 va) {
    return va ? (void *)(xrc_mem + va) : NULL;
}
static inline const char *gstr(u32 va) {
    return va ? (const char *)(xrc_mem + va) : NULL;
}
static inline u32 g_arg(XCtx *c, int idx) {
    return M32(c->esp + 4u + (u32)(idx * 4));
}
static inline u64 g_arg64(XCtx *c, int idx) {
    return M64(c->esp + 4u + (u32)(idx * 4));
}
static inline float g_argf(XCtx *c, int idx) {
    return MF32(c->esp + 4u + (u32)(idx * 4));
}
static inline double g_argd(XCtx *c, int idx) {
    return MF64(c->esp + 4u + (u32)(idx * 4));
}

/* Calling convention return helpers */
static inline void ret_cdecl(XCtx *c, u32 eax_val) {
    c->eax = eax_val;
    c->eip = M32(c->esp);
    c->esp += 4u;
}
static inline void ret_stdcall(XCtx *c, u32 eax_val, u32 nbytes) {
    c->eax = eax_val;
    c->eip = M32(c->esp);
    c->esp += 4u + nbytes;
}
static inline void ret_cdecl_f(XCtx *c, double st0_val) {
    c->st0 = st0_val;
    c->eip = M32(c->esp);
    c->esp += 4u;
}

/* Guest heap allocator (thread-safe, 32-bit pointers inside xrc_mem) */
void  bayo_heap_init(void);
u32   bayo_malloc(u32 size);
u32   bayo_calloc(u32 count, u32 size);
u32   bayo_realloc(u32 ptr, u32 new_size);
void  bayo_free(u32 ptr);
u32   bayo_msize(u32 ptr);
u32   bayo_strdup(const char *s);
u32   bayo_alloc_com(u32 size); /* Bump-allocated persistent region for COM vtables/objects */

/* COM thunk registration: allocate a synthetic guest address that invokes native fn(ctx, user_data) */
typedef void (*BayoComFn)(XCtx *c, void *user_data);
u32   bayo_register_com_fn(BayoComFn fn, void *user_data, const char *debug_name);
u32   bayo_create_com_vtable(const BayoComFn *methods, int count, void *user_data, const char *iface_name);

/* Guest thread TEB / TLS initialization */
u32   bayo_init_thread_teb(u32 tid, u32 stack_base, u32 stack_top);
u32   bayo_alloc_thread_stack(u32 *out_base, u32 *out_top);

/* Call a guest function from host C/ObjC++ code (e.g. WndProc, thread entry, qsort comparator) */
u32   bayo_call_guest_stdcall(XCtx *parent, u32 func_va, int nargs, const u32 *args);
u32   bayo_call_guest_thiscall(XCtx *parent, u32 this_va, u32 func_va, int nargs, const u32 *args);
u32   bayo_call_guest_cdecl(XCtx *parent, u32 func_va, int nargs, const u32 *args);

/* PE32 loader & import registration */
typedef void (*BayoImportFn)(XCtx *c);
void  bayo_register_import(const char *dll_name, const char *func_name, BayoImportFn fn);
bool  bayo_load_pe(const char *exe_path);
u32   bayo_resolve_dynamic_import(const char *dll_name, const char *func_name);

/* Subsystem import registration entry points */
void  bayo_register_kernel32(void);
void  bayo_register_crt(void);
void  bayo_register_user32(void);
void  bayo_register_steam(void);
void  bayo_register_audio(void);
void  bayo_register_input(void);
void  bayo_register_d3d9(void);
void  bayo_register_d3dx9(void);

/* Case-insensitive Windows path -> macOS path resolver */
bool  bayo_resolve_path(const char *win_path, char *out_mac_path, size_t out_sz, bool for_write);

/* Runtime entry */
int   bayo_runtime_run(const char *exe_path);

#ifdef __cplusplus
}
#endif

#endif /* BAYO_RT_H */
