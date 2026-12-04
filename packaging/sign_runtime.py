#!/usr/bin/env python3
"""Sign private Mach-O components inside out, using the existing identity."""
from pathlib import Path
import subprocess
import sys

MAGIC = {b'\xfe\xed\xfa\xce', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xcf\xfa\xed\xfe',
         b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca', b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca'}


def machos(root):
    for path in sorted(Path(root).rglob('*'), key=lambda p: (-len(p.parts), str(p))):
        if path.is_file() and not path.is_symlink():
            with path.open('rb') as stream:
                if stream.read(4) in MAGIC:
                    yield path


if __name__ == '__main__':
    root, identity, keychain = sys.argv[1:]
    count = 0
    for path in machos(root):
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', identity, '--keychain', keychain,
                        '--timestamp=none', str(path)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(path)], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        count += 1
    print('Signed private runtime components: ' + str(count))
