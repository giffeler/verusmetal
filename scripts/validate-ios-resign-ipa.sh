#!/usr/bin/env bash
set -euo pipefail
IPA_PATH="${1:?Usage: validate-ios-resign-ipa.sh <ipa-path> [expected-bundle-id]}"
EXPECTED_BUNDLE_ID="${2:-dev.verusmetal.ios}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
if [[ ! -s "$IPA_PATH" ]]; then echo "::error::IPA is missing or empty: $IPA_PATH"; exit 1; fi
/usr/bin/unzip -tq "$IPA_PATH"
/usr/bin/unzip -q "$IPA_PATH" -d "$WORK_DIR"
APP_PATH="$WORK_DIR/Payload/VerusMetal.app"
INFO_PLIST="$APP_PATH/Info.plist"
if [[ ! -d "$APP_PATH" || ! -s "$INFO_PLIST" ]]; then echo "::error::IPA must contain Payload/VerusMetal.app/Info.plist"; exit 1; fi
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST")"
EXECUTABLE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$INFO_PLIST")"
MINIMUM_OS="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$INFO_PLIST")"
EXECUTABLE_PATH="$APP_PATH/$EXECUTABLE_NAME"
[[ "$BUNDLE_ID" == "$EXPECTED_BUNDLE_ID" ]] || { echo "::error::Unexpected bundle identifier: $BUNDLE_ID"; exit 1; }
[[ -s "$EXECUTABLE_PATH" ]] || { echo "::error::CFBundleExecutable is missing: $EXECUTABLE_NAME"; exit 1; }
/usr/bin/python3 - "$MINIMUM_OS" <<'PY'
import sys
parts = tuple(int(p) for p in sys.argv[1].split("."))
if parts < (17, 0):
    raise SystemExit(f"MinimumOSVersion {sys.argv[1]} is below iOS 17.0")
PY
ARCHS="$(/usr/bin/lipo -archs "$EXECUTABLE_PATH")"
case " $ARCHS " in *" arm64 "*) ;; *) echo "::error::App executable is not arm64: $ARCHS"; exit 1 ;; esac
DEVICE_FAMILY="$(/usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily:0' "$INFO_PLIST")"
SUPPORTED_PLATFORM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleSupportedPlatforms:0' "$INFO_PLIST")"
[[ "$DEVICE_FAMILY" == "1" ]] || { echo "::error::IPA is not configured for iPhone: UIDeviceFamily=$DEVICE_FAMILY"; exit 1; }
[[ "$SUPPORTED_PLATFORM" == "iPhoneOS" ]] || { echo "::error::Unexpected platform: $SUPPORTED_PLATFORM"; exit 1; }
/usr/bin/otool -l "$EXECUTABLE_PATH" | /usr/bin/grep -q 'sectname __metallib' || {
  echo "::error::Embedded Metal library section is missing from the app executable."; exit 1;
}
if /usr/bin/find "$APP_PATH" \( -name embedded.mobileprovision -o -name _CodeSignature -o -name CodeResources \) -print -quit | /usr/bin/grep -q .; then
  echo "::error::IPA unexpectedly contains an embedded provisioning profile or stale code signature."; exit 1
fi
while IFS= read -r -d '' candidate; do
  if /usr/bin/file -b "$candidate" | /usr/bin/grep -q 'Mach-O'; then
    candidate_archs="$(/usr/bin/lipo -archs "$candidate")"
    case " $candidate_archs " in *" arm64 "*) ;; *) echo "::error::Bundled Mach-O is missing arm64: $candidate ($candidate_archs)"; exit 1 ;; esac
  fi
done < <(/usr/bin/find "$APP_PATH" -type f -print0)
echo "Re-signing IPA structure validated."
echo "Bundle ID: $BUNDLE_ID"
echo "Minimum iOS: $MINIMUM_OS"
echo "Architectures: $ARCHS"
echo "iPhoneOS target and embedded Metal library validated."
echo "No embedded provisioning profile or stale signature."
