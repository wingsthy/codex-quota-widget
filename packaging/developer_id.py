"""Explicit Developer ID builds only. Never change a keychain or sign with a fallback."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import uuid

from sign_runtime import machos


def command(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, text=True,
                          stdin=subprocess.DEVNULL).stdout


def identity(report, selected):
    valid = set(re.findall(r'^\s*\d+\)\s+([0-9A-F]{40})\s+"Developer ID Application: [^"]+"',
                           report, re.MULTILINE))
    if selected:
        if selected.upper() not in valid:
            raise ValueError("Selected Developer ID Application identity is unavailable.")
        return selected.upper()
    if not valid:
        raise ValueError("No valid Developer ID Application identity in the keychain.")
    if len(valid) > 1:
        raise ValueError("Multiple Developer ID Application identities. Set CODEX_QUOTA_DEVELOPER_ID_SHA1.")
    return valid.pop()


def preflight():
    errors = []
    for name in ("notarytool", "stapler", "swiftc"):
        try:
            command("/usr/bin/xcrun", "--find", name)
        except subprocess.CalledProcessError:
            errors.append(f"Missing {name}.")
    try:
        fingerprint = identity(command("/usr/bin/security", "find-identity", "-v", "-p", "codesigning"),
                               os.getenv("CODEX_QUOTA_DEVELOPER_ID_SHA1", ""))
    except ValueError as error:
        errors.append(str(error))
    profile = os.getenv("CODEX_QUOTA_NOTARY_PROFILE", "").strip()
    if not profile or profile.startswith("-"):
        errors.append("Set CODEX_QUOTA_NOTARY_PROFILE to an existing notarytool keychain profile name.")
    if errors:
        raise ValueError("\n".join(errors))
    return fingerprint, profile


def verify_signature(path, fingerprint):
    requirement = f'=anchor apple generic and certificate leaf = H"{fingerprint}"'
    command("/usr/bin/codesign", "--verify", "--strict", "--test-requirement", requirement, str(path))


def sign_app(app, fingerprint):
    binaries = list(machos(app / "Contents/Resources/Python"))
    if not binaries:
        raise ValueError("Missing private Python runtime.")
    for path in [*binaries, app]:
        command("/usr/bin/codesign", "--force", "--sign", fingerprint, "--options", "runtime",
                "--timestamp", str(path))
        verify_signature(path, fingerprint)
    command("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def finish(image, fingerprint, profile, pending, output, resume):
    """Only publish the stapled, validated pair. Retain the exact submission on interruption."""
    if output.exists():
        raise FileExistsError(f"Release already exists: {output}")
    candidate = pending / image.name
    record = pending / "submission.json"
    auth = ("--keychain-profile", profile, "--output-format", "json", "--no-progress")
    if not resume:
        if pending.exists():
            raise FileExistsError(f"Existing submission directory. Inspect it before retrying: {pending}")
        command("/usr/bin/codesign", "--sign", fingerprint, "--timestamp", str(image))
        verify_signature(image, fingerprint)
        command("/usr/bin/hdiutil", "verify", str(image))
        pending.mkdir(mode=0o700)
        shutil.copy2(image, candidate)
        digest = sha256(candidate)
        reply = json.loads(command("/usr/bin/xcrun", "notarytool", "submit", str(candidate), "--no-wait", *auth))
        submission = str(uuid.UUID(reply["id"]))
        print(f"Apple submission {submission}", flush=True)
        record.write_text(json.dumps(dict(id=submission, sha256=digest)))
    saved = json.loads(record.read_text())
    submission = str(uuid.UUID(saved["id"]))
    if candidate.is_symlink() or sha256(candidate) != saved["sha256"]:
        raise ValueError("The submitted disk image changed. Cannot resume.")
    verify_signature(candidate, fingerprint)
    print(f"Waiting for Apple submission {submission}", flush=True)
    status = json.loads(command("/usr/bin/xcrun", "notarytool", "wait", submission,
                                "--timeout", "30m", *auth))
    if status.get("status") != "Accepted" or str(status.get("id", "")).lower() != submission:
        raise ValueError(f"Apple has not accepted submission {submission}. No release was created.")
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        pair = Path(tmp) / "verified"
        pair.mkdir()
        final = pair / image.name
        shutil.copy2(candidate, final)
        if sha256(final) != saved["sha256"]:
            raise ValueError("Disk image changed during notarization.")
        command("/usr/bin/xcrun", "stapler", "staple", str(final))
        command("/usr/bin/xcrun", "stapler", "validate", str(final))
        verify_signature(final, fingerprint)
        command("/usr/bin/hdiutil", "verify", str(final))
        command("/usr/sbin/spctl", "--assess", "--type", "open",
                "--context", "context:primary-signature", str(final))
        (pair / (image.name + ".sha256")).write_text(f"{sha256(final)}  {image.name}\n")
        pair.rename(output)
    print(f"Verified release: {output / image.name}")
    candidate.unlink()
    record.unlink()
    pending.rmdir()


def main(args):
    action, *paths = args
    fingerprint, profile = preflight()
    if action == "check":
        print("Local Developer ID tools and signing identity available. Profile name set. No network request made.")
    elif action == "sign-app":
        sign_app(Path(paths[0]), fingerprint)
    elif action in ("submit", "resume"):
        image, pending, output = map(Path, paths)
        finish(image, fingerprint, profile, pending, output, action == "resume")
    else:
        raise ValueError("Unknown distribution step.")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Developer ID distribution stopped. {error}")
