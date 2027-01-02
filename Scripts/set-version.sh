#!/bin/bash
# Sets the app's version, and raises its build number by one.
#   Scripts/set-version.sh 1.0.1
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT=Walnut.xcodeproj/project.pbxproj

VERSION="${1:-}"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "usage: Scripts/set-version.sh 1.0.1" >&2
  exit 1
fi
BUILD=$(sed -n 's/.*CURRENT_PROJECT_VERSION = \([0-9]*\);.*/\1/p' "$PROJECT" | sort -n | tail -1)
BUILD=$((BUILD + 1))
sed -i '' "s/MARKETING_VERSION = [^;]*;/MARKETING_VERSION = $VERSION;/; s/CURRENT_PROJECT_VERSION = [^;]*;/CURRENT_PROJECT_VERSION = $BUILD;/" "$PROJECT"
echo "Walnut is now $VERSION ($BUILD)"
grep -q "^## $VERSION " CHANGELOG.md || echo "Next: add \"## $VERSION - $(date +%F)\" to CHANGELOG.md"
