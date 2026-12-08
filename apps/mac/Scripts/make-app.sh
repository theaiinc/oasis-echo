#!/usr/bin/env bash
# Bundle the SwiftPM executable into a .app so launchctl/Finder treat
# it as a proper app (Info.plist, LSUIElement, mic permissions prompt).
#
# Usage:
#   ./Scripts/make-app.sh                          (release build, ad-hoc signed)
#   ./Scripts/make-app.sh debug                    (debug build, ad-hoc signed)
#
# Preserves the .app bundle across rebuilds (no rm -rf) so the file-system
# identity stays the same. Only updates the binary + Info.plist in place.
#
# Environment overrides (used by .github/workflows/mac-release.yml):
#   OASIS_VERSION         CFBundleShortVersionString (e.g. "0.2.0")
#   OASIS_BUILD_NUMBER    CFBundleVersion (e.g. CI run number)
#   OASIS_CODESIGN_IDENTITY
#     Set to a Developer ID Application cert to enable Hardened Runtime
#     + entitlements + timestamp for notarization. Unset or "-" → ad-hoc.

set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
if [[ "$CONFIG" == "release" ]]; then
  swift build -c release
  BIN=".build/release/OasisEcho"
else
  swift build
  BIN=".build/debug/OasisEcho"
fi

APP="OasisEcho.app"

# Create bundle structure if first run; otherwise just update in place
# so the file-system identity (inode, path) is preserved.
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/OasisEcho"
cp Info.plist "$APP/Contents/Info.plist"
"/usr/libexec/PlistBuddy" -c "Add :OasisEchoServerRepoRoot string $(pwd)" "$APP/Contents/Info.plist"

# SwiftPM places processed target resources in a generated bundle next to
# the executable -- one per target that has resources, which includes not
# just this executable's own target but any dependency's too (e.g.
# KeyboardShortcuts). Embed all of them so every target's Bundle.module
# call resolves when launched from Finder/open, instead of hardcoding just
# this app's own bundle and silently missing dependency ones.
RESOURCE_BUNDLE_DIR=".build/arm64-apple-macosx/$CONFIG"
if [[ -d "$RESOURCE_BUNDLE_DIR" ]]; then
  for bundle in "$RESOURCE_BUNDLE_DIR"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    name="$(basename "$bundle")"
    rm -rf "$APP/Contents/Resources/$name"
    cp -R "$bundle" "$APP/Contents/Resources/$name"
  done
fi

# Generate .icns from the requested rounded Oasis Echo logo.
LOGO="$(dirname "$0")/../Resources/OasisEchoAppIcon.png"
if [[ -f "$LOGO" ]]; then
  ICONSET="$(mktemp -d).iconset"
  mkdir -p "$ICONSET"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$LOGO" --out "$ICONSET/icon_${size}x${size}.png" &>/dev/null
    sips -z "$((size*2))" "$((size*2))" "$LOGO" --out "$ICONSET/icon_${size}x${size}@2x.png" &>/dev/null
  done
  sips -z 1024 1024 "$LOGO" --out "$ICONSET/icon_512x512@2x.png" &>/dev/null
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/OasisEcho.icns" 2>/dev/null || true
  rm -rf "$ICONSET"
fi

# Optional version override for tagged release builds.
if [[ -n "${OASIS_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $OASIS_VERSION" "$APP/Contents/Info.plist"
fi
if [[ -n "${OASIS_BUILD_NUMBER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $OASIS_BUILD_NUMBER" "$APP/Contents/Info.plist"
fi

# Sign — ad-hoc by default. Self-signed certs aren't trusted by
# Gatekeeper on macOS 14+, which breaks AX TCC. Ad-hoc is simpler.
# The AppleScript paste fallback (Automation → System Events) persists
# across builds because it's tied to bundle ID, not the signing cert.
SIGN_IDENTITY="${OASIS_CODESIGN_IDENTITY:--}"
# Hardened Runtime entitlements for Developer ID signing (mic, Apple Events, MediaRemote).
ENTITLEMENTS="OasisEcho.entitlements"
if [[ "$SIGN_IDENTITY" == "-" || -z "$SIGN_IDENTITY" ]]; then
  echo "→ ad-hoc signing (local dev only)"
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
else
  echo "→ Developer ID signing as: $SIGN_IDENTITY"
  codesign --force \
           --options runtime \
           --timestamp \
           --entitlements "$ENTITLEMENTS" \
           --sign "$SIGN_IDENTITY" \
           "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  spctl --assess --type execute --verbose=2 "$APP" || \
    echo "  (spctl may show 'rejected' until notarized)"
fi

echo "Built $APP"
echo "Open with:  open $APP"

# Ad-hoc build changes CDHash → AX TCC grant is invalidated.
# Reset so the user can re-grant cleanly on next launch. Scoped to
# this app's bundle ID specifically -- the bare `tccutil reset
# Accessibility` form resets EVERY app's Accessibility grant on the
# whole machine, which is disruptive collateral damage for something
# that only needs to happen for this one ad-hoc-signed app.
if [[ "$SIGN_IDENTITY" == "-" || -z "$SIGN_IDENTITY" ]]; then
  echo "→ tccutil reset Accessibility ai.oasis.echo.mac (ad-hoc rebuild invalidated the grant)"
  tccutil reset Accessibility ai.oasis.echo.mac 2>/dev/null || true
fi
