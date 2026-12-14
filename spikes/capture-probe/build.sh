#!/bin/bash
# Build the probe on this Mac and install it on the phone over the wireless pairing.
#   DEVICE=<phone UDID> TEAM=<development team ID> [LAUNCH=1] ./build.sh [--entitlement]
# The bundle ID gets the team appended, since a free team needs one of its own. Output: build.log.
set -euo pipefail
cd "$(dirname "$0")"
: "${DEVICE:?set DEVICE to the UDID of the phone (xcrun devicectl list devices)}"
: "${TEAM:?set TEAM to the development team ID}"
BUNDLE="${BUNDLE:-dev.fastphone.captureprobe.$TEAM}"
extra=()
[ "${1:-}" = --entitlement ] && extra+=(CODE_SIGN_ENTITLEMENTS=Sources/Probe.entitlements)
xcodegen generate --quiet
xcodebuild -project CaptureProbe.xcodeproj -scheme CaptureProbe -configuration Debug -destination "id=$DEVICE" \
  -derivedDataPath build -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE" \
  ${extra[@]+"${extra[@]}"} build > build.log 2>&1 || { grep -E "error:|warning: .*provision" build.log | head -20; exit 1; }
echo "built"
xcrun devicectl device install app --device "$DEVICE" build/Build/Products/Debug-iphoneos/CaptureProbe.app 2>&1 | tail -3
# Opening it would take the phone from whoever is using it: only with LAUNCH=1.
[ "${LAUNCH:-0}" = 1 ] && { xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE" 2>&1 | tail -2 || true; }
echo "installed $BUNDLE"
