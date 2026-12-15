import { checkOutput } from "./check-output.mjs";
import { createHash } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";
import { closeSync, createReadStream, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { repoToken, request } from "./github.mjs";
import { resolveBuildPaths } from "./workflow-contract.mjs";
import { buildKubeconfig } from "./build-kubeconfig.mjs";

const env = process.env;
const build = { ...JSON.parse(env.BUILD_REQUEST), sha: env.GIT_SHA, tag: env.GIT_SHA };
const config = JSON.parse(env.BUILD_CONFIG);
const scratch = mkdtempSync(join(tmpdir(), "build-"));
const pods = [];
let child;
let checkRun;

function run(command, args, options = {}) {
  return new Promise((resolve, reject) => {
    child = spawn(command, args, { stdio: "inherit", ...options });
    child.once("error", reject);
    child.once("exit", (code) => {
      child = null;
      if (code === 0) resolve();
      else reject(new Error(`${command} failed (${code ?? "signal"})`));
    });
  });
}

const kubeArgs = ["--kubeconfig", buildKubeconfig(scratch), "--namespace", config.namespace];
const kube = (args, options) => run("kubectl", [...kubeArgs, ...args], {
  // NOTE: The cluster reset a WebSocket stream mid-upload without a failing kubectl exit status.
  env: { ...env, KUBECTL_REMOTE_COMMAND_WEBSOCKETS: "false" },
  ...options,
});
const value = (name, value) => ({ name, value });
const mount = { name: "scripts", mountPath: "/scripts", readOnly: true };

async function start(kind, { account, token }) {
  const attempt = createHash("sha256").update(env.WORKFLOW_NAME).digest("hex").slice(0, 32);
  const name = `image-${attempt}-${kind}`;
  const pod = {
    apiVersion: "v1",
    kind: "Pod",
    metadata: { name, annotations: { "linkerd.io/inject": "disabled", "karpenter.sh/do-not-disrupt": "true" } },
    spec: {
      serviceAccountName: account,
      automountServiceAccountToken: token,
      restartPolicy: "Never",
      activeDeadlineSeconds: 2700,
      runtimeClassName: "kata",
      nodeSelector: { "kubernetes.io/arch": "amd64", "karpenter.sh/nodepool": "kata-cicd" },
      tolerations: [{ key: "workflow", operator: "Equal", value: "true", effect: "NoSchedule" }],
      securityContext: { seccompProfile: { type: "RuntimeDefault" } },
      volumes: [{ name: "scripts", configMap: { name: config.scripts } }],
      containers: [{
        name: "main",
        image: config.image,
        // NOTE: the devShell image has no /tmp or /var/tmp, which skopeo uses for archives, and no containers policy.json,
        // which skopeo requires. The policy accepts any image because the pod only copies the archive it built itself.
        command: ["sh", "-ec", `mkdir -p -m 1777 /tmp /var/tmp /etc/containers && printf '%s' '{"default":[{"type":"insecureAcceptAnything"}]}' > /etc/containers/policy.json && touch /tmp/ready && exec sleep 2700`],
        env: [
          value("PATH", env.PATH),
          value("HOME", "/tmp"),
          value("TMPDIR", "/tmp"),
          value("AWS_EC2_METADATA_DISABLED", "true"),
          value("BUILDKIT_NAMESPACE", config.builder.namespace),
          value("BUILDKIT_STATEFULSET", config.builder.statefulset),
        ],
        readinessProbe: { exec: { command: ["test", "-f", "/tmp/ready"] }, periodSeconds: 2 },
        volumeMounts: [mount],
        securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } },
        resources: { requests: { cpu: "100m", memory: "256Mi" }, limits: { memory: "512Mi" } },
      }],
    },
  };
  const input = join(scratch, `${kind}.json`);
  writeFileSync(input, JSON.stringify(pod));
  // NOTE: a retried coordinator reuses these deterministic names, so a pod left by the evicted attempt must go first.
  await kube(["delete", "pod", name, "--ignore-not-found", "--wait=true", "--timeout=120s"]);
  await kube(["create", "-f", input]);
  pods.push(name);
  try {
    await kube(["wait", "--for=condition=Ready", `pod/${name}`, "--timeout=300s"]);
  } catch (error) {
    await kube(["logs", name, "--tail=40"]).catch(() => {});
    throw error;
  }
  return name;
}

