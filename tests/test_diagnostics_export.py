import importlib.util
import json
import pathlib
import unittest

spec = importlib.util.spec_from_file_location('diagnostics_export', pathlib.Path(__file__).resolve().parents[1] / 'export_diagnostics.py')
export = importlib.util.module_from_spec(spec)
spec.loader.exec_module(export)


class DiagnosticsExportTests(unittest.TestCase):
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
