#!/usr/bin/env python3
"""Exercise quota readers against the same local CLI fixture and measure them on macOS."""
import argparse
import ctypes
import hmac
import json
import os
from pathlib import Path
import selectors
import shlex
import statistics
import struct
import subprocess
import tempfile
import time
from uuid import uuid4


SOURCE_SCENARIOS = ('desktop-cli-removed-in-cooldown', 'missing-desktop-cli', 'invalid-desktop-cli', 'invalid-custom-cli')
IDLE_LOGIN_SCENARIOS = ('idle-login-change', 'idle-auth-link-switch', 'idle-home-link-switch')

FIXTURE = r'''
import json, os, signal, sys, time
from pathlib import Path

scenario = os.environ['QUOTA_BENCH_SCENARIO']
if scenario == 'cancel':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
root = Path(os.environ['CODEX_HOME'])
requests = Path(__file__).with_name('requests.jsonl')

def emit(value):
    print(json.dumps(value), flush=True)

def result(usage=22):
    return {'rateLimitsByLimitId': {'codex': {'planType': 'plus',
        'primary': {'usedPercent': usage, 'windowDurationMins': 300, 'resetsAt': 2000000000},
        'secondary': {'usedPercent': 31, 'windowDurationMins': 10080, 'resetsAt': 2000600000}}},
        'accountId': 'PRIVATE-ACCOUNT', 'rateLimitResetCredits': {'availableCount': 0, 'creditID': 'PRIVATE-CREDIT'}}

i = json.loads(sys.stdin.readline())
assert i['method'] == 'initialize'
emit({'id': i['id'], 'result': {}})
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
user, seen = 'user-A', 0
for line in sys.stdin:
    request = json.loads(line)
    method = request['method']
    if method == 'account/read':
        assert request.get('params') == {'refreshToken': False}
        emit({'id': request['id'], 'result': {'userId': user, 'account': {'type': 'chatgpt', 'email': 'PRIVATE-EMAIL'},
             'workspaceRouting': {'chatgptAccountId': 'workspace-test'}}})
        continue
    assert method == 'account/rateLimits/read'
    assert request.get('params', {}).get('excludeResetCreditDetails') is True
    with requests.open('a') as f:
        f.write(json.dumps({'pid': os.getpid(), 'at': time.monotonic()}) + '\n')
    total = len(requests.read_text().splitlines())
    seen += 1
    if scenario == 'logout-foreground' and total == 1:
        change = {'method': 'account/updated', 'params': {'authMode': None}}
        old = {'id': request['id'], 'result': result(96)}
        os.write(sys.stdout.fileno(), (json.dumps(change) + '\n' + json.dumps(old) + '\n').encode())
        continue
    if scenario == 'timeout' and total == 1 or scenario == 'cancel':
        time.sleep(30)
    if scenario == 'backoff' and total == 2:
        emit({'id': request['id'], 'error': {'code': -32603, 'message':
            'failed to fetch codex rate limits: GET https://private.invalid/usage failed: 429 PRIVATE-RESPONSE'}})
        continue
    if scenario == 'transient' and total == 2:
        emit({'id': request['id'], 'error': {'code': -32603, 'message':
            'failed to fetch codex rate limits: GET https://private.invalid/usage failed: 503 PRIVATE-RESPONSE'}})
        continue
    if scenario == 'mixed-backoff':
        code = {1: 429, 2: 503, 3: 429, 6: 429}.get(total)
        if code:
            emit({'id': request['id'], 'error': {'code': -32603, 'message':
                f'failed to fetch codex rate limits: GET https://private.invalid/usage failed: {code} PRIVATE-RESPONSE'}})
            continue
    if (scenario in ('switch', 'logout', 'reply-before-switch') and seen == 3
            or scenario == 'mixed-backoff' and total == 4):
        old = {'id': request['id'], 'result': result(96)}
        if scenario in ('reply-before-switch', 'mixed-backoff'):
            change = {'method': 'account/updated', 'params': {'authMode': 'chatgpt'}}
            os.write(sys.stdout.fileno(), (json.dumps(old) + '\n' + json.dumps(change) + '\n').encode())
            user = 'user-C'
            continue
        if scenario == 'switch':
            emit({'method': 'account/updated', 'params': {'authMode': 'chatgpt'}})
            emit({'method': 'account/updated', 'params': {'authMode': 'chatgpt'}})
            user = 'user-C'
        else:
            emit({'method': 'account/updated', 'params': {'authMode': None}})
        emit(old)
        continue
    if scenario == 'file-switch' and total == 2:
        replacement = root / 'auth.new'
        replacement.touch()
        replacement.replace(root / 'auth.json')
        emit({'id': request['id'], 'result': result(96)})
        continue
    changed_file = (scenario == 'file-switch' and total > 2 or
                    scenario in ('idle-login-change', 'idle-auth-link-switch', 'idle-home-link-switch')
                    and (root / 'auth.json').read_bytes() == b'fixture-B')
    usage = 35 if user != 'user-A' or changed_file else 22
    emit({'id': request['id'], 'result': result(usage)})
'''


