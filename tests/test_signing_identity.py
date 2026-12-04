import pathlib
import shutil
import subprocess
import tempfile
import unittest


class SigningIdentityTests(unittest.TestCase):
    def test_changed_build_keeps_identity_and_rejects_other_signers(self):
        project = pathlib.Path(__file__).resolve().parents[1]
        built_app = project / 'build/Codex Quota Overlay.app'
        if not built_app.exists():
            self.skipTest('build the app first')

        def run(*arguments):
            return subprocess.run(arguments, text=True, capture_output=True, check=True)

        with tempfile.TemporaryDirectory() as directory:
            app = pathlib.Path(directory) / 'Overlay.app'
            shutil.copytree(built_app, app)
            run('/bin/bash', str(project / 'sign-app.sh'), str(app))
            requirement = run('/usr/bin/codesign', '-d', '-r-', str(app)).stdout.strip()
            expression = requirement.removeprefix('designated => ')
            before = run('/usr/bin/codesign', '-dvvv', str(app)).stderr
            (app / 'Contents/Resources/update-marker.txt').write_text('a changed release')
            run('/bin/bash', str(project / 'sign-app.sh'), str(app))
            after = run('/usr/bin/codesign', '-dvvv', str(app)).stderr
            before_hash = next(line for line in before.splitlines() if line.startswith('CDHash='))
            after_hash = next(line for line in after.splitlines() if line.startswith('CDHash='))
            self.assertNotEqual(before_hash, after_hash)
            self.assertEqual(requirement, run('/usr/bin/codesign', '-d', '-r-', str(app)).stdout.strip())
            run('/usr/bin/codesign', '--verify', '--strict', '-R=' + expression, str(app))

            run('/usr/bin/codesign', '--force', '--sign', '-', str(app))
            untrusted = subprocess.run(
                ['/usr/bin/codesign', '--verify', '-R=' + expression, str(app)],
                capture_output=True)
            self.assertNotEqual(untrusted.returncode, 0, 'The same bundle ID alone must not grant the signing identity')
