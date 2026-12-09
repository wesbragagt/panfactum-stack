variable "kube_prometheus_stack_version" {
  description = "The version of the kube-prometheus-stack to deploy"
  type        = string
  default     = "82.10.5"
}

variable "thanos_chart_version" {
  description = "The version of the bitnamilegacy/thanos helm chart to deploy"
  type        = string
  default     = "17.3.1"
}

variable "loki_chart_version" {
  description = "The version of the grafana/loki helm chart to deploy"
  type        = string
  default     = "6.40.0"
}

variable "thanos_image_version" {
  description = "The version of thanos images to use"
  type        = string
  default     = "v0.41.0"
}

variable "aws_iam_ip_allow_list" {
  description = "A list of IPs that can use the service account token to authenticate with AWS API"
  type        = list(string)
  default     = []
}

variable "grafana_domain" {
  description = "The domain on which to expose Grafana."
  type        = string
}

variable "grafana_basic_auth_enabled" {
  description = "Whether to enable username and password authentication. Should only be enabled during debugging."
  type        = bool
  default     = true // TODO: Change to false
}

variable "grafana_log_level" {
  description = "The log level for the grafana pods"
  type        = string
  default     = "error"
  validation {
    condition     = contains(["info", "error", "warn", "debug", "critical"], var.grafana_log_level)
    error_message = "Invalid grafana_log_level provided."
  }
}

variable "vault_domain" {
  description = "The domain of the Vault instance running in the cluster."
  type        = string
}


variable "vpa_enabled" {
  description = "Whether the VPA resources should be enabled"
  type        = bool
  default     = true
}

variable "ingress_enabled" {
  description = "Whether or not to enable the ingress for routing public traffic to prometheus stack components"
  type        = bool
  default     = false
}

variable "pull_through_cache_enabled" {
  description = "Whether to use the ECR pull through cache for the deployed images"
  type        = bool
  default     = true
}

variable "prometheus_operator_log_level" {
  description = "The log level for the prometheus operator pods"
  type        = string
  default     = "warn"
  validation {
    condition     = contains(["info", "error", "warn", "debug"], var.prometheus_operator_log_level)
    error_message = "Invalid prometheus_operator_log_level provided."
  }
}

variable "prometheus_log_level" {
  description = "The log level for the prometheus pods"
  type        = string
  default     = "warn"
  validation {
    condition     = contains(["info", "error", "warn", "debug"], var.prometheus_log_level)
    error_message = "Invalid prometheus_log_level provided."
  }
}

variable "alertmanager_log_level" {
  description = "The log level for the alertmanager pods"
  type        = string
  default     = "warn"
  validation {
    condition     = contains(["info", "error", "warn", "debug"], var.alertmanager_log_level)
    error_message = "Invalid alertmanager_log_level provided."
  }
}

variable "thanos_log_level" {
  description = "The log level for the thanos pods"
  type        = string
  default     = "warn"
  validation {
    condition     = contains(["info", "error", "warn", "debug"], var.thanos_log_level)
    error_message = "Invalid thanos_log_level provided."
  }
}

variable "prometheus_default_scrape_interval_seconds" {
  description = "The default interval between prometheus scrapes (in seconds)"
  type        = number
  default     = 60
}

variable "prometheus_storage_class_name" {
  description = "The storage class to use for local prometheus storage"
  type        = string
  default     = "ebs-standard"
}

variable "prometheus_local_storage_initial_size_gb" {
  description = "Number of GB to use for the local prometheus storage (before autoscaled)"
  type        = number
  default     = 2
}

variable "metrics_retention_resolution_raw" {
  description = "Number of days the raw metrics resolution should be kept"
  type        = number
  default     = 15
}

variable "metrics_retention_resolution_5m" {
  description = "Number of days 5m metrics resolution should be kept"
  type        = number
  default     = 90
}

variable "metrics_retention_resolution_1h" {
  description = "Number of days 1h metrics resolution should be kept"
  type        = number
  default     = 365 * 5
}

variable "thanos_compactor_disk_storage_gb" {
  description = "Number of GB for the ephemeral thanos compactor disk. See https://thanos.io/tip/components/compact.md/#disk"
  type        = number
  default     = 100
}

variable "thanos_compactor_storage_class_name" {
  description = "The storage class to use for the thanos compactor local storage"
  type        = string
  default     = "ebs-standard"
}

