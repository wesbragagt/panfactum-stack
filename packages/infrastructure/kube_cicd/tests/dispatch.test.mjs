import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const sha = "a".repeat(40);
const ref = "refs/heads/main";
const source = {
  name: "image",
  on: { pull_request: {}, push: { paths: ["apps/**"] } },
  jobs: {
    test: { image: "alpine", steps: [{ run: "true" }] },
    publish: { needs: ["test"], build: { context: "apps", dockerfile: "apps/Dockerfile", platforms: ["linux/arm64"] } },
  },
};
const pinned = (name) => `registry.example/${name}@sha256:${"c".repeat(64)}`;
const publication = await import("../scripts/workflow-contract.mjs").then(({ createBuildRequest }) =>
  createBuildRequest({ repo: "owner/repo", event: { name: "push", ref, sha }, build: source.jobs.publish.build,
    projects: { "owner/repo": { repository_url: "123456789012.dkr.ecr.us-east-2.amazonaws.com/test" } },
    accountId: "123456789012" }));

async function mock() {
  const { generateKeyPairSync } = await import("node:crypto");
  const fs = (await import("node:fs")).default;
  const { syncBuiltinESMExports } = await import("node:module");
  const originalRead = fs.readFileSync;
  fs.readFileSync = (path, ...args) => path === "/var/run/secrets/kubernetes.io/serviceaccount/token" ?
    "fake-kube-token" : originalRead(path, ...args);
  syncBuiltinESMExports();
  process.env.GITHUB_APP_PRIVATE_KEY = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ format: "pem", type: "pkcs8" });
  const { SCENARIO: scenario, HEAD_SHA: sha, SOURCE: source, PUBLICATION: publication } = process.env;
  const file = ".argo/workflows/image.yaml";
  globalThis.fetch = async (url, options) => {
    const path = new URL(url).pathname;
    if (path.endsWith("/access_tokens")) return Response.json({ token: "fake-installation-token" });
    if (path.endsWith("/check-runs/123")) return Response.json({
      id: 123, app: { id: 1 }, status: "completed", conclusion: "failure", head_sha: sha,
      external_id: JSON.stringify({ file, publication, event: { name: "push", ref: "refs/heads/main" } }),
    });
    if (path.endsWith("/check-suites/321")) return Response.json({
      id: 321, head_sha: sha, app: { id: 1 }, repository: { full_name: "owner/repo" },
    });
    if (path.endsWith("/check-suites/321/check-runs")) {
      const ordinary = scenario.startsWith("suite-ordinary");
      const run = { app: { id: 1 }, check_suite: { id: 321 }, head_sha: sha,
        status: "completed", conclusion: "success",
        external_id: JSON.stringify(ordinary ? { file, event: { name: "pull_request", pr: "7" } } :
          { file, publication, event: { name: "push", ref: "refs/heads/main" } }),
      };
      const query = new URL(url).searchParams;
      if (query.get("filter") !== "all") throw new Error("historical check runs were excluded");
      if (scenario === "suite-foreign") return Response.json({ check_runs: [
        { ...run, app: { id: 2 } }, { ...run, head_sha: "b".repeat(40) }, { ...run, check_suite: { id: 999 } },
      ] });
      if (scenario === "suite-page" && query.get("page") === "1") {
        return Response.json({ check_runs: Array(100).fill({ ...run, app: { id: 2 } }) });
      }
      return Response.json({ check_runs: [{ ...run, id: 123 }, { ...run, id: 124 }] });
    }
    if (path.endsWith("/permission")) {
      if (scenario === "rerun-network") throw new Error("backend unavailable");
      if (scenario === "rerun-malformed") return Response.json({});
      const status = Number(scenario.split("-")[1]);
      if (status) return new Response(null, { status });
      return Response.json({ permission: (scenario === "rerun" || (scenario.startsWith("suite") && scenario !== "suite-read")) ? "write" : "read" });
    }
    if (scenario.startsWith("fail") && path.includes("/pulls/")) throw new Error("boom fake-installation-token");
    if (path.includes("/compare/")) return Response.json({ files: [{ filename: "README.md" }] });
    if (path.endsWith("/contents/.argo/workflows")) return Response.json([{ type: "file", name: "image.yaml", path: file }]);
    if (path.endsWith("/contents/" + file)) return Response.json({ content: Buffer.from(source).toString("base64") });
    if (path.endsWith("/check-runs")) {
      process.stdout.write("CHECK " + options.body + "\n");
      return Response.json({ id: 456 });
    }
    if (path.includes("/apis/argoproj.io/")) {
      if (options.method === "GET") return new Response(null, { status: scenario.endsWith("duplicate") ? 200 : 404 });
      process.stdout.write("WORKFLOW " + options.body + "\n");
      return new Response(null, { status: scenario.endsWith("race") ? 409 : 201 });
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
      SCENARIO: scenario, SOURCE: JSON.stringify(scenario.startsWith("fail") ? { name: "pr-tests", on: { pull_request: { paths: ["x/**"] } }, jobs: { test: source.jobs.test } } : scenario === "invalid" ? { ...source, unsafe: true } : scenario === "pr-docker" ? {
        name: "pr-tests", on: { pull_request: {} }, jobs: { test: { image: "docker:28-cli", docker: true, steps: [{ run: "true" }] } },
      } : scenario === "untrusted-repo" ? { ...source, on: { push: {} } } : ["pr", "pr-second", "pr-nodelivery", "pr-duplicate", "pr-race", "suite-ordinary", "suite-ordinary-race", "suite-ordinary-bot"].includes(scenario) ? {
        name: "pr-tests", on: { pull_request: {} }, jobs: { test: source.jobs.test },
      } : source), PUBLICATION: publication.id, HEAD_SHA: sha,
      DISPATCH_URL: new URL("../scripts/dispatch.mjs", import.meta.url).href,
      REPO: scenario === "untrusted-repo" ? "owner/other" : "owner/repo", REF: scenario === "wrong-ref" ? "refs/heads/untrusted" : ref,
      EVENT: scenario.startsWith("suite") ? "check_suite" : scenario.startsWith("pr") || scenario.startsWith("fail") ? "pull_request" : scenario.includes("rerun") ? "check_run" : "push",
      PR_NUMBER: "7", ACTION: "rerequested", CHECK_SUITE_ID: "321", SENDER_TYPE: scenario.endsWith("-bot") ? "Bot" : "User",
      DELIVERY: scenario === "pr-nodelivery" ? "" : ["suite-second", "pr-second"].includes(scenario) ? "11111111-1111-4111-8111-111111111112" : "11111111-1111-4111-8111-111111111111",
      DISPATCH_ATTEMPT: { "fail-first": "0", "fail-middle": "1", "fail-last": "2" }[scenario] ?? "", DISPATCH_RETRY_LIMIT: "2",
      BEFORE_SHA: scenario === "path" ? "b".repeat(40) : "0".repeat(40),
      ARGO_URL: "https://argo.example", NAMESPACE: "cicd", CHECK_RUN_ID: "123", SENDER: "actor", GITHUB_APP_ID: "1",
      FILES_OVERRIDE: scenario === "override" ? JSON.stringify(source) : "",
      BUILD_COORDINATOR_ACCOUNT: "trusted-coordinator",
      NODE_IMAGE: pinned("node"), DOCKER_CLI_IMAGE: pinned("docker-cli"), DOCKER_DAEMON_IMAGE: pinned("docker-dind"),
      REPORT_SERVICE_ACCOUNT: "report", DOCKER_COORDINATOR_ACCOUNT: "docker-coordinator", DOCKER_NAMESPACE: "docker",
      BUILD_CONFIG: JSON.stringify({ image: pinned("dev-shell"), path: "/tools/bin:/bin", account: "123456789012", projects: {
        "owner/repo": { repository_url: publication.repository },
      } }),
    },
  });
  if (/^rerun-(503|429|network|malformed)$/.test(scenario)) {
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /permission lookup failed/);
    assert.doesNotMatch(result.stdout, /^WORKFLOW /m);
    assert.deepEqual(result.stdout.match(/^CHECK .*$/gm)?.map((line) => JSON.parse(line.slice(6)).name), ["argo / dispatch"]);
    return;
  }
  if (scenario.startsWith("fail")) {
    assert.equal(result.status, 1);
    return result.stdout;
  }
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(result.stdout, /fake-kube-token|fake-installation-token|BEGIN PRIVATE KEY/);
  return result.stdout;
}

