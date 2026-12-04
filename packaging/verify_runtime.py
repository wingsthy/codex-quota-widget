#!/usr/bin/env python3
"""Packaging regression: code signatures, relocatability and environment isolation."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from sign_runtime import machos


def verify(app):
    runtime = app / 'Contents/Resources/Python'
    python = runtime / 'bin/python3'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    count = 0
    for binary in machos(runtime):
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(binary)], check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        dependencies = subprocess.check_output(['/usr/bin/otool', '-L', str(binary)], text=True)
        for line in dependencies.splitlines()[1:]:
            dependency = line.strip().split()[0]
            if dependency.startswith('/') and not dependency.startswith(('/usr/lib/', '/System/Library/')):
                raise AssertionError('External non-system runtime dependency: ' + dependency)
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
    print(json.dumps({'runtime_signatures_verified': count, 'version': info['version'],
                      'relocated_with_spaces': True, 'host_python_not_used': True,
                      'user_hooks_not_executed': True, 'no_bytecode_writes': True}))


if __name__ == '__main__':
    verify(Path(sys.argv[1]).resolve())
