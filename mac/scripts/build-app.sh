#!/bin/bash
# Builds Clasp.app. Usage: scripts/build-app.sh [--debug] [--universal] [--mas] [--sandbox|--no-sandbox] [--out DIR] [--install] [--run]
#   --debug       debug build (smoke-test hook, Web Inspector); default is release
#   --universal   Apple silicon and Intel; default is this Mac's architecture
#   --mas         for the Mac App Store: Apple Distribution identity, embedded provisioning profile
#                 (MAS_PROFILE, default Resources/Clasp_Mac_App_Store.provisionprofile), App Store entitlements
#   --sandbox     App Sandbox on (the default for release builds, always on with --mas)
#   --no-sandbox  App Sandbox off (the default for debug builds: smoke.sh keeps its data in a temporary folder)
#   --out DIR     where Clasp.app goes (default: build)
#   --install     copy to /Applications
#   --run         open the built app afterwards
# The page is the repository's own index.html, the same file the web version serves.
# CLASP_BUNDLE_ID gives the app another bundle id, so a test build gets its own sandbox container and
# preferences and never touches those of the real app.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release OUT=build ARCHS=() INSTALL=0 RUN=0 MAS=0 SANDBOX=
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG=debug ;;
    --mas) MAS=1 ;;
    --sandbox) SANDBOX=1 ;;
    --no-sandbox) SANDBOX=0 ;;
    --universal) ARCHS=(--arch arm64 --arch x86_64) ;;
    --out) OUT="$2"; shift ;;
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

[ -n "$SANDBOX" ] || { [ "$CONFIG" = release ] && SANDBOX=1 || SANDBOX=0; }
[ "$MAS" = 1 ] && SANDBOX=1
BUNDLE_ID="${CLASP_BUNDLE_ID:-nl.carpefuturum.clasp}"
TEAM=HXJ8R9W7P6

# Default: the first "Developer ID Application" identity in the keychain (with --mas: "Apple Distribution");
# override with CODESIGN_IDENTITY ("-" for ad hoc).
KIND="Developer ID Application"
[ "$MAS" = 1 ] && KIND="Apple Distribution"
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n "s/.*\"\($KIND: Carpe Futurum[^\"]*\)\".*/\1/p" | head -1)}"
IDENTITY="${IDENTITY:--}"
if [ "$MAS" = 1 ]; then
  PROFILE="${MAS_PROFILE:-Resources/Clasp_Mac_App_Store.provisionprofile}"
  [ -f "$PROFILE" ] || { echo "No provisioning profile at $PROFILE (set MAS_PROFILE)." >&2; exit 1; }
  [ "$IDENTITY" != "-" ] || { echo "No Apple Distribution identity in the keychain." >&2; exit 1; }
fi

swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --product Clasp
BIN_DIR="$(swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)"

APP="$OUT/Clasp.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Clasp" "$APP/Contents/MacOS/Clasp"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/PrivacyInfo.xcprivacy "$APP/Contents/Resources/PrivacyInfo.xcprivacy"
[ "$BUNDLE_ID" = nl.carpefuturum.clasp ] || /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
cp ../index.html "$APP/Contents/Resources/index.html"
# Resource bundles of the Swift packages (tokenizer defaults and the like).
for b in "$BIN_DIR"/*.bundle; do
  [ -e "$b" ] || continue
  cp -R "$b" "$APP/Contents/Resources/"
  rm -rf "$APP/Contents/Resources/$(basename "$b")/Contents/_CodeSignature"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Entitlements: the sandboxed set (Clasp.entitlements), or only the microphone for an unsandboxed debug build.
# The App Store build adds the application and team identifiers its provisioning profile grants.
ENT="$(mktemp -t clasp-entitlements)"
trap 'rm -f "$ENT"' EXIT
if [ "$SANDBOX" = 1 ]; then
  cp Resources/Clasp.entitlements "$ENT"
else
  cat > "$ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/></dict></plist>
PLIST
fi
if [ "$MAS" = 1 ]; then
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM.$BUNDLE_ID" \
    -c "Add :com.apple.developer.team-identifier string $TEAM" "$ENT"
  cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  # What App Store Connect expects of a build: the SDK and Xcode it came from.
  SDK_VER="$(xcrun --sdk macosx --show-sdk-version)" SDK_BUILD="$(xcrun --sdk macosx --show-sdk-build-version)"
  XC_VER="$(xcodebuild -version | awk '/^Xcode/{print $2}')" XC_BUILD="$(xcodebuild -version | awk '/^Build version/{print $3}')"
  XC_NUM="$(printf '%s' "$XC_VER" | awk -F. '{printf "%02d%d%d", $1, $2, $3}')"
  for kv in "BuildMachineOSBuild string $(sw_vers -buildVersion)" "DTCompiler string com.apple.compilers.llvm.clang.1_0" \
            "DTPlatformName string macosx" "DTPlatformVersion string $SDK_VER" "DTPlatformBuild string $SDK_BUILD" \
            "DTSDKName string macosx$SDK_VER" "DTSDKBuild string $SDK_BUILD" "DTXcode string $XC_NUM" "DTXcodeBuild string $XC_BUILD" \
            "CFBundleSupportedPlatforms array"; do
    /usr/libexec/PlistBuddy -c "Add :${kv}" "$APP/Contents/Info.plist"
  done
  /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string MacOSX" "$APP/Contents/Info.plist"
fi

# Hardened runtime and a secure timestamp whenever there's a real identity (needed for notarization;
# harmless for the App Store).
if [ "$IDENTITY" = "-" ]; then
  codesign --force --sign - --entitlements "$ENT" --identifier "$BUNDLE_ID" "$APP"
else
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --entitlements "$ENT" --identifier "$BUNDLE_ID" "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($CONFIG, $(lipo -archs "$APP/Contents/MacOS/Clasp"), sandbox: $SANDBOX, $BUNDLE_ID, signed: $IDENTITY)"

TARGET="$APP"
if [ "$INSTALL" = 1 ]; then
  pkill -x Clasp 2>/dev/null || true
  rm -rf /Applications/Clasp.app
  cp -R "$APP" /Applications/
  TARGET=/Applications/Clasp.app
  echo "Installed $TARGET"
fi
if [ "$RUN" = 1 ]; then open "$TARGET"; fi
