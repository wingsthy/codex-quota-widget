#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
mode="${1:---unit}"
[[ "$mode" == --unit || "$mode" == --gui ]] || { printf 'Usage: ./test.sh [--unit|--gui]\n' >&2; exit 2; }
"$PROJECT_DIR/check-environment.sh" --test
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
if [[ "$mode" == --unit ]]; then CODEX_QUOTA_BUNDLE_PYTHON=0 "$PROJECT_DIR/build.sh"; fi
"$python_bin" - "$PROJECT_DIR" "$mode" <<'PY'
import pathlib, plistlib, shutil, subprocess, sys, tempfile, uuid
root = pathlib.Path(sys.argv[1]); mode = sys.argv[2]
base = ['DiagnosticLog.swift', 'RoutineLogPolicy.swift']
placement = base + ['ComposerPlacement.swift']
setup = ['InstallLifecycle.swift', 'QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift',
         'QuotaHistory.swift', 'QuotaTrendView.swift', 'QuotaSetup.swift']
suites = {
    'DiagnosticLog': ['DiagnosticLog.swift'],
    'RoutineLogPolicy': base,
    'Formatter': ['QuotaFormatter.swift'],
    'QuotaDisplayCache': ['QuotaFormatter.swift'],
    'Appearance': ['QuotaAppearance.swift'],
    'QuotaSetup': setup,
    'QuotaUpdates': ['QuotaUpdates.swift'],
    'QuotaUsage': ['QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift'],
    'QuotaUsageNotifications': ['QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift', 'QuotaUsageNotifications.swift'],
    'QuotaHistory': ['QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift', 'QuotaHistory.swift'],
    'OverlayInstance': ['OverlayInstance.swift'],
    'PythonRuntime': ['PythonRuntime.swift'],
    'SourceInstaller': ['InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift', 'packaging/InstallerCore.swift'],
    'QuotaFeed': base + ['InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift', 'QuotaFormatter.swift', 'QuotaFeed.swift'],
    'QuotaDiagnosticLog': base + ['InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift', 'QuotaFormatter.swift', 'QuotaFeed.swift'],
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
    suites = {
        'BackgroundWindowOrdering': ['DiagnosticLog.swift', 'BackgroundVisibility.swift'],
        'ComposerWindowRecovery': placement + ['PlacementTimer.swift', 'ComposerEvents.swift'],
        'QuotaOverviewWindow': setup,
        'QuotaSettingsWindow': setup + ['DiagnosticLog.swift', 'PythonRuntime.swift', 'QuotaPreferences.swift', 'QuotaPreferencesWindow.swift',
                                       'QuotaUsageNotifications.swift', 'QuotaUpdates.swift', 'QuotaDiagnosticsWindow.swift'],
    }
with tempfile.TemporaryDirectory(prefix='codex-quota-tests-') as directory:
    for name, sources in suites.items():
        binary = str(pathlib.Path(directory) / name)
        print('Testing ' + name, flush=True)
        subprocess.run(['swiftc', 'QuotaLanguage.swift'] + sources + ['tests/' + name + 'Tests.swift', '-o', binary], cwd=root, check=True)
        subprocess.run([binary], cwd=root, check=True, timeout=60 if mode == '--gui' else None)
        if name == 'ComposerWindowRecovery':
            hidden = subprocess.run([binary, '--verify-hidden-deadline'], cwd=root, capture_output=True, text=True, timeout=10)
            if hidden.returncode != 1 or 'Overlay remained invisible for 2 seconds' not in hidden.stderr or 'aligned=true' not in hidden.stderr:
                raise SystemExit(f'The visible-overlay deadline was not enforced: {hidden.stderr}')
            print('The two-second check rejects a located anchor with a hidden overlay.', flush=True)
        if name == 'QuotaOverviewWindow':
            test_root = pathlib.Path(directory)
            def focus_app(title):
                app = test_root / f'{title}.app'
                executable = app / 'Contents/MacOS' / name
                executable.parent.mkdir(parents=True)
                shutil.copy2(binary, executable)
                (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundlePackageType': 'APPL', 'CFBundleExecutable': name, 'CFBundleName': title,
                    'CFBundleIdentifier': 'com.wingsthy.quota-focus-test.' + uuid.uuid4().hex,
                }))
                return app, executable

            _, editor = focus_app('Quota External Editor')
            for fixture in ('owned', 'external'):
                app, _ = focus_app(f'Quota {fixture.title()} Focus Test')
                receipt, output, errors = (test_root / f'{fixture}-{file}' for file in ('result', 'stdout', 'stderr'))
                try:
                    subprocess.run(['/usr/bin/open', '-n', '-W', '--stdout', str(output), '--stderr', str(errors),
                                    str(app), '--args', '--editor-focus', str(receipt), f'--{fixture}-only', str(editor)],
                                   cwd=root, check=True, timeout=45)
                finally:
                    for report in (output, errors):
                        if report.exists():
                            print(report.read_text(), end='', flush=True)
                if not receipt.is_file() or receipt.read_text() != 'passed\n':
                    raise SystemExit(f'The {fixture} editor did not confirm keyboard focus recovery.')
# Keep process-timing tests sequential and away from concurrent Swift compilers.
if mode == '--unit':
    subprocess.run([sys.executable, '-m', 'unittest', 'discover', '-s', 'tests', '-v'], cwd=root, check=True)
PY
