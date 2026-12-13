/* hrr_timing.cpp - Native Apple Silicon High Refresh Rate / Display FPS timing runtime.
 *
 * Ported from Bayonetta High Refresh Rate / FPS Fix 1.2.0 (0BSD License) directly into
 * Recompetta's static recompilation runtime.
 *
 * Key design:
 *  - Gameplay updates at native display refresh rate (e.g. 120 Hz ProMotion, up to 480 Hz)
 *    by scaling Bayonetta's game speed (0xEF6588) and per-frame step constants by
 *    step = (60 / target_fps) with closed-loop drift feedback (NativeClock).
 *  - Cutscenes, menus, struggles, loading, and background scripted events keep Bayonetta's
 *    exact original pace (audio/voices stay 100% in sync) while presenting smoothly at
 *    display refresh rate via PayloadCadence.
 *  - Frame pacing uses mach_wait_until + final-millisecond ARM64 yield spin-wait so macOS
 *    timer coalescing never injects 10-30 ms frame-time spikes.
 */
#include "bayo_hrr.h"
#include "bayo_fixes.h"
#include "bayo_rt.h"

#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <climits>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <numeric>
#include <utility>

/* Global hot-path pass state (C linkage, declared in bayo_hrr.h) */
extern "C" {
float   g_bayo_hrr_step       = 1.0f;
uint8_t g_bayo_hrr_native     = 0;
uint8_t g_bayo_hrr_tick       = 1;
uint8_t g_bayo_hrr_owns       = 0;
uint8_t g_bayo_hrr_buf_reload = 0;
}

namespace {

/* Bayonetta.exe (Steam, TS=0x591AD330) verified guest addresses */
constexpr u32 kPlayer             = 0x00EF5A60u;
constexpr u32 kSceneState         = 0x00EF5A70u;
constexpr u32 kGameSpeed          = 0x00EF6588u;
constexpr u32 kStateFlags         = 0x051ADE24u; /* STA  */
constexpr u32 kStateFlags2        = 0x051ADE28u; /* STA2 */
constexpr u32 kCutsceneFlags      = 0x051ADE34u;
constexpr u32 kThirtyFpsPending   = 0x051ADEFCu;
constexpr u32 kThirtyFpsRequested = 0x051ADF00u;
constexpr u32 kFocusPause         = 0x05BB941Cu;
constexpr u32 kLimiterDeadline    = 0x05BB9528u;
constexpr u32 kQpcStart           = 0x05BCFBF8u;
constexpr u32 kQpcFreq            = 0x05BCFC00u;

constexpr u32 kEventTypeOff       = 0x4854u;
constexpr u32 kEventNumberOff     = 0x4858u;

/* STA flags */
constexpr u32 kScenario           = 0x80000000u;
constexpr u32 kEvent              = 0x40000000u;
constexpr u32 kDieDemo            = 0x20000000u;
constexpr u32 kContinueStart      = 0x10000000u;
constexpr u32 kContinue           = 0x08000000u;
constexpr u32 kIdOnly             = 0x04000000u;
constexpr u32 kPlayerCamera       = 0x02000000u;
constexpr u32 kSuspend            = 0x01000000u;
constexpr u32 kReplay             = 0x00800000u;
constexpr u32 kSoftEvent          = 0x00400000u;
constexpr u32 kThirtyFps          = 0x00200000u;
constexpr u32 kItemSelect         = 0x00008000u;
constexpr u32 kRoomReading        = 0x00002000u;
constexpr u32 kPause              = 0x00000200u;
constexpr u32 kGameLoad           = 0x00000001u;
/* STA2 flags */
constexpr u32 kMovieOnly          = 0x80000000u;
constexpr u32 kShopPause          = 0x10000000u;

constexpr u32 kFixedCadenceStates  = kScenario | kEvent | kDieDemo | kContinueStart | kContinue |
                                     kIdOnly | kSuspend | kReplay | kSoftEvent | kThirtyFps |
                                     kItemSelect | kRoomReading | kPause | kGameLoad;
constexpr u32 kFixedCadenceStates2 = kMovieOnly | kShopPause;
constexpr u32 kSceneEnding         = kDieDemo | kContinueStart | kContinue | kGameLoad | kRoomReading;
constexpr u32 kMenuStates          = kIdOnly | kSuspend | kItemSelect | kPause;
constexpr u32 kFocusPaused         = 1u;
constexpr u32 kScenePlayed         = 3u;

constexpr int kMinFps = 60;
constexpr int kMaxFps = 480;
constexpr int64_t kFreqNs = 1000000000LL; /* 1 GHz monotonic nanosecond clock */

struct Period {
    int64_t numerator;
    int64_t denominator;
    bool operator==(const Period &o) const { return numerator == o.numerator && denominator == o.denominator; }
};

/* Stock Bayonetta frame periods: 16.68335 ms (59.94 Hz) and 33.3667 ms (29.97 Hz) */
constexpr Period kGameFrame       { 13667, 819200 };
constexpr Period kGameThirtyFrame { 13667, 409600 };

static inline mach_timebase_info_data_t &get_tb() {
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom) mach_timebase_info(&tb);
    return tb;
}

