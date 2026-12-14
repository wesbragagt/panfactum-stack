resource "kubectl_manifest" "isolate_pr_jobs" {
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "isolate-pr-jobs"
      namespace = module.namespace.namespace
    }
    spec = {
      endpointSelector = { matchLabels = { "cicd.homelab/isolated-job" = "true" } }
      ingress          = [{}]
      egress = [
        {
          toEndpoints = [{ matchLabels = {
            "k8s:io.kubernetes.pod.namespace" = "core-dns"
            "k8s:k8s-app"                     = "kube-dns"
          } }]
          toPorts = [{ ports = [{ port = "53", protocol = "ANY" }] }]
        },
        {
          # NOTE: Cilium matches the API server by endpoint port, not the 443 service port.
          toEntities = ["kube-apiserver"]
          toPorts    = [{ ports = [{ port = "6443", protocol = "TCP" }] }]
        },
        {
          toCIDRSet = [{
            cidr = "0.0.0.0/0"
            except = [
              "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
              "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4", "240.0.0.0/4",
            ]
          }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  })
}
