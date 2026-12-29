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
ROOT="${CODEX_QUOTA_VERIFY_IMAGE_ROOT:-$PROJECT_DIR/build/distribution/image}"
APP="$ROOT/Codex Quota Overlay.app"
[[ -d "$APP" ]] || { printf 'Build the disk image first: ./package.sh\n' >&2; exit 1; }
"$python_bin" -I -B - "$ROOT" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
help_dir = root / '安装帮助 · Help'
import os
shortcut = root / 'Applications'
guide = '首装拖入 · 升级双击 · Read Me.txt'
assert {p.name for p in root.iterdir() if not p.name.startswith('.')} == {
    'Codex Quota Overlay.app', shortcut.name, guide, help_dir.name}
assert shortcut.is_symlink() and os.readlink(shortcut) == '/Applications'
assert (root / guide).read_bytes() == Path('packaging/DRAG_INSTALL.txt').read_bytes()
assert (help_dir / '只读启动检查 · Startup Check.txt').read_bytes() == Path('scripts/check-startup.sh').read_bytes()
assert (help_dir / '安装说明.txt').read_bytes() == Path('packaging/INSTALL.zh-CN.txt').read_bytes()
assert (help_dir / 'Installation Guide.txt').read_bytes() == Path('packaging/INSTALL.en.txt').read_bytes()
for name in ['LICENSE', 'PRIVACY.md', '安装说明.txt', 'Installation Guide.txt']:
    assert (help_dir / name).is_file(), name
PY
if [[ -z "${CODEX_QUOTA_VERIFY_IMAGE_ROOT:-}" ]]; then
  cmp packaging/FIRST_OPEN.txt "$ROOT/安装帮助 · Help/00 打不开？ · Can't Open.txt"
fi
[[ "$(/usr/libexec/PlistBuddy -c 'Print :QuotaDragInstall' "$APP/Contents/Info.plist")" == true ]]
"$python_bin" -B packaging/verify_runtime.py "$APP"
if [[ -z "${CODEX_QUOTA_VERIFY_IMAGE_ROOT:-}" ]]; then
  "$python_bin" -I -B tests/verify_beta_update.py "$APP"
fi
swiftc QuotaLanguage.swift InstallLifecycle.swift QuotaUpdates.swift QuotaImageInstall.swift tests/QuotaImageInstallTests.swift -o build/image-install-tests
build/image-install-tests "$APP" ${previous_app:+"$previous_app"}
swiftc QuotaLanguage.swift InstallLifecycle.swift QuotaCLISource.swift PythonRuntime.swift packaging/InstallerCore.swift tests/InstallerCoreTests.swift -o build/installer-core-tests
build/installer-core-tests "$APP"
# Existing fake-CLI tests exercise protocol, timeout, retries, single-flight and
# foreground/background transitions. No real credentials or network are used.
QUOTA_TEST_CLI_PYTHON="$("$python_bin" -c 'import sys; print(sys.executable)')" \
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
/usr/bin/codesign --verify --deep --strict "$APP"
printf 'Package validation passed.\n'
