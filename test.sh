#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
mode="${1:---unit}"
[[ "$mode" == --unit || "$mode" == --gui ]] || { printf 'Usage: ./test.sh [--unit|--gui]\n' >&2; exit 2; }
"$PROJECT_DIR/check-environment.sh" --test
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
if [[ "$mode" == --unit ]]; then "$PROJECT_DIR/build.sh"; fi
"$python_bin" - "$PROJECT_DIR" "$mode" <<'PY'
import pathlib, subprocess, sys, tempfile
root = pathlib.Path(sys.argv[1]); mode = sys.argv[2]
base = ['DiagnosticLog.swift', 'RoutineLogPolicy.swift']
placement = base + ['ComposerPlacement.swift']
suites = {
    'DiagnosticLog': ['DiagnosticLog.swift'],
    'RoutineLogPolicy': base,
    'Formatter': ['QuotaFormatter.swift'],
    'QuotaDisplayCache': ['QuotaFormatter.swift'],
    'Appearance': ['QuotaAppearance.swift'],
    'QuotaSetup': ['QuotaSetup.swift'],
    'PythonRuntime': ['PythonRuntime.swift'],
    'QuotaFeed': base + ['PythonRuntime.swift', 'QuotaFormatter.swift', 'QuotaFeed.swift'],
    'QuotaDiagnosticLog': base + ['PythonRuntime.swift', 'QuotaFormatter.swift', 'QuotaFeed.swift'],
    'ComposerPlacement': placement,
    'ComposerLookup': placement,
    'PlacementDiagnostics': placement,
    'ComposerCoordination': placement + ['ComposerEvents.swift'],
    'ComposerEvent': placement + ['ComposerEvents.swift'],
    'ForegroundIdentity': ['ForegroundIdentity.swift'],
    'PlacementTimer': ['PlacementTimer.swift'],
    'MainActivity': ['DiagnosticLog.swift', 'MainActivity.swift'],
    'BackgroundVisibility': ['DiagnosticLog.swift', 'BackgroundVisibility.swift'],
}
if mode == '--gui':
    suites = {'BackgroundWindowOrdering': ['DiagnosticLog.swift', 'BackgroundVisibility.swift']}
with tempfile.TemporaryDirectory(prefix='codex-quota-tests-') as directory:
    for name, sources in suites.items():
        binary = str(pathlib.Path(directory) / name)
        print('Testing ' + name, flush=True)
        subprocess.run(['swiftc'] + sources + ['tests/' + name + 'Tests.swift', '-o', binary], cwd=root, check=True)
        subprocess.run([binary], cwd=root, check=True)
# Keep process-timing tests sequential and away from concurrent Swift compilers.
if mode == '--unit':
    subprocess.run([sys.executable, '-m', 'unittest', 'discover', '-s', 'tests', '-v'], cwd=root, check=True)
PY
