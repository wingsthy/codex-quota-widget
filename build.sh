#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUNDLE_PYTHON="${CODEX_QUOTA_BUNDLE_PYTHON:-0}"
signing="${2:---local}"
case "$signing" in
  --local) "$PROJECT_DIR/check-environment.sh" --build ;;
  --developer-id)
    [[ "$BUNDLE_PYTHON" == 1 && "${CODEX_QUOTA_DRAG_INSTALL:-0}" == 1 ]] || exit 2
    "$PROJECT_DIR/check-environment.sh" --developer-id ;;
  *) printf 'Unknown signing mode.\n' >&2; exit 2 ;;
esac
BUILD_DIR="${1:-$PROJECT_DIR/build}"
if [[ "$BUNDLE_PYTHON" == 1 ]]; then
  source "$PROJECT_DIR/scripts/environment.sh"
  python_bin="$(quota_find_python)"
  "$python_bin" "$PROJECT_DIR/packaging/prepare_runtime.py" "$BUILD_DIR/private-python"
fi
VERSION="$(cat "$PROJECT_DIR/VERSION")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'Invalid VERSION file.\n' >&2; exit 1; }
mkdir -p "$BUILD_DIR"
/usr/bin/swift "$PROJECT_DIR/packaging/QuotaIcon.swift" "$BUILD_DIR/Quota.iconset"
/usr/bin/iconutil -c icns -o "$BUILD_DIR/Quota.icns" "$BUILD_DIR/Quota.iconset"
BINARY="$BUILD_DIR/codex-quota-overlay"
swiftc -O -target "$(uname -m)-apple-macosx13.0" -framework AppKit "$PROJECT_DIR/DiagnosticLog.swift" "$PROJECT_DIR/RoutineLogPolicy.swift" "$PROJECT_DIR/QuotaLanguage.swift" "$PROJECT_DIR/QuotaFormatter.swift" "$PROJECT_DIR/QuotaAppearance.swift" "$PROJECT_DIR/QuotaAppearanceWindow.swift" "$PROJECT_DIR/PythonRuntime.swift" "$PROJECT_DIR/QuotaFeed.swift" "$PROJECT_DIR/ComposerPlacement.swift" "$PROJECT_DIR/ComposerEvents.swift" "$PROJECT_DIR/MainActivity.swift" "$PROJECT_DIR/ForegroundIdentity.swift" "$PROJECT_DIR/PlacementTimer.swift" "$PROJECT_DIR/BackgroundVisibility.swift" "$PROJECT_DIR/InstallLifecycle.swift" "$PROJECT_DIR/QuotaCLISource.swift" "$PROJECT_DIR/QuotaUsage.swift" "$PROJECT_DIR/QuotaUsageNotifications.swift" "$PROJECT_DIR/QuotaHistory.swift" "$PROJECT_DIR/QuotaTrendView.swift" "$PROJECT_DIR/QuotaPreferences.swift" "$PROJECT_DIR/QuotaPreferencesWindow.swift" "$PROJECT_DIR/QuotaDiagnosticsWindow.swift" "$PROJECT_DIR/QuotaUpdates.swift" "$PROJECT_DIR/QuotaImageInstall.swift" "$PROJECT_DIR/QuotaCycleView.swift" "$PROJECT_DIR/QuotaStatusView.swift" "$PROJECT_DIR/QuotaSetup.swift" "$PROJECT_DIR/OverlayInstance.swift" "$PROJECT_DIR/QuotaOverlay.swift" -o "$BINARY"
make_app() {
  local APP_PATH="$1" BUNDLE_ID="$2" DISPLAY_NAME="$3" ENGLISH_NAME="$4"
  rm -rf "$APP_PATH"
  mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
  cp "$BINARY" "$APP_PATH/Contents/MacOS/CodexQuotaOverlay"
  cp "$BUILD_DIR/Quota.icns" "$APP_PATH/Contents/Resources/Quota.icns"
  cp "$PROJECT_DIR/quota_reader.py" "$APP_PATH/Contents/Resources/quota_reader.py"
  cp "$PROJECT_DIR/export_diagnostics.py" "$APP_PATH/Contents/Resources/export_diagnostics.py"
  if [[ "$BUNDLE_PYTHON" == 1 ]]; then
    /usr/bin/ditto "$BUILD_DIR/private-python" "$APP_PATH/Contents/Resources/Python"
  fi
  cat > "$APP_PATH/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodexQuotaOverlay</string>
<key>CFBundleIconFile</key><string>Quota.icns</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleName</key><string>$DISPLAY_NAME</string>
<key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>5</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
  mkdir -p "$APP_PATH/Contents/Resources/en.lproj" "$APP_PATH/Contents/Resources/zh-Hans.lproj"
  printf '"CFBundleDisplayName" = "%s";\n' "$ENGLISH_NAME" > "$APP_PATH/Contents/Resources/en.lproj/InfoPlist.strings"
  printf '"CFBundleDisplayName" = "%s";\n' "$DISPLAY_NAME" > "$APP_PATH/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
  if [[ "$BUNDLE_PYTHON" == 1 ]]; then
    /usr/libexec/PlistBuddy -c 'Add :QuotaBundledPython bool true' "$APP_PATH/Contents/Info.plist"
  fi
  if [[ "${CODEX_QUOTA_DRAG_INSTALL:-0}" == 1 && "$BUNDLE_PYTHON" == 1 ]]; then
    /usr/libexec/PlistBuddy -c 'Add :QuotaDragInstall bool true' "$APP_PATH/Contents/Info.plist"
    if [[ "$signing" != --developer-id ]]; then
      cp "$PROJECT_DIR/packaging/open-update.sh" "$APP_PATH/Contents/Resources/open-update.sh"
    fi
  fi
  if [[ "$signing" == --developer-id ]]; then
    /usr/libexec/PlistBuddy -c 'Add :QuotaDeveloperIDBuild bool true' "$APP_PATH/Contents/Info.plist"
    "$python_bin" -B "$PROJECT_DIR/packaging/developer_id.py" sign-app "$APP_PATH"
  else
    /bin/bash "$PROJECT_DIR/sign-app.sh" "$APP_PATH"
  fi
  /usr/bin/codesign --verify --strict "$APP_PATH"
  /usr/bin/plutil -lint "$APP_PATH/Contents/Info.plist"
}
make_app "$BUILD_DIR/Codex Quota Overlay.app" "com.wingsthy.codex.quotaoverlay" "Codex 额度圆环" "Codex Quota Overlay"
if [[ "$BUNDLE_PYTHON" != 1 ]]; then
  make_app "$BUILD_DIR/Codex Quota Preview.app" "com.wingsthy.codex.quotaoverlay.preview" "Codex 额度圆环预览" "Codex Quota Preview"
fi
printf 'Built: %s\n' "$BUILD_DIR/Codex Quota Overlay.app"