static inline int64_t now_ns() {
    auto &tb = get_tb();
    return (int64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom);
}

static inline uint64_t now_ms() {
    return (uint64_t)(now_ns() / 1000000LL);
}

static inline double period_ticks(int64_t freq, Period p) {
    return (double)freq * (double)p.numerator / (double)p.denominator;
}

/* Precision wait using mach_wait_until + final-millisecond spin-wait */
static void wait_until_ns(int64_t deadline_ns) {
    auto &tb = get_tb();
    constexpr int64_t kSpinNs = 1000000LL; /* spin last 1 ms for sub-0.1ms accuracy */
    for (int guard = 0; guard < 2000000; ++guard) {
        int64_t cur = now_ns();
        int64_t rem = deadline_ns - cur;
        if (rem <= 0) return;
        if (rem <= kSpinNs) {
#if defined(__aarch64__)
            __asm__ volatile("yield");
#else
            sched_yield();
#endif
            continue;
        }
        int64_t sleep_ns = rem - kSpinNs;
        uint64_t dt_mach = (uint64_t)((__uint128_t)sleep_ns * tb.denom / tb.numer);
        mach_wait_until(mach_absolute_time() + dt_mach);
    }
}

/* Guest atomic bit operations on 32-bit guest RAM */
static inline void guest_or32(u32 va, u32 bits) {
    __atomic_fetch_or((volatile u32 *)gptr(va), bits, __ATOMIC_SEQ_CST);
}
static inline void guest_and32(u32 va, u32 mask) {
    __atomic_fetch_and((volatile u32 *)gptr(va), mask, __ATOMIC_SEQ_CST);
}

/* ============================================================================
 * Clocks (ported verbatim from HRR 1.2.0 Clocks.hpp)
 * ============================================================================ */
class NativeClock {
public:
    void Reset() { running_ = false; }

    float Advance(int64_t now, int64_t frequency, int fps, bool native, bool missed) {
        if (!native) {
            running_ = false;
            return 1.0f;
        }
        const bool restart = !running_ || fps != fps_ || now <= last_;
        const int64_t elapsed = now - last_;
        last_ = now;
        fps_ = fps;
        running_ = true;
        if (fps == 60) return 1.0f;
        const double frame = period_ticks(frequency, kGameFrame);
        const double nominal = (double)frequency / (double)fps / frame;
        const bool long_stall = elapsed > frequency / 4;
        if (restart || long_stall) {
            owed_ = drift_ = 0.0;
            passes_ = 0;
            behind_ = false;
            return (float)nominal;
        }
        const double raw = (double)elapsed / frame;
        const double measured = std::clamp(raw, 0.05, 1.0);
        owed_ += measured;
        if (std::abs(owed_ - nominal) > kSlack) {
            behind_ = true;
            passes_ = 0;
            drift_ = 0.0;
        } else if (behind_) {
            drift_ += measured - nominal;
            if (++passes_ == kWindow) {
                behind_ = std::abs(drift_) > kSlack / 2.0;
                passes_ = 0;
                drift_ = 0.0;
            }
        }
        const bool stalled = missed && measured > nominal * 1.5;
        const double base = (behind_ || stalled) ? measured : nominal;
        const double limit = nominal / 16.0;
        const double step = base + std::clamp((owed_ - base) / kWindow, -limit, limit);
        const float result = (float)std::clamp(step, 0.05, 1.0);
        owed_ -= result;
        if (!missed && raw > 1.0 && nominal > 0.5)
            owed_ = std::min(owed_ + std::min(raw, 2.0 * nominal) - 1.0, 1.0);
        return result;
    }

private:
    static constexpr double kSlack = 0.5;
    static constexpr int kWindow = 32;
    int64_t last_ = 0;
    double owed_ = 0.0;
    double drift_ = 0.0;
    int passes_ = 0;
    int fps_ = 0;
    bool behind_ = false;
    bool running_ = false;
};

class PayloadCadence {
public:
    void Reset() { started_ = false; }

