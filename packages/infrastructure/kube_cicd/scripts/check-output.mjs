export function checkOutput(title, detailsUrl, message, text, conclusion) {
  const link = detailsUrl ? `[View it on Argo](<${detailsUrl}>)\n\n` : "";
  const icon = conclusion === "success" ? "✅ " : conclusion === "failure" ? "❌ " : "";
  return { title: icon + title, summary: link + message, ...(text ? { text } : {}) };
}

export function queuedOutput(job, detailsUrl) {
  return checkOutput(`${job} queued`, detailsUrl, "Waiting to start.");
}