test("push registers checks once inside the workflow and preserves its dependency", () => {
  const output = dispatch("push");
  assert.doesNotMatch(output, /^CHECK /m);
  const workflow = JSON.parse(output.split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
  assert.equal(workflow.metadata.name, publication.id);
  assert.equal(workflow.metadata.labels["cicd.homelab/sha"], sha);
  const templates = Object.fromEntries(workflow.spec.templates.map((template) => [template.name, template]));
  assert.equal(templates.main.dag.tasks.find(({ name }) => name === "publish").depends, "register-checks.Succeeded && test.Succeeded");
  assert.equal(templates["job-publish"].serviceAccountName, "trusted-coordinator");
  assert.equal(templates["job-test"].serviceAccountName, undefined);
  const registration = templates["register-checks"].container.env;
  assert.equal(registration.find(({ name }) => name === "GITHUB_SHA").value, sha);
});

test("rejects nonmatching paths, untrusted repositories, overrides and unauthorized reruns", () => {
  for (const scenario of ["path", "untrusted-repo", "override", "untrusted-rerun"]) {
    assert.doesNotMatch(dispatch(scenario), /^WORKFLOW /m);
  }
});

test("duplicate delivery and creation race do not create a second check set", () => {
  assert.doesNotMatch(dispatch("duplicate"), /^(WORKFLOW|CHECK) /m);
  assert.doesNotMatch(dispatch("race"), /^CHECK /m);
});

test("ordinary runs are named from the delivery and file, and a redelivery creates nothing", () => {
  const name = (scenario) => JSON.parse(dispatch(scenario).split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9)).metadata.name;
  assert.match(name("pr"), /^pr-tests-[a-f0-9]{7}-[a-f0-9]{12}$/);
  assert.equal(name("pr"), name("pr"));
  assert.notEqual(name("pr"), name("pr-second"));
  assert.notEqual(name("pr-nodelivery"), name("pr-nodelivery"));
  assert.doesNotMatch(dispatch("pr-duplicate"), /^(WORKFLOW|CHECK) /m);
  assert.match(dispatch("pr-race"), /already dispatched/);
});

