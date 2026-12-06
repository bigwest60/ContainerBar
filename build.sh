#!/bin/zsh
# Builds ContainerBar.app into ./build/
# Usage:
#   ./build.sh              build only
#   ./build.sh --install    build and copy to /Applications
#   ./build.sh --run        build and launch
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="ContainerBar"
BUNDLE_ID="local.containerbar"
VERSION="1.0.0"

echo "==> swift build -c release"
swift build -c release

APP="build/${APP_NAME}.app"
echo "==> assembling ${APP}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp ".build/release/${APP_NAME}" "$APP/Contents/MacOS/${APP_NAME}"

# App icon (best effort; the menu bar app has no dock icon anyway)
if command -v iconutil >/dev/null 2>&1; then
    ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"
    if swift Scripts/make_icon.swift "$ICONSET_DIR" 2>/dev/null; then
        iconutil -c icns "$ICONSET_DIR" -o "$APP/Contents/Resources/AppIcon.icns" && echo "==> icon generated"
    else
        echo "==> icon generation skipped"
    fi
    rm -rf "$(dirname "$ICONSET_DIR")"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleExecutable</key>
	<string>${APP_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${VERSION}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Copyright © 2026 William Cropper. ContainerBar Source-Available License, Version 1.0.</string>
</dict>
</plist>
EOF

echo "==> codesign"
# Stable signing identity so macOS TCC grants (e.g. removable-volume access
# for the container CLI) persist across relaunches and rebuilds. Ad-hoc
# signatures ("-s -") never persist grants and cause repeated prompts.
# Override with: CONTAINERBAR_SIGN_IDENTITY="..." ./build.sh
SIGN_IDENTITY="${CONTAINERBAR_SIGN_IDENTITY:-}"
if [[ "${CONTAINERBAR_NOTARIZE:-0}" == "1" ]]; then
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/"Developer ID Application:/ {print $2; exit}')"
    fi
    if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "-" ]]; then
        echo "Notarization requires a Developer ID Application identity." >&2
        exit 1
    fi
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
    # Verify the Developer ID Application leaf certificate before submission.
    codesign --verify --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$APP"
    PROFILE="${CONTAINERBAR_NOTARY_PROFILE:-CONTAINERBAR_NOTARY}"
    NOTARY_DIR="$(mktemp -d)"
    trap 'rm -rf "$NOTARY_DIR"' EXIT
    ditto -c -k --keepParent "$APP" "$NOTARY_DIR/ContainerBar.zip"
    xcrun notarytool submit "$NOTARY_DIR/ContainerBar.zip" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute "$APP"
else
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/ContainerBar Self-Signed/ {print $2; exit}')"
    fi
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
    fi
    if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
        codesign --force -s "$SIGN_IDENTITY" "$APP"
        echo "==> signed with '$SIGN_IDENTITY' (stable: TCC grants persist)"
    else
        codesign --force -s - "$APP"
        echo "==> signed ad-hoc (TCC grants will NOT persist; run Scripts/make_signing_identity.sh or export CONTAINERBAR_SIGN_IDENTITY to fix repeated permission prompts)"
    fi
fi

echo "==> done: $APP"

if [[ "${1:-}" == "--install" ]]; then
    echo "==> installing to /Applications"
    # Replace any running instance's bundle cleanly.
    osascript -e "quit app \"${APP_NAME}\"" 2>/dev/null || true
    sleep 1
    rm -rf "/Applications/${APP_NAME}.app"
    cp -R "$APP" /Applications/
    echo "==> installed /Applications/${APP_NAME}.app"
    open "/Applications/${APP_NAME}.app"
elif [[ "${1:-}" == "--run" ]]; then
    open "$APP"
fi
