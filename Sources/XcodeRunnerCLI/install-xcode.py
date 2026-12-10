"""Receive the bundle on stdin and select it using the installed runner's settings service."""

import base64
import ctypes
import errno
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile


def verify(app, build):
    with (app / "Contents/version.plist").open("rb") as info:
        installed = plistlib.load(info)["ProductBuildVersion"]
    if installed != build:
        raise ValueError(f"{app} contains build {installed}. Choose a different app name for build {build}.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict",
                    "-R=anchor apple and identifier \"com.apple.dt.Xcode\"", app], check=True)


def publish(staged, app):
    # renamex_np(RENAME_EXCL) keeps an app installed concurrently, even an empty directory.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(staged), os.fsencode(app), 0x00000004) == 0:
        return True
    code = ctypes.get_errno()
    if code == errno.EEXIST:
        return False
    raise OSError(code, os.strerror(code), str(app))


def main(mode, name, build, first_launch):
    app = Path("/Applications") / name
    runner = Path.home() / "Library/Application Support/XcodeRunnerKit/bin/xcode-runner"
    if not os.access(runner, os.X_OK):
        raise ValueError("Connect as the account where XcodeHomeRunner is installed.")
    if mode == "select" and not os.path.lexists(app):
        return 42

    published = False
    if mode == "install":
        with tempfile.TemporaryDirectory(dir=app.parent, prefix=".install-xcode-") as scratch:
            staged = Path(scratch) / name
            subprocess.run(["/usr/bin/ditto", "-x", "-", staged], check=True)
            verify(staged, build)
            published = publish(staged, app)
    if not published:
        verify(app, build)

    developer = app / "Contents/Developer"
    environment = {**os.environ, "DEVELOPER_DIR": str(developer)}
    status = subprocess.run(["/usr/bin/xcodebuild", "-checkFirstLaunchStatus"], env=environment)
    if status.returncode:
        if first_launch != "setup":
            raise ValueError(f"Complete first-launch setup for {app} or rerun with --run-first-launch.")
        setup = subprocess.run(["/usr/bin/xcodebuild", "-runFirstLaunch"], env=environment)
        if setup.returncode:
            raise ValueError(f"First-launch setup exited with status {setup.returncode}. Open {app} on this Mac "
                             "to finish setup, then rerun install-xcode.")
        subprocess.run(["/usr/bin/xcodebuild", "-checkFirstLaunchStatus"], env=environment, check=True)
    subprocess.run(["/usr/bin/xcodebuild", "-version"], env=environment, check=True)
    subprocess.run([runner, "host", "configure", "--local", "--xcode", developer], stdout=subprocess.DEVNULL, check=True)
    return 0


try:
    sys.exit(main(*json.loads(base64.b64decode(sys.argv[1]))))
except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
    sys.exit(str(error))
