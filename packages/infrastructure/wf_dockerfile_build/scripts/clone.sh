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
## Step 1: Clone the codebase
###########################################################
# NOTE: the github-token container writes this when the module uses a GitHub App.
if [[ -f /tmp/github_token ]]; then
  GIT_USERNAME=x-access-token
  GIT_PASSWORD=$(cat /tmp/github_token)
fi

cd /code
pf wf git-checkout \
  -r "$CODE_REPO" \
  -c "$GIT_REF" \
  -u "$GIT_USERNAME" \
  -p "$GIT_PASSWORD"
cd repo
