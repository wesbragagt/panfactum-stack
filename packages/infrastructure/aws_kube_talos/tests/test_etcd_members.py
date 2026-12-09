import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/etcd_members.py"
spec = importlib.util.spec_from_file_location("etcd_members", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

SAMPLE = """NODE        ID                 HOSTNAME        PEER URLS                  CLIENT URLS                LEARNER
10.0.1.10   3d5b1c0a6e7f8a9b   ip-10-0-1-10    https://10.0.1.10:2380     https://10.0.1.10:2379     false
10.0.1.10   7a8b9c0d1e2f3a4b   ip-10-0-2-10    https://10.0.2.10:2380     https://10.0.2.10:2379     false
"""


FAKE_TALOSCTL = r'''import os, sys
args = sys.argv[1:]
log = open(os.environ["TEST_LOG"], "a")
if args[0] == "gen":
    log.write(" ".join(args) + "\n")
    if args[1] == "crt" and os.environ["TEST_FAIL"] == "crt":
        sys.stderr.write("SECRET")
        sys.exit(1)
    ext = {"key": "key", "csr": "csr", "crt": "crt"}[args[1]]
    open("reader." + ext, "w").write("data")
else:
    config = open(args[args.index("--talosconfig") + 1]).read()
    if "a2V5" not in config:
        log.write("members-config-has-no-ca-key\n")
    print("10.0.1.10   id   host   https://10.0.1.10:2380   https://10.0.1.10:2379   false")
    print("10.0.1.10   id   host   https://10.0.2.10:2380   https://10.0.2.10:2379   false")
'''


class EtcdMembersTest(unittest.TestCase):
    def test_parses_peer_ips_only(self):
        self.assertEqual(module.parse_member_ips(SAMPLE), ["10.0.1.10", "10.0.2.10"])

    def test_empty_output_has_no_members(self):
        self.assertEqual(module.parse_member_ips(""), [])

    def test_missing_talosctl_fails_and_removes_the_temp_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run([sys.executable, str(SCRIPT)], input=json.dumps({"endpoint": "127.0.0.1", "node": "10.0.1.10", "ca": "eA==", "ca_key": "eA=="}),
                                    env={"PATH": "", "TMPDIR": tmp}, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("talosctl", result.stderr)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def run_guard(self, tmp, mode=""):
        bin_dir = Path(tmp) / "bin"
        bin_dir.mkdir()
        (bin_dir / "talosctl").write_text(f"#!{sys.executable}\n" + FAKE_TALOSCTL)
        (bin_dir / "talosctl").chmod(0o755)
        work = Path(tmp) / "work"
        work.mkdir()
        log = Path(tmp) / "log"
        result = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True,
                                input=json.dumps({"endpoint": "127.0.0.1", "node": "10.0.1.10", "ca": "eA==", "ca_key": "a2V5"}),
                                env={"PATH": f"{bin_dir}:/usr/bin:/bin", "TMPDIR": str(work), "TEST_LOG": str(log), "TEST_FAIL": mode})
        return result, work, log

    def test_signs_a_one_hour_reader_certificate_and_removes_the_ca_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, work, log = self.run_guard(tmp)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), {"member_ips": "10.0.1.10,10.0.2.10"})
            lines = log.read_text().splitlines()
            self.assertIn("gen csr --key reader.key --ip 127.0.0.1 --roles os:reader", lines)
            self.assertIn("gen crt --ca ca --csr reader.csr --name reader --hours 1", lines)
            self.assertIn("members-config-has-no-ca-key", lines)
            self.assertEqual(list(work.iterdir()), [])

    def test_failed_signing_removes_the_ca_key_and_withholds_diagnostics(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, work, _ = self.run_guard(tmp, "crt")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("gen crt failed", result.stderr)
            self.assertNotIn("SECRET", result.stderr)
            self.assertEqual(list(work.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
