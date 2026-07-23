#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
APP_NAME="ynotch"
BUILD_DIR=".build/release"
STAGE_DIR=".build/app-stage"
APP_PATH="$STAGE_DIR/$APP_NAME.app"
DMG_DIR="dist"
DMG_PATH="$DMG_DIR/${APP_NAME}_${VERSION}_aarch64.dmg"

swift build -c release

rm -rf "$STAGE_DIR"
mkdir -p "$APP_PATH/Contents/MacOS"
cp "$BUILD_DIR/$APP_NAME" "$APP_PATH/Contents/MacOS/$APP_NAME"
cp Info.plist "$APP_PATH/Contents/Info.plist"

codesign --force --deep --sign - --entitlements "NotchShelf.entitlements" "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"

mkdir -p "$DMG_DIR"
rm -f "$DMG_PATH"

STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT
cp -R "$APP_PATH" "$STAGING/$APP_NAME.app"
ln -s /Applications "$STAGING/Applications"

TMP_DMG=$(mktemp -u).dmg
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -fs HFS+ -fsargs "-c c=64,a=16,e=16" -format UDRW -size 100m "$TMP_DMG"

MOUNT_DIR=$(hdiutil attach "$TMP_DMG" -readwrite -noverify -noautoopen | tail -1 | awk -F'\t' '{print $NF}')

osascript <<OSA
tell application "Finder"
  tell disk "$APP_NAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 720, 420}
    set theViewOptions to the icon view options of container window
    set arrangement of theViewOptions to not arranged
    set icon size of theViewOptions to 96
    set position of item "$APP_NAME.app" of container window to {130, 150}
    set position of item "Applications" of container window to {390, 150}
    close
    open
    update without registering applications
    delay 1
  end tell
end tell
OSA

hdiutil detach "$MOUNT_DIR" 2>&1 || hdiutil detach "$MOUNT_DIR" -force
hdiutil convert "$TMP_DMG" -format UDZO -ov -o "$DMG_PATH"
rm -f "$TMP_DMG"

echo "Built and signed: $DMG_PATH"
