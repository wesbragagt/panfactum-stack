import { checkOutput, queuedOutput } from "./check-output.mjs";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { repoToken, request } from "./github.mjs";
import { parse } from "./yaml.mjs";
import { CHANGED_PLAN, DISPATCH_TAGS, changedPlans, findTemplateTags, isCommitSha, matchesWorkflow, validateWorkflow } from "./workflow-contract.mjs";

const env = process.env;
const repo = env.REPO;
// NOTE: exit code 64 tells the template (checks.tf) not to retry; a run without a valid delivery would otherwise create a second set of Workflows.
const retryable = /^[0-9a-f-]{36}$/i.test(env.DELIVERY ?? "");
const failExit = retryable ? 1 : 64;
const token = await repoToken(repo, { contents: "read", checks: "write", pull_requests: "read" }).catch((error) => {
  console.error(error);
  process.exit(failExit);
});
const jobRetryLimit = 1;
// NOTE: the Sensor encodes refs because Argo evaluates "{{" in Workflow arguments before this script runs.
const decodeBase64 = (value) => Buffer.from(value ?? "", "base64").toString("utf8");
const gh = (path, options = {}) => request(path, { token, ...options });
// NOTE: tf-plan-<key> clones the module's repo_url, so plan jobs are valid only in workflow files of that repository.
const prPlans = JSON.parse(env.PR_PLANS || "{}");
const planDeploys = prPlans.repository?.toLowerCase() === repo?.toLowerCase() ? prPlans.deploys ?? {} : {};
const planKeys = Object.keys(planDeploys);

