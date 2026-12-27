#!/usr/bin/env bash
# Builds libbgpu_ios.a (Blood staticlib, ios-sim-arm64 = arm64-apple-ios17.4-simulator)
# and links it with src/main.m into build/BgpuTriangle.app. Run from anywhere.
#
# Why two steps: Blood's staticlib emit refuses libs/frameworks/ld_flags in
# package.blood (frameworks cannot go there), so host.m is the only C source
# Blood compiles; the final clang link below supplies UIKit/Metal/etc.
# GATE G0a = the Blood staticlib build, GATE G0b = the final clang link.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

BLOOD="${BLOOD:-$HOME/.blood/bin/blood}"
export PATH="$(dirname "$BLOOD"):$PATH"

echo "blood: $($BLOOD --version 2>/dev/null || echo unknown)"
echo "xcode: $(xcodebuild -version 2>/dev/null | awk 'NR==1' || echo unknown)"

mkdir -p build/BgpuTriangle.app

echo "== GATE G0a: blood build (staticlib, ios-sim-arm64) =="
"$BLOOD" build bgpu_ios --emit staticlib --target ios-sim-arm64 \
    --emit-header "$SCRIPT_DIR/build/bgpu_ios.h" \
    -o "$SCRIPT_DIR/build/libbgpu_ios.a"

echo "== staticlib exports =="
# (grep a file, not nm|grep -q: under pipefail an early grep -q exit would
# SIGPIPE nm (exit 141) on this large archive.)
nm -gU build/libbgpu_ios.a > build/nm.txt
grep -E "bgpu_ios_run|bgpu_host_" build/nm.txt || true
grep -q "bgpu_ios_run" build/nm.txt
for sym in bgpu_host_view bgpu_host_width bgpu_host_height bgpu_host_resumed \
           bgpu_host_destroyed bgpu_host_sleep_ms bgpu_host_release_pending_layer; do
    grep -q "$sym" build/nm.txt
done
echo "all required symbols present"

echo "== GATE G0b: final clang link (ios17.4 simulator) =="
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
echo "SDK=$SDK"
# -force_load is required: main.m references AppDelegate only by class-name
# string (UIApplicationMain), so nothing pulls host.o (or Blood's objects)
# out of the archive by symbol. Without it the link silently produces a
# 33K stub binary with no bgpu/Blood code and no AppDelegate class.
clang -target arm64-apple-ios17.4-simulator -isysroot "$SDK" -fobjc-arc -O0 -g \
    src/main.m -Wl,-force_load,build/libbgpu_ios.a \
    -framework UIKit -framework Metal -framework QuartzCore -framework Foundation \
    -o build/BgpuTriangle.app/BgpuTriangle

echo "== assemble .app =="
cp Info.plist LaunchScreen.storyboard build/BgpuTriangle.app/
# Ship the compiled launch nib too (raw .storyboard alone is not loadable).
if xcrun ibtool --compile build/BgpuTriangle.app/LaunchScreen.nib LaunchScreen.storyboard 2>/dev/null; then
    echo "compiled LaunchScreen.nib"
else
    echo "warning: ibtool failed; shipping raw LaunchScreen.storyboard only"
fi
printf 'APPL????' > build/BgpuTriangle.app/PkgInfo
codesign -f -s - --timestamp=none build/BgpuTriangle.app || true

echo "== done =="
ls -lh build/libbgpu_ios.a build/bgpu_ios.h build/BgpuTriangle.app/BgpuTriangle build/BgpuTriangle.app/Info.plist
echo "APP: $(pwd)/build/BgpuTriangle.app"
