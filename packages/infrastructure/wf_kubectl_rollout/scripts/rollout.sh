#!/usr/bin/env bash

set -eo pipefail

if [ -z "$GIT_SHA" ] || [ -z "$IMAGE_REPOSITORY" ]; then
  echo "GIT_SHA and IMAGE_REPOSITORY are required"
  exit 1
fi

IMAGE="${IMAGE_REPOSITORY}:${GIT_SHA}"
echo "Rolling out ${IMAGE} to namespace ${TARGET_NAMESPACE}"

IFS=',' read -ra PAIRS <<<"$DEPLOYMENTS"

for PAIR in "${PAIRS[@]}"; do
  DEPLOY="${PAIR%%:*}"
  CONTAINER="${PAIR#*:}"
  echo ">>> set image deployment/${DEPLOY} ${CONTAINER}=${IMAGE}"
  kubectl -n "$TARGET_NAMESPACE" set image "deployment/${DEPLOY}" "${CONTAINER}=${IMAGE}"
done

for PAIR in "${PAIRS[@]}"; do
  DEPLOY="${PAIR%%:*}"
  echo ">>> rollout status deployment/${DEPLOY}"
  kubectl -n "$TARGET_NAMESPACE" rollout status "deployment/${DEPLOY}" --timeout="${ROLLOUT_TIMEOUT_SECONDS}s"
done

echo "Rollout complete."