try {
  if (env.DELIVERY && !retryable) throw new Error("The delivery ID is not a UUID");
  let event = {
    name: env.EVENT,
    ref: decodeBase64(env.REF_B64),
    baseRef: decodeBase64(env.BASE_REF_B64),
    sha: env.HEAD_SHA,
    before: env.BEFORE_SHA,
    pr: env.PR_NUMBER,
  };
  const suiteRetry = event.name === "check_suite";
  let onlyFile;
  const retries = [];
  if (event.name === "check_run") {
    // NOTE: a re-run restarts the whole workflow file that created the check run, with its original event.
    const run = await gh(`/repos/${repo}/check-runs/${env.CHECK_RUN_ID}`);
    if (String(run.app?.id) !== env.GITHUB_APP_ID) {
      console.log("Check run belongs to another GitHub App; ignoring");
      process.exit(0);
    }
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
        if (!groups.has(key)) groups.set(key, { event: original, file: origin.file, key });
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

  const yamlFiles = new Map();
  async function readYaml(path) {
    if (!yamlFiles.has(path)) {
      const sourcePath = path.split("/").map(encodeURIComponent).join("/");
      const response = await request(`/repos/${repo}/contents/${sourcePath}?ref=${event.sha}`, { token, raw: true });
      if (!response.ok && response.status !== 404) throw new Error(`read ${path}: ${response.status}`);
      let vars = null;
      if (response.ok) {
        // NOTE: panfactum.hcl wraps yamldecode in try(), so an unreadable or non-mapping file contributes no vars.
        try {
          vars = parse(Buffer.from((await response.json()).content ?? "", "base64").toString("utf8"));
        } catch {}
        vars = vars !== null && typeof vars === "object" && !Array.isArray(vars) ? vars : {};
      }
      yamlFiles.set(path, vars);
    }
    return yamlFiles.get(path);
  }

  const checkRun = (body) => gh(`/repos/${repo}/check-runs`, { method: "POST", body: { head_sha: event.sha, ...body } });

  function render(doc, file, name, checkRuns, origin, deferred) {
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
          { name: "DEFERRED_CHECKS", value: deferred ? "true" : "" },
          { name: "CHECK_RUNS", value: deferred ? "" : JSON.stringify(checkRuns) },
          { name: "JOB_RETRY_LIMIT", value: String(jobRetryLimit) },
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
    return {
      apiVersion: "argoproj.io/v1alpha1",
      kind: "Workflow",
      metadata: {
        name,
        namespace: env.NAMESPACE,
        labels: jobLabels(file),
        annotations: { "cicd.homelab/file": file },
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
            const input = jobInput(spec);
            return [{
              name: `job-${job}`,
              ...(!spec.docker ? { retryStrategy: { limit: jobRetryLimit, retryPolicy: "OnError" } } : {}),
              ...(spec.docker ? dockerStep(job, input) : {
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

  function jobLabels(file) {
    return {
      "cicd.homelab/repo": repo.replace("/", "."),
      "cicd.homelab/sha": event.sha,
      "cicd.homelab/event": event.name,
      "cicd.homelab/file-hash": createHash("sha256").update(file).digest("hex").slice(0, 32),
      ...(event.name === "pull_request" && /^[1-9][0-9]*$/.test(event.pr ?? "") ? { "cicd.homelab/pr": event.pr } : {}),
    };
  }

  async function workflowRequest(path, { method = "GET", body, contentType = "application/json" } = {}) {
    const kubeToken = readFileSync("/var/run/secrets/kubernetes.io/serviceaccount/token", "utf8").trim();
    return fetch(`https://kubernetes.default.svc/apis/argoproj.io/v1alpha1/namespaces/${env.NAMESPACE}/workflows${path}`, {
      method,
      headers: { Authorization: `Bearer ${kubeToken}`, "Content-Type": contentType },
      body: body ? JSON.stringify(body) : undefined,
    });
  }

  const pulls = new Map();
  const pullRequest = async (pr) => {
    if (!pulls.has(pr)) pulls.set(pr, await gh(`/repos/${repo}/pulls/${pr}`));
    return pulls.get(pr);
  };

  // NOTE: the plan Workflow is only a WorkflowTemplate reference, the one shape the workflow-identities policy admits from cicd-dispatch.
  // It carries no pr or file-hash label, so stopSuperseded never selects it; the dispatch-updates policy would deny that Stop.
  async function submitPlans(plans, path, suffix, origin, named) {
    const selected = new Map();
    for (const [job, plan] of plans) {
      if (event.name !== "pull_request") {
        console.log(`${path}: ${job} plans only pull requests`);
        continue;
      }
      const keys = plan !== CHANGED_PLAN ? [[plan, false]] :
        await changedPlans({ deploys: planDeploys, files: await changed(), stackPath: prPlans.stack_path, readYaml });
      if (!keys.length) console.log(`${path}: ${job} affects no deploy with pr_plan`);
      for (const [key, localSource] of keys) selected.set(key, { job, localSource: localSource || Boolean(selected.get(key)?.localSource) });
    }
    for (const [key, { job, localSource }] of selected) {
      const check = `terraform / ${key}`;
      const author = (await pullRequest(event.pr)).author_association;
      if (author !== "OWNER") {
        await checkRun({
          name: check, status: "completed", conclusion: "skipped", external_id: origin,
          output: { title: `${key} skipped`, summary: `Terraform plans run only for pull requests authored by the repository owner, not ${author}.` },
        });
        console.log(`${path}: ${job} skipped for author ${author}`);
        continue;
      }
      const name = `tf-plan-${key}-${event.sha.slice(0, 7)}-${suffix}`;
      if (named) {
        const existing = await workflowRequest(`/${name}`);
        if (existing.ok) {
          console.log(`${path}: ${job} already dispatched as ${name}`);
          continue;
        }
        if (existing.status !== 404) throw new Error(`Workflow lookup failed: HTTP ${existing.status}`);
      }
      const detailsUrl = `${env.ARGO_URL}/workflows/${env.NAMESPACE}/${name}`;
      const run = await checkRun({ name: check, status: "queued", external_id: origin, details_url: detailsUrl, output: queuedOutput(key, detailsUrl) });
      const { "cicd.homelab/pr": _pr, "cicd.homelab/file-hash": _fileHash, ...labels } = jobLabels(path);
      const workflow = {
        apiVersion: "argoproj.io/v1alpha1",
        kind: "Workflow",
        metadata: { name, namespace: env.NAMESPACE, labels, annotations: { "cicd.homelab/file": path } },
        spec: {
          workflowTemplateRef: { name: `tf-plan-${key}` },
          arguments: { parameters: [
            { name: "git_sha", value: event.sha }, { name: "check_run_id", value: String(run.id) }, { name: "local_source", value: String(localSource) },
          ] },
        },
      };
      try {
        const [tagged] = findTemplateTags(workflow, "workflow");
        if (tagged) throw new Error(`${tagged} contains "{{", which Argo would evaluate in the workflow controller`);
        const response = await workflowRequest("", { method: "POST", body: workflow });
        if (!(response.ok || (response.status === 409 && named))) throw new Error(`Submit ${name}: HTTP ${response.status}`);
        console.log(`${path}: ${response.ok ? "submitted" : "already dispatched as"} ${name}`);
      } catch (error) {
        await gh(`/repos/${repo}/check-runs/${run.id}`, {
          method: "PATCH",
          body: { status: "completed", conclusion: "failure", output: checkOutput("Submit failed", detailsUrl, String(error.message).slice(0, 1000).split(/\r?\n/).map(line => "    " + line).join("\n"), undefined, "failure") },
        });
        throw error;
      }
    }
  }

  let prHead;
  // NOTE: only the event for the current PR head stops runs, so a late older delivery cannot stop the newer run.
  async function stopSuperseded(file) {
    if (env.EVENT !== "pull_request" || env.ACTION !== "synchronize") return;
    prHead ??= (await gh(`/repos/${repo}/pulls/${event.pr}`)).head?.sha;
    if (prHead !== event.sha) {
      console.log(`${file}: ${event.sha} is no longer the head of PR ${event.pr}; stopping nothing`);
      return;
    }
    const labels = jobLabels(file);
    const selector = ["cicd.homelab/repo", "cicd.homelab/pr", "cicd.homelab/file-hash"].map((key) => `${key}=${labels[key]}`)
      .concat(`cicd.homelab/sha!=${event.sha}`, "workflows.argoproj.io/completed!=true").join(",");
    const listing = await workflowRequest(`?labelSelector=${encodeURIComponent(selector)}`);
    if (!listing.ok) throw new Error(`Workflow list failed: HTTP ${listing.status}`);
    for (const { metadata, spec } of (await listing.json()).items) {
      if (spec?.shutdown) continue;
      const stop = await workflowRequest(`/${metadata.name}`, { method: "PATCH", body: { spec: { shutdown: "Stop" } }, contentType: "application/merge-patch+json" });
      if (!stop.ok && stop.status !== 404) throw new Error(`Stop ${metadata.name}: HTTP ${stop.status}`);
      console.log(`${file}: stopped superseded ${metadata.name}`);
    }
  }

  async function dispatch(retryGroup) {
    if (event.name === "push" && !isCommitSha(event.sha)) throw new Error("Push events require a full commit SHA");
    const files = await readFiles();
    console.log(`${event.name} ${repo}@${event.sha}: ${files.length} workflow file(s)`);
    const invalid = [];
    const matched = [];
    for (const { path, text } of files) {
      let doc;
      try {
        doc = parse(text);
      } catch (error) {
        invalid.push(`${path}: ${error.message}`);
        continue;
      }
      const errors = validateWorkflow(doc, planKeys);
      if (errors.length) {
        invalid.push(...errors.map((e) => `${path}: ${e}`));
        continue;
      }
      if (!onlyFile && !(await matchesWorkflow(doc, event, changed))) {
        console.log(`${path}: no match`);
        continue;
      }
      const isPlan = ([, job]) => Object.hasOwn(job, "plan");
      matched.push({
        doc: { ...doc, jobs: Object.fromEntries(Object.entries(doc.jobs).filter((entry) => !isPlan(entry))) },
        plans: Object.entries(doc.jobs).filter(isPlan).map(([job, { plan }]) => [job, plan]),
        path,
      });
    }

    for (const { doc, plans, path } of matched) {
      const deferred = suiteRetry;
      // NOTE: manual runs and files_override carry no delivery ID, so they stay random and always run.
      const delivered = !suiteRetry && Boolean(env.DELIVERY);
      const suffix = suiteRetry
        ? createHash("sha256").update(JSON.stringify([env.DELIVERY.toLowerCase(), retryGroup.key])).digest("hex").slice(0, 12)
        : delivered ? createHash("sha256").update(env.DELIVERY.toLowerCase() + path).digest("hex").slice(0, 12) : randomBytes(3).toString("hex");
      const origin = JSON.stringify({ file: path, event: { name: event.name, ref: event.ref, baseRef: event.baseRef, before: event.before, pr: event.pr } });
      await submitPlans(plans, path, suffix, origin, deferred || delivered);
      if (!Object.keys(doc.jobs).length) {
        await stopSuperseded(path);
        continue;
      }
      const name = `${doc.name}-${event.sha.slice(0, 7)}-${suffix}`;
      if (deferred || delivered) {
        const existing = await workflowRequest(`/${name}`);
        if (existing.ok) {
          console.log(`${path}: already dispatched as ${name}`);
          await stopSuperseded(path);
          continue;
        }
        if (existing.status !== 404) throw new Error(`Workflow lookup failed: HTTP ${existing.status}`);
      }
      const checkRuns = {};
      const detailsUrl = `${env.ARGO_URL}/workflows/${env.NAMESPACE}/${name}`;
      let raced = false;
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
        const workflow = render(doc, path, name, checkRuns, origin, deferred);
        const [tagged] = findTemplateTags(workflow, "workflow", DISPATCH_TAGS);
        if (tagged) throw new Error(`${tagged} contains "{{", which Argo would evaluate in the workflow controller`);
        const response = await workflowRequest("", { method: "POST", body: workflow });
        raced = response.status === 409 && (deferred || delivered);
        if (!raced && !response.ok) throw new Error(`Submit ${name}: HTTP ${response.status}`);
      } catch (error) {
        for (const id of Object.values(checkRuns)) {
          await gh(`/repos/${repo}/check-runs/${id}`, {
            method: "PATCH",
            body: { status: "completed", conclusion: "failure", output: checkOutput("Submit failed", detailsUrl, String(error.message).slice(0, 1000).split(/\r?\n/).map(line => "    " + line).join("\n"), undefined, "failure") },
          });
        }
        throw error;
      }
      console.log(raced ? `${path}: already dispatched as ${name}` : `${path}: submitted ${name} with ${Object.keys(doc.jobs).length} job(s)`);
      await stopSuperseded(path);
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
  const last = !retryable || !env.DISPATCH_ATTEMPT || Number(env.DISPATCH_ATTEMPT) >= Number(env.DISPATCH_RETRY_LIMIT);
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
  process.exit(failExit);
}
