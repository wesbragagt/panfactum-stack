mock_provider "aws" {
  mock_data "aws_iam_policy_document" { defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" } }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_vpc" { defaults = { cidr_block = "10.0.0.0/16" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-2", name = "us-east-2" } }
  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:123456789012:loadbalancer/net/test-api/0123456789abcdef" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:123456789012:targetgroup/test-api/0123456789abcdef" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/test-oidc.s3.us-east-2.amazonaws.com" }
  }
  mock_data "aws_ec2_instance_type" {
    defaults = { supported_architectures = ["arm64"] }
  }
}
# NOTE: Plan native Talos resources with the real provider because OpenTofu 1.8 mocks cannot synthesize their optional nested attributes.
override_data {
  target = data.talos_machine_configuration.control_plane
  values = { machine_configuration = "machine: {}" }
}
override_data {
  target = data.talos_machine_configuration.control_plane_runtime
  values = { machine_configuration = "machine: {}" }
}
override_data {
  target = data.talos_client_configuration.this
  values = { talos_config = "fixture" }
}
mock_provider "external" {
  mock_data "external" {
    defaults = { result = { jwks_json = "{}", member_ips = "10.0.1.10,10.0.2.10" } }
  }
}
mock_provider "pf" {}
mock_provider "tls" {
  # NOTE: The admin_certificate_expiry check passes validity_end_time to timecmp, which rejects the provider's random mock string.
  mock_resource "tls_locally_signed_cert" {
    defaults = { validity_end_time = "2099-01-01T00:00:00Z" }
  }
}

override_resource {
  target = talos_image_factory_schematic.this
  values = { id = "7835171368ed53d6f9ed4d298a4db7d4bcc745bbbca3f7cb2374967d64a6a8aa" }
}

variables {
  cluster_name  = "test"
  vpc_id        = "vpc-00000000"
  control_plane = [{ subnet = "PRIVATE_A", private_ip = "10.0.1.10" }]
  # Placeholder PKI; the provider is mocked, so no value is parsed.
  machine_secrets = {
    certs = {
      etcd               = { cert = "x", key = "x" }
      k8s                = { cert = "x", key = "x" }
      k8s_aggregator     = { cert = "x", key = "x" }
      k8s_serviceaccount = { key = "x" }
      os                 = { cert = "eA==", key = "eA==" }
    }
    cluster    = { id = "x", secret = "x" }
    secrets    = { bootstrap_token = "x", secretbox_encryption_secret = "x" }
    trustdinfo = { token = "x" }
  }

  talos_access_transport = "vpn"
}


run "malformed_panfactum_tags" {
  command = plan

  override_data {
    target = data.pf_aws_tags.tags
    values = { tags = { "panfactum.com/region" = "<null>" } }
  }

  expect_failures = [data.pf_aws_tags.tags]
}

run "lifecycle_lock_disabled" {
  command = plan
  variables { lifecycle_lock = false }

  assert {
    condition     = aws_s3_bucket.etcd_backup.force_destroy && aws_s3_bucket.service_account_oidc[0].force_destroy
    error_message = "Disabling the lifecycle lock must allow both versioned buckets to be emptied during deletion."
  }
}

run "scheduler_enabled_with_caller_patch" {
  command = plan
  variables {
    panfactum_scheduler_enabled  = true
    kube_version                 = "1.35.10"
    control_plane_config_patches = ["{\"machine\":{\"network\":{\"hostname\":\"custom-node\"}}}"]
  }

  assert {
    condition = (
      yamldecode(reverse(local.control_plane_base_patches)[1]).kind == "KubeSchedulerConfig" &&
      yamldecode(reverse(local.control_plane_base_patches)[1]).image == "registry.k8s.io/kube-scheduler:v1.35.10" &&
      [for p in yamldecode(reverse(local.control_plane_base_patches)[1]).config.profiles : p.schedulerName] == ["default-scheduler", "panfactum"]
    )
    error_message = "The scheduler patch must keep both profiles and the image for kube_version."
  }
  assert {
    condition     = reverse(local.control_plane_base_patches)[0] == var.control_plane_config_patches[0]
    error_message = "Caller patches must follow the scheduler patch."
  }
}

# etcd quorum: 3 members tolerate one loss and 5 tolerate two; even counts add no tolerance.
run "five_controllers_accepted" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
      { subnet = "PRIVATE_D", private_ip = "10.0.4.10" },
      { subnet = "PRIVATE_E", private_ip = "10.0.5.10" },
    ]
    private_api_dns_name = "api.test.internal"
  }

  assert {
    condition     = length(aws_instance.control_plane) == 5
    error_message = "Five control_plane entries must plan five controllers."
  }
}

run "reject_two_controllers" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
    ]
    private_api_dns_name = "api.test.internal"
  }
  expect_failures = [var.control_plane]
}

run "reject_four_controllers" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
      { subnet = "PRIVATE_D", private_ip = "10.0.4.10" },
    ]
    private_api_dns_name = "api.test.internal"
  }
  expect_failures = [var.control_plane]
}

