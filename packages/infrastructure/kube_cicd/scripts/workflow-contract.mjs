import { createHash } from "node:crypto";
import { lstatSync, realpathSync } from "node:fs";
import { join } from "node:path";

const PLATFORMS = new Set(["linux/amd64", "linux/arm64"]);
const SHA = /^(?!0{40}$)[0-9a-f]{40}$/;
const ECR_REPOSITORY = /^(\d{12})\.dkr\.ecr\.[a-z]{2}(?:-[a-z0-9]+)+-\d+\.amazonaws\.com\/([a-z0-9]+(?:(?:\.|__?|-+)[a-z0-9]+)*(?:\/[a-z0-9]+(?:(?:\.|__?|-+)[a-z0-9]+)*)*)$/;
const isMapping = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

export function isCommitSha(value) {
  return typeof value === "string" && SHA.test(value);
}

function validPath(value, allowRoot) {
  if (typeof value !== "string" || value.length > 4096) return false;
  if (allowRoot && value === ".") return true;
  return value.split("/").every((part) =>
    /^[A-Za-z0-9_.-]+$/.test(part) && ![".", "..", ".git"].includes(part));
}

function validateBuild(build, where) {
  if (!isMapping(build)) return [`${where}: mapping required`];
  const errors = [];
  unknownKeys(build, ["context", "dockerfile", "platforms"], where, errors);
  if (!validPath(build.context, true)) errors.push(`${where}.context: repository-relative directory required`);
  if (!validPath(build.dockerfile, false)) errors.push(`${where}.dockerfile: repository-relative file required`);
  if (!Array.isArray(build.platforms) || !build.platforms.length ||
      build.platforms.some((platform) => !PLATFORMS.has(platform)) ||
      new Set(build.platforms).size !== build.platforms.length) {
    errors.push(`${where}.platforms: unique list of linux/amd64 and linux/arm64`);
  }
  return errors;
}

// NOTE: deploy jobs publish only for pushes to main; every other event runs the test jobs and skips them.
export const DEPLOY_SKIP_REASON = "Deploys run only from main.";
export const isDeployEvent = (event) => event?.name === "push" && event.ref === "refs/heads/main";

export function createsImage(doc) {
  return Object.values(doc.jobs).some((job) => Object.hasOwn(job, "build"));
}

export function createBuildRequest({ repo, event, file, job, build, projects, accountId }) {
  const project = Object.hasOwn(projects ?? {}, repo) ? projects[repo] : null;
  if (!isDeployEvent(event) || !project) return null;
  if (!isCommitSha(event.sha)) throw new Error("Image builds require a full push SHA");
  const errors = validateBuild(build, "build");
  if (errors.length) throw new Error(errors.join("\n"));

  const repository = project.repository_url;
  const destination = typeof repository === "string" && ECR_REPOSITORY.exec(repository);
  if (!destination || destination[1] !== accountId || destination[2].length < 2 || destination[2].length > 256) {
    throw new Error("Image builds require a private ECR repository in the homelab account");
  }
  const tag = event.sha;
  // NOTE: all deliveries targeting this ECR tag must contend for the same publication.
  const id = "image-" + createHash("sha256").update(`${repository}:${tag}`).digest("hex").slice(0, 40);
  return {
    id, repo, ref: event.ref, sha: event.sha, file, job, repository, tag,
    context: build.context, dockerfile: build.dockerfile, platforms: [...build.platforms],
  };
}

export function resolveBuildPaths(checkout, { context, dockerfile }) {
  if (!validPath(context, true) || !validPath(dockerfile, false)) {
    throw new Error("Build paths must be repository-relative");
  }
  const root = realpathSync(checkout);
  if (!lstatSync(root).isDirectory()) throw new Error("Build checkout must be a directory");
  const resolvePath = (relativePath, isDirectory) => {
    if (relativePath === ".") return root;
    let current = root;
    const parts = relativePath.split("/");
    for (const [index, part] of parts.entries()) {
      current = join(current, part);
      const stat = lstatSync(current);
      const needsDirectory = isDirectory || index < parts.length - 1;
      if (needsDirectory ? !stat.isDirectory() : !stat.isFile()) {
        throw new Error(`Invalid checkout path "${relativePath}"`);
      }
    }
    return current;
  };
  return {
    context: resolvePath(context, true),
    dockerfile: resolvePath(dockerfile, false),
  };
}

const MAX_CPU_MILLI = 2000;
const MAX_MEMORY_MI = 4096;
const NAME = /^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$/;

function cpuMilli(v) {
  const m = /^(\d+(?:\.\d+)?)(m?)$/.exec(String(v));
  return m && (m[2] ? Number(m[1]) : Number(m[1]) * 1000);
}
function memoryMi(v) {
  const m = /^(\d+)(Mi|Gi)$/.exec(String(v));
  return m && Number(m[1]) * (m[2] === "Gi" ? 1024 : 1);
}

function unknownKeys(obj, allowed, where, errors) {
  for (const key of Object.keys(obj ?? {})) if (!allowed.includes(key)) errors.push(`${where}: unknown key "${key}"`);
}

