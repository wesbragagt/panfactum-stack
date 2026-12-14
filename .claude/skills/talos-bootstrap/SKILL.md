---
name: talos-bootstrap
description: Drive a project's Talos cluster bootstrap guide from the first step to a verified cluster, with operator stops for inputs, approvals and actions the agent cannot perform. Stops after every major guide section by default; `--auto` runs through and stops only at operator stops. Use when the user runs /talos-bootstrap, asks to bootstrap, stand up or rehearse a new Talos cluster from a guide, or to resume one.
---

# Talos bootstrap

Arguments: `/talos-bootstrap [--auto] [resume] [guide=<path>] [cluster=<name>] [ledger=<path>]`.

The project's bootstrap guide is the source of truth for every command, configuration block and gate. Read the guide section for the current step before acting on it. Do not run commands from memory or from this file. This skill adds the order, the stops, the ledger and the safety rules around the guide.

## Start or resume

1. Read the project instructions (`AGENTS.md`, `CLAUDE.md` and any files they reference). They override this skill's defaults, including where to run commands, approval rules, commit and push rules, memory tools and required reports.
2. Find the guide. Use `guide=` if given. Otherwise search the repository for Markdown that covers bootstrapping a Talos cluster. If there is no match or more than one, **STOP: guide** and ask which to use.
3. Build the section list from the guide's top-level numbered sections, or its `##` headings when unnumbered. Show the list. Note which sections the guide marks optional or teardown-only.
4. If `resume` is given or the ledger exists, read the ledger. Re-check the last recorded gate against live state before continuing.
5. The run starts at the cluster step. It assumes the VPC, its private subnets with egress, and any VPN router already exist. Skip guide steps that create or change them. Read their IDs from the existing callers or outputs. If any is missing, **STOP: inputs** and ask the operator to provision it first.
6. For a new run, run read-only discovery for every value the guide asks the operator to choose, then **STOP: inputs**.

## Modes

| Mode | Section stops | Operator stops |
| --- | --- | --- |
| default | Stop after each major section passes its gate. Report and wait for "continue". | Always |
| `--auto` | Continue to the next section while every gate passes. | Always |

At a section stop, report in this shape, then end the turn:

```text
Section N of M done: <what now works, and the command that proves it>.
Gates: <results>. Reports required by the project: <results>.
Next: section N+1, <first action>. Reply "continue", or "--auto" to run to the end.
```

A failed gate stops the run in both modes. Report the failing command, its output, the cause and the proposed fix. One exception: when the check itself is broken and another command proves the gated condition holds, record both outputs in the ledger, hand the check's fix to a separate agent or task, and continue. After three failed fixes on the same gate, stop changing code, name the assumption that might be wrong and ask one diagnostic question.

## Operator stops

These apply in both modes. `--auto` never skips them, never approves a destructive change outside the disposable-cluster exemption below, and never selects optional work. Every step the guide marks as an operator stop is one of these.

- **inputs:** values the guide asks the operator to choose that discovery cannot settle. Ask them in one batch, with discovered defaults first. Typical values: cluster name, config directory, pod and service CIDRs, versions and image, disposable or persistent, and settings the guide says must be set before the first plan.
- **credentials:** an expired or missing cloud, VPN or registry login. If the project has a login helper the operator authorized for agents, run it. Otherwise ask the operator to log in. Then re-check identity.
- **outside access:** any action the agent cannot perform from its runner. Examples: an admin console approval, a browser login, enrolling a device, or a test that must run from another network. Give the exact command or click path, then wait for the result. For a test that must run from another network, the agent may run it from a network it controls, such as a temporary Pod on another cluster. That network's egress IP must be outside the approved ranges and the VPN. Record the source IP, run a positive control from the approved runner, and remove the Pod.
- **destructive change:** any plan or command that deletes or replaces a resource, and any direct state edit such as import, untaint, `state rm` or `state mv`. Show the affected addresses and wait for explicit approval. The project's rules decide whether a disposable cluster's own teardown is exempt. When they exempt it, the exemption also covers deletes during the bootstrap of that same disposable cluster, such as removing its temporary public load balancer, if every deleted address belongs to the cluster and the guard's allow-delete pattern is limited to those addresses. Deletes in shared callers, such as a router entry, still need approval unless the project's teardown rule covers them.
- **choices:** each step the guide marks optional, each image or AMI selection, and any change to node count or instance types. Show the cost impact when the project has a cost tool.

## Safety rules

- Generate cluster secrets once. Never regenerate them for an existing cluster, and never run `talosctl bootstrap` on a cluster whose etcd is already initialized.
- Before the first plan, check that the private DNS zone the cluster creates will not shadow an existing zone or records used by other clusters, VPN hosts or services.
- Plan before every apply and save the plan. Apply only the reviewed saved plan, through the project's plan guard when one exists. After each apply, re-plan and require no changes. For a targeted plan, re-plan with the same target.
- Run long or interactive commands where the project instructions say. Never print secrets, tokens, kubeconfigs or talosconfigs.
- When a command passes through a second shell, such as a tmux window command, quote glob arguments like `--allow-delete` for both shells. zsh aborts on a glob that matches no file and runs nothing.
- Remove every temporary check Pod, Deployment and test resource after its gate passes.
- After a node change, run the project's health and cost checks if it has them, and report their results.

## Ledger

Write the ledger to `ledger=` or to `BOOTSTRAP-RUN.md` in the new cluster's configuration directory. Record the mode, the guide path and commit, the chosen inputs, and one row per gate: section, check, command, result and date. Update it after every gate so `resume` works. Never write secrets or plan contents to it.

Shell state does not persist between tool calls. Keep run variables in an env file in a gitignored scratch directory and source it in each command. Check with `git check-ignore` before writing anything sensitive there. Save plans to new files in the same directory.

## Finish

1. Final report: mode, inputs, sections completed, sections skipped and why, required report results, open items.
2. Save durable lessons with the project's memory tool, if it has one.
3. If the run found a guide error, fix the guide in a separate commit and say what changed.
4. For a disposable cluster, report its monthly cost and ask whether to tear it down. Teardown follows the guide's teardown section, matched to the sections that ran. Add its gates to the same ledger, then retire the cluster registration.
