#!/usr/bin/env bash
# Builds libbgpu_android.so (Blood cdylib, android-arm64) and packages
# build/bgpu-triangle.apk. Run from anywhere; paths are relative to this dir.
set -euo pipefail

cd "$(dirname "$0")"

export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/28.2.13676358}"
BLOOD="${BLOOD:-$HOME/.blood/bin/blood}"
BUILD_TOOLS="$ANDROID_HOME/build-tools/34.0.0"
PLATFORM_JAR="$ANDROID_HOME/platforms/android-34/android.jar"
LLVM_NM="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin/llvm-nm"
if [ ! -x "$LLVM_NM" ]; then LLVM_NM="llvm-nm"; fi

echo "ANDROID_HOME=$ANDROID_HOME"
echo "ANDROID_NDK_HOME=$ANDROID_NDK_HOME"
echo "blood: $($BLOOD --version 2>/dev/null || echo unknown)"

mkdir -p build/apk/lib/arm64-v8a

echo "== blood build (cdylib, android-arm64) =="
"$BLOOD" build bgpu_android --emit cdylib --target android-arm64 -o build/libbgpu_android.so

echo "== dynamic exports =="
"$LLVM_NM" -D build/libbgpu_android.so | grep -E "ANativeActivity_onCreate|bgpu_android_run|bgpu_host_" || true
"$LLVM_NM" -D build/libbgpu_android.so | grep -q "ANativeActivity_onCreate"
"$LLVM_NM" -D build/libbgpu_android.so | grep -q "bgpu_android_run"

echo "== assemble APK =="
cp build/libbgpu_android.so build/apk/lib/arm64-v8a/libbgpu_android.so
"$BUILD_TOOLS/aapt2" link -I "$PLATFORM_JAR" --manifest AndroidManifest.xml -o build/unsigned.apk
# Native libs go in uncompressed (zip -0) BEFORE zipalign/sign.
(cd build/apk && zip -0 -r ../unsigned.apk lib/arm64-v8a/libbgpu_android.so)
"$BUILD_TOOLS/zipalign" -f -p 4 build/unsigned.apk build/aligned.apk

if [ ! -f build/debug.keystore ]; then
    keytool -genkeypair -keystore build/debug.keystore -alias androiddebugkey \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -storepass android -keypass android \
        -dname "CN=Android Debug,O=Android,C=US"
fi

"$BUILD_TOOLS/apksigner" sign \
    --ks build/debug.keystore --ks-key-alias androiddebugkey \
    --ks-pass pass:android --key-pass pass:android \
    --out build/bgpu-triangle.apk build/aligned.apk
"$BUILD_TOOLS/apksigner" verify --verbose build/bgpu-triangle.apk

echo "== done =="
ls -lh build/libbgpu_android.so build/bgpu-triangle.apk
echo "APK: $(pwd)/build/bgpu-triangle.apk"
echo "SO:  $(pwd)/build/libbgpu_android.so"
