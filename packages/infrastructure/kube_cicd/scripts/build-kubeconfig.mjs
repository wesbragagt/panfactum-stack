import { writeFileSync } from "node:fs";
import { join } from "node:path";

export function buildKubeconfig(directory) {
  const serviceAccount = "/var/run/secrets/kubernetes.io/serviceaccount";
  const path = join(directory, "kubeconfig");
  writeFileSync(path, JSON.stringify({
    apiVersion: "v1",
    kind: "Config",
    clusters: [{
      name: "cluster",
      cluster: { server: "https://kubernetes.default.svc", "certificate-authority": serviceAccount + "/ca.crt" },
    }],
    users: [{ name: "pod", user: { tokenFile: serviceAccount + "/token" } }],
    contexts: [{ name: "pod", context: { cluster: "cluster", user: "pod" } }],
    "current-context": "pod",
  }), { mode: 0o600 });
  return path;
}
