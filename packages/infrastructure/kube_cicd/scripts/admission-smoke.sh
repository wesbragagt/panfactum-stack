#!/usr/bin/env bash
# Read-only admission smoke test for the cicd identity policies.
# Every case is a server-side dry-run, so nothing is stored. Needs impersonation rights on service accounts.
# Usage: admission-smoke.sh [kube-context]
# NS is where the dry-runs run and SRC_NS owns the identities and templates, both default cicd. AS_GROUP adds an
# impersonated group, used only to point the script at a scratch namespace that has no RBAC for these identities.
set -u

NS="${NS:-cicd}"
SRC_NS="${SRC_NS:-cicd}"
AS_GROUP="${AS_GROUP:-}"
CTX="${1:-}"
fails=0

kc() { kubectl ${CTX:+--context "$CTX"} "$@"; }

tmpl() { kc -n "$SRC_NS" get workflowtemplate -o name | sed 's|.*/||' | grep -m1 "^$1" || true; }

TF_APPLY="$(tmpl tf-apply-)"
TF_PLAN="$(tmpl tf-plan-)"
TRUSTED="$(tmpl trusted-build-)"
for t in "$TF_APPLY" "$TF_PLAN" "$TRUSTED"; do
  [ -n "$t" ] || { echo "FAIL setup: a tf-apply-, tf-plan- or trusted-build- WorkflowTemplate is missing in $NS"; exit 1; }
done

ref_wf() {
  printf '{"apiVersion":"argoproj.io/v1alpha1","kind":"Workflow","metadata":{"generateName":"smoke-%s-"},"spec":{"workflowTemplateRef":{"name":"%s"}%s}}' "$1" "$1" "${2:-}"
}

inline_wf() {
  printf '{"apiVersion":"argoproj.io/v1alpha1","kind":"Workflow","metadata":{"generateName":"smoke-inline-"},"spec":{"entrypoint":"m","templates":[{"name":"m","serviceAccountName":"%s","container":{"image":"busybox","command":["true"]}}]}}' "$1"
}

pod() {
  printf '{"apiVersion":"v1","kind":"Pod","metadata":{"generateName":"smoke-pod-"%s},"spec":{"serviceAccountName":"%s","containers":[{"name":"c","image":"busybox","command":["true"]}]}}' "${2:-}" "$1"
}

owner() {
  printf ',"ownerReferences":[{"apiVersion":"argoproj.io/v1alpha1","kind":"Workflow","name":"%s-smoke","uid":"00000000-0000-0000-0000-000000000000","controller":true,"blockOwnerDeletion":true}]' "$1"
}

wft() {
  printf '{"apiVersion":"argoproj.io/v1alpha1","kind":"WorkflowTemplate","metadata":{"name":"%s"},"spec":{"entrypoint":"m","templates":[{"name":"m","container":{"image":"busybox","command":["true"]}}]}}' "$1"
}

# NOTE: a denial only counts when an identity policy produced it, so an RBAC Forbidden cannot pass as a policy deny.
check() {
  local want="$1" who="$2" name="$3" body="$4" out rc
  if [ "$who" = "$NON_APPLIER" ]; then
    out="$(printf '%s' "$body" | kc -n "$NS" create --dry-run=server --as="$who" --as-group=system:masters -f - 2>&1)"; rc=$?
  elif [ -n "$who" ]; then
    out="$(printf '%s' "$body" | kc -n "$NS" create --dry-run=server --as="$who" ${AS_GROUP:+--as-group="$AS_GROUP"} -f - 2>&1)"; rc=$?
  else
    out="$(printf '%s' "$body" | kc -n "$NS" create --dry-run=server -f - 2>&1)"; rc=$?
  fi
  if [ "$want" = admit ] && [ $rc -eq 0 ]; then
    echo "PASS admit $name"
  elif [ "$want" = deny ] && [ $rc -ne 0 ] && printf '%s' "$out" | grep -Eq 'workflow identity rule|deploy sensor rule|identity template rule|dispatch update rule'; then
    echo "PASS deny  $name"
  else
    echo "FAIL expected $want: $name"
    printf '%s\n' "$out" | head -3 | sed 's/^/     /'
    fails=$((fails + 1))
  fi
}

