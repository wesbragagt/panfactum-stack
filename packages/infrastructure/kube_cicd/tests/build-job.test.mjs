import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const scripts = new URL("../scripts/", import.meta.url).pathname;
const sha = "a".repeat(40);

// Runs a copy of build-job.mjs with stub git, kubectl, on-main.sh and GitHub API, and returns the ordered call log.
function publish(t, guardExit, { createFails = false } = {}) {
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
for a in "$@"; do [ "$prev" = "-f" ] && cat "$a" >> ${log}.pods && echo >> ${log}.pods; prev=$a; done
case " $* " in *" sha256sum /tmp/image.oci "*) echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/image.oci" ;; esac
${createFails ? 'case " $* " in *" create "*) exit 1 ;; esac' : ""}`);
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
  writeFileSync(join(root, "scripts", "github.mjs"), `import { appendFileSync } from "node:fs";
export const repoToken = async () => "t";
export const request = async (path, { method = "GET", body } = {}) => {
  appendFileSync(${JSON.stringify(log)}, "github " + method + " " + path + " " + JSON.stringify(body ?? null) + "\\n");
  return { id: 7 };
};
`);
  const job = join(root, "scripts", "build-job.mjs");
  writeFileSync(job, readFileSync(job, "utf8").replaceAll("/scripts/on-main.sh", join(root, "on-main.sh")));
  const result = spawnSync("node", [job], {
    encoding: "utf8",
    env: {
      PATH: `${bin}:${process.env.PATH}`,
      WORKFLOW_NAME: "wf",
      GIT_SHA: sha,
      DETAILS_URL: "https://argo.example/workflows/cicd/wf",
      BUILD_REQUEST: JSON.stringify({ name: "app", repo: "o/r", context: ".", dockerfile: "Dockerfile", repository: "r", platforms: ["linux/amd64"] }),
      BUILD_CONFIG: JSON.stringify({ namespace: "ns", scripts: "s", image: "i", client: "c", publisher: "p", role: "r", builder: { namespace: "b", statefulset: "b" } }),
    },
  });
  const calls = readFileSync(log, { encoding: "utf8", flag: "a+" }).split("\n").filter(Boolean);
  return { result, calls, pods: readFileSync(`${log}.pods`, { encoding: "utf8", flag: "a+" }) };
}

const checkCalls = (calls) => calls.filter((call) => call.startsWith("github ") && call.includes("/check-runs")).map((call) => {
  const [, method, path, body] = call.match(/^github (\S+) (\S+) (.*)$/);
  return { method, path, body: JSON.parse(body) };
});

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
  assert.deepEqual(calls.filter((call) => !call.startsWith("github DELETE /installation/token")), [`on-main https://github.com/o/r.git ${sha}`]);
});

test("builder and publisher pods are never consolidated, replace a stale pod from an evicted coordinator, and find Node in the store", (t) => {
  const { calls, pods } = publish(t, 0);
  const podSpecs = pods.split("\n").filter(Boolean).map((line) => JSON.parse(line));
  assert.deepEqual(podSpecs.map(({ metadata }) => metadata.annotations["karpenter.sh/do-not-disrupt"]), ["true", "true"]);
  const create = calls.findIndex((call) => / create -f /.test(call));
  assert.match(calls[create - 1], /delete pod image-[0-9a-f]{32}-builder --ignore-not-found --wait=true/);
  assert.ok(calls.some((call) => call.includes("/nix/store/*-nodejs-22.22.0/bin/node")));
  assert.ok(!calls.some((call) => / exec .* -- node /.test(call)));
});

test("the pushed commit shows an in-progress check after the guard and the published image when done", (t) => {
  const { result, calls } = publish(t, 0);
  assert.equal(result.status, 0, result.stderr);
  const checks = checkCalls(calls);
  assert.deepEqual(checks.map(({ method, path }) => [method, path]), [["POST", "/repos/o/r/check-runs"], ["PATCH", "/repos/o/r/check-runs/7"]]);
  assert.ok(calls.findIndex((call) => call.startsWith("on-main")) < calls.findIndex((call) => call.includes("/check-runs")));
  for (const { body } of checks) {
    assert.equal(body.name, "trusted-build / app");
    assert.equal(body.head_sha, sha);
  }
  assert.equal(checks[0].body.status, "in_progress");
  assert.deepEqual([checks[1].body.status, checks[1].body.conclusion], ["completed", "success"]);
  assert.match(checks[1].body.output.summary, new RegExp(`Published \`r:${sha}\``));
});

test("a failed trusted build completes its check run as a failure", (t) => {
  const { result, calls } = publish(t, 0, { createFails: true });
  assert.notEqual(result.status, 0);
  const checks = checkCalls(calls);
  assert.deepEqual([checks.at(-1).method, checks.at(-1).body.conclusion], ["PATCH", "failure"]);
  assert.match(checks.at(-1).body.output.summary, /kubectl failed/);
});

test("the trusted-build template starts Node from a Nix store path of either architecture", () => {
  const source = readFileSync(new URL("../trusted_build.tf", import.meta.url), "utf8");
  const [shell, flag, script] = JSON.parse(source.match(/command = (\["sh", "-ec", ".*build-job\.mjs.*"\])$/m)[1]);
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
