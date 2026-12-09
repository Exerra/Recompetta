/* steam_shim.c - Offline native macOS shim for steam_api.dll (11 imports + interfaces).
 * Routes SteamRemoteStorage saves cleanly to ~/Library/Application Support/Bayonetta/,
 * returns English language, offline SteamUser/SteamFriends/SteamUserStats, and bridges
 * SteamController003 cleanly.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <stdbool.h>
#include <time.h>
#include "bayo_rt.h"

/* Generic COM/thiscall interface stubs (return 0 / 1 / string) */
static void st_ret0_0(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 0); }
static void st_ret0_4(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 4); }
static void st_ret0_8(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 8); }
static void st_ret0_12(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 12); }
static void st_ret1_0(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 0); }
static void st_ret1_4(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 4); }

/* Note: Steamworks C++ interfaces on 32-bit Windows use __thiscall (this in ECX, callee cleans stack)!
 * Wait: let's build generous 64-slot vtables for each requested Steam interface so any method index is safe. */
static u32 make_stub_iface(const char *name, BayoComFn custom_fn) {
    BayoComFn vt[64];
    for (int i = 0; i < 64; i++) vt[i] = custom_fn ? custom_fn : st_ret0_0;
    u32 vt_va = bayo_create_com_vtable(vt, 64, (void *)name, name);
    u32 obj_va = bayo_alloc_com(16);
    M32(obj_va) = vt_va;
    return obj_va;
}

/* Specific SteamApps008 methods */
static void sa_BIsSubscribed(XCtx *c, void *u)     { (void)u; ret_stdcall(c, 1, 0); }
static void sa_GetCurrentLang(XCtx *c, void *u)    { (void)u; static u32 s = 0; if (!s) s = bayo_strdup("english"); ret_stdcall(c, s, 0); }
static void sa_GetAvailLangs(XCtx *c, void *u)     { (void)u; static u32 s = 0; if (!s) s = bayo_strdup("english,japanese,french,italian,german,spanish"); ret_stdcall(c, s, 0); }
static void sa_BIsDlcInstalled(XCtx *c, void *u)   { (void)u; ret_stdcall(c, 1, 4); }

/* ----------------------------------------------------------------------------
 * Steam ID handling for save portability.
 *
 * Bayonetta embeds the owner's 64-bit CSteamID at offset 0x20 of system_data
 * and every dataNN slot, and the loader (xf_00c181a0 / xf_00c180b0) rejects a
 * save whose ID differs from ISteamUser::GetSteamID() (result code 5).
 * Saves copied over from Windows therefore failed validation against the old
 * hardcoded ID 0x0110000100000001.
 *
 * We now:
 *   1. Honour BAYO_STEAM_ID (decimal SteamID64 or 0x-hex) if set.
 *   2. Otherwise adopt the real SteamID found in the existing saves
 *      (system_data first, then the newest valid dataNN).
 *   3. Re-sign any valid save that carries a different ID (backed up first),
 *      so mixed Windows/macOS save folders all load.
 * ------------------------------------------------------------------------- */
#define BAYO_SAVE_MAGIC       0x20090217u
#define BAYO_SYSDATA_SIZE     0x690u
#define BAYO_SLOT_SIZE        0x11550u
#define BAYO_FAKE_STEAM_ID    0x0110000100000001ull

static u64 g_steam_id = 0;

static void save_checksum(const u8 *buf, u32 size, u32 out[3]) {
    u32 lo = 0, hi = 0, x = 0;
    for (u32 off = 0x20; off + 4 <= size; off += 4) {
        u32 w; memcpy(&w, buf + off, 4);
        lo += w & 0xFFFFu; hi += w >> 16; x ^= w;
    }
    out[0] = lo; out[1] = hi; out[2] = x;
}

