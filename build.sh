#!/usr/bin/env bash
# Build, sign, notarize and install MeetingShots.
#   ./build.sh                 -> dist/MeetingShots.app, installed to /Applications
#   SKIP_NOTARIZE=1 ./build.sh
# Reads .env: APPLE_API_KEY_ID, APPLE_API_ISSUER, APPLE_API_KEY_PATH (App Store Connect API key).
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f .env ]]; then set -a; source .env; set +a; fi

SIGN_ID="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)}"
[[ -n "$SIGN_ID" ]] || { echo "no Developer ID Application identity in the keychain" >&2; exit 1; }

swift build -c release
APP=dist/MeetingShots.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/release/MeetingShots "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
codesign --verify --strict --verbose=2 "$APP"

if [[ "${SKIP_NOTARIZE:-0}" != "1" ]]; then
  KEY="${APPLE_API_KEY_PATH/#\~/$HOME}"
  [[ -d "$KEY" ]] && KEY="$KEY/AuthKey_${APPLE_API_KEY_ID}.p8"
  ZIP=dist/MeetingShots-notarize.zip
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --key "$KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
  rm -f "$ZIP"
fi

if [[ "${SKIP_INSTALL:-0}" != "1" ]]; then
  pkill -x MeetingShots 2>/dev/null || true
  rm -rf /Applications/MeetingShots.app
  ditto "$APP" /Applications/MeetingShots.app
  echo "Installed /Applications/MeetingShots.app"
fi
