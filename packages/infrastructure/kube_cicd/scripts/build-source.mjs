import { spawnSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { resolveBuildPaths } from "./workflow-contract.mjs";
import { buildKubeconfig } from "./build-kubeconfig.mjs";

const build = JSON.parse(process.argv[2]);
const checkout = mkdtempSync("/tmp/source-");
const configDir = mkdtempSync("/tmp/kube-");
const tar = spawnSync("tar", ["-xf", "/tmp/source.tar", "-C", checkout], { stdio: "inherit" });
if (tar.status !== 0) throw new Error("Could not extract verified source archive");
const { context, dockerfile } = resolveBuildPaths(checkout, build);
const result = spawnSync("sh", ["/scripts/run-buildkit.sh", context, dockerfile, build.platforms.join(","), "/tmp/image.oci"], {
  stdio: ["ignore", "inherit", "inherit"],
  env: { ...process.env, KUBECONFIG: buildKubeconfig(configDir) },
});
process.exitCode = result.status ?? 1;
