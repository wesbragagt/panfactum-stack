# kube_monitoring_alerts

Manages Grafana-managed alert rules, contact points and the notification policy with the `grafana/grafana` provider. A standard caller passes three inputs: `grafana_url`, `contact_points` and `alert_rules`.

`PrometheusRule` alerts from kube_monitoring still go to the kube-prometheus Alertmanager. This module does not configure that Alertmanager.

## Setup

1. Create a Slack incoming webhook. In https://api.slack.com/apps, open or create an app, enable "Incoming Webhooks", click "Add New Webhook to Workspace" and pick the alerts channel. Copy the `https://hooks.slack.com/services/...` URL.

2. Store the URL in a SOPS-encrypted `secrets.yaml` beside the caller:

   ```sh
   sops secrets.yaml   # add: slack_webhook_url: https://hooks.slack.com/services/...
   ```

3. Write the caller `terragrunt.hcl`:

   ```hcl
   include "panfactum" {
     path   = find_in_parent_folders("panfactum.hcl")
     expose = true
   }

   terraform {
     source = include.panfactum.locals.pf_stack_source
   }

   dependencies { paths = ["../kube_monitoring"] }

   inputs = {
     grafana_url = "https://grafana.example.com"
     contact_points = {
       slack = { slack = { url = yamldecode(sops_decrypt_file("${get_terragrunt_dir()}/secrets.yaml")).slack_webhook_url } }
     }
     alert_rules = {
       NodeNotReady = {
         expr    = "kube_node_status_condition{condition=\"Ready\",status=\"true\"} == 0"
         summary = "Node {{ $labels.node }} is not Ready"
         labels  = { severity = "critical" }
       }
     }
   }
   ```

4. Export Grafana admin credentials from the kube_monitoring Secret. The provider reads them only from the environment:

   ```sh
   export TF_VAR_grafana_auth="$(kubectl -n monitoring get secret grafana-creds -o jsonpath='{.data.admin-user}' | base64 -d):$(kubectl -n monitoring get secret grafana-creds -o jsonpath='{.data.admin-password}' | base64 -d)"
   ```

5. Plan, review, then apply:

   ```sh
   terragrunt plan -out=tfplan.bin
   terragrunt apply tfplan.bin
   ```

6. Send a test notification. In Grafana, open Alerting > Contact points, click "Test" on `slack` and check that the message reaches the channel. Rules appear under Alerting > Alert rules in the `Alerts` folder.

## Defining alert rules

Each `alert_rules` entry is written like a `PrometheusRule` alert. The alert fires for every series the `expr` returns, and an empty result means no alert. The module builds Grafana's three-query pipeline, the same one Grafana's own Prometheus rule import builds (`pkg/services/ngalert/prom/query.go`): instant query `A`, math `is_number($A) || 1`, threshold `C` above 0.

```hcl
alert_rules = {
  VolumeFillingUp = {
    expr        = "kubelet_volume_stats_available_bytes / kubelet_volume_stats_capacity_bytes < 0.1"
    summary     = "{{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} has less than 10% free space"
    for         = "5m"                       # default 5m
    group       = "Storage"                  # rule group, default Platform, evaluated every 60s
    labels      = { severity = "critical" }  # default { severity = "warning" }
    description = "Optional longer text."
    datasource  = "thanos"                   # Grafana datasource UID, default thanos
  }
}
```

`summary` and `description` become annotations and accept `{{ $labels.x }}` and `{{ $value }}`. Test an `expr` first in Grafana Explore against the Thanos datasource. No data counts as OK. A query error fires a `DatasourceError` alert.

## Defining contact points and routing

Each contact point has one or more integrations: `slack`, `email` or `webhook`. Exactly one contact point has no `matchers`; it is the root of the notification policy and receives every alert that no other contact point matches. A contact point with `matchers` gets a child policy that matches those labels with `=`. Child policies are checked in contact point name order, and the first match wins.

```hcl
contact_points = {
  slack = { slack = { url = "<from SOPS>" } }
  pager = {
    matchers = { severity = "critical" }
    webhook  = { url = "<from SOPS>" }
  }
}
```

Slack takes either an incoming webhook `url`, or a bot `token` with a `recipient` channel. A bot must be invited to the channel. Email needs SMTP configured in `grafana.ini`. Keep every URL and token in `secrets.yaml` and read it with `sops_decrypt_file`; the provider marks them sensitive so plans do not print them.

Grafana keeps one notification policy tree per org. This module owns it, so policies edited in the UI are overwritten on the next apply. Destroying the module resets the tree to Grafana's default.

## Tests

```sh
tofu init -backend=false && tofu test
```
