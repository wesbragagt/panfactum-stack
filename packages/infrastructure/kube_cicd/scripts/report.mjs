import { checkOutput, queuedOutput } from "./check-output.mjs";
import { setTimeout as delay } from "node:timers/promises";
import { readFileSync, writeFileSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import { repoToken, request } from "./github.mjs";
import { errorTail, extractBlock, parseChanges, renderPlan, upsertComment } from "./plan-comment.mjs";

const repo = process.env.GITHUB_REPOSITORY;

const [mode, ...args] = process.argv.slice(2);
// NOTE: only tf-plan templates set PLAN_KEY, so other reports never request pull_requests permission.
const planKey = process.env.PLAN_KEY;
const token = await repoToken(repo, { checks: "write", ...(planKey ? { pull_requests: "write" } : {}) });
// NOTE: the Checks API rejects output.text over 65535 characters.
const MAX_LOG_CHARS = 60000;

const complete = (id, conclusion, output) =>
  request(`/repos/${repo}/check-runs/${id}`, {
    token,
    method: "PATCH",
    body: { status: "completed", conclusion, output },
  });

async function kube(path) {
  const kubeToken = readFileSync("/var/run/secrets/kubernetes.io/serviceaccount/token", "utf8");
  const res = await fetch(`https://kubernetes.default.svc${path}`, { headers: { Authorization: `Bearer ${kubeToken}` } });
  if (!res.ok) throw new Error(`${path}: ${res.status}`);
  return res;
}

async function jobPod(job) {
  const { WORKFLOW_NAME: workflow, NAMESPACE: namespace } = process.env;
  const pods = await (await kube(`/api/v1/namespaces/${namespace}/pods?labelSelector=workflows.argoproj.io/workflow%3D${workflow}`)).json();
  const prefix = `${workflow}.${job}`;
  // A retried job runs as `<job>(0)`, `<job>(1)`; report the latest attempt.
  return pods.items
    .filter((p) => { const node = p.metadata.annotations?.["workflows.argoproj.io/node-name"]; return node === prefix || node?.startsWith(`${prefix}(`); })
    .sort((a, b) => (a.metadata.creationTimestamp ?? "").localeCompare(b.metadata.creationTimestamp ?? "")).pop();
}

async function rawJobLog(job) {
  const namespace = process.env.NAMESPACE;
  const pod = await jobPod(job);
  if (!pod) return undefined;
  const raw = await (await kube(`/api/v1/namespaces/${namespace}/pods/${pod.metadata.name}/log?container=main`)).text();
  // NOTE: Argo's emissary appends its own JSON status lines to the main container log.
  return raw.split("\n").filter((line) => !line.startsWith('{"argo":true')).join("\n").trim();
}

async function jobLog(job) {
  const log = await rawJobLog(job);
  if (log === undefined) return "No pod found for this job.";
  const tail = log.length > MAX_LOG_CHARS ? `[first ${log.length - MAX_LOG_CHARS} characters cut]\n${log.slice(-MAX_LOG_CHARS)}` : log;
  return `\`\`\`\n${tail.replaceAll("```", "'''")}\n\`\`\``;
}

if (mode === "register") {
  const { jobs, title, origin, details_url } = JSON.parse(process.env.CHECK_REGISTRATION);
  const checks = {};
  try {
    for (const job of jobs) {
      const run = await request(`/repos/${repo}/check-runs`, {
        method: "POST",
        token,
        body: { name: `${title} / ${job}`, head_sha: process.env.GITHUB_SHA, status: "queued", external_id: origin, details_url, output: queuedOutput(job, details_url) },
      });
      checks[job] = run.id;
    }
  } catch (error) {
    await Promise.allSettled(Object.values(checks).map((id) => complete(id, "failure", checkOutput("Registration failed", details_url, "Could not register all workflow checks.", undefined, "failure"))));
    throw error;
  }
  writeFileSync("/tmp/check-runs", JSON.stringify(checks));
  process.exit(0);
}

const { WORKFLOW_NAME: workflow, NAMESPACE: namespace } = process.env;
const workflowStatus = async () =>
  (await (await kube(`/apis/argoproj.io/v1alpha1/namespaces/${namespace}/workflows/${workflow}`)).json()).status;

function jobNode(status, job) {
  const nodes = status.nodes ?? (status.compressedNodes
    ? JSON.parse(gunzipSync(Buffer.from(status.compressedNodes, "base64")))
    : {});
  if (status.offloadNodeStatusVersion && !status.nodes && !status.compressedNodes) {
    throw new Error("Workflow node status is offloaded and unavailable from Kubernetes");
  }
  const found = Object.values(nodes).find(({ name }) => name === `${workflow}.${job}`);
  if (found?.type !== "Retry") return found;
  // NOTE: Argo keeps a Retry node Running until its hook pods finish, and this hook is one of them, so the hook reports
  // from the latest attempt. A pending attempt, or an errored one with retries left, counts as Running.
  const prefix = `${workflow}.${job}(`;
  const attempts = Object.values(nodes).filter(({ name }) => name.startsWith(prefix))
    .sort((a, b) => Number.parseInt(a.name.slice(prefix.length)) - Number.parseInt(b.name.slice(prefix.length)));
  const last = attempts.at(-1);
  if (!last) return found;
  const retrying = last.phase === "Error" && attempts.length <= Number(process.env.JOB_RETRY_LIMIT ?? 0);
  return retrying || ["Pending", "Running"].includes(last.phase) ? { ...last, phase: "Running" } : last;
}

// NOTE: a stale run must not overwrite the comment of a newer push, so only pull requests whose head is this commit are updated.
async function commentPlan(id, body) {
  const { pull_requests: pulls = [] } = await request(`/repos/${repo}/check-runs/${id}`, { token });
  for (const pull of pulls.filter(({ head }) => head?.sha === process.env.GITHUB_SHA)) {
    const url = await upsertComment({ repo, token, number: pull.number, key: planKey, appId: process.env.GITHUB_APP_ID, body });
    console.log(`Plan comment: ${url}`);
  }
}

const status = await workflowStatus();
const output = status.outputs?.parameters?.find(({ name }) => name === "check-runs");
const checkRuns = JSON.parse(process.env.DEFERRED_CHECKS ? output?.value || "{}" : process.env.CHECK_RUNS || "{}");
const jobs = mode === "finish" ? Object.entries(checkRuns) : [[args[0], checkRuns[args[0]]]];

for (const [job, id] of jobs) {
  // NOTE: tf-plan templates take the check run ID as a Workflow argument, so it must not add a path to the API URL.
  if (!/^[0-9]+$/.test(String(id ?? ""))) continue;
  let node = jobNode(status, job);
  if (mode === "finish" || mode === "running") {
    const run = await request(`/repos/${repo}/check-runs/${id}`, { token });
    if (run.status === "completed") continue;
    if (mode === "running" && node?.phase === "Running") {
      // NOTE: the same hook writes both transitions so a delayed PATCH cannot reopen a finished check.
      if (run.status === "queued") {
        await request(`/repos/${repo}/check-runs/${id}`, {
          token, method: "PATCH", body: { status: "in_progress", started_at: node.startedAt ?? new Date().toISOString(),
            output: checkOutput(`${job} running`, process.env.DETAILS_URL, "Argo is running this job.") },
        });
      }
      while (node?.phase === "Running") {
        await delay(1000);
        node = jobNode(await workflowStatus(), job);
      }
    }
  }
  let conclusion = mode === "job" ? args[1] : "skipped";
  if (node?.phase === "Succeeded") conclusion = "success";
  if (["Failed", "Error"].includes(node?.phase)) {
    conclusion = /^(workflow shutdown with strategy:\s*|Stopped with strategy '\s*)(Stop|Terminate)\b/i.test(node.message ?? "")
      ? "cancelled" : "failure";
  }
  const result = { success: "passed", failure: "failed", cancelled: "cancelled", skipped: "skipped" }[conclusion];
  const title = `${job} ${result}`;
  const lines = [`Commit \`${process.env.GITHUB_SHA.slice(0, 7)}\`.`];
  const exitCode = node?.message?.match(/^main: Error \(exit code (\d+)\)$/);
  if (exitCode) lines.push(`Job container exited with code \`${exitCode[1]}\`.`);
  else if (node?.message) lines.push(node.message.slice(0, 3000).split(/\r?\n/).map(line => "    " + line).join("\n"));
  // NOTE: only tf-plan templates declare a summary output; job templates from workflow files declare no outputs.
  const summary = node?.outputs?.parameters?.find(({ name }) => name === "summary")?.value;
  if (summary) lines.push(`**${summary.slice(0, 300).replace(/[\r\n`*]/g, " ")}**`);
  if (planKey && job === "plan" && ["success", "failure"].includes(conclusion)) {
    const planned = await rawJobLog(job).catch(() => undefined);
    const markdown = renderPlan({
      key: planKey, sha: process.env.GITHUB_SHA, detailsUrl: process.env.DETAILS_URL, summary,
      dir: process.env.PLAN_DIR, localSource: process.env.LOCAL_SOURCE === "true", plan: planned && extractBlock(planned, "plan"),
      changes: planned && parseChanges(extractBlock(planned, "changes") ?? ""),
      durationMs: node?.startedAt && node.finishedAt ? Date.parse(node.finishedAt) - Date.parse(node.startedAt) : undefined, error: conclusion === "failure" ? errorTail(planned ?? node?.message ?? "") : undefined,
    });
    // NOTE: a comment failure must not leave the check open, so it only logs.
    await commentPlan(id, markdown).catch((error) => console.log(`Could not post the plan comment: ${error.message}`));
    await complete(id, conclusion, checkOutput(title, process.env.DETAILS_URL, lines.join("\n\n"), markdown, conclusion));
    console.log(`${job}: ${conclusion}`);
    continue;
  }
  const log = conclusion === "skipped" ? undefined :
    await jobLog(job).catch((error) => `Could not read the job log: ${error.message}`);
  await complete(id, conclusion, checkOutput(title, process.env.DETAILS_URL, lines.join("\n\n"), log, conclusion));
  console.log(`${job}: ${conclusion}`);
}
