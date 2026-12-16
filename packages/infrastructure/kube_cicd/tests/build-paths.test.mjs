import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { resolveBuildPaths } from "../scripts/build-paths.mjs";

const build = { context: "apps/go-crud", dockerfile: "apps/go-crud/Dockerfile" };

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

