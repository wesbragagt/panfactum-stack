mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "kubernetes" {}

variables {
  domain             = "t2.example.com"
  dns_hostnames      = []
  load_balancer_name = "test"
  public_subnet_ids  = ["subnet-00000000"]
}

run "additional_domain_listener" {
  command = plan

  variables {
    additional_domains = ["example.com"]
  }

  assert {
    condition     = contains([for l in yamldecode(kubectl_manifest.gateway.yaml_body).spec.listeners : l.hostname], "*.example.com")
    error_message = "Gateway must have a listener for each additional domain."
  }
}
