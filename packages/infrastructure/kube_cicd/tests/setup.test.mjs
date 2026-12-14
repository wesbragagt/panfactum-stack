import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const setup = new URL("../../wf_dockerfile_build/scripts/setup.sh", import.meta.url).pathname;
const sha = "b".repeat(40);

// Runs setup.sh with stub pf, aws and main-guard.sh, and returns the ordered call log.
function build(t, guardExit) {
  const root = mkdtempSync(join(tmpdir(), "setup-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const log = join(root, "calls.log");
  const bin = join(root, "bin");
  mkdirSync(bin);
  const stub = (name, body) => {
    writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`);
    chmodSync(join(bin, name), 0o755);
  };
  stub("pf", `echo pf >> ${log}\necho ${sha}`);
  stub("aws", `echo aws >> ${log}\nexit 1`);
  writeFileSync(join(root, "main-guard.sh"), `echo main-guard "$@" >> ${log}\nexit ${guardExit}\n`);
  writeFileSync(join(root, "setup.sh"), readFileSync(setup, "utf8")
    .replaceAll("/tmp/", `${root}/`)
    .replaceAll("/scripts/main-guard.sh", join(root, "main-guard.sh")));
  const result = spawnSync("bash", [join(root, "setup.sh")], {
    encoding: "utf8",
    env: { PATH: `${bin}:${process.env.PATH}`, CODE_REPO: "github.com/o/r", GIT_REF: "main", IMAGE_REPO: "r", IMAGE_REGION: "us-east-2" },
  });
  const calls = readFileSync(log, "utf8").split("\n").filter(Boolean);
  return { result, calls, root };
}

test("setup.sh runs the main guard on the resolved commit before the registry lookup", (t) => {
  const { result, calls } = build(t, 0);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(calls, ["pf", `main-guard https://github.com/o/r ${sha}`, "aws"]);
});

test("setup.sh stops at a failing main guard before writing the commit or querying the registry", (t) => {
  const { result, calls, root } = build(t, 1);
  assert.notEqual(result.status, 0);
  assert.deepEqual(calls, ["pf", `main-guard https://github.com/o/r ${sha}`]);
  assert.throws(() => readFileSync(join(root, "commit-hash")));
});
