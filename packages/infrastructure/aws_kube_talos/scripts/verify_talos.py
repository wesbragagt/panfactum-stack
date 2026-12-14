#!/usr/bin/env python3
"""Check that bootstrapped Talos nodes run the selected image and can pull private ECR images.

  verify_talos.py --talosconfig PATH --nodes IP,IP --installer-image IMAGE
                  [--worker] [--extension siderolabs/NAME ...] [--ecr-image IMAGE --kube-context CONTEXT]

Take --installer-image from the module's node_bootstrap.installer_image output and the talosconfig
from `pf-update-kube-talos --talosconfig --role os:admin CONTEXT`. The kubelet ECR provider check
reads the sensitive KubeletSpec resource, which only os:admin can read. Use --worker for nodes without etcd. With --ecr-image, the script also checks the kubelet
ECR credential provider and starts one short-lived host-network Pod per node in kube-system that
pulls the image with imagePullPolicy Always, then deletes it. Use an image in a repository the
node instance profile can read. It prints one PASS or FAIL line per check and exits 1 when
any check fails.
"""

import argparse
import json
import os
import subprocess
import sys
import time

from verify_factory_image import INSTALLER
from version_upgrade import Talos, UpgradeError

PULL_TIMEOUT = 180
POLL_SECONDS = 5
PULL_FAILURES = {"ErrImagePull", "ImagePullBackOff", "InvalidImageName"}


def documents(output):
    # NOTE: talosctl -o json prints one JSON document per resource, with no enclosing array.
    decoder, pending, found = json.JSONDecoder(), (output or "").strip(), []
    while pending:
        resource, end = decoder.raw_decode(pending)
        found.append(resource)
        pending = pending[end:].lstrip()
    return found


def spec(talos, node, *resource, check=False):
    found = documents(talos.run(node, "get", *resource, "-o", "json", check=check))
    return found[0]["spec"] if found else {}


def kubectl(context, *args, stdin=None):
    return subprocess.run(["kubectl", "--context", context, *args], input=stdin,
                          capture_output=True, text=True, timeout=60)


def node_names(context):
    result = kubectl(context, "get", "nodes", "-o", "json")
    if result.returncode:
        return {}
    return {address["address"]: item["metadata"]["name"]
            for item in json.loads(result.stdout)["items"]
            for address in item["status"].get("addresses", []) if address["type"] == "InternalIP"}


def pull_pod(node_name, image):
    return {
        "apiVersion": "v1", "kind": "Pod",
        "metadata": {"generateName": "verify-ecr-pull-", "namespace": "kube-system",
                     "labels": {"app.kubernetes.io/name": "verify-ecr-pull"}},
        "spec": {
            # NOTE: Host networking and nodeName let the pull run before CNI and the scheduler work.
            "nodeName": node_name, "hostNetwork": True, "restartPolicy": "Never",
            "automountServiceAccountToken": False, "tolerations": [{"operator": "Exists"}],
            "containers": [{"name": "pull", "image": image, "imagePullPolicy": "Always"}],
        },
    }


def pull_result(pod):
    statuses = pod.get("status", {}).get("containerStatuses") or []
    if not statuses:
        return None
    status = statuses[0]
    if status.get("imageID"):
        return True, f"imageID={status['imageID']}"
    waiting = status.get("state", {}).get("waiting", {})
    if waiting.get("reason") in PULL_FAILURES:
        return False, f"{waiting['reason']}: {waiting.get('message', '')}".strip()
    return None


def ecr_pull(context, node_name, image, sleep=time.sleep):
    created = kubectl(context, "create", "-f", "-", "-o", "jsonpath={.metadata.name}",
                      stdin=json.dumps(pull_pod(node_name, image)))
    if created.returncode:
        return False, created.stderr.strip()
    name = created.stdout.strip()
    try:
        deadline = time.monotonic() + PULL_TIMEOUT
        while time.monotonic() < deadline:
            result = kubectl(context, "get", "pod", name, "-n", "kube-system", "-o", "json")
            outcome = result.returncode == 0 and pull_result(json.loads(result.stdout))
            if outcome:
                return outcome
            sleep(POLL_SECONDS)
        return False, f"no pull result after {PULL_TIMEOUT}s"
    finally:
        kubectl(context, "delete", "pod", name, "-n", "kube-system", "--wait=false")