run "reject_duplicate_subnets" {
  command = plan
  variables { control_plane = [{ subnet = "PRIVATE_A" }, { subnet = "PRIVATE_A" }, { subnet = "PRIVATE_B" }] }
  expect_failures = [var.control_plane]
}

run "reject_empty_transport" {
  command = plan
  variables { talos_access_transport = "" }
  expect_failures = [var.talos_access_transport]
}

run "reject_x86_controller" {
  command = plan
  variables { control_plane = [{ subnet = "PRIVATE_A", private_ip = "10.0.1.10", instance_type = "m6i.large" }] }
  override_data {
    target = data.aws_ec2_instance_type.node
    values = { supported_architectures = ["x86_64"] }
  }
  expect_failures = [data.aws_ec2_instance_type.node]
}

# The admin cert is unknown at plan time, and override_data skips postconditions, so mock external data supplies members.
run "shrink_blocked_while_removed_controller_is_etcd_member" {
  command = plan
  variables {
    control_plane = [{ subnet = "a", private_ip = "10.0.1.10" }]
  }
  override_data {
    target = data.aws_instances.removed_control_plane
    values = { ids = ["i-0000000000000002"], private_ips = ["10.0.2.10"] }
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000001"], private_ips = ["10.0.1.10"] }
  }
  expect_failures = [data.external.etcd_members]
}

run "shrink_allowed_after_etcd_leave" {
  command = plan
  variables {
    control_plane = [{ subnet = "a", private_ip = "10.0.1.10" }]
  }
  override_data {
    target = data.aws_instances.removed_control_plane
    values = { ids = ["i-0000000000000002"], private_ips = ["10.0.3.10"] }
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000001"], private_ips = ["10.0.1.10"] }
  }

  assert {
    condition     = length(data.external.etcd_members) == 1
    error_message = "The etcd member lookup must run, and pass, when a removed controller already left etcd."
  }
}

run "no_snapshot_on_first_bootstrap" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
    ]
    private_api_dns_name = "api.test.internal"
  }

  assert {
    condition     = length(terraform_data.pre_membership_snapshot) == 0
    error_message = "First bootstrap has no cluster to snapshot."
  }
}

run "snapshot_when_controllers_added" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
    ]
    private_api_dns_name                    = "api.test.internal"
    etcd_pre_membership_snapshot_kubeconfig = "/tmp/kubeconfig"
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000000a"] }
  }

  assert {
    condition     = length(terraform_data.pre_membership_snapshot) == 1
    error_message = "Adding controllers must snapshot first."
  }
}

run "reject_snapshot_without_kubeconfig" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
    ]
    private_api_dns_name = "api.test.internal"
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000000a"] }
  }
  expect_failures = [terraform_data.pre_membership_snapshot]
}

run "reject_snapshot_with_blank_kubeconfig" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
    ]
    private_api_dns_name                    = "api.test.internal"
    etcd_pre_membership_snapshot_kubeconfig = " "
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000000a"] }
  }
  expect_failures = [terraform_data.pre_membership_snapshot]
}

run "snapshot_opt_out" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10" },
    ]
    private_api_dns_name                 = "api.test.internal"
    etcd_pre_membership_snapshot_enabled = false
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000000a"] }
  }

  assert {
    condition     = length(terraform_data.pre_membership_snapshot) == 0
    error_message = "Opt-out must skip the snapshot."
  }
}

run "reject_installer_image_for_other_release" {
  command = plan
  variables {
    talos_version   = "v1.15.0"
    installer_image = "factory.talos.dev/aws-installer/abc:v1.14.6"
  }
  expect_failures = [talos_machine.control_plane]
}

# Mocks cannot see the AWS provider's replace decisions, so this pins the module-side triggers.
run "resize_does_not_replace_controllers" {
  command = plan
  variables {
    control_plane = [
      { subnet = "PRIVATE_B", private_ip = "10.0.2.10", instance_type = "t4g.large" },
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10", instance_type = "t4g.medium" },
      { subnet = "PRIVATE_C", private_ip = "10.0.3.10", instance_type = "t4g.large" },
    ]
    private_api_dns_name = "api.test.internal"
  }

  assert {
    condition     = [for i in aws_instance.control_plane : i.instance_type] == ["t4g.large", "t4g.medium", "t4g.large"]
    error_message = "Each controller must take its own control_plane instance_type."
  }
  assert {
    condition     = alltrue([for i in aws_instance.control_plane : i.user_data_replace_on_change != true && length(i.launch_template) == 0])
    error_message = "Controllers must not replace on user data changes or follow a launch template."
  }
  assert {
    condition     = !strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "t4g.")
    error_message = "Controller user data must not depend on the instance type."
  }
}

run "version_upgrade_triggers_serial_upgrade" {
  command = plan
  variables {
    talos_version   = "v1.15.0"
    kube_version    = "1.38.0"
    installer_image = "factory.talos.dev/aws-installer/abc:v1.15.0"
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000000a"], private_ips = ["10.0.1.10"] }
  }

  assert {
    condition     = terraform_data.talos_upgrade[0].triggers_replace[0] == "v1.15.0"
    error_message = "A talos_version change must schedule a serial upgrade."
  }
  assert {
    condition     = talos_cluster.this.kubernetes_version == "1.38.0" && talos_machine.control_plane[0].ignore_kubernetes_upgrade_drift
    error_message = "Kubernetes upgrades must stay with the cluster resource, not the machine resource."
  }
}

