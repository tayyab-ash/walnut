#!/bin/bash
# Puts an app into an installer: make-installer.sh <Walnut.app> <output.pkg>
# Normally run by release.sh. The installer isn't signed.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1" PKG="$2"
WORK=build/installer.noindex
rm -rf "$WORK"; mkdir -p "$WORK/root" "$WORK/resources"
ditto "$APP" "$WORK/root/Walnut.app"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
ID=$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")
MIN=$(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist")

# Always install into Applications. By default macOS would instead replace any
# other copy of Walnut it finds on the Mac, such as one in a build folder.
pkgbuild --analyze --root "$WORK/root" "$WORK/components.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$WORK/components.plist"
# Let people go back to an older version too.
plutil -replace 0.BundleIsVersionChecked -bool NO "$WORK/components.plist"
pkgbuild --quiet --root "$WORK/root" --component-plist "$WORK/components.plist" \
  --install-location /Applications --identifier "$ID.pkg" --version "$VERSION" "$WORK/Walnut.pkg"

cp Resources/Installer/*.html LICENSE "$WORK/resources/"
sips -z 256 256 -s dpiWidth 144 -s dpiHeight 144 App/Assets.xcassets/AppIcon.appiconset/icon-1024.png \
  --out "$WORK/resources/icon.png" >/dev/null
cat > "$WORK/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Walnut</title>
    <welcome file="welcome.html" mime-type="text/html"/>
    <conclusion file="conclusion.html" mime-type="text/html"/>
    <background file="icon.png" mime-type="image/png" alignment="bottomleft" scaling="none"/>
    <background-darkAqua file="icon.png" mime-type="image/png" alignment="bottomleft" scaling="none"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <allowed-os-versions><os-version min="$MIN"/></allowed-os-versions>
    <choices-outline><line choice="app"/></choices-outline>
    <choice id="app" title="Walnut"><pkg-ref id="$ID.pkg"/></choice>
    <pkg-ref id="$ID.pkg" version="$VERSION">Walnut.pkg</pkg-ref>
    <pkg-ref id="$ID.pkg"><must-close><app id="$ID"/></must-close></pkg-ref>
</installer-gui-script>
XML
productbuild --quiet --distribution "$WORK/distribution.xml" --resources "$WORK/resources" --package-path "$WORK" "$PKG"
rm -rf "$WORK"
echo "Made $PKG"