def node_checks(talos, node, version, schematic, extensions, ecr, worker=False):
    running = talos.talos_version(node, check=False)
    yield running == version, f"talos-version:{node}", f"running={running} expected={version}"
    installed = {item["spec"]["metadata"]["name"]: item["spec"]["metadata"]["version"]
                 for item in documents(talos.run(node, "get", "extensions", "-o", "json", check=False))}
    yield installed.get("schematic") == schematic, f"schematic:{node}", \
        f"running={installed.get('schematic')} expected={schematic}"
    missing = sorted(name for name in extensions if name.split("/")[-1] not in installed)
    yield not missing, f"extensions:{node}", \
        f"installed={','.join(f'{k}={v}' for k, v in sorted(installed.items()) if k != 'schematic')} missing={','.join(missing) or 'none'}"
    stage = spec(talos, node, "machinestatus").get("stage")
    yield stage == "running", f"machine-stage:{node}", f"stage={stage}"
    if not worker:
        etcd = spec(talos, node, "services", "etcd")
        yield etcd.get("running") is True and etcd.get("healthy") is True, f"etcd:{node}", \
            f"running={etcd.get('running')} healthy={etcd.get('healthy')}"
    if ecr:
        flag = "--image-credential-provider-config="
        try:
            kubelet = spec(talos, node, "kubeletspecs", "kubelet", check=True)
        except UpgradeError as error:
            # NOTE: Talos marks KubeletSpec sensitive, so only an os:admin talosconfig can read it.
            yield False, f"kubelet-ecr-provider:{node}", f"unreadable, needs an os:admin talosconfig: {error}"
            return
        config = next((arg[len(flag):] for arg in kubelet.get("args", []) if arg.startswith(flag)), None)
        yield config is not None, f"kubelet-ecr-provider:{node}", f"image-credential-provider-config={config}"


def checks(talos, nodes, installer_image, extensions, context=None, ecr_image=None, pull=ecr_pull, worker=False):
    match = INSTALLER.match(installer_image)
    if not match:
        yield False, "installer-image", f"{installer_image} is not factory.talos.dev/aws-installer/<schematic>:<version>"
        return
    for node in nodes:
        yield from node_checks(talos, node, match["version"], match["schematic"], extensions, ecr_image, worker)
    if not ecr_image:
        return
    names = node_names(context)
    for node in nodes:
        if node not in names:
            yield False, f"ecr-pull:{node}", f"no Kubernetes Node with InternalIP {node}"
            continue
        ok, detail = pull(context, names[node], ecr_image)
        yield ok, f"ecr-pull:{node}", f"{ecr_image} {detail}"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--talosconfig", required=True)
    parser.add_argument("--nodes", required=True, help="comma-separated node private IPs")
    parser.add_argument("--installer-image", required=True)
    parser.add_argument("--worker", action="store_true", help="check worker nodes, which do not run etcd")
    parser.add_argument("--endpoint", help="Talos API endpoint; defaults to the talosconfig endpoints")
    parser.add_argument("--extension", action="append", default=[],
                        help="extension each node must run, such as siderolabs/ecr-credential-provider")
    parser.add_argument("--ecr-image", help="private ECR image to pull on every node")
    parser.add_argument("--kube-context", help="kubectl context, required with --ecr-image")
    args = parser.parse_args(argv)
    nodes = [node for node in args.nodes.split(",") if node]
    if not nodes:
        parser.error("--nodes is empty")
    if not os.path.isfile(args.talosconfig):
        parser.error(f"--talosconfig {args.talosconfig!r} is not a file")
    if args.ecr_image and not args.kube_context:
        parser.error("--ecr-image needs --kube-context")
    talos = Talos(args.talosconfig, args.endpoint)
    failed = False
    for ok, name, detail in checks(talos, nodes, args.installer_image, args.extension,
                                   args.kube_context, args.ecr_image, worker=args.worker):
        failed |= not ok
        print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
