# kube_cicd

Defines CI/CD projects. For each entry in `projects` it creates:

1. The ECR repository `build.image_repo` (via `../aws_ecr_repos`, with the lifecycle policy rendered here). Images not pulled for 90 days move to archive and are deleted 90 days later; override with `ecr.pull_based_expiration`.
2. A `build-<key>` WorkflowTemplate from Panfactum `wf_dockerfile_build`, which builds on `kube_buildkit` and pushes `<image_repo>:<git sha>`.

It also runs GitHub pull request checks:

1. Secret `github-app` reconciled from SOPS by the operator.
2. NATS event bus and a GitHub EventSource on `:12000/github` that verifies the webhook HMAC.
3. Sensor `github` for trusted `pull_request` authors, `push`, and `rerequested` actions on `check_run` and `check_suite` from `checks.repositories`.
4. WorkflowTemplate `cicd-dispatch`, which runs `scripts/dispatch.mjs`: it reads `.argo/workflows/*.yaml` at the event SHA, creates one check run per job and submits one Workflow per matching file.

Argo evaluates `{{...}}` in every Workflow template string and has no escape syntax. A workflow file field (`image`, `env`, `resources`, `steps[].name`, `steps[].run`, `needs`) that contains `{{` fails validation with an `argo / config` check that names the field. A Go template in `run` must be built at run time, for example `open="{"; docker inspect --format "$open$open.Id}}"`. The Sensor base64 encodes webhook refs (`ref_b64`, `base_ref_b64`) and the dispatcher decodes them, so a branch name with `{{` cannot be evaluated in the Workflow arguments. The dispatcher rejects any rendered Workflow, metadata included, that carries `{{` outside `{{workflow.name}}` and `{{workflow.status}}`, for example a workflow file name, and posts `argo / dispatch`.

A new push to a pull request stops older runs. On `synchronize`, after it submits a file's Workflow, the dispatcher stops (`spec.shutdown: Stop`) every unfinished Workflow with the same `cicd.homelab/repo`, `cicd.homelab/pr` and `cicd.homelab/file-hash` labels and another `cicd.homelab/sha`. It stops nothing when the event SHA is no longer the PR head, so a late older delivery cannot stop a newer run. A stopped job's check run concludes `cancelled`; jobs that had not started conclude `skipped`. ValidatingAdmissionPolicy `<namespace>-dispatch-updates` lets `cicd-dispatch` only set `spec.shutdown: Stop` on Workflows with those labels, running as `cicd-job` and with no `workflowTemplateRef`, so it cannot stop, resume or change a deploy Workflow. RBAC gives it no Workflow `update` or `delete`.

Test the dispatcher without a push by submitting `cicd-dispatch` with `files_override` set to a workflow file's text.

## Push-triggered build and rollout

Each project can add these fields to its `build` and `ecr` settings:

1. `on_event.enabled`: creates Sensor `push-<key>`, which submits the build for `body.after` (the pushed SHA, never the branch) on pushes to `main` only. The default `false` means manual builds only.
2. `on_event.paths`: globs matched by `is_modified.lua` against the changed files. Empty means every push triggers.
3. `rollout`: adds WorkflowTemplate `build-deploy-<key>` (build, then `kubectl set image` to `<registry>/<image_repo>:<sha>` through `../wf_kubectl_rollout`) and makes the Sensor submit it. A mutex per project applies rollouts in push order. Without `rollout` the Sensor submits `build-<key>`.

`code_repo` sets the repository every project builds, as `github.com/<owner>/<name>`. A project that builds a different repository sets `code_repo_override` instead. Each project must resolve to a repository, and every repository is added to the EventSource repositories. An override repository must be in the same GitHub App installation and send `push` events; the App webhook covers installed repositories.

```hcl
code_repo = "github.com/example/hello-world"

projects = {
  hello-world = {
    build            = { image_repo = "example/hello-world" }
    on_event         = { enabled = true, paths = ["src/**", "Dockerfile"] }
    rollout = {
      target_namespace = "hello-world"
      deployments      = [{ name = "hello-world", container = "app" }]
    }
  }
  worker = {
    code_repo_override = "github.com/example/worker"
    build              = { image_repo = "example/worker" }
  }
}
```

