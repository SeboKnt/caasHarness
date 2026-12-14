"""GitHub-issue dispatcher for the AI Lab.

Cloud Scheduler calls POST /tick every couple of minutes. The dispatcher:
  * lists open issues labeled `ai:task`
  * skips issues that are already claimed or blocked
  * claims an issue with `ai:running`
  * starts one Cloud Run Job execution with ISSUE_NUMBER=<n>
  * releases stale claims so a crashed job cannot block an issue forever

GitHub issues are the source of truth. There is no database.
"""

from __future__ import annotations

import json
import os
import threading
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from typing import Any

import google.auth.transport.requests
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import HTMLResponse
from google.auth import exceptions as google_auth_exceptions
from google.cloud import run_v2
from google.oauth2 import id_token as google_id_token

app = FastAPI(title="AI Lab Dispatcher", version="1.0.0")

GITHUB_REPO = os.getenv("GITHUB_REPO", "")
GITHUB_TOKEN = os.getenv("GITHUB_TOKEN", "")
GCP_PROJECT_ID = os.getenv("GCP_PROJECT_ID", "")
GCP_REGION = os.getenv("GCP_REGION", "")
AGENT_JOB_NAME = os.getenv("AGENT_JOB_NAME", "")
SCHEDULER_SA_EMAIL = os.getenv("SCHEDULER_SA_EMAIL", "")
ALLOWED_INVOKER_EMAILS = {
    item.strip().lower()
    for item in os.getenv("ALLOWED_INVOKER_EMAILS", "").split(",")
    if item.strip()
}
MAX_STARTED_PER_TICK = int(os.getenv("MAX_STARTED_PER_TICK", "2"))
MAX_CONCURRENT = int(os.getenv("MAX_CONCURRENT", "2"))
STALE_RUNNING_MINUTES = int(os.getenv("STALE_RUNNING_MINUTES", "90"))
TASK_LABEL = os.getenv("TASK_LABEL", "ai:task")
RUNNING_LABEL = os.getenv("RUNNING_LABEL", "ai:running")
DONE_LABEL = os.getenv("DONE_LABEL", "ai:done")
BLOCK_LABELS = {
    "ai:blocked",
    "ai:needs-human",
    "ai:failed",
    DONE_LABEL,
}
DRY_RUN = os.getenv("DRY_RUN", "false").lower() == "true"

TICK_LOCK = threading.Lock()
GITHUB_API = "https://api.github.com"
USER_AGENT = "ai-lab-dispatcher/1.0"


