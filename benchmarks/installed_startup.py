"""Install a signed payload into a temporary home and verify startup."""
import argparse
import base64
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import fcntl
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import signal
from subprocess import DEVNULL, PIPE, Popen, TimeoutExpired, run
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time
from typing import NamedTuple, Optional
from uuid import UUID, uuid4


SERVER = '''import json
import os
from pathlib import Path
import sys
import time

assert sys.argv[1:] == ['app-server']
source_variant = os.environ.get('QUOTA_TEST_SOURCE')
account = str(Path(__file__).with_name('source-account')) if source_variant else ''
rollback_account = Path.home() / 'selected-account'
assert os.environ.get('CODEX_QUOTA_SOURCE') == 'custom'
if not rollback_account.is_dir():
    assert os.environ.get('CODEX_HOME') == account
trace = Path(__file__).with_name('requests.jsonl')
period = Path(__file__).with_name('period-reset')
rate_limit = Path(__file__).with_name('rate-limit')
request_trace = Path(__file__).with_name('quota-requests.jsonl')
history_user = Path(__file__).with_name('history-user')
history_identity = Path(__file__).with_name('history-identity.jsonl')
budget_reset = Path(__file__).with_name('budget-reset')
budget_unavailable = Path(__file__).with_name('budget-unavailable')
alias_test = Path(__file__).with_name('auth-alias-test')
for line in sys.stdin:
    request = json.loads(line)
    method = request['method']
    if method == 'initialize':
        result = {}
    elif method == 'initialized':
        continue
    elif method == 'account/read' and history_user.exists():
        assert request['params'] == {'refreshToken': False}
        user = history_user.read_text()
        with history_identity.open('a', encoding='utf-8') as output:
            output.write(json.dumps(user) + '\\n')
        result = {'userId': user, 'account': {'type': 'chatgpt', 'email': 'fixture-private@example.invalid'},
                  'workspaceRouting': {'chatgptAccountId': 'fixture-history-workspace'}}
        if user == 'fixture-history-unverified':
            result.pop('userId')
    else:
        assert method == 'account/rateLimits/read'
        assert request['params']['excludeResetCreditDetails'] is True
        with trace.open('a', encoding='utf-8') as output:
            output.write(json.dumps(method) + '\\n')
        if rollback_account.is_dir():
            active_home = os.environ.get('CODEX_HOME')
            state = 'unexpected'
            if active_home == '':
                state = 'default'
            elif active_home and Path(active_home).resolve() == rollback_account.resolve():
                state = 'selected'
            with Path(__file__).with_name('rollback-accounts.jsonl').open('a', encoding='utf-8') as output:
                output.write(json.dumps(state) + '\\n')
        now = int(time.time())
        used, reset = 18, now + 10800
        if source_variant:
            with Path(__file__).with_name('source-requests.jsonl').open('a', encoding='utf-8') as output:
                output.write(json.dumps(source_variant) + '\\n')
            if source_variant == 'rejected':
                print(json.dumps({'id': request['id'], 'result': {'rateLimits': {}}}), flush=True)
                continue
            used = 100
        timed_period = period.exists()
        rate_limited = rate_limit.exists()
        if (timed_period or rate_limited or history_user.exists() or budget_reset.exists()
                or alias_test.exists() or Path(__file__).with_name('observe-cadence').exists()):
            with request_trace.open('a', encoding='utf-8') as output:
                output.write(json.dumps(time.clock_gettime(time.CLOCK_MONOTONIC_RAW)) + '\\n')
        if timed_period or rate_limited:
            count = len(trace.read_text(encoding='utf-8').splitlines())
            if count == 2 and not (timed_period and Path(__file__).with_name('renew-on-next-read').exists()):
                if rate_limited:
                    time.sleep(1.3)
                status = '429 too many requests' if rate_limited else '503 service unavailable'
                error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://fixture.invalid/quota failed: ' + status}
                print(json.dumps({'id': request['id'], 'error': error}), flush=True)
                continue
            if timed_period:
                used, reset = (82, int(period.read_text())) if count == 1 else (100, now + 10800)
            elif count >= 3:
                used = min(20, 16 + count)
        weekly_reset = now + 345600
        weekly_used = 36
        if alias_test.exists() and (Path.home() / '.codex/auth.json').resolve().name == 'fixture-account-b':
            used, weekly_used = 77, 58
        if budget_reset.exists():
            if budget_unavailable.exists():
                error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://fixture.invalid/quota failed: 503 service unavailable'}
                print(json.dumps({'id': request['id'], 'error': error}), flush=True)
                continue
            weekly_reset, weekly_used = int(budget_reset.read_text()), 70
        if history_user.exists():
            used = {'fixture-history-A': 18, 'fixture-history-B': 43, 'fixture-history-unverified': 50}[history_user.read_text()]
            reset, weekly_reset = json.loads(Path(__file__).with_name('history-resets').read_text())
        result = {'rateLimits': {'planType': 'plus',
            'primary': {'usedPercent': used, 'windowDurationMins': 300, 'resetsAt': reset},
            'secondary': {'usedPercent': weekly_used, 'windowDurationMins': 10080, 'resetsAt': weekly_reset}}}
        if timed_period and Path(__file__).with_name('period-percent-missing').exists():
            del result['rateLimits']['primary']['usedPercent']
    print(json.dumps({'id': request['id'], 'result': result}), flush=True)
'''


def wait_for_startup(read_pid, path, token, version, placement='menuBarOnly', *, deadline=None):
    deadline = time.monotonic() + 8 if deadline is None else deadline
    observed = 'no startup report'
    while time.monotonic() < deadline:
        pid = read_pid()
        try:
            status = json.loads(path.read_text(encoding='utf-8'))
        except FileNotFoundError:
            time.sleep(0.05)
            continue
        if (UUID(status['token']) != token or (pid is not None and status['pid'] != pid) or
                status['version'] != version):
            raise RuntimeError('The startup report does not match the isolated launch')
        observed = f"placement={status['placement']}, reading={status['reading']}"
        if pid is not None and status['reading'] == 'available' and status['placement'] == placement:
            return pid
        time.sleep(0.05)
    raise RuntimeError(f'The app did not report a usable quota reading in {placement} mode ({observed})')


@contextmanager
def launch_fixture(arguments, environment, home, *, stdout=DEVNULL):
    with Popen(arguments, env=environment, cwd=home, stdin=DEVNULL, stdout=stdout, stderr=DEVNULL,
               start_new_session=True) as process:
        try:
            yield process
        finally:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=3)
            except TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=3)


def running_pid(process):
    if process.poll() is not None:
        raise RuntimeError(f'The signed app exited early with status {process.returncode}')
    return process.pid


def launchctl(*arguments, timeout=12, **options):
    return run(['/bin/launchctl', *arguments], timeout=timeout, **options)


def service_pid(target):
    result = launchctl('print', target, capture_output=True, text=True, check=True)
    pid = re.search(r'^\s*pid = (\d+)$', result.stdout, re.MULTILINE)
    return int(pid[1]) if pid else None


def remove_launchd_fixture(target):
    removal = launchctl('bootout', target, capture_output=True, text=True)
    deadline = time.monotonic() + 5
    # launchd can report success before it has removed an exiting job.
    while time.monotonic() < deadline:
        status = launchctl('print', target, capture_output=True, text=True, timeout=1)
        if status.returncode != 0:
            if 'Could not find service' in status.stderr:
                return
            raise RuntimeError(f'Could not verify removal of {target}: {status.stderr.strip()}')
        time.sleep(0.05)
    detail = removal.stderr.strip() or 'service still registered after bootout'
    raise RuntimeError(f'Could not remove isolated test service {target}: {detail}')


@contextmanager
def launchd_fixture(agent, arguments, environment, root):
    label = f'com.wingsthy.quota-startup-test.{uuid4()}'
    domain = f'gui/{os.getuid()}'
    target = f'{domain}/{label}'
    config = dict(agent, Label=label, ProgramArguments=arguments,
                  EnvironmentVariables=environment, WorkingDirectory=environment['HOME'])
    file = root / f'{label}.plist'
    with file.open('xb') as stream:
        plistlib.dump(config, stream)
    try:
        launchctl('bootstrap', domain, str(file), check=True)
        yield target
    finally:
        remove_launchd_fixture(target)


def check_reading(read_pid, launch_status, token, version, probe, environment, trace, *, show_window):
    pid = wait_for_startup(read_pid, launch_status, token, version)
    visibility = [] if show_window else ['--expect-no-status-window']
    run([str(probe), *visibility, str(pid)], env=environment, check=True, timeout=12)
    methods = [json.loads(line) for line in trace.read_text(encoding='utf-8').splitlines()]
    if methods != ['account/rateLimits/read']:
        raise RuntimeError('Expected one quota request during startup')


def check_startup_receipt_retry(agent, arguments, launch_status, token, version, probe, environment, root, trace):
    # A directory at the file path causes the real atomic receipt write to fail.
    launch_status.mkdir(mode=0o700)
    started = time.monotonic()
    with launchd_fixture(agent, arguments, environment, root) as target:
        pid = None
        while time.monotonic() < started + 3 and pid is None:
            pid = service_pid(target)
            if pid is None:
                time.sleep(0.05)
        if pid is None:
            raise RuntimeError('launchd did not start the isolated indicator')

        def original_pid():
            if service_pid(target) != pid:
                raise RuntimeError('launchd restarted or stopped the indicator during receipt recovery')
            return pid

        predicate = (f'processIdentifier == {pid} AND subsystem == "com.wingsthy.codex.quotaoverlay" '
                     'AND (category == "startup" OR eventMessage CONTAINS "quota-status")')
        states = set()
        while time.monotonic() < started + 5:
            original_pid()
            if trace.is_file() and trace.stat().st_size:
                logs = run(['/usr/bin/log', 'show', '--last', '1m', '--style', 'ndjson', '--predicate', predicate],
                           check=True, capture_output=True, text=True, timeout=4)
                for line in logs.stdout.splitlines():
                    try:
                        message = json.loads(json.loads(line)['eventMessage'])
                        states.add((message.get('event'), message.get('state')))
                    except (KeyError, TypeError, ValueError, AttributeError):
                        continue
                if {('operation-error', None), ('quota-status', 'available')} <= states:
                    break
            time.sleep(0.1)
        else:
            raise RuntimeError('Missing the actual receipt write failure or available reading while the path was blocked')
        print('The live indicator reported quota available and a receipt write error while the path was blocked.', flush=True)
        launch_status.rmdir()
        unblocked = time.monotonic()
        wait_for_startup(original_pid, launch_status, token, version, placement='paused', deadline=started + 8)
        recovered = time.monotonic()
        if recovered - started > 8:
            raise RuntimeError('The matching startup receipt was observed after the eight-second deadline')
        run([str(probe), '--expect-no-indicator-window', str(pid)], env=environment, check=True, timeout=8)
        if request_times(trace) != ['account/rateLimits/read']:
            raise RuntimeError('Receipt recovery should not issue an extra quota request')
        print(f'Signed {version} wrote the matched startup receipt {recovered - unblocked:.3f}s after unblocking '
              f'({recovered - started:.3f}s from launch), with one simulated quota request.', flush=True)