run "schematic_change_triggers_serial_upgrade" {
  command = plan
  variables {
    image_factory_schematic_id = "7835171368ed53d6f9ed4d298a4db7d4bcc745bbbca3f7cb2374967d64a6a8aa"
  }
  override_data {
    target = data.aws_instances.existing_control_plane
    values = { ids = ["i-0000000000000000a"], private_ips = ["10.0.1.10"] }
  }

  assert {
    condition     = terraform_data.talos_upgrade[0].triggers_replace[0] == output.node_bootstrap.installer_image
    error_message = "Changing only the opt-in schematic must schedule a serial upgrade."
  }
  assert {
    condition     = one([for patch in local.aws_control_plane_patches : yamldecode(patch).installer.image if yamldecode(patch).kind == "UnattendedInstallConfig"]) == output.node_bootstrap.installer_image
    error_message = "The unattended install patch must use the resolved Factory installer."
  }
}

run "controller_class_label_and_taint" {
  command = plan

  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "panfactum.com/class\": \"controller")
    error_message = "Controllers must carry the Panfactum controller class label."
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "\"controller\": \"true:NoSchedule\"")
    error_message = "Controllers must carry controller=true:NoSchedule."
  }
}

run "workloads_disabled_has_no_label_or_taint" {
  command = plan
  variables { control_plane_workloads_enabled = false }

  assert {
    condition     = !strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "panfactum.com/class\": \"controller")
    error_message = "Without control plane workloads there must be no controller class label."
  }
  assert {
    condition     = !strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "\"controller\": \"true:NoSchedule\"")
    error_message = "Without control plane workloads there must be no controller taint."
  }
}

run "bootstrap_mode_drops_taints" {
  command = plan
  variables { bootstrap_mode_enabled = true }

  assert {
    condition     = !strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "\"controller\": \"true:NoSchedule\"")
    error_message = "Bootstrap mode must not add the controller taint."
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "\"node-role.kubernetes.io/control-plane\":\n    \"$patch\": \"delete\"")
    error_message = "Bootstrap mode must delete the control-plane taint."
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.control_plane.config_patches), "panfactum.com/class\": \"controller")
    error_message = "Bootstrap mode must keep the controller class label."
  }
}

run "networking_disabled" {
  command = plan

  assert {
    condition     = anytrue([for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] : try(p.kind, "") == "KubeFlannelCNIConfig" && try(p["$patch"] == "delete", false)])
    error_message = "Controllers must delete Flannel."
  }
  assert {
    condition     = anytrue([for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] : try(p.kind, "") == "KubeProxyConfig" && try(p.enabled == false, false)])
    error_message = "Controllers must disable kube-proxy."
  }
  assert {
    condition     = anytrue([for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] : try(p.kind, "") == "KubeCoreDNSConfig" && try(p.enabled == false, false)])
    error_message = "Controllers must disable CoreDNS."
  }
}

run "monitoring_exposes_control_plane_metrics" {
  command = plan

  variables {
    monitoring_enabled = true
  }

  assert {
    condition     = anytrue([for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] : try(p.cluster.etcd.extraArgs["listen-metrics-urls"], "") == "http://0.0.0.0:2381"])
    error_message = "Etcd must serve metrics on all interfaces."
  }
  assert {
    condition     = anytrue([for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] : try(p.kind, "") == "KubeControllerManagerConfig" && try(p.extraArgs["bind-address"], "") == "0.0.0.0"])
    error_message = "Controller manager must bind metrics to all interfaces."
  }
  assert {
    condition     = anytrue([for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] : try(p.kind, "") == "KubeSchedulerConfig" && try(p.extraArgs["bind-address"], "") == "0.0.0.0"])
    error_message = "Scheduler must bind metrics to all interfaces."
  }
}

run "etcd_backup_user_scoped_to_cluster_prefix" {
  command = plan

  assert {
    condition = (
      jsondecode(aws_iam_user_policy.etcd_backup.policy).Statement[0].Action == ["s3:PutObject", "s3:AbortMultipartUpload"] &&
      endswith(jsondecode(aws_iam_user_policy.etcd_backup.policy).Statement[0].Resource, "/etcd/test/*")
    )
    error_message = "The backup user may only upload under its own cluster prefix."
  }
  assert {
    condition = (
      jsondecode(aws_iam_user_policy.etcd_backup.policy).Statement[1].Action == ["kms:GenerateDataKey", "kms:Decrypt"] &&
      endswith(jsondecode(aws_iam_user_policy.etcd_backup.policy).Statement[1].Condition.StringLike["kms:EncryptionContext:aws:s3:arn"], "/etcd/test/*")
    )
    error_message = "KMS use must be limited to the backup prefix through S3."
  }
  assert {
    condition     = alltrue([for s in jsondecode(aws_iam_user_policy.etcd_backup.policy).Statement : !contains(flatten([s.Resource]), "*")])
    error_message = "The backup policy must not use a wildcard resource."
  }
}