    bool Advance(int64_t now, int64_t frequency) {
        if (!started_) {
            started_ = true;
            last_ = now;
            owed_ = 0;
            return true;
        }
        /* Use __int128 so nanosecond * 819200 never overflows */
        const __int128 frame = (__int128)frequency * kGameFrame.numerator;
        const int64_t dt = std::clamp<int64_t>(now - last_, 0, frequency * 3 / 20);
        owed_ += (__int128)dt * kGameFrame.denominator;
        last_ = now;
        if (owed_ * 2 < frame) return false;
        owed_ = std::min(owed_ - frame, (frame - 1) / 2);
        return true;
    }

private:
    int64_t last_ = 0;
    __int128 owed_ = 0;
    bool started_ = false;
};

class FramePacer {
public:
    void Reset() { started_ = false; }

    bool Advance(int64_t now, int64_t frequency, Period period) {
        if (!started_ || !(period == period_) || now < start_) {
            Restart(now, period);
            return true;
        }
        if (++frames_ == period.denominator) {
            start_ += frequency * period.numerator;
            frames_ = 0;
        }
        const double frame = period_ticks(frequency, period);
        deadline_ = start_ + (int64_t)((double)frames_ * frame);
        if ((double)(now - deadline_) > frame) {
            Restart(now, period);
            return true;
        }
        return false;
    }

    int64_t Deadline() const { return deadline_; }

private:
    void Restart(int64_t now, Period period) {
        start_ = deadline_ = now;
        frames_ = 0;
        period_ = period;
        started_ = true;
    }

    int64_t start_ = 0;
    int64_t deadline_ = 0;
    int64_t frames_ = 0;
    Period period_{};
    bool started_ = false;
};

class FrameBoundary {
public:
    bool Advance(float step, bool native) {
        if (!native) return true;
        phase_ += (uint64_t)std::llround((double)step * (double)kOne);
        if (phase_ + kTolerance < kOne) return false;
        phase_ = phase_ >= kOne ? phase_ - kOne : 0;
        return true;
    }

private:
    static constexpr uint64_t kOne = uint64_t{1} << 32;
    static constexpr uint64_t kTolerance = kOne / 10000;
    uint64_t phase_ = 0;
};

class Countdown {
public:
    void Reset() { carried_ = 0.0; }

    int Advance(int remaining, float step, int delta, bool native) {
        const bool plain = native && delta == -1 && remaining > 0 && std::isfinite(step) && step > 0.0f && step <= 1.0f;
        if (!plain) {
            Reset();
            return (int)((uint32_t)remaining + (uint32_t)delta);
        }
        const double elapsed = carried_ + step;
        const int whole = (int)elapsed;
        carried_ = elapsed - whole;
        if (whole >= remaining) {
            Reset();
            return 0;
        }
        return remaining - whole;
    }

private:
    double carried_ = 0.0;
};

/* ============================================================================
 * Game state snapshot, cutscene/struggle/background-event records & planner
 * ============================================================================ */
struct Snapshot {
    u32 player = 0;
    u32 sceneState = 0;
    u32 stateFlags = 0;
    u32 stateFlags2 = 0;
    u32 cutsceneFlags = 0;
    u32 focusPause = 0;
    u32 thirtyFpsRequest = 0;

    bool ScenePlayed() const { return player != 0 && sceneState == kScenePlayed; }
    bool ThirtyFps() const { return (stateFlags & kThirtyFps) != 0; }
};

static Snapshot read_snapshot() {
    Snapshot s;
    s.player           = M32(kPlayer);
    s.sceneState       = M32(kSceneState);
    s.stateFlags       = M32(kStateFlags);
    s.stateFlags2      = M32(kStateFlags2);
    s.cutsceneFlags    = M32(kCutsceneFlags);
    s.focusPause       = M32(kFocusPause);
    s.thirtyFpsRequest = M32(kThirtyFpsRequested);
    return s;
}

struct CutsceneRecord {
    static constexpr u32 kRunning = 1u;
    std::atomic<u32> bits{0};
    bool Running() const { return (bits.load(std::memory_order_relaxed) & kRunning) != 0; }
    bool AtTarget() const { return (bits.load(std::memory_order_relaxed) & kThirtyFps) != 0; }
    bool Empty() const { return bits.load(std::memory_order_relaxed) == 0; }
    void SetRunning() { bits.fetch_or(kRunning, std::memory_order_relaxed); }
    void SetAtTarget() { bits.fetch_or(kThirtyFps, std::memory_order_relaxed); }
    void ClearAtTarget() { bits.fetch_and(~kThirtyFps, std::memory_order_relaxed); }
    void Forget() { bits.store(0, std::memory_order_relaxed); }
};

struct StruggleRecord {
    std::atomic<u32> bits{0};
    bool AtTarget() const { return (bits.load(std::memory_order_relaxed) & kThirtyFps) != 0; }
    void SetAtTarget() { bits.fetch_or(kThirtyFps, std::memory_order_relaxed); }
    void ClearAtTarget() { bits.fetch_and(~kThirtyFps, std::memory_order_relaxed); }
    void Forget() { bits.store(0, std::memory_order_relaxed); }
};

