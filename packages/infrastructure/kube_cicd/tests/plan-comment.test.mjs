import assert from "node:assert/strict";
import { test } from "node:test";
import { errorTail, extractBlock, MAX_CHARS, parseChanges, planMarker, renderPlan, toDiff, upsertComment } from "../scripts/plan-comment.mjs";

const base = { key: "aws-ecr-repos", dir: "homelab / us-east-2 / aws_ecr_repos", sha: "a".repeat(40), detailsUrl: "https://argo.example/wf" };
const changes = { rows: [
  { address: "aws_a.one", action: "create" }, { address: "aws_a.two", action: "update" },
  { address: "aws_a.three", action: "destroy" }, { address: "aws_a.four", action: "replace" },
] };

test("toDiff moves markers to column 0, maps ~ and -/+ to !, and keeps the indentation", () => {
  const out = toDiff([
    '  # aws_a.b will be updated in-place', '  ~ resource "aws_a" "b" {', "        id = 1", '      + "tag" = "true"',
    '      - "old" = "x"', '-/+ resource "aws_a" "c" {', "  # (1 unchanged attribute hidden)",
  ].join("\n")).split("\n");
  assert.deepEqual(out, [
    '  # aws_a.b will be updated in-place', '!   resource "aws_a" "b" {', "        id = 1", '+       "tag" = "true"',
    '-       "old" = "x"', '! resource "aws_a" "c" {', "  # (1 unchanged attribute hidden)",
  ]);
});

test("a plan renders the header, count table, resource rows, folded diff and footer", () => {
  const body = renderPlan({ ...base, summary: "Plan: 1 to add, 1 to change, 1 to destroy.", plan: '  + "a" = 1', changes, durationMs: 65000 });
  assert.ok(body.startsWith(`${planMarker("aws-ecr-repos")}\n\n### Terraform plan\n\n\`aws-ecr-repos\` · \`homelab / us-east-2 / aws_ecr_repos\``));
  assert.match(body, /\*\*Plan successful\*\* · Plan: 1 to add/);
  assert.match(body, /\| 🟢 To create \| 🟠 To update \| 🔴 To destroy \| 🟣 To replace \|\n\|:-:\|:-:\|:-:\|:-:\|\n\| \+1 \| ~1 \| -1 \| 1 \|/);
  assert.match(body, /```diff\n\+ aws_a\.one {3}create\n! aws_a\.two {3}update\n- aws_a\.three {3}destroy\n! aws_a\.four {3}replace\n```/);
  assert.match(body, /<details><summary>View Terraform plan \(4 resources\)<\/summary>\n\n```diff\n\+   "a" = 1\n```\n\n<\/details>/);
  assert.match(body, /---\nDuration 1m 5s · Commit `aaaaaaa` · \[View it on Argo\]\(<https:\/\/argo\.example\/wf>\)\n$/);
});

test("output over the limit is cut on a line boundary with a note and the Argo link", () => {
  const plan = Array.from({ length: 5000 }, (_, i) => `  + "line${i}" = "value"`).join("\n");
  const body = renderPlan({ ...base, summary: "Plan: 1 to add, 0 to change, 0 to destroy.", plan, changes });
  assert.ok(body.length <= MAX_CHARS, String(body.length));
  assert.match(body, /_Output truncated at 60000 characters\. See the full plan in \[Argo\]\(<https:\/\/argo\.example\/wf>\)\._/);
  const lines = body.split("\n").filter((line) => line.startsWith('+   "line'));
  assert.ok(lines.length > 1000 && lines.length < 5000);
  assert.ok(lines.every((line) => line.endsWith('"value"')));
  assert.match(body, /Commit `aaaaaaa`/);
});

test("no changes gets a short body without a table or details", () => {
  const body = renderPlan({ ...base, summary: "No changes.", plan: undefined, changes: { rows: [] } });
  assert.match(body, /\*\*No changes\*\*/);
  assert.match(body, /No changes\. Your infrastructure matches the configuration\./);
  assert.doesNotMatch(body, /<details>|To create/);
  assert.ok(body.length < 600);
});