run "etcd_backup_tolerates_both_controller_modes" {
  command = plan

  assert {
    condition = toset([
      for toleration in one([
        for manifest in local.etcd_ops_manifests : manifest if manifest.kind == "CronJob"
      ]).spec.jobTemplate.spec.template.spec.tolerations :
      "${toleration.key}:${toleration.operator}:${try(toleration.value, "")}:${toleration.effect}"
      ]) == toset([
      "node-role.kubernetes.io/control-plane:Exists::NoSchedule",
      "controller:Equal:true:NoSchedule",
    ])
    error_message = "The etcd backup must tolerate both supported controller taints without a catch-all toleration."
  }
}

run "talos_api_access_scope" {
  command = plan

  assert {
    condition = [
      for p in [for c in data.talos_machine_configuration.control_plane_runtime.config_patches : try(yamldecode(c), {})] :
      [toset(p.allowedRoles), toset(p.allowedKubernetesNamespaces)] if try(p.kind, "") == "KubeTalosAPIAccessConfig"
    ] == [[toset(["os:etcd:backup", "os:operator", "os:reader"]), toset(["kube-system", "talos-operator-access"])]]
    error_message = "Controllers must render one KubeTalosAPIAccessConfig limited to the etcd-ops and operator reader roles and namespaces."
  }
  assert {
    condition = [
      for m in flatten([
        for p in [for c in data.talos_machine_configuration.control_plane_runtime.config_patches : try(yamldecode(c), {})] :
        [for i in try(p.cluster.inlineManifests, []) : yamldecode(i.contents)]
      ]) : m.spec.roles if m.kind == "ServiceAccount" && m.metadata.namespace == "talos-operator-access"
    ] == [["os:reader"]]
    error_message = "The operator access namespace must hold only the os:reader ServiceAccount, because every pf:* group can read its Secret."
  }
}

run "etcd_ops_runs_backup_then_defrag_with_separate_tokens" {
  command = plan

  assert {
    condition = [
      for m in flatten([
        for p in [for c in data.talos_machine_configuration.control_plane_runtime.config_patches : try(yamldecode(c), {})] :
        [for i in try(p.cluster.inlineManifests, []) : yamldecode(i.contents)]
        ]) : [
        m.metadata.namespace,
        [for c in m.spec.jobTemplate.spec.template.spec.initContainers : c.name],
        [for c in m.spec.jobTemplate.spec.template.spec.containers : c.name],
      ] if m.kind == "CronJob" && m.metadata.name == "etcd-ops"
    ] == [["kube-system", ["backup"], ["defrag"]]]
    error_message = "The kube-system etcd-ops Job must run backup as an init container and defrag as the main container."
  }
  assert {
    condition = [
      for m in flatten([
        for p in [for c in data.talos_machine_configuration.control_plane_runtime.config_patches : try(yamldecode(c), {})] :
        [for i in try(p.cluster.inlineManifests, []) : yamldecode(i.contents)]
        ]) : [
        for c in concat(m.spec.jobTemplate.spec.template.spec.initContainers, m.spec.jobTemplate.spec.template.spec.containers) : [
          for v in m.spec.jobTemplate.spec.template.spec.volumes : v.secret.secretName
          if contains([for vm in c.volumeMounts : vm.name if vm.mountPath == "/var/run/secrets/talos.dev"], v.name)
        ]
      ] if m.kind == "CronJob" && m.metadata.name == "etcd-ops"
    ] == [[["etcd-ops-backup"], ["etcd-ops-defrag"]]]
    error_message = "Each etcd-ops step must mount only its own Talos ServiceAccount token."
  }
  assert {
    condition = join(" ", sort([
      for m in flatten([
        for p in [for c in data.talos_machine_configuration.control_plane_runtime.config_patches : try(yamldecode(c), {})] :
        [for i in try(p.cluster.inlineManifests, []) : yamldecode(i.contents)]
      ]) : "${m.metadata.name}=${join(",", m.spec.roles)}" if m.kind == "ServiceAccount" && startswith(m.metadata.name, "etcd-ops-")
    ])) == "etcd-ops-backup=os:etcd:backup etcd-ops-defrag=os:operator"
    error_message = "kube-system must hold etcd-ops-backup with only os:etcd:backup and etcd-ops-defrag with only os:operator."
  }
}

run "etcd_ops_stays_out_of_user_data" {
  command = plan

  assert {
    condition = length([
      for p in [for c in data.talos_machine_configuration.control_plane.config_patches : try(yamldecode(c), {})] :
      p if length([for i in try(p.cluster.inlineManifests, []) : i if startswith(i.name, "etcd-ops-")]) > 0
    ]) == 0
    error_message = "The etcd-ops manifests need instance IPs, so they must not be in controller user data."
  }
}

