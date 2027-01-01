#!/bin/bash
# Builds libarchive + liblzma as one universal static library and wraps it in
# Packages/WalnutCore/Frameworks/CArchive.xcframework. Needs only Xcode. Safe to re-run.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Vendor/versions.env"
source "$ROOT/Scripts/fetch.sh"
WORK="$ROOT/Vendor/.build"
DL="$WORK/downloads"
OUT="$ROOT/Packages/WalnutCore/Frameworks/CArchive.xcframework"
mkdir -p "$DL" "$(dirname "$OUT")"

fetch "$XZ_URL" "$XZ_SHA256" "$DL/xz-$XZ_VERSION.tar.xz"
fetch "$LIBARCHIVE_URL" "$LIBARCHIVE_SHA256" "$DL/libarchive-$LIBARCHIVE_VERSION.tar.xz"

SDK="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT="$SDK"   # also covers configure's preprocessor-only checks
# Both architectures build at once, so each gets half the cores.
JOBS=$(( ($(sysctl -n hw.ncpu) + 1) / 2 ))
# Keep configure from discovering Homebrew libraries.
export PKG_CONFIG=/usr/bin/false
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
CC="$(xcrun -f clang)"; AR="$(xcrun -f ar)"; RANLIB="$(xcrun -f ranlib)"
export CC AR RANLIB

build_arch() {
  local arch=$1 host=$2
  local dir="$WORK/$arch" prefix="$WORK/$arch/prefix"
  rm -rf "$dir"; mkdir -p "$dir/xz" "$dir/libarchive" "$prefix"
  tar -xf "$DL/xz-$XZ_VERSION.tar.xz" -C "$dir/xz" --strip-components 1
  tar -xf "$DL/libarchive-$LIBARCHIVE_VERSION.tar.xz" -C "$dir/libarchive" --strip-components 1
  for patch in "$ROOT"/Vendor/patches/libarchive-*.patch; do
    patch -s -p1 -d "$dir/libarchive" < "$patch" || { echo "error: $(basename "$patch") no longer applies" >&2; exit 1; }
  done
  export CFLAGS="-arch $arch -isysroot $SDK -mmacosx-version-min=$MACOS_MIN -O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2 -Werror=unguarded-availability-new"
  export LDFLAGS="-arch $arch -isysroot $SDK -mmacosx-version-min=$MACOS_MIN"

  echo "Building liblzma ($arch)"
  (cd "$dir/xz"
   ./configure --host="$host" --prefix="$prefix" --disable-shared --enable-static \
     --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-lzma-links \
     --disable-scripts --disable-doc --disable-nls --disable-dependency-tracking &&
   make -j"$JOBS" && make install) >"$dir/xz.log" 2>&1 || { tail -40 "$dir/xz.log"; exit 1; }

  echo "Building libarchive ($arch)"
  (cd "$dir/libarchive"
   CPPFLAGS="-I$prefix/include" LDFLAGS="$LDFLAGS -L$prefix/lib" \
   ./configure --host="$host" --prefix="$prefix" --disable-shared --enable-static \
     --disable-bsdtar --disable-bsdcat --disable-bsdcpio --disable-bsdunzip \
     --disable-acl --disable-xattr \
     --without-xml2 --without-expat --without-openssl --without-mbedtls --without-nettle \
     --without-zstd --without-lz4 --without-libb2 --without-cng --without-lzo2 \
     --with-zlib --with-bz2lib --with-lzma --with-iconv --disable-dependency-tracking &&
   make -j"$JOBS" libarchive.la && make install-libLTLIBRARIES install-includeHEADERS) \
     >"$dir/libarchive.log" 2>&1 || { tail -40 "$dir/libarchive.log"; exit 1; }

  for need in HAVE_LZMA_H HAVE_ZLIB_H HAVE_BZLIB_H ARCHIVE_CRYPTO_SHA1_LIBSYSTEM; do
    grep -q "^#define $need 1" "$dir/libarchive/config.h" \
      || { echo "error: libarchive was configured without $need ($arch)" >&2; exit 1; }
  done
  xcrun libtool -static -o "$dir/libCArchive.a" "$prefix/lib/libarchive.a" "$prefix/lib/liblzma.a" 2>/dev/null
}
build_arch arm64 aarch64-apple-darwin & ARM=$!
build_arch x86_64 x86_64-apple-darwin & INTEL=$!
STATUS=0
wait $ARM || STATUS=1
wait $INTEL || STATUS=1
[[ $STATUS == 0 ]] || { echo "error: library build failed" >&2; exit 1; }

UNI="$WORK/universal"; rm -rf "$UNI"; mkdir -p "$UNI/include"
xcrun lipo -create "$WORK/arm64/libCArchive.a" "$WORK/x86_64/libCArchive.a" -output "$UNI/libCArchive.a"
cp "$WORK/arm64/prefix/include/archive.h" "$WORK/arm64/prefix/include/archive_entry.h" "$UNI/include/"
cat > "$UNI/include/module.modulemap" <<'M'
module CArchive {
    header "archive.h"
    header "archive_entry.h"
    link "z"
    link "bz2"
    link "iconv"
    export *
}
M
rm -rf "$OUT"
xcodebuild -create-xcframework -library "$UNI/libCArchive.a" -headers "$UNI/include" -output "$OUT" >/dev/null

mkdir -p "$ROOT/Vendor/licenses"
cp "$WORK/arm64/libarchive/COPYING" "$ROOT/Vendor/licenses/libarchive-COPYING.txt"
cp "$WORK/arm64/xz/COPYING" "$ROOT/Vendor/licenses/xz-COPYING.txt"
cp "$WORK/arm64/xz/COPYING.0BSD" "$ROOT/Vendor/licenses/xz-COPYING.0BSD.txt"
echo "Built $OUT (libarchive $LIBARCHIVE_VERSION, liblzma $XZ_VERSION)"