variable "thanos_store_gateway_storage_class_name" {
  description = "The storage class to use for the thanos store gateway local storage"
  type        = string
  default     = "ebs-standard"
}

variable "thanos_ruler_storage_class_name" {
  description = "The storage class to use for the thanos ruler local storage"
  type        = string
  default     = "ebs-standard"
}

variable "thanos_bucket_web_enable" {
  description = "Whether to enable the web dashboard for the Thanos bucket analyzer which can show debugging information about your metrics data"
  type        = bool
  default     = true
}

variable "thanos_bucket_web_domain" {
  description = "Domain to host the Thanos bucket web UI on. If not provided, will be on the same subdomain as grafana but with the thanos-bucket identifier (thanos-bucket.\\<grafana-subdomain\\>)"
  type        = string
  default     = null
}

variable "alertmanager_storage_class_name" {
  description = "The storage class to use for local alertmanager storage"
  type        = string
  default     = "ebs-standard"
}

variable "alertmanager_local_storage_initial_size_gb" {
  description = "Number of GB to use for the local alertmanager storage (before autoscaled)"
  type        = number
  default     = 2
}

variable "monitoring_etcd_enabled" {
  description = "Whether to monitor the Kubernetes API server's etcd instances. Only enable for debugging purposes as it contains a huge amount of metrics."
  type        = bool
  default     = false
}

variable "talos_control_plane_ips" {
  description = "Private IPs of Talos controllers. When set, Prometheus scrapes etcd on port 2381 and the kube-scheduler and kube-controller-manager static pods. The controllers must expose these metrics (aws_kube_talos monitoring_enabled)."
  type        = list(string)
  default     = []
}

variable "additional_tracked_resource_labels" {
  description = "Kubernetes resource labels to include in metric labels"
  type        = list(string)
  default     = []
}

variable "additional_tracked_resources" {
  description = "Additional Kubernetes resources to track in kube-state-metrics"
  type        = list(string)
  default     = []
}

variable "monitoring_enabled" {
  description = "Whether to add active monitoring to the deployed systems"
  type        = bool
  default     = false
}

variable "loki_storage_class_name" {
  description = "The storage class to use for local loki storage"
  type        = string
  default     = "ebs-standard"
}

variable "enhanced_ha_enabled" {
  description = "Whether to add extra high-availability scheduling constraints at the trade-off of increased cost"
  type        = bool
  default     = true
}

variable "kube_api_server_monitoring_enabled" {
  description = "Whether to enable monitoring of the API server"
  type        = bool
  default     = false
}

variable "panfactum_scheduler_enabled" {
  description = "Whether to use the Panfactum pod scheduler with enhanced bin-packing"
  type        = bool
  default     = true
}

variable "grafana_db_recovery_mode_enabled" {
  description = "Whether to enable recovery mode for the Grafana PostgreSQL database"
  type        = bool
  default     = false
}

variable "grafana_db_recovery_directory" {
  description = "The name of the directory in the backup bucket that contains the Grafana PostgreSQL backups and WAL archives"
  type        = string
  default     = null
}

variable "grafana_db_recovery_target_time" {
  description = "If provided, will recover the Grafana PostgreSQL database to the indicated target time in RFC 3339 format rather than to the latest data."
  type        = string
  default     = null
}

variable "grafana_db_backup_directory" {
  description = "The name of the directory in the backup bucket containing the backups files for the Grafana PostgreSQL database."
  type        = string
  default     = "initial"
}

variable "wait" {
  description = "Wait for resources to be in a ready state before proceeding. Disabling this flag will allow upgrades to proceed faster but will disable automatic rollbacks. As a result, manual intervention may be required for deployment failures."
  type        = bool
  default     = true
}

variable "spot_nodes_enabled" {
  description = "Whether to allow pods to schedule on spot nodes"
  type        = bool
  default     = true
}

variable "burstable_nodes_enabled" {
  description = "Whether to allow pods to schedule on burstable nodes"
  type        = bool
  default     = true
}

variable "controller_nodes_enabled" {
  description = "Whether to allow pods to schedule on EKS Node Group nodes (controller nodes)"
  type        = bool
  default     = true
}



variable "grafana_oidc_enabled" {
  description = "Provision Vault OIDC and configure Grafana OAuth. Basic authentication remains independently controlled."
  type        = bool
  default     = true
}