run "controller_identity_scopes_ecr_access" {
  command = plan
  variables {
    controller_identity = {
      ecr_cache_prefixes                     = ["github", "quay"]
      controller_additional_ecr_repositories = ["example-migrations/openbao"]
    }
  }

  assert {
    condition     = one(data.aws_iam_policy_document.cache_import[0].statement).resources == toset(["arn:aws:ecr:us-east-2:123456789012:repository/github/*", "arn:aws:ecr:us-east-2:123456789012:repository/quay/*"])
    error_message = "Import access must be scoped to the specified cache prefixes."
  }
  assert {
    condition     = one([for s in data.aws_iam_policy_document.controller_read.statement : s if s.sid == "AdditionalExactRepositoryReads"]).resources == toset(["arn:aws:ecr:us-east-2:123456789012:repository/example-migrations/openbao"])
    error_message = "Additional repositories must be granted as exact ARNs, not wildcards."
  }
  assert {
    condition     = alltrue([for s in data.aws_iam_policy_document.controller_read.statement : !contains(s.actions, "ecr:CreateRepository") && !contains(s.actions, "ecr:BatchImportUpstreamImage")])
    error_message = "Read statements must not grant repository creation or import."
  }
}

run "controller_identity_external_profile_precedence" {
  command = plan
  variables { controller_instance_profile = "external-controller" }

  assert {
    condition     = aws_instance.control_plane[0].iam_instance_profile == "external-controller"
    error_message = "An explicit controller profile must take precedence over the managed profile."
  }
}

run "controller_identity_invalid_prefix" {
  command = plan
  variables { controller_identity = { name_prefix = "not valid!" } }
  expect_failures = [var.controller_identity]
}

run "controller_identity_invalid_cache" {
  command = plan
  variables { controller_identity = { ecr_cache_prefixes = ["other"] } }
  expect_failures = [var.controller_identity]
}

run "controller_identity_invalid_repository" {
  command = plan
  variables { controller_identity = { controller_additional_ecr_repositories = ["repo/*"] } }
  expect_failures = [var.controller_identity]
}

run "iam_login_maps_roles_to_groups" {
  command = plan
  override_data {
    target = data.aws_iam_roles.iam_login_superuser
    values = { arns = ["arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/us-east-2/AWSReservedSSO_Superuser_0123456789abcdef"] }
  }
  override_data {
    target = data.aws_iam_roles.iam_login_admin
    values = { arns = ["arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/us-east-2/AWSReservedSSO_Admin_0123456789abcdef"] }
  }
  override_data {
    target = data.aws_iam_roles.iam_login_reader
    values = { arns = ["arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/us-east-2/AWSReservedSSO_Reader_0123456789abcdef"] }
  }
  override_data {
    target = data.aws_iam_roles.iam_login_restricted_reader
    values = { arns = ["arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/us-east-2/AWSReservedSSO_RestrictedReader_0123456789abcdef"] }
  }

  assert {
    condition = alltrue([
      for role, group in {
        Superuser        = "pf:superusers"
        Admin            = "pf:admins"
        Reader           = "pf:readers"
        RestrictedReader = "pf:restricted-readers"
        } : strcontains(
        one([for patch in local.control_plane_patches : yamldecode(patch) if try(yamldecode(patch).kind, "") == "KubeAuthenticationConfig"]).configuration.jwt[0].claimMappings.groups.expression,
        "\"arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/us-east-2/AWSReservedSSO_${role}_0123456789abcdef\":\"${group}\""
      )
    ])
    error_message = "Every discovered Identity Center role ARN must map to its Panfactum group."
  }
  assert {
    condition = alltrue([
      for arn in values(output.iam_login.role_arns) :
      strcontains(one([for patch in local.control_plane_patches : yamldecode(patch) if try(yamldecode(patch).kind, "") == "KubeAuthenticationConfig"]).configuration.jwt[0].claimValidationRules[0].expression, "\"${arn}\"")
    ])
    error_message = "The claim validation rule must admit every discovered role ARN."
  }
  assert {
    condition = (
      strcontains(one([for patch in local.control_plane_patches : yamldecode(patch) if try(yamldecode(patch).kind, "") == "KubeAuthenticationConfig"]).configuration.jwt[0].claimMappings.groups.expression, "\"arn:aws:iam::123456789012:root\":\"pf:superusers\"") &&
      strcontains(one([for patch in local.control_plane_patches : yamldecode(patch) if try(yamldecode(patch).kind, "") == "KubeAuthenticationConfig"]).configuration.jwt[0].claimValidationRules[0].expression, "\"arn:aws:iam::123456789012:root\"")
    )
    error_message = "The account root ARN must be admitted and mapped to pf:superusers."
  }
}

