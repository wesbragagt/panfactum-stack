resource "grafana_contact_point" "this" {
  for_each = var.contact_points
  name     = each.key

  dynamic "slack" {
    for_each = each.value.slack == null ? [] : [each.value.slack]
    content {
      url       = slack.value.url
      token     = slack.value.token
      recipient = slack.value.recipient
    }
  }

  dynamic "email" {
    for_each = each.value.email == null ? [] : [each.value.email]
    content {
      addresses = email.value.addresses
    }
  }

  dynamic "webhook" {
    for_each = each.value.webhook == null ? [] : [each.value.webhook]
    content {
      url = webhook.value.url
    }
  }
}

# NOTE: Grafana keeps one notification policy tree per org; this resource replaces it and resets it to the default on destroy.
resource "grafana_notification_policy" "this" {
  contact_point = grafana_contact_point.this[one([for name, contact_point in var.contact_points : name if length(contact_point.matchers) == 0])].name
  group_by      = ["grafana_folder", "alertname"]

  dynamic "policy" {
    for_each = { for name, contact_point in var.contact_points : name => contact_point if length(contact_point.matchers) > 0 }
    content {
      contact_point = grafana_contact_point.this[policy.key].name

      dynamic "matcher" {
        for_each = policy.value.matchers
        content {
          label = matcher.key
          match = "="
          value = matcher.value
        }
      }
    }
  }
}
