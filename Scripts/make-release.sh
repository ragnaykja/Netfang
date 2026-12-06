#!/bin/sh
# Builds Netfang.app (Release, arm64) with the embedded iperf3 and packages it as a DMG
# with an "Applications" shortcut for drag-and-drop installation.
#
# Usage: Scripts/make-release.sh
#
# Optional environment variables for distribution outside this Mac:
#   NETFANG_SIGN_IDENTITY  e.g. "Developer ID Application: Jane Doe (ABCDE12345)"
#   NETFANG_TEAM_ID        e.g. ABCDE12345
#   NETFANG_NOTARY_PROFILE keychain profile created with
#                          `xcrun notarytool store-credentials <profile> --apple-id … --team-id …`
#
# Without a Developer ID the app is signed ad hoc. It runs on this Mac; on other Macs
# Gatekeeper blocks it after download until it is allowed in System Settings ▸ Privacy & Security.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
DERIVED="$BUILD/DerivedData"
STAGING="$BUILD/dmg"
cd "$ROOT"

# 1. iperf3
if [ ! -x "$ROOT/Vendor/iperf3/bin/iperf3" ]; then
  echo "==> Building iperf3"
  "$ROOT/Scripts/build-iperf3.sh"
fi

# 2. App
echo "==> Building Netfang (Release)"
# Strip symbols: an unstripped binary contains the absolute source paths of the build machine.
set -- -project Netfang.xcodeproj -scheme Netfang -configuration Release -derivedDataPath "$DERIVED" ARCHS=arm64 \
  DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES STRIP_STYLE=all
if [ -n "${NETFANG_SIGN_IDENTITY:-}" ]; then
  set -- "$@" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$NETFANG_SIGN_IDENTITY" \
    DEVELOPMENT_TEAM="${NETFANG_TEAM_ID:-}" OTHER_CODE_SIGN_FLAGS="--timestamp"
fi
xcodebuild "$@" clean build | grep -E "error:|BUILD (SUCCEEDED|FAILED)|Embedded iperf3|note: Vendor" || true

APP="$DERIVED/Build/Products/Release/Netfang.app"
[ -d "$APP" ] || { echo "error: build failed" >&2; exit 1; }
[ -x "$APP/Contents/Helpers/iperf3" ] || { echo "error: iperf3 was not embedded" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

# Nothing from the build machine may end up in the release (user name, folder names).
if grep -rlaF "$HOME" "$APP" >/dev/null 2>&1; then
  echo "error: the app contains paths of this Mac ($HOME):" >&2
  grep -rlaF "$HOME" "$APP" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$BUILD/Netfang-$VERSION.dmg"

# 3. DMG
echo "==> Creating $DMG"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
ditto "$APP" "$STAGING/Netfang.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "Netfang $VERSION" -srcfolder "$STAGING" -fs APFS -format ULFO -ov "$DMG" >/dev/null
rm -rf "$STAGING"

# 4. Sign and notarize the DMG (only with a Developer ID)
if [ -n "${NETFANG_SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$NETFANG_SIGN_IDENTITY" "$DMG"
  if [ -n "${NETFANG_NOTARY_PROFILE:-}" ]; then
    echo "==> Notarizing (this may take a few minutes)"
    xcrun notarytool submit "$DMG" --keychain-profile "$NETFANG_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    spctl --assess --type open --context context:primary-signature -v "$DMG"
  else
    echo "note: NETFANG_NOTARY_PROFILE not set – the DMG is signed but not notarized."
  fi
else
  echo "note: signed ad hoc – Gatekeeper will block the app on other Macs (see README)."
fi

(cd "$BUILD" && shasum -a 256 "$(basename "$DMG")") | tee "$DMG.sha256"
echo "Done: $DMG"
