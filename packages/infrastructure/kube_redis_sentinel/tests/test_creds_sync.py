#!/usr/bin/env python3
"""Run the Redis credential syncer against stubbed commands and large ACLs."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

script = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "creds-sync.sh"
roles = ("SUPERUSER", "ADMIN", "READER")
with tempfile.TemporaryDirectory(prefix="redis-creds-sync-") as folder:
    temp = Path(folder)
    acl_file = temp / "acl"
    delete_log = temp / "deletes"
    for missing_role in (None, *roles):
        delete_log.write_text("")
        with acl_file.open("w") as acl:
            for role in roles:
                if role != missing_role:
                    acl.write(f"user V_KUBERNETES-NS-REDIS_{role}-lease-suffix on\n")
            for index in range(100_000):
                acl.write(f"user user{index:06d} on\n")

        environment = os.environ | {
            "ACL_FILE": str(acl_file),
            "DELETE_LOG": str(delete_log),
            "LOGGING_ENABLED": "0",
            "SRC_REDIS_HOST": "source",
            "REDIS_NAMESPACE": "ns",
            "REDIS_STS_NAME": "redis",
            "REDIS_ID": "redis-id",
        }
        harness = f'''redis-cli() {{ cat "$ACL_FILE"; }}
kubectl() {{
  if [[ " $* " == *" delete secret "* ]]; then printf '%s\\n' "$*" >> "$DELETE_LOG"; fi
}}
sleep() {{ exit 0; }}
source "$1"
'''
        subprocess.run(["bash", "-c", harness, "bash", str(script)], env=environment, check=True, capture_output=True)
        deleted = delete_log.read_text().splitlines()
        expected = [] if missing_role is None else [
            f"-n ns delete secret redis-{missing_role.lower()}-creds"
        ]
        assert deleted == expected, (missing_role, deleted, expected)

print("PASS: the real syncer preserves present users and recreates only the missing role")
