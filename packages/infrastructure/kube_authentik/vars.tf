variable "namespace" {
  description = "Kubernetes namespace to deploy the resources into"
  type        = string
  default     = "authentik"
}

variable "authentik_helm_version" {
  description = "The version of the Authentik helm chart to deploy"
  type        = string
  default     = "2024.10.5"
}

variable "vpa_enabled" {
  description = "Whether the VPA resources should be enabled"
  type        = bool
  default     = true
}

variable "pull_through_cache_enabled" {
  description = "Whether to use the ECR pull through cache for the deployed images"
  type        = bool
  default     = true
}

variable "aws_iam_ip_allow_list" {
  description = "A list of IPs that can use the service account token to authenticate with AWS API"
  type        = list(string)
  default     = []
}

variable "log_level" {
  description = "The log level for the Authentik pods"
  type        = string
  default     = "debug"
  validation {
    condition     = contains(["info", "error", "trace", "debug"], var.log_level)
    error_message = "Invalid log_level provided."
  }
}

variable "error_reporting_enabled" {
  description = "True iff errors should be reported to Authentik for telemetry purposes"
  type        = bool
  default     = true
}


variable "ingress_enabled" {
  description = "Whether to enable ingress to the Authentik server"
  type        = bool
  default     = false
}

variable "cdn_mode_enabled" {
  description = "Whether to enable CDN mode for the Vault ingress"
  type        = bool
  default     = true
}

variable "domain" {
  description = "A list of domains from which authentik will serve traffic"
  type        = string
  default     = null
}

variable "smtp_user" {
  description = "The user to use for SMTP authentication for email sending"
  type        = string
}

variable "smtp_password" {
  description = "The password to use for SMTP authentication for email sending"
  type        = string
  sensitive   = true
}

variable "smtp_host" {
  description = "The SMTP server for email sending"
  type        = string
}

variable "email_from_address" {
  description = "The 'from' address to use for sent emails"
  type        = string
}

variable "akadmin_email" {
  description = "The email address to use for the root authentik administrator. Warning: must be changed manually once applied."
  type        = string
}

variable "monitoring_enabled" {
  description = "Whether to add active monitoring to the deployed systems"
  type        = bool
  default     = false
}

variable "sla_target" {
  description = "The Panfactum SLA level for the module deployment. 1 = lowest uptime (99.9%), lowest cost -- 3 = highest uptime (99.999%), highest Cost"
  type        = number
  default     = 3

  validation {
    condition     = var.sla_target <= 3 && var.sla_target >= 1
    error_message = "sla_target must be one of: 1, 2, 3"
  }
}

variable "panfactum_scheduler_enabled" {
  description = "Whether to use the Panfactum pod scheduler with enhanced bin-packing"
  type        = bool
  default     = true
}

variable "db_recovery_mode_enabled" {
  description = "Whether to enable recovery mode for the PostgreSQL database"
  type        = bool
  default     = false
}

variable "db_recovery_directory" {
  description = "The name of the directory in the backup bucket that contains the PostgreSQL backups and WAL archives"
  type        = string
  default     = null
}

variable "db_backup_directory" {
  description = "The name of the directory in the backup bucket containing the backups files."
  type        = string
  default     = "initial"
}

