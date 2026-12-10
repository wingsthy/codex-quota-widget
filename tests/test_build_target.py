import json
import pathlib
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

class BuildTargetTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'darwin', 'requires the macOS workflow toolchain')
    def test_ci_keeps_both_architectures_and_only_supersedes_pr_updates(self):
        workflow = pathlib.Path(__file__).resolve().parents[1] / '.github/workflows/ci.yml'
        config = json.loads(subprocess.check_output(
            ['/usr/bin/ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV.fetch(0)))', str(workflow)]))
        # The system Ruby may interpret the unquoted "on" as YAML 1.1 boolean true.
        triggers = config.get('on', config.get('true'))
        self.assertEqual(triggers, {'push': {'branches': ['main']}, 'pull_request': None, 'workflow_dispatch': None})
        self.assertEqual(config['concurrency']['cancel-in-progress'], "${{ github.event_name == 'pull_request' }}")
        self.assertIn('github.event.pull_request.number || github.run_id', config['concurrency']['group'])
        job = config['jobs']['test']
        self.assertEqual({(row['runner'], row['arch']) for row in job['strategy']['matrix']['include']},
                         {('macos-15', 'arm64'), ('macos-15-intel', 'x86_64')})
        commands = [step.get('run') for step in job['steps']]
        self.assertIn('./test.sh --unit', commands)
        self.assertIn('./test.sh --launchd', commands)

    def test_built_source_app_matches_the_host_architecture_and_macos_version(self):
        binary = pathlib.Path(__file__).resolve().parents[1] / 'build/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay'
        if not binary.exists():
            self.skipTest('build the app first')
        architecture = subprocess.check_output(['/usr/bin/uname', '-m'], text=True).strip()
        subprocess.run(['/usr/bin/lipo', '-verify_arch', architecture, str(binary)], check=True)
        info = subprocess.check_output(['xcrun', 'vtool', '-show-build', str(binary)], text=True)
        minimum = re.search(r'^\s*minos\s+([\d.]+)', info, re.MULTILINE)
        self.assertIsNotNone(minimum, 'Mach-O minimum macOS version is missing')
        current = subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip()
        version = lambda value: tuple(int(part) for part in value.split('.'))
        self.assertLessEqual(version(minimum.group(1)), version(current), 'The built app requires a newer macOS than this host')

    @unittest.skipUnless(sys.platform == 'darwin', 'requires macOS Mach-O tooling')
    def test_package_target_rejects_incompatible_native_components(self):
        packaging = pathlib.Path(__file__).resolve().parents[1] / 'packaging'
        with patch.object(sys, 'path', [str(packaging), *sys.path]):
            from verify_runtime import verify_macho_target, version_parts

        with tempfile.TemporaryDirectory(prefix='quota-deployment-target-') as directory:
            root = pathlib.Path(directory)
            source = root / 'fixture.c'
            source.write_text('int fixture(void) { return 0; }\n', encoding='utf-8')

            def compile_for(target):
                obj = root / (target + '.o')
                subprocess.run(['/usr/bin/xcrun', 'clang', '-target', target, '-c', str(source), '-o', str(obj)], check=True)
                return obj

            self.assertEqual(version_parts(verify_macho_target(compile_for('arm64-apple-macos13'))), (13, 0, 0))
            with self.assertRaisesRegex(ValueError, 'newer than the package target of macOS 13'):
                verify_macho_target(compile_for('arm64-apple-macos15'))
            with self.assertRaisesRegex(ValueError, 'does not contain an arm64 slice'):
                verify_macho_target(compile_for('x86_64-apple-macos13'))

    @unittest.skipUnless(sys.platform == 'darwin', 'requires macOS Mach-O tooling')
    def test_package_target_rejects_external_library_in_native_bundle(self):
        packaging = pathlib.Path(__file__).resolve().parents[1] / 'packaging'
        with patch.object(sys, 'path', [str(packaging), *sys.path]):
            from verify_runtime import verify_bundle_target

        with tempfile.TemporaryDirectory(prefix='quota-native-dependency-') as directory:
            root = pathlib.Path(directory)
            bundle = root / 'Native fixture.app'
            contents = bundle / 'Contents'
            binary = contents / 'MacOS' / 'Fixture'
            binary.parent.mkdir(parents=True)
            (contents / 'Info.plist').write_bytes(plistlib.dumps({
                'CFBundleExecutable': binary.name, 'LSMinimumSystemVersion': '13.0',
            }))
            source = root / 'fixture.c'
            source.write_text('int main(void) { return 0; }\n', encoding='utf-8')
            subprocess.run(['/usr/bin/xcrun', 'clang', '-target', 'arm64-apple-macos13', str(source),
                            '-Wl,-headerpad_max_install_names', '-o', str(binary)], check=True)
            self.assertEqual(verify_bundle_target(bundle), ('Fixture', '13.0'))

            subprocess.run(['/usr/bin/xcrun', 'install_name_tool', '-change', '/usr/lib/libSystem.B.dylib',
                            '/opt/quota fixture/lib/libSystem.B.dylib', str(binary)], check=True)
            with self.assertRaisesRegex(AssertionError, '/opt/quota fixture/lib/libSystem.B.dylib'):
                verify_bundle_target(bundle)