run "iam_login_extra_principals_map_to_groups" {
  command = plan
  variables {
    extra_principal_arns = {
      superusers         = ["arn:aws:iam::123456789012:user/operator-superuser"]
      admins             = ["arn:aws:iam::123456789012:user/operator-admin"]
      readers            = ["arn:aws:iam::123456789012:user/operator-reader"]
      restricted_readers = ["arn:aws:iam::123456789012:user/operator-restricted-reader"]
    }
  }

  assert {
    condition = alltrue([
      for arn, group in {
        "arn:aws:iam::123456789012:user/operator-superuser"         = "pf:superusers"
        "arn:aws:iam::123456789012:user/operator-admin"             = "pf:admins"
        "arn:aws:iam::123456789012:user/operator-reader"            = "pf:readers"
        "arn:aws:iam::123456789012:user/operator-restricted-reader" = "pf:restricted-readers"
        } : strcontains(
        one([for patch in local.control_plane_patches : yamldecode(patch) if try(yamldecode(patch).kind, "") == "KubeAuthenticationConfig"]).configuration.jwt[0].claimMappings.groups.expression,
        "\"${arn}\":\"${group}\""
        ) && strcontains(
        one([for patch in local.control_plane_patches : yamldecode(patch) if try(yamldecode(patch).kind, "") == "KubeAuthenticationConfig"]).configuration.jwt[0].claimValidationRules[0].expression,
        "\"${arn}\""
      )
    ])
    error_message = "Every extra principal ARN must be admitted and mapped to its Panfactum group."
  }
  assert {
    condition     = alltrue([for arn in values(output.iam_login.role_arns) : arn == null])
    error_message = "Extra principals must not appear in role_arns, which lists only Identity Center roles."
  }
}

run "iam_login_rejects_duplicate_principal_across_groups" {
  command = plan
  variables {
    extra_principal_arns = {
      admins  = ["arn:aws:iam::123456789012:user/operator"]
      readers = ["arn:aws:iam::123456789012:user/operator"]
    }
  }
  expect_failures = [var.extra_principal_arns]
}

run "bootstrap_public_gates_access_to_operator_cidr" {
  command = plan
  variables {
    talos_access_transport = "bootstrap_public"
    private_api_dns_name   = "api.test.internal"
    control_plane          = [{ subnet = "PRIVATE_A" }]
  }
  override_data {
    target = data.external.bootstrap_public_cidr
    values = { result = { operator_cidr = "198.51.100.10/32" } }
  }
  override_resource {
    target = aws_instance.control_plane
    values = { private_ip = "10.0.1.10" }
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.bootstrap_public_operator) == 2 && alltrue([for rule in aws_vpc_security_group_ingress_rule.bootstrap_public_operator : rule.cidr_ipv4 == "198.51.100.10/32"])
    error_message = "Only the detected operator CIDR may reach the public load balancer."
  }
  assert {
    condition     = alltrue([for target in aws_lb_target_group_attachment.bootstrap_public : target.target_id == "10.0.1.10"])
    error_message = "The public load balancer must target only the private controller."
  }
}

run "bootstrap_public_rejects_unrestricted_cidr" {
  command = plan
  variables { bootstrap_public = { operator_cidr = "0.0.0.0/0" } }
  expect_failures = [var.bootstrap_public]
}

run "bootstrap_public_rejects_bad_detection" {
  command = plan
  variables {
    talos_access_transport = "bootstrap_public"
    private_api_dns_name   = "api.test.internal"
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }
  override_data {
    target = data.external.bootstrap_public_cidr
    values = { result = { operator_cidr = "0.0.0.0/0" } }
  }
  expect_failures = [data.external.bootstrap_public_cidr]
}

run "bootstrap_public_rejects_unrelated_zone" {
  command = plan
  variables {
    talos_access_transport = "bootstrap_public"
    private_api_dns_name   = "api.test.example.com"
    bootstrap_public       = { dns_zone = "other-example.com", operator_cidr = "198.51.100.10/32" }
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }
  expect_failures = [data.aws_route53_zone.bootstrap_public]
}

run "bootstrap_public_rejects_private_zone_shadowing_public_zone" {
  command = plan
  variables {
    talos_access_transport = "bootstrap_public"
    private_api_dns_name   = "api.example.com"
    bootstrap_public       = { dns_zone = "example.com", operator_cidr = "198.51.100.10/32" }
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }
  expect_failures = [data.aws_route53_zone.bootstrap_public]
}

run "bootstrap_public_accepts_dedicated_private_zone_parent" {
  command = plan
  variables {
    talos_access_transport = "bootstrap_public"
    private_api_dns_name   = "api.c1.example.com"
    bootstrap_public       = { dns_zone = "example.com", operator_cidr = "198.51.100.10/32" }
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }
  assert {
    condition     = aws_route53_zone.private_api[0].name == "c1.example.com"
    error_message = "The private zone must be the dedicated parent c1.example.com."
  }
}

run "bootstrap_public_rejects_public_controllers" {
  command = plan
  variables {
    bootstrap_public                = { operator_cidr = "198.51.100.10/32" }
    talos_access_transport          = "bootstrap_public"
    control_plane_public_ip_enabled = true
  }
  override_resource {
    target = aws_eip.api
    values = { public_ip = "198.51.100.20" }
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }
  expect_failures = [aws_instance.control_plane]
}

