/* main.mm - Native Apple Silicon macOS entry point for Bayonetta Static Recomp. */
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include "bayo_rt.h"
#include "bayo_hrr.h"
#include "bayo_overlay.h"
#include "bayo_dualsense.h"
#include "bayo_steam.h"

extern void bayo_set_icon_style_override(int mode);
extern void bayo_set_start_windowed(bool windowed);
extern "C" void bayo_icons_set_log_hashes(bool enabled);

/* stderr mirroring: every log line is written to the terminal (if any) and to
 * ~/Library/Application Support/Bayonetta/bayo.log so crashes leave a trace. */
static int g_orig_stderr = -1;
static int g_log_fd = -1;
static void *bayo_log_tee(void *arg) {
    int rfd = (int)(intptr_t)arg;
    char buf[4096];
    for (;;) {
        ssize_t n = read(rfd, buf, sizeof(buf));
        if (n <= 0) break;
        if (g_orig_stderr >= 0) { ssize_t w = write(g_orig_stderr, buf, (size_t)n); (void)w; }
        if (g_log_fd >= 0)      { ssize_t w = write(g_log_fd, buf, (size_t)n);      (void)w; }
    }
    return NULL;
}

/* ---- game folder discovery / first-run setup ---------------------------- */
static bool game_files_present(const char *dir) {
    if (!dir || !dir[0]) return false;
    char p[1300];
    snprintf(p, sizeof(p), "%s/Bayonetta.exe", dir);
    return access(p, R_OK) == 0;
}

static void game_dir_config_path(char *out, size_t cap) {
    snprintf(out, cap, "%s/game_dir.txt", g_save_dir);
}

static bool read_game_dir_config(char *out, size_t cap) {
    char p[1300];
    game_dir_config_path(p, sizeof(p));
    FILE *f = fopen(p, "r");
    if (!f) return false;
    bool ok = fgets(out, (int)cap, f) != NULL;
    fclose(f);
    if (!ok) return false;
    out[strcspn(out, "\r\n")] = 0;
    return out[0] != 0;
}

static void write_game_dir_config(const char *dir) {
    char p[1300];
    game_dir_config_path(p, sizeof(p));
    FILE *f = fopen(p, "w");
    if (!f) return;
    fprintf(f, "%s\n", dir);
    fclose(f);
}

static bool try_game_dir(const char *dir) {
    if (!game_files_present(dir)) return false;
    snprintf(g_game_dir, sizeof(g_game_dir), "%s", dir);
    return true;
}

static bool resolve_game_dir(void) {
    /* 1. Self-contained bundle: Contents/Resources/GameFile inside Recompetta.app */
    NSString *res_dir = [[NSBundle mainBundle] resourcePath];
    if (res_dir) {
        NSString *bundled = [res_dir stringByAppendingPathComponent:@"GameFile"];
        if (try_game_dir(bundled.UTF8String)) return true;
    }
    /* 2. Remembered external folder */
    char cfg[1200];
    if (read_game_dir_config(cfg, sizeof(cfg)) && try_game_dir(cfg)) return true;
    /* 3. Adjacent GameFile folder next to Recompetta.app or in cwd */
    NSString *bundle_parent = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    NSString *cand_bundle = [bundle_parent stringByAppendingPathComponent:@"GameFile"];
    if (try_game_dir(cand_bundle.UTF8String)) return true;
    if (try_game_dir("GameFile")) return true;  /* ./GameFile */
    if (try_game_dir(".")) return true;         /* Bayonetta.exe in cwd */
    return false;
}

static void show_alert(NSString *msg, NSString *info, NSString *button) {
    [NSApplication sharedApplication];
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = msg;
    a.informativeText = info;
    [a addButtonWithTitle:button];
    [a runModal];
}

/* Native "choose your game folder" flow. Returns true and fills g_game_dir
 * (and remembers it) when a folder containing Bayonetta.exe was picked. */
