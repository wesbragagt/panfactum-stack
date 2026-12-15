import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { test } from "node:test";

const sha = "a".repeat(40);
const ref = "refs/heads/main";
const source = {
  name: "app",
  on: { pull_request: {}, push: { paths: ["apps/**"] } },
  jobs: {
    test: { image: "alpine", steps: [{ run: "true" }] },
    lint: { needs: ["test"], image: "alpine", steps: [{ run: "true" }] },
  },
};
const expression = "{{=sprig.repeat('a',3)}}";
const taggedSource = {
  name: "app",
  on: { push: {} },
  jobs: {
    test: {
      image: `alpine${expression}`,
      env: { TOKEN: "{{workflow.name}}" },
      resources: { cpu: expression, memory: "{{workflow.name}}" },
      steps: [{ name: "{{workflow.name}}", run: "echo '{{workflow.name}}'" }],
    },
    lint: { needs: ["{{workflow.name}}"], image: "alpine", steps: [{ run: "true" }] },
  },
};
const build = { context: "apps", dockerfile: "apps/Dockerfile", platforms: ["linux/arm64"] };
const pinned = (name) => `registry.example/${name}@sha256:${"c".repeat(64)}`;

async function mock() {
  const { generateKeyPairSync } = await import("node:crypto");
  const fs = (await import("node:fs")).default;
  const { syncBuiltinESMExports } = await import("node:module");
  const originalRead = fs.readFileSync;
  fs.readFileSync = (path, ...args) => path === "/var/run/secrets/kubernetes.io/serviceaccount/token" ?
    "fake-kube-token" : originalRead(path, ...args);
  syncBuiltinESMExports();
  process.env.GITHUB_APP_PRIVATE_KEY = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ format: "pem", type: "pkcs8" });
  const { SCENARIO: scenario, HEAD_SHA: sha, SOURCE: source } = process.env;
  const file = scenario === "push-tagfile" ? ".argo/workflows/a{{=sprig.repeat('a',3)}}.yaml" : ".argo/workflows/app.yaml";
  globalThis.fetch = async (url, options) => {
    const path = decodeURIComponent(new URL(url).pathname);
    if (path.endsWith("/access_tokens")) return Response.json({ token: "fake-installation-token" });
    if (path.endsWith("/check-runs/456")) return Response.json({});
    if (path.endsWith("/check-runs/123")) return Response.json({
      id: 123, app: { id: 1 }, status: "completed", conclusion: "failure", head_sha: sha,
      external_id: JSON.stringify({ file, event: { name: "push", ref: "refs/heads/main" } }),
    });
    if (path.endsWith("/check-suites/321")) return Response.json({
      id: 321, head_sha: sha, app: { id: 1 }, repository: { full_name: "owner/repo" },
    });
    if (path.endsWith("/check-suites/321/check-runs")) {
      const run = { app: { id: 1 }, check_suite: { id: 321 }, head_sha: sha,
        status: "completed", conclusion: "success",
        external_id: JSON.stringify({ file, event: { name: "pull_request", pr: "7" } }),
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
    if (scenario.startsWith("fail") && path.includes("/pulls/")) throw new Error("boom fake-installation-token");
    if (path.endsWith("/pulls/7")) return Response.json({
      head: { sha: scenario === "pr-sync-stale" ? "b".repeat(40) : sha }, author_association: scenario === "pr-plan-member" ? "MEMBER" : "OWNER",
    });
    if (path.endsWith("/pulls/7/files")) return Response.json(({
      "pr-plan-changed": ["environments/homelab/us-east-2/aws_ecr_repos/module.yaml", "environments/homelab/us-east-2/aws_ecr_rustybouncer/module.yaml", "environments/homelab/us-east-2/aws_vpc/module.yaml"],
      "pr-plan-changed-source": ["forks/panfactum/packages/infrastructure/aws_ecr_repos/README.md"],
      "pr-plan-changed-both": ["forks/panfactum/packages/infrastructure/aws_ecr_repos/README.md", "environments/homelab/us-east-2/aws_ecr_repos/module.yaml"],
    }[scenario] ?? ["README.md"]).map((filename) => ({ filename })));
    if (/\/contents\/(?!\.argo\/)/.test(path)) {
      const yaml = { "environments/homelab/us-east-2/aws_ecr_rustybouncer/module.yaml": "module: aws_ecr_repos\n", "environments/global.yaml": "x: 1\n" }[path.split("/contents/")[1]];
      return yaml ? Response.json({ content: Buffer.from(yaml).toString("base64") }) : new Response(null, { status: 404 });
    }
    if (path.includes("/compare/")) return Response.json({ files: [{ filename: "README.md" }] });
    if (path.endsWith("/contents/.argo/workflows")) return Response.json([{ type: "file", name: file.split("/").pop(), path: file }]);
    if (path.endsWith("/contents/" + file)) return Response.json({ content: Buffer.from(source).toString("base64") });
    if (path.endsWith("/check-runs")) {
      process.stdout.write("CHECK " + options.body + "\n");
      return Response.json({ id: 456 });
    }
    if (path.includes("/apis/argoproj.io/")) {
      if (path.endsWith("/workflows") && options.method === "GET") {
        process.stdout.write("LIST " + new URL(url).searchParams.get("labelSelector") + "\n");
        return Response.json({ items: [{ metadata: { name: "old-running" }, spec: {} }, { metadata: { name: "old-stopped" }, spec: { shutdown: "Stop" } }] });
      }
      if (options.method === "PATCH") {
        process.stdout.write("PATCH " + JSON.stringify({ path, type: options.headers["Content-Type"], body: JSON.parse(options.body) }) + "\n");
        return Response.json({});
      }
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
      SCENARIO: scenario, SOURCE: JSON.stringify(scenario.startsWith("pr-plan-changed") ? {
        name: "pr-tests", on: { pull_request: {} }, jobs: { tf: { plan: "changed" }, ...(scenario === "pr-plan-changed-both" ? { ecr: { plan: "aws-ecr-repos" } } : {}) },
      } : scenario.startsWith("pr-plan") ? {
        name: "pr-tests", on: { pull_request: {} },
        jobs: { ...(scenario === "pr-plan-only" ? {} : { test: source.jobs.test }), ecr: { plan: scenario === "pr-plan-unknown" ? "other" : "aws-ecr-repos" } },
      } : scenario === "push-tagged" ? taggedSource : scenario.startsWith("fail") ? { name: "pr-tests", on: { pull_request: { paths: ["x/**"] } }, jobs: { test: source.jobs.test } } : scenario === "invalid" ? { ...source, unsafe: true } : scenario === "pr-docker" ? {
        name: "pr-tests", on: { pull_request: {} }, jobs: { test: { image: "docker:28-cli", docker: true, steps: [{ run: "true" }] } },
      } : scenario.endsWith("build") ? { ...source, jobs: { ...source.jobs, publish: { needs: ["test"], build } } } : ["pr", "pr-second", "pr-nodelivery", "pr-sync", "pr-sync-stale", "pr-sync-duplicate", "pr-duplicate", "pr-race", "suite-ordinary", "suite-ordinary-race", "suite-ordinary-bot"].includes(scenario) ? {
        name: "pr-tests", on: { pull_request: {} }, jobs: { test: source.jobs.test },
      } : source), HEAD_SHA: sha,
      DISPATCH_URL: new URL("../scripts/dispatch.mjs", import.meta.url).href,
      REPO: "owner/repo", REF_B64: Buffer.from(scenario === "push-tagref" ? "refs/heads/a{{=sprig.repeat('a',3)}}" : ref).toString("base64"),
      EVENT: scenario.startsWith("suite") ? "check_suite" : scenario.startsWith("pr") || scenario.startsWith("fail") ? "pull_request" : scenario.includes("rerun") ? "check_run" : "push",
      PR_NUMBER: "7", ACTION: scenario.startsWith("pr-sync") ? "synchronize" : "rerequested", CHECK_SUITE_ID: "321", SENDER_TYPE: scenario.endsWith("-bot") ? "Bot" : "User",
      DELIVERY: ["pr-nodelivery", "fail-nodelivery"].includes(scenario) ? "" : scenario === "fail-baddelivery" ? "' + '" : ["suite-second", "pr-second"].includes(scenario) ? "11111111-1111-4111-8111-111111111112" : "11111111-1111-4111-8111-111111111111",
      DISPATCH_ATTEMPT: { "fail-first": "0", "fail-middle": "1", "fail-last": "2", "fail-nodelivery": "0" }[scenario] ?? "", DISPATCH_RETRY_LIMIT: "2",
      BEFORE_SHA: scenario === "path" ? "b".repeat(40) : "0".repeat(40),
      ARGO_URL: "https://argo.example", NAMESPACE: "cicd", CHECK_RUN_ID: "123", SENDER: "actor", GITHUB_APP_ID: "1",
      FILES_OVERRIDE: "",
      PR_PLANS: JSON.stringify({ repository: scenario === "pr-plan-otherrepo" ? "owner/infra" : "Owner/Repo", stack_path: "forks/panfactum", deploys: {
        "aws-ecr-repos": "environments/homelab/us-east-2/aws_ecr_repos",
        ...(scenario.startsWith("pr-plan-changed") ? { "aws-ecr-rustybouncer": "environments/homelab/us-east-2/aws_ecr_rustybouncer" } : {}),
      } }),
      NODE_IMAGE: pinned("node"), DOCKER_CLI_IMAGE: pinned("docker-cli"), DOCKER_DAEMON_IMAGE: pinned("docker-dind"),
      REPORT_SERVICE_ACCOUNT: "report", DOCKER_COORDINATOR_ACCOUNT: "docker-coordinator", DOCKER_NAMESPACE: "docker",
    },
  });
  if (scenario.startsWith("fail") || ["push-tagref", "push-tagfile"].includes(scenario)) {
    assert.equal(result.status, scenario.endsWith("delivery") ? 64 : 1);
    return result.stdout;
  }
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(result.stdout, /fake-kube-token|fake-installation-token|BEGIN PRIVATE KEY/);
  return result.stdout;
}

