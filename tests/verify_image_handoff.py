"""Opt-in macOS Launch Services test. Uses a temporary home and a unique test bundle ID."""
import plistlib
import shutil
import subprocess
import tempfile
import time
import uuid
from pathlib import Path


def run(*args):
    subprocess.run(args, check=True, timeout=60)


def wait_for(path):
    deadline = time.monotonic() + 12
    while not path.exists() and time.monotonic() < deadline:
        time.sleep(0.1)
    return path.read_text()


def check(directory, binary, mode):
    token = uuid.uuid4().hex
    root = directory / token
    name = "Codex Quota Overlay.app"
    target = root / "Applications" / name
    bundle_id = "com.wingsthy.image-fixture." + token

    def make(app, version):
        mac = app / "Contents/MacOS"
        mac.mkdir(parents=True)
        shutil.copy(binary, mac / "Fixture")
        info = dict(CFBundleIdentifier=bundle_id, CFBundleExecutable="Fixture",
                    CFBundleName="Image Test", CFBundlePackageType="APPL",
                    CFBundleShortVersionString=version, LSUIElement=True, TestHome=str(root))
        (mac.parent / "Info.plist").write_bytes(plistlib.dumps(info))
        run("codesign", "--sign", "-", "--requirements", '=designated => identifier "' + bundle_id + '"', app)

    image = root / "image"
    make(image / name, "2.0.0")
    dmg = root / "test.dmg"
    mount = Path("/Volumes") / ("QuotaTest" + token[:12])
    run("hdiutil", "create", "-quiet", "-format", "UDZO", "-srcfolder", image, dmg)
    run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mount, dmg)
    def launches():
        return sorted(p.read_text() for p in root.glob("pid-*"))

    if mode in ("drag-personal", "drag-shared"):
        # Test the copy/eject/open order without sending Apple Events to Finder.
        destination = target if mode == "drag-personal" else root / "Shared" / name
        try:
            destination.parent.mkdir()
            run("/usr/bin/ditto", mount / name, destination)
            run("codesign", "--verify", "--strict", "--deep", destination)
        finally:
            run("hdiutil", "detach", "-quiet", mount)
        assert not launches()
        run("open", "-W", destination)
        pid = wait_for(root / "started-2.0.0")
        assert launches() == ["installed"] and (root / ("pid-" + pid)).is_file()
        assert not (root / "receipt").exists() and not (root / "Library").exists()
        assert destination == target or not target.exists()
        print(mode, launches(), "passed", flush=True)
        return

    try:
        if mode not in ("running", "guide", "fresh", "confirmation", "same-process", "relocated", "pending", "stalled"):
            (root / "update").touch()
            if mode in ("replace_failure", "early_exit", "changed_receipt", "one_click", "no_receipt"):
                (root / mode).touch()
            if mode == "rollback":
                (root / "fail").touch()
            make(target, "1.0.0")
            run("open", target)
            previous = wait_for(root / "started-1.0.0")
            (root / "started-1.0.0").unlink()
        if mode in ("guide", "fresh"):
            (root / mode).touch()
            run("open", "-W", mount / name)
            assert wait_for(root / "choice") == mode
            if mode == "guide":
                assert launches() == ["image"] and not target.exists() and not (root / "receipt").exists()
                print(mode, launches(), "passed", flush=True)
                return
        elif mode == "running":
            make(target, "2.0.0")
            (root / mode).touch()
            run("open", target)
            try:
                previous = wait_for(root / "ready")
                run("open", "-n", "-W", mount / name)
                assert (root / "notice").is_file(), "Ready instance silently swallowed the open"
                assert (root / "notice").read_text() == "existingIndicator"
                assert (root / "started-2.0.0").read_text() == previous
                assert launches() == ["image", "installed"]
            finally:
                (root / "release").touch()
        elif mode == "stalled":
            make(target, "2.0.0")
            (root / mode).touch()
            run("open", target)
            previous = wait_for(root / "started-2.0.0")
            start = time.monotonic()
            try:
                run("open", "-W", mount / name)
                assert wait_for(root / "result") == "launchPending"
                assert time.monotonic() - start < 5
                assert (root / "started-2.0.0").read_text() == previous
            finally:
                (root / "release").touch()
        elif mode == "relocated":
            # Launch Services runs the same signed app under a temporary path.
            # Supply only the mount origin in the fixture, without touching Gatekeeper.
            make(target, "2.0.0")
            moved = root / "AppTranslocation" / token / "d" / name
            shutil.copytree(target, moved)
            (root / mode).touch()
            run("open", "-W", moved)
            assert not (root / "reentered").exists(), "Installed copy ran setup again"
            assert wait_for(root / "started-2.0.0")
        elif mode in ("confirmation", "same-process", "pending"):
            (root / "confirmation").touch()
            if mode in ("same-process", "pending"):
                (root / mode).touch()
            run("open", mount / name)
            waiting = wait_for(root / "waiting")
            assert waiting == "2.0.0", waiting
            started = time.monotonic()
            if mode == "confirmation":
                run("open", target)  # System Settings opens without the launcher's arguments.
            assert wait_for(root / "result") == "closed"
            assert time.monotonic() - started < 5, 'Did not close automatically before timeout'
        elif mode == "one_click":
            approval = wait_for(root / "approval")
            run("open", "-n", "-W", mount / name, "--args", "--quota-update-consent=" + approval)
            assert not (root / "result").exists(), "Unexpected acceptance of a different version, ID or PID"
            assert wait_for(root / "started-2.0.0") != previous
        else:
            run("open", "-W", mount / name)
        if mode in ("running", "stalled", "relocated"):
            assert not (root / "receipt").exists(), "Ordinary Finder launch created a receipt"
        elif mode in ("same-process", "pending"):
            assert not (root / "started-2.0.0").exists(), "Unexpected retry"
        elif mode in ("rollback", "replace_failure", "early_exit", "changed_receipt", "no_receipt"):
            assert wait_for(root / "result") == "restored(true)", (root / "result").read_text()
            assert wait_for(root / "started-1.0.0") != previous
            assert (root / "started-2.0.0").is_file() == (mode != "replace_failure")
            if mode == "early_exit":
                assert wait_for(root / "receipt") == "2.0.0"
            if mode == "changed_receipt":
                assert wait_for(root / "changed") == "yes"
        else:
            if mode == "upgrade":
                assert wait_for(root / "result") == "ready", (root / "result").read_text()
            assert wait_for(root / "receipt") == "2.0.0"
        assert list(target.parent.iterdir()) == [target]
        if mode == "fresh":
            assert launches() == ["image", "installed"]
        print(mode, launches(), "passed", flush=True)
        time.sleep(2)
    finally:
        run("hdiutil", "detach", "-quiet", mount)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="Quota Image ") as scratch:
        directory = Path(scratch).resolve()
        binary = directory / "fixture"
        run("swiftc", "QuotaLanguage.swift", "InstallLifecycle.swift", "QuotaUpdates.swift",
            "QuotaImageInstall.swift", "tests/ImageOpenFixture.swift", "-o", binary)
        for scenario in ("running", "drag-personal", "drag-shared", "guide", "stalled", "pending", "fresh", "confirmation", "relocated", "same-process", "upgrade", "one_click", "rollback", "replace_failure",
                         "early_exit", "changed_receipt", "no_receipt"):
            check(directory, binary, scenario)
