# bgpu_android — Android triangle spike (throwaway)

Minimal bgpu triangle on Android: Blood cdylib + a small C ANativeActivity
host, packaged as an APK. **What this spike proves:** bgpu's Android Vulkan
path — instance/surface/adapter/device creation from an `ANativeWindow`,
surface configure, shader-module + render-pipeline creation, command
encoding, submit and FIFO present — works on the `systole-arm64` emulator
AVD (android-34, google_apis), rendering a red triangle on a green clear.

## Design deviation (read first)

The original plan was six C-callable exports (`init/attach/frame/resize/
destroy_surface/destroy`) sharing a `Shared<Mutex<Option<App>>>` whose box
address crosses to C as a u64 handle. The compiler refuses that in user
code:

```
[load] rejected unbound_name: std.rt.shared_mutex_clone_at (systole/demos/android-triangle/src/lib.blood)
[load] rejected unbound_name: std.rt.shared_mutex_raw_ptr (systole/demos/android-triangle/src/lib.blood)
```

`std.rt.*` raw-pointer bridges are sealed from user realm (Law S3/S4);
there is no user-level way to turn a heap `Shared`/`Box` into a u64 or
rebuild one from a u64 for a non-`Copy` linear payload. Rather than hack
around the checker, this spike uses **one blocking export**,
`bgpu_android_run`: the `App` lives in a Blood local across the loop, and
the C host publishes window/size/resumed/destroyed atomics that the loop
polls through an `extern service AndroidHost` (`bgpu_host_*` in host.c).

Threading: ANativeActivity lifecycle/window callbacks are delivered on
the main thread (after `ANativeActivity_onCreate` returns), so the
callbacks only store atomics and `onCreate` spawns a detached pthread
running `bgpu_android_run`. The Blood `App` is only touched by that
thread; window release is handshaked (C parks the destroyed window in
`g_pending_release`; Blood destroys its surface, then calls
`bgpu_host_release_pending_window()`).

`package.blood` caps is `[.Env]` (not `[]`): the compiler refuses to grant
deps `.Env` beyond the package's own ceiling
(`cannot grant 'bgpu' capability .Env: exceeds own caps ceiling`).

Link gate (R3): Blood 0.0.23's `android-arm64` target hardcodes Android
API 28 (`aarch64-linux-android/28/crtbegin_so.o`; manifest `minSdkVersion`
does not change it). bgpu's `System` extern service declares `statx` for
`@target(os: "linux")`, which this target also matches, but bionic gained
`statx` only in API 30, so the first link failed verbatim with
`ld.lld: error: undefined symbol: statx` (referenced by
`bgpu_hal.vulkan.device_numbers`). bgpu's only statx caller returns early
unless the target OS is Linux, so it is never called on Android. As a
scope-limited workaround, `host.c` defines a faithful `statx` via the
`SYS_statx` syscall (struct statx is a 256-byte kernel ABI). The proper
fix is in vendored bgpu's `@target` guards, which are outside this
spike's write scope. After the shim, the link succeeds — no other
undefined symbols (`ioctl`, `sem_open`, …) were reported.

## Build & run

```sh
cd systole/demos/android-triangle
bash build.sh            # -> build/libbgpu_android.so, build/bgpu-triangle.apk

export ANDROID_HOME=~/Library/Android/sdk
$ANDROID_HOME/emulator/emulator -avd systole-arm64 -no-window -no-audio -no-boot-anim -gpu host &
$ANDROID_HOME/platform-tools/adb wait-for-device
$ANDROID_HOME/platform-tools/adb shell getprop sys.boot_completed   # wait for 1
$ANDROID_HOME/platform-tools/adb install -r build/bgpu-triangle.apk
$ANDROID_HOME/platform-tools/adb shell am start -n dev.bgpu.triangle/android.app.NativeActivity
sleep 5
$ANDROID_HOME/platform-tools/adb exec-out screencap -p > /tmp/bgpu-triangle.png
$ANDROID_HOME/platform-tools/adb logcat -d | grep -i "bgpu_android\|BloodAndroid\|vulkan" | tail -50
$ANDROID_HOME/platform-tools/adb shell pidof dev.bgpu.triangle
$ANDROID_HOME/platform-tools/adb emu kill
```

Expected picture: solid green background, red triangle roughly centred.
Logcat tag `bgpu_android` shows every lifecycle transition, window
create/resize/destroy, and the render thread start/exit.

## Return codes

`bgpu_android_run` (the only C→Blood export) returns:

| Code | Meaning |
|---|---|
| 0 | Clean exit: activity destroyed, everything closed in order |
| -1 | Fatal: app creation failed (surface/adapter/device/config), or a frame failed fatally |
| -2 | Attach failed: new surface has no usable config |
| -3 | Attach failed: instance/adapter/device missing |
| -4 | Attach failed: bad window/size arguments |

Internal per-frame codes (Blood `frame_app`, not exposed to C):
0 presented · 1 retry (`Timeout`/`Occluded`) · 2 reconfigure
(`Outdated`/`Lost`/`Validation`/suboptimal) · -1 fatal.
`resize_app`: 0 ok · 1 deferred (no surface/config) · -1 no device.
Note: bgpu surface/device errors can also `stop()` inside bgpu (trap);
C checks `blood_last_trap_code()` right after `bgpu_android_run` returns
and logs it — a trap mid-run returns 0 from the export, so the trap check
is the only signal.

## Files

- `package.blood` — package `bgpu_android`, entry `bgpu_android.lib`,
  deps bgpu/bgpu_core/bgpu_types (no bgpu_window), FFI symbols = host
  getters + `bgpu_android_run`, C source `src/host.c`, libs android/log/m/dl.
- `src/lib.blood` — triangle WGSL (verbatim from bgpu-examples
  hello_window), app creation (Vulkan-only, `.Android` display,
  FIFO-preferred present mode), frame/resize/attach/destroy helpers,
  the blocking run loop, one `@export`.
- `src/host.c` — ANativeActivity callbacks, atomic host state, getters,
  render pthread, trap-code logging.
- `AndroidManifest.xml` — `dev.bgpu.triangle`, minSdk 28/targetSdk 34,
  NativeActivity, `android.app.lib_name = bgpu_android`.
- `build.sh` — blood cdylib (android-arm64) → `llvm-nm -D` export check →
  aapt2 → zip native lib uncompressed → zipalign → debug-sign → verify.

## Known limitations / unverified

- Emulator (host GPU) only — not proof for any real device/driver.
- Happy path verified on the emulator (create → frames → screencap:
  red triangle on green, `screenshots/triangle.png`). Surface *recreate*
  also verified: HOME (onPause → window destroyed → pending window
  released after surface teardown → onStop), then relaunch creates a new
  window, the loop re-attaches, and the triangle renders again
  (`screenshots/triangle-after-recreate.png`). Rotation/resize to a *different*
  size is coded (`resize_app`) but not exercised — the emulator stayed
  at 1080×2272. Clean `onDestroy` shutdown is coded but not exercised
  (`am force-stop` kills the process without lifecycle callbacks).
- No input handling, no pause-proofing beyond skipping frames while
  `resumed == 0`; if the run thread dies fatally the window is only
  released at process death.
- Pipeline keeps the format of the surface it was created with; attach
  after recreate does not rebuild the pipeline if the new surface
  reports a different format.
- This directory is systole workspace scaffolding (`systole/demos/*`) and
  the cdylib links the host C into the same `.so`; nothing here is meant
  to ship.
