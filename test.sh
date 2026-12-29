#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
mode="${1:---unit}"
[[ "$mode" == --unit || "$mode" == --gui || "$mode" == --launchd ]] || { printf 'Usage: ./test.sh [--unit|--gui|--launchd]\n' >&2; exit 2; }
"$PROJECT_DIR/check-environment.sh" --test
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
if [[ "$mode" == --unit ]]; then CODEX_QUOTA_BUNDLE_PYTHON=0 "$PROJECT_DIR/build.sh"; fi
"$python_bin" - "$PROJECT_DIR" "$mode" <<'PY'
import os, pathlib, platform, plistlib, shutil, subprocess, sys, tempfile, uuid
root = pathlib.Path(sys.argv[1]); mode = sys.argv[2]
base = ['DiagnosticLog.swift', 'RoutineLogPolicy.swift']
placement = base + ['ComposerPlacement.swift']
installer_core = ['InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift', 'packaging/InstallerCore.swift']
swiftc = ['swiftc', '-target', platform.machine() + '-apple-macosx13.0', 'QuotaLanguage.swift']
payload = root / 'build/Codex Quota Overlay.app'
setup = ['InstallLifecycle.swift', 'QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift',
         'QuotaHistory.swift', 'QuotaTrendView.swift', 'QuotaCycleView.swift', 'QuotaStatusView.swift', 'QuotaSetup.swift']
suites = {
    'DiagnosticLog': ['DiagnosticLog.swift'],
    'RoutineLogPolicy': base,
    'Formatter': ['QuotaFormatter.swift'],
    'QuotaDisplayCache': ['QuotaFormatter.swift'],
    'Appearance': ['QuotaAppearance.swift'],
    'QuotaSetup': setup,
    'QuotaUpdates': ['InstallLifecycle.swift', 'QuotaUpdates.swift'],
    'QuotaImageInstall': ['InstallLifecycle.swift', 'QuotaUpdates.swift', 'QuotaImageInstall.swift'],
    'QuotaUsage': ['QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift'],
    'QuotaUsageNotifications': ['QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift', 'QuotaUsageNotifications.swift'],
    'QuotaHistory': ['QuotaFormatter.swift', 'QuotaAppearance.swift', 'QuotaUsage.swift', 'QuotaHistory.swift'],
    'OverlayInstance': ['OverlayInstance.swift'],
    'PythonRuntime': ['PythonRuntime.swift'],
    'SourceInstaller': installer_core,
    'InstallerCore': installer_core,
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
        'ComposerWindowRecovery': placement + ['PlacementTimer.swift', 'ComposerEvents.swift', 'BackgroundVisibility.swift'],
        'QuotaOverviewWindow': setup,
        'QuotaSettingsWindow': setup + ['DiagnosticLog.swift', 'PythonRuntime.swift', 'QuotaPreferences.swift', 'QuotaPreferencesWindow.swift',
                                       'QuotaUsageNotifications.swift', 'QuotaUpdates.swift', 'QuotaDiagnosticsWindow.swift'],
    }
with tempfile.TemporaryDirectory(prefix='codex-quota-tests-') as directory:
    if mode == '--unit':
        subprocess.run(swiftc + installer_core + ['packaging/Installer.swift', '-o', directory + '/QuotaInstaller'], check=True)
    if mode == '--launchd':
        suites = {'LaunchdRecovery': installer_core}
    for name, sources in suites.items():
        binary = str(pathlib.Path(directory) / name)
        print('Testing ' + name, flush=True)
        subprocess.run(swiftc + sources + ['tests/' + name + 'Tests.swift', '-o', binary], cwd=root, check=True)
        if name == 'QuotaImageInstall':
            subprocess.run([binary, payload], check=True, timeout=90)
            continue
        if name == 'InstallerCore':
            for case in ('--first-install-sources-only', '--saved-desktop-trust-only', '--first-open-only'):
                subprocess.run([binary, payload, case], env=dict(os.environ, QUOTA_TEST_SOURCE_PAYLOAD='1'), check=True, timeout=90)
            continue
        if name == 'LaunchdRecovery':
            token = str(uuid.uuid4()).upper()
            target = f'gui/{os.getuid()}/com.wingsthy.quota-test.{token}'
            try:
                subprocess.run([binary, payload, token, directory + '/home', payload],
                               env=dict(os.environ, QUOTA_TEST_SOURCE_PAYLOAD='1'), check=True, timeout=120)
            finally:
                subprocess.run(['/bin/launchctl', 'bootout', target], capture_output=True)
                if subprocess.run(['/bin/launchctl', 'print', target], capture_output=True).returncode == 0:
                    raise RuntimeError(f'Isolated test job still registered: {target}')
            continue
        subprocess.run([binary], cwd=root, check=True, timeout=60 if mode == '--gui' else None)
        if name == 'ComposerWindowRecovery':
            for scenario in ('foreground', 'moving', 'moving-cover', 'silent-editor',
                             'model-refresh', 'model-refresh-cover', 'model-missing', 'model-missing-cover',
                             'resizing', 'resizing-cover',
                             'host-race', 'host-race-cover', 'question-refresh', 'question-drag',
                             'first-resize', 'window-burst', 'window-burst-cover', 'window-burst-boundary',
                             'slow-card', 'slow-card-cover', 'card-footer', 'next-card', 'deep-card', 'split-card',
                             'card-native', 'narrow-card-sidebar',
                             'card-clearance', 'card-clearance-cover', 'card-retries', 'card-event-retries',
                             'card-drag-series', 'card-drag-series-cover',
                             'narrow-card-crowded', 'narrow-card-crowded-cover',
                             'narrow-card-rebuilt', 'narrow-card-rebuilt-cover',
                             'card-race-slow', 'card-race-slow-cover', 'narrow-card', 'narrow-card-cover',
                             'card-race', 'card-race-cover', 'card-race-missing', 'card-race-missing-cover',
                             'card-ancestor-burst', 'card-ancestor-burst-cover',
                             'persistent-ancestor', 'persistent-ancestor-cover', 'move-delivery', 'cross-display',
                             'window-delivery', 'window-shrink', 'continuous', 'continuous-cover'):
                subprocess.run([binary, '--check-' + scenario], cwd=root, check=True, timeout=12)
            hidden = subprocess.run([binary, '--verify-hidden-deadline'], cwd=root, capture_output=True, text=True, timeout=10)
            if hidden.returncode != 1 or 'Overlay remained invisible for 2 seconds' not in hidden.stderr or 'aligned=true' not in hidden.stderr:
                raise SystemExit(f'The visible-overlay deadline was not enforced: {hidden.stderr}')
            print('The two-second check rejects a located anchor with a hidden overlay.', flush=True)
        if name == 'QuotaOverviewWindow':
            subprocess.run([binary, '--first-install-ordering'], check=True, timeout=30)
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
