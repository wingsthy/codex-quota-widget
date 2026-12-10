import hashlib
from pathlib import Path
import tempfile
import unittest

from scripts.retain_development_images import retain


class DevelopmentImageRetentionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def image(self, version, arch="arm64"):
        image = self.root / f"Codex-Quota-{version}-macOS-{arch}-self-signed-beta.dmg"
        image.write_bytes(version.encode())
        checksum = hashlib.sha256(image.read_bytes()).hexdigest()
        image.with_suffix(".dmg.sha256").write_text(f"{checksum}  {image.name}\n")
        return image

    def test_numeric_order_and_scope(self):
        old, previous, current = [self.image(v) for v in ["1.6.9", "1.6.99", "1.6.100"]]
        intel = self.image("1.6.1", "x86_64")
        unrelated = self.root / "manual.dmg"
        unrelated.touch()
        bad = self.image("1.6.50")
        bad.write_bytes(b"changed")
        linked = self.image("1.6.3")
        linked.unlink()
        linked.symlink_to(previous)
        retain(current, "arm64")
        retain(current, "arm64")
        self.assertFalse(old.exists())
        self.assertFalse(old.with_suffix(".dmg.sha256").exists())
        for preserved in [current, previous, intel, linked, bad]:
            self.assertTrue(preserved.exists() and preserved.with_suffix(".dmg.sha256").exists())
        self.assertTrue(unrelated.exists())

    def test_downgrade_or_bad_current_preserves_previous(self):
        images = [self.image(v) for v in ["1.0.0", "1.0.1", "1.0.2", "1.0.3"]]
        retain(images[-2], "arm64")
        images[-1].with_suffix(".dmg.sha256").unlink()
        with self.assertRaises(ValueError):
            retain(images[-1], "arm64")
        self.assertTrue(all(image.exists() for image in images))
