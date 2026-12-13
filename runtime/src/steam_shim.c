/* steam_shim.c - Native macOS shim for steam_api.dll (11 imports + interfaces).
 *
 * Default mode (opt-in OFF): 100% offline shim — zero delay, zero Steam IPC,
 * saves in ~/Library/Application Support/Bayonetta/, real 50 Bayonetta
 * achievement API names, and an offline achievement ledger (achievements.tsv).
 *
 * Opt-in mode (overlay toggle or BAYO_STEAM_ACHIEVEMENTS=1): dynamically loads
 * the user's already-installed macOS Steam client library
 * (~/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamclient.dylib)
 * via dlopen/CreateInterface, initializes App ID 460790, and forwards
 * ISteamUserStats achievement/stat calls while keeping RemoteStorage local and
 * blocking ClearAchievement / ResetAllStats.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <unistd.h>
#include <sys/stat.h>
#include <stdbool.h>
#include <time.h>
#include <pthread.h>
#include <dlfcn.h>
#include "bayo_rt.h"
#include "bayo_steam.h"

#define BAYO_STEAM_APP_ID     460790u
#define BAYO_ACH_COUNT        50
#define BAYO_SAVE_MAGIC       0x20090217u
#define BAYO_SYSDATA_SIZE     0x690u
#define BAYO_SLOT_SIZE        0x11550u
#define BAYO_FAKE_STEAM_ID    0x0110000100000001ull

/* Steamworks callback IDs */
#define k_iCallback_SteamAPICallCompleted    703
#define k_iCallback_UserStatsReceived       1101
#define k_iCallback_UserStatsStored         1102
#define k_iCallback_UserAchievementStored   1103
#define k_iCallback_LeaderboardScoreUploaded 1106

/* Real 50 Bayonetta achievement API names in exact Bayonetta.exe (0x00f47350) order.
 * Bayonetta's xf_00c7cb10 validates GetAchievementName(id - 1) against this table by
 * exact index before calling SetAchievement / GetAchievement. */
static const char *const k_bayo_ach_names[BAYO_ACH_COUNT] = {
    "ACHIEVEMENT_00_PLAY_CLEAR_PROLOGUE",
    "ACHIEVEMENT_01_PLAY_CLEAR_BOSS_FIRE",
    "ACHIEVEMENT_02_PLAY_CLEAR_BOSS_WIND",
    "ACHIEVEMENT_03_PLAY_CLEAR_BOSS_PLANT",
    "ACHIEVEMENT_04_PLAY_CLEAR_BOSS_BEAST",
    "ACHIEVEMENT_05_PLAY_CLEAR_BOSS_BALDER",
    "ACHIEVEMENT_06_PLAY_CLEAR_ALL",
    "ACHIEVEMENT_10_PLAY_NORMAL_CHAPTER_1_4",
    "ACHIEVEMENT_11_PLAY_NORMAL_CHAPTER_5_7",
    "ACHIEVEMENT_12_PLAY_NORMAL_CHAPTER_8_11",
    "ACHIEVEMENT_13_PLAY_NORMAL_CHAPTER_12_13",
    "ACHIEVEMENT_14_PLAY_NORMAL_CHAPTER_14_17",
    "ACHIEVEMENT_15_PLAY_NORMAL_CHAPTER_ALL",
    "ACHIEVEMENT_20_PLAY_HARD_CHAPTER_1_4",
    "ACHIEVEMENT_21_PLAY_HARD_CHAPTER_5_7",
    "ACHIEVEMENT_22_PLAY_HARD_CHAPTER_8_11",
    "ACHIEVEMENT_23_PLAY_HARD_CHAPTER_12_13",
    "ACHIEVEMENT_24_PLAY_HARD_CHAPTER_14_17",
    "ACHIEVEMENT_25_PLAY_HARD_CHAPTER_ALL",
    "ACHIEVEMENT_30_PLAY_S_HARD_CHAPTER_ALL",
    "ACHIEVEMENT_40_TECH_PUNISHMENT_FIRST",
    "ACHIEVEMENT_41_TECH_PUNISHMENT_50",
    "ACHIEVEMENT_42_TECH_EVADE_10",
    "ACHIEVEMENT_43_TECH_EVADE_10_RUNNING",
    "ACHIEVEMENT_44_TECH_RANK_CLIMAX_10",
    "ACHIEVEMENT_45_TECH_FILL_ITEM_100",
    "ACHIEVEMENT_50_TECH_DEFEAT_ONLY_JUMP",
    "ACHIEVEMENT_51_TECH_BLOCK_10",
    "ACHIEVEMENT_52_TECH_COUNTER_10",
    "ACHIEVEMENT_53_TECH_COUNTER_3_RUNNING",
    "ACHIEVEMENT_54_TECH_PROVOKE_5_AND_DEFEAT",
    "ACHIEVEMENT_60_TECH_CONTINUE_COMBO",
    "ACHIEVEMENT_61_TECH_CONTINUE_COMBO_20",
    "ACHIEVEMENT_70_TECH_MASTER_BLADE",
    "ACHIEVEMENT_71_TECH_MASTER_WHIP",
    "ACHIEVEMENT_72_TECH_MASTER_SKATE",
    "ACHIEVEMENT_80_COMP_GET_TECHNIQUES_3",
    "ACHIEVEMENT_81_COMP_GET_TECHNIQUES_ALL",
    "ACHIEVEMENT_82_COMP_GET_WEAPONS_3",
    "ACHIEVEMENT_83_COMP_GET_WEAPONS_7",
    "ACHIEVEMENT_84_COMP_GET_TREASURE_HALF",
    "ACHIEVEMENT_85_COMP_GET_TREASURE_ALL",
    "ACHIEVEMENT_86_COMP_FIND_SECRET_ALL",
    "ACHIEVEMENT_87_COMP_CLEAR_SECRET_HALF",
    "ACHIEVEMENT_88_COMP_CLEAR_SECRET_ALL",
    "ACHIEVEMENT_89_COMP_FIND_BOOKS_ALL",
    "ACHIEVEMENT_90_SCE_TENTACLE_ALL_FIRST",
    "ACHIEVEMENT_91_SCE_CEREZA_GUARD",
    "ACHIEVEMENT_92_SCE_PERFECT_SHOOTER",
    "ACHIEVEMENT_93_SCE_TRAIN_EVADE",
};

static int find_ach_index(const char *name) {
    if (!name || !name[0]) return -1;
    for (int i = 0; i < BAYO_ACH_COUNT; i++) {
        if (strcmp(k_bayo_ach_names[i], name) == 0) return i;
    }
    return -1;
}

/* Human-readable fallback label from API name when Steam display attributes aren't available. */
static void format_offline_ach_title(const char *api_name, char *out, size_t cap) {
    if (!api_name || !out || cap == 0) return;
    /* Strip "ACHIEVEMENT_NN_CAT_" prefix if present */
    const char *p = api_name;
    if (strncmp(p, "ACHIEVEMENT_", 12) == 0) {
        p += 12;
        while (*p && *p != '_') p++;
        if (*p == '_') p++;
        while (*p && *p != '_') p++;
        if (*p == '_') p++;
    }
    if (!*p) p = api_name;
    size_t j = 0;
    bool cap_next = true;
    for (; *p && j + 1 < cap; p++) {
        if (*p == '_') {
            out[j++] = ' ';
            cap_next = true;
        } else {
            unsigned char ch = (unsigned char)*p;
            out[j++] = (char)(cap_next ? toupper(ch) : tolower(ch));
            cap_next = false;
        }
    }
    out[j] = 0;
}

/* ============================================================================
 * Native macOS Steam Client Backend (steamclient.dylib via dlopen)
 * ============================================================================ */
typedef int32_t HSteamPipe;
typedef int32_t HSteamUser;

#pragma pack(push, 8)
typedef struct {
    HSteamUser m_hSteamUser;
    int        m_iCallback;
    uint8_t   *m_pubParam;
    int        m_cubParam;
} SteamCallbackMsg;
#pragma pack(pop)

/* macOS Steamworks callback structs are 4-byte packed */
#pragma pack(push, 4)
typedef struct {
    uint64_t m_hAsyncCall;
    int32_t  m_iCallback;
    uint32_t m_cubParam;
} MacSteamAPICallCompleted_t;

typedef struct {
    uint64_t m_nGameID;
    int32_t  m_eResult;
    uint64_t m_steamIDUser;
} MacUserStatsReceived_t;

typedef struct {
    uint64_t m_nGameID;
    int32_t  m_eResult;
} MacUserStatsStored_t;

typedef struct {
    uint64_t m_nGameID;
    bool     m_bGroupAchievement;
    char     m_rgchAchievementName[128];
    uint32_t m_nCurProgress;
    uint32_t m_nMaxProgress;
} MacUserAchievementStored_t;

typedef struct {
    uint8_t  m_bSuccess;
    uint64_t m_hSteamLeaderboard;
    int32_t  m_nScore;
    uint8_t  m_bScoreChanged;
    int32_t  m_nGlobalRankNew;
    int32_t  m_nGlobalRankPrevious;
} MacLeaderboardScoreUploaded_t;

typedef struct {
    uint64_t m_steamIDUser;
    int32_t  m_nGlobalRank;
    int32_t  m_nScore;
    int32_t  m_cDetails;
    uint64_t m_hUGC;
} MacLeaderboardEntry_t;
#pragma pack(pop)

static inline void *sc_vfn(void *obj, size_t off) {
    void **vt = *(void ***)obj;
    return vt[off / sizeof(void *)];
}

/* steamclient.dylib exported C functions */
typedef void* (*fn_sc_CreateInterface)(const char *name, int *ret);
typedef bool  (*fn_sc_BGetCallback)(HSteamPipe pipe, SteamCallbackMsg *msg);
typedef void  (*fn_sc_FreeLastCallback)(HSteamPipe pipe);
typedef bool  (*fn_sc_GetAPICallResult)(HSteamPipe pipe, uint64_t hCall, void *pCallback,
                                        int cubCallback, int iCallbackExpected, bool *pbFailed);

/* ISteamClient017 vtable calls (macOS 64-bit Itanium ABI) */
typedef HSteamPipe (*fn_sc_CreateSteamPipe)(void *self);
typedef bool       (*fn_sc_BReleaseSteamPipe)(void *self, HSteamPipe pipe);
typedef HSteamUser (*fn_sc_ConnectToGlobalUser)(void *self, HSteamPipe pipe);
typedef void       (*fn_sc_ReleaseUser)(void *self, HSteamPipe pipe, HSteamUser user);
typedef void*      (*fn_sc_GetISteamUser)(void *self, HSteamUser user, HSteamPipe pipe, const char *ver);
typedef void*      (*fn_sc_GetISteamFriends)(void *self, HSteamUser user, HSteamPipe pipe, const char *ver);
typedef void*      (*fn_sc_GetISteamUtils)(void *self, HSteamPipe pipe, const char *ver);
typedef void*      (*fn_sc_GetISteamUserStats)(void *self, HSteamUser user, HSteamPipe pipe, const char *ver);
typedef void*      (*fn_sc_GetISteamApps)(void *self, HSteamUser user, HSteamPipe pipe, const char *ver);
typedef void*      (*fn_sc_GetISteamRemoteStorage)(void *self, HSteamUser user, HSteamPipe pipe, const char *ver);

/* ISteamUser / ISteamFriends / ISteamUtils / ISteamApps vtable calls */
typedef HSteamUser  (*fn_su_GetHSteamUser)(void *self);
typedef bool        (*fn_su_BLoggedOn)(void *self);
typedef uint64_t    (*fn_su_GetSteamID)(void *self);
typedef bool        (*fn_su_GetUserDataFolder)(void *self, char *buf, int32_t cub);
typedef uint32_t    (*fn_su_GetAuthSessionTicket)(void *self, void *pTicket, int32_t cbMax, uint32_t *pcb);
typedef void        (*fn_su_CancelAuthTicket)(void *self, uint32_t hTicket);
typedef int32_t     (*fn_su_UserHasLicenseForApp)(void *self, uint64_t sid, uint32_t appID);
typedef bool        (*fn_su_BIsBehindNAT)(void *self);

typedef const char* (*fn_sf_GetPersonaName)(void *self);
typedef int32_t     (*fn_sf_GetPersonaState)(void *self);
typedef int32_t     (*fn_sf_GetFriendCount)(void *self, int32_t flags);
typedef uint64_t    (*fn_sf_GetFriendByIndex)(void *self, int32_t idx, int32_t flags);
typedef const char* (*fn_sf_GetFriendPersonaName)(void *self, uint64_t sid);
typedef void        (*fn_sf_ActivateGameOverlay)(void *self, const char *dialog);
typedef void        (*fn_sf_ActivateGameOverlayToUser)(void *self, const char *dialog, uint64_t sid);
typedef void        (*fn_sf_ActivateGameOverlayToWebPage)(void *self, const char *url);
typedef void        (*fn_sf_ActivateGameOverlayToStore)(void *self, uint32_t appID, int32_t flag);

typedef uint32_t    (*fn_sutil_GetU32)(void *self);
typedef int32_t     (*fn_sutil_GetI32)(void *self);
typedef const char* (*fn_sutil_GetStr)(void *self);
typedef bool        (*fn_sutil_GetBool)(void *self);
typedef bool        (*fn_sutil_GetImageSize)(void *self, int32_t img, uint32_t *pw, uint32_t *ph);
typedef bool        (*fn_sutil_GetImageRGBA)(void *self, int32_t img, uint8_t *dst, int32_t sz);
typedef void        (*fn_sutil_SetPos)(void *self, int32_t pos);
typedef bool        (*fn_sutil_IsAPICallCompleted)(void *self, uint64_t hCall, bool *pbFailed);
typedef int32_t     (*fn_sutil_GetAPICallFailureReason)(void *self, uint64_t hCall);
typedef bool        (*fn_sutil_GetAPICallResult)(void *self, uint64_t hCall, void *pCallback, int cub, int iExpected, bool *pbFailed);
typedef void        (*fn_sutil_SetInset)(void *self, int32_t horiz, int32_t vert);

typedef bool        (*fn_sa_GetBool)(void *self);
typedef const char* (*fn_sa_GetStr)(void *self);
typedef bool        (*fn_sa_BIsSubscribedApp)(void *self, uint32_t appID);
typedef int32_t     (*fn_sa_GetAppBuildId)(void *self);

/* ISteamUserStats011 vtable calls (macOS 64-bit Itanium ABI) */
typedef bool        (*fn_st_RequestCurrentStats)(void *self);
typedef bool        (*fn_st_GetStatInt)(void *self, const char *name, int32_t *data);
typedef bool        (*fn_st_GetStatFloat)(void *self, const char *name, float *data);
typedef bool        (*fn_st_SetStatInt)(void *self, const char *name, int32_t data);
typedef bool        (*fn_st_SetStatFloat)(void *self, const char *name, float data);
typedef bool        (*fn_st_UpdateAvgRateStat)(void *self, const char *name, float count, double len);
typedef bool        (*fn_st_GetAchievement)(void *self, const char *name, bool *achieved);
typedef bool        (*fn_st_SetAchievement)(void *self, const char *name);
typedef bool        (*fn_st_GetAchievementAndUnlockTime)(void *self, const char *name, bool *achieved, uint32_t *utime);
typedef bool        (*fn_st_StoreStats)(void *self);
typedef int32_t     (*fn_st_GetAchievementIcon)(void *self, const char *name);
typedef const char* (*fn_st_GetAchievementDisplayAttribute)(void *self, const char *name, const char *key);
typedef bool        (*fn_st_IndicateAchievementProgress)(void *self, const char *name, uint32_t cur, uint32_t max);
typedef uint32_t    (*fn_st_GetNumAchievements)(void *self);
typedef const char* (*fn_st_GetAchievementName)(void *self, uint32_t idx);
typedef uint64_t    (*fn_st_FindOrCreateLeaderboard)(void *self, const char *name, int32_t sort_m, int32_t disp_t);
typedef uint64_t    (*fn_st_FindLeaderboard)(void *self, const char *name);
typedef const char* (*fn_st_GetLeaderboardName)(void *self, uint64_t lb);
typedef int32_t     (*fn_st_GetLeaderboardInt)(void *self, uint64_t lb);
typedef uint64_t    (*fn_st_DownloadLeaderboardEntries)(void *self, uint64_t lb, int32_t req, int32_t rstart, int32_t rend);
typedef uint64_t    (*fn_st_DownloadLeaderboardEntriesForUsers)(void *self, uint64_t lb, uint64_t *users, int32_t cnt);
typedef bool        (*fn_st_GetDownloadedLeaderboardEntry)(void *self, uint64_t entries, int32_t idx, MacLeaderboardEntry_t *out, int32_t *details, int32_t max_det);
typedef uint64_t    (*fn_st_UploadLeaderboardScore)(void *self, uint64_t lb, int32_t method, int32_t score, const int32_t *details, int32_t cnt);
typedef uint64_t    (*fn_st_AttachLeaderboardUGC)(void *self, uint64_t lb, uint64_t ugc);
typedef uint64_t    (*fn_st_GetNumberOfCurrentPlayers)(void *self);

