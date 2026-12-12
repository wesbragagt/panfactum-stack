#!/usr/bin/env python3
"""Generate the Talos secrets bundle once and write it SOPS-encrypted.

The plaintext only ever exists in a 0700 temp directory that is removed on exit.
The bundle is `talosctl gen secrets` output. Terraform issues its own admin client
certificate from the os CA, so the bundle holds no client credentials.
"""
import argparse
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile


def exists_message(target):
    return f"{target} already exists; delete it deliberately if you really want a new cluster PKI"


def exit_on_signal(signum, frame):
    # NOTE: Raising SystemExit runs the finally block, so the plaintext work directory is removed when the terminal closes.
    sys.exit(128 + signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", type=Path,
                        help="Encrypted output file, e.g. environments/<env>/<region>/aws_kube_talos/talos-secrets.yaml")
    args = parser.parse_args()
    target = args.target.resolve()

    # Regenerating replaces the whole cluster PKI, so never overwrite silently.
    if target.exists():
        sys.exit(exists_message(target))
    for tool in ("talosctl", "sops"):
        if not shutil.which(tool):
            sys.exit(f"{tool} not found in PATH")

    signal.signal(signal.SIGTERM, exit_on_signal)
    signal.signal(signal.SIGHUP, exit_on_signal)
    work = None
    encrypted = None
    try:
        # NOTE: $XDG_RUNTIME_DIR is tmpfs on systemd hosts, so plaintext does not reach disk.
        work = Path(tempfile.mkdtemp(prefix="talos-secrets-", dir=os.environ.get("XDG_RUNTIME_DIR")))
        os.chmod(work, 0o700)
        secrets = work / "secrets.yaml"
        subprocess.run(["talosctl", "gen", "secrets", "--output-file", str(secrets)],
                       check=True, stdout=subprocess.DEVNULL)

        # NOTE: The temp file sits beside the target so os.link stays on one filesystem and fails if the target appeared.
        fd, name = tempfile.mkstemp(prefix=f".{target.name}.", dir=target.parent)
        encrypted = Path(name)
        with os.fdopen(fd, "w") as file:
            # --filename-override makes sops pick the creation rule for the final path, not the temp path.
            subprocess.run(["sops", "encrypt", "--filename-override", str(target),
                            "--input-type", "yaml", "--output-type", "yaml", str(secrets)],
                           check=True, stdout=file)
        os.link(encrypted, target)
    except FileExistsError:
        sys.exit(exists_message(target))
    finally:
        if work:
            shutil.rmtree(work, ignore_errors=True)
        if encrypted:
            encrypted.unlink(missing_ok=True)
    print(f"Wrote {target}")


if __name__ == "__main__":
    main()
