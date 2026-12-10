#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
mode="${1:-}"
previous_app="${2:-}"
if (( $# > 2 )) || [[ $# == 2 && ( "$mode" != --launchd || -z "$previous_app" ) ]] ||
   [[ -n "$mode" && "$mode" != --launchd ]]; then
    printf 'Usage: ./verify-package.sh [--launchd [previous-payload.app]]\n' >&2
    exit 2
fi
if [[ -n "$previous_app" && "$previous_app" != /* ]]; then previous_app="$PWD/$previous_app"; fi
cd "$PROJECT_DIR"
source scripts/environment.sh
python_bin="$(quota_find_python)"
INSTALLER="$PROJECT_DIR/build/distribution/image/Install Codex Quota.app"
APP="$INSTALLER/Contents/Resources/Payload/Codex Quota Overlay.app"
[[ -d "$APP" ]] || { printf 'Build the package first: ./package.sh\n' >&2; exit 1; }
"$python_bin" -B packaging/verify_runtime.py "$APP" --installer "$INSTALLER"
swiftc QuotaLanguage.swift InstallLifecycle.swift QuotaCLISource.swift PythonRuntime.swift packaging/InstallerCore.swift tests/InstallerCoreTests.swift -o build/installer-core-tests
build/installer-core-tests "$APP"
# Existing fake-CLI tests exercise protocol, timeout, retries, single-flight and
# foreground/background transitions. No real credentials or network are used.
"$APP/Contents/Resources/Python/bin/python3" -I -S -B -c 'import sys, unittest; suite=unittest.defaultTestLoader.discover(sys.argv[1], pattern="test_quota_reader.py"); result=unittest.TextTestRunner(verbosity=2).run(suite); sys.exit(not result.wasSuccessful())' "$PROJECT_DIR/tests"
if [[ "$mode" == --launchd ]]; then
    "$python_bin" - "$APP" "${previous_app:-$APP}" <<'PY'
from os import getuid
from pathlib import Path
from subprocess import DEVNULL, run
from tempfile import TemporaryDirectory
from uuid import uuid4
import sys

payload, previous = (str(Path(argument).resolve(strict=True)) for argument in sys.argv[1:])
with TemporaryDirectory(prefix='quota-launchd-verify-') as directory:
    binary = str(Path(directory) / 'launchd-recovery')
    run(['swiftc', 'QuotaLanguage.swift', 'InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift',
         'packaging/InstallerCore.swift', 'tests/LaunchdRecoveryTests.swift', '-o', binary], check=True)
    token = str(uuid4()).upper()
    target = f'gui/{getuid()}/com.wingsthy.quota-test.{token}'
    try:
        run([binary, payload, token, str(Path(directory) / 'home'), previous], check=True, timeout=60)
    finally:
        run(['/bin/launchctl', 'bootout', target], stdout=DEVNULL, stderr=DEVNULL)
        if run(['/bin/launchctl', 'print', target], stdout=DEVNULL, stderr=DEVNULL).returncode == 0:
            raise RuntimeError(f'Could not remove isolated launchd job {target}')
PY
fi
/usr/bin/codesign --verify --deep --strict "$INSTALLER"
printf 'Package validation passed.\n'
