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

/* Specific SteamUser019 methods */
static void su_BLoggedOn(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 0); }
static void su_GetSteamID(XCtx *c, void *u) {
    /* Returns CSteamID via hidden sret pointer in arg0 (MSVC 8-byte struct return) */
    (void)u;
    u32 out = g_arg(c, 0);
    if (out) M64(out) = 0x0110000100000001ull;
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
    /* ISteamUserStats011 */
    {
        BayoComFn vt[48]; for (int i = 0; i < 48; i++) vt[i] = st_ret0_0;
        vt[0] = st_ret1_0;    /* RequestCurrentStats */
        vt[1] = st_ret0_8;    /* GetStat(int) */
        vt[2] = st_ret0_8;    /* GetStat(float) */
        vt[3] = st_ret0_8;    /* SetStat(int) */
        vt[4] = st_ret0_8;    /* SetStat(float) */
        vt[5] = st_ret0_16;   /* UpdateAvgRateStat */
        vt[6] = st_ret0_8;    /* GetAchievement */
        vt[7] = st_ret0_4;    /* SetAchievement */
        vt[8] = st_ret0_4;    /* ClearAchievement */
        vt[9] = st_ret0_12;   /* GetAchievementAndUnlockTime */
        vt[10]= st_ret1_0;    /* StoreStats */
        vt[11]= st_ret0_4;    /* GetAchievementIcon */
        vt[12]= st_ret0_8;    /* GetAchievementDisplayAttribute */
        vt[13]= st_ret0_12;   /* IndicateAchievementProgress */
        vt[22]= st_ret0_12;   /* FindOrCreateLeaderboard */
        vt[23]= st_ret0_64_4; /* FindLeaderboard */
        vt[24]= st_ret0_8;    /* GetLeaderboardName */
        vt[25]= st_ret0_8;    /* GetLeaderboardEntryCount */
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
