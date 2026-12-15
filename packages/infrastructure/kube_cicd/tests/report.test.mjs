import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";

async function mock() {
  const { generateKeyPairSync } = await import("node:crypto");
  const fs = (await import("node:fs")).default;
  const { syncBuiltinESMExports } = await import("node:module");
  const read = fs.readFileSync;
  fs.readFileSync = (path, ...args) => path === "/var/run/secrets/kubernetes.io/serviceaccount/token" ?
    "fake-kube-token" : read(path, ...args);
  syncBuiltinESMExports();
  process.env.GITHUB_APP_PRIVATE_KEY = generateKeyPairSync("rsa", { modulusLength: 2048 })
    .privateKey.export({ format: "pem", type: "pkcs8" });
  let workflowReads = 0;
  globalThis.fetch = async (url, options) => {
    const path = new URL(url).pathname;
    if (path.endsWith("/access_tokens")) return Response.json({ token: "fake-token" });
    if (path.endsWith("/workflows/wf")) return Response.json({
      spec: { shutdown: "Stop" },
      status: {
        outputs: { parameters: [{ name: "check-runs", value: process.env.CHECK_RUNS }] },
        nodes: {
          running: { name: "wf.running", phase: ++workflowReads === 1 ? "Running" : "Succeeded" },
          ok: { name: "wf.ok", phase: "Succeeded" },
          failed: { name: "wf.failed", phase: "Failed", message: "builder failed" },
          error: { name: "wf.error", phase: "Error" },
          cancelled: { name: "wf.cancelled", phase: "Failed", message: "workflow shutdown with strategy:  Stop" },
          omitted: { name: "wf.omitted", phase: "Omitted" },
          skipped: { name: "wf.skipped", phase: "Skipped" },
          plan: { name: "wf.plan", phase: "Succeeded", outputs: { parameters: [{ name: "summary", value: "Plan: 0 to add, 3 to change, 0 to destroy." }] } },
          retried: { name: "wf.retried", type: "Retry", phase: "Running" },
          retried0: { name: "wf.retried(0)", type: "Pod", phase: "Error" },
          ...(workflowReads > 1 ? { retried1: { name: "wf.retried(1)", type: "Pod", phase: workflowReads > 2 ? "Succeeded" : "Pending" } } : {}),
        },
      },
    });
    if (path.endsWith("/pods")) return Response.json({
      items: [{ metadata: { name: "failed", annotations: { "workflows.argoproj.io/node-name": "wf.failed" } } }],
    });
    if (path.endsWith("/log")) return new Response("architecture build failed\n{\"argo\":true}");
    if (path.includes("/check-runs/")) {
      if (options.method === "PATCH") console.log("RESULT " + path.split("/").at(-1) + " " + options.body);
      return Response.json({ status: path.endsWith("/8") ? "completed" : "queued" });
    }
    throw new Error("Unexpected API request " + path);
  };
  process.argv = ["node", "report.mjs", ...JSON.parse(process.env.REPORT_ARGS)];
  await import(process.env.REPORT_URL);
}

function report(args, extraEnv = {}) {
  const result = spawnSync(process.execPath, ["--input-type=module", "-e", `await (${mock.toString()})();`], {
    encoding: "utf8",
    env: {
      ...process.env, REPORT_URL: new URL("../scripts/report.mjs", import.meta.url).href,
      REPORT_ARGS: JSON.stringify(args), DEFERRED_CHECKS: "true", WORKFLOW_NAME: "wf", NAMESPACE: "cicd",
      DETAILS_URL: "https://argo.example/workflows/cicd/wf", GITHUB_REPOSITORY: "owner/repo", GITHUB_SHA: "a".repeat(40),
      CHECK_RUNS: JSON.stringify({ ok: 1, failed: 2, error: 3, cancelled: 4, omitted: 5, skipped: 6, absent: 7, complete: 8, running: 9 }),
      ...extraEnv,
    },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(result.stdout, /fake-token|fake-kube-token|PRIVATE KEY/);
  return result.stdout.split("\n").filter((line) => line.startsWith("RESULT ")).map((line) => {
    const [, id, body] = line.match(/^RESULT (\d+) (.*)$/);
    return [id, JSON.parse(body)];
  });
}

test("finish reconciles open checks from DAG nodes after missed job hooks", () => {
  const results = Object.fromEntries(report(["finish", "Failed"]));
  assert.deepEqual(Object.values(results).map(({ conclusion }) => conclusion),
    ["success", "failure", "failure", "cancelled", "skipped", "skipped", "skipped", "skipped"]);
  assert.equal(results[1].output.title, "✅ ok passed");
  assert.ok(results[2].output.summary.startsWith("[View it on Argo](<https://argo.example/workflows/cicd/wf>)"));
  assert.equal(results[2].output.title, "❌ failed failed");
  assert.match(results[2].output.summary, /builder failed/);
  assert.match(results[2].output.text, /^```\n[\s\S]*\n```$/);
  assert.match(results[2].output.text, /architecture build failed/);
  assert.doesNotMatch(results[2].output.text, /"argo"/);
});

test("a failure hook reports an actual shutdown as cancelled", () => {
  assert.equal(Object.fromEntries(report(["job", "cancelled", "failure"]))[4].conclusion, "cancelled");
});

test("running hook updates the same check before completing it", () => {
  assert.deepEqual(report(["running", "running"]).map(([id, body]) => [id, body.status]), [
    ["9", "in_progress"],
    ["9", "completed"],
  ]);
});

test("a late running hook skips the running update for a finished job", () => {
  assert.deepEqual(report(["running", "ok"]).map(([, body]) => body.status), ["completed"]);
  assert.deepEqual(report(["running", "complete"]), []);
});

test("a running hook on a retried job waits through an errored attempt and reports the final attempt", () => {
  const results = report(["running", "retried"], { CHECK_RUNS: JSON.stringify({ retried: 10 }), JOB_RETRY_LIMIT: "1" });
  assert.deepEqual(results.map(([, body]) => [body.status, body.conclusion]), [["in_progress", undefined], ["completed", "success"]]);
});

test("a running hook on a retried job reports an errored last attempt as failed", () => {
  const results = report(["running", "retried"], { CHECK_RUNS: JSON.stringify({ retried: 10 }), JOB_RETRY_LIMIT: "0" });
  assert.equal(results.at(-1)[1].conclusion, "failure");
});

test("a tf-plan check shows the plan summary, and a non-numeric check run ID reaches no API path", () => {
  const results = report(["finish", "Succeeded"], { DEFERRED_CHECKS: "", CHECK_RUNS: JSON.stringify({ plan: "11", ok: "../../../x" }) });
  assert.deepEqual(results.map(([id, { conclusion }]) => [id, conclusion]), [["11", "success"]]);
  assert.match(results[0][1].output.summary, /\*\*Plan: 0 to add, 3 to change, 0 to destroy\.\*\*/);
});