def process_metrics(pid):
    # rusage_info_v4 starts with a 16-byte UUID followed by uint64 counters.
    lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    stat = lib.proc_pid_rusage
    stat.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    stat.restype = ctypes.c_int
    buffer = ctypes.create_string_buffer(1024)
    if stat(pid, 4, buffer) != 0:
        raise OSError(ctypes.get_errno(), 'proc_pid_rusage')
    user, system, package_idle, interrupt, _, _, rss, footprint = struct.unpack_from('=8Q', buffer, 16)
    return user + system, package_idle, interrupt, rss, footprint


class Run:
    def __init__(self, command, fixture_python, directory, scenario, settings):
        self.home = directory / 'state'
        self.login_link = self.login_target = None
        if scenario == 'idle-home-link-switch':
            first, self.login_target = directory / 'state-a', directory / 'state-b'
            first.mkdir(mode=0o700)
            self.login_target.mkdir(mode=0o700)
            (first / 'auth.json').write_bytes(b'fixture-A')
            (self.login_target / 'auth.json').write_bytes(b'fixture-B')
            self.login_link = self.home
            self.home.symlink_to(first, target_is_directory=True)
        else:
            self.home.mkdir(mode=0o700)
            auth = self.home / 'auth.json'
            if scenario == 'idle-auth-link-switch':
                first, self.login_target = self.home / 'account-a', self.home / 'account-b'
                first.write_bytes(b'fixture-A')
                self.login_target.write_bytes(b'fixture-B')
                self.login_link = auth
                auth.symlink_to(first)
            else:
                auth.touch()
        self.log = directory / 'requests.jsonl'
        fixture = directory / 'mock_cli.py'
        fixture.write_text(FIXTURE, encoding='utf-8')
        self.cli = directory / 'codex'
        if scenario != 'missing-desktop-cli':
            if scenario in ('invalid-desktop-cli', 'invalid-custom-cli'):
                launcher = f'#!{directory / "absent-interpreter"}\n'
            else:
                launcher = ('#!/bin/sh\nexec ' + shlex.quote(str(fixture_python)) +
                            ' -I -S -B ' + shlex.quote(str(fixture)) + ' "$@"\n')
            self.cli.write_text(launcher, encoding='utf-8')
            self.cli.chmod(0o700)
        source = 'desktop' if scenario in SOURCE_SCENARIOS and scenario != 'invalid-custom-cli' else 'custom'
        environment = dict(os.environ, CODEX_HOME=str(self.home), CODEX_QUOTA_CODEX=str(self.cli),
                           CODEX_QUOTA_SOURCE=source,
                           QUOTA_BENCH_SCENARIO=scenario, QUOTA_BENCH_POLICY=json.dumps(settings))
        self.started = time.monotonic()
        self.process = subprocess.Popen(command, env=environment, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.buffer = bytearray()
        self.received = []

    def send(self, command):
        self.send_many([command])

    def send_many(self, commands):
        self.process.stdin.write(''.join(json.dumps(command) + '\n' for command in commands).encode())
        self.process.stdin.flush()

    def until(self, predicate, timeout=6, optional=False):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            while b'\n' in self.buffer:
                line, _, remainder = self.buffer.partition(b'\n')
                self.buffer = remainder
                row = json.loads(line)
                self.received.append(row)
                if predicate(row):
                    return row
            if not self.selector.select(max(0, end - time.monotonic())):
                break
            data = os.read(self.process.stdout.fileno(), 64 * 1024)
            if not data:
                break
            self.buffer.extend(data)
        if not optional:
            raise AssertionError('Reader did not emit the expected fixture result')

    def snapshot(self):
        return self.until(lambda row: row.get('status') == 'ok')

    def requests(self):
        return [json.loads(row) for row in self.log.read_text().splitlines()] if self.log.exists() else []

    def manual(self):
        ident = str(uuid4())
        self.send({'refresh': True, 'manual': True, 'manual_id': ident})
        return self.until(lambda row: row.get('type') == 'quota_refresh_feedback' and row.get('id') == ident)

    def stop(self):
        start = time.monotonic()
        prior = self.requests()
        self.process.stdin.close()
        assert self.process.wait(timeout=3) == 0
        elapsed = (time.monotonic() - start) * 1000
        self.assert_reaped(prior)
        return elapsed

    @staticmethod
    def assert_reaped(requests):
        for pid in {request['pid'] for request in requests}:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            raise AssertionError('The fixture app-server has not been reaped')

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.selector.close()
        for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
            stream.close()


def measurement(run, idle_seconds):
    run.send({'active': False})
    first = run.snapshot()
    assert [(w['remaining_percent'], w['window_minutes']) for w in first['windows']] == [(78, 300), (69, 10080)]
    first_ms = (time.monotonic() - run.started) * 1000
    initial = run.requests()
    before = process_metrics(run.process.pid)
    began = time.monotonic()
    time.sleep(idle_seconds)
    period = time.monotonic() - began
    after = process_metrics(run.process.pid)
    assert initial == run.requests(), 'Idle polling sent an extra quota request'
    began = time.monotonic()
    assert run.manual().get('outcome') == 'ok'
    manual_ms = (time.monotonic() - began) * 1000
    assert len(run.requests()) == len(initial) + 1
    return {'first_ms': first_ms, 'manual_ms': manual_ms, 'stop_ms': run.stop(),
            'idle_s': period, 'cpu_ms': (after[0] - before[0]) / 1e6,
            'package_idle_wakes': after[1] - before[1], 'interrupt_wakes': after[2] - before[2],
            'rss_mib': after[3] / 2**20, 'footprint_mib': after[4] / 2**20}


def packaged_cadence(run):
    # These are the real --watch defaults. Activity commands stand in for the
    # desktop app's notification and the local fixture stands in for Codex CLI.
    run.snapshot()
    run.until(lambda record: record.get('status') == 'ok', timeout=38)
    print(json.dumps({'phase': 'foreground-cycle', 'reads': len(run.requests())}), flush=True)
    run.send({'active': False})
    run.until(lambda record: record.get('event') == 'activity-applied' and record.get('changed') is True and
              record.get('active') is False)
    before = process_metrics(run.process.pid)
    idle_start = time.monotonic()
    time.sleep(52)
    idle_seconds = time.monotonic() - idle_start
    after = process_metrics(run.process.pid)
    assert len(run.requests()) == 2, 'Idle polling sent an extra quota request'
    print(json.dumps({'phase': 'background-idle', 'seconds': round(idle_seconds, 3),
                      'interrupt_wakes': after[2] - before[2], 'package_idle_wakes': after[1] - before[1],
                      'cpu_ms': (after[0] - before[0]) / 1e6, 'footprint_mib': after[4] / 2**20}), flush=True)
    run.until(lambda record: record.get('status') == 'ok', timeout=max(1, 68 - idle_seconds))
    run.send({'active': True})
    run.until(lambda record: record.get('event') == 'activity-applied' and record.get('changed') is True and
              record.get('active') is True)
    assert run.until(lambda record: record.get('event') == 'request-start', timeout=1.0, optional=True) is None

    requests = run.requests()
    starts = [record for record in run.received if record.get('event') == 'request-start']
    ends = [record for record in run.received if record.get('event') == 'request-end']
    assert len(requests) == len(starts) == len(ends) == 3
    assert [row['active'] for row in starts] == [True, True, False]
    assert all(start['request_id'] == end['request_id'] and start['at_ms'] <= end['at_ms'] and
               start['in_flight'] == 1 and end['in_flight'] == 0 and end['outcome'] == 'ok'
               for start, end in zip(starts, ends))
    assert all(ends[index]['at_ms'] <= starts[index + 1]['at_ms'] for index in range(len(ends) - 1))
    foreground = requests[1]['at'] - requests[0]['at']
    background = requests[2]['at'] - requests[1]['at']
    assert 29.9 <= foreground <= 35 and 59.9 <= background <= 67, (foreground, background)
    stop_ms = run.stop()
    return dict(foreground_s=round(foreground, 3), background_s=round(background, 3),
                requests=len(requests), max_in_flight=max(row['in_flight'] for row in starts),
                fresh_foreground_reused=True, stop_ms=round(stop_ms, 3))


def contract(run, scenario):
    if scenario in ('switch', 'logout', 'reply-before-switch'):
        local_salt = '73' * 32
        def expected(user):
            message = b'codex-quota-usage-v1\0' + user.encode() + b'\0workspace-test'
            return hmac.digest(bytes.fromhex(local_salt), message, 'sha256').hex()
        run.send({'usage_salt': local_salt})
        start = run.snapshot()
        # A control command received just after initialize can qualify the
        # next connection. Observe the first valid identity rather than a race.
        identity = run.until(lambda row: row.get('type') == 'quota_usage_identity' and row.get('account_key'))
        assert identity['account_key'] == expected('user-A')
        change = run.until(lambda row: row.get('type') == 'quota_account_changed')
        assert change['logged_out'] == (scenario == 'logout')
        if scenario != 'logout':
            replacement = run.until(lambda row: row.get('status') == 'ok' and row['windows'][0]['remaining_percent'] == 65)
            new_identity = run.until(lambda row: row.get('type') == 'quota_usage_identity' and row.get('account_key'))
            assert new_identity['account_key'] == expected('user-C')
            assert new_identity['request_id'] > replacement['usage_request_id']
        else:
            assert run.until(lambda row: row.get('status') == 'ok', timeout=0.15, optional=True) is None
        assert all(row['windows'][0]['remaining_percent'] != 4 for row in run.received if row.get('status') == 'ok')
        assert start['windows'][0]['remaining_percent'] == 78
    elif scenario == 'logout-foreground':
        change = run.until(lambda row: row.get('type') == 'quota_account_changed')
        assert change['logged_out'] is True
        run.send({'active': False})
        assert run.manual()['outcome'] == 'cooldown'
        run.send({'active': True})
        failure = run.until(lambda row: row.get('status') == 'unavailable', timeout=8)
        assert failure['message'] == 'Codex 登录不可用' and failure['retain_previous'] is False
        attempts = run.requests()
        assert len(attempts) == 2 and attempts[1]['pid'] == attempts[0]['pid']
        gap = attempts[1]['at'] - attempts[0]['at']
        assert gap >= 4.995, f'Foreground resumed after only {gap:.3f} seconds'
        assert all(row.get('status') != 'ok' for row in run.received)
        print(json.dumps({'logout_foreground_query_gap_s': round(gap, 3)}), flush=True)
    elif scenario == 'file-switch':
        run.snapshot()
        run.until(lambda row: row.get('type') == 'quota_account_changed')
        assert run.snapshot()['windows'][0]['remaining_percent'] == 65
        attempts = run.requests()
        assert attempts[1]['pid'] != attempts[2]['pid']
        assert all(row['windows'][0]['remaining_percent'] != 4 for row in run.received if row.get('status') == 'ok')
    elif scenario in IDLE_LOGIN_SCENARIOS:
        assert run.snapshot()['windows'][0]['remaining_percent'] == 78
        run.send({'active': False})
        before = run.requests()
        assert len(before) == 1
        login_path = run.login_link or (run.home / 'auth.json')
        replacement = login_path.with_suffix('.new')
        if run.login_link:
            replacement.symlink_to(run.login_target, target_is_directory=run.login_target.is_dir())
        else:
            replacement.write_bytes(b'fixture-B')
        start = time.monotonic()
        replacement.replace(login_path)
        changed = run.until(lambda row: row.get('type') == 'quota_account_changed', timeout=2, optional=True)
        cleared_at = time.monotonic()
        assert changed is not None, f'The idle reader did not clear the old quota after {scenario}'
        assert changed['logged_out'] is False
        assert run.requests() == before, 'Clearing the display must not bypass query cooldown'
        assert run.snapshot()['windows'][0]['remaining_percent'] == 65
        after = run.requests()
        assert len(after) == 2 and after[1]['pid'] != after[0]['pid']
        assert 5 <= after[1]['at'] - after[0]['at'] < 7
        print(json.dumps({'account_clear_ms': round((cleared_at - start) * 1000, 3),
                          'next_query_s': round(after[1]['at'] - after[0]['at'], 3)}), flush=True)
    elif scenario == 'timeout':
        failed = run.until(lambda row: row.get('status') == 'unavailable')
        assert failed['message'] == '读取额度超时'
        run.snapshot()
        requests = run.requests()
        assert requests[0]['pid'] != requests[1]['pid']
        assert requests[1]['at'] - requests[0]['at'] >= 0.28
        run.assert_reaped(requests[:1])
    elif scenario == 'backoff':
        run.snapshot()
        limited = run.until(lambda row: row.get('status') == 'unavailable')
        assert limited['message'] == 'Codex 额度接口限流' and limited['retain_previous'] is True
        assert run.manual()['outcome'] == 'deferred'
        run.snapshot()
        requests = run.requests()
        assert requests[2]['at'] - requests[1]['at'] >= 0.63
    elif scenario == 'mixed-backoff':
        limited = 'Codex 额度接口限流'
        temporary = 'Codex 额度接口暂时不可用'
        assert run.until(lambda row: row.get('status') == 'unavailable')['message'] == limited
        assert run.until(lambda row: row.get('status') == 'unavailable')['message'] == temporary
        assert run.manual()['outcome'] == 'deferred'
        assert run.until(lambda row: row.get('status') == 'unavailable')['message'] == limited
        change = run.until(lambda row: row.get('type') == 'quota_account_changed')
        assert change['logged_out'] is False
        assert run.snapshot()['windows'][0]['remaining_percent'] == 65
        latest = run.until(lambda row: row.get('status') == 'unavailable')
        assert latest['message'] == limited and 0.55 <= latest['retry_in_seconds'] <= 0.75
        attempts = [entry['at'] for entry in run.requests()]
        gaps = [end - start for start, end in zip(attempts, attempts[1:])]
        assert len(attempts) == 6 and all(gap >= limit for gap, limit in zip(gaps[:4], (0.7, 0.7, 1.45, 1.45))), gaps
        assert 0.30 <= gaps[4] < 0.75, gaps
    elif scenario == 'transient':
        run.snapshot()
        failed = run.until(lambda row: row.get('status') == 'unavailable')
        assert failed['message'] == 'Codex 额度接口暂时不可用' and failed['retain_previous'] is True
        assert run.snapshot()['windows'][0]['remaining_percent'] == 78
        attempts = run.requests()
        assert attempts[2]['at'] - attempts[1]['at'] >= 0.30
    elif scenario == 'manual-cooldown':
        run.snapshot()
        observed_at = time.monotonic()
        requests = run.requests()
        assert len(requests) == 1
        ids = {str(uuid4()) for _ in range(20)}
        run.send_many([{'refresh': True, 'manual': True, 'manual_id': ident} for ident in sorted(ids)])
        run.until(lambda row: row.get('type') == 'quota_refresh_feedback')
        # Python interpreters before 3.10 on macOS may use a process-local
        # monotonic origin. Use the harness clock for harness deadlines.
        remaining_wait = max(0, observed_at + 5.2 - time.monotonic())
        assert run.until(lambda row: 'status' in row, timeout=remaining_wait, optional=True) is None
        assert run.requests() == requests, 'The cooldown must not leave a delayed refresh behind'
        assert all(row['id'] in ids and row['outcome'] == 'cooldown'
                   for row in run.received if row.get('type') == 'quota_refresh_feedback')
        assert run.manual()['outcome'] == 'ok'
        attempts = run.requests()
        assert len(attempts) == 2 and attempts[1]['at'] - attempts[0]['at'] >= 5
    elif scenario == 'cancel':
        end = time.monotonic() + 3
        while not run.requests() and time.monotonic() < end:
            time.sleep(0.01)
        assert len(run.requests()) == 1
    assert all('PRIVATE-' not in json.dumps(row) for row in run.received)
    run.stop()


def source_contract(run, scenario):
    in_cooldown = scenario == 'desktop-cli-removed-in-cooldown'
    if in_cooldown:
        run.snapshot()
        run.cli.unlink()
        # Opting into workspace metadata reconnects before the scheduled quota read.
        run.send({'usage_salt': '0' * 64})
    failure = run.until(lambda row: row.get('status') == 'unavailable')
    assert failure['retain_previous'] is False
    requests = run.requests()
    assert len(requests) == int(in_cooldown)
    assert str(run.cli.parent) not in json.dumps(run.received)
    assert failure['stage'] == 'initialize', 'The native supervisor accepts source failures during initialization'
    if scenario == 'invalid-custom-cli':
        assert failure['message'] == '无法启动 Codex CLI' and 'failed_executable' not in failure
        assert failure['retry_in_seconds'] > 0 and run.process.poll() is None
        run.stop()
        return

    assert run.process.wait(timeout=2) == 0
    run.assert_reaped(requests)
    if in_cooldown or scenario == 'missing-desktop-cli':
        assert failure['message'] == '找不到 Codex CLI' and 'failed_executable' not in failure
        if in_cooldown:
            assert 0 < failure['desktop_retry_in_seconds'] <= 5
        else:
            assert 'desktop_retry_in_seconds' not in failure
    else:
        executable = run.cli.stat()
        seconds, nanos = divmod(executable.st_ctime_ns, 1_000_000_000)
        assert failure['message'] == '无法启动 Codex CLI'
        assert failure['failed_executable'] == dict(device=executable.st_dev, inode=executable.st_ino,
                                                   change_seconds=seconds, change_nanoseconds=nanos)


def python_command(runtime, source):
    # The shipped watcher uses production defaults when launched directly.
    # A separate entry point permits short deterministic fault fixtures.
    bootstrap = """import importlib.util,json,os,sys
spec=importlib.util.spec_from_file_location('quota_reader',sys.argv[1])
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
def emit(row):
    print(json.dumps(row,ensure_ascii=False),flush=True)
module.watch_limits(codex_path=os.environ['CODEX_QUOTA_CODEX'],emit=emit,**json.loads(os.environ['QUOTA_BENCH_POLICY']))
"""
    return [str(runtime), '-I', '-S', '-B', '-c', bootstrap, str(source)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', type=Path, required=True, help='Existing signed overlay app bundle')
    parser.add_argument('--candidate-python', type=Path)
    parser.add_argument('--candidate-swift', type=Path)
    parser.add_argument('--runs', type=int, default=3)
    parser.add_argument('--idle-seconds', type=float, default=8)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--contract-only', action='store_true')
    mode.add_argument('--measure-only', action='store_true',
                      help='Compare idle and interaction costs with a previously released reader')
    mode.add_argument('--packaged-cadence', action='store_true', help='Run the signed Python watcher at its default foreground and background intervals')
    args = parser.parse_args()
    if not 1 <= args.runs <= 10 or not 5.1 <= args.idle_seconds <= 25:
        parser.error('Choose a bounded repeat count and an idle duration above the manual refresh cooldown.')
    resources = args.baseline.resolve() / 'Contents/Resources'
    runtime = resources / 'Python/bin/python3'
    if args.packaged_cadence:
        command = [str(runtime), '-I', '-S', '-B', str(resources / 'quota_reader.py'), '--watch']
        with tempfile.TemporaryDirectory(prefix='quota-packaged-cadence-') as temporary:
            run = Run(command, runtime, Path(temporary), 'normal', {})
            try:
                print(json.dumps(dict(packaged_cadence=packaged_cadence(run))), flush=True)
            finally:
                run.close()
        return
    variants = {'packaged-python': python_command(runtime, resources / 'quota_reader.py')}
    if args.candidate_python:
        variants['event-python'] = python_command(runtime, args.candidate_python.resolve())
    if args.candidate_swift:
        variants['swift-prototype'] = [str(args.candidate_swift.resolve()), '--watch-fixture']

    def construct(name, scenario, settings, test):
        with tempfile.TemporaryDirectory(prefix='quota-reader-comparison-') as temporary:
            run = Run(variants[name], runtime, Path(temporary), scenario, settings)
            try:
                return test(run)
            finally:
                run.close()

    settings = {'timeout': 0.6, 'interval': 0.33, 'background_interval': 0.75, 'manual_interval': 0}
    if not args.measure_only:
        for name in variants:
            for scenario in SOURCE_SCENARIOS:
                policy = {'interval': 1} if scenario == 'desktop-cli-removed-in-cooldown' else {}
                construct(name, scenario, policy, lambda run: source_contract(run, scenario))
                print(json.dumps({'implementation': name, 'scenario': scenario, 'fixture_contract': 'pass'}), flush=True)
        for name in variants:
            for scenario in ('switch', 'logout', 'logout-foreground', 'reply-before-switch', 'file-switch', *IDLE_LOGIN_SCENARIOS,
                             'timeout', 'transient', 'backoff', 'mixed-backoff', 'manual-cooldown', 'cancel'):
                if scenario == 'cancel':
                    policy = dict(settings, timeout=4)
                elif scenario in ('manual-cooldown', 'logout-foreground', *IDLE_LOGIN_SCENARIOS):
                    policy = dict(settings, timeout=4, interval=30, background_interval=60, manual_interval=5)
                else:
                    policy = settings
                construct(name, scenario, policy, lambda run: contract(run, scenario))
                print(json.dumps({'implementation': name, 'scenario': scenario, 'fixture_contract': 'pass'}), flush=True)
    if args.contract_only:
        return
    measurements = {name: [] for name in variants}
    for _ in range(args.runs):
        for name in variants:
            row = construct(name, 'normal', {}, lambda run: measurement(run, args.idle_seconds))
            measurements[name].append(row)
            print(json.dumps({'implementation': name, 'sample': {k: round(v, 3) for k, v in row.items()}}), flush=True)
    for name, rows in measurements.items():
        median = {key: round(statistics.median(row[key] for row in rows), 3) for key in rows[0]}
        print(json.dumps({'implementation': name, 'median': median}), flush=True)


if __name__ == '__main__':
    main()
