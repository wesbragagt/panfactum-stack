import { writeFileSync } from "node:fs";
import { repoToken, request } from "./github.mjs";
import { parse } from "./yaml.mjs";

const SETTINGS = /^(global|environment|region|module)(\.user)?\.yaml$/;
const under = (path, dir) => dir === "" || path === dir || path.startsWith(`${dir}/`);

function glob(pattern) {
  let re = "";
  for (let i = 0; i < pattern.length; i++) {
    const c = pattern[i];
    if (c === "*" && pattern[i + 1] === "*") {
      re += pattern[i + 2] === "/" ? "(?:.*/)?" : ".*";
      i += pattern[i + 2] === "/" ? 2 : 1;
    } else if (c === "*") re += "[^/]*";
    else if (c === "?") re += "[^/]";
    else re += c.replace(/[.+^${}()|[\]\\]/g, "\\$&");
  }
  return new RegExp(`^${re}$`);
}

// NOTE: panfactum.hcl merges these files from every parent directory of the module and renders environments/providers templates.
function readsConfig(file, dir) {
  if (file === "environments/panfactum.hcl" || under(file, "environments/providers")) return true;
  const slash = file.lastIndexOf("/");
  return SETTINGS.test(file.slice(slash + 1)) && under(dir, slash < 0 ? "" : file.slice(0, slash));
}

async function readYaml(read, path) {
  const text = await read(path);
  if (text === null) return null;
  // NOTE: panfactum.hcl wraps yamldecode in try(), so an unreadable or non-mapping file contributes no vars.
  try {
    const vars = parse(text);
    return vars !== null && typeof vars === "object" && !Array.isArray(vars) ? vars : {};
  } catch {
    return {};
  }
}

// NOTE: mirrors environments/panfactum.hcl: module = vars.module or the directory name, where vars merges the nearest
// global.yaml, environment.yaml and region.yaml above the directory (Terragrunt find_in_parent_folders) and its module.yaml.
async function moduleName(dir, read) {
  const parts = dir.split("/");
  const parents = parts.slice(0, -1).map((_, i) => parts.slice(0, parts.length - 1 - i).join("/")).concat("");
  const vars = {};
  for (const name of ["global.yaml", "environment.yaml", "region.yaml"]) {
    for (const parent of parents) {
      const found = await readYaml(read, parent ? `${parent}/${name}` : name);
      if (found !== null) {
        Object.assign(vars, found);
        break;
      }
    }
  }
  Object.assign(vars, await readYaml(read, `${dir}/module.yaml`) ?? {});
  return typeof vars.module === "string" ? vars.module : parts.at(-1);
}

// NOTE: a caller that sources ${get_repo_root()}/<path>//<module> runs that checkout; any other caller runs the pinned
// pf_stack_version, so its changes show only in a plan that sources the Panfactum modules from the pull request.
async function moduleDirs(dir, stackPath, read, list) {
  const source = (await read(`${dir}/terragrunt.hcl`) ?? "").match(/\$\{get_repo_root\(\)\}\/([A-Za-z0-9_./-]+?)\/\/([A-Za-z0-9_-]+)/);
  const pinned = !source;
  const queue = [source ? `${source[1]}/${source[2]}` : `${stackPath}/packages/infrastructure/${await moduleName(dir, read)}`];
  const dirs = new Set();
  while (queue.length) {
    const module = queue.pop();
    if (dirs.has(module)) continue;
    dirs.add(module);
    const parent = module.slice(0, module.lastIndexOf("/"));
    for (const name of (await list(module)).filter((n) => n.endsWith(".tf"))) {
      for (const [, sibling] of (await read(`${module}/${name}`) ?? "").matchAll(/source\s*=\s*"\.\.\/([A-Za-z0-9_-]+)"/g)) {
        queue.push(`${parent}/${sibling}`);
      }
    }
  }
  return { dirs, pinned };
}

// NOTE: read(path) returns the file text or null; list(dir) returns the entry names, empty for a missing directory.
// Returns [key, localSource] per affected deploy; localSource is true when a pinned caller's Panfactum module changed.
export async function affectedDeploys({ deploys, files, stackPath, read, list }) {
  const moduleFiles = files.filter((f) => !f.startsWith("environments/"));
  const affected = [];
  for (const [key, { dir, paths = [] }] of Object.entries(deploys)) {
    const direct = files.some((f) => under(f, dir) || readsConfig(f, dir) || paths.some((p) => glob(p).test(f)));
    let localSource = false;
    let modules = false;
    if (moduleFiles.length) {
      const { dirs, pinned } = await moduleDirs(dir, stackPath, read, list);
      modules = moduleFiles.some((f) => [...dirs].some((d) => under(f, d)));
      localSource = modules && pinned;
    }
    if (direct || modules) affected.push([key, localSource]);
  }
  return affected;
}

export function githubReader(repo, sha, token) {
  const cache = new Map();
  const contents = (path) => {
    if (!cache.has(path)) {
      const encoded = path.split("/").map(encodeURIComponent).join("/");
      cache.set(path, request(`/repos/${repo}/contents/${encoded}?ref=${sha}`, { token, raw: true }).then(async (res) => {
        if (res.status === 404) return null;
        if (!res.ok) throw new Error(`read ${path}: ${res.status}`);
        return res.json();
      }));
    }
    return cache.get(path);
  };
  return {
    read: async (path) => {
      const body = await contents(path);
      return body && !Array.isArray(body) && body.type === "file" ? Buffer.from(body.content ?? "", "base64").toString("utf8") : null;
    },
    list: async (dir) => {
      const body = await contents(dir);
      return Array.isArray(body) ? body.filter((e) => e.type === "file").map((e) => e.name) : [];
    },
  };
}

// NOTE: tf-apply runs this as its first step; a manual run without before_sha, or a new branch, always applies.
if (process.argv[1]?.endsWith("/select.mjs")) {
  const { GITHUB_REPOSITORY: repo, GIT_SHA: sha, BEFORE_SHA: before = "", DEPLOY, STACK_PATH } = process.env;
  let affected = true;
  if (/^[0-9a-f]{40}$/.test(before) && !/^0+$/.test(before)) {
    const token = await repoToken(repo, { contents: "read" });
    const changed = (await request(`/repos/${repo}/compare/${before}...${sha}`, { token })).files ?? [];
    // NOTE: the compare API lists at most 300 files, so a longer list may miss this deploy's changes.
    if (changed.length < 300) {
      const files = changed.flatMap((f) => [f.filename, ...(f.previous_filename ? [f.previous_filename] : [])]);
      const { read, list } = githubReader(repo, sha, token);
      affected = (await affectedDeploys({ deploys: JSON.parse(DEPLOY), files, stackPath: STACK_PATH, read, list })).length > 0;
    }
  }
  console.log(affected ? `${sha} affects this deploy` : `${sha} does not affect this deploy; nothing to apply`);
  writeFileSync("/tmp/affected", String(affected));
}