@contextmanager
def private_preferences_domain(app, prefix, environment):
    # The real installer has already checked and copied the signed payload.
    # Give the test copy a private preferences domain and no inherited AX grant.
    info = app / 'Contents/Info.plist'
    identifier = prefix + uuid4().hex
    bundle = plistlib.loads(info.read_bytes())
    bundle['CFBundleIdentifier'] = identifier
    info.write_bytes(plistlib.dumps(bundle))
    run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True)
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    try:
        yield identifier
    finally:
        run(['/usr/bin/defaults', 'delete', identifier], env=environment, stdout=DEVNULL, stderr=DEVNULL, timeout=5)
        # CFPrefs may leave an empty plist for the disposable domain on the host.
        preferences = Path.home() / 'Library/Preferences' / f'{identifier}.plist'
        if preferences.is_file() and not plistlib.loads(preferences.read_bytes()):
            preferences.unlink()


def check_first_run(agent, arguments, launch_status, token, version, probe, environment, trace, root):
    app = Path(arguments[0]).parents[2]
    with private_preferences_domain(app, 'com.wingsthy.quota-first-run-test.', environment):
        with launchd_fixture(agent, arguments, environment, root) as target:
            read_pid = lambda: service_pid(target)
            pid = wait_for_startup(read_pid, launch_status, token, version, placement='needsPermission')
            run([str(probe), '--select-first-run-menu-bar', str(pid)], env=environment, check=True, timeout=9)
            check_reading(read_pid, launch_status, token, version, probe, environment, trace, show_window=True)
        launch_status.unlink()
        trace.unlink()
        with launchd_fixture(agent, arguments, environment, root) as target:
            check_reading(lambda: service_pid(target), launch_status, token, version, probe, environment, trace,
                          show_window=False)
        print('The first-run choice survived relaunch with the same invitation, and each launch read quota once.')


def check_alert_permission(arguments, launch_status, token, version, probe, environment, home, trace):
    app = Path(arguments[0]).parents[2]
    usage = launch_status.parent / 'Usage'
    preferences = arguments.copy()
    index = preferences.index('-quotaAlertsEnabled')
    del preferences[index:index + 2]
    with private_preferences_domain(app, 'com.wingsthy.quota-alert-permission-test.', environment):
        for state in ('off', 'unavailable'):
            # A saved preference at launch checks status without asking for permission.
            launched = preferences if state == 'off' else [*preferences, '-quotaAlertsEnabled', 'YES']
            with launch_fixture(launched, environment, home) as process:
                pid = wait_for_startup(lambda: running_pid(process), launch_status, token, version)
                run([str(probe), '--alert-permission', str(pid), state], env=environment, check=True, timeout=14)
            if request_times(trace) != ['account/rateLimits/read']:
                raise RuntimeError('Changing the notification preference repeated or interrupted a quota query')
            if any((usage / name).exists() for name in ('identity.key', 'alerts.json')):
                raise RuntimeError('Alerts without notification permission created identity or delivery state')
            launch_status.unlink()
            trace.unlink()
    print('Neither launch created alert storage, and each received one simulated quota query.')


def check_display_pause(agent, arguments, launch_status, token, version, probe, environment, home, trace, root):
    app = Path(arguments[0]).parents[2]
    login = home / '.codex/auth.json'
    login.parent.mkdir(mode=0o700)
    login.write_text('{}', encoding='utf-8')
    login.chmod(0o600)

    @contextmanager
    def opened(placement):
        launch_status.unlink(missing_ok=True)
        with launchd_fixture(agent, arguments, environment, root) as target:
            read_pid = lambda: service_pid(target)
            pid = wait_for_startup(read_pid, launch_status, token, version, placement=placement)

            def check(action):
                run([str(probe), '--display-pause', str(pid), action], env=environment, check=True, timeout=16)
            yield check

    with private_preferences_domain(app, 'com.wingsthy.quota-pause-test.', environment) as identifier:
        with opened('needsPermission') as check:
            check('hour')
            saved = run(['/usr/bin/defaults', 'export', identifier, '-'], env=environment, check=True, capture_output=True)
            end = plistlib.loads(saved.stdout).get('quotaPauseUntil')
            if not isinstance(end, datetime) or not 3_580 <= (end - datetime.utcnow()).total_seconds() <= 3_600:
                raise RuntimeError('The one-hour pause did not persist an expiration one hour ahead')
        with opened('paused') as check:
            check('paused')
            check('resume')
            check('restart')
        with opened('needsPermission') as check:
            check('active')
        expires = (datetime.utcnow() + timedelta(seconds=8)).strftime('%Y-%m-%d %H:%M:%S +0000')
        run(['/usr/bin/defaults', 'write', identifier, 'quotaPauseUntil', '-date', expires],
            env=environment, check=True, timeout=4)
        with opened('paused') as check:
            check('expires')
    if request_times(trace) != ['account/rateLimits/read'] * 4:
        raise RuntimeError('Display pause or resume issued a quota read beyond the four initial requests')
    print('One-hour pause survived restart. Manual resume and pause until restart preserved quota, '
          'the restart pause ended after the next launch, and the timed pause expired automatically. '
          'All four starts made exactly one simulated request.')


def check_history(arguments, launch_status, token, version, probe, environment, home, root):
    account_a, account_b = 'fixture-history-A', 'fixture-history-B'
    unverified = 'fixture-history-unverified'
    user = root / 'history-user'
    user.write_text(account_a, encoding='utf-8')
    now = int(time.time())
    (root / 'history-resets').write_text(json.dumps([now + 10_800, now + 345_600]), encoding='utf-8')
    identities = root / 'history-identity.jsonl'
    trace = root / 'quota-requests.jsonl'
    usage = launch_status.parent / 'Usage'
    history, salt = usage / 'history.json', usage / 'identity.key'
    app = Path(arguments[0]).parents[2]
    with private_preferences_domain(app, 'com.wingsthy.quota-history-test.', environment):
        with quota_status_window(arguments, launch_status, token, version, probe, environment, home) as (process, refresh_ui):
            def window(action):
                run([str(probe), '--history-window', str(process.pid), action],
                    env=environment, check=True, timeout=22)

            def refresh(count):
                wait_for_cooldown(request_times(trace)[-1])
                refresh_ui('refresh')
                wait_for_requests(trace, process, count, quota_test_clock() + 5)

            def change_account(name, count):
                user.write_text(name, encoding='utf-8')
                replacement = home / '.codex/auth-next.json'
                replacement.write_text('{}', encoding='utf-8')
                replacement.chmod(0o600)
                replacement.replace(home / '.codex/auth.json')
                wait_for_requests(trace, process, count, quota_test_clock() + 12)

            def verify_cycles(accounts):
                raw = history.read_bytes()
                assert not history.stat().st_mode & 0o077 and not salt.stat().st_mode & 0o077
                assert not any(private in raw for private in (b'fixture-history-', b'fixture-private@'))
                cycles = json.loads(raw)['cycles']
                proofs = {name: hmac.digest(salt.read_bytes(),
                          b'codex-quota-usage-v1\0' + name.encode() + b'\0fixture-history-workspace', 'sha256').hex()
                          for name in accounts}
                assert {cycle['window']['account'] for cycle in cycles} == set(proofs.values())
                observed = {(cycle['window']['account'], cycle['window']['minutes']):
                            cycle['spans'][-1]['percent'] for cycle in cycles}
                assert observed == {(proofs[name], period): percent for name, reading in accounts.items()
                                    for period, percent in ((300, reading), (10_080, 64))}
                return raw

            window('enable')
            assert not history.exists() and not identities.exists(), 'History recorded before a verified read'
            refresh(2)
            refresh(3)
            window('first-trend')
            verify_cycles({account_a: 82})

            change_account(account_b, 4)
            refresh(5)
            window('switched-trend')
            previous = verify_cycles({account_a: 82, account_b: 57})
            change_account(unverified, 6)
            refresh(7)
            window('unverified-trend')
            assert history.read_bytes() == previous, 'An unverified quota read modified stored history'
            window('cancel-clear')
            assert history.read_bytes() == previous
            window('confirm-clear')
            assert not history.exists()
            window('disable')
            refresh(8)
            assert not history.exists(), 'History was recreated while disabled'
            # Cache unsuccessful identity confirmation for this unchanged scope, too.
            observed_identities = request_times(identities)
            assert observed_identities == [account_a, account_b, unverified], observed_identities
    print('The installed app kept both mock accounts separate and hid the trend for an unverified account. '
          'Cancelling preserved history; confirming deleted it, and disabling prevented further writes.')


def check_period_menu(arguments, launch_status, token, version, probe, environment, home, trace):
    app = Path(arguments[0]).parents[2]
    with private_preferences_domain(app, 'com.wingsthy.quota-period-test.', environment):
        with quota_status_window(arguments, launch_status, token, version, probe, environment, home) as (process, _):
            run([str(probe), '--period-menu', str(process.pid)], env=environment, check=True, timeout=38)
            if request_times(trace) != ['account/rateLimits/read']:
                raise RuntimeError('Changing menu bar display policy issued another quota request')
        launch_status.unlink()
        with launch_fixture(arguments, environment, home) as process:
            pid = wait_for_startup(lambda: running_pid(process), launch_status, token, version)
            run([str(probe), '--period-menu', str(pid), 'restored'], env=environment, check=True, timeout=7)
            if request_times(trace) != ['account/rateLimits/read'] * 2:
                raise RuntimeError('Expected exactly one quota request per fixture launch')
    print('The native picker used just the initial quota request, and the dual title survived restart.')


def signed_installer_executable(payload):
    installer = payload.parents[3]
    if installer / 'Contents/Resources/Payload' / payload.name != payload:
        raise RuntimeError('Point --payload inside the signed installer')
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(installer)], check=True)
    return installer / 'Contents/MacOS/QuotaInstaller'


def check_installer_preflight(payload, runtime, probe, environment, home, root):
    executable = signed_installer_executable(payload)
    trace, state = root / 'preflight-trace.txt', root / 'preflight-state'
    fixture = root / 'preflight-codex.py'
    fixture.write_text(f"""import sys
import time
from pathlib import Path

stage = Path({str(state)!r}).read_text()
args = sys.argv[1:]
with Path({str(trace)!r}).open('a') as log:
    log.write(stage + ' ' + ' '.join(args) + '\\n')
if args == ['--version']:
    print('codex-cli 1.0.0')
elif args == ['login', 'status']:
    if stage == 'timeout':
        time.sleep(12)
        sys.exit(1)
    if stage == 'signed-out':
        print('Not logged in')
        sys.exit(1)
    print('Logged in using API key' if stage == 'api-key' else 'Logged in using ChatGPT')
else:
    sys.exit(2)
""", encoding='utf-8')
    cli = root / 'preflight-codex'
    stages = ('signed-out', 'api-key', 'timeout', 'signed-in')
    with launch_fixture([str(executable), '--codex', str(cli)], environment, home) as installer:
        def confirm(stage):
            run([str(probe), '--installer-window', str(running_pid(installer)), str(executable), stage],
                env=environment, check=True, timeout=12)

        confirm('preflight-press')
        confirm('preflight-invalid-path')
        if trace.exists():
            raise RuntimeError('A missing executable unexpectedly launched a CLI')
        cli.write_text(f'#!/bin/sh\nexec {shlex.quote(str(runtime))} -I -S -B {shlex.quote(str(fixture))} "$@"\n',
                       encoding='utf-8')
        cli.chmod(0o700)
        for stage in stages:
            state.write_text(stage, encoding='utf-8')
            confirm('preflight-press')
            confirm('preflight-' + stage)
    expected = [f'{stage} {command}' for stage in stages for command in ('--version', 'login status')]
    if trace.read_text(encoding='utf-8').splitlines() != expected:
        raise RuntimeError('The graphical preflight duplicated a check or tried to read quota')
    support = home / 'Library/Application Support/Codex Quota Overlay'
    if any(path.exists() for path in (home / 'Applications', home / 'Library/LaunchAgents',
                                      support / 'pending-install.json')):
        raise RuntimeError('Checking sign-in modified the installation')
    print('The signed installer recovered from missing CLI, sign-out, API-key login and timeout. '
          'A ChatGPT login then passed without installing or reading quota.')


