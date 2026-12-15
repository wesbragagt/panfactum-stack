import { lstatSync, realpathSync } from "node:fs";
import { join } from "node:path";

const SHA = /^(?!0{40}$)[0-9a-f]{40}$/;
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

// NOTE: Argo substitutes {{...}} and evaluates {{=expr}} in every template string inside the workflow controller and has no escape syntax, so a value from a repository file must never carry one.
export function findTemplateTags(value, path, allowed = []) {
  if (typeof value === "string") {
    return value.includes("{{") && !allowed.includes(value) ? [path] : [];
  }
  if (value === null || typeof value !== "object") return [];
  return Object.entries(value).flatMap(([key, child]) => [
    ...findTemplateTags(key, `${path} key "${key}"`, allowed),
    ...findTemplateTags(child, Array.isArray(value) ? `${path}[${key}]` : `${path}.${key}`, allowed),
  ]);
}

export const DISPATCH_TAGS = ["{{workflow.name}}", "{{workflow.status}}"];

function unknownKeys(obj, allowed, where, errors) {
  for (const key of Object.keys(obj ?? {})) if (!allowed.includes(key)) errors.push(`${where}: unknown key "${key}"`);
}

function isStringList(v) {
  return Array.isArray(v) && v.every((s) => typeof s === "string");
}

export const CHANGED_PLAN = "changed";

// NOTE: planKeys are the deploy keys with pr_plan; a plan job becomes its own tf-plan-<key> Workflow, so it takes no other keys.
// `plan: changed` expands in dispatch to the pr_plan deploys that the pull request affects.
export function validateWorkflow(doc, planKeys = []) {
  const errors = [];
  const planned = new Set();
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
  for (const [name, job] of Object.entries(jobs)) {
    const where = `jobs.${name}`;
    if (!NAME.test(name)) errors.push(`${where}: job names use lowercase letters, digits and '-'`);
    if (!isMapping(job)) {
      errors.push(`${where}: mapping required`);
      continue;
    }
    for (const tagged of findTemplateTags(job, where)) {
      errors.push(`${tagged}: must not contain "{{"; Argo would evaluate it in the workflow controller`);
    }
    if (job.needs !== undefined && !isStringList(job.needs)) {
      errors.push(`${where}.needs: list of job names`);
    } else {
      for (const need of job.needs ?? []) {
        if (!Object.hasOwn(jobs, need)) errors.push(`${where}.needs: unknown job "${need}"`);
        else if (isMapping(jobs[need]) && Object.hasOwn(jobs[need], "plan")) errors.push(`${where}.needs: "${need}" is a plan job, which runs in its own Workflow`);
      }
    }
    if (Object.hasOwn(job, "plan")) {
      unknownKeys(job, ["plan"], where, errors);
      const allowed = planKeys.length ? [CHANGED_PLAN, ...planKeys] : [];
      if (!allowed.includes(job.plan)) {
        errors.push(`${where}.plan: ${JSON.stringify(job.plan)} is not a deploy with pr_plan; allowed: ${allowed.join(", ") || "none"}`);
      } else if (planned.has(job.plan)) {
        errors.push(`${where}.plan: "${job.plan}" is planned by another job in this file`);
      }
      planned.add(job.plan);
      if (doc.on?.push !== undefined) errors.push(`${where}.plan: plan jobs run only on pull_request; remove on.push`);
      continue;
    }
    if (Object.hasOwn(job, "build")) {
      errors.push(`${where}.build: workflow files cannot publish images; declare the image in the kube_cicd input trusted_build.images`);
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

// NOTE: mirrors environments/panfactum.hcl: module = vars.module or the directory name, where vars merges the nearest
// global.yaml, environment.yaml and region.yaml above the directory (Terragrunt find_in_parent_folders) and its module.yaml.
async function moduleOf(dir, readYaml) {
  const parts = dir.split("/");
  const parents = parts.slice(0, -1).map((_, i) => parts.slice(0, parts.length - 1 - i).join("/")).concat("");
  const vars = {};
  for (const name of ["global.yaml", "environment.yaml", "region.yaml"]) {
    for (const parent of parents) {
      const found = await readYaml(parent ? `${parent}/${name}` : name);
      if (found !== null) {
        Object.assign(vars, found);
        break;
      }
    }
  }
  Object.assign(vars, await readYaml(`${dir}/module.yaml`) ?? {});
  return typeof vars.module === "string" ? vars.module : parts.at(-1);
}

// NOTE: readYaml(path) returns null for a missing file and a mapping, possibly empty, for an existing one.
// Returns [key, localSource] for each deploy whose directory changed (localSource false) or whose Panfactum module changed under stackPath (true).
export async function changedPlans({ deploys, files, stackPath, readYaml }) {
  const prefix = `${stackPath}/packages/infrastructure/`;
  const modules = new Set(files.filter((f) => f.startsWith(prefix)).map((f) => f.slice(prefix.length).split("/")[0]));
  const plans = [];
  for (const [key, dir] of Object.entries(deploys)) {
    const localSource = modules.size > 0 && modules.has(await moduleOf(dir, readYaml));
    if (localSource || files.some((f) => f.startsWith(`${dir}/`))) plans.push([key, localSource]);
  }
  return plans;
}
