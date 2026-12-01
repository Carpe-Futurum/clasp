#!/bin/bash
# Builds Clasp.app. Usage: scripts/build-app.sh [--debug] [--universal] [--out DIR] [--install] [--run]
#   --debug      debug build (smoke-test hook, Web Inspector); default is release
#   --universal  Apple silicon and Intel; default is this Mac's architecture
#   --out DIR    where Clasp.app goes (default: build)
#   --install    copy to /Applications
#   --run        open the built app afterwards
# The page is the repository's own index.html, the same file the web version serves.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release OUT=build ARCHS=() INSTALL=0 RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG=debug ;;
    --universal) ARCHS=(--arch arm64 --arch x86_64) ;;
    --out) OUT="$2"; shift ;;
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

# Default: the first "Developer ID Application" identity in the keychain; override with CODESIGN_IDENTITY ("-" for ad hoc).
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: Carpe Futurum[^"]*\)".*/\1/p' | head -1)}"
IDENTITY="${IDENTITY:--}"

swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --product Clasp
BIN_DIR="$(swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)"

APP="$OUT/Clasp.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Clasp" "$APP/Contents/MacOS/Clasp"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp ../index.html "$APP/Contents/Resources/index.html"
# Resource bundles of the Swift packages (tokenizer defaults and the like).
for b in "$BIN_DIR"/*.bundle; do
  [ -e "$b" ] || continue
  cp -R "$b" "$APP/Contents/Resources/"
  rm -rf "$APP/Contents/Resources/$(basename "$b")/Contents/_CodeSignature"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Hardened runtime (needed for notarization) and a secure timestamp whenever there's a real identity.
if [ "$IDENTITY" = "-" ]; then
  codesign --force --sign - --entitlements Resources/Clasp.entitlements --identifier nl.carpefuturum.clasp "$APP"
else
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --entitlements Resources/Clasp.entitlements \
    --identifier nl.carpefuturum.clasp "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($CONFIG, $(lipo -archs "$APP/Contents/MacOS/Clasp"), signed: $IDENTITY)"

TARGET="$APP"
if [ "$INSTALL" = 1 ]; then
  pkill -x Clasp 2>/dev/null || true
  rm -rf /Applications/Clasp.app
  cp -R "$APP" /Applications/
  TARGET=/Applications/Clasp.app
  echo "Installed $TARGET"
fi
if [ "$RUN" = 1 ]; then open "$TARGET"; fi