variable "db_recovery_target_time" {
  description = "If provided, will recover the PostgreSQL database to the indicated target time in RFC 3339 format rather than to the latest data."
  type        = string
  default     = null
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

variable "organization_name" {
  description = "The name of the organization for which Authentik serves as the IdP"
  type        = string
}
variable "db_initial_storage_gb" {
  description = "Optional db initial storage gb override; preserves the existing deployment default."
  type        = number
  default     = 10
}

variable "db_instances" {
  description = "Optional db instances override; preserves the existing deployment default."
  type        = number
  default     = 2
}

variable "db_minimum_memory_mb" {
  description = "Optional db minimum memory mb override; preserves the existing deployment default."
  type        = number
  default     = 1000
}

variable "db_controller_nodes_enabled" {
  description = "Optional db controller nodes enabled override; preserves the existing deployment default."
  type        = bool
  default     = false
}

variable "db_az_spread_required" {
  description = "Optional db az spread required override; preserves the existing deployment default."
  type        = bool
  default     = true
}

variable "redis_replicas" {
  description = "Optional redis replicas override; preserves the existing deployment default."
  type        = number
  default     = 3
}

variable "redis_allow_single_node" {
  description = "Optional redis allow single node override; preserves the existing deployment default."
  type        = bool
  default     = false
}

variable "server_replicas" {
  description = "Optional server replicas override; preserves the existing deployment default."
  type        = number
  default     = 2
}

variable "oidc_provider_arn" {
  description = "Optional oidc provider arn override; preserves the existing deployment default."
  type        = string
  default     = null
}

variable "oidc_issuer_url" {
  description = "Optional oidc issuer url override; preserves the existing deployment default."
  type        = string
  default     = null
}

variable "ip_restrictions_enabled" {
  description = "Optional ip restrictions enabled override; preserves the existing deployment default."
  type        = bool
  default     = true
}

variable "cluster_subnet_ids" {
  description = "Optional cluster subnet ids override; preserves the existing deployment default."
  type        = list(string)
  default     = null
}

variable "db_node_selector" {
  description = "Required labels for database placement."
  type        = map(string)
  default     = {}
}
variable "redis_controller_nodes_required" {
  description = "Require retained controller placement for Redis."
  type        = bool
  default     = false
}

variable "redis_enabled" {
  description = "Whether to deploy Redis; Authentik 2025.10 and later do not use it."
  type        = bool
  default     = true
}

variable "db_storage_class_name" {
  description = "StorageClass for the database PVCs. Null uses the kube_pg_cluster default."
  type        = string
  default     = null
}

variable "db_volume_snapshot_backups_enabled" {
  description = "Whether the database uses CSI VolumeSnapshot backups. Disable on storage without a snapshot driver. Null uses the kube_pg_cluster default."
  type        = bool
  default     = null
}

variable "db_storage_auto_resize_enabled" {
  description = "Whether the database PVCs get the topolvm autoresize annotations. Disable on storage that cannot expand volumes. Null uses the kube_pg_cluster default."
  type        = bool
  default     = null
}

variable "db_wal_keep_size_gb" {
  description = "Database wal_keep_size in GB. Null uses the kube_pg_cluster default."
  type        = number
  default     = null
}

variable "db_max_slot_wal_keep_size_gb" {
  description = "Database max_slot_wal_keep_size in GB; also added to the PVC size. Null uses the kube_pg_cluster default."
  type        = number
  default     = null
}

variable "db_kyverno_cel_policies_enabled" {
  description = "Compatibility input for existing callers. Kyverno policies always use CEL."
  type        = bool
  default     = true
  nullable    = false

  validation {
    condition     = var.db_kyverno_cel_policies_enabled
    error_message = "Kyverno policies require CEL. Remove this input or set it to true."
  }
}

variable "db_aws_local_endpoint" {
  description = "Development simulators only: Pod-reachable S3 endpoint for database backups with static keys instead of IRSA. Null keeps AWS and IRSA."
  type        = string
  default     = null
}

variable "smtp_port" {
  description = "The SMTP server port for email sending."
  type        = number
  default     = 587
}

variable "smtp_use_tls" {
  description = "Whether Authentik uses STARTTLS to the SMTP server. Disable only for a local plaintext mail sink."
  type        = bool
  default     = true
}

variable "local_gateway" {
  description = "Local development only: attach an HTTPRoute for var.domain to this Gateway listener instead of using kube_ingress. Null creates no route."
  type = object({
    name         = string
    namespace    = string
    section_name = string
  })
  default = null
}

variable "db_connection_pooler_enabled" {
  description = "Whether Authentik connects through the transaction-mode PgBouncer pooler. False connects to the read-write Service directly, so migrations keep session semantics (advisory lock, search_path, prepared statements)."
  type        = bool
  default     = true
}

variable "media_reload_enabled" {
  description = "Whether Reloader rolls Authentik when the media ConfigMap changes. False annotates the ConfigMap with reloader.stakater.com/ignore; the directory volume still receives updates through the kubelet, so dependent modules can write media without restarting a single-replica server mid-apply."
  type        = bool
  default     = true
}
