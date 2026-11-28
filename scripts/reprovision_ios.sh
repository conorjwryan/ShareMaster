#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${SHAREMASTER_IOS_ENV_FILE:-$REPO_DIR/.env.ios.local}"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "Missing local settings: $ENV_FILE" >&2
  echo "Copy .env.ios.example to .env.ios.local and set IOS_DEVICE_UDID." >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$ENV_FILE"

: "${IOS_DEVICE_UDID:?Set IOS_DEVICE_UDID in $ENV_FILE}"

IOS_DEVICE_NAME="${IOS_DEVICE_NAME:-$IOS_DEVICE_UDID}"
IOS_BUILD_CONFIGURATION="${IOS_BUILD_CONFIGURATION:-Debug}"
IOS_DERIVED_DATA_PATH="${IOS_DERIVED_DATA_PATH:-/tmp/sharemaster-ios-device-build}"
IOS_LAUNCH_AFTER_INSTALL="${IOS_LAUNCH_AFTER_INSTALL:-true}"

PROJECT_PATH="$REPO_DIR/ShareMaster.xcodeproj"
APP_PATH="$IOS_DERIVED_DATA_PATH/Build/Products/${IOS_BUILD_CONFIGURATION}-iphoneos/ShareMasterIOS.app"
PROFILE_PLIST="$(mktemp -t sharemaster-ios-profile.XXXXXX)"

cleanup() {
  rm -f "$PROFILE_PLIST"
}
trap cleanup EXIT

for command in xcodebuild xcrun security plutil codesign; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "Required command not found: $command" >&2
    exit 1
  fi
done

echo "Checking ${IOS_DEVICE_NAME} (${IOS_DEVICE_UDID})..."
if ! xcrun devicectl device info details --device "$IOS_DEVICE_UDID" >/dev/null; then
  echo "The iPhone is not available. Unlock it and connect it by cable or paired Wi-Fi, then retry." >&2
  exit 1
fi

echo "Building and refreshing provisioning profiles..."
xcodebuild \
  -project "$PROJECT_PATH" \
  -scheme ShareMasterIOS \
  -configuration "$IOS_BUILD_CONFIGURATION" \
  -destination "id=$IOS_DEVICE_UDID" \
  -derivedDataPath "$IOS_DERIVED_DATA_PATH" \
  -allowProvisioningUpdates \
  -allowProvisioningDeviceRegistration \
  -quiet \
  build

if [[ ! -d "$APP_PATH" ]]; then
  echo "Build succeeded but the app was not found at $APP_PATH" >&2
  exit 1
fi

codesign --verify --deep --strict "$APP_PATH"
security cms -D -i "$APP_PATH/embedded.mobileprovision" > "$PROFILE_PLIST"

PROFILE_DEVICES="$(plutil -extract ProvisionedDevices json -o - "$PROFILE_PLIST")"
if [[ "$PROFILE_DEVICES" != *"\"$IOS_DEVICE_UDID\""* ]]; then
  echo "The refreshed profile does not include $IOS_DEVICE_UDID; installation was stopped." >&2
  exit 1
fi

PROFILE_EXPIRY="$(plutil -extract ExpirationDate raw "$PROFILE_PLIST")"
echo "Provisioning profile valid until: $PROFILE_EXPIRY"

echo "Installing ShareMaster without removing its existing device data..."
xcrun devicectl device install app --device "$IOS_DEVICE_UDID" "$APP_PATH"

if [[ "$IOS_LAUNCH_AFTER_INSTALL" == "true" ]]; then
  echo "Launching ShareMaster..."
  set +e
  LAUNCH_OUTPUT="$(
    xcrun devicectl device process launch \
      --device "$IOS_DEVICE_UDID" \
      com.cjwr.ShareMasterIOS 2>&1
  )"
  LAUNCH_STATUS=$?
  set -e

  if [[ $LAUNCH_STATUS -ne 0 ]]; then
    printf '%s\n' "$LAUNCH_OUTPUT" >&2
    if [[ "$LAUNCH_OUTPUT" == *"profile has not been explicitly trusted"* ]]; then
      echo >&2
      echo "This launch error can indicate a signing, entitlement, or developer-trust problem." >&2
      echo "Before requesting trust, verify the app and share extension signatures, profile dates," >&2
      echo "phone UDID inclusion, entitlements, and certificate/team continuity (see AGENTS.md)." >&2
      echo "If developer trust is still required after those checks, approve it on the iPhone:" >&2
      echo "Settings > General > VPN & Device Management > Developer App > Trust" >&2
      echo "Then retry launch. Weekly profile renewal alone normally needs no new trust approval." >&2
      exit 2
    fi
    exit "$LAUNCH_STATUS"
  fi

  printf '%s\n' "$LAUNCH_OUTPUT"
fi

echo "ShareMaster is reprovisioned and installed on ${IOS_DEVICE_NAME}."
