# kube_cicd

A GitHub repository webhook starts Argo Workflows in namespace `cicd`. Pushes to `main` apply Terragrunt modules and publish images. Pull requests get a `terraform plan` per affected module as a check run and a comment.

```mermaid
flowchart LR
  GH[GitHub repository webhook] --> ES[EventSource github]
  ES --> SG[Sensor github] --> D[cicd-dispatch] --> P[tf-plan-key]
  ES --> SD[Sensor deploy] --> A[tf-apply-key]
  ES --> SB[Sensor trusted-build] --> B[trusted-build-key]
  P -->|check run, PR comment| GH
```

## Quick start

Deploy first: `kube_argo` with `events_enabled = true`, `kube_kyverno` and, for `build`, `kube_buildkit`. Install a GitHub App on the repository with repository permissions Contents read, Checks write, Pull requests write and Webhooks write.

```hcl
inputs = {
  repository     = "example/infra"
  webhook_domain = "cicd-webhook.example.com"
  github_app     = yamldecode(sops_decrypt_file("${get_repo_root()}/environments/prod/github_app.yaml")).github_app
  deploys = {
    aws-ecr-repos = { dir = "environments/prod/us-east-2/aws_ecr_repos" }
  }
  build = {
    app = { context = "apps/app", dockerfile = "apps/app/Dockerfile", platforms = ["linux/arm64"], paths = ["apps/app/**"] }
  }
}
```

Operator inputs:

- `repository`: `owner/name`. The module derives the clone URL and the state prefix (`name`) from it.
- `deploys.<key> = { dir, paths?, timeout? }`: a Terragrunt module directory under `environments/`. Every deploy is applied on push to `main` and planned on pull requests.
- `build.<key> = { context, dockerfile, platforms, paths? }`: an image published on push to `main`.
- `webhook_domain`: the hostname GitHub calls. The module routes `POST https://<webhook_domain>/github` and registers that URL on the repository. A proxy in front of the Gateway must keep this Host header.
- `github_app = { app_id, installation_id, private_key, webhook_secret }`: stored in Secret `cicd/github-app` and used by the github provider to manage the webhook.

Inputs every caller of the region receives (`extra_inputs` or `panfactum.hcl`): `argo_url` (check run links), `terraform_applier` (`kubectl auth whoami` of the operator), `tf_state_bucket`, `oidc_provider_arn`, `oidc_issuer_url`, `kube_api_server`, `kube_config_context` and `pull_through_cache_enabled`. OpenTofu ignores any other input, so the standard Panfactum inputs have no effect.

The namespace is always `cicd`. A build that lists `linux/arm64` runs on StatefulSet `buildkit/buildkit-arm64`, otherwise on `buildkit/buildkit-amd64`.

## Deploys

`tf-apply-<key>` runs on each push to `main` whose changes reach the deploy:

1. `select` diffs the push (`before...after`) and exits without cloning when nothing affects the deploy.
2. `clone` checks with `scripts/on-main.sh` that the SHA is on `main`, then fetches it.
3. `apply` restores the provider cache, runs `terragrunt init`, then `terragrunt apply -auto-approve` under `timeout --signal=INT --kill-after=2m <timeout - 5m>`, so OpenTofu releases the state lock before `activeDeadlineSeconds` (`timeout`, default `20m`, at least `10m`) ends the Workflow.

A change reaches a deploy when it touches `dir`, `paths`, `environments/panfactum.hcl`, `environments/providers/`, a `global`, `environment`, `region` or `module` YAML file (or its `.user` variant) in `dir` or a parent directory, or a local module the deploy runs. Local modules are the module in `${get_repo_root()}/<path>//<module>`, or `forks/panfactum/packages/infrastructure/<module>` for a pinned caller, plus every `../<module>` it calls. A push that changes 300 or more files applies every deploy. The Sensor prefilters pushes with `is_modified.lua` on a superset of these paths.

A mutex per `dir` queues applies of one module. Workflow names end in the pushed SHA, so a redelivered push starts nothing new. Run one by hand:

```sh
argo submit -n cicd --from workflowtemplate/tf-apply-<key> -p git_sha=$(git rev-parse origin/main)
```

Without `before_sha` the run always applies.

## Pull request plans

Sensor `github` accepts `pull_request` events (`opened`, `synchronize`, `reopened`) to `main` of `repository` from any author. `cicd-dispatch` lists the pull request files, applies the select rules above and, per affected deploy, creates check run `terraform / <key>` and Workflow `tf-plan-<key>`. The plan runs `terragrunt plan -lock=false` with no plan file; the output goes only to the check run and one pull request comment per deploy. A change to a pinned caller's Panfactum module plans with `pf_stack_version: local` from the clone.

