#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 ]]; then
  echo "Usage: $0 <kube-context> <namespace> <slack_app.yaml>" >&2
  exit 2
fi

sops decrypt --output-type json "$3" |
  jq -ce --arg namespace "$2" '
    .slack_app |
    {bot_token, signing_secret} |
    if all(.[]; type == "string" and length > 0) then
      {apiVersion: "v1", kind: "Secret", type: "Opaque",
       metadata: {name: "slack-app", namespace: $namespace},
       data: map_values(@base64)}
    else error("Invalid Slack App credential fields") end' |
  kubectl --context "$1" --namespace "$2" apply --server-side --force-conflicts --field-manager=homelab-cicd-sops -f -
