import { createSign } from "node:crypto";

const b64 = (v) => Buffer.from(typeof v === "string" ? v : JSON.stringify(v)).toString("base64url");

function appJwt() {
  const now = Math.floor(Date.now() / 1000);
  // NOTE: iat is backdated 60 s to tolerate clock drift, as GitHub's JWT docs recommend.
  const unsigned = `${b64({ alg: "RS256", typ: "JWT" })}.${b64({ iat: now - 60, exp: now + 540, iss: process.env.GITHUB_APP_ID })}`;
  return `${unsigned}.${createSign("RSA-SHA256").update(unsigned).sign(process.env.GITHUB_APP_PRIVATE_KEY, "base64url")}`;
}

export async function request(path, { token, method = "GET", body, raw = false } = {}) {
  const res = await fetch(path.startsWith("https://") ? path : `https://api.github.com${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": "2022-11-28",
      ...(body ? { "Content-Type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (raw) return res;
  if (!res.ok) throw new Error(`${method} ${path}: ${res.status} ${await res.text()}`);
  return res.status === 204 ? null : res.json();
}

// NOTE: installation token limited to one repository and the given permissions; it expires after 1 hour.
export async function repoToken(repository, permissions) {
  const { token } = await request(`/app/installations/${process.env.GITHUB_INSTALLATION_ID}/access_tokens`, {
    token: appJwt(),
    method: "POST",
    body: { repositories: [repository.split("/")[1]], permissions },
  });
  return token;
}
