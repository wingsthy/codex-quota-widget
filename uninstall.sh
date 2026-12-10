#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(/usr/bin/dirname "$0")" && pwd)"
installer="$PROJECT_DIR/Install Codex Quota.app/Contents/MacOS/QuotaInstaller"
if [[ -x "$installer" ]]; then
  exec "$installer" --uninstall
fi
if [[ ! -f "$PROJECT_DIR/packaging/SourceInstaller.swift" ]]; then
  printf 'Open Uninstall.command from the mounted Codex Quota disk image.\n' >&2
  exit 1
fi

scratch="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/quota-source-uninstall.XXXXXXXX")"
trap '/bin/rm -rf "$scratch"' EXIT
/usr/bin/swiftc -O -target "$(/usr/bin/uname -m)-apple-macosx13.0" \
  "$PROJECT_DIR/QuotaLanguage.swift" "$PROJECT_DIR/InstallLifecycle.swift" "$PROJECT_DIR/QuotaCLISource.swift" "$PROJECT_DIR/PythonRuntime.swift" \
  "$PROJECT_DIR/packaging/InstallerCore.swift" "$PROJECT_DIR/packaging/SourceInstaller.swift" -o "$scratch/quota-source-installer"
"$scratch/quota-source-installer" --uninstall
