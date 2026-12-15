"""Apple command fixtures only. These tests do not upload or access a keychain."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "packaging"))
try:
    import developer_id as release
finally:
    sys.path.pop(0)


class DistributionTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="Quota Distribution ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.image = self.root / "candidate.dmg"
        self.image.write_bytes(b"disk image")
        self.pending = self.root / "pending"
        self.output = self.root / "final"
        self.fingerprint = "A" * 40
        self.submission = str(uuid.uuid4())
        self.calls = []
        self.status = "Accepted"
        self.fail = None
        fake = patch.object(release, "command", self.command)
        fake.start()
        self.addCleanup(fake.stop)

    def command(self, *args):
        self.calls.append(args)
        if self.fail is not None and self.fail in args:
            raise subprocess.CalledProcessError(1, args)
        if "submit" in args:
            return json.dumps({"id": self.submission})
        if "wait" in args:
            return json.dumps({"id": self.submission, "status": self.status})
        if "staple" in args:
            Path(args[-1]).write_bytes(b"stapled image")
        return ""

    def finish(self, resume=False):
        release.finish(self.image, self.fingerprint, "mock-profile", self.pending, self.output, resume)

    def test_unique_identity_only(self):
        a = f'  1) {self.fingerprint} "Developer ID Application: Test (A123456789)"\n'
        b = a.replace(self.fingerprint, "B" * 40)
        for report in ("", a.replace("Developer ID Application", "Apple Development"), a+b):
            with self.assertRaises(ValueError):
                release.identity(report, "")
        self.assertEqual(release.identity(a, ""), self.fingerprint)
        self.assertEqual(release.identity(a+b, "b"*40), "B"*40)
        with self.assertRaises(ValueError):
            release.identity(a, "B"*40)

    def test_local_check_requires_both_prerequisites_without_submission(self):
        with patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(ValueError) as caught:
                release.preflight()
        self.assertIn("Developer ID Application", str(caught.exception))
        self.assertIn("CODEX_QUOTA_NOTARY_PROFILE", str(caught.exception))
        self.assertTrue(all(args[0] == "/usr/bin/security" or args[1] == "--find" for args in self.calls))

    def test_unrelated_receipt_cannot_be_stapled(self):
        self.fail = "wait"
        with self.assertRaises(subprocess.CalledProcessError):
            self.finish()
        self.submission = str(uuid.uuid4())
        self.fail = None
        with self.assertRaises(ValueError):
            self.finish(resume=True)
        self.assertFalse(self.output.exists())
        self.assertFalse(any("staple" in args for args in self.calls))

    def test_nested_machos_before_app(self):
        app = self.root / "Test.app"
        binary = app / "Contents/Resources/Python/bin/python3"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"\xcf\xfa\xed\xfe")
        release.sign_app(app, self.fingerprint)
        sign = [args for args in self.calls if "--sign" in args]
        self.assertEqual([Path(args[-1]) for args in sign], [binary, app])
        for args in sign:
            self.assertIn("--timestamp", args)
            self.assertIn("runtime", args)
            self.assertNotIn("--deep", args)

    def test_checksum_is_for_stapled_bytes(self):
        self.finish()
        self.assertEqual((self.output / self.image.name).read_bytes(), b"stapled image")
        digest = hashlib.sha256(b"stapled image").hexdigest()
        self.assertEqual((self.output / (self.image.name + ".sha256")).read_text(),
                         f"{digest}  {self.image.name}\n")
        self.assertEqual([a[2] for a in self.calls if a[1] in ("notarytool", "stapler")],
                         ["submit", "wait", "staple", "validate"])
        self.assertTrue(any("--assess" in a for a in self.calls))

    def test_rejection_cannot_publish(self):
        self.status = "Invalid"
        with self.assertRaises(ValueError):
            self.finish()
        self.assertFalse(self.output.exists())
        self.assertFalse(any("staple" in a for a in self.calls))

    def test_resume_does_not_resubmit_or_accept_a_changed_candidate(self):
        self.fail = "wait"
        with self.assertRaises(subprocess.CalledProcessError):
            self.finish()
        with self.assertRaises(FileExistsError):
            self.finish()
        self.fail = None
        candidate = self.pending / self.image.name
        candidate.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            self.finish(resume=True)
        candidate.write_bytes(b"disk image")
        self.finish(resume=True)
        self.assertEqual(sum("submit" in a for a in self.calls), 1)

    def test_failed_validation_keeps_candidate_unpublished(self):
        for operation in ("validate", "--assess"):
            with self.subTest(operation=operation):
                self.fail = operation
                with self.assertRaises(subprocess.CalledProcessError):
                    self.finish(resume=self.pending.exists())
                self.assertFalse(self.output.exists())
                self.assertEqual((self.pending / self.image.name).read_bytes(), b"disk image")
