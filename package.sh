#!/bin/bash
# Build an installable self-signed beta image. No global runtime is installed.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
[[ "$(uname -s)" == Darwin ]] || { printf 'macOS required.\n' >&2; exit 1; }
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
VERSION="$(cat VERSION)"
ARCH="$(uname -m)"
[[ "$ARCH" == arm64 ]] || { printf 'Only the Apple silicon local package has been validated. Intel packaging is not released yet.\n' >&2; exit 1; }
DIST="$PROJECT_DIR/build/distribution"
IMAGE_ROOT="$DIST/image"
INSTALLER="$IMAGE_ROOT/Install Codex Quota.app"
mkdir -p "$DIST"
# All packaging processes share the staging app and image directory. Hold this
# descriptor until the shell exits, including checksum publication and pruning.
exec 9<"$DIST"
"$python_bin" -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
CODEX_QUOTA_BUNDLE_PYTHON=1 ./build.sh
rm -rf "$IMAGE_ROOT"
mkdir -p "$INSTALLER/Contents/MacOS" "$INSTALLER/Contents/Resources/Payload"
swiftc -O -target "$ARCH-apple-macosx13.0" QuotaLanguage.swift InstallLifecycle.swift QuotaCLISource.swift PythonRuntime.swift packaging/InstallerCore.swift packaging/Installer.swift -o "$INSTALLER/Contents/MacOS/QuotaInstaller"
/usr/bin/ditto "$PROJECT_DIR/build/Codex Quota Overlay.app" "$INSTALLER/Contents/Resources/Payload/Codex Quota Overlay.app"
cat > "$INSTALLER/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>QuotaInstaller</string>
<key>CFBundleIdentifier</key><string>com.wingsthy.codex.quotaoverlay.installer</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleName</key><string>Codex Quota Installer</string>
<key>CFBundleDisplayName</key><string>安装 Codex 额度圆环</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>5</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
mkdir -p "$INSTALLER/Contents/Resources/en.lproj" "$INSTALLER/Contents/Resources/zh-Hans.lproj"
printf '"CFBundleDisplayName" = "Install Codex Quota Overlay";\n' > "$INSTALLER/Contents/Resources/en.lproj/InfoPlist.strings"
printf '"CFBundleDisplayName" = "安装 Codex 额度圆环";\n' > "$INSTALLER/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
cp LICENSE PRIVACY.md "$IMAGE_ROOT/"
cp packaging/INSTALL.zh-CN.txt "$IMAGE_ROOT/安装说明.txt"
cp packaging/INSTALL.en.txt "$IMAGE_ROOT/Installation Guide.txt"
cp uninstall.sh "$IMAGE_ROOT/Uninstall.command"
/bin/bash "$PROJECT_DIR/sign-app.sh" "$INSTALLER"
/usr/bin/codesign --verify --deep --strict "$INSTALLER"
"$INSTALLER/Contents/MacOS/QuotaInstaller" --verify
"$python_bin" -B packaging/verify_runtime.py "$INSTALLER/Contents/Resources/Payload/Codex Quota Overlay.app" --installer "$INSTALLER"
IMAGE="$DIST/Codex-Quota-$VERSION-macOS-$ARCH-self-signed-beta.dmg"
stage="$(mktemp -d "$DIST/.image.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
name="$(basename "$IMAGE")"
/usr/bin/hdiutil create -format UDZO -imagekey zlib-level=9 -volname "Codex Quota $VERSION Beta" -srcfolder "$IMAGE_ROOT" "$stage/$name"
/usr/bin/hdiutil verify "$stage/$name"
(cd "$stage" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
mv -f "$stage/$name" "$IMAGE"
mv -f "$stage/$name.sha256" "$IMAGE.sha256"
"$python_bin" -B scripts/retain_development_images.py "$IMAGE" "$ARCH"
printf '\nBuilt self-signed beta package (not notarized): %s\n' "$IMAGE"
