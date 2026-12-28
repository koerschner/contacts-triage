#!/bin/bash
# Builds "Contacts Triage.app" (universal) and "Contacts Triage.dmg" in mac/build/.
#   ./build.sh                       ad-hoc signed, for local testing only
#   DEVELOPER_ID="Developer ID Application: Nathaniel Koerschner (8R3TAM7H32)" \
#   NOTARY_KEY=AuthKey_XXXX.p8 NOTARY_KEY_ID=XXXX NOTARY_ISSUER=<uuid> ./build.sh
#                                    hardened runtime + timestamp, notarizes and staples the app and the DMG
set -euo pipefail
cd "$(dirname "$0")"
V=$(sed -n "s/^__version__ = '\(.*\)'/\1/p" ../triage.py)
B=build; APP="$B/Contacts Triage.app"; DMG="$B/Contacts-Triage-$V.dmg"
rm -rf "$B"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for a in arm64 x86_64; do swiftc -O -target $a-apple-macos13 main.swift -o "$B/$a"; done
lipo -create "$B/arm64" "$B/x86_64" -output "$APP/Contents/MacOS/ContactsTriage"; rm "$B/arm64" "$B/x86_64"
sed "s/VERSION/$V/g" Info.plist > "$APP/Contents/Info.plist"
cp ../index.html AppIcon.icns "$APP/Contents/Resources/"

ID=${DEVELOPER_ID:--}
sign() { if [ "$ID" = - ]; then codesign --force -s - "$@"; else codesign --force --timestamp -s "$ID" "$@"; fi; }
sign --options runtime --entitlements entitlements.plist "$APP"
codesign --verify --strict --verbose=2 "$APP"

notarize() {
  xcrun notarytool submit "$1" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait --timeout 30m
}
if [ "$ID" != - ]; then
  ditto -c -k --keepParent "$APP" "$B/app.zip"; notarize "$B/app.zip"; rm "$B/app.zip"
  xcrun stapler staple "$APP"
fi

S="$B/dmg"; mkdir "$S"; cp -R "$APP" "$S/"; ln -s /Applications "$S/Applications"
hdiutil create -quiet -volname "Contacts Triage" -srcfolder "$S" -fs HFS+ -format UDZO "$DMG"; rm -rf "$S"
sign "$DMG"
if [ "$ID" != - ]; then
  notarize "$DMG"; xcrun stapler staple "$DMG"
  spctl -a -vv -t open --context context:primary-signature "$DMG"
  spctl -a -vv -t exec "$APP"
fi
echo "$DMG"
