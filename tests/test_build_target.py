import pathlib
import re
import subprocess
import unittest

class BuildTargetTests(unittest.TestCase):
    def test_built_app_can_run_on_the_current_macos_version(self):
        binary = pathlib.Path(__file__).resolve().parents[1] / 'build/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay'
        if not binary.exists():
            self.skipTest('build the app first')
        info = subprocess.check_output(['xcrun', 'vtool', '-show-build', str(binary)], text=True)
        minimum = re.search(r'^\s*minos\s+([\d.]+)', info, re.MULTILINE)
        self.assertIsNotNone(minimum, 'Mach-O minimum macOS version is missing')
        current = subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip()
        version = lambda value: tuple(int(part) for part in value.split('.'))
        self.assertLessEqual(version(minimum.group(1)), version(current), 'The built app requires a newer macOS than this host')