const workflowOf = (output) => JSON.parse(output.split("\n").find((line) => line.startsWith("WORKFLOW ")).slice(9));
const checksOf = (output) => output.split("\n").filter((line) => line.startsWith("CHECK ")).map((line) => JSON.parse(line.slice(6)));

test("push runs test jobs only and preserves their dependency", () => {
  const output = dispatch("push");
  assert.deepEqual(checksOf(output).map(({ name }) => name), ["app / test", "app / lint"]);
  const workflow = workflowOf(output);
  assert.match(workflow.metadata.name, /^app-[a-f0-9]{7}-[a-f0-9]{12}$/);
  assert.equal(workflow.metadata.labels["cicd.homelab/sha"], sha);
  assert.equal(workflow.spec.templates.find(({ name }) => name === "job-test").container.env.find(({ name }) => name === "GITHUB_REF").value, ref);
  assert.equal(workflow.spec.templates[0].dag.tasks.find(({ name }) => name === "lint").depends, "test.Succeeded");
  assert.doesNotMatch(JSON.stringify(workflow), /build-job|BUILD_CONFIG|BUILD_REQUEST|coordinator"|IMAGE_REFERENCE/);
});

test("a build job fails validation with the trusted_build.images pointer and starts nothing", () => {
  for (const scenario of ["push-build", "pr-build"]) {
    const output = dispatch(scenario);
    assert.doesNotMatch(output, /^WORKFLOW /m, scenario);
    const checks = checksOf(output);
    assert.deepEqual(checks.map(({ name, conclusion }) => [name, conclusion]), [["argo / config", "failure"]], scenario);
    assert.match(checks[0].output.summary, /jobs\.publish\.build: .*trusted_build\.images/, scenario);
  }
});

test("rejects nonmatching paths", () => {
  assert.doesNotMatch(dispatch("path"), /^WORKFLOW /m);
});

test("a duplicate push delivery creates no checks or workflow", () => {
  assert.doesNotMatch(dispatch("duplicate"), /^(WORKFLOW|CHECK) /m);
});

test("ordinary runs are named from the delivery and file, and a redelivery creates nothing", () => {
  const name = (scenario) => workflowOf(dispatch(scenario)).metadata.name;
  assert.match(name("pr"), /^pr-tests-[a-f0-9]{7}-[a-f0-9]{12}$/);
  assert.equal(name("pr"), name("pr"));
  assert.notEqual(name("pr"), name("pr-second"));
  assert.notEqual(name("pr-nodelivery"), name("pr-nodelivery"));
  assert.doesNotMatch(dispatch("pr-duplicate"), /^(WORKFLOW|CHECK) /m);
  assert.match(dispatch("pr-race"), /already dispatched/);
});

test("a check run re-run restarts its workflow file for the original SHA", () => {
  const workflow = workflowOf(dispatch("rerun"));
  assert.match(workflow.metadata.name, /^app-[a-f0-9]{7}-[a-f0-9]{12}$/);
  assert.equal(workflow.metadata.labels["cicd.homelab/sha"], sha);
  assert.equal(workflow.metadata.labels["cicd.homelab/event"], "push");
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

test("suite retry groups successful jobs and assigns each human delivery its own workflow", () => {
  const workflows = (scenario) => dispatch(scenario).split("\n")
    .filter((line) => line.startsWith("WORKFLOW ")).map((line) => JSON.parse(line.slice(9)));
  const first = workflows("suite");
  assert.equal(first.length, 1);
  assert.match(first[0].metadata.name, /^app-[a-f0-9]{7}-[a-f0-9]{12}$/);
  assert.notEqual(first[0].metadata.name, workflows("suite-second")[0].metadata.name);
  assert.equal(workflows("suite-duplicate").length, 0);
});

test("suite retries page past foreign checks and ignore other apps, commits and suites", () => {
  assert.match(dispatch("suite-page"), /^WORKFLOW /m);
  assert.doesNotMatch(dispatch("suite-foreign"), /^(CHECK|WORKFLOW) /m);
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

test("a run without a delivery is never retried, so its first failure posts the check", () => {
  const checks = dispatch("fail-nodelivery").split("\n").filter((line) => line.startsWith("CHECK ")).map((line) => JSON.parse(line.slice(6)));
  assert.deepEqual(checks.map(({ name, conclusion }) => [name, conclusion]), [["argo / dispatch", "failure"]]);
});

test("a delivery that is not a UUID is rejected without a retry", () => {
  const out = dispatch("fail-baddelivery");
  const checks = out.split("\n").filter((line) => line.startsWith("CHECK ")).map((line) => JSON.parse(line.slice(6)));
  assert.equal(checks.length, 1);
  assert.match(checks[0].output.summary, /not a UUID/);
});

test("invalid workflow reports use the failed check icon", () => {
  const output = dispatch("invalid");
  const check = JSON.parse(output.split("\n").find(line => line.startsWith("CHECK ")).slice(6));
  assert.equal(check.output.title, "❌ Invalid workflow file");
});

test("job pods are never consolidated and ordinary steps retry only on infrastructure errors", () => {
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

test("template tags in any copied field fail validation and start nothing", () => {
  const output = dispatch("push-tagged");
  assert.doesNotMatch(output, /^WORKFLOW /m);
  const checks = checksOf(output);
  assert.deepEqual(checks.map(({ name, conclusion }) => [name, conclusion]), [["argo / config", "failure"]]);
  for (const field of [
    "jobs.test.image", "jobs.test.env.TOKEN", "jobs.test.resources.cpu", "jobs.test.resources.memory",
    "jobs.test.steps[0].name", "jobs.test.steps[0].run", "jobs.lint.needs[0]",
  ]) assert.match(checks[0].output.summary, new RegExp(`${field.replace(/[.[\]]/g, "\\$&")}: must not contain`), field);
});

test("a template tag from the event reaches no Workflow and posts a dispatch failure", () => {
  const output = dispatch("push-tagref");
  assert.doesNotMatch(output, /^WORKFLOW /m);
  const failure = checksOf(output).find(({ name }) => name === "argo / dispatch");
  assert.match(failure.output.summary, /spec\.templates\[\d+\]\..*contains "\{\{"/);
});

test("a template tag in a workflow file name reaches no Workflow and posts a dispatch failure", () => {
  const output = dispatch("push-tagfile");
  assert.doesNotMatch(output, /^WORKFLOW /m);
  const failure = checksOf(output).find(({ name }) => name === "argo / dispatch");
  assert.match(failure.output.summary, /workflow\.metadata\.annotations.*contains "\{\{"/);
});

test("every Workflow dispatch renders carries only the two Argo placeholders", () => {
  const rendered = JSON.stringify(workflowOf(dispatch("push")));
  assert.deepEqual([...new Set(rendered.match(/\{\{[^}]*\}\}/g))].sort(), ["{{workflow.name}}", "{{workflow.status}}"]);
});

test("job Workflows carry the PR number and a hash of the workflow file", () => {
  const { labels } = workflowOf(dispatch("pr")).metadata;
  assert.equal(labels["cicd.homelab/pr"], "7");
  assert.equal(labels["cicd.homelab/file-hash"], createHash("sha256").update(".argo/workflows/app.yaml").digest("hex").slice(0, 32));
  assert.equal(workflowOf(dispatch("push")).metadata.labels["cicd.homelab/pr"], undefined);
});

test("a synchronize at the PR head stops only running runs of the same file for other SHAs", () => {
  const patches = (output) => output.split("\n").filter((line) => line.startsWith("PATCH ")).map((line) => JSON.parse(line.slice(6)));
  for (const scenario of ["pr-sync", "pr-sync-duplicate"]) {
    const output = dispatch(scenario);
    const selector = output.split("\n").find((line) => line.startsWith("LIST ")).slice(5).split(",");
    const { labels } = workflowOf(dispatch("pr")).metadata;
    assert.deepEqual(selector.sort(), [
      `cicd.homelab/file-hash=${labels["cicd.homelab/file-hash"]}`, "cicd.homelab/pr=7", "cicd.homelab/repo=owner.repo",
      `cicd.homelab/sha!=${sha}`, "workflows.argoproj.io/completed!=true",
    ], scenario);
    assert.deepEqual(patches(output), [{
      path: "/apis/argoproj.io/v1alpha1/namespaces/cicd/workflows/old-running", type: "application/merge-patch+json", body: { spec: { shutdown: "Stop" } },
    }], scenario);
  }
  for (const scenario of ["pr-sync-stale", "pr", "push"]) assert.doesNotMatch(dispatch(scenario), /^(LIST|PATCH) /m, scenario);
});

const workflowsOf = (output) => output.split("\n").filter((line) => line.startsWith("WORKFLOW ")).map((line) => JSON.parse(line.slice(9)));

test("an OWNER pull request plan job gets its own tf-plan Workflow and terraform check", () => {
  for (const scenario of ["pr-plan", "pr-plan-only"]) {
    const output = dispatch(scenario);
    const checks = checksOf(output);
    const plan = checks.find(({ name }) => name === "terraform / aws-ecr-repos");
    assert.equal(plan.status, "queued", scenario);
    assert.equal(JSON.parse(plan.external_id).file, ".argo/workflows/app.yaml", scenario);
    const workflows = workflowsOf(output);
    const planned = workflows.filter(({ metadata }) => metadata.name.startsWith("tf-plan-"));
    assert.equal(planned.length, 1, scenario);
    const [workflow] = planned;
    assert.match(workflow.metadata.name, /^tf-plan-aws-ecr-repos-[a-f0-9]{7}-[a-f0-9]{12}$/, scenario);
    assert.equal(plan.details_url, `https://argo.example/workflows/cicd/${workflow.metadata.name}`, scenario);
    assert.deepEqual(workflow.spec, {
      workflowTemplateRef: { name: "tf-plan-aws-ecr-repos" },
      arguments: { parameters: [{ name: "git_sha", value: sha }, { name: "check_run_id", value: "456" }, { name: "local_source", value: "false" }] },
    }, scenario);
    assert.equal(workflow.metadata.labels["cicd.homelab/pr"], undefined, scenario);
    assert.equal(workflow.metadata.labels["cicd.homelab/file-hash"], undefined, scenario);
    assert.doesNotMatch(JSON.stringify(workflow), /\{\{/, scenario);
    const ordinary = workflows.filter(({ metadata }) => !metadata.name.startsWith("tf-plan-"));
    assert.equal(ordinary.length, scenario === "pr-plan-only" ? 0 : 1, scenario);
    for (const { spec } of ordinary) assert.ok(!spec.templates.some(({ name }) => name === "job-ecr"), scenario);
  }
  const names = (scenario) => workflowsOf(dispatch(scenario)).map(({ metadata }) => metadata.name);
  assert.deepEqual(names("pr-plan"), names("pr-plan"));
  assert.doesNotMatch(dispatch("pr-plan-duplicate"), /^(WORKFLOW|CHECK) /m);
});

test("a plan job on a pull request not authored by the OWNER starts no plan", () => {
  const output = dispatch("pr-plan-member");
  assert.ok(!workflowsOf(output).some(({ metadata }) => metadata.name.startsWith("tf-plan-")));
  const plan = checksOf(output).find(({ name }) => name === "terraform / aws-ecr-repos");
  assert.equal(plan.conclusion, "skipped");
  assert.match(plan.output.summary, /not MEMBER/);
});

test("a plan job for a key without pr_plan, or in another repository, fails validation and starts nothing", () => {
  for (const scenario of ["pr-plan-unknown", "pr-plan-otherrepo"]) {
    const output = dispatch(scenario);
    assert.doesNotMatch(output, /^WORKFLOW /m, scenario);
    const checks = checksOf(output);
    assert.deepEqual(checks.map(({ name, conclusion }) => [name, conclusion]), [["argo / config", "failure"]], scenario);
    assert.match(checks[0].output.summary, /jobs\.ecr\.plan: .* is not a deploy with pr_plan/, scenario);
  }
});

const plannedOf = (output) => Object.fromEntries(workflowsOf(output).filter(({ metadata }) => metadata.name.startsWith("tf-plan-"))
  .map(({ spec }) => [spec.workflowTemplateRef.name, spec.arguments.parameters.find(({ name }) => name === "local_source").value]));
const planChecksOf = (output) => checksOf(output).filter(({ name }) => name.startsWith("terraform / ")).map(({ name }) => name).sort();

test("plan: changed gives each affected pr_plan deploy its own check and tf-plan Workflow and ignores other deploys", () => {
  const output = dispatch("pr-plan-changed");
  assert.deepEqual(plannedOf(output), { "tf-plan-aws-ecr-repos": "false", "tf-plan-aws-ecr-rustybouncer": "false" });
  assert.deepEqual(planChecksOf(output), ["terraform / aws-ecr-repos", "terraform / aws-ecr-rustybouncer"]);
  for (const { metadata } of workflowsOf(output)) assert.match(metadata.name, /^tf-plan-aws-ecr-(repos|rustybouncer)-[a-f0-9]{7}-[a-f0-9]{12}$/);
  assert.doesNotMatch(output, /aws-vpc|aws_vpc/);
});

test("plan: changed plans every deploy of a changed Panfactum module with the pull request module source", () => {
  assert.deepEqual(plannedOf(dispatch("pr-plan-changed-source")), { "tf-plan-aws-ecr-repos": "true", "tf-plan-aws-ecr-rustybouncer": "true" });
  assert.deepEqual(plannedOf(dispatch("pr-plan-changed-both")), { "tf-plan-aws-ecr-repos": "true", "tf-plan-aws-ecr-rustybouncer": "true" },
    "an explicit plan of the same key adds no second Workflow and keeps the module source");
});

test("plan: changed on a pull request that touches no pr_plan deploy starts no Workflow and posts no check", () => {
  const output = dispatch("pr-plan-changed-none");
  assert.doesNotMatch(output, /^(WORKFLOW|CHECK) /m);
});
