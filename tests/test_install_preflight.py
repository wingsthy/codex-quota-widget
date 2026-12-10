import os
import pathlib
import plistlib
import subprocess
import shutil
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class InstallPreflightTests(unittest.TestCase):
    def test_source_install_routes_the_built_app_to_the_native_installer(self):
        with tempfile.TemporaryDirectory(prefix='quota-source-install-') as directory:
            root = pathlib.Path(directory)
            workspace = root / 'source'
            user_home = root / 'home'
            fixture_bin = root / 'bin'
            for folder in (workspace / 'scripts', user_home, fixture_bin):
                folder.mkdir(parents=True)
            shutil.copy2(ROOT / 'install.sh', workspace)
            shutil.copy2(ROOT / 'scripts/environment.sh', workspace / 'scripts')
            build = workspace / 'build.sh'
            build.write_text('#!/bin/sh\nset -eu\n[ "$CODEX_QUOTA_BUNDLE_PYTHON" = 0 ]\nmkdir "$1/Codex Quota Overlay.app"\n')
            build.chmod(0o700)
            compiler = fixture_bin / 'swiftc'
            compiler.write_text('''#!/bin/sh
set -eu
for argument do target="$argument"; done
cat > "$target" <<'HELPER'
#!/bin/sh
set -eu
[ -d "$1" ]
[ "$2" = "$CODEX_QUOTA_PYTHON" ]
[ "$3" = "$TEST_CODEX" ]
[ "$4" = "--desktop-cli" ]
printf '%s\\n' "$1" > "$TEST_RECEIPT"
HELPER
chmod +x "$target"
''')
            compiler.chmod(0o700)
            cli = fixture_bin / 'codex'
            cli.touch(mode=0o700)
            receipt = root / 'native-invocation'
            environment = dict(os.environ, HOME=str(user_home), PATH=f'{fixture_bin}:/usr/bin:/bin:/usr/sbin:/sbin',
                               CODEX_QUOTA_PYTHON=sys.executable, TEST_CODEX=str(cli), TEST_RECEIPT=str(receipt))
            result = subprocess.run(['/bin/bash', str(workspace / 'install.sh'), '--desktop-cli'], env=environment,
                                    capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            staged = pathlib.Path(receipt.read_text().strip())
            self.assertEqual(staged.name, 'Codex Quota Overlay.app')
            self.assertFalse(staged.parent.exists(), 'Source installation must clean up its build staging')

    @unittest.skipUnless(sys.platform == 'darwin', 'requires the macOS source installer')
    def test_native_source_installer_rejects_signed_out_cli_before_installing(self):
        built = ROOT / 'build/Codex Quota Overlay.app'
        info = built / 'Contents/Info.plist'
        if not info.is_file() or plistlib.loads(info.read_bytes()).get('QuotaBundledPython'):
            self.skipTest('build the source app first')

        with tempfile.TemporaryDirectory(prefix='quota-native-preflight-') as directory:
            root = pathlib.Path(directory).resolve()
            workspace = root / 'source'
            user_home = root / 'home'
            scratch = root / 'tmp'
            for folder in (workspace, user_home, scratch):
                folder.mkdir(mode=0o700)
            shutil.copy2(ROOT / 'install.sh', workspace)
            for source in (*ROOT.glob('*.swift'), ROOT / 'scripts', ROOT / 'packaging'):
                (workspace / source.name).symlink_to(source)
            # Reuse the signed source app just built by test.sh. install.sh
            # still compiles and invokes the real native installer.
            build = workspace / 'build.sh'
            build.write_text('''#!/bin/sh
set -eu
[ "$CODEX_QUOTA_BUNDLE_PYTHON" = 0 ]
/usr/bin/ditto "$FIXTURE_SOURCE_APP" "$1/Codex Quota Overlay.app"
''', encoding='utf-8')
            build.chmod(0o700)
            cli = root / 'fixture-codex'
            cli.write_text('''#!/bin/sh
case "$*" in
    --version) echo 'codex-cli 1.0.0' ;;
    'login status') echo 'Not logged in'; exit 1 ;;
    *) exit 2 ;;
esac
''', encoding='utf-8')
            cli.chmod(0o700)

            environment = dict(os.environ, HOME=str(user_home), CFFIXED_USER_HOME=str(user_home), TMPDIR=str(scratch),
                               CODEX_QUOTA_CODEX=str(cli), CODEX_HOME='', CODEX_QUOTA_PYTHON=sys.executable,
                               FIXTURE_SOURCE_APP=str(built))
            result = subprocess.run(['/bin/bash', str(workspace / 'install.sh')], env=environment,
                                    capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('codex login', result.stderr)
            # The standalone preflight uses the same native selection and stops before installation.
            check = ROOT / 'check-environment.sh'
            checked = subprocess.run(['/bin/bash', str(check), '--install'], env=environment, capture_output=True, text=True, timeout=120)
            self.assertEqual(checked.returncode, 1, checked.stdout + checked.stderr)
            self.assertIn('codex login', checked.stderr)
            self.assertIn('--desktop-cli', checked.stderr)
            self.assertFalse((user_home / 'Applications').exists())
            self.assertFalse((user_home / 'Library/LaunchAgents').exists())
            self.assertEqual(list(scratch.glob('quota-source-install.*')), [])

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
