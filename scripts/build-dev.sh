#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────
# TaskTick Dev Build Script
# Builds a dev version that can coexist with the release version
# Usage: ./scripts/build-dev.sh
# ─────────────────────────────────────────────

APP_NAME="TaskTick"
SPM_TARGET="TaskTickApp"  # SPM target name (renamed in Task 0.2 to dodge case collision with lowercase 'tasktick')
DEV_APP_NAME="TaskTick Dev"
BUNDLE_ID="com.lifedever.TaskTick.dev"
MIN_MACOS="14.0"

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${PROJECT_ROOT}/.dev-build"
ICON_PATH="${PROJECT_ROOT}/Sources/Resources/AppIcon.icns"
APP_BUNDLE="${BUILD_DIR}/${DEV_APP_NAME}.app"

echo "── Building ${DEV_APP_NAME} ──"

# Ask SwiftPM for the same output directory we actually build.
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
flags=(--package-path "$PROJECT_ROOT" --configuration debug --build-path "$BUILD_DIR/build")
bin_dir="$(swift build "${flags[@]}" --show-bin-path | tail -1)"
swift build "${flags[@]}"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$bin_dir/$SPM_TARGET" "$APP_BUNDLE/Contents/MacOS/$DEV_APP_NAME"
cp "$bin_dir/tasktick" "$APP_BUNDLE/Contents/MacOS/tasktick-dev"
for bundle in "$bin_dir"/*.bundle; do
  cp -R "$bundle" "$APP_BUNDLE/"
done

if [ -f "${ICON_PATH}" ]; then
  cp "${ICON_PATH}" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
  echo "  Icon: copied"
fi

# Info.plist with dev bundle ID
cat > "${APP_BUNDLE}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${DEV_APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${DEV_APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key>
    <string>dev.$(date +%Y%m%d%H%M)</string>
    <key>CFBundleShortVersionString</key>
    <string>0.0.0-dev</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>${DEV_APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <!-- macOS 14+ 的 ATS 默认拦截纯 IP 地址的 http 连接；自建 Bark 服务器
         （http://192.168.x.x / http://nas / http://xxx.local）需要此豁免。
         带完整域名的 http 仍被拦（应使用 https），不放开 NSAllowsArbitraryLoads。 -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSSupportsAutomaticTermination</key>
    <true/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
    <key>LSUIElement</key>
    <false/>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.lifedever.TaskTick.dev.urlscheme</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>tasktick-dev</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Restamp the SDK version in LC_BUILD_VERSION.
#
# SwiftPM writes the *deployment target* (14.0) into the load command's sdk
# field, not the SDK it actually compiled against. macOS reads that field to
# pick which design generation to draw the app in, so a 14.0 stamp silently
# opts the whole app out of the current look — toolbars, sidebar and controls
# all fall back to the pre-Liquid-Glass compatibility rendering.
#
# Must run before codesign: vtool rewrites the binary and invalidates any
# signature already on it.
SDK_VERSION=$(xcrun --show-sdk-version)
vtool -set-build-version macos "${MIN_MACOS}" "${SDK_VERSION}" -replace \
  -output "${APP_BUNDLE}/Contents/MacOS/${DEV_APP_NAME}" \
  "${APP_BUNDLE}/Contents/MacOS/${DEV_APP_NAME}" >/dev/null
echo "  SDK stamp: ${SDK_VERSION}"

# Sign (--no-strict to allow resource bundle at app root for SPM Bundle.module)
codesign --force --deep --no-strict --sign - "${APP_BUNDLE}"

echo ""
echo "── Done ──"
echo "  ${APP_BUNDLE}"
echo ""

# Install to /Applications and launch
INSTALL_PATH="/Applications/${DEV_APP_NAME}.app"
# Match only the installed GUI. An MCP client can hold a long-running
# tasktick-dev process whose arguments also contain the app name.
gui="$INSTALL_PATH/Contents/MacOS/$DEV_APP_NAME"
while read -r pid; do
  if [[ "$(ps -p "$pid" -o comm=)" == "$gui" ]]; then
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 &
    sleep 1
    if [[ "$(ps -p "$pid" -o comm=)" == "$gui" ]]; then
      kill -TERM "$pid"
      sleep 0.5
    fi
  fi
done < <(pgrep -fx "$gui" || true)
rm -rf "${INSTALL_PATH}"
cp -R "${APP_BUNDLE}" "${INSTALL_PATH}"
open -g "${INSTALL_PATH}"
