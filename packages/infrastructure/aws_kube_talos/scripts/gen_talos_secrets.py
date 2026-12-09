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
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", type=Path,
                        help="Encrypted output file, e.g. environments/<env>/<region>/aws_kube_talos/talos-secrets.yaml")
    args = parser.parse_args()
    target = args.target.resolve()

    # Regenerating replaces the whole cluster PKI, so never overwrite silently.
    if target.exists():
        sys.exit(f"{target} already exists; delete it deliberately if you really want a new cluster PKI")
    for tool in ("talosctl", "sops"):
        if not shutil.which(tool):
            sys.exit(f"{tool} not found in PATH")

    work = Path(tempfile.mkdtemp(prefix="talos-secrets-"))
    try:
        os.chmod(work, 0o700)
        secrets = work / "secrets.yaml"
        subprocess.run(["talosctl", "gen", "secrets", "--output-file", str(secrets)],
                       check=True, stdout=subprocess.DEVNULL)

        encrypted = work / "encrypted.yaml"
        with encrypted.open("w") as file:
            # --filename-override makes sops pick the creation rule for the final path, not the temp path.
            subprocess.run(["sops", "encrypt", "--filename-override", str(target),
                            "--input-type", "yaml", "--output-type", "yaml", str(secrets)],
                           check=True, stdout=file)
        shutil.copyfile(encrypted, target)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"Wrote {target}")


if __name__ == "__main__":
    main()
