#!/usr/bin/env python3
"""Resolve Talos and Kubernetes access over private routing or public bootstrap."""

import argparse
import base64
from datetime import datetime, timezone
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import urllib.error
import urllib.request
from urllib.parse import urlsplit


TALOS_ROLE_TTLS = {"os:reader": "24h", "os:operator": "24h", "os:admin": "1h"}
CERT_RENEWAL_WINDOW = 30 * 24 * 3600
CREDENTIAL_CACHE_TTL = 3600


class AccessError(Exception):
    pass


class Interrupted(Exception):
    def __init__(self, signum):
        self.signum = signum


def interrupted(signum, _frame):
    raise Interrupted(signum)


def command(argv, *, cwd=None, timeout=90, env=None):
    # Capture both streams: terragrunt output and diagnostics can contain secrets.
    # A separate process group lets signals clean up subprocess descendants too.
    process = subprocess.Popen(argv, cwd=cwd, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True, env=env)
    try:
        stdout, _stderr = process.communicate(timeout=timeout)
    except BaseException:
        stop_group(process)
        raise
    if process.returncode:
        raise AccessError(f"{Path(argv[0]).name} command failed (exit {process.returncode}); "
                          "diagnostics withheld to avoid exposing credentials")
    return stdout


def stop_group(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        process.wait(timeout=3)
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


def private_write(path, content):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(content)


def terragrunt_output(args, directory, name, *, output_format="-raw"):
    # A private download dir avoids the shared .terragrunt-cache, whose stale
    # copies make terragrunt fail with duplicate definitions.
    download = directory / "terragrunt-download"
    env = dict(os.environ, TERRAGRUNT_DOWNLOAD=str(download), TG_DOWNLOAD_DIR=str(download))
    if getattr(args, "transport", None) == "bootstrap_public":
        env["PF_TALOS_TRANSPORT"] = "bootstrap_public"
    if args.profile:
        env["AWS_PROFILE"] = args.profile
    if args.region:
        env["AWS_REGION"] = args.region
    try:
        return command(["terragrunt", "output", output_format, name], cwd=args.module, env=env)
    finally:
        shutil.rmtree(download, ignore_errors=True)


def is_ip(host):
    try:
        ipaddress.ip_address(host)
    except ValueError:
        return False
    return True


def is_private_ip(value):
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return False
    return isinstance(value, str) and any(address in ipaddress.ip_network(network)
                                         for network in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7"))


def is_dns_name(host):
    return isinstance(host, str) and "." in host and all(
        re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label) for label in host.split("."))


def validate_public_endpoint(host, node):
    if not is_dns_name(host) or is_ip(host) or not is_private_ip(node):
        raise AccessError("public bootstrap needs a load balancer hostname and private controller IP; "
                          "check the cluster registration")


def validate_private_endpoints(server, endpoints):
    try:
        url = urlsplit(server)
        host = url.hostname
        if (not isinstance(server, str) or url.scheme != "https" or url.port != 6443 or not host
                or not (is_private_ip(host) if is_ip(host) else is_dns_name(host))
                or url.username is not None or url.path not in ("", "/") or url.query or url.fragment
                or any(char.isspace() for char in server)):
            raise ValueError
    except (TypeError, ValueError) as exc:
        raise AccessError("kube_api_server must be a private HTTPS API endpoint on port 6443; "
                          "check the cluster registration") from exc
    if not isinstance(endpoints, list) or not endpoints or not all(map(is_private_ip, endpoints)):
        raise AccessError("talos_endpoints must list private controller IPs; check the cluster registration")


def client_endpoint(host, port):
    authority = f"[{host}]" if ":" in host else host
    return f"{authority}:{port}", host


def read_source_kubeconfig(args, directory):
    source = directory / "source-kubeconfig"
    if args.source_kubeconfig is not None:
        private_write(source, args.source_kubeconfig.read_bytes())
    else:
        private_write(source, terragrunt_output(args, directory, "kubeconfig"))
    # kubectl supplies the YAML parser; the Python implementation is stdlib only.
    try:
        return json.loads(command(["kubectl", "--kubeconfig", str(source), "config", "view",
                                   "--raw", "--flatten", "-o", "json"]))
    finally:
        source.unlink()


def talosconfig(args, directory, private_ip, endpoints):
    path = directory / "talosconfig"
    bootstrap = directory / "bootstrap-talosconfig"
    source = args.source_talosconfig
    try:
        private_write(bootstrap, source.read_bytes() if source else terragrunt_output(args, directory, "talosconfig"))
        warn_expiring_source(bootstrap, directory)
        # talosctl rewrites its own YAML; the CA is a single base64 scalar in the context.
        command(["talosctl", "--talosconfig", str(bootstrap), "config", "endpoint", *endpoints])
        command(["talosctl", "--talosconfig", str(bootstrap), "config", "node", private_ip])
        try:
            command(["talosctl", "--talosconfig", str(bootstrap), "-n", private_ip, "config", "new", str(path),
                     "--roles", args.role, "--crt-ttl", TALOS_ROLE_TTLS[args.role]])
        except AccessError as exc:
            raise AccessError(f"unable to mint a {args.role} talosconfig from node {private_ip}: {exc}") from exc
    finally:
        bootstrap.unlink(missing_ok=True)
    return finish_talosconfig(path, private_ip, endpoints)


def warn_expiring_source(source, directory):
    match = re.search(r"^\s+crt:\s*(\S+)\s*$", source.read_text(), re.MULTILINE)
    if match is None:
        return
    path = directory / "source-client-certificate.pem"
    try:
        private_write(path, base64.b64decode(match.group(1), validate=True))
        output = command(["openssl", "x509", "-noout", "-enddate", "-in", str(path)]).decode().strip()
        expiry = ssl.cert_time_to_seconds(output.removeprefix("notAfter="))
    except (AccessError, ValueError):
        return
    finally:
        path.unlink(missing_ok=True)
    if expiry - time.time() < CERT_RENEWAL_WINDOW:
        print("warning: the source talosconfig client certificate expires within 30 days; "
              "plan and apply aws_kube_talos to renew it", file=sys.stderr)


def talosconfig_unexpired(config, directory):
    match = re.search(r"^\s+crt:\s*(\S+)\s*$", config.read_text(), re.MULTILINE) if config.is_file() else None
    if match is None:
        return False
    path = directory / "cached-client-certificate.pem"
    try:
        private_write(path, base64.b64decode(match.group(1), validate=True))
        command(["openssl", "x509", "-noout", "-checkend", "60", "-in", str(path)])
    except (AccessError, ValueError):
        return False
    finally:
        path.unlink(missing_ok=True)
    return True


def finish_talosconfig(path, private_ip, endpoints):
    command(["talosctl", "--talosconfig", str(path), "config", "endpoint", *endpoints])
    command(["talosctl", "--talosconfig", str(path), "config", "node", private_ip])
    match = re.search(r"^\s+ca:\s*(\S+)\s*$", path.read_text(), re.MULTILINE)
    if match is None:
        raise AccessError("talosconfig has no embedded CA")
    ssl.create_default_context(
        cadata=base64.b64decode(match.group(1), validate=True).decode("ascii"))
    path.chmod(0o600)
    return path


def rbac_talosconfig(args, directory, private_ip, endpoints):
    path = directory / "talosconfig"
    hint = (f"unable to read the RBAC os:reader talosconfig through kubectl context {args.cluster}; "
            "use --talos-source mint to mint it locally (also required without an IAM context)")
    try:
        encoded = command(["kubectl", "--context", args.cluster, "-n", "talos-operator-access",
                           "get", "secret", "operator-reader", "-o", "jsonpath={.data.config}"])
        content = base64.b64decode(encoded.strip(), validate=True)
        if not content:
            raise ValueError
        private_write(path, content)
        # NOTE: The Secret embeds the in-cluster endpoint talos.default, which a workstation cannot resolve.
        return finish_talosconfig(path, private_ip, endpoints)
    except (AccessError, ValueError) as exc:
        raise AccessError(hint) from exc


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise AccessError(f"PKI endpoint answered HTTP {code}; redirects are refused")


def pki_post(url, body, token=None):
    # NOTE: Cloudflare in front of the engine answers 403 error 1010 to the default Python-urllib User-Agent.
    headers = {"Content-Type": "application/json", "User-Agent": "talos-cluster-access/1"}
    if token:
        headers["X-Vault-Token"] = token
    request = urllib.request.Request(url, json.dumps(body).encode(), headers, method="POST")
    # NOTE: urllib follows 301/302/303 redirects, even from https to http, and would forward X-Vault-Token.
    with urllib.request.build_opener(NoRedirect).open(request, timeout=30) as response:
        return json.loads(response.read())


def pki_metadata(args):
    meta = json.loads(args.talos_pki) if args.talos_pki else {}
    fields = ("address", "auth_path", "sign_mount", "ca_certificate", "iam_login", "iam_profile")
    missing = [field for field in fields if not meta.get(field)]
    if meta.get("iam_login") and not meta["iam_login"].get("pki_audience"):
        missing.append("iam_login.pki_audience")
    if missing:
        raise AccessError(f"{args.cluster} has no PKI metadata ({', '.join(missing)}): add talos_pki to cluster_info.talos "
                          "and iam_profile to the user config, or use --talos-source mint")
    url = urlsplit(meta["address"])
    if url.scheme != "https" and not (url.scheme == "http" and url.hostname in ("127.0.0.1", "localhost")):
        raise AccessError("PKI address must be an HTTPS URL")
    return meta


def der(tag, content):
    size = len(content)
    head = bytes([size]) if size < 128 else bytes([0x80 | (size.bit_length() + 7) // 8]) + size.to_bytes((size.bit_length() + 7) // 8, "big")
    return bytes([tag]) + head + content


def ed25519_csr(common_name, key, directory):
    # NOTE: openssl req caps a CN at 64 characters, shorter than an IAM role ARN, so the CSR is assembled and signed by hand.
    spki = command(["openssl", "pkey", "-in", str(key), "-pubout", "-outform", "DER"])
    name = der(0x30, der(0x31, der(0x30, der(0x06, bytes.fromhex("550403")) + der(0x0C, common_name.encode()))))
    info = der(0x30, der(0x02, b"\0") + name + spki + der(0xA0, b""))
    tbs = directory / "client.tbs"
    private_write(tbs, info)
    signature = command(["openssl", "pkeyutl", "-sign", "-inkey", str(key), "-rawin", "-in", str(tbs)])
    body = info + der(0x30, der(0x06, bytes.fromhex("2b6570"))) + der(0x03, b"\0" + signature)
    pem = base64.encodebytes(der(0x30, body)).decode()
    return f"-----BEGIN CERTIFICATE REQUEST-----\n{pem}-----END CERTIFICATE REQUEST-----\n"


def pki_talosconfig(args, directory, private_ip, endpoints):
    import iam_login
    meta = pki_metadata(args)
    # NOTE: the PKI maps each IAM principal to exactly one role and answers HTTP 400 to any other, so auto probes all three.
    auto = args.role == "auto"
    roles = ("os:admin", "os:operator", "os:reader") if auto else (args.role,)
    what = f"a certificate for profile {meta['iam_profile']}" if auto else f"a {args.role} certificate"
    hint = f"unable to issue {what} from the PKI; use --talos-source mint for break-glass"
    base = meta["address"].rstrip("/")
    try:
        iam_config = directory / "iam-login.json"
        # NOTE: The PKI audience keeps a token sent to the engine from authenticating to the Kubernetes API.
        iam_config.write_text(json.dumps({**meta["iam_login"], "audience": meta["iam_login"]["pki_audience"]}))
        token = iam_login.credential(iam_login.load_config(iam_config), SimpleNamespace(
            profile=meta["iam_profile"], aws_cli="aws"))["status"]["token"]
        for role in roles:
            auth_role = role.replace(":", "-")
            try:
                client = pki_post(f"{base}/v1/auth/{meta['auth_path']}/login", {"role": auth_role, "jwt": token})["auth"]["client_token"]
                break
            except urllib.error.HTTPError as exc:
                if not auto or exc.code != 400:
                    raise
        else:
            raise AccessError("every role was refused")
        key = directory / "client.key"
        command(["talosctl", "gen", "key", "--name", str(directory / "client")])
        # NOTE: talosctl labels its PKCS#8 key "ED25519 PRIVATE KEY", which openssl rejects.
        pkcs8 = directory / "client.pkcs8.pem"
        private_write(pkcs8, key.read_bytes().replace(b"ED25519 PRIVATE KEY", b"PRIVATE KEY"))
        # NOTE: The role signs only the principal ARN carried in the token's sub claim, so the CSR must use it as the CN.
        subject = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "==="))["sub"]
        csr = ed25519_csr(subject, pkcs8, directory)
        data = pki_post(f"{base}/v1/{meta['sign_mount']}/sign/{auth_role}", {"csr": csr}, client)["data"]
        chain = [data["certificate"], *(data.get("ca_chain") or [])]
        crt = "\n".join(item.strip() for item in chain) + "\n"
    except (urllib.error.URLError, OSError, ValueError, KeyError, TypeError, AccessError) as exc:
        detail = (f"HTTP {exc.code}" if isinstance(exc, urllib.error.HTTPError)
                  else str(exc) if isinstance(exc, AccessError) else type(exc).__name__)
        raise AccessError(f"{hint} ({detail})") from None
    encode = lambda value: base64.b64encode(value if isinstance(value, bytes) else value.encode()).decode()
    path = directory / "talosconfig"
    private_write(path, ("context: {0}\ncontexts:\n    {0}:\n        ca: {1}\n        crt: {2}\n        key: {3}\n".format(
        args.cluster, meta["ca_certificate"], encode(crt), encode(key.read_bytes()))).encode())
    return finish_talosconfig(path, private_ip, endpoints)


def read_state(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def replace_json(path, value):
    # Unique temp name so concurrent writers never share or corrupt a file.
    pending = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    pending.unlink(missing_ok=True)
    private_write(pending, json.dumps(value).encode())
    pending.replace(path)


def credential_status(config, directory):
    try:
        context = next(item["context"] for item in config["contexts"] if item["name"] == config["current-context"])
        user = next(item["user"] for item in config["users"] if item["name"] == context["user"])
        status = {key: base64.b64decode(user[field], validate=True).decode("ascii")
                  for key, field in (("clientCertificateData", "client-certificate-data"),
                                     ("clientKeyData", "client-key-data"))}
        if not all(status.values()):
            raise ValueError
    except (KeyError, StopIteration, TypeError, ValueError) as exc:
        raise AccessError("The protected kubeconfig has no usable client certificate and key") from exc
    path = directory / "client-certificate.pem"
    private_write(path, status["clientCertificateData"].encode())
    output = command(["openssl", "x509", "-noout", "-enddate", "-in", str(path)]).decode().strip()
    expiry = ssl.cert_time_to_seconds(output.removeprefix("notAfter="))
    if expiry <= time.time():
        raise AccessError("The protected kubeconfig client certificate has expired; refresh it at the source")
    # NOTE: The certificate lasts a year, so the cache entry is capped to end access soon after the source revokes it.
    expiry = min(expiry, time.time() + CREDENTIAL_CACHE_TTL)
    status["expirationTimestamp"] = datetime.fromtimestamp(expiry, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return status


def unexpired_status(cache):
    try:
        status = {field: cache[field] for field in ("clientCertificateData", "clientKeyData", "expirationTimestamp")}
        if all(isinstance(value, str) and value for value in status.values()) and time.time() < (
            datetime.strptime(status["expirationTimestamp"], "%Y-%m-%dT%H:%M:%SZ")
            .replace(tzinfo=timezone.utc).timestamp()
        ):
            return status
    except (KeyError, OverflowError, TypeError, ValueError):
        return None
    return None


def vpn_directory(args):
    directory = args.state_dir / "vpn"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    return directory


def vpn_cache_key(args, *components):
    identity = (str(args.module.resolve()), str(args.source_kubeconfig),
                args.profile or os.environ.get("AWS_PROFILE"), args.region or os.environ.get("AWS_REGION"), *components)
    return hashlib.sha256(json.dumps(identity).encode()).hexdigest()


def vpn_credential(args):
    directory = vpn_directory(args)
    exec_info = json.loads(os.environ.get("KUBERNETES_EXEC_INFO", "{}"))
    cluster = exec_info.get("spec", {}).get("cluster") or {}
    # NOTE: A rebuilt cluster can use the same caller and name with a new CA.
    ca = cluster.get("certificate-authority-data")
    identity = vpn_cache_key(args, ca) if ca else vpn_cache_key(args)
    path = directory / f"credential-{identity}.json"
    with (directory / f"credential-{identity}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        status = unexpired_status(read_state(path))
        if status is None:
            with tempfile.TemporaryDirectory(dir=directory) as temporary:
                scratch = Path(temporary)
                status = credential_status(read_source_kubeconfig(args, scratch), scratch)
            replace_json(path, status)
    return status


def direct_talosconfig(args):
    directory = vpn_directory(args)
    if args.transport == "bootstrap_public":
        node = args.node
        endpoints = [client_endpoint(args.bootstrap_public_host, 50000)[0]]
    else:
        node = args.node or args.talos_endpoint[0]
        if args.talos_hostname:
            endpoints = [client_endpoint(args.talos_hostname, 50000)[0]]
        else:
            endpoints = [node] if args.node in args.talos_endpoint else args.talos_endpoint
    path = directory / f"talosconfig-{vpn_cache_key(args, node, endpoints, str(args.source_talosconfig), args.role, args.talos_source, args.talos_pki)}"
    if args.talos_source == "pki" and talosconfig_unexpired(path, directory):
        print(path)
        return
    fetch = {"rbac": rbac_talosconfig, "pki": pki_talosconfig}.get(args.talos_source, talosconfig)
    with tempfile.TemporaryDirectory(dir=directory) as temporary:
        config = fetch(args, Path(temporary), node, endpoints)
        config.replace(path)
    print(path)


def exec_credential(args):
    print(json.dumps({"apiVersion": "client.authentication.k8s.io/v1", "kind": "ExecCredential",
                      "status": vpn_credential(args)}))
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    parser.add_argument("--cluster",
                        help="Terraform cluster Name prefix (default: TF_VAR_cluster_name)")
    parser.add_argument("--profile", help="AWS profile (default: AWS environment)")
    parser.add_argument("--region", help="AWS region (default: AWS environment)")
    # NOTE: Generated kubeconfig exec arguments still pass these unused ports.
    parser.add_argument("--kube-port", type=int, help=argparse.SUPPRESS)
    parser.add_argument("--talos-port", type=int, help=argparse.SUPPRESS)
    parser.add_argument("--module", type=Path, default=Path.cwd(),
                        help="terragrunt caller directory for the outputs (default: current directory)")
    parser.add_argument("--source-kubeconfig", type=Path,
                        help="local kubeconfig to use instead of the terragrunt output")
    parser.add_argument("--source-talosconfig", type=Path,
                        help="local Talos credentials to use instead of the terragrunt output")
    parser.add_argument("--state-dir", type=Path,
                        help="credential cache (default: ${XDG_STATE_HOME:-~/.local/state}/talos-cluster-access/CLUSTER)")
    parser.add_argument("--exec-credential", action="store_true",
                        help="kubectl exec plugin: print an ExecCredential for the selected transport")
    parser.add_argument("--transport", choices=("vpn", "bootstrap_public"), default="vpn",
                        help="direct VPN or public bootstrap access (default: vpn)")
    parser.add_argument("--talos-config", action="store_true", help="print the path of a protected talosconfig")
    parser.add_argument("--role", choices=tuple(TALOS_ROLE_TTLS),
                        help="Talos role of the certificate for --talos-config (default: whichever role the PKI maps the IAM principal to, else os:operator)")
    parser.add_argument("--talos-source", choices=("rbac", "mint", "pki"),
                        help="where --talos-config gets the certificate: pki, a certificate signed by the Vault-compatible PKI "
                             "for the IAM principal (default when the cluster has talos_pki metadata), the RBAC-issued "
                             "Secret through the kubectl context named by --cluster (default for os:reader otherwise), "
                             "or a local mint (default for os:operator and os:admin otherwise; break-glass with PKI)")
    parser.add_argument("--talos-pki", help=argparse.SUPPRESS)
    parser.add_argument("--talos-endpoint", action="append", help="private controller IP; repeatable with --talos-config")
    parser.add_argument("--talos-hostname", help="stable API hostname for VPN --talos-config")
    parser.add_argument("--bootstrap-public-host", help="public load balancer hostname for --talos-config")
    parser.add_argument("--node", help="private Talos node IP for --talos-config")
    args = parser.parse_args()  # --help exits before credentials, AWS or tool discovery.
    if args.cluster is None:
        # Terragrunt v0.69.1 exports string inputs without JSON quotes.
        args.cluster = os.environ.get("TF_VAR_cluster_name")
    if not args.cluster or not args.cluster.strip():
        parser.error("Set --cluster or declare inputs.cluster_name (TF_VAR_cluster_name)")
    if args.cluster in (".", "..") or any(char in args.cluster for char in "/\\*?,"):
        parser.error("Cluster name must be a single name without path separators, AWS wildcards or commas")
    if not (args.exec_credential or args.talos_config):
        parser.error("direct access uses --exec-credential or --talos-config")
    if args.bootstrap_public_host and not (args.transport == "bootstrap_public" and args.talos_config):
        parser.error("--bootstrap-public-host requires --transport bootstrap_public --talos-config")
    if args.talos_hostname and not (args.transport == "vpn" and args.talos_config and is_dns_name(args.talos_hostname)
                                    and not is_ip(args.talos_hostname)):
        parser.error("--talos-hostname requires a DNS hostname and --transport vpn --talos-config")
    if args.talos_config:
        if args.exec_credential:
            parser.error("--talos-config excludes --exec-credential")
        if args.transport == "vpn" and (not args.talos_endpoint or not all(map(is_private_ip, args.talos_endpoint))):
            parser.error("--talos-config requires private controller IPs in --talos-endpoint")
        if args.transport == "bootstrap_public":
            try:
                validate_public_endpoint(args.bootstrap_public_host, args.node)
            except AccessError as exc:
                parser.error(str(exc))
        if args.node is not None and not is_private_ip(args.node):
            parser.error("--node must be a private IP")
    elif args.talos_endpoint or args.node or args.source_talosconfig or args.role or args.talos_source:
        parser.error("--talos-endpoint, --node, --role, --talos-source and --source-talosconfig "
                     "require --talos-config")
    if args.talos_config and args.talos_source is None:
        args.talos_source = "pki" if args.talos_pki else "rbac" if args.role == "os:reader" else "mint"
    args.role = args.role or ("auto" if args.talos_source == "pki" else "os:operator")
    if args.talos_source == "rbac" and args.role != "os:reader":
        parser.error("--talos-source rbac issues only os:reader; use --talos-source mint for other roles")
    if args.talos_source in ("rbac", "pki") and args.source_talosconfig:
        parser.error("--source-talosconfig requires --talos-source mint")
    if args.talos_config:
        binaries = ("talosctl",) + (("kubectl",) if args.talos_source == "rbac" else
                                    ("openssl", "aws") if args.talos_source == "pki" else
                                    ("terragrunt",) if args.source_talosconfig is None else ())
    else:
        binaries = ("kubectl", "openssl") + (("terragrunt",) if args.source_kubeconfig is None else ())
    for binary in binaries:
        if not shutil.which(binary):
            if args.exec_credential:
                print(f"cluster-access: required executable missing: {binary}", file=sys.stderr)
                return 1
            parser.error(f"Required executable missing: {binary}")
    os.umask(0o077)
    if args.state_dir is None:
        state_home = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
        args.state_dir = state_home / "talos-cluster-access" / args.cluster
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, interrupted)
    if args.talos_config:
        try:
            direct_talosconfig(args)
            return 0
        except (AccessError, OSError, ValueError, subprocess.TimeoutExpired) as exc:
            print(f"cluster-access: {exc if isinstance(exc, AccessError) else 'unable to generate direct talosconfig'}",
                  file=sys.stderr)
            return 1
    try:
        return exec_credential(args)
    except KeyError as exc:
        print(f"cluster-access: {exc.args[0]}", file=sys.stderr)
        return 1
    except (AccessError, OSError, ValueError, subprocess.TimeoutExpired) as exc:
        message = exc if isinstance(exc, AccessError) else "unable to obtain protected credentials"
        print(f"cluster-access: {message}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
