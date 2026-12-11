#!/bin/zsh
# Builds Voiceover.app and wraps it in a drag-to-Applications DMG.
#   app/package.sh
# Writes build/Voiceover-<version>.dmg and build/install.sh (curl installer pinned to the DMG's sha256).
# Env: RELEASE_URL: where the DMG will be downloadable (baked into install.sh).
#      SIGN_IDENTITY / NOTARY_PROFILE: see build.sh; with a Developer ID + notary profile the DMG is notarized.
set -euo pipefail

HERE="${0:A:h}"
"$HERE/build.sh"

BUILD="$HERE/build"
VERSION="$(defaults read "$BUILD/Voiceover.app/Contents/Info" CFBundleShortVersionString)"
DMG="$BUILD/Voiceover-$VERSION.dmg"
STAGE="$BUILD/dmg"

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto "$BUILD/Voiceover.app" "$STAGE/Voiceover.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Voiceover $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG" >/dev/null
rm -rf "$STAGE"

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  codesign --force --keychain "${VOICEOVER_SIGNING_DIR:-$HOME/.config/voiceover-signing}/signing.keychain-db" \
    --sign "$("$HERE/signing.sh")" "$DMG"
elif [[ "$SIGN_IDENTITY" != "-" ]]; then
  codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"
fi
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"
URL="${RELEASE_URL:-https://example.com/Voiceover-$VERSION.dmg}"
sed -e "s|@URL@|$URL|" -e "s|@SHA256@|$SHA|" -e "s|@VERSION@|$VERSION|" "$HERE/install.sh.in" > "$BUILD/install.sh"
chmod +x "$BUILD/install.sh"
echo "packaged $DMG ($(du -h "$DMG" | cut -f1)), sha256 $SHA"
echo "installer $BUILD/install.sh -> $URL"
[[ -n "${RELEASE_URL:-}" ]] || echo "set RELEASE_URL to the DMG's public URL before sharing install.sh"
