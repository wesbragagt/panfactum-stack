#!/bin/sh
set -eu

if [ "$#" -ne 4 ]; then
  printf 'Usage: %s CONTEXT DOCKERFILE PLATFORMS OCI_ARCHIVE\n' "$0" >&2
  exit 2
fi
context=$1
dockerfile=$2
platforms=$3
archive=$4
namespace=${BUILDKIT_NAMESPACE:?}
statefulset=${BUILDKIT_STATEFULSET:?}
pod="$statefulset-0"

umask 077
scratch=$(mktemp -d)
forward_pid=
build_pid=
lease_pid=
cleanup() {
  for pid in "$lease_pid" "$build_pid" "$forward_pid"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  for pid in "$lease_pid" "$build_pid" "$forward_pid"; do
    if [ -n "$pid" ]; then wait "$pid" 2>/dev/null || true; fi
  done
  rm -r "$scratch"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

kube() {
  kubectl --namespace "$namespace" "$@"
}

mark_active() {
  # NOTE: The autosuspender tests resourceVersion before scaling to zero.
  kube --request-timeout=15s patch statefulset "$statefulset" --type=merge -p \
    "{\"metadata\":{\"annotations\":{\"panfactum.com/last-build\":\"$(date +%s)\"}},\"spec\":{\"replicas\":1}}" >/dev/null
}

mark_active
deadline=$(($(date +%s) + 300))
until [ "$(kube --request-timeout=15s get pod "$pod" --ignore-not-found \
    -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    printf 'BuildKit pod %s/%s did not become ready\n' "$namespace" "$pod" >&2
    exit 1
  fi
  sleep 2
done

kubectl --namespace "$namespace" port-forward --address 127.0.0.1 "pod/$pod" :1234 >"$scratch/forward.log" 2>&1 &
forward_pid=$!
deadline=$(($(date +%s) + 20))
while :; do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*$/\1/p' "$scratch/forward.log")
  [ -z "$port" ] || break
  if ! kill -0 "$forward_pid" 2>/dev/null || [ "$(date +%s)" -ge "$deadline" ]; then
    cat "$scratch/forward.log" >&2
    exit 1
  fi
  sleep 1
done

# NOTE: buildctl forwards registry auth to the daemon, so give it an empty config.
mkdir "$scratch/docker"
DOCKER_CONFIG="$scratch/docker" buildctl --addr "tcp://127.0.0.1:$port" build \
  --progress plain --frontend dockerfile.v0 \
  --local "context=$context" --local "dockerfile=$(dirname "$dockerfile")" \
  --opt "filename=$(basename "$dockerfile")" --opt "platform=$platforms" \
  --output "type=oci,dest=$scratch/image.oci.tar" &
build_pid=$!
(
  while kill -0 "$build_pid" 2>/dev/null; do
    sleep 30
    if ! mark_active; then
      printf 'BuildKit activity update failed\n' >&2
      kill "$build_pid" 2>/dev/null || true
      exit 1
    fi
  done
) &
lease_pid=$!
wait "$build_pid"
build_pid=
mv "$scratch/image.oci.tar" "$archive"
