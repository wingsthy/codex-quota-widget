#!/usr/bin/env python3
"""Build-only tool. Download a pinned runtime, verify it, then stage a private copy."""
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def prepare(destination, architecture=None):
    architecture = architecture or platform.machine()
    metadata = json.loads((ROOT / 'packaging/python-runtime.json').read_text())
    if architecture not in metadata['assets']:
        raise RuntimeError('Unsupported runtime architecture: ' + architecture)
    asset = metadata['assets'][architecture]
    cache = ROOT / 'build/runtime-cache'
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / ('python-' + architecture + '.tar.gz')
    partial = archive.with_suffix('.gz.download')
    if not archive.exists():
        if not partial.exists() or partial.stat().st_size < asset['download_bytes']:
            subprocess.run(['/usr/bin/curl', '-fL', '-C', '-', '--retry', '2', '--connect-timeout', '30',
                            '--max-time', '1800', '-o', str(partial), asset['url']], check=True)
        if hashlib.sha256(partial.read_bytes()).hexdigest() != asset['sha256']:
            raise RuntimeError('Runtime checksum mismatch; remove the incomplete cache and retry.')
        partial.replace(archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != asset['sha256']:
        raise RuntimeError('Cached runtime checksum mismatch. Nothing was installed.')
    with tempfile.TemporaryDirectory(prefix='quota-python-', dir=cache) as directory:
        stage = Path(directory)
        with tarfile.open(archive) as package:
            # Never allow the downloaded archive to write outside this staging dir.
            for member in package.getmembers():
                target = (stage / member.name).resolve()
                if not target.is_relative_to(stage.resolve()):
                    raise RuntimeError('Unsafe runtime archive path')
                if member.ischr() or member.isblk() or member.isfifo():
                    raise RuntimeError('Unexpected special file in runtime archive')
                if member.issym() or member.islnk():
                    link = (target.parent / member.linkname).resolve() if member.issym() else (stage / member.linkname).resolve()
                    if not link.is_relative_to(stage.resolve()):
                        raise RuntimeError('Unsafe runtime archive link')
            package.extractall(stage)
        runtime = stage / 'python'
        stdlib = runtime / ('lib/python' + '.'.join(metadata['version'].split('.')[:2]))
        # Keep the standard library and native modules. No third-party packages,
        # package manager, headers, static build archives or developer test data.
        for relative in ['include', 'share', 'lib/pkgconfig']:
            shutil.rmtree(runtime / relative, ignore_errors=True)
        for relative in ['ensurepip', 'idlelib', 'tkinter', 'turtledemo', 'test', 'site-packages']:
            shutil.rmtree(stdlib / relative, ignore_errors=True)
        (stdlib / 'site-packages').mkdir()
        # Tk is unused by this headless stdlib-only helper. Remove the extension
        # together with its exclusively owned GUI libraries/resources.
        for p in (stdlib / 'lib-dynload').glob('_tkinter*'):
            p.unlink()
        for p in (runtime / 'lib').iterdir():
            if p.name.startswith(('libtcl', 'libtk', 'tcl', 'tk', 'itcl', 'thread')):
                if p.is_dir() and not p.is_symlink():
                    shutil.rmtree(p)
                else:
                    p.unlink()
        # This distribution's executable contains its own Python core. A second
        # libpython is for embedding; keep it only if a remaining Mach-O loads it.
        from sign_runtime import machos
        embedding_library = runtime / 'lib/libpython3.12.dylib'
        needs_embedding_library = False
        for binary in machos(runtime):
            if binary == embedding_library:
                continue
            loads = subprocess.check_output(['/usr/bin/otool', '-L', str(binary)], text=True)
            if any('libpython3.12' in line for line in loads.splitlines()[1:]):
                needs_embedding_library = True
        if embedding_library.exists() and not needs_embedding_library:
            embedding_library.unlink()
        notices = runtime / 'THIRD_PARTY_LICENSES'
        notice_root = ROOT / 'packaging/licenses'
        notice_metadata = json.loads((notice_root / 'sources.json').read_text())
        if not notice_metadata['files']:
            raise RuntimeError('Missing runtime license manifest')
        for notice in notice_metadata['files']:
            if hashlib.sha256((notice_root / notice['file']).read_bytes()).hexdigest() != notice['sha256']:
                raise RuntimeError('Runtime license checksum mismatch: ' + notice['file'])
        shutil.copytree(notice_root, notices, dirs_exist_ok=True)
        for p in runtime.rglob('__pycache__'):
            shutil.rmtree(p, ignore_errors=True)
        for p in runtime.rglob('*.a'):
            p.unlink()
        for p in (runtime / 'bin').iterdir():
            if not p.name.startswith('python3'):
                p.unlink()
        for p in (runtime / 'bin').glob('*-config'):
            p.unlink()
        for p in runtime.rglob('*'):
            if not p.is_symlink() and p.is_file():
                p.chmod(0o755 if os.access(p, os.X_OK) else 0o644)
        if destination.exists():
            shutil.rmtree(destination)
        shutil.copytree(runtime, destination, symlinks=True)
    (destination / 'runtime-source.json').write_text(json.dumps({
        'provider': metadata['provider'], 'release': metadata['release'],
        'version': metadata['version'], 'architecture': architecture,
        'source_url': asset['url'], 'source_sha256': asset['sha256'],
        'removed': ['pip and site-packages', 'ensurepip', 'unused embedding-only libpython when no Mach-O loads it', 'unused Tk extension/libraries/resources', 'idle/tk demos', 'stdlib tests', 'headers', 'static archives', 'bytecode caches'],
    }, indent=2) + '\n')
    print('Private Python staged: ' + str(destination))


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit('Usage: prepare_runtime.py ABSOLUTE_DESTINATION')
    prepare(Path(sys.argv[1]).resolve())