/* ISteamRemoteStorage013 vtable calls (macOS 64-bit Itanium ABI) */
typedef bool        (*fn_srs_FileWrite)(void *self, const char *fname, const void *data, int32_t sz);
typedef int32_t     (*fn_srs_FileRead)(void *self, const char *fname, void *data, int32_t sz);
typedef uint64_t    (*fn_srs_FileWriteAsync)(void *self, const char *fname, const void *data, uint32_t sz);
typedef uint64_t    (*fn_srs_FileReadAsync)(void *self, const char *fname, uint32_t off, uint32_t sz);
typedef bool        (*fn_srs_FileReadAsyncComplete)(void *self, uint64_t h, void *buf, uint32_t sz);
typedef bool        (*fn_srs_FileBool)(void *self, const char *fname);
typedef uint64_t    (*fn_srs_FileShare)(void *self, const char *fname);
typedef bool        (*fn_srs_SetSyncPlatforms)(void *self, const char *fname, int32_t plats);
typedef int32_t     (*fn_srs_GetFileSize)(void *self, const char *fname);
typedef int64_t     (*fn_srs_GetFileTimestamp)(void *self, const char *fname);
typedef int32_t     (*fn_srs_GetFileCount)(void *self);
typedef const char* (*fn_srs_GetFileNameAndSize)(void *self, int32_t idx, int32_t *psz);
typedef bool        (*fn_srs_GetQuota)(void *self, int32_t *ptot, int32_t *pavail);
typedef bool        (*fn_srs_GetBool)(void *self);
typedef void        (*fn_srs_SetCloudEnabledForApp)(void *self, bool enabled);
typedef uint64_t    (*fn_srs_UGCDownload)(void *self, uint64_t h, uint32_t prio);
typedef int32_t     (*fn_srs_UGCRead)(void *self, uint64_t h, void *dst, int32_t sz, uint32_t off, int32_t act);

/* Pending completed real Steam async CallResult (drained on guest thread inside SteamAPI_RunCallbacks) */
typedef struct {
    uint64_t hAPICall;
    int32_t  iCallback;
    bool     io_fail;
    uint32_t cubParam;
    uint8_t  data[512];
} PendingRealCallResult;

/* Pending guest callback queue (drained on guest thread inside SteamAPI_RunCallbacks) */
typedef struct {
    int      callback_id;
    uint64_t game_id;
    int32_t  eresult;
    uint64_t steam_id;
    bool     group_ach;
    char     ach_name[128];
    uint32_t cur_prog;
    uint32_t max_prog;
} PendingGuestCallback;

typedef struct {
    u32 pCallback;
    int iCallback;
} SteamCallbackReg;

/* Offline achievement ledger entry (indexed 0..BAYO_ACH_COUNT-1) */
typedef struct {
    bool     unlocked;
    uint64_t unlock_time;
    bool     synced;
    bool     pending_store;
} LedgerEntry;

static pthread_mutex_t g_steam_mtx = PTHREAD_MUTEX_INITIALIZER;

/* Settings & real Steam client handles */
static bool                   g_opt_in = false;
static bool                   g_env_forced = false;
static bool                   g_cloud_opt_in = false;
static bool                   g_toasts_enabled = true;
static int                    g_steam_state = BAYO_STEAM_STATE_OFF;
static void                  *g_sc_lib = NULL;
static fn_sc_CreateInterface  g_sc_create_iface = NULL;
static fn_sc_BGetCallback     g_sc_bget_cb = NULL;
static fn_sc_FreeLastCallback g_sc_free_cb = NULL;
static fn_sc_GetAPICallResult g_sc_get_api_res = NULL;
static void                  *g_real_client = NULL;
static HSteamPipe             g_real_pipe = 0;
static HSteamUser             g_real_user = 0;
static void                  *g_real_suser = NULL;
static void                  *g_real_sfriends = NULL;
static void                  *g_real_sutils = NULL;
static void                  *g_real_sstats = NULL;
static void                  *g_real_sapps = NULL;
static void                  *g_real_sstorage = NULL;
static uint64_t               g_real_steam_id = 0;
static char                   g_real_persona[64] = {0};
static bool                   g_real_stats_ready = false;
static char                   g_last_store_status[96] = "Not connected";
static bool                   g_save_id_mismatch = false;
static uint64_t               g_save_conflict_id = 0;

/* Ledger state */
static bool        g_ledger_loaded = false;
static LedgerEntry g_ledger[BAYO_ACH_COUNT];

/* Guest callback registration + pending queue */
static SteamCallbackReg     g_cb_regs[64];
static int                  g_cb_reg_cnt = 0;
static PendingGuestCallback g_pending_cbs[32];
static int                  g_pending_cb_cnt = 0;
static PendingRealCallResult g_pending_real_cr[32];
static int                  g_pending_real_cr_cnt = 0;

/* Forward declarations */
static void ledger_load_locked(void);
static void ledger_save_locked(void);
static void queue_guest_callback_locked(const PendingGuestCallback *ev);
static void real_steam_pump_locked(void);
static void real_steam_reconcile_ledger_locked(void);

static bool real_steam_connected_locked(void) {
    return g_steam_state == BAYO_STEAM_STATE_CONNECTED && g_real_sstats != NULL && g_real_pipe != 0;
}

static bool real_steam_cloud_active_locked(void) {
    return g_cloud_opt_in && real_steam_connected_locked() && g_real_sstorage != NULL;
}

static void queue_guest_callback_locked(const PendingGuestCallback *ev) {
    if (g_pending_cb_cnt >= 32) {
        memmove(&g_pending_cbs[0], &g_pending_cbs[1], sizeof(PendingGuestCallback) * 31);
        g_pending_cb_cnt = 31;
    }
    g_pending_cbs[g_pending_cb_cnt++] = *ev;
}

static void queue_real_call_result_locked(const PendingRealCallResult *cr) {
    if (g_pending_real_cr_cnt >= 32) {
        memmove(&g_pending_real_cr[0], &g_pending_real_cr[1], sizeof(PendingRealCallResult) * 31);
        g_pending_real_cr_cnt = 31;
    }
    g_pending_real_cr[g_pending_real_cr_cnt++] = *cr;
}

/* Marshal macOS pack(4) Steamworks callback/call-result structs into Win32 pack(8) guest memory. */
static void marshal_mac_steam_struct_to_win32(int32_t iCallback, const uint8_t *src, uint32_t src_len,
                                              u32 dst_va, uint32_t dst_cap) {
    if (!dst_va || dst_cap == 0) return;
    memset(gptr(dst_va), 0, dst_cap);
    if (!src || src_len == 0) return;
    if (iCallback == k_iCallback_UserStatsReceived && src_len >= sizeof(MacUserStatsReceived_t) && dst_cap >= 24) {
        MacUserStatsReceived_t in;
        memcpy(&in, src, sizeof(in));
        M64(dst_va + 0)  = in.m_nGameID;
        M32(dst_va + 8)  = (u32)in.m_eResult;
        M64(dst_va + 16) = in.m_steamIDUser;
        return;
    }
    if (iCallback == k_iCallback_LeaderboardScoreUploaded && src_len >= sizeof(MacLeaderboardScoreUploaded_t) && dst_cap >= 32) {
        MacLeaderboardScoreUploaded_t in;
        memcpy(&in, src, sizeof(in));
        M8(dst_va + 0)   = in.m_bSuccess;
        M64(dst_va + 8)  = in.m_hSteamLeaderboard;
        M32(dst_va + 16) = (u32)in.m_nScore;
        M8(dst_va + 20)  = in.m_bScoreChanged;
        M32(dst_va + 24) = (u32)in.m_nGlobalRankNew;
        M32(dst_va + 28) = (u32)in.m_nGlobalRankPrevious;
        return;
    }
    uint32_t n = src_len < dst_cap ? src_len : dst_cap;
    memcpy(gptr(dst_va), src, n);
}

/* ============================================================================
 * Offline Achievement Ledger (~/Library/Application Support/Bayonetta/achievements.tsv)
 * ============================================================================ */
static void ledger_path(char *out, size_t cap) {
    snprintf(out, cap, "%s/achievements.tsv", g_save_dir[0] ? g_save_dir : ".");
}

static void ledger_load_locked(void) {
    if (g_ledger_loaded) return;
    g_ledger_loaded = true;
    memset(g_ledger, 0, sizeof(g_ledger));
    char path[1280];
    ledger_path(path, sizeof(path));
    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#' || line[0] == '\n' || line[0] == '\r') continue;
        char name[128];
        unsigned long long ts = 0;
        int synced = 0;
        if (sscanf(line, "%127[^\t\r\n]\t%llu\t%d", name, &ts, &synced) >= 2) {
            int idx = find_ach_index(name);
            if (idx >= 0) {
                g_ledger[idx].unlocked = true;
                g_ledger[idx].unlock_time = (uint64_t)ts;
                g_ledger[idx].synced = (synced != 0);
            }
        }
    }
    fclose(f);
}

static void ledger_save_locked(void) {
    if (!g_save_dir[0]) return;
    char path[1280], tmp[1320];
    ledger_path(path, sizeof(path));
    snprintf(tmp, sizeof(tmp), "%s/.achievements.tsv.tmp.%d", g_save_dir, (int)getpid());
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    fprintf(f, "# Recompetta achievement ledger (name\\tunlock_unix_ts\\tsynced_to_steam)\n");
    for (int i = 0; i < BAYO_ACH_COUNT; i++) {
        if (!g_ledger[i].unlocked) continue;
        fprintf(f, "%s\t%llu\t%d\n",
                k_bayo_ach_names[i],
                (unsigned long long)g_ledger[i].unlock_time,
                g_ledger[i].synced ? 1 : 0);
    }
    fflush(f);
    fsync(fileno(f));
    fclose(f);
    if (rename(tmp, path) != 0) unlink(tmp);
}

static void real_steam_reconcile_ledger_locked(void) {
    if (!real_steam_connected_locked()) return;
    ledger_load_locked();
    bool dirty = false;
    for (int i = 0; i < BAYO_ACH_COUNT; i++) {
        if (!g_ledger[i].unlocked || g_ledger[i].synced) continue;
        bool on_steam = false;
        if (((fn_st_GetAchievement)sc_vfn(g_real_sstats, 0x30))(g_real_sstats, k_bayo_ach_names[i], &on_steam) &&
            on_steam) {
            g_ledger[i].synced = true;
            g_ledger[i].pending_store = false;
            dirty = true;
        }
    }
    if (dirty) ledger_save_locked();
}

static void real_steam_disconnect_locked(int new_state) {
    if (g_real_client && g_real_pipe) {
        if (g_real_user) {
            ((fn_sc_ReleaseUser)sc_vfn(g_real_client, 0x20))(g_real_client, g_real_pipe, g_real_user);
            g_real_user = 0;
        }
        ((fn_sc_BReleaseSteamPipe)sc_vfn(g_real_client, 0x08))(g_real_client, g_real_pipe);
        g_real_pipe = 0;
    }
    g_real_suser = NULL;
    g_real_sfriends = NULL;
    g_real_sutils = NULL;
    g_real_sstats = NULL;
    g_real_sapps = NULL;
    g_real_sstorage = NULL;
    g_real_steam_id = 0;
    g_real_persona[0] = 0;
    g_real_stats_ready = false;
    g_steam_state = new_state;
}

static bool real_steam_load_lib_locked(void) {
    if (g_sc_lib) return true;
    const char *override = getenv("BAYO_STEAMCLIENT_DYLIB");
    char cand[2][1280];
    int ncand = 0;
    if (override && override[0]) {
        snprintf(cand[ncand++], sizeof(cand[0]), "%s", override);
    } else {
        const char *home = getenv("HOME");
        if (home && home[0]) {
            snprintf(cand[ncand++], sizeof(cand[0]),
                     "%s/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamclient.dylib",
                     home);
        }
        snprintf(cand[ncand++], sizeof(cand[0]),
                 "/Applications/Steam.app/Contents/MacOS/steamclient.dylib");
    }

    for (int i = 0; i < ncand; i++) {
        if (access(cand[i], R_OK) != 0) continue;
        void *lib = dlopen(cand[i], RTLD_LAZY);
        if (!lib) {
            fprintf(stderr, "[steam] dlopen(\"%s\") failed: %s\n", cand[i], dlerror());
            continue;
        }
        fn_sc_CreateInterface ci = (fn_sc_CreateInterface)dlsym(lib, "CreateInterface");
        fn_sc_BGetCallback bg = (fn_sc_BGetCallback)dlsym(lib, "Steam_BGetCallback");
        fn_sc_FreeLastCallback fl = (fn_sc_FreeLastCallback)dlsym(lib, "Steam_FreeLastCallback");
        fn_sc_GetAPICallResult gar = (fn_sc_GetAPICallResult)dlsym(lib, "Steam_GetAPICallResult");
        if (!ci || !bg || !fl) {
            fprintf(stderr, "[steam] steamclient.dylib missing required exports\n");
            continue;
        }
        g_sc_lib = lib;
        g_sc_create_iface = ci;
        g_sc_bget_cb = bg;
        g_sc_free_cb = fl;
        g_sc_get_api_res = gar;
        fprintf(stderr, "[steam] Loaded native macOS Steam client library: %s\n", cand[i]);
        return true;
    }
    return false;
}

static void real_steam_pump_locked(void) {
    if (!real_steam_connected_locked() || !g_sc_bget_cb || !g_sc_free_cb) return;
    SteamCallbackMsg msg;
    while (g_sc_bget_cb(g_real_pipe, &msg)) {
        if (msg.m_iCallback == k_iCallback_SteamAPICallCompleted &&
            msg.m_pubParam && msg.m_cubParam >= (int)sizeof(MacSteamAPICallCompleted_t) &&
            g_sc_get_api_res) {
            MacSteamAPICallCompleted_t comp;
            memcpy(&comp, msg.m_pubParam, sizeof(comp));
            PendingRealCallResult cr;
            memset(&cr, 0, sizeof(cr));
            cr.hAPICall  = comp.m_hAsyncCall;
            cr.iCallback = comp.m_iCallback;
            cr.cubParam  = comp.m_cubParam <= sizeof(cr.data) ? comp.m_cubParam : (uint32_t)sizeof(cr.data);
            bool failed = false;
            bool ok = g_sc_get_api_res(g_real_pipe, comp.m_hAsyncCall, cr.data,
                                       (int)(cr.cubParam > 0 ? cr.cubParam : 4u), comp.m_iCallback, &failed);
            cr.io_fail = !ok || failed;
            queue_real_call_result_locked(&cr);
        } else if (msg.m_iCallback == k_iCallback_UserStatsReceived &&
            msg.m_pubParam && msg.m_cubParam >= (int)sizeof(MacUserStatsReceived_t)) {
            MacUserStatsReceived_t r;
            memcpy(&r, msg.m_pubParam, sizeof(r));
            fprintf(stderr, "[steam] UserStatsReceived_t (gameID=%llu eResult=%d steamID=%016llx)\n",
                    (unsigned long long)r.m_nGameID, r.m_eResult, (unsigned long long)r.m_steamIDUser);
            if (r.m_eResult == 1) {
                g_real_stats_ready = true;
                real_steam_reconcile_ledger_locked();
            }
            PendingGuestCallback ev;
            memset(&ev, 0, sizeof(ev));
            ev.callback_id = k_iCallback_UserStatsReceived;
            ev.game_id = r.m_nGameID;
            ev.eresult = r.m_eResult;
            ev.steam_id = r.m_steamIDUser;
            queue_guest_callback_locked(&ev);
        } else if (msg.m_iCallback == k_iCallback_UserStatsStored &&
                   msg.m_pubParam && msg.m_cubParam >= (int)sizeof(MacUserStatsStored_t)) {
            MacUserStatsStored_t r;
            memcpy(&r, msg.m_pubParam, sizeof(r));
            fprintf(stderr, "[steam] UserStatsStored_t (gameID=%llu eResult=%d)\n",
                    (unsigned long long)r.m_nGameID, r.m_eResult);
            if (r.m_eResult == 1) {
                bool dirty = false;
                for (int i = 0; i < BAYO_ACH_COUNT; i++) {
                    if (g_ledger[i].pending_store) {
                        g_ledger[i].pending_store = false;
                        g_ledger[i].synced = true;
                        dirty = true;
                    }
                }
                if (dirty) ledger_save_locked();
                snprintf(g_last_store_status, sizeof(g_last_store_status), "StoreStats OK (eResult=1)");
            } else {
                for (int i = 0; i < BAYO_ACH_COUNT; i++) g_ledger[i].pending_store = false;
                snprintf(g_last_store_status, sizeof(g_last_store_status), "StoreStats failed (eResult=%d)", r.m_eResult);
            }
            PendingGuestCallback ev;
            memset(&ev, 0, sizeof(ev));
            ev.callback_id = k_iCallback_UserStatsStored;
            ev.game_id = r.m_nGameID;
            ev.eresult = r.m_eResult;
            queue_guest_callback_locked(&ev);
        } else if (msg.m_iCallback == k_iCallback_UserAchievementStored &&
                   msg.m_pubParam && msg.m_cubParam >= (int)sizeof(MacUserAchievementStored_t)) {
            MacUserAchievementStored_t r;
            memcpy(&r, msg.m_pubParam, sizeof(r));
            r.m_rgchAchievementName[sizeof(r.m_rgchAchievementName) - 1] = 0;
            fprintf(stderr, "[steam] UserAchievementStored_t (name=\"%s\" cur=%u max=%u)\n",
                    r.m_rgchAchievementName, r.m_nCurProgress, r.m_nMaxProgress);
            int idx = find_ach_index(r.m_rgchAchievementName);
            if (idx >= 0 && r.m_nMaxProgress == 0) {
                g_ledger[idx].unlocked = true;
                if (!g_ledger[idx].unlock_time) g_ledger[idx].unlock_time = (uint64_t)time(NULL);
                g_ledger[idx].synced = true;
                g_ledger[idx].pending_store = false;
                ledger_save_locked();
            }
            PendingGuestCallback ev;
            memset(&ev, 0, sizeof(ev));
            ev.callback_id = k_iCallback_UserAchievementStored;
            ev.game_id = r.m_nGameID;
            ev.group_ach = r.m_bGroupAchievement;
            snprintf(ev.ach_name, sizeof(ev.ach_name), "%s", r.m_rgchAchievementName);
            ev.cur_prog = r.m_nCurProgress;
            ev.max_prog = r.m_nMaxProgress;
            queue_guest_callback_locked(&ev);
        }
        g_sc_free_cb(g_real_pipe);
    }
}