run "accepted_client_cas_render_in_runtime_config_only" {
  command = plan

  variables {
    accepted_client_cas = ["-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----"]
  }

  assert {
    condition = [
      for p in [for c in data.talos_machine_configuration.control_plane_runtime.config_patches : try(yamldecode(c), {})] :
      [for ca in p.machine.acceptedCAs : base64decode(ca.crt)] if try(p.machine.acceptedCAs, null) != null
    ] == [["-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----\n"]]
    error_message = "Controllers must render one acceptedCAs patch holding the newline-terminated base64 PEM of each extra client CA."
  }
  assert {
    condition     = length([for c in data.talos_machine_configuration.control_plane.config_patches : c if strcontains(c, "acceptedCAs")]) == 0
    error_message = "acceptedCAs must stay out of user data, which is near the 16 KB EC2 limit."
  }
}

run "no_accepted_client_cas_renders_nothing" {
  command = plan

  assert {
    condition     = length([for c in data.talos_machine_configuration.control_plane_runtime.config_patches : c if strcontains(c, "acceptedCAs")]) == 0
    error_message = "An empty accepted_client_cas must not add a machine.acceptedCAs patch."
  }
}

run "reject_non_certificate_client_ca" {
  command = plan

  variables {
    accepted_client_cas = ["not a certificate"]
  }
  expect_failures = [var.accepted_client_cas]
}

run "worker_bootstrap_maps_provider_secret_names" {
  command = plan

  variables {
    machine_secrets = {
      certs = {
        etcd               = { cert = "x", key = "x" }
        k8s                = { cert = "k8s-ca", key = "x" }
        k8s_aggregator     = { cert = "x", key = "x" }
        k8s_serviceaccount = { key = "x" }
        os                 = { cert = "b3MtY2E=", key = "eA==" }
      }
      cluster    = { id = "cid", secret = "csecret" }
      secrets    = { bootstrap_token = "btoken", secretbox_encryption_secret = "x" }
      trustdinfo = { token = "ttoken" }
    }
  }

  assert {
    condition = (
      output.worker_bootstrap.secrets_bundle.certs.os.crt == "b3MtY2E=" &&
      output.worker_bootstrap.secrets_bundle.certs.k8s.crt == "k8s-ca" &&
      output.worker_bootstrap.secrets_bundle.secrets.bootstraptoken == "btoken"
    )
    error_message = "worker_bootstrap must map provider cert to crt and bootstrap_token to bootstraptoken."
  }
}

run "talos_api_sources_default_to_kube_api_sources" {
  command = plan
  variables { kube_api_source_security_groups = { vpn = "sg-0123456789abcdef0" } }

  assert {
    condition     = [for r in aws_vpc_security_group_ingress_rule.talos_api_source : [r.referenced_security_group_id, r.from_port]] == [["sg-0123456789abcdef0", 50000]]
    error_message = "Omitting talos_api_source_security_groups must open Talos TCP 50000 to the kube_api_source_security_groups."
  }
}

run "reject_service_subnet_overlapping_vpc" {
  command = plan
  variables { service_subnets = ["10.0.0.0/12"] }
  expect_failures = [data.aws_vpc.this]
}

run "reject_pod_subnet_inside_vpc" {
  command = plan
  variables { pod_subnets = ["10.0.4.0/24"] }
  expect_failures = [data.aws_vpc.this]
}

run "private_api_name_defaults_from_cluster_name" {
  command = plan

  assert {
    condition     = aws_route53_zone.private_api[0].name == "test.internal" && aws_route53_record.private_api[0].name == "api.test.internal"
    error_message = "Private controllers must default to api.<cluster_name>.internal in the zone <cluster_name>.internal."
  }
  assert {
    condition = (
      aws_route53_zone.private_api[0].tags["panfactum.com/split-dns-vpc"] == var.vpc_id &&
      aws_route53_zone.private_api[0].tags["panfactum.com/split-dns-domain"] == "test.internal"
    )
    error_message = "The private zone must carry the tags aws_tailnet_subnet_router discovers."
  }
}

run "vpn_endpoint_uses_private_name_without_controller_ip" {
  command = plan
  variables { control_plane = [{ subnet = "PRIVATE_A" }] }
  override_resource {
    target = aws_instance.control_plane
    values = { private_ip = "10.0.1.10" }
  }

  assert {
    condition     = local.talos_api_endpoint == "api.test.internal"
    error_message = "Without a controller private_ip, the VPN Talos endpoint must be the private API name."
  }
  assert {
    condition     = contains(yamldecode(one(local.talos_api_patches)).machine.certSANs, "api.test.internal")
    error_message = "The Talos API certificate must name the private API endpoint."
  }
  assert {
    condition     = length(aws_lb_listener.private_talos) == 1 && !one(aws_route53_record.private_api[0].alias).evaluate_target_health
    error_message = "The internal load balancer must serve Talos for the private name without letting Talos health remove the API record."
  }
}

run "vpn_endpoint_keeps_controller_ip" {
  command = plan
  variables { private_api_dns_name = "api.test.internal" }

  assert {
    condition     = local.talos_api_endpoint == "10.0.1.10" && length(local.talos_api_patches) == 0 && length(aws_lb_listener.private_talos) == 0
    error_message = "A fixed controller private_ip must stay the Talos endpoint with no added SAN or Talos listener."
  }
}

