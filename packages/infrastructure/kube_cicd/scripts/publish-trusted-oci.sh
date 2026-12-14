#!/bin/sh
set -eu

if [ "$#" -ne 4 ]; then
  printf 'Usage: %s KUBE_CONTEXT TRUSTED_BUILD_JSON OCI_ARCHIVE TAG\n' "$0" >&2
  exit 2
fi
context=$1
config=$2
archive=$3
tag=$4
namespace=$(jq -er .namespace "$config")
account=$(jq -er .service_account "$config")
role=$(jq -er .role_arn "$config")
repository=$(jq -er .repository_url "$config")
test -r "$archive"

kube() {
  kubectl --context "$context" --namespace "$namespace" "$@"
}

image=$(jq -er .image "$config")

pod=$(jq -n --arg namespace "$namespace" --arg account "$account" --arg image "$image" '
  {
    apiVersion: "v1",
    kind: "Pod",
    metadata: {
      generateName: "ecr-publish-",
      namespace: $namespace,
      annotations: {"linkerd.io/inject": "disabled"}
    },
    spec: {
      serviceAccountName: $account,
      automountServiceAccountToken: false,
      restartPolicy: "Never",
      activeDeadlineSeconds: 900,
      runtimeClassName: "kata",
      nodeSelector: {"kubernetes.io/arch": "amd64", "karpenter.sh/nodepool": "kata-cicd"},
      tolerations: [{key: "workflow", operator: "Equal", value: "true", effect: "NoSchedule"}],
      securityContext: {seccompProfile: {type: "RuntimeDefault"}},
      containers: [{
        name: "publisher",
        image: $image,
        command: ["sh", "-ec", "mkdir -p -m 1777 /tmp /var/tmp && touch /tmp/ready && exec sleep 900"],
        env: [{name: "AWS_EC2_METADATA_DISABLED", value: "true"}, {name: "HOME", value: "/tmp"}, {name: "TMPDIR", value: "/tmp"}],
        readinessProbe: {exec: {command: ["test", "-f", "/tmp/ready"]}, periodSeconds: 2},
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
        resources: {requests: {cpu: "250m", memory: "256Mi"}, limits: {memory: "512Mi"}}
      }]
    }
  }
' | kube create -f - -o name)

cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then
    kube describe "$pod" >&2 || true
    kube logs "$pod" -c publisher >&2 || true
  fi
  kube delete "$pod" --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 1' INT TERM

printf 'Publishing from %s/%s\n' "$namespace" "$pod"
kube wait --for=condition=Ready "$pod" --timeout=300s
kube exec -i "$pod" -c publisher -- sh -ec '
  umask 077
  repo=$1
  tag=$2
  expected_role=$3
  registry=${repo%%/*}
  region=$(printf "%s" "$registry" | cut -d. -f4)
  test "${AWS_ROLE_ARN:?Missing IRSA role}" = "$expected_role"
  test -r "${AWS_WEB_IDENTITY_TOKEN_FILE:?Missing projected IRSA token}"
  identity=$(aws sts get-caller-identity --region "$region" --query Arn --output text)
  case "$identity" in
    *":sts::${registry%%.*}:assumed-role/${expected_role##*/}/"*) ;;
    *) printf "Unexpected AWS caller identity %s\n" "$identity" >&2; exit 1 ;;
  esac
  printf "AWS caller identity %s\n" "$identity"

  scratch=$(mktemp -d)
  trap '\''rm -r "$scratch"'\'' EXIT
  cat > "$scratch/image.oci"
  auth="$scratch/auth.json"
  aws ecr get-login-password --region "$region" > "$scratch/password"
  skopeo login --authfile "$auth" --username AWS --password-stdin "$registry" < "$scratch/password"
  rm "$scratch/password"

  source="oci-archive:$scratch/image.oci"
  destination="docker://$repo:$tag"
  skopeo --insecure-policy inspect --raw "$source" > "$scratch/source.json"
  skopeo --insecure-policy copy --all --preserve-digests --dest-authfile "$auth" "$source" "$destination"
  skopeo --insecure-policy inspect --raw --authfile "$auth" "$destination" > "$scratch/destination.json"
  cmp "$scratch/source.json" "$scratch/destination.json"
  index_digest="sha256:$(sha256sum "$scratch/destination.json" | cut -d" " -f1)"
  printf "Published %s:%s %s\n" "$repo" "$tag" "$index_digest"

  jq -er '\''.manifests[] | select(.platform.os == "linux") | [.platform.architecture, .digest] | @tsv'\'' "$scratch/destination.json" > "$scratch/platforms"
  while read -r arch digest; do
    skopeo --insecure-policy inspect --raw --authfile "$auth" "docker://$repo@$digest" > "$scratch/platform.json"
    actual="sha256:$(sha256sum "$scratch/platform.json" | cut -d" " -f1)"
    test "$actual" = "$digest"
    printf "Verified linux/%s %s\n" "$arch" "$actual"
  done < "$scratch/platforms"
' -- "$repository" "$tag" "$role" < "$archive"
