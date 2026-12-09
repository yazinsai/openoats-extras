#!/usr/bin/env bash
# Build, sign, notarize and install OpenOats Extras.
#   ./build.sh                 -> "dist/OpenOats Extras.app", installed to /Applications
#   SKIP_NOTARIZE=1 ./build.sh
# Reads .env: APPLE_API_KEY_ID, APPLE_API_ISSUER, APPLE_API_KEY_PATH (App Store Connect API key).
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f .env ]]; then set -a; source .env; set +a; fi

SIGN_ID="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)}"
[[ -n "$SIGN_ID" ]] || { echo "no Developer ID Application identity in the keychain" >&2; exit 1; }

swift build -c release
APP="dist/OpenOats Extras.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp .build/release/OpenOatsExtras "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
cp assets/AppIcon.icns "$APP/Contents/Resources/"
FW="$APP/Contents/Frameworks/Sparkle.framework"
ditto .build/release/Sparkle.framework "$FW"
# Inside out, as Sparkle's docs sign it: its helpers, then the framework, then the app.
sign() { codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$@"; }
sign "$FW/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
sign "$FW/Versions/B/Autoupdate"
sign "$FW/Versions/B/Updater.app"
sign "$FW"
sign "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

if [[ "${SKIP_NOTARIZE:-0}" != "1" ]]; then
  KEY="${APPLE_API_KEY_PATH/#\~/$HOME}"
  [[ -d "$KEY" ]] && KEY="$KEY/AuthKey_${APPLE_API_KEY_ID}.p8"
  ZIP=dist/OpenOatsExtras-notarize.zip
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --key "$KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
  rm -f "$ZIP"
fi

if [[ "${SKIP_INSTALL:-0}" != "1" ]]; then
  pkill -x OpenOatsExtras 2>/dev/null || true
  pkill -x MeetingShots 2>/dev/null || true  # the app's old name
  rm -rf "/Applications/OpenOats Extras.app" /Applications/MeetingShots.app
  ditto "$APP" "/Applications/OpenOats Extras.app"
  echo "Installed /Applications/OpenOats Extras.app"
fi
