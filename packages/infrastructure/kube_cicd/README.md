# kube_cicd

Add the module to a caller, then add `.argo/workflows/*.yaml` files to a repository. A GitHub App webhook starts Argo Workflows that run them and report each job as a check run. The module also builds images, applies Terragrunt modules after approval and plans pull requests.

```mermaid
flowchart LR
  GH[GitHub webhook] --> ES[EventSource github]
  ES --> SN[Sensor github]
  SN --> D[Workflow cicd-dispatch]
  D -->|check runs| GH
  D --> W[Job Workflow]
  W --> R[cicd-report]
  R -->|conclusions| GH
```

## Quick start

Deploy first: `kube_argo` with `events_enabled = true`, `kube_kyverno`, `kube_kata` and `kube_buildkit`.

```hcl
checks              = { repositories = ["example/hello-world"], argo_url = "https://argo.example.com" }
repo_url            = include.panfactum.locals.repo_url
terraform_applier   = "<kubectl auth whoami>"
kube_api_server     = "<API URL>"
kube_config_context = "<context>"
oidc_provider_arn   = "<arn>"
oidc_issuer_url     = "<url>"
```

Other inputs:

- `namespace`: CI namespace, default `cicd`.
- `kube_api_server`, `kube_config_context`: event bus Helm provider.
- `oidc_provider_arn`, `oidc_issuer_url`: cluster OIDC provider for IAM roles. In the homelab they come from `region.yaml` `extra_inputs`.
- `pull_through_cache_enabled`: pull build and NATS images through the ECR cache.
- `arm_builder_enabled`, `amd_builder_enabled`: builder architectures. ARM is on, AMD is off.
- `code_repo`, `projects`, `trusted_build`, `repo_url`, `deploys`, `tf_state`: features below.
- `terraform_applier`: username that applies this module. Required with deploys, builds or projects.
- `argo_controller_service_account`, `argo_events_controller_service_account`: defaults match `kube_argo`.

## Pull request checks

Sensor `github` accepts `pull_request` events (opened, synchronize, reopened) from OWNER, MEMBER and COLLABORATOR authors, `push` events, and rerequested `check_run` and `check_suite` events. The dispatcher reads `.argo/workflows/*.yaml` at the event SHA, creates one check run `<name> / <job>` per job and submits one Workflow per matching file. A file has `name`, `on` (`pull_request` or `push`, with `branches` and `paths`) and `jobs`. A job is one of three kinds:

1. Shell job: `image`, `steps[].run`, optional `needs`, `env`, `resources` (at most 2000m CPU, 4Gi memory). It runs in a Kata pod on the `kata-cicd` pool.
2. Docker job: `docker: true` with image `docker:28-cli`. A coordinator runs it in the `<namespace>-docker` namespace.
3. Plan job: `plan: <deploy key>`, see "Pull request plans".

Invalid files post `argo / config`. A dispatch that fails its last retry posts `argo / dispatch`. Rules:

- `{{` is rejected in any workflow file field, because Argo evaluates it with no escape. Build the text at run time instead.
- A `build:` job is rejected. Publish through `trusted_build.images`.
- Workflow names derive from `sha256(delivery + file path)`, so a redelivery creates nothing new.
- The Sensor passes only a UUID-shaped delivery ID. The dispatcher retries twice, except exit 64 (empty or invalid delivery).
- Job pods carry `karpenter.sh/do-not-disrupt` and retry once on OnError. The EventSource runs 2 replicas.
- A new push to a pull request stops older runs of the same file (`spec.shutdown: Stop`, matched by the `cicd.homelab/pr` and `file-hash` labels). A stopped job reports `cancelled`, an unstarted one `skipped`.
- Re-run checks restarts the original file at the original commit.

Test without a push: submit `cicd-dispatch` with `files_override` set to a file's text and base64 `ref_b64` and `base_ref_b64`.

## Push builds

`code_repo` (`github.com/<owner>/<name>`) is the repository every project builds. `code_repo_override` sets another one. Builds need `kube_buildkit`.

```hcl
projects = {
  hello-world = {
    build    = { image_repo = "example/hello-world" }
    on_event = { enabled = true, paths = ["src/**", "Dockerfile"] }
    rollout  = { target_namespace = "hello-world", deployments = [{ name = "hello-world", container = "app" }] }
  }
}
```

