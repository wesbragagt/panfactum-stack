import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const guard = new URL("../scripts/on-main.sh", import.meta.url).pathname;
const git = (cwd, ...args) => spawnSync("git", ["-c", "user.name=t", "-c", "user.email=t@example", ...args], { cwd, encoding: "utf8" });

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "on-main-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const repo = join(root, "src");
  mkdirSync(repo);
  git(repo, "init", "-q", "-b", "main");
  git(repo, "commit", "-q", "--allow-empty", "-m", "on main");
  const onMain = git(repo, "rev-parse", "HEAD").stdout.trim();
  git(repo, "checkout", "-q", "-b", "feature");
  git(repo, "commit", "-q", "--allow-empty", "-m", "off main");
  const offMain = git(repo, "rev-parse", "HEAD").stdout.trim();
  git(repo, "checkout", "-q", "main");
  return { root, url: `file://${repo}`, onMain, offMain };
}

test("the guard passes a commit on main and rejects one on another branch", (t) => {
  const { url, onMain, offMain } = fixture(t);
  const run = (sha) => spawnSync("sh", [guard, url, sha], { encoding: "utf8" });
  assert.equal(run(onMain).status, 0);
  const rejected = run(offMain);
  assert.notEqual(rejected.status, 0);
  assert.match(rejected.stderr, new RegExp(`Deploys run only from main: commit ${offMain} is not on main`));
  for (const bad of ["main", onMain.slice(0, 7), ""]) assert.notEqual(run(bad).status, 0, bad);
});

test("tf-apply clone fails at the guard for a commit that is not on main, before fetching it", (t) => {
  const { root, url, onMain, offMain } = fixture(t);
  const bin = join(root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "pf"), "#!/bin/sh\nexit 0\n");
  chmodSync(join(bin, "pf"), 0o755);
  writeFileSync(join(root, "token"), "unused");
  const script = readFileSync(new URL("../scripts/tf-apply.sh", import.meta.url), "utf8")
    .replaceAll("/cicd-scripts/on-main.sh", guard).replaceAll("/github/token", join(root, "token"));
  const clone = (sha) => {
    const work = mkdtempSync(join(root, "work-"));
    const result = spawnSync("bash", ["-c", `PATH=${bin}:$PATH\n${script}`, "tf-apply.sh", "clone"], {
      cwd: work, encoding: "utf8", env: { PATH: process.env.PATH, REPO_URL: url, GIT_SHA: sha },
    });
    return { ...result, cloned: existsSync(join(work, "repo")) };
  };
  const rejected = clone(offMain);
  assert.notEqual(rejected.status, 0);
  assert.match(rejected.stderr, /Deploys run only from main/);
  assert.equal(rejected.cloned, false);
  const accepted = clone(onMain);
  assert.equal(accepted.status, 0, accepted.stderr);
  assert.match(accepted.stdout, new RegExp(`Checked out ${onMain}`));
});
