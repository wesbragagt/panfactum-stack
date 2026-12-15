terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.5.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "3.0.1"
    }
    random = {
      source  = "hashicorp/random"
      version = "3.9.1"
    }
    pf = {
      source  = "panfactum/pf"
      version = "0.0.7"
    }
  }
}

resource "kubernetes_config_map" "renovate" {
  metadata {
    name      = "renovate"
    namespace = var.namespace
  }
  data = {
    "github-token.mjs" = file("${path.module}/scripts/github-token.mjs")
    # NOTE: global config only sets defaults; a repository's own renovate.json overrides them.
    "config.json" = jsonencode({
      conservative = {
        extends  = ["config:recommended"]
        schedule = ["before 6am on monday"]
      }
      balanced = {
        extends           = ["config:recommended"]
        minimumReleaseAge = "3 days"
        packageRules      = [{ matchUpdateTypes = ["minor", "patch", "pin", "digest"], automerge = true }]
      }
      security = {
        extends                = ["config:recommended"]
        osvVulnerabilityAlerts = true
        vulnerabilityAlerts    = { enabled = true }
        # NOTE: without it Renovate folds a patch into the newer minor update, which the rule below disables.
        separateMinorPatch = true
        # NOTE: disabling by update type keeps patch lookups; vulnerability fixes force enabled=true over this rule.
        packageRules = [{
          matchUpdateTypes = ["major", "minor", "pin", "pinDigest", "digest", "lockFileMaintenance", "lockfileUpdate", "rollback", "bump", "replacement"]
          enabled          = false
        }]
      }
      aggressive = {
        extends      = ["config:recommended", "group:allNonMajor"]
        packageRules = [{ matchUpdateTypes = ["minor", "patch", "pin", "digest"], automerge = true }]
      }
    }[var.preset])
  }
}

module "renovate" {
  source = "../kube_cron_job"

  name                       = "renovate"
  namespace                  = var.namespace
  cron_schedule              = var.cron_schedule
  pull_through_cache_enabled = var.pull_through_cache_enabled
  linkerd_enabled            = false
  # NOTE: the installation token expires after 1 hour, so a run must end before it does.
  active_deadline_seconds = 55 * 60
  backoff_limit           = 1
  # NOTE: containerbase installs tools into group-0-writable /opt/containerbase, so the pod needs supplementary group 0.
  mount_owner = 0

  common_env = {
    RENOVATE_PLATFORM      = "github"
    RENOVATE_REPOSITORIES  = join(",", var.repositories)
    RENOVATE_BINARY_SOURCE = "install"
    RENOVATE_CONFIG_FILE   = "/renovate/config.json"
  }
  common_env_from_secrets = {
    for env, key in { GITHUB_APP_ID = "app_id", GITHUB_INSTALLATION_ID = "installation_id", GITHUB_APP_PRIVATE_KEY = "private_key" } :
    env => { secret_name = "github-app", key = key }
  }

  config_map_mounts = {
    (kubernetes_config_map.renovate.metadata[0].name) = { mount_path = "/renovate" }
  }
  tmp_directories = {
    tmp = { mount_path = "/tmp", size_mb = 4096, node_local = true }
  }

  containers = [{
    name             = "renovate"
    image_registry   = "ghcr.io"
    image_repository = "renovatebot/renovate"
    image_tag        = "45.35.2@sha256:180e4b004327273361388434e62b916fc8555e8041ff5ec1a997df9b2a9cccdb"
    command = ["bash", "-c", <<-EOT
      set -euo pipefail
      RENOVATE_TOKEN=$(node /renovate/github-token.mjs)
      export RENOVATE_TOKEN
      # NOTE: the App key is a pod-wide variable; Renovate and the package managers it runs never need it.
      unset GITHUB_APP_PRIVATE_KEY
      exec /usr/local/sbin/renovate-entrypoint.sh renovate
    EOT
    ]
    uid            = 12021
    read_only      = false
    minimum_memory = 1024
    minimum_cpu    = 250
  }]
}