static bool real_steam_connect_locked(void) {
    ledger_load_locked();
    if (!g_opt_in) {
        real_steam_disconnect_locked(BAYO_STEAM_STATE_OFF);
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Opt-in disabled (offline)");
        return false;
    }
    if (real_steam_connected_locked()) return true;

    /* Must set App ID 460790 BEFORE dlopen(steamclient.dylib), because steamclient's
     * static constructor reads SteamAppId/SteamGameId during library load (and this
     * also overrides any Non-Steam shortcut ID if launched via Steam). */
    setenv("SteamAppId", "460790", 1);
    setenv("SteamGameId", "460790", 1);

    if (!real_steam_load_lib_locked()) {
        g_steam_state = BAYO_STEAM_STATE_NO_STEAM_APP;
        snprintf(g_last_store_status, sizeof(g_last_store_status), "macOS Steam.app not found");
        fprintf(stderr, "[steam] Real Steam opt-in enabled, but steamclient.dylib was not found; staying offline.\n");
        return false;
    }

    int err = 0;
    if (!g_real_client) {
        g_real_client = g_sc_create_iface("SteamClient017", &err);
        if (!g_real_client) {
            g_steam_state = BAYO_STEAM_STATE_INIT_FAILED;
            snprintf(g_last_store_status, sizeof(g_last_store_status), "CreateInterface failed (%d)", err);
            return false;
        }
    }

    g_real_pipe = ((fn_sc_CreateSteamPipe)sc_vfn(g_real_client, 0x00))(g_real_client);
    if (!g_real_pipe) {
        g_steam_state = BAYO_STEAM_STATE_NOT_RUNNING;
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Steam client not running");
        return false;
    }

    g_real_user = ((fn_sc_ConnectToGlobalUser)sc_vfn(g_real_client, 0x10))(g_real_client, g_real_pipe);
    if (!g_real_user) {
        real_steam_disconnect_locked(BAYO_STEAM_STATE_NOT_RUNNING);
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Steam closed or logged out");
        fprintf(stderr, "[steam] Steam client is not running/logged in; falling back to offline shim.\n");
        return false;
    }

    g_real_suser    = ((fn_sc_GetISteamUser)sc_vfn(g_real_client, 0x28))(g_real_client, g_real_user, g_real_pipe, "SteamUser019");
    g_real_sfriends = ((fn_sc_GetISteamFriends)sc_vfn(g_real_client, 0x40))(g_real_client, g_real_user, g_real_pipe, "SteamFriends015");
    g_real_sutils   = ((fn_sc_GetISteamUtils)sc_vfn(g_real_client, 0x48))(g_real_client, g_real_pipe, "SteamUtils008");
    g_real_sstats   = ((fn_sc_GetISteamUserStats)sc_vfn(g_real_client, 0x68))(g_real_client, g_real_user, g_real_pipe, "STEAMUSERSTATS_INTERFACE_VERSION011");
    g_real_sapps    = ((fn_sc_GetISteamApps)sc_vfn(g_real_client, 0x78))(g_real_client, g_real_user, g_real_pipe, "STEAMAPPS_INTERFACE_VERSION008");
    g_real_sstorage = ((fn_sc_GetISteamRemoteStorage)sc_vfn(g_real_client, 0x88))(g_real_client, g_real_user, g_real_pipe, "STEAMREMOTESTORAGE_INTERFACE_VERSION013");

    if (!g_real_suser || !g_real_sstats || !g_real_sapps) {
        real_steam_disconnect_locked(BAYO_STEAM_STATE_INIT_FAILED);
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Failed to acquire Steam interfaces");
        return false;
    }

    bool logged_on = ((fn_su_BLoggedOn)sc_vfn(g_real_suser, 0x08))(g_real_suser);
    if (!logged_on) {
        real_steam_disconnect_locked(BAYO_STEAM_STATE_NOT_RUNNING);
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Steam account not logged in");
        return false;
    }

    bool owned = ((fn_sa_BIsSubscribedApp)sc_vfn(g_real_sapps, 0x30))(g_real_sapps, BAYO_STEAM_APP_ID);
    if (!owned) {
        real_steam_disconnect_locked(BAYO_STEAM_STATE_NOT_OWNED);
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Account does not own Bayonetta (460790)");
        fprintf(stderr, "[steam] Logged-in Steam account does not own App ID 460790; staying offline.\n");
        return false;
    }

    g_real_steam_id = ((fn_su_GetSteamID)sc_vfn(g_real_suser, 0x10))(g_real_suser);
    const char *pn = g_real_sfriends ? ((fn_sf_GetPersonaName)sc_vfn(g_real_sfriends, 0x00))(g_real_sfriends) : NULL;
    snprintf(g_real_persona, sizeof(g_real_persona), "%s", (pn && pn[0]) ? pn : "Steam User");

    g_steam_state = BAYO_STEAM_STATE_CONNECTED;
    g_real_stats_ready = false;
    snprintf(g_last_store_status, sizeof(g_last_store_status), "Connected to Steam (460790)");

    /* Kick off initial stats fetch and wait briefly (up to 400ms) so schema/unlock state is warm. */
    ((fn_st_RequestCurrentStats)sc_vfn(g_real_sstats, 0x00))(g_real_sstats);
    for (int i = 0; i < 20 && !g_real_stats_ready; i++) {
        real_steam_pump_locked();
        if (g_real_stats_ready) break;
        usleep(20000);
    }
    real_steam_reconcile_ledger_locked();

    uint32_t num_ach = ((fn_st_GetNumAchievements)sc_vfn(g_real_sstats, 0x70))(g_real_sstats);
    bool cl_acct = g_real_sstorage ? ((fn_srs_GetBool)sc_vfn(g_real_sstorage, 0xA8))(g_real_sstorage) : false;
    bool cl_app  = g_real_sstorage ? ((fn_srs_GetBool)sc_vfn(g_real_sstorage, 0xB0))(g_real_sstorage) : false;
    fprintf(stderr, "[steam] Connected to native macOS Steam as \"%s\" (%016llx), AppID=460790, achievements=%u, cloud=%s (acct=%s app=%s)\n",
            g_real_persona, (unsigned long long)g_real_steam_id, num_ach,
            g_cloud_opt_in ? "OPT-IN" : "LOCAL", cl_acct ? "ON" : "OFF", cl_app ? "ON" : "OFF");
    return true;
}

/* ============================================================================
 * Public Runtime API (bayo_steam.h)
 * ============================================================================ */
bool bayo_steam_get_enabled(void) {
    pthread_mutex_lock(&g_steam_mtx);
    bool v = g_opt_in;
    pthread_mutex_unlock(&g_steam_mtx);
    return v;
}

void bayo_steam_set_enabled_from_config(bool enabled) {
    pthread_mutex_lock(&g_steam_mtx);
    if (!g_env_forced) {
        g_opt_in = enabled;
        if (!enabled) g_steam_state = BAYO_STEAM_STATE_OFF;
    }
    pthread_mutex_unlock(&g_steam_mtx);
}

void bayo_steam_set_enabled_from_env(bool enabled) {
    pthread_mutex_lock(&g_steam_mtx);
    g_env_forced = true;
    g_opt_in = enabled;
    if (!enabled) g_steam_state = BAYO_STEAM_STATE_OFF;
    pthread_mutex_unlock(&g_steam_mtx);
}

void bayo_steam_set_enabled(bool enabled) {
    pthread_mutex_lock(&g_steam_mtx);
    g_env_forced = false;
    g_opt_in = enabled;
    if (enabled) {
        real_steam_connect_locked();
    } else {
        real_steam_disconnect_locked(BAYO_STEAM_STATE_OFF);
        snprintf(g_last_store_status, sizeof(g_last_store_status), "Opt-in disabled (offline)");
        fprintf(stderr, "[steam] Real Steam achievements disabled; switched to offline shim.\n");
    }
    pthread_mutex_unlock(&g_steam_mtx);
}

bool bayo_steam_get_toasts_enabled(void) {
    pthread_mutex_lock(&g_steam_mtx);
    bool v = g_toasts_enabled;
    pthread_mutex_unlock(&g_steam_mtx);
    return v;
}

void bayo_steam_set_toasts_enabled(bool enabled) {
    pthread_mutex_lock(&g_steam_mtx);
    g_toasts_enabled = enabled;
    pthread_mutex_unlock(&g_steam_mtx);
}

bool bayo_steam_get_cloud_enabled(void) {
    pthread_mutex_lock(&g_steam_mtx);
    bool v = g_cloud_opt_in;
    pthread_mutex_unlock(&g_steam_mtx);
    return v;
}

void bayo_steam_set_cloud_enabled_from_config(bool enabled) {
    pthread_mutex_lock(&g_steam_mtx);
    g_cloud_opt_in = enabled;
    pthread_mutex_unlock(&g_steam_mtx);
}

void bayo_steam_set_cloud_enabled(bool enabled) {
    pthread_mutex_lock(&g_steam_mtx);
    g_cloud_opt_in = enabled;
    fprintf(stderr, "[steam] Steam Cloud Saves %s\n", enabled ? "ENABLED (forwards ISteamRemoteStorage when connected)" : "DISABLED (local saves)");
    pthread_mutex_unlock(&g_steam_mtx);
}

bool bayo_steam_reconnect(void) {
    pthread_mutex_lock(&g_steam_mtx);
    if (!g_opt_in) {
        pthread_mutex_unlock(&g_steam_mtx);
        return false;
    }
    if (real_steam_connected_locked()) {
        real_steam_pump_locked();
        real_steam_reconcile_ledger_locked();
        pthread_mutex_unlock(&g_steam_mtx);
        return true;
    }
    bool ok = real_steam_connect_locked();
    pthread_mutex_unlock(&g_steam_mtx);
    return ok;
}

const char *bayo_steam_state_name(int state) {
    switch (state) {
        case BAYO_STEAM_STATE_OFF:          return "Offline";
        case BAYO_STEAM_STATE_CONNECTED:    return "Connected";
        case BAYO_STEAM_STATE_NO_STEAM_APP: return "Steam Not Found";
        case BAYO_STEAM_STATE_NOT_RUNNING:  return "Steam Closed";
        case BAYO_STEAM_STATE_NOT_OWNED:    return "Not Owned";
        case BAYO_STEAM_STATE_INIT_FAILED:  return "Init Failed";
        default:                            return "Unknown";
    }
}

void bayo_steam_get_status(BayoSteamStatus *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    if (real_steam_connected_locked()) {
        real_steam_pump_locked();
    }
    out->opt_in = g_opt_in;
    out->env_forced = g_env_forced;
    out->state = g_steam_state;
    out->steam_id = g_real_steam_id;
    snprintf(out->persona, sizeof(out->persona), "%s", g_real_persona);
    out->total_achievements = BAYO_ACH_COUNT;
    out->save_id_mismatch = g_save_id_mismatch ? 1 : 0;
    out->save_steam_id = g_save_conflict_id;
    out->cloud_opt_in = g_cloud_opt_in;
    out->cloud_active = real_steam_cloud_active_locked();
    out->cloud_acct_enabled = (real_steam_connected_locked() && g_real_sstorage)
        ? ((fn_srs_GetBool)sc_vfn(g_real_sstorage, 0xA8))(g_real_sstorage) : false;
    out->cloud_app_enabled = (real_steam_connected_locked() && g_real_sstorage)
        ? ((fn_srs_GetBool)sc_vfn(g_real_sstorage, 0xB0))(g_real_sstorage) : false;
    snprintf(out->last_store_status, sizeof(out->last_store_status), "%s", g_last_store_status);

    int loc = 0, unsynced = 0;
    for (int i = 0; i < BAYO_ACH_COUNT; i++) {
        if (g_ledger[i].unlocked) {
            loc++;
            if (!g_ledger[i].synced) unsynced++;
        }
    }
    out->unlocked_local = loc;
    out->unsynced_count = unsynced;

    if (real_steam_connected_locked()) {
        int st_cnt = 0;
        for (int i = 0; i < BAYO_ACH_COUNT; i++) {
            bool ach = false;
            if (((fn_st_GetAchievement)sc_vfn(g_real_sstats, 0x30))(g_real_sstats, k_bayo_ach_names[i], &ach) && ach) {
                st_cnt++;
            }
        }
        out->unlocked_steam = st_cnt;
    } else {
        out->unlocked_steam = -1;
    }
    pthread_mutex_unlock(&g_steam_mtx);
}

int bayo_steam_sync_ledger(void) {
    int queued = 0;
    bool notify_toast = false;
    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    if (!real_steam_connected_locked()) {
        pthread_mutex_unlock(&g_steam_mtx);
        return 0;
    }
    real_steam_reconcile_ledger_locked();
    for (int i = 0; i < BAYO_ACH_COUNT; i++) {
        if (!g_ledger[i].unlocked || g_ledger[i].synced) continue;
        bool already = false;
        if (((fn_st_GetAchievement)sc_vfn(g_real_sstats, 0x30))(g_real_sstats, k_bayo_ach_names[i], &already) && already) {
            g_ledger[i].synced = true;
            continue;
        }
        bool ok = ((fn_st_SetAchievement)sc_vfn(g_real_sstats, 0x38))(g_real_sstats, k_bayo_ach_names[i]);
        fprintf(stderr, "[steam] Backlog sync SetAchievement(\"%s\") -> %s\n",
                k_bayo_ach_names[i], ok ? "OK" : "FAIL");
        if (ok) {
            g_ledger[i].pending_store = true;
            queued++;
        }
    }
    if (queued > 0) {
        bool st_ok = ((fn_st_StoreStats)sc_vfn(g_real_sstats, 0x50))(g_real_sstats);
        fprintf(stderr, "[steam] Backlog sync StoreStats(%d achievements) -> %s\n",
                queued, st_ok ? "OK" : "FAIL");
        if (st_ok) {
            snprintf(g_last_store_status, sizeof(g_last_store_status), "Syncing %d achievement(s)...", queued);
            for (int w = 0; w < 25; w++) {
                real_steam_pump_locked();
                bool any_pending = false;
                for (int i = 0; i < BAYO_ACH_COUNT; i++) {
                    if (g_ledger[i].pending_store) { any_pending = true; break; }
                }
                if (!any_pending) break;
                usleep(20000);
            }
            notify_toast = g_toasts_enabled;
        } else {
            for (int i = 0; i < BAYO_ACH_COUNT; i++) g_ledger[i].pending_store = false;
            snprintf(g_last_store_status, sizeof(g_last_store_status), "Sync StoreStats failed");
            queued = 0;
        }
    } else {
        ledger_save_locked();
        snprintf(g_last_store_status, sizeof(g_last_store_status), "All offline achievements already synced");
    }
    pthread_mutex_unlock(&g_steam_mtx);

    if (notify_toast && queued > 0) {
        char sub[96];
        snprintf(sub, sizeof(sub), "Synced %d offline achievement%s to Steam", queued, queued == 1 ? "" : "s");
        bayo_overlay_show_achievement_toast("Steam Backlog Synced", sub, true);
    }
    return queued;
}