def check_npm_cli_startup(payload, version, probe, environment, home, root, preferences):
    if not any(os.access(path, os.X_OK) for path in ('/opt/homebrew/bin/node', '/usr/local/bin/node')):
        raise RuntimeError('This fixture needs Node in a standard Homebrew or local binary directory')
    cli = home / '.local/bin/codex'
    cli.parent.mkdir(parents=True)
    trace = root / 'npm-cli-requests.jsonl'
    cli.write_text(f'''#!/usr/bin/env node
const assert = require('node:assert/strict')
const fs = require('node:fs')
const args = process.argv.slice(2).join(' ')
if (args === '--version') console.log('codex-cli 1.0.0')
else if (args === 'login status') console.log('Logged in using ChatGPT')
else if (args === 'app-server') {{
  assert.equal(process.env.CODEX_QUOTA_SOURCE, 'standalone')
  require('node:readline').createInterface({{input: process.stdin}}).on('line', line => {{
    const request = JSON.parse(line)
    if (request.method === 'initialized') return
    let result = {{}}
    if (request.method !== 'initialize') {{
      assert.equal(request.method, 'account/rateLimits/read')
      fs.appendFileSync({json.dumps(str(trace))}, JSON.stringify(request.method) + '\\n')
      result = {{rateLimits: {{primary: {{usedPercent: 18, windowDurationMins: 300,
        resetsAt: Math.floor(Date.now() / 1000) + 3600}}}}}}
    }}
    console.log(JSON.stringify({{id: request.id, result}}))
  }})
}} else process.exit(2)
''', encoding='utf-8')
    cli.chmod(0o700)
    installer = signed_installer_executable(payload)
    run([str(installer), '--check-cli', '--standalone-cli'], env=environment, check=True, timeout=16)
    assert not trace.exists()
    run([str(probe), '--install-standalone-fixture', str(payload), str(cli)], env=environment, check=True, timeout=30)
    agent_path = home / 'Library/LaunchAgents/com.wingsthy.codex.quotaoverlay.plist'
    agent = plistlib.loads(agent_path.read_bytes())
    assert agent['EnvironmentVariables']['CODEX_QUOTA_SOURCE'] == 'standalone'
    saved_cli = Path(agent['EnvironmentVariables']['CODEX_QUOTA_CODEX'])
    assert saved_cli.resolve(strict=True) == cli.resolve(strict=True), 'The fixture did not select the isolated CLI'
    program = agent['ProgramArguments']
    token_argument = next(argument for argument in program if argument.startswith('--installation-launch='))
    token = UUID(token_argument.split('=', 1)[1])
    status = home / 'Library/Application Support/Codex Quota Overlay/launch-status.json'
    for already_installed in (False, True):
        if already_installed:
            agent['EnvironmentVariables']['PATH'] = f'{cli.parent}:/usr/bin:/bin:/usr/sbin:/sbin'
            agent_path.write_bytes(plistlib.dumps(agent))
            status.unlink()
        child_environment = environment if already_installed else environment | agent['EnvironmentVariables']
        with launch_fixture([program[0], token_argument, *preferences], child_environment, home) as process:
            wait_for_startup(lambda: running_pid(process), status, token, version)
            expected = 2 if already_installed else 1
            assert request_times(trace) == ['account/rateLimits/read'] * expected
    print('Signed installer preflight and component startup resolved Homebrew or local Node. '
          'An older saved PATH also resumed without changing the selected standalone CLI.')


def check_installer_concurrency(payload, runtime, probe, environment, home, root):
    executable = signed_installer_executable(payload)
    trace, retry = root / 'installer-preflights.txt', root / 'allow-retry'
    trace.touch()
    fixture = root / 'signed-out-codex.py'
    fixture.write_text(f'''import os
from pathlib import Path
import sys
import time

if sys.argv[1:] == ['--version']:
    print('codex-cli 1.0.0')
elif sys.argv[1:] == ['login', 'status']:
    with Path({str(trace)!r}).open('a') as log:
        log.write('login\\n')
    parent = os.getppid()
    deadline = time.monotonic() + 4.8
    while not Path({str(retry)!r}).exists() and time.monotonic() < deadline:
        if os.getppid() != parent:
            sys.exit(1)
        time.sleep(0.02)
    print('Not logged in')
    sys.exit(1)
else:
    sys.exit(1)
''', encoding='utf-8')
    cli = root / 'signed-out-codex'
    cli.write_text(f'#!/bin/sh\nexec {shlex.quote(str(runtime))} -I -S -B {shlex.quote(str(fixture))} "$@"\n',
                   encoding='utf-8')
    cli.chmod(0o700)
    arguments = [str(executable), '--codex', str(cli)]

    def inspect(process, state):
        run([str(probe), '--installer-window', str(running_pid(process)), str(executable), state],
            env=environment, check=True, timeout=4)

    with launch_fixture(arguments, environment, home) as first, launch_fixture(arguments, environment, home) as second:
        inspect(first, 'ready')
        inspect(second, 'ready')
        inspect(first, 'press')
        deadline = time.monotonic() + 4
        while not trace.stat().st_size and time.monotonic() < deadline:
            time.sleep(0.02)
        if trace.read_text().splitlines() != ['login']:
            raise RuntimeError('The first window did not reach login preflight')
        inspect(second, 'press')
        inspect(second, 'busy')
        if trace.read_text().splitlines() != ['login']:
            raise RuntimeError('Both installer windows reached preflight while the lock was held')
        lock_path = home / 'Library/Application Support/Codex Quota Overlay/install.flock'
        with lock_path.open('rb') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                first.kill()
                first.wait(timeout=3)
            else:
                raise RuntimeError('The first installer released the lock before force quit')
        retry.touch()
        inspect(second, 'press')
        inspect(second, 'signed-out')
        if trace.read_text().splitlines() != ['login', 'login']:
            raise RuntimeError('Expected exactly one new preflight after the first installer was killed')
    if any((home / path).exists() for path in ('Applications', 'Library/LaunchAgents',
           'Library/Application Support/Codex Quota Overlay/pending-install.json')):
        raise RuntimeError('The intentionally signed-out fixture must not stage or install the app')
    print('Two signed installer windows shared the lock. After the lock owner was killed, one retry reached login preflight.')


def check_native_install(project, payload, previous, cli, environment, root, *, legacy=False, retention=None,
                         unconfirmed=False, verify_composer=False, startup_only=False):
    binary = root / 'native-rollback'
    run(['/usr/bin/swiftc', 'QuotaLanguage.swift', 'InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift',
         'packaging/InstallerCore.swift', 'tests/LaunchdRecoveryTests.swift', '-o', str(binary)], cwd=project, check=True)
    identifier = str(uuid4()).upper()
    target = f'gui/{os.getuid()}/com.wingsthy.quota-test.{identifier}'
    try:
        options = []
        if retention:
            options = ['--retention-series', *map(str, retention)]
        elif legacy:
            options = ['--legacy']
            if verify_composer:
                options.append('--verify-upgraded-composer')
        elif unconfirmed:
            options = ['--expect-unconfirmed-startup']
        elif startup_only:
            options = ['--startup-only', str(signed_installer_executable(payload))]
        run([str(binary), str(payload), identifier, environment['HOME'], str(previous), str(cli), *options],
            env=environment, check=True, timeout=150 if retention else 75)
    finally:
        remove_launchd_fixture(target)
    trace = root / 'requests.jsonl'
    if unconfirmed:
        if trace.exists() and trace.read_bytes():
            raise RuntimeError('The unconfirmed first install issued a quota query')
        print('The unconfirmed first install issued no quota requests.')
        return
    requests = trace.read_text(encoding='utf-8').splitlines()
    expected = 13 if retention else 7
    if [json.loads(request) for request in requests] != ['account/rateLimits/read'] * expected:
        raise RuntimeError(f'Expected one quota read per fixture start, for {expected} total')
    if not legacy and retention is None:
        account_states = request_times(root / 'rollback-accounts.jsonl')
        if account_states != ['selected'] * 6 + ['default']:
            raise RuntimeError(f'Unexpected account directory selection during isolated upgrade: {account_states}')
        print('The initial version, both interrupted upgrades, both rollbacks and the completed upgrade used the saved '
              'nondefault account directory. The fresh installation after uninstall used its default.')
    print(f'Verified one simulated quota request per signed component start, for {expected} total.')


def check_display(probe, mode, pid, environment, *, arguments=(), timeout=5, stdout=None, check=True):
    result = run([str(probe), mode, str(pid), *arguments], env=environment, stdout=stdout, timeout=timeout)
    if result.returncode == 4:
        raise SystemExit(4)
    if check:
        result.check_returncode()


@contextmanager
def quota_status_window(arguments, launch_status, token, version, probe, environment, home, *, placement='menuBarOnly'):
    # The reader verifies the file's metadata, and the mock CLI never reads its bytes.
    login = home / '.codex/auth.json'
    login.parent.mkdir(mode=0o700)
    login.write_text('{}', encoding='utf-8')
    login.chmod(0o600)
    with launch_fixture(arguments, environment, home) as process:
        try:
            pid = wait_for_startup(lambda: running_pid(process), launch_status, token, version, placement=placement)
        except RuntimeError:
            if placement == 'aligned' and process.poll() is None:
                print('Startup did not confirm placement. Checking compositor order for the same process.', flush=True)
                check_display(probe, '--check-composer-window', process.pid, environment, check=False)
            raise

        def check(stage, *options, timeout=7, capture=False):
            result = run([str(probe), '--quota-lifecycle', str(pid), stage, *options], env=environment,
                         check=True, timeout=timeout, stdout=PIPE if capture else None, text=capture)
            return result.stdout

        yield process, check


def request_times(trace):
    try:
        return [json.loads(line) for line in trace.read_text(encoding='utf-8').splitlines() if line]
    except FileNotFoundError:
        return []


def quota_test_clock():
    # Some macOS Python builds give monotonic() a process-specific origin.
    return time.clock_gettime(time.CLOCK_MONOTONIC_RAW)


def wait_for_cooldown(last_request):
    remaining = last_request + 5.1 - quota_test_clock()
    if remaining > 5.1:
        raise RuntimeError('The mock request timestamp is ahead of the runner clock')
    if remaining > 0:
        time.sleep(remaining)


