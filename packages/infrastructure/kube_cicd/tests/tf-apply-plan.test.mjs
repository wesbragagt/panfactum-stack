import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const planLog = [
  "12:00:00.000 INFO   Downloading providers",
  "OpenTofu used the selected providers to generate the following execution plan.",
  '  # aws_a.one will be created',
  '  + resource "aws_a" "one" {',
  '      + "a" = (sensitive value)',
  "12:00:01.000 INFO   still running",
  "Plan: 1 to add, 0 to change, 0 to destroy.",
].join("\n");

// Runs tf-apply.sh with stub binaries. Every file the stubs and the script write lands in one temp directory.
function run(mode, { cached = false, env = {} } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "tf-apply-"));
  const bin = join(dir, "bin");
  mkdirSync(join(dir, "repo"), { recursive: true });
  mkdirSync(bin);
  const calls = join(dir, "calls.log");
  const stub = (name, body) => { writeFileSync(join(bin, name), `#!/usr/bin/env bash\necho "${name} $*" >> ${calls}\n${body}\n`); chmodSync(join(bin, name), 0o755); };
  stub("terragrunt", `[[ $1 == plan ]] && { echo "init args: \${TF_CLI_ARGS_init:-none}"; printf '%s\\n' '${planLog}'; exit 2; }; exit 0`);
  stub("aws", `[[ $4 == cp && $6 != - ]] && { ${cached ? "printf cache; exit 0" : "exit 1"}; }; cat >/dev/null; exit 0`);
  stub("tar", "exit 0");
  stub("git", "exit 0");
  stub("timeout", "exit 0");
  stub("kubectl", "exit 0");
  stub("vault", "echo token");
  // The script writes to fixed /tmp and /work paths, so the copy redirects them into the sandbox.
  const script = readFileSync(new URL("../scripts/tf-apply.sh", import.meta.url), "utf8").replaceAll("/tmp/", `${dir}/`).replaceAll("/work/repo", `${dir}/repo`);
  writeFileSync(join(dir, "tf-apply.sh"), script);
  const result = spawnSync("bash", [join(dir, "tf-apply.sh"), mode], {
    encoding: "utf8", cwd: dir,
    env: { PATH: `${bin}:${process.env.PATH}`, AWS_CONFIG_FILE: `${dir}/aws/config`, TF_PLUGIN_CACHE_DIR: `${dir}/cache`, PROVIDER_CACHE: "s3://bucket/cache",
      DEPLOY_KEY: "ecr", APPLY_TIMEOUT: "900s", AWS_ROLE_ARN: "arn", AWS_WEB_IDENTITY_TOKEN_FILE: "tok", RUNNER_IDENTITY: "id", VAULT_ROLE: "r",
      KUBERNETES_SERVICE_HOST: "h", ...env },
  });
  return { dir, result, calls: readFileSync(calls, "utf8").split("\n").filter(Boolean) };
}

test("apply runs terragrunt apply -auto-approve under a SIGINT timeout and never plans", () => {
  const { result, calls } = run("apply");
  assert.equal(result.status, 0, result.stderr);
  assert.ok(calls.includes("timeout --signal=INT --kill-after=2m 900s terragrunt apply -auto-approve -no-color --non-interactive"), calls.join("\n"));
  assert.ok(!calls.some((call) => /^terragrunt plan/.test(call)));
});

test("apply saves the provider cache only when it was not restored, and plans never save it", () => {
  const upload = (calls) => calls.filter((call) => /^aws .* cp .* - s3:\/\/bucket\/cache\/ecr-/.test(call));
  assert.equal(upload(run("apply").calls).length, 1);
  assert.equal(upload(run("apply", { cached: true }).calls).length, 0);
  assert.equal(upload(run("plan").calls).length, 0);
});

test("plan writes no plan file and prints only the tofu plan text block", () => {
  const { dir, result, calls } = run("plan", { env: { PLAN_TEXT: "true" } });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(calls.some((call) => call.startsWith("terragrunt plan ") && !/-out/.test(call)), calls.join("\n"));
  const block = result.stdout.match(/===== cicd plan begin =====\n([\s\S]*)\n===== cicd plan end =====\n/)[1];
  assert.match(block, /^OpenTofu used the selected providers/);
  assert.match(block, /\(sensitive value\)/);
  assert.doesNotMatch(block, /INFO/);
  assert.equal(readFileSync(join(dir, "summary"), "utf8"), "Plan: 1 to add, 0 to change, 0 to destroy.");
  assert.ok(!readdirSync(dir).includes("tfplan"));
});

test("local_source plans source Panfactum modules from the clone through module.user.yaml and may upgrade the lock file", () => {
  const local = run("plan", { env: { LOCAL_SOURCE: "true", PF_STACK_LOCAL_PATH: "/work/repo/forks/panfactum" } });
  assert.equal(local.result.status, 0, local.result.stderr);
  assert.equal(readFileSync(join(local.dir, "module.user.yaml"), "utf8"), "pf_stack_version: local\npf_stack_local_path: /work/repo/forks/panfactum\n");
  assert.match(local.result.stdout, /init args: -upgrade/);
  for (const value of ["false", "True", ""]) {
    const pinned = run("plan", { env: { LOCAL_SOURCE: value, PF_STACK_LOCAL_PATH: "/work/repo/forks/panfactum" } });
    assert.ok(!readdirSync(pinned.dir).includes("module.user.yaml"), value);
    assert.match(pinned.result.stdout, /init args: none/, value);
  }
});
