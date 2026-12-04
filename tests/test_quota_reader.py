import importlib.util
import pathlib
import unittest

MODULE = pathlib.Path(__file__).resolve().parents[1] / 'quota_reader.py'
spec = importlib.util.spec_from_file_location('quota_reader', MODULE)
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)

SLOW_RESET_DETAILS_SERVER = '''import json, sys, time
assert json.loads(sys.stdin.readline())['method'] == 'initialize'
print(json.dumps({'id':0,'result':{}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
for line in sys.stdin:
    request = json.loads(line)
    assert request['method'] == 'account/rateLimits/read'
    # Current app-server waits for this optional request alongside the usage
    # response, even though this widget only displays the usage windows.
    if request.get('params', {}).get('excludeResetCreditDetails') is not True:
        time.sleep(2)
    result = {'rateLimitsByLimitId':{'codex':{'primary':{
        'usedPercent':94,'windowDurationMins':10080,'resetsAt':1794379095}}}}
    print(json.dumps({'id':request['id'],'result':result}), flush=True)
'''

class QuotaNormalizationTests(unittest.TestCase):
    def test_plus_shaped_five_hour_and_weekly_windows_remain_independent(self):
        response = {'rateLimitsByLimitId': {'codex': {
            'planType': 'plus',
            'primary': {'usedPercent': 17, 'windowDurationMins': 300, 'resetsAt': 1800000000},
            'secondary': {'usedPercent': 36, 'windowDurationMins': 10080, 'resetsAt': 1800500000},
        }}}
        windows = reader.normalize_limits(response, 1799990000)['windows']
        self.assertEqual([(w['window_minutes'], w['remaining_percent'], w['resets_at']) for w in windows],
                         [(300, 83, 1800000000), (10080, 64, 1800500000)])
        response['rateLimitsByLimitId']['codex']['planType'] = 'pro'
        self.assertEqual(reader.normalize_limits(response, 1799990000)['windows'], windows,
                         'Plan names must not gate or alter returned quota windows')

    def test_explicit_cli_path_is_used_without_falling_back_to_another_account(self):
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            binary = pathlib.Path(directory) / 'codex'
            binary.write_text('#!/bin/sh\nexit 0\n')
            binary.chmod(0o755)
            with patch.dict('os.environ', {'CODEX_QUOTA_CODEX': str(binary)}):
                self.assertEqual(reader.find_codex(), str(binary))
            with patch.dict('os.environ', {'CODEX_QUOTA_CODEX': str(binary) + '.missing'}):
                with self.assertRaises(reader.QuotaUnavailable):
                    reader.find_codex()

    def test_timeout_episode_emits_at_most_once_per_minute(self):
        episode = reader._TimeoutEpisode()
        self.assertFalse(episode.timeout(10))
        self.assertTrue(episode.timeout(15))
        for now in (20, 30, 60, 74.9):
            self.assertFalse(episode.timeout(now))
        self.assertTrue(episode.timeout(75))
        recovered = episode.recovered(80)
        self.assertEqual((recovered['consecutive_timeouts'], recovered['source_records']), (7, 2))
        self.assertIsNone(episode.recovered(81))
        self.assertFalse(episode.timeout(82))

    def test_multiple_windows_and_buckets_remain_distinct(self):
        result = {
            'rateLimitsByLimitId': {
                'codex_other': {'limitId': 'codex_other', 'limitName': 'Other', 'primary': {'usedPercent': 20.1, 'windowDurationMins': 300, 'resetsAt': 1794000000}, 'secondary': None},
                'codex': {'limitId': 'codex', 'limitName': None, 'primary': {'usedPercent': 46, 'windowDurationMins': 10080, 'resetsAt': 1794382539}, 'secondary': {'usedPercent': 120, 'windowDurationMins': 300, 'resetsAt': None}},
            },
            'rateLimits': {'primary': {'usedPercent': 0, 'windowDurationMins': 3, 'resetsAt': 1}},
        }
        snapshot = reader.normalize_limits(result, 1793950000)
        self.assertEqual(snapshot['fetched_at'], 1793950000)
        self.assertEqual([(w['bucket'], w['window_minutes'], w['remaining_percent'], w['resets_at']) for w in snapshot['windows']], [
            ('codex', 10080, 54, 1794382539), ('codex', 300, 0, None), ('codex_other', 300, 79, 1794000000)])

    def test_missing_percent_and_reset_are_unknown_not_zero(self):
        result = {'rateLimitsByLimitId': {'codex': {'primary': {'usedPercent': None, 'windowDurationMins': None, 'resetsAt': None}}}}
        window = reader.normalize_limits(result, 1)['windows'][0]
        self.assertIsNone(window['remaining_percent'])
        self.assertIsNone(window['resets_at'])
        self.assertIsNone(window['window_minutes'])

    def test_legacy_result_is_used_when_named_buckets_are_absent(self):
        result = {'rateLimitsByLimitId': None, 'rateLimits': {'limitId': 'codex', 'primary': {'usedPercent': -10, 'windowDurationMins': 300, 'resetsAt': 1794000000}}}
        window = reader.normalize_limits(result, 1)['windows'][0]
        self.assertEqual((window['bucket'], window['remaining_percent']), ('codex', 100))

    def test_no_windows_is_unavailable(self):
        with self.assertRaises(reader.QuotaUnavailable):
            reader.normalize_limits({'rateLimitsByLimitId': {'codex': {'primary': None, 'secondary': None}}}, 1)

