import { request } from "./github.mjs";

// NOTE: GitHub rejects comment bodies over 65536 characters and check run text over 65535.
export const MAX_CHARS = 60000;
const MAX_ROWS = 200;

export const planMarker = (key) => `<!-- cicd-plan:${key} -->`;

// NOTE: pull request code can print its own markers during the plan, so the last block, which the plan step prints after Terraform exits, wins.
export function extractBlock(log, name) {
  const begin = `===== cicd ${name} begin =====\n`;
  const start = log.lastIndexOf(begin);
  if (start < 0) return undefined;
  const end = log.indexOf(`\n===== cicd ${name} end =====`, start);
  return end < 0 ? undefined : log.slice(start + begin.length, end);
}

const ACTIONS = { create: "+", update: "!", destroy: "-", replace: "!" };
const actionOf = (actions) => actions.length === 2 ? "replace" : actions[0] === "delete" ? "destroy" : actions[0];

// NOTE: only address and actions are copied, so a block that carried more of `show -json` would still never reach a comment.
export function parseChanges(block) {
  try {
    const { version, changes } = JSON.parse(block);
    const rows = changes.map(({ address, actions }) => ({ address: String(address), action: actionOf(actions) })).filter(({ action }) => action in ACTIONS);
    return { version: typeof version === "string" ? version : undefined, rows };
  } catch {
    return undefined;
  }
}

export function errorTail(log, lines = 40) {
  return log.split("\n").map((line) => line.replace(/^\d{2}:\d{2}:\d{2}\.\d{3} (?:STDOUT|STDERR|INFO|WARN|ERROR|DEBUG)\s+(?:tofu: ?)?/, ""))
    .filter((line) => line.trim()).slice(-lines).join("\n");
}

// NOTE: a diff block colors only lines that start with +, - or !, so the marker moves to column 0 and the indentation stays. ~ and -/+ become !, as in Atlantis.
export function toDiff(plan) {
  return plan.split("\n").map((line) => {
    const m = line.match(/^(\s*)(-\/\+|\+\/-|[+\-~])(\s.*)?$/);
    if (!m) return line;
    return `${m[2] === "+" || m[2] === "-" ? m[2] : "!"}${m[1]}${m[3] ?? ""}`;
  }).join("\n");
}

const duration = (ms) => ms >= 60000 ? `${Math.floor(ms / 60000)}m ${Math.round(ms % 60000 / 1000)}s` : `${Math.round(ms / 1000)}s`;
const fence = "```";

export function renderPlan({ key, dir, sha, detailsUrl, summary, plan, changes, durationMs, error, localSource, limit = MAX_CHARS }) {
  const failed = error !== undefined;
  const noChanges = !failed && summary === "No changes.";
  const status = failed ? "Plan failed" : noChanges ? "No changes" : "Plan successful";
  const count = { create: 0, update: 0, destroy: 0, replace: 0 };
  for (const { action } of changes?.rows ?? []) count[action]++;
  const cell = (n, sign) => n ? `${sign}${n}` : "0";
  const showRows = changes && !failed && !noChanges;

  const top = [
    planMarker(key),
    "### Terraform plan",
    `\`${key}\`${dir ? ` · \`${dir}\`` : ""}`,
    ...(localSource ? ["Planned with pull request module source, so the plan also shows any difference between the pinned pf_stack_version and the pull request's Panfactum modules."] : []),
    [`**${status}**`, !failed && !noChanges && summary?.slice(0, 300).replace(/[\r\n`*]/g, " ")].filter(Boolean).join(" · "),
    ...(showRows ? [
      "| 🟢 To create | 🟠 To update | 🔴 To destroy | 🟣 To replace |\n|:-:|:-:|:-:|:-:|\n" +
      `| ${cell(count.create, "+")} | ${cell(count.update, "~")} | ${cell(count.destroy, "-")} | ${cell(count.replace, "")} |`,
      `Resource changes\n\n${fence}diff\n` +
        changes.rows.slice(0, MAX_ROWS).map(({ address, action }) => `${ACTIONS[action]} ${address.replaceAll("`", "'")}   ${action}`).join("\n") +
        (changes.rows.length > MAX_ROWS ? `\n... ${changes.rows.length - MAX_ROWS} more` : "") + `\n${fence}`,
    ] : []),
  ].join("\n\n");
  const footer = "\n\n---\n" + [
    durationMs !== undefined && `Duration ${duration(durationMs)}`,
    `Commit \`${sha.slice(0, 7)}\``,
    changes?.version && `OpenTofu ${changes.version.replace(/[^0-9A-Za-z.+-]/g, "")}`,
    detailsUrl && `[View it on Argo](<${detailsUrl}>)`,
  ].filter(Boolean).join(" · ") + "\n";

  if (noChanges) return `${top}\n\nNo changes. Your infrastructure matches the configuration.${footer}`;
  if (!failed && plan === undefined) return `${top}\n\nThe plan text is unavailable. See the full log in Argo.${footer}`;

  const content = (failed ? error : toDiff(plan)).replaceAll(fence, "'''").trim();
  const label = failed ? "Last lines of the log" : `View Terraform plan (${changes ? changes.rows.length : "?"} resources)`;
  const wrap = (text) => `\n\n<details><summary>${label}</summary>\n\n${fence}${failed ? "" : "diff"}\n${text}\n${fence}\n\n</details>`;
  const note = `\n\n_Output truncated at ${limit} characters. See the full plan in [Argo](<${detailsUrl}>)._`;
  if ((top + wrap(content) + footer).length <= limit) return top + wrap(content) + footer;

  const budget = limit - (top + wrap("") + note + footer).length;
  const lines = (failed ? content.slice(-budget) : content.slice(0, budget)).split("\n");
  // NOTE: cut on a line boundary so a diff marker is never separated from its line.
  return top + wrap((failed ? lines.slice(1) : lines.slice(0, -1)).join("\n")) + note + footer;
}

export async function upsertComment({ repo, token, number, key, appId, body }) {
  const marker = planMarker(key);
  const base = `/repos/${repo}/issues`;
  for (let page = 1; ; page++) {
    const comments = await request(`${base}/${number}/comments?per_page=100&page=${page}`, { token });
    // NOTE: only the App's own comment is updated, so another user who copies the marker cannot capture the sticky comment.
    const found = comments.find((c) => c.body?.startsWith(marker) && String(c.performed_via_github_app?.id) === String(appId));
    if (found) return (await request(`${base}/comments/${found.id}`, { token, method: "PATCH", body: { body } })).html_url;
    if (comments.length < 100) break;
  }
  return (await request(`${base}/${number}/comments`, { token, method: "POST", body: { body } })).html_url;
}
