#!/usr/bin/env bash
# Release OpenOats Extras:  scripts/release.sh 1.2.0
# Sets the version in Info.plist (committed and pushed), builds and notarizes, attaches dist/OpenOats-Extras.zip to
# GitHub release v<version>, then points the Sparkle feed (appcast.xml on the gh-pages branch) at it.
# Signs with the EdDSA key in ~/.config/openoats-extras/sparkle_ed25519 (or SPARKLE_KEY_FILE); a copy is in the repo
# secret SPARKLE_EDDSA_KEY. NOTES sets the release notes.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: scripts/release.sh <version>, e.g. 1.2.0}"
die() { echo "$1" >&2; exit 1; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the version looks like 1.2.0"
KEY="${SPARKLE_KEY_FILE:-$HOME/.config/openoats-extras/sparkle_ed25519}"
[[ -f "$KEY" ]] || die "no Sparkle key at $KEY"
[[ "$(git branch --show-current)" == main ]] && git diff --quiet HEAD || die "release from main with no uncommitted changes"
! gh release view "v$VERSION" >/dev/null 2>&1 || die "v$VERSION is already released"

# Sparkle compares CFBundleVersion, so both version keys carry the release number.
sed -i '' -E "s#(<key>CFBundle(ShortVersionString|Version)</key><string>)[^<]*#\1$VERSION#" Info.plist
if ! git diff --quiet Info.plist; then
  git add Info.plist
  git commit -q -m "Release $VERSION"
fi
git push -q origin main

SKIP_INSTALL=1 ./build.sh
ZIP=dist/OpenOats-Extras.zip
rm -f "$ZIP"
ditto -c -k --keepParent "dist/OpenOats Extras.app" "$ZIP"
SIGNATURE=$(.build/artifacts/sparkle/Sparkle/bin/sign_update --ed-key-file "$KEY" "$ZIP")  # sparkle:edSignature="…" length="…"
MIN_MACOS=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)

gh release create "v$VERSION" "$ZIP" --target main --title "OpenOats Extras $VERSION" --notes "${NOTES:-OpenOats Extras $VERSION}"

PAGES=$(mktemp -d)
trap 'rm -rf "$PAGES"' EXIT
REMOTE=$(git remote get-url origin)
if git ls-remote --exit-code --heads origin gh-pages >/dev/null; then
  git clone -q --depth 1 --branch gh-pages "$REMOTE" "$PAGES"
else
  git -C "$PAGES" init -q -b gh-pages
  git -C "$PAGES" remote add origin "$REMOTE"
fi
cat > "$PAGES/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>OpenOats Extras</title>
    <item>
      <title>Version $VERSION</title>
      <link>https://github.com/yazinsai/openoats-extras/releases/tag/v$VERSION</link>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_MACOS</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/yazinsai/openoats-extras/releases/download/v$VERSION/OpenOats-Extras.zip" $SIGNATURE type="application/octet-stream"/>
    </item>
  </channel>
</rss>
EOF
git -C "$PAGES" add appcast.xml
git -C "$PAGES" commit -q -m "Appcast for $VERSION"
git -C "$PAGES" push -q origin gh-pages
echo "Released https://github.com/yazinsai/openoats-extras/releases/tag/v$VERSION"
