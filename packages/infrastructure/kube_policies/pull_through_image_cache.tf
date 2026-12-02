locals {
  pull_through_cache_registry = "${try(data.aws_caller_identity.current[0].account_id, "")}.dkr.ecr.${data.aws_region.current.region}.amazonaws.com"
  registry_replacements = [
    { host = "ghcr.io", prefix = "github" },
    { host = "cr.l5d.io", prefix = "github" }, // Linkerd also hosts their images on GitHub
    { host = "docker.io", prefix = "docker-hub" },
    { host = "index.docker.io", prefix = "docker-hub" },
    { host = "quay.io", prefix = "quay" },
    { host = "registry.k8s.io", prefix = "kubernetes" },
    { host = "public.ecr.aws", prefix = "ecr-public" }
  ]

  cel_pod_fields = ["containers", "initContainers"]
  cel_containers = {
    for field in local.cel_pod_fields : field => "object.spec.?${field}.orValue([])"
  }

  cel_pull_through_cache_mutations = var.pull_through_cache_enabled && !var.cluster_wide_pull_through_cache_enabled ? [for field in local.cel_pod_fields : {
    patchType = "JSONPatch"
    jsonPatch = {
      expression = <<-CEL
        request.operation != "CREATE" ||
          object.metadata.?labels[?"panfactum.com/pull-through-cache-enabled"].orValue("") == "false" ? [] :
          ${local.cel_containers[field]}.map(c, cel.bind(
            registry, ${jsonencode(local.registry_replacements)}.filter(r, c.image.startsWith(r.host + "/")),
            cel.bind(
              isShort, c.image.contains(":") && !c.image.split(":")[0].contains("."),
              size(registry) == 0 && !isShort ? [] : [
                cel.bind(
                  prefix, size(registry) != 0 ? registry[0].prefix : "docker-hub",
                  cel.bind(
                    path, size(registry) != 0 ? c.image.substring(size(registry[0].host) + 1) : c.image,
                    JSONPatch{
                      op: "replace",
                      path: "/spec/${field}/" + string(${local.cel_containers[field]}.indexOf(c)) + "/image",
                      value: ${jsonencode(local.pull_through_cache_registry)} + "/" + prefix + "/" +
                        (prefix == "docker-hub" && !path.contains("/") ? "library/" : "") + path
                    }
                  )
                )
              ]
            )
          )).flatten()
      CEL
    }
  }] : []
}
