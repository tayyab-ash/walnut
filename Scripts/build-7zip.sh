#!/bin/bash
# Builds 7-Zip's 7z and RAR readers and 7z writer, plus our small C interface, as
# Packages/WalnutCore/Frameworks/SevenZip.xcframework. Needs only Xcode.
#
#   build-7zip.sh            links 7-Zip into the app. For use on this Mac:
#                            Hardened Runtime won't load a separate library
#                            unless both are signed with a Developer ID.
#   build-7zip.sh --shared   makes it a separate framework that users can
#                            replace, which is how to meet the LGPL when you
#                            share the app. Needs a Developer ID.
set -euo pipefail
SHARED=no
[[ "${1:-}" == --shared ]] && SHARED=yes

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Vendor/versions.env"
source "$ROOT/Scripts/fetch.sh"
WORK="$ROOT/Vendor/.build/7zip"
OUT="$ROOT/Packages/WalnutCore/Frameworks/SevenZip.xcframework"
ARCHIVE="$ROOT/Vendor/.build/downloads/7z${SEVENZIP_VERSION/./}-src.tar.xz"
fetch "$SEVENZIP_URL" "$SEVENZIP_SHA256" "$ARCHIVE"

rm -rf "$WORK"; mkdir -p "$WORK/src"
tar -xf "$ARCHIVE" -C "$WORK/src"
for patch in "$ROOT"/Vendor/patches/7zip-*.patch; do
  patch -s -p1 -d "$WORK/src" < "$patch" || { echo "error: $(basename "$patch") no longer applies" >&2; exit 1; }
done
BRIDGE="$WORK/src/CPP/7zip/Bundles/Walnut"
mkdir -p "$BRIDGE"
cp "$ROOT"/Vendor/7zip-bridge/* "$BRIDGE/"
cp "$WORK/src/CPP/7zip/Bundles/Format7zF/StdAfx.h" "$BRIDGE/"

# Only what reading 7z and RAR and writing 7z needs. No other formats.
C_FILES="7zCrc 7zCrcOpt 7zStream Aes AesOpt Alloc Bcj2 Bcj2Enc Blake2s Bra Bra86 BraIA64 CpuArch Delta Lzma2Dec
  Lzma2DecMt Lzma2Enc LzFind LzFindMt LzFindOpt LzmaDec LzmaEnc MtCoder MtDec Threads Ppmd7 Ppmd7Dec Ppmd7aDec Sha1 Sha1Opt Sha256 Sha256Opt SwapBytes"
CPP_FILES="
  Common/CRC Common/CrcReg Common/IntToString Common/LzFindPrepare Common/MyString Common/MyVector Common/MyWindows
  Common/NewHandler Common/Sha1Prepare Common/Sha256Prepare Common/StringConvert Common/StringToInt
  Common/UTFConvert Common/Wildcard
  Windows/PropVariant Windows/PropVariantUtils Windows/Synchronization Windows/System Windows/TimeUtils
  7zip/Common/CreateCoder 7zip/Common/CWrappers 7zip/Common/FilterCoder 7zip/Common/InBuffer 7zip/Common/InOutTempBuffer 7zip/Common/StreamBinder 7zip/Common/VirtThread
  7zip/Common/LimitedStreams 7zip/Common/MethodId 7zip/Common/MethodProps 7zip/Common/OutBuffer
  7zip/Common/ProgressUtils 7zip/Common/PropId 7zip/Common/StreamObjects 7zip/Common/StreamUtils
  7zip/Archive/ArchiveExports 7zip/Archive/Common/CoderMixer2 7zip/Archive/Common/FindSignature
  7zip/Archive/Common/HandlerOut   7zip/Archive/Common/InStreamWithCRC 7zip/Archive/Common/ItemNameUtils 7zip/Archive/Common/OutStreamWithCRC 7zip/Archive/Common/ParseProperties
  7zip/Archive/7z/7zCompressionMode 7zip/Archive/7z/7zDecode 7zip/Archive/7z/7zExtract
  7zip/Archive/7z/7zEncode 7zip/Archive/7z/7zFolderInStream 7zip/Archive/7z/7zHandlerOut 7zip/Archive/7z/7zOut
  7zip/Archive/7z/7zSpecStream 7zip/Archive/7z/7zUpdate
  7zip/Archive/7z/7zHandler 7zip/Archive/7z/7zHeader 7zip/Archive/7z/7zIn 7zip/Archive/7z/7zProperties
  7zip/Archive/7z/7zRegister 7zip/Archive/Rar/RarHandler 7zip/Archive/Rar/Rar5Handler
  7zip/Compress/Bcj2Coder 7zip/Compress/Bcj2Register 7zip/Compress/BcjCoder 7zip/Compress/BcjRegister
  7zip/Compress/BitlDecoder 7zip/Compress/BranchMisc 7zip/Compress/BranchRegister 7zip/Compress/ByteSwap
  7zip/Compress/BZip2Crc 7zip/Compress/BZip2Decoder 7zip/Compress/BZip2Register 7zip/Compress/CopyCoder
  7zip/Compress/CopyRegister 7zip/Compress/Deflate64Register 7zip/Compress/DeflateDecoder
  7zip/Compress/DeflateRegister 7zip/Compress/DeltaFilter 7zip/Compress/Lzma2Decoder 7zip/Compress/Lzma2Encoder 7zip/Compress/LzmaEncoder
  7zip/Compress/Lzma2Register 7zip/Compress/LzmaDecoder 7zip/Compress/LzmaRegister
  7zip/Compress/LzOutWindow 7zip/Compress/PpmdDecoder 7zip/Compress/PpmdRegister
  7zip/Compress/Rar1Decoder 7zip/Compress/Rar2Decoder 7zip/Compress/Rar3Decoder 7zip/Compress/Rar3Vm
  7zip/Compress/Rar5Decoder 7zip/Compress/RarCodecsRegister
  7zip/Crypto/7zAes 7zip/Crypto/7zAesRegister 7zip/Crypto/HmacSha256 7zip/Crypto/MyAes 7zip/Crypto/MyAesReg 7zip/Crypto/RandGen
  7zip/Crypto/Rar20Crypto 7zip/Crypto/Rar5Aes 7zip/Crypto/RarAes
  7zip/Bundles/Walnut/SevenZip"

SDK="$(xcrun --sdk macosx --show-sdk-path)"
# Codecs that 7z archives can contain but that we never write with.
DECODE_ONLY="-DZ7_DEFLATE_EXTRACT_ONLY -DZ7_BZIP2_EXTRACT_ONLY"
FLAGS="-isysroot $SDK -mmacosx-version-min=$MACOS_MIN -O2 -DNDEBUG -D_REENTRANT -D_FILE_OFFSET_BITS=64
  $DECODE_ONLY -fvisibility=hidden -fstack-protector-strong"
FLAGS="$(echo $FLAGS)"   # onto one line
JOBS="$(sysctl -n hw.ncpu)"

# Relative paths, so spaces in the project folder do no harm.
cd "$WORK"
mkdir -p arm64 x86_64
{
  for arch in arm64 x86_64; do
    for f in $C_FILES; do echo "clang -std=c11 -arch $arch $FLAGS -c src/C/$f.c -o $arch/c_$f.o"; done
    for f in $CPP_FILES; do
      extra=""; [[ $f == */PpmdRegister ]] && extra=-DZ7_EXTRACT_ONLY
      echo "clang++ $extra -std=c++17 -fvisibility-inlines-hidden -arch $arch $FLAGS -c src/CPP/$f.cpp -o $arch/$(echo "$f" | tr / _).o"
    done
  done
} | tr -s ' ' | xargs -P "$JOBS" -L 1 xcrun