/* Reads a save file; returns malloc'd buffer if it is a valid Bayonetta save. */
static u8 *read_valid_save(const char *path, u32 *out_size, time_t *out_mtime) {
    struct stat st;
    if (stat(path, &st) != 0) return NULL;
    if (st.st_size != BAYO_SYSDATA_SIZE && st.st_size != BAYO_SLOT_SIZE) return NULL;
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    u8 *buf = (u8 *)malloc((size_t)st.st_size);
    size_t n = buf ? fread(buf, 1, (size_t)st.st_size, f) : 0;
    fclose(f);
    if (n != (size_t)st.st_size) { free(buf); return NULL; }
    u32 magic, ck[3], stored[3];
    memcpy(&magic, buf, 4);
    memcpy(stored, buf + 0x0C, 12);
    save_checksum(buf, (u32)n, ck);
    if (magic != BAYO_SAVE_MAGIC || memcmp(ck, stored, 12) != 0) { free(buf); return NULL; }
    *out_size = (u32)n;
    if (out_mtime) *out_mtime = st.st_mtime;
    return buf;
}

static bool is_real_steam_id(u64 id) {
    /* Individual account in the public universe, excluding our old placeholder. */
    return (id >> 32) == 0x01100001u && (u32)id != 0 && id != BAYO_FAKE_STEAM_ID;
}

static void save_name(int idx, char *out, size_t cap) {
    if (idx < 0) snprintf(out, cap, "system_data");
    else snprintf(out, cap, "data%02d", idx);
}

static u64 detect_steam_id_from_saves(void) {
    u64 best = 0; time_t best_t = 0;
    for (int i = -1; i < 100; i++) {
        char nm[32], p[1200];
        save_name(i, nm, sizeof(nm));
        snprintf(p, sizeof(p), "%s/%s", g_save_dir, nm);
        u32 sz; time_t mt;
        u8 *b = read_valid_save(p, &sz, &mt);
        if (!b) continue;
        u64 id; memcpy(&id, b + 0x20, 8);
        free(b);
        if (!is_real_steam_id(id)) continue;
        if (i < 0) return id;                 /* system_data wins */
        if (!best || mt > best_t) { best = id; best_t = mt; }
    }
    return best;
}

static void resign_foreign_saves(u64 id) {
    char backup_dir[1200] = {0};
    for (int i = -1; i < 100; i++) {
        char nm[32], p[1200];
        save_name(i, nm, sizeof(nm));
        snprintf(p, sizeof(p), "%s/%s", g_save_dir, nm);
        u32 sz;
        u8 *b = read_valid_save(p, &sz, NULL);
        if (!b) continue;
        u64 cur; memcpy(&cur, b + 0x20, 8);
        if (cur == id) { free(b); continue; }
        if (!backup_dir[0]) {
            time_t now = time(NULL); struct tm tmv; localtime_r(&now, &tmv);
            char ts[32]; strftime(ts, sizeof(ts), "%Y%m%d-%H%M%S", &tmv);
            snprintf(backup_dir, sizeof(backup_dir), "%s/backup-%s", g_save_dir, ts);
            mkdir(backup_dir, 0755);
        }
        char bp[1300]; snprintf(bp, sizeof(bp), "%s/%s", backup_dir, nm);
        FILE *bf = fopen(bp, "wb");
        if (!bf) { free(b); continue; }
        fwrite(b, 1, sz, bf); fclose(bf);
        memcpy(b + 0x20, &id, 8);
        u32 ck[3]; save_checksum(b, sz, ck);
        memcpy(b + 0x0C, ck, 12);
        FILE *f = fopen(p, "wb");
        if (f) { fwrite(b, 1, sz, f); fclose(f); }
        fprintf(stderr, "[steam] Re-signed %s (SteamID %016llx -> %016llx), original backed up to %s\n",
                nm, (unsigned long long)cur, (unsigned long long)id, bp);
        free(b);
    }
}

u64 bayo_steam_id(void) {
    if (g_steam_id) return g_steam_id;
    const char *env = getenv("BAYO_STEAM_ID");
    const char *src = "default";
    if (env && *env) {
        unsigned long long v = strtoull(env, NULL, 0);
        if (v) { g_steam_id = (u64)v; src = "BAYO_STEAM_ID"; }
    }
    if (!g_steam_id) {
        u64 id = detect_steam_id_from_saves();
        if (id) { g_steam_id = id; src = "existing saves"; }
    }
    if (!g_steam_id) g_steam_id = BAYO_FAKE_STEAM_ID;
    fprintf(stderr, "[steam] Using SteamID %016llx (%s)\n", (unsigned long long)g_steam_id, src);
    resign_foreign_saves(g_steam_id);
    return g_steam_id;
}