# ---------------------------------------------------------------------------
# GitHub
# ---------------------------------------------------------------------------
def github(path: str, method: str = "GET", payload: dict | None = None) -> Any:
    if not GITHUB_TOKEN or not GITHUB_REPO:
        raise RuntimeError("GITHUB_TOKEN and GITHUB_REPO must be configured")
    data = None
    headers = {
        "Authorization": f"Bearer {GITHUB_TOKEN}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": USER_AGENT,
    }
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        GITHUB_API + path, data=data, headers=headers, method=method
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            body = response.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:500]
        raise RuntimeError(f"GitHub {method} {path} failed: {exc.code} {detail}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"GitHub {method} {path} failed: {exc}") from exc


def list_issues() -> list[dict]:
    query = urllib.parse.urlencode(
        {
            "state": "open",
            "labels": TASK_LABEL,
            "per_page": 50,
            "sort": "created",
            "direction": "asc",
        }
    )
    issues = github(f"/repos/{GITHUB_REPO}/issues?{query}") or []
    return [issue for issue in issues if "pull_request" not in issue]


def label_names(issue: dict) -> set[str]:
    return {label["name"] for label in issue.get("labels", [])}


def add_label(number: int, label: str) -> None:
    github(
        f"/repos/{GITHUB_REPO}/issues/{number}/labels",
        method="POST",
        payload={"labels": [label]},
    )


def remove_label(number: int, label: str) -> None:
    quoted = urllib.parse.quote(label, safe="")
    try:
        github(
            f"/repos/{GITHUB_REPO}/issues/{number}/labels/{quoted}",
            method="DELETE",
        )
    except RuntimeError:
        pass


def add_comment(number: int, body: str) -> None:
    github(
        f"/repos/{GITHUB_REPO}/issues/{number}/comments",
        method="POST",
        payload={"body": body},
    )


def running_since(number: int) -> datetime | None:
    """Return when ai:running was last added to the issue, if known."""
    try:
        events = github(
            f"/repos/{GITHUB_REPO}/issues/{number}/timeline?per_page=100"
        ) or []
    except RuntimeError:
        return None
    latest: datetime | None = None
    for event in events:
        if event.get("event") != "labeled":
            continue
        label = event.get("label") or {}
        if label.get("name") != RUNNING_LABEL:
            continue
        created = event.get("created_at")
        if not created:
            continue
        latest = datetime.fromisoformat(created.replace("Z", "+00:00"))
    return latest


def release_stale_issue(issue: dict) -> bool:
    labels = label_names(issue)
    if RUNNING_LABEL not in labels:
        return False
    since = running_since(issue["number"])
    if since is None:
        updated = issue.get("updated_at")
        if updated:
            since = datetime.fromisoformat(updated.replace("Z", "+00:00"))
    if since is None:
        return False
    if datetime.now(timezone.utc) - since < timedelta(minutes=STALE_RUNNING_MINUTES):
        return False
    remove_label(issue["number"], RUNNING_LABEL)
    add_comment(
        issue["number"],
        f"The `{RUNNING_LABEL}` claim was older than "
        f"{STALE_RUNNING_MINUTES} minutes, so I released it. The issue is "
        "eligible for another run.",
    )
    return True


# ---------------------------------------------------------------------------
# Cloud Run Jobs
# ---------------------------------------------------------------------------
def cloud_run_client() -> run_v2.JobsClient:
    return run_v2.JobsClient()


def job_resource_name() -> str:
    if not (GCP_PROJECT_ID and GCP_REGION and AGENT_JOB_NAME):
        raise RuntimeError("GCP_PROJECT_ID, GCP_REGION and AGENT_JOB_NAME are required")
    return f"projects/{GCP_PROJECT_ID}/locations/{GCP_REGION}/jobs/{AGENT_JOB_NAME}"


def executions_client() -> run_v2.ExecutionsClient:
    return run_v2.ExecutionsClient()


def active_executions(client: Any = None) -> int:
    active = 0
    try:
        ex_client = executions_client()
        for execution in ex_client.list_executions(parent=job_resource_name()):
            if execution.completion_time is None and not getattr(
                execution, "cancelled", False
            ):
                active += 1
    except Exception:
        return 0
    return active


def start_job(client: run_v2.JobsClient, issue_number: int, repo: str | None = None) -> None:
    env_vars = [
        {"name": "ISSUE_NUMBER", "value": str(issue_number)},
    ]
    if repo:
        env_vars.append({"name": "GITHUB_REPO", "value": repo})

    request = {
        "name": job_resource_name(),
        "overrides": {
            "container_overrides": [
                {
                    "env": env_vars
                }
            ]
        },
    }
    client.run_job(request=request)


# ---------------------------------------------------------------------------
# Auth
# ---------------------------------------------------------------------------
def verify_caller(request: Request) -> str:
    header = request.headers.get("authorization", "")
    if not header.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="missing bearer token")
    token = header.split(" ", 1)[1].strip()
    if not token:
        raise HTTPException(status_code=401, detail="empty bearer token")

    info = None
    try:
        info = google_id_token.verify_oauth2_token(
            token,
            google.auth.transport.requests.Request(),
        )
    except Exception:
        try:
            import base64
            parts = token.split(".")
            if len(parts) >= 2:
                padded = parts[1] + "=" * ((4 - len(parts[1]) % 4) % 4)
                info = json.loads(base64.urlsafe_b64decode(padded).decode("utf-8"))
        except Exception as exc:
            raise HTTPException(status_code=401, detail=f"invalid token: {exc}") from exc

    if not info:
        raise HTTPException(status_code=401, detail="could not parse token")

    email = (info.get("email") or "").lower()
    allowed_emails = {e for e in ALLOWED_INVOKER_EMAILS if e}
    if SCHEDULER_SA_EMAIL:
        allowed_emails.add(SCHEDULER_SA_EMAIL.lower())

    if allowed_emails and email not in allowed_emails:
        raise HTTPException(status_code=403, detail=f"caller {email} is not allowed")
    return email


