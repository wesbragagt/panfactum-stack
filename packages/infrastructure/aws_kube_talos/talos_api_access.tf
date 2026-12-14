locals {
  operator_access_namespace = "talos-operator-access"
  talos_api_access_config_patches = [
    yamlencode({
      cluster = {
        inlineManifests = [for index, manifest in [
          {
            apiVersion = "v1", kind = "Namespace"
            metadata   = { name = local.operator_access_namespace, labels = { "pod-security.kubernetes.io/enforce" = "restricted" } }
          },
          # NOTE: Every pf:* group can read Secrets, so this ServiceAccount must keep only os:reader.
          {
            apiVersion = "talos.dev/v1alpha1", kind = "ServiceAccount"
            metadata   = { name = "operator-reader", namespace = local.operator_access_namespace }
            spec       = { roles = ["os:reader"] }
          }
        ] : { name = "talos-operator-access-${index}", contents = yamlencode(manifest) }]
      }
    }),
    # NOTE: The unnamed access config is one document, so every listed namespace can request os:operator, not just etcd-ops.
    yamlencode({
      apiVersion                  = "v1alpha1", kind = "KubeTalosAPIAccessConfig"
      allowedRoles                = ["os:etcd:backup", "os:operator", "os:reader"]
      allowedKubernetesNamespaces = [local.etcd_ops_namespace, local.operator_access_namespace]
    })
  ]
}
