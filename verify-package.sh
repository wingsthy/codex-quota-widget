#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
source scripts/environment.sh
python_bin="$(quota_find_python)"
APP="$PROJECT_DIR/build/distribution/image/Install Codex Quota.app/Contents/Resources/Payload/Codex Quota Overlay.app"
[[ -d "$APP" ]] || { printf 'Build the package first: ./package.sh\n' >&2; exit 1; }
"$python_bin" packaging/verify_runtime.py "$APP"
swiftc packaging/InstallerCore.swift tests/InstallerCoreTests.swift -o build/installer-core-tests
build/installer-core-tests "$APP"
# Existing fake-CLI tests exercise protocol, timeout, retries, single-flight and
# foreground/background transitions. No real credentials or network are used.
"$APP/Contents/Resources/Python/bin/python3" -I -S -B -c 'import sys, unittest; suite=unittest.defaultTestLoader.discover(sys.argv[1], pattern="test_quota_reader.py"); result=unittest.TextTestRunner(verbosity=2).run(suite); sys.exit(not result.wasSuccessful())' "$PROJECT_DIR/tests"
printf 'Package validation passed.\n'
