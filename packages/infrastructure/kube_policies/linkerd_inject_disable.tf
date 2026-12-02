resource "kubectl_manifest" "linkerd_identity_global_context" {
  yaml_body = yamlencode({
    apiVersion = "kyverno.io/v2alpha1"
    kind       = "GlobalContextEntry"
    metadata = {
      name   = "linkerd-identity-count"
      labels = data.pf_kube_labels.labels.labels
    }
    spec = {
      apiCall = {
        urlPath         = "/api/v1/namespaces/linkerd/pods?fieldSelector=status.phase=Running&labelSelector=linkerd.io/control-plane-component=identity"
        refreshInterval = "60s"
      }
    }
  })
  force_conflicts   = true
  server_side_apply = true
}

resource "kubectl_manifest" "linkerd_destination_global_context" {
  yaml_body = yamlencode({
    apiVersion = "kyverno.io/v2alpha1"
    kind       = "GlobalContextEntry"
    metadata = {
      name   = "linkerd-destination-count"
      labels = data.pf_kube_labels.labels.labels
    }
    spec = {
      apiCall = {
        urlPath         = "/api/v1/namespaces/linkerd/pods?fieldSelector=status.phase=Running&labelSelector=linkerd.io/control-plane-component=destination"
        refreshInterval = "60s"
      }
    }
  })
  force_conflicts   = true
  server_side_apply = true
}
