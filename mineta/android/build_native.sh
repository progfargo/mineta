#!/bin/sh
# Builds libmain.so (app + LVGL + SQLite) and libSDL3.so for Android with Zig
# and copies them into the Gradle project's jniLibs folder (android/app/libs/<abi>).
#
# Usage: android/build_native.sh [abi...]   (default: arm64-v8a; x86_64 also works)
# Env:      ANDROID_NDK_HOME (default ~/Android/Sdk/ndk/28.2.13676358)
#           OPT (default ReleaseSmall)
set -eu
NDK=${ANDROID_NDK_HOME:-$HOME/Android/Sdk/ndk/28.2.13676358}
API=24
SR=$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot
cd "$(dirname "$0")/.."
ABIS=${*:-arm64-v8a}
for ABI in $ABIS; do
    case $ABI in
        arm64-v8a) T=aarch64-linux-android ;;
        x86_64) T=x86_64-linux-android ;;
        *) echo "unknown ABI: $ABI"; exit 1 ;;
    esac
    OUT=zig-out/android/$ABI
    echo "== $ABI"
    zig build -Dtarget="$T.$API" -Doptimize="${OPT:-ReleaseSmall}" -Dndk="$NDK" --prefix "$OUT"
    mkdir -p "android/app/libs/$ABI"
    cp "$OUT/lib/libmain.so" "$OUT/lib/libSDL3.so" "android/app/libs/$ABI/"
done
