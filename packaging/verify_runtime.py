#!/usr/bin/env python3
"""Verify the supported deployment target, signatures and private runtime isolation."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from sign_runtime import machos


MINIMUM_MACOS = (13, 0, 0)


def version_parts(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', value):
        raise ValueError(f'Invalid macOS deployment version: {value!r}')
    components = tuple(map(int, value.split('.')))
    return components + (0,) * (3 - len(components))


def verify_macho_target(binary):
    architectures = subprocess.check_output(['/usr/bin/lipo', '-archs', str(binary)], text=True).split()
    if 'arm64' not in architectures:
        raise ValueError(f'{binary.name} does not contain an arm64 slice')
    metadata = subprocess.check_output(['/usr/bin/xcrun', 'vtool', '-arch', 'arm64', '-show-build', str(binary)], text=True)
    platform = re.search(r'^\s*platform[ \t]+(\w+)', metadata, re.MULTILINE)
    minimum = re.search(r'^\s*minos[ \t]+([\d.]+)', metadata, re.MULTILINE)
    if not platform or platform[1].upper() not in ('MACOS', '1') or not minimum:
        raise ValueError(f'{binary.name} does not declare an arm64 macOS deployment target')
    if version_parts(minimum[1]) > MINIMUM_MACOS:
        raise ValueError(f'{binary.name} requires macOS {minimum[1]}, newer than the package target of macOS 13')
    return minimum[1]


def verify_macho_dependencies(binary):
    dependencies = subprocess.check_output(['/usr/bin/otool', '-arch', 'arm64', '-L', str(binary)], text=True)
    for line in dependencies.splitlines()[1:]:
        dependency = line.strip().split(' (compatibility version ', 1)[0]
        if dependency.startswith('/') and not dependency.startswith(('/usr/lib/', '/System/Library/')):
            raise AssertionError(f'{binary.name} links to an external non-system dependency: {dependency}')


def verify_bundle_target(bundle):
    with (bundle / 'Contents/Info.plist').open('rb') as plist:
        info = plistlib.load(plist)
    if version_parts(info.get('LSMinimumSystemVersion')) != MINIMUM_MACOS:
        raise ValueError(f'{bundle.name} must declare macOS 13 as its minimum in Info.plist')
    executable = bundle / 'Contents/MacOS' / info['CFBundleExecutable']
    minimum = verify_macho_target(executable)
    verify_macho_dependencies(executable)
    return executable.name, minimum


def verify(app, installer=None):
    runtime = app / 'Contents/Resources/Python'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    application_executable, application_minimum = verify_bundle_target(app)
    targets = {application_executable: application_minimum}
    if installer is not None:
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(installer)], check=True)
        executable, minimum = verify_bundle_target(installer)
        targets[executable] = minimum
    count = 0
    for binary in machos(runtime):
        targets[str(binary.relative_to(runtime))] = verify_macho_target(binary)
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(binary)], check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        verify_macho_dependencies(binary)
        count += 1
    assert count > 0
    assert not (runtime / 'lib/python3.12/ensurepip').exists()
    assert not any((runtime / 'lib/python3.12/site-packages').iterdir())
    assert list(runtime.rglob('LICENSE*')) or list(runtime.rglob('COPYING*')), 'Redistributable licenses are required'
    with tempfile.TemporaryDirectory(prefix='quota-private-runtime-') as temporary:
        fixture = Path(temporary)
        moved = fixture / 'Relocated folder with spaces' / 'Private Python'
        shutil.copytree(runtime, moved, symlinks=True)
        poison = fixture / 'fake-user-site'
        poison.mkdir()
        marker = fixture / 'user-hook-ran'
        hook = "from pathlib import Path; Path(" + repr(str(marker)) + ").write_text('should never run')\n"
        for name in ['sitecustomize.py', 'usercustomize.py', 'json.py']:
            (poison / name).write_text(hook + "raise RuntimeError('User Python path leaked')\n")
        env = dict(os.environ, PYTHONHOME=str(poison), PYTHONPATH=str(poison), PYTHONUSERBASE=str(poison),
                   PYTHONSTARTUP=str(poison/'sitecustomize.py'), VIRTUAL_ENV=str(poison), CONDA_PREFIX=str(poison),
                   __PYVENV_LAUNCHER__=str(poison/'python3'), PATH='/usr/bin:/bin')
        code = """import json,sys,ctypes,selectors,threading,pathlib,plistlib,ssl,sqlite3,hashlib,subprocess
assert sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode
assert 'site' not in sys.modules
assert not any('site-packages' in p for p in sys.path)
assert sys.prefix == sys.base_prefix
ctypes.pythonapi.Py_GetVersion.restype = ctypes.c_char_p
assert ctypes.pythonapi.Py_GetVersion().decode().startswith('3.12.')
print(json.dumps({'version':sys.version.split()[0], 'prefix':sys.prefix, 'paths':sys.path, 'executable':sys.executable}))
"""
        # Match the native launcher's child-only cleaning; -I/-S independently
        # cover import environment injection. The parent mapping is unchanged.
        clean = {k: v for k, v in env.items() if not k.startswith(('PYTHON', 'CONDA', 'DYLD_'))
                 and k not in ('VIRTUAL_ENV', '__PYVENV_LAUNCHER__', 'CODEX_QUOTA_PYTHON')}
        result = subprocess.check_output([str(moved/'bin/python3'), '-I', '-S', '-B', '-c', code],
                                         cwd=poison, env=clean, text=True)
        info = json.loads(result)
        # Also verify Python's flags independently of the native environment filter.
        flag_env = dict(env)
        flag_env.pop('__PYVENV_LAUNCHER__', None)
        independent = json.loads(subprocess.check_output([str(moved/'bin/python3'), '-I', '-S', '-B', '-c', code],
                                                        cwd=poison, env=flag_env, text=True))
        assert independent['prefix'] == info['prefix']
        assert Path(info['prefix']).resolve() == moved.resolve(), info
        assert not marker.exists()
        assert env['PYTHONHOME'] == str(poison)
        assert not list(moved.rglob('*.pyc')), 'Private runtime must not create bytecode caches'
        assert not any(p.startswith(('/opt/homebrew', '/Library/Developer/CommandLineTools')) for p in info['paths'])
    print(json.dumps({'runtime_signatures_verified': count, 'version': info['version'], 'arm64_macos_targets': targets,
                      'relocated_with_spaces': True, 'host_python_not_used': True,
                      'user_hooks_not_executed': True, 'no_bytecode_writes': True}))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--installer', type=Path)
    args = parser.parse_args()
    try:
        verify(args.app.resolve(), args.installer.resolve() if args.installer else None)
    except ValueError as error:
        sys.exit(str(error))
