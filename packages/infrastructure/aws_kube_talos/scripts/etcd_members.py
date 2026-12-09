#!/usr/bin/env python3
"""OpenTofu external data source: print the private IPs of the current etcd members.

Reads {"endpoint", "node", "ca", "ca_key"} on stdin, signs a 1 hour os:reader certificate with the os CA, and runs
`talosctl etcd members`, so talosctl must be on PATH and the Talos API reachable. Any failure exits non-zero, which fails the plan.
"""

import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile


def parse_member_ips(output):
    # Peer URLs use port 2380; client URLs (2379) are ignored.
    return sorted(set(re.findall(r"https?://(\d{1,3}(?:\.\d{1,3}){3}):2380", output)))


def run(argv, **kwargs):
    try:
        return subprocess.run(argv, capture_output=True, text=True, **kwargs)
    except FileNotFoundError:
        sys.exit("etcd_members: talosctl not found on PATH")


def issue_reader(directory, ca_cert, ca_key):
    # Signing with the os CA keeps the query independent of the issued admin certificate, which can be unknown at plan time.
    for name, content in (("ca.crt", ca_cert), ("ca.key", ca_key)):
        with open(os.path.join(directory, name), "wb") as handle:
            handle.write(base64.b64decode(content))
    steps = (
        ["gen", "key", "--name", "reader"],
        ["gen", "csr", "--key", "reader.key", "--ip", "127.0.0.1", "--roles", "os:reader"],
        ["gen", "crt", "--ca", "ca", "--csr", "reader.csr", "--name", "reader", "--hours", "1"],
    )
    for step in steps:
        # Diagnostics are withheld because the working directory holds the CA key.
        if run(["talosctl", *step], cwd=directory).returncode != 0:
            sys.exit(f"etcd_members: talosctl {' '.join(step[:2])} failed")
    return [base64.b64encode(open(os.path.join(directory, f"reader.{ext}"), "rb").read()).decode() for ext in ("crt", "key")]


def main():
    query = json.load(sys.stdin)
    directory = tempfile.mkdtemp()
    try:
        crt, key = issue_reader(directory, query["ca"], query["ca_key"])
        config = os.path.join(directory, "talosconfig")
        with open(config, "w") as handle:
            # JSON is valid YAML, and the certs are already base64 as talosconfig expects.
            json.dump({"context": "guard", "contexts": {"guard": {
                "endpoints": [query["endpoint"]], "ca": query["ca"], "crt": crt, "key": key}}}, handle)
        result = run(["talosctl", "--talosconfig", config, "-n", query["node"], "etcd", "members"])
    finally:
        shutil.rmtree(directory, ignore_errors=True)
    if result.returncode != 0:
        sys.exit(f"etcd_members: talosctl etcd members failed (is the Talos API reachable?): {result.stderr.strip()}")
    print(json.dumps({"member_ips": ",".join(parse_member_ips(result.stdout))}))


if __name__ == "__main__":
    main()
