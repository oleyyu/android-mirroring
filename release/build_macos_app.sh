#!/usr/bin/env bash
# Build "Android Mirroring.app" for local use (it links the Homebrew libraries,
# so it is not redistributable). adb is found in the PATH or in Homebrew.
#
# The server must have been built already, or its path passed as SERVER.
#
# Syntax: release/build_macos_app.sh [BUILDDIR]
set -e
cd "$(dirname "${BASH_SOURCE[0]}")/.."

BUILDDIR="${1:-build-mirror}"
SERVER="${SERVER:-build/server/scrcpy-server}"
APP="dist/Android Mirroring.app"
# The version of the application, not the one of scrcpy (in meson.build)
VERSION=$(cat release/macos_app/VERSION)

if [[ ! -f "$SERVER" ]]
then
    echo "Server not found: $SERVER" >&2
    exit 1
fi

if [[ ! -d "$BUILDDIR" ]]
then
    meson setup "$BUILDDIR" --buildtype=release -Dcompile_server=false
fi
ninja -C "$BUILDDIR" app/scrcpy app/awdl-helper

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILDDIR/app/scrcpy" "$BUILDDIR/app/awdl-helper" "$APP/Contents/MacOS/"
mkdir -p "$APP/Contents/Library/LaunchDaemons"
cp release/macos_app/local.scrcpy.mirroring.awdl.plist "$APP/Contents/Library/LaunchDaemons/"
cp "$SERVER" "$APP/Contents/Resources/scrcpy-server"
cp app/data/scrcpy.png app/data/disconnected.png "$APP/Contents/Resources/"
cp LICENSE-MIT LICENSE-APACHE NOTICE.md "$APP/Contents/Resources/"
sed "s/@VERSION@/$VERSION/" release/macos_app/Info.plist > "$APP/Contents/Info.plist"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
swift release/macos_app/make_icon.swift "$TMP/icon.png"
mkdir "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512
do
    sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x$s.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x$s@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

# With a stable identity, the application can still read the passwords it saved in
# the Keychain (for Touch ID) after an update. Without any, use an ad-hoc signature.
if [[ -z "$SIGN_IDENTITY" ]]
then
    SIGN_IDENTITY=$(security find-identity -v -p codesigning \
        | awk '/Developer ID Application|Apple Development/ {print $2; exit}')
fi
# The helper runs as root, and only accepts an application signed by the same team
# (so it is not available with an ad-hoc signature)
codesign --force --timestamp=none --options runtime \
    --identifier local.scrcpy.mirroring.awdl --sign "${SIGN_IDENTITY:--}" \
    "$APP/Contents/MacOS/awdl-helper"
codesign --force --timestamp=none --sign "${SIGN_IDENTITY:--}" "$APP"
echo "Built: $PWD/$APP"