class QuotaRPCFixture(unittest.TestCase):
    def _server(self, script):
        import tempfile
        import os
        import sys
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = pathlib.Path(directory.name) / 'codex'
        # Use the test runner's interpreter, avoiding an unrelated PATH Python
        # cold start inside a fixture's deliberately short handshake deadline.
        # Private runtimes live in .app paths containing spaces; POSIX shebang
        # interpreters cannot contain spaces. A shell exec keeps this fixture
        # tied to the selected test interpreter without consulting PATH.
        import shlex
        body = path.with_suffix('.py')
        body.write_text(script, encoding='utf-8')
        path.write_text('#!/bin/sh\nexec ' + shlex.quote(sys.executable) +
                        ' -I -S -B ' + shlex.quote(str(body)) + ' "$@"\n', encoding='utf-8')
        os.chmod(path, 0o755)
        return str(path)

class QuotaRPCIntegrationTests(QuotaRPCFixture):
    def test_slow_reset_credit_details_do_not_block_quota_windows(self):
        fake = self._server(SLOW_RESET_DETAILS_SERVER)
        snapshot = reader.read_limits(fake, timeout=1)
        window = snapshot['windows'][0]
        self.assertEqual((window['remaining_percent'], window['resets_at']), (6, 1794379095))

    def test_rpc_handshake_sanitizes_response_and_handles_notifications(self):
        fake = self._server('''import json, sys
assert sys.argv[1:] == ['app-server']
messages = [json.loads(sys.stdin.readline()) for _ in range(1)]
assert messages[0]['method'] == 'initialize'
print(json.dumps({'method':'account/updated','params':{}}), flush=True)
print(json.dumps({'id':0, 'result':{'userAgent':'fake'}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
assert json.loads(sys.stdin.readline())['method'] == 'account/rateLimits/read'
result = {'accountId':'PRIVATE', 'rateLimitsByLimitId':{'codex':{'primary':{'usedPercent':25,'windowDurationMins':300,'resetsAt':1794000000},'secondary':None,'credits':{'balance':'SECRET'}}}}
print(json.dumps({'method':'something/updated','params':{}}), flush=True)
print(json.dumps({'id':1,'result':result}), flush=True)
''')
        snapshot = reader.read_limits(fake, timeout=3)
        self.assertEqual(snapshot['windows'][0]['remaining_percent'], 75)
        self.assertNotIn('PRIVATE', str(snapshot))
        self.assertNotIn('SECRET', str(snapshot))

    def test_server_error_becomes_unavailable(self):
        fake = self._server('''import json, sys
json.loads(sys.stdin.readline())
print(json.dumps({'id':0,'result':{}}), flush=True)
json.loads(sys.stdin.readline()); json.loads(sys.stdin.readline())
print(json.dumps({'id':1,'error':{'message':'private details'}}), flush=True)
''')
        with self.assertRaises(reader.QuotaUnavailable) as error:
            reader.read_limits(fake, timeout=3)
        self.assertNotIn('private details', str(error.exception))

    def test_unresponsive_server_times_out(self):
        fake = self._server('''import time
time.sleep(30)
''')
        with self.assertRaises(reader.QuotaUnavailable) as error:
            reader.read_limits(fake, timeout=0.25)
        self.assertIn('超时', str(error.exception))

    def test_expired_response_is_not_accepted_from_buffer(self):
        import os, time, types
        incoming, outgoing = os.pipe()
        stream = os.fdopen(incoming, 'rb')
        rpc = reader._RPCReader(types.SimpleNamespace(stdout=stream), time.monotonic() - 1)
        try:
            rpc.buffer = b'{"id":1,"result":{}}\n'
            with self.assertRaises(reader.QuotaUnavailable):
                rpc.response(1)
        finally:
            rpc.close()
            stream.close()
            os.close(outgoing)