def wait_for_requests(trace, process, count, deadline):
    requests = request_times(trace)
    while len(requests) < count and quota_test_clock() < deadline:
        running_pid(process)
        time.sleep(0.15)
        requests = request_times(trace)
    if len(requests) != count:
        raise RuntimeError(f'Expected {count} quota queries, observed {len(requests)}')
    return requests


def check_quota_lifecycle(arguments, launch_status, token, version, probe, environment, home, root):
    reset = int(time.time()) + 12
    (root / 'period-reset').write_text(str(reset), encoding='utf-8')
    trace = root / 'quota-requests.jsonl'
    with quota_status_window(arguments, launch_status, token, version, probe, environment, home) as (process, check):
        footer_marker = 'Initial footer time: '
        result = check('reset', str(reset), timeout=15, capture=True)
        times = [line.removeprefix(footer_marker) for line in result.splitlines() if line.startswith(footer_marker)]
        for line in result.splitlines():
            if not line.startswith(footer_marker):
                print(line, flush=True)
        if len(times) != 1 or not times[0]:
            raise RuntimeError('The reset observation did not capture the original successful-read time')
        if len(request_times(trace)) != 1:
            raise RuntimeError('The local reset unexpectedly made another quota request')
        check('refresh')
        check('cached', times[0])
        requests = request_times(trace)
        if len(requests) != 2:
            raise RuntimeError('The mock must receive exactly one manual refresh')
        requests = wait_for_requests(trace, process, 3, requests[-1] + 65)
        retry_delay = requests[-1] - requests[-2]
        if not any(0 <= retry_delay - cadence <= 3 for cadence in (30, 60)):
            raise RuntimeError(f'Temporary error retry started after {retry_delay:.3f} seconds')
        check('renewed', times[0])
        wait_for_cooldown(requests[-1])
        (root / 'period-percent-missing').touch()
        check('refresh')
        check('unknown-period')
        if len(request_times(trace)) != 4:
            raise RuntimeError('Expected exactly one additional manual query for the missing percentage')
        print(f'Four quota reads: startup, a manual refresh, a scheduled retry after {retry_delay:.3f} seconds, '
              'and a final manual refresh with a missing field.')


def check_quota_auth_alias(arguments, launch_status, token, version, probe, environment, home, root):
    (root / 'auth-alias-test').touch()
    login = home / '.codex/auth.json'
    login.parent.mkdir(mode=0o700)
    account_a, account_b = (login.with_name(f'fixture-account-{name}') for name in ('a', 'b'))
    for account in (account_a, account_b):
        account.touch(mode=0o600)
    login.symlink_to(account_a)
    trace = root / 'quota-requests.jsonl'
    with launch_fixture(arguments, environment, home) as process:
        pid = wait_for_startup(lambda: running_pid(process), launch_status, token, version)
        run([str(probe), str(pid)], env=environment, check=True, timeout=7)
        if len(request_times(trace)) != 1:
            raise RuntimeError('The mock must receive one query before switching profiles')
        replacement = login.with_suffix('.new')
        replacement.symlink_to(account_b)
        switch_at = time.time()
        replacement.replace(login)
        run([str(probe), '--quota-lifecycle', str(pid), 'account-cleared', str(switch_at)],
            env=environment, check=True, timeout=4)
        requests = wait_for_requests(trace, process, 2, quota_test_clock() + 9)
        if requests[1] - requests[0] < 5:
            raise RuntimeError('Switching profiles bypassed the quota request cooldown')
        run([str(probe), '--quota-lifecycle', str(pid), 'account-replaced'],
            env=environment, check=True, timeout=5)
        if len(request_times(trace)) != 2:
            raise RuntimeError('Switching profiles must not queue extra quota queries')
        print(f'Exactly one query per profile. The interval between the two was {requests[1] - requests[0]:.3f}s.')


def cadence_state(start, end, states):
    before = next((index for index in range(len(states) - 1, -1, -1) if states[index][0] <= start), None)
    after = next((index for index, (stamp, _) in enumerate(states) if stamp >= end), None)
    if before is None or after is None:
        return None
    activity = states[before:after + 1]
    changes = []
    for (previous_stamp, previous), (stamp, active) in zip(activity, activity[1:]):
        if stamp - previous_stamp > 2.5:
            return None
        if active != previous:
            if stamp > end:
                return None
            changes.append((stamp, active))
    if not changes:
        return activity[0][1], False
    # The next background query is scheduled from the previous attempt.
    # Foreground transitions may trigger a freshness-based read.
    if len(changes) != 1:
        return None
    changed_at, active = changes[0]
    if active or end - changed_at < 5:
        return None
    return False, True


def observe_query_cadence(arguments, launch_status, token, version, probe, environment, home, root):
    (root / 'observe-cadence').touch()
    activity = root / 'activity.jsonl'
    requests = root / 'quota-requests.jsonl'
    expected = {True: 30, False: 60}
    observed = {}
    with activity.open('xb') as output:
        with launch_fixture([str(probe), '--observe-codex-activity'], environment, home, stdout=output) as observer:
            ready = quota_test_clock() + 4
            while not activity.stat().st_size:
                if observer.poll() is not None or quota_test_clock() >= ready:
                    raise RuntimeError('The live activity observer did not report its initial state')
                time.sleep(0.05)
            with quota_status_window(arguments, launch_status, token, version, probe, environment, home,
                                     placement='paused') as (process, _):
                run([str(probe), '--expect-no-indicator-window', str(process.pid)], env=environment, check=True, timeout=8)
                print('Collecting macOS foreground activity and simulated quota request times.', flush=True)
                deadline = quota_test_clock() + 150
                examined = 0
                while quota_test_clock() < deadline and len(observed) < len(expected):
                    running_pid(process)
                    if observer.poll() is not None:
                        raise RuntimeError('The live activity observer exited')
                    reads = request_times(requests)
                    states = request_times(activity)
                    for start, end in zip(reads[examined:], reads[examined + 1:]):
                        if not states or states[-1][0] < end:
                            break
                        examined += 1
                        state = cadence_state(start, end, states)
                        if state is None:
                            continue
                        active, transitioned = state
                        observed[active] = end - start
                        if abs(observed[active] - expected[active]) > 2:
                            raise RuntimeError(f'Cadence while Codex active={active}: {observed[active]:.3f}s')
                        method = 'after switching to background' if transitioned else f'while Codex active={active}'
                        print(f'Cadence {method}: {observed[active]:.3f}s', flush=True)
                    time.sleep(0.4)
    changes = sum(before[1] != after[1] for before, after in zip(states, states[1:]))
    print(f'Observed {changes} foreground/background transitions and {len(reads)} quota requests.', flush=True)
    missing = ["foreground" if state else "background" for state in expected if state not in observed]
    if missing:
        print(f'BLOCKED: No verifiable query interval observed for: {", ".join(missing)}.', flush=True)
        raise SystemExit(4)


MAX_OBSERVATION_GAP = 0.5


class VisibilityGap(NamedTuple):
    start: float
    last_missing: float
    visible_at: Optional[float]
    visible_before: Optional[float]

    @property
    def lower_bound(self):
        return self.last_missing - self.start

    @property
    def upper_bound(self):
        if self.visible_before is None or self.visible_at is None:
            return None
        return self.visible_at - self.visible_before


def foreground_observed(sample):
    return sample['active'] and 'width' in sample and not sample.get('exposureUnconfirmed', False)


def visible_layout_samples(samples):
    visible = [sample for sample in samples if foreground_observed(sample) and 'deltaX' in sample]
    if visible:
        return visible
    blockers = {sample.get('exposureBlocker', 'unknown') for sample in samples
                if sample['active'] and sample.get('exposureUnconfirmed', False)}
    if blockers:
        print(f'BLOCKED: No visible candidate sample. Unconfirmed exposure: {", ".join(sorted(blockers))}.', flush=True)
        raise SystemExit(4)
    raise RuntimeError('No foreground Codex window and visible candidate were sampled')


def visibility_gaps(samples):
    gaps = []
    missing_since = last_missing = None
    preceding_visible = visible_before = None
    for sample in samples:
        now = sample['time']
        observed = foreground_observed(sample)
        visible = observed and 'deltaX' in sample
        if missing_since is not None:
            interrupted = not observed or now - last_missing > MAX_OBSERVATION_GAP
            if interrupted or visible:
                resumption = now if visible and not interrupted else None
                gaps.append(VisibilityGap(missing_since, last_missing, resumption, visible_before))
                missing_since = last_missing = None
        if observed and not visible:
            if missing_since is None:
                missing_since = now
                visible_before = (preceding_visible if preceding_visible is not None
                                  and now - preceding_visible <= MAX_OBSERVATION_GAP else None)
            last_missing = now
        preceding_visible = now if visible else None
    if missing_since is not None:
        gaps.append(VisibilityGap(missing_since, last_missing, None, visible_before))
    return gaps


def check_resize_samples(samples, events):
    card_modes = {'question-card', 'question-card-without-footer'}
    footer_modes = {'native-ring', 'model-button'}
    attachments = [(elapsed, event.get('state')) for elapsed, event in events if event.get('event') == 'attachment']
    last_card = max((elapsed for elapsed, state in attachments if state in card_modes), default=-float('inf'))
    footer = next((elapsed for elapsed, state in attachments if state in footer_modes and elapsed > last_card), None)
    if footer is None:
        raise RuntimeError('No ordinary composer attachment was confirmed before the resize.')
    after = [s for s in samples if s['time'] > footer + 1 and foreground_observed(s)]
    if not after or 'deltaX' not in after[0]:
        raise RuntimeError('The candidate was not visible before the ordinary resize.')
    initial = after[0]['width']
    if not any(s['width'] <= initial - 24 for s in after):
        raise RuntimeError('No shortening of at least 24pt at the ordinary composer.')
    minimum = min(after, key=lambda s: s['width'])
    restored = next((s for s in after if s['time'] > minimum['time'] and s['width'] >= initial - 8), None)
    if restored is None:
        raise RuntimeError('No return to the starting width during the resize observation.')
    start = next(s['time'] for s in after if s['width'] != initial)
    end = restored['time'] + 2
    previous = next(s for s in reversed(samples) if s['time'] < start)
    episode = [previous] + [s for s in samples if start <= s['time'] <= end]
    if samples[-1]['time'] < end or any(not foreground_observed(s) for s in episode):
        raise RuntimeError('Foreground resize exposure was interrupted or could not be confirmed.')
    if any(after['time'] - before['time'] > MAX_OBSERVATION_GAP for before, after in zip(episode, episode[1:])):
        raise RuntimeError('The resize samples were interrupted; continuous visibility could not be checked.')
    if any(start <= elapsed <= end and
           ((event.get('event') == 'placement-reason' and event.get('state') == 'sidebar-covered') or
            (event.get('event') == 'attachment' and event.get('state') in card_modes))
           for elapsed, event in events):
        raise RuntimeError('A card or sidebar covered the ordinary resize observation.')
    gaps = visibility_gaps(episode)
    longest = max(gaps, key=lambda gap: gap.lower_bound, default=None)
    lower_bound = longest.lower_bound if longest else 0
    offsets = [s['deltaX'] for s in episode if 'deltaX' in s]
    if not offsets or max(offsets) - min(offsets) <= 1:
        raise RuntimeError('The visible indicator did not follow and settle during the resize.')
    print(f'Ordinary resize: {initial} → {minimum["width"]} → {restored["width"]}pt, '
          f'horizontal movement {max(offsets) - min(offsets)}pt; '
          f'final horizontal offset {offsets[-1] - after[0]["deltaX"]}pt; '
          f'longest confirmed window observation gap at least {lower_bound:.3f}s.', flush=True)
    if longest and lower_bound > 2:
        start, end = longest.start, longest.visible_at or longest.last_missing
        recovery = {
            (event.get('reason'), event.get('anchor'), event.get('outcome'))
            for elapsed, event in events
            if start <= elapsed <= end and event.get('event') == 'placement-recovery'
            and event.get('state') == 'result'
        }
        print('Results during the resize gap:', recovery, flush=True)
        raise RuntimeError('WindowServer observed more than two seconds without the indicator. Review anchor exposure and recovery logs.')
    if gaps and gaps[-1].visible_at is None:
        raise RuntimeError('The indicator was still absent at the end of the resize observation.')
    if any(gap.upper_bound is None or gap.upper_bound > 2 for gap in gaps):
        raise RuntimeError('The samples do not bound the visibility loss to two seconds. The resize timing is inconclusive.')


