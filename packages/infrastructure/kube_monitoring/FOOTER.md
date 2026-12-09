## Usage

No notes

### Alert receivers

`alert_receivers` adds Alertmanager receivers. Each receiver gets alerts at or above `min_severity` (`critical` by default, or `warning`) and the Watchdog alert still goes to the built-in `null` receiver. Slack webhook URLs are stored in the `alertmanager-receivers` Secret and read by Alertmanager from a file, so they do not appear in the Helm values.

```hcl
alert_receivers = [{
  name         = "slack"
  min_severity = "warning"
  slack = {
    webhook_url = yamldecode(sops_decrypt_file("secrets.yaml")).slack_webhook_url
  }
}]
```