# Needed for --shared, and proves in either mode that nothing is missing.
for arch in arm64 x86_64; do
  xcrun clang++ -arch "$arch" -isysroot "$SDK" -mmacosx-version-min="$MACOS_MIN" -dynamiclib -Wl,-dead_strip -Wl,-x \
    -install_name @rpath/SevenZip.framework/Versions/A/SevenZip \
    -current_version "$SEVENZIP_VERSION" -compatibility_version 1 -o "$WORK/$arch.dylib" "$WORK/$arch"/*.o
done
rm -rf "$OUT"
if [[ $SHARED == yes ]]; then
FW="$WORK/SevenZip.framework"
mkdir -p "$FW/Versions/A/Headers" "$FW/Versions/A/Modules" "$FW/Versions/A/Resources"
xcrun lipo -create "$WORK/arm64.dylib" "$WORK/x86_64.dylib" -output "$FW/Versions/A/SevenZip"
cp "$ROOT/Vendor/7zip-bridge/SevenZip.h" "$FW/Versions/A/Headers/"
cat > "$FW/Versions/A/Modules/module.modulemap" <<'M'
framework module SevenZip {
    header "SevenZip.h"
    export *
}
M
cat > "$FW/Versions/A/Resources/Info.plist" <<M
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.tayyabx.walnut.sevenzip</string>
<key>CFBundleName</key><string>SevenZip</string>
<key>CFBundleExecutable</key><string>SevenZip</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>$SEVENZIP_VERSION</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>$MACOS_MIN</string>
</dict></plist>
M
ln -s A "$FW/Versions/Current"
for item in SevenZip Headers Modules Resources; do ln -s "Versions/Current/$item" "$FW/$item"; done
codesign -f -s - "$FW" 2>/dev/null
xcodebuild -create-xcframework -framework "$FW" -output "$OUT" >/dev/null
else
# One object per architecture, with everything but our own functions made
# private. 7-Zip registers its formats at load time, so none may be left out.
printf '_w7z_%s\n' open count describe extract extract_some close version create > exports.txt
for arch in arm64 x86_64; do
  xcrun ld -r -arch "$arch" -platform_version macos "$MACOS_MIN" "$MACOS_MIN" -exported_symbols_list exports.txt \
    -o "$arch.merged.o" "$arch"/*.o
  xcrun libtool -static -o "$arch.a" "$arch.merged.o"
done
# In a subfolder, because Xcode copies the headers of all libraries together.
mkdir -p include/SevenZip
xcrun lipo -create arm64.a x86_64.a -output libSevenZip.a
cp "$ROOT/Vendor/7zip-bridge/SevenZip.h" include/SevenZip/
cat > include/SevenZip/module.modulemap <<'M'
module SevenZip {
    header "SevenZip.h"
    link "c++"
    export *
}
M
xcodebuild -create-xcframework -library libSevenZip.a -headers include -output "$OUT" >/dev/null
fi

cp "$WORK/src/DOC/License.txt" "$ROOT/Vendor/licenses/7zip-License.txt"
cp "$WORK/src/DOC/copying.txt" "$ROOT/Vendor/licenses/7zip-LGPL-2.1.txt"
cp "$WORK/src/DOC/unRarLicense.txt" "$ROOT/Vendor/licenses/7zip-unRAR-license.txt"
echo "Built $OUT (7-Zip $SEVENZIP_VERSION, shared: $SHARED)"