function isStringList(v) {
  return Array.isArray(v) && v.every((s) => typeof s === "string");
}

export function validateWorkflow(doc) {
  const errors = [];
  if (!isMapping(doc)) return ["file is not a YAML mapping"];
  unknownKeys(doc, ["name", "on", "jobs"], "top level", errors);
  if (typeof doc.name !== "string" || !NAME.test(doc.name)) errors.push("name: required, lowercase letters, digits and '-'");
  if (!isMapping(doc.on)) errors.push("on: required mapping");
  for (const [trigger, filter] of Object.entries(doc.on ?? {})) {
    if (!["pull_request", "push"].includes(trigger)) errors.push(`on: unknown event "${trigger}"`);
    if (filter === null) continue;
    if (!isMapping(filter)) {
      errors.push(`on.${trigger}: mapping or null`);
      continue;
    }
    unknownKeys(filter, ["branches", "paths"], `on.${trigger}`, errors);
    for (const key of ["branches", "paths"]) {
      if (filter?.[key] !== undefined && !isStringList(filter[key])) errors.push(`on.${trigger}.${key}: list of strings`);
    }
  }
  const jobs = doc.jobs;
  if (!isMapping(jobs) || !Object.keys(jobs).length) return [...errors, "jobs: at least one job"];
  let builds = 0;
  for (const [name, job] of Object.entries(jobs)) {
    const where = `jobs.${name}`;
    if (!NAME.test(name)) errors.push(`${where}: job names use lowercase letters, digits and '-'`);
    if (!isMapping(job)) {
      errors.push(`${where}: mapping required`);
      continue;
    }
    if (job.needs !== undefined && !isStringList(job.needs)) {
      errors.push(`${where}.needs: list of job names`);
    } else {
      for (const need of job.needs ?? []) if (!Object.hasOwn(jobs, need)) errors.push(`${where}.needs: unknown job "${need}"`);
    }
    if (Object.hasOwn(job, "build")) {
      builds++;
      unknownKeys(job, ["build", "needs"], where, errors);
      errors.push(...validateBuild(job.build, `${where}.build`));
      continue;
    }
    unknownKeys(job, ["image", "needs", "resources", "env", "steps", "docker"], where, errors);
    if (typeof job?.image !== "string" || !job.image) errors.push(`${where}.image: required`);
    if (job?.docker !== undefined && typeof job.docker !== "boolean") errors.push(where + ".docker: boolean");
    if (job?.docker === true && job.image !== "docker:28-cli") errors.push(where + ".image: Docker jobs require docker:28-cli");
    unknownKeys(job?.resources, ["cpu", "memory"], `${where}.resources`, errors);
    if (job?.resources?.cpu !== undefined && !(cpuMilli(job.resources.cpu) <= MAX_CPU_MILLI)) {
      errors.push(`${where}.resources.cpu: at most ${MAX_CPU_MILLI}m`);
    }
    if (job?.resources?.memory !== undefined && !(memoryMi(job.resources.memory) <= MAX_MEMORY_MI)) {
      errors.push(`${where}.resources.memory: Mi or Gi, at most ${MAX_MEMORY_MI}Mi`);
    }
    for (const [key, value] of Object.entries(job?.env ?? {})) {
      if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key) || typeof value !== "string") errors.push(`${where}.env.${key}: string value`);
    }
    if (!Array.isArray(job.steps) || !job.steps.length) {
      errors.push(`${where}.steps: at least one step`);
      continue;
    }
    for (const [i, step] of job.steps.entries()) {
      unknownKeys(step, ["name", "run"], `${where}.steps[${i}]`, errors);
      if (typeof step?.run !== "string") errors.push(`${where}.steps[${i}].run: required`);
    }
  }
  if (builds > 1) errors.push("jobs: a workflow can publish one image");
  if (builds && (!isMapping(doc.on) || !Object.hasOwn(doc.on, "push"))) {
    errors.push("on: build jobs require a push trigger");
  }
  const state = Object.create(null);
  const visit = (name, path) => {
    if (state[name] === "done") return;
    if (state[name] === "visiting") {
      errors.push(`jobs: dependency cycle ${[...path, name].join(" -> ")}`);
      return;
    }
    state[name] = "visiting";
    for (const need of jobs[name]?.needs ?? []) if (Object.hasOwn(jobs, need)) visit(need, [...path, name]);
    state[name] = "done";
  };
  if (!errors.length) for (const name of Object.keys(jobs)) visit(name, []);
  return errors;
}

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
const anyMatch = (patterns, values) => values.some((v) => patterns.some((p) => glob(p).test(v)));

export async function matchesWorkflow(doc, event, changed) {
  const filter = doc.on?.[event.name];
  if (filter === undefined) return false;
  const branch = ((event.name === "pull_request" ? event.baseRef : event.ref) ?? "").replace(/^refs\/heads\//, "");
  if (filter?.branches && !filter.branches.some((b) => glob(b).test(branch))) return false;
  if (filter?.paths) {
    const files = await changed();
    if (files && !anyMatch(filter.paths, files)) return false;
  }
  return true;
}
