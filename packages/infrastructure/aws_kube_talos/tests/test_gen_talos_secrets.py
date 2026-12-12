import importlib.util
import os
from pathlib import Path
import shutil
import signal
import contextlib
import io
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/gen_talos_secrets.py"
spec = importlib.util.spec_from_file_location("gen_talos_secrets", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class GenTalosSecretsTest(unittest.TestCase):
    def setUp(self):
        self.directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.directory, ignore_errors=True)
        self.target = self.directory / "talos-secrets.yaml"
        self.runtime = self.directory / "runtime"
        self.runtime.mkdir()
        self.previous_handlers = {
            sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGHUP)
        }
        self.addCleanup(self.restore_handlers)

    def restore_handlers(self):
        for sig, handler in self.previous_handlers.items():
            signal.signal(sig, handler)

    def run_main(self, run):
        with unittest.mock.patch.object(sys, "argv", ["gen_talos_secrets.py", str(self.target)]), \
                unittest.mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(self.runtime)}), \
                unittest.mock.patch.object(module.shutil, "which", return_value="/usr/bin/tool"), \
                unittest.mock.patch.object(module.subprocess, "run", side_effect=run), \
                contextlib.redirect_stdout(io.StringIO()):
            module.main()

    @staticmethod
    def fake_talosctl(args, **kwargs):
        Path(args[args.index("--output-file") + 1]).write_text("plaintext: secret\n")

    @staticmethod
    def fake_sops(args, stdout, **kwargs):
        stdout.write("sops: encrypted\n")

    def test_existing_target_is_refused_and_unchanged(self):
        self.target.write_text("old cluster\n")

        with self.assertRaises(SystemExit) as raised:
            self.run_main(self.fake_talosctl)

        self.assertIn("already exists", str(raised.exception.code))
        self.assertEqual(self.target.read_text(), "old cluster\n")
        self.assertEqual(sorted(path.name for path in self.directory.iterdir()), ["runtime", "talos-secrets.yaml"])

    def test_success_writes_encrypted_target_and_removes_work_directory(self):
        self.run_main(self.fake_talosctl_then(self.fake_sops))

        self.assertEqual(self.target.read_text(), "sops: encrypted\n")
        self.assertEqual(list(self.runtime.iterdir()), [])
        self.assertEqual(sorted(path.name for path in self.directory.iterdir()), ["runtime", "talos-secrets.yaml"])

    def test_sigterm_removes_plaintext_work_directory(self):
        work_dirs = []

        def talosctl_then_sigterm(args, **kwargs):
            secrets = Path(args[args.index("--output-file") + 1])
            secrets.write_text("plaintext: secret\n")
            work_dirs.append(secrets.parent)
            os.kill(os.getpid(), signal.SIGTERM)

        with self.assertRaises(SystemExit) as raised:
            self.run_main(talosctl_then_sigterm)

        self.assertEqual(raised.exception.code, 128 + signal.SIGTERM)
        self.assertEqual(len(work_dirs), 1)
        self.assertFalse(work_dirs[0].exists())
        self.assertFalse(self.target.exists())

    def test_failed_sops_leaves_no_partial_target(self):
        def sops_fails(args, stdout, **kwargs):
            stdout.write("partial ciphertext")
            raise subprocess.CalledProcessError(1, args)

        with self.assertRaises(subprocess.CalledProcessError):
            self.run_main(self.fake_talosctl_then(sops_fails))

        self.assertEqual(sorted(path.name for path in self.directory.iterdir()), ["runtime"])
        self.assertEqual(list(self.runtime.iterdir()), [])

    def fake_talosctl_then(self, next_call):
        def run(args, **kwargs):
            if args[0] == "talosctl":
                return self.fake_talosctl(args, **kwargs)
            return next_call(args, **kwargs)
        return run


if __name__ == "__main__":
    unittest.main()