Run the tests from this directory with `tofu init -backend=false && tofu test`. The Lua tests run with `lua is_modified_test.lua` (Lua 5.1, the version Argo Events embeds).

Builds still need `kube_buildkit`; submit them manually:

```sh
argo submit -n cicd --from workflowtemplate/build-<key> -p git_ref=<sha>
```

## Deploys run only from main

Every deploy checks that its commit is on `main` before it uses any deploy credential. `scripts/on-main.sh` fetches the commit graph of `main` (`--filter=tree:0`) and runs `git merge-base --is-ancestor <sha> FETCH_HEAD`; otherwise it fails with `Deploys run only from main: ...`. It runs in the `tf-apply-<key>` clone step before Vault, AWS, Terraform, Slack or approval, in the trusted publisher before any build pod, in `build-<key>` setup before the build, and in `rollout-<key>` before the first rollout container, so a manual `argo submit` with another SHA fails too.

In `.argo/workflows`, a `build` job publishes only on a push to `main` of a `trusted_build.trusted_repositories` repository. Pull requests and pushes to other branches run the other jobs and report the `build` job as `skipped` with "Deploys run only from main.". A workflow with a `build` job needs an `on.push` trigger and may also list `pull_request`.

Breaking changes (2026-12-14): `projects[*].on_event.branches`, `projects[*].build.git_ref` and `trusted_build.trusted_refs` were removed. OpenTofu drops unknown object attributes, so a caller that still sets them deploys only from `main`. Replace `trusted_refs = { "<owner>/<name>" = [...] }` with `trusted_repositories = ["<owner>/<name>"]`.

## GitHub check retries

GitHub's Re-run checks action sends a suite retry. The dispatcher reads the suite
and its check runs through the GitHub App and starts one workflow per original
file and event at the original commit. A human delivery gets its own workflow
names. A redelivery reuses those names while the workflows are retained.

Suite retries can rebuild a previously successful image when the requester has
write or admin permission and the original publication matches the trusted build.
The publisher verifies the rebuild against the existing immutable SHA tag.

## Trusted image publishing

The optional `trusted_build` input creates a publisher service account in a separate build namespace. Its IRSA role can read and push private ECR images in the local AWS account. GitHub PR checks and Compose jobs use their own service accounts.

To verify the role, an operator can submit a short-lived Kata pod and publish a reviewed multi-platform OCI archive. Run with the caller's directory, the kube context and a unique tag:

```sh
terragrunt --terragrunt-working-dir <caller dir> output -json trusted_build > /tmp/trusted-build.json
<module dir>/scripts/publish-trusted-oci.sh <kube context> /tmp/trusted-build.json /path/to/image.oci.tar your-unique-tag
```

The script prints the assumed role, then checks the remote image index and each Linux platform digest.

## GitHub App credentials

The dispatcher, the EventSource and each `build-<key>` clone reference `github-app` in the CI namespace by name. A build mints a read-only installation token for its code repository at run time, so the App installation must include every project repository.
On a fresh installation, apply a reviewed namespace-only plan with
`-target=module.namespace`, sync the Secret, then review and apply the full plan.
Use the intended Kubernetes context and CI namespace explicitly.

```sh
<module dir>/scripts/sync-github-app-secret.sh \
  <kube context> cicd <sops file>/github_app.yaml
```

For an existing installation, verify that the live Secret matches SOPS before
applying the transition. Review the plan for `kubernetes_secret.github_app`.
It must say OpenTofu will forget the resource and keep the live object. Use
an interactive apply and review its generated plan before approving it.
Keep this one-time transition plan in memory because its prior state contains the
old credentials. Verify the Secret UID and contents after the apply. Audit a
new saved full plan, including its embedded state, and the current backend state.

For a coordinated rotation, update the encrypted SOPS file and rerun the sync
command. The sync gives the four SOPS credential fields precedence over conflicting
values owned by the previous manager and patches the Secret in place. Restart the GitHub EventSource
pods after coordinating the HMAC change with the webhook owner. New dispatcher
and reporter pods read the current Secret when they start. Keep the prior App key
valid until in-flight runs have drained and a new run mints an installation token
with the replacement key.

