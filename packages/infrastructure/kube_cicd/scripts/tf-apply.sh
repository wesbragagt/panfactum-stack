#!/usr/bin/env bash
# Usage: tf-apply.sh <clone|clone-pr|plan|apply>. Plan and apply run in the module directory on the run's volume.
set -euo pipefail

if [[ $1 == clone || $1 == clone-pr ]]; then
  if [[ ! $GIT_SHA =~ ^[0-9a-f]{40}$ ]]; then
    echo "git_sha must be a full 40-character commit SHA, got '$GIT_SHA'" >&2
    exit 1
  fi
  # NOTE: clone-pr is for tf-plan-* templates, which run as the read-only tf-planner and never apply.
  if [[ $1 == clone ]]; then
    GIT_PASSWORD=$(cat /github/token) sh /cicd-scripts/on-main.sh "$REPO_URL" "$GIT_SHA"
  fi
  git init -q repo
  cd repo
  git remote add origin "$REPO_URL"
  # NOTE: the helper reads the token file per request, so the token stays out of .git/config and process arguments.
  git -c credential.helper='!f() { echo username=x-access-token; echo "password=$(cat /github/token)"; }; f' \
    fetch -q --depth 1 origin "$GIT_SHA"
  # NOTE: panfactum.hcl resolves the primary branch name with git rev-parse, so the checkout needs a local branch of that name.
  git checkout -q -B main FETCH_HEAD
  pf wf sops-set-profile . ci
  echo "Checked out $GIT_SHA"
  exit 0
fi

mkdir -p "$(dirname "$AWS_CONFIG_FILE")" "$TF_PLUGIN_CACHE_DIR"
cat >"$AWS_CONFIG_FILE" <<EOF
[profile ci]
role_arn = $AWS_ROLE_ARN
web_identity_token_file = $AWS_WEB_IDENTITY_TOKEN_FILE
role_session_name = ${RUNNER_IDENTITY:?}
EOF

sa=/var/run/secrets/kubernetes.io/serviceaccount
kubectl config set-cluster ci --server="https://$KUBERNETES_SERVICE_HOST" --certificate-authority="$sa/ca.crt" --embed-certs >/dev/null
kubectl config set users.ci.tokenFile "$sa/token" >/dev/null
kubectl config set-context ci --cluster=ci --user=ci --namespace=default >/dev/null

VAULT_TOKEN=$(vault write -field=token auth/kubernetes/login role="$VAULT_ROLE" jwt=@"$sa/token")
export VAULT_TOKEN

if [[ $1 == apply ]]; then
  # NOTE: applying the saved plan never re-plans; Terraform refuses it if the state changed since the plan.
  exec terragrunt apply -no-color --non-interactive /work/tfplan
fi

# NOTE: panfactum.hcl merges module.user.yaml over module.yaml, so local_source plans source Panfactum modules from the clone.
# Those modules can pin newer providers than the caller's lock file, so init may upgrade the clone's lock file.
if [[ ${LOCAL_SOURCE:-} == true ]]; then
  printf 'pf_stack_version: local\npf_stack_local_path: %s\n' "${PF_STACK_LOCAL_PATH:?}" >module.user.yaml
  export TF_CLI_ARGS_init=-upgrade
fi

set +e
terragrunt plan -detailed-exitcode -lock=false -no-color --non-interactive -out=/work/tfplan 2>&1 | tee /tmp/plan.log
code=${PIPESTATUS[0]}
set -e
case $code in
  0) printf false >/tmp/changes ;;
  2) printf true >/tmp/changes ;;
  *) exit "$code" ;;
esac
# NOTE: CI mode prefixes every line with a timestamp and a stream label, so the summary is matched anywhere in the line.
summary=$(grep -m1 -oE '(Plan: .*|No changes\.|Changes to Outputs:)' /tmp/plan.log || echo "No plan summary line found")
printf '%s' "$summary" >/tmp/summary
echo "Summary: $summary"

# NOTE: only tf-plan templates set PLAN_TEXT. The report pod reads these blocks from the log, because plan text can exceed Argo output parameter limits.
# --log-disable drops Terragrunt's timestamps and labels, and tofu masks sensitive values as (sensitive value) in the text rendering.
if [[ ${PLAN_TEXT:-} == true && $code == 2 ]]; then
  if terragrunt show -no-color --non-interactive --log-disable /work/tfplan >/tmp/plan.txt 2>/tmp/plan.err; then
    echo "===== cicd plan begin ====="
    head -c 400000 /tmp/plan.txt
    printf '\n===== cicd plan end =====\n'
  else
    echo "terragrunt show failed" >&2
  fi
  # NOTE: show -json prints sensitive values in plaintext, so it streams into jq and only the version, addresses and actions leave the pipe.
  if changes=$(terragrunt show -json --non-interactive --log-disable /work/tfplan 2>/tmp/plan.err |
    jq -c '{version: .terraform_version, changes: [(.resource_changes // [])[] | select(.change.actions | . != ["no-op"] and . != ["read"]) | {address, actions: .change.actions}]}'); then
    printf '===== cicd changes begin =====\n%s\n===== cicd changes end =====\n' "$changes"
  else
    echo "terragrunt show -json failed" >&2
  fi
fi
