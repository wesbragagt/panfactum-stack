import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { repoToken, request } from "./github.mjs";

const { GITHUB_REPOSITORY: repo, GITHUB_SHA: sha } = process.env;
const token = await repoToken(repo, { contents: "read" });
const res = await request(`/repos/${repo}/tarball/${sha}`, { token, raw: true });
if (!res.ok) throw new Error(`tarball ${repo}@${sha}: ${res.status}`);
writeFileSync("/tmp/source.tar.gz", Buffer.from(await res.arrayBuffer()));
const tar = spawnSync("tar", ["-xzf", "/tmp/source.tar.gz", "--strip-components=1", "-C", "/workspace"], { stdio: "inherit" });
if (tar.status !== 0) process.exit(1);
console.log(`Checked out ${repo}@${sha}`);
