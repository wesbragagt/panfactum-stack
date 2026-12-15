import { checkOutput, queuedOutput } from "./check-output.mjs";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { repoToken, request } from "./github.mjs";
import { parse } from "./yaml.mjs";
import { createBuildRequest, createsImage, DEPLOY_SKIP_REASON, isCommitSha, isDeployEvent, matchesWorkflow, validateWorkflow } from "./workflow-contract.mjs";

const env = process.env;
const repo = env.REPO;
const token = await repoToken(repo, { contents: "read", checks: "write", pull_requests: "read" });
const jobRetryLimit = 1;
const gh = (path, options = {}) => request(path, { token, ...options });

try {
  let event = {
    name: env.EVENT,
    ref: env.REF,
    baseRef: env.BASE_REF,
    sha: env.HEAD_SHA,
    before: env.BEFORE_SHA,
    pr: env.PR_NUMBER,
  };
  const suiteRetry = event.name === "check_suite";
  let onlyFile;
  const retries = [];
  let rerun;
  if (event.name === "check_run") {
    // NOTE: a re-run restarts the whole workflow file that created the check run, with its original event.
    const run = await gh(`/repos/${repo}/check-runs/${env.CHECK_RUN_ID}`);
    if (String(run.app?.id) !== env.GITHUB_APP_ID) {
      console.log("Check run belongs to another GitHub App; ignoring");
      process.exit(0);
    }
    rerun = run;
    const origin = JSON.parse(run.external_id || "{}");
    if (!origin.file) {
      console.log("Check run was not created by the dispatcher; ignoring");
      process.exit(0);
    }
    event = { ...origin.event, sha: run.head_sha };
    onlyFile = origin.file;
  }

  if (suiteRetry) {
    if (env.ACTION !== "rerequested" || !["User", "Bot"].includes(env.SENDER_TYPE) ||
        !/^[0-9]+$/.test(env.CHECK_SUITE_ID) || !/^[a-f0-9-]{36}$/i.test(env.DELIVERY) ||
        !isCommitSha(env.HEAD_SHA)) process.exit(0);
    const path = `/repos/${repo}/check-suites/${env.CHECK_SUITE_ID}`;
    const suite = await gh(path);
    if (String(suite.id) !== env.CHECK_SUITE_ID || String(suite.app?.id) !== env.GITHUB_APP_ID ||
        suite.repository?.full_name !== repo || suite.head_sha !== env.HEAD_SHA) process.exit(0);

    const groups = new Map();
    for (let page = 1; ; page++) {
      const { check_runs: runs } = await gh(`${path}/check-runs?filter=all&per_page=100&page=${page}`);
      for (const run of runs) {
        if (String(run.app?.id) !== env.GITHUB_APP_ID || run.head_sha !== suite.head_sha ||
            run.check_suite?.id !== suite.id) continue;
        let origin;
        try {
          origin = JSON.parse(run.external_id || "null");
        } catch {
          continue;
        }
        if (typeof origin?.file !== "string" || !/^\.argo\/workflows\/[^/]+\.ya?ml$/.test(origin.file)) continue;
        const { name, ref, baseRef, before, pr } = origin.event ?? {};
        if (name === "push" ? !/^refs\/heads\/.+/.test(ref) :
            name !== "pull_request" || !/^[1-9][0-9]*$/.test(pr)) continue;
        if (before && !isCommitSha(before)) continue;
        const original = { name, ref, baseRef, before, pr: pr ? String(pr) : undefined, sha: suite.head_sha };
        const key = JSON.stringify([origin.file, original]);
        if (!groups.has(key)) groups.set(key, { event: original, file: origin.file, key, runs: [] });
        groups.get(key).runs.push({ ...run, publication: origin.publication });
      }
      if (runs.length < 100) break;
    }
    retries.push(...groups.values());
  }

  let changedFiles;
  async function changed() {
    if (changedFiles) return changedFiles;
    if (event.name === "pull_request") {
      changedFiles = [];
      for (let page = 1; ; page++) {
        const files = await gh(`/repos/${repo}/pulls/${event.pr}/files?per_page=100&page=${page}`);
        changedFiles.push(...files.map((f) => f.filename));
        if (files.length < 100) break;
      }
    } else if (/^0+$/.test(event.before ?? "0")) {
      // NOTE: a new branch has no previous commit to compare with, so every path filter matches.
      changedFiles = null;
    } else {
      changedFiles = (await gh(`/repos/${repo}/compare/${event.before}...${event.sha}`)).files.map((f) => f.filename);
    }
    return changedFiles;
  }

  async function readFiles() {
    if (env.FILES_OVERRIDE) return [{ path: ".argo/workflows/override.yaml", text: env.FILES_OVERRIDE }];
    const listing = await request(`/repos/${repo}/contents/.argo/workflows?ref=${event.sha}`, { token, raw: true });
    if (listing.status === 404) return [];
    if (!listing.ok) throw new Error(`list .argo/workflows: ${listing.status}`);
    const files = [];
    for (const entry of await listing.json()) {
      if (entry.type !== "file" || !/\.ya?ml$/.test(entry.name)) continue;
      if (onlyFile && entry.path !== onlyFile) continue;
      const sourcePath = entry.path.split("/").map(encodeURIComponent).join("/");
      const blob = await gh(`/repos/${repo}/contents/${sourcePath}?ref=${event.sha}`);
      files.push({ path: entry.path, text: Buffer.from(blob.content, "base64").toString("utf8") });
    }
    return files;
  }

  const checkRun = (body) => gh(`/repos/${repo}/check-runs`, { method: "POST", body: { head_sha: event.sha, ...body } });

  function render(doc, file, name, checkRuns, build, origin, deferred = Boolean(build), skipped) {
    const appEnv = ["app_id", "installation_id", "private_key"].map((key) => ({
      name: { app_id: "GITHUB_APP_ID", installation_id: "GITHUB_INSTALLATION_ID", private_key: "GITHUB_APP_PRIVATE_KEY" }[key],
      valueFrom: { secretKeyRef: { name: "github-app", key } },
    }));
    const githubEnv = [
      { name: "GITHUB_REPOSITORY", value: repo },
      { name: "GITHUB_SHA", value: event.sha },
      { name: "GITHUB_REF", value: event.name === "pull_request" ? `refs/pull/${event.pr}/head` : event.ref ?? "" },
      { name: "GITHUB_EVENT_NAME", value: event.name },
      { name: "PR_NUMBER", value: event.pr ?? "" },
    ];
    // NOTE: report pods read job pod logs through the Kubernetes API, so only they mount a token.
    const reportStep = (args) => ({
      serviceAccountName: env.REPORT_SERVICE_ACCOUNT,
      automountServiceAccountToken: true,
      container: {
        image: env.NODE_IMAGE,
        command: ["node", "/scripts/report.mjs", ...args],
        env: [
          ...appEnv,
          { name: "GITHUB_REPOSITORY", value: repo },
          { name: "GITHUB_SHA", value: event.sha },
          { name: "DETAILS_URL", value: `${env.ARGO_URL}/workflows/${env.NAMESPACE}/${name}` },
          { name: "IMAGE_RESULT_JOB", value: build?.job ?? "" },
          { name: "IMAGE_REFERENCE", value: build ? `${build.repository}:${build.tag}` : "" },
          { name: "DEFERRED_CHECKS", value: deferred ? "true" : "" },
          { name: "CHECK_RUNS", value: deferred ? "" : JSON.stringify(checkRuns) },
          { name: "JOB_RETRY_LIMIT", value: String(jobRetryLimit) },
          { name: "SKIPPED_JOBS", value: skipped ? JSON.stringify({ [skipped]: DEPLOY_SKIP_REASON }) : "" },
          { name: "WORKFLOW_NAME", value: "{{workflow.name}}" },
          { name: "NAMESPACE", value: env.NAMESPACE },
          { name: "NODE_EXTRA_CA_CERTS", value: "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt" },
        ],
        volumeMounts: [{ name: "scripts", mountPath: "/scripts" }],
        resources: { requests: { cpu: "10m", memory: "64Mi" }, limits: { memory: "128Mi" } },
      },
    });
    const jobs = Object.entries(doc.jobs);
    let registration = "register-checks";
    while (Object.hasOwn(doc.jobs, registration)) registration += "-x";
    const registerChecks = () => {
      const template = reportStep(["register"]);
      template.container.env = template.container.env.filter(({ name }) => name !== "CHECK_RUNS");
      template.container.env.push({
        name: "CHECK_REGISTRATION",
        value: JSON.stringify({
          jobs: jobs.map(([job]) => job),
          title: doc.name,
          origin,
          details_url: `${env.ARGO_URL}/workflows/${env.NAMESPACE}/${name}`,
        }),
      });
      return {
        ...template,
        name: "register-checks",
        outputs: { parameters: [{ name: "check-runs", globalName: "check-runs", valueFrom: { path: "/tmp/check-runs", default: "{}" } }] },
      };
    };
    const jobInput = (spec) => ({
      command: spec.steps
        .map((_, i) => 'printf "\\n==> %s\\n" "$CICD_STEP_' + i + '_NAME" && sh -euc "$CICD_STEP_' + i + '_RUN"')
        .join(" && "),
      env: [
        ...githubEnv,
        ...Object.entries(spec.env ?? {}).map(([name, value]) => ({ name, value })),
        ...spec.steps.flatMap((step, i) => [
          { name: "CICD_STEP_" + i + "_NAME", value: step.name ?? step.run.split("\n")[0] },
          { name: "CICD_STEP_" + i + "_RUN", value: step.run },
        ]),
      ],
      resources: {
        requests: { cpu: spec.resources?.cpu ?? "100m", memory: spec.resources?.memory ?? "256Mi" },
        limits: { memory: spec.resources?.memory ?? "256Mi" },
      },
    });
    const dockerStep = (job, input) => ({
      serviceAccountName: env.DOCKER_COORDINATOR_ACCOUNT,
      automountServiceAccountToken: true,
      container: {
        image: env.NODE_IMAGE,
        command: ["node", "/scripts/docker-job.mjs"],
        env: [
          ...appEnv,
          ...githubEnv,
          { name: "WORKFLOW_NAME", value: "{{workflow.name}}" },
          { name: "JOB_NAME", value: job },
          { name: "JOB_SPEC", value: JSON.stringify(input) },
          { name: "DOCKER_NAMESPACE", value: env.DOCKER_NAMESPACE },
          { name: "DOCKER_CLI_IMAGE", value: env.DOCKER_CLI_IMAGE },
          { name: "DOCKER_DAEMON_IMAGE", value: env.DOCKER_DAEMON_IMAGE },
          { name: "NODE_EXTRA_CA_CERTS", value: "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt" },
        ],
        volumeMounts: [{ name: "scripts", mountPath: "/scripts" }],
        resources: { requests: { cpu: "10m", memory: "64Mi" }, limits: { memory: "128Mi" } },
      },
    });
    const buildStep = () => ({
      serviceAccountName: env.BUILD_COORDINATOR_ACCOUNT,
      automountServiceAccountToken: true,
      container: {
        image: JSON.parse(env.BUILD_CONFIG).image,
        // NOTE: the devShell image has no /tmp, which build-job.mjs and git use. Its Node.js exists only in a Nix store
        // path whose hash differs per CPU architecture, and this step runs on whichever architecture the workflow selects.
        command: ["sh", "-ec", 'mkdir -p -m 1777 /tmp && for node in /nix/store/*-nodejs-22.22.0/bin/node; do exec "$node" /scripts/build-job.mjs; done'],
        env: [
          { name: "PATH", value: JSON.parse(env.BUILD_CONFIG).path },
          ...appEnv,
          { name: "BUILD_REQUEST", value: JSON.stringify(build) },
          { name: "BUILD_CONFIG", value: env.BUILD_CONFIG },
          { name: "WORKFLOW_NAME", value: "{{workflow.name}}" },
        ],
        volumeMounts: [{ name: "scripts", mountPath: "/scripts" }],
        resources: { requests: { cpu: "100m", memory: "256Mi" }, limits: { memory: "512Mi" } },
      },
    });
    return {
      apiVersion: "argoproj.io/v1alpha1",
      kind: "Workflow",
      metadata: {
        name,
        namespace: env.NAMESPACE,
        labels: { "cicd.homelab/repo": repo.replace("/", "."), "cicd.homelab/sha": event.sha, "cicd.homelab/event": event.name },
        annotations: { "cicd.homelab/file": file, ...(build ? { "cicd.homelab/publication": build.id } : {}) },
      },
      spec: {
        entrypoint: "main",
        onExit: "finish",
        serviceAccountName: env.JOB_SERVICE_ACCOUNT,
        automountServiceAccountToken: false,
        executor: { serviceAccountName: env.EXECUTOR_SERVICE_ACCOUNT },
        activeDeadlineSeconds: 3600,
        ttlStrategy: { secondsAfterCompletion: 7 * 24 * 3600 },
        podMetadata: { annotations: { "linkerd.io/inject": "disabled", "karpenter.sh/do-not-disrupt": "true" } },
        podSpecPatch: env.EXECUTOR_POD_SPEC_PATCH,
        nodeSelector: { "kubernetes.io/arch": "arm64" },
        tolerations: ["spot", "arm64", "burstable"].map((key) => ({ key, operator: "Exists", effect: "NoSchedule" })),
        volumes: [
          { name: "workspace", emptyDir: {} },
          { name: "scripts", configMap: { name: env.SCRIPTS_CONFIG_MAP } },
        ],
        templates: [
          {
            name: "main",
            dag: {
              tasks: [
                ...(deferred ? [{ name: registration, template: "register-checks" }] : []),
                ...jobs.map(([job, spec]) => ({
                name: job,
                template: `job-${job}`,
                ...(job === skipped ? { when: "false" } : {}),
                ...(deferred || spec.needs?.length ? {
                  depends: [...(deferred ? [registration] : []), ...(spec.needs ?? [])].map((n) => `${n}.Succeeded`).join(" && "),
                } : {}),
                hooks: {
                  running: { expression: `tasks["${job}"].status == "Running"`, template: `report-${job}-running` },
                },
              })),
              ],
            },
          },
          ...(deferred ? [registerChecks()] : []),
          ...jobs.flatMap(([job, spec]) => {
            const input = spec.build ? null : jobInput(spec);
            return [{
              name: `job-${job}`,
              ...(job !== skipped && !spec.docker ? { retryStrategy: { limit: jobRetryLimit, retryPolicy: "OnError" } } : {}),
              // NOTE: a skipped deploy job never runs, but Argo still needs a template for its DAG task.
              ...(job === skipped ? { container: { image: env.NODE_IMAGE, command: ["true"] } } : spec.build ? buildStep() : spec.docker ? dockerStep(job, input) : {
                metadata: { labels: { "cicd.homelab/isolated-job": "true" } },
                nodeSelector: { "kubernetes.io/arch": "amd64", "karpenter.sh/nodepool": "kata-cicd" },
                tolerations: [{ key: "workflow", operator: "Equal", value: "true", effect: "NoSchedule" }],
                podSpecPatch: JSON.stringify({ runtimeClassName: "kata" }),
                initContainers: [
                  {
                    name: "checkout",
                    image: env.NODE_IMAGE,
                    command: ["node", "/scripts/checkout.mjs"],
                    env: [...appEnv, ...githubEnv],
                    volumeMounts: [
                      { name: "workspace", mountPath: "/workspace" },
                      { name: "scripts", mountPath: "/scripts" },
                    ],
                    resources: { requests: { cpu: "50m", memory: "128Mi" }, limits: { memory: "256Mi" } },
                  },
                ],
                container: {
                  image: spec.image,
                  command: ["sh", "-c"],
                  args: [input.command],
                  workingDir: "/workspace",
                  env: input.env,
                  volumeMounts: [{ name: "workspace", mountPath: "/workspace" }],
                  resources: input.resources,
                },
              }),
            },
            { name: `report-${job}-running`, ...reportStep(["running", job]) }];
          }),
          { name: "finish", ...reportStep(["finish", "{{workflow.status}}"]) },
        ],
      },
    };
  }

  async function workflowRequest(name, workflow) {
    const kubeToken = readFileSync("/var/run/secrets/kubernetes.io/serviceaccount/token", "utf8").trim();
    return fetch(
      `https://kubernetes.default.svc/apis/argoproj.io/v1alpha1/namespaces/${env.NAMESPACE}/workflows${name ? "/" + name : ""}`,
      {
        method: workflow ? "POST" : "GET",
        headers: { Authorization: `Bearer ${kubeToken}`, "Content-Type": "application/json" },
        body: workflow ? JSON.stringify(workflow) : undefined,
      },
    );
  }

  async function dispatch(retryGroup) {
    if (event.name === "push" && !isCommitSha(event.sha)) throw new Error("Push events require a full commit SHA");
    const files = await readFiles();
    console.log(`${event.name} ${repo}@${event.sha}: ${files.length} workflow file(s)`);
    const invalid = [];
    const matched = [];
    const config = JSON.parse(env.BUILD_CONFIG || "null");
    for (const { path, text } of files) {
      let doc;
      try {
        doc = parse(text);
      } catch (error) {
        invalid.push(`${path}: ${error.message}`);
        continue;
      }
      const errors = validateWorkflow(doc);
      if (errors.length) {
        invalid.push(...errors.map((e) => `${path}: ${e}`));
        continue;
      }
      if (!onlyFile && !(await matchesWorkflow(doc, event, changed))) {
        console.log(`${path}: no match`);
        continue;
      }
      let build;
      let skipped;
      if (createsImage(doc) && !isDeployEvent(event)) {
        skipped = Object.keys(doc.jobs).find((job) => doc.jobs[job].build);
      } else if (createsImage(doc)) {
        if (env.FILES_OVERRIDE || !config) {
          invalid.push(`${path}: image publication is unavailable for this dispatch`);
          continue;
        }
        if (rerun || suiteRetry) {
          if ((suiteRetry && env.SENDER_TYPE !== "User") || (!suiteRetry && (!JSON.parse(rerun.external_id || "{}").publication || rerun.status !== "completed" ||
              !["failure", "cancelled", "timed_out"].includes(rerun.conclusion))) ||
              !/^[a-zA-Z0-9-]+$/.test(env.SENDER)) continue;
          let permission;
          try {
            const response = await request(`/repos/${repo}/collaborators/${env.SENDER}/permission`, { token, raw: true });
            if (!response.ok) throw new Error(`HTTP ${response.status}`);
            ({ permission } = await response.json());
            if (!["admin", "write", "read", "none"].includes(permission)) throw new Error("unexpected permission response");
          } catch (error) {
            throw new Error(`Rerun permission lookup failed for ${repo}: ${error.message}`);
          }
          if (!["admin", "write"].includes(permission)) continue;
        }
        const [job, spec] = Object.entries(doc.jobs).find(([, value]) => value.build);
        try {
          build = createBuildRequest({ repo, event, file: path, job, build: spec.build, projects: config.projects, accountId: config.account });
        } catch (error) {
          invalid.push(`${path}: ${error.message}`);
          continue;
        }
        if (suiteRetry && !retryGroup.runs.some((run) => run.publication === build?.id &&
            run.status === "completed" && ["success", "failure", "cancelled", "timed_out"].includes(run.conclusion))) continue;
        if (!build || (rerun && JSON.parse(rerun.external_id).publication !== build.id)) continue;
      }
      matched.push({ doc, path, build, skipped });
    }

    for (const { doc, path, build, skipped } of matched) {
      if (build && matched.filter((entry) => entry.build?.id === build.id).length > 1) {
        invalid.push(`${path}: multiple workflows target the same immutable image tag`);
        continue;
      }
      const attempt = suiteRetry ? JSON.stringify([env.DELIVERY.toLowerCase(), retryGroup.key]) : rerun?.id;
      const retry = attempt ? createHash("sha256").update(String(attempt)).digest("hex").slice(0, 12) : "";
      const deferred = Boolean(build) || suiteRetry;
      // NOTE: manual runs and files_override carry no delivery ID, so they stay random and always run.
      const delivered = !build && !suiteRetry && Boolean(env.DELIVERY);
      const suffix = delivered
        ? createHash("sha256").update(env.DELIVERY.toLowerCase() + path).digest("hex").slice(0, 12)
        : retry && suiteRetry ? retry : randomBytes(3).toString("hex");
      const name = build ? build.id + (retry ? "-" + retry : "") : `${doc.name}-${event.sha.slice(0, 7)}-${suffix}`;
      if (deferred || delivered) {
        const existing = await workflowRequest(name);
        if (existing.ok) {
          console.log(`${path}: already dispatched as ${name}`);
          continue;
        }
        if (existing.status !== 404) throw new Error(`Workflow lookup failed: HTTP ${existing.status}`);
      }
      const checkRuns = {};
      const origin = JSON.stringify({ file: path, publication: build?.id, event: { name: event.name, ref: event.ref, baseRef: event.baseRef, before: event.before, pr: event.pr } });
      const detailsUrl = `${env.ARGO_URL}/workflows/${env.NAMESPACE}/${name}`;
      for (const job of deferred ? [] : Object.keys(doc.jobs)) {
        const run = await checkRun({
          name: `${doc.name} / ${job}`,
          status: "queued",
          external_id: origin,
          details_url: detailsUrl,
          output: queuedOutput(job, detailsUrl),
        });
        checkRuns[job] = run.id;
      }
      try {
        const response = await workflowRequest(null, render(doc, path, name, checkRuns, build, origin, deferred, skipped));
        if (response.status === 409 && (deferred || delivered)) {
          console.log(`${path}: already dispatched as ${name}`);
          continue;
        }
        if (!response.ok) throw new Error(`Submit ${name}: HTTP ${response.status}`);
      } catch (error) {
        for (const id of Object.values(checkRuns)) {
          await gh(`/repos/${repo}/check-runs/${id}`, {
            method: "PATCH",
            body: { status: "completed", conclusion: "failure", output: checkOutput("Submit failed", detailsUrl, String(error.message).slice(0, 1000).split(/\r?\n/).map(line => "    " + line).join("\n"), undefined, "failure") },
          });
        }
        throw error;
      }
      console.log(`${path}: submitted ${name} with ${Object.keys(doc.jobs).length} job(s)`);
    }
    if (invalid.length) {
      await checkRun({
        name: "argo / config",
        status: "completed",
        conclusion: "failure",
        output: { title: "❌ Invalid workflow file", summary: invalid.map((e) => `- ${e}`).join("\n").slice(0, 60000) },
      });
      console.log(`Invalid workflow files:\n${invalid.join("\n")}`);
    }
  }

  if (suiteRetry) {
    for (const group of retries) {
      event = group.event;
      onlyFile = group.file;
      await dispatch(group);
    }
  } else {
    await dispatch();
  }
} catch (error) {
  console.error(error);
  // NOTE: only the last attempt posts the check, so retries leave at most one failure check per SHA and event.
  const last = !env.DISPATCH_ATTEMPT || Number(env.DISPATCH_ATTEMPT) >= Number(env.DISPATCH_RETRY_LIMIT);
  if (last && isCommitSha(env.HEAD_SHA)) {
    const detail = String(error.message).replaceAll(token, "***").slice(0, 1000);
    await gh(`/repos/${repo}/check-runs`, {
      method: "POST",
      body: {
        head_sha: env.HEAD_SHA,
        name: "argo / dispatch",
        status: "completed",
        conclusion: "failure",
        output: { title: "❌ Dispatch failed", summary: detail.split(/\r?\n/).map((line) => "    " + line).join("\n") },
      },
    }).catch((postError) => console.error(`Posting the dispatch failure check failed: ${postError.message}`));
  }
  process.exit(1);
}