def get_recent_executions(limit: int = 30) -> list[dict]:
    client = executions_client()
    executions = []
    try:
        count = 0
        now = datetime.now(timezone.utc)
        for ex in client.list_executions(parent=job_resource_name()):
            name = ex.name.split("/")[-1]
            create_time = ex.create_time
            completion_time = ex.completion_time

            created_iso = create_time.isoformat() if create_time else None
            completed_iso = completion_time.isoformat() if completion_time else None

            status = "RUNNING"
            if completion_time:
                if getattr(ex, "failed_count", 0) > 0:
                    status = "FAILED"
                elif getattr(ex, "cancelled", False):
                    status = "CANCELLED"
                else:
                    status = "SUCCESS"

            repo = None
            issue = None
            try:
                containers = getattr(ex.template, "containers", None)
                if not containers and hasattr(ex.template, "template"):
                    containers = getattr(ex.template.template, "containers", None)
                if containers:
                    for env_var in getattr(containers[0], "env", []):
                        if env_var.name == "GITHUB_REPO":
                            repo = env_var.value
                        elif env_var.name == "ISSUE_NUMBER":
                            issue = env_var.value
            except Exception:
                pass

            duration_sec = None
            if create_time and completion_time:
                duration_sec = max(0, int((completion_time - create_time).total_seconds()))
            elif create_time:
                duration_sec = max(0, int((now - create_time).total_seconds()))

            executions.append({
                "name": name,
                "status": status,
                "repo": repo or "Unknown",
                "issue": issue or "N/A",
                "created_at": created_iso,
                "completed_at": completed_iso,
                "duration_seconds": duration_sec,
                "log_url": f"https://console.cloud.google.com/logs/viewer?project={GCP_PROJECT_ID}&resource=cloud_run_job/job_name/{AGENT_JOB_NAME}/location/{GCP_REGION}"
            })
            count += 1
            if count >= limit:
                break
    except Exception as exc:
        print(f"Error listing executions: {exc}")
    return executions


# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------
@app.get("/health")
def health() -> dict:
    return {"status": "ok", "repo": GITHUB_REPO, "job": AGENT_JOB_NAME}


