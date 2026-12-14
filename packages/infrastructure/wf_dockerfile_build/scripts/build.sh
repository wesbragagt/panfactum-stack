#!/usr/bin/env bash

set -eo pipefail

###########################################################
## Step 0: Check if the image already exists
###########################################################
if [[ -f "/tmp/exists" ]]; then
  echo "Skipping. Image already exists in the ECR repository."
  exit 0
fi

###########################################################
## Step 1: CD to the codebase
###########################################################
cd /code/repo || exit

###########################################################
## Step 2: Create the image tag (with arch suffix if needed)
###########################################################
TAG="$(cat /tmp/tag)$([ "$USE_ARCH_SUFFIX" = "1" ] && echo "-$ARCH" || echo "")"

###########################################################
## Step 3: Check if the image already exists
###########################################################
if aws ecr describe-images --repository-name "$IMAGE_REPO" --image-ids imageTag="$TAG" --region "$IMAGE_REGION" >/dev/null 2>&1; then
  echo "Skipping. Platform-specific image already exists in the ECR repository."
  exit 0
fi

###########################################################
## Step 4: Reach BuildKit through an API port-forward
###########################################################
# NOTE: BuildKit's TCP listener has no TLS, so a NetworkPolicy blocks direct pod traffic; port-forward uses Kubernetes auth.
kubectl -n buildkit port-forward --address 127.0.0.1 "pod/buildkit-$ARCH-0" :1234 >"/tmp/forward-$ARCH.log" 2>&1 &
FORWARD_PID=$!
trap 'kill $FORWARD_PID 2>/dev/null || true' EXIT
for _ in $(seq 1 20); do
  PORT=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*$/\1/p' "/tmp/forward-$ARCH.log")
  [[ -n $PORT ]] && break
  sleep 1
done
if [[ -z $PORT ]]; then
  cat "/tmp/forward-$ARCH.log" >&2
  exit 1
fi
export BUILDKIT_HOST="tcp://127.0.0.1:$PORT"

###########################################################
## Step 5: Get the ECR credentials
###########################################################

ECR_PASSWORD=$(aws ecr get-login-password --region "$IMAGE_REGION")
AUTH_TOKEN=$(echo "AWS:$ECR_PASSWORD" | base64 --wrap=0)
cat >"/.docker/config.json" <<EOF
{
    "auths": {
        "$IMAGE_REGISTRY": {
            "auth": "$AUTH_TOKEN"
        }
    }
}
EOF

###########################################################
## Step 6: Record the build
###########################################################
pf buildkit record-build --arch="$ARCH"

###########################################################
## Step 7: Build the image
###########################################################
# shellcheck disable=SC2086
buildctl \
  build \
  --frontend=dockerfile.v0 \
  --output "type=image,name=$IMAGE_REGISTRY/$IMAGE_REPO:$TAG,push=$PUSH_IMAGE" \
  --local context="$BUILD_CONTEXT" \
  --local dockerfile="$(dirname "$DOCKERFILE_PATH")" \
  --opt filename="./$(basename "$DOCKERFILE_PATH")" \
  $SECRET_ARGS \
  $BUILD_ARGS \
  --export-cache "type=s3,region=$BUILDKIT_BUCKET_REGION,bucket=$BUILDKIT_BUCKET_NAME,name=$IMAGE_REGISTRY/$IMAGE_REPO" \
  --import-cache "type=s3,region=$BUILDKIT_BUCKET_REGION,bucket=$BUILDKIT_BUCKET_NAME,name=$IMAGE_REGISTRY/$IMAGE_REPO"
