import base64
import http.server
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cluster_access.py"
spec = importlib.util.spec_from_file_location("cluster_access", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ClusterAccessTest(unittest.TestCase):
    def test_help_works_outside_the_repository_without_tools(self):
        with tempfile.TemporaryDirectory() as empty:
            result = subprocess.run([sys.executable, str(SCRIPT), "--help"], cwd=empty, env={"PATH": ""},
                                    capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--exec-credential", result.stdout)

    def test_cluster_is_required(self):
        env = {key: value for key, value in os.environ.items() if key != "TF_VAR_cluster_name"}
        result = subprocess.run([sys.executable, str(SCRIPT), "--exec-credential"], env=env, capture_output=True,
                                text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("inputs.cluster_name", result.stderr)

    def test_terragrunt_output_preserves_transport_overrides(self):
        args = SimpleNamespace(profile=None, region=None, module=Path("/module"))
        for inherited, expected in (("bootstrap_public", "bootstrap_public"), ("auto", "auto")):
            with self.subTest(inherited=inherited), tempfile.TemporaryDirectory() as directory, \
                    unittest.mock.patch.dict(os.environ, {"PF_TALOS_TRANSPORT": inherited}), \
                    unittest.mock.patch.object(module, "command", return_value=b"output") as command:
                self.assertEqual(module.terragrunt_output(args, Path(directory), "cluster_name"), b"output")
                self.assertEqual(command.call_args.kwargs["env"].get("PF_TALOS_TRANSPORT"), expected)

    def test_direct_credential_cache_distinguishes_recreated_cluster_ca(self):
        def exec_info(ca):
            return {"KUBERNETES_EXEC_INFO": json.dumps({"spec": {
                "cluster": {"certificate-authority-data": ca},
            }})}

        credentials = [
            {"clientCertificateData": name, "clientKeyData": "key",
             "expirationTimestamp": "2100-01-01T00:00:00Z"}
            for name in ("old", "new")
        ]
        with tempfile.TemporaryDirectory() as directory, \
                unittest.mock.patch.object(module, "read_source_kubeconfig"), \
                unittest.mock.patch.object(module, "credential_status", side_effect=credentials) as fetch:
            args = SimpleNamespace(module=Path("/module"), profile="test", region="us-east-2",
                                   state_dir=Path(directory), source_kubeconfig=None)
            for ca, expected in (("ca-old", 0), ("ca-new", 1), ("ca-new", 1)):
                with unittest.mock.patch.dict(os.environ, exec_info(ca)):
                    self.assertEqual(module.vpn_credential(args), credentials[expected])
            self.assertEqual(fetch.call_count, 2)

    def test_credential_cache_expires_after_one_hour_even_for_a_year_certificate(self):
        key = base64.b64encode(b"key").decode()
        cert = base64.b64encode(b"cert").decode()
        config = {"contexts": [{"name": "c", "context": {"user": "u"}}], "current-context": "c",
                  "users": [{"name": "u", "user": {"client-certificate-data": cert, "client-key-data": key}}]}
        now = 1_800_000_000
        year = now + 365 * 24 * 3600
        enddate = time.strftime("notAfter=%b %e %H:%M:%S %Y GMT", time.gmtime(year)).encode()
        fetched = []
        real = module.credential_status

        def fetch(*_args):
            fetched.append(1)
            with tempfile.TemporaryDirectory() as scratch:
                return real(config, Path(scratch))

        with tempfile.TemporaryDirectory() as directory, \
                unittest.mock.patch.object(module, "command", return_value=enddate), \
                unittest.mock.patch.object(module, "read_source_kubeconfig"), \
                unittest.mock.patch.object(module, "credential_status", side_effect=fetch):
            args = SimpleNamespace(module=Path("/module"), profile="test", region="us-east-2",
                                   state_dir=Path(directory), source_kubeconfig=None)
            with unittest.mock.patch.object(module.time, "time", return_value=now):
                first = module.vpn_credential(args)
                module.vpn_credential(args)
            self.assertEqual(first["expirationTimestamp"], time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now + 3600)))
            self.assertEqual(len(fetched), 1)
            with unittest.mock.patch.object(module.time, "time", return_value=now + 3601):
                module.vpn_credential(args)
            self.assertEqual(len(fetched), 2)

    def test_pki_post_refuses_redirects_without_leaking_the_token(self):
        class Redirector(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                self.send_response(302)
                self.send_header("Location", "http://127.0.0.1:1/")
                self.end_headers()

            def log_message(self, *_args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Redirector)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with self.assertRaises(module.AccessError) as caught:
                module.pki_post(f"http://127.0.0.1:{server.server_port}/v1/x", {}, token="s3cret-token")
        finally:
            server.shutdown()
            server.server_close()
        self.assertIn("302", str(caught.exception))
        self.assertNotIn("s3cret-token", str(caught.exception))

    def test_csr_carries_a_cn_longer_than_the_openssl_limit_and_verifies(self):
        arn = "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_Superuser_2cc21eae854a7323"
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            key = directory / "key.pem"
            subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", str(key)], check=True)
            csr = directory / "client.csr"
            csr.write_text(module.ed25519_csr(arn, key, directory))
            result = subprocess.run(["openssl", "req", "-in", str(csr), "-noout", "-verify", "-subject"],
                                    capture_output=True, text=True)
        self.assertGreater(len(arn), 64)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"CN={arn}", result.stdout)


if __name__ == "__main__":
    unittest.main()
