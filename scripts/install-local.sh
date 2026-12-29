#!/bin/bash
# Build a Developer ID test app with online updates disabled, then install it.
# Usage: DEVELOPER_ID_APP="Developer ID Application: Name (TEAMID)" bash scripts/install-local.sh
# Check an existing candidate without building or installing: --verify-only /path/to/TranslateHUD.app

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/sparkle-tools.sh"
TEAM="$(sparkle_pinned_team_id)"
BUNDLE_ID="$(sparkle_bundle_identifier)"
INSTALL_APP="/Applications/TranslateHUD.app"
DERIVED_DATA="${TRANSLATEHUD_DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/TranslateHUD-DeveloperIDTest}"
BUILD_LOG="${TMPDIR:-/tmp}/translatehud-developer-id-test.log"
LOCAL_CONDITION=""
LOCAL_BUILD=""
PREVIOUS_LOCAL_BUILD=""
HOST_KEY_CHANGED=0
USE_SUDO=0
STAGING_DIR=""

if ! sparkle_team_id_is_valid "$TEAM"; then
    echo "Error: Config/DeveloperTeamID must name the official signing team."
    exit 1
fi

# This is the designated requirement of the installed Developer ID release.
FORMAL_REQUIREMENT="identifier \"$BUNDLE_ID\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = $TEAM"

verify_signature() {
    local actual_bundle_id
    actual_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist")"
    if [[ "$actual_bundle_id" != "$BUNDLE_ID" ]]; then
        echo "Error: expected bundle identifier $BUNDLE_ID, got $actual_bundle_id."
        return 1
    fi
    codesign --verify --deep --strict -R "=$FORMAL_REQUIREMENT" "$1"
}

verify_compatibility() {
    local candidate="$1" installed_requirement candidate_requirement
    verify_signature "$candidate"
    if [[ -d "$INSTALL_APP" ]]; then
        verify_signature "$INSTALL_APP"
        installed_requirement="$(codesign -d --requirements - "$INSTALL_APP" 2>&1 | sed -n 's/^designated => //p')"
        candidate_requirement="$(codesign -d --requirements - "$candidate" 2>&1 | sed -n 's/^designated => //p')"
        [[ -n "$installed_requirement" && -n "$candidate_requirement" ]]
        codesign --verify --strict -R "=$installed_requirement" "$candidate"
        codesign --verify --strict -R "=$candidate_requirement" "$INSTALL_APP"
    fi
}