class BackgroundHolds {
public:
    void Start(u32 type, u32 number) {
        std::lock_guard<std::mutex> lk(mtx_);
        Event *slot = nullptr;
        for (auto &ev : events_)
            if (ev.active && ev.type == type && ev.number == number) slot = &ev;
        if (!slot) {
            slot = &events_[0];
            for (auto &ev : events_)
                if (slot->active && (!ev.active || ev.heldMs > slot->heldMs)) slot = &ev;
        }
        *slot = { type, number, 0, true };
    }

    void End(u32 type, u32 number) {
        std::lock_guard<std::mutex> lk(mtx_);
        for (auto &ev : events_)
            if (ev.active && ev.type == type && ev.number == number) ev.active = false;
    }

    bool Watch(uint64_t playedMs, bool sceneEnded) {
        bool held = false;
        std::lock_guard<std::mutex> lk(mtx_);
        for (auto &ev : events_) {
            if (!ev.active) continue;
            ev.heldMs += playedMs;
            ev.active = !sceneEnded && ev.heldMs < kBackgroundEventLimitMs;
            held = held || ev.active;
        }
        return held;
    }

private:
    static constexpr uint64_t kBackgroundEventLimitMs = 20000;
    struct Event { u32 type = 0; u32 number = 0; uint64_t heldMs = 0; bool active = false; };
    std::mutex mtx_;
    std::array<Event, 8> events_{};
};

struct Pace {
    int fps;
    Period period;
};

static Pace pace_for(int target, int limit_milli_hz) {
    if (target <= 60 || limit_milli_hz <= 0 || limit_milli_hz >= (target + 1) * 1000)
        return { std::max(60, target), { 1, std::max(60, target) } };
    const int fps = std::max(60, (limit_milli_hz + 500) / 1000);
    if (fps == 60) return { 60, { 1, 60 } };
    const int g = std::gcd(limit_milli_hz, 1000);
    return { fps, { 1000 / g, limit_milli_hz / g } };
}

static Period pacer_period(bool game_thirty, bool thirty_every_loop, const Pace &pace) {
    if (game_thirty && thirty_every_loop) return kGameThirtyFrame;
    if (pace.fps == 60) return kGameFrame;
    return pace.period;
}

/* Global runtime state */
std::mutex          g_coord_mtx;
std::atomic<bool>   g_requested{true};       /* Enabled by default -> matches native display Hz */
std::atomic<int>    g_user_target{0};        /* 0 = auto (display Hz), else explicit [60..480] */
std::atomic<int>    g_display_hz{60};
std::atomic<int>    g_display_milli_hz{60000};
std::atomic<int>    g_vsync_enabled{1};
std::atomic<int>    g_active_fps{60};
std::atomic<bool>   g_restart_pacing{true};
std::atomic<bool>   g_schedule_missed{false};
std::atomic<bool>   g_run_payloads{true};
std::atomic<bool>   g_thirty_every_loop{true};
std::atomic<bool>   g_own_cutscenes{false};
std::atomic<uint64_t> g_payload_runs{0};

CutsceneRecord      g_cutscene;
StruggleRecord      g_struggle;
BackgroundHolds     g_bg_holds;

/* Coordinator state (protected by g_coord_mtx) */
NativeClock         g_clock;
PayloadCadence      g_cadence;
FrameBoundary       g_boundary;
uint64_t            g_plan_tick_ms = 0;
uint64_t            g_camera_idle_ms = 0;
bool                g_bg_held = false;
int64_t             g_native_since = 0;
float               g_saved_game_speed = 1.0f;
bool                g_owns_game_speed = false;
bool                g_owns_timing = false;
struct ThirtyWatch {
    bool active = false;
    int64_t since = 0;
    uint64_t runs = 0;
    int windows = 0;
    int fast_windows = 0;
} g_thirty_watch;
bool g_thirty_every_loop_local = true;

/* Player countdowns & prompt timers (protected by g_cd_mtx) */
constexpr u32 kCountdownOffsets[8] = {
    0x93980u, 0x93984u, 0x93988u, 0x93998u, 0x9399Cu, 0x939A0u, 0x96B18u, 0x96B2Cu
};
constexpr u32 kSpearQueue = 4u;
constexpr u32 kPromptSlots[2] = { 0x05A57FACu, 0x05A5801Cu };
constexpr u32 kPromptLifeOff = 0x20u;

struct PlayerCountdowns {
    u32 player_va = 0;
    std::array<Countdown, 8> timers{};
};
struct PromptCounter {
    Countdown countdown;
    int last = INT_MIN;
};

