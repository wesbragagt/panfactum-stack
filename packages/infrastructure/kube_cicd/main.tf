terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.5.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "3.0.1"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
    pf = {
      source  = "panfactum/pf"
      version = "0.0.7"
    }
    vault = {
      source  = "hashicorp/vault"
      version = "5.13.0"
    }
    github = {
      source  = "integrations/github"
      version = "6.13.0"
    }
  }
}

module "namespace" {
  source = "../kube_namespace"

  namespace = "cicd"
}

locals {
  github_app_secret_name = "github-app"
  repo_name              = split("/", var.repository)[1]
}
