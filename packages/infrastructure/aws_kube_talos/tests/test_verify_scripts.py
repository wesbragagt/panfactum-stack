import importlib.util
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

MODULE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(MODULE / "scripts"))


def load(name):
    spec = importlib.util.spec_from_file_location(name, MODULE / f"scripts/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


factory = load("verify_factory_image")
verify = load("verify_talos")

SCHEMATIC = "a" * 64
IMAGE = f"factory.talos.dev/aws-installer/{SCHEMATIC}:v1.14.6"
SCHEMATIC_YAML = """customization:
    systemExtensions:
        officialExtensions:
            - siderolabs/ecr-credential-provider
            - siderolabs/util-linux-tools
"""
INDEX = json.dumps({"manifests": [{"platform": {"architecture": "amd64"}},
                                  {"platform": {"architecture": "arm64"}}]})
OFFICIAL_AMI = {"State": "available", "Architecture": "arm64", "OwnerId": "540036508848",
                "Name": "talos-v1.14.6-us-east-2-arm64"}


def factory_fetch(url, accept=None):
    return SCHEMATIC_YAML if "/schematics/" in url else INDEX


def results(generator):
    return {name: ok for ok, name, _detail in generator}


class FactoryImageTest(unittest.TestCase):
    def run_checks(self, image=IMAGE, ami=OFFICIAL_AMI, extensions=("siderolabs/ecr-credential-provider",),
                   fetch=factory_fetch):
        return results(factory.checks(image, "ami-1", "arm64", list(extensions),
                                      fetch=fetch, describe_image=lambda _ami: ami))

    def test_official_ami_and_schematic_pass(self):
        found = self.run_checks()
        self.assertTrue(all(found.values()), found)

    def test_missing_extension_fails(self):
        self.assertFalse(self.run_checks(extensions=["siderolabs/gvisor"])["schematic-extensions"])

    def test_non_factory_installer_fails_without_lookups(self):
        self.assertEqual(self.run_checks(image="ghcr.io/siderolabs/installer:v1.14.6"), {"installer-image": False})

    def test_official_ami_for_another_version_fails(self):
        self.assertFalse(self.run_checks(ami={**OFFICIAL_AMI, "Name": "talos-v1.13.0-us-east-2-arm64"})["ami-version"])

    def test_wrong_architecture_fails(self):
        found = self.run_checks(ami={**OFFICIAL_AMI, "Architecture": "x86_64"})
        self.assertFalse(found["ami-architecture"])

    def test_unreachable_factory_fails(self):
        found = self.run_checks(fetch=lambda url, accept=None: OSError("down"))
        self.assertFalse(found["factory-schematic"])
        self.assertFalse(found["installer-manifest"])


def extension(name, version):
    return {"spec": {"metadata": {"name": name, "version": version}}}


class FakeTalos:
    def __init__(self, version="v1.14.6", schematic=SCHEMATIC, provider=True, denied=()):
        self.version = version
        self.denied = denied
        self.outputs = {
            "extensions": "\n".join(json.dumps(item) for item in (
                extension("ecr-credential-provider", "v1.37.0"), extension("schematic", schematic))),
            "machinestatus": json.dumps({"spec": {"stage": "running"}}),
            "services": json.dumps({"spec": {"running": True, "healthy": True}}),
            "kubeletspecs": json.dumps({"spec": {"args": ["--cloud-provider=external"] + (
                ["--image-credential-provider-config=/etc/kubernetes/p.yaml"] if provider else [])}}),
        }

    def talos_version(self, _node, check=True):
        return self.version

    def run(self, node, _get, resource, *_args, check=True):
        if resource in self.denied:
            if check:
                raise verify.UpgradeError(f"talosctl get {resource} on {node} failed: "
                                          "rpc error: code = PermissionDenied desc = not authorized")
            return None
        return self.outputs[resource]


class VerifyTalosTest(unittest.TestCase):
    def run_checks(self, talos, ecr_image=None, pull=lambda *_: (True, "pulled")):
        with patch.object(verify, "node_names", return_value={"10.0.1.10": "cp-0"}):
            return results(verify.checks(talos, ["10.0.1.10"], IMAGE, ["siderolabs/ecr-credential-provider"],
                                         "ctx", ecr_image, pull=pull))

    def test_matching_node_passes(self):
        found = self.run_checks(FakeTalos(), ecr_image="repo/image")
        self.assertTrue(all(found.values()), found)
        self.assertIn("ecr-pull:10.0.1.10", found)

    def test_ecr_checks_skipped_without_image(self):
        self.assertNotIn("kubelet-ecr-provider:10.0.1.10", self.run_checks(FakeTalos()))

    def test_worker_checks_image_without_etcd(self):
        talos = FakeTalos()
        del talos.outputs["services"]
        found = results(verify.checks(talos, ["10.0.1.10"], IMAGE,
                                      ["siderolabs/ecr-credential-provider"], worker=True))
        self.assertTrue(all(found.values()), found)
        self.assertNotIn("etcd:10.0.1.10", found)
        self.assertFalse(results(verify.checks(FakeTalos(schematic="b" * 64), ["10.0.1.10"],
                                               IMAGE, [], worker=True))["schematic:10.0.1.10"])

    def test_vanilla_schematic_fails(self):
        self.assertFalse(self.run_checks(FakeTalos(schematic="b" * 64))["schematic:10.0.1.10"])

    def test_disabled_provider_and_denied_pull_fail(self):
        found = self.run_checks(FakeTalos(provider=False), ecr_image="repo/image",
                                pull=lambda *_: (False, "ErrImagePull"))
        self.assertFalse(found["kubelet-ecr-provider:10.0.1.10"])
        self.assertFalse(found["ecr-pull:10.0.1.10"])

    def test_unreadable_kubelet_spec_is_not_reported_as_missing_flag(self):
        with patch.object(verify, "node_names", return_value={"10.0.1.10": "cp-0"}):
            found = {name: (ok, detail) for ok, name, detail in verify.checks(
                FakeTalos(denied=("kubeletspecs",)), ["10.0.1.10"], IMAGE, [], "ctx", "repo/image",
                pull=lambda *_: (True, "pulled"))}
        ok, detail = found["kubelet-ecr-provider:10.0.1.10"]
        self.assertFalse(ok)
        self.assertIn("PermissionDenied", detail)
        self.assertIn("os:admin", detail)
        self.assertNotIn("image-credential-provider-config=None", detail)

    def test_pull_result(self):
        def pod(status):
            return {"status": {"containerStatuses": [status]}}
        self.assertEqual(verify.pull_result(pod({"imageID": "repo@sha256:1"})), (True, "imageID=repo@sha256:1"))
        self.assertFalse(verify.pull_result(pod({"state": {"waiting": {"reason": "ImagePullBackOff"}}}))[0])
        self.assertIsNone(verify.pull_result(pod({"state": {"waiting": {"reason": "ContainerCreating"}}})))
        self.assertIsNone(verify.pull_result({"status": {}}))

    def test_pull_pod_runs_before_cni(self):
        spec = verify.pull_pod("cp-0", "repo/image")["spec"]
        self.assertTrue(spec["hostNetwork"])
        self.assertEqual(spec["nodeName"], "cp-0")
        self.assertEqual(spec["containers"][0]["imagePullPolicy"], "Always")


if __name__ == "__main__":
    unittest.main()
