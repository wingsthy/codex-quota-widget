"""Exercise the shipped verification path without opening a real indicator."""
import hashlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path


def verify(app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    image = app.parent.parent / f"Codex-Quota-{version}-macOS-arm64-self-signed-beta.dmg"
    helper = app / "Contents/Resources/open-update.sh"
    if info.get("CFBundleIconFile") != "Quota.icns":
        raise ValueError("Missing Finder app icon")
    with tempfile.TemporaryDirectory(prefix="Quota icon ") as folder:
        icons = Path(folder) / "Quota.iconset"
        subprocess.run(["/usr/bin/iconutil", "-c", "iconset", "-o", icons,
                        app / "Contents/Resources/Quota.icns"], check=True)
        for size in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ""), (2, "@2x")):
                png = (icons / f"icon_{size}x{size}{suffix}.png").read_bytes()
                if any(int.from_bytes(png[i:i + 4], "big") != size * scale for i in (16, 20)):
                    raise ValueError(f"Unexpected icon dimensions at {size}{suffix}")
    expected = Path(str(image) + ".sha256").read_text(encoding="ascii")
    if expected != f"{hashlib.sha256(image.read_bytes()).hexdigest()}  {image.name}\n":
        raise ValueError("Release checksum does not match")
    if helper.read_bytes() != Path("packaging/open-update.sh").read_bytes():
        raise ValueError("Rebuild the package to test the current updater")

    def check(scratch, target, expected_code):
        result = subprocess.run(
            ["/bin/bash", helper, app, target, "--verify-only"], cwd=scratch,
            capture_output=True, timeout=90, text=True)
        if result.returncode != expected_code:
            raise RuntimeError(f"Expected {expected_code}, got {result.returncode}: {result.stderr}")

    with tempfile.TemporaryDirectory(prefix="Quota update fixture ") as tmp:
        scratch = Path(tmp) / ("QuotaDownload-" + str(uuid.uuid4()))
        scratch.mkdir(mode=0o700)
        copy = scratch / "update.dmg"
        shutil.copyfile(image, copy)
        check(scratch, version, 0)
        check(scratch, "0.0.0" if version != "0.0.0" else "0.0.1", 11)
        with copy.open("r+b") as stream:
            stream.seek(40960)
            original = stream.read(1)
            stream.seek(-1, 1)
            stream.write(bytes([original[0] ^ 1]))
        check(scratch, version, 11)
        copy.unlink()
        unsigned = Path(tmp) / "unsigned"
        unsigned.mkdir()
        (unsigned / "marker").write_text("Unsigned test image")
        subprocess.run(["/usr/bin/hdiutil", "create", "-quiet", "-format", "UDZO",
                        "-srcfolder", unsigned, copy], check=True, timeout=60)
        check(scratch, version, 11)
    print("Beta DMG, signed payload, wrong version, tamper and unsigned rejection passed.")


if __name__ == "__main__":
    verify(Path(sys.argv[1]).resolve(strict=True))
