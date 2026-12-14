import { createSign } from "node:crypto";
import { writeFileSync } from "node:fs";

const b64 = (v) => Buffer.from(JSON.stringify(v)).toString("base64url");
const now = Math.floor(Date.now() / 1000);
// NOTE: iat is backdated 60 s to tolerate clock drift, as GitHub's JWT docs recommend.
const unsigned = `${b64({ alg: "RS256", typ: "JWT" })}.${b64({ iat: now - 60, exp: now + 540, iss: process.env.GITHUB_APP_ID })}`;
const jwt = `${unsigned}.${createSign("RSA-SHA256").update(unsigned).sign(process.env.GITHUB_APP_PRIVATE_KEY, "base64url")}`;

const res = await fetch(`https://api.github.com/app/installations/${process.env.GITHUB_INSTALLATION_ID}/access_tokens`, {
  method: "POST",
  headers: { Authorization: `Bearer ${jwt}`, Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28" },
  // NOTE: scoped to the one code repository with read access; GitHub expires it after 1 hour.
  body: JSON.stringify({ repositories: [process.env.CODE_REPO.split("/")[2]], permissions: { contents: "read" } }),
});
if (!res.ok) throw new Error(`GitHub App token request failed: ${res.status} ${await res.text()}`);
writeFileSync("/tmp/github_token", (await res.json()).token, { mode: 0o600 });
console.log("Minted a GitHub App installation token");
