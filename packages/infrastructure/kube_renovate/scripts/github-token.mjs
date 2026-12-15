import { createSign } from "node:crypto";

const b64 = (v) => Buffer.from(JSON.stringify(v)).toString("base64url");
const now = Math.floor(Date.now() / 1000);
// NOTE: iat is backdated 60 s to tolerate clock drift, as GitHub's JWT docs recommend.
const unsigned = `${b64({ alg: "RS256", typ: "JWT" })}.${b64({ iat: now - 60, exp: now + 540, iss: process.env.GITHUB_APP_ID })}`;
const jwt = `${unsigned}.${createSign("RSA-SHA256").update(unsigned).sign(process.env.GITHUB_APP_PRIVATE_KEY, "base64url")}`;

// NOTE: the installation token expires after 1 hour and is limited to the repositories Renovate scans.
const res = await fetch(`https://api.github.com/app/installations/${process.env.GITHUB_INSTALLATION_ID}/access_tokens`, {
  method: "POST",
  headers: { Authorization: `Bearer ${jwt}`, Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28" },
  body: JSON.stringify({ repositories: process.env.RENOVATE_REPOSITORIES.split(",").map((repo) => repo.split("/")[1]) }),
});
if (!res.ok) throw new Error(`POST access_tokens: ${res.status} ${await res.text()}`);
process.stdout.write((await res.json()).token);