sa() { echo "system:serviceaccount:$SRC_NS:$1"; }
# NOTE: the operator may be the Terraform applier, which the template rule exempts, so these cases use a cluster-admin stand-in.
NON_APPLIER="smoke-non-applier"
CONTROLLER="system:serviceaccount:argo:argo-controller"

DISPATCH="$(sa cicd-dispatch)"
GITHUB="$(sa github-sensor)"
TRUSTED_SENSOR="$(sa trusted-build-sensor)"

check admit "$DISPATCH" "cicd-dispatch -> $TF_PLAN ref" "$(ref_wf "$TF_PLAN")"
check admit "$DISPATCH" "cicd-dispatch -> $TF_PLAN ref with local_source" "$(ref_wf "$TF_PLAN" ',"arguments":{"parameters":[{"name":"git_sha","value":"'"$(printf 'a%.0s' $(seq 40))"'"},{"name":"check_run_id","value":"1"},{"name":"local_source","value":"true"}]}')"
check deny  "$DISPATCH" "cicd-dispatch -> $TF_APPLY ref" "$(ref_wf "$TF_APPLY")"
check deny  "$DISPATCH" "cicd-dispatch -> $TRUSTED ref" "$(ref_wf "$TRUSTED")"
check deny  "$DISPATCH" "cicd-dispatch -> inline Workflow as tf-runner" "$(inline_wf tf-runner)"
check deny  "$DISPATCH" "cicd-dispatch -> $TF_PLAN ref with podSpecPatch" "$(ref_wf "$TF_PLAN" ',"podSpecPatch":"{}"')"
check admit "$DISPATCH" "cicd-dispatch -> inline Workflow as cicd-job" "$(inline_wf cicd-job)"

check deny  "$GITHUB" "github-sensor -> $TF_APPLY ref" "$(ref_wf "$TF_APPLY")"
check deny  "$GITHUB" "github-sensor -> $TF_PLAN ref" "$(ref_wf "$TF_PLAN")"
check admit "$GITHUB" "github-sensor -> cicd-dispatch ref" "$(ref_wf cicd-dispatch)"

check admit "$TRUSTED_SENSOR" "trusted-build-sensor -> $TRUSTED ref" "$(ref_wf "$TRUSTED")"
check deny  "$TRUSTED_SENSOR" "trusted-build-sensor -> $TF_APPLY ref" "$(ref_wf "$TF_APPLY")"
check deny  "$TRUSTED_SENSOR" "trusted-build-sensor -> cicd-dispatch ref" "$(ref_wf cicd-dispatch)"

check deny  "" "operator -> bare tf-runner pod, no owner" "$(pod tf-runner)"
check deny  "$CONTROLLER" "argo-controller -> tf-runner pod, no owner" "$(pod tf-runner)"
check deny  "$CONTROLLER" "argo-controller -> tf-runner pod owned by a cicd-dispatch Workflow" "$(pod tf-runner "$(owner cicd-dispatch)")"
check admit "$CONTROLLER" "argo-controller -> tf-runner pod owned by a $TF_APPLY Workflow" "$(pod tf-runner "$(owner "$TF_APPLY")")"
check admit "" "operator -> bare pod with the default service account" "$(pod default)"

check deny  "$NON_APPLIER" "non-applier -> WorkflowTemplate tf-apply-smoke" "$(wft tf-apply-smoke)"
check admit "$NON_APPLIER" "non-applier -> WorkflowTemplate smoke-harmless" "$(wft smoke-harmless)"

if [ "$fails" -gt 0 ]; then
  echo "FAILED: $fails case(s)"
  exit 1
fi
echo "OK: every case matched"
