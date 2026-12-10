/* main.mm - Native Apple Silicon macOS entry point for Bayonetta Static Recomp. */
#import <Foundation/Foundation.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include "bayo_rt.h"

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

int main(int argc, char **argv) {
    @autoreleasepool {
        /* Default game directory: check beside Bayonetta.app bundle first, then repo root */
        NSString *bundle_parent = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
        NSString *cand_bundle = [bundle_parent stringByAppendingPathComponent:@"GameFile"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:[cand_bundle stringByAppendingPathComponent:@"Bayonetta.exe"]]) {
            snprintf(g_game_dir, sizeof(g_game_dir), "%s", cand_bundle.UTF8String);
        } else {
            snprintf(g_game_dir, sizeof(g_game_dir),
                     "/Users/savics/Desktop/Code/ReverseEng/BayonettaMac/GameFile");
        }

        /* Default save directory: ~/Library/Application Support/Bayonetta */
        const char *home = getenv("HOME");
        if (home) {
            snprintf(g_save_dir, sizeof(g_save_dir), "%s/Library/Application Support/Bayonetta", home);
        } else {
            snprintf(g_save_dir, sizeof(g_save_dir), "./saves");
        }
        mkdir(g_save_dir, 0755);

        const char *env_win = getenv("BAYO_WINDOWED");
        if (env_win && atoi(env_win) != 0) bayo_set_start_windowed(true);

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
                snprintf(g_game_dir, sizeof(g_game_dir), "%s", argv[i] + 11);
            } else if (strcmp(argv[i], "--icons=ps5") == 0) {
                bayo_set_icon_style_override(2);
            } else if (strcmp(argv[i], "--icons=xbox") == 0) {
                bayo_set_icon_style_override(1);
            } else if (strcmp(argv[i], "--icons=auto") == 0) {
                bayo_set_icon_style_override(0);
            }
        }

        /* Always mirror stderr into a log file (in addition to the terminal):
         * Finder launches have no terminal at all, and a crash's last lines are
         * exactly what we need for debugging. */
        {
            int pfd[2];
            char logp[1200];
            snprintf(logp, sizeof(logp), "%s/bayo.log", g_save_dir);
            g_log_fd = open(logp, O_WRONLY | O_CREAT | O_APPEND, 0644);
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
        /* Native macOS fullscreen: the game gets its own Space ("workspace"),
         * with the usual menu-bar/dock behavior, instead of a borderless window. */
        SDL_SetHint(SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "1");
        if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD | SDL_INIT_EVENTS)) {
            fprintf(stderr, "[bayo] SDL_Init warning: %s\n", SDL_GetError());
        }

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
        SDL_Quit();
        return rc;
    }
}