static bool prompt_for_game_dir(void) {
    [NSApplication sharedApplication];
    for (int attempt = 0; attempt < 3; attempt++) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Locate your Bayonetta game files";
        alert.informativeText = @"This app does not include the game. Choose the folder that contains Bayonetta.exe - usually your Bayonetta install folder, or a folder named GameFile.";
        [alert addButtonWithTitle:@"Choose Folder…"];
        [alert addButtonWithTitle:@"Quit"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return false;

        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = YES;
        panel.allowsMultipleSelection = NO;
        panel.message = @"Select the folder containing Bayonetta.exe";
        if ([panel runModal] != NSModalResponseOK || !panel.URL) return false;
        NSString *path = panel.URL.path;
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && !isDir)
            path = [path stringByDeletingLastPathComponent];
        if (try_game_dir(path.UTF8String)) {
            write_game_dir_config(g_game_dir);
            return true;
        }
        show_alert(@"Bayonetta.exe was not found there",
                   [NSString stringWithFormat:@"No Bayonetta.exe in %@. Pick the folder that contains the game executable.", path],
                   @"OK");
    }
    return false;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        /* Save directory: ~/Library/Application Support/Bayonetta. It also holds
         * the remembered game folder and bayo.log. */
        const char *home = getenv("HOME");
        if (home) {
            snprintf(g_save_dir, sizeof(g_save_dir), "%s/Library/Application Support/Bayonetta", home);
        } else {
            snprintf(g_save_dir, sizeof(g_save_dir), "./saves");
        }
        mkdir(g_save_dir, 0755);

        /* Load persistent user settings (recompetta.ini) before CLI/env overrides */
        bayo_config_load();

        bool game_dir_set = false, force_setup = false;
        const char *env_gd = getenv("BAYO_GAME_DIR");
        if (env_gd && try_game_dir(env_gd)) game_dir_set = true;

        const char *env_win = getenv("BAYO_WINDOWED");
        if (env_win && atoi(env_win) != 0) bayo_set_start_windowed(true);

        const char *env_steam_ach = getenv("BAYO_STEAM_ACHIEVEMENTS");
        if (env_steam_ach && env_steam_ach[0]) {
            bayo_steam_set_enabled_from_env(atoi(env_steam_ach) != 0);
        }
        const char *env_steam_cloud = getenv("BAYO_STEAM_CLOUD");
        if (env_steam_cloud && env_steam_cloud[0]) {
            bayo_steam_set_cloud_enabled(atoi(env_steam_cloud) != 0);
        }

        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--trace-imports") == 0) {
                g_trace_imports = 1;
            } else if (strcmp(argv[i], "--log-icons") == 0) {
                bayo_icons_set_log_hashes(true);
            } else if (strcmp(argv[i], "--windowed") == 0) {
                bayo_set_start_windowed(true);
            } else if (strcmp(argv[i], "--fullscreen") == 0) {
                bayo_set_start_windowed(false);
            } else if (strncmp(argv[i], "--game-dir=", 11) == 0) {
                game_dir_set = try_game_dir(argv[i] + 11);
                if (!game_dir_set) snprintf(g_game_dir, sizeof(g_game_dir), "%s", argv[i] + 11);
            } else if (strcmp(argv[i], "--setup") == 0) {
                force_setup = true;
            } else if (strcmp(argv[i], "--icons=ps5") == 0) {
                bayo_set_icon_style_override(2);
            } else if (strcmp(argv[i], "--icons=xbox") == 0) {
                bayo_set_icon_style_override(1);
            } else if (strcmp(argv[i], "--icons=auto") == 0) {
                bayo_set_icon_style_override(0);
            } else if (strcmp(argv[i], "--fps=auto") == 0) {
                bayo_hrr_set_target_fps(0);
            } else if (strncmp(argv[i], "--fps=", 6) == 0) {
                bayo_hrr_set_target_fps(atoi(argv[i] + 6));
            } else if (strcmp(argv[i], "--no-hrr") == 0) {
                bayo_hrr_set_requested(0);
            }
        }

        /* Find the game files (or ask for them once and remember the answer). */
        if (!game_dir_set && !force_setup) game_dir_set = resolve_game_dir();
        if (!game_dir_set || force_setup) game_dir_set = prompt_for_game_dir();
        if (!game_dir_set) {
            show_alert(@"Bayonetta game files not found",
                       @"This app does not include the game. Put your Bayonetta files in a folder named GameFile next to Recompetta.app (it must contain Bayonetta.exe), or relaunch with --setup to choose the folder.",
                       @"Quit");
            return 1;
        }

        /* Always mirror stderr into a log file (in addition to the terminal):
         * Finder launches have no terminal at all, and a crash's last lines are
         * exactly what we need for debugging. Rotate previous log to bayo.prev.log
         * so bayo.log does not grow unboundedly across sessions. */
        {
            int pfd[2];
            char logp[1200], prevp[1200];
            snprintf(logp, sizeof(logp), "%s/bayo.log", g_save_dir);
            snprintf(prevp, sizeof(prevp), "%s/bayo.prev.log", g_save_dir);
            rename(logp, prevp);
            g_log_fd = open(logp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (g_log_fd >= 0 && pipe(pfd) == 0) {
                g_orig_stderr = dup(2);
                dup2(pfd[1], 2);
                close(pfd[1]);
                pthread_t tee;
                if (pthread_create(&tee, NULL, bayo_log_tee, (void *)(intptr_t)pfd[0]) == 0)
                    pthread_detach(tee);
                else close(pfd[0]);
            }
        }

        SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
        bayo_ds_set_sdl_hints();
        /* Native macOS fullscreen: the game gets its own Space ("workspace"),
         * with the usual menu-bar/dock behavior, instead of a borderless window. */
        SDL_SetHint(SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "1");
        if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD | SDL_INIT_EVENTS)) {
            fprintf(stderr, "[bayo] SDL_Init warning: %s\n", SDL_GetError());
        }
        bayo_ds_init();

        char exe_path[1280];
        snprintf(exe_path, sizeof(exe_path), "%s/Bayonetta.exe", g_game_dir);
        chdir(g_game_dir);

        fprintf(stderr, "============================================================\n");
        fprintf(stderr, " Bayonetta Native Apple Silicon (ARM64 + Metal)\n");
        fprintf(stderr, " GameDir: %s\n", g_game_dir);
        fprintf(stderr, " SaveDir: %s\n", g_save_dir);
        fprintf(stderr, " Hotkeys: Alt+Enter / Cmd+Ctrl+F = Fullscreen, F8 = Xbox/PS5 icons\n");
        fprintf(stderr, "============================================================\n");

        int rc = bayo_runtime_run(exe_path);
        bayo_steam_shutdown();
        bayo_ds_shutdown();
        SDL_Quit();
        return rc;
    }
}