/* Specific SteamUser019 methods */
static void su_BLoggedOn(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 0); }
static void su_GetSteamID(XCtx *c, void *u) {
    /* Returns CSteamID via hidden sret pointer in arg0 (MSVC 8-byte struct return) */
    (void)u;
    u32 out = g_arg(c, 0);
    if (out) M64(out) = bayo_steam_id();
    ret_stdcall(c, out, 4);
}

/* Specific SteamUtils008 methods */
static void sutil_GetAppID(XCtx *c, void *u) { (void)u; ret_stdcall(c, 460790u, 0); }

/* Specific SteamFriends015 methods */
static void sf_GetPersonaName(XCtx *c, void *u) {
    (void)u; static u32 s = 0; if (!s) s = bayo_strdup("Bayonetta"); ret_stdcall(c, s, 0);
}

/* Specific SteamRemoteStorage013 (native save files in g_save_dir!) */
static void srs_FileWrite(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    const void *buf = gptr(g_arg(c, 1));
    u32 sz = g_arg(c, 2);
    if (!fn || !buf) { ret_stdcall(c, 0, 12); return; }
    char p[1024]; snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
    FILE *f = fopen(p, "wb");
    if (!f) { ret_stdcall(c, 0, 12); return; }
    fwrite(buf, 1, sz, f); fclose(f);
    ret_stdcall(c, 1, 12);
}
static void srs_FileRead(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    void *buf = gptr(g_arg(c, 1));
    u32 sz = g_arg(c, 2);
    if (!fn || !buf) { ret_stdcall(c, 0, 12); return; }
    char p[1024]; snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
    FILE *f = fopen(p, "rb");
    if (!f) { ret_stdcall(c, 0, 12); return; }
    size_t n = fread(buf, 1, sz, f); fclose(f);
    ret_stdcall(c, (u32)n, 12);
}
static void srs_FileExists(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    char p[1024]; struct stat st;
    if (fn) { snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn); if (stat(p, &st) == 0) { ret_stdcall(c, 1, 4); return; } }
    ret_stdcall(c, 0, 4);
}
static void srs_GetFileSize(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    char p[1024]; struct stat st;
    if (fn) { snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn); if (stat(p, &st) == 0) { ret_stdcall(c, (u32)st.st_size, 4); return; } }
    ret_stdcall(c, 0, 4);
}
static void srs_IsCloudEnabled(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 0); }

/* Specific SteamClient017 interface factory */
static u32 g_iface_user = 0, g_iface_friends = 0, g_iface_utils = 0;
static u32 g_iface_apps = 0, g_iface_stats = 0, g_iface_rs = 0, g_iface_ctrl = 0, g_iface_generic = 0;

static void st_ret0_16(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 16); }
static void st_ret0_20(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 20); }
static void st_ret0_24(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 24); }
static void st_ret0_28(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 28); }
static void st_ret0_64_4(XCtx *c, void *u) { (void)u; c->edx = 0; ret_stdcall(c, 0, 4); }
static void st_ret0_64_8(XCtx *c, void *u) { (void)u; c->edx = 0; ret_stdcall(c, 0, 8); }
static void sc_GetAnalogActionData(XCtx *c, void *u) {
    (void)u;
    u32 sret = g_arg(c, 0);
    if (sret) memset(gptr(sret), 0, 16);
    ret_stdcall(c, sret, 20);
}
static void sc_GetMotionData(XCtx *c, void *u) {
    (void)u;
    u32 sret = g_arg(c, 0);
    if (sret) memset(gptr(sret), 0, 40);
    ret_stdcall(c, sret, 12);
}

/* --- ISteamUserStats -------------------------------------------------------
 * Every method is __thiscall: the callee must pop exactly its stack arguments.
 * A generic stub that pops nothing leaks 4 bytes per call and eventually
 * corrupts the caller's stack ("returned to unexpected eip=0x00000001"). */
