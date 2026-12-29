import importlib.util
import json
import os
import pathlib
import sys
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
    def test_default_intervals_and_capped_retry_policy(self):
        self.assertEqual((reader.FOREGROUND_INTERVAL, reader.BACKGROUND_INTERVAL), (30, 60))
        self.assertEqual([reader.retry_interval(30, 60, n, 0) for n in range(1, 7)],
                         [30, 60, 60, 60, 60, 60])
        self.assertEqual([reader.retry_interval(60, 60, n, 0) for n in range(1, 6)],
                         [60, 120, 180, 180, 180])
        self.assertEqual([reader.retry_interval(30, 60, 0, n) for n in range(1, 6)],
                         [60, 120, 240, 300, 300])
        self.assertEqual(reader.retry_interval(30, 60, 4, 1), 240)
        self.assertEqual(reader.retry_interval(30, 60, 2, 8), 300)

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

    def test_overview_metadata_uses_only_plan_and_reset_count(self):
        response = {'rateLimits': {'planType': 'prolite', 'primary': {'usedPercent': 30}},
                    'rateLimitResetCredits': {'availableCount': 0, 'credits': [{'id': 'PRIVATE_RESET'}]}}
        snapshot = reader.normalize_limits(response, 1799990000)
        self.assertEqual(snapshot['plan_type'], 'prolite')
        self.assertEqual(snapshot['reset_credits_available'], 0)
        self.assertNotIn('PRIVATE_RESET', str(snapshot))
        response['rateLimits']['planType'] = 'Private account detail'
        response['rateLimitResetCredits']['availableCount'] = True
        snapshot = reader.normalize_limits(response, 1799990000)
        self.assertNotIn('plan_type', snapshot)
        self.assertNotIn('reset_credits_available', snapshot)

    def test_credit_expiries_only_expose_available_unexpired_dates(self):
        def rows(credits):
            return reader.available_credit_details({'rateLimitResetCredits': {'credits': credits}}, 100)
        self.assertIsNone(rows(None))
        self.assertEqual(rows([]), [])
        self.assertEqual(rows([
            {'status': 'available', 'id': 'private', 'expiresAt': 320, 'grantedAt': 80},
            {'status': 'available', 'expiresAt': None}, {'status': 'available', 'expiresAt': 210},
            {'status': 'redeemed', 'expiresAt': 300}, {'status': 'available', 'expiresAt': 100},
            {'status': 'available'}, {'status': 'available', 'expiresAt': True},
        ]), [{'expiresAt': 210}, {'expiresAt': 320, 'grantedAt': 80}, {'expiresAt': None}])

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

    def test_plus_same_bucket_partial_map_keeps_reported_five_hour_window(self):
        week = {'windowDurationMins': 10080, 'usedPercent': 80}
        short = {'windowDurationMins': 300, 'usedPercent': 12}
        named = {'codex': {'planType': 'plus', 'primary': week}}
        legacy = {'limitId': 'codex', 'primary': short, 'secondary': week}
        result = {'rateLimitsByLimitId': named, 'rateLimits': legacy}
        def periods():
            return [(w['window_minutes'], w['remaining_percent'])
                    for w in reader.normalize_limits(result, 1)['windows']]
        self.assertEqual(periods(), [(10080, 20), (300, 88)])
        named['codex']['secondary'] = dict(short, usedPercent=18)
        self.assertEqual(periods(), [(10080, 20), (300, 82)])
        del named['codex']['secondary']
        legacy['limitId'] = 'another-model'
        self.assertEqual(periods(), [(10080, 20)])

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

    def test_out_of_range_numbers_leave_other_windows_readable(self):
        result = {'rateLimitsByLimitId': {'codex': {
            'primary': {'usedPercent': 10 ** 400, 'windowDurationMins': sys.maxsize + 1,
                        'resetsAt': 10 ** 400},
            'secondary': {'usedPercent': 82, 'windowDurationMins': 10_080, 'resetsAt': 1794379095},
        }}}
        windows = reader.normalize_limits(result, 1)['windows']
        self.assertEqual([(w['remaining_percent'], w['window_minutes'], w['resets_at']) for w in windows], [
            (None, None, None), (18, 10_080, 1794379095),
        ])

    def test_malformed_legacy_bucket_id_does_not_discard_the_reading(self):
        result = {'rateLimits': {'limitId': ['invalid'], 'primary': {'usedPercent': 82}}}
        window = reader.normalize_limits(result, 1)['windows'][0]
        self.assertEqual((window['bucket'], window['remaining_percent']), ('codex', 18))

    def test_no_windows_is_unavailable(self):
        with self.assertRaises(reader.QuotaUnavailable):
            reader.normalize_limits({'rateLimitsByLimitId': {'codex': {'primary': None, 'secondary': None}}}, 1)

class QuotaRPCFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import shlex, subprocess, tempfile
        # Starting a new executable for every fake CLI can take seconds on
        # macOS. Validate one launcher per suite, outside the RPC deadlines.
        # Each service still has its own path, process, script and CODEX_HOME.
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.launcher = pathlib.Path(directory.name) / 'codex'
        python = os.environ.get('QUOTA_TEST_CLI_PYTHON') or sys.executable
        cls.launcher.write_text('#!/bin/sh\nexec ' + shlex.quote(python) +
                                ' -I -S -B "$0.py" "$@"\n', encoding='utf-8')
        cls.launcher.chmod(0o700)
        cls.launcher.with_suffix('.py').write_text(
            'import sys\nassert sys.argv[1:] == ["app-server"]\n'
            'assert sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode\n')
        subprocess.run([cls.launcher, 'app-server'], check=True, timeout=10)

    def _write_fake_cli(self, path, script):
        path.with_suffix('.py').write_text(script, encoding='utf-8')
        if script:
            os.link(self.launcher, path)
        else:
            # Invalid/moved executable tests deliberately modify this file.
            import shutil
            shutil.copy(self.launcher, path)

    def setUp(self):
        import tempfile
        from unittest.mock import patch
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        environment = patch.dict('os.environ', {'CODEX_HOME': directory.name})
        environment.start()
        self.addCleanup(environment.stop)

    def _server(self, script):
        import tempfile
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = pathlib.Path(directory.name) / 'codex'
        self._write_fake_cli(path, script)
        return str(path)