Each project creates an ECR repository (`ecr.pull_based_expiration` archives unpulled images) and WorkflowTemplate `build-<key>`. `on_event.enabled` adds Sensor `push-<key>`, which builds the pushed SHA on pushes to `main`. `paths` filters by changed files. `rollout` adds `build-deploy-<key>`, which builds and then runs `kubectl set image`, one rollout at a time. Workflows are named `build-<key>-*` and `build-deploy-<key>-*`.

## Trusted image publishing

`trusted_build.images.<key> = { repository, context, dockerfile, platforms, paths }` publishes `<repository_url>:<sha>` when a push to `main` of `repository` changes a file under `paths`. Sensor `trusted-build` starts Workflow `trusted-build-<key>-<sha12>` from WorkflowTemplate `trusted-build-<key>`. It builds on `trusted_build.builder`, publishes with the `ecr-publisher` role and reports check `trusted-build / <key>`. Workflow files cannot start it.

Verify the role with `scripts/publish-trusted-oci.sh`.

## Terragrunt apply with approval

Each `deploys.<key> = { tf_apply_dir, timeout_seconds, pr_plan, pr_plan_state_deps, slack }` creates WorkflowTemplate `tf-apply-<key>`. Deploys exist only as module inputs and run only from `main`: `scripts/on-main.sh` checks that the SHA is on `main` before any credential is used.

```sh
argo submit -n cicd --from workflowtemplate/tf-apply-<key> -p git_sha=$(git rev-parse origin/main) --watch
```

1. `clone` fetches `repo_url` at the full SHA with a read-only App token.
2. `plan` runs `terragrunt plan -lock=false -out` as `tf-runner`.
3. `approve` suspends. No changes ends the run here.
4. `apply` applies the saved plan. It never re-plans.

The plan file lives on a per-run volume. A mutex on `tf_apply_dir` holds for the whole run. `timeout_seconds` (default 86400) includes the approval wait. Approve with Resume in the Argo UI. With the CLI, first record the approver: `argo node set -n cicd <wf> --node-field-selector displayName=approve --message "approved by <name>"`, then `argo resume`. Reject with `argo stop`.

## Pull request plans

Set `pr_plan = true` on a deploy, list the Terragrunt directories it reads through `dependency` blocks in `pr_plan_state_deps`, and set `tf_state = { bucket, repo_name }`. The module creates `tf-plan-<key>` and the `tf-planner` identity. Add a file:

```yaml
name: plan-changed
on:
  pull_request:
    branches: [main]
jobs:
  terraform:
    plan: changed
```

`plan: changed` plans each `pr_plan` deploy whose `tf_apply_dir` changed, or whose Panfactum module changed under `forks/panfactum/packages/infrastructure/<module>`. The module name comes from the YAML files, as in `panfactum.hcl`. A module change passes `local_source=true`, and the plan pod writes `module.user.yaml` with `pf_stack_version: local`. Its plan also shows the gap from the pinned version. `plan: <key>` plans one deploy.

Non-OWNER pull requests get a skipped check. Each key gets check `terraform / <key>`, Workflow `tf-plan-<key>-<sha7>-<suffix>` and one comment, updated on each push. The App needs `pull_requests: write`. The file must be in the `repo_url` repository with no `on.push`. Keys have at most 34 characters and cannot be `changed`.

## Slack approval

Set `slack = { channel = "C0123ABCD", approver_user_ids = ["U0123ABCD"] }` on a deploy. The run posts its plan with Approve and Reject buttons. Clicks from listed users resume or stop the run. The Argo UI keeps working.

Setup:

1. Create a Slack app with bot scope `chat:write` and interactivity at `https://<webhook host>/slack`. Install it and invite the bot to the channel.
2. Run `sops edit <sops dir>/slack_app.yaml` with `slack_app: { bot_token, signing_secret }`.
3. Run `scripts/sync-slack-app-secret.sh <kube context> cicd <sops dir>/slack_app.yaml` before the apply. The EventSource needs Secret `slack-app` to start.
4. Plan and apply. Expect new Slack resources and no destroys.
5. Apply the operator-owned HTTPRoute `slack-webhook` for `/slack`.
6. Check that `curl -s -o /dev/null -w '%{http_code}' -X POST https://<webhook host>/slack` prints `401`.

The EventSource rejects unsigned or replayed requests. The Sensor passes a click only for a listed user, an `approve` or `reject` action and a workflow of that deploy. `slack-approver` acts only on a suspended `approve` node. To rotate, update SOPS, rerun the sync and delete the pods labeled `eventsource-name=slack`. To turn Slack off, remove `slack`, apply and delete `slack-webhook`.

