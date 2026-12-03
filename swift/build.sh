#!/bin/bash
# Build a universal Dictator.app (arm64 + x86_64) and a DMG installer.
#
# Output:
#   dist/Dictator.app          — universal .app bundle
#   dist/Dictator-0.1.0.dmg    — installer (drag to /Applications)
#
# Idempotent. Run on Apple Silicon — Swift toolchain cross-compiles to x86_64.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="0.1.0"
APP="dist/Dictator.app"
DMG="dist/Dictator-${VERSION}.dmg"
SIGNING_IDENTITY="${SIGNING_IDENTITY:-Apple Development}"
BUNDLE_ID="${BUNDLE_ID:-com.pavloskliar.dictator4.app}"
WORK_DIR="$(mktemp -d)"
WORK_APP="$WORK_DIR/Dictator.app"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "==> Resolving package deps"
swift package resolve

echo "==> Building arm64 (Apple Silicon)"
swift build -c release --arch arm64
ARM_BIN=".build/arm64-apple-macosx/release/Dictator"

echo "==> Building x86_64 (Intel)"
swift build -c release --arch x86_64
INTEL_BIN=".build/x86_64-apple-macosx/release/Dictator"

if [ ! -f "$ARM_BIN" ] || [ ! -f "$INTEL_BIN" ]; then
  echo "ERROR: per-arch binary missing"
  echo "  arm64:    $ARM_BIN $([ -f "$ARM_BIN" ] && echo "✓" || echo "✗")"
  echo "  x86_64:   $INTEL_BIN $([ -f "$INTEL_BIN" ] && echo "✓" || echo "✗")"
  exit 1
fi

echo "==> Merging into universal binary"
rm -rf dist
mkdir -p "$APP/Contents/MacOS"
lipo -create -output "$APP/Contents/MacOS/Dictator" "$ARM_BIN" "$INTEL_BIN"

echo "==> Verifying universal"
file "$APP/Contents/MacOS/Dictator"

echo "==> Assembling .app bundle"
cp Sources/Dictator/Info.plist "$APP/Contents/Info.plist"

echo "==> Copying menubar icons to Contents/Resources"
mkdir -p "$APP/Contents/Resources"
cp Resources/MenuBarIcon/MenuBarIcon.png       "$APP/Contents/Resources/MenuBarIcon.png"
cp Resources/MenuBarIcon/MenuBarIcon@2x.png    "$APP/Contents/Resources/MenuBarIcon@2x.png"
cp Resources/MenuBarIcon/MenuBarIcon@3x.png    "$APP/Contents/Resources/MenuBarIcon@3x.png"
cp Resources/MenuBarIcon/MenuBarIcon-NoMic.png    "$APP/Contents/Resources/MenuBarIcon-NoMic.png"
cp Resources/MenuBarIcon/MenuBarIcon-NoMic@2x.png "$APP/Contents/Resources/MenuBarIcon-NoMic@2x.png"
cp Resources/MenuBarIcon/MenuBarIcon-NoMic@3x.png "$APP/Contents/Resources/MenuBarIcon-NoMic@3x.png"

echo "==> Compiling AppIcon.icns from iconset"
iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Copying bundle out of iCloud before signing"
# iCloud can attach FinderInfo after xattr cleanup, even while codesign is
# running. Sign only a local temporary copy, then package/install from it.
cp -R "$APP" "$WORK_APP"

clean_bundle() {
  xattr -cr "$1"
  xattr -dr com.apple.FinderInfo "$1" 2>/dev/null || true
  xattr -dr com.apple.ResourceFork "$1" 2>/dev/null || true
  find "$1" -name ".DS_Store" -delete
  find "$1" -name "._*" -delete
}

echo "==> Stripping extended attributes + .DS_Store / ._*"
clean_bundle "$WORK_APP"

echo "==> Codesigning with Apple Development cert (stable TCC binding)"
# Sign with the user's Apple Development cert (Keychain identity). TCC binds
# to the certificate's designated requirement, not raw cdhash — so granted
# permissions (Accessibility / Microphone) survive
# rebuilds. With ad-hoc (`--sign -`) every rebuild forced a re-grant.
codesign --force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID" "$WORK_APP" 2>&1 | tail -2
codesign --verify --strict "$WORK_APP"

echo "==> Building DMG with drag-to-Applications layout"
STAGING="$WORK_DIR/dmg-staging"
mkdir -p "$STAGING"
cp -R "$WORK_APP" "$STAGING/Dictator.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create \
  -volname "Dictator ${VERSION}" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  "$DMG" >/dev/null
rm -rf "$STAGING"

INSTALLED="/Applications/Dictator.app"
if [ "${INSTALL:-1}" = "1" ]; then
  echo "==> Installing to $INSTALLED (xattr re-strip + re-sign in place)"
  # iCloud Drive prikrutivает com.apple.FinderInfo и прочие xattr к
  # bundle после copy — это инвалидирует подпись и macOS отказывается
  # принимать app в Accessibility вообще («No accessibility access» даже
  # при добавлении через «+»). Поэтому стрипаем + пересигняем уже в
  # /Applications/, не в источнике iCloud. См. Personal/Digital/Dictator.md
  # → раздел про xattr/invalid signature.
  pgrep -f "Dictator.app/Contents/MacOS/Dictator" | xargs -r kill 2>/dev/null || true
  sleep 0.3
  rm -rf "$INSTALLED"
  cp -R "$WORK_APP" "$INSTALLED"
  clean_bundle "$INSTALLED"
  codesign --force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID" "$INSTALLED" 2>&1 | tail -2
  if ! codesign --verify --strict "$INSTALLED" 2>/dev/null; then
    echo "ERROR: installed app failed codesign --verify --strict"
    codesign --verify --strict "$INSTALLED" 2>&1
    exit 1
  fi
  echo "==> Installed signature verified OK"
fi

echo
echo "Done."
echo "  Installed app:  $INSTALLED"
echo "  DMG:  $DMG ($(du -h "$DMG" | awk '{print $1}'))"
echo
echo "Install on a fresh Mac:"
echo "  open $DMG    # mount the disk image"
echo "  drag Dictator.app → Applications"
echo "  open /Applications/Dictator.app"
