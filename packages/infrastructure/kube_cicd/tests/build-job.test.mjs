import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const scripts = new URL("../scripts/", import.meta.url).pathname;
const sha = "a".repeat(40);

// Runs a copy of build-job.mjs with stub git, kubectl, on-main.sh and GitHub token, and returns the ordered call log.
function publish(t, guardExit) {
  const root = mkdtempSync(join(tmpdir(), "build-job-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const log = join(root, "calls.log");
  const bin = join(root, "bin");
  mkdirSync(bin);
  const stub = (name, body) => {
    writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`);
    chmodSync(join(bin, name), 0o755);
  };
  stub("kubectl", `echo kubectl "$@" >> ${log}
for a in "$@"; do [ "$prev" = "-f" ] && cat "$a" >> ${log}.pods; prev=$a; done`);
  stub("git", `echo git "$@" >> ${log}
for a in "$@"; do
  case "$a" in
    checkout) touch "$2/Dockerfile" ;;
    rev-parse) echo ${sha} ;;
    --output=*) : > "\${a#--output=}" ;;
  esac
done`);
  writeFileSync(join(root, "on-main.sh"), `echo on-main "$@" >> ${log}\nexit ${guardExit}\n`);
  cpSync(scripts, join(root, "scripts"), { recursive: true });
  writeFileSync(join(root, "scripts", "github.mjs"), 'export const repoToken = async () => "t";\nexport const request = async () => ({});\n');
  const job = join(root, "scripts", "build-job.mjs");
  writeFileSync(job, readFileSync(job, "utf8").replaceAll("/scripts/on-main.sh", join(root, "on-main.sh")));
  const result = spawnSync("node", [job], {
    encoding: "utf8",
    env: {
      PATH: `${bin}:${process.env.PATH}`,
      WORKFLOW_NAME: "wf",
      BUILD_REQUEST: JSON.stringify({ repo: "o/r", sha, context: ".", dockerfile: "Dockerfile", repository: "r", tag: "t", platforms: ["linux/amd64"] }),
      BUILD_CONFIG: JSON.stringify({ namespace: "ns", scripts: "s", image: "i", path: "/bin", client: "c", publisher: "p", role: "r", builder: { namespace: "b", statefulset: "b" } }),
    },
  });
  const calls = readFileSync(log, { encoding: "utf8", flag: "a+" }).split("\n").filter(Boolean);
  return { result, calls, pods: readFileSync(`${log}.pods`, { encoding: "utf8", flag: "a+" }) };
}

test("the trusted publisher runs the main guard with the repository and SHA before any builder pod", (t) => {
  const { calls } = publish(t, 0);
  assert.equal(calls[0], `on-main https://github.com/o/r.git ${sha}`);
  const firstPod = calls.findIndex((call) => call.startsWith("kubectl"));
  assert.ok(firstPod > 0, "builder pod was never created");
  assert.ok(calls.findIndex((call) => call.startsWith("on-main")) < firstPod);
});

test("the trusted publisher stops at a failing main guard before fetching source or starting a pod", (t) => {
  const { result, calls } = publish(t, 1);
  assert.notEqual(result.status, 0);
  assert.deepEqual(calls, [`on-main https://github.com/o/r.git ${sha}`]);
});

test("builder and publisher pods are never consolidated, replace a stale pod from an evicted coordinator, and find Node in the store", (t) => {
  const { calls, pods } = publish(t, 0);
  const podSpecs = pods.split("\n").filter(Boolean).map((line) => JSON.parse(line));
  assert.deepEqual(podSpecs.map(({ metadata }) => metadata.annotations["karpenter.sh/do-not-disrupt"]), ["true"]);
  const create = calls.findIndex((call) => / create -f /.test(call));
  assert.match(calls[create - 1], /delete pod image-[0-9a-f]{32}-builder --ignore-not-found --wait=true/);
  assert.ok(calls.some((call) => call.includes("/nix/store/*-nodejs-22.22.0/bin/node")));
  assert.ok(!calls.some((call) => / exec .* -- node /.test(call)));
});
