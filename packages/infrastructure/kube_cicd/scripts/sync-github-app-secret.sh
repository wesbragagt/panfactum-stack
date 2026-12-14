#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 ]]; then
  echo "Usage: $0 <kube-context> <namespace> <github_app.yaml>" >&2
  exit 2
fi

sops decrypt --output-type json "$3" |
  jq -ce --arg namespace "$2" '
    .github_app |
    {app_id, installation_id, private_key, webhook_secret} |
    if all(.[]; type == "string" and length > 0) then
      {apiVersion: "v1", kind: "Secret", type: "Opaque",
       metadata: {name: "github-app", namespace: $namespace},
       data: map_values(@base64)}
    else error("Invalid GitHub App credential fields") end' |
  kubectl --context "$1" --namespace "$2" apply --server-side --force-conflicts --field-manager=homelab-cicd-sops -f -