void bayo_steam_tick(void) {
    if (pthread_mutex_trylock(&g_steam_mtx) != 0) return;
    if (real_steam_connected_locked()) {
        real_steam_pump_locked();
    }
    pthread_mutex_unlock(&g_steam_mtx);
}

void bayo_steam_shutdown(void) {
    pthread_mutex_lock(&g_steam_mtx);
    if (g_real_pipe || g_real_user) {
        real_steam_disconnect_locked(g_opt_in ? BAYO_STEAM_STATE_NOT_RUNNING : BAYO_STEAM_STATE_OFF);
        fprintf(stderr, "[steam] Released native macOS Steam session.\n");
    }
    pthread_mutex_unlock(&g_steam_mtx);
}

/* ============================================================================
 * Generic COM/thiscall interface stubs (return 0 / 1 / string)
 * ============================================================================ */
static void st_ret0_0(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 0); }
static void st_ret0_4(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 4); }
static void st_ret0_8(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 8); }
static void st_ret0_12(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 12); }
static void st_ret1_4(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 1, 4); }

static u32 make_stub_iface(const char *name, BayoComFn custom_fn) {
    BayoComFn vt[64];
    for (int i = 0; i < 64; i++) vt[i] = custom_fn ? custom_fn : st_ret0_0;
    u32 vt_va = bayo_create_com_vtable(vt, 64, (void *)name, name);
    u32 obj_va = bayo_alloc_com(16);
    M32(obj_va) = vt_va;
    return obj_va;
}

static u32 stats_copy_temp_str(const char *s);

/* Specific SteamApps008 methods */
static void sa_BIsSubscribed(XCtx *c, void *u) {
    (void)u;
    bool v = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        v = ((fn_sa_GetBool)sc_vfn(g_real_sapps, 0x00))(g_real_sapps);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 0);
}
static void sa_BIsLowViolence(XCtx *c, void *u) {
    (void)u;
    bool v = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        v = ((fn_sa_GetBool)sc_vfn(g_real_sapps, 0x08))(g_real_sapps);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 0);
}
static void sa_BIsCybercafe(XCtx *c, void *u) {
    (void)u;
    bool v = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        v = ((fn_sa_GetBool)sc_vfn(g_real_sapps, 0x10))(g_real_sapps);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 0);
}
static void sa_BIsVACBanned(XCtx *c, void *u) {
    (void)u;
    bool v = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        v = ((fn_sa_GetBool)sc_vfn(g_real_sapps, 0x18))(g_real_sapps);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 0);
}
static void sa_GetCurrentLang(XCtx *c, void *u) {
    (void)u;
    u32 res = 0;
    pthread_mutex_lock(&g_steam_mtx);
    const char *l = (real_steam_connected_locked() && g_real_sapps)
        ? ((fn_sa_GetStr)sc_vfn(g_real_sapps, 0x20))(g_real_sapps)
        : NULL;
    res = stats_copy_temp_str((l && l[0]) ? l : "english");
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 0);
}
static void sa_GetAvailLangs(XCtx *c, void *u) {
    (void)u;
    u32 res = 0;
    pthread_mutex_lock(&g_steam_mtx);
    const char *l = (real_steam_connected_locked() && g_real_sapps)
        ? ((fn_sa_GetStr)sc_vfn(g_real_sapps, 0x28))(g_real_sapps)
        : NULL;
    res = stats_copy_temp_str((l && l[0]) ? l : "english,japanese,french,italian,german,spanish");
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 0);
}
static void sa_BIsSubscribedApp(XCtx *c, void *u) {
    (void)u;
    u32 app = g_arg(c, 0);
    bool v = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        v = ((fn_sa_BIsSubscribedApp)sc_vfn(g_real_sapps, 0x30))(g_real_sapps, app);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 4);
}
static void sa_BIsDlcInstalled(XCtx *c, void *u) {
    (void)u;
    u32 app = g_arg(c, 0);
    bool v = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        v = ((fn_sa_BIsSubscribedApp)sc_vfn(g_real_sapps, 0x38))(g_real_sapps, app);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 4);
}
static void sa_GetAppBuildId(XCtx *c, void *u) {
    (void)u;
    int32_t bid = 1;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sapps)
        bid = ((fn_sa_GetAppBuildId)sc_vfn(g_real_sapps, 0xB0))(g_real_sapps);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)bid, 0);
}

/* ----------------------------------------------------------------------------
 * Steam ID handling for save portability & real-Steam reconciliation.
 * ------------------------------------------------------------------------- */
static u64 g_steam_id = 0;

static void save_checksum(const u8 *buf, u32 size, u32 out[3]) {
    u32 lo = 0, hi = 0, x = 0;
    for (u32 off = 0x20; off + 4 <= size; off += 4) {
        u32 w; memcpy(&w, buf + off, 4);
        lo += w & 0xFFFFu; hi += w >> 16; x ^= w;
    }
    out[0] = lo; out[1] = hi; out[2] = x;
}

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
        if (i < 0) return id;
        if (!best || mt > best_t) { best = id; best_t = mt; }
    }
    return best;
}

static void resign_foreign_saves(u64 id, bool only_placeholder) {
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
        if (only_placeholder && is_real_steam_id(cur)) { free(b); continue; }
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
    bool explicit_env = false;
    if (env && *env) {
        unsigned long long v = strtoull(env, NULL, 0);
        if (v) { g_steam_id = (u64)v; src = "BAYO_STEAM_ID"; explicit_env = true; }
    }

    pthread_mutex_lock(&g_steam_mtx);
    u64 real_id = real_steam_connected_locked() ? g_real_steam_id : 0;
    pthread_mutex_unlock(&g_steam_mtx);

    u64 save_id = detect_steam_id_from_saves();

    if (!g_steam_id && real_id) {
        g_steam_id = real_id;
        src = "native Steam client";
        if (save_id && save_id != real_id) {
            /* Warn rather than silently re-signing another real account's saves. */
            pthread_mutex_lock(&g_steam_mtx);
            g_save_id_mismatch = true;
            g_save_conflict_id = save_id;
            pthread_mutex_unlock(&g_steam_mtx);
            fprintf(stderr,
                    "[steam] WARNING: Existing saves carry SteamID %016llx but connected Steam account is %016llx.\n"
                    "[steam] Leaving real-account saves untouched (set BAYO_STEAM_ID=%llu to force adoption).\n",
                    (unsigned long long)save_id, (unsigned long long)real_id, (unsigned long long)save_id);
        }
        fprintf(stderr, "[steam] Using SteamID %016llx (%s)\n", (unsigned long long)g_steam_id, src);
        /* Only auto-resign placeholder offline saves to the real account; never overwrite another real account's saves. */
        resign_foreign_saves(g_steam_id, true);
        return g_steam_id;
    }

    if (!g_steam_id && save_id) {
        g_steam_id = save_id;
        src = "existing saves";
    }
    if (!g_steam_id) g_steam_id = BAYO_FAKE_STEAM_ID;
    fprintf(stderr, "[steam] Using SteamID %016llx (%s)\n", (unsigned long long)g_steam_id, src);
    resign_foreign_saves(g_steam_id, !explicit_env && real_id != 0);
    return g_steam_id;
}

/* Specific SteamUser019 methods */
static void su_GetHSteamUser(XCtx *c, void *u) {
    (void)u;
    u32 r = 1u;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_suser)
        r = (u32)((fn_su_GetHSteamUser)sc_vfn(g_real_suser, 0x00))(g_real_suser);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, r, 0);
}
static void su_BLoggedOn(XCtx *c, void *u) {
    (void)u;
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_suser)
        ok = ((fn_su_BLoggedOn)sc_vfn(g_real_suser, 0x08))(g_real_suser);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 0);
}
static void su_GetSteamID(XCtx *c, void *u) {
    (void)u;
    u32 out = g_arg(c, 0);
    if (out) M64(out) = bayo_steam_id();
    ret_stdcall(c, out, 4);
}
static void su_GetUserDataFolder(XCtx *c, void *u) {
    (void)u;
    char *buf = (char *)gptr(g_arg(c, 0));
    int32_t sz = (int32_t)g_arg(c, 1);
    bool ok = false;
    if (buf && sz > 0) {
        pthread_mutex_lock(&g_steam_mtx);
        if (real_steam_connected_locked() && g_real_suser)
            ok = ((fn_su_GetUserDataFolder)sc_vfn(g_real_suser, 0x30))(g_real_suser, buf, sz);
        pthread_mutex_unlock(&g_steam_mtx);
        if (!ok) {
            snprintf(buf, (size_t)sz, "%s", g_save_dir[0] ? g_save_dir : ".");
            ok = true;
        }
    }
    ret_stdcall(c, ok ? 1u : 0u, 8);
}
static void su_GetAuthSessionTicket(XCtx *c, void *u) {
    (void)u;
    void *p = gptr(g_arg(c, 0));
    int32_t max_cb = (int32_t)g_arg(c, 1);
    uint32_t *pcb = (uint32_t *)gptr(g_arg(c, 2));
    u32 r = 1u;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_suser && p && pcb)
        r = ((fn_su_GetAuthSessionTicket)sc_vfn(g_real_suser, 0x68))(g_real_suser, p, max_cb, pcb);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, r, 12);
}
static void su_CancelAuthTicket(XCtx *c, void *u) {
    (void)u;
    u32 h = g_arg(c, 0);
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_suser)
        ((fn_su_CancelAuthTicket)sc_vfn(g_real_suser, 0x80))(g_real_suser, h);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 4);
}
static void su_UserHasLicenseForApp(XCtx *c, void *u) {
    (void)u;
    u64 sid = g_arg64(c, 0);
    u32 app = g_arg(c, 2);
    int32_t r = 0; /* k_EUserHasLicenseResultHasLicense */
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_suser)
        r = ((fn_su_UserHasLicenseForApp)sc_vfn(g_real_suser, 0x88))(g_real_suser, sid, app);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 12);
}
static void su_BIsBehindNAT(XCtx *c, void *u) {
    (void)u;
    bool v = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_suser)
        v = ((fn_su_BIsBehindNAT)sc_vfn(g_real_suser, 0x90))(g_real_suser);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 0);
}

/* Specific SteamUtils008 methods */
static void sutil_GetSecondsSinceAppActive(XCtx *c, void *u) {
    (void)u;
    u32 r = 1u;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        r = ((fn_sutil_GetU32)sc_vfn(g_real_sutils, 0x00))(g_real_sutils);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, r, 0);
}
static void sutil_GetSecondsSinceComputerActive(XCtx *c, void *u) {
    (void)u;
    u32 r = 1u;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        r = ((fn_sutil_GetU32)sc_vfn(g_real_sutils, 0x08))(g_real_sutils);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, r, 0);
}
static void sutil_GetConnectedUniverse(XCtx *c, void *u) {
    (void)u;
    int32_t r = 1; /* k_EUniversePublic */
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        r = ((fn_sutil_GetI32)sc_vfn(g_real_sutils, 0x10))(g_real_sutils);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 0);
}
static void sutil_GetServerRealTime(XCtx *c, void *u) {
    (void)u;
    u32 r = (u32)time(NULL);
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        r = ((fn_sutil_GetU32)sc_vfn(g_real_sutils, 0x18))(g_real_sutils);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, r, 0);
}
static void sutil_GetIPCountry(XCtx *c, void *u) {
    (void)u;
    u32 res = 0;
    pthread_mutex_lock(&g_steam_mtx);
    const char *s = (real_steam_connected_locked() && g_real_sutils)
        ? ((fn_sutil_GetStr)sc_vfn(g_real_sutils, 0x20))(g_real_sutils)
        : NULL;
    res = stats_copy_temp_str((s && s[0]) ? s : "US");
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 0);
}
static void sutil_GetImageSize(XCtx *c, void *u) {
    (void)u;
    int32_t img = (int32_t)g_arg(c, 0);
    uint32_t *pw = (uint32_t *)gptr(g_arg(c, 1));
    uint32_t *ph = (uint32_t *)gptr(g_arg(c, 2));
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils && pw && ph)
        ok = ((fn_sutil_GetImageSize)sc_vfn(g_real_sutils, 0x28))(g_real_sutils, img, pw, ph);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 12);
}
static void sutil_GetImageRGBA(XCtx *c, void *u) {
    (void)u;
    int32_t img = (int32_t)g_arg(c, 0);
    uint8_t *dst = (uint8_t *)gptr(g_arg(c, 1));
    int32_t sz = (int32_t)g_arg(c, 2);
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils && dst && sz > 0)
        ok = ((fn_sutil_GetImageRGBA)sc_vfn(g_real_sutils, 0x30))(g_real_sutils, img, dst, sz);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 12);
}
static void sutil_GetAppID(XCtx *c, void *u) { (void)u; ret_stdcall(c, BAYO_STEAM_APP_ID, 0); }
static void sutil_SetOverlayNotificationPosition(XCtx *c, void *u) {
    (void)u;
    int32_t pos = (int32_t)g_arg(c, 0);
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        ((fn_sutil_SetPos)sc_vfn(g_real_sutils, 0x50))(g_real_sutils, pos);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 4);
}
static void sutil_IsAPICallCompleted(XCtx *c, void *u) {
    (void)u;
    uint64_t h = g_arg64(c, 0);
    uint8_t *pf = (uint8_t *)gptr(g_arg(c, 2));
    bool failed = false;
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils && !(h & 0x4000000000000000ull)) {
        ok = ((fn_sutil_IsAPICallCompleted)sc_vfn(g_real_sutils, 0x58))(g_real_sutils, h, &failed);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (pf) *pf = failed ? 1u : 0u;
    ret_stdcall(c, ok ? 1u : 0u, 12);
}
static void sutil_GetAPICallFailureReason(XCtx *c, void *u) {
    (void)u;
    uint64_t h = g_arg64(c, 0);
    int32_t r = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils && !(h & 0x4000000000000000ull)) {
        r = ((fn_sutil_GetAPICallFailureReason)sc_vfn(g_real_sutils, 0x60))(g_real_sutils, h);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 8);
}
static void sutil_GetAPICallResult(XCtx *c, void *u) {
    (void)u;
    uint64_t h = g_arg64(c, 0);
    u32 dst_va = g_arg(c, 2);
    int32_t cub = (int32_t)g_arg(c, 3);
    int32_t id  = (int32_t)g_arg(c, 4);
    uint8_t *pf = (uint8_t *)gptr(g_arg(c, 5));
    bool ok = false;
    bool failed = false;
    uint8_t tmp[512];
    int32_t tmp_sz = (cub > 0 && cub <= (int32_t)sizeof(tmp)) ? cub : (int32_t)sizeof(tmp);
    memset(tmp, 0, sizeof(tmp));
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils && dst_va && cub > 0 && !(h & 0x4000000000000000ull)) {
        ok = ((fn_sutil_GetAPICallResult)sc_vfn(g_real_sutils, 0x68))(g_real_sutils, h, tmp, tmp_sz, id, &failed);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (pf) *pf = failed ? 1u : 0u;
    if (ok && dst_va && cub > 0) {
        marshal_mac_steam_struct_to_win32(id, tmp, (uint32_t)tmp_sz, dst_va, (uint32_t)cub);
    }
    ret_stdcall(c, ok ? 1u : 0u, 24);
}
static void sutil_IsOverlayEnabled(XCtx *c, void *u) {
    (void)u;
    bool v = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        v = ((fn_sutil_GetBool)sc_vfn(g_real_sutils, 0x88))(g_real_sutils);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, v ? 1u : 0u, 0);
}
static void sutil_GetSteamUILanguage(XCtx *c, void *u) {
    (void)u;
    u32 res = 0;
    pthread_mutex_lock(&g_steam_mtx);
    const char *s = (real_steam_connected_locked() && g_real_sutils)
        ? ((fn_sutil_GetStr)sc_vfn(g_real_sutils, 0xB8))(g_real_sutils)
        : NULL;
    res = stats_copy_temp_str((s && s[0]) ? s : "english");
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 0);
}
static void sutil_SetOverlayNotificationInset(XCtx *c, void *u) {
    (void)u;
    int32_t h = (int32_t)g_arg(c, 0), v = (int32_t)g_arg(c, 1);
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sutils)
        ((fn_sutil_SetInset)sc_vfn(g_real_sutils, 0xC8))(g_real_sutils, h, v);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 8);
}