#define STATS_ACH_COUNT 4
static const char *g_ach_names[STATS_ACH_COUNT] = {
    "ACH_ANGELS_KILLED", "ACH_PROLOGUE_CLEAR", "ACH_WITCH_TIME", "ACH_GAME_CLEAR"
};
static u32 g_ach_name_va[STATS_ACH_COUNT];
static u32 stats_empty_str(void) {
    static u32 s = 0;
    if (!s) s = bayo_strdup("");
    return s;
}
static void stats_GetNumAchievements(XCtx *c, void *u) { (void)u; ret_stdcall(c, STATS_ACH_COUNT, 0); }
static void stats_GetAchievementName(XCtx *c, void *u) {
    (void)u;
    u32 idx = g_arg(c, 0), s;
    if (idx < STATS_ACH_COUNT) {
        if (!g_ach_name_va[idx]) g_ach_name_va[idx] = bayo_strdup(g_ach_names[idx]);
        s = g_ach_name_va[idx];
    } else s = stats_empty_str();
    ret_stdcall(c, s, 4);
}
static void stats_GetAchievementDisplayAttribute(XCtx *c, void *u) {
    (void)u; ret_stdcall(c, stats_empty_str(), 8);
}
static void stats_GetLeaderboardName(XCtx *c, void *u) {
    (void)u; ret_stdcall(c, stats_empty_str(), 4);
}
static void stats_GetAchievement(XCtx *c, void *u) {
    (void)u; u32 pb = g_arg(c, 1); if (pb) M8(pb) = 0; ret_stdcall(c, 0, 8);
}
static void stats_GetAchievementAndUnlockTime(XCtx *c, void *u) {
    (void)u; u32 pb = g_arg(c, 1), pt = g_arg(c, 2);
    if (pb) M8(pb) = 0;
    if (pt) M32(pt) = 0;
    ret_stdcall(c, 0, 12);
}
static void stats_GetStatInt(XCtx *c, void *u) {
    (void)u; u32 o = g_arg(c, 1); if (o) M32(o) = 0; ret_stdcall(c, 0, 8);
}
static void stats_GetStatFloat(XCtx *c, void *u) {
    (void)u; u32 o = g_arg(c, 1); if (o) M32(o) = 0; ret_stdcall(c, 0, 8);
}
static void st_ret0_64_12(XCtx *c, void *u) { (void)u; c->edx = 0; ret_stdcall(c, 0, 12); }

