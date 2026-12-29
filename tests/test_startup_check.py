"""Replay only synthetic process and OSLog lines, with no access to the real user."""
import os
from pathlib import Path
import subprocess
import unittest


class StartupCheckTests(unittest.TestCase):
    script = Path(__file__).resolve().parents[1] / 'scripts/check-startup.sh'

    def replay(self, stream, fixture):
        programs = self.script.read_text().split("| awk '")[1:]
        self.assertEqual(len(programs), 2)
        source = programs[stream].split("\n';", 1)[0]
        output = subprocess.run(['awk', source], input=fixture, capture_output=True,
                              env=dict(os.environ, HOME='/Users/PRIVATE', LC_ALL='C'), check=True,
                              text=True, timeout=4).stdout
        return output

    def test_process_counts_only(self):
        suffix = '/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay'
        paths = [location + suffix for location in (
            '/Users/PRIVATE/Applications', '/Applications', '/private/AppTranslocation/id/d',
            '/Volumes/PRIVATE', '/other/PRIVATE')]
        paths += ['/bad' + suffix + '.other', '/private/another-app']
        raw = ''.join(f" {pid} Fri Dec 18 19:08:54 2026    {path}\n" for pid, path in enumerate(paths, 409))
        rows = self.replay(0, raw)
        self.assertEqual(len(rows.splitlines()), 5)
        self.assertNotIn('PRIVATE', rows)
        self.assertEqual([line.split()[1] for line in rows.splitlines()],
                         ['installed', 'installed', 'translocated', 'volume', 'other'])
        report = self.replay(1, rows)
        self.assertIn('snapshot installed=2 translocated=1 volume=1 other=1', report)
        self.assertNotIn("409", report)
        self.assertEqual(report.count('no matching startup signal'), 5)

    def test_existing_instances_are_not_evidence_of_new_launch(self):
        def event(pid, time, state):
            return (f'2026-12-18 {time}.123 Df CodexQuotaOverlay[{pid}:abc] '
                    '[com.wingsthy.codex.quotaoverlay:startup] '
                    '{"event":"startup","state":"' + state + '"}\n')
        records = ('23877 translocated 2026-12-18 19:08:54\n23907 installed 2026-12-18 19:08:59\n' +
                   event(23907, '19:07:00', 'ready') + event(901, '19:09:00', 'reopened') +
                   event(23877, '19:09:01', 'image'))
        report = self.replay(1, records)
        self.assertIn('current installed: no matching startup signal', report)
        self.assertIn('current translocated: image', report)
        self.assertNotIn('23907', report)
        report = self.replay(1, records + event(23907, '19:09:02', 'ready') +
                             event(23907, '19:09:03', 'statusWindow'))
        self.assertIn('current installed: statusWindow', report)

    def test_signals_allowlist(self):
        prefix = '2026-12-18 19:07:29.095 Df '
        indicator = 'CodexQuotaOverlay: [com.wingsthy.codex.quotaoverlay:startup] '
        policy = 'syspolicyd[34] '
        target = ' (id: com.wingsthy.codex.quotaoverlay), PRIVATE'
        lines = [policy + 'Prompt shown' + target, policy + 'Adding Gatekeeper denial breadcrumb' + target,
                 'kernel AMFI: Launch Constraint Violation /Users/PRIVATE/Applications/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay',
                 indicator + '{"event":"startup","state":"ready","private":"PRIVATE"}',
                 indicator + '{"event":"startup","state":"PRIVATE"}',
                 policy + 'Prompt shown (id: com.wingsthy.codex.quotaoverlay.other)',
                 indicator + 'Overlay instance: duplicate-blocked',
                 'another-app: -1712 PRIVATE']
        summary = 'snapshot installed=0 translocated=0 volume=0 other=0\n'
        self.assertEqual(self.replay(1, ''.join(prefix + line + '\n' for line in lines)), summary +
                         ''.join('19:07:29 ' + state + '\n' for state in
                                 ['system-prompt', 'system-denial', 'launch-constraint', 'ready', 'duplicate-blocked']))
        self.assertEqual(self.replay(1, (prefix + lines[3] + '\n') * 25), summary + '19:07:29 ready\n' * 24)
        self.assertEqual(self.replay(1, ''), summary + 'no matching visible events\n')