class SidebarRecoveryBounds(NamedTuple):
    upper: list[float]
    confirmed_missing: list[float]


def verified_sidebar_attachment(event):
    return (event.get('outcome') == 'aligned' and event.get('sidebar') == 'false'
            and event.get('ordered') == 'true' and event.get('interrupted') == 'false'
            and event.get('editor') == 'true' and event.get('fresh_anchor') == 'true'
            and event.get('question') is None and event.get('anchor') in ('native-ring', 'model-button'))


def sidebar_recovery_bounds(samples, events):
    results = [(int(event['lookup_at_ms']) / 1000, int(event['result_at_ms']) / 1000, event)
               for _, event in events if event.get('event') == 'placement-recovery' and event.get('state') == 'result'
               and all(str(event.get(key, '')).isdigit() for key in ('lookup_at_ms', 'result_at_ms'))]
    results.sort(key=lambda result: result[1])
    samples = [sample for sample in samples if 'sampleUptime' in sample]
    last_hit = {}
    bounds = SidebarRecoveryBounds(upper=[], confirmed_missing=[])
    for index, (lookup_at, result_at, event) in enumerate(results):
        episode = event.get('episode')
        if not str(episode).isdigit():
            continue
        generation = event.get('window_generation')
        previous_hit = last_hit.get(episode)
        if event.get('question') is not None or (previous_hit is not None and previous_hit[2] != generation):
            last_hit.pop(episode, None)
        if result_at < lookup_at or event.get('interrupted') != 'false' or event.get('question') is not None:
            continue
        if event.get('sidebar') == 'true' and event.get('sidebar_hit') == 'true' and event.get('ordered') == 'false':
            last_hit[episode] = (lookup_at, result_at, generation)
            continue
        if event.get('outcome') != 'aligned':
            continue
        hit = last_hit.pop(episode, None)
        if hit is None or hit[1] > lookup_at or not verified_sidebar_attachment(event):
            continue
        # Use the start of the last lookup that actually hit the side chat.
        # It precedes release of the obstruction and provides a conservative upper bound.
        # Bracket the hit with compositor observations. Samples starting after
        # the hit cannot rule out a window switch in between.
        before_hit = next((index for index in range(len(samples) - 1, -1, -1)
                           if samples[index]['sampleUptime'] <= hit[0]), None)
        if before_hit is None:
            continue
        observations = samples[before_hit:]
        hidden = next((index for index, sample in enumerate(observations)
                       if hit[1] <= sample['sampleUptime'] <= result_at and 'deltaX' not in sample), None)
        if hidden is None or observations[hidden]['sampleUptime'] - hit[1] > MAX_OBSERVATION_GAP:
            continue
        # Stop at the start of a later conflicting lookup, even when it is
        # logged under a different recovery episode or has already finished.
        interrupted_at = min((later_start for later_start, _, later in results[index + 1:]
                              if later.get('window_generation') != generation
                              or later.get('episode') not in (None, episode) or not verified_sidebar_attachment(later)),
                             default=float('inf'))
        window = observations[hidden].get('hostWindow')
        read_ms = str(event.get('read_ms', ''))
        # Lookup start and elapsed time are both truncated to milliseconds.
        # Rounding their sum up by two milliseconds cannot start the clock
        # before the pass that confirmed the main anchor and a clear slot.
        validated_by = min(lookup_at + (int(read_ms) + 2) / 1000, result_at) if read_ms.isdigit() else result_at
        previous_at = first_missing = last_missing = None
        for sample_index, sample in enumerate(observations):
            stamp = sample['sampleUptime']
            if (window is None or sample.get('hostWindow') != window or not foreground_observed(sample)
                    or stamp >= interrupted_at or (previous_at is not None and stamp - previous_at > MAX_OBSERVATION_GAP)):
                break
            previous_at = stamp
            if sample_index < hidden:
                continue
            if 'deltaX' in sample:
                if stamp >= result_at:
                    bounds.upper.append(stamp - hit[0])
                break
            if stamp >= validated_by:
                if first_missing is None:
                    first_missing = stamp
                last_missing = stamp
        if first_missing is not None and last_missing is not None:
            bounds.confirmed_missing.append(last_missing - first_missing)
    return bounds


def check_sidebar_recovery_samples(samples, events):
    bounds = sidebar_recovery_bounds(samples, events)
    longest_missing = max(bounds.confirmed_missing, default=0)
    if longest_missing > 2:
        print(f'Indicator remained absent for at least {longest_missing:.3f}s after the verified anchor.', flush=True)
        raise RuntimeError('The verified anchor had no visible indicator for more than two seconds.')
    if not bounds.upper:
        print('BLOCKED: No fresh sidebar hit, hidden observation and visible reattachment were matched in one foreground window.', flush=True)
        raise SystemExit(4)
    print('Sidebar recovery upper bounds from the last fresh cover hit to verified visibility: '
          + ', '.join(f'{elapsed:.3f}s' for elapsed in bounds.upper), flush=True)
    if max(bounds.upper) > 2:
        print('BLOCKED: The last cover hit is too early to decide the two-second deadline. '
              'Independently verify when the anchor became exposed before classifying a regression.', flush=True)
        raise SystemExit(4)


def observe_composer_layout(arguments, launch_status, token, version, probe, environment, home, root, *,
                            verify_resize=False, verify_sidebar_recovery=False):
    activity = root / 'composer-layout.jsonl'
    launch_status.with_name('diagnostics.json').write_text('{"placementRecoveryMinutes":2}', encoding='utf-8')
    with quota_status_window(arguments, launch_status, token, version, probe, environment, home,
                             placement='aligned') as (process, _), activity.open('xb') as output:
        print('The candidate is aligned. Collecting compositor samples for up to 100 seconds.', flush=True)
        check_display(probe, '--observe-composer-layout', process.pid, environment, stdout=output, timeout=108)
        predicate = f'processIdentifier == {process.pid} AND subsystem == "com.wingsthy.codex.quotaoverlay"'
        result = run(['/usr/bin/log', 'show', '--last', '3m', '--style', 'ndjson', '--predicate', predicate],
                     check=True, capture_output=True, timeout=14)
    samples = request_times(activity)
    visible = visible_layout_samples(samples)
    foreground = [sample for sample in samples if foreground_observed(sample)]
    widths = sorted({sample['width'] for sample in foreground})
    displacements = [sample['deltaX'] for sample in visible]
    longest = max(visibility_gaps(samples), key=lambda gap: gap.lower_bound, default=None)
    max_gap = longest.lower_bound if longest else 0
    gap_bounds = (longest.start, longest.visible_at or longest.last_missing) if longest else None
    unknown_samples = sum(sample.get('exposureUnconfirmed', False) for sample in samples)
    print(f'Sampled {len(foreground)} foreground windows at {len(widths)} distinct widths ({widths[0]}–{widths[-1]}pt). '
          f'Candidate horizontal displacement ranged from {min(displacements)} to {max(displacements)}pt. '
          f'Longest observed foreground gap without an in-window candidate: at least {max_gap:.3f}s. '
          f'{unknown_samples} foreground samples lacked confirmed exposure. '
          'Compositor gaps alone do not establish when an eligible composer anchor became visible.', flush=True)
    if longest and longest.visible_at is None:
        print('The longest gap ended at the last confirmed sample. Exposure after that sample is unknown.', flush=True)
    origin = samples[0]['timeOrigin']
    states = {}
    card_times = []
    events = []
    for line in result.stdout.splitlines():
        row = json.loads(line)
        try:
            stamp = datetime.strptime(row['timestamp'], '%Y-%m-%d %H:%M:%S.%f%z').timestamp()
            message = json.loads(row['eventMessage'])
        except (KeyError, TypeError, ValueError):
            continue
        elapsed = stamp - origin
        if not isinstance(message, dict):
            continue
        events.append((elapsed, message))
        if message.get('event') == 'attachment' and message.get('state') == 'question-card-without-footer':
            if 0 <= elapsed <= samples[-1]['time']:
                card_times.append(round(elapsed, 3))
        if gap_bounds is None or not gap_bounds[0] - 0.3 <= elapsed <= gap_bounds[1] + 0.3:
            continue
        if message.get('event') == 'placement-recovery':
            state = (message.get('state'), message.get('trigger'), message.get('reason'),
                     message.get('outcome'), message.get('question'))
        elif message.get('event') in ('placement', 'placement-reason'):
            state = (message['event'], message['state'])
        else:
            continue
        states[state] = states.get(state, 0) + 1
    print('Question card placements without footer anchors, seconds after collection began:', card_times, flush=True)
    if gap_bounds is not None and max_gap >= 0.2:
        start, end = gap_bounds
        gap = [sample for sample in foreground if start <= sample['time'] <= end]
        size_changes = sum((a['width'], a['height']) != (b['width'], b['height']) for a, b in zip(gap, gap[1:]))
        print(f'Size changes within longest gap: {size_changes}; start after collection: {start:.3f}s', flush=True)
        print('Placement state counts in the longest gap:', states, flush=True)
    if verify_resize:
        check_resize_samples(samples, sorted(events, key=lambda item: item[0]))
    if verify_sidebar_recovery:
        check_sidebar_recovery_samples(samples, events)


def check_quota_rate_control(arguments, launch_status, token, version, probe, environment, home, root):
    (root / 'rate-limit').touch()
    trace = root / 'quota-requests.jsonl'
    with quota_status_window(arguments, launch_status, token, version, probe, environment, home) as (process, check):
        check('refresh-burst')
        check('cooldown')
        startup, = request_times(trace)
        wait_for_cooldown(startup)

        check('refresh-burst')
        check('limited')
        _, limited = request_times(trace)
        if limited - startup < 5:
            raise RuntimeError('The manual refresh bypassed the request cooldown')
        wait_for_cooldown(limited)

        check('refresh')
        check('deferred')
        if len(request_times(trace)) != 2:
            raise RuntimeError('Manual refresh bypassed HTTP 429 backoff')
        _, _, retry = wait_for_requests(trace, process, 3, limited + 65)
        if not 60 <= retry - limited <= 63:
            raise RuntimeError(f'HTTP 429 was retried after {retry - limited:.3f} seconds')
        check('recovered')
        wait_for_cooldown(retry)

        check('refresh')
        check('refreshed')
        _, _, _, refreshed = request_times(trace)
        if refreshed - retry < 5:
            raise RuntimeError('The refresh after recovery bypassed the request cooldown')
        print(f'HTTP 429 retry after {retry - limited:.3f} seconds. No queued reads, and manual refresh worked again.')


