#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Cloudglide"
BUILD_CONFIG="${1:-release}"
# The committed release version. Override both values to build a release candidate from a clean checkout.
VERSION="${CLOUDGLIDE_VERSION:-0.7.0}"
BUILD_NUMBER="${CLOUDGLIDE_BUILD_NUMBER:-10}"
if [[ ! "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?$ ]]; then
  echo "Error: CLOUDGLIDE_VERSION must be MAJOR.MINOR.PATCH with an optional SemVer pre-release, such as 0.7.0-rc.1." >&2
  exit 2
fi
if [[ "${VERSION%%-*}" =~ [0-9]{10} ]]; then
  echo "Error: MAJOR, MINOR and PATCH must have at most nine digits so that installed copies can read them." >&2
  exit 2
fi
if [[ ! "$BUILD_NUMBER" =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo "Error: CLOUDGLIDE_BUILD_NUMBER must be a positive integer of at most nine digits." >&2
  exit 2
fi
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"

# Detect any prior stable (non-ad-hoc) signing authority before replacing the bundle so rebuilds
# do not silently downgrade to ad-hoc and invalidate macOS TCC permissions.
PREV_AUTHORITY=""
for EXISTING_BUNDLE in "$APP_BUNDLE" "/Applications/${APP_NAME}.app"; do
  if [[ -d "$EXISTING_BUNDLE" ]]; then
    CODESIGN_INFO="$(codesign -dvv "$EXISTING_BUNDLE" 2>&1 || true)"
    if ! grep -q '^Signature=adhoc$' <<<"$CODESIGN_INFO"; then
      PREV_AUTHORITY="$(awk -F= '/^Authority=/ {print $2; exit}' <<<"$CODESIGN_INFO")"
      if [[ -n "$PREV_AUTHORITY" ]]; then
        break
      fi
    fi
  fi
done

SIGN_IDENTITY="${CLOUDGLIDE_SIGN_IDENTITY:-}"
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(awk -F'"' '/Developer ID Application:/ {print $2; exit}' <<<"$IDENTITIES")"
fi
if [[ -z "$SIGN_IDENTITY" && -n "$PREV_AUTHORITY" ]]; then
  if grep -Fq "\"$PREV_AUTHORITY\"" <<<"$IDENTITIES"; then
    SIGN_IDENTITY="$PREV_AUTHORITY"
  fi
fi
if [[ -z "$SIGN_IDENTITY" && -n "$PREV_AUTHORITY" && "${CLOUDGLIDE_ALLOW_ADHOC:-0}" != "1" ]]; then
  echo "Error: existing bundle uses stable signature '$PREV_AUTHORITY', but no stable signing identity is available." >&2
  echo "Refusing to fall back to ad-hoc signing so macOS permissions are preserved. Set CLOUDGLIDE_SIGN_IDENTITY or CLOUDGLIDE_ALLOW_ADHOC=1 to override." >&2
  exit 1
fi

echo "Building Cloudglide ($BUILD_CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$BUILD_CONFIG"

BIN_PATH="$ROOT_DIR/.build/${BUILD_CONFIG}/cloudglide"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$(swift build -c "$BUILD_CONFIG" --show-bin-path)/cloudglide"
fi

# Keep the previous verified app intact if the timestamp service is unavailable.
FINAL_BUNDLE="$APP_BUNDLE"
mkdir -p "$DIST_DIR"
STAGING="$(mktemp -d "$DIST_DIR/.cloudglide-build.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
APP_BUNDLE="$STAGING/$APP_NAME.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Cloudglide"
chmod +x "$APP_BUNDLE/Contents/MacOS/Cloudglide"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
cp -RX "$(dirname "$BIN_PATH")/CTranscribe.framework" "$APP_BUNDLE/Contents/Frameworks/"
# SwiftPM stores binary artifacts under the root package identity, which it derives from the
# checkout directory name rather than the package name.
PACKAGE_IDENTITY="$(swift package show-dependencies --format json | plutil -extract identity raw -o - -)"
XCFRAMEWORK_DIR="$ROOT_DIR/.build/artifacts/$PACKAGE_IDENTITY/CTranscribe/TranscribeCpp.xcframework"
if [[ ! -d "$XCFRAMEWORK_DIR" ]]; then
  echo "Error: TranscribeCpp.xcframework not found at $XCFRAMEWORK_DIR." >&2
  exit 1
fi
cp -X "$XCFRAMEWORK_DIR"/LICENSE* "$APP_BUNDLE/Contents/Resources/"

if [[ -f "$ROOT_DIR/assets/icon.svg" ]]; then
  bash scripts/icon.sh "$APP_BUNDLE/Contents/Resources/Cloudglide.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Cloudglide</string>
  <key>CFBundleExecutable</key>
  <string>Cloudglide</string>
  <key>CFBundleIdentifier</key>
  <string>dev.cloudglide.desktop</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleIconFile</key>
  <string>Cloudglide.icns</string>
  <key>CFBundleName</key>
  <string>Cloudglide</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>CloudglideBuildConfiguration</key>
  <string>$BUILD_CONFIG</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Cloudglide uses your microphone so you can speak naturally to your Mac assistant.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Cloudglide views your screen to understand context and verify desktop actions.</string>
  <key>NSAccessibilityUsageDescription</key>
  <string>Cloudglide uses Accessibility to inspect UI controls and perform mouse and keyboard actions when you ask.</string>
</dict>
</plist>
PLIST

# Sign with the resolved stable signing identity when available so macOS preserves
# Screen Recording / Accessibility / Microphone permissions across rebuilds and passes
# Apple notarization (which requires secure timestamps + hardened runtime on every binary).
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Signing with identity: $SIGN_IDENTITY"
  codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Frameworks/CTranscribe.framework"
  codesign --force --deep --timestamp --options runtime --entitlements "$ROOT_DIR/scripts/Cloudglide.entitlements" --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "No stable signing identity found; using ad-hoc signature"
  codesign --force --timestamp=none --sign - "$APP_BUNDLE/Contents/Frameworks/CTranscribe.framework"
  codesign --force --deep --entitlements "$ROOT_DIR/scripts/Cloudglide.entitlements" --sign - "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"

if [[ -e "$FINAL_BUNDLE" ]]; then
  mv "$FINAL_BUNDLE" "$STAGING/previous.app"
fi
if ! mv "$APP_BUNDLE" "$FINAL_BUNDLE"; then
  if [[ -d "$STAGING/previous.app" ]]; then
    trap - EXIT
    mv "$STAGING/previous.app" "$FINAL_BUNDLE"
  fi
  exit 1
fi
APP_BUNDLE="$FINAL_BUNDLE"
echo "Built standalone app bundle: $APP_BUNDLE"
echo "Launch with: open \"$APP_BUNDLE\""