async function checkout() {
  const path = join(scratch, "git");
  const token = await repoToken(build.repo, { contents: "read" });
  const git = (args, options) => run("git", ["-C", path, ...args], options);
  mkdirSync(path);
  try {
    await run("sh", ["/scripts/on-main.sh", `https://github.com/${build.repo}.git`, build.sha], {
      env: { PATH: env.PATH, HOME: scratch, GIT_PASSWORD: token },
    });
    checkRun = await report("POST", { status: "in_progress", output: checkOutput(`${build.name} publishing`, env.DETAILS_URL, `Publishing \`${build.repository}:${build.tag}\`.`) })
      .catch((error) => console.error(`Creating the check run failed: ${error.message}`));
    await git(["init", "--quiet"]);
    await git(["-c", "credential.helper=", "-c", 'credential.helper=!f() { printf "username=x-access-token\\npassword=%s\\n" "$CHECKOUT_TOKEN"; }; f',
      "fetch", "--quiet", "--depth=1", "--no-tags", `https://github.com/${build.repo}.git`, build.sha], {
      env: { PATH: env.PATH, HOME: scratch, GIT_TERMINAL_PROMPT: "0", CHECKOUT_TOKEN: token },
    });
  } finally {
    await request("/installation/token", { method: "DELETE", token }).catch(() => {});
  }
  await git(["checkout", "--quiet", "--detach", "FETCH_HEAD"]);
  const head = spawnSync("git", ["-C", path, "rev-parse", "HEAD"], { encoding: "utf8" });
  if (head.status || head.stdout.trim() !== build.sha) throw new Error("Checkout HEAD does not match push SHA");
  resolveBuildPaths(path, build);
  await git(["archive", "--format=tar", `--output=${join(scratch, "source.tar")}`, build.sha]);
  console.log(`Verified source ${build.repo}@${build.sha}`);
}

// NOTE: the check run on the pushed commit is the only GitHub view of a trusted build; each call mints its own token
// because a build can outlive the one-hour installation token.
async function report(method, body) {
  const token = await repoToken(build.repo, { checks: "write" });
  return request(`/repos/${build.repo}/check-runs${method === "PATCH" ? "/" + checkRun.id : ""}`, {
    token, method, body: { name: `trusted-build / ${build.name}`, head_sha: build.sha, details_url: env.DETAILS_URL, ...body },
  });
}

async function finish(conclusion, message) {
  if (!checkRun) return;
  const title = `${build.name} ${{ success: "published", failure: "failed", cancelled: "cancelled" }[conclusion]}`;
  await report("PATCH", { status: "completed", conclusion, output: checkOutput(title, env.DETAILS_URL, message, undefined, conclusion) })
    .catch((error) => console.error(`Reporting the check run failed: ${error.message}`));
}

async function transfer(pod, command, file, direction) {
  const input = direction === "in";
  const fd = openSync(file, input ? "r" : "w", 0o600);
  try {
    await kube(["exec", ...(input ? ["-i"] : []), pod, "--", ...command], {
      stdio: input ? [fd, "inherit", "inherit"] : ["ignore", fd, "inherit"],
    });
  } finally {
    closeSync(fd);
  }
}

async function sha256(file) {
  const hash = createHash("sha256");
  for await (const chunk of createReadStream(file)) hash.update(chunk);
  return hash.digest("hex");
}

async function upload(pod, file, path) {
  const digest = await sha256(file);
  const receive = 'umask 077; cat > "$1"; printf "%s  %s\\n" "$2" "$1" | sha256sum -c - >&2';
  await transfer(pod, ["sh", "-ec", receive, "--", path, digest], file, "in");
  await kube(["exec", pod, "--", "sh", "-ec", 'printf "%s  %s\\n" "$2" "$1" | sha256sum -c -', "--", path, digest]);
}

function cleanup() {
  if (pods.length) spawnSync("kubectl", [...kubeArgs, "--request-timeout=10s", "delete", "pods", ...pods, "--wait=false"], { stdio: "inherit" });
  rmSync(scratch, { recursive: true, force: true });
}

for (const signal of ["SIGTERM", "SIGINT"]) process.on(signal, async () => {
  child?.kill(signal);
  cleanup();
  await finish("cancelled", `Stopped by ${signal}.`);
  process.exit(1);
});

try {
  await checkout();
  const builder = await start("builder", { account: config.client, token: true });
  await upload(builder, join(scratch, "source.tar"), "/tmp/source.tar");
  // NOTE: Node.js exists only in the devShell's Nix store, at a hash that changes with the image digest.
  await kube(["exec", builder, "--", "sh", "-ec", 'for node in /nix/store/*-nodejs-22.22.0/bin/node; do exec "$node" "$@"; done', "--",
    "/scripts/build-source.mjs", JSON.stringify(build)]);
  const archive = join(scratch, "image.oci");
  const checksum = join(scratch, "image.sha256");
  await transfer(builder, ["sha256sum", "/tmp/image.oci"], checksum, "out");
  await transfer(builder, ["cat", "/tmp/image.oci"], archive, "out");
  if (readFileSync(checksum, "utf8").split(" ")[0] !== await sha256(archive)) {
    throw new Error("OCI archive changed during transfer");
  }
  await kube(["delete", "pod", builder, "--wait=false"]);
  pods.splice(pods.indexOf(builder), 1);
  const publisher = await start("publisher", { account: config.publisher, token: false });
  await upload(publisher, archive, "/tmp/input.oci");
  await kube(["exec", publisher, "--", "sh", "-ec",
    'exec sh /scripts/reconcile-image.sh "$@" < /tmp/input.oci', "--",
    build.repository, build.tag, build.platforms.join(","), config.role]);
  await finish("success", `Published \`${build.repository}:${build.tag}\`.`);
} catch (error) {
  await finish("failure", String(error.message).slice(0, 1000).split(/\r?\n/).map((line) => "    " + line).join("\n"));
  throw error;
} finally {
  cleanup();
}