std::mutex g_cd_mtx;
std::array<PlayerCountdowns, 8> g_players{};
unsigned g_next_player = 0;
std::array<PromptCounter, 4> g_prompt_counters{};
std::array<int, 2> g_prompt_active{ INT_MIN, INT_MIN };

static PlayerCountdowns &countdowns_for(u32 player_va) {
    for (auto &e : g_players)
        if (e.player_va == player_va) return e;
    auto &e = g_players[g_next_player++ % g_players.size()];
    e = {};
    e.player_va = player_va;
    return e;
}

static void clear_countdowns() {
    std::lock_guard<std::mutex> lk(g_cd_mtx);
    for (auto &e : g_players)
        for (auto &t : e.timers) t.Reset();
    for (auto &c : g_prompt_counters) c = {};
    g_prompt_active.fill(INT_MIN);
}

/* Trap queue touched-motion tracker */
class TouchedObjects {
public:
    bool Insert(u32 key) {
        if (!key) return false;
        std::lock_guard<std::mutex> lk(mtx_);
        size_t reusable = kSize, empty = kSize, idx = home(key);
        for (size_t p = 0; p < kSize; ++p, idx = next(idx)) {
            u32 v = slots_[idx];
            if (v == key) return true;
            if (v == 0) { empty = idx; break; }
            if (v == 0xFFFFFFFFu && reusable == kSize) reusable = idx;
        }
        size_t target = (reusable != kSize) ? reusable : empty;
        if (target == kSize) return false;
        slots_[target] = key;
        return true;
    }
    bool Remove(u32 key) {
        if (!key) return false;
        std::lock_guard<std::mutex> lk(mtx_);
        size_t idx = home(key);
        for (size_t p = 0; p < kSize; ++p, idx = next(idx)) {
            u32 v = slots_[idx];
            if (v == key) { slots_[idx] = 0xFFFFFFFFu; return true; }
            if (v == 0) return false;
        }
        return false;
    }
private:
    static constexpr size_t kSize = 4096;
    static size_t home(u32 k) { return (k >> 2) & (kSize - 1); }
    static size_t next(size_t i) { return (i + 1) & (kSize - 1); }
    std::mutex mtx_;
    u32 slots_[kSize]{};
};
TouchedObjects g_trap_motions;

static int compute_target_fps() {
    int ut = g_user_target.load(std::memory_order_relaxed);
    if (ut >= kMinFps) return std::clamp(ut, kMinFps, kMaxFps);
    int dhz = g_display_hz.load(std::memory_order_relaxed);
    return std::clamp(dhz > 0 ? dhz : 60, kMinFps, kMaxFps);
}

static int compute_limit_milli_hz() {
    if (!g_vsync_enabled.load(std::memory_order_relaxed)) return 0;
    return g_display_milli_hz.load(std::memory_order_relaxed);
}

static void reset_stock_limiter_deadline() {
    /* Sync 0x5BB9528 to Bayonetta's current QPC-based millisecond clock so stock limiter resumes seamlessly */
    u64 freq = M64(kQpcFreq);
    if (freq > 0) {
        u64 qpc = (u64)(now_ns() / 100LL); /* Matches k32_QueryPerformanceCounter (10 MHz) */
        u64 start = M64(kQpcStart);
        float ms = (float)((double)(int64_t)(qpc - start) * 1000.0 / (double)freq);
        MF32(kLimiterDeadline) = ms;
    }
}

static void publish_pass(float step, bool native, bool tick) {
    bool leaving_native = (g_bayo_hrr_native != 0) && !native;
    if (leaving_native) clear_countdowns();

    float cur_speed = MF32(kGameSpeed);
    if (native) {
        if (!g_owns_game_speed) {
            g_saved_game_speed = (std::isfinite(cur_speed) && cur_speed > 0.0f && cur_speed <= 4.0f) ? cur_speed : 1.0f;
            g_owns_game_speed = true;
        }
        MF32(kGameSpeed) = g_saved_game_speed * step;
    } else if (g_owns_game_speed) {
        MF32(kGameSpeed) = g_saved_game_speed;
        g_owns_game_speed = false;
    }
    g_bayo_hrr_step   = step;
    g_bayo_hrr_native = native ? 1 : 0;
    g_bayo_hrr_tick   = tick ? 1 : 0;
}

