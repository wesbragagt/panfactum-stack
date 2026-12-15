locals {
  cilium_pod_subnets = { for subnet in var.cilium_pod_subnets : subnet.node_subnet => subnet.cidr_block }
}

data "aws_subnet" "cilium_pod_node" {
  for_each = local.cilium_pod_subnets
  vpc_id   = var.vpc_id
  filter {
    name   = "tag:Name"
    values = [each.key]
  }
}

data "aws_route_table" "cilium_pod_node" {
  for_each  = data.aws_subnet.cilium_pod_node
  subnet_id = each.value.id
}

resource "aws_subnet" "cilium_pods" {
  for_each          = local.cilium_pod_subnets
  vpc_id            = var.vpc_id
  cidr_block        = each.value
  availability_zone = data.aws_subnet.cilium_pod_node[each.key].availability_zone
  # NOTE: kube_cilium considers only subnets typed private and keys them by Name, so the name carries the cluster to stay unique in a shared VPC.
  # The kubernetes.io/cluster tag is dropped because kube_sa_auth_aws and AWS load balancer subnet discovery select subnets by it.
  tags = merge({ for key, value in data.pf_aws_tags.tags.tags : key => value if !startswith(key, "kubernetes.io/") }, {
    Name                       = "${var.cluster_name}-pods-${each.key}"
    "panfactum.com/type"       = "private"
    "panfactum.com/pod-subnet" = var.cluster_name
  })
}

resource "aws_route_table_association" "cilium_pods" {
  for_each       = aws_subnet.cilium_pods
  subnet_id      = each.value.id
  route_table_id = data.aws_route_table.cilium_pod_node[each.key].id
}
