import assert from "node:assert/strict";
import { test } from "node:test";
import { affectedDeploys } from "../scripts/select.mjs";

const infra = "forks/panfactum/packages/infrastructure";
const repo = {
  "environments/homelab/us-east-2/cicd/terragrunt.hcl": 'terraform {\n  source = "${get_repo_root()}/forks/panfactum/packages/infrastructure//kube_cicd"\n}\n',
  "environments/homelab/us-east-2/ecr/terragrunt.hcl": "terraform {\n  source = include.panfactum.locals.pf_stack_source\n}\n",
  "environments/homelab/us-east-2/ecr/module.yaml": "module: aws_ecr_repos\n",
  [`${infra}/kube_cicd/main.tf`]: 'module "namespace" {\n  source = "../kube_namespace"\n}\n',
  [`${infra}/kube_namespace/main.tf`]: 'module "labels" {\n  source = "../kube_labels"\n}\nmodule "remote" {\n  source = "git::https://example/x"\n}\n',
  [`${infra}/kube_labels/main.tf`]: "",
  [`${infra}/aws_ecr_repos/main.tf`]: "",
};
const read = async (path) => repo[path] ?? null;
const list = async (dir) => Object.keys(repo).filter((path) => path.startsWith(`${dir}/`) && !path.slice(dir.length + 1).includes("/")).map((path) => path.split("/").pop());
const deploys = {
  cicd: { dir: "environments/homelab/us-east-2/cicd" },
  ecr: { dir: "environments/homelab/us-east-2/ecr", paths: ["apps/registry/**"] },
  other: { dir: "environments/homelab/us-west-2/other" },
};
const select = (...files) => affectedDeploys({ deploys, files, stackPath: "forks/panfactum", read, list });

test("a change in a deploy directory selects only that deploy", async () => {
  assert.deepEqual(await select("environments/homelab/us-east-2/ecr/terragrunt.hcl"), [["ecr", false]]);
});

test("settings YAML selects the deploys below its directory, and panfactum.hcl and providers select every deploy", async () => {
  assert.deepEqual(await select("environments/homelab/us-east-2/region.yaml"), [["cicd", false], ["ecr", false]]);
  assert.deepEqual(await select("environments/homelab/us-west-2/region.yaml"), [["other", false]]);
  assert.deepEqual(await select("environments/homelab/environment.yaml"), [["cicd", false], ["ecr", false], ["other", false]]);
  assert.deepEqual(await select("environments/homelab/us-east-2/notes.yaml"), []);
  assert.deepEqual(await select("environments/panfactum.hcl"), [["cicd", false], ["ecr", false], ["other", false]]);
  assert.deepEqual(await select("environments/providers/aws.tftpl"), [["cicd", false], ["ecr", false], ["other", false]]);
});

test("a deploy's paths globs select it", async () => {
  assert.deepEqual(await select("apps/registry/policy.json"), [["ecr", false]]);
  assert.deepEqual(await select("apps/other/policy.json"), []);
});

test("a change in the sourced module or any local module it reaches selects the deploy with its own source", async () => {
  for (const module of ["kube_cicd", "kube_namespace", "kube_labels"]) {
    assert.deepEqual(await select(`${infra}/${module}/vars.tf`), [["cicd", false]], module);
  }
  assert.deepEqual(await select(`${infra}/kube_unrelated/main.tf`), []);
});

test("a change in the Panfactum module of a pinned caller selects it with the pull request module source", async () => {
  assert.deepEqual(await select(`${infra}/aws_ecr_repos/main.tf`), [["ecr", true]]);
  assert.deepEqual(await select(`${infra}/aws_ecr_repos/main.tf`, "environments/homelab/us-east-2/ecr/module.yaml"), [["ecr", true]]);
});
