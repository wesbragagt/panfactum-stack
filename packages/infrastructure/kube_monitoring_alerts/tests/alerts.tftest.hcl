mock_provider "grafana" {}

variables {
  grafana_url  = "https://grafana.example.com"
  grafana_auth = "admin:test"
  contact_points = {
    default  = { email = { addresses = ["ops@example.com"] } }
    critical = { matchers = { severity = "critical" }, webhook = { url = "https://hooks.example.com" } }
  }
}

run "routes_matched_contact_points_below_the_default" {
  command = plan

  assert {
    condition     = grafana_notification_policy.this.contact_point == "default"
    error_message = "The contact point without matchers must be the root route."
  }

  assert {
    condition     = length(grafana_notification_policy.this.policy) == 1 && grafana_notification_policy.this.policy[0].contact_point == "critical"
    error_message = "Only contact points with matchers get a child policy."
  }

  assert {
    condition     = one(grafana_notification_policy.this.policy[0].matcher).label == "severity" && one(grafana_notification_policy.this.policy[0].matcher).value == "critical"
    error_message = "Child policy must match the contact point's labels."
  }
}

run "groups_rules_and_fires_on_any_returned_series" {
  command = plan

  variables {
    alert_rules = {
      NodeDown = { expr = "up{job=\"node-exporter\"} == 0", summary = "Node down" }
      DiskFull = { expr = "disk < 0.1", summary = "Disk full", group = "Storage", description = "Below 10%" }
    }
  }

  assert {
    condition     = toset(keys(grafana_rule_group.this)) == toset(["Platform", "Storage"])
    error_message = "Each rule group must hold the rules naming it."
  }

  assert {
    condition     = jsondecode(grafana_rule_group.this["Platform"].rule[0].data[1].model).expression == "is_number($A) || 1"
    error_message = "The math query must turn every returned series into a firing value."
  }

  assert {
    condition     = !contains(keys(grafana_rule_group.this["Platform"].rule[0].annotations), "description") && grafana_rule_group.this["Storage"].rule[0].annotations.description == "Below 10%"
    error_message = "An unset description must not render an annotation."
  }
}

run "rejects_two_default_contact_points" {
  command = plan

  variables {
    contact_points = {
      a = { email = { addresses = ["a@example.com"] } }
      b = { email = { addresses = ["b@example.com"] } }
    }
  }

  expect_failures = [var.contact_points]
}

run "rejects_slack_token_without_recipient" {
  command = plan

  variables {
    contact_points = {
      default = { slack = { token = "xoxb-test" } }
    }
  }

  expect_failures = [var.contact_points]
}
