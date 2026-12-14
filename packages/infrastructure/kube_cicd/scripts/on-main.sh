#!/bin/sh
# Usage: on-main.sh <repository-url> <commit-sha>. Exits 0 only when the commit is on the repository's main branch.
# GIT_USERNAME (default x-access-token) and GIT_PASSWORD, when set, authenticate the fetch.
set -eu

repo=$1
sha=$2
fail() {
  echo "Deploys run only from main: $1" >&2
  exit 1
}

printf '%s' "$sha" | grep -Eqx '[0-9a-f]{40}' || fail "'$sha' is not a full 40-character commit SHA"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
git init -q --bare "$dir"
# NOTE: tree:0 fetches only main's commit graph, which is all merge-base needs. The helper reads the password from the
# environment on each request, so it stays out of process arguments and git config.
GIT_TERMINAL_PROMPT=0 git -C "$dir" -c credential.helper= \
  -c credential.helper='!f() { test -n "${GIT_PASSWORD:-}" && printf "username=%s\npassword=%s\n" "${GIT_USERNAME:-x-access-token}" "$GIT_PASSWORD"; }; f' \
  fetch -q --no-tags --filter=tree:0 "$repo" refs/heads/main || fail "could not fetch main of $repo"
# NOTE: a commit missing from main's history must not be fetched on demand; that would prove nothing.
GIT_NO_LAZY_FETCH=1 git -C "$dir" merge-base --is-ancestor "$sha" FETCH_HEAD 2>/dev/null ||
  fail "commit $sha is not on main of $repo"
echo "Commit $sha is on main of $repo"
