module "event_bus" {
  source = "../kube_argo_event_bus"

  namespace                            = module.namespace.namespace
  pull_through_cache_enabled           = var.pull_through_cache_enabled
  vpa_enabled                          = false
  instance_type_anti_affinity_required = false
  kyverno_cel_policies_enabled         = true
  kube_api_server                      = var.kube_api_server
  kube_config_context                  = var.kube_config_context
}

# NOTE: webhook EventSources are active-active, so both replicas serve /github behind the
# Service and one restart drops no deliveries (https://argoproj.github.io/argo-events/eventsources/ha/).
# NOTE: no apiToken or githubApp, so Argo Events only verifies the HMAC secret and leaves
# webhook registration to the GitHub App (argoproj/argo-events#3697).
module "event_source" {
  source = "../kube_argo_event_source"

  name                                 = local.event_source_name
  namespace                            = module.namespace.namespace
  vpa_enabled                          = false
  controller_nodes_enabled             = false
  replicas                             = 2
  instance_type_anti_affinity_required = false

  event_source_spec = {
    service = {
      ports = [{ name = "default", port = 12000, targetPort = 12000 }]
    }
    github = {
      default = {
        repositories = [
          for owner, names in { for repo in local.webhook_repositories : split("/", repo)[0] => split("/", repo)[1]... } :
          { owner = owner, names = names }
        ]
        webhook = {
          endpoint = "/github"
          port     = "12000"
          method   = "POST"
        }
        events = ["*"]
        webhookSecret = {
          name = local.github_app_secret_name
          key  = "webhook_secret"
        }
      }
    }
  }

  depends_on = [module.event_bus]
}
