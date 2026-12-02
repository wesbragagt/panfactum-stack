terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "2.35.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "2.1.6"
    }
    pf = {
      source  = "panfactum/pf"
      version = "0.0.7"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "6.40.0"
    }
  }
}

// Only the ECR pull-through registry needs the account ID; skipping the STS call lets clusters without AWS plan.
data "aws_caller_identity" "current" {
  count = var.pull_through_cache_enabled ? 1 : 0
}
data "aws_region" "current" {}


data "pf_kube_labels" "labels" {
  module = "kube_policies"
}

module "constants" {
  source = "../kube_constants"
}
