import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createBuildRequest, createsImage, matchesWorkflow, resolveBuildPaths, validateWorkflow } from "../scripts/workflow-contract.mjs";

const build = {
  context: "apps/go-crud",
  dockerfile: "apps/go-crud/Dockerfile",
  platforms: ["linux/amd64", "linux/arm64"],
};
const workflow = {
  name: "go-crud-image",
  on: { push: { branches: ["main"], paths: ["apps/go-crud/**"] } },
  jobs: { publish: { build } },
};
const sha = "a".repeat(40);
const event = { name: "push", ref: "refs/heads/main", sha };
const repo = "wesbragagt/homelab";
const accountId = "123456789012";
const repository = accountId + ".dkr.ecr.us-east-2.amazonaws.com/team/go-crud";
const file = ".argo/workflows/go-crud-image.yaml";
const project = { repository_url: repository };
const request = (overrides = {}) => createBuildRequest({
  repo, event, file, job: "publish", build, projects: { [repo]: project }, accountId, ...overrides,
});

test("accepts a push build and its existing branch and path filters", async () => {
  assert.deepEqual(validateWorkflow(workflow), []);
  assert.ok(createsImage(workflow));
  assert.ok(await matchesWorkflow(workflow, event, async () => ["apps/go-crud/sub/file.go"]));
  assert.ok(await matchesWorkflow(workflow, event, async () => ["apps/go-crud/Dockerfile"]));
  assert.ok(await matchesWorkflow(workflow, event, async () => null));
  assert.equal(await matchesWorkflow(workflow, event, async () => ["apps/other/file.go"]), false);
  assert.equal(await matchesWorkflow(workflow, { ...event, ref: "refs/heads/demo" }, async () => assert.fail()), false);
  assert.equal(await matchesWorkflow(workflow, { name: "pull_request" }, async () => assert.fail()), false);
});

test("accepts build jobs in PR workflows that also push, and rejects multiple build jobs and runner overrides", () => {
  assert.deepEqual(validateWorkflow({ ...workflow, on: { ...workflow.on, pull_request: null } }), []);
  assert.match(validateWorkflow({ ...workflow, on: { pull_request: null } }).join("\n"), /push trigger/);
  assert.match(validateWorkflow({ ...workflow, jobs: { ...workflow.jobs, another: { build } } }).join("\n"), /one image/);
  assert.match(validateWorkflow({ ...workflow, jobs: { publish: { build, docker: true, steps: [] } } }).join("\n"), /unknown key "docker"/);
  assert.match(validateWorkflow({ ...workflow, jobs: { publish: { build, needs: {} } } }).join("\n"), /list of job names/);
});

test("rejects invalid build paths, target platforms and output fields", () => {
  for (const path of ["", "/tmp", "../out", "apps/../other", "apps//api", "apps\\api", "apps/./api", ".git", "apps/with space", "apps/\n"]) {
    assert.match(validateWorkflow({ ...workflow, jobs: { publish: { build: { ...build, context: path } } } }).join("\n"), /build.context/);
  }
  for (const platforms of ["linux/amd64", [], ["linux/arm"], ["linux/amd64", "linux/amd64"]]) {
    assert.match(validateWorkflow({ ...workflow, jobs: { publish: { build: { ...build, platforms } } } }).join("\n"), /build.platforms/);
  }
  assert.match(validateWorkflow({ ...workflow, jobs: { publish: { build: { ...build, tag: "latest" } } } }).join("\n"), /unknown key "tag"/);
});

test("only pushes to main of a trusted repository resolve to a private same-account ECR SHA tag", () => {
  const selected = request();
  assert.equal(selected.sha, sha);
  assert.equal(selected.tag, sha);
  assert.equal(selected.repository, repository);
  assert.deepEqual(selected.platforms, build.platforms);
  assert.equal(request({ repo: "someone/homelab" }), null);
  assert.equal(request({ event: { ...event, name: "pull_request" } }), null);
  assert.equal(request({ event: { ...event, ref: "refs/heads/demo/another" } }), null);
  assert.equal(request({ event: { ...event, ref: "refs/heads/main/x" } }), null);
  assert.equal(request({ event: { ...event, ref: "refs/tags/release" } }), null);
  for (const invalidSha of [0, "", "0".repeat(40), "a".repeat(7), "g".repeat(40), "main", sha + "?ref=main"]) {
    assert.throws(() => request({ event: { ...event, sha: invalidSha } }), /full push SHA/);
  }
  for (const unsafe of ["docker.io/team/image", repository + ":latest", repository + "@sha256:abc", repository.replace(accountId, "987654321098")]) {
    assert.throws(() => request({ projects: { [repo]: { ...project, repository_url: unsafe } } }), /homelab account/);
  }
});

test("duplicate deliveries and retries use a stable publication identity", () => {
  const first = request();
  assert.match(first.id, /^image-[0-9a-f]{40}$/);
  assert.equal(request({ event: { ...event, before: "f".repeat(40) } }).id, first.id);
  assert.equal(request({ file: ".argo/workflows/other.yaml" }).id, first.id);
  assert.notEqual(request({ event: { ...event, sha: "b".repeat(40) } }).id, first.id);
});

test("resolves regular checkout paths and rejects every selected symlink component", (t) => {
  const root = mkdtempSync(join(tmpdir(), "cicd-build-contract-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "apps", "go-crud"), { recursive: true });
  writeFileSync(join(root, build.dockerfile), "FROM scratch\n");
  symlinkSync("apps", join(root, "linked-apps"));
  symlinkSync("apps/go-crud/Dockerfile", join(root, "Linkedfile"));
  symlinkSync(tmpdir(), join(root, "outside"));
  assert.deepEqual(resolveBuildPaths(root, request()), {
    context: join(root, build.context),
    dockerfile: join(root, build.dockerfile),
  });
  assert.equal(resolveBuildPaths(root, { ...build, context: "." }).context, root);
  assert.throws(() => resolveBuildPaths(root, { ...build, context: "linked-apps/go-crud" }), /Invalid checkout path/);
  assert.throws(() => resolveBuildPaths(root, { ...build, context: "outside" }), /Invalid checkout path/);
  assert.throws(() => resolveBuildPaths(root, { ...build, context: "apps/go-crud/Dockerfile" }), /Invalid checkout path/);
  assert.throws(() => resolveBuildPaths(root, { ...build, dockerfile: "linked-apps/go-crud/Dockerfile" }), /Invalid checkout path/);
  assert.throws(() => resolveBuildPaths(root, { ...build, dockerfile: "Linkedfile" }), /Invalid checkout path/);
  assert.throws(() => resolveBuildPaths(root, { ...build, dockerfile: "apps/go-crud" }), /Invalid checkout path/);
  assert.throws(() => resolveBuildPaths(root, { ...build, dockerfile: "../Dockerfile" }), /repository-relative/);
});