variable "az_spread_required" {
  description = "Require zone spread for stateful monitoring workloads and Grafana PostgreSQL."
  type        = bool
  default     = true
}

variable "operator_webhook_replicas" {
  description = "Number of operator webhook replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.operator_webhook_replicas >= 1 && floor(var.operator_webhook_replicas) == var.operator_webhook_replicas
    error_message = "operator_webhook_replicas must be an integer of at least 1."
  }
}

variable "prometheus_replicas" {
  description = "Number of prometheus replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.prometheus_replicas >= 1 && floor(var.prometheus_replicas) == var.prometheus_replicas
    error_message = "prometheus_replicas must be an integer of at least 1."
  }
}

variable "alertmanager_replicas" {
  description = "Number of alertmanager replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.alertmanager_replicas >= 1 && floor(var.alertmanager_replicas) == var.alertmanager_replicas
    error_message = "alertmanager_replicas must be an integer of at least 1."
  }
}

variable "grafana_replicas" {
  description = "Number of grafana replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.grafana_replicas >= 1 && floor(var.grafana_replicas) == var.grafana_replicas
    error_message = "grafana_replicas must be an integer of at least 1."
  }
}

variable "thanos_query_replicas" {
  description = "Number of thanos query replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.thanos_query_replicas >= 1 && floor(var.thanos_query_replicas) == var.thanos_query_replicas
    error_message = "thanos_query_replicas must be an integer of at least 1."
  }
}

variable "thanos_frontend_replicas" {
  description = "Number of thanos frontend replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.thanos_frontend_replicas >= 1 && floor(var.thanos_frontend_replicas) == var.thanos_frontend_replicas
    error_message = "thanos_frontend_replicas must be an integer of at least 1."
  }
}

variable "thanos_store_gateway_replicas" {
  description = "Number of thanos store gateway replicas."
  type        = number
  default     = 2
  validation {
    condition     = var.thanos_store_gateway_replicas >= 1 && floor(var.thanos_store_gateway_replicas) == var.thanos_store_gateway_replicas
    error_message = "thanos_store_gateway_replicas must be an integer of at least 1."
  }
}

variable "prometheus_memory_request_mb" {
  description = "prometheus memory request mb."
  type        = number
  default     = 1000
  validation {
    condition     = var.prometheus_memory_request_mb >= 64 && floor(var.prometheus_memory_request_mb) == var.prometheus_memory_request_mb
    error_message = "prometheus_memory_request_mb must be an integer of at least 64."
  }
}

variable "prometheus_memory_limit_mb" {
  description = "prometheus memory limit mb."
  type        = number
  default     = 1300
  validation {
    condition     = var.prometheus_memory_limit_mb >= 64 && floor(var.prometheus_memory_limit_mb) == var.prometheus_memory_limit_mb
    error_message = "prometheus_memory_limit_mb must be an integer of at least 64."
  }
}

variable "kube_state_metrics_memory_request_mb" {
  description = "kube state metrics memory request mb."
  type        = number
  default     = 300
  validation {
    condition     = var.kube_state_metrics_memory_request_mb >= 32 && floor(var.kube_state_metrics_memory_request_mb) == var.kube_state_metrics_memory_request_mb
    error_message = "kube_state_metrics_memory_request_mb must be an integer of at least 32."
  }
}

variable "kube_state_metrics_memory_limit_mb" {
  description = "kube state metrics memory limit mb."
  type        = number
  default     = 390
  validation {
    condition     = var.kube_state_metrics_memory_limit_mb >= 32 && floor(var.kube_state_metrics_memory_limit_mb) == var.kube_state_metrics_memory_limit_mb
    error_message = "kube_state_metrics_memory_limit_mb must be an integer of at least 32."
  }
}

variable "thanos_vpa_minimum_memory_mb" {
  description = "thanos vpa minimum memory mb."
  type        = number
  default     = 1000
  validation {
    condition     = var.thanos_vpa_minimum_memory_mb >= 32 && floor(var.thanos_vpa_minimum_memory_mb) == var.thanos_vpa_minimum_memory_mb
    error_message = "thanos_vpa_minimum_memory_mb must be an integer of at least 32."
  }
}

variable "redis_replicas" {
  description = "redis replicas."
  type        = number
  default     = 3
  validation {
    condition     = var.redis_replicas >= 1 && floor(var.redis_replicas) == var.redis_replicas
    error_message = "redis_replicas must be an integer of at least 1."
  }
}

