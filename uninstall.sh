#!/bin/bash
set -euo pipefail
LABEL="com.wingsthy.codex.quotaoverlay"
APP_PATH="$HOME/Applications/Codex Quota Overlay.app"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "gui/$(id -u)/$LABEL"
fi
rm -f "$PLIST_PATH"
if [[ -d "$APP_PATH" ]]; then
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
  if [[ "$bundle_id" == "$LABEL" ]]; then
    rm -rf "$APP_PATH"
  else
    printf 'Left unrelated app untouched: %s\n' "$APP_PATH" >&2
  fi
fi
printf 'Removed the overlay and login startup. Source files were preserved.\n'
