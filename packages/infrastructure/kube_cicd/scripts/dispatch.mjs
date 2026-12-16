import { checkOutput, queuedOutput } from "./check-output.mjs";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { repoToken, request } from "./github.mjs";
import { affectedDeploys, githubReader } from "./select.mjs";

const env = process.env;
const repo = env.REPO;
const sha = env.HEAD_SHA;
// NOTE: exit code 64 tells the template (checks.tf) not to retry; a run without a valid delivery would otherwise create a second set of Workflows.
const retryable = /^[0-9a-f-]{36}$/i.test(env.DELIVERY ?? "");
const failExit = retryable ? 1 : 64;
const token = await repoToken(repo, { contents: "read", checks: "write", pull_requests: "read" }).catch((error) => {
  console.error(error);
  process.exit(failExit);
});
const gh = (path, options = {}) => request(path, { token, ...options });
const plans = JSON.parse(env.PR_PLANS);

async function workflowRequest(path, { method = "GET", body } = {}) {
  const kubeToken = readFileSync("/var/run/secrets/kubernetes.io/serviceaccount/token", "utf8").trim();
  return fetch(`https://kubernetes.default.svc/apis/argoproj.io/v1alpha1/namespaces/${env.NAMESPACE}/workflows${path}`, {
    method,
    headers: { Authorization: `Bearer ${kubeToken}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
}

try {
  if (env.DELIVERY && !retryable) throw new Error("The delivery ID is not a UUID");
  if (repo?.toLowerCase() !== plans.repository.toLowerCase()) throw new Error(`${repo} is not ${plans.repository}`);
  if (!/^[0-9a-f]{40}$/.test(sha ?? "") || !/^[1-9][0-9]*$/.test(env.PR_NUMBER ?? "")) throw new Error("A pull request number and a full head SHA are required");

  const files = [];
  for (let page = 1; ; page++) {
    const listed = await gh(`/repos/${repo}/pulls/${env.PR_NUMBER}/files?per_page=100&page=${page}`);
    files.push(...listed.flatMap((f) => [f.filename, ...(f.previous_filename ? [f.previous_filename] : [])]));
    if (listed.length < 100) break;
  }
  const { read, list } = githubReader(repo, sha, token);
  const affected = await affectedDeploys({ deploys: plans.deploys, files, stackPath: plans.stack_path, read, list });
  if (!affected.length) console.log(`PR ${env.PR_NUMBER} at ${sha} affects no deploy; nothing to plan`);

  for (const [key, localSource] of affected) {
    // NOTE: names derive from the delivery, so a redelivery or a retry finds the Workflow it already created.
    const suffix = retryable ? createHash("sha256").update(env.DELIVERY.toLowerCase() + key).digest("hex").slice(0, 12) : randomBytes(6).toString("hex");
    const name = `tf-plan-${key}-${sha.slice(0, 7)}-${suffix}`;
    const existing = await workflowRequest(`/${name}`);
    if (existing.ok) {
      console.log(`${key}: already dispatched as ${name}`);
      continue;
    }
    if (existing.status !== 404) throw new Error(`Workflow lookup failed: HTTP ${existing.status}`);
    const detailsUrl = `${env.ARGO_URL}/workflows/${env.NAMESPACE}/${name}`;
    const run = await gh(`/repos/${repo}/check-runs`, {
      method: "POST",
      body: { name: `terraform / ${key}`, head_sha: sha, status: "queued", details_url: detailsUrl, output: queuedOutput(key, detailsUrl) },
    });
    // NOTE: the plan Workflow is only a WorkflowTemplate reference, the one shape the workflow-identities policy admits from cicd-dispatch.
    const workflow = {
      apiVersion: "argoproj.io/v1alpha1",
      kind: "Workflow",
      metadata: { name, namespace: env.NAMESPACE, labels: { "cicd.homelab/sha": sha, "cicd.homelab/pr": env.PR_NUMBER } },
      spec: {
        workflowTemplateRef: { name: `tf-plan-${key}` },
        arguments: { parameters: [
          { name: "git_sha", value: sha }, { name: "check_run_id", value: String(run.id) }, { name: "local_source", value: String(localSource) },
        ] },
      },
    };
    try {
      const response = await workflowRequest("", { method: "POST", body: workflow });
      if (!(response.ok || (response.status === 409 && retryable))) throw new Error(`Submit ${name}: HTTP ${response.status}`);
      console.log(`${key}: ${response.ok ? "submitted" : "already dispatched as"} ${name}`);
    } catch (error) {
      await gh(`/repos/${repo}/check-runs/${run.id}`, {
        method: "PATCH",
        body: { status: "completed", conclusion: "failure", output: checkOutput("Submit failed", detailsUrl, String(error.message).slice(0, 1000).split(/\r?\n/).map((line) => "    " + line).join("\n"), undefined, "failure") },
      });
      throw error;
    }
  }
} catch (error) {
  console.error(error);
  // NOTE: only the last attempt posts the check, so retries leave at most one failure check per SHA.
  const last = !retryable || !env.DISPATCH_ATTEMPT || Number(env.DISPATCH_ATTEMPT) >= Number(env.DISPATCH_RETRY_LIMIT);
  if (last && /^[0-9a-f]{40}$/.test(sha ?? "")) {
    const detail = String(error.message).replaceAll(token, "***").slice(0, 1000);
    await gh(`/repos/${repo}/check-runs`, {
      method: "POST",
      body: {
        head_sha: sha,
        name: "argo / dispatch",
        status: "completed",
        conclusion: "failure",
        output: { title: "❌ Dispatch failed", summary: detail.split(/\r?\n/).map((line) => "    " + line).join("\n") },
      },
    }).catch((postError) => console.error(`Posting the dispatch failure check failed: ${postError.message}`));
  }
  process.exit(failExit);
}
