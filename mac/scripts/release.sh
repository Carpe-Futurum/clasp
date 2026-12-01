#!/bin/bash
# Builds a downloadable Clasp: Developer ID signed, notarized, stapled, in a DMG in ./dist.
# Usage: scripts/release.sh [--skip-notarize] [--universal]
#
# Notarization credentials, one of:
#   NOTARY_PROFILE=<name>   a profile saved with `xcrun notarytool store-credentials <name>`
#   NOTARY_KEY=<AuthKey.p8> NOTARY_KEY_ID=<id> [NOTARY_ISSUER=<uuid>]   an App Store Connect API key
#   ~/.appstoreconnect/carpestudia.env (ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID), read when neither is set
set -euo pipefail
cd "$(dirname "$0")/.."

SKIP=0 BUILD_ARGS=()
for a in "$@"; do
  case "$a" in
    --skip-notarize) SKIP=1 ;;
    --universal) BUILD_ARGS+=(--universal) ;;
    *) echo "unknown option $a" >&2; exit 1 ;;
  esac
done

IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: Carpe Futurum[^"]*\)".*/\1/p' | head -1)}"
[ -n "$IDENTITY" ] || { echo "No Developer ID Application identity in the keychain (set CODESIGN_IDENTITY)." >&2; exit 1; }
export CODESIGN_IDENTITY="$IDENTITY"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
APP=dist/Clasp.app
DMG="dist/Clasp-$VERSION.dmg"

rm -rf dist
scripts/build-app.sh --out dist ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}
codesign --verify --strict --verbose=2 "$APP"

make_dmg() {
  local stage
  stage="$(mktemp -d)"
  cp -R "$APP" "$stage/"
  ln -s /Applications "$stage/Applications"
  rm -f "$DMG"
  hdiutil create -volname "Clasp" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
  rm -rf "$stage"
  codesign --force --sign "$IDENTITY" --timestamp "$DMG"
}

if [ "$SKIP" = 1 ]; then
  make_dmg
  echo "Built $DMG (signed: $IDENTITY, NOT notarized: Gatekeeper will block it on other Macs)"
  exit 0
fi

if [ -n "${NOTARY_PROFILE:-}" ]; then
  AUTH=(--keychain-profile "$NOTARY_PROFILE")
else
  if [ -z "${NOTARY_KEY:-}" ] && [ -f "$HOME/.appstoreconnect/carpestudia.env" ]; then
    # shellcheck disable=SC1091
    source "$HOME/.appstoreconnect/carpestudia.env"
    NOTARY_KEY="${ASC_KEY_PATH/#\~/$HOME}" NOTARY_KEY_ID="$ASC_KEY_ID" NOTARY_ISSUER="$ASC_ISSUER_ID"
  fi
  [ -n "${NOTARY_KEY:-}" ] && [ -n "${NOTARY_KEY_ID:-}" ] || { echo "Set NOTARY_PROFILE, or NOTARY_KEY and NOTARY_KEY_ID (see the top of this script)." >&2; exit 1; }
  AUTH=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID")
  [ -n "${NOTARY_ISSUER:-}" ] && AUTH+=(--issuer "$NOTARY_ISSUER")
fi

# 1. The app itself, so its ticket is stapled and it opens offline once copied out of the DMG.
ZIP="dist/Clasp-$VERSION-notarize.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" "${AUTH[@]}" --wait
rm "$ZIP"
xcrun stapler staple "$APP"

# 2. The DMG around it.
make_dmg
xcrun notarytool submit "$DMG" "${AUTH[@]}" --wait
xcrun stapler staple "$DMG"

spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
shasum -a 256 "$DMG"
echo "Built $DMG (signed: $IDENTITY, notarized and stapled)"