/* Specific SteamFriends015 methods */
static void sf_GetPersonaName(XCtx *c, void *u) {
    (void)u;
    static u32 s_buf = 0;
    if (!s_buf) s_buf = bayo_alloc_com(128);
    pthread_mutex_lock(&g_steam_mtx);
    const char *nm = (real_steam_connected_locked() && g_real_persona[0]) ? g_real_persona : "Bayonetta";
    snprintf((char *)gptr(s_buf), 128, "%s", nm);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, s_buf, 0);
}
static void sf_GetPersonaState(XCtx *c, void *u) {
    (void)u;
    int32_t st = 1; /* k_EPersonaStateOnline */
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends)
        st = ((fn_sf_GetPersonaState)sc_vfn(g_real_sfriends, 0x10))(g_real_sfriends);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)st, 0);
}
static void sf_GetFriendCount(XCtx *c, void *u) {
    (void)u;
    int32_t flags = (int32_t)g_arg(c, 0);
    int32_t cnt = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends)
        cnt = ((fn_sf_GetFriendCount)sc_vfn(g_real_sfriends, 0x18))(g_real_sfriends, flags);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)cnt, 4);
}
static void sf_GetFriendByIndex(XCtx *c, void *u) {
    (void)u;
    u32 sret = g_arg(c, 0);
    int32_t idx = (int32_t)g_arg(c, 1);
    int32_t flags = (int32_t)g_arg(c, 2);
    uint64_t sid = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends)
        sid = ((fn_sf_GetFriendByIndex)sc_vfn(g_real_sfriends, 0x20))(g_real_sfriends, idx, flags);
    pthread_mutex_unlock(&g_steam_mtx);
    if (sret) M64(sret) = sid;
    ret_stdcall(c, sret, 12);
}
static void sf_GetFriendPersonaName(XCtx *c, void *u) {
    (void)u;
    uint64_t sid = g_arg64(c, 0);
    u32 res = 0;
    pthread_mutex_lock(&g_steam_mtx);
    const char *s = (real_steam_connected_locked() && g_real_sfriends)
        ? ((fn_sf_GetFriendPersonaName)sc_vfn(g_real_sfriends, 0x38))(g_real_sfriends, sid)
        : NULL;
    res = stats_copy_temp_str(s ? s : "");
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 8);
}
static void sf_ActivateGameOverlay(XCtx *c, void *u) {
    (void)u;
    const char *dlg = gstr(g_arg(c, 0));
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends && dlg)
        ((fn_sf_ActivateGameOverlay)sc_vfn(g_real_sfriends, 0xD8))(g_real_sfriends, dlg);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 4);
}
static void sf_ActivateGameOverlayToUser(XCtx *c, void *u) {
    (void)u;
    const char *dlg = gstr(g_arg(c, 0));
    uint64_t sid = g_arg64(c, 1);
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends && dlg)
        ((fn_sf_ActivateGameOverlayToUser)sc_vfn(g_real_sfriends, 0xE0))(g_real_sfriends, dlg, sid);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 12);
}
static void sf_ActivateGameOverlayToWebPage(XCtx *c, void *u) {
    (void)u;
    const char *url = gstr(g_arg(c, 0));
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends && url)
        ((fn_sf_ActivateGameOverlayToWebPage)sc_vfn(g_real_sfriends, 0xE8))(g_real_sfriends, url);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 4);
}
static void sf_ActivateGameOverlayToStore(XCtx *c, void *u) {
    (void)u;
    u32 app = g_arg(c, 0);
    int32_t flag = (int32_t)g_arg(c, 1);
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked() && g_real_sfriends)
        ((fn_sf_ActivateGameOverlayToStore)sc_vfn(g_real_sfriends, 0xF0))(g_real_sfriends, app, flag);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 8);
}

/* ----------------------------------------------------------------------------
 * Steam Async CallResult Queue (ISteamRemoteStorage always stays 100% local!)
 * ------------------------------------------------------------------------- */
typedef struct {
    u64  handle;
    bool is_read;
    bool io_fail;
    u32  eresult;
    u32  offset;
    u32  cub_read;
    u8  *read_buf;
    bool delivered;
} SteamAsyncCall;

typedef struct {
    u32 pCallback;
    u64 hAPICall;
} SteamCallResultReg;

static u64                g_next_api_call = 0x4000000000000001ull;
static SteamAsyncCall     g_async_calls[64];
static int                g_async_call_cnt = 0;
static SteamCallResultReg g_call_regs[64];
static int                g_call_reg_cnt = 0;
static u32                g_cb_param_va = 0;

static bool atomic_write_save(const char *fn, const void *buf, u32 sz) {
    char p[1024], tmp[1088];
    snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
    snprintf(tmp, sizeof(tmp), "%s/.%s.tmp.%d", g_save_dir, fn, (int)getpid());
    FILE *f = fopen(tmp, "wb");
    if (!f) return false;
    size_t nw = sz ? fwrite(buf, 1, sz, f) : 0;
    fflush(f);
    fsync(fileno(f));
    fclose(f);
    if (nw != sz) { unlink(tmp); return false; }
    if (rename(tmp, p) != 0) { unlink(tmp); return false; }
    return true;
}

static void srs_FileWrite(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    const void *buf = gptr(g_arg(c, 1));
    u32 sz = g_arg(c, 2);
    if (!fn || !buf) { ret_stdcall(c, 0, 12); return; }
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked()) {
        bool ok = ((fn_srs_FileWrite)sc_vfn(g_real_sstorage, 0x00))(g_real_sstorage, fn, buf, (int32_t)sz);
        pthread_mutex_unlock(&g_steam_mtx);
        fprintf(stderr, "[steam] Cloud FileWrite(\"%s\", %u bytes) -> %s\n", fn, sz, ok ? "OK" : "FAIL");
        ret_stdcall(c, ok ? 1u : 0u, 12);
        return;
    }
    pthread_mutex_unlock(&g_steam_mtx);
    bool ok = atomic_write_save(fn, buf, sz);
    fprintf(stderr, "[steam] FileWrite(\"%s\", %u bytes) -> %s\n", fn, sz, ok ? "OK" : "FAIL");
    ret_stdcall(c, ok ? 1u : 0u, 12);
}
static void srs_FileRead(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    void *buf = gptr(g_arg(c, 1));
    u32 sz = g_arg(c, 2);
    if (!fn || !buf) { ret_stdcall(c, 0, 12); return; }
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked()) {
        int32_t r = ((fn_srs_FileRead)sc_vfn(g_real_sstorage, 0x08))(g_real_sstorage, fn, buf, (int32_t)sz);
        pthread_mutex_unlock(&g_steam_mtx);
        fprintf(stderr, "[steam] Cloud FileRead(\"%s\", %u) -> %d bytes\n", fn, sz, r);
        ret_stdcall(c, (u32)r, 12);
        return;
    }
    pthread_mutex_unlock(&g_steam_mtx);
    char p[1024]; snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
    FILE *f = fopen(p, "rb");
    if (!f) { ret_stdcall(c, 0, 12); return; }
    size_t n = fread(buf, 1, sz, f); fclose(f);
    fprintf(stderr, "[steam] FileRead(\"%s\", %u) -> %zu bytes\n", fn, sz, n);
    ret_stdcall(c, (u32)n, 12);
}
static void srs_FileWriteAsync(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    const void *buf = gptr(g_arg(c, 1));
    u32 sz = g_arg(c, 2);
    if (!fn || !buf) { c->edx = 0; ret_stdcall(c, 0, 12); return; }
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked()) {
        u64 h = ((fn_srs_FileWriteAsync)sc_vfn(g_real_sstorage, 0x10))(g_real_sstorage, fn, buf, sz);
        pthread_mutex_unlock(&g_steam_mtx);
        fprintf(stderr, "[steam] Cloud FileWriteAsync(\"%s\", %u bytes) -> call=0x%llx\n", fn, sz, (unsigned long long)h);
        c->edx = (u32)(h >> 32);
        ret_stdcall(c, (u32)h, 12);
        return;
    }
    pthread_mutex_unlock(&g_steam_mtx);
    bool ok = atomic_write_save(fn, buf, sz);
    fprintf(stderr, "[steam] FileWriteAsync(\"%s\", %u bytes) -> %s\n", fn, sz, ok ? "OK" : "FAIL");
    pthread_mutex_lock(&g_steam_mtx);
    u64 h = g_next_api_call++;
    if (g_async_call_cnt >= 64) {
        if (g_async_calls[0].read_buf) free(g_async_calls[0].read_buf);
        memmove(&g_async_calls[0], &g_async_calls[1], sizeof(SteamAsyncCall) * 63);
        g_async_call_cnt = 63;
    }
    SteamAsyncCall *ac = &g_async_calls[g_async_call_cnt++];
    memset(ac, 0, sizeof(*ac));
    ac->handle  = h;
    ac->is_read = false;
    ac->io_fail = !ok;
    ac->eresult = ok ? 1u : 2u;
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 12);
}
static void srs_FileReadAsync(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    u32 off = g_arg(c, 1);
    u32 sz  = g_arg(c, 2);
    if (!fn) { c->edx = 0; ret_stdcall(c, 0, 12); return; }
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked()) {
        u64 h = ((fn_srs_FileReadAsync)sc_vfn(g_real_sstorage, 0x18))(g_real_sstorage, fn, off, sz);
        pthread_mutex_unlock(&g_steam_mtx);
        fprintf(stderr, "[steam] Cloud FileReadAsync(\"%s\", off=%u, sz=%u) -> call=0x%llx\n",
                fn, off, sz, (unsigned long long)h);
        c->edx = (u32)(h >> 32);
        ret_stdcall(c, (u32)h, 12);
        return;
    }
    pthread_mutex_unlock(&g_steam_mtx);
    char p[1024]; snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
    FILE *f = fopen(p, "rb");
    u8 *rbuf = NULL;
    u32 nread = 0;
    bool ok = false;
    if (f) {
        if (fseek(f, (long)off, SEEK_SET) == 0) {
            rbuf = sz ? (u8 *)malloc(sz) : NULL;
            if (!sz || rbuf) {
                nread = sz ? (u32)fread(rbuf, 1, sz, f) : 0;
                ok = true;
            }
        }
        fclose(f);
    }
    fprintf(stderr, "[steam] FileReadAsync(\"%s\", off=%u, sz=%u) -> %s (%u bytes)\n",
            fn, off, sz, ok ? "OK" : "FAIL", nread);
    pthread_mutex_lock(&g_steam_mtx);
    u64 h = g_next_api_call++;
    if (g_async_call_cnt >= 64) {
        if (g_async_calls[0].read_buf) free(g_async_calls[0].read_buf);
        memmove(&g_async_calls[0], &g_async_calls[1], sizeof(SteamAsyncCall) * 63);
        g_async_call_cnt = 63;
    }
    SteamAsyncCall *ac = &g_async_calls[g_async_call_cnt++];
    memset(ac, 0, sizeof(*ac));
    ac->handle   = h;
    ac->is_read  = true;
    ac->io_fail  = !ok;
    ac->eresult  = ok ? 1u : 2u;
    ac->offset   = off;
    ac->cub_read = nread;
    ac->read_buf = rbuf;
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 12);
}
static void srs_FileReadAsyncComplete(XCtx *c, void *u) {
    (void)u;
    u64 h = ((u64)g_arg(c, 1) << 32) | (u64)g_arg(c, 0);
    void *dst = gptr(g_arg(c, 2));
    u32 want = g_arg(c, 3);
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (!(h & 0x4000000000000000ull) && real_steam_connected_locked() && g_real_sstorage && dst) {
        ok = ((fn_srs_FileReadAsyncComplete)sc_vfn(g_real_sstorage, 0x20))(g_real_sstorage, h, dst, want);
        pthread_mutex_unlock(&g_steam_mtx);
        ret_stdcall(c, ok ? 1u : 0u, 16);
        return;
    }
    for (int i = 0; i < g_async_call_cnt; i++) {
        if (g_async_calls[i].handle == h && g_async_calls[i].is_read) {
            u32 n = g_async_calls[i].cub_read < want ? g_async_calls[i].cub_read : want;
            if (dst && g_async_calls[i].read_buf && n) memcpy(dst, g_async_calls[i].read_buf, n);
            if (g_async_calls[i].read_buf) { free(g_async_calls[i].read_buf); g_async_calls[i].read_buf = NULL; }
            ok = (g_async_calls[i].eresult == 1u);
            memmove(&g_async_calls[i], &g_async_calls[i + 1], sizeof(SteamAsyncCall) * (size_t)(g_async_call_cnt - i - 1));
            g_async_call_cnt--;
            break;
        }
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 16);
}
static void srs_FileForget(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (fn && real_steam_cloud_active_locked())
        ok = ((fn_srs_FileBool)sc_vfn(g_real_sstorage, 0x28))(g_real_sstorage, fn);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 4);
}
static void srs_FileDelete(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    if (fn) {
        pthread_mutex_lock(&g_steam_mtx);
        if (real_steam_cloud_active_locked()) {
            bool ok = ((fn_srs_FileBool)sc_vfn(g_real_sstorage, 0x30))(g_real_sstorage, fn);
            pthread_mutex_unlock(&g_steam_mtx);
            fprintf(stderr, "[steam] Cloud FileDelete(\"%s\") -> %s\n", fn, ok ? "OK" : "FAIL");
            ret_stdcall(c, ok ? 1u : 0u, 4);
            return;
        }
        pthread_mutex_unlock(&g_steam_mtx);
        char p[1024]; snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
        bool ok = (unlink(p) == 0);
        fprintf(stderr, "[steam] FileDelete(\"%s\") -> %s\n", fn, ok ? "OK" : "FAIL");
        ret_stdcall(c, ok ? 1u : 0u, 4);
        return;
    }
    ret_stdcall(c, 0, 4);
}
static void srs_FileShare(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (fn && real_steam_cloud_active_locked())
        h = ((fn_srs_FileShare)sc_vfn(g_real_sstorage, 0x38))(g_real_sstorage, fn);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 4);
}
static void srs_SetSyncPlatforms(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    int32_t plats = (int32_t)g_arg(c, 1);
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (fn && real_steam_cloud_active_locked())
        ok = ((fn_srs_SetSyncPlatforms)sc_vfn(g_real_sstorage, 0x40))(g_real_sstorage, fn, plats);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 8);
}
static void srs_FileExists(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    if (fn) {
        pthread_mutex_lock(&g_steam_mtx);
        if (real_steam_cloud_active_locked()) {
            bool ok = ((fn_srs_FileBool)sc_vfn(g_real_sstorage, 0x68))(g_real_sstorage, fn);
            pthread_mutex_unlock(&g_steam_mtx);
            ret_stdcall(c, ok ? 1u : 0u, 4);
            return;
        }
        pthread_mutex_unlock(&g_steam_mtx);
        char p[1024]; struct stat st;
        snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
        if (stat(p, &st) == 0) { ret_stdcall(c, 1, 4); return; }
    }
    ret_stdcall(c, 0, 4);
}
static void srs_FilePersisted(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    if (fn) {
        pthread_mutex_lock(&g_steam_mtx);
        if (real_steam_cloud_active_locked()) {
            bool ok = ((fn_srs_FileBool)sc_vfn(g_real_sstorage, 0x70))(g_real_sstorage, fn);
            pthread_mutex_unlock(&g_steam_mtx);
            ret_stdcall(c, ok ? 1u : 0u, 4);
            return;
        }
        pthread_mutex_unlock(&g_steam_mtx);
        char p[1024]; struct stat st;
        snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
        if (stat(p, &st) == 0) { ret_stdcall(c, 1, 4); return; }
    }
    ret_stdcall(c, 0, 4);
}
static void srs_GetFileSize(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    if (fn) {
        pthread_mutex_lock(&g_steam_mtx);
        if (real_steam_cloud_active_locked()) {
            int32_t sz = ((fn_srs_GetFileSize)sc_vfn(g_real_sstorage, 0x78))(g_real_sstorage, fn);
            pthread_mutex_unlock(&g_steam_mtx);
            ret_stdcall(c, (u32)sz, 4);
            return;
        }
        pthread_mutex_unlock(&g_steam_mtx);
        char p[1024]; struct stat st;
        snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
        if (stat(p, &st) == 0) { ret_stdcall(c, (u32)st.st_size, 4); return; }
    }
    ret_stdcall(c, 0, 4);
}
static void srs_GetFileTimestamp(XCtx *c, void *u) {
    (void)u;
    const char *fn = gstr(g_arg(c, 0));
    u64 ts = 0;
    if (fn) {
        pthread_mutex_lock(&g_steam_mtx);
        if (real_steam_cloud_active_locked()) {
            ts = (u64)((fn_srs_GetFileTimestamp)sc_vfn(g_real_sstorage, 0x80))(g_real_sstorage, fn);
            pthread_mutex_unlock(&g_steam_mtx);
            c->edx = (u32)(ts >> 32);
            ret_stdcall(c, (u32)ts, 4);
            return;
        }
        pthread_mutex_unlock(&g_steam_mtx);
        char p[1024]; struct stat st;
        snprintf(p, sizeof(p), "%s/%s", g_save_dir, fn);
        if (stat(p, &st) == 0) ts = (u64)st.st_mtime;
    }
    c->edx = (u32)(ts >> 32);
    ret_stdcall(c, (u32)ts, 4);
}
static void srs_GetFileCount(XCtx *c, void *u) {
    (void)u;
    int32_t cnt = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked())
        cnt = ((fn_srs_GetFileCount)sc_vfn(g_real_sstorage, 0x90))(g_real_sstorage);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)cnt, 0);
}
static void srs_GetFileNameAndSize(XCtx *c, void *u) {
    (void)u;
    int32_t idx = (int32_t)g_arg(c, 0);
    int32_t *psz = (int32_t *)gptr(g_arg(c, 1));
    u32 res = 0;
    pthread_mutex_lock(&g_steam_mtx);
    const char *s = real_steam_cloud_active_locked()
        ? ((fn_srs_GetFileNameAndSize)sc_vfn(g_real_sstorage, 0x98))(g_real_sstorage, idx, psz)
        : NULL;
    res = stats_copy_temp_str(s ? s : "");
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 8);
}
static void srs_GetQuota(XCtx *c, void *u) {
    (void)u;
    int32_t *ptot = (int32_t *)gptr(g_arg(c, 0));
    int32_t *pavail = (int32_t *)gptr(g_arg(c, 1));
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked() && ptot && pavail) {
        bool ok = ((fn_srs_GetQuota)sc_vfn(g_real_sstorage, 0xA0))(g_real_sstorage, ptot, pavail);
        pthread_mutex_unlock(&g_steam_mtx);
        ret_stdcall(c, ok ? 1u : 0u, 8);
        return;
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (ptot)   *ptot   = 100 * 1024 * 1024;
    if (pavail) *pavail =  99 * 1024 * 1024;
    ret_stdcall(c, 1, 8);
}
static void srs_IsCloudEnabledForAccount(XCtx *c, void *u) {
    (void)u;
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked())
        ok = ((fn_srs_GetBool)sc_vfn(g_real_sstorage, 0xA8))(g_real_sstorage);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 0);
}
static void srs_IsCloudEnabledForApp(XCtx *c, void *u) {
    (void)u;
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked())
        ok = ((fn_srs_GetBool)sc_vfn(g_real_sstorage, 0xB0))(g_real_sstorage);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 0);
}
static void srs_SetCloudEnabledForApp(XCtx *c, void *u) {
    (void)u;
    bool en = g_arg(c, 0) != 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked())
        ((fn_srs_SetCloudEnabledForApp)sc_vfn(g_real_sstorage, 0xB8))(g_real_sstorage, en);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, 0, 4);
}
static void srs_UGCDownload(XCtx *c, void *u) {
    (void)u;
    u64 h = g_arg64(c, 0);
    u32 prio = g_arg(c, 2);
    u64 r = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked())
        r = ((fn_srs_UGCDownload)sc_vfn(g_real_sstorage, 0xC0))(g_real_sstorage, h, prio);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(r >> 32);
    ret_stdcall(c, (u32)r, 12);
}
static void srs_UGCRead(XCtx *c, void *u) {
    (void)u;
    u64 h = g_arg64(c, 0);
    void *dst = gptr(g_arg(c, 2));
    int32_t sz = (int32_t)g_arg(c, 3);
    u32 off = g_arg(c, 4);
    int32_t act = (int32_t)g_arg(c, 5);
    int32_t r = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_cloud_active_locked() && dst)
        r = ((fn_srs_UGCRead)sc_vfn(g_real_sstorage, 0xD8))(g_real_sstorage, h, dst, sz, off, act);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 24);
}