variable "redis_minimum_memory_mb" {
  description = "redis minimum memory mb."
  type        = number
  default     = 1000
  validation {
    condition     = var.redis_minimum_memory_mb >= 25 && floor(var.redis_minimum_memory_mb) == var.redis_minimum_memory_mb
    error_message = "redis_minimum_memory_mb must be an integer of at least 25."
  }
}

variable "grafana_db_instances" {
  description = "grafana db instances."
  type        = number
  default     = 2
  validation {
    condition     = var.grafana_db_instances >= 1 && floor(var.grafana_db_instances) == var.grafana_db_instances
    error_message = "grafana_db_instances must be an integer of at least 1."
  }
}

variable "grafana_db_minimum_memory_mb" {
  description = "grafana db minimum memory mb."
  type        = number
  default     = 500
  validation {
    condition     = var.grafana_db_minimum_memory_mb >= 500 && floor(var.grafana_db_minimum_memory_mb) == var.grafana_db_minimum_memory_mb
    error_message = "grafana_db_minimum_memory_mb must be an integer of at least 500."
  }
}

variable "grafana_db_pooler_minimum_memory_mb" {
  description = "grafana db pooler minimum memory mb."
  type        = number
  default     = 25
  validation {
    condition     = var.grafana_db_pooler_minimum_memory_mb >= 25 && floor(var.grafana_db_pooler_minimum_memory_mb) == var.grafana_db_pooler_minimum_memory_mb
    error_message = "grafana_db_pooler_minimum_memory_mb must be an integer of at least 25."
  }
}

variable "redis_allow_single_node" {
  description = "Opt into the shared Redis module single-node scheduling and quorum mode; use with redis_replicas = 1."
  type        = bool
  default     = false
}

variable "grafana_db_controller_nodes_enabled" {
  description = "Allow Grafana database and pooler on controller nodes."
  type        = bool
  default     = false
}

variable "grafana_db_burstable_nodes_enabled" {
  description = "Override database placement; null inherits the corresponding monitoring placement setting."
  type        = bool
  default     = null
}

variable "grafana_db_spot_nodes_enabled" {
  description = "Override database placement; null inherits the corresponding monitoring placement setting."
  type        = bool
  default     = null
}

variable "oidc_provider_arn" {
  description = "Forwarded to every AWS service-account authentication module, including Grafana PostgreSQL."
  type        = string
  default     = null
}

variable "oidc_issuer_url" {
  description = "Forwarded to every AWS service-account authentication module, including Grafana PostgreSQL."
  type        = string
  default     = null
}

variable "alert_receivers" {
  description = "Additional Alertmanager receivers. Each receiver gets alerts at or above min_severity (critical or warning). Slack webhook URLs are stored in a Kubernetes Secret and read by Alertmanager from a file."
  type = list(object({
    name         = string
    min_severity = optional(string, "critical")
    slack = object({
      webhook_url = string
      channel     = optional(string)
    })
  }))
  default   = []
  sensitive = true

  validation {
    condition     = alltrue([for r in var.alert_receivers : contains(["critical", "warning"], r.min_severity)])
    error_message = "min_severity must be critical or warning."
  }

  validation {
    condition     = length(distinct([for r in var.alert_receivers : r.name])) == length(var.alert_receivers)
    error_message = "Receiver names must be unique."
  }

  validation {
    condition     = alltrue([for r in var.alert_receivers : r.name != "null"])
    error_message = "The receiver name null is reserved for the Watchdog route."
  }

  validation {
    condition     = alltrue([for r in var.alert_receivers : can(regex("^[a-z0-9-]+$", r.name))])
    error_message = "Receiver names are used as Secret keys and must match ^[a-z0-9-]+$."
  }
}

variable "cluster_subnet_ids" {
  description = "Forwarded to every AWS service-account authentication module, including Grafana PostgreSQL."
  type        = list(string)
  default     = null
}

variable "ip_restrictions_enabled" {
  description = "Forwarded to every AWS service-account authentication module, including Grafana PostgreSQL."
  type        = bool
  default     = true
}

variable "prometheus_extra_helm_values" {
  description = "Additional Helm values merged after module defaults. Prefer explicit typed options when available."
  type        = any
  default     = {}
}

variable "thanos_extra_helm_values" {
  description = "Additional Helm values merged after module defaults. Prefer explicit typed options when available."
  type        = any
  default     = {}
}
