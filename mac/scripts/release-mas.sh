#!/bin/bash
# Builds Clasp for the Mac App Store: universal, sandboxed, signed with Apple Distribution and the
# Mac App Store provisioning profile, packaged as a signed .pkg in ./dist-mas, then checked with
# App Store Connect. --upload also sends it to App Store Connect (TestFlight / the version page).
# Usage: scripts/release-mas.sh [--upload]
#
# Needs in the keychain: "Apple Distribution: Carpe Futurum BV" and
# "3rd Party Mac Developer Installer: Carpe Futurum BV". Profile: MAS_PROFILE, default
# Resources/Clasp_Mac_App_Store.provisionprofile (git-ignored; download it with scripts/mas-profile.sh).
# App Store Connect API key: ASC_KEY_ID, ASC_ISSUER_ID and AuthKey_<id>.p8 in ~/.appstoreconnect/private_keys,
# read from ~/.appstoreconnect/carpestudia.env when not set.
set -euo pipefail
cd "$(dirname "$0")/.."

UPLOAD=0
for a in "$@"; do
  case "$a" in
    --upload) UPLOAD=1 ;;
    *) echo "unknown option $a" >&2; exit 1 ;;
  esac
done

INSTALLER="$(security find-identity -v | sed -n 's/.*"\(3rd Party Mac Developer Installer: Carpe Futurum[^"]*\)".*/\1/p' | head -1)"
[ -n "$INSTALLER" ] || { echo "No 3rd Party Mac Developer Installer identity in the keychain." >&2; exit 1; }

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Resources/Info.plist)
OUT=dist-mas
PKG="$OUT/Clasp-$VERSION-$BUILD.pkg"

rm -rf "$OUT"
scripts/build-app.sh --mas --universal --out "$OUT"
codesign --verify --strict --verbose=2 "$OUT/Clasp.app"
codesign -d --entitlements - "$OUT/Clasp.app" 2>/dev/null | grep -q com.apple.security.app-sandbox \
  || { echo "The app is not sandboxed." >&2; exit 1; }

productbuild --component "$OUT/Clasp.app" /Applications --sign "$INSTALLER" "$PKG"
pkgutil --check-signature "$PKG" | head -3

if [ -z "${ASC_KEY_ID:-}" ] && [ -f "$HOME/.appstoreconnect/carpestudia.env" ]; then
  # shellcheck disable=SC1091
  source "$HOME/.appstoreconnect/carpestudia.env"
fi
[ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] || { echo "Set ASC_KEY_ID and ASC_ISSUER_ID (see the top of this script)." >&2; exit 1; }
# altool looks for AuthKey_<id>.p8 in ~/.appstoreconnect/private_keys.
AUTH=(--api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID")

xcrun altool --validate-app -f "$PKG" -t macos "${AUTH[@]}"
if [ "$UPLOAD" = 1 ]; then
  xcrun altool --upload-package "$PKG" -t macos "${AUTH[@]}" --apple-id "${ASC_APP_ID:?Set ASC_APP_ID to the Apple ID of the app in App Store Connect}" \
    --bundle-id nl.carpefuturum.clasp --bundle-short-version-string "$VERSION" --bundle-version "$BUILD"
  echo "Uploaded $PKG: it shows under TestFlight in App Store Connect once processed."
else
  echo "Built and validated $PKG (not uploaded; --upload sends it)."
fi
