import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const SECRET = "hunter2-plaintext-secret";
const json = JSON.stringify({
  terraform_version: "1.9.1",
  resource_changes: [
    { address: "aws_a.one", change: { actions: ["create"], after: { password: SECRET } } },
    { address: "aws_a.two", change: { actions: ["no-op"] } },
    { address: "aws_a.three", change: { actions: ["delete", "create"], before: { password: SECRET } } },
  ],
});

// Runs tf-apply.sh in plan mode with stub binaries. Every file the stubs and the script write lands in one temp directory.
function run(planText, env = {}) {
  const dir = mkdtempSync(join(tmpdir(), "tf-apply-plan-"));
  const bin = join(dir, "bin");
  spawnSync("mkdir", ["-p", bin]);
  const stub = (name, body) => { writeFileSync(join(bin, name), `#!/usr/bin/env bash\n${body}\n`); chmodSync(join(bin, name), 0o755); };
  stub("terragrunt", `case "$1" in
  plan) echo "init args: \${TF_CLI_ARGS_init:-none}"; echo "Plan: 2 to add, 0 to change, 1 to destroy."; exit 2;;
  show) if [[ " $* " == *" -json "* ]]; then echo '${json}'; else echo '${planText}'; fi;;
esac`);
  stub("kubectl", "exit 0");
  stub("vault", "echo token");
  // The script writes to fixed /tmp paths, so the stub redirects them through a sandboxed copy.
  const script = readFileSync(new URL("../scripts/tf-apply.sh", import.meta.url), "utf8").replaceAll("/tmp/", `${dir}/`).replaceAll("/work/tfplan", `${dir}/tfplan`);
  writeFileSync(join(dir, "tf-apply.sh"), script);
  const result = spawnSync("bash", [join(dir, "tf-apply.sh"), "plan"], {
    encoding: "utf8", cwd: dir,
    env: { PATH: `${bin}:${process.env.PATH}`, PLAN_TEXT: "true", AWS_CONFIG_FILE: `${dir}/aws/config`, TF_PLUGIN_CACHE_DIR: `${dir}/cache`,
      AWS_ROLE_ARN: "arn", AWS_WEB_IDENTITY_TOKEN_FILE: "tok", RUNNER_IDENTITY: "id", VAULT_ROLE: "r", KUBERNETES_SERVICE_HOST: "h", ...env },
  });
  return { dir, result };
}

test("plan mode prints the text block and a reduced changes block, never the show -json output", () => {
  const { dir, result } = run('  + "a" = (sensitive value)');
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /===== cicd plan begin =====\n  \+ "a" = \(sensitive value\)\n\n===== cicd plan end =====\n/);
  const block = result.stdout.match(/===== cicd changes begin =====\n(.*)\n===== cicd changes end =====\n/)[1];
  assert.deepEqual(JSON.parse(block), { version: "1.9.1", changes: [
    { address: "aws_a.one", actions: ["create"] }, { address: "aws_a.three", actions: ["delete", "create"] },
  ] });
  assert.doesNotMatch(result.stdout + result.stderr, new RegExp(SECRET));
  for (const file of readdirSync(dir, { recursive: true, withFileTypes: true }).filter((e) => e.isFile() && e.name !== "tf-apply.sh" && e.name !== "terragrunt")) {
    assert.doesNotMatch(readFileSync(join(file.parentPath, file.name), "utf8"), new RegExp(SECRET), `${file.name} holds the full JSON`);
  }
});

test("local_source plans source Panfactum modules from the clone through module.user.yaml and may upgrade the lock file", () => {
  const local = run("", { LOCAL_SOURCE: "true", PF_STACK_LOCAL_PATH: "/work/repo/forks/panfactum" });
  assert.equal(local.result.status, 0, local.result.stderr);
  assert.equal(readFileSync(join(local.dir, "module.user.yaml"), "utf8"), "pf_stack_version: local\npf_stack_local_path: /work/repo/forks/panfactum\n");
  assert.match(local.result.stdout, /init args: -upgrade/);
  for (const value of ["false", "True", ""]) {
    const pinned = run("", { LOCAL_SOURCE: value, PF_STACK_LOCAL_PATH: "/work/repo/forks/panfactum" });
    assert.ok(!readdirSync(pinned.dir).includes("module.user.yaml"), value);
    assert.match(pinned.result.stdout, /init args: none/, value);
  }
});