GitHub's Re-run button does nothing. Push a commit, or close and reopen the pull request, to plan again.

## Image builds

Each `build.<key>` creates ECR repository `<key>` (immutable tags, `prevent_destroy`) and WorkflowTemplate `trusted-build-<key>`. Sensor `trusted-build` starts it for a push to `main` that changes a file under `paths` (empty matches every push). The build checks the SHA is on `main`, builds on BuildKit and pushes `<repository_url>:<sha>` with the `ecr-publisher` role.

An existing repository named `<key>` is imported. A repository created by `aws_ecr_repos` has the same addresses, so remove it from that caller and its state first, for example `terragrunt state rm 'aws_ecr_repository.repo["<key>"]' 'aws_ecr_repository_policy.delegated_access["<key>"]' 'aws_ecr_lifecycle_policy.lifecycle["<key>"]'`.

## Provider cache

`tf-apply` and `tf-plan` restore `s3://<tf_state_bucket>/cicd-provider-cache/<key>-<hash>.tar.gz` before `init`. The hash covers every `.terraform.lock.hcl` in the clone. Only `tf-apply` runs, which run only from `main`, write it.

## Webhook, route and Secret

The module owns Secret `cicd/github-app`, HTTPRoute `cicd/cicd-webhook` on Gateway `kgateway-system/public`, and the repository webhook (`pull_request`, `push`). An existing Secret is imported. The provider cannot find an existing webhook by URL, so import it once before the first apply:

```sh
terragrunt import github_repository_webhook.cicd <repository name>/<hook id>
```

Without the import, the apply creates a second webhook and GitHub delivers each event twice. To rotate the webhook secret, update `github_app`, apply, then restart the `github` EventSource pods.

## Security model

- `tf-runner`: AWS admin, `cluster-admin` and Vault `superuser`. Runs only `tf-apply-<key>` from `main`.
- `tf-planner`: AWS `ReadOnlyAccess`, denied EC2 user data, Spot fleet requests, `sqs:ReceiveMessage`, and S3 object reads outside `<tf_state_bucket>/<repository name>/` and the provider cache prefix. Kubernetes `view` and a Vault role that only creates a child token.
- `cicd-build-coordinator` and `ecr-publisher`: build and push images to this account's ECR.
- `cicd-dispatch`, `cicd-report`, `cicd-executor`: read GitHub, create check runs and `tf-plan-<key>` Workflows, report step results.

Admission policies in `cicd`, all fail closed:

- `cicd-workflow-identities`: a Workflow that names an identity account or template prefix (`tf-apply-`, `tf-plan-`, `trusted-build-`) is only a plain `workflowTemplateRef` plus arguments. Only the Argo controller creates pods as those accounts, for a Workflow of their prefix.
- `cicd-identity-inputs`: only `terraform_applier` changes identity WorkflowTemplates and the script ConfigMaps. Only it and the Argo Events controller change Sensors. No token Secret for an identity account.

Accepted risks:

- Any pull request author triggers plans, with no author gate. The plan runs the author's HCL as `tf-planner`, so the author can read what `tf-planner` reads: AWS metadata, this repository's state and non-Secret cluster objects. Use the module only on a private repository with trusted collaborators.
- Any identity that may create Workflows in `cicd` can start `tf-apply-<key>` or `trusted-build-<key>`. The `main` check limits that to applying or rebuilding a commit already on `main`.
- Plan text in check runs and comments shows non-sensitive state values.
- `argo:argo-server` creates Secrets in `cicd` and reads Secrets cluster-wide (`kube_argo`).
- A CEL runtime error blocks the requests a policy matches. Run `scripts/admission-smoke.sh` after an apply.

## Operations and troubleshooting

- Tests: `tofu test`, `node --test tests/*.test.mjs`, `lua is_modified_test.lua`.
- Failed dispatch: read check `argo / dispatch` on the commit, then `argo logs -n cicd <workflow>`.
- "Deploys run only from main": merge, then submit the merged SHA.
- A plan fails on a refresh: `tf-planner` cannot read Secrets, EC2 user data or state of another repository.
- A deploy did not run: `argo logs -n cicd tf-apply-<key>-<sha12>` shows the `select` decision. No Workflow means the Sensor's path filter rejected the push.