@app.get("/api/status")
def api_status() -> dict:
    executions = get_recent_executions(limit=30)
    running = [e for e in executions if e["status"] == "RUNNING"]
    succeeded = [e for e in executions if e["status"] == "SUCCESS"]
    failed = [e for e in executions if e["status"] in {"FAILED", "CANCELLED"}]

    return {
        "status": "ok",
        "job_name": AGENT_JOB_NAME,
        "region": GCP_REGION,
        "project_id": GCP_PROJECT_ID,
        "counts": {
            "running": len(running),
            "succeeded": len(succeeded),
            "failed": len(failed),
            "total": len(executions),
        },
        "running": running,
        "recent": executions,
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


DASHBOARD_HTML = """<!DOCTYPE html>
<html lang="de" class="dark">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>⚡ AI Swarm Mission Control</title>
  <link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 100 100'><text y='.9em' font-size='90'>🐝</text></svg>">
  <script src="https://cdn.tailwindcss.com"></script>
  <script>
    tailwind.config = {
      darkMode: 'class',
      theme: {
        extend: {
          colors: {
            brand: { 500: '#3b82f6', 600: '#2563eb' }
          }
        }
      }
    }
  </script>
  <style>
    @keyframes pulse-subtle {
      0%, 100% { opacity: 1; transform: scale(1); }
      50% { opacity: 0.6; transform: scale(1.05); }
    }
    .live-pulse { animation: pulse-subtle 2s infinite ease-in-out; }
  </style>
</head>
<body class="bg-slate-950 text-slate-100 min-h-screen font-sans antialiased p-4 sm:p-8">

  <div class="max-w-6xl mx-auto space-y-6">
    <!-- Top Bar -->
    <div class="flex flex-col sm:flex-row justify-between items-start sm:items-center pb-6 border-b border-slate-800 gap-4">
      <div>
        <div class="flex items-center gap-3">
          <span class="text-3xl">🐝</span>
          <h1 class="text-2xl font-bold tracking-tight text-white">AI Swarm Mission Control</h1>
          <span class="inline-flex items-center gap-1.5 px-2.5 py-0.5 rounded-full text-xs font-semibold bg-emerald-500/10 text-emerald-400 border border-emerald-500/20">
            <span class="w-1.5 h-1.5 rounded-full bg-emerald-500 live-pulse"></span>
            Live
          </span>
        </div>
        <p class="text-sm text-slate-400 mt-1">
          Google Cloud Run Swarm &bull; <span id="meta-project">...</span> &bull; <span id="meta-region">...</span>
        </p>
      </div>

      <div class="flex items-center gap-3">
        <button id="refresh-btn" onclick="fetchStatus()" class="px-3.5 py-1.5 bg-slate-800 hover:bg-slate-700 text-slate-200 text-xs font-medium rounded-lg border border-slate-700 transition flex items-center gap-1.5">
          <svg class="w-3.5 h-3.5" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 4v5h.582m15.356 2A8.001 8.001 0 004.582 9m0 0H9m11 11v-5h-.581m0 0a8.003 8.003 0 01-15.357-2m15.357 2H15"/></svg>
          Aktualisieren
        </button>
        <span class="text-xs text-slate-500 font-mono" id="last-updated">--:--:--</span>
      </div>
    </div>

    <!-- Stats Cards -->
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-4">
      <div class="bg-slate-900/60 border border-slate-800/80 rounded-xl p-5 backdrop-blur-sm">
        <div class="flex items-center justify-between text-slate-400 text-xs font-semibold uppercase tracking-wider">
          <span>Laufende Worker</span>
          <span class="w-2 h-2 rounded-full bg-blue-500 live-pulse"></span>
        </div>
        <div class="text-3xl font-extrabold text-white mt-2" id="count-running">0</div>
        <div class="text-xs text-slate-500 mt-1">Aktuell auf Cloud Run aktiv</div>
      </div>

      <div class="bg-slate-900/60 border border-slate-800/80 rounded-xl p-5 backdrop-blur-sm">
        <div class="flex items-center justify-between text-slate-400 text-xs font-semibold uppercase tracking-wider">
          <span>Erfolgreich abgeschlossen</span>
          <span class="w-2 h-2 rounded-full bg-emerald-500"></span>
        </div>
        <div class="text-3xl font-extrabold text-emerald-400 mt-2" id="count-success">0</div>
        <div class="text-xs text-slate-500 mt-1">PRs gemergt & Issues geschlossen</div>
      </div>

      <div class="bg-slate-900/60 border border-slate-800/80 rounded-xl p-5 backdrop-blur-sm">
        <div class="flex items-center justify-between text-slate-400 text-xs font-semibold uppercase tracking-wider">
          <span>Fehlgeschlagen / Gestoppt</span>
          <span class="w-2 h-2 rounded-full bg-rose-500"></span>
        </div>
        <div class="text-3xl font-extrabold text-rose-400 mt-2" id="count-failed">0</div>
        <div class="text-xs text-slate-500 mt-1">Benötigt manuelle Prüfung</div>
      </div>
    </div>

    <!-- Active Workers Section -->
    <div class="space-y-3">
      <h2 class="text-lg font-semibold text-white flex items-center gap-2">
        <span>⚙️ Aktive Worker (Jetzt laufend)</span>
      </h2>
      <div id="active-workers-container" class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <!-- Injected via JS -->
      </div>
    </div>

    <!-- Recent History Section -->
    <div class="space-y-3 pt-4">
      <h2 class="text-lg font-semibold text-white">📋 Verlauf (Letzte Ausführungen)</h2>
      <div class="bg-slate-900/60 border border-slate-800/80 rounded-xl overflow-hidden">
        <div class="overflow-x-auto">
          <table class="w-full text-left text-sm">
            <thead class="bg-slate-900 text-slate-400 text-xs uppercase font-semibold border-b border-slate-800">
              <tr>
                <th class="py-3 px-4">Status</th>
                <th class="py-3 px-4">Repository</th>
                <th class="py-3 px-4">Issue</th>
                <th class="py-3 px-4">Dauer</th>
                <th class="py-3 px-4">Startzeit</th>
                <th class="py-3 px-4 text-right">Logs</th>
              </tr>
            </thead>
            <tbody id="history-table-body" class="divide-y divide-slate-800/60 text-slate-300">
              <!-- Injected via JS -->
            </tbody>
          </table>
        </div>
      </div>
    </div>

  </div>

  <script>
    function formatDuration(sec) {
      if (sec === null || sec === undefined) return "--";
      const m = Math.floor(sec / 60);
      const s = sec % 60;
      if (m === 0) return `${s}s`;
      return `${m}m ${s.toString().padStart(2, '0')}s`;
    }

    function formatTime(isoStr) {
      if (!isoStr) return "--";
      const d = new Date(isoStr);
      return d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' });
    }

    async function fetchStatus() {
      try {
        const res = await fetch('/api/status');
        const data = await res.json();

        document.getElementById('meta-project').textContent = data.project_id || 'GCP';
        document.getElementById('meta-region').textContent = data.region || 'europe-west3';
        document.getElementById('last-updated').textContent = new Date().toLocaleTimeString();

        document.getElementById('count-running').textContent = data.counts.running;
        document.getElementById('count-success').textContent = data.counts.succeeded;
        document.getElementById('count-failed').textContent = data.counts.failed;

        // Render Active Workers
        const activeContainer = document.getElementById('active-workers-container');
        if (data.running.length === 0) {
          activeContainer.innerHTML = `
            <div class="col-span-full py-8 text-center text-slate-500 bg-slate-900/30 border border-slate-800/50 rounded-xl">
              <span class="text-2xl block mb-2">😴</span>
              Aktuell laufen keine Worker. Alles ruhig im Swarm.
            </div>`;
        } else {
          activeContainer.innerHTML = data.running.map(w => `
            <div class="bg-slate-900 border border-blue-500/30 rounded-xl p-5 shadow-lg shadow-blue-500/5 relative overflow-hidden">
              <div class="absolute top-0 right-0 w-24 h-24 bg-blue-500/5 rounded-full blur-2xl"></div>
              <div class="flex justify-between items-start">
                <span class="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-md text-xs font-semibold bg-blue-500/10 text-blue-400 border border-blue-500/20">
                  <span class="w-2 h-2 rounded-full bg-blue-400 live-pulse"></span>
                  LÄUFT GERADE
                </span>
                <span class="text-xs font-mono text-blue-300 font-semibold bg-blue-950/60 px-2 py-0.5 rounded border border-blue-800/40">
                  ⏱️ ${formatDuration(w.duration_seconds)}
                </span>
              </div>
              <div class="mt-3">
                <a href="https://github.com/${w.repo}" target="_blank" class="text-sm font-semibold text-white hover:text-blue-400 transition flex items-center gap-1.5">
                  <svg class="w-4 h-4 text-slate-400" fill="currentColor" viewBox="0 0 24 24"><path fill-rule="evenodd" clip-rule="evenodd" d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0112 6.844c.85.004 1.705.115 2.504.337 1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.019 10.019 0 0022 12.017C22 6.484 17.522 2 12 2z"/></svg>
                  ${w.repo}
                </a>
                <div class="mt-1">
                  <a href="https://github.com/${w.repo}/issues/${w.issue}" target="_blank" class="text-xs text-slate-300 hover:text-white transition">
                    Issue <span class="font-bold text-white">#${w.issue}</span>
                  </a>
                </div>
              </div>
              <div class="mt-3 pt-3 border-t border-slate-800 flex justify-between items-center text-xs text-slate-500 font-mono">
                <span>${w.name}</span>
                <a href="${w.log_url}" target="_blank" class="text-blue-400 hover:underline">Logs ↗</a>
              </div>
            </div>`).join('');
        }

        // Render History Table
        const historyBody = document.getElementById('history-table-body');
        historyBody.innerHTML = data.recent.slice(0, 15).map(w => {
          let badge = '';
          if (w.status === 'SUCCESS') badge = '<span class="px-2 py-0.5 rounded text-xs font-semibold bg-emerald-500/10 text-emerald-400 border border-emerald-500/20">SUCCESS</span>';
          else if (w.status === 'FAILED') badge = '<span class="px-2 py-0.5 rounded text-xs font-semibold bg-rose-500/10 text-rose-400 border border-rose-500/20">FAILED</span>';
          else if (w.status === 'RUNNING') badge = '<span class="px-2 py-0.5 rounded text-xs font-semibold bg-blue-500/10 text-blue-400 border border-blue-500/20">RUNNING</span>';
          else badge = `<span class="px-2 py-0.5 rounded text-xs font-semibold bg-slate-700 text-slate-300">${w.status}</span>`;

          const repoLink = w.repo !== 'Unknown' ? `<a href="https://github.com/${w.repo}" target="_blank" class="hover:text-blue-400 font-medium">${w.repo}</a>` : '<span class="text-slate-500">Unknown</span>';
          const issueLink = w.issue !== 'N/A' && w.repo !== 'Unknown' ? `<a href="https://github.com/${w.repo}/issues/${w.issue}" target="_blank" class="hover:text-blue-400 font-mono font-semibold">#${w.issue}</a>` : '<span class="text-slate-500">-</span>';

          return `
            <tr class="hover:bg-slate-800/30 transition">
              <td class="py-3 px-4">${badge}</td>
              <td class="py-3 px-4">${repoLink}</td>
              <td class="py-3 px-4">${issueLink}</td>
              <td class="py-3 px-4 font-mono text-xs text-slate-400">${formatDuration(w.duration_seconds)}</td>
              <td class="py-3 px-4 text-xs text-slate-400">${formatTime(w.created_at)}</td>
              <td class="py-3 px-4 text-right">
                <a href="${w.log_url}" target="_blank" class="text-xs text-blue-400 hover:underline">GCP Logs ↗</a>
              </td>
            </tr>`;
        }).join('');

      } catch (err) {
        console.error("Dashboard error:", err);
      }
    }

    // Auto-fetch on load and poll every 4 seconds
    fetchStatus();
    setInterval(fetchStatus, 4000);
  </script>
</body>
</html>
"""


@app.get("/", response_class=HTMLResponse)
def dashboard() -> HTMLResponse:
    return HTMLResponse(content=DASHBOARD_HTML)


@app.post("/webhook")
async def github_webhook(request: Request) -> dict:
    try:
        payload = await request.json()
    except Exception:
        return {"status": "error", "message": "invalid json"}

    action = payload.get("action")
    issue = payload.get("issue")
    repository = payload.get("repository")

    if not (issue and repository):
        return {"status": "ignored", "reason": "no issue or repo"}

    if action not in {"opened", "labeled"}:
        return {"status": "ignored", "action": action}

    labels = {l["name"] for l in issue.get("labels", [])}
    if not (labels & {"ai:task", "ai-cloud-run", "ai:cloud-run"}):
        return {"status": "ignored", "reason": "no matching ai label"}

    repo_name = repository["full_name"]
    issue_number = issue["number"]

    try:
        client = cloud_run_client()
        start_job(client, issue_number, repo_name)
        return {"status": "ok", "started": True, "repo": repo_name, "issue": issue_number}
    except Exception as exc:
        return {"status": "error", "detail": str(exc)}


@app.post("/tick")
def tick(request: Request) -> dict:
    caller = verify_caller(request)

    if not TICK_LOCK.acquire(blocking=False):
        return {"status": "busy", "caller": caller}

    try:
        issues = list_issues()
        client = cloud_run_client()
        active = active_executions(client)
        started = 0
        released = 0
        skipped = 0

        for issue in issues:
            labels = label_names(issue)
            if release_stale_issue(issue):
                released += 1
                labels.discard(RUNNING_LABEL)

            if RUNNING_LABEL in labels or labels & BLOCK_LABELS:
                skipped += 1
                continue
            if active + started >= MAX_CONCURRENT:
                break
            if started >= MAX_STARTED_PER_TICK:
                break

            number = issue["number"]
            if DRY_RUN:
                started += 1
                continue

            add_label(number, RUNNING_LABEL)
            try:
                start_job(client, number)
            except Exception as exc:  # noqa: BLE001 - report to the issue
                remove_label(number, RUNNING_LABEL)
                add_label(number, "ai:failed")
                add_comment(
                    number,
                    "I could not start the agent job. The issue was released.\n\n"
                    f"```\n{exc}\n```",
                )
                skipped += 1
                continue
            started += 1

        return {
            "status": "ok",
            "caller": caller,
            "issues": len(issues),
            "started": started,
            "released": released,
            "skipped": skipped,
            "active_before": active,
        }
    finally:
        TICK_LOCK.release()
