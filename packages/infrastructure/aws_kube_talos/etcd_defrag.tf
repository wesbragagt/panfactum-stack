locals {
  etcd_defrag_enabled   = var.etcd_defrag != null
  etcd_defrag_namespace = "etcd-defrag"
  etcd_defrag_manifests = [for defrag in var.etcd_defrag[*] : [
    {
      apiVersion = "v1", kind = "Namespace"
      metadata   = { name = local.etcd_defrag_namespace, labels = { "pod-security.kubernetes.io/enforce" = "restricted" } }
    },
    {
      apiVersion = "talos.dev/v1alpha1", kind = "ServiceAccount"
      metadata   = { name = "etcd-defrag-talos", namespace = local.etcd_defrag_namespace }
      spec       = { roles = ["os:operator"] }
    },
    {
      apiVersion = "batch/v1", kind = "CronJob"
      # NOTE: Reloader runs with --auto-reload-all and recreates Jobs when the Talos ServiceAccount Secret rotates, which races the Job controller. The jobTemplate copy covers the Jobs this CronJob creates.
      metadata = {
        name        = "etcd-defrag", namespace = local.etcd_defrag_namespace
        annotations = { "reloader.stakater.com/auto" = "false" }
      }
      spec = {
        schedule                = defrag.schedule, timeZone = defrag.time_zone, concurrencyPolicy = "Forbid"
        startingDeadlineSeconds = 600, successfulJobsHistoryLimit = 1, failedJobsHistoryLimit = 3
        jobTemplate = {
          metadata = { annotations = { "reloader.stakater.com/auto" = "false" } }
          spec = {
            backoffLimit = 0, activeDeadlineSeconds = 900, ttlSecondsAfterFinished = 86400
            template = {
              metadata = { labels = { app = "etcd-defrag" } }
              spec = {
                restartPolicy = "Never", automountServiceAccountToken = false
                affinity = {
                  nodeAffinity = {
                    preferredDuringSchedulingIgnoredDuringExecution = [{
                      weight = 100
                      preference = {
                        matchExpressions = [{ key = "node-role.kubernetes.io/control-plane", operator = "DoesNotExist" }]
                      }
                    }]
                  }
                }
                tolerations = [
                  { key = "node-role.kubernetes.io/control-plane", operator = "Exists", effect = "NoSchedule" },
                  { key = "controller", operator = "Equal", value = "true", effect = "NoSchedule" },
                ]
                securityContext = { runAsNonRoot = true, runAsUser = 1000, runAsGroup = 1000, fsGroup = 1000, seccompProfile = { type = "RuntimeDefault" } }
                containers = [{
                  name = "defrag"
                  # NOTE: The official talosctl image is scratch-based and has no shell, so it is mounted as an image volume into busybox, which runs the script.
                  image   = "public.ecr.aws/docker/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
                  command = ["sh", "-c", file("${path.module}/scripts/etcd_defrag.sh")]
                  env = [
                    { name = "TALOSCONFIG", value = "/var/run/secrets/talos.dev/config" },
                    { name = "PATH", value = "/opt/talosctl:/bin" },
                    { name = "HOME", value = "/tmp" },
                    # NOTE: talosctl etcd status reports DB size and in-use bytes but not the backend quota, which is the etcd default of 2 GiB.
                    { name = "CONTROLLER_IPS", value = join(" ", var.control_plane[*].private_ip) },
                    { name = "QUOTA_BYTES", value = "2147483648" },
                    { name = "MIN_DB_PERCENT", value = "50" },
                    # NOTE: Matches the etcdDatabaseHighFragmentationRatio alert threshold of the etcd mixin.
                    { name = "MAX_IN_USE_PERCENT", value = "50" },
                    { name = "DRY_RUN", value = "false" }
                  ]
                  volumeMounts = [
                    { name = "talos", mountPath = "/var/run/secrets/talos.dev", readOnly = true },
                    { name = "talosctl", mountPath = "/opt/talosctl", readOnly = true },
                    { name = "tmp", mountPath = "/tmp" }
                  ]
                  securityContext = { allowPrivilegeEscalation = false, readOnlyRootFilesystem = true, capabilities = { drop = ["ALL"] } }
                  resources       = { requests = { cpu = "50m", memory = "64Mi" }, limits = { memory = "256Mi" } }
                }]
                volumes = [
                  { name = "tmp", emptyDir = { sizeLimit = "64Mi" } },
                  { name = "talos", secret = { secretName = "etcd-defrag-talos" } },
                  { name = "talosctl", image = { reference = "ghcr.io/siderolabs/talosctl:${var.talos_version}", pullPolicy = "IfNotPresent" } }
                ]
              }
            }
          }
        }
      }
    }
  ]]
  etcd_defrag_config_patches = [for manifests in local.etcd_defrag_manifests : yamlencode({
    cluster = {
      inlineManifests = [for index, manifest in manifests : {
        name     = "etcd-defrag-${index}"
        contents = yamlencode(manifest)
      }]
    }
  })]
}
