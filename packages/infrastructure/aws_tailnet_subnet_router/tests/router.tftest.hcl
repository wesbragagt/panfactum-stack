mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0000000000000000a" }
  }
  mock_data "aws_vpc" {
    defaults = { cidr_block = "10.0.0.0/16" }
  }
}
mock_provider "tailscale" {}
mock_provider "pf" {}

override_resource {
  target = aws_iam_instance_profile.router
  values = { arn = "arn:aws:iam::000000000000:instance-profile/test" }
}

variables {
  vpc_id                        = "vpc-00000000"
  advertised_routes             = ["10.0.64.0/18"]
  tailscale_oauth_client_secret = "tskey-client-test"
}

run "user_data_carries_only_ciphertext" {
  command = plan
  assert {
    condition = length(aws_autoscaling_group.router) == 1 && alltrue([
      for router in aws_launch_template.router :
      !strcontains(base64decode(router.user_data), var.tailscale_oauth_client_secret) &&
      strcontains(base64decode(router.user_data), "aws kms decrypt") &&
      strcontains(base64decode(router.user_data), "--encryption-context router=${var.name}") &&
      strcontains(base64decode(router.user_data), "file:$auth_file") &&
      !strcontains(base64decode(router.user_data), "--advertise-exit-node")
    ])
    error_message = "Routers decrypt the secret at boot, user data holds no plaintext, and routers never advertise an exit node."
  }
  assert {
    condition = alltrue([
      for router in aws_launch_template.router :
      strcontains(base64decode(router.user_data), "systemctl disable --now amazon-ssm-agent") &&
      strcontains(base64decode(router.user_data), "systemctl mask amazon-ssm-agent")
    ])
    error_message = "Routers must disable and mask the preinstalled SSM agent at boot."
  }
  assert {
    condition     = aws_kms_ciphertext.oauth_secret.plaintext == null
    error_message = "The secret must be encrypted write-only so it stays out of state."
  }
}

run "router_decrypts_only_with_its_context" {
  command = apply
  assert {
    condition = length(data.aws_iam_policy_document.router.statement) == 1 && alltrue([
      for statement in data.aws_iam_policy_document.router.statement :
      statement.effect == "Allow" &&
      statement.actions == toset(["kms:Decrypt"]) &&
      statement.resources == toset([aws_kms_key.enrollment.arn]) &&
      length(statement.condition) == 1 &&
      one(statement.condition).test == "StringEquals" &&
      one(statement.condition).variable == "kms:EncryptionContext:router" &&
      one(statement.condition).values == tolist([var.name])
    ])
    error_message = "The router policy must permit only kms:Decrypt on its key when the encryption context matches."
  }
}

run "ha_runs_two_azs_and_adds_resolver_route" {
  command = plan
  variables {
    ha_enabled        = true
    split_dns_domains = ["my-cluster.internal"]
  }
  assert {
    condition     = length(aws_autoscaling_group.router) == 2
    error_message = "Expected one ASG per AZ."
  }
  assert {
    condition     = output.advertised_routes == tolist(["10.0.64.0/18", "10.0.0.2/32"])
    error_message = "Expected the VPC resolver route."
  }
  assert {
    condition     = tailscale_dns_split_nameservers.vpc["my-cluster.internal"].nameservers == toset(["10.0.0.2"])
    error_message = "Split DNS must point at the VPC resolver."
  }
}

run "discovers_only_existing_tagged_zones" {
  command = plan
  override_data {
    target = data.aws_resourcegroupstaggingapi_resources.split_dns
    values = {
      resource_tag_mapping_list = [
        { resource_arn = "arn:aws:route53:::hostedzone/ZLIVE", compliance_details = [], tags = { "panfactum.com/split-dns-domain" = "live.internal" } },
        { resource_arn = "arn:aws:route53:::hostedzone/ZGONE", compliance_details = [], tags = { "panfactum.com/split-dns-domain" = "gone.internal" } },
      ]
    }
  }
  override_data {
    target = data.aws_route53_zones.all
    values = { ids = ["ZLIVE"] }
  }
  assert {
    condition     = toset(keys(tailscale_dns_split_nameservers.vpc)) == toset(["live.internal"])
    error_message = "A tagged zone gets split DNS only while Route 53 still lists it."
  }
  assert {
    condition     = contains(output.advertised_routes, "10.0.0.2/32")
    error_message = "A discovered domain alone must add the VPC resolver route."
  }
}

run "merges_manual_and_discovered_domains_once" {
  command = plan
  variables {
    split_dns_domains = ["live.internal", "extra.example"]
  }
  override_data {
    target = data.aws_resourcegroupstaggingapi_resources.split_dns
    values = {
      resource_tag_mapping_list = [
        { resource_arn = "arn:aws:route53:::hostedzone/ZLIVE", compliance_details = [], tags = { "panfactum.com/split-dns-domain" = "live.internal" } },
      ]
    }
  }
  override_data {
    target = data.aws_route53_zones.all
    values = { ids = ["ZLIVE"] }
  }
  assert {
    condition     = toset(keys(tailscale_dns_split_nameservers.vpc)) == toset(["live.internal", "extra.example"])
    error_message = "Manual and discovered domains must merge with one entry per domain."
  }
}

run "rejects_empty_oauth_secret" {
  command = plan
  variables { tailscale_oauth_client_secret = "  " }
  expect_failures = [var.tailscale_oauth_client_secret]
}
