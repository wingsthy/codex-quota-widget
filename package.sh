#!/bin/bash
# Local Beta by default. Only --notarize submits a new image to Apple.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
[[ "$(uname -s)" == Darwin ]] || { printf 'macOS required.\n' >&2; exit 1; }
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
mode="${1:---beta}"
distribution() { "$python_bin" -B packaging/developer_id.py "$@"; }
if (( $# > 1 )); then printf 'Expected one packaging mode.\n' >&2; exit 2; fi
case "$mode" in
  --check-notary) distribution check; exit 0 ;;
  --notarize|--resume-notarization) distribution check ;;
  --beta) ;;
  *) printf 'Usage: ./package.sh [--beta|--check-notary|--notarize|--resume-notarization]\n' >&2; exit 2 ;;
esac
VERSION="$(cat VERSION)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'Invalid version.\n' >&2; exit 1; }
ARCH="$(uname -m)"
[[ "$ARCH" == arm64 ]] || { printf 'Only the Apple silicon local package has been validated. Intel packaging is not released yet.\n' >&2; exit 1; }
DIST="$PROJECT_DIR/build/distribution"
mkdir -p "$DIST"
# All packaging processes share the staging app and image directory. Hold this
# descriptor until the shell exits, including checksum publication and pruning.
exec 9<"$DIST"
"$python_bin" -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
stage="$(mktemp -d "$DIST/.image.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
prefix="Codex-Quota-$VERSION-macOS-$ARCH"
if [[ "$mode" == --beta ]]; then
  build_root="$PROJECT_DIR/build"
  IMAGE_ROOT="$DIST/image"
  name="$prefix-self-signed-beta.dmg"
  CODEX_QUOTA_DRAG_INSTALL=1 CODEX_QUOTA_BUNDLE_PYTHON=1 ./build.sh
else
  name="$prefix-notarized.dmg"
  pending="$DIST/.pending-$VERSION-$ARCH"
  final="$DIST/notarized-$VERSION-$ARCH"
  if [[ "$mode" == --resume-notarization ]]; then
    distribution resume "$stage/$name" "$pending" "$final"
    exit 0
  fi
  [[ ! -e "$pending" && ! -e "$final" ]] || {
    printf 'This release already exists or was submitted. Check %s and %s.\n' "$pending" "$final" >&2; exit 1;
  }
  build_root="$stage/build"
  IMAGE_ROOT="$stage/image"
  CODEX_QUOTA_DRAG_INSTALL=1 CODEX_QUOTA_BUNDLE_PYTHON=1 ./build.sh "$build_root" --developer-id
fi
APP="$IMAGE_ROOT/Codex Quota Overlay.app"
rm -rf "$IMAGE_ROOT"
mkdir -p "$IMAGE_ROOT"
/usr/bin/ditto "$build_root/Codex Quota Overlay.app" "$APP"
# A shell-expanded home would point at the build machine on other Macs.
ln -s /Applications "$IMAGE_ROOT/Applications"
cp packaging/DRAG_INSTALL.txt "$IMAGE_ROOT/首装拖入 · 升级双击 · Read Me.txt"
GUIDES="$IMAGE_ROOT/安装帮助 · Help"
mkdir "$GUIDES"
cp LICENSE PRIVACY.md "$GUIDES/"
# Keep diagnostics inspectable even when the app itself cannot start.
install -m 644 scripts/check-startup.sh "$GUIDES/只读启动检查 · Startup Check.txt"
cp packaging/INSTALL.zh-CN.txt "$GUIDES/安装说明.txt"
cp packaging/INSTALL.en.txt "$GUIDES/Installation Guide.txt"
if [[ "$mode" == --beta ]]; then
  cp packaging/FIRST_OPEN.txt "$GUIDES/00 打不开？ · Can't Open.txt"
  "$python_bin" -B packaging/verify_runtime.py "$APP"
else
  CODEX_QUOTA_VERIFY_IMAGE_ROOT="$IMAGE_ROOT" ./verify-package.sh
fi
/usr/bin/hdiutil create -format UDZO -imagekey zlib-level=9 -volname "Codex Quota $VERSION Beta" -srcfolder "$IMAGE_ROOT" "$stage/$name"
if [[ "$mode" == --beta ]]; then /bin/bash ./sign-app.sh "$stage/$name"; fi
/usr/bin/hdiutil verify "$stage/$name"
if [[ "$mode" == --notarize ]]; then
  distribution submit "$stage/$name" "$pending" "$final"
  exit 0
fi
IMAGE="$DIST/$name"
(cd "$stage" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
mv -f "$stage/$name" "$IMAGE"
mv -f "$stage/$name.sha256" "$IMAGE.sha256"
"$python_bin" -B scripts/retain_development_images.py "$IMAGE" "$ARCH"
printf '\nBuilt self-signed beta package (not notarized): %s\n' "$IMAGE"