run "bootstrap_public_carries_private_name_san_before_cutover" {
  command = plan
  variables {
    talos_access_transport = "bootstrap_public"
    control_plane          = [{ subnet = "PRIVATE_A" }]
    bootstrap_public       = { operator_cidr = "198.51.100.10/32" }
  }
  override_resource {
    target = aws_instance.control_plane
    values = { private_ip = "10.0.1.10" }
  }
  override_data {
    target = data.aws_subnets.bootstrap_public
    values = { ids = ["subnet-0123456789abcdef0"] }
  }

  assert {
    condition     = local.talos_api_endpoint != "api.test.internal" && contains(yamldecode(one(local.talos_api_patches)).machine.certSANs, "api.test.internal")
    error_message = "Public bootstrap must already put the private API name in the Talos certificate, so the vpn cutover can use it."
  }
}

run "pinned_node_ip_uses_fixed_ip_or_controller_subnet" {
  command = plan
  variables {
    kubelet_node_ip_pinned = true
    control_plane = [
      { subnet = "PRIVATE_A", private_ip = "10.0.1.10" },
      { subnet = "PRIVATE_B" },
      { subnet = "PRIVATE_C" },
    ]
    private_api_dns_name = "api.test.internal"
  }
  override_resource {
    target = aws_instance.control_plane[1]
    values = { private_ip = "10.0.128.20" }
  }
  override_resource {
    target = aws_instance.control_plane[2]
    values = { private_ip = "10.0.192.20" }
  }
  override_data {
    target = data.aws_subnet.control_plane[1]
    values = { cidr_block = "10.0.128.0/18" }
  }
  override_data {
    target = data.aws_subnet.control_plane[2]
    values = { cidr_block = "10.0.192.0/18" }
  }

  assert {
    condition = (
      one([for patch in local.aws_control_plane_patches : yamldecode(patch).nodeIP.validSubnets if yamldecode(patch).kind == "KubeNodeConfig"]) == ["10.0.1.10/32", "10.0.128.0/18", "10.0.192.0/18"] &&
      !contains(keys(one([for patch in local.aws_control_plane_patches : yamldecode(patch).extraArgs if yamldecode(patch).kind == "KubeletConfig"])), "node-ip")
    )
    error_message = "A pinned node IP must use each controller's fixed IP, else its subnet CIDR, and drop node-ip=0.0.0.0."
  }
}

# NOTE: Another cluster in the same VPC tags its own pod subnets; kube_cilium matches the tag value and keys subnets by Name.
run "cilium_pod_subnets_scoped_to_cluster" {
  command = plan
  variables {
    cilium_pod_subnets = [{ node_subnet = "PRIVATE_A", cidr_block = "10.0.4.0/22" }]
  }
  override_data {
    target = data.pf_aws_tags.tags
    values = { tags = { "panfactum.com/module" = "aws_kube_talos", "kubernetes.io/cluster/test" = "owned" } }
  }

  assert {
    condition     = !contains(keys(aws_subnet.cilium_pods["PRIVATE_A"].tags), "kubernetes.io/cluster/test")
    error_message = "Pod subnets must not carry the cluster tag that IAM source-IP and load balancer subnet discovery select by."
  }
  assert {
    condition = (
      aws_subnet.cilium_pods["PRIVATE_A"].tags["panfactum.com/pod-subnet"] == var.cluster_name &&
      aws_subnet.cilium_pods["PRIVATE_A"].tags["panfactum.com/type"] == "private" &&
      strcontains(aws_subnet.cilium_pods["PRIVATE_A"].tags["Name"], var.cluster_name)
    )
    error_message = "Pod subnets must be private, tagged with this cluster's name and named per cluster."
  }
}

run "cilium_pod_subnets_follow_node_subnet" {
  command = plan
  variables {
    cilium_pod_subnets = [
      { node_subnet = "PRIVATE_A", cidr_block = "10.0.4.0/22" },
      { node_subnet = "PRIVATE_B", cidr_block = "10.0.8.0/22" },
    ]
  }
  override_data {
    target = data.aws_subnet.cilium_pod_node["PRIVATE_A"]
    values = { id = "subnet-a", availability_zone = "us-east-2a" }
  }
  override_data {
    target = data.aws_subnet.cilium_pod_node["PRIVATE_B"]
    values = { id = "subnet-b", availability_zone = "us-east-2b" }
  }
  override_data {
    target = data.aws_route_table.cilium_pod_node["PRIVATE_A"]
    values = { id = "rtb-a" }
  }
  override_data {
    target = data.aws_route_table.cilium_pod_node["PRIVATE_B"]
    values = { id = "rtb-b" }
  }

  assert {
    condition = (
      aws_subnet.cilium_pods["PRIVATE_B"].availability_zone == "us-east-2b" &&
      data.aws_route_table.cilium_pod_node["PRIVATE_B"].subnet_id == "subnet-b" &&
      aws_route_table_association.cilium_pods["PRIVATE_B"].route_table_id == "rtb-b"
    )
    error_message = "Each pod subnet must use its own node subnet's availability zone and route table."
  }
}
