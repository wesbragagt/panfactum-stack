import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const sha = (text) => createHash("sha256").update(text).digest("hex");

function fixture(t, mode, platforms = "linux/amd64,linux/arm64") {
  const dir = mkdtempSync(join(tmpdir(), "image-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, "bin");
  const layout = join(dir, "layout");
  mkdirSync(bin);
  mkdirSync(join(layout, "blobs/sha256"), { recursive: true });
  function blob(value) {
    const body = JSON.stringify(value);
    const hash = sha(body);
    writeFileSync(join(layout, "blobs/sha256", hash), body);
    return "sha256:" + hash;
  }
  const manifests = ["amd64", "arm64"].map((architecture) => {
    const config = blob({ os: "linux", architecture });
    const digest = blob({ config: { digest: config } });
    return { digest, platform: { os: "linux", architecture } };
  });
  writeFileSync(join(dir, "index"), JSON.stringify({ manifests }));
  const archive = spawnSync("tar", ["-cf", "-", "-C", layout, "."]);
  assert.equal(archive.status, 0);
  writeFileSync(join(bin, "aws"), `#!/bin/sh
case "$2" in
  describe-repositories) echo "${mode === "mutable" ? "MUTABLE" : "IMMUTABLE"}";;
  get-login-password) echo SECRET-PASSWORD;;
  *) exit 1;;
esac
`, { mode: 0o755 });
  writeFileSync(join(bin, "skopeo"), `#!/bin/sh
case "$1" in
  login) read -r secret; test "$secret" = SECRET-PASSWORD;;
  copy)
    touch "$FIXTURE/copied"
    case "$MODE" in
      interrupted) touch "$FIXTURE/published"; exit 1;;
      registry-error) exit 1;;
      *) touch "$FIXTURE/published";;
    esac;;
  inspect)
    for arg in "$@"; do last=$arg; done
    case "$last" in
      oci-archive:*) cat "$FIXTURE/index";;
      *@sha256:*) cat "$FIXTURE/layout/blobs/sha256/${'${last##*:}'}";;
      *)
        case "$MODE" in
          other) echo unrelated;;
          existing) cat "$FIXTURE/index";;
          *) test -f "$FIXTURE/published" && cat "$FIXTURE/index";;
        esac;;
    esac;;
esac
`, { mode: 0o755 });
  const result = spawnSync("sh", [new URL("../scripts/reconcile-image.sh", import.meta.url).pathname,
    "123456789012.dkr.ecr.us-east-2.amazonaws.com/test", "abc", platforms, "trusted-role"], {
    input: archive.stdout, encoding: "utf8",
    env: { ...process.env, PATH: bin + ":" + process.env.PATH, FIXTURE: dir, MODE: mode,
      AWS_ROLE_ARN: "trusted-role", AWS_WEB_IDENTITY_TOKEN_FILE: join(dir, "index") },
  });
  assert.doesNotMatch(result.stdout + result.stderr, /SECRET-PASSWORD/);
  const copied = () => readFileSync(join(dir, "copied"), "utf8");
  return { result, copied };
}

for (const mode of ["new", "existing", "interrupted"]) {
  test(`verifies publication when registry state is ${mode}`, (t) => {
    const { result, copied } = fixture(t, mode);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Verified linux\/amd64 sha256:/);
    assert.match(result.stdout, /Verified linux\/arm64 sha256:/);
    assert.match(result.stdout, /Published .* sha256:/);
    if (mode === "existing") assert.throws(copied, { code: "ENOENT" });
    else assert.equal(copied(), "");
  });
}

for (const mode of ["mutable", "other", "registry-error"]) {
  test(`fails publication for ${mode}`, (t) => {
    const { result, copied } = fixture(t, mode);
    assert.notEqual(result.status, 0);
    assert.doesNotMatch(result.stdout, /Published/);
    if (mode !== "registry-error") assert.throws(copied, { code: "ENOENT" });
  });
}

test("rejects an incomplete platform index before upload", (t) => {
  const { result, copied } = fixture(t, "new", "linux/amd64");
  assert.notEqual(result.status, 0);
  assert.throws(copied, { code: "ENOENT" });
});