/* Specific SteamClient017 interface factory */
static u32 g_iface_user = 0, g_iface_friends = 0, g_iface_utils = 0;
static u32 g_iface_apps = 0, g_iface_stats = 0, g_iface_rs = 0, g_iface_ctrl = 0, g_iface_generic = 0;

static void st_ret0_16(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 16); }
static void st_ret0_20(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 20); }
static void st_ret0_24(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 24); }
static void st_ret0_28(XCtx *c, void *u){ (void)u; ret_stdcall(c, 0, 28); }
static void st_ret0_64_4(XCtx *c, void *u)  { (void)u; c->edx = 0; ret_stdcall(c, 0, 4); }
static void st_ret0_64_8(XCtx *c, void *u)  { (void)u; c->edx = 0; ret_stdcall(c, 0, 8); }
static void st_ret0_64_12(XCtx *c, void *u) { (void)u; c->edx = 0; ret_stdcall(c, 0, 12); }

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

/* ============================================================================
 * ISteamUserStats011 (real Steam forwarding + offline ledger fallback)
 * ============================================================================ */
static u32 g_ach_name_va[BAYO_ACH_COUNT];
static u32 g_attr_ring_va[16];
static int g_attr_ring_idx = 0;

static u32 stats_empty_str(void) {
    static u32 s = 0;
    if (!s) s = bayo_strdup("");
    return s;
}

static u32 stats_copy_temp_str(const char *s) {
    if (!s || !s[0]) return stats_empty_str();
    int slot = g_attr_ring_idx++ & 15;
    if (!g_attr_ring_va[slot]) g_attr_ring_va[slot] = bayo_alloc_com(256);
    snprintf((char *)gptr(g_attr_ring_va[slot]), 256, "%s", s);
    return g_attr_ring_va[slot];
}

static void stats_RequestCurrentStats(XCtx *c, void *u) {
    (void)u;
    bool ok = true;
    bool need_offline_cb = false;
    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    if (real_steam_connected_locked()) {
        ok = ((fn_st_RequestCurrentStats)sc_vfn(g_real_sstats, 0x00))(g_real_sstats);
        if (g_real_stats_ready) {
            /* Stats were already preloaded at connect time; ensure guest gets UserStatsReceived_t. */
            PendingGuestCallback ev;
            memset(&ev, 0, sizeof(ev));
            ev.callback_id = k_iCallback_UserStatsReceived;
            ev.game_id = BAYO_STEAM_APP_ID;
            ev.eresult = 1;
            ev.steam_id = g_real_steam_id;
            queue_guest_callback_locked(&ev);
        }
    } else {
        need_offline_cb = true;
    }
    pthread_mutex_unlock(&g_steam_mtx);

    if (need_offline_cb) {
        /* Offline mode: deliver synthetic UserStatsReceived_t so Bayonetta sets m_bInitialized=1
         * and actually invokes SetAchievement() into our offline ledger. */
        u64 sid = bayo_steam_id();
        pthread_mutex_lock(&g_steam_mtx);
        PendingGuestCallback ev;
        memset(&ev, 0, sizeof(ev));
        ev.callback_id = k_iCallback_UserStatsReceived;
        ev.game_id = BAYO_STEAM_APP_ID;
        ev.eresult = 1;
        ev.steam_id = sid;
        queue_guest_callback_locked(&ev);
        pthread_mutex_unlock(&g_steam_mtx);
    }
    ret_stdcall(c, ok ? 1u : 0u, 0);
}

/* Note: On 32-bit Windows MSVC, overloaded virtual methods in the same class appear
 * in reverse declaration order in the vtable: float before int32. */
static void stats_GetStatFloat(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    u32 out_va = g_arg(c, 1);
    float val = 0.0f;
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_GetStatFloat)sc_vfn(g_real_sstats, 0x10))(g_real_sstats, name, &val);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (out_va) MF32(out_va) = val;
    ret_stdcall(c, ok ? 1u : 0u, 8);
}

static void stats_GetStatInt(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    u32 out_va = g_arg(c, 1);
    int32_t val = 0;
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_GetStatInt)sc_vfn(g_real_sstats, 0x08))(g_real_sstats, name, &val);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (out_va) M32(out_va) = (u32)val;
    ret_stdcall(c, ok ? 1u : 0u, 8);
}

static void stats_SetStatFloat(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    float val = g_argf(c, 1);
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_SetStatFloat)sc_vfn(g_real_sstats, 0x20))(g_real_sstats, name, val);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 8);
}

static void stats_SetStatInt(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    int32_t val = (int32_t)g_arg(c, 1);
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_SetStatInt)sc_vfn(g_real_sstats, 0x18))(g_real_sstats, name, val);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 8);
}

static void stats_UpdateAvgRateStat(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    float count = g_argf(c, 1);
    double len = g_argd(c, 2);
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_UpdateAvgRateStat)sc_vfn(g_real_sstats, 0x28))(g_real_sstats, name, count, len);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 16);
}

static void stats_GetAchievement(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    u32 pb = g_arg(c, 1);
    bool achieved = false;
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_GetAchievement)sc_vfn(g_real_sstats, 0x30))(g_real_sstats, name, &achieved);
        if (ok && achieved) {
            int idx = find_ach_index(name);
            if (idx >= 0 && g_ledger[idx].unlocked && !g_ledger[idx].synced) {
                g_ledger[idx].synced = true;
                ledger_save_locked();
            }
        }
    } else if (name) {
        int idx = find_ach_index(name);
        if (idx >= 0) {
            ok = true;
            achieved = g_ledger[idx].unlocked;
        }
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (pb) M8(pb) = achieved ? 1u : 0u;
    ret_stdcall(c, ok ? 1u : 0u, 8);
}

static void stats_SetAchievement(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    int idx = find_ach_index(name);
    if (idx < 0) {
        fprintf(stderr, "[steam] SetAchievement ignored unknown name: \"%s\"\n", name ? name : "(null)");
        ret_stdcall(c, 0, 4);
        return;
    }

    bool ok = true;
    bool show_toast = false;
    bool toast_on_steam = false;
    char toast_title[128] = {0};
    char toast_sub[160] = {0};

    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    bool was_unlocked_locally = g_ledger[idx].unlocked;
    if (!was_unlocked_locally) {
        g_ledger[idx].unlocked = true;
        g_ledger[idx].unlock_time = (uint64_t)time(NULL);
        g_ledger[idx].synced = false;
        ledger_save_locked();
    }

    if (real_steam_connected_locked()) {
        bool already_on_steam = false;
        bool chk = ((fn_st_GetAchievement)sc_vfn(g_real_sstats, 0x30))(g_real_sstats, name, &already_on_steam);
        if (chk && already_on_steam) {
            if (!g_ledger[idx].synced) {
                g_ledger[idx].synced = true;
                ledger_save_locked();
            }
            fprintf(stderr, "[steam] SetAchievement(\"%s\"): already unlocked on Steam\n", name);
            ok = true;
        } else {
            ok = ((fn_st_SetAchievement)sc_vfn(g_real_sstats, 0x38))(g_real_sstats, name);
            fprintf(stderr, "[steam] SetAchievement(\"%s\") -> %s (real Steam)\n", name, ok ? "OK" : "FAIL");
            if (ok) {
                g_ledger[idx].pending_store = true;
                if (g_toasts_enabled) {
                    const char *dn = ((fn_st_GetAchievementDisplayAttribute)sc_vfn(g_real_sstats, 0x60))(g_real_sstats, name, "name");
                    const char *dd = ((fn_st_GetAchievementDisplayAttribute)sc_vfn(g_real_sstats, 0x60))(g_real_sstats, name, "desc");
                    if (dn && dn[0]) snprintf(toast_title, sizeof(toast_title), "%s", dn);
                    else format_offline_ach_title(name, toast_title, sizeof(toast_title));
                    snprintf(toast_sub, sizeof(toast_sub), "%s", (dd && dd[0]) ? dd : "Unlocked on Steam (Bayonetta)");
                    show_toast = true;
                    toast_on_steam = true;
                }
            }
        }
    } else {
        fprintf(stderr, "[steam] SetAchievement(\"%s\") -> recorded in offline ledger%s\n",
                name, was_unlocked_locally ? " (already recorded)" : "");
        if (!was_unlocked_locally && g_toasts_enabled) {
            format_offline_ach_title(name, toast_title, sizeof(toast_title));
            snprintf(toast_sub, sizeof(toast_sub), "Saved locally · Enable Steam in F1 menu to sync");
            show_toast = true;
            toast_on_steam = false;
        }
    }
    pthread_mutex_unlock(&g_steam_mtx);

    if (show_toast) {
        bayo_overlay_show_achievement_toast(toast_title, toast_sub, toast_on_steam);
    }
    ret_stdcall(c, ok ? 1u : 0u, 4);
}

static void stats_ClearAchievement(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    /* Safety invariant: ClearAchievement must NEVER reach the real Steam client. */
    fprintf(stderr, "[steam] Blocked ClearAchievement(\"%s\") — never forwarded to real Steam\n",
            name ? name : "(null)");
    ret_stdcall(c, 0, 4);
}

static void stats_ResetAllStats(XCtx *c, void *u) {
    (void)u;
    u32 ach_too = g_arg(c, 0);
    /* Safety invariant: ResetAllStats must NEVER reach the real Steam client. */
    fprintf(stderr, "[steam] Blocked ResetAllStats(%u) — never forwarded to real Steam\n", ach_too);
    ret_stdcall(c, 0, 4);
}

static void stats_GetAchievementAndUnlockTime(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    u32 pb = g_arg(c, 1), pt = g_arg(c, 2);
    bool achieved = false;
    uint32_t utime = 0;
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_GetAchievementAndUnlockTime)sc_vfn(g_real_sstats, 0x48))(g_real_sstats, name, &achieved, &utime);
    } else if (name) {
        int idx = find_ach_index(name);
        if (idx >= 0) {
            ok = true;
            achieved = g_ledger[idx].unlocked;
            utime = (uint32_t)g_ledger[idx].unlock_time;
        }
    }
    pthread_mutex_unlock(&g_steam_mtx);
    if (pb) M8(pb) = achieved ? 1u : 0u;
    if (pt) M32(pt) = utime;
    ret_stdcall(c, ok ? 1u : 0u, 12);
}

static void stats_StoreStats(XCtx *c, void *u) {
    (void)u;
    bool ok = true;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked()) {
        ok = ((fn_st_StoreStats)sc_vfn(g_real_sstats, 0x50))(g_real_sstats);
        fprintf(stderr, "[steam] StoreStats() -> %s (real Steam)\n", ok ? "OK" : "FAIL");
        if (!ok) {
            for (int i = 0; i < BAYO_ACH_COUNT; i++) g_ledger[i].pending_store = false;
            snprintf(g_last_store_status, sizeof(g_last_store_status), "StoreStats() returned false");
        } else {
            snprintf(g_last_store_status, sizeof(g_last_store_status), "StoreStats submitted...");
        }
    } else {
        /* Offline mode: deliver synthetic UserStatsStored_t(k_EResultOK) */
        PendingGuestCallback ev;
        memset(&ev, 0, sizeof(ev));
        ev.callback_id = k_iCallback_UserStatsStored;
        ev.game_id = BAYO_STEAM_APP_ID;
        ev.eresult = 1;
        queue_guest_callback_locked(&ev);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 0);
}

static void stats_GetAchievementIcon(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    int32_t handle = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        handle = ((fn_st_GetAchievementIcon)sc_vfn(g_real_sstats, 0x58))(g_real_sstats, name);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)handle, 4);
}