static void stop_timing(const Snapshot &snap) {
    publish_pass(1.0f, false, true);
    if (g_owns_timing) {
        reset_stock_limiter_deadline();
        if (g_cutscene.AtTarget()) {
            g_cutscene.ClearAtTarget();
            if (snap.cutsceneFlags != 0) guest_or32(kStateFlags, kThirtyFps);
        }
        if (g_struggle.AtTarget()) {
            g_struggle.ClearAtTarget();
            if (snap.stateFlags & kPlayerCamera) guest_or32(kStateFlags, kThirtyFps);
        }
    }
    g_owns_timing = false;
    g_bayo_hrr_owns = 0;
    g_bayo_hrr_buf_reload = 0;
    g_own_cutscenes.store(false, std::memory_order_release);
    g_thirty_every_loop.store(true, std::memory_order_release);
    g_thirty_every_loop_local = true;
    g_run_payloads.store(true, std::memory_order_release);
    g_restart_pacing.store(true, std::memory_order_release);
    g_clock.Reset();
    g_cadence.Reset();
    g_thirty_watch = {};
    g_native_since = 0;
}

static bool decide_thirty_every_loop(int64_t now, uint64_t runs) {
    auto &w = g_thirty_watch;
    if (!w.active) {
        w = { true, now, runs, 0, 0 };
        g_thirty_every_loop_local = true;
    } else if (g_thirty_every_loop_local && now - w.since >= kFreqNs / 4) {
        int64_t hz = (int64_t)(runs - w.runs) * kFreqNs / (now - w.since);
        bool settled = ++w.windows > 1;
        w.fast_windows = (settled && hz > 70) ? (w.fast_windows + 1) : 0;
        if (w.fast_windows >= 2) g_thirty_every_loop_local = false;
        w.since = now;
        w.runs = runs;
    }
    return g_thirty_every_loop_local;
}

} /* anonymous namespace */

/* ============================================================================
 * Public C API
 * ============================================================================ */
