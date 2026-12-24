---
name: cloud-run-swarm
description: Delegate coding tasks, issues, and background jobs to autonomous AI agent workers running in Google Cloud Run. Monitor live logs, check swarm status, and manage executions.
---

# Google Cloud Run AI Worker Swarm Skill

This skill allows any local AI agent (Claude Code, OpenCode, Cursor, Cline, Roo Code, etc.) to offload and delegate development tasks to autonomous AI worker containers running on Google Cloud Run.

---

## ⚡ Quick Reference

- **Dispatcher Base URL:** `https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app`
- **Dashboard PIN / Key:** `monkey2026`
- **Web Dashboard:** `https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/?key=monkey2026`
- **Target GCP Region:** `europe-west3`
- **Cloud Run Job Name:** `ai-lab-dev-agent`

---

## 🚀 1. How to Trigger a Worker for an Issue

### Method A: Via Dispatcher REST API (Instant & Direct)
Use this command to launch a Cloud Run container for any repository and issue:

```bash
curl -fsS -X POST "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/launch?key=monkey2026" \
  -H "Content-Type: application/json" \
  -d '{
    "repo": "<owner>/<repo>",
    "issue": <issue_number>,
    "interactive": false,
    "model": "freellmapi/auto"
  }'
```

*(Note: `model` is optional. Defaults to the automated fallback chain `"freellmapi/auto,opencode/big-pickle"`. You can explicitly specify `"opencode/big-pickle"` to bypass external LLM rate limits).*

*Example:*
```bash
curl -fsS -X POST "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/launch?key=monkey2026" \
  -H "Content-Type: application/json" \
  -d '{"repo": "SeboKnt/tripcompass", "issue": 20, "interactive": false, "model": "opencode/big-pickle"}'
```

### Method B: Via GitHub CLI (Automatic Webhook)
Any new issue created with the label `ai:task` (or on repos with auto-dispatch) automatically starts a Cloud Run container:

```bash
gh issue create --repo <owner>/<repo> \
  --title "[Task] <Concise Title>" \
  --body "<Specific requirements, DoD, and acceptance criteria>" \
  --label "ai:task"
```

To trigger an existing issue:
```bash
gh issue edit <issue_number> --repo <owner>/<repo> --add-label "ai:task"
```

---

## 💻 2. How to Launch an Ad-Hoc Interactive Shell
If you want to start a disposable Cloud Run container with an interactive shell and terminal bridge (no issue needed):

```bash
curl -fsS -X POST "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/launch?key=monkey2026" \
  -H "Content-Type: application/json" \
  -d '{
    "repo": "<owner>/<repo>",
    "interactive": true
  }'
```

---

## 📊 3. How to Check Swarm Status & Running Workers

To see all currently active workers, completed jobs, and recent executions:

```bash
curl -fsS "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/status?key=monkey2026"
```

**JSON Response format:**
```json
{
  "status": "ok",
  "counts": {
    "running": 3,
    "succeeded": 15,
    "failed": 2,
    "total": 20
  },
  "running": [
    {
      "name": "ai-lab-dev-agent-xyz12",
      "repo": "SeboKnt/tripcompass",
      "issue": "20",
      "status": "RUNNING",
      "duration_seconds": 184
    }
  ]
}
```

---

## 📜 4. How to Inspect Live Logs of a Worker

To fetch recent Cloud Logging entries from any running or completed worker:

```bash
curl -fsS "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/logs/<execution_name>?key=monkey2026"
```

*Example:*
```bash
curl -fsS "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/logs/ai-lab-dev-agent-xyz12?key=monkey2026"
```

---

## 🛑 5. How to Cancel / Abort a Worker

If a worker is misbehaving or needs to be terminated immediately:

```bash
curl -fsS -X POST "https://ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app/api/cancel/<execution_name>?key=monkey2026"
```

---

## 🛠️ 6. GCloud Fallback (If REST API is Unreachable)

If you have `gcloud` authenticated locally, you can start a job directly:

```bash
gcloud run jobs execute ai-lab-dev-agent \
  --region europe-west3 \
  --project project-ecf5ff03-f941-4f63-a23 \
  --update-env-vars GITHUB_REPO="<owner>/<repo>",ISSUE_NUMBER="<issue_number>"
```

List executions:
```bash
gcloud run jobs executions list --job ai-lab-dev-agent --region europe-west3
```

---

## 💡 Best Practices for Delegating Agents

1. **Self-Contained Tasks:** When creating tasks for Cloud Run workers, specify exact file paths and acceptance criteria (`npm test` / `pytest`).
2. **One Feature per Worker:** Slicing tasks into independent files avoids git merge conflicts when multiple Cloud Run workers run in parallel.
3. **Check Status Before Exiting:** Local agents can poll `GET /api/status` until `"running": []` to verify that their delegated cloud tasks have completed.
