variable "grafana_url" {
  description = "Base URL of the Grafana instance receiving alerts."
  type        = string
}

variable "grafana_auth" {
  description = "Grafana provider authentication supplied through TF_VAR_grafana_auth, never written into the caller."
  type        = string
  sensitive   = true
}

variable "contact_points" {
  description = "Contact point name mapped to its integrations and the alert labels routed to it. The one contact point without matchers receives every alert that no other contact point matches."
  type = map(object({
    matchers = optional(map(string), {})
    slack = optional(object({
      url       = optional(string)
      token     = optional(string)
      recipient = optional(string)
    }))
    email = optional(object({
      addresses = list(string)
    }))
    webhook = optional(object({
      url = string
    }))
  }))

  validation {
    condition     = length([for contact_point in var.contact_points : contact_point if length(contact_point.matchers) == 0]) == 1
    error_message = "Exactly one contact point must have no matchers; it is the default route."
  }

  validation {
    condition     = alltrue([for contact_point in var.contact_points : anytrue([contact_point.slack != null, contact_point.email != null, contact_point.webhook != null])])
    error_message = "Every contact point needs at least one of slack, email or webhook."
  }

  validation {
    condition     = alltrue([for contact_point in var.contact_points : contact_point.slack == null ? true : contact_point.slack.url != null ? contact_point.slack.token == null && contact_point.slack.recipient == null : contact_point.slack.token != null && contact_point.slack.recipient != null])
    error_message = "Slack needs either an incoming webhook url, or a bot token with a recipient channel, not both."
  }
}

variable "alert_rules" {
  description = "Alert title mapped to a Prometheus-style rule. The alert fires for every series the expr returns, as in a PrometheusRule."
  type = map(object({
    expr        = string
    summary     = string
    for         = optional(string, "5m")
    group       = optional(string, "Platform")
    labels      = optional(map(string), { severity = "warning" })
    description = optional(string)
    datasource  = optional(string, "thanos")
  }))
  default = {}
}
