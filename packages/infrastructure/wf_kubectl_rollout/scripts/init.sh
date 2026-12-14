#!/usr/bin/env bash

set -eo pipefail

if [ -z "$GIT_SHA" ] || [ -z "$IMAGE_REPOSITORY" ]; then
  echo "GIT_SHA and IMAGE_REPOSITORY are required"
  exit 1
fi

if [ -z "$INIT_JOBS" ] || [ "$INIT_JOBS" = "[]" ]; then
  echo "No init jobs configured; skipping."
  exit 0
fi

NUM_JOBS=$(echo "$INIT_JOBS" | jq 'length')
echo "Running ${NUM_JOBS} init job(s) in namespace ${TARGET_NAMESPACE}"

SHORT_SHA="${GIT_SHA:0:8}"

for i in $(seq 0 $((NUM_JOBS - 1))); do
  ENTRY=$(echo "$INIT_JOBS" | jq -c ".[$i]")
  JOB_NAME=$(echo "$ENTRY" | jq -r '.name')
  INHERIT_DEPLOY=$(echo "$ENTRY" | jq -r '.inherit_deployment')
  INHERIT_CONTAINER=$(echo "$ENTRY" | jq -r '.inherit_container')
  TIMEOUT=$(echo "$ENTRY" | jq -r '.timeout_seconds')
  COMMAND_JSON=$(echo "$ENTRY" | jq -c '.command')
  ARGS_JSON=$(echo "$ENTRY" | jq -c '.args')

  echo ">>> Init job '${JOB_NAME}' (inherits from deployment/${INHERIT_DEPLOY} container ${INHERIT_CONTAINER})"

  DEPLOY_JSON=$(kubectl -n "$TARGET_NAMESPACE" get "deployment/${INHERIT_DEPLOY}" -o json)
  CONTAINER_SPEC=$(echo "$DEPLOY_JSON" \
    | jq --arg c "$INHERIT_CONTAINER" '.spec.template.spec.containers[] | select(.name == $c)')
  if [ -z "$CONTAINER_SPEC" ] || [ "$CONTAINER_SPEC" = "null" ]; then
    echo "ERROR: could not find container '${INHERIT_CONTAINER}' in deployment/${INHERIT_DEPLOY}"
    exit 1
  fi

  IMAGE="${IMAGE_REPOSITORY}:${GIT_SHA}"
  ENV_JSON=$(echo "$CONTAINER_SPEC" | jq -c '.env // []')
  ENV_FROM_JSON=$(echo "$CONTAINER_SPEC" | jq -c '.envFrom // []')
  SA_NAME=$(echo "$DEPLOY_JSON" | jq -r '.spec.template.spec.serviceAccountName // ""')

  FULL_JOB_NAME="${JOB_NAME}-${SHORT_SHA}-$(date +%s)"

  MANIFEST=$(jq -n \
    --arg name "$FULL_JOB_NAME" \
    --arg ns "$TARGET_NAMESPACE" \
    --arg sa "$SA_NAME" \
    --arg cname "$JOB_NAME" \
    --arg image "$IMAGE" \
    --argjson command "$COMMAND_JSON" \
    --argjson args "$ARGS_JSON" \
    --argjson env "$ENV_JSON" \
    --argjson envFrom "$ENV_FROM_JSON" \
    '{
      apiVersion: "batch/v1",
      kind: "Job",
      metadata: { name: $name, namespace: $ns, labels: { "homelab/init-job": $cname } },
      spec: {
        backoffLimit: 0,
        ttlSecondsAfterFinished: 600,
        template: {
          metadata: { labels: { "homelab/init-job": $cname } },
          spec: ({
            restartPolicy: "Never",
            containers: [{
              name: $cname,
              image: $image,
              command: $command,
              args: $args,
              env: $env,
              envFrom: $envFrom
            }]
          } + (if $sa == "" then {} else { serviceAccountName: $sa } end))
        }
      }
    }')

  echo "$MANIFEST" | kubectl apply -f -

  echo ">>> Waiting for job/${FULL_JOB_NAME} (timeout ${TIMEOUT}s)"

  END=$((SECONDS + TIMEOUT))
  STATE="pending"
  while [ $SECONDS -lt $END ]; do
    STATUS=$(kubectl -n "$TARGET_NAMESPACE" get "job/${FULL_JOB_NAME}" -o json 2>/dev/null || echo '{}')
    SUCCEEDED=$(echo "$STATUS" | jq -r '.status.succeeded // 0')
    FAILED=$(echo "$STATUS" | jq -r '.status.failed // 0')
    if [ "$SUCCEEDED" -ge 1 ]; then
      STATE="succeeded"
      break
    fi
    if [ "$FAILED" -ge 1 ]; then
      STATE="failed"
      break
    fi
    sleep 5
  done

  echo ">>> Logs for job/${FULL_JOB_NAME}:"
  kubectl -n "$TARGET_NAMESPACE" logs "job/${FULL_JOB_NAME}" --all-containers=true --tail=-1 || true

  if [ "$STATE" != "succeeded" ]; then
    echo "ERROR: job/${FULL_JOB_NAME} did not succeed (state=${STATE})"
    exit 1
  fi
  echo ">>> Init job '${JOB_NAME}' completed."
done

echo "All init jobs complete."