if [[ $# -eq 2 && "$1" == "--verify-only" ]]; then
    verify_compatibility "$2"
    echo "PASS: official Developer ID signature and compatible app identity. Nothing installed."
    exit 0
elif [[ $# -eq 1 && "$1" == "--record-local-failures" ]]; then
    LOCAL_CONDITION=TRANSLATEHUD_LOCAL_FAILURES
    LOCAL_BUILD="$(uuidgen)"
elif [[ $# -ne 0 ]]; then
    echo "Usage: DEVELOPER_ID_APP='Developer ID Application: Name (TEAMID)' bash scripts/install-local.sh"
    echo "       Optional test-only flag: --record-local-failures"
    echo "       bash scripts/install-local.sh --verify-only /path/to/TranslateHUD.app"
    exit 1
fi

IDENTITY="${DEVELOPER_ID_APP:-}"
if [[ "$IDENTITY" != "Developer ID Application: "*"($TEAM)" ]]; then
    echo "Error: set DEVELOPER_ID_APP to the official Developer ID Application identity ($TEAM)."
    echo "Local Sign, ad-hoc, and other teams cannot install over the official app."
    exit 1
fi

run_install_command() {
    if [[ "$USE_SUDO" -eq 1 ]]; then sudo "$@"; else "$@"; fi
}

cleanup() {
    local status=$?
    if [[ "$status" -ne 0 && "$HOST_KEY_CHANGED" == 1 && -n "$STAGING_DIR" ]]; then
        if [[ -n "$PREVIOUS_LOCAL_BUILD" ]]; then
            defaults -currentHost write "$BUNDLE_ID" LocalFailureRecordingBuild -string "$PREVIOUS_LOCAL_BUILD"
        else
            defaults -currentHost delete "$BUNDLE_ID" LocalFailureRecordingBuild 2>/dev/null || true
        fi
    fi
    if [[ -n "$STAGING_DIR" ]]; then
        if [[ "$status" -ne 0 && -d "$STAGING_DIR/previous.app" ]]; then
            run_install_command rm -rf "$INSTALL_APP"
            run_install_command mv "$STAGING_DIR/previous.app" "$INSTALL_APP"
        fi
        run_install_command rm -rf "$STAGING_DIR"
    fi
    return "$status"
}
trap cleanup EXIT

cd "$ROOT"
for command_name in xcodegen xcodebuild codesign ditto unzip; do
    command -v "$command_name" >/dev/null
done

echo "Building the test app with Developer ID team $TEAM; online updates stay disabled."
xcodegen generate >/dev/null
if ! xcodebuild \
    -project TranslateHUD.xcodeproj \
    -scheme TranslateHUD \
    -configuration Release \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    -jobs 1 \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$IDENTITY" \
    DEVELOPMENT_TEAM="$TEAM" \
    CODE_SIGNING_REQUIRED=YES \
    ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS="--timestamp" \
    TRANSLATEHUD_LOCAL_CONDITION="$LOCAL_CONDITION" \
    TRANSLATEHUD_LOCAL_FAILURE_BUILD="$LOCAL_BUILD" \
    TRANSLATEHUD_UPDATES_ENABLED=NO \
    build >"$BUILD_LOG" 2>&1; then
    tail -40 "$BUILD_LOG"
    echo "Build failed; the installed app was not changed. Log: $BUILD_LOG"
    exit 1
fi

BUILT_APP="$DERIVED_DATA/Build/Products/Release/TranslateHUD.app"
verify_compatibility "$BUILT_APP"
INFO="$BUILT_APP/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :TranslateHUDUpdatesEnabled' "$INFO")" == "NO" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :TranslateHUDLocalFailureBuild' "$INFO")" == "$LOCAL_BUILD" ]]

# Do not stop other same-named apps or test processes.
PROCESS_PATHS="$(/bin/ps -wwaxo comm=)"
if printf '%s\n' "$PROCESS_PATHS" | awk -v executable="$INSTALL_APP/Contents/MacOS/TranslateHUD" '
    { sub(/^[[:space:]]+/, ""); if ($0 == executable) found = 1 }
    END { exit !found }
'; then
    echo "Quit $INSTALL_APP before installing. The installed app was not changed."
    exit 1
fi

if [[ ! -w /Applications ]]; then
    sudo -v
    USE_SUDO=1
fi
STAGING_DIR="$(run_install_command mktemp -d /Applications/.TranslateHUD-install.XXXXXX)"
run_install_command ditto "$BUILT_APP" "$STAGING_DIR/TranslateHUD.app"
verify_compatibility "$STAGING_DIR/TranslateHUD.app"

if [[ -d "$INSTALL_APP" ]]; then
    mkdir -p "$ROOT/build/local-install-backups"
    BACKUP_DIR="$(mktemp -d "$ROOT/build/local-install-backups/install.XXXXXX")"
    ditto -c -k --sequesterRsrc --keepParent "$INSTALL_APP" "$BACKUP_DIR/TranslateHUD.zip"
    unzip -tq "$BACKUP_DIR/TranslateHUD.zip" >/dev/null
    echo "Previous app backup: $BACKUP_DIR/TranslateHUD.zip"
    run_install_command mv "$INSTALL_APP" "$STAGING_DIR/previous.app"
fi
run_install_command mv "$STAGING_DIR/TranslateHUD.app" "$INSTALL_APP"
verify_signature "$INSTALL_APP"
if [[ -n "$LOCAL_BUILD" ]]; then
    # Per-user + per-Mac, bound to this signed build. No sample content in preferences.
    PREVIOUS_LOCAL_BUILD="$(defaults -currentHost read "$BUNDLE_ID" LocalFailureRecordingBuild 2>/dev/null || true)"
    if [[ -n "$PREVIOUS_LOCAL_BUILD" && -n "${BACKUP_DIR:-}" ]]; then
        (umask 077; printf '%s\n' "$PREVIOUS_LOCAL_BUILD" > "$BACKUP_DIR/LocalFailureRecordingBuild")
    fi
    HOST_KEY_CHANGED=1
    defaults -currentHost write "$BUNDLE_ID" LocalFailureRecordingBuild -string "$LOCAL_BUILD"
    [[ "$(defaults -currentHost read "$BUNDLE_ID" LocalFailureRecordingBuild)" == "$LOCAL_BUILD" ]]
fi

run_install_command rm -rf "$STAGING_DIR"
STAGING_DIR=""
rm -rf "$BUILT_APP"
open "$INSTALL_APP"
echo "Installed Developer ID test app: $INSTALL_APP"
echo "No privacy permissions were reset. This script does not notarize or publish."