def check_daily_budget(arguments, launch_status, token, version, probe, environment, home, root):
    reset = root / 'budget-reset'
    reset.write_text(str(int(time.time()) + 72 * 3600), encoding='utf-8')
    trace = root / 'quota-requests.jsonl'
    with quota_status_window(arguments, launch_status, token, version, probe, environment, home) as (process, check):
        check('budget-daily')
        startup, = request_times(trace)
        wait_for_cooldown(startup)

        boundary = int(time.time()) + 6
        reset.write_text(str(boundary + 86_400), encoding='utf-8')
        check('refresh')
        _, before_boundary = wait_for_requests(trace, process, 2, quota_test_clock() + 4)
        check('budget-boundary', str(boundary), timeout=13)
        if len(request_times(trace)) != 2:
            raise RuntimeError('The weekly budget boundary issued an extra quota request')

        wait_for_cooldown(before_boundary)
        (root / 'budget-unavailable').touch()
        check('refresh')
        check('budget-cached')
        if len(request_times(trace)) != 3:
            raise RuntimeError('Expected only startup and two manual quota queries')
    print('Verified the 72-hour budget, automatic transition below 24 hours, and cache suppression.')


def check_source_repair(arguments, launch_status, token, version, probe, environment, home, root, agent_path, runtime, cli):
    account = root / 'source-account'
    account.mkdir(mode=0o700)
    agent = plistlib.loads(agent_path.read_bytes())
    agent['EnvironmentVariables']['CODEX_HOME'] = str(account)
    agent_path.write_bytes(plistlib.dumps(agent))
    original = agent_path.read_bytes()
    cli.unlink()

    def replacement(variant):
        mock = root / f'test-quota-cli-{variant}-{uuid4().hex[:8]}'
        mock.write_text(f'''#!/bin/sh
case "$*" in
  --version) echo 'codex-cli 1.0.0' ;;
  'login status') echo 'Logged in using ChatGPT' ;;
  app-server) export QUOTA_TEST_SOURCE={variant}; exec {shlex.quote(str(runtime))} -I -S -B {shlex.quote(str(root / 'app_server.py'))} "$@" ;;
  *) exit 1 ;;
esac
''', encoding='utf-8')
        mock.chmod(0o700)
        return mock

    rejected, accepted = (replacement(variant) for variant in ('rejected', 'accepted'))

    def check(process, state, selection=None):
        extra = [str(selection)] if selection is not None else []
        run([str(probe), '--source-repair', str(running_pid(process)), state, *extra],
            env=environment, check=True, timeout=24)

    with launch_fixture(arguments, environment, home) as process:
        check(process, 'cancel', accepted)
        if agent_path.read_bytes() != original:
            raise RuntimeError('Cancelling the file picker changed the source configuration')
        check(process, 'reject', rejected)
        if agent_path.read_bytes() != original:
            raise RuntimeError('Rejecting an unusable source changed the source configuration')
        check(process, 'accept', accepted)
        wait_for_startup(lambda: running_pid(process), launch_status, token, version)
        check(process, 'repaired')
    saved = plistlib.loads(agent_path.read_bytes())
    saved_env = saved.pop('EnvironmentVariables')
    agent.pop('EnvironmentVariables')
    if Path(saved_env.get('CODEX_QUOTA_CODEX', '')).resolve() != accepted.resolve():
        raise RuntimeError('Repair did not save the accepted executable')
    if saved_env.get('CODEX_HOME') != str(account) or saved_env.get('CODEX_QUOTA_SOURCE') != 'custom':
        raise RuntimeError('Repair changed the account home or selected source type')
    if saved != agent:
        raise RuntimeError('Repair changed non-source launch settings')
    launch_status.unlink(missing_ok=True)
    with launch_fixture(arguments, environment, home) as process:
        wait_for_startup(lambda: running_pid(process), launch_status, token, version)
        check(process, 'repaired')
    attempts = (root / 'source-requests.jsonl').read_text(encoding='utf-8').splitlines()
    if [json.loads(attempt) for attempt in attempts] != ['rejected', 'accepted', 'accepted', 'accepted']:
        raise RuntimeError('Each replacement must be checked once, and only the accepted source may become the live reader')
    print('The signed app chose both files through the native picker, preserved settings on rejection, '
          'and displayed the accepted 0% reading both immediately and after restart.')


@contextmanager
def desktop_usage_fixture(account, trace):
    account.mkdir(mode=0o700)
    access_token = 'quota-loopback-fixture'
    account_id = 'quota-fixture-account'
    release_recovery = Event()
    requests = []

    class UsageHandler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if (self.path != '/api/codex/usage'
                    or self.headers.get('Authorization') != f'Bearer {access_token}'
                    or self.headers.get('ChatGPT-Account-Id') != account_id):
                self.send_error(404)
                return
            requests.append(quota_test_clock())
            with trace.open('a', encoding='utf-8') as stream:
                stream.write(json.dumps(requests[-1]) + '\n')
            if len(requests) == 2 and not release_recovery.wait(timeout=3):
                self.send_error(504)
                return
            used = {1: 82, 2: 37, 3: 100}.get(len(requests))
            if used is None:
                self.send_error(429)
                return
            now = int(time.time())
            body = json.dumps({
                'account_id': account_id, 'user_id': 'quota-fixture-user', 'plan_type': 'plus',
                'rate_limit': {'allowed': used < 100, 'limit_reached': used == 100,
                               'primary_window': {'used_percent': used, 'limit_window_seconds': 18000,
                                                  'reset_after_seconds': 3000, 'reset_at': now + 3000}},
            }).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def encode(value):
        return base64.urlsafe_b64encode(json.dumps(value).encode()).decode().rstrip('=')

    with HTTPServer(('127.0.0.1', 0), UsageHandler) as server:
        address = f'http://127.0.0.1:{server.server_port}'
        # Isolate local app-server storage and reject any proxied external destination.
        (account / 'config.toml').write_text(
            f'chatgpt_base_url = "{address}"\ncli_auth_credentials_store = "file"\n'
            '[analytics]\nenabled = false\n', encoding='utf-8'
        )
        claims = {'email': 'fixture@example.invalid', 'exp': int(time.time()) + 3600,
                  'https://api.openai.com/auth': {'chatgpt_account_id': account_id,
                                                 'chatgpt_user_id': 'quota-fixture-user',
                                                 'chatgpt_plan_type': 'plus'}}
        login = account / 'auth.json'
        login.touch(mode=0o600)
        login.write_text(json.dumps({
            'auth_mode': 'chatgpt', 'last_refresh': datetime.now(timezone.utc).isoformat(),
            'tokens': {'id_token': f'{encode({"alg": "none"})}.{encode(claims)}.fixture-signature',
                       'access_token': access_token, 'refresh_token': 'fixture-no-refresh',
                       'account_id': account_id},
        }), encoding='utf-8')
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield login, release_recovery, {'HTTP_PROXY': address, 'HTTPS_PROXY': address, 'ALL_PROXY': address,
                                           'NO_PROXY': '127.0.0.1'}
        finally:
            release_recovery.set()
            server.shutdown()
            worker.join(timeout=4)


