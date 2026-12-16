import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { test } from "node:test";

const sha = "a".repeat(40);
const delivery = "11111111-1111-4111-8111-111111111111";

async function mock() {
  const { generateKeyPairSync } = await import("node:crypto");
  const fs = (await import("node:fs")).default;
  const { syncBuiltinESMExports } = await import("node:module");
  const originalRead = fs.readFileSync;
  fs.readFileSync = (path, ...args) => path === "/var/run/secrets/kubernetes.io/serviceaccount/token" ?
    "fake-kube-token" : originalRead(path, ...args);
  syncBuiltinESMExports();
  process.env.GITHUB_APP_PRIVATE_KEY = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ format: "pem", type: "pkcs8" });
  const scenario = process.env.SCENARIO;
  globalThis.fetch = async (url, options = {}) => {
    const path = decodeURIComponent(new URL(url).pathname);
    if (path.endsWith("/access_tokens")) return Response.json({ token: "fake-installation-token" });
    if (path.endsWith("/pulls/7/files")) {
      if (scenario.startsWith("fail")) throw new Error("boom fake-installation-token");
      return Response.json((scenario === "unrelated" ? ["README.md"] : ["environments/homelab/us-east-2/aws_ecr_repos/terragrunt.hcl"]).map((filename) => ({ filename })));
    }
    if (path.includes("/contents/")) return new Response(null, { status: 404 });
    if (path.endsWith("/check-runs")) {
      process.stdout.write("CHECK " + options.body + "\n");
      return Response.json({ id: 456 });
    }
    if (path.includes("/apis/argoproj.io/")) {
      if (options.method === "GET") return new Response(null, { status: scenario === "duplicate" ? 200 : 404 });
      process.stdout.write("WORKFLOW " + options.body + "\n");
      return new Response(null, { status: 201 });
    }
    throw new Error("Unexpected API request " + path);
  };
  await import(process.env.DISPATCH_URL);
}

function dispatch(scenario) {
  const result = spawnSync(process.execPath, ["--input-type=module", "-e", `await (${mock.toString()})();`], {
    encoding: "utf8",
    env: {
      ...process.env,
      SCENARIO: scenario, HEAD_SHA: sha, REPO: "owner/repo", PR_NUMBER: "7", GITHUB_APP_ID: "1",
      DISPATCH_URL: new URL("../scripts/dispatch.mjs", import.meta.url).href,
      DELIVERY: scenario === "fail-nodelivery" ? "" : scenario === "fail-baddelivery" ? "' + '" : delivery,
      DISPATCH_ATTEMPT: { "fail-first": "0", "fail-middle": "1", "fail-last": "2", "fail-nodelivery": "0" }[scenario] ?? "", DISPATCH_RETRY_LIMIT: "2",
      ARGO_URL: "https://argo.example", NAMESPACE: "cicd",
      PR_PLANS: JSON.stringify({ repository: "Owner/Repo", stack_path: "forks/panfactum", deploys: {
        "aws-ecr-repos": { dir: "environments/homelab/us-east-2/aws_ecr_repos", paths: [] },
        "aws-vpc": { dir: "environments/homelab/us-east-2/aws_vpc", paths: [] },
      } }),
    },
  });
  if (scenario.startsWith("fail")) {
    assert.equal(result.status, scenario.endsWith("delivery") ? 64 : 1);
    return result.stdout;
  }
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(result.stdout, /fake-kube-token|fake-installation-token|BEGIN PRIVATE KEY/);
  return result.stdout;
}

const lines = (output, kind) => output.split("\n").filter((line) => line.startsWith(`${kind} `)).map((line) => JSON.parse(line.slice(kind.length + 1)));

test("an affected deploy gets a terraform check and a tf-plan Workflow named from the delivery", () => {
  const out = dispatch("pr");
  const [check, ...otherChecks] = lines(out, "CHECK");
  const [workflow, ...otherWorkflows] = lines(out, "WORKFLOW");
  assert.equal(otherChecks.length + otherWorkflows.length, 0);
  const name = `tf-plan-aws-ecr-repos-${sha.slice(0, 7)}-${createHash("sha256").update(delivery + "aws-ecr-repos").digest("hex").slice(0, 12)}`;
  assert.equal(check.name, "terraform / aws-ecr-repos");
  assert.equal(check.details_url, `https://argo.example/workflows/cicd/${name}`);
  assert.equal(workflow.metadata.name, name);
  assert.deepEqual(Object.keys(workflow.spec), ["workflowTemplateRef", "arguments"]);
  assert.equal(workflow.spec.workflowTemplateRef.name, "tf-plan-aws-ecr-repos");
  assert.deepEqual(workflow.spec.arguments.parameters, [
    { name: "git_sha", value: sha }, { name: "check_run_id", value: "456" }, { name: "local_source", value: "false" },
  ]);
});

test("a redelivery creates no check and no Workflow", () => {
  const out = dispatch("duplicate");
  assert.equal(lines(out, "CHECK").length + lines(out, "WORKFLOW").length, 0);
});

test("a pull request that affects no deploy creates no check and no Workflow", () => {
  const out = dispatch("unrelated");
  assert.equal(lines(out, "CHECK").length + lines(out, "WORKFLOW").length, 0);
});

test("a dispatch error posts one failure check, only on the last attempt, without secrets", () => {
  assert.deepEqual(lines(dispatch("fail-first"), "CHECK"), []);
  assert.deepEqual(lines(dispatch("fail-middle"), "CHECK"), []);
  const out = dispatch("fail-last");
  assert.deepEqual(lines(out, "CHECK"), [{
    head_sha: sha, name: "argo / dispatch", status: "completed", conclusion: "failure",
    output: { title: "❌ Dispatch failed", summary: "    boom ***" },
  }]);
  assert.doesNotMatch(out, /fake-installation-token|BEGIN PRIVATE KEY/);
});

test("a run without a delivery is never retried, so its first failure posts the check", () => {
  assert.deepEqual(lines(dispatch("fail-nodelivery"), "CHECK").map(({ name, conclusion }) => [name, conclusion]), [["argo / dispatch", "failure"]]);
});

test("a delivery that is not a UUID is rejected without a retry", () => {
  const checks = lines(dispatch("fail-baddelivery"), "CHECK");
  assert.equal(checks.length, 1);
  assert.match(checks[0].output.summary, /not a UUID/);
});

test("scripts install nothing at run time", () => {
  const dir = new URL("../scripts/", import.meta.url);
  for (const file of readdirSync(dir).filter((name) => name !== "vendor-yaml.sh" && name !== "yaml.mjs")) {
    assert.doesNotMatch(readFileSync(new URL(file, dir), "utf8"), /\b(npm (i|install)|npx|pnpm|yarn (add|install)|pip3? install|apk add|apt(-get)? install)\b/, file);
  }
});
