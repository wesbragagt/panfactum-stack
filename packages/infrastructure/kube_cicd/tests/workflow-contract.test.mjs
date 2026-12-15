import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { changedPlans, matchesWorkflow, resolveBuildPaths, validateWorkflow } from "../scripts/workflow-contract.mjs";

const build = {
  context: "apps/go-crud",
  dockerfile: "apps/go-crud/Dockerfile",
  platforms: ["linux/amd64", "linux/arm64"],
};
const workflow = {
  name: "go-crud",
  on: { push: { branches: ["main"], paths: ["apps/go-crud/**"] } },
  jobs: { test: { image: "golang", steps: [{ run: "go test ./..." }] } },
};
const event = { name: "push", ref: "refs/heads/main", sha: "a".repeat(40) };

test("matches push workflows by branch and path filters", async () => {
  assert.deepEqual(validateWorkflow(workflow), []);
  assert.ok(await matchesWorkflow(workflow, event, async () => ["apps/go-crud/sub/file.go"]));
  assert.ok(await matchesWorkflow(workflow, event, async () => ["apps/go-crud/Dockerfile"]));
  assert.ok(await matchesWorkflow(workflow, event, async () => null));
  assert.equal(await matchesWorkflow(workflow, event, async () => ["apps/other/file.go"]), false);
  assert.equal(await matchesWorkflow(workflow, { ...event, ref: "refs/heads/demo" }, async () => assert.fail()), false);
  assert.equal(await matchesWorkflow(workflow, { name: "pull_request" }, async () => assert.fail()), false);
});

test("rejects template tags and names the field", () => {
  const job = { image: "alpine", env: { A: "x" }, resources: { cpu: "1" }, steps: [{ name: "n", run: "true" }] };
  const fields = {
    "jobs.test.image": (j, v) => { j.image = v; },
    "jobs.test.env.A": (j, v) => { j.env.A = v; },
    "jobs.test.resources.cpu": (j, v) => { j.resources.cpu = v; },
    "jobs.test.steps[0].name": (j, v) => { j.steps[0].name = v; },
    "jobs.test.steps[0].run": (j, v) => { j.steps[0].run = v; },
  };
  for (const [field, set] of Object.entries(fields)) {
    for (const value of ["{{workflow.name}}", "a {{=sprig.repeat('a',3)}} b"]) {
      const copy = structuredClone(job);
      set(copy, value);
      const errors = validateWorkflow({ ...workflow, jobs: { test: copy } }).filter((e) => e.includes("{{"));
      assert.equal(errors.length, 1, `${field}: ${errors.join("\n")}`);
      assert.ok(errors[0].startsWith(`${field}: must not contain "{{"`), errors[0]);
    }
  }
  assert.deepEqual(validateWorkflow({ ...workflow, jobs: { test: { ...job, steps: [{ run: "echo '{ {x} }' ${HOME}" }] } } }), []);
});

test("rejects a build job and points to the trusted_build.images module input", () => {
  for (const publish of [{ build }, { build, needs: ["test"] }, { build: null }]) {
    const errors = validateWorkflow({ ...workflow, jobs: { ...workflow.jobs, publish } });
    assert.equal(errors.length, 1, errors.join("\n"));
    assert.match(errors[0], /^jobs\.publish\.build: .*trusted_build\.images/);
  }
});

