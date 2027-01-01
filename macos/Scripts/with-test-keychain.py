#!/usr/bin/env python3
"""Run a command with a disposable keychain, named to it in SAYSO_TEST_KEYCHAIN.

The user's keychain search list and default keychain are never set here: other apps keep their logins
while the command runs, and there is nothing to restore if this script is killed.
"""
import os
import secrets
import signal
import subprocess
import sys
import tempfile
from pathlib import Path


def security(*args):
    subprocess.check_call(['/usr/bin/security', *args])


def main():
    if len(sys.argv) < 2:
        raise SystemExit('Usage: with-test-keychain.py command [arguments...]')
    # a terminated run still stops the command and deletes the keychain below
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    with tempfile.TemporaryDirectory(prefix='sayso-ci-keychain-') as directory:
        keychain = str(Path(directory) / 'tests.keychain-db')
        password = secrets.token_urlsafe(32)
        try:
            security('create-keychain', '-p', password, keychain)
            security('set-keychain-settings', '-lut', '21600', keychain)
            security('unlock-keychain', '-p', password, keychain)
            return subprocess.call(sys.argv[1:], env={**os.environ, 'SAYSO_TEST_KEYCHAIN': keychain})
        finally:
            if os.path.exists(keychain):
                security('delete-keychain', keychain)


if __name__ == '__main__':
    sys.exit(main())
