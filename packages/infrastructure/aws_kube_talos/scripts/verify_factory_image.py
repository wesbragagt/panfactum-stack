#!/usr/bin/env python3
"""Check that an Image Factory installer and Talos AMI can bootstrap AWS controllers.

  verify_factory_image.py --installer-image factory.talos.dev/aws-installer/ID:vX.Y.Z --ami-id AMI
                          [--arch arm64] [--extension siderolabs/NAME ...]

Take --installer-image from the module's node_bootstrap.installer_image output and --ami-id from
talos_ami_id. The script only reads the Image Factory and EC2 DescribeImages, so it changes nothing.
It prints one PASS or FAIL line per check and exits 1 when any check fails.
"""

import argparse
import json
import re
import subprocess
import sys
import urllib.error
import urllib.request

FACTORY = "https://factory.talos.dev"
INSTALLER = re.compile(r"^factory\.talos\.dev/aws-installer/(?P<schematic>[a-f0-9]{64}):(?P<version>v\d+\.\d+\.\d+)$")
OFFICIAL_OWNER = "540036508848"
INDEX_TYPES = ("application/vnd.oci.image.index.v1+json, "
               "application/vnd.docker.distribution.manifest.list.v2+json")
# NOTE: EC2 and OCI name the 64-bit ARM architecture differently.
EC2_ARCH = {"arm64": "arm64", "amd64": "x86_64"}


def fetch(url, accept=None):
    request = urllib.request.Request(url, headers={"Accept": accept} if accept else {})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.read().decode()
    except (urllib.error.URLError, TimeoutError) as exc:
        return exc


def describe_image(ami_id):
    result = subprocess.run(["aws", "ec2", "describe-images", "--image-ids", ami_id, "--output", "json"],
                            capture_output=True, text=True, timeout=60)
    if result.returncode:
        return RuntimeError(result.stderr.strip())
    images = json.loads(result.stdout)["Images"]
    return images[0] if images else RuntimeError("not found")


def schematic_extensions(text):
    return set(re.findall(r"^\s*-\s*(siderolabs/[\w.-]+)\s*$", text, re.MULTILINE))


def index_architectures(text):
    return {entry.get("platform", {}).get("architecture") for entry in json.loads(text).get("manifests", [])}


def checks(installer_image, ami_id, arch, extensions, fetch=fetch, describe_image=describe_image):
    match = INSTALLER.match(installer_image)
    if not match:
        yield False, "installer-image", f"{installer_image} is not factory.talos.dev/aws-installer/<schematic>:<version>"
        return
    schematic, version = match["schematic"], match["version"]
    yield True, "installer-image", f"schematic={schematic} version={version}"

    body = fetch(f"{FACTORY}/schematics/{schematic}")
    if isinstance(body, Exception):
        yield False, "factory-schematic", f"{schematic}: {body}"
    else:
        found = schematic_extensions(body)
        yield True, "factory-schematic", f"extensions={','.join(sorted(found)) or 'none'}"
        missing = sorted(set(extensions) - found)
        yield not missing, "schematic-extensions", f"missing={','.join(missing) or 'none'}"

    body = fetch(f"{FACTORY}/v2/aws-installer/{schematic}/manifests/{version}", INDEX_TYPES)
    if isinstance(body, Exception):
        yield False, "installer-manifest", f"{installer_image}: {body}"
    else:
        found = index_architectures(body)
        yield arch in found, "installer-manifest", f"architectures={','.join(sorted(a for a in found if a))}"

    image = describe_image(ami_id)
    if isinstance(image, Exception):
        yield False, "ami", f"{ami_id}: {image}"
        return
    yield image["State"] == "available", "ami-available", f"{ami_id} state={image['State']}"
    yield image["Architecture"] == EC2_ARCH[arch], "ami-architecture", f"{ami_id} architecture={image['Architecture']}"
    if image["OwnerId"] == OFFICIAL_OWNER:
        # NOTE: Official AMIs boot the vanilla schematic; talos_machine installs the selected one on create.
        expected = f"talos-{version}-"
        yield image["Name"].startswith(expected), "ami-version", f"official name={image['Name']} expected prefix {expected}"
    else:
        yield True, "ami-version", f"custom owner={image['OwnerId']} name={image.get('Name')}; match it to the schematic yourself"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--installer-image", required=True)
    parser.add_argument("--ami-id", required=True)
    parser.add_argument("--arch", choices=sorted(EC2_ARCH), default="arm64")
    parser.add_argument("--extension", action="append", default=[],
                        help="official extension the schematic must include, such as siderolabs/ecr-credential-provider")
    args = parser.parse_args(argv)
    failed = False
    for ok, name, detail in checks(args.installer_image, args.ami_id, args.arch, args.extension):
        failed |= not ok
        print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
