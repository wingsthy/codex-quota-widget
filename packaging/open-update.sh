#!/bin/bash
# Run from a private download directory. This helper must outlive the old
# indicator while Launch Services runs the normal image installer.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ ( $# == 3 && "$3" == --verify-only ) ||
   ( $# == 4 && "$3" == --open && "$4" =~ ^[A-F0-9-]{36}$ ) ]] || exit 10
installed=$1
version=$2
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -f update.dmg && ! -L update.dmg ]] || exit 10
mount="/Volumes/QuotaUpdate-$(/usr/bin/uuidgen)"
attached=false
cleanup() {
  if $attached; then
    /usr/bin/hdiutil detach -quiet "$mount" || exit 14
  fi
  if [[ "$3" == --open && "$PWD" == */QuotaDownload-????????-????-????-????-???????????? ]]; then
    /bin/unlink update.dmg || true
    directory=$PWD
    cd /
    /bin/rmdir "$directory" || true
  fi
}
trap 'cleanup "$@"' EXIT

# The installed app pins its signing certificate. Neither the manifest
# nor the mounted payload may supply a replacement trust requirement.
appID=com.wingsthy.codex.quotaoverlay
designated=$(/usr/bin/codesign -d -r- "$installed" 2>&1 | /usr/bin/sed -n 's/^designated => //p')
cert=$(printf '%s\n' "$designated" | /usr/bin/sed -n 's/^.*certificate leaf = H"\([a-fA-F0-9]\{40\}\)"$/\1/p')
[[ -n "$cert" && "$designated" == "identifier \"$appID\" and certificate leaf = H\"$cert\"" ]] || exit 11
/usr/bin/codesign --verify --strict --test-requirement "=$designated" "$installed" || exit 11
/usr/bin/codesign --verify --strict --test-requirement "=identifier \"$appID.image\" and certificate leaf = H\"$cert\"" update.dmg || exit 11
/usr/bin/hdiutil attach -quiet -readonly -noautoopen -nobrowse -mountpoint "$mount" update.dmg || exit 12
attached=true
app="$mount/Codex Quota Overlay.app"
[[ -d "$app" && ! -L "$app" ]] || exit 11
/usr/bin/codesign --verify --strict --deep --test-requirement "=$designated" "$app" || exit 11
plist="$app/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$version" &&
   "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == "$appID" &&
   "$(/usr/libexec/PlistBuddy -c 'Print :QuotaDragInstall' "$plist")" == true &&
   "$(/usr/libexec/PlistBuddy -c 'Print :QuotaBundledPython' "$plist")" == true ]] || exit 11
if [[ "$3" == --open ]]; then
  /usr/bin/open -n -W "$app" --args "--quota-update-consent=$4" || exit 13
fi
