# bgpu_ios — iOS triangle spike (throwaway)

Minimal bgpu triangle on iOS: Blood staticlib (`ios-sim-arm64`,
`arm64-apple-ios17.4-simulator`) + a small ObjC UIKit host (`host.m`),
linked by a final clang step into a simulator `.app`. **What this spike
proves:** bgpu's Metal path on iOS — instance/surface/adapter/device
creation from a `UIView` (via its `CAMetalLayer`), surface configure,
shader-module + render-pipeline creation, command encoding, submit and
FIFO present — rendering a red triangle on a green clear in the iOS
Simulator. It is the iOS counterpart of `../android-triangle/`.

## Gates

- **G0 (link):** G0a = Blood staticlib build exits 0; G0b = final clang
  link (with `-framework UIKit/Metal/QuartzCore/Foundation`) exits 0.
  Undefined symbols, if any, surface at G0b.
- **G1 (screenshot):** install + launch in the simulator, wait, screenshot
  — expect a red triangle on a green clear, with `[bgpu_ios]` NSLog lines
  in the log (surface creation, frames presenting, no trap).

Verdicts for this run: see "Gate verdicts" at the bottom after building.

## Design deviation (read first)

The original plan was six C-callable exports (`init/attach/frame/resize/
destroy_surface/destroy`) sharing a `Shared<Mutex<Option<App>>>` whose box
address crosses to C as a u64 handle. The compiler refuses that in user
code (same lesson as `android-triangle`, see its README):

```
[load] rejected unbound_name: std.rt.shared_mutex_clone_at (systole/demos/android-triangle/src/lib.blood)
[load] rejected unbound_name: std.rt.shared_mutex_raw_ptr (systole/demos/android-triangle/src/lib.blood)
```

`std.rt.*` raw-pointer bridges are sealed from user realm (Law S3/S4);
there is no user-level way to turn a heap `Shared`/`Box` into a u64 or
rebuild one from a u64 for a non-`Copy` linear payload. Rather than hack
around the checker, this spike uses **one blocking export**,
`bgpu_ios_run`: the `App` lives in a Blood local across the loop, and
the ObjC host publishes view/size/resumed/destroyed atomics that the loop
polls through an `extern service IosHost` (`bgpu_host_*` in host.m).

Threading: UIKit lifecycle callbacks are delivered on the main thread.
`applicationDidFinishLaunching:` creates the `UIWindow` + `BGPUView`,
retains the view into `g_view`, publishes its physical pixel size, sets
`g_resumed = 1`, and spawns a detached pthread running
`bgpu_ios_run` (inside an `@autoreleasepool`, with weak
`blood_thread_enter`/`blood_thread_leave` registration and a
`blood_last_trap_code()` check on return). The Blood `App` is only
touched by that thread. View release is handshaked like Android's
window release: on `applicationWillTerminate` the retained view is
parked in `g_pending_release` and `g_view` cleared; the Blood loop
destroys its Metal surface first, then calls
`bgpu_host_release_pending_layer()`, which `CFRelease`s the view via
`dispatch_async` to the main queue (views/layers are main-thread
objects). If the Blood loop already exited, the view leaks at process
death — fine for a spike.

`package.blood` caps is `[.Env]` (not `[]`): the compiler refuses to grant
deps `.Env` beyond the package's own ceiling
(`cannot grant 'bgpu' capability .Env: exceeds own caps ceiling`) —
same lesson as `android-triangle`.

Link design: Blood 0.0.23's `staticlib` emit refuses libs/frameworks/
ld_flags in `package.blood`, so `Link { libs: [] }` there and **all
frameworks go on the final clang link** in `build.sh` (G0b). Similarly,
`src/main.m` (`UIApplicationMain`) is *not* in Blood's `c_sources`; only
`src/host.m` (`-fobjc-arc`) is compiled by Blood, into the staticlib.
And that final link needs `-Wl,-force_load,...`: `main.m` names
`AppDelegate` only as a string, so a plain archive link silently drops
all Blood/host objects (33K stub binary — see Gate verdicts).

Xcode 27 SDK note: `-[AppDelegate applicationDidFinishLaunching:]` is
declared `void` there (the BOOL entry is
`application:didFinishLaunchingWithOptions:`). host.m implements both,
funnelled into one atomically-guarded `bgpu_launch`, so whichever
selector the runtime drives starts exactly one render thread.

## Metal instance setup (vendored, verified against bgpu-types)

