#!/bin/sh
set -eu
umask 077

repo=$1
tag=$2
platforms=$3
role=$4
registry=${repo%%/*}
region=$(printf '%s' "$registry" | cut -d. -f4)
test "${AWS_ROLE_ARN:?Missing IRSA role}" = "$role"
test -r "${AWS_WEB_IDENTITY_TOKEN_FILE:?Missing projected IRSA token}"
name=${repo#*/}
mutability=$(aws ecr describe-repositories --region "$region" --repository-names "$name" --query 'repositories[0].imageTagMutability' --output text)
test "$mutability" = IMMUTABLE || { echo "ECR repository must use immutable tags" >&2; exit 1; }

scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
cat > "$scratch/image.oci"
auth="$scratch/auth"
aws ecr get-login-password --region "$region" > "$scratch/password"
skopeo login --authfile "$auth" --username AWS --password-stdin "$registry" < "$scratch/password" >/dev/null
rm "$scratch/password"
source="oci-archive:$scratch/image.oci"
destination="docker://$repo:$tag"
skopeo inspect --raw "$source" > "$scratch/source"
digest() {
  printf 'sha256:%s\n' "$(sha256sum "$1" | cut -d' ' -f1)"
}
expected=$(digest "$scratch/source")
mkdir "$scratch/layout"
tar -xf "$scratch/image.oci" -C "$scratch/layout"

if jq -e 'has("manifests")' "$scratch/source" >/dev/null; then
  jq -er '.manifests[] | select(.platform.os == "linux") | [.platform.architecture, .digest] | @tsv' "$scratch/source" > "$scratch/platforms"
  test "$(jq '.manifests | length' "$scratch/source")" = "$(wc -l < "$scratch/platforms" | tr -d ' ')"
else
  arch=$(skopeo inspect --config "$source" | jq -er 'select(.os == "linux") | .architecture')
  printf '%s\t%s\n' "$arch" "$expected" > "$scratch/platforms"
fi
test "$(cut -f1 "$scratch/platforms" | sed 's|^|linux/|' | sort)" = "$(printf '%s\n' "$platforms" | tr ',' '\n' | sort)"
test "$(cut -f2 "$scratch/platforms" | sort -u | wc -l)" -eq "$(wc -l < "$scratch/platforms")"
while read -r arch manifest; do
  printf '%s\n' "$manifest" | grep -Eq '^sha256:[0-9a-f]{64}$'
  blob="$scratch/layout/blobs/sha256/${manifest#sha256:}"
  test "$(digest "$blob")" = "$manifest"
  config=$(jq -er '.config.digest | select(test("^sha256:[0-9a-f]{64}$"))' "$blob")
  blob="$scratch/layout/blobs/sha256/${config#sha256:}"
  test "$(digest "$blob")" = "$config"
  jq -e --arg arch "$arch" '.os == "linux" and .architecture == $arch' "$blob" >/dev/null
done < "$scratch/platforms"

# NOTE: An interrupted upload may leave blobs, or even commit the immutable tag before returning an error.
if ! skopeo inspect --raw --authfile "$auth" "$destination" > "$scratch/registry" 2>/dev/null; then
  if ! skopeo copy --all --preserve-digests --dest-authfile "$auth" "$source" "$destination"; then
    echo "Upload reported failure; checking whether the immutable tag was committed."
  fi
  skopeo inspect --raw --authfile "$auth" "$destination" > "$scratch/registry"
fi
test "$(digest "$scratch/registry")" = "$expected" || { echo "Immutable ECR tag has a different digest" >&2; exit 1; }
while read -r arch manifest; do
  skopeo inspect --raw --authfile "$auth" "docker://$repo@$manifest" > "$scratch/manifest"
  test "$(digest "$scratch/manifest")" = "$manifest"
  printf 'Verified linux/%s %s\n' "$arch" "$manifest"
done < "$scratch/platforms"
printf 'Published %s:%s %s\n' "$repo" "$tag" "$expected"
