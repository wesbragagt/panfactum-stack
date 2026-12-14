#!/bin/sh
set -eu

# NOTE: writes scripts/yaml.mjs (or the path in $1); needs curl, openssl, tar and sha256sum on a linux x86_64 or arm64 host.
yaml_integrity="sha512-7r0XPzioN/Q9kXBro/XPnA6kznR73DHq+GXh5ON7ZozRO6aMjbmiBuKste2wslTFkC5d1dw0GooOCepZXJ2SAg=="
output_sha256="d17a74397ddfeac33aef28570417350bf7e66b4ee60a0c959b21c3e794a4dc19"

case "$(uname -m)" in
  x86_64)
    esbuild_package=linux-x64
    esbuild_integrity="sha512-vbutsFqQ+foy3wSSbmjBXXIJ6PL3scghJoM8zCL142cGaZKAdCZHyf+Bpu/MmX9zT9Q0zFBVKb36Ma5Fzfa8xA==" ;;
  aarch64 | arm64)
    esbuild_package=linux-arm64
    esbuild_integrity="sha512-TDijPXTOeE3eaMkRYpcy3LarIg13dS9wWHRdwYRnzlwlA370rNdZqbcp0WTyyV/k2zSxfko52+C7jU5F9Tfj1g==" ;;
  *) printf 'Unsupported architecture %s\n' "$(uname -m)" >&2; exit 2 ;;
esac

target=${1:-$(dirname "$0")/yaml.mjs}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fetch() {
  curl -fsSL --retry 3 -o "$work/$2" "https://registry.npmjs.org/$1"
  actual="sha512-$(openssl dgst -sha512 -binary "$work/$2" | base64 | tr -d '\n')"
  if [ "$actual" != "$3" ]; then
    printf 'Integrity mismatch for %s\n' "$1" >&2
    exit 1
  fi
}

fetch yaml/-/yaml-2.6.1.tgz yaml.tgz "$yaml_integrity"
fetch "@esbuild/$esbuild_package/-/$esbuild_package-0.24.0.tgz" esbuild.tgz "$esbuild_integrity"

mkdir "$work/src" "$work/src/pkg" "$work/esbuild"
tar -xzf "$work/yaml.tgz" -C "$work/src/pkg"
tar -xzf "$work/esbuild.tgz" -C "$work/esbuild"
printf 'export { parse } from "./pkg/package/browser/index.js";\n' > "$work/src/entry.mjs"

# NOTE: the relative paths esbuild writes into the bundle come from running in the source directory.
(cd "$work/src" && "$work/esbuild/package/bin/esbuild" entry.mjs --bundle --format=esm > "$work/bundle.mjs")

actual=$(sha256sum "$work/bundle.mjs" | cut -d' ' -f1)
if [ "$actual" != "$output_sha256" ]; then
  printf 'Bundle sha256 %s differs from the pinned %s\n' "$actual" "$output_sha256" >&2
  exit 1
fi

{
  printf '// NOTE: esbuild 0.24.0 bundle of yaml@2.6.1 (browser/index.js, exports parse only), built by scripts/vendor-yaml.sh with esbuild entry.mjs --bundle --format=esm. '
  printf 'Source tarball integrity %s (npm registry dist.integrity). Bundle sha256 (this line excluded) %s. Vendored so dispatch fetches no code at run time.\n' "$yaml_integrity" "$output_sha256"
  cat "$work/bundle.mjs"
} > "$target"
