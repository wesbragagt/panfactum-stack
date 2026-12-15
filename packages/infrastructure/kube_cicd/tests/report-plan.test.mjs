import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";

async function mock() {
  const { generateKeyPairSync } = await import("node:crypto");
  const fs = (await import("node:fs")).default;
  const { syncBuiltinESMExports } = await import("node:module");
  const read = fs.readFileSync;
  fs.readFileSync = (path, ...args) => path === "/var/run/secrets/kubernetes.io/serviceaccount/token" ? "fake-kube-token" : read(path, ...args);
  syncBuiltinESMExports();
  process.env.GITHUB_APP_PRIVATE_KEY = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ format: "pem", type: "pkcs8" });
  const log = process.env.PLAN_LOG.replaceAll("\\n", "\n");
  globalThis.fetch = async (url, options = {}) => {
    const path = new URL(url).pathname;
    const out = (kind, value) => console.log(`${kind} ${JSON.stringify(value)}`);
    if (path.endsWith("/access_tokens")) { out("TOKEN", JSON.parse(options.body).permissions); return Response.json({ token: "fake-token" }); }
    if (path.endsWith("/workflows/wf")) return Response.json({ status: { nodes: { plan: { name: "wf.plan", phase: process.env.PLAN_PHASE,
      startedAt: "2026-01-01T00:00:00Z", finishedAt: "2026-01-01T00:00:12Z",
      outputs: { parameters: [{ name: "summary", value: "Plan: 1 to add, 0 to change, 0 to destroy." }] } } } } });
    if (path.endsWith("/pods")) return Response.json({ items: [{ metadata: { name: "p", annotations: { "workflows.argoproj.io/node-name": "wf.plan" } } }] });
    if (path.endsWith("/log")) return new Response(log);
    if (path === "/repos/owner/repo/check-runs/5") {
      if (options.method === "PATCH") { out("CHECK", JSON.parse(options.body)); return Response.json({}); }
      return Response.json({ status: "in_progress", pull_requests: [{ number: 39, head: { sha: "a".repeat(40) } }, { number: 40, head: { sha: "b".repeat(40) } }] });
    }
    if (path === "/repos/owner/repo/issues/39/comments") {
      if (options.method === "POST") { out("POST", JSON.parse(options.body).body); return Response.json({ html_url: "https://github.com/owner/repo/pull/39#c" }); }
      return Response.json([]);
    }
    throw new Error("Unexpected API request " + options.method + " " + path);
  };
  process.argv = ["node", "report.mjs", "finish", "Succeeded"];
  await import(process.env.REPORT_URL);
}

function report(phase, log, env = {}) {
  const result = spawnSync(process.execPath, ["--input-type=module", "-e", `await (${mock.toString()})();`], {
    encoding: "utf8",
    env: { ...process.env, REPORT_URL: new URL("../scripts/report.mjs", import.meta.url).href, PLAN_PHASE: phase, PLAN_LOG: log.replaceAll("\n", "\\n"),
      WORKFLOW_NAME: "wf", NAMESPACE: "cicd", DETAILS_URL: "https://argo.example/wf", GITHUB_REPOSITORY: "owner/repo", GITHUB_SHA: "a".repeat(40),
      GITHUB_APP_ID: "7", CHECK_RUNS: JSON.stringify({ plan: 5 }), PLAN_KEY: "aws-ecr-repos", PLAN_DIR: "homelab / us-east-2 / aws_ecr_repos", ...env },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(result.stdout, /fake-token|PRIVATE KEY/);
  assert.doesNotMatch(result.stdout, /Could not post/);
  const lines = result.stdout.split("\n").map((line) => line.match(/^(TOKEN|CHECK|POST) (.*)$/)).filter(Boolean);
  return lines.map(([, kind, value]) => [kind, JSON.parse(value)]);
}

const block = (name, text) => `===== cicd ${name} begin =====\n${text}\n===== cicd ${name} end =====`;

test("a plan posts one comment on the pull request whose head is the commit, and the check holds the same Markdown", () => {
  const log = ["noise", block("plan", '  + "a" = 1'), block("changes", JSON.stringify({ version: "1.9.1", changes: [{ address: "aws_a.one", actions: ["create"] }] }))].join("\n");
  const events = report("Succeeded", log);
  assert.deepEqual(events[0], ["TOKEN", { checks: "write", pull_requests: "write" }]);
  const posts = events.filter(([kind]) => kind === "POST");
  assert.equal(posts.length, 1);
  const check = events.find(([kind]) => kind === "CHECK")[1];
  assert.equal(check.conclusion, "success");
  assert.equal(check.output.text, posts[0][1]);
  assert.match(posts[0][1], /^<!-- cicd-plan:aws-ecr-repos -->/);
  assert.match(posts[0][1], /Duration 12s/);
  assert.match(posts[0][1], /\+ aws_a\.one {3}create/);
  assert.doesNotMatch(posts[0][1], /noise/);
});

test("a failed plan posts its error tail", () => {
  const events = report("Failed", "15:57:27.186 STDERR tofu: Error: boom");
  assert.match(events.find(([kind]) => kind === "POST")[1], /\*\*Plan failed\*\*[\s\S]*Error: boom/);
  assert.equal(events.find(([kind]) => kind === "CHECK")[1].conclusion, "failure");
});

test("reports without PLAN_KEY never request pull_requests permission", () => {
  const events = report("Succeeded", "ok", { PLAN_KEY: "" });
  assert.deepEqual(events[0], ["TOKEN", { checks: "write" }]);
  assert.equal(events.filter(([kind]) => kind === "POST").length, 0);
});