static void stats_GetAchievementDisplayAttribute(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    const char *key  = gstr(g_arg(c, 1));
    u32 res = stats_empty_str();
    pthread_mutex_lock(&g_steam_mtx);
    if (name && key && real_steam_connected_locked()) {
        const char *v = ((fn_st_GetAchievementDisplayAttribute)sc_vfn(g_real_sstats, 0x60))(g_real_sstats, name, key);
        if (v && v[0]) res = stats_copy_temp_str(v);
    } else if (name && key && find_ach_index(name) >= 0) {
        if (strcmp(key, "name") == 0) {
            char buf[128];
            format_offline_ach_title(name, buf, sizeof(buf));
            res = stats_copy_temp_str(buf);
        } else if (strcmp(key, "hidden") == 0) {
            res = stats_copy_temp_str("0");
        }
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 8);
}

static void stats_IndicateAchievementProgress(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    u32 cur = g_arg(c, 1);
    u32 max = g_arg(c, 2);
    bool ok = false;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked()) {
        ok = ((fn_st_IndicateAchievementProgress)sc_vfn(g_real_sstats, 0x68))(g_real_sstats, name, cur, max);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, ok ? 1u : 0u, 12);
}

static void stats_GetNumAchievements(XCtx *c, void *u) {
    (void)u;
    u32 num = BAYO_ACH_COUNT;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked()) {
        u32 real_n = ((fn_st_GetNumAchievements)sc_vfn(g_real_sstats, 0x70))(g_real_sstats);
        if (real_n > 0) num = real_n;
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, num, 0);
}

static void stats_GetAchievementName(XCtx *c, void *u) {
    (void)u;
    u32 idx = g_arg(c, 0);
    u32 s = stats_empty_str();
    pthread_mutex_lock(&g_steam_mtx);
    const char *real_name = NULL;
    if (real_steam_connected_locked()) {
        real_name = ((fn_st_GetAchievementName)sc_vfn(g_real_sstats, 0x78))(g_real_sstats, idx);
    }
    if (real_name && real_name[0]) {
        if (idx < BAYO_ACH_COUNT && strcmp(real_name, k_bayo_ach_names[idx]) == 0) {
            if (!g_ach_name_va[idx]) g_ach_name_va[idx] = bayo_strdup(k_bayo_ach_names[idx]);
            s = g_ach_name_va[idx];
        } else {
            s = stats_copy_temp_str(real_name);
        }
    } else if (idx < BAYO_ACH_COUNT) {
        if (!g_ach_name_va[idx]) g_ach_name_va[idx] = bayo_strdup(k_bayo_ach_names[idx]);
        s = g_ach_name_va[idx];
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, s, 4);
}

static void stats_FindOrCreateLeaderboard(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    int32_t sort_m = (int32_t)g_arg(c, 1);
    int32_t disp_t = (int32_t)g_arg(c, 2);
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked())
        h = ((fn_st_FindOrCreateLeaderboard)sc_vfn(g_real_sstats, 0xB0))(g_real_sstats, name, sort_m, disp_t);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 12);
}
static void stats_FindLeaderboard(XCtx *c, void *u) {
    (void)u;
    const char *name = gstr(g_arg(c, 0));
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (name && real_steam_connected_locked())
        h = ((fn_st_FindLeaderboard)sc_vfn(g_real_sstats, 0xB8))(g_real_sstats, name);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 4);
}
static void stats_GetLeaderboardName(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    u32 res = stats_empty_str();
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked()) {
        const char *s = ((fn_st_GetLeaderboardName)sc_vfn(g_real_sstats, 0xC0))(g_real_sstats, lb);
        if (s && s[0]) res = stats_copy_temp_str(s);
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, res, 8);
}
static void stats_GetLeaderboardEntryCount(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    int32_t r = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        r = ((fn_st_GetLeaderboardInt)sc_vfn(g_real_sstats, 0xC8))(g_real_sstats, lb);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 8);
}
static void stats_GetLeaderboardSortMethod(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    int32_t r = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        r = ((fn_st_GetLeaderboardInt)sc_vfn(g_real_sstats, 0xD0))(g_real_sstats, lb);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 8);
}
static void stats_GetLeaderboardDisplayType(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    int32_t r = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        r = ((fn_st_GetLeaderboardInt)sc_vfn(g_real_sstats, 0xD8))(g_real_sstats, lb);
    pthread_mutex_unlock(&g_steam_mtx);
    ret_stdcall(c, (u32)r, 8);
}
static void stats_DownloadLeaderboardEntries(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    int32_t req = (int32_t)g_arg(c, 2), rstart = (int32_t)g_arg(c, 3), rend = (int32_t)g_arg(c, 4);
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        h = ((fn_st_DownloadLeaderboardEntries)sc_vfn(g_real_sstats, 0xE0))(g_real_sstats, lb, req, rstart, rend);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 20);
}
static void stats_DownloadLeaderboardEntriesForUsers(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    uint64_t *users = (uint64_t *)gptr(g_arg(c, 2));
    int32_t cnt = (int32_t)g_arg(c, 3);
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (users && real_steam_connected_locked())
        h = ((fn_st_DownloadLeaderboardEntriesForUsers)sc_vfn(g_real_sstats, 0xE8))(g_real_sstats, lb, users, cnt);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 16);
}
static void stats_GetDownloadedLeaderboardEntry(XCtx *c, void *u) {
    (void)u;
    u64 entries = g_arg64(c, 0);
    int32_t idx = (int32_t)g_arg(c, 2);
    u32 out_va  = g_arg(c, 3);
    int32_t *details = (int32_t *)gptr(g_arg(c, 4));
    int32_t max_det  = (int32_t)g_arg(c, 5);
    bool ok = false;
    MacLeaderboardEntry_t le;
    memset(&le, 0, sizeof(le));
    pthread_mutex_lock(&g_steam_mtx);
    if (out_va && real_steam_connected_locked())
        ok = ((fn_st_GetDownloadedLeaderboardEntry)sc_vfn(g_real_sstats, 0xF0))(g_real_sstats, entries, idx, &le, details, max_det);
    pthread_mutex_unlock(&g_steam_mtx);
    if (ok && out_va) {
        /* Marshal macOS pack(4) (28B) -> Win32 pack(8) (32B: m_hUGC aligned to +24) */
        M64(out_va + 0)  = le.m_steamIDUser;
        M32(out_va + 8)  = (u32)le.m_nGlobalRank;
        M32(out_va + 12) = (u32)le.m_nScore;
        M32(out_va + 16) = (u32)le.m_cDetails;
        M32(out_va + 20) = 0;
        M64(out_va + 24) = le.m_hUGC;
    }
    ret_stdcall(c, ok ? 1u : 0u, 24);
}
static void stats_UploadLeaderboardScore(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0);
    int32_t method = (int32_t)g_arg(c, 2), score = (int32_t)g_arg(c, 3);
    const int32_t *details = (const int32_t *)gptr(g_arg(c, 4));
    int32_t cnt = (int32_t)g_arg(c, 5);
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        h = ((fn_st_UploadLeaderboardScore)sc_vfn(g_real_sstats, 0xF8))(g_real_sstats, lb, method, score, details, cnt);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 24);
}
static void stats_AttachLeaderboardUGC(XCtx *c, void *u) {
    (void)u;
    u64 lb = g_arg64(c, 0), ugc = g_arg64(c, 2);
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        h = ((fn_st_AttachLeaderboardUGC)sc_vfn(g_real_sstats, 0x100))(g_real_sstats, lb, ugc);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 16);
}
static void stats_GetNumberOfCurrentPlayers(XCtx *c, void *u) {
    (void)u;
    u64 h = 0;
    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked())
        h = ((fn_st_GetNumberOfCurrentPlayers)sc_vfn(g_real_sstats, 0x108))(g_real_sstats);
    pthread_mutex_unlock(&g_steam_mtx);
    c->edx = (u32)(h >> 32);
    ret_stdcall(c, (u32)h, 0);
}

static void init_steam_ifaces(void) {
    if (g_iface_user) return;
    /* SteamUser019 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[0]  = su_GetHSteamUser;
        vt[1]  = su_BLoggedOn;
        vt[2]  = su_GetSteamID;
        vt[3]  = st_ret0_20;
        vt[4]  = st_ret0_8;
        vt[5]  = st_ret0_12;
        vt[6]  = su_GetUserDataFolder;
        vt[9]  = st_ret0_12;
        vt[10] = st_ret0_28;
        vt[11] = st_ret0_24;
        vt[13] = su_GetAuthSessionTicket;
        vt[14] = st_ret0_16;
        vt[15] = st_ret0_8;
        vt[16] = su_CancelAuthTicket;
        vt[17] = su_UserHasLicenseForApp;
        vt[18] = su_BIsBehindNAT;
        vt[19] = st_ret0_16;
        vt[20] = st_ret0_64_8;
        vt[21] = st_ret0_12;
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamUser");
        g_iface_user = bayo_alloc_com(16); M32(g_iface_user) = v;
    }
    /* SteamFriends015 */
    {
        BayoComFn vt[64]; for (int i = 0; i < 64; i++) vt[i] = st_ret0_0;
        vt[0]  = sf_GetPersonaName;
        vt[1]  = st_ret0_64_4;
        vt[2]  = sf_GetPersonaState;
        vt[3]  = sf_GetFriendCount;
        vt[4]  = sf_GetFriendByIndex;
        vt[7]  = sf_GetFriendPersonaName;
        vt[27] = sf_ActivateGameOverlay;
        vt[28] = sf_ActivateGameOverlayToUser;
        vt[29] = sf_ActivateGameOverlayToWebPage;
        vt[30] = sf_ActivateGameOverlayToStore;
        u32 v = bayo_create_com_vtable(vt, 64, NULL, "ISteamFriends");
        g_iface_friends = bayo_alloc_com(16); M32(g_iface_friends) = v;
    }
    /* SteamUtils008 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[0]  = sutil_GetSecondsSinceAppActive;
        vt[1]  = sutil_GetSecondsSinceComputerActive;
        vt[2]  = sutil_GetConnectedUniverse;
        vt[3]  = sutil_GetServerRealTime;
        vt[4]  = sutil_GetIPCountry;
        vt[5]  = sutil_GetImageSize;
        vt[6]  = sutil_GetImageRGBA;
        vt[9]  = sutil_GetAppID;
        vt[10] = sutil_SetOverlayNotificationPosition;
        vt[11] = sutil_IsAPICallCompleted;
        vt[12] = sutil_GetAPICallFailureReason;
        vt[13] = sutil_GetAPICallResult;
        vt[17] = sutil_IsOverlayEnabled;
        vt[23] = sutil_GetSteamUILanguage;
        vt[25] = sutil_SetOverlayNotificationInset;
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamUtils");
        g_iface_utils = bayo_alloc_com(16); M32(g_iface_utils) = v;
    }
    /* SteamApps008 (exact SDK vtable slot order) */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[0]  = sa_BIsSubscribed;
        vt[1]  = sa_BIsLowViolence;
        vt[2]  = sa_BIsCybercafe;
        vt[3]  = sa_BIsVACBanned;
        vt[4]  = sa_GetCurrentLang;
        vt[5]  = sa_GetAvailLangs;
        vt[6]  = sa_BIsSubscribedApp;
        vt[7]  = sa_BIsDlcInstalled;
        vt[22] = sa_GetAppBuildId;
        u32 v = bayo_create_com_vtable(vt, 32, NULL, "ISteamApps");
        g_iface_apps = bayo_alloc_com(16); M32(g_iface_apps) = v;
    }
    /* SteamRemoteStorage013 (local by default; forwards to Steam Cloud when opted in & connected) */
    {
        BayoComFn vt[48]; for (int i = 0; i < 48; i++) vt[i] = st_ret0_0;
        vt[0]  = srs_FileWrite;
        vt[1]  = srs_FileRead;
        vt[2]  = srs_FileWriteAsync;
        vt[3]  = srs_FileReadAsync;
        vt[4]  = srs_FileReadAsyncComplete;
        vt[5]  = srs_FileForget;
        vt[6]  = srs_FileDelete;
        vt[7]  = srs_FileShare;
        vt[8]  = srs_SetSyncPlatforms;
        vt[9]  = st_ret0_64_4;
        vt[10] = st_ret0_16;
        vt[11] = st_ret0_8;
        vt[12] = st_ret0_8;
        vt[13] = srs_FileExists;
        vt[14] = srs_FilePersisted;
        vt[15] = srs_GetFileSize;
        vt[16] = srs_GetFileTimestamp;
        vt[17] = st_ret0_4;
        vt[18] = srs_GetFileCount;
        vt[19] = srs_GetFileNameAndSize;
        vt[20] = srs_GetQuota;
        vt[21] = srs_IsCloudEnabledForAccount;
        vt[22] = srs_IsCloudEnabledForApp;
        vt[23] = srs_SetCloudEnabledForApp;
        vt[24] = srs_UGCDownload;
        vt[25] = st_ret0_16;
        vt[26] = st_ret0_24;
        vt[27] = srs_UGCRead;
        u32 v = bayo_create_com_vtable(vt, 48, NULL, "ISteamRemoteStorage");
        g_iface_rs = bayo_alloc_com(16); M32(g_iface_rs) = v;
    }
    /* ISteamUserStats011 (MSVC 32-bit vtable order & stack cleanups) */
    {
        BayoComFn vt[48]; for (int i = 0; i < 48; i++) vt[i] = st_ret0_0;
        vt[0]  = stats_RequestCurrentStats;            /* RequestCurrentStats()                   */
        vt[1]  = stats_GetStatFloat;                   /* GetStat(name, float*)               (8) */
        vt[2]  = stats_GetStatInt;                     /* GetStat(name, int32*)               (8) */
        vt[3]  = stats_SetStatFloat;                   /* SetStat(name, float)                (8) */
        vt[4]  = stats_SetStatInt;                     /* SetStat(name, int32)                (8) */
        vt[5]  = stats_UpdateAvgRateStat;              /* UpdateAvgRateStat                  (16) */
        vt[6]  = stats_GetAchievement;                 /* GetAchievement(name, bool*)         (8) */
        vt[7]  = stats_SetAchievement;                 /* SetAchievement(name)                (4) */
        vt[8]  = stats_ClearAchievement;               /* ClearAchievement(name) [BLOCKED]    (4) */
        vt[9]  = stats_GetAchievementAndUnlockTime;    /* (name, bool*, uint32*)             (12) */
        vt[10] = stats_StoreStats;                     /* StoreStats()                            */
        vt[11] = stats_GetAchievementIcon;             /* GetAchievementIcon(name)            (4) */
        vt[12] = stats_GetAchievementDisplayAttribute; /* (name, attr)                        (8) */
        vt[13] = stats_IndicateAchievementProgress;    /* (name, cur, max)                   (12) */
        vt[14] = stats_GetNumAchievements;             /* GetNumAchievements()                    */
        vt[15] = stats_GetAchievementName;             /* GetAchievementName(idx)             (4) */
        vt[16] = st_ret0_64_8;                         /* RequestUserStats(CSteamID)          (8) */
        vt[17] = st_ret0_16;                           /* GetUserStat(float*)                (16) */
        vt[18] = st_ret0_16;                           /* GetUserStat(int32*)                (16) */
        vt[19] = st_ret0_16;                           /* GetUserAchievement                 (16) */
        vt[20] = st_ret0_20;                           /* GetUserAchievementAndUnlockTime    (20) */
        vt[21] = stats_ResetAllStats;                  /* ResetAllStats(bool) [BLOCKED]       (4) */
        vt[22] = stats_FindOrCreateLeaderboard;        /* FindOrCreateLeaderboard            (12) */
        vt[23] = stats_FindLeaderboard;                /* FindLeaderboard(name)               (4) */
        vt[24] = stats_GetLeaderboardName;             /* GetLeaderboardName(u64 lb)          (8) */
        vt[25] = stats_GetLeaderboardEntryCount;       /* GetLeaderboardEntryCount(u64 lb)    (8) */
        vt[26] = stats_GetLeaderboardSortMethod;       /* GetLeaderboardSortMethod(u64 lb)    (8) */
        vt[27] = stats_GetLeaderboardDisplayType;      /* GetLeaderboardDisplayType(u64 lb)   (8) */
        vt[28] = stats_DownloadLeaderboardEntries;     /* DownloadLeaderboardEntries         (20) */
        vt[29] = stats_DownloadLeaderboardEntriesForUsers; /* DownloadLeaderboardEntriesForUsers (16) */
        vt[30] = stats_GetDownloadedLeaderboardEntry;  /* GetDownloadedLeaderboardEntry      (24) */
        vt[31] = stats_UploadLeaderboardScore;         /* UploadLeaderboardScore             (24) */
        vt[32] = stats_AttachLeaderboardUGC;           /* AttachLeaderboardUGC               (16) */
        vt[33] = stats_GetNumberOfCurrentPlayers;      /* GetNumberOfCurrentPlayers()             */
        vt[34] = st_ret0_0;                            /* RequestGlobalAchievementPercentages()   */
        vt[35] = st_ret0_16;                           /* GetMostAchievedAchievementInfo     (16) */
        vt[36] = st_ret0_20;                           /* GetNextMostAchievedAchievementInfo (20) */
        vt[37] = st_ret0_8;                            /* GetAchievementAchievedPercent       (8) */
        vt[38] = st_ret0_4;                            /* RequestGlobalStats(int)             (4) */
        vt[39] = st_ret0_8;                            /* GetGlobalStat(int64*)               (8) */
        vt[40] = st_ret0_8;                            /* GetGlobalStat(double*)              (8) */
        vt[41] = st_ret0_12;                           /* GetGlobalStatHistory(int64*)       (12) */
        vt[42] = st_ret0_12;                           /* GetGlobalStatHistory(double*)      (12) */
        vt[43] = st_ret0_12;                           /* GetAchievementProgressLimits       (12) */
        u32 v = bayo_create_com_vtable(vt, 48, NULL, "ISteamUserStats");
        g_iface_stats = bayo_alloc_com(16); M32(g_iface_stats) = v;
    }
    /* ISteamController005 */
    {
        BayoComFn vt[32]; for (int i = 0; i < 32; i++) vt[i] = st_ret0_0;
        vt[0]  = st_ret0_0;
        vt[1]  = st_ret0_0;
        vt[2]  = st_ret0_0;
        vt[3]  = st_ret0_4;
        vt[4]  = st_ret0_8;
        vt[5]  = st_ret0_64_4;
        vt[6]  = st_ret0_16;
        vt[7]  = st_ret0_64_8;
        vt[8]  = st_ret0_64_4;
        vt[9]  = st_ret0_16;
        vt[10] = st_ret0_28;
        vt[11] = st_ret0_64_4;
        vt[12] = sc_GetAnalogActionData;
        vt[13] = st_ret0_28;
        vt[14] = st_ret0_16;
        vt[15] = st_ret0_16;
        vt[16] = st_ret0_28;
        vt[17] = st_ret0_16;
        vt[18] = st_ret0_24;
        vt[19] = st_ret0_8;
        vt[20] = st_ret0_64_4;
        vt[21] = sc_GetMotionData;
        vt[22] = st_ret0_28;
        vt[23] = st_ret0_28;
        vt[24] = st_ret0_4;
        vt[25] = st_ret0_4;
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
    vt[9] = sc_GetISteamUtils;
    u32 v = bayo_create_com_vtable(vt, 48, NULL, "ISteamClient");
    sc = bayo_alloc_com(16); M32(sc) = v;
    return sc;
}

