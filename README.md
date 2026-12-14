# caasHarness — Autonomous AI Agent Swarm

Container as a Service (CaaS) infrastructure for autonomous software engineering agents. Agents live in disposable Google Cloud Run containers and GitHub Actions runners, communicating entirely through GitHub issues and pull requests.

```
GitHub Issue (ai:task / ai-cloud-run)
        │
        ├─► GitHub Actions (Event Dispatch / Optional Runner)
        │
        ▼
Cloud Run Dispatcher & Webhook
        │
        ▼
Cloud Run Job (OpenCode Agent Container)
        │
        ├─ Mints ephemeral token via GitHub App (gcloud-ai-swarm)
        ├─ Clones target repository on branch `ai/issue-<number>`
        ├─ Analyzes conversation, runs tests, implements code
        ├─ Opens Pull Request against `main`, verifies, and squash-merges
        └─ Closes issue with summary (or decomposes epic into sub-tasks)
```

---

## ⚡ Quick Start: Using Agents on Any Repository

### 1. New Projects
Create a repository from the official template in 1 click:
👉 **[SeboKnt/agent-template](https://github.com/SeboKnt/agent-template)** ➔ Click **"Use this template"**

### 2. Enable the AI Agent
1. Go to **[GitHub Installed Apps](https://github.com/settings/installations)**.
2. Click **Configure** next to `gcloud-ai-swarm`.
3. Add your repository to the list and click **Save**.

### 3. Open an Issue
- Label **`ai:task`** or **`ai-cloud-run`**: Starts an autonomous worker on Google Cloud Run.
- Large issues / Epics are automatically decomposed into parallel sub-tasks by the Lead Architect agent.

---

## 🐝 Mission Control Web Dashboard

Access the real-time swarm dashboard:
👉 **`https://ai-lab-dev-dispatcher-309392925177.europe-west3.run.app/?key=monkey2026`**
*(Protected by Session PIN authentication)*

Features:
- **Live Running Workers**: View active container executions, duration counters, and direct GitHub links.
- **Live Log Streamer**: Slide-out drawer with real-time streaming logs from Cloud Logging.
- **Interactive Web Terminal**: Jump into a running container shell right inside your browser tab (Xterm.js).
- **Emergency Abort**: Cancel any misbehaving worker with one click.
- **Manual Launch**: Trigger any repository and issue directly from the UI without GitHub issues.

---

## 📖 Documentation

- [GitHub App Webhook & Migration Guide](docs/WEBHOOK_AND_MIGRATION.md) — What to do when moving projects, changing regions, or updating URLs.
- [Identity-Aware Proxy (IAP) Setup](docs/IAP_SETUP.md) — Google IAP configuration and OAuth credentials.

---

## 📁 Repository Structure

```
.github/workflows/
  ai-agent.yml                 Default issue workflow for this repository
  build-image.yml              Automated container builds to GHCR (0€ cost)

services/
  agent/                       OpenCode agent container
    Dockerfile                 Debian-based container with Node, Python, OpenCode, tmate
    entrypoint.sh              Universal execution runner & GitHub App token minter
    opencode.json              OpenCode model & tool permission configuration
    AGENTS.md                  Agent operating rules & architecture modes
  dispatcher/                  Cloud Run Dispatcher & Mission Control Dashboard
    main.py                    FastAPI app: /api/status, /api/logs, /webhook, /
    Dockerfile                 Python 3.12 slim container
    requirements.txt           FastAPI, uvicorn, Google Cloud SDKs

terraform/                     Infrastructure as Code (Cloud Run, IAM, Secrets, Storage)
```
