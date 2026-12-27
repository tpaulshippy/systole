// bgpu_android spike host: ANativeActivity glue for the Blood cdylib.
//
// Deviation from the original design (see README): there are no per-frame
// Blood exports. ANativeActivity callbacks arrive on the main thread, so
// onCreate spawns one render thread running the single Blood export
// `bgpu_android_run`, which blocks in its own loop. Callbacks only publish
// atomic state (window/size/resumed/destroyed); the Blood loop reads it
// through the bgpu_host_* getters below.
//
// Window lifetime: onNativeWindowDestroyed does NOT release the window.
// It parks it in g_pending_release; the Blood loop destroys its Vulkan
// surface first, then calls bgpu_host_release_pending_window().
#include <android/native_activity.h>
#include <android/window.h>
#include <android/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

#define TAG "bgpu_android"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

// The Blood side (src/lib.blood).
extern int32_t bgpu_android_run(void);
extern int blood_last_trap_code(void);
// Optional runtime-thread registration for cdylib hosts (weak: absent
// symbols simply mean the runtime does not need it on this thread).
extern void blood_thread_enter(void) __attribute__((weak));
extern void blood_thread_leave(void) __attribute__((weak));

static _Atomic uintptr_t g_window;
static _Atomic uintptr_t g_pending_release;
static _Atomic uint32_t g_width;
static _Atomic uint32_t g_height;
static _Atomic uint32_t g_resumed;
static _Atomic uint32_t g_destroyed;

static void check_trap(const char *where) {
    int code = blood_last_trap_code();
    if (code != 0) LOGE("%s: blood_last_trap_code=%d", where, code);
}

static void on_start(ANativeActivity *activity) {
    (void)activity;
    atomic_store(&g_resumed, 1);
    LOGI("onStart");
}

static void on_resume(ANativeActivity *activity) {
    (void)activity;
    atomic_store(&g_resumed, 1);
    LOGI("onResume");
}

static void on_pause(ANativeActivity *activity) {
    (void)activity;
    atomic_store(&g_resumed, 0);
    LOGI("onPause");
}

static void on_stop(ANativeActivity *activity) {
    (void)activity;
    atomic_store(&g_resumed, 0);
    LOGI("onStop");
}

static void on_native_window_created(ANativeActivity *activity, ANativeWindow *window) {
    (void)activity;
    if (window == NULL) return;
    ANativeWindow_acquire(window);
    int32_t w = ANativeWindow_getWidth(window);
    int32_t h = ANativeWindow_getHeight(window);
    atomic_store(&g_window, (uintptr_t)window);
    atomic_store(&g_width, w > 0 ? (uint32_t)w : 0);
    atomic_store(&g_height, h > 0 ? (uint32_t)h : 0);
    LOGI("window created %p %dx%d", (void *)window, (int)w, (int)h);
}

static void on_native_window_resized(ANativeActivity *activity, ANativeWindow *window) {
    (void)activity;
    if (window == NULL) return;
    int32_t w = ANativeWindow_getWidth(window);
    int32_t h = ANativeWindow_getHeight(window);
    atomic_store(&g_width, w > 0 ? (uint32_t)w : 0);
    atomic_store(&g_height, h > 0 ? (uint32_t)h : 0);
    LOGI("window resized %p %dx%d", (void *)window, (int)w, (int)h);
}

static void on_native_window_destroyed(ANativeActivity *activity, ANativeWindow *window) {
    (void)activity;
    if (window == NULL) return;
    // Park, don't release: the render thread tears down its surface first,
    // then calls bgpu_host_release_pending_window().
    atomic_store(&g_pending_release, (uintptr_t)window);
    if (atomic_load(&g_window) == (uintptr_t)window) atomic_store(&g_window, 0);
    LOGI("window destroyed %p (release pending surface teardown)", (void *)window);
}

static void on_destroy_activity(ANativeActivity *activity) {
    (void)activity;
    atomic_store(&g_destroyed, 1);
    LOGI("onDestroy");
}

// --- statx shim (link compatibility; see README "Known limitations") ---
// bgpu's System service declares statx for @target(os: "linux"), which
// Blood's android-arm64 target also matches, but Blood 0.0.23 targets
// Android API 28, where bionic has no statx (added in API 30; our manifest
// minSdk does not change Blood's target API). bgpu's only caller
// (device_numbers) returns early unless the target OS is Linux, so on
// Android this is never called; implement it faithfully via the syscall
// anyway (struct statx is a fixed 256-byte kernel ABI; bgpu passes
// a [u32; 64] buffer). The vendored fix belongs in bgpu's @target guards.
#ifndef SYS_statx
#define SYS_statx 383 // aarch64 __NR_statx
#endif

__attribute__((visibility("default"))) int statx(int dirfd, const char *path, int flags, unsigned int mask, void *buf_out) {
    unsigned char tmp[256];
    memset(tmp, 0, sizeof(tmp));
    long rc = syscall(SYS_statx, dirfd, path, flags, mask, tmp);
    if (rc == 0 && buf_out != NULL) memcpy(buf_out, tmp, sizeof(tmp));
    return (int)rc;
}

// --- Blood extern service surface (src/lib.blood: AndroidHost) ---

uint64_t bgpu_host_window(void) { return (uint64_t)atomic_load(&g_window); }

uint32_t bgpu_host_width(void) { return atomic_load(&g_width); }

uint32_t bgpu_host_height(void) { return atomic_load(&g_height); }

uint32_t bgpu_host_resumed(void) { return atomic_load(&g_resumed); }

uint32_t bgpu_host_destroyed(void) { return atomic_load(&g_destroyed); }

uint32_t bgpu_host_sleep_ms(uint32_t ms) {
    usleep((useconds_t)ms * 1000);
    return 0;
}

uint32_t bgpu_host_release_pending_window(void) {
    uintptr_t pending = atomic_exchange(&g_pending_release, 0);
    if (pending != 0) {
        ANativeWindow_release((ANativeWindow *)pending);
        LOGI("released pending window %p", (void *)pending);
        return 1;
    }
    return 0;
}

// --- Render thread ---

static void *run_thread(void *arg) {
    (void)arg;
    LOGI("render thread start");
    if (blood_thread_enter != NULL) blood_thread_enter();
    int32_t rc = bgpu_android_run();
    check_trap("bgpu_android_run");
    if (blood_thread_leave != NULL) blood_thread_leave();
    LOGI("render thread exit rc=%d", (int)rc);
    if (rc < 0) LOGE("bgpu_android_run failed rc=%d", (int)rc);
    return NULL;
}

__attribute__((visibility("default"))) void ANativeActivity_onCreate(ANativeActivity *activity, void *savedState, size_t savedStateSize) {
    (void)savedState;
    (void)savedStateSize;
    LOGI("ANativeActivity_onCreate");

    activity->callbacks->onStart = on_start;
    activity->callbacks->onResume = on_resume;
    activity->callbacks->onPause = on_pause;
    activity->callbacks->onStop = on_stop;
    activity->callbacks->onDestroy = on_destroy_activity;
    activity->callbacks->onNativeWindowCreated = on_native_window_created;
    activity->callbacks->onNativeWindowResized = on_native_window_resized;
    activity->callbacks->onNativeWindowDestroyed = on_native_window_destroyed;

    pthread_t thread;
    int err = pthread_create(&thread, NULL, run_thread, NULL);
    if (err != 0) {
        LOGE("pthread_create failed: %d", err);
        atomic_store(&g_destroyed, 1);
        return;
    }
    pthread_detach(thread);
    LOGI("render thread spawned");
}
