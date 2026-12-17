import importlib.util
import io
import json
import pathlib
import unittest

spec = importlib.util.spec_from_file_location('diagnostics_export', pathlib.Path(__file__).resolve().parents[1] / 'export_diagnostics.py')
export = importlib.util.module_from_spec(spec)
spec.loader.exec_module(export)


class DiagnosticsExportTests(unittest.TestCase):
    def test_restart_cache_status_contains_no_quota_or_identity(self):
        record = export.sanitize({'type':'quota-overlay-event', 'event':'quota-status', 'state':'restored',
                                  'remaining_percent':42, 'userId':'PRIVATE'})
        self.assertNotIn('remaining_percent', record)
        self.assertNotIn('userId', record)
        self.assertIn('已恢复上次额度', next(export.text_event_lines([record], False)))
        self.assertIn('Previous reading restored', next(export.text_event_lines([record], True)))

    def test_slow_placement_summary_is_sanitized_and_localized(self):
        event = {'type':'quota-overlay-event', 'event':'placement-gap', 'state':'realigned',
                 'reason':'anchor-missing', 'attempt':3, 'episode_ms':2900, 'title':'PRIVATE', 'x':75}
        record = export.sanitize(event)
        self.assertIsNotNone(record)
        self.assertNotIn('title', record)
        self.assertNotIn('x', record)
        self.assertNotIn('reason', export.sanitize(dict(event, reason='PRIVATE')))
        for english, expected in [(False, '重新对齐'), (True, 'Realigned')]:
            line = next(export.text_event_lines([record], english))
            self.assertIn(expected, line)
            self.assertIn('2900 ms', line)
            self.assertIn('3', line)

    def test_export_drops_private_fields_and_raw_debug(self):
        event = {'type': 'quota-overlay-event', 'event': 'timeout-source', 'select_ms': '4000',
                 'stage': 'read', 'source_hint': 'no-stdout-reply', 'server_running': 'true',
                 'remaining': 75, 'pid': 123, 'path': '/Users/PRIVATE', 'token': 'SECRET'}
        output = export.sanitize(event)
        self.assertEqual(output['select_ms'], 4000)
        self.assertTrue(output['server_running'])
        self.assertNotIn('PRIVATE', str(output))
        self.assertNotIn('SECRET', str(output))
        self.assertNotIn('remaining', output)
        self.assertIsNone(export.sanitize({'eventMessage': 'Debug detail: SECRET', 'subsystem': 'com.wingsthy.codex.quotaoverlay'}))
        self.assertIsNone(export.sanitize({'eventMessage': json.dumps(event), 'subsystem': 'other'}))

    def test_unknown_values_and_nonfinite_numbers_do_not_escape(self):
        self.assertIsNone(export.sanitize({'type': 'quota-overlay-event', 'event': 'quota-status', 'state': '/Users/PRIVATE'}))
        result = export.sanitize({'type': 'quota-overlay-event', 'event': 'lookup-slow', 'wall_ms': 'NaN', 'cpu_ms': -1})
        self.assertEqual(result, {'event': 'lookup-slow'})

    def test_overflowing_numeric_field_does_not_abort_export(self):
        rows = [json.dumps({'type': 'quota-overlay-event', 'event': 'lookup-slow',
                            'wall_ms': 10**330, 'cpu_ms': '3.5', 'path': '/Users/FIXTURE-ONLY'}),
                json.dumps({'type': 'quota-overlay-event', 'event': 'placement', 'state': 'aligned'})]
        records, omitted, truncated = export.collect(rows)
        self.assertEqual(records, [{'event': 'lookup-slow', 'cpu_ms': 3.5},
                                   {'event': 'placement', 'state': 'aligned'}])
        self.assertEqual((omitted, truncated), (0, False))

    def test_preview_bounds_utf8_bytes_and_preserves_recent_complete_records(self):
        older = {'event': 'placement', 'state': 'obstructed'}
        recent = {'event': 'placement-recovery', 'state': 'result', 'outcome': 'aligned'}
        events = [older] * 9999 + [recent]
        limit = 4096
        for language, limit_notice, exported_count, latest_line in (
            ('zh-CN', '已达到导出上限', '已导出 {} 条', '定位补查 · 结果'),
            ('en', 'The export reached its limit', 'Exported {}  |', 'Placement retry · Result'),
        ):
            with self.subTest(language=language):
                full = io.StringIO()
                export.write_text(full, events, 0, False, '24h', language=language)
                bounded = io.StringIO()
                export.write_text(bounded, events, 0, False, '24h', language=language, max_bytes=limit)
                report = bounded.getvalue()
                self.assertLessEqual(len(report.encode('utf-8')), limit)
                self.assertIn(limit_notice, report)
                summary, body = report.rstrip('\n').split('\n\n', 1)
                lines = body.splitlines()
                self.assertIn(exported_count.format(len(lines)), summary)
                self.assertIn(latest_line, lines[-1])
                self.assertEqual(lines, full.getvalue().splitlines()[-len(lines):])
                self.assertNotIn(limit_notice, full.getvalue())

    def test_preview_that_fits_matches_regular_text_export(self):
        events = [{'event': 'placement', 'state': 'aligned'}]
        for truncated in (False, True):
            full = io.StringIO()
            export.write_text(full, events, 0, truncated, '24h')
            preview = io.StringIO()
            export.write_text(preview, events, 0, truncated, '24h', max_bytes=1024)
            self.assertEqual(preview.getvalue(), full.getvalue())

    def test_placement_reason_is_allowlisted(self):
        event = {'type': 'quota-overlay-event', 'event': 'placement-reason', 'state': 'sidebar-covered',
                 'frame': 'PRIVATE GEOMETRY', 'editor_text': 'PRIVATE CONTENT'}
        self.assertEqual(export.sanitize(event), {'event': 'placement-reason', 'state': 'sidebar-covered'})
        self.assertIsNone(export.sanitize(dict(event, state='PRIVATE CONTENT')))

    def test_collector_is_bounded_and_skips_legacy_text(self):
        line = json.dumps({'type': 'quota-overlay-event', 'event': 'placement', 'state': 'aligned'})
        records, omitted, truncated = export.collect([line] * (export.MAX_RECORDS + 1))
        self.assertEqual(len(records), export.MAX_RECORDS)
        self.assertTrue(truncated)
        records, omitted, truncated = export.collect(['PRIVATE', '{"eventMessage":"PRIVATE"}'])
        self.assertEqual((records, omitted, truncated), ([], 2, False))

    def test_record_limit_keeps_the_latest_events_in_scan_order(self):
        old = json.dumps({'type': 'quota-overlay-event', 'event': 'placement', 'state': 'aligned'})
        new = json.dumps({'type': 'quota-overlay-event', 'event': 'placement-reason', 'state': 'menu-covered'})
        records, omitted, truncated = export.collect([old] * export.MAX_RECORDS + ['private debug', new])
        self.assertEqual((len(records), omitted, truncated), (export.MAX_RECORDS, 1, True))
        self.assertEqual(records[-1], {'event': 'placement-reason', 'state': 'menu-covered'})

    def test_unreadable_json_does_not_discard_other_events(self):
        deep = '[' * 1500 + '0' + ']' * 1500
        wrapped = json.dumps({'subsystem': 'com.wingsthy.codex.quotaoverlay', 'eventMessage': deep})
        valid = json.dumps({'type': 'quota-overlay-event', 'event': 'placement', 'state': 'aligned'})
        records, omitted, truncated = export.collect([deep, wrapped, valid])
        self.assertEqual((records, omitted, truncated), ([{'event': 'placement', 'state': 'aligned'}], 2, False))

    def test_recovery_records_group_anonymous_instances_and_exclude_private_fields(self):
        message = {'type': 'quota-overlay-event', 'event': 'placement-recovery', 'state': 'result',
                   'attempt': '4', 'episode_ms': '2000', 'anchor': 'model-button', 'sidebar': 'true',
                   'sidebar_hit': 'true', 'lookup_at_ms': '1200', 'result_at_ms': '1250', 'hostWindow': 42,
                   'window_generation': '8',
                   'trigger': 'recovery', 'outcome': 'obstructed', 'reason': '/Users/PRIVATE', 'pid': 4567}
        rows = [json.dumps({'subsystem': 'com.wingsthy.codex.quotaoverlay', 'processID': pid,
                            'bootUUID': boot, 'timestamp': 'PRIVATE', 'eventMessage': json.dumps(message)})
                for boot, pid in [('PRIVATE-BOOT', 4567), ('PRIVATE-BOOT', 8910),
                                  ('PRIVATE-BOOT', 4567), ('OTHER-BOOT', 4567)]]
        records, omitted, truncated = export.collect(rows)
        self.assertEqual((omitted, truncated), (0, False))
        self.assertEqual([row['instance'] for row in records], [1, 2, 1, 3])
        self.assertEqual(records[0], {'event': 'placement-recovery', 'state': 'result', 'instance': 1,
                                      'attempt': 4, 'episode_ms': 2000, 'anchor': 'model-button',
                                      'sidebar': True, 'trigger': 'recovery', 'outcome': 'obstructed'})

    def test_menu_coverage_reason_survives_diagnostic_export(self):
        reason = {'type': 'quota-overlay-event', 'event': 'placement-reason', 'state': 'menu-covered'}
        recovery = {'type': 'quota-overlay-event', 'event': 'placement-recovery', 'state': 'result',
                    'reason': 'menu-covered', 'menu_probe': 'retained', 'menu_opened': 'true',
                    'menu_closed': 'false', 'gap_points': '4', 'gap_hits': '3'}
        self.assertEqual(export.sanitize(reason), {'event': 'placement-reason', 'state': 'menu-covered'})
        self.assertEqual(export.sanitize(recovery), {
            'event': 'placement-recovery', 'state': 'result', 'reason': 'menu-covered',
            'menu_probe': 'retained', 'menu_opened': True, 'menu_closed': False, 'gap_points': 4, 'gap_hits': 3,
        })
        self.assertNotIn('menu_probe', export.sanitize(dict(recovery, menu_probe='PRIVATE')))
        announced = export.sanitize(dict(recovery, menu_probe='event', menu_candidates=2, menu_bounds=1,
                                         menu_text='PRIVATE', menu_bounds_raw='PRIVATE'))
        self.assertEqual((announced['menu_probe'], announced['menu_candidates'], announced['menu_bounds']), ('event', 2, 1))
        self.assertNotIn('PRIVATE', json.dumps(announced))

    def test_text_feedback_has_relative_time_and_readable_states_only(self):
        def line(stamp, event, **fields):
            message = dict(fields, type='quota-overlay-event', event=event, token='PRIVATE-TOKEN')
            return json.dumps({'timestamp': stamp, 'processID': 54321, 'bootUUID': 'PRIVATE-BOOT',
                               'subsystem': 'com.wingsthy.codex.quotaoverlay', 'eventMessage': json.dumps(message)})

        rows = [
            line('2026-12-07 09:00:00.100000+0800', 'presentation', ordered='false', on_screen='false'),
            line('2026-12-07 01:00:02.225000+0000', 'placement-recovery', state='result',
                 attempt='2', read_ms='72.5', outcome='obstructed', reason='sidebar-covered'),
            line('2026-12-07 01:00:02.800000+0000', 'placement-recovery', state='result',
                 attempt='3', outcome='aligned', trigger='ax', periodic='true'),
            line('2026-12-07 01:00:02.900000+0000', 'placement-recovery', state='result',
                 attempt='4', outcome='aligned', trigger='anchor-watch'),
            line('2026-12-07 09:00:03.100000+0800', 'background', state='fallback-exposure-budget'),
            line('2026-12-07 09:00:04.100000+0800', 'quota-backoff', state='rate-limited', backoff_ms='60000'),
            line('PRIVATE-TIMESTAMP', 'quota-status', state='timeout'),
            'raw debug PRIVATE-MESSAGE',
        ]
        events, omitted, truncated = export.collect(rows, include_timing=True)
        output = io.StringIO()
        export.write_text(output, events, omitted, truncated, '15m')
        report = output.getvalue()
        self.assertIn('+0.000s  实例 1  圆环显示 · 已隐藏', report)
        self.assertIn('+2.125s  实例 1  定位补查 · 结果', report)
        self.assertIn('读取耗时 72.5 ms', report)
        self.assertIn('结果 被遮挡', report)
        self.assertIn('原因 侧栏覆盖主输入框', report)
        self.assertIn('结果 已对齐', report)
        self.assertIn('包含定时兜底 是', report)
        self.assertIn('触发来源 缺失锚点复查', report)
        self.assertIn('后台可见性 · 遮挡检查超出耗时上限，暂时隐藏', report)
        self.assertIn('额度查询退避 · 接口限流  ｜  重试间隔 60000 ms', report)
        self.assertIn('时间未知  实例 1  额度状态 · 读取超时', report)
        self.assertNotIn('2026-12-07', report)
        self.assertNotIn('54321', report)
        self.assertNotIn('PRIVATE', report)
        self.assertEqual(omitted, 1)
        self.assertTrue(all('offset_seconds' not in e for e in export.collect(rows)[0]))
        english = io.StringIO()
        export.write_text(english, events, omitted, truncated, '15m', language='en')
        report = english.getvalue()
        self.assertIn('+0.000s  Instance 1  Visibility · Hidden', report)
        self.assertIn('+2.125s  Instance 1  Placement retry · Result', report)
        self.assertIn('Reason Side chat covers the main composer', report)
        self.assertIn('Read time 72.5 ms', report)
        self.assertIn('Result Positioned', report)
        self.assertIn('Includes scheduled fallback Yes', report)
        self.assertIn('Trigger Missing anchor recheck', report)
        self.assertIn('Quota retry delay · Rate limited  |  Retry interval 60000 ms', report)
        self.assertIn('Time unknown  Instance 1  Quota status · Timed out', report)
        for private in ('2026-12-07', '54321', 'PRIVATE'):
            self.assertNotIn(private, report)
        self.assertNotRegex(report, r'[\u3400-\u9fff]')
