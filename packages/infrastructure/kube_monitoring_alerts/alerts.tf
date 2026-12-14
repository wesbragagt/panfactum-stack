resource "grafana_folder" "this" {
  title = "Alerts"
}

resource "grafana_rule_group" "this" {
  for_each         = toset([for rule in var.alert_rules : rule.group])
  name             = each.key
  folder_uid       = grafana_folder.this.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = { for title, rule in var.alert_rules : title => rule if rule.group == each.key }
    content {
      name           = rule.key
      condition      = "C"
      for            = rule.value.for
      labels         = rule.value.labels
      annotations    = { for key, value in { summary = rule.value.summary, description = rule.value.description } : key => value if value != null }
      no_data_state  = "OK"
      exec_err_state = "Error"

      # NOTE: These three queries copy Grafana's own Prometheus rule conversion (pkg/services/ngalert/prom/query.go):
      # an empty result means no alert, so every series returned by the expr fires.
      data {
        ref_id         = "A"
        datasource_uid = rule.value.datasource
        relative_time_range {
          from = 600
          to   = 0
        }
        model = jsonencode({ refId = "A", expr = rule.value.expr, instant = true, range = false })
      }

      data {
        ref_id         = "B"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({ refId = "B", type = "math", expression = "is_number($A) || 1" })
      }

      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({ refId = "C", type = "threshold", expression = "B", conditions = [{ evaluator = { type = "gt", params = [0] } }] })
      }
    }
  }
}
