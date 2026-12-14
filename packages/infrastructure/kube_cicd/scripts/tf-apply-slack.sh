#!/usr/bin/env bash
# Usage: tf-apply-slack.sh <post|decide>. post sends the approval message; decide acts on one button click.
set -euo pipefail

slack() {
  local response
  # NOTE: the token goes to curl through a file descriptor, so it never appears in process arguments or logs.
  response=$(curl -sS --fail --max-time 30 -H @<(printf 'Authorization: Bearer %s\n' "$SLACK_BOT_TOKEN") \
    -H 'Content-Type: application/json; charset=utf-8' --data @- "https://slack.com/api/$1")
  if [[ $(jq -r .ok <<<"$response") != true ]]; then
    echo "Slack $1 failed: $(jq -r '.error // "unknown error"' <<<"$response")" >&2
    return 1
  fi
}

if [[ $1 == post ]]; then
  jq -n --arg channel "$CHANNEL" --arg wf "$WORKFLOW" --arg dir "$TF_APPLY_DIR" --arg summary "$PLAN_SUMMARY" \
    --arg url "$ARGO_URL/workflows/$NAMESPACE/$WORKFLOW" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    {channel: $channel, text: "\($wf) waits for approval: \($summary)",
     blocks: [
       {type: "section", text: {type: "mrkdwn", text: "*\($wf | esc)* plans `\($dir | esc)`\n\($summary | esc)\n<\($url)|Plan logs in Argo>"}},
       {type: "actions", elements: [
         {type: "button", action_id: "approve", value: $wf, style: "primary", text: {type: "plain_text", text: "Approve"}},
         {type: "button", action_id: "reject", value: $wf, style: "danger", text: {type: "plain_text", text: "Reject"}}]}]}' |
    slack chat.postMessage
  echo "Posted the approval request for $WORKFLOW"
  exit 0
fi

sa=/var/run/secrets/kubernetes.io/serviceaccount
kubectl config set-cluster ci --server="https://$KUBERNETES_SERVICE_HOST" --certificate-authority="$sa/ca.crt" --embed-certs >/dev/null
kubectl config set users.ci.tokenFile "$sa/token" >/dev/null
kubectl config set-context ci --cluster=ci --user=ci --namespace="$NAMESPACE" >/dev/null
kubectl config use-context ci >/dev/null

who="$USER_NAME ($USER_ID, Slack)"
wf=$(kubectl -n "$NAMESPACE" get workflow "$WORKFLOW" --ignore-not-found -o json)
wf=${wf:-null}
template=$(jq -r 'if .spec.workflowTemplateRef.clusterScope then "" else .spec.workflowTemplateRef.name // "" end' <<<"$wf")
if [[ $wf != null && $template != "tf-apply-$DEPLOY" ]]; then
  echo "$WORKFLOW does not run WorkflowTemplate tf-apply-$DEPLOY; ignoring the click by $who" >&2
  exit 1
fi
phase=$(jq -r '.status.phase // "Deleted"' <<<"$wf")
node=$(jq -c '[.status.nodes // {} | .[] | select(.displayName == "approve")][0] // {}' <<<"$wf")

if [[ $phase == Running && $(jq -r '.phase // ""' <<<"$node") == Running ]]; then
  verb=$([[ $ACTION == approve ]] && echo approved || echo rejected)
  argo -n "$NAMESPACE" node set "$WORKFLOW" --node-field-selector displayName=approve --message "$verb by $who"
  if [[ $ACTION == approve ]]; then
    argo -n "$NAMESPACE" resume "$WORKFLOW" --node-field-selector displayName=approve
  else
    argo -n "$NAMESPACE" stop "$WORKFLOW"
  fi
  text="$WORKFLOW: $verb by $who"
else
  outcome=$(jq -r '.message // empty' <<<"$node")
  text="$WORKFLOW: expired, the workflow is $phase${outcome:+ ($outcome)}. The $ACTION click by $who was ignored."
fi
echo "$text"

jq -n --arg channel "$CHANNEL" --arg ts "$MESSAGE_TS" --arg text "$text" '
  {channel: $channel, ts: $ts, text: $text,
   blocks: [{type: "section", text: {type: "plain_text", text: $text}}]}' |
  slack chat.update
