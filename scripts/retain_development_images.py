"""Retain the current and preceding verified DMGs in one local package series."""
import hashlib
from pathlib import Path
import re
import sys


def verified_pair(image):
    checksum = image.with_suffix(".dmg.sha256")
    if (image.is_symlink() or not image.is_file() or checksum.is_symlink()
            or not checksum.is_file() or checksum.stat().st_size > 512):
        return False
    digest = hashlib.sha256()
    with image.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return checksum.read_bytes() == f"{digest.hexdigest()}  {image.name}\n".encode()


def retain(current, arch):
    pattern = re.compile(r"Codex-Quota-([0-9]+\.[0-9]+\.[0-9]+)-macOS-"
                         + re.escape(arch) + r"-self-signed-beta\.dmg")
    match = pattern.fullmatch(current.name)
    if not match or not verified_pair(current):
        raise ValueError("Cannot verify the current development DMG and its checksum")
    current_version = tuple(map(int, match[1].split(".")))
    older = []
    for path in current.parent.iterdir():
        match = pattern.fullmatch(path.name)
        if not match:
            continue
        version = tuple(map(int, match[1].split(".")))
        if version > current_version:
            print("Skipping retention for a rebuild of an older version.")
            return
        if version < current_version:
            older.append((version, path))
    previous = None
    for _, path in sorted(older, reverse=True):
        if not verified_pair(path):
            print(f"Keeping unverified artifact: {path.name}")
            continue
        if previous is None:
            previous = path
            continue
        path.unlink()
        path.with_suffix(".dmg.sha256").unlink()
        print(f"Pruned development image and checksum: {path.name}")


if __name__ == "__main__":
    retain(Path(sys.argv[1]), sys.argv[2])
