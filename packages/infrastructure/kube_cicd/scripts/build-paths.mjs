import { lstatSync, realpathSync } from "node:fs";
import { join } from "node:path";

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