Existing saved plans and previous backend versions may still contain credential
values. Keep those artifacts access-restricted and handle retention and credential
rotation as separate operator decisions.

## Terragrunt apply with approval

Each `deploys` entry creates WorkflowTemplate `tf-apply-<key>`. It runs four steps in one Workflow:

1. `clone`: fetches `repo_url` at `git_sha` with a read-only GitHub App token. The token stays in a memory volume of that pod.
2. `plan`: runs `terragrunt plan -lock=false -out` in `tf_apply_dir` as the shared `tf-runner` identity, so the plan does not hold the state lock while it waits for approval. Its `summary` output is the `Plan: ...` line or `No changes.`.
3. `approve`: a `suspend` node. Its `plan_summary` input shows the summary in the Argo UI. A plan with no changes ends here with success and skips the approval and the apply.
4. `apply`: runs `terragrunt apply` on the saved plan file. It never re-plans, and Terraform refuses the file if the state changed after the plan.

The plan file holds secrets in plaintext, so it lives only on the run's `ebs-standard` volume. Argo deletes that volume when the run ends. A mutex named after `tf_apply_dir` is held for the whole run, including the wait, so a second run for the same module waits. `timeout_seconds` (default 86400) sets `activeDeadlineSeconds`, which counts the wait. An unanswered run fails without applying. A deadline reached during `apply` stops Terraform mid-apply, so keep the timeout well above the expected wait.

```hcl
repo_url = include.panfactum.locals.repo_url
deploys = {
  aws-ecr-repos = { tf_apply_dir = "environments/<env>/<region>/aws_ecr_repos" }
}
```

Submit with a full commit SHA. A branch name or an empty value fails the clone step:

```sh
argo submit -n cicd --from workflowtemplate/tf-apply-<key> -p git_sha=$(git rev-parse origin/main) --watch
```

ValidatingAdmissionPolicy `<namespace>-workflow-identities` keeps `tf-runner` to these runs. A Workflow that names `tf-runner` in a service account field or `podSpecPatch`, or whose name or template reference starts with `tf-apply-`, must reference a namespaced `tf-apply-<key>` WorkflowTemplate and set only `arguments` (plus `shutdown` and `suspend` from stop and suspend). Pods running as `tf-runner` must be created by the Argo controller for a `tf-apply-*` Workflow, so `{{...}}` parameters or inline templates that resolve to `tf-runner` fail at pod creation. Options such as `--entrypoint` or `--serviceaccount` on `argo submit` are denied.

With `pr_plan = true` on any `deploys` entry, the module also creates the `tf-planner` identity for pull request plans. It has AWS `ReadOnlyAccess` with a deny on EC2 user data reads, SQS receives and S3 object reads other than the Terraform state keys of `pr_plan` deploys and their `pr_plan_state_deps`, the built-in `view` ClusterRole, and a Vault role whose policy reads `sys` and `auth` paths and updates only `auth/token/create`. It has no AWS, Kubernetes or Vault write. `view` excludes Secrets, RBAC objects and most cluster-scoped objects, so a plan that refreshes them, or that reads EC2 user data or a non-state S3 object, fails. A plan template must set `executor.serviceAccountName` to `cicd-executor`, because `tf-planner` cannot write `workflowtaskresults`. The `workflow-identities` policy admits it only on `tf-plan-*` Workflows, like `tf-runner` on `tf-apply-*`. Output `tf_planner` gives the account, Vault role and role ARN. `pr_plan_state_deps` lists the Terragrunt module directories (under `environments/`) that the deploy reads through `dependency` blocks, and `tf_state = { bucket, repo_name }` gives the key layout `<repo_name>/<path below environments/>/terraform.tfstate`. The planner reads no other state, so the Talos cluster state with its machine secrets stays unreadable; a plan whose dependency is not listed fails. Prefixed bucket lists of other keys are denied, but an unprefixed list stays allowed because Terragrunt checks the bucket with it. Pull request code runs with this identity and can read the listed state objects, so only use it while the repository has a single trusted owner.