static void init_steam_ifaces(void) {
    if (g_iface_user) return;
    /* SteamUser019 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[1] = su_BLoggedOn;
        vt[2] = su_GetSteamID;
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamUser");
        g_iface_user = bayo_alloc_com(16); M32(g_iface_user) = v;
    }
    /* SteamFriends015 */
    {
        BayoComFn vt[64]; for (int i = 0; i < 64; i++) vt[i] = st_ret0_0;
        vt[0] = sf_GetPersonaName;
        u32 v = bayo_create_com_vtable(vt, 64, NULL, "ISteamFriends");
        g_iface_friends = bayo_alloc_com(16); M32(g_iface_friends) = v;
    }
    /* SteamUtils008 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[9] = sutil_GetAppID;
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamUtils");
        g_iface_utils = bayo_alloc_com(16); M32(g_iface_utils) = v;
    }
    /* SteamApps008 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[0] = sa_BIsSubscribed;
        vt[6] = sa_GetCurrentLang;
        vt[7] = sa_GetAvailLangs;
        vt[9] = sa_BIsDlcInstalled;
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamApps");
        g_iface_apps = bayo_alloc_com(16); M32(g_iface_apps) = v;
    }
    /* SteamRemoteStorage014 (exact vtable indices 0..23) */
    {
        BayoComFn vt[48]; for (int i = 0; i < 48; i++) vt[i] = st_ret0_0;
        vt[0]  = srs_FileWrite;      /* FileWrite(fn, buf, sz) = 12 */
        vt[1]  = srs_FileRead;       /* FileRead(fn, buf, sz) = 12 */
        vt[2]  = st_ret0_12;         /* FileWriteAsync = 12 */
        vt[3]  = st_ret0_12;         /* FileReadAsync = 12 */
        vt[4]  = st_ret0_16;         /* FileReadAsyncComplete = 16 */
        vt[5]  = st_ret1_4;          /* FileForget(fn) = 4 */
        vt[6]  = st_ret1_4;          /* FileDelete(fn) = 4 */
        vt[7]  = st_ret0_64_4;       /* FileShare(fn) = 4 */
        vt[8]  = st_ret1_4;          /* SetSyncPlatforms (8 bytes? safe below) */
        vt[8]  = st_ret0_8;
        vt[9]  = st_ret0_64_4;       /* FileWriteStreamOpen(fn) = 4 */
        vt[10] = st_ret0_16;         /* FileWriteStreamWriteChunk = 16 */
        vt[11] = st_ret0_8;          /* FileWriteStreamClose = 8 */
        vt[12] = st_ret0_8;          /* FileWriteStreamCancel = 8 */
        vt[13] = srs_FileExists;     /* FileExists(fn) = 4 */
        vt[14] = srs_FileExists;     /* FilePersisted(fn) = 4 */
        vt[15] = srs_GetFileSize;    /* GetFileSize(fn) = 4 */
        vt[16] = st_ret0_64_4;       /* GetFileTimestamp(fn) = 4 */
        vt[17] = st_ret0_4;          /* GetSyncPlatforms(fn) = 4 */
        vt[18] = st_ret0_0;          /* GetFileCount() = 0 */
        vt[19] = st_ret0_8;          /* GetFileNameAndSize = 8 */
        vt[20] = st_ret0_8;          /* GetQuota = 8 */
        vt[21] = srs_IsCloudEnabled; /* IsCloudEnabledForAccount() = 0 */
        vt[22] = srs_IsCloudEnabled; /* IsCloudEnabledForApp() = 0 */
        vt[23] = st_ret0_4;          /* SetCloudEnabledForApp(bool) = 4 */
        u32 v = bayo_create_com_vtable(vt, 48, NULL, "ISteamRemoteStorage");
        g_iface_rs = bayo_alloc_com(16); M32(g_iface_rs) = v;
    }
    /* ISteamUserStats011 - stack clean-up sizes must match the real methods */
    {
        BayoComFn vt[48]; for (int i = 0; i < 48; i++) vt[i] = st_ret0_0;
        vt[0] = st_ret1_0;              /* RequestCurrentStats()                    */
        vt[1] = stats_GetStatInt;       /* GetStat(name, int*)                (8)    */
        vt[2] = stats_GetStatFloat;     /* GetStat(name, float*)              (8)    */
        vt[3] = st_ret0_8;              /* SetStat(name, int)                 (8)    */
        vt[4] = st_ret0_8;              /* SetStat(name, float)               (8)    */
        vt[5] = st_ret0_16;             /* UpdateAvgRateStat                  (16)   */
        vt[6] = stats_GetAchievement;   /* GetAchievement(name, bool*)        (8)    */
        vt[7] = st_ret0_4;              /* SetAchievement(name)               (4)    */
        vt[8] = st_ret0_4;              /* ClearAchievement(name)             (4)    */
        vt[9] = stats_GetAchievementAndUnlockTime; /* (name, bool*, uint32*)  (12)   */
        vt[10]= st_ret1_0;              /* StoreStats()                             */
        vt[11]= st_ret0_4;              /* GetAchievementIcon(name)           (4)    */
        vt[12]= stats_GetAchievementDisplayAttribute; /* (name, attr)           (8)    */
        vt[13]= st_ret0_12;             /* IndicateAchievementProgress        (12)   */
        vt[14]= stats_GetNumAchievements; /* GetNumAchievements()                     */
        vt[15]= stats_GetAchievementName; /* GetAchievementName(idx)           (4)    */
        vt[16]= st_ret0_8;              /* RequestUserStats(CSteamID)         (8)    */
        vt[17]= st_ret0_16;             /* GetUserStat(name, int*)            (16)   */
        vt[18]= st_ret0_16;             /* GetUserStat(name, float*)          (16)   */
        vt[19]= st_ret0_16;             /* GetUserAchievement                 (16)   */
        vt[20]= st_ret0_20;             /* GetUserAchievementAndUnlockTime    (20)   */
        vt[21]= st_ret0_4;              /* ResetAllStats(bool)                (4)    */
        vt[22]= st_ret0_64_12;          /* FindOrCreateLeaderboard            (12)   */
        vt[23]= st_ret0_64_4;           /* FindLeaderboard(name)              (4)    */
        vt[24]= stats_GetLeaderboardName; /* GetLeaderboardName(lb)           (4)    */
        vt[25]= st_ret0_4;              /* GetLeaderboardEntryCount           (4)    */
        vt[26]= st_ret0_4;              /* GetLeaderboardSortMethod           (4)    */
        vt[27]= st_ret0_4;              /* GetLeaderboardDisplayType          (4)    */
        vt[28]= st_ret0_16;             /* DownloadLeaderboardEntries         (16)   */
        vt[29]= st_ret0_12;             /* DownloadLeaderboardEntriesForUsers (12)   */
        vt[30]= st_ret0_20;             /* GetDownloadedLeaderboardEntry      (20)   */
        vt[31]= st_ret0_20;             /* UploadLeaderboardScore            (20)   */
        vt[32]= st_ret0_12;             /* AttachLeaderboardUGC               (12)   */
        vt[33]= st_ret0_0;              /* GetNumberOfCurrentPlayers()               */
        vt[34]= st_ret0_0;              /* RequestGlobalAchievementPercentages()     */
        vt[35]= st_ret0_16;             /* GetMostAchievedAchievementInfo     (16)   */
        vt[36]= st_ret0_20;             /* GetNextMostAchievedAchievementInfo (20)   */
        vt[37]= st_ret0_8;              /* GetAchievementAchievedPercent      (8)    */
        vt[38]= st_ret0_4;              /* RequestGlobalStats(int)            (4)    */
        vt[39]= st_ret0_8;              /* GetGlobalStat(name, int64*)        (8)    */
        vt[40]= st_ret0_8;              /* GetGlobalStat(name, double*)       (8)    */
        vt[41]= st_ret0_12;             /* GetGlobalStatHistory(int64*)       (12)   */
        vt[42]= st_ret0_12;             /* GetGlobalStatHistory(double*)      (12)   */
        vt[43]= st_ret0_12;             /* GetAchievementProgressLimits       (12)   */
        u32 v = bayo_create_com_vtable(vt, 48, NULL, "ISteamUserStats");
        g_iface_stats = bayo_alloc_com(16); M32(g_iface_stats) = v;
    }
    /* ISteamController005 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[0]  = st_ret0_0;    /* Init -> false (use native SDL3 XInput!) */
        vt[1]  = st_ret0_0;    /* Shutdown */
        vt[2]  = st_ret0_0;    /* RunFrame */
        vt[3]  = st_ret0_4;    /* GetConnectedControllers */
        vt[4]  = st_ret0_8;    /* ShowBindingPanel */
        vt[5]  = st_ret0_64_4; /* GetActionSetHandle */
        vt[6]  = st_ret0_16;   /* ActivateActionSet */
        vt[7]  = st_ret0_64_8; /* GetCurrentActionSet */
        vt[8]  = st_ret0_64_4; /* GetDigitalActionHandle */
        vt[9]  = st_ret0_16;   /* GetDigitalActionData */
        vt[10] = st_ret0_28;   /* GetDigitalActionOrigins */
        vt[11] = st_ret0_64_4; /* GetAnalogActionHandle */
        vt[12] = sc_GetAnalogActionData; /* GetAnalogActionData (sret) */
        vt[13] = st_ret0_28;   /* GetAnalogActionOrigins */
        vt[14] = st_ret0_16;   /* StopAnalogActionMomentum */
        vt[15] = st_ret0_16;   /* TriggerHapticPulse */
        vt[16] = st_ret0_28;   /* TriggerRepeatedHapticPulse */
        vt[17] = st_ret0_16;   /* TriggerVibration */
        vt[18] = st_ret0_24;   /* SetLEDColor */
        vt[19] = st_ret0_8;    /* GetGamepadIndexForController */
        vt[20] = st_ret0_64_4; /* GetControllerForGamepadIndex */
        vt[21] = sc_GetMotionData;
        vt[22] = st_ret0_28;   /* ShowDigitalActionOrigins */
        vt[23] = st_ret0_28;   /* ShowAnalogActionOrigins */
        vt[24] = st_ret0_4;    /* GetStringForActionOrigin */
        vt[25] = st_ret0_4;    /* GetGlyphForActionOrigin */
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamController");
        g_iface_ctrl = bayo_alloc_com(16); M32(g_iface_ctrl) = v;
    }
    g_iface_generic = make_stub_iface("ISteamGeneric", NULL);
}

