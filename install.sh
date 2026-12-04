#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="$HOME/Applications/Codex Quota Overlay.app"
PLIST_PATH="$HOME/Library/LaunchAgents/com.wingsthy.codex.quotaoverlay.plist"
LABEL="com.wingsthy.codex.quotaoverlay"
"$PROJECT_DIR/check-environment.sh" --install
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
codex_bin="$(quota_find_codex)"
"$PROJECT_DIR/build.sh"
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
if [[ -e "$APP_PATH" ]]; then
  existing_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
  if [[ "$existing_id" != "$LABEL" ]]; then
    printf 'Refusing to replace an unrelated app: %s\n' "$APP_PATH" >&2
    exit 1
  fi
  existing_requirement=$(/usr/bin/codesign -d -r- "$APP_PATH" 2>/dev/null | sed -n 's/^designated => //p')
  if [[ -n "$existing_requirement" ]]; then
    # An update may not silently replace the identity used by the permission grant.
    /usr/bin/codesign --verify --strict --test-requirement "=$existing_requirement" "$PROJECT_DIR/build/Codex Quota Overlay.app"
  fi
fi
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "gui/$(id -u)/$LABEL"
fi
if [[ -e "$APP_PATH" ]]; then
  mv "$APP_PATH" "$APP_PATH.backup-$(date +%Y%m%d-%H%M%S)"
fi
/usr/bin/ditto "$PROJECT_DIR/build/Codex Quota Overlay.app" "$APP_PATH"
"$python_bin" - "$PLIST_PATH" "$APP_PATH/Contents/MacOS/CodexQuotaOverlay" "$LABEL" "$python_bin" "$codex_bin" <<'PY'
import os, plistlib, sys
environment = {'CODEX_QUOTA_PYTHON':sys.argv[4], 'CODEX_QUOTA_CODEX':sys.argv[5]}
if os.environ.get('CODEX_HOME'):
    environment['CODEX_HOME'] = os.path.abspath(os.path.expanduser(os.environ['CODEX_HOME']))
with open(sys.argv[1], 'wb') as f:
    plistlib.dump({'Label':sys.argv[3], 'ProgramArguments':[sys.argv[2]], 'RunAtLoad':True,
                   'KeepAlive':{'SuccessfulExit':False}, 'ThrottleInterval':30,
                   'LimitLoadToSessionType':'Aqua', 'EnvironmentVariables':environment}, f)
PY
/usr/bin/plutil -lint "$PLIST_PATH"
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
launchctl print "gui/$(id -u)/$LABEL" >/dev/null
printf 'Installed: %s\n' "$APP_PATH"
printf 'Login item: %s\n' "$PLIST_PATH"