Symptoms: no message after the plan means `not_in_channel` or `invalid_auth` in `argo logs <wf> | grep -A3 notify`. A click error means a signature mismatch in the `slack` EventSource logs. A click with no `slack-approver-*` workflow means a user or button mismatch in the Sensor logs. A 404 means the HTTPRoute is missing. Clicks have not run against a live Slack app.

## GitHub App credentials

Dispatchers, the EventSource and builds read Secret `github-app`. The installation must include every repository the module touches. Sync it with `scripts/sync-github-app-secret.sh <kube context> cicd <sops file>/github_app.yaml`. On a fresh install, apply `-target=module.namespace` first. To rotate, update SOPS, rerun the sync and restart the `github` EventSource pods after coordinating the webhook secret. Keep old plans and state versions access-restricted, because they may hold credentials.

## Security model

Identities:

- Check identities: `cicd-dispatch`, `cicd-job`, `cicd-report`, `cicd-executor`, `docker-job`, `cicd-docker-coordinator`, `github-sensor`. They run pull request code and report checks. None can start a deploy Workflow. `cicd-dispatch` creates only check shapes and the exact `tf-plan-<key>` references, and stops job Workflows.
- Deploy identities: `tf-runner`, `cicd-build-coordinator`, `slack-approver` and the project build, rollout and build-deploy accounts. They run only from module-defined templates. `tf-runner` is AWS admin, `cluster-admin` and Vault `superuser`.
- `tf-planner`: AWS ReadOnlyAccess minus EC2 user data, SQS receives and S3 objects outside the listed state keys, Kubernetes `view`, and a Vault role that creates only a child token. No writes.

Admission policies in the CI namespace, all fail closed:

- `cicd-workflow-identities`: an identity account and its template prefix are for a plain `workflowTemplateRef` plus arguments. Check identities cannot create them, except `cicd-dispatch` for the exact `dispatchTemplates` names. Pods as those accounts need the Argo controller. Deploy Sensors (`deploySensors`) start only their own templates.
- `cicd-identity-inputs`: only `terraform_applier` changes identity WorkflowTemplates and script ConfigMaps. Only it and the Argo Events controller change Sensors. No token Secret for an identity account.
- `cicd-dispatch-updates`: `cicd-dispatch` may only set `spec.shutdown: Stop` on job Workflows.

Network: CiliumNetworkPolicy `isolate-pr-jobs` selects shell job pods. It allows no ingress, and egress to DNS, the API server and public TCP 443 only. Docker jobs use NetworkPolicy `isolate-docker-jobs` with the same public egress.

Accepted risks:

- `argo:argo-server` creates Secrets in `cicd` and reads Secrets cluster-wide (`kube_argo`).
- `argo-events-controller-manager` patches ConfigMaps in `argo` and `cicd` (executor image, log archive target) and has `pods/exec` (`kube_argo`, `kube_argo_events`).
- PR jobs reach the public Vault and Argo hostnames like any client (ingress).
- A CEL runtime error blocks the requests a policy matches. The post-apply smoke check is the guard.
- Project keys `a` and `a-b` overlap, so about 1 in 27 `build-a-*` names is denied.
- `checkIdentities` and `deploySensors` are explicit lists. Add each new account or Sensor.
- `tf-planner` reads ECR layers, SSM and the listed state. The `view` ClusterRole aggregates extra rules.
- PR plan text shows non-sensitive state values.
- A collaborator's commit on an owner's pull request also runs as `tf-planner`. Use one trusted owner.
- A superseded plan holds the mutex until it ends.

## Breaking changes

- Removed inputs: `on_event.branches`, `build.git_ref`, `trusted_repositories` and `wf_kubectl_rollout.workflow_service_account_namespace`. The `build:` job kind is gone.
- Push Workflows are named `build-<key>-*` and `build-deploy-<key>-*`. The publish check is `trusted-build / <key>`.
- Manual `cicd-dispatch` needs `ref_b64` and `base_ref_b64`. Workflow files reject `{{`.

## Operations and troubleshooting

- Tests: `tofu test`, `node --test tests/*.test.mjs`, `lua is_modified_test.lua`.
- Stuck check: read `argo / dispatch` and `argo / config` on the commit, then `argo logs -n cicd <workflow>`.
- "Deploys run only from main": merge, then submit the merged SHA.
- Plan fails on a refresh: `tf-planner` cannot read Secrets, EC2 user data or unlisted state. List the module in `pr_plan_state_deps`.
- Known gaps: the plan check stays queued if `tf-plan-<key>` is deleted while still listed. The plan emptyDir (10Gi) can evict a pod on a small node disk.
