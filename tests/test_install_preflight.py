import os
import pathlib
import subprocess
import shutil
import tempfile
import unittest
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parents[1]


class InstallPreflightTests(unittest.TestCase):
    def test_fresh_identity_can_sign_after_atomic_directory_commit(self):
        built = ROOT / 'build/Codex Quota Overlay.app'
        if not built.exists():
            self.skipTest('build the app first')
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            app = root / 'Fixture.app'
            shutil.copytree(built, app)
            signing = root / 'Signing'
            env = dict(os.environ, CODEX_QUOTA_SIGNING_DIR=str(signing))
            try:
                first = subprocess.run(['/bin/bash', str(ROOT / 'sign-app.sh'), str(app)],
                                       env=env, capture_output=True, text=True)
                self.assertEqual(first.returncode, 0, first.stderr)
                requirement = subprocess.check_output(['/usr/bin/codesign', '-d', '-r-', str(app)], stderr=subprocess.DEVNULL)
                self.assertTrue((signing / 'overlay-signing.keychain-db').is_file())
                self.assertFalse((signing / 'private-key.pem').exists())
                self.assertFalse((signing / 'identity.p12').exists())
                second = subprocess.run(['/bin/bash', str(ROOT / 'sign-app.sh'), str(app)],
                                        env=env, capture_output=True, text=True)
                self.assertEqual(second.returncode, 0, second.stderr)
                self.assertEqual(requirement, subprocess.check_output(['/usr/bin/codesign', '-d', '-r-', str(app)], stderr=subprocess.DEVNULL))
                self.assertFalse(list(root.glob('.quota-signing*')))
            finally:
                keychain = signing / 'overlay-signing.keychain-db'
                if keychain.exists():
                    subprocess.run(['/usr/bin/security', 'delete-keychain', str(keychain)], capture_output=True)

    def test_unsupported_openssl_fails_before_signing_directory_creation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            fake = root / 'openssl'
            fake.write_text('#!/bin/sh\necho "LibreSSL 3.3.6"\n')
            fake.chmod(0o755)
            target = root / 'Signing'
            env = dict(os.environ, CODEX_QUOTA_OPENSSL=str(fake), CODEX_QUOTA_SIGNING_DIR=str(target))
            result = subprocess.run(['/bin/bash', str(ROOT / 'sign-app.sh'), str(root / 'Unused.app')],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('OpenSSL 3', result.stderr)
            self.assertFalse(target.exists())
            self.assertFalse(list(root.glob('.quota-signing*')))

    def test_failed_setup_removes_only_its_own_temporary_state(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            fake = root / 'openssl'
            fake.write_text('#!/bin/sh\nif [ "$1" = version ]; then echo "OpenSSL 3.0.0"; exit 0; fi\nexit 7\n')
            fake.chmod(0o755)
            target = root / 'Signing'
            env = dict(os.environ, CODEX_QUOTA_OPENSSL=str(fake), CODEX_QUOTA_SIGNING_DIR=str(target))
            result = subprocess.run(['/bin/bash', str(ROOT / 'sign-app.sh'), str(root / 'Unused.app')],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(target.exists())
            self.assertFalse(list(root.glob('.quota-signing*')))
            target.mkdir()
            sentinel = target / 'preserve-existing-identity'
            sentinel.write_text('existing')
            result = subprocess.run(['/bin/bash', str(ROOT / 'sign-app.sh'), str(root / 'Unused.app')],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), 'existing')