class QuotaWatchIntegrationTests(QuotaRPCFixture):
    def test_continuous_timeout_source_is_bounded_and_recovers(self):
        traces = []
        server, _ = self._attempt_server('    if count in (2, 3): time.sleep(30)')
        snapshots, _ = self._watch(server, interval=1.8, timeout=1.2, diagnostic=traces.append)
        # A fast success followed by a timeout can take interval (1.8s) +
        # timeout (1.2s) + cleanup (up to 0.5s). The test receiver must not
        # expire at 3s while the correctly bounded reader is still finishing.
        statuses = [snapshots.get(timeout=6)['status'] for _ in range(4)]
        self.assertEqual(statuses, ['ok', 'unavailable', 'unavailable', 'ok'])
        details = [r for r in traces if r['event'] == 'timeout-source']
        self.assertEqual(len(details), 1)
        detail = details[0]
        self.assertEqual((detail['consecutive_timeouts'], detail['stage']), (2, 'read'))
        self.assertEqual((detail['source_hint'], detail['stdout_bytes']), ('no-stdout-reply', 0))
        self.assertTrue(detail['server_running'])
        self.assertGreaterEqual(detail['select_ms'], 1100)
        self.assertGreaterEqual(detail['thread_cpu_ms'], 0)
        self.assertEqual([r['consecutive_timeouts'] for r in traces if r['event'] == 'timeout-recovered'], [2])
        self.assertTrue(all(r['in_flight'] <= 1 for r in traces))

    def test_timeout_source_never_includes_response_contents(self):
        traces = []
        behavior = '''    if count <= 2:
        print(json.dumps({'id':9999,'result':{'secret':'PRIVATE_RESPONSE_BODY'}}), flush=True)
        time.sleep(30)'''
        server, _ = self._attempt_server(behavior)
        snapshots, _ = self._watch(server, interval=1.8, timeout=1.2, diagnostic=traces.append)
        self.assertEqual([snapshots.get(timeout=3)['status'] for _ in range(3)],
                         ['unavailable', 'unavailable', 'ok'])
        detail = next(r for r in traces if r['event'] == 'timeout-source')
        self.assertEqual(detail['source_hint'], 'unmatched-reply')
        self.assertEqual(detail['unmatched_replies'], 1)
        self.assertGreater(detail['stdout_bytes'], 0)
        self.assertNotIn('PRIVATE_RESPONSE_BODY', str(traces))

    def test_polling_skips_slow_reset_credit_details(self):
        traces = []
        snapshots, _ = self._watch(SLOW_RESET_DETAILS_SERVER, interval=0.1, timeout=1,
                                   diagnostic=traces.append)
        for _ in range(3):
            snapshot = snapshots.get(timeout=3)
            self.assertEqual(snapshot['status'], 'ok')
            self.assertEqual(snapshot['windows'][0]['resets_at'], 1794379095)
        starts = [r for r in traces if r['event'] == 'request-start']
        self.assertGreaterEqual(len(starts), 3)
        self.assertTrue(all(r['reset_details_excluded'] is True and r['in_flight'] == 1
                            for r in starts))

    def _watch(self, script, interval=60, timeout=3, diagnostic=None):
        import os, queue, threading
        fake = self._server(script)
        incoming, outgoing = os.pipe()
        control = os.fdopen(incoming)
        writer = os.fdopen(outgoing, 'w', buffering=1)
        snapshots, errors = queue.Queue(), []
        def run():
            try:
                reader.watch_limits(fake, timeout=timeout, interval=interval,
                                    control=control, emit=snapshots.put, diagnostic=diagnostic)
            except Exception as exc:
                errors.append(exc)
        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        def cleanup():
            writer.close()
            worker.join(timeout=4)
            self.assertFalse(worker.is_alive(), 'EOF must stop the watcher and its child')
            control.close()
            self.assertEqual(errors, [])
        self.addCleanup(cleanup)
        return snapshots, writer

    SERVER = '''import json, sys
assert sys.argv[1:] == ['app-server']
assert json.loads(sys.stdin.readline())['method'] == 'initialize'
print(json.dumps({'id':0,'result':{}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
count = 0
for line in sys.stdin:
    request = json.loads(line)
    assert request['method'] == 'account/rateLimits/read'
    count += 1
    used = 93 if count == 1 else 94
    result = {'rateLimitsByLimitId':{'codex':{'primary':{'usedPercent':used,'windowDurationMins':10080,'resetsAt':1794379095}}}}
    print(json.dumps({'id':request['id'],'result':result}), flush=True)
'''

    def test_polling_reuses_connection_and_updates_seven_to_six(self):
        snapshots, _ = self._watch(self.SERVER, interval=0.05)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 7)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 6)

    def test_refresh_command_does_not_wait_for_periodic_poll(self):
        snapshots, commands = self._watch(self.SERVER)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 7)
        commands.write('{"refresh":true}\n')
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 6)

    def test_sparse_notification_refetches_and_does_not_self_loop(self):
        import queue
        notice = "    print(json.dumps({'method':'account/rateLimits/updated','params':{'rateLimits':{'limitId':'codex','primary':{'usedPercent':94}}}}), flush=True)\n"
        snapshots, _ = self._watch(self.SERVER + notice)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 7)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 6)
        with self.assertRaises(queue.Empty):
            snapshots.get(timeout=0.4)

    def test_sparse_missing_values_do_not_clear_or_invent_a_change(self):
        previous = {'rateLimitsByLimitId': {'codex': {'primary': {'usedPercent':94, 'resetsAt':100}, 'secondary': {'usedPercent':20}}}}
        message = {'method':'account/rateLimits/updated', 'params':{'rateLimits':{'limitId':'codex','primary':{'usedPercent':94,'resetsAt':None},'secondary':None}}}
        self.assertFalse(reader.limits_changed(message, previous))

    def _attempt_server(self, behavior):
        import tempfile
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        attempts = pathlib.Path(directory.name) / 'attempts.jsonl'
        state = pathlib.Path(directory.name) / 'count'
        server = '''import json, os, pathlib, sys, time
attempts = pathlib.Path(ATTEMPTS)
state = pathlib.Path(STATE)
assert json.loads(sys.stdin.readline())['method'] == 'initialize'
print(json.dumps({'id':0,'result':{}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
for line in sys.stdin:
    request = json.loads(line)
    assert request['method'] == 'account/rateLimits/read'
    count = int(state.read_text()) + 1 if state.exists() else 1
    state.write_text(str(count))
    with attempts.open('a') as stream:
        stream.write(json.dumps({'count':count,'pid':os.getpid(),'at':time.time()}) + '\\n')
    BEHAVIOR
    result = {'rateLimits':{'primary':{'usedPercent':82,'windowDurationMins':300,'resetsAt':1794379095}}}
    print(json.dumps({'id':request['id'],'result':result}), flush=True)
'''
        return server.replace('ATTEMPTS', repr(str(attempts))).replace('STATE', repr(str(state))).replace('    BEHAVIOR', behavior), attempts

    def test_success_cadence_counts_from_request_start(self):
        import json
        server, attempts = self._attempt_server('    time.sleep(0.25)')
        snapshots, _ = self._watch(server, interval=0.5)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        records = [json.loads(line) for line in attempts.read_text().splitlines()]
        gap = records[1]['at'] - records[0]['at']
        self.assertLess(gap, 0.68, 'Do not add response duration to every refresh interval')
        self.assertGreater(gap, 0.35)

    def test_continuous_errors_keep_cadence_and_then_recover(self):
        import json, os
        behavior = '''    if count <= 3:
        print(json.dumps({'id':request['id'],'error':{'message':'PRIVATE TOKEN'}}), flush=True)
        continue'''
        server, attempts = self._attempt_server(behavior)
        initialized = "assert json.loads(sys.stdin.readline())['method'] == 'initialized'"
        server = server.replace(initialized, initialized + "\nprint(json.dumps({'method':'account/updated','params':{}}), flush=True)")
        snapshots, _ = self._watch(server, interval=1.2, timeout=1)
        failures = [snapshots.get(timeout=3) for _ in range(3)]
        self.assertTrue(all(value['status'] == 'unavailable' for value in failures))
        self.assertTrue(all(value.get('retain_previous') is False for value in failures))
        self.assertNotIn('PRIVATE', str(failures))
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
        records = [json.loads(line) for line in attempts.read_text().splitlines()]
        self.assertEqual(len(records), 4)
        for previous, current in zip(records, records[1:]):
            self.assertGreater(current['at'] - previous['at'], 0.8)
            self.assertLess(current['at'] - previous['at'], 2, 'Failures must not grow the retry backoff')
        for record in records[:-1]:
            with self.assertRaises(ProcessLookupError, msg='Previous servers must be reaped before reconnecting'):
                os.kill(record['pid'], 0)

    def test_timeout_closes_old_request_and_coalesces_refresh_storm(self):
        import json, os, time
        server, attempts = self._attempt_server('    if count == 1: time.sleep(30)')
        snapshots, commands = self._watch(server, interval=1.8, timeout=1.2)
        deadline = time.monotonic() + 3
        while not attempts.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(attempts.exists())
        commands.write('{"refresh":true}\n' * 500)
        commands.flush()
        self.assertEqual(snapshots.get(timeout=3)['status'], 'unavailable')
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        records = [json.loads(line) for line in attempts.read_text().splitlines()]
        self.assertEqual(len(records), 2, 'A storm must not queue one request per command')
        self.assertGreater(records[1]['at'] - records[0]['at'], 1.2,
                           'Pending refresh commands must respect a failed attempt cadence')
        self.assertLess(records[1]['at'] - records[0]['at'], 2.6)
        with self.assertRaises(ProcessLookupError):
            os.kill(records[0]['pid'], 0)

    def test_timeout_allows_previous_value_only_with_unchanged_login(self):
        import tempfile
        from unittest.mock import patch

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = patch.dict('os.environ', {'CODEX_HOME': tmp.name})
        env.start()
        self.addCleanup(env.stop)
        auth = pathlib.Path(tmp.name) / 'auth.json'
        auth.touch()
        server, _ = self._attempt_server('    if count in (2, 3): time.sleep(30)')
        snapshots, _ = self._watch(server, interval=0.9, timeout=0.5)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        failure = snapshots.get(timeout=3)
        self.assertEqual(failure['status'], 'unavailable')
        self.assertIs(failure.get('retain_previous'), True)
        auth.unlink()
        self.assertIs(snapshots.get(timeout=3).get('retain_previous'), False)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')

    def test_transient_rpc_errors_keep_reading_until_login_failure(self):
        import tempfile
        from unittest.mock import patch

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = patch.dict('os.environ', {'CODEX_HOME': tmp.name})
        env.start()
        self.addCleanup(env.stop)
        (pathlib.Path(tmp.name) / 'auth.json').touch()
        server, _ = self._attempt_server('''    errors = {
        2: 'failed to fetch codex rate limits: GET https://example.test/wham/usage failed: 503 Service Unavailable; content-type=text/plain; body=PRIVATE',
        3: 'failed to fetch codex rate limits: error sending request for url (https://example.test/wham/usage)',
        5: 'failed to fetch codex rate limits: GET https://example.test/wham/usage failed: 401 Unauthorized; content-type=text/plain; body=503 PRIVATE',
        6: 'failed to fetch codex rate limits: GET https://example.test/wham/usage failed: 502 Bad Gateway; content-type=text/plain; body=PRIVATE',
        8: 'codex account authentication required to read rate limits',
    }
    if count == 4: time.sleep(30)
    if count in errors:
        print(json.dumps({'id':request['id'],'error':{'code':-32603,'message':errors[count]}}), flush=True)
        continue''')
        traces = []
        snapshots, _ = self._watch(server, interval=1.5, timeout=1.0, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=4)['status'], 'ok')
        for retain in (True, True, True, False, False):
            failure = snapshots.get(timeout=4)
            self.assertEqual(failure['status'], 'unavailable')
            self.assertIs(failure.get('retain_previous'), retain)
            self.assertNotIn('PRIVATE', str(failure))
            self.assertNotIn('example.test', str(failure))
        self.assertEqual(snapshots.get(timeout=4)['status'], 'ok')
        self.assertIs(snapshots.get(timeout=4).get('retain_previous'), False)
        self.assertNotIn('example.test', str(traces))
        self.assertLessEqual(max(t['in_flight'] for t in traces), 1)

    def test_initialization_timeout_recovers_on_the_next_attempt(self):
        server, _ = self._attempt_server('    pass')
        marker = "assert json.loads(sys.stdin.readline())['method'] == 'initialize'"
        setup = '''boot = attempts.with_name('boot')
first = not boot.exists()
boot.write_text('started')
if first: time.sleep(30)
'''
        server = server.replace(marker, setup + marker)
        snapshots, _ = self._watch(server, interval=2.4, timeout=2)
        error = snapshots.get(timeout=3)
        self.assertEqual((error['status'], error['stage']), ('unavailable', 'initialize'))
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)

    def test_eof_during_retry_wait_stops_without_waiting_for_next_attempt(self):
        import time
        server, _ = self._attempt_server("    print(json.dumps({'id':request['id'],'error':{}}), flush=True)\n    continue")
        snapshots, commands = self._watch(server, interval=30, timeout=1)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'unavailable')
        start = time.monotonic()
        commands.write('{"stop":true}\n')
        commands.flush()
        # Cleanup joins the real watch loop and verifies it has reaped its child.
        self.doCleanups()
        self.assertLess(time.monotonic() - start, 1,
                        'Stopping must wake the retry wait rather than sleeping until the next poll')

    def test_diagnostics_match_request_start_end_and_activity(self):
        import threading
        traces = []
        background = threading.Event()
        def diagnostic(record):
            traces.append(record)
            if record['event'] == 'activity-applied' and not record['active']:
                background.set()
        snapshots, commands = self._watch(self.SERVER, interval=0.1, diagnostic=diagnostic)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        starts = [r for r in traces if r['event'] == 'request-start']
        ends = [r for r in traces if r['event'] == 'request-end']
        self.assertEqual(len(ends), 2)
        self.assertEqual([r['request_id'] for r in starts[:2]], [r['request_id'] for r in ends])
        for start, end in zip(starts, ends):
            self.assertEqual((start['in_flight'], end['in_flight']), (1, 0))
            self.assertGreaterEqual(end['at_ms'], start['at_ms'])
            self.assertGreaterEqual(end['duration_ms'], 0)
            self.assertEqual(end['outcome'], 'ok')
        commands.write('{"active":false}\n')
        commands.flush()
        self.assertTrue(background.wait(timeout=2))
        self.assertTrue(all(r['type'] == 'quota_diagnostic' and r['in_flight'] <= 1 for r in traces))
        self.assertEqual([r['sequence'] for r in traces], list(range(1, len(traces) + 1)))

    def test_timeout_diagnostics_include_cleanup_and_retry_deadline(self):
        traces = []
        server, _ = self._attempt_server('    if count == 1: time.sleep(30)')
        snapshots, _ = self._watch(server, interval=1.8, timeout=1.2, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'unavailable')
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        end = next(r for r in traces if r['event'] == 'request-end' and r['outcome'] == 'timeout')
        retry = next(r for r in traces if r['event'] == 'retry-scheduled')
        self.assertEqual(end['in_flight'], 0)
        self.assertGreaterEqual(end['cleanup_ms'], 0)
        self.assertGreaterEqual(end['response_ms'], 1100)
        starts = [r for r in traces if r['event'] == 'request-start']
        self.assertGreaterEqual(starts[1]['at_ms'], retry['next_read_ms'])
        self.assertTrue(any(r['event'] == 'connection-closed' for r in traces))


if __name__ == '__main__':
    unittest.main()