extern "C" {

void bayo_hrr_set_display_hz(int display_hz, int display_hz_milli, int vsync_enabled) {
    if (display_hz > 0) g_display_hz.store(display_hz, std::memory_order_relaxed);
    if (display_hz_milli > 0) g_display_milli_hz.store(display_hz_milli, std::memory_order_relaxed);
    if (vsync_enabled >= 0) g_vsync_enabled.store(vsync_enabled ? 1 : 0, std::memory_order_relaxed);
}

void bayo_hrr_set_requested(int enabled) {
    bool en = (enabled != 0);
    bool prev = g_requested.exchange(en, std::memory_order_acq_rel);
    if (prev != en) {
        g_restart_pacing.store(true, std::memory_order_release);
        fprintf(stderr, "[hrr] High Refresh Rate %s (target=%d Hz, display=%d Hz)\n",
                en ? "ENABLED" : "DISABLED (stock 60 FPS)", compute_target_fps(), g_display_hz.load());
    }
}

void bayo_hrr_set_target_fps(int fps) {
    if (fps <= 0) {
        g_user_target.store(0, std::memory_order_relaxed);
        bayo_hrr_set_requested(1);
    } else if (fps == 60) {
        g_user_target.store(60, std::memory_order_relaxed);
        bayo_hrr_set_requested(0);
    } else {
        g_user_target.store(std::clamp(fps, kMinFps, kMaxFps), std::memory_order_relaxed);
        bayo_hrr_set_requested(1);
    }
    g_restart_pacing.store(true, std::memory_order_release);
}

void bayo_hrr_toggle(void) {
    bayo_hrr_set_requested(g_requested.load(std::memory_order_acquire) ? 0 : 1);
}

int bayo_hrr_is_enabled(void) {
    return g_requested.load(std::memory_order_acquire) ? 1 : 0;
}

int bayo_hrr_is_native(void) {
    return (int)g_bayo_hrr_native;
}

int bayo_hrr_target_fps(void) {
    return g_requested.load(std::memory_order_acquire) ? compute_target_fps() : 60;
}

int bayo_hrr_active_fps(void) {
    return g_active_fps.load(std::memory_order_relaxed);
}

void bayo_hrr_restart_pacing(void) {
    g_restart_pacing.store(true, std::memory_order_release);
}

/* Called right before LaunchWorkers (0x49E65A) every game loop iteration */
void bayo_hrr_plan_pass(void) {
    std::lock_guard<std::mutex> lk(g_coord_mtx);
    Snapshot snap = read_snapshot();
    uint64_t tick_ms = now_ms();

    /* Track camera idle, struggle cleanup, and background event holds */
    uint64_t elapsed_ms = (g_plan_tick_ms && tick_ms > g_plan_tick_ms) ? (tick_ms - g_plan_tick_ms) : 0;
    g_plan_tick_ms = tick_ms;
    bool played = !(snap.stateFlags & kMenuStates) && !(snap.focusPause & kFocusPaused);
    uint64_t played_ms = played ? elapsed_ms : 0;
    bool scene_ended = !snap.ScenePlayed() || (snap.stateFlags & kSceneEnding);
    g_camera_idle_ms = (snap.stateFlags & kPlayerCamera) ? 0 : (g_camera_idle_ms + played_ms);
    if (!snap.thirtyFpsRequest || scene_ended || g_camera_idle_ms >= 1000)
        g_struggle.Forget();
    g_bg_held = g_bg_holds.Watch(played_ms, scene_ended);

    if (!g_cutscene.Empty() && snap.cutsceneFlags == 0)
        g_cutscene.Forget();

    int target = compute_target_fps();
    int limit = compute_limit_milli_hz();
    Pace pace = pace_for(target, limit);
    g_active_fps.store(pace.fps, std::memory_order_relaxed);

    if (!g_requested.load(std::memory_order_acquire)) {
        if (g_owns_timing) stop_timing(snap);
        return;
    }

    if (!g_owns_timing) {
        g_owns_timing = true;
        g_bayo_hrr_owns = 1;
        g_bayo_hrr_buf_reload = 1;
        g_own_cutscenes.store(true, std::memory_order_release);
        MF32(kGameSpeed) = 1.0f;
        g_restart_pacing.store(true, std::memory_order_release);
        fprintf(stderr, "[hrr] Active: pacing to %d Hz (display=%d.%03d Hz, vsync=%d)\n",
                pace.fps, g_display_milli_hz.load() / 1000, g_display_milli_hz.load() % 1000, g_vsync_enabled.load());
    }

    int64_t now = now_ns();
    bool missed = g_schedule_missed.exchange(false, std::memory_order_relaxed);
    bool bg_held = g_bg_held && pace.fps != 60;
    bool struggle_at_target = g_struggle.AtTarget();

    /* Gameplay runs natively at full display FPS once settled for 250ms and no cutscene/menu/struggle is active */
    bool allowed = snap.ScenePlayed() &&
                   !(snap.stateFlags & kFixedCadenceStates) &&
                   !(snap.stateFlags2 & kFixedCadenceStates2) &&
                   g_cutscene.Empty() &&
                   !struggle_at_target &&
                   !bg_held;
    if (!allowed) g_native_since = 0;
    else if (!g_native_since) g_native_since = now;
    bool native = allowed && (now - g_native_since >= kFreqNs / 4);

    float step = g_clock.Advance(now, kFreqNs, pace.fps, native, missed);
    bool tick  = g_boundary.Advance(step, native);

    bool run_payloads = true;
    if (native) {
        g_thirty_watch.active = false;
        g_cadence.Reset();
        run_payloads = true;
    } else if (snap.ThirtyFps()) {
        run_payloads = decide_thirty_every_loop(now, g_payload_runs.load(std::memory_order_relaxed));
        if (run_payloads) g_cadence.Reset();
        else run_payloads = g_cadence.Advance(now, kFreqNs);
    } else if (pace.fps == 60) {
        g_thirty_watch.active = false;
        g_cadence.Reset();
        run_payloads = true;
    } else {
        g_thirty_watch.active = false;
        run_payloads = g_cadence.Advance(now, kFreqNs);
    }

    publish_pass(step, native, tick);
    g_thirty_every_loop.store(g_thirty_every_loop_local, std::memory_order_release);
    g_run_payloads.store(run_payloads, std::memory_order_release);
}

int bayo_hrr_should_run_payload(void) {
    bool run = g_run_payloads.load(std::memory_order_acquire);
    if (run) g_payload_runs.fetch_add(1, std::memory_order_relaxed);
    return run ? 1 : 0;
}

int bayo_hrr_should_run_worker_two(void) {
    return g_run_payloads.load(std::memory_order_acquire) ? 1 : 0;
}

int bayo_hrr_on_event_thirty_start(void) {
    g_cutscene.SetRunning();
    if (g_own_cutscenes.load(std::memory_order_acquire)) {
        g_cutscene.SetAtTarget();
        return 1; /* Intercepted: do NOT set STA_THIRTY_FPS on guest flags */
    }
    if (bayo_fixes_get_cutscenes_60fps()) {
        return 1; /* BayoHook 60 FPS Cutscenes: keep 60 FPS even in Stock 60 Hz mode */
    }
    return 0;
}

void bayo_hrr_on_event_thirty_end(uint32_t event_va) {
    g_cutscene.Forget();
    g_struggle.Forget();
    if (event_va) {
        u32 type = M32(event_va + kEventTypeOff);
        u32 num  = M32(event_va + kEventNumberOff);
        g_bg_holds.End(type, num);
    }
}

int bayo_hrr_on_thirty_fps_request(void) {
    if (g_own_cutscenes.load(std::memory_order_acquire)) {
        g_struggle.SetAtTarget();
        return 1; /* Intercepted: handle via StruggleRecord */
    }
    if (bayo_fixes_get_cutscenes_60fps()) {
        return 1; /* BayoHook 60 FPS Cutscenes: suppress 30 FPS downgrade */
    }
    return 0;
}

void bayo_hrr_note_bg_event(uint32_t type, uint32_t number) {
    g_bg_holds.Start(type, number);
}

/* Called at end of dev_Present / dev_PresentEx */
void bayo_hrr_pace_frame(void) {
    static FramePacer pacer;
    if (!g_bayo_hrr_owns) {
        pacer.Reset();
        return;
    }
    int64_t now = now_ns();
    int target = compute_target_fps();
    int limit  = compute_limit_milli_hz();
    Pace pace  = pace_for(target, limit);
    bool game_thirty = (M32(kStateFlags) & kThirtyFps) != 0;
    Period period = pacer_period(game_thirty, g_thirty_every_loop.load(std::memory_order_acquire), pace);

    if (g_restart_pacing.exchange(false, std::memory_order_acq_rel))
        pacer.Reset();
    if (!pacer.Advance(now, kFreqNs, period)) {
        wait_until_ns(pacer.Deadline());
    } else {
        g_schedule_missed.store(true, std::memory_order_relaxed);
    }
}

/* ============================================================================
 * Specialized gameplay fix helpers (Hooks.cpp)
 * ============================================================================ */
void bayo_hrr_reset_countdown(uint32_t player_va, uint32_t index) {
    if (!g_bayo_hrr_native || index >= 8) return;
    std::lock_guard<std::mutex> lk(g_cd_mtx);
    countdowns_for(player_va).timers[index].Reset();
}

void bayo_hrr_tick_countdown(uint32_t player_va, uint32_t index, int32_t delta) {
    if (index >= 8) return;
    u32 va = player_va + kCountdownOffsets[index];
    int32_t cur = (int32_t)M32(va);
    if (!g_bayo_hrr_native || (index == kSpearQueue && cur == 1)) {
        M32(va) = (u32)((uint32_t)cur + (uint32_t)delta);
        return;
    }
    std::lock_guard<std::mutex> lk(g_cd_mtx);
    M32(va) = (u32)countdowns_for(player_va).timers[index].Advance(cur, g_bayo_hrr_step, delta, true);
}

void bayo_hrr_tick_prompt(uint32_t slot_va, uint32_t field_off) {
    u32 va = slot_va + field_off;
    int32_t cur = (int32_t)M32(va);
    if (!g_bayo_hrr_native) {
        M32(va) = (u32)(cur - 1);
        return;
    }
    int slot_idx = (slot_va == kPromptSlots[0]) ? 0 : ((slot_va == kPromptSlots[1]) ? 1 : -1);
    if (slot_idx < 0) {
        M32(va) = (u32)(cur - 1);
        return;
    }
    std::lock_guard<std::mutex> lk(g_cd_mtx);
    int active = (int)M32(slot_va);
    if (active != g_prompt_active[slot_idx]) {
        g_prompt_counters[slot_idx * 2].countdown.Reset();
        g_prompt_counters[slot_idx * 2 + 1].countdown.Reset();
        g_prompt_active[slot_idx] = active;
    }
    auto &pc = g_prompt_counters[slot_idx * 2 + (field_off == kPromptLifeOff ? 0 : 1)];
    if (cur != pc.last) pc.countdown.Reset();
    int next_val = pc.countdown.Advance(cur, g_bayo_hrr_step, -1, true);
    M32(va) = (u32)next_val;
    pc.last = next_val;
}

void bayo_hrr_track_trap_tail(uint32_t motion_va) {
    bool fractional = g_bayo_hrr_native && g_bayo_hrr_step != 1.0f;
    if (fractional ? g_trap_motions.Insert(motion_va) : g_trap_motions.Remove(motion_va)) {
        M32(motion_va + 0xF4u) = M32(motion_va + 0x2FCu);
    }
}

float bayo_hrr_floor_plate_sub(float v) {
    if (!g_bayo_hrr_native || g_bayo_hrr_step == 1.0f || v <= 0.0f) return v - 1.0f;
    float r = v - g_bayo_hrr_step;
    return r > 0.0f ? r : 0.0f;
}

void bayo_hrr_camera_merge(uint32_t cam_va) {
    if (!g_bayo_hrr_native || !cam_va) return;
    MF32(cam_va + 0xC30u) = MF32(cam_va + 0xC30u) * g_bayo_hrr_step;
    MF32(cam_va + 0xC34u) = MF32(cam_va + 0xC34u) * g_bayo_hrr_step;
}

float bayo_hrr_coast_damp(float cur_rate, float stock_damp) {
    (void)cur_rate;
    return bayo_hrr_fac(stock_damp);
}

void bayo_hrr_step_blend_timer(uint32_t obj_va, uint32_t off, float step_amt) {
    if (!obj_va) return;
    MF32(obj_va + off) += bayo_hrr_lin(step_amt);
}

} /* extern "C" */