static u32 resolve_steam_iface(const char *ver) {
    init_steam_ifaces();
    if (!ver) return g_iface_generic;
    if (strstr(ver, "Controller"))    return g_iface_ctrl;
    if (strstr(ver, "USERSTATS") || strstr(ver, "UserStats")) return g_iface_stats;
    if (strstr(ver, "REMOTESTORAGE") || strstr(ver, "RemoteStorage")) return g_iface_rs;
    if (strstr(ver, "APPS") || strstr(ver, "Apps")) return g_iface_apps;
    if (strstr(ver, "Friends"))       return g_iface_friends;
    if (strstr(ver, "Utils"))         return g_iface_utils;
    if (strstr(ver, "SteamUser"))     return g_iface_user;
    return g_iface_generic;
}

static void sc_GetISteamUtils(XCtx *c, void *u) {
    (void)u;
    const char *ver = gstr(g_arg(c, 1));
    ret_stdcall(c, resolve_steam_iface(ver), 8);
}
static void sc_GetISteamGeneric(XCtx *c, void *u) {
    (void)u;
    const char *ver = gstr(g_arg(c, 2));
    ret_stdcall(c, resolve_steam_iface(ver), 12);
}

static u32 get_steam_client(void) {
    static u32 sc = 0;
    if (sc) return sc;
    BayoComFn vt[48];
    for (int i = 0; i < 48; i++) vt[i] = sc_GetISteamGeneric;
    vt[9] = sc_GetISteamUtils; /* GetISteamUtils(HSteamPipe, pchVersion) = 8 bytes */
    u32 v = bayo_create_com_vtable(vt, 48, NULL, "ISteamClient");
    sc = bayo_alloc_com(16); M32(sc) = v;
    return sc;
}

