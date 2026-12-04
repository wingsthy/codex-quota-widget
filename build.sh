#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
"$PROJECT_DIR/check-environment.sh" --build
BUNDLE_PYTHON="${CODEX_QUOTA_BUNDLE_PYTHON:-0}"
if [[ "$BUNDLE_PYTHON" == 1 ]]; then
  source "$PROJECT_DIR/scripts/environment.sh"
  python_bin="$(quota_find_python)"
  "$python_bin" "$PROJECT_DIR/packaging/prepare_runtime.py" "$PROJECT_DIR/build/private-python"
fi
VERSION="$(cat "$PROJECT_DIR/VERSION")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'Invalid VERSION file.\n' >&2; exit 1; }
BUILD_DIR="$PROJECT_DIR/build"
mkdir -p "$BUILD_DIR"
BINARY="$BUILD_DIR/codex-quota-overlay"
swiftc -O -target "$(uname -m)-apple-macosx13.0" -framework AppKit "$PROJECT_DIR/DiagnosticLog.swift" "$PROJECT_DIR/RoutineLogPolicy.swift" "$PROJECT_DIR/QuotaFormatter.swift" "$PROJECT_DIR/QuotaAppearance.swift" "$PROJECT_DIR/PythonRuntime.swift" "$PROJECT_DIR/QuotaFeed.swift" "$PROJECT_DIR/ComposerPlacement.swift" "$PROJECT_DIR/ComposerEvents.swift" "$PROJECT_DIR/MainActivity.swift" "$PROJECT_DIR/ForegroundIdentity.swift" "$PROJECT_DIR/PlacementTimer.swift" "$PROJECT_DIR/BackgroundVisibility.swift" "$PROJECT_DIR/QuotaSetup.swift" "$PROJECT_DIR/QuotaOverlay.swift" -o "$BINARY"
make_app() {
  local APP_PATH="$1" BUNDLE_ID="$2" DISPLAY_NAME="$3"
  rm -rf "$APP_PATH"
  mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
  cp "$BINARY" "$APP_PATH/Contents/MacOS/CodexQuotaOverlay"
  cp "$PROJECT_DIR/quota_reader.py" "$APP_PATH/Contents/Resources/quota_reader.py"
  cp "$PROJECT_DIR/export_diagnostics.py" "$APP_PATH/Contents/Resources/export_diagnostics.py"
  if [[ "$BUNDLE_PYTHON" == 1 ]]; then
    /usr/bin/ditto "$PROJECT_DIR/build/private-python" "$APP_PATH/Contents/Resources/Python"
  fi
  cat > "$APP_PATH/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodexQuotaOverlay</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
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
  if [[ "$BUNDLE_PYTHON" == 1 ]]; then
    /usr/libexec/PlistBuddy -c 'Add :QuotaBundledPython bool true' "$APP_PATH/Contents/Info.plist"
  fi
  /bin/bash "$PROJECT_DIR/sign-app.sh" "$APP_PATH"
  /usr/bin/codesign --verify --strict "$APP_PATH"
  /usr/bin/plutil -lint "$APP_PATH/Contents/Info.plist"
}
make_app "$BUILD_DIR/Codex Quota Overlay.app" "com.wingsthy.codex.quotaoverlay" "Codex 额度圆环"
if [[ "$BUNDLE_PYTHON" != 1 ]]; then
  make_app "$BUILD_DIR/Codex Quota Preview.app" "com.wingsthy.codex.quotaoverlay.preview" "Codex 额度圆环预览"
fi
printf 'Built: %s\n' "$BUILD_DIR/Codex Quota Overlay.app"