class QuotaRPCIntegrationTests(QuotaRPCFixture):
    def test_source_preflight_needs_a_usable_window(self):
        import json
        import os
        import subprocess
        import sys
        import time

        path = self._server("""
import json, os, sys
for line in sys.stdin:
    message = json.loads(line)
    if message.get('method') == 'initialize':
        reply = {}
    elif message.get('method') == 'account/rateLimits/read':
        reply = {'rateLimits': json.loads(os.environ['QUOTA_FIXTURE_WINDOWS'])}
    else:
        continue
    print(json.dumps({'id': message['id'], 'result': reply}), flush=True)
""")
        stale = {'usedPercent': 82, 'resetsAt': int(time.time()) - 5}
        cases = [
            ({'primary': {'windowDurationMins': 300}}, False),
            ({'primary': stale}, False),
            ({'primary': {'usedPercent': 100}}, True),
            ({'primary': stale, 'secondary': {'usedPercent': 36}}, True),
        ]
        for windows, accepted in cases:
            with self.subTest(windows=windows):
                env = dict(os.environ, CODEX_QUOTA_CODEX=path, QUOTA_FIXTURE_WINDOWS=json.dumps(windows))
                result = subprocess.run([sys.executable, '-I', '-S', '-B', reader.__file__, '--check-quota'],
                                        env=env, capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode == 0, accepted, result.stdout)
                self.assertEqual(result.stdout.strip() == 'ok', accepted)

    def test_api_key_mode_probes_auth_without_publishing_subscription_quota(self):
        from unittest.mock import Mock
        rpc = Mock()
        rpc.api_key_mode = False
        rpc.account_generation = 0
        error = reader.QuotaUnavailable("Codex 登录不可用")
        rpc.response.side_effect = [error, {"account": {"type": "apiKey"}}, {"account": {"type": "apiKey"}},
                                    {"account": {"type": "chatgpt"}}, {"rateLimits": {}}]
        for request_id in (1, 2):
            with self.assertRaisesRegex(reader.QuotaUnavailable, "API Key"):
                reader._RPCReader.read_quota(rpc, request_id)
        self.assertEqual(reader._RPCReader.read_quota(rpc, 3), {"rateLimits": {}})
        methods = [call.args[0]["method"] for call in rpc.send.call_args_list]
        self.assertEqual(methods, ["account/rateLimits/read", "account/read", "account/read",
                                   "account/read", "account/rateLimits/read"])
        rpc.response.side_effect = [error, {"account": None}]
        with self.assertRaisesRegex(reader.QuotaUnavailable, "登录不可用"):
            reader._RPCReader.read_quota(rpc, 4)

    def test_acknowledging_wake_preserves_intents_and_allows_a_later_stop(self):
        import selectors
        commands = reader._WatchControl()
        self.addCleanup(commands.close)
        poller = selectors.DefaultSelector()
        self.addCleanup(poller.close)
        poller.register(commands, selectors.EVENT_READ)
        for _ in range(100):
            commands.put({'refresh': True, 'manual': True})
        self.assertTrue(poller.select(0))
        commands.acknowledge_wake()
        self.assertFalse(poller.select(0))
        commands.put({'stop': True})
        self.assertTrue(poller.select(0))
        pending = commands.take()
        self.assertTrue(pending['stop'] and pending['refresh'] and pending['manual'])
        self.assertFalse(poller.select(0))

    def test_idle_selector_can_wait_for_the_full_deadline(self):
        import os, time, types
        from unittest.mock import patch
        incoming, outgoing = os.pipe()
        self.addCleanup(os.close, outgoing)
        stream = os.fdopen(incoming, 'rb')
        self.addCleanup(stream.close)
        commands = reader._WatchControl()
        self.addCleanup(commands.close)
        rpc = reader._RPCReader(types.SimpleNamespace(stdout=stream), time.monotonic() + 5, commands=commands)
        self.addCleanup(rpc.close)
        with patch.object(rpc, '_select', return_value=[]) as select:
            self.assertIsNone(rpc.message(timeout=5))
        select.assert_called_once()
        self.assertGreater(select.call_args.args[0], 4)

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
    USAGE_SERVER = '''import json, sys
initial = json.loads(sys.stdin.readline())
experimental = initial.get('params', {}).get('capabilities', {}).get('experimentalApi') is True
print(json.dumps({'id':0,'result':{}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
user, workspace = 'user-first', 'workspace-private'
for line in sys.stdin:
    request = json.loads(line)
    if request['method'] == 'account/read':
        assert experimental and request['params'] == {'refreshToken': False}
        result = {'account': {'type':'chatgpt','email':'PRIVATE_MAIL'}, 'userId':user,
                  'workspaceRouting':{'chatgptAccountId':workspace}}
        # SWITCH_ON_ACCOUNT_READ
    else:
        assert request['method'] == 'account/rateLimits/read'
        result = {'rateLimits':{'primary':{'usedPercent':96,'windowDurationMins':300}}}
    print(json.dumps({'id':request['id'],'result':result}), flush=True)
'''

    def test_usage_identity_is_optional_and_only_emits_a_scoped_pseudonym(self):
        salt = 'a' * 64
        snapshots, commands = self._watch(self.USAGE_SERVER, interval=0.4)
        self.assertNotIn('usage_request_id', snapshots.get(timeout=3))
        commands.write('  {"usage_salt":"' + salt + '"}\n')
        first_reading = snapshots.get(timeout=3)
        self.assertNotIn('usage_account_key', first_reading)
        initial_proof = snapshots.get(timeout=3)
        self.assertEqual(initial_proof, {'type': 'quota_usage_identity',
                                         'request_id': first_reading['usage_request_id'], 'account_key': None})
        reading = snapshots.get(timeout=3)
        proof = snapshots.get(timeout=3)
        self.assertEqual(proof['type'], 'quota_usage_identity')
        self.assertEqual(proof['request_id'], reading['usage_request_id'])
        self.assertEqual(reading['usage_account_key'], proof['account_key'])
        self.assertRegex(proof['account_key'], '^[a-f0-9]{64}$')
        for private in ('user-first', 'workspace-private', 'PRIVATE_MAIL', salt):
            self.assertNotIn(private, str((proof, reading)))
        next_reading = snapshots.get(timeout=3)
        next_proof = snapshots.get(timeout=3)
        self.assertEqual(next_proof['request_id'], next_reading['usage_request_id'])
        self.assertEqual(next_proof['account_key'], proof['account_key'])
        self.assertEqual(next_reading['usage_account_key'], proof['account_key'])
        commands.write('{"usage_salt":null}\n')
        self.assertNotIn('usage_request_id', snapshots.get(timeout=3))

    def test_usage_identity_never_publishes_if_the_account_changes_during_verification(self):
        salt = 'b' * 64
        server = self.USAGE_SERVER.replace('        # SWITCH_ON_ACCOUNT_READ', '''        if user == 'user-first':
            print(json.dumps({'method':'account/updated','params':{'authMode':'chatgpt'}}), flush=True)
            user = 'user-latest' ''')
        snapshots, commands = self._watch(server, interval=0.5)
        snapshots.get(timeout=3)
        commands.write('{"usage_salt":"' + salt + '"}\n')
        old = snapshots.get(timeout=3)
        self.assertIn('usage_request_id', old)
        self.assertNotIn('usage_account_key', old)
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': False})
        first_latest = snapshots.get(timeout=3)
        pending = snapshots.get(timeout=3)
        self.assertEqual(pending, {'type': 'quota_usage_identity', 'request_id': first_latest['usage_request_id'], 'account_key': None})
        latest = snapshots.get(timeout=3)
        proof = snapshots.get(timeout=3)
        self.assertNotEqual(old['usage_request_id'], proof['request_id'])
        self.assertEqual(latest['usage_request_id'], proof['request_id'])
        self.assertEqual(latest['usage_account_key'], proof['account_key'])
        metadata = {'account': {'type': 'chatgpt'}, 'userId': 'user-latest',
                    'workspaceRouting': {'chatgptAccountId': 'workspace-private'}}
        self.assertEqual(proof['account_key'], reader.usage_account_key(metadata, salt))
        self.assertIsNone(reader.usage_account_key(dict(metadata, workspaceRouting=None), salt))
        self.assertIsNone(reader.usage_account_key(dict(metadata, userId=None), salt))
        different = dict(metadata, workspaceRouting={'chatgptAccountId': 'other-workspace'})
        self.assertNotEqual(proof['account_key'], reader.usage_account_key(different, salt))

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
        self.assertEqual([r['backoff_ms'] for r in traces if r['event'] == 'retry-scheduled'], [None, 3600])
        self.assertTrue(all(r['in_flight'] <= 1 for r in traces))

    def test_timeout_source_never_includes_response_contents(self):
        traces = []
        behavior = '''    if count <= 2:
        print(json.dumps({'id':9999,'result':{'secret':'PRIVATE_RESPONSE_BODY'}}), flush=True)
        time.sleep(30)'''
        server, _ = self._attempt_server(behavior)
        snapshots, _ = self._watch(server, interval=1.8, timeout=1.2, diagnostic=traces.append)
        self.assertEqual([snapshots.get(timeout=5)['status'] for _ in range(3)],
                         ['unavailable', 'unavailable', 'ok'])
        details = [r for r in traces if r['event'] == 'timeout-source']
        self.assertEqual([r['consecutive_timeouts'] for r in details], [1])
        detail = details[0]
        self.assertEqual(detail['source_hint'], 'unmatched-reply')
        self.assertEqual(detail['unmatched_replies'], 1)
        self.assertGreater(detail['stdout_bytes'], 0)
        self.assertNotIn('PRIVATE_RESPONSE_BODY', str(traces))

    def test_cold_start_policy(self):
        self.assertEqual(reader.FIRST_READ_TIMEOUT, 10)
        self.assertEqual([reader.retry_interval(30, 60, n, 0, cold=True) for n in range(1, 5)],
                         [10, 20, 30, 60])
        self.assertEqual([reader.retry_interval(60, 60, n, 0, cold=True) for n in range(1, 4)],
                         [10, 20, 30])
        self.assertEqual(reader.retry_interval(30, 60, 1, 1, cold=True), 60)
        self.assertEqual(reader.retry_interval(30, 60, 0, 0, cold=True), 30)

    def test_cold_start_accepts_slow_first_quota(self):
        server = SLOW_RESET_DETAILS_SERVER.replace('    result =', '    time.sleep(6.25)\n    result =')
        snapshots, _ = self._watch(server, timeout=None)
        self.assertEqual(snapshots.get(timeout=12)['status'], 'ok')

    def _routing_restart(self, order, scenario='timeout', diagnostic=None):
        import time
        root = pathlib.Path(os.environ['CODEX_HOME'])
        (root / 'auth.json').touch()
        cache_dir = root / (order + '-' + scenario)
        script = r"""import sys,json,os,time
json.loads(sys.stdin.readline())
print(json.dumps({'id':0,'result':{}}), flush=True)
sys.stdin.readline()
quota = json.loads(sys.stdin.readline())
first = json.loads(sys.stdin.readline())
assert quota['method']=='account/rateLimits/read'
assert first['method']=='account/read' and first['params']=={'refreshToken':False}
who = {'account':{'type':'chatgpt'},'userId':'A','workspaceRouting':{'chatgptAccountId':'team'}}
def packet(data):
    return (json.dumps(data)+'\n').encode()
proof = packet({'id': first['id'], 'result': who})
ready = packet({'method':'account/updated','params':{'authMode':'chatgpt','reason':'workspaceRoutingReady'}})
if order == 'later':
    os.write(1, proof)
    time.sleep(.15)
    os.write(1, ready)
else:
    os.write(1, proof + ready if order == 'together' else ready * 4 + proof)
second = json.loads(sys.stdin.readline())
assert second['method']=='account/read' and second['params']=={'refreshToken':False}
assert first['id']!=second['id']
if scenario == 'switch':
    who['userId']='B'
if scenario == 'workspace':
    who['workspaceRouting']['chatgptAccountId']='other'
reply = packet({'id':second['id'],'result':who})
live = packet({'id':quota['id'],'result':{'rateLimits':{'primary':{
    'usedPercent':13,'windowDurationMins':300,'resetsAt':int(time.time())+500}}}})
if scenario == 'logout':
    reply += packet({'method':'account/updated','params':{'authMode':None}})
if scenario == 'live-first':
    os.write(1, live)
    time.sleep(.08)
os.write(1, reply)
if scenario in ('switch','workspace','logout','cold'):
    os.write(1, live)
for line in sys.stdin:
    raise AssertionError('Unexpected queued query')
"""
        cli = self._server('order = %r\nscenario = %r\n' % (order, scenario) + script)
        login = reader._credential_file_version()
        cache = reader._RestartCache(cache_dir, cli)
        now = int(time.time())
        cache.verify({'account':{'type':'chatgpt'},'userId':'A',
                      'workspaceRouting':{'chatgptAccountId':'team'}}, login, now)
        cache.save(reader.normalize_limits({'rateLimits':{
            'primary':{'usedPercent':82,'windowDurationMins':300,'resetsAt':now-1},
            'secondary':{'usedPercent':92,'windowDurationMins':10080,'resetsAt':now+300}}}, now-20), login)
        if scenario == 'cold':
            cache.clear()
        return self._watch(script, cli=cli, cache_dir=cache_dir, timeout=1.2, manual_interval=5,
                           interval=30, background_interval=60, diagnostic=diagnostic)

    def test_routing_ready_without_prior_cache_is_not_an_account_change(self):
        rows, _ = self._routing_restart('later', 'cold')
        self.assertEqual(rows.get(timeout=4).get('status'), 'ok')

    def test_routing_ready_restart_orders_and_timeout(self):
        for order in ('together','notice-first','later'):
            with self.subTest(order=order):
                rows, control = self._routing_restart(order)
                saved = rows.get(timeout=4)
                self.assertEqual(saved.get('type'), 'quota_restored', saved)
                self.assertEqual([w['remaining_percent'] for w in saved['windows']], [None, 8])
                failure = rows.get(timeout=4)
                self.assertEqual(failure.get('message'), '读取额度超时')
                self.assertTrue(failure['retain_previous'])
                control.write('{"stop":true}\n')

    def test_restored_cache_does_not_delay_first_live_retry_on_focus_change(self):
        import uuid
        traces = []
        rows, control = self._routing_restart('together', diagnostic=traces.append)
        self.assertEqual(rows.get(timeout=4)['type'], 'quota_restored')
        failure = rows.get(timeout=4)
        self.assertEqual(failure['message'], '读取额度超时')
        self.assertTrue(failure['retain_previous'])
        start = next(r for r in traces if r['event'] == 'request-start')
        retry = next(r for r in traces if r['event'] == 'retry-scheduled')
        self.assertAlmostEqual(retry['next_read_ms'] - start['at_ms'], 10_000, delta=100)
        details = [r for r in traces if r['event'] == 'timeout-source']
        self.assertEqual([(r['stage'], r['source_hint'], r['consecutive_timeouts']) for r in details],
                         [('read', 'stdout-without-reply', 1)])
        self.assertEqual(retry['backoff_ms'], 10_000)
        for active in (False, True):
            token = str(uuid.uuid4())
            control.write(json.dumps({'active': active, 'refresh': True, 'manual_id': token}) + '\n')
            feedback = rows.get(timeout=3)
            self.assertEqual((feedback['id'], feedback['outcome']), (token, 'retry-scheduled'))
            self.assertLessEqual(feedback['retry_in_seconds'], failure['retry_in_seconds'] + .05)
            applied = [r for r in traces if r['event'] == 'activity-applied'][-1]
            self.assertEqual(applied['active'], active)
            self.assertAlmostEqual(applied['next_read_ms'], retry['next_read_ms'], delta=50)
            self.assertAlmostEqual(applied['next_connect_ms'], retry['next_read_ms'], delta=50)
        self.assertEqual([r['in_flight'] for r in traces if r['event'] == 'request-start'], [1])

    def test_routing_ready_never_rebinds_old_quota_after_account_change(self):
        import queue
        for scenario in ('switch', 'workspace', 'logout'):
            with self.subTest(scenario=scenario):
                rows, control = self._routing_restart('together', scenario)
                self.assertEqual(rows.get(timeout=4), {'type':'quota_account_changed','logged_out':scenario=='logout'})
                with self.assertRaises(queue.Empty):
                    rows.get(timeout=.2)
                control.write('{"stop":true}\n')

    def test_routing_ready_late_verification_does_not_replace_live_read(self):
        import queue
        rows, _ = self._routing_restart('notice-first', 'live-first')
        live = rows.get(timeout=4)
        self.assertEqual(live.get('status'), 'ok')
        self.assertEqual(live['windows'][0]['remaining_percent'], 87)
        with self.assertRaises(queue.Empty):
            rows.get(timeout=.3)

    def test_restart_cache_requires_current_identity_and_unexpired_period(self):
        root = pathlib.Path(os.environ['CODEX_HOME'])
        auth = root / 'auth.json'
        auth.touch()
        login = reader._credential_file_version()
        scope = {'account': {'type': 'chatgpt'}, 'userId': 'private-user',
                 'workspaceRouting': {'chatgptAccountId': 'private-team'}}
        cache = reader._RestartCache(root / 'cache', '/cli')
        sample = reader.normalize_limits({'rateLimits': {
            'primary': {'usedPercent': 50, 'windowDurationMins': 300, 'resetsAt': 1050},
            'secondary': {'usedPercent': 0, 'windowDurationMins': 10080, 'resetsAt': 1800}}}, 1000)
        sample.update(reset_credits_available=2, usage_account_key='private-key')
        def reopen(identity=scope, path='/cli', now=1049):
            store = reader._RestartCache(root / 'cache', path)
            return store.verify(identity, reader._credential_file_version(), now)
        cache.verify(scope, login, 1000)
        cache.save(sample, login)
        file = next((root / 'cache').iterdir())
        self.assertEqual(file.stat().st_mode & 0o777, 0o600)
        self.assertNotIn('private', file.read_text())
        self.assertNotIn('reset_credits', file.read_text())
        self.assertEqual(reopen()['windows'][0]['remaining_percent'], 50)
        self.assertIsNone(reopen(now=1050)['windows'][0]['remaining_percent'])
        self.assertEqual(reopen(now=1051)['windows'][1]['remaining_percent'], 100)
        for args in [dict(now=1600), dict(now=999), dict(path='/other'), dict(identity={}),
                     dict(identity=dict(scope, userId='other')),
                     dict(identity=dict(scope, workspaceRouting={'chatgptAccountId':'other'}))]:
            cache.save(sample, login)
            self.assertIsNone(reopen(**args))
        cache.save(sample, login)
        auth.write_text("changed")
        self.assertIsNone(reopen())
        file.write_text('{')
        self.assertIsNone(reopen())

    def test_restart_restores_during_pending_quota_then_discards_on_logout(self):
        import time
        root = pathlib.Path(os.environ['CODEX_HOME'])
        (root / 'auth.json').touch()
        directory = root / 'cache'
        server = """import json,sys,time
assert json.loads(sys.stdin.readline())['params']['capabilities']['experimentalApi']
print(json.dumps({'id':0,'result':{}}), flush=True)
sys.stdin.readline()
quota = json.loads(sys.stdin.readline())
assert quota['method']=='account/rateLimits/read'
proof = json.loads(sys.stdin.readline())
assert proof['method']=='account/read' and proof['params']=={'refreshToken':False}
identity={'account':{'type':'chatgpt'},'userId':'user','workspaceRouting':{'chatgptAccountId':'ws'}}
print(json.dumps({'id':proof['id'],'result':identity}),flush=True)
# AFTER_PROOF
result={'rateLimits':{'primary':{'usedPercent':65,'windowDurationMins':300,'resetsAt':int(time.time())+500}}}
print(json.dumps({'id':quota['id'],'result':result}),flush=True)
for line in sys.stdin: pass
"""
        cli = self._server(server)
        first, control = self._watch(server, cache_dir=directory, cli=cli)
        fresh = first.get(timeout=4)
        self.assertEqual(fresh['windows'][0]['remaining_percent'], 35)
        control.write('{"stop":true}\n')
        pathlib.Path(cli + '.py').write_text(server.replace('# AFTER_PROOF', """time.sleep(.25)
print(json.dumps({'method':'account/updated','params':{'authMode':None}}),flush=True)"""))
        second, commands = self._watch(server, cache_dir=directory, cli=cli)
        saved = second.get(timeout=4)
        self.assertEqual(saved['type'], 'quota_restored')
        self.assertEqual(saved['fetched_at'], fresh['fetched_at'])
        self.assertEqual(second.get(timeout=4), {'type':'quota_account_changed','logged_out':True})
        time.sleep(.1)
        self.assertFalse(list(directory.iterdir()))
        self.assertTrue(second.empty())

    def test_restart_slow_identity_cannot_block_or_replace_a_live_read(self):
        import time
        root = pathlib.Path(os.environ['CODEX_HOME'])
        (root / 'auth.json').touch()
        directory = root / 'cache'
        server = """import json,sys,time
json.loads(sys.stdin.readline())
print(json.dumps({'id':0,'result':{}}), flush=True)
sys.stdin.readline()
quota = json.loads(sys.stdin.readline())
proof = json.loads(sys.stdin.readline())
result={'rateLimits':{'primary':{'usedPercent':88,'windowDurationMins':300,'resetsAt':int(time.time())+500}}}
print(json.dumps({'id':quota['id'],'result':result}),flush=True)
time.sleep(.2)
identity={'account':{'type':'chatgpt'},'userId':'user','workspaceRouting':{'chatgptAccountId':'ws'}}
print(json.dumps({'id':proof['id'],'result':identity}),flush=True)
for line in sys.stdin: pass
"""
        data, control = self._watch(server, cache_dir=directory)
        self.assertEqual(data.get(timeout=4)['windows'][0]['remaining_percent'], 12)
        file = directory / 'last-quota.json'
        until = time.monotonic() + 3
        while not file.exists() and time.monotonic() < until:
            time.sleep(.02)
        self.assertTrue(file.exists())
        self.assertTrue(data.empty())

    def test_restart_warm_fallback_then_new_data_and_account_switch(self):
        import time
        root = pathlib.Path(os.environ['CODEX_HOME'])
        (root / 'auth.json').touch()
        directory = root / 'cache'
        server = """import json,sys,time
json.loads(sys.stdin.readline())
print(json.dumps({'id':0,'result':{}}), flush=True)
sys.stdin.readline()
quota = json.loads(sys.stdin.readline())
proof = json.loads(sys.stdin.readline())
identity={'account':{'type':'chatgpt'},'userId':'user','workspaceRouting':{'chatgptAccountId':'ws'}}
print(json.dumps({'id':proof['id'],'result':identity}),flush=True)
time.sleep(.15)
result={'rateLimits':{'primary':{'usedPercent':22,'windowDurationMins':300,'resetsAt':int(time.time())+500}}}
print(json.dumps({'id':quota['id'],'result':result}),flush=True)
for line in sys.stdin: pass
"""
        cli = self._server(server)
        login = reader._credential_file_version()
        cache = reader._RestartCache(directory, cli)
        now = int(time.time())
        cache.verify({'account':{'type':'chatgpt'},'userId':'user','workspaceRouting':{'chatgptAccountId':'ws'}},
                     login, now)
        cache.save(reader.normalize_limits({'rateLimits':{'primary':{
            'usedPercent':95,'windowDurationMins':300,'resetsAt':now+500}}}, now-30), login)
        data, control = self._watch(server, cli=cli, cache_dir=directory)
        self.assertEqual(data.get(timeout=4)['windows'][0]['remaining_percent'], 5)
        self.assertEqual(data.get(timeout=3)['windows'][0]['remaining_percent'], 78)
        control.write('{"stop":true}\n')
        pathlib.Path(cli + '.py').write_text(server.replace("'userId':'user'", "'userId':'other'"))
        data, _ = self._watch(server, cli=cli, cache_dir=directory)
        self.assertNotIn('type', data.get(timeout=4), 'The other account cannot reuse a prior value')

    def test_default_reader_accepts_reply_past_four_seconds(self):
        server = SLOW_RESET_DETAILS_SERVER.replace('    result =', '    time.sleep(4.25)\n    result =')
        snapshots, _ = self._watch(server, timeout=None)
        self.assertEqual(snapshots.get(timeout=9)['status'], 'ok')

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

    def test_disclosure_requests_details_once_then_resumes_lightweight_reads(self):
        import uuid
        token = str(uuid.uuid4())
        server = self.SERVER.replace("    print(json.dumps({'id':request['id'],'result':result})",
            """    if not request['params']['excludeResetCreditDetails']:
        result['rateLimitResetCredits'] = {'availableCount': 2, 'credits': [
            {'id': 'private', 'status': 'available', 'expiresAt': 2500000000},
            {'id': 'private', 'status': 'available', 'expiresAt': 2400000000}]}
    print(json.dumps({'id':request['id'],'result':result})""")
        traces = []
        snapshots, commands = self._watch(server, interval=.5, manual_interval=.15, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        commands.write(json.dumps({'refresh': True, 'manual_id': token, 'credit_details': True}) + '\n')
        self.assertEqual(snapshots.get(timeout=3)['reset_credits_available'], 2)
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_refresh_feedback', 'id': token,
                                                    'outcome': 'credit-details', 'credits': [{'expiresAt': 2400000000}, {'expiresAt': 2500000000}]})
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        starts = [e for e in traces if e['event'] == 'request-start']
        self.assertEqual([e['reset_details_excluded'] for e in starts[:3]], [True, False, True])
        self.assertTrue(all(e['in_flight'] == 1 for e in starts))
        self.assertGreaterEqual(starts[1]['at_ms'] - starts[0]['at_ms'], 145)

    def test_failed_disclosure_does_not_clear_quota(self):
        import uuid
        server = self.SERVER.replace('    count += 1', """    if not request['params']['excludeResetCreditDetails']:
        print(json.dumps({'id':request['id'],'error':{'code':-32603,'message':'503 service unavailable'}}), flush=True)
        continue
    count += 1""")
        snapshots, commands = self._watch(server, manual_interval=.1)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        token = str(uuid.uuid4())
        commands.write(json.dumps({'refresh': True, 'manual_id': token, 'credit_details': True}) + '\n')
        feedback = snapshots.get(timeout=3)
        self.assertEqual((feedback['type'], feedback['id']), ('quota_refresh_feedback', token))
        self.assertNotEqual(feedback['outcome'], 'credit-details')
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')

    def test_account_switch_discards_in_flight_credit_rows(self):
        import uuid
        server = self.SERVER.replace('    count += 1', """    if not request['params']['excludeResetCreditDetails']:
        changed = {'method':'account/updated','params':{'authMode':'chatgpt'}}
        print(json.dumps(changed), flush=True)
    count += 1""")
        snapshots, commands = self._watch(server, manual_interval=.1)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        token = str(uuid.uuid4())
        commands.write(json.dumps({'refresh': True, 'manual_id': token, 'credit_details': True}) + '\n')
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': False})
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_refresh_feedback', 'id': token, 'outcome': 'deferred'})
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')

    def _watch(self, script, interval=60, timeout=3, diagnostic=None, background_interval=60, manual_interval=0, cache_dir=None, cli=None):
        import os, queue, threading
        fake = cli or self._server(script)
        incoming, outgoing = os.pipe()
        control = os.fdopen(incoming)
        writer = os.fdopen(outgoing, 'w', buffering=1)
        snapshots, errors = queue.Queue(), []
        def run():
            try:
                reader.watch_limits(fake, **({} if timeout is None else {'timeout': timeout}), interval=interval,
                                    background_interval=background_interval,
                                    control=control, emit=snapshots.put, diagnostic=diagnostic,
                                    manual_interval=manual_interval, cache_dir=cache_dir)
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

    def test_missing_cli_after_disconnect_yields_to_native_source_recovery(self):
        import threading
        from unittest.mock import patch
        behavior = '''    if count == 2:
        pathlib.Path(sys.argv[0]).with_suffix('').unlink()
        sys.exit(0)'''
        server, attempts = self._attempt_server(behavior)
        fake = self._server(server)
        incoming, outgoing = os.pipe()
        running = threading.Event()
        results = []

        def watch():
            with patch.dict(os.environ, {'CODEX_QUOTA_SOURCE': 'desktop'}):
                with os.fdopen(incoming) as control:
                    reader.watch_limits(fake, interval=0.3, control=control, emit=results.append)
                    running.set()

        thread = threading.Thread(target=watch, daemon=True)
        thread.start()
        try:
            self.assertTrue(running.wait(4), 'The reader must exit so Swift can rediscover the approved CLI')
            self.assertEqual([row.get('message') for row in results], [None, 'Codex 已停止响应', '找不到 Codex CLI'])
            self.assertNotIn('desktop_retry_in_seconds', results[-1], 'A failed query keeps the regular retry policy')
            self.assertEqual(len(attempts.read_text().splitlines()), 2)
        finally:
            os.close(outgoing)
            thread.join(timeout=3)

    def test_existing_invalid_desktop_cli_yields_to_native_source_recovery(self):
        import threading
        from unittest.mock import patch

        fake = pathlib.Path(self._server(''))
        fake.write_text(f'#!{fake.with_name("absent-interpreter")}\n', encoding='utf-8')
        before = fake.stat()
        incoming, outgoing = os.pipe()
        stopped = threading.Event()
        records, traces = [], []

        def watch():
            with os.fdopen(incoming) as control:
                reader.watch_limits(str(fake), control=control, emit=records.append, diagnostic=traces.append)
                stopped.set()

        with patch.dict(os.environ, {'CODEX_QUOTA_SOURCE': 'desktop'}):
            thread = threading.Thread(target=watch, daemon=True)
            thread.start()
            try:
                self.assertTrue(stopped.wait(2), 'An unusable desktop executable must yield to the native supervisor')
                self.assertEqual(len(records), 1)
                self.assertEqual(records[0]['message'], '无法启动 Codex CLI')
                self.assertFalse(records[0]['retain_previous'])
                self.assertEqual(records[0]['failed_executable'], {
                    'device': before.st_dev, 'inode': before.st_ino,
                    'change_seconds': before.st_ctime_ns // 1_000_000_000,
                    'change_nanoseconds': before.st_ctime_ns % 1_000_000_000,
                })
                self.assertTrue(fake.exists())
                self.assertFalse(any(r['event'] == 'request-start' or 'failed_executable' in r for r in traces))
            finally:
                os.close(outgoing)
                thread.join(timeout=3)

    def test_replaced_desktop_cli_yields_to_native_verification_before_spawn(self):
        from unittest.mock import patch

        fake = pathlib.Path(self._server(''))
        identity = fake.stat()
        seconds, nanoseconds = divmod(identity.st_ctime_ns, 1_000_000_000)
        fingerprint = f'{identity.st_dev}:{identity.st_ino}:{seconds}:{nanoseconds}'
        # Keep a different executable at the same path.
        replacement = fake.with_name('replacement')
        replacement.write_bytes(fake.read_bytes())
        replacement.chmod(0o700)
        replacement.replace(fake)
        incoming, outgoing = os.pipe()
        records = []
        with os.fdopen(incoming) as control:
            try:
                with patch.dict(os.environ, {
                    'CODEX_QUOTA_SOURCE': 'desktop', 'CODEX_QUOTA_DESKTOP_STAMP': fingerprint,
                }), patch.object(reader.subprocess, 'Popen', side_effect=AssertionError('Unverified executable')):
                    reader.watch_limits(str(fake), control=control, emit=records.append)
            finally:
                os.close(outgoing)
        self.assertEqual([record.get('message') for record in records], ['找不到 Codex CLI'])
        self.assertFalse(records[0]['retain_previous'])

    def test_custom_cli_and_transient_spawn_failure_keep_normal_retries(self):
        import errno
        from unittest.mock import patch

        launch = reader.subprocess.Popen
        for source, code in [('custom', errno.ENOEXEC), ('desktop', errno.EAGAIN)]:
            with self.subTest(source=source):
                blocked = True

                def first_launch_fails(*args, **kwargs):
                    nonlocal blocked
                    if blocked:
                        blocked = False
                        raise OSError(code, 'PRIVATE-FIXTURE')
                    return launch(*args, **kwargs)

                with patch.dict(os.environ, {'CODEX_QUOTA_SOURCE': source}), \
                     patch.object(reader.subprocess, 'Popen', side_effect=first_launch_fails):
                    records, commands = self._watch(self.SERVER, interval=0.2)
                    failure = records.get(timeout=3)
                    self.assertEqual(failure['message'], '无法启动 Codex CLI')
                    self.assertNotIn('failed_executable', failure)
                    self.assertNotIn('PRIVATE-FIXTURE', str(failure))
                    self.assertEqual(records.get(timeout=3)['status'], 'ok')
                    commands.write('{"stop":true}\n')

    def test_manual_feedback_follows_the_requested_read_and_respects_backoff(self):
        import json
        import uuid
        server = self.SERVER.replace('    used =', '''    if count == 3:
        error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://example.test/usage failed: 429 Too Many Requests'}
        print(json.dumps({'id': request['id'], 'error': error}), flush=True)
        continue
    used =''')
        snapshots, commands = self._watch(server)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')

        def refresh():
            manual_id = str(uuid.uuid4())
            commands.write(json.dumps({'refresh': True, 'manual': True, 'manual_id': manual_id}) + '\n')
            return manual_id

        first = refresh()
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 6)
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_refresh_feedback', 'id': first, 'outcome': 'ok'})
        second = refresh()
        self.assertEqual(snapshots.get(timeout=3)['message'], 'Codex 额度接口限流')
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_refresh_feedback', 'id': second, 'outcome': 'rate-limited'})
        third = refresh()
        feedback = snapshots.get(timeout=3)
        remaining = feedback.pop('retry_in_seconds')
        self.assertGreater(remaining, 0)
        self.assertLessEqual(remaining, 60)
        self.assertEqual(feedback, {'type': 'quota_refresh_feedback', 'id': third, 'outcome': 'retry-scheduled'})

    def test_rapid_manual_refreshes_share_the_automatic_request_cooldown(self):
        import json
        import queue
        import time
        import uuid
        traces = []
        snapshots, commands = self._watch(self.SERVER, manual_interval=5, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        ids = [str(uuid.uuid4()) for _ in range(20)]
        commands.write(''.join(json.dumps({'refresh': True, 'manual_id': token}) + '\n' for token in ids))
        cutoff = time.monotonic() + 5.5
        feedback = []
        while time.monotonic() < cutoff:
            try:
                feedback.append(snapshots.get(timeout=max(0, cutoff - time.monotonic())))
            except queue.Empty:
                break
        self.assertTrue(feedback)
        self.assertTrue(all(row.get('id') in ids and row.get('outcome') == 'cooldown' for row in feedback))
        self.assertEqual(len([r for r in traces if r['event'] == 'request-start']), 1)
        manual_id = str(uuid.uuid4())
        commands.write(json.dumps({'refresh': True, 'manual_id': manual_id}) + '\n')
        self.assertEqual(snapshots.get(timeout=2)['status'], 'ok')
        self.assertEqual(snapshots.get(timeout=2)['outcome'], 'ok')
        starts = [r['at_ms'] for r in traces if r['event'] == 'request-start']
        self.assertGreaterEqual(starts[1] - starts[0], 5000)

    def test_logout_discards_the_inflight_response_without_starting_another_read(self):
        import json
        import queue
        import uuid
        server, attempts = self._attempt_server('''    if count == 2:
        print(json.dumps({'method':'account/updated','params':{'authMode':None,'planType':None}}), flush=True)
        time.sleep(0.4)
        print(json.dumps({'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':93}}}}), flush=True)
        continue''')
        snapshots, commands = self._watch(server)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
        manual_id = str(uuid.uuid4())
        commands.write(json.dumps({'refresh': True, 'manual_id': manual_id}) + '\n')
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': True})
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_refresh_feedback', 'id': manual_id,
                                                    'outcome': 'auth-unavailable'})
        with self.assertRaises(queue.Empty):
            snapshots.get(timeout=0.35)
        self.assertEqual(len(attempts.read_text().splitlines()), 2)

    def test_automatic_refresh_after_logout_respects_recent_query_cooldown(self):
        import queue

        for trigger in ('foreground', 'layout'):
            with self.subTest(trigger=trigger):
                server, attempts = self._attempt_server('''    if count == 1:
        logout = {'method':'account/updated','params':{'authMode':None}}
        old = {'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':82}}}}
        os.write(sys.stdout.fileno(), (json.dumps(logout) + '\\n' + json.dumps(old) + '\\n').encode())
        continue''')
                activities = queue.Queue()
                starts = []

                def diagnostic(record):
                    if record['event'] == 'request-start':
                        starts.append(record)
                    if record['event'] == 'activity-applied' and record['changed']:
                        activities.put(record['active'])

                snapshots, commands = self._watch(server, interval=30, manual_interval=5, diagnostic=diagnostic)
                self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': True})
                if trigger == 'foreground':
                    commands.write('{"active":false}\n')
                    self.assertFalse(activities.get(timeout=2))
                    commands.write('{"active":true}\n')
                    self.assertTrue(activities.get(timeout=2))
                else:
                    commands.write('{"refresh":true,"manual":false}\n' * 20)

                next_result = snapshots.get(timeout=7)
                commands.write('{"stop":true}\n')
                self.assertEqual(next_result['message'], 'Codex 登录不可用')
                self.assertFalse(next_result['retain_previous'])
                self.assertEqual(len(attempts.read_text().splitlines()), 2)
                self.assertEqual([row['in_flight'] for row in starts], [1, 1])
                self.assertEqual(starts[1]['reason'], 'foreground' if trigger == 'foreground' else 'refresh')
                gap = starts[1]['at_ms'] - starts[0]['at_ms']
                self.assertGreaterEqual(gap, 4995, f'{trigger} started another query after only {gap:.1f} ms')

    def test_switch_discards_inflight_quota_and_coalesces_account_notifications(self):
        import json
        import queue
        import uuid
        for count in (1, 4):
            with self.subTest(notifications=count):
                server, attempts = self._attempt_server('''    if count == 2:
        for _ in range(NOTIFICATIONS):
            print(json.dumps({'method':'account/updated','params':{'authMode':'chatgpt','planType':'plus'}}), flush=True)
            time.sleep(0.03)
        used = 93
    else:
        used = 82 if count == 1 else 19
    print(json.dumps({'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':used}}}}), flush=True)
    continue'''.replace('NOTIFICATIONS', str(count)))
                traces = []
                snapshots, commands = self._watch(server, diagnostic=traces.append)
                self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
                manual_id = str(uuid.uuid4())
                commands.write(json.dumps({'refresh': True, 'manual_id': manual_id}) + '\n')
                self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': False})
                self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 81)
                self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_refresh_feedback', 'id': manual_id, 'outcome': 'ok'})
                with self.assertRaises(queue.Empty):
                    snapshots.get(timeout=0.35)
                self.assertEqual(len(attempts.read_text().splitlines()), 3)
                self.assertTrue(all(r['in_flight'] <= 1 for r in traces))
                self.assertEqual([event['outcome'] for event in traces if event['event'] == 'request-end'],
                                 ['ok', 'account-changed', 'ok'])

    def test_account_event_already_buffered_after_old_reply_clears_quota_before_publication(self):
        server, attempts = self._attempt_server('''    if count == 2:
        old = {'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':93}}}}
        new = {'method':'account/updated','params':{'authMode':'chatgpt','planType':'plus','reason':None}}
        os.write(sys.stdout.fileno(), (json.dumps(old) + '\\n' + json.dumps(new) + '\\n').encode())
        continue
    if count == 3:
        new = {'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':19}}}}
        routing = {'method':'account/updated','params':{'authMode':'chatgpt','planType':'plus','reason':'workspaceRoutingReady'}}
        os.write(sys.stdout.fileno(), (json.dumps(new) + '\\n' + json.dumps(routing) + '\\n').encode())
        continue''')
        snapshots, commands = self._watch(server)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
        commands.write('{"refresh":true}\n')
        self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': False})
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 81)
        self.assertEqual(len(attempts.read_text().splitlines()), 3)

    def test_saved_account_change_discards_the_response_and_reconnects(self):
        import json
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as home, patch.dict('os.environ', {'CODEX_HOME': home}):
            auth_file = pathlib.Path(home) / 'auth.json'
            auth_file.touch()
            server, attempts = self._attempt_server('''    if count == 2:
        candidate = pathlib.Path(os.environ['CODEX_HOME']) / 'auth.new'
        candidate.touch()
        candidate.replace(candidate.with_name('auth.json'))
        print(json.dumps({'id':request['id'],'result':{'rateLimits':{'primary':{'usedPercent':93}}}}), flush=True)
        continue''')
            snapshots, commands = self._watch(server, interval=0.8)
            self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
            commands.write('{"refresh":true}\n')
            self.assertEqual(snapshots.get(timeout=3), {'type': 'quota_account_changed', 'logged_out': False})
            self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
            pids = [json.loads(line)['pid'] for line in attempts.read_text().splitlines()]
            self.assertEqual(len(pids), 3)
            self.assertEqual(pids[0], pids[1])
            self.assertNotEqual(pids[1], pids[2])

    @unittest.skipUnless(sys.platform == 'darwin', 'uses macOS file change notifications')
    def test_saved_account_switch_wakes_idle_reader_and_only_publishes_latest_account(self):
        import json
        auth_file = pathlib.Path(os.environ['CODEX_HOME']) / 'auth.json'
        auth_file.write_text('A')
        server, attempts = self._attempt_server('    pass')
        server = server.replace('for line in sys.stdin:', '''auth = pathlib.Path(os.environ['CODEX_HOME']) / 'auth.json'
startup_usage = {1: 82, 2: 93, 3: 19}[auth.stat().st_size]
for line in sys.stdin:''').replace("'usedPercent':82", "'usedPercent':startup_usage")
        traces = []
        snapshots, _ = self._watch(server, manual_interval=1, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)

        def replace_auth(value):
            replacement = auth_file.with_suffix('.new')
            replacement.write_text(value)
            replacement.replace(auth_file)

        replace_auth('BB')
        self.assertEqual(snapshots.get(timeout=0.7), {'type': 'quota_account_changed', 'logged_out': False})
        replace_auth('CCC')
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 81)
        pids = [json.loads(line)['pid'] for line in attempts.read_text().splitlines()]
        self.assertEqual(len(pids), 2)
        self.assertNotEqual(pids[0], pids[1])
        starts = [row['at_ms'] for row in traces if row['event'] == 'request-start']
        self.assertGreaterEqual(starts[1] - starts[0], 1000)

    @unittest.skipUnless(sys.platform == 'darwin', 'uses macOS symbolic link notifications')
    def test_auth_file_link_switch_clears_old_quota_immediately(self):
        home = pathlib.Path(os.environ['CODEX_HOME'])
        first, second = home / 'account-a', home / 'account-b'
        first.write_text('A')
        second.write_text('BB')
        auth = home / 'auth.json'
        auth.symlink_to(first)
        self._check_idle_link_switch(auth, second)
        self.assertEqual(first.read_text(), 'A', 'The old target must stay intact to exercise link replacement')

    @unittest.skipUnless(sys.platform == 'darwin', 'uses macOS symbolic link notifications')
    def test_saved_home_link_switch_clears_old_quota_immediately(self):
        from unittest.mock import patch

        root = pathlib.Path(os.environ['CODEX_HOME'])
        first, second = root / 'account-a', root / 'account-b'
        first.mkdir()
        second.mkdir()
        (first / 'auth.json').write_text('A')
        (second / 'auth.json').write_text('BB')
        home = root / 'current'
        home.symlink_to(first, target_is_directory=True)
        env = patch.dict('os.environ', {'CODEX_HOME': str(home)})
        env.start()
        self.addCleanup(env.stop)
        self._check_idle_link_switch(home, second)

    @unittest.skipUnless(sys.platform == 'darwin', 'uses macOS file change notifications')
    def test_active_login_observer_ignores_unrelated_directory_writes(self):
        home = pathlib.Path(os.environ['CODEX_HOME'])
        auth = home / 'auth.json'
        auth.write_text('A')
        watcher = reader._CredentialWake()
        self.addCleanup(watcher.close)
        (home / 'other-state').touch()
        self.assertEqual(watcher.queue.control(None, 1, 0.1), [],
                         'Other files must not add wakes to a working login observer')
        auth.write_text('BB')
        self.assertTrue(watcher.queue.control(None, 1, 1))

    def _check_idle_link_switch(self, link, replacement):
        import json

        server, attempts = self._attempt_server('    pass')
        server = server.replace('for line in sys.stdin:', '''auth = pathlib.Path(os.environ['CODEX_HOME']) / 'auth.json'
startup_usage = {1: 82, 2: 19}[auth.stat().st_size]
for line in sys.stdin:''').replace("'usedPercent':82", "'usedPercent':startup_usage")
        traces = []
        snapshots, _ = self._watch(server, manual_interval=1, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
        draft = link.with_name(link.name + '.new')
        draft.symlink_to(replacement)
        draft.replace(link)
        self.assertEqual(snapshots.get(timeout=0.8), {'type': 'quota_account_changed', 'logged_out': False})
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 81)
        pids = [json.loads(line)['pid'] for line in attempts.read_text().splitlines()]
        self.assertEqual(len(pids), 2)
        self.assertNotEqual(pids[0], pids[1])
        starts = [row['at_ms'] for row in traces if row['event'] == 'request-start']
        self.assertGreaterEqual(starts[1] - starts[0], 1000)

    def test_sparse_notification_shares_next_periodic_read(self):
        import queue
        traces = []
        notice = "    print(json.dumps({'method':'account/rateLimits/updated','params':{'rateLimits':{'limitId':'codex','primary':{'usedPercent':94}}}}), flush=True)\n"
        snapshots, _ = self._watch(self.SERVER + notice, interval=0.9, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 7)
        with self.assertRaises(queue.Empty):
            snapshots.get(timeout=0.4)
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 6)
        starts = [trace for trace in traces if trace['event'] == 'request-start']
        self.assertEqual(starts[1]['reason'], 'notification')
        self.assertGreaterEqual(starts[1]['at_ms'] - starts[0]['at_ms'], 850)
        with self.assertRaises(queue.Empty):
            snapshots.get(timeout=0.4)

    def test_foreground_reuses_fresh_reading_and_refreshes_stale_reading(self):
        import queue
        activity, traces = queue.Queue(), []
        def diagnostic(record):
            traces.append(record)
            if record['event'] == 'activity-applied':
                activity.put(record['active'])
        snapshots, control = self._watch(self.SERVER, interval=1.0, background_interval=3,
                                         diagnostic=diagnostic)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        control.write('{"active":false}\n')
        self.assertIs(activity.get(timeout=2), False)
        control.write('{"active":true,"refresh":true,"manual":false}\n')
        self.assertIs(activity.get(timeout=2), True)
        with self.assertRaises(queue.Empty):
            snapshots.get(timeout=0.35)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        control.write('{"active":false}\n')
        self.assertIs(activity.get(timeout=2), False)
        with self.assertRaises(queue.Empty):
            snapshots.get(timeout=1.1)
        control.write('{"active":true}\n')
        self.assertIs(activity.get(timeout=2), True)
        self.assertEqual(snapshots.get(timeout=0.65)['status'], 'ok')
        self.assertEqual([r['reason'] for r in traces if r['event'] == 'request-start'],
                         ['startup', 'periodic', 'foreground'])

    def test_changed_path_only_removes_extra_live_timeout_backoff(self):
        import queue
        server, _ = self._attempt_server('    if count in (2, 3): time.sleep(30)')
        events, records = queue.Queue(), []

        def diagnostic(record):
            records.append(record)
            if record['event'] == 'activity-applied':
                events.put(record)

        snapshots, control = self._watch(server, interval=1.6, background_interval=3.2,
                                         timeout=0.8, diagnostic=diagnostic)
        self.assertEqual(snapshots.get(timeout=4)['status'], 'ok')
        first = snapshots.get(timeout=6)
        self.assertEqual(first['message'], '读取额度超时')
        self.assertNotIn('path_retry_id', first)
        second = snapshots.get(timeout=6)
        self.assertEqual(second['message'], '读取额度超时')
        starts = [r for r in records if r['event'] == 'request-start']
        self.assertEqual(len(starts), 3)
        last = starts[-1]
        token = last['request_id']
        self.assertEqual(second.get('path_retry_id'), token)

        def signal(active, identifier):
            control.write(json.dumps({'active': active, 'path_recovered': identifier}) + '\n')
            return events.get(timeout=2)

        stale = signal(True, token - 1)
        self.assertAlmostEqual(stale['next_read_ms'] - last['next_read_ms'], 1600, delta=50)
        # A reconnect in the background must respect its full interval. Switching
        # back to the foreground reuses the same request's start time.
        background = signal(False, token)
        self.assertAlmostEqual(background['next_read_ms'] - last['next_read_ms'], 1600, delta=50)
        foreground = signal(True, token)
        self.assertAlmostEqual(foreground['next_read_ms'], last['next_read_ms'], delta=50)
        self.assertEqual(foreground['next_read_ms'], foreground['next_connect_ms'])
        update = snapshots.get(timeout=5)
        self.assertEqual(update.get('type'), 'quota_retry_delay')
        self.assertAlmostEqual(update['retry_in_seconds'] * 1000,
                               max(0, foreground['next_read_ms'] - foreground['at_ms']), delta=50)
        for _ in range(20):
            control.write(json.dumps({'path_recovered': token, 'refresh': True}) + '\n')
        self.assertEqual(snapshots.get(timeout=5)['status'], 'ok')
        starts = [r for r in records if r['event'] == 'request-start']
        self.assertEqual(len(starts), 4)
        self.assertGreaterEqual(starts[-1]['at_ms'] - last['at_ms'], 1590)
        self.assertEqual(sum(r.get('reason') == 'path-change' for r in records), 1)
        self.assertEqual(max(r['in_flight'] for r in records), 1)

    def test_network_signal_never_shortens_startup_or_throttle(self):
        import queue
        server, _ = self._attempt_server('''    if count == 4:
        error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://example.test/usage failed: 429 Too Many Requests; body=PRIVATE'}
        print(json.dumps({'id': request['id'], 'error': error}), flush=True)
        continue
    if count != 3: time.sleep(30)''')
        events = queue.Queue()
        def diagnostic(record):
            if record['event'] in ('retry-scheduled', 'activity-applied'):
                events.put(record)

        snapshots, control = self._watch(server, interval=1.8, background_interval=2.5,
                                         timeout=0.8, diagnostic=diagnostic)
        for expected in ('timeout', 'timeout', 'ok', 'rate-limited', 'timeout', 'timeout'):
            failure = snapshots.get(timeout=6)
            self.assertNotIn('path_retry_id', failure)
            if expected == 'ok':
                self.assertEqual(failure['status'], 'ok')
                continue
            before = events.get(timeout=2)
            self.assertEqual(before.get('outcome'), expected)
            control.write(json.dumps({'active': True, 'path_recovered': before['request_id']}) + '\n')
            after = events.get(timeout=2)
            self.assertAlmostEqual(after['next_read_ms'], before['next_read_ms'], delta=15)

    def test_return_to_foreground_caps_pending_background_timeout(self):
        from unittest.mock import patch
        server, _ = self._attempt_server('    if count == 2: time.sleep(30)')
        traces = []
        with patch.object(reader, 'FOREGROUND_TIMEOUT_CAP', 1.5):
            snapshots, control = self._watch(server, interval=0.4, background_interval=4,
                                             timeout=0.7, diagnostic=traces.append)
            self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
            control.write('{"active":false}\n')
            self.assertEqual(snapshots.get(timeout=8)['message'], '读取额度超时')
            control.write('{"active":true}\n')
            self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        starts = [r['at_ms'] for r in traces if r['event'] == 'request-start']
        self.assertGreaterEqual(starts[2] - starts[1], 1490)
        self.assertLess(starts[2] - starts[1], 4000)

    def test_rate_limit_backs_off_and_retains_quota_across_focus_changes(self):
        import queue, tempfile
        from unittest.mock import patch

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        env = patch.dict('os.environ', {'CODEX_HOME': tmp.name})
        env.start()
        self.addCleanup(env.stop)
        (pathlib.Path(tmp.name) / 'auth.json').touch()
        server, _ = self._attempt_server('''    if count in (2, 3):
        error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://example.test/usage failed: 429 Too Many Requests; body=PRIVATE'}
        print(json.dumps({'id': request['id'], 'error': error}), flush=True)
        continue''')
        activity, traces = queue.Queue(), []
        def diagnostic(record):
            traces.append(record)
            if record['event'] == 'activity-applied':
                activity.put(record['active'])
        snapshots, control = self._watch(server, interval=0.3, background_interval=0.8,
                                         timeout=1.0, diagnostic=diagnostic)
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        for _ in range(2):
            error = snapshots.get(timeout=3)
            self.assertEqual(error['message'], 'Codex 额度接口限流')
            self.assertIs(error['retain_previous'], True)
            control.write('{"active":false,"refresh":true}\n')
            self.assertIs(activity.get(timeout=2), False)
            control.write('{"active":true,"refresh":true}\n')
            self.assertIs(activity.get(timeout=2), True)
        self.assertEqual(snapshots.get(timeout=4)['status'], 'ok')
        retries = [r for r in traces if r['event'] == 'retry-scheduled']
        starts = [r for r in traces if r['event'] == 'request-start']
        self.assertEqual([(r['outcome'], r['backoff_ms']) for r in retries],
                         [('rate-limited', 800), ('rate-limited', 1600)])
        for start, retry in zip(starts[2:], retries):
            self.assertGreaterEqual(start['at_ms'], retry['next_read_ms'])
        self.assertTrue(all(r['in_flight'] <= 1 for r in traces))
        self.assertNotIn('PRIVATE', str(traces))
        self.assertNotIn('example.test', str(traces))

    def test_retry_keeps_rate_limit_backoff_until_a_successful_read(self):
        import json
        import uuid

        server, _ = self._attempt_server('''    if count == 4:
        old = {'id': request['id'], 'result': {'rateLimits': {'primary': {'usedPercent': 93}}}}
        changed = {'method': 'account/updated', 'params': {'authMode': 'chatgpt'}}
        os.write(sys.stdout.fileno(), (json.dumps(old) + '\\n' + json.dumps(changed) + '\\n').encode())
        continue
    status = {1: '429 Too Many Requests', 2: '503 Service Unavailable',
              3: '429 Too Many Requests', 6: '429 Too Many Requests'}.get(count)
    if status:
        error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://example.test/usage failed: ' + status}
        print(json.dumps({'id': request['id'], 'error': error}), flush=True)
        continue''')
        traces = []
        snapshots, control = self._watch(server, interval=0.3, background_interval=0.8, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=3)['message'], 'Codex 额度接口限流')
        self.assertEqual(snapshots.get(timeout=3)['message'], 'Codex 额度接口暂时不可用')
        token = str(uuid.uuid4())
        control.write(json.dumps({'refresh': True, 'manual_id': token}) + '\n')
        feedback = snapshots.get(timeout=3)
        remaining = feedback.pop('retry_in_seconds')
        self.assertGreaterEqual(remaining, 0)
        self.assertLessEqual(remaining, 0.8)
        self.assertEqual(feedback, {'type': 'quota_refresh_feedback', 'id': token, 'outcome': 'retry-scheduled'})
        self.assertEqual(snapshots.get(timeout=3)['message'], 'Codex 额度接口限流')
        self.assertEqual(snapshots.get(timeout=4), {'type': 'quota_account_changed', 'logged_out': False})
        self.assertEqual(snapshots.get(timeout=4)['windows'][0]['remaining_percent'], 18)
        self.assertEqual(snapshots.get(timeout=3)['message'], 'Codex 额度接口限流')

        retries = [record for record in traces if record['event'] == 'retry-scheduled']
        self.assertEqual([(record['outcome'], record['backoff_ms']) for record in retries], [
            ('rate-limited', 800), ('transient-rpc-error', 800), ('rate-limited', 1600), ('rate-limited', 800),
        ])
        starts = [record for record in traces if record['event'] == 'request-start']
        for retry, start in zip(retries[:3], starts[1:4]):
            self.assertGreaterEqual(start['at_ms'], retry['next_read_ms'])
        self.assertGreaterEqual(starts[4]['at_ms'] - starts[3]['at_ms'], 1600)
        self.assertLess(starts[5]['at_ms'] - starts[4]['at_ms'], 800)
        self.assertTrue(all(record['in_flight'] <= 1 for record in traces))

    def test_sparse_missing_values_do_not_clear_or_invent_a_change(self):
        previous = {'rateLimitsByLimitId': {'codex': {'primary': {'usedPercent':94, 'resetsAt':100}, 'secondary': {'usedPercent':20}}}}
        message = {'method':'account/rateLimits/updated', 'params':{'rateLimits':{'limitId':'codex','primary':{'usedPercent':94,'resetsAt':None},'secondary':None}}}
        self.assertFalse(reader.limits_changed(message, previous))

    def test_malformed_quota_notifications_do_not_interrupt_a_valid_window(self):
        import json

        server, attempts = self._attempt_server('''    if count == 1:
        result = {'rateLimitsByLimitId': {'codex': {'primary': ['invalid'],
            'secondary': {'usedPercent': 82, 'windowDurationMins': 10080}}}}
        reply = {'id': request['id'], 'result': result}
        invalid_id = {'method': 'account/rateLimits/updated', 'params': {'rateLimits': {
            'limitId': ['invalid'], 'primary': {'usedPercent': 51}}}}
        corrected = {'method': 'account/rateLimits/updated', 'params': {'rateLimits': {
            'limitId': 'codex', 'primary': {'usedPercent': 51}}}}
        too_deep = b'{"method":"account/rateLimits/updated","params":' + b'[' * 1100 + b'0' + b']' * 1100 + b'}\\n'
        messages = ''.join(json.dumps(line) + '\\n' for line in (reply, invalid_id, corrected)).encode()
        os.write(sys.stdout.fileno(), too_deep + messages)
        continue''')
        snapshots, control = self._watch(server)
        self.assertEqual([(w['remaining_percent'], w['window_minutes'])
                          for w in snapshots.get(timeout=3)['windows']], [(18, 10_080)])
        control.write('{"refresh":true}\n')
        self.assertEqual(snapshots.get(timeout=3)['status'], 'ok')
        records = [json.loads(line) for line in attempts.read_text().splitlines()]
        self.assertEqual(len(records), 2)
        self.assertEqual(records[0]['pid'], records[1]['pid'])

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
        # The injected hangs last 30 s. Give the newly spawned test CLI
        # enough time to initialize even with a cold interpreter.
        snapshots, _ = self._watch(server, interval=1.6, timeout=1.1)
        first = snapshots.get(timeout=5)
        self.assertEqual(first['status'], 'ok', first)
        failure = snapshots.get(timeout=5)
        self.assertEqual(failure['status'], 'unavailable')
        self.assertIs(failure.get('retain_previous'), True)
        auth.unlink()
        if sys.platform == 'darwin':
            self.assertEqual(snapshots.get(timeout=0.7), {'type': 'quota_account_changed', 'logged_out': False})
        self.assertIs(snapshots.get(timeout=5).get('retain_previous'), False)
        self.assertEqual(snapshots.get(timeout=5)['status'], 'ok')

    @unittest.skipUnless(sys.platform == 'darwin', 'uses macOS login file notifications')
    def test_first_login_reconnects_without_waiting_for_the_periodic_retry(self):
        server, attempts = self._attempt_server("""    if count == 1:
        print(json.dumps({'id':request['id'],'error':{'code':-32603,
              'message':'codex account authentication required to read rate limits'}}), flush=True)
        continue""")
        snapshots, control = self._watch(server, interval=30, manual_interval=1)
        self.assertEqual(snapshots.get(timeout=4)['message'], 'Codex 登录不可用')
        control.write('{"active":false}\n')
        home = pathlib.Path(os.environ['CODEX_HOME'])
        for i in range(2):
            pending = home / 'new-login'
            pending.write_text(str(i))
            pending.replace(home / 'auth.json')
        self.assertEqual(snapshots.get(timeout=3), {'type':'quota_account_changed', 'logged_out':False})
        self.assertEqual(snapshots.get(timeout=4)['windows'][0]['remaining_percent'], 18)
        records = [json.loads(row) for row in attempts.read_text().splitlines()]
        self.assertEqual(len(records), 2)
        self.assertNotEqual(records[0]['pid'], records[1]['pid'])
        self.assertGreaterEqual(records[1]['at'] - records[0]['at'], 0.95)

    def test_reconnect_timeout_retains_only_verified_live_quota(self):
        # The reader sees a valid quota, a 503, then a stalled replacement
        # server. Only an unchanged, previously verified scope may survive.
        root = pathlib.Path(os.environ['CODEX_HOME'])
        (root / 'auth.json').touch()
        for scenario in ('verified', 'unknown', 'expired', 'routing', 'replaced'):
            with self.subTest(scenario=scenario):
                script = """import json,sys,time,pathlib,os
case = CASE
marker = pathlib.Path(os.environ['CODEX_HOME']) / (case + '.started')
assert json.loads(sys.stdin.readline())['method'] == 'initialize'
if marker.exists():
    if case == 'routing':
        print(json.dumps({'method':'account/updated','params':{'authMode':'chatgpt','reason':'workspaceRoutingReady'}}),flush=True)
    if case == 'replaced':
        launcher = pathlib.Path(sys.argv[0]).with_suffix('')
        launcher.unlink()
        launcher.touch(mode=0o700)
    time.sleep(30)
marker.touch()
print(json.dumps({'id':0,'result':{}}),flush=True)
sys.stdin.readline()
quota=json.loads(sys.stdin.readline())
proof=json.loads(sys.stdin.readline())
identity={'account':{'type':'chatgpt'},'userId':'fixture','workspaceRouting':{'chatgptAccountId':'test'}}
print(json.dumps({'id':proof['id'],'result':{} if case=='unknown' else identity}),flush=True)
expiry=int(time.time()) + (-1 if case=='expired' else 600)
result={'rateLimits':{'primary':{'usedPercent':65,'windowDurationMins':300,'resetsAt':expiry}}}
print(json.dumps({'id':quota['id'],'result':result}),flush=True)
request=json.loads(sys.stdin.readline())
error={'code':-32603,'message':'failed to fetch codex rate limits: GET https://example.test/usage failed: 503 Service Unavailable'}
print(json.dumps({'id':request['id'],'error':error}),flush=True)
for line in sys.stdin: pass
""".replace('CASE', repr(scenario))
                rows, control = self._watch(script, interval=.4, timeout=2, cache_dir=root / scenario)
                try:
                    self.assertEqual(rows.get(timeout=6)['status'], 'ok')
                    failure = rows.get(timeout=6)
                    self.assertEqual((failure['stage'], failure['message']), ('read', 'Codex 额度接口暂时不可用'))
                    reconnect = rows.get(timeout=6)
                    self.assertEqual((reconnect['stage'], reconnect['message']), ('initialize', '读取额度超时'))
                    self.assertIs(reconnect['retain_previous'], scenario == 'verified')
                finally:
                    control.write('{"stop":true}\n')

    def test_transient_rpc_errors_keep_reading_until_login_failure(self):
        (pathlib.Path(os.environ['CODEX_HOME']) / 'auth.json').touch()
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
        # After a 401 the reader checks the account mode. Reply explicitly
        # instead of crashing the fake server on that extra, non-quota RPC.
        marker = "    assert request['method'] == 'account/rateLimits/read'"
        server = server.replace(marker, """    if request['method'] == 'account/read':
        print(json.dumps({'id':request['id'],'result':{'account':None}}),flush=True)
        continue
""" + marker)
        traces = []
        # This case tests error classification, not a one-second startup SLA.
        # The deliberate 30s stall still exceeds the fixture's RPC deadline.
        snapshots, _ = self._watch(server, interval=1.5, timeout=3, diagnostic=traces.append)
        def expect(attempt, message=None, retain=None):
            item = snapshots.get(timeout=8)
            context = [(t['event'], t.get('stage'), t.get('outcome'), t.get('duration_ms'))
                       for t in traces[-6:]]
            expected = ('unavailable', 'read', message, retain) if message else ('ok', None, None, None)
            self.assertNotIn('PRIVATE', str(item))
            self.assertNotIn('example.test', str(item))
            self.assertEqual(tuple(item.get(k) for k in ('status', 'stage', 'message', 'retain_previous')),
                             expected, (attempt, context))

        expect(1)
        expect(2, 'Codex 额度接口暂时不可用', True)
        expect(3, 'Codex 额度接口暂时不可用', True)
        expect(4, '读取额度超时', True)
        expect(5, 'Codex 登录不可用', False)
        expect(6, 'Codex 额度接口暂时不可用', False)
        expect(7)
        expect(8, 'Codex 登录不可用', False)
        self.assertNotIn('example.test', str(traces))
        self.assertLessEqual(max(t['in_flight'] for t in traces), 1)

    def test_login_replaced_while_closing_cli_cannot_republish_cached_quota(self):
        import tempfile
        from unittest.mock import patch

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        auth = pathlib.Path(tmp.name) / 'auth.json'
        auth.touch()
        incoming = auth.with_suffix('.new')
        incoming.touch()
        shutdown = reader._shutdown

        def replace_login_during_shutdown(process, rpc):
            if incoming.exists():
                incoming.replace(auth)
            shutdown(process, rpc)

        env = patch.dict(os.environ, {'CODEX_HOME': tmp.name})
        env.start()
        self.addCleanup(env.stop)
        closing = patch.object(reader, '_shutdown', side_effect=replace_login_during_shutdown)
        closing.start()
        self.addCleanup(closing.stop)
        server, _ = self._attempt_server('''    if count == 2:
        error = {'code': -32603, 'message': 'failed to fetch codex rate limits: GET https://example.test/usage failed: 503 Service Unavailable'}
        print(json.dumps({'id': request['id'], 'error': error}), flush=True)
        continue''')
        server = server.replace("'usedPercent':82", "'usedPercent':82 if count == 1 else 36")
        traces = []
        snapshots, commands = self._watch(server, interval=0.6, diagnostic=traces.append)
        self.assertEqual(snapshots.get(timeout=4)['windows'][0]['remaining_percent'], 18)
        self.assertEqual(snapshots.get(timeout=4), {'type': 'quota_account_changed', 'logged_out': False})
        self.assertEqual(snapshots.get(timeout=4)['windows'][0]['remaining_percent'], 64)
        commands.write('{"stop":true}\n')
        failed = [trace for trace in traces if trace.get('outcome') == 'transient-rpc-error'
                  and trace['event'] == 'request-end']
        self.assertEqual([trace['retain_previous'] for trace in failed], [False])
        self.assertLessEqual(max(trace['in_flight'] for trace in traces), 1)

    def test_initialization_timeout_recovers_on_the_next_attempt(self):
        server, _ = self._attempt_server('    pass')
        marker = "assert json.loads(sys.stdin.readline())['method'] == 'initialize'"
        setup = '''boot = attempts.with_name('boot')
first = not boot.exists()
boot.write_text('started')
if first: time.sleep(30)
'''
        server = server.replace(marker, setup + marker)
        traces = []
        snapshots, _ = self._watch(server, interval=2.4, timeout=2, diagnostic=traces.append)
        error = snapshots.get(timeout=3)
        self.assertEqual((error['status'], error['stage']), ('unavailable', 'initialize'))
        self.assertEqual(snapshots.get(timeout=3)['windows'][0]['remaining_percent'], 18)
        self.assertEqual([(r['stage'], r['in_flight']) for r in traces if r['event'] == 'timeout-source'],
                         [('initialize', 0)])
        self.assertEqual([r['consecutive_timeouts'] for r in traces if r['event'] == 'timeout-recovered'], [1])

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

    def test_termination_during_watch_cleanup_does_not_leave_busy_cli_alive(self):
        import signal
        import subprocess
        import tempfile
        import time

        server = '''import json, os, signal, sys, time
from pathlib import Path
root = Path(__file__).parent
signal.signal(signal.SIGTERM, lambda *_: (root / 'terminating').touch())
assert json.loads(sys.stdin.readline())['method'] == 'initialize'
print(json.dumps({'id': 0, 'result': {}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
assert json.loads(sys.stdin.readline())['method'] == 'account/rateLimits/read'
with (root / 'busy').open('w') as fd:
    fd.write(str(os.getpid()))
time.sleep(30)
'''

        def wait_for(path):
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if path.exists():
                    return
                time.sleep(0.01)
            self.fail('The isolated App Server did not enter ' + path.name)

        for close_control in (True, False):
            with self.subTest(close_control=close_control), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                cli = root / 'codex'
                self._write_fake_cli(cli, server)
                env = dict(os.environ, CODEX_HOME=directory, CODEX_QUOTA_SOURCE='custom', CODEX_QUOTA_CODEX=str(cli))
                with subprocess.Popen([sys.executable, '-I', '-S', '-B', str(MODULE), '--watch'], cwd=root, env=env,
                                      stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                      start_new_session=True) as watcher:
                    try:
                        busy = root / 'busy'
                        wait_for(busy)
                        if close_control:
                            watcher.stdin.close()
                        else:
                            watcher.terminate()
                        wait_for(root / 'terminating')
                        self.assertIsNone(watcher.poll())
                        watcher.terminate()
                        self.assertEqual(watcher.wait(timeout=3), 0)
                        with self.assertRaises(ProcessLookupError, msg='The old CLI must exit before the watcher exits'):
                            os.kill(int(busy.read_text()), 0)
                    finally:
                        try:
                            os.killpg(watcher.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass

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
        self.assertEqual([(r['stage'], r['source_hint']) for r in traces if r['event'] == 'timeout-source'],
                         [('read', 'no-stdout-reply')])
        self.assertEqual([r['consecutive_timeouts'] for r in traces if r['event'] == 'timeout-recovered'], [1])
        starts = [r for r in traces if r['event'] == 'request-start']
        self.assertGreaterEqual(starts[1]['at_ms'], retry['next_read_ms'])
        self.assertTrue(any(r['event'] == 'connection-closed' for r in traces))


if __name__ == '__main__':
    unittest.main()