ValidatingAdmissionPolicy `<namespace>-identity-inputs` guards what those runs execute. Only the `terraform_applier` username may create, change or delete WorkflowTemplates named `tf-apply-*` or naming `tf-runner`, and the `tf-apply-scripts` and `cicd-scripts` ConfigMaps that `tf-apply-*` pods mount. Sensors may be changed only by the applier and the Argo Events controller. No one may create a `kubernetes.io/service-account-token` Secret for `tf-runner`. The Sensors' Roles only create and list Workflows and get WorkflowTemplates. Set `terraform_applier` to the username that `kubectl auth whoami` prints for the credential that applies this module.

Review the `plan` step logs and the `approve` node's `plan_summary`, then approve or reject.

Approve in the Argo UI with Resume. Through the Argo server, Argo 3.5 and later label the Workflow with `workflows.argoproj.io/actor`, `actor-email`, `actor-preferred-username` and `action`. The `argo` CLI without `ARGO_SERVER` talks to Kubernetes directly and adds no actor labels, so record the approver on the node first:

```sh
argo node set -n cicd <workflow> --node-field-selector displayName=approve --message "approved by <name>"
argo resume -n cicd <workflow> --node-field-selector displayName=approve
```

Reject with Stop in the UI, or:

```sh
argo node set -n cicd <workflow> --node-field-selector displayName=approve --message "rejected by <name>"
argo stop -n cicd <workflow>
```

Find the approver with:

```sh
kubectl -n cicd get wf <workflow> -o json | jq '{labels: .metadata.labels, approve: [.status.nodes[] | select(.displayName == "approve") | .message]}'
```

## Pull request plans

Each `pr_plan` deploy also creates WorkflowTemplate `tf-plan-<key>`. A workflow file plans it with a job that has only a `plan` key:

```yaml
name: infra
on:
  pull_request:
    paths: ["environments/homelab/us-east-2/aws_ecr_repos/**"]
jobs:
  ecr:
    plan: aws-ecr-repos
```

