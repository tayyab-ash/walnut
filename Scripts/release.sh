#!/bin/bash
# Makes the files for a release in build/release:
#   Walnut-<version>.pkg   the installer, for Apple Silicon and Intel
#   7z<version>-src.tar.xz the 7-Zip source, which its license asks us to offer
# Neither the app nor the installer is notarized, so macOS warns people first.
set -euo pipefail
cd "$(dirname "$0")/.."
source Vendor/versions.env
OUT=build/release
# Spotlight skips folders named .noindex. A second copy of the app can
# otherwise keep the installed one out of the Mac's list of apps.
WORK=build/work.noindex
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

[[ -d Packages/WalnutCore/Frameworks/CArchive.xcframework ]] || Scripts/build-libarchive.sh
# For a release without a Developer ID, 7-Zip has to be built into the app.
Scripts/build-7zip.sh

rm -rf "$OUT" "$WORK"; mkdir -p "$OUT" "$WORK"
xcodebuild -project Walnut.xcodeproj -scheme Walnut -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$WORK/xcode" build > "$WORK/build.log" 2>&1 || { grep -E 'error' "$WORK/build.log" >&2; exit 1; }
BUILT="$WORK/xcode/Build/Products/Release/Walnut.app"
"$LSREGISTER" -u "$PWD/$BUILT" 2>/dev/null || true
APP="$WORK/Walnut.app"
# Without extended attributes, which would be installed as extra "._" files.
ditto --norsrc --noextattr --noacl "$BUILT" "$APP"

# Leave out debugging information, which can hold the builder's folder names.
strip -Sx "$APP/Contents/MacOS/Walnut"
codesign --force --sign - --options runtime --entitlements App/Walnut.entitlements "$APP"

# ---- Checks: never make an installer from a broken app.
fail() { echo "error: $1" >&2; exit 1; }
codesign --verify --deep --strict "$APP" || fail "the signature is not valid"
# Read each answer in full before searching it. With "pipefail", grep -q can
# stop a command halfway and make a good result look like a failure, or hide one.
SIGNATURE=$(codesign -dv "$APP" 2>&1)
ENTITLEMENTS=$(codesign -d --entitlements - "$APP" 2>/dev/null)
LIBRARIES=$(otool -L "$APP/Contents/MacOS/Walnut" | grep -v '^[^[:space:]]')
ARCHS=$(lipo -archs "$APP/Contents/MacOS/Walnut" | tr ' ' '\n' | sort | xargs)
[[ "$SIGNATURE" =~ flags=[^[:space:]]*runtime ]] || fail "Hardened Runtime is off"
[[ "$ENTITLEMENTS" == *com.apple.security.app-sandbox* ]] || fail "the sandbox is off"
[[ "$ARCHS" == "arm64 x86_64" ]] || fail "not built for both processors"
[[ ! "$LIBRARIES" =~ /opt/homebrew|/usr/local|/Users/ ]] || fail "it depends on something outside the app"
! grep -rqa "$HOME" "$APP" || fail "it mentions $HOME"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
grep -q "^## $VERSION " CHANGELOG.md || fail "CHANGELOG.md has nothing about $VERSION"

Scripts/make-installer.sh "$APP" "$OUT/Walnut-$VERSION.pkg"
cp "Vendor/.build/downloads/7z${SEVENZIP_VERSION/./}-src.tar.xz" "$OUT/"
rm -rf "$WORK"

echo
echo "Version  $VERSION"
echo "File     $OUT/Walnut-$VERSION.pkg ($(du -h "$OUT/Walnut-$VERSION.pkg" | cut -f1 | xargs))"
echo "SHA-256  $(shasum -a 256 "$OUT/Walnut-$VERSION.pkg" | cut -d' ' -f1)"
