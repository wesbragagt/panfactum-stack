provider "github" {
  owner = split("/", var.repository)[0]
  app_auth {
    id              = var.github_app.app_id
    installation_id = var.github_app.installation_id
    pem_file        = var.github_app.private_key
  }
}

resource "kubernetes_secret" "github_app" {
  metadata {
    name      = local.github_app_secret_name
    namespace = module.namespace.namespace
  }
  data = {
    app_id          = var.github_app.app_id
    installation_id = var.github_app.installation_id
    private_key     = var.github_app.private_key
    webhook_secret  = var.github_app.webhook_secret
  }
}

# NOTE: earlier versions left this Secret to a sync script, so an existing one is adopted instead of failing on create.
data "kubernetes_resources" "github_app" {
  api_version    = "v1"
  kind           = "Secret"
  namespace      = module.namespace.namespace
  field_selector = "metadata.name=${local.github_app_secret_name}"
}

import {
  for_each = { for object in data.kubernetes_resources.github_app.objects : "existing" => object }
  to       = kubernetes_secret.github_app
  id       = "${module.namespace.namespace}/${local.github_app_secret_name}"
}

resource "github_repository_webhook" "cicd" {
  repository = local.repo_name
  events     = ["pull_request", "push"]
  active     = true
  configuration {
    url          = "https://${var.webhook_domain}/github"
    content_type = "json"
    secret       = var.github_app.webhook_secret
    insecure_ssl = false
  }
}

resource "kubectl_manifest" "webhook_route" {
  yaml_body = yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "cicd-webhook"
      namespace = module.namespace.namespace
    }
    spec = {
      parentRefs = [{ name = "public", namespace = "kgateway-system" }]
      hostnames  = [var.webhook_domain]
      # NOTE: only the webhook path is public; the EventSource verifies each delivery's HMAC signature.
      rules = [{
        matches     = [{ method = "POST", path = { type = "Exact", value = "/github" } }]
        backendRefs = [{ name = "${local.event_source_name}-eventsource-svc", port = 12000 }]
      }]
    }
  })
  server_side_apply = true
  force_conflicts   = true
}