- `InstanceDescriptor { backends: bgpu_types.Backends.METAL,
  display: .Some(.UiKit), backend_options: bgpu_types.BackendOptions {
  metal: bgpu_types.MetalBackendOptions { msl_version: .Some(.Version3_1) } } }`
  (field/enum names from `bgpu-types/instance.blood` +
  `bgpu-types/backend/options.blood`).
- `WindowHandle { display: .Some(.UiKit), window: .UiKit { ui_view: view } }`
  where `view` is the retained `UIView*` published by host.m
  (`bgpu_core.WindowHandle`; fields verified in
  `bgpu-types/handles.blood` + `bgpu-core/surface/surface.blood`).
- `BGPUView`'s `+layerClass` returns `CAMetalLayer`, so the vendored
  bgpu Metal `layer_on_view` finds a `CAMetalLayer` root layer on the
  view (`is_ours = false`: the layer stays with the view, the surface
  just retains it) instead of having to create and add its own sublayer.
  `layoutSubviews` publishes physical pixels (`bounds * displayScale`),
  sets `layer.contentsScale` and `layer.drawableSize` accordingly.

## Build & run

```sh
cd systole/demos/ios-triangle
bash build.sh            # G0a staticlib + G0b final link -> build/BgpuTriangle.app

# simulator (pick an existing iOS >= 17.4 device, or create one):
UDID=0255F807-08F3-4D48-AA2D-4CD2A4A93CD0   # iPhone 16 Pro Max (iOS 26.5 on disk)
xcrun simctl boot $UDID || true
xcrun simctl bootstatus $UDID -b
xcrun simctl install $UDID build/BgpuTriangle.app
xcrun simctl launch $UDID dev.bgpu.triangle
sleep 6
xcrun simctl io $UDID screenshot build/shot-triangle.png
xcrun simctl spawn $UDID log show --last 2m --predicate 'process == "BgpuTriangle"' > build/sim.log
xcrun simctl shutdown $UDID
```

Expected picture: solid green background, red triangle roughly centred.
NSLog tag `[bgpu_ios]` shows every lifecycle transition, view publish/
resize, and the render thread start/exit. Legacy `AppDelegate` only —
**no `UIApplicationSceneManifest`** in Info.plist (deliberate: the spike
owns window creation in `applicationDidFinishLaunching:`).

## Return codes

`bgpu_ios_run` (the only C→Blood export) returns:

| Code | Meaning |
|---|---|
| 0 | Clean exit: app terminated, everything closed in order |
| -1 | Fatal: app creation failed (surface/adapter/device/config), or a frame failed fatally |
| -2 | Attach failed: new surface has no usable config |
| -3 | Attach failed: instance/adapter/device missing |
| -4 | Attach failed: bad view/size arguments |

Internal per-frame codes (Blood `frame_app`, not exposed to C):
0 presented · 1 retry (`Timeout`/`Occluded`) · 2 reconfigure
(`Outdated`/`Lost`/`Validation`/suboptimal) · -1 fatal.
`resize_app`: 0 ok · 1 deferred (no surface/config) · -1 no device.
Note: bgpu surface/device errors can also `stop()` inside bgpu (trap);
C checks `blood_last_trap_code()` right after `bgpu_ios_run` returns
and logs it — a trap mid-run returns 0 from the export, so the trap check
is the only signal.

## Files

- `package.blood` — package `bgpu_ios`, entry `bgpu_ios.lib`,
  deps bgpu/bgpu_core/bgpu_types (no bgpu_window), FFI symbols = host
  getters + `bgpu_ios_run`, C source `src/host.m` (`-fobjc-arc`), no libs
  (frameworks are on the final clang link — see build.sh).
- `src/lib.blood` — triangle WGSL (verbatim from bgpu-examples
  hello_window / android-triangle), app creation (Metal-only, `.UiKit`
  display, MSL 3.1, FIFO-preferred present mode), frame/resize/attach/
  destroy helpers, the blocking run loop, one `@export`.
- `src/host.m` — `BGPUView` (`CAMetalLayer` backing), legacy
  `AppDelegate`, atomic host state, `bgpu_host_*` getters, render
  pthread, trap-code logging.
- `src/main.m` — standard `UIApplicationMain` (compiled by the final
  clang link only, not by Blood).
- `Info.plist` — `dev.bgpu.triangle`, executable `BgpuTriangle`,
  `MinimumOSVersion 17.4`, no scene manifest.
