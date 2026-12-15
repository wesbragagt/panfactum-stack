locals {
  aws_control_plane_patches = concat([
    # NOTE: Explicit DHCP on the primary ENI leaves secondary ENIs for Cilium.
    yamlencode({ apiVersion = "v1alpha1", kind = "DHCPv4Config", name = "eth0" }),
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeletConfig", extraArgs = merge({ "cloud-provider" = "external" }, var.kubelet_node_ip_pinned ? {} : { "node-ip" = "0.0.0.0" }) }),
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeNetworkConfig", podSubnets = var.pod_subnets, serviceSubnets = var.service_subnets }),
    yamlencode({ apiVersion = "v1alpha1", kind = "UnattendedInstallConfig", installer = { image = local.upgrade_installer_image }, provisioning = { diskSelector = { match = "disk.dev_path == \"/dev/sda\"" } } }),
    ], var.kubelet_node_ip_pinned ? [
    # NOTE: A fixed private_ip excludes Cilium ENIs that still share the controller subnet; one config serves all controllers, and each holds only its own IP.
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeNodeConfig", nodeIP = { validSubnets = distinct([
      for index, controller in var.control_plane : controller.private_ip != null ? "${controller.private_ip}/32" : data.aws_subnet.control_plane[index].cidr_block
    ]) } }),
  ] : [])
}
