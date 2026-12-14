import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { setTimeout } from "node:timers/promises";
import { repoToken } from "./github.mjs";

const env = process.env;
const namespace = env.DOCKER_NAMESPACE;
const jobName = `ci-${createHash("sha256").update(env.WORKFLOW_NAME + "/" + env.JOB_NAME).digest("hex").slice(0, 24)}`;
const jobs = `/apis/batch/v1/namespaces/${namespace}/jobs`;
const pods = `/api/v1/namespaces/${namespace}/pods`;
const socket = "unix:///run/docker/docker.sock";
const token = readFileSync("/var/run/secrets/kubernetes.io/serviceaccount/token", "utf8").trim();

async function kube(path, body) {
  return fetch(`https://kubernetes.default.svc${path}`, {
    method: body ? "POST" : "GET",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(20000),
  });
}

async function sourceURL() {
  const repo = env.GITHUB_REPOSITORY;
  const sha = env.GITHUB_SHA;
  if (!/^[\w.-]+\/[\w.-]+$/.test(repo) || !/^[a-f0-9]{40}$/.test(sha)) {
    throw new Error("Invalid checkout repository or commit");
  }
  const readToken = await repoToken(repo, { contents: "read" });
  const response = await fetch(`https://api.github.com/repos/${repo}/tarball/${sha}`, {
    headers: { Authorization: `Bearer ${readToken}` },
    redirect: "manual",
    signal: AbortSignal.timeout(20000),
  });
  const location = response.headers.get("location");
  if (response.status !== 302 || !location || new URL(location).origin !== "https://codeload.github.com") {
    throw new Error(`GitHub did not return a signed source archive (HTTP ${response.status})`);
  }
  return location;
}

const unprivileged = {
  allowPrivilegeEscalation: false,
  capabilities: { drop: ["ALL"] },
};
const workspace = { name: "workspace", mountPath: "/workspace" };
const run = { name: "socket", mountPath: "/run/docker" };
const value = (name, value) => ({ name, value });

function render(source) {
  const input = JSON.parse(env.JOB_SPEC);
  return {
    apiVersion: "batch/v1",
    kind: "Job",
    metadata: { name: jobName, namespace },
    spec: {
      activeDeadlineSeconds: 600,
      backoffLimit: 0,
      ttlSecondsAfterFinished: 600,
      template: {
        metadata: {
          annotations: { "linkerd.io/inject": "disabled", "karpenter.sh/do-not-disrupt": "true" },
        },
        spec: {
          runtimeClassName: "kata",
          restartPolicy: "Never",
          serviceAccountName: "docker-job",
          automountServiceAccountToken: false,
          nodeSelector: { "kubernetes.io/arch": "amd64", "karpenter.sh/nodepool": "kata-cicd" },
          tolerations: [{ key: "workflow", value: "true", effect: "NoSchedule", operator: "Equal" }],
          securityContext: { seccompProfile: { type: "RuntimeDefault" } },
          volumes: [
            { name: "workspace", emptyDir: { sizeLimit: "2Gi" } },
            // NOTE: Kata needs guest-local storage to share a Unix socket between containers.
            { name: "socket", emptyDir: { medium: "Memory", sizeLimit: "16Mi" } },
            { name: "storage", emptyDir: { medium: "Memory", sizeLimit: "2Gi" } },
          ],
          initContainers: [
            {
              name: "checkout",
              image: env.DOCKER_CLI_IMAGE,
              command: ["sh", "-ec", 'wget -q -O /tmp/source.tar.gz "$SOURCE_URL" || { echo "Source archive download failed" >&2; exit 1; }; tar -xzf /tmp/source.tar.gz --strip-components=1 -C /workspace'],
              env: [value("SOURCE_URL", source)],
              volumeMounts: [workspace],
              securityContext: unprivileged,
              resources: { requests: { cpu: "50m", memory: "128Mi" }, limits: { memory: "256Mi" } },
            },
            {
              name: "dockerd",
              image: env.DOCKER_DAEMON_IMAGE,
              restartPolicy: "Always",
              command: ["dockerd"],
              args: ["--host", socket, "--storage-driver=overlay2"],
              startupProbe: {
                exec: { command: ["docker", "--host", socket, "info"] },
                periodSeconds: 2,
                timeoutSeconds: 2,
                failureThreshold: 30,
              },
              volumeMounts: [workspace, run, { name: "storage", mountPath: "/var/lib/docker" }],
              securityContext: { privileged: true },
              resources: { requests: { cpu: "200m", memory: "3Gi" }, limits: { memory: "3Gi" } },
            },
          ],
          containers: [{
            name: "main",
            image: env.DOCKER_CLI_IMAGE,
            command: ["sh", "-ec", input.command],
            workingDir: "/workspace",
            env: [
              ...input.env,
              value("DOCKER_HOST", socket),
            ],
            volumeMounts: [workspace, run],
            resources: input.resources,
            securityContext: unprivileged,
          }],
        },
      },
    },
  };
}

async function printLogs() {
  const response = await kube(`${pods}?labelSelector=batch.kubernetes.io%2Fjob-name%3D${jobName}`);
  if (!response.ok) throw new Error(`Could not list Docker job pods (HTTP ${response.status})`);
  const { items } = await response.json();
  for (const pod of items) {
    let mainStarted = false;
    for (const container of ["main", "dockerd", "checkout"]) {
      if (mainStarted) break;
      const log = await kube(`${pods}/${pod.metadata.name}/log?container=${container}&tailLines=1000`);
      if (!log.ok) continue;
      const body = (await log.text()).trimEnd();
      if (body) console.log(body);
      mainStarted = container === "main";
    }
  }
}

async function runJob() {
  const existing = await kube(`${jobs}/${jobName}`);
  if (existing.status === 404) {
    const response = await kube(jobs, render(await sourceURL()));
    if (!response.ok && response.status !== 409) {
      const failure = await response.json().catch(() => null);
      const reason = failure?.reason ?? "unknown";
      throw new Error(`Docker job creation failed (HTTP ${response.status}, ${reason})`);
    }
  } else if (!existing.ok) {
    throw new Error(`Could not check for Docker job (HTTP ${existing.status})`);
  }

  console.log(`Watching Docker job ${namespace}/${jobName}`);
  for (let attempt = 0; attempt < 160; attempt++) {
    const response = await kube(`${jobs}/${jobName}`);
    if (!response.ok) throw new Error(`Could not check Docker job (HTTP ${response.status})`);
    const { status } = await response.json();
    const result = status?.conditions?.find(({ type, status }) => ["Complete", "Failed"].includes(type) && status === "True");
    if (result) {
      await printLogs();
      if (result.type === "Failed") throw new Error(`Docker job failed: ${result.reason}`);
      return;
    }
    await setTimeout(4000);
  }
  await printLogs();
  throw new Error("Timed out waiting for Docker job");
}

try {
  await runJob();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
