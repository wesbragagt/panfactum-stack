# kube_renovate

Runs self-hosted [Renovate](https://docs.renovatebot.com/modules/platform/github/#running-as-a-github-app) as a CronJob that authenticates as a GitHub App.

Each run mints an installation token limited to `repositories` from the `github-app` Secret in `namespace`, removes the App private key from its environment, then starts Renovate. The token expires after 1 hour, so a run stops after 55 minutes.

## Prerequisites

1. The operator syncs the `github-app` Secret (`app_id`, `installation_id`, `private_key`) into `namespace` with `kube_cicd/scripts/sync-github-app-secret.sh`.
2. The App is installed on every repository in `repositories` and has these repository permissions: Administration read, Checks write, Commit statuses write, Contents write, Issues write, Pull requests write, Workflows write, Dependabot alerts read.

## Presets

`preset` picks the global update policy. A repository's own `renovate.json` overrides it.

| Preset | Behavior |
| --- | --- |
| `conservative` (default) | `config:recommended`, PRs opened before 6am on Mondays, nothing automerged. |
| `security` | Extends `security:only-security-updates`: only patch updates and vulnerability fixes, nothing automerged. Vulnerability fixes ignore the schedule and may be minor or major bumps. |
| `balanced` | Minor, patch, pin and digest updates wait 3 days after release, then automerge once checks pass. |
| `aggressive` | All non-major updates in one grouped PR, automerged once checks pass. |

Vulnerability fixes come from two sources. GitHub alerts need the Dependency graph and Dependabot alerts enabled on the repository and the App's Dependabot alerts read permission. OSV covers direct dependencies from npm, PyPI, Go, Maven, NuGet, crates, RubyGems, Packagist, Hex and Hackage only, not Docker, Helm or Terraform.

Automerge uses GitHub auto-merge, so enable "Allow auto-merge" in each repository's settings. Major updates always open a PR for review.

On the first run Renovate opens a "Configure Renovate" pull request in each repository without a Renovate config.

```hcl
inputs = {
  repositories = ["example/hello-world"]
  preset       = "balanced"
}
```