test("a failed plan posts the error tail without timestamps", () => {
  const log = ["15:57:11.263 INFO   noise", ...Array.from({ length: 60 }, (_, i) => `15:57:27.186 STDERR tofu: Error number ${i}`)].join("\n");
  const body = renderPlan({ ...base, error: errorTail(log) });
  assert.match(body, /\*\*Plan failed\*\*/);
  assert.match(body, /<summary>Last lines of the log<\/summary>\n\n```\nError number 20\n/);
  assert.match(body, /Error number 59\n```/);
  assert.doesNotMatch(body, /15:57|Error number 19\n|To create|noise/);
});

test("log blocks: the last block wins, and parseChanges reads the address and action of each resource heading", () => {
  const log = "===== cicd plan begin =====\nfake\n===== cicd plan end =====\nx\n===== cicd plan begin =====\nreal\n===== cicd plan end =====\n";
  assert.equal(extractBlock(log, "plan"), "real");
  assert.equal(extractBlock("===== cicd plan begin =====\nno end", "plan"), undefined);
  const plan = [
    '  # aws_a.one will be created', '  + resource "aws_a" "one" {', '  # module.m.aws_a.two["k"] will be updated in-place',
    '  # aws_a.three will be destroyed', '  # aws_a.four must be replaced', '  # aws_a.five will be replaced, as requested',
    '  # data.aws_b.c will be read during apply', '  # aws_a.six has moved to aws_a.seven', '      # (2 unchanged attributes hidden)',
  ].join("\n");
  assert.deepEqual(parseChanges(plan).rows, [
    { address: "aws_a.one", action: "create" }, { address: 'module.m.aws_a.two["k"]', action: "update" },
    { address: "aws_a.three", action: "destroy" }, { address: "aws_a.four", action: "replace" }, { address: "aws_a.five", action: "replace" },
  ]);
});

function fakeGithub(initial) {
  const calls = [];
  const comments = [...initial];
  globalThis.fetch = async (url, options = {}) => {
    const { pathname, searchParams } = new URL(url);
    calls.push(`${options.method} ${pathname}`);
    if (options.method === "GET") {
      const page = Number(searchParams.get("page"));
      return Response.json(comments.slice((page - 1) * 100, page * 100));
    }
    if (options.method === "PATCH") return Response.json({ html_url: "https://github.com/o/r/pull/1#issuecomment-" + pathname.split("/").at(-1) });
    return Response.json({ html_url: "https://github.com/o/r/pull/1#issuecomment-new" });
  };
  return calls;
}

const mine = (id, body, app = 7) => ({ id, body, performed_via_github_app: { id: app } });
const args = { repo: "o/r", token: "t", number: 1, key: "k", appId: "7", body: "new" };

test("upsertComment updates the App's comment with the marker, on any page", async () => {
  const filler = Array.from({ length: 100 }, (_, i) => mine(i + 1000, "other"));
  const calls = fakeGithub([...filler, mine(55, `${planMarker("k")}\nold`)]);
  assert.match(await upsertComment(args), /issuecomment-55$/);
  assert.deepEqual(calls.filter((c) => !c.startsWith("GET")), ["PATCH /repos/o/r/issues/comments/55"]);
});

test("upsertComment creates the comment when none matches, and ignores other keys and other authors", async () => {
  const calls = fakeGithub([mine(1, `${planMarker("other")}\nx`), mine(2, `${planMarker("k")}\nforged`, 99)]);
  assert.match(await upsertComment(args), /issuecomment-new$/);
  assert.deepEqual(calls.filter((c) => !c.startsWith("GET")), ["POST /repos/o/r/issues/1/comments"]);
});

test("a source-change plan says it used the pull request module source; other plans do not", () => {
  const summary = "No changes.";
  assert.match(renderPlan({ ...base, summary, localSource: true }), /\n\nPlanned with pull request module source, so the plan also shows any difference between the pinned pf_stack_version/);
  assert.doesNotMatch(renderPlan({ ...base, summary }), /pull request module source/);
});
