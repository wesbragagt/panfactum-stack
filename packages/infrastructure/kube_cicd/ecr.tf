data "pf_aws_tags" "tags" {
  module = "kube_cicd"
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

# NOTE: addresses match aws_ecr_repos, so a repository it holds moves here after `terragrunt state rm` there and the import below.
data "aws_iam_policy_document" "ecr_access" {
  for_each = var.build

  statement {
    effect = "Allow"
    principals {
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
      type        = "AWS"
    }
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchDeleteImage",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DeleteLifecyclePolicy",
      "ecr:DeleteRepository",
      "ecr:DeleteRepositoryPolicy",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:GetDownloadUrlForLayer",
      "ecr:GetLifecyclePolicy",
      "ecr:GetLifecyclePolicyPreview",
      "ecr:GetRepositoryPolicy",
      "ecr:InitiateLayerUpload",
      "ecr:ListImages",
      "ecr:PutImage",
      "ecr:PutLifecyclePolicy",
      "ecr:SetRepositoryPolicy",
      "ecr:StartLifecyclePolicyPreview",
      "ecr:UploadLayerPart"
    ]
  }
}

resource "aws_ecr_repository" "repo" {
  for_each             = var.build
  name                 = each.key
  image_tag_mutability = "IMMUTABLE"
  tags                 = data.pf_aws_tags.tags.tags

  lifecycle {
    prevent_destroy = true
  }
}

data "aws_ecr_repositories" "existing" {}

import {
  for_each = { for key in keys(var.build) : key => key if contains(data.aws_ecr_repositories.existing.names, key) }
  to       = aws_ecr_repository.repo[each.key]
  id       = each.key
}

resource "aws_ecr_repository_policy" "delegated_access" {
  for_each   = var.build
  policy     = data.aws_iam_policy_document.ecr_access[each.key].json
  repository = aws_ecr_repository.repo[each.key].name
}

resource "aws_ecr_lifecycle_policy" "lifecycle" {
  for_each = var.build
  policy = jsonencode({
    rules = [{
      action       = { type = "expire" }
      selection    = { countType = "imageCountMoreThan", countNumber = 3, tagStatus = "untagged" }
      description  = "Keep last 3 untagged images"
      rulePriority = 1
    }]
  })
  repository = aws_ecr_repository.repo[each.key].name
}