test("authorized rerun uses the original SHA with an attempt-specific workflow", () => {
  const output = dispatch("rerun");
  const workflow = JSON.parse(output.split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
  assert.match(workflow.metadata.name, new RegExp(`^${publication.id}-[a-f0-9]{12}$`));
  assert.equal(workflow.metadata.labels["cicd.homelab/sha"], sha);
});

test("PRs and other branches run test jobs and skip the deploy job with its reason", () => {
  for (const scenario of ["pr-deploy", "wrong-ref"]) {
    const lines = dispatch(scenario).split("\n");
    const workflow = JSON.parse(lines.find((line) => line.startsWith("WORKFLOW ")).slice(9));
    const tasks = Object.fromEntries(workflow.spec.templates[0].dag.tasks.map((task) => [task.name, task]));
    assert.equal(tasks.publish.when, "false", scenario);
    assert.equal(tasks.test.when, undefined, scenario);
    const templates = Object.fromEntries(workflow.spec.templates.map((template) => [template.name, template]));
    assert.doesNotMatch(JSON.stringify(templates["job-publish"]), /build-job|BUILD_CONFIG|trusted-coordinator/, scenario);
    assert.equal(JSON.parse(templates.finish.container.env.find(({ name }) => name === "SKIPPED_JOBS").value).publish,
      "Deploys run only from main.", scenario);
    assert.doesNotMatch(workflow.metadata.name, /^image-[0-9a-f]{40}/, scenario);
    if (scenario === "pr-deploy") {
      assert.deepEqual(lines.filter((line) => line.startsWith("CHECK ")).map((line) => JSON.parse(line.slice(6)).name),
        ["image / test", "image / publish"]);
    }
  }
});

test("ordinary PR jobs retain their checkout and Kata runner without publication", () => {
  const output = dispatch("pr");
  const lines = output.split("\n");
  const check = JSON.parse(lines.find((line) => line.startsWith("CHECK ")).slice(6));
  const workflow = JSON.parse(lines.find((line) => line.startsWith("WORKFLOW ")).slice(9));
  assert.equal(check.head_sha, sha);
  assert.equal(workflow.spec.templates.some(({ name }) => name === "register-checks"), false);
  const job = workflow.spec.templates.find(({ name }) => name === "job-test");
  assert.equal(JSON.parse(job.podSpecPatch).runtimeClassName, "kata");
  assert.equal(job.metadata.labels["cicd.homelab/isolated-job"], "true");
  assert.equal(workflow.spec.podMetadata.labels, undefined);
  assert.equal(job.initContainers[0].env.find(({ name }) => name === "GITHUB_REF").value, "refs/pull/7/head");
  assert.doesNotMatch(JSON.stringify(job.container.env), /BUILD_CONFIG|AWS_ROLE_ARN|GITHUB_APP_PRIVATE_KEY/);
});

test("permission backend failures fail dispatch without creating checks or workflows", () => {
  for (const failure of ["503", "429", "network", "malformed"]) dispatch(`rerun-${failure}`);
});

test("suite retry groups successful jobs and assigns each human delivery its own workflow", () => {
  const workflows = (scenario) => dispatch(scenario).split("\n")
    .filter((line) => line.startsWith("WORKFLOW ")).map((line) => JSON.parse(line.slice(9)));
  const first = workflows("suite");
  assert.equal(first.length, 1);
  assert.match(first[0].metadata.name, new RegExp(`^${publication.id}-[a-f0-9]{12}$`));
  assert.notEqual(first[0].metadata.name, workflows("suite-second")[0].metadata.name);
  assert.equal(workflows("suite-duplicate").length, 0);
});

test("suite retries page past foreign checks and deny publication to readers and bots", () => {
  assert.match(dispatch("suite-page"), /^WORKFLOW /m);
  for (const scenario of ["suite-foreign", "suite-read", "suite-bot"]) {
    assert.doesNotMatch(dispatch(scenario), /^(CHECK|WORKFLOW) /m);
  }
});

test("ordinary suite retries register checks only in the winning workflow", () => {
  for (const scenario of ["suite-ordinary", "suite-ordinary-race", "suite-ordinary-bot"]) {
    const output = dispatch(scenario);
    assert.doesNotMatch(output, /^CHECK /m);
    const workflow = JSON.parse(output.split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
    assert.equal(workflow.spec.templates[0].dag.tasks.find(({ name }) => name === "test").depends, "register-checks.Succeeded");
  }
});

test("queued check summary links to this workflow and suite retries use their own URL", () => {
  const direct = dispatch("pr");
  const check = JSON.parse(direct.split("\n").find(line => line.startsWith("CHECK ")).slice(6));
  assert.ok(check.output.summary.startsWith(`[View it on Argo](<${check.details_url}>)`));
  const retry = JSON.parse(dispatch("suite-ordinary").split("\n").find(line => line.startsWith("WORKFLOW ")).slice(9));
  const register = retry.spec.templates.find(template => template.name === "register-checks");
  const registration = JSON.parse(register.container.env.find(entry => entry.name === "CHECK_REGISTRATION").value);
  const reporterUrl = register.container.env.find(entry => entry.name === "DETAILS_URL").value;
  assert.equal(registration.details_url, `https://argo.example/workflows/cicd/${retry.metadata.name}`);
  assert.equal(reporterUrl, registration.details_url);
  assert.notEqual(check.details_url, reporterUrl);
});

test("a dispatch error posts one failure check, only on the last attempt, without secrets", () => {
  const checks = (scenario) => dispatch(scenario).split("\n").filter((line) => line.startsWith("CHECK ")).map((line) => line.slice(6));
  assert.deepEqual(checks("fail-first"), []);
  assert.deepEqual(checks("fail-middle"), []);
  const [body, ...rest] = checks("fail-last");
  assert.equal(rest.length, 0);
  assert.deepEqual(JSON.parse(body), {
    head_sha: sha, name: "argo / dispatch", status: "completed", conclusion: "failure",
    output: { title: "❌ Dispatch failed", summary: "    boom ***" },
  });
  assert.doesNotMatch(body, /fake-installation-token|BEGIN PRIVATE KEY/);
  assert.deepEqual(checks("fail"), [body]);
});

test("invalid workflow reports use the failed check icon", () => {
  const output = dispatch("invalid");
  const check = JSON.parse(output.split("\n").find(line => line.startsWith("CHECK ")).slice(6));
  assert.equal(check.output.title, "❌ Invalid workflow file");
});

test("job pods are never consolidated and ordinary and build steps retry only on infrastructure errors", () => {
  for (const scenario of ["push", "pr", "pr-docker"]) {
    const workflow = JSON.parse(dispatch(scenario).split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
    assert.equal(workflow.spec.podMetadata.annotations["karpenter.sh/do-not-disrupt"], "true", scenario);
    const jobs = workflow.spec.templates.filter(({ name }) => name.startsWith("job-"));
    assert.ok(jobs.length, scenario);
    for (const job of jobs.filter(({ container }) => container.command?.[0] !== "true" && container.command?.[1] !== "/scripts/docker-job.mjs")) {
      assert.deepEqual(job.retryStrategy, { limit: 1, retryPolicy: "OnError" }, `${scenario}: ${job.name}`);
    }
    for (const job of jobs.filter(({ container }) => container.command?.[1] === "/scripts/docker-job.mjs")) {
      assert.equal(job.retryStrategy, undefined, `${scenario}: ${job.name}`);
    }
  }
});

test("every template container dispatch creates is digest-pinned and installs nothing at run time", () => {
  const callerImages = new Set(["alpine", "docker:28-cli"]);
  for (const scenario of ["push", "pr", "pr-docker"]) {
    const workflow = JSON.parse(dispatch(scenario).split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
    const containers = workflow.spec.templates.flatMap((template) => [template.container, ...(template.initContainers ?? [])]).filter(Boolean);
    assert.ok(containers.length > 1, scenario);
    for (const container of containers.filter(({ image }) => !callerImages.has(image))) {
      assert.match(container.image, /@sha256:[0-9a-f]{64}$/, `${scenario}: ${container.image}`);
      assert.doesNotMatch(JSON.stringify([container.command, container.args]), /\b(npm|npx|pnpm|yarn|pip3?|apk add|apt(-get)?)\b/, scenario);
    }
  }
});

test("scripts install nothing at run time", () => {
  const dir = new URL("../scripts/", import.meta.url);
  for (const file of readdirSync(dir).filter((name) => name !== "vendor-yaml.sh" && name !== "yaml.mjs")) {
    assert.doesNotMatch(readFileSync(new URL(file, dir), "utf8"), /\b(npm (i|install)|npx|pnpm|yarn (add|install)|pip3? install|apk add|apt(-get)? install)\b/, file);
  }
});

test("build coordinator starts Node from a Nix store path of either architecture", () => {
  const workflow = JSON.parse(dispatch("push").split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
  const [shell, flag, script] = workflow.spec.templates.find(({ name }) => name === "job-publish").container.command;
  const start = (root) => spawnSync(shell, [flag, script.replaceAll("/nix/store", root)], { encoding: "utf8", env: { PATH: process.env.PATH } });
  for (const hash of ["cv3yxgf7zp70wk8d8lg5zi84lg35nyxs", "2hzivwi1fq7gyn42nxf1299ydza2qvqq"]) {
    const root = mkdtempSync(join(tmpdir(), "nix-store-"));
    try {
      mkdirSync(join(root, `${hash}-nodejs-22.22.0`, "bin"), { recursive: true });
      const node = join(root, `${hash}-nodejs-22.22.0`, "bin", "node");
      writeFileSync(node, `#!/bin/sh\necho "started ${hash} $1"\n`);
      chmodSync(node, 0o755);
      assert.equal(start(root).stdout.trim(), `started ${hash} /scripts/build-job.mjs`);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }
  const empty = mkdtempSync(join(tmpdir(), "nix-store-"));
  try {
    assert.notEqual(start(empty).status, 0);
  } finally {
    rmSync(empty, { recursive: true, force: true });
  }
});
