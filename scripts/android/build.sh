#!/usr/bin/env bash
# Build with bionic, using a private copy of the Zig 0.17.0 stdlib.
set -euo pipefail
cd "$(dirname "$0")/../.."
zig=${ZIG:-zig}
die() { echo "android-arm64: $*" >&2; exit 1; }
[[ $("$zig" version) == 0.17.0 ]] || die "this ABI patch requires Zig 0.17.0"
case $(uname -s) in
    Darwin) host=darwin-x86_64; sdk="$HOME/Library/Android/sdk" ;;
    Linux)  host=linux-x86_64; sdk="$HOME/Android/Sdk" ;;
    *) die "expected a macOS or Linux build host" ;;
esac
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$sdk}}
ndk=${ANDROID_NDK_HOME:-"$sdk/ndk/28.2.13676358"}
toolchain="$ndk/toolchains/llvm/prebuilt/$host"
libdir="$toolchain/sysroot/usr/lib/aarch64-linux-android/28"
[[ -f $libdir/libc.so ]] || die "set ANDROID_NDK_HOME to an NDK containing $libdir/libc.so"
lib=$("$zig" env | sed -n 's/^ *\.lib_dir = "\(.*\)",/\1/p')
[[ -f $lib/std/c.zig ]] || die "cannot locate the Zig standard library"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/scoot-android.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
cp -R "$lib" "$scratch/lib"
chmod u+w "$scratch/lib/std/c.zig"
patch -d "$scratch/lib" -p1 < scripts/android/zig-0.17.0.patch
cat > "$scratch/libc.conf" <<END
include_dir=$toolchain/sysroot/usr/include
sys_include_dir=$toolchain/sysroot/usr/include/aarch64-linux-android
cc_dir=$libdir
crt_dir=$libdir
msvc_lib_dir=
kernel32_lib_dir=
darwin_sdk_dir=
END
target=aarch64-linux-android.28
"$toolchain/bin/aarch64-linux-android28-clang" -fsyntax-only scripts/android/verify.c
"$zig" build-obj --zig-lib-dir "$scratch/lib" -target "$target" -lc --libc "$scratch/libc.conf" -fno-emit-bin scripts/android/verify.zig
"$zig" build -Dtarget="$target" -Doptimize=ReleaseSmall -Dandroid-toolchain="$scratch" \
    -p zig-out/android-arm64
binary=zig-out/android-arm64/bin/scoot
elf=$("$toolchain/bin/llvm-readelf" -h -l -d "$binary")
grep -Eq 'Machine:[[:space:]]+AArch64' <<< "$elf" || die "wrong architecture"
grep -Eq 'FLAGS_1.*PIE' <<< "$elf" || die "missing PIE"
grep -Fq 'interpreter: /system/bin/linker64]' <<< "$elf" || die "wrong interpreter"
echo "$binary ($(wc -c < "$binary") bytes)"
