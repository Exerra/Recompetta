/* bayo_steam.h - Native macOS Steam client backend (via local steamclient.dylib)
 * and offline achievement ledger for Recompetta (Bayonetta, App ID 460790).
 */
#ifndef BAYO_STEAM_H
#define BAYO_STEAM_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    BAYO_STEAM_STATE_OFF = 0,       /* Opt-in disabled (offline shim) */
    BAYO_STEAM_STATE_CONNECTED,     /* Connected to native macOS Steam client (App ID 460790) */
    BAYO_STEAM_STATE_NO_STEAM_APP,  /* Local Steam.AppBundle steamclient.dylib not found */
    BAYO_STEAM_STATE_NOT_RUNNING,   /* Steam client not running or not logged in */
    BAYO_STEAM_STATE_NOT_OWNED,     /* Logged-in Steam account does not own Bayonetta (460790) */
    BAYO_STEAM_STATE_INIT_FAILED,   /* Steam client initialization failed */
} BayoSteamState;

typedef struct {
    bool     opt_in;                /* Effective opt-in state (INI or BAYO_STEAM_ACHIEVEMENTS) */
    bool     env_forced;            /* True if overridden by BAYO_STEAM_ACHIEVEMENTS env var */
    int      state;                 /* BayoSteamState */
    uint64_t steam_id;              /* Connected SteamID64 (0 when offline) */
    char     persona[64];           /* Connected Steam persona name */
    int      total_achievements;    /* 50 */
    int      unlocked_local;        /* Achievements recorded in local offline ledger */
    int      unlocked_steam;        /* Achievements unlocked on Steam (-1 if offline) */
    int      unsynced_count;        /* Local ledger entries not yet synced to Steam */
    int      save_id_mismatch;      /* Non-zero if existing saves belong to a different real SteamID */
    uint64_t save_steam_id;         /* Conflicting real SteamID from saves (if mismatch) */
    bool     cloud_opt_in;          /* Effective Steam Cloud opt-in state (default false) */
    bool     cloud_active;          /* True when connected + cloud opt-in + ISteamRemoteStorage acquired */
    bool     cloud_acct_enabled;    /* Steam client account-level Cloud setting */
    bool     cloud_app_enabled;     /* Steam client app-level Cloud setting */
    char     last_store_status[96]; /* Last StoreStats / sync result summary */
} BayoSteamStatus;

/* Opt-in setting (persisted in recompetta.ini as steam_achievements=0|1; default 0). */
bool bayo_steam_get_enabled(void);
void bayo_steam_set_enabled(bool enabled);
void bayo_steam_set_enabled_from_config(bool enabled);
void bayo_steam_set_enabled_from_env(bool enabled);

/* Opt-in Steam Cloud Saves (persisted as steam_cloud_saves=0|1; default 0 / local saves). */
bool bayo_steam_get_cloud_enabled(void);
void bayo_steam_set_cloud_enabled(bool enabled);
void bayo_steam_set_cloud_enabled_from_config(bool enabled);

/* Achievement unlock toast toggle (persisted as achievement_toasts=0|1; default 1). */
bool bayo_steam_get_toasts_enabled(void);
void bayo_steam_set_toasts_enabled(bool enabled);

/* Attempt to reconnect if opted in and not currently connected. */
bool bayo_steam_reconnect(void);

/* Query current connection, ledger, and sync state (thread-safe). */
void bayo_steam_get_status(BayoSteamStatus *out);
const char *bayo_steam_state_name(int state);

/* Push unsynced offline ledger achievements to Steam (never double-unlocks or clears).
 * Returns number of achievements submitted to Steam (0 if none or offline). */
int  bayo_steam_sync_ledger(void);

/* Per-frame callback pump (drains Steam_BGetCallback safely without calling guest code). */
void bayo_steam_tick(void);

/* Clean shutdown on process exit (releases HSteamUser + HSteamPipe). */
void bayo_steam_shutdown(void);

/* Implemented by overlay_ui.mm to display a native Metal achievement toast. */
void bayo_overlay_show_achievement_toast(const char *title, const char *subtitle, bool on_steam);

#ifdef __cplusplus
}
#endif

#endif /* BAYO_STEAM_H */