- `LaunchScreen.storyboard` — minimal empty launch scene (build.sh also
  compiles it to `LaunchScreen.nib` with ibtool when available).
- `build.sh` — blood staticlib (ios-sim-arm64) → `nm -gU` symbol check →
  final clang link → assemble `.app` → ad-hoc codesign (best effort).

## Known limitations / unverified

- Simulator (arm64) only — not proof for any real device/driver, and not
  a device build (`iphoneos` target is a separate step).
- No touch/input handling at all (omitted deliberately for the spike);
  no rotation test — `resize_app` is coded and driven by
  `layoutSubviews` publishing new sizes, but a rotation → different-size
  frame loop was not exercised.
- Background/foreground: `resumed` is cleared on resign/background and
  set on become-active/foreground; surface *recreate* on foreground was
  not separately verified (the view is never destroyed while the app
  lives, so usually only a resize/reconfigure is needed).
- Pipeline keeps the format of the surface it was created with; attach
  after recreate does not rebuild the pipeline if the new surface
  reports a different format.
- This directory is systole workspace scaffolding (`systole/demos/*`);
  the staticlib links the host ObjC into the same archive and the final
  binary is a plain clang link — nothing here is meant to ship.

## Gate verdicts

Run 2026-12-27 (Xcode 27.3, Blood 0.0.23, SDK iPhoneSimulator27.3):

- `blood check` (workspace, incl. this package): **exit 0** (`ok: check`).
- **G0a (Blood staticlib): PASS** — `blood build bgpu_ios --emit staticlib
  --target ios-sim-arm64` exit 0; `nm -gU` shows `_bgpu_ios_run` and all
  seven `_bgpu_host_*` getters as `T`.
- **G0b (final clang link): PASS** — exit 0, but only after adding
  `-Wl,-force_load,build/libbgpu_ios.a`: the first link (plain
  `build/libbgpu_ios.a`) also exited 0 yet produced a **33K stub binary
  with no bgpu/Blood symbols**, because `main.m` references `AppDelegate`
  only by class-name string (`UIApplicationMain`), so ld pulls nothing
  from the archive. With `-force_load` the binary is 10M and contains
  `_bgpu_ios_run`/`_bgpu_host_view` (verified with `nm`).
- **G1 (screenshot): PASS** (2026-12-27, after unblocking — see below).
  Red triangle on green clear fills the iPhone 16 Pro Max simulator
  screen (`screenshots/triangle.png`). Three findings on the way:
  1. `simctl` was wedged because Xcode 27.3's first-launch never ran:
     every `simctl` call blocks in `xcodebuild -runFirstLaunch`.
     Fixed by `sudo xcodebuild -runFirstLaunch` (+ downloading the
     iOS 27.3 simulator runtime). `sudo killall -9 simdiskimaged`
     alone did not fix it.
  2. iOS 26.5 terminates apps whose window has no `rootViewController`
     at end of launch — the host now installs a plain
     `UIViewController` whose view is the `BGPUView`.
  3. Default `request_device()` limits exceed the simulator Metal
     adapter (`max_inter_stage_shader_variables 16 > 15`); the spike
     now uses Systole viewer's
     `Limits.downlevel_defaults().using_resolution(adapter.limits())`.
  Known sharp edge: bgpu `configure` sets CAMetalLayer properties
  from the render thread, which raises
  `_raiseExceptionForBackgroundThreadLayerPropertyModification`;
  Blood's ObjC bridge catches and logs it and rendering continues
  (host pre-sets the same layer properties on the main thread).
  Proper fix: compare-before-set in bgpu `configure` — tracked as a
  known issue, not a silent pass. Original blocked runbook:
  ```sh
  sudo killall simdiskimaged        # or reboot
  xcrun simctl list runtimes        # should answer now
  cd systole/demos/ios-triangle
  UDID=0255F807-08F3-4D48-AA2D-4CD2A4A93CD0
  xcrun simctl boot $UDID || true
  xcrun simctl bootstatus $UDID -b
  xcrun simctl install $UDID build/BgpuTriangle.app
  xcrun simctl launch $UDID dev.bgpu.triangle
  sleep 6
  xcrun simctl io $UDID screenshot build/shot-triangle.png
  xcrun simctl spawn $UDID log show --last 2m --predicate 'process == "BgpuTriangle"'
  xcrun simctl shutdown $UDID
  ```
  No simulator device was booted or created by this run (nothing to
  shut down); `CoreSimulatorService` was restarted once by the probe
  recovery step and relaunched itself.