test("resolves regular checkout paths and rejects every selected symlink component", (t) => {
  const root = mkdtempSync(join(tmpdir(), "cicd-build-contract-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "apps", "go-crud"), { recursive: true });
  writeFileSync(join(root, build.dockerfile), "FROM scratch\n");
  symlinkSync("apps", join(root, "linked-apps"));
  symlinkSync("apps/go-crud/Dockerfile", join(root, "Linkedfile"));
  symlinkSync(tmpdir(), join(root, "outside"));
  assert.deepEqual(resolveBuildPaths(root, build), {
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

test("a plan job names one pr_plan deploy, takes no other keys and runs only on pull_request", () => {
  const pr = { name: "infra", on: { pull_request: {} }, jobs: { ecr: { plan: "aws-ecr-repos" } } };
  const keys = ["aws-ecr-repos"];
  const errors = (doc, allowed = keys) => validateWorkflow(doc, allowed).join("\n");
  assert.deepEqual(validateWorkflow(pr, keys), []);
  assert.deepEqual(validateWorkflow({ ...pr, jobs: { tf: { plan: "changed" } } }, keys), []);
  assert.match(errors({ ...pr, jobs: { tf: { plan: "changed" } } }, []), /^jobs\.tf\.plan: "changed" is not a deploy with pr_plan; allowed: none$/);
  assert.match(errors(pr, []), /^jobs\.ecr\.plan: "aws-ecr-repos" is not a deploy with pr_plan; allowed: none$/);
  assert.match(errors({ ...pr, jobs: { ecr: { plan: "other" } } }), /^jobs\.ecr\.plan: "other" is not a deploy with pr_plan/);
  assert.match(errors({ ...pr, jobs: { ecr: { plan: "aws-ecr-repos", image: "alpine" } } }), /^jobs\.ecr: unknown key "image"$/);
  assert.match(errors({ ...pr, jobs: { ecr: { plan: "aws-ecr-repos", needs: [] } } }), /^jobs\.ecr: unknown key "needs"$/);
  assert.match(errors({ ...pr, on: { pull_request: {}, push: null } }), /^jobs\.ecr\.plan: plan jobs run only on pull_request/);
  assert.match(errors({ ...pr, jobs: { a: { plan: "aws-ecr-repos" }, b: { plan: "aws-ecr-repos" } } }), /^jobs\.b\.plan: .*another job/);
  assert.match(errors({ ...pr, jobs: { ecr: { plan: "aws-ecr-repos" }, t: { needs: ["ecr"], image: "alpine", steps: [{ run: "true" }] } } }),
    /^jobs\.t\.needs: "ecr" is a plan job/);
});

const repoFiles = {
  "environments/global.yaml": {},
  "environments/prod/environment.yaml": {},
  "environments/prod/us-east-2/region.yaml": {},
  "environments/prod/us-east-2/ecr/module.yaml": {},
  "environments/prod/us-east-2/ecr_extra/module.yaml": { module: "aws_ecr_repos" },
  "environments/prod/us-east-2/vpc/module.yaml": { module: "aws_ecr_repos" },
  "environments/prod/us-east-2/region_module/module.yaml": {},
};
const deploys = {
  "ecr": "environments/prod/us-east-2/ecr",
  "ecr-extra": "environments/prod/us-east-2/ecr_extra",
};
const plansFor = (files, files_ = repoFiles, chosen = deploys) => changedPlans({
  deploys: chosen, files, stackPath: "forks/panfactum", readYaml: async (path) => files_[path] ?? null,
});

test("plan: changed selects a pr_plan deploy whose tf_apply_dir changed, without the PR module source", async () => {
  assert.deepEqual(await plansFor(["environments/prod/us-east-2/ecr/module.yaml"]), [["ecr", false]]);
  assert.deepEqual(await plansFor(["environments/prod/us-east-2/ecr_more/module.yaml", "environments/prod/us-east-2/ecr"]), []);
});

test("plan: changed selects every deploy whose Panfactum module changed, with the PR module source", async () => {
  const files = ["forks/panfactum/packages/infrastructure/aws_ecr_repos/README.md"];
  assert.deepEqual(await plansFor(files, { ...repoFiles, "environments/prod/us-east-2/ecr/module.yaml": { module: "aws_ecr_repos" } }), [["ecr", true], ["ecr-extra", true]]);
  assert.deepEqual(await plansFor(files), [["ecr-extra", true]], "the directory name is the module only without a module key");
  assert.deepEqual(await plansFor(["forks/panfactum/packages/infrastructure/ecr/main.tf"]), [["ecr", true]]);
  assert.deepEqual(await plansFor(["forks/panfactum/packages/infrastructure/aws_ecr_repos_v2/main.tf", "forks/other/packages/infrastructure/aws_ecr_repos/main.tf"]), []);
});

test("plan: changed reads module from the nearest parent YAML and lets module.yaml win, as panfactum.hcl does", async () => {
  const files = ["forks/panfactum/packages/infrastructure/kube_x/main.tf"];
  const only = { r: "environments/prod/us-east-2/region_module" };
  assert.deepEqual(await plansFor(files, { ...repoFiles, "environments/prod/us-east-2/region.yaml": { module: "kube_x" } }, only), [["r", true]]);
  assert.deepEqual(await plansFor(files, { ...repoFiles, "environments/prod/us-east-2/region.yaml": {}, "environments/global.yaml": { module: "kube_x" } }, only), [["r", true]]);
  assert.deepEqual(await plansFor(files, { ...repoFiles, "environments/prod/environment.yaml": { module: "kube_y" }, "environments/environment.yaml": { module: "kube_x" } }, only), [],
    "the nearest environment.yaml wins");
  assert.deepEqual(await plansFor(files, { ...repoFiles, "environments/prod/us-east-2/region_module/region.yaml": { module: "kube_x" } }, only), [],
    "Terragrunt starts the parent search above the module directory");
  assert.deepEqual(await plansFor(files, { ...repoFiles, "environments/global.yaml": { module: "kube_x" }, "environments/prod/us-east-2/region_module/module.yaml": { module: "kube_y" } }, only), []);
});

test("plan: changed selects nothing when the pull request touches no pr_plan deploy", async () => {
  assert.deepEqual(await plansFor(["README.md", "environments/prod/us-east-2/vpc/terragrunt.hcl"]), []);
  assert.deepEqual(await plansFor([]), []);
});