/* steam_api.dll cdecl exports */
static void steam_Init(XCtx *c)                 { fprintf(stderr, "[steam] SteamAPI_Init() -> true\n"); ret_cdecl(c, 1); }
static void steam_Shutdown(XCtx *c)             { ret_cdecl(c, 0); }
static void steam_RestartAppIfNecessary(XCtx *c){ ret_cdecl(c, 0); }
static void steam_RunCallbacks(XCtx *c)         { ret_cdecl(c, 0); }
static void steam_GetHSteamPipe(XCtx *c)        { ret_cdecl(c, 1); }
static void steam_GetHSteamUser(XCtx *c)        { ret_cdecl(c, 1); }
static void steam_RegisterCallback(XCtx *c)     { ret_cdecl(c, 0); }
static void steam_UnregisterCallback(XCtx *c)   { ret_cdecl(c, 0); }
static void steam_RegisterCallResult(XCtx *c)   { ret_cdecl(c, 0); }
static void steam_UnregisterCallResult(XCtx *c) { ret_cdecl(c, 0); }
static void steam_Internal_CreateInterface(XCtx *c) {
    const char *ver = gstr(g_arg(c, 0));
    fprintf(stderr, "[steam] SteamInternal_CreateInterface(\"%s\")\n", ver ? ver : "?");
    ret_cdecl(c, get_steam_client());
}

void bayo_register_steam(void) {
#define S(name, fn) bayo_register_import("steam_api.dll", name, fn)
    S("SteamAPI_Init", steam_Init);
    S("SteamAPI_Shutdown", steam_Shutdown);
    S("SteamAPI_RestartAppIfNecessary", steam_RestartAppIfNecessary);
    S("SteamAPI_RunCallbacks", steam_RunCallbacks);
    S("SteamAPI_GetHSteamPipe", steam_GetHSteamPipe);
    S("SteamAPI_GetHSteamUser", steam_GetHSteamUser);
    S("SteamAPI_RegisterCallback", steam_RegisterCallback);
    S("SteamAPI_UnregisterCallback", steam_UnregisterCallback);
    S("SteamAPI_RegisterCallResult", steam_RegisterCallResult);
    S("SteamAPI_UnregisterCallResult", steam_UnregisterCallResult);
    S("SteamInternal_CreateInterface", steam_Internal_CreateInterface);
#undef S
}
