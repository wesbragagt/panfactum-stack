resource "kubectl_manifest" "scheduler_global_context" {
  count = var.panfactum_scheduler_enabled ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "kyverno.io/v2alpha1"
    kind       = "GlobalContextEntry"
    metadata = {
      name   = "scheduler-pods"
      labels = data.pf_kube_labels.labels.labels
    }
    spec = {
      apiCall = {
        urlPath         = var.panfactum_scheduler_talos_enabled ? "/api/v1/namespaces/kube-system/pods?fieldSelector=status.phase=Running&labelSelector=component%3Dkube-scheduler" : "/api/v1/namespaces/scheduler/pods?fieldSelector=status.phase=Running"
        refreshInterval = "60s"
      }
    }
  })
  force_conflicts   = true
  server_side_apply = true
}
