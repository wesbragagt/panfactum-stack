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
    # NOTE: KubeTalosAPIAccessConfig is an unnamed document, which may appear only once, so every
    # Talos API consumer shares it. Any listed namespace may request any listed role, so enabling
    # etcd_defrag lets every listed namespace request os:operator.
    yamlencode({
      apiVersion                  = "v1alpha1", kind = "KubeTalosAPIAccessConfig"
      allowedRoles                = concat(["os:etcd:backup", "os:reader"], local.etcd_defrag_enabled ? ["os:operator"] : [])
      allowedKubernetesNamespaces = concat([local.backup_namespace, local.operator_access_namespace], local.etcd_defrag_enabled ? [local.etcd_defrag_namespace] : [])
    })
  ]
}
