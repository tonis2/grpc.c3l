#!/usr/bin/env bash
# Build Mbed TLS 3.6.x LTS + native/grpc_tls_shim.c into one static archive
# per platform at lib/<target>/libgrpc_tls.a (or lib/windows-x64/grpc_tls.lib).
#
# Mbed TLS sources are NOT vendored; this script fetches the pinned official
# release tarball on demand into native/ (gitignored). The resulting static
# archive IS committed per platform, matching ktx.c3/native/build-zstd.sh.
#
# Usage:  native/build-mbedtls.sh [target-triple]
#   target-triple defaults to the host (linux-x64 / linux-aarch64 /
#   macos-aarch64 / macos-x64 / windows-x64).
#   android-aarch64 cross-compiles with the Android NDK:
#     T=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
#     CC=$T/aarch64-linux-android32-clang AR=$T/llvm-ar RANLIB=$T/llvm-ranlib \
#       native/build-mbedtls.sh android-aarch64
set -euo pipefail

MBEDTLS_VERSION="3.6.6"
MBEDTLS_URL="https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-${MBEDTLS_VERSION}/mbedtls-${MBEDTLS_VERSION}.tar.bz2"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="native/mbedtls-${MBEDTLS_VERSION}"
BUILD="native/build-mbedtls"

cd "$REPO_ROOT"

triple="${1:-}"
if [ -z "$triple" ]; then
  case "$(uname -s)" in
    Darwin)               os=macos ;;
    Linux)                os=linux ;;
    MINGW*|MSYS*|CYGWIN*) os=windows ;;
    *) echo "unsupported OS $(uname -s); pass a target triple explicitly" >&2; exit 1 ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch=aarch64 ;;
    x86_64)        arch=x64 ;;
    *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;;
  esac
  triple="${os}-${arch}"
fi
OUT="lib/$triple"

CFLAGS_EXTRA=""
if [ "${triple%%-*}" = "macos" ]; then
  case "${triple##*-}" in
    x64)     mac_arch=x86_64 ;;
    aarch64) mac_arch=arm64 ;;
    *) echo "unknown macos arch in triple $triple" >&2; exit 1 ;;
  esac
  CFLAGS_EXTRA="-mmacosx-version-min=11.0 -arch $mac_arch"
  export MACOSX_DEPLOYMENT_TARGET=11.0
fi

if [ ! -d "$SRC" ]; then
  mkdir -p native
  echo "==> fetching Mbed TLS ${MBEDTLS_VERSION}"
  curl -fsSL "$MBEDTLS_URL" | tar xj -C native
fi

rm -rf "$BUILD"
mkdir -p "$BUILD" "$OUT"

if [ "$triple" = "windows-x64" ]; then
  rm -f "$OUT/grpc_tls.lib"
  cl -nologo -O2 -MD -GS- \
    -DMBEDTLS_USER_CONFIG_FILE=\"grpc_mbedtls_user_config.h\" \
    -I native -I "$SRC/include" -I "$SRC/library" \
    -c "$SRC"/library/*.c native/grpc_tls_shim.c \
    -Fo"$BUILD/"
  lib -nologo "-OUT:$OUT/grpc_tls.lib" "$BUILD"/*.obj
  echo "wrote $OUT/grpc_tls.lib ($(du -h "$OUT/grpc_tls.lib" | cut -f1))"
  exit 0
fi

CC_BIN="${CC:-cc}"
AR_BIN="${AR:-ar}"
RANLIB_BIN="${RANLIB:-ranlib}"
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"

# PIC so the archive links cleanly into both desktop executables (PIE) and Quest libthree.so.
CFLAGS="-O2 -fPIC -ffunction-sections -fdata-sections -DMBEDTLS_USER_CONFIG_FILE=\"grpc_mbedtls_user_config.h\" $CFLAGS_EXTRA"
INCLUDES="-Inative -I$SRC/include -I$SRC/library"

echo "==> compiling Mbed TLS ${MBEDTLS_VERSION} + grpc_tls_shim ($triple, -j$JOBS)"
pids=()
running=0
compile_one() {
  local src="$1"
  local obj="$BUILD/$(basename "${src%.c}").o"
  "$CC_BIN" $CFLAGS $INCLUDES -c "$src" -o "$obj" &
  pids+=("$!")
  running=$((running + 1))
  if [ "$running" -ge "$JOBS" ]; then
    wait "${pids[0]}"
    pids=("${pids[@]:1}")
    running=$((running - 1))
  fi
}

for f in "$SRC"/library/*.c; do
  compile_one "$f"
done
compile_one "native/grpc_tls_shim.c"

for pid in "${pids[@]}"; do
  wait "$pid"
done

rm -f "$OUT/libgrpc_tls.a"
"$AR_BIN" rc "$OUT/libgrpc_tls.a" "$BUILD"/*.o
"$RANLIB_BIN" "$OUT/libgrpc_tls.a" 2>/dev/null || true

echo "wrote $OUT/libgrpc_tls.a ($(du -h "$OUT/libgrpc_tls.a" | cut -f1))"
