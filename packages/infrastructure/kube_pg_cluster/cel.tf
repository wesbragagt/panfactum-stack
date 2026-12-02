locals {
  cel_resource_policy = {
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata   = { name = "${var.pg_cluster_namespace}-cnpg-adjustments-${local.cluster_name}", labels = data.pf_kube_labels.labels.labels }
    spec = {
      failurePolicy = "Ignore"
      evaluation    = { admission = { enabled = true }, mutateExisting = { enabled = true } }
      matchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.pg_cluster_namespace } }
        resourceRules     = [{ apiGroups = ["postgresql.cnpg.io"], apiVersions = ["v1"], operations = ["CREATE", "UPDATE"], resources = ["clusters", "clusters/status"], resourceNames = [local.cluster_name] }]
      }
      mutations = [{ patchType = "ApplyConfiguration", applyConfiguration = {
        expression = <<-CEL
          Object{spec:Object.spec{resources:Object.spec.resources{
            requests:{'memory':'${var.pg_minimum_memory_mb}Mi','cpu':'${var.pg_minimum_cpu_millicores}m'},
            limits:{'memory':'${max(var.pg_minimum_memory_mb, coalesce(var.pg_non_vpa_memory_limit_mb, ceil(var.pg_minimum_memory_mb * 1.1)))}Mi'}
          }}}
        CEL
      } }]
    }
  }
  cel_vpa_adjustments = {
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata   = { name = "${var.pg_cluster_namespace}-cnpg-vpa-adjustments-${local.cluster_name}", labels = data.pf_kube_labels.labels.labels }
    spec = {
      evaluation = { admission = { enabled = true }, mutateExisting = { enabled = true } }
      matchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.pg_cluster_namespace } }
        resourceRules = [{
          apiGroups     = ["autoscaling.k8s.io"]
          apiVersions   = ["v1"]
          operations    = ["CREATE", "UPDATE"]
          resources     = ["verticalpodautoscalers", "verticalpodautoscalers/status"]
          resourceNames = [local.cluster_name]
        }]
      }
      targetMatchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.pg_cluster_namespace } }
        resourceRules     = [{ apiGroups = ["postgresql.cnpg.io"], apiVersions = ["v1"], operations = ["*"], resources = ["clusters"], resourceNames = [local.cluster_name] }]
        expression        = "resource.Get('postgresql.cnpg.io/v1', 'clusters', ${jsonencode(var.pg_cluster_namespace)}, ${jsonencode(local.cluster_name)})"
      }
      variables = [
        {
          name       = "recommendation"
          expression = "request.object.?status.?recommendation.?containerRecommendations.orValue([]).filter(c, c.containerName == 'postgres')[?0].?target.orValue({})"
        },
        {
          name       = "memory"
          expression = "quantity(variables.recommendation[?'memory'].orValue('${var.pg_minimum_memory_mb}Mi')).asApproximateFloat()"
        },
        {
          name       = "cpu"
          expression = "string(variables.recommendation[?'cpu'].orValue('${var.pg_minimum_cpu_millicores}m'))"
        }
      ]
      mutations = [{
        patchType = "ApplyConfiguration"
        applyConfiguration = {
          expression = <<-CEL
            cel.bind(memory, variables.memory,
              cel.bind(memoryRequest, string(int(memory / 1000.0 + 0.5)) + 'k',
                cel.bind(currentCPU, quantity(object.spec.?resources.?requests[?'cpu'].orValue('0m')),
                  cel.bind(recommendedCPU, quantity(variables.cpu),
                    cel.bind(threshold, quantity('${var.pg_minimum_cpu_update_millicores}m'),
                      Object{spec: Object.spec{
                        resources: Object.spec.resources{
                          requests: recommendedCPU.isGreaterThan(currentCPU.add(threshold)) || currentCPU.isGreaterThan(recommendedCPU.add(threshold)) ?
                            {'memory': memoryRequest, 'cpu': variables.cpu} : {'memory': memoryRequest},
                          limits: {'memory': string(int(memory / 900.0 + 0.5)) + 'k'}
                        },
                        postgresql: Object.spec.postgresql{parameters: {
                          'shared_buffers': ${try(jsonencode(var.pg_parameters.shared_buffers), "string(int(memory * double(${var.pg_shared_buffers_percent / 100}) + 0.5)) + 'B'")},
                          'work_mem': ${try(jsonencode(var.pg_parameters.work_mem), "string([int(memory * double(${var.pg_work_mem_percent / 100 / var.pg_max_connections}) + 0.5), 4194304].max()) + 'B'")},
                          'maintenance_work_mem': ${try(jsonencode(var.pg_parameters.maintenance_work_mem), "string(int(memory * double(${var.pg_maintenance_work_mem_percent / 100}) + 0.5)) + 'B'")},
                          'effective_cache_size': ${try(jsonencode(var.pg_parameters.effective_cache_size), "string(int(memory * double(${max((100 - var.pg_work_mem_percent - var.pg_maintenance_work_mem_percent - 10), var.pg_shared_buffers_percent) / 100}) + 0.5)) + 'B'")}
                        }}
                      }}
                    )
                  )
                )
              )
            )
          CEL
        }
      }]
    }
  }
  cel_backup_gc = {
    apiVersion = "policies.kyverno.io/v1"
    kind       = "DeletingPolicy"
    metadata   = { name = "${var.pg_cluster_namespace}-failed-backup-gc-${local.cluster_name}", labels = data.pf_kube_labels.labels.labels }
    spec = {
      schedule = "0 * * * *"
      matchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.pg_cluster_namespace } }
        resourceRules     = [{ apiGroups = ["postgresql.cnpg.io"], apiVersions = ["v1"], operations = ["*"], resources = ["backups"] }]
      }
      conditions = [
        { name = "owned-cluster", expression = "object.metadata.name.startsWith(${jsonencode("${local.cluster_name}-")})" },
        { name = "failed", expression = "has(object.status) && has(object.status.phase) && object.status.phase=='failed'" },
        { name = "expired", expression = "time.now() - timestamp(object.metadata.creationTimestamp) > duration('${var.backups_retention_days * 24}h')" },
      ]
    }
  }
  cel_backup_pdb = {
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata   = { name = "${var.pg_cluster_namespace}-backup-pdb-${local.cluster_name}", labels = data.pf_kube_labels.labels.labels }
    spec = {
      failurePolicy = "Ignore"
      evaluation    = { admission = { enabled = true }, mutateExisting = { enabled = true } }
      matchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.pg_cluster_namespace } }
        resourceRules     = [{ apiGroups = ["postgresql.cnpg.io"], apiVersions = ["v1"], operations = ["CREATE", "UPDATE"], resources = ["backups", "backups/status"] }]
      }
      variables = [
        { name = "running", expression = "!has(request.object.status) || !has(request.object.status.phase) || request.object.status.phase=='running'" },
      ]
      targetMatchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.pg_cluster_namespace } }
        resourceRules     = [{ apiGroups = ["policy"], apiVersions = ["v1"], operations = ["*"], resources = ["poddisruptionbudgets"], resourceNames = ["${local.cluster_name}-pf-pdb"] }]
        expression        = "resource.Get('policy/v1','poddisruptionbudgets',${jsonencode(var.pg_cluster_namespace)},${jsonencode("${local.cluster_name}-pf-pdb")})"
      }
      mutations = [{ patchType = "JSONPatch", jsonPatch = {
        expression = <<-CEL
          !variables.running && has(object.metadata.annotations) &&
          'panfactum.com/voluntary-disruption-window-start' in object.metadata.annotations &&
          object.metadata.annotations['panfactum.com/voluntary-disruption-window-start']!='' ? [] :
          [JSONPatch{op:'add',path:'/spec/maxUnavailable',value:variables.running ? 0 : ${var.voluntary_disruption_window_enabled ? 0 : 1}}] +
          (variables.running ? [JSONPatch{op:'add',path:'/metadata/labels/panfactum.com~1voluntary-disruption-window-id',value:'false'}] :
          [${join(",", [for key, value in local.disruption_window_labels : "JSONPatch{op:'add',path:${jsonencode("/metadata/labels/${replace(replace(key, "~", "~0"), "/", "~1")}")},value:${jsonencode(value)}}"])}])
        CEL
      } }]
    }
  }
}

removed {
  from = terraform_data.cel_compatibility

  lifecycle {
    destroy = false
  }
}