/* ============================================================================
 * steam_api.dll cdecl exports
 * ============================================================================ */
static void steam_Init(XCtx *c) {
    pthread_mutex_lock(&g_steam_mtx);
    ledger_load_locked();
    bool connected = g_opt_in ? real_steam_connect_locked() : false;
    pthread_mutex_unlock(&g_steam_mtx);
    fprintf(stderr, "[steam] SteamAPI_Init() -> true (%s)\n",
            connected ? "native macOS Steam connected" : "offline shim");
    ret_cdecl(c, 1);
}

static void steam_Shutdown(XCtx *c) {
    bayo_steam_shutdown();
    ret_cdecl(c, 0);
}

/* Never call real SteamAPI_RestartAppIfNecessary — Steam has no macOS depot for 460790. */
static void steam_RestartAppIfNecessary(XCtx *c) {
    ret_cdecl(c, 0);
}

static void steam_RunCallbacks(XCtx *c) {
    typedef struct {
        u32 pCallback;
        u64 hAPICall;
        bool is_read;
        bool io_fail;
        u32 eresult;
        u32 offset;
        u32 cub_read;
    } PendingDispatch;

    PendingDispatch todo[16];
    int ntodo = 0;

    typedef struct {
        u32 pCallback;
        PendingRealCallResult cr;
    } RealCallResultDispatch;
    RealCallResultDispatch real_cr_todo[16];
    int nreal_cr = 0;

    PendingGuestCallback cb_todo[16];
    int ncb = 0;
    SteamCallbackReg regs_snap[64];
    int nregs = 0;

    pthread_mutex_lock(&g_steam_mtx);
    if (real_steam_connected_locked()) {
        real_steam_pump_locked();
    }

    /* 1a. Drain completed local synthetic async RemoteStorage CallResults */
    for (int r = 0; r < g_call_reg_cnt && ntodo < 16; ) {
        u64 h = g_call_regs[r].hAPICall;
        int found = -1;
        for (int a = 0; a < g_async_call_cnt; a++) {
            if (g_async_calls[a].handle == h && !g_async_calls[a].delivered) {
                found = a;
                break;
            }
        }
        if (found >= 0) {
            SteamAsyncCall *ac = &g_async_calls[found];
            todo[ntodo].pCallback = g_call_regs[r].pCallback;
            todo[ntodo].hAPICall  = h;
            todo[ntodo].is_read   = ac->is_read;
            todo[ntodo].io_fail   = ac->io_fail;
            todo[ntodo].eresult   = ac->eresult;
            todo[ntodo].offset    = ac->offset;
            todo[ntodo].cub_read  = ac->cub_read;
            ntodo++;
            ac->delivered = true;
            if (!ac->is_read) {
                memmove(&g_async_calls[found], &g_async_calls[found + 1],
                        sizeof(SteamAsyncCall) * (size_t)(g_async_call_cnt - found - 1));
                g_async_call_cnt--;
            }
            memmove(&g_call_regs[r], &g_call_regs[r + 1],
                    sizeof(SteamCallResultReg) * (size_t)(g_call_reg_cnt - r - 1));
            g_call_reg_cnt--;
        } else {
            r++;
        }
    }

    /* 1b. Drain completed real Steam async CallResults (Leaderboards, Cloud Async, etc.) */
    for (int i = 0; i < g_pending_real_cr_cnt && nreal_cr < 16; ) {
        u64 h = g_pending_real_cr[i].hAPICall;
        bool matched = false;
        for (int r = 0; r < g_call_reg_cnt && nreal_cr < 16; ) {
            if (g_call_regs[r].hAPICall == h) {
                real_cr_todo[nreal_cr].pCallback = g_call_regs[r].pCallback;
                real_cr_todo[nreal_cr].cr = g_pending_real_cr[i];
                nreal_cr++;
                matched = true;
                memmove(&g_call_regs[r], &g_call_regs[r + 1],
                        sizeof(SteamCallResultReg) * (size_t)(g_call_reg_cnt - r - 1));
                g_call_reg_cnt--;
            } else {
                r++;
            }
        }
        if (matched || g_pending_real_cr_cnt > 16) {
            memmove(&g_pending_real_cr[i], &g_pending_real_cr[i + 1],
                    sizeof(PendingRealCallResult) * (size_t)(g_pending_real_cr_cnt - i - 1));
            g_pending_real_cr_cnt--;
        } else {
            i++;
        }
    }

    /* 2. Drain queued broadcast callbacks (UserStatsReceived/Stored/AchievementStored) */
    if (g_pending_cb_cnt > 0 && g_cb_reg_cnt > 0) {
        ncb = g_pending_cb_cnt < 16 ? g_pending_cb_cnt : 16;
        memcpy(cb_todo, g_pending_cbs, sizeof(PendingGuestCallback) * (size_t)ncb);
        if (g_pending_cb_cnt > ncb) {
            memmove(&g_pending_cbs[0], &g_pending_cbs[ncb],
                    sizeof(PendingGuestCallback) * (size_t)(g_pending_cb_cnt - ncb));
            g_pending_cb_cnt -= ncb;
        } else {
            g_pending_cb_cnt = 0;
        }
        nregs = g_cb_reg_cnt;
        memcpy(regs_snap, g_cb_regs, sizeof(SteamCallbackReg) * (size_t)nregs);
    } else if (g_pending_cb_cnt > 0 && g_cb_reg_cnt == 0) {
        /* Keep pending callbacks briefly until guest registers its handlers. */
    }
    pthread_mutex_unlock(&g_steam_mtx);

    if ((ntodo > 0 || nreal_cr > 0 || ncb > 0) && !g_cb_param_va) {
        g_cb_param_va = bayo_alloc_com(512);
    }

    /* Dispatch local CallResults (MSVC CCallResult vtable slot 0: Run(pvParam, bIOFailure, hAPICall)) */
    for (int i = 0; i < ntodo; i++) {
        u32 pCb = todo[i].pCallback;
        if (!pCb) continue;
        u32 vtbl = M32(pCb);
        if (!vtbl) continue;
        u32 run_fn = M32(vtbl + 0);
        if (!run_fn) continue;
        memset(gptr(g_cb_param_va), 0, 512);
        if (todo[i].is_read) {
            M64(g_cb_param_va + 0)  = todo[i].hAPICall;
            M32(g_cb_param_va + 8)  = todo[i].eresult;
            M32(g_cb_param_va + 12) = todo[i].offset;
            M32(g_cb_param_va + 16) = todo[i].cub_read;
        } else {
            M32(g_cb_param_va + 0)  = todo[i].eresult;
        }
        u32 args[4] = {
            g_cb_param_va,
            todo[i].io_fail ? 1u : 0u,
            (u32)todo[i].hAPICall,
            (u32)(todo[i].hAPICall >> 32)
        };
        bayo_call_guest_thiscall(c, pCb, run_fn, 4, args);
    }

    /* Dispatch real Steam CallResults (marshaled from macOS pack(4) -> Win32 pack(8)) */
    for (int i = 0; i < nreal_cr; i++) {
        u32 pCb = real_cr_todo[i].pCallback;
        if (!pCb) continue;
        u32 vtbl = M32(pCb);
        if (!vtbl) continue;
        u32 run_fn = M32(vtbl + 0);
        if (!run_fn) continue;
        marshal_mac_steam_struct_to_win32(real_cr_todo[i].cr.iCallback,
                                          real_cr_todo[i].cr.data,
                                          real_cr_todo[i].cr.cubParam,
                                          g_cb_param_va, 512);
        u64 h = real_cr_todo[i].cr.hAPICall;
        u32 args[4] = {
            g_cb_param_va,
            real_cr_todo[i].cr.io_fail ? 1u : 0u,
            (u32)h,
            (u32)(h >> 32)
        };
        bayo_call_guest_thiscall(c, pCb, run_fn, 4, args);
    }

    /* Dispatch broadcast CCallbacks (MSVC CCallbackBase vtable slot 1: Run(pvParam)).
     * Structs are packed with Windows 32-bit pack(8) layout matching Bayonetta.exe. */
    for (int i = 0; i < ncb; i++) {
        memset(gptr(g_cb_param_va), 0, 256);
        if (cb_todo[i].callback_id == k_iCallback_UserStatsReceived) {
            /* Windows pack(8), sizeof=0x18: gameID@0, eResult@8, pad@12, steamID@16 */
            M64(g_cb_param_va + 0)  = cb_todo[i].game_id;
            M32(g_cb_param_va + 8)  = (u32)cb_todo[i].eresult;
            M64(g_cb_param_va + 16) = cb_todo[i].steam_id;
        } else if (cb_todo[i].callback_id == k_iCallback_UserStatsStored) {
            /* Windows pack(8), sizeof=0x10: gameID@0, eResult@8 */
            M64(g_cb_param_va + 0) = cb_todo[i].game_id;
            M32(g_cb_param_va + 8) = (u32)cb_todo[i].eresult;
        } else if (cb_todo[i].callback_id == k_iCallback_UserAchievementStored) {
            /* Windows pack(8), sizeof=0x98: gameID@0, group@8, name[128]@9, cur@140, max@144 */
            M64(g_cb_param_va + 0) = cb_todo[i].game_id;
            M8(g_cb_param_va + 8)  = cb_todo[i].group_ach ? 1u : 0u;
            memcpy((char *)gptr(g_cb_param_va) + 9, cb_todo[i].ach_name, 128);
            M32(g_cb_param_va + 140) = cb_todo[i].cur_prog;
            M32(g_cb_param_va + 144) = cb_todo[i].max_prog;
        } else {
            continue;
        }

        for (int r = 0; r < nregs; r++) {
            if (regs_snap[r].iCallback != cb_todo[i].callback_id) continue;
            u32 pCb = regs_snap[r].pCallback;
            if (!pCb) continue;
            u32 vtbl = M32(pCb);
            if (!vtbl) continue;
            u32 run_fn = M32(vtbl + 4); /* slot 1: virtual void Run(void *pvParam) */
            if (!run_fn) continue;
            u32 arg = g_cb_param_va;
            bayo_call_guest_thiscall(c, pCb, run_fn, 1, &arg);
        }
    }

    ret_cdecl(c, 0);
}

static void steam_GetHSteamPipe(XCtx *c) {
    pthread_mutex_lock(&g_steam_mtx);
    u32 r = real_steam_connected_locked() ? (u32)g_real_pipe : 1u;
    pthread_mutex_unlock(&g_steam_mtx);
    ret_cdecl(c, r);
}
static void steam_GetHSteamUser(XCtx *c) {
    pthread_mutex_lock(&g_steam_mtx);
    u32 r = real_steam_connected_locked() ? (u32)g_real_user : 1u;
    pthread_mutex_unlock(&g_steam_mtx);
    ret_cdecl(c, r);
}

static void steam_RegisterCallback(XCtx *c) {
    u32 pCb = g_arg(c, 0);
    int iCb = (int)g_arg(c, 1);
    if (pCb) {
        /* Set CCallbackBase::m_nCallbackFlags |= k_ECallbackFlagsRegistered (0x01) and m_iCallback */
        M8(pCb + 4)  = (u8)(M8(pCb + 4) | 0x01u);
        M32(pCb + 8) = (u32)iCb;
        pthread_mutex_lock(&g_steam_mtx);
        bool exists = false;
        for (int i = 0; i < g_cb_reg_cnt; i++) {
            if (g_cb_regs[i].pCallback == pCb) {
                g_cb_regs[i].iCallback = iCb;
                exists = true;
                break;
            }
        }
        if (!exists && g_cb_reg_cnt < 64) {
            g_cb_regs[g_cb_reg_cnt].pCallback = pCb;
            g_cb_regs[g_cb_reg_cnt].iCallback = iCb;
            g_cb_reg_cnt++;
        }
        pthread_mutex_unlock(&g_steam_mtx);
    }
    ret_cdecl(c, 0);
}

static void steam_UnregisterCallback(XCtx *c) {
    u32 pCb = g_arg(c, 0);
    if (pCb) {
        M8(pCb + 4) = (u8)(M8(pCb + 4) & ~0x01u);
        pthread_mutex_lock(&g_steam_mtx);
        for (int i = 0; i < g_cb_reg_cnt; ) {
            if (g_cb_regs[i].pCallback == pCb) {
                memmove(&g_cb_regs[i], &g_cb_regs[i + 1],
                        sizeof(SteamCallbackReg) * (size_t)(g_cb_reg_cnt - i - 1));
                g_cb_reg_cnt--;
            } else {
                i++;
            }
        }
        pthread_mutex_unlock(&g_steam_mtx);
    }
    ret_cdecl(c, 0);
}

static void steam_RegisterCallResult(XCtx *c) {
    u32 pCb = g_arg(c, 0);
    u64 h   = ((u64)g_arg(c, 2) << 32) | (u64)g_arg(c, 1);
    if (pCb && h) {
        pthread_mutex_lock(&g_steam_mtx);
        if (g_call_reg_cnt < 64) {
            g_call_regs[g_call_reg_cnt].pCallback = pCb;
            g_call_regs[g_call_reg_cnt].hAPICall  = h;
            g_call_reg_cnt++;
        }
        pthread_mutex_unlock(&g_steam_mtx);
    }
    ret_cdecl(c, 0);
}

static void steam_UnregisterCallResult(XCtx *c) {
    u32 pCb = g_arg(c, 0);
    u64 h   = ((u64)g_arg(c, 2) << 32) | (u64)g_arg(c, 1);
    pthread_mutex_lock(&g_steam_mtx);
    for (int i = 0; i < g_call_reg_cnt; ) {
        if (g_call_regs[i].pCallback == pCb && g_call_regs[i].hAPICall == h) {
            memmove(&g_call_regs[i], &g_call_regs[i + 1],
                    sizeof(SteamCallResultReg) * (size_t)(g_call_reg_cnt - i - 1));
            g_call_reg_cnt--;
        } else {
            i++;
        }
    }
    pthread_mutex_unlock(&g_steam_mtx);
    ret_cdecl(c, 0);
}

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