1. Validation: the key must be a `pr_plan` deploy, the file must be in the repository of `repo_url`, the file must not have `on.push`, no job may `need` a plan job, and a key appears once per file. Anything else fails the `argo / config` check and starts nothing.
2. Author: the dispatcher reads `author_association` from `GET /pulls/<n>`, for webhooks and check re-runs alike. Only `OWNER` pull requests get a plan; others get a `skipped` check `terraform / <key>`.
3. Dispatch: it creates check run `terraform / <key>` and a Workflow `tf-plan-<key>-<sha7>-<suffix>` (same suffix rule as the file's Workflow, so a redelivery creates nothing). The Workflow is only `workflowTemplateRef` plus `git_sha` and `check_run_id`. The `workflow-identities` policy lets `cicd-dispatch` create exactly that, for the listed `tf-plan-<key>` templates and no others; `tf-apply-*` and `trusted-build-*` stay denied to every check identity.
4. Run: one pod. Init containers mint a read-only GitHub token into a memory volume and clone the pull request head (`tf-apply.sh clone-pr`, which skips only the main-branch check). The plan container does not mount that volume. It runs `tf-apply.sh plan` (`-lock=false`) as `tf-planner`, with the plan file on the pod's emptyDir. A mutex `tf-plan-<tf_apply_dir>` queues plans of one module, separate from `tf-apply-*`.
5. Report: `cicd-report` pods run `report.mjs`. The check shows the `Plan: ...` summary and the last 60,000 characters of the plan log, which uses Terraform's own `(sensitive value)` masking.

A new push does not stop an older plan. The `dispatch-updates` policy lets `cicd-dispatch` stop only job Workflows without a `workflowTemplateRef`, so plan Workflows carry no `cicd.homelab/pr` or `file-hash` label. The mutex makes the newer plan wait until the older one ends. A plan job runs pull request code as `tf-planner`, so the module still needs the single-owner condition described above. Deploy keys with `pr_plan` are limited to 34 characters so Workflow names fit the 63-character label limit.

## Slack approval

A `deploys` entry can set an optional `slack` object. The run then posts its plan summary to a Slack channel with Approve and Reject buttons. A click from an allowlisted user resumes or stops the run, and the message is rewritten with the outcome. Approval in the Argo UI or CLI keeps working with or without `slack`.

```hcl
deploys = {
  aws-ecr-repos = {
    tf_apply_dir = "environments/<env>/<region>/aws_ecr_repos"
    slack        = { channel = "C0123ABCD", approver_user_ids = ["U0123ABCD"] }
  }
}
```

| Field | Meaning |
| --- | --- |
| `channel` | Channel ID, from the channel details in Slack. The bot must be a member. |
| `approver_user_ids` | Member IDs (`U...` or `W...`) allowed to click. At least one. Slack profile, then Copy member ID. |

The default is `null`. While no deploy sets `slack`, the module creates no Slack resources and renders `tf-apply-<key>` unchanged.

### Flow

```mermaid
sequenceDiagram
    participant Op as Operator
    participant WF as tf-apply-<key>
    participant S as Slack
    participant ES as EventSource slack
    participant SN as Sensor slack
    participant AP as slack-approver
    Op->>WF: argo submit -p git_sha=<sha>
    WF->>WF: clone, plan
    WF->>S: notify: chat.postMessage (summary, Approve, Reject)
    WF->>WF: approve (suspended)
    Op->>S: click Approve or Reject
    S->>ES: POST /slack (signed)
    ES-->>S: 401 if the signature or timestamp is invalid
    ES->>SN: interaction event
    SN->>SN: drop unless the user, action and workflow name match
    SN->>AP: submit slack-approver-<key>-xxxxx
    AP->>WF: argo node set --message, then argo resume or argo stop
    AP->>S: chat.update with the outcome
    WF->>WF: apply (after resume only)
```

### Components

All resources exist only while at least one deploy sets `slack`.

| Resource | Name | Role |
| --- | --- | --- |
| Step in `tf-apply-<key>` | `notify` | Runs between `plan` and `approve` when the plan has changes. Posts the message with `chat.postMessage`. Each button's `value` is the workflow name and its `action_id` is `approve` or `reject`. |
| EventSource and Service | `slack`, `slack-eventsource-svc:12000` | Receives `POST /slack`. Verifies `X-Slack-Signature` and its timestamp with `signing_secret`. |
| HTTPRoute | `slack-webhook`, owned by the operator | Publishes `/slack` on the public webhook host. Applied by hand. |
| Sensor | `slack` | One dependency and trigger per Slack deploy. Submits `slack-approver` for accepted clicks. |
| WorkflowTemplate | `slack-approver` | Runs `scripts/tf-apply-slack.sh decide` for one click. |
| ServiceAccount, Role, RoleBinding | `slack-approver` | Get, patch and update Workflows, and create and patch WorkflowTaskResults, in this namespace only. |
| Secret | `slack-app` (keys `bot_token`, `signing_secret`) | Created by `scripts/sync-slack-app-secret.sh`, never by this module. |

Output `slack` shows the EventSource spec, the Sensor filters and the Secret name, or `null` when Slack is off.

The `slack` EventSource is separate from `github` because Argo Events runs one HTTP server per source type per port. It also keeps GitHub webhooks running when the Slack Secret is missing.

### Security

- Argo Events checks the signature only when `signingSecret` is set, so the module always sets it. Unsigned, badly signed or replayed requests get 401 and create no event.
- Sensor filter values are regular expressions, so every value is anchored. A click passes only when all of these match:
  - `type` is `block_actions`
  - `actions.0.action_id` is `approve` or `reject`
  - `actions.0.value` is `tf-apply-<key>-` plus the five-character generated suffix, so a click for one deploy cannot act on another deploy's workflows
  - `user.id` is in that deploy's `approver_user_ids`
- `slack-approver` acts only when the workflow runs WorkflowTemplate `tf-apply-<key>` and its `approve` node is still suspended. A mutex runs one click at a time, so a late Reject cannot stop an apply that was already approved.
- The bot token reaches `curl` through a file descriptor. It never appears in process arguments, workflow parameters or logs. The `notify` pod mounts no ServiceAccount token.
- Credentials never enter Terraform state. They live in SOPS and reach the cluster through the sync script, like the GitHub App credentials.

### Messages

| Situation | Message |
| --- | --- |
| Plan has changes | `<workflow> plans <dir>`, the `Plan: ...` line, a link to the Argo plan logs, Approve and Reject buttons |
| Approve click | `<workflow>: approved by <name> (<user id>, Slack)` |
| Reject click | `<workflow>: rejected by <name> (<user id>, Slack)` |
| Click on a finished, deleted or already decided run | `<workflow>: expired, the workflow is <phase> (<earlier outcome>). The <action> click by <name> was ignored.` |
| Plan has no changes | No message. The run ends without approval. |

The same `approved|rejected by ...` text is set on the `approve` node, so the approver shows in Argo too.

### Setup

1. Create a Slack app at <https://api.slack.com/apps> from scratch. Under OAuth & Permissions, add the bot token scope `chat:write`. Under Interactivity & Shortcuts, turn interactivity on and set the Request URL to `https://<webhook host>/slack`. Install the app to the workspace. Run `/invite @<app name>` in the approval channel.
2. From the repository root, create the encrypted file with `sops edit <sops dir>/slack_app.yaml`. Enter the Bot User OAuth Token (`xoxb-...`) and the signing secret from Basic Information:

   ```yaml
   slack_app:
     bot_token: xoxb-...
     signing_secret: ...
   ```

3. Sync the Secret before the apply, because the EventSource pod cannot start without it:

   ```sh
   <module dir>/scripts/sync-slack-app-secret.sh \
     <kube context> cicd <sops dir>/slack_app.yaml
   ```

4. Set `slack` on the deploy in the caller's `terragrunt.hcl`, as in the example above.
5. Plan and apply the caller. Expect a new EventSource, Sensor, `slack-approver` WorkflowTemplate, ServiceAccount, Role and RoleBinding, and in-place changes to `tf-apply-<key>` and ConfigMap `tf-apply-scripts`. No destroys.
6. Publish the path by applying the `slack-webhook` HTTPRoute.
7. Check that unsigned requests fail. This must print `401`:

   ```sh
   curl -s -o /dev/null -w '%{http_code}\n' -X POST https://<webhook host>/slack
   ```

8. Submit `tf-apply-<key>` as in "Terragrunt apply with approval" and click Approve or Reject in Slack. Read the outcome on the `approve` node with the `kubectl ... jq` command in that section.

### Operations

- Add or remove approvers: edit `approver_user_ids`, then plan and apply. Only the Sensor changes.
- Rotate credentials: update the SOPS file, rerun the sync script, then restart the EventSource with `kubectl -n cicd delete pod -l eventsource-name=slack`. New `notify` and `slack-approver` pods read the current Secret.
- Turn Slack off: remove `slack` from every deploy, plan and apply, then `kubectl -n cicd delete httproute slack-webhook`. The plan destroys only the Slack resources listed above. Delete Secret `slack-app` separately if it is no longer needed.

### Troubleshooting

| Symptom | Check |
| --- | --- |
| No message after the plan | `argo logs -n cicd <workflow> \| grep -A3 notify`. `not_in_channel` means the bot is not in the channel. `invalid_auth` means a wrong bot token. The run still waits for approval in Argo. |
| Slack shows an error on click | `kubectl -n cicd logs -l eventsource-name=slack`. A signature failure means the signing secret in `slack-app` does not match the app. Rerun the sync, then restart the EventSource pod. |
| Click does nothing, no `slack-approver-*` workflow | `kubectl -n cicd logs -l sensor-name=slack`. The user is not in `approver_user_ids`, or the button value does not match the deploy. |
| Slack shows a 404 or timeout | The HTTPRoute is missing: `kubectl -n cicd get httproute slack-webhook`. |
| `slack-approver-*` failed | `argo logs -n cicd <slack-approver workflow>`. "does not run WorkflowTemplate" means the button value named a workflow from another template. |

### Limits

- Clicks have not run against a live Slack app yet, including whether the `slack-approver` Role grants enough for the `argo` CLI.
- The outcome message reports the decision, not the apply result. Read the apply result in Argo.
- Stopping a run in the Argo UI while `notify` runs can mark it Succeeded without an apply ([argo-workflows#11163](https://github.com/argoproj/argo-workflows/issues/11163)).
- The `slack-approver` mutex does not cover a UI or CLI action that races a Slack click.