def check_desktop_source_recovery(arguments, launch_status, token, version, probe, environment, home, root, agent_path, cli,
                                  *, verify_fast_recovery):
    trusted = run([str(probe), '--trusted-desktop-cli'], env=environment, capture_output=True,
                  text=True, check=True, timeout=14)
    official_cli = Path(trusted.stdout.strip()).resolve(strict=True)
    account = root / 'desktop-account'
    trace = root / 'desktop-usage.jsonl'
    cli.unlink()
    cli.symlink_to(official_cli)
    agent = plistlib.loads(agent_path.read_bytes())
    agent['EnvironmentVariables'].update(CODEX_HOME=str(account), CODEX_QUOTA_SOURCE='desktop')
    agent_path.write_bytes(plistlib.dumps(agent))
    original = agent_path.read_bytes()
    system_bin = '/usr/bin:/bin:/usr/sbin:/sbin'
    agent['EnvironmentVariables'].update(CODEX_QUOTA_CODEX=str(official_cli),
                                         PATH=f'{official_cli.parent}:{system_bin}')

    with desktop_usage_fixture(account, trace) as (login, release_recovery, proxy):
        isolated_environment = environment | proxy
        launch_started = quota_test_clock()
        with launch_fixture(arguments, isolated_environment, home) as process:
            pid = wait_for_startup(lambda: running_pid(process), launch_status, token, version, placement='paused')
            first_read = quota_test_clock() - launch_started
            run([str(probe), '--expect-no-indicator-window', str(pid)], env=environment, check=True, timeout=8)
            if len(request_times(trace)) != 1 or agent_path.read_bytes() != original:
                raise RuntimeError('The working desktop path did not stay selected for the initial quota read')
            print(f'The signed app read quota through the original desktop CLI path after {first_read:.3f}s.', flush=True)

            # Replace the fixture path with an executable that only writes a
            # marker. Reconnect by replacing the synthetic auth file. The
            # real CLI and real account directory are untouched.
            cli.unlink()
            executed = root / 'unverified-executable-ran'
            cli.write_text(f'#!/bin/sh\ntouch {shlex.quote(str(executed))}\nexit 9\n', encoding='utf-8')
            cli.chmod(0o700)
            replacement = login.with_suffix('.new')
            replacement.touch(mode=0o600)
            replacement.write_bytes(login.read_bytes())
            started = quota_test_clock()
            replacement.replace(login)
            try:
                reads = wait_for_requests(trace, process, 2, started + (15 if verify_fast_recovery else 68))
            except RuntimeError:
                if verify_fast_recovery:
                    print('Desktop source did not reconnect within 15 seconds.', flush=True)
                raise
            if executed.exists():
                raise RuntimeError('The reader started the unverified desktop CLI fixture')
            if agent_path.read_bytes() != original:
                raise RuntimeError('The app saved the replacement before receiving a valid quota response')
            release_recovery.set()
            # The startup receipt only covers the first ten seconds. The live
            # reader's saved source and quota-status transitions verify recovery.
            deadline = quota_test_clock() + 4
            while True:
                saved = plistlib.loads(agent_path.read_bytes())
                if saved == agent:
                    break
                if quota_test_clock() >= deadline:
                    raise RuntimeError('The app did not persist only the recovered desktop CLI path and PATH')
                running_pid(process)
                time.sleep(0.05)
            if reads[-1] - reads[-2] < 5:
                raise RuntimeError('Desktop recovery bypassed the five-second minimum after the prior query')
            print(f'The same signed app recovered in {quota_test_clock() - started:.3f}s, '
                  'and saved the trusted path only after a valid response.', flush=True)

        predicate = (f'processIdentifier == {pid} AND subsystem == "com.wingsthy.codex.quotaoverlay" '
                     'AND category == "quota" AND eventMessage CONTAINS "quota-status"')
        log = run(['/usr/bin/log', 'show', '--last', '3m', '--style', 'ndjson', '--predicate', predicate],
                  capture_output=True, text=True, check=True, timeout=12)
        states = []
        for line in log.stdout.splitlines():
            event = json.loads(line).get('eventMessage')
            if event:
                states.append(json.loads(event)['state'])
        if executed.exists():
            raise RuntimeError('The reader started the unverified desktop CLI fixture')
        if states != ['available', 'cli-missing', 'available']:
            raise RuntimeError(f'Unexpected quota transitions in the same process: {states}')
        print('The live quota log confirms available → missing CLI → available in the same process.', flush=True)

        launch_status.unlink(missing_ok=True)
        with launch_fixture(arguments, isolated_environment, home) as process:
            pid = wait_for_startup(lambda: running_pid(process), launch_status, token, version, placement='paused')
            run([str(probe), '--expect-no-indicator-window', str(pid)], env=environment, check=True, timeout=8)
            if len(request_times(trace)) != 3 or plistlib.loads(agent_path.read_bytes()) != agent:
                raise RuntimeError('Restart did not reuse the recovered path for exactly one quota query')
        print('The replacement fixture was never executed. Verified one quota request before the loss, one on recovery, and one after restart.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--payload', type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--launchd', action='store_true', help='Exercise the generated login-start policy in an isolated Aqua service')
    mode.add_argument('--finder', action='store_true', help='Verify the status window on a cold Launch Services start')
    mode.add_argument('--first-run', action='store_true', help='Select a first-run display option and check that it survives relaunch')
    mode.add_argument('--installer-concurrency', action='store_true', help='Open two signed installers to test lock ownership and restart')
    mode.add_argument('--installer-preflight', action='store_true', help='Verify native signed installer sign-in prompts without installing')
    mode.add_argument('--startup-receipt-retry', action='store_true',
                      help='Verify the signed component rewrites a blocked startup receipt while its display is paused')
    mode.add_argument('--npm-cli-startup', action='store_true',
                      help='Check standalone CLI preflight and signed startup with Node outside the CLI directory')
    mode.add_argument('--quota-lifecycle', action='store_true', help='Verify on-screen reset, temporary-error cache, and recovery')
    mode.add_argument('--quota-auth-alias', action='store_true', help='Verify that a symbolic link login switch clears the old readings')
    mode.add_argument('--quota-rate-control', action='store_true', help='Verify the refresh button, cooldown, and HTTP 429 backoff')
    mode.add_argument('--daily-budget', action='store_true', help='Verify the weekly budget boundary in the status window')
    mode.add_argument('--observe-query-cadence', action='store_true',
                      help='Measure simulated query gaps during actual macOS foreground and background intervals')
    mode.add_argument('--quota-source-repair', action='store_true', help='Verify the source picker entry and cancellation, repair, and restart')
    mode.add_argument('--desktop-source-recovery', action='store_true',
                      help='Verify live recovery of a moved desktop CLI against an isolated loopback quota backend')
    mode.add_argument('--diagnostics-preview', action='store_true', help='Verify the sanitized on-screen report and save dialog')
    mode.add_argument('--display-pause', action='store_true', help='Verify pause and resume through the native settings and status windows')
    mode.add_argument('--quota-history', action='store_true', help='Verify history isolation and clearing through the native windows')
    mode.add_argument('--quota-alert-permission', action='store_true', help='Verify the default and no-permission states in the native settings')
    mode.add_argument('--period-menu', action='store_true', help='Verify native period selection and its menu bar title')
    mode.add_argument('--visible-composer', action='store_true',
                      help='Verify a visible indicator against the foreground Codex composer using a simulated quota source')
    mode.add_argument('--observe-composer-layout', action='store_true',
                      help='Sample the signed candidate and foreground Codex window geometry during user-driven layout changes')
    mode.add_argument('--composer-relocation', action='store_true',
                      help='Verify the Locate composer action against foreground Codex using the isolated candidate')
    mode.add_argument('--composer-reset', action='store_true',
                      help='Verify the foreground composer accessibility label and its overview at a simulated period reset')
    mode.add_argument('--rollback-from', type=Path, help='Exercise interrupted upgrades from this signed older payload')
    mode.add_argument('--legacy-rollback-from', type=Path, help='Exercise interrupted upgrades from a payload without a startup report')
    mode.add_argument('--backup-retention-from', nargs=10, type=Path, metavar='OLDER_PAYLOAD',
                      help='Upgrade from ten older signed payloads in version order and verify backup retention')
    mode.add_argument('--expect-unconfirmed-startup', action='store_true', help='Check first-install rollback with a deliberately quarantined DMG')
    parser.add_argument('--startup-only', action='store_true', help='Verify the startup report and quota read without opening a status window')
    parser.add_argument('--source-python', type=Path, help='Interpreter for verifying a signed source build')
    parser.add_argument('--diagnostics-language', choices=('english', 'chinese'), default='english',
                        help='App language for --diagnostics-preview')
    parser.add_argument('--verify-upgraded-composer', action='store_true',
                        help='With --legacy-rollback-from, verify real composer placement after the final upgrade')
    parser.add_argument('--verify-composer-retry', action='store_true',
                        help='With --composer-reset, inject a transient error and verify scheduled recovery')
    parser.add_argument('--verify-resize', action='store_true',
                        help='With --observe-composer-layout, check one shrink and return with the ordinary composer visible')
    parser.add_argument('--verify-sidebar-recovery', action='store_true',
                        help='With --observe-composer-layout, check a two-second recovery after the side chat covers the ordinary composer')
    parser.add_argument('--verify-fast-desktop-recovery', action='store_true',
                        help='Require the foreground desktop CLI recovery to query the new source within 15 seconds')
    args = parser.parse_args()
    if args.verify_upgraded_composer and not args.legacy_rollback_from:
        parser.error('--verify-upgraded-composer requires --legacy-rollback-from')
    if args.startup_only and (args.legacy_rollback_from or args.backup_retention_from or args.expect_unconfirmed_startup):
        parser.error('Use --startup-only for rollback testing with --rollback-from and payloads that support display pause')
    if args.verify_composer_retry and not args.composer_reset:
        parser.error('--verify-composer-retry requires --composer-reset')
    if args.verify_resize and not args.observe_composer_layout:
        parser.error('--verify-resize requires --observe-composer-layout')
    if args.verify_sidebar_recovery and not args.observe_composer_layout:
        parser.error('--verify-sidebar-recovery requires --observe-composer-layout')
    if args.verify_fast_desktop_recovery and not args.desktop_source_recovery:
        parser.error('--verify-fast-desktop-recovery requires --desktop-source-recovery')
    if any((args.finder, args.first_run, args.installer_concurrency, args.installer_preflight,
            args.quota_lifecycle, args.quota_auth_alias,
            args.quota_rate_control, args.daily_budget, args.quota_source_repair, args.diagnostics_preview, args.display_pause,
            args.quota_history, args.quota_alert_permission, args.period_menu,
            args.composer_reset, args.composer_relocation)) and args.startup_only:
        parser.error('Window tests cannot be used with --startup-only')
    payload = args.payload.resolve(strict=True)
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(payload)], check=True)
    with (payload / 'Contents/Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    if info.get('CFBundleIdentifier') != 'com.wingsthy.codex.quotaoverlay':
        raise RuntimeError('Use a signed Codex Quota Overlay app')
    bundled = info.get('QuotaBundledPython') is True
    if (args.installer_concurrency or args.installer_preflight or args.npm_cli_startup) and not bundled:
        parser.error('Installer window checks require the bundled payload of a signed installer')
    rollback_from = args.rollback_from or args.legacy_rollback_from
    native_install = rollback_from or args.backup_retention_from or args.expect_unconfirmed_startup
    if bundled == (args.source_python is not None) or (native_install and not bundled):
        parser.error('Specify --source-python only for a source build. Native upgrade tests require bundled builds.')
    version = info['CFBundleShortVersionString']
    runtime = payload / 'Contents/Resources/Python/bin/python3' if bundled else args.source_python.absolute()
    source = Path(__file__).resolve().with_name('InstalledStartupProbe.swift')
    project = source.parent.parent

    with TemporaryDirectory(prefix='quota-installed-startup-') as directory:
        root = Path(directory).resolve()
        home, tmp = root / 'home', root / 'tmp'
        tmp.mkdir(mode=0o700)
        server = root / 'app_server.py'
        server.write_text(SERVER, encoding='utf-8')
        cli = root / 'fixture-codex'
        cli.write_text(f'''#!/bin/sh
case "$*" in
  --version) echo 'codex-cli 1.0.0' ;;
  'login status') echo 'Logged in using ChatGPT' ;;
  app-server) exec {shlex.quote(str(runtime))} -I -S -B {shlex.quote(str(server))} "$@" ;;
  *) exit 1 ;;
esac
''', encoding='utf-8')
        cli.chmod(0o700)
        environment = {'HOME': str(home), 'CFFIXED_USER_HOME': str(home), 'TMPDIR': str(tmp),
                       'CODEX_QUOTA_CODEX': str(root / 'intentionally-unavailable-codex'),
                       'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
        if rollback_from:
            previous = rollback_from.resolve(strict=True)
            if previous == payload:
                raise RuntimeError('Choose the signed payload from an older version for the rollback')
            check_native_install(project, payload, previous, cli, environment, root, legacy=args.legacy_rollback_from is not None,
                                 verify_composer=args.verify_upgraded_composer, startup_only=args.startup_only)
            return
        if args.backup_retention_from:
            first, *upgrades = [app.resolve(strict=True) for app in args.backup_retention_from]
            check_native_install(project, payload, first, cli, environment, root, retention=upgrades)
            return
        if args.expect_unconfirmed_startup:
            check_native_install(project, payload, payload, cli, environment, root, unconfirmed=True)
            return

        home.mkdir(mode=0o700)
        probe = root / 'startup-probe'
        run(['/usr/bin/swiftc', 'QuotaLanguage.swift', 'InstallLifecycle.swift', 'QuotaCLISource.swift', 'PythonRuntime.swift',
             'packaging/InstallerCore.swift', str(source), '-o', str(probe)], cwd=project, check=True)
        safe_preferences = ['-quotaLanguage', 'english', '-quotaAlertsEnabled', 'NO',
                            '-quotaLocalHistory', 'NO', '-quotaAutoCheckUpdates', 'NO',
                            '-quotaUpdateFrequency', 'never']
        preferences = ['-quotaDisplayMode', 'menuBar', *safe_preferences]
        isolation = ['--startup-only'] if (args.startup_only or args.startup_receipt_retry
                                         or args.desktop_source_recovery or args.npm_cli_startup
                                         or args.visible_composer or args.observe_query_cadence
                                         or args.observe_composer_layout) else []
        if args.startup_receipt_retry or args.observe_query_cadence or args.desktop_source_recovery:
            expires = (datetime.utcnow() + timedelta(minutes=10)).strftime('%Y-%m-%dT%H:%M:%SZ')
            preferences = ['-quotaDisplayMode', 'composer', '-quotaPauseUntil', f'<date>{expires}</date>', *safe_preferences]
            isolation.append('--expect-paused-composer')
        run([str(probe), '--check-isolation', *isolation, *preferences], env=environment, check=True, timeout=8)
        if args.installer_concurrency:
            check_installer_concurrency(payload, runtime, probe, environment, home, root)
            return
        if args.installer_preflight:
            check_installer_preflight(payload, runtime, probe, environment, home, root)
            return
        if args.npm_cli_startup:
            check_npm_cli_startup(payload, version, probe, environment, home, root, preferences)
            return
        source_arguments = [] if bundled else [str(runtime)]
        run([str(probe), '--install-fixture', str(payload), str(cli), *source_arguments],
            env=environment, check=True, timeout=30)
        label = 'com.wingsthy.codex.quotaoverlay'
        agent_path = home / 'Library/LaunchAgents' / f'{label}.plist'
        with agent_path.open('rb') as stream:
            agent = plistlib.load(stream)
        executable = home / 'Applications/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay'
        launch_arguments = agent['ProgramArguments']
        assert agent['Label'] == label and Path(launch_arguments[0]).resolve(strict=True) == executable
        assert sum(arg.startswith('--first-run-setup=') for arg in launch_arguments) == 1
        assert agent['EnvironmentVariables']['CODEX_QUOTA_CODEX'] == str(cli)
        token_argument = next(arg for arg in launch_arguments if arg.startswith('--installation-launch='))
        token = UUID(token_argument.split('=', 1)[1])
        launch_status = home / 'Library/Application Support/Codex Quota Overlay/launch-status.json'
        # Open the same status window without persisting a consumed invitation
        # in the real bundle's preferences domain during the test.
        status_arguments = [] if args.startup_only else ['--show-setup']
        arguments = [launch_arguments[0], token_argument, *status_arguments, *preferences]
        trace = root / 'requests.jsonl'
        if args.startup_receipt_retry:
            silent = [launch_arguments[0], token_argument, *preferences]
            check_startup_receipt_retry(agent, silent, launch_status, token, version, probe, environment, root, trace)
            return
        if args.desktop_source_recovery:
            silent = [launch_arguments[0], token_argument, *preferences]
            if args.verify_fast_desktop_recovery:
                run([str(probe), '--codex-in-foreground'], env=environment, check=True, timeout=8)
            check_desktop_source_recovery(silent, launch_status, token, version, probe, environment, home, root, agent_path, cli,
                                          verify_fast_recovery=args.verify_fast_desktop_recovery)
            return
        if args.quota_alert_permission:
            check_alert_permission(arguments, launch_status, token, version, probe, environment, home, trace)
            return
        if args.daily_budget:
            check_daily_budget(arguments, launch_status, token, version, probe, environment, home, root)
            return
        if args.period_menu:
            check_period_menu(arguments, launch_status, token, version, probe, environment, home, trace)
            return
        if args.quota_history:
            # Let the isolated user preference respond to the native toggle.
            history_arguments = arguments.copy()
            key = history_arguments.index('-quotaLocalHistory')
            del history_arguments[key:key + 2]
            check_history(history_arguments, launch_status, token, version, probe, environment, home, root)
            return
        if args.display_pause:
            composer = [launch_arguments[0], token_argument, '--show-setup', '-quotaDisplayMode', 'composer', *safe_preferences]
            check_display_pause(agent, composer, launch_status, token, version, probe, environment, home, trace, root)
            return
        if args.observe_query_cadence:
            silent = [launch_arguments[0], token_argument, *preferences]
            observe_query_cadence(silent, launch_status, token, version, probe, environment, home, root)
            return
        if args.observe_composer_layout:
            run([str(probe), '--codex-in-foreground'], env=environment, check=True, timeout=8)
            composer = [launch_arguments[0], token_argument, '-quotaDisplayMode', 'composer', *safe_preferences]
            observe_composer_layout(composer, launch_status, token, version, probe, environment, home, root,
                                    verify_resize=args.verify_resize, verify_sidebar_recovery=args.verify_sidebar_recovery)
            return
        if args.visible_composer or args.composer_relocation:
            run([str(probe), '--codex-in-foreground'], env=environment, check=True, timeout=8)
            if args.composer_relocation:
                diagnostics = launch_status.with_name('diagnostics.json')
                diagnostics.write_text('{"level":"debug","debugMinutes":1}', encoding='utf-8')
            setup = ['--show-setup'] if args.composer_relocation else []
            composer = [launch_arguments[0], token_argument, *setup, '-quotaDisplayMode', 'composer', *safe_preferences]
            started = time.monotonic()
            with quota_status_window(composer, launch_status, token, version, probe, environment, home,
                                     placement='aligned') as (process, _):
                delay = round((time.monotonic() - started) * 1000)
                check_display(probe, '--check-composer-window', process.pid, environment)
                if args.composer_relocation:
                    run([str(probe), '--composer-relocation', str(process.pid)], env=environment, check=True, timeout=12)
                    predicate = (f'processIdentifier == {process.pid} AND subsystem == "com.wingsthy.codex.quotaoverlay" '
                                 'AND category == "placement" '
                                 'AND eventMessage BEGINSWITH "Debug detail: Placement trace: trigger=manual-placement "')
                    result = run(['/usr/bin/log', 'show', '--last', '1m', '--style', 'ndjson', '--predicate', predicate],
                                 check=True, capture_output=True, timeout=12)
                    count = sum(row.get('processID') == process.pid for row in map(json.loads, result.stdout.splitlines()))
                    if count != 1:
                        raise RuntimeError(f'Expected one effective manual relocation, recorded {count}')
                    print('The isolated placement trace recorded one effective manual relocation.')
                if [json.loads(line) for line in trace.read_text(encoding='utf-8').splitlines()] != ['account/rateLimits/read']:
                    raise RuntimeError('Expected one simulated quota query during composer attachment')
                print(f'Signed {version} reported a visible, aligned indicator on the actual composer after {delay} ms. '
                      'The simulated quota source received one query.')
            return
        if args.composer_reset:
            run([str(probe), '--codex-in-foreground'], env=environment, check=True, timeout=8)
            reset = int(time.time()) + 12
            (root / 'period-reset').write_text(str(reset), encoding='utf-8')
            if not args.verify_composer_retry:
                (root / 'renew-on-next-read').touch()
            trace = root / 'quota-requests.jsonl'
            composer = [launch_arguments[0], token_argument, '-quotaDisplayMode', 'composer',
                        '-quotaPrimaryPeriod', 'dual', *safe_preferences]
            with quota_status_window(composer, launch_status, token, version, probe, environment, home,
                                     placement='aligned') as (process, _):
                check_display(probe, '--composer-reset', process.pid, environment, arguments=(str(reset),), timeout=16)
                if len(request_times(trace)) != 1:
                    raise RuntimeError('The local reset unexpectedly made another quota request')
                following = 'transientError' if args.verify_composer_retry else 'refresh'
                check_display(probe, '--composer-renewed', process.pid, environment, arguments=(following,), timeout=8)
                if len(request_times(trace)) != 2:
                    raise RuntimeError('Expected only the startup read and the manual refresh')
                if args.verify_composer_retry:
                    reads = request_times(trace)
                    reads = wait_for_requests(trace, process, 3, reads[-1] + 65)
                    retry_delay = reads[-1] - reads[-2]
                    if not any(0 <= retry_delay - cadence <= 3 for cadence in (30, 60)):
                        raise RuntimeError(f'Temporary error retried after {retry_delay:.3f} seconds')
                    check_display(probe, '--composer-renewed', process.pid, environment,
                                  arguments=('automaticRecovery',), timeout=8)
                    if len(request_times(trace)) != 3:
                        raise RuntimeError('No additional query should follow successful recovery')
                    print(f'Only three quota requests ran. Automatic recovery started {retry_delay:.3f} seconds after the simulated 503.')
                else:
                    print('Only the startup query and one manual refresh ran. The local reset made no quota request.')
            return
        if args.quota_lifecycle:
            check_quota_lifecycle(arguments, launch_status, token, version, probe, environment, home, root)
            return
        if args.quota_auth_alias:
            check_quota_auth_alias(arguments, launch_status, token, version, probe, environment, home, root)
            return
        if args.quota_rate_control:
            check_quota_rate_control(arguments, launch_status, token, version, probe, environment, home, root)
            return
        if args.quota_source_repair:
            check_source_repair(arguments, launch_status, token, version, probe, environment, home, root, agent_path, runtime, cli)
            return
        if args.diagnostics_preview:
            arguments[arguments.index('-quotaLanguage') + 1] = args.diagnostics_language
            with quota_status_window(arguments, launch_status, token, version, probe, environment, home) as (process, _):
                run([str(probe), '--diagnostics-preview', str(process.pid), version, args.diagnostics_language],
                    env=environment, check=True, timeout=60)
            if [json.loads(line) for line in trace.read_text(encoding='utf-8').splitlines()] != ['account/rateLimits/read']:
                raise RuntimeError('Opening and exporting diagnostics should not request additional quota')
            return
        if args.first_run:
            check_first_run(agent, [*launch_arguments, *safe_preferences], launch_status, token, version, probe,
                            environment, trace, root)
            return
        if args.finder:
            run([str(probe), '--finder-launch', str(cli), *preferences], env=environment, check=True, timeout=25)
            if [json.loads(line) for line in trace.read_text(encoding='utf-8').splitlines()] != ['account/rateLimits/read']:
                raise RuntimeError('Expected one quota query on a cold Launch Services start')
            return

        def verify(read_pid):
            check_reading(read_pid, launch_status, token, version, probe, environment, trace,
                          show_window=not args.startup_only)

        if args.launchd:
            assert agent['RunAtLoad'] is True
            with launchd_fixture(agent, arguments, environment, root) as target:
                verify(lambda: service_pid(target))
                print(f'launchd automatically started the signed {version} component using the default login policy.', flush=True)
            launch_status.unlink()
            trace.unlink()
            run([str(probe), '--disable-fixture-login-start'], env=environment, check=True, timeout=8)
            with agent_path.open('rb') as stream:
                disabled = plistlib.load(stream)
            assert disabled['RunAtLoad'] is False and 'KeepAlive' not in disabled
            with launchd_fixture(disabled, arguments, environment, root) as target:
                deadline = time.monotonic() + 1.5
                while time.monotonic() < deadline:
                    if service_pid(target) is not None or launch_status.exists() or trace.exists():
                        raise RuntimeError('The component started even though login startup was disabled')
                    time.sleep(0.25)
                launchctl('kickstart', target, check=True)
                verify(lambda: service_pid(target))
                print(f'Signed {version} stayed stopped with login startup disabled and read quota after a manual start.')
        else:
            with launch_fixture(arguments, environment, home) as process:
                read_pid = lambda: running_pid(process)
                verify(read_pid)
                duplicate = [launch_arguments[0], f'--installation-launch={uuid4()}', *status_arguments, *preferences]
                with launch_fixture(duplicate, environment, home) as second:
                    if second.wait(timeout=3) != 0:
                        raise RuntimeError('The duplicate launch should exit without starting another overlay')
                wait_for_startup(read_pid, launch_status, token, version)
                if len(trace.read_text(encoding='utf-8').splitlines()) != 1:
                    raise RuntimeError('The duplicate launch generated another quota request')
                print(f'Signed {version} installed in isolation, read quota and kept one running instance.')


if __name__ == '__main__':
    main()
