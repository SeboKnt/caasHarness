"""GitHub-issue dispatcher and Mission Control Dashboard for the AI Lab."""

from __future__ import annotations

import json
import os
import threading
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from datetime import datetime, timedelta, timezone
from typing import Any

import httpx
from fastapi import FastAPI, HTTPException, Request, Response, WebSocket, WebSocketDisconnect
from fastapi.responses import HTMLResponse, JSONResponse
from google.auth import exceptions as google_auth_exceptions
from google.auth.transport import requests as google_auth_requests
from google.cloud import logging_v2
from google.cloud import run_v2
from google.oauth2 import id_token as google_id_token

app = FastAPI(title="AI Lab Mission Control", version="2.0.0")

DASHBOARD_PIN = os.getenv("DASHBOARD_PIN", "monkey2026")
GOOGLE_CLIENT_ID = os.getenv(
    "GOOGLE_CLIENT_ID",
    "309392925177-mqn08n6algrkbk2pl59pc36c5clliq3n.apps.googleusercontent.com",
)
FREELMAPI_HOST = os.getenv(
    "FREELMAPI_HOST", "ai-lab-dev-freellmapi-3dcg2g2qwq-ey.a.run.app"
)
ALLOWED_USER_EMAILS = {
    item.strip().lower()
    for item in os.getenv("ALLOWED_INVOKER_EMAILS", "sebastian.alxr@gmail.com").split(",")
    if item.strip()
}
ALLOWED_USER_EMAILS.add("sebastian.alxr@gmail.com")

GITHUB_REPO = os.getenv("GITHUB_REPO", "")
GITHUB_TOKEN = os.getenv("GITHUB_TOKEN", "")
GCP_PROJECT_ID = os.getenv("GCP_PROJECT_ID", "project-ecf5ff03-f941-4f63-a23")
GCP_REGION = os.getenv("GCP_REGION", "europe-west3")
AGENT_JOB_NAME = os.getenv("AGENT_JOB_NAME", "ai-lab-dev-agent")
SCHEDULER_SA_EMAIL = os.getenv("SCHEDULER_SA_EMAIL", "")
ALLOWED_INVOKER_EMAILS = {
    item.strip().lower()
    for item in os.getenv("ALLOWED_INVOKER_EMAILS", "").split(",")
    if item.strip()
}
MAX_STARTED_PER_TICK = int(os.getenv("MAX_STARTED_PER_TICK", "2"))
MAX_CONCURRENT = int(os.getenv("MAX_CONCURRENT", "5"))
STALE_RUNNING_MINUTES = int(os.getenv("STALE_RUNNING_MINUTES", "90"))
TASK_LABEL = os.getenv("TASK_LABEL", "ai:task")
RUNNING_LABEL = os.getenv("RUNNING_LABEL", "ai:running")
DONE_LABEL = os.getenv("DONE_LABEL", "ai:done")
AUTO_DISPATCH_ALL_ISSUES = os.getenv("AUTO_DISPATCH_ALL_ISSUES", "false").lower() == "true"
ALLOWED_TASK_LABELS = {
    TASK_LABEL,
    "ai:task",
    "ai-task",
    "ai:cloud-run",
    "ai-cloud-run",
    "ai",
    "agent",
}
BLOCK_LABELS = {
    "ai:blocked",
    "ai:needs-human",
    "ai:failed",
    DONE_LABEL,
}
DRY_RUN = os.getenv("DRY_RUN", "false").lower() == "true"

TICK_LOCK = threading.Lock()
GITHUB_API = "https://api.github.com"
USER_AGENT = "ai-lab-dispatcher/2.0"


# ---------------------------------------------------------------------------
# Cloud Run & Logging Clients
# ---------------------------------------------------------------------------
def cloud_run_client() -> run_v2.JobsClient:
    return run_v2.JobsClient()


def executions_client() -> run_v2.ExecutionsClient:
    return run_v2.ExecutionsClient()


def job_resource_name() -> str:
    return f"projects/{GCP_PROJECT_ID}/locations/{GCP_REGION}/jobs/{AGENT_JOB_NAME}"


def start_job(
    client: run_v2.JobsClient,
    issue_number: int | None = None,
    repo: str | None = None,
    debug_hold: bool = False,
    interactive: bool = False,
) -> None:
    env_vars = []
    if issue_number is not None:
        env_vars.append({"name": "ISSUE_NUMBER", "value": str(issue_number)})
    if repo:
        env_vars.append({"name": "GITHUB_REPO", "value": repo})
    elif interactive:
        # Explicitly empty GITHUB_REPO so it does not inherit the Job default
        env_vars.append({"name": "GITHUB_REPO", "value": ""})
    if debug_hold:
        env_vars.append({"name": "DEBUG_HOLD", "value": "true"})
    if interactive or issue_number is None:
        env_vars.append({"name": "INTERACTIVE", "value": "true"})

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


def cancel_execution_job(execution_name: str) -> None:
    client = executions_client()
    resource_name = f"{job_resource_name()}/executions/{execution_name}"
    client.cancel_execution(name=resource_name)


def get_execution_logs(execution_name: str, limit: int = 120) -> dict:
    try:
        logging_client = logging_v2.Client(project=GCP_PROJECT_ID)
        filter_str = (
            f'resource.type="cloud_run_job" '
            f'AND resource.labels.job_name="{AGENT_JOB_NAME}" '
            f'AND resource.labels.location="{GCP_REGION}" '
            f'AND labels."run.googleapis.com/execution_name"="{execution_name}"'
        )
        entries = logging_client.list_entries(
            filter_=filter_str,
            order_by=logging_v2.DESCENDING,
            max_results=limit,
        )
        lines = []
        terminal_web = None
        for entry in entries:
            payload = entry.payload
            text = payload if isinstance(payload, str) else json.dumps(payload)
            if "[TERMINAL_WEB]" in text:
                parts = text.split("[TERMINAL_WEB]", 1)
                terminal_web = parts[1].strip()
            ts = entry.timestamp.strftime("%H:%M:%S") if entry.timestamp else ""
            lines.append(f"[{ts}] {text}")

        lines.reverse()
        return {
            "status": "ok",
            "execution": execution_name,
            "logs": "\n".join(lines) if lines else "No logs recorded yet...",
            "terminal_web": terminal_web,
        }
    except Exception as exc:
        return {
            "status": "error",
            "execution": execution_name,
            "logs": f"Could not fetch logs: {exc}",
            "terminal_web": None,
        }


def get_recent_executions(limit: int = 25) -> list[dict]:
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
                "repo": repo or "Ad-hoc Shell",
                "issue": issue or "Shell",
                "created_at": created_iso,
                "completed_at": completed_iso,
                "duration_seconds": duration_sec,
                "log_url": f"https://console.cloud.google.com/logs/viewer?project={GCP_PROJECT_ID}&resource=cloud_run_job/job_name/{AGENT_JOB_NAME}/location/{GCP_REGION}",
            })
            count += 1
            if count >= limit:
                break
    except Exception as exc:
        print(f"Error listing executions: {exc}")
    return executions


class TerminalSession:
    def __init__(self, execution_name: str):
        self.execution_name = execution_name
        self.agent_ws: WebSocket | None = None
        self.clients: list[WebSocket] = []
        self.buffer: deque[str] = deque(maxlen=200)

TERMINAL_SESSIONS: dict[str, TerminalSession] = {}


def check_dashboard_auth(request: Request) -> bool:
    if request.query_params.get("key") == DASHBOARD_PIN:
        return True
    if request.headers.get("X-Dashboard-Key") == DASHBOARD_PIN:
        return True
    if request.cookies.get("swarm_session") == DASHBOARD_PIN:
        return True
    return False


# ---------------------------------------------------------------------------
# WebSocket Terminal Bridges
# ---------------------------------------------------------------------------
@app.websocket("/ws/agent/{execution_name}")
async def ws_agent(websocket: WebSocket, execution_name: str):
    await websocket.accept()
    if execution_name not in TERMINAL_SESSIONS:
        TERMINAL_SESSIONS[execution_name] = TerminalSession(execution_name)
    session = TERMINAL_SESSIONS[execution_name]
    session.agent_ws = websocket
    print(f"[dispatcher] Agent connected to terminal bridge: {execution_name}")
    try:
        while True:
            data = await websocket.receive_text()
            session.buffer.append(data)
            # Broadcast to any connected browser clients
            for client in list(session.clients):
                try:
                    await client.send_text(data)
                except Exception:
                    if client in session.clients:
                        session.clients.remove(client)
    except WebSocketDisconnect:
        print(f"[dispatcher] Agent disconnected: {execution_name}")
    finally:
        if session.agent_ws == websocket:
            session.agent_ws = None


@app.websocket("/ws/client/{execution_name}")
async def ws_client(websocket: WebSocket, execution_name: str):
    key = websocket.query_params.get("key")
    cookie = websocket.cookies.get("swarm_session")
    if key != DASHBOARD_PIN and cookie != DASHBOARD_PIN:
        await websocket.close(code=1008)
        return

    await websocket.accept()
    if execution_name not in TERMINAL_SESSIONS:
        TERMINAL_SESSIONS[execution_name] = TerminalSession(execution_name)
    session = TERMINAL_SESSIONS[execution_name]
    session.clients.append(websocket)
    print(f"[dispatcher] Browser client attached to terminal: {execution_name}")

    # Send recent buffer for context
    for chunk in session.buffer:
        try:
            await websocket.send_text(chunk)
        except Exception:
            break

    try:
        while True:
            msg = await websocket.receive_text()
            # Forward keystrokes to container PTY
            if session.agent_ws:
                await session.agent_ws.send_text(msg)
    except WebSocketDisconnect:
        print(f"[dispatcher] Browser client detached from terminal: {execution_name}")
    finally:
        if websocket in session.clients:
            session.clients.remove(websocket)


# ---------------------------------------------------------------------------
# API Endpoints
# ---------------------------------------------------------------------------
@app.get("/health")
def health() -> dict:
    return {"status": "ok", "repo": GITHUB_REPO, "job": AGENT_JOB_NAME}


def get_freellm_token() -> str:
    try:
        req = urllib.request.Request(
            f"http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience=https://{FREELMAPI_HOST}&format=full",
            headers={"Metadata-Flavor": "Google"},
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.read().decode().strip()
    except Exception:
        return ""


@app.post("/api/auth/google")
async def api_auth_google(request: Request) -> JSONResponse:
    try:
        data = await request.json()
        credential = data.get("credential", "")
        if not credential:
            raise HTTPException(status_code=400, detail="Missing credential")

        info = google_id_token.verify_oauth2_token(
            credential,
            google_auth_requests.Request(),
            GOOGLE_CLIENT_ID,
        )
        email = (info.get("email") or "").strip().lower()
        if email not in ALLOWED_USER_EMAILS:
            raise HTTPException(
                status_code=403, detail=f"E-Mail {email} ist nicht autorisiert."
            )

        resp = JSONResponse({"status": "ok", "email": email})
        resp.set_cookie(
            "swarm_session",
            DASHBOARD_PIN,
            max_age=86400 * 30,
            httponly=True,
            samesite="lax",
        )
        return resp
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(
            status_code=401, detail=f"Google Login fehlgeschlagen: {exc}"
        )


@app.api_route(
    "/freellm/{path:path}",
    methods=["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"],
)
async def freellm_proxy(request: Request, path: str = ""):
    if not check_dashboard_auth(request):
        return HTMLResponse(
            "<script>window.location.href='/?need_auth=1';</script>", status_code=401
        )

    token = get_freellm_token()
    target_url = f"https://{FREELMAPI_HOST}/{path}"
    if request.url.query:
        target_url += f"?{request.url.query}"

    headers = dict(request.headers)
    headers.pop("host", None)
    if token:
        headers["X-Serverless-Authorization"] = f"Bearer {token}"

    body = await request.body()
    client = httpx.AsyncClient(timeout=60.0, follow_redirects=True)
    try:
        resp = await client.request(
            method=request.method,
            url=target_url,
            headers=headers,
            content=body,
        )
        exclude = {"content-encoding", "transfer-encoding", "content-length"}
        proxy_headers = {
            k: v for k, v in resp.headers.items() if k.lower() not in exclude
        }
        return Response(
            content=resp.content,
            status_code=resp.status_code,
            headers=proxy_headers,
        )
    except Exception as exc:
        return Response(content=f"FreeLLMAPI Proxy Error: {exc}", status_code=502)
    finally:
        await client.aclose()


@app.post("/api/login")
async def api_login(request: Request) -> JSONResponse:
    try:
        data = await request.json()
        pin = str(data.get("pin", "")).strip()
    except Exception:
        pin = ""

    if pin == DASHBOARD_PIN:
        resp = JSONResponse({"status": "ok"})
        resp.set_cookie(
            "swarm_session",
            DASHBOARD_PIN,
            max_age=86400 * 30,
            httponly=True,
            samesite="lax",
        )
        return resp
    raise HTTPException(status_code=401, detail="Falscher PIN")


@app.get("/api/status")
def api_status(request: Request) -> dict:
    if not check_dashboard_auth(request):
        raise HTTPException(status_code=401, detail="Authentication required")
    executions = get_recent_executions(limit=25)
    running = [e for e in executions if e["status"] == "RUNNING"]
    succeeded = [e for e in executions if e["status"] == "SUCCESS"]
    failed = [e for e in executions if e["status"] in {"FAILED", "CANCELLED"}]

    for r in running:
        logs_data = get_execution_logs(r["name"], limit=25)
        r["terminal_web"] = logs_data.get("terminal_web")
        sess = TERMINAL_SESSIONS.get(r["name"])
        r["has_live_terminal"] = bool(sess and sess.agent_ws is not None)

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


@app.get("/api/logs/{execution_name}")
def api_logs(execution_name: str, request: Request) -> dict:
    if not check_dashboard_auth(request):
        raise HTTPException(status_code=401, detail="Authentication required")
    return get_execution_logs(execution_name)


@app.post("/api/cancel/{execution_name}")
def api_cancel(execution_name: str, request: Request) -> dict:
    if not check_dashboard_auth(request):
        raise HTTPException(status_code=401, detail="Authentication required")
    try:
        cancel_execution_job(execution_name)
        return {"status": "ok", "cancelled": execution_name}
    except Exception as exc:
        raise HTTPException(status_code=500, detail=str(exc))


@app.post("/api/launch")
async def api_launch(request: Request) -> JSONResponse:
    if not check_dashboard_auth(request):
        return JSONResponse(status_code=401, content={"status": "error", "message": "Authentication required"})
    try:
        data = await request.json()
        repo_raw = data.get("repo")
        repo = str(repo_raw).strip() if (repo_raw is not None and str(repo_raw).strip()) else None

        issue_raw = data.get("issue")
        issue_str = str(issue_raw).strip() if (issue_raw is not None and str(issue_raw).strip()) else ""

        interactive = bool(data.get("interactive", False)) or (not issue_str)
        debug_hold = bool(data.get("debug", False))

        issue_number = None
        if issue_str:
            if not issue_str.isdigit():
                return JSONResponse(status_code=400, content={"status": "error", "message": "Issue-Nummer muss eine Zahl sein"})
            issue_number = int(issue_str)

        client = cloud_run_client()
        start_job(
            client,
            issue_number=issue_number,
            repo=repo,
            debug_hold=debug_hold,
            interactive=interactive,
        )
        return JSONResponse(status_code=200, content={
            "status": "ok",
            "started": True,
            "repo": repo or "Ad-hoc Shell",
            "issue": issue_number,
            "interactive": interactive,
        })
    except Exception as exc:
        print(f"[dispatcher] api_launch error: {exc}")
        return JSONResponse(status_code=500, content={"status": "error", "message": str(exc)})


DEDUP_CACHE: dict[str, float] = {}

@app.post("/webhook")
async def github_webhook(request: Request) -> dict:
    try:
        payload = await request.json()
    except Exception as exc:
        print(f"[webhook] Invalid JSON received: {exc}", flush=True)
        return {"status": "error", "message": "invalid json"}

    action = payload.get("action")
    issue = payload.get("issue")
    repository = payload.get("repository")

    if not (issue and repository):
        print(f"[webhook] Ignored payload without issue or repo (action={action})", flush=True)
        return {"status": "ignored", "reason": "no issue or repo"}

    repo_name = repository.get("full_name", "")
    issue_number = issue.get("number")
    state = issue.get("state", "open")
    labels = {l["name"] for l in issue.get("labels", [])}

    print(
        f"[webhook] Incoming event: action={action} repo={repo_name} issue=#{issue_number} state={state} labels={labels}",
        flush=True,
    )

    if state == "closed":
        print(f"[webhook] Ignored: #{issue_number} is closed", flush=True)
        return {"status": "ignored", "reason": "issue is closed"}

    if action not in {"opened", "labeled"}:
        print(f"[webhook] Ignored unhandled action: {action}", flush=True)
        return {"status": "ignored", "action": action}

    # Do not re-trigger if already in progress or blocked/done
    if labels & {RUNNING_LABEL, DONE_LABEL, "ai:blocked", "ai:failed"}:
        print(f"[webhook] Ignored: #{issue_number} already has active/final label ({labels})", flush=True)
        return {"status": "ignored", "reason": "issue already running, blocked or done"}

    has_matching_label = bool(labels & ALLOWED_TASK_LABELS)
    if not (AUTO_DISPATCH_ALL_ISSUES or has_matching_label):
        print(
            f"[webhook] Ignored: #{issue_number} missing task label (current: {labels}, allowed: {ALLOWED_TASK_LABELS})",
            flush=True,
        )
        return {"status": "ignored", "reason": "no matching ai label"}

    import time
    dedup_key = f"{repo_name}#{issue_number}"
    now_ts = time.time()
    if now_ts - DEDUP_CACHE.get(dedup_key, 0) < 15:
        print(f"[webhook] Ignored rapid duplicate event for {dedup_key}", flush=True)
        return {"status": "ignored", "reason": "duplicate event within 15s"}
    DEDUP_CACHE[dedup_key] = now_ts

    try:
        client = cloud_run_client()
        start_job(client, issue_number, repo_name)
        print(f"[webhook] Successfully started Cloud Run Job for {repo_name}#{issue_number}", flush=True)
        return {"status": "ok", "started": True, "repo": repo_name, "issue": issue_number}
    except Exception as exc:
        print(f"[webhook] Failed to start job for {repo_name}#{issue_number}: {exc}", flush=True)
        return {"status": "error", "detail": str(exc)}


# ---------------------------------------------------------------------------
# HTML Dashboard with Live Logs & Web Terminal Jump-In
# ---------------------------------------------------------------------------
DASHBOARD_HTML = """<!DOCTYPE html>
<html lang="de" class="dark">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>⚡ AI Swarm Mission Control</title>
  <link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 100 100'><text y='.9em' font-size='90'>🐝</text></svg>">
  <script src="https://cdn.tailwindcss.com"></script>
  <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/xterm@5.3.0/css/xterm.min.css" />
  <script src="https://cdn.jsdelivr.net/npm/xterm@5.3.0/lib/xterm.min.js"></script>
  <script src="https://cdn.jsdelivr.net/npm/xterm-addon-fit@0.8.0/lib/xterm-addon-fit.min.js"></script>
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
      50% { opacity: 0.5; transform: scale(1.05); }
    }
    .live-pulse { animation: pulse-subtle 2s infinite ease-in-out; }
    .terminal-scroll::-webkit-scrollbar { width: 6px; }
    .terminal-scroll::-webkit-scrollbar-track { background: #0f172a; }
    .terminal-scroll::-webkit-scrollbar-thumb { background: #334155; border-radius: 4px; }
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
            Cloud Run Swarm
          </span>
        </div>
        <p class="text-sm text-slate-400 mt-1">
          <span id="meta-project">...</span> &bull; <span id="meta-region">...</span> &bull; Job: <span id="meta-job" class="font-mono text-slate-300">...</span>
        </p>
      </div>

      <div class="flex items-center gap-3">
        <a href="https://ai-lab-dev-freellmapi-3dcg2g2qwq-ey.a.run.app" target="_blank" class="px-3.5 py-1.5 bg-slate-800 hover:bg-slate-700 text-slate-200 text-xs font-semibold rounded-lg border border-slate-700 transition flex items-center gap-1.5 cursor-pointer">
          <span>🤖</span> FreeLLMAPI Web UI ↗
        </a>
        <button onclick="openLaunchModal()" class="px-3.5 py-1.5 bg-emerald-600 hover:bg-emerald-500 text-white text-xs font-bold rounded-lg shadow-sm shadow-emerald-500/20 transition flex items-center gap-1.5 cursor-pointer">
          <span>⚡</span> Worker Starten (Shell)
        </button>
        <button onclick="fetchStatus()" class="px-3.5 py-1.5 bg-slate-800 hover:bg-slate-700 text-slate-200 text-xs font-medium rounded-lg border border-slate-700 transition flex items-center gap-1.5 cursor-pointer">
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
        <div class="text-xs text-slate-500 mt-1">Aktuell aktiv auf Cloud Run</div>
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
        <div class="text-xs text-slate-500 mt-1">Abgebrochen oder Fehler</div>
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
      <div class="bg-slate-900/60 border border-slate-800/80 rounded-xl overflow-hidden shadow-sm">
        <div class="overflow-x-auto">
          <table class="w-full text-left text-sm">
            <thead class="bg-slate-900 text-slate-400 text-xs uppercase font-semibold border-b border-slate-800">
              <tr>
                <th class="py-3 px-4">Status</th>
                <th class="py-3 px-4">Repository</th>
                <th class="py-3 px-4">Issue</th>
                <th class="py-3 px-4">Dauer</th>
                <th class="py-3 px-4">Startzeit</th>
                <th class="py-3 px-4 text-right">Aktionen</th>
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

  <!-- Live Log / Terminal Slide-over Drawer -->
  <div id="log-drawer" class="fixed inset-0 z-50 hidden">
    <div class="absolute inset-0 bg-black/60 backdrop-blur-sm" onclick="closeDrawer()"></div>
    <div class="absolute inset-y-0 right-0 max-w-full flex pl-4 sm:pl-10">
      <div id="drawer-panel" class="w-screen max-w-[95vw] bg-slate-900 border-l border-slate-800 flex flex-col shadow-2xl relative z-10 transition-all duration-300">
        <!-- Drawer Header -->
        <div class="p-5 border-b border-slate-800 flex justify-between items-center bg-slate-900/80">
          <div>
            <div class="flex items-center gap-2">
              <span class="text-xl">🐝</span>
              <h3 class="text-base font-semibold text-white" id="drawer-title">Execution Details</h3>
            </div>
            <p class="text-xs font-mono text-slate-400 mt-0.5" id="drawer-subtitle">...</p>
          </div>
          <div class="flex items-center gap-2">
            <div class="flex items-center gap-1 bg-slate-950 p-1 rounded-lg border border-slate-800">
              <button id="tab-logs-btn" onclick="switchDrawerTab('logs')" class="px-3 py-1 rounded text-xs font-semibold bg-slate-800 text-white transition cursor-pointer">📜 Logs</button>
              <button id="tab-term-btn" onclick="switchDrawerTab('term')" class="px-3 py-1 rounded text-xs font-semibold text-slate-400 hover:text-white transition flex items-center gap-1 cursor-pointer">
                <span>🖥️</span> Live Shell
                <span id="tab-term-badge" class="w-2 h-2 rounded-full bg-emerald-500 hidden live-pulse"></span>
              </button>
            </div>
            <button onclick="toggleDrawerExpand()" title="Vollbild umschalten" class="p-1.5 text-slate-400 hover:text-white rounded-lg hover:bg-slate-800 transition cursor-pointer">
              <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 8V4m0 0h4M4 4l5 5m11-1V4m0 0h-4m4 0l-5 5M4 16v4m0 0h4m-4 0l5-5m11 5l-5-5m5 5v-4m0 4h-4"/></svg>
            </button>
            <button onclick="closeDrawer()" title="Schließen" class="p-1.5 text-slate-400 hover:text-white rounded-lg hover:bg-slate-800 transition cursor-pointer">
              <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12"/></svg>
            </button>
          </div>
        </div>

        <!-- Tab 1: Terminal Log Viewer -->
        <div class="flex-1 p-4 bg-slate-950 overflow-y-auto terminal-scroll font-mono text-xs text-slate-300 leading-relaxed space-y-1" id="drawer-logs">
          Lade Logs...
        </div>

        <!-- Tab 2: Interactive Xterm Shell -->
        <div class="flex-1 p-2 bg-slate-950 overflow-hidden hidden flex flex-col" id="drawer-terminal">
          <!-- Xterm mounts here -->
        </div>

        <!-- Drawer Footer -->
        <div class="p-3 border-t border-slate-800 bg-slate-900 flex justify-between items-center text-xs text-slate-400">
          <span class="flex items-center gap-2">
            <span class="w-2 h-2 rounded-full bg-blue-500 live-pulse"></span>
            Auto-Refresh aktiv (alle 2s)
          </span>
          <div class="flex items-center gap-2">
            <button id="drawer-cancel-btn" onclick="cancelCurrentExecution()" class="hidden px-2.5 py-1 bg-rose-500/20 hover:bg-rose-500/30 text-rose-400 border border-rose-500/30 rounded font-semibold transition cursor-pointer">
              ⏹️ Worker Abbrechen
            </button>
            <a id="drawer-gcp-link" href="#" target="_blank" class="text-blue-400 hover:underline">GCP Logs ↗</a>
          </div>
        </div>
      </div>
    </div>
  </div>

  <!-- Launch Modal -->
  <div id="launch-modal" class="fixed inset-0 z-50 hidden items-center justify-center p-4">
    <div class="absolute inset-0 bg-black/60 backdrop-blur-sm" onclick="closeLaunchModal()"></div>
    <div class="relative bg-slate-900 border border-slate-800 rounded-xl max-w-md w-full p-6 shadow-2xl space-y-4">
      <div class="flex items-center justify-between border-b border-slate-800 pb-3">
        <h3 class="text-base font-bold text-white flex items-center gap-2">
          <span>⚡</span> Ad-hoc Worker Shell Starten
        </h3>
        <button onclick="closeLaunchModal()" class="text-slate-400 hover:text-white text-lg leading-none cursor-pointer">&times;</button>
      </div>

      <div class="space-y-3">
        <p class="text-xs text-slate-400 leading-relaxed">
          Startet sofort einen Worker auf Cloud Run und wirft dich direkt in die Bash-Konsole mit <strong>OpenCode</strong>, Git und allen Entwicklertools.
        </p>
        <div>
          <label class="block text-xs font-semibold text-slate-300 mb-1">
            GitHub Repository <span class="text-slate-500 font-normal">(optional — wird automatisch geklont)</span>
          </label>
          <input type="text" id="launch-shell-repo" placeholder="SeboKnt/monkeyEvolution (oder leer lassen)" class="w-full bg-slate-950 border border-slate-700 rounded-lg px-3 py-2 text-sm text-white focus:outline-none focus:border-emerald-500">
        </div>
        <div class="bg-emerald-950/20 border border-emerald-800/30 rounded-lg p-3 text-xs text-emerald-300 space-y-1">
          <div class="font-semibold flex items-center gap-1"><span>💡</span> Kein GitHub Issue erforderlich</div>
          <div class="text-slate-400">Das Terminal öffnet sich nach dem Start direkt. Du sagst dem Agenten einfach in der Shell, was er tun soll (z. B. <code class="text-emerald-400">opencode "..."</code>).</div>
        </div>
      </div>

      <div class="flex justify-end gap-2 pt-3 border-t border-slate-800">
        <button onclick="closeLaunchModal()" class="px-4 py-2 bg-slate-800 hover:bg-slate-700 text-slate-300 text-xs font-medium rounded-lg transition cursor-pointer">Abbrechen</button>
        <button id="modal-submit-btn" onclick="submitLaunch()" class="px-4 py-2 bg-emerald-600 hover:bg-emerald-500 text-white text-xs font-bold rounded-lg transition cursor-pointer flex items-center gap-1.5">
          <span>⚡</span> Shell Starten
        </button>
      </div>
    </div>
  </div>

  <script>
    const urlParams = new URLSearchParams(window.location.search);
    if (urlParams.get('key')) {
      localStorage.setItem('swarm_key', urlParams.get('key'));
    }
    const swarmKey = localStorage.getItem('swarm_key') || urlParams.get('key') || '';

    function apiFetch(url, options = {}) {
      const headers = Object.assign({}, options.headers || {});
      if (swarmKey) {
        headers['X-Dashboard-Key'] = swarmKey;
      }
      return fetch(url, Object.assign({}, options, { headers }));
    }

    let activeDrawerExecution = null;
    let drawerPollInterval = null;

    function formatDuration(sec) {
      if (sec === null || sec === undefined) return "--";
      const m = Math.floor(sec / 60);
      const s = sec % 60;
      if (m === 0) return `${s}s`;
      return `${m}m ${s.toString().padStart(2, '0')}s`;
    }

    function formatTime(dateOrStr) {
      if (!dateOrStr) return "--";
      const d = typeof dateOrStr === 'string' ? new Date(dateOrStr) : dateOrStr;
      if (isNaN(d.getTime())) return "--";
      return d.toLocaleTimeString('de-DE', {
        timeZone: 'Europe/Berlin',
        hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false
      });
    }

    async function fetchStatus() {
      try {
        const res = await apiFetch('/api/status');
        if (res.status === 401) {
          window.location.href = '/?need_auth=1';
          return;
        }
        const data = await res.json();

        document.getElementById('meta-project').textContent = data.project_id || 'GCP';
        document.getElementById('meta-region').textContent = data.region || 'europe-west3';
        document.getElementById('meta-job').textContent = data.job_name || 'ai-lab-dev-agent';
        document.getElementById('last-updated').textContent = formatTime(new Date());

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
          activeContainer.innerHTML = data.running.map(w => {
            const isShell = !w.issue || w.issue === 'Shell' || w.issue === 'N/A';
            const isFreeWorkspace = !w.repo || w.repo === 'Ad-hoc Shell' || w.repo === 'Unknown';

            const repoDisplay = !isFreeWorkspace
              ? `<a href="https://github.com/${w.repo}" target="_blank" class="text-sm font-semibold text-white hover:text-blue-400 transition flex items-center gap-1.5">
                   <svg class="w-4 h-4 text-slate-400" fill="currentColor" viewBox="0 0 24 24"><path fill-rule="evenodd" clip-rule="evenodd" d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0112 6.844c.85.004 1.705.115 2.504.337 1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.019 10.019 0 0022 12.017C22 6.484 17.522 2 12 2z"/></svg>
                   ${w.repo}
                 </a>`
              : `<div class="text-sm font-semibold text-emerald-400 flex items-center gap-1.5"><span>💻</span> Ad-hoc Shell (/workspace)</div>`;

            const issueDisplay = !isShell
              ? `<a href="https://github.com/${w.repo}/issues/${w.issue}" target="_blank" class="text-xs text-slate-300 hover:text-white transition">Issue <span class="font-bold text-white">#${w.issue}</span></a>`
              : `<span class="text-xs text-emerald-300 font-medium flex items-center gap-1">⚡ Interaktive Shell (Direktbefehle)</span>`;

            return `
            <div class="bg-slate-900 border ${isShell ? 'border-emerald-500/40 shadow-emerald-500/5' : 'border-blue-500/30 shadow-blue-500/5'} rounded-xl p-5 shadow-lg relative overflow-hidden">
              <div class="absolute top-0 right-0 w-24 h-24 ${isShell ? 'bg-emerald-500/5' : 'bg-blue-500/5'} rounded-full blur-2xl"></div>
              <div class="flex justify-between items-start">
                <span class="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-md text-xs font-semibold ${isShell ? 'bg-emerald-500/10 text-emerald-400 border border-emerald-500/20' : 'bg-blue-500/10 text-blue-400 border border-blue-500/20'}">
                  <span class="w-2 h-2 rounded-full ${isShell ? 'bg-emerald-400' : 'bg-blue-400'} live-pulse"></span>
                  ${isShell ? 'SHELL BEREIT' : 'LÄUFT GERADE'}
                </span>
                <span class="text-xs font-mono text-slate-300 font-semibold bg-slate-950/60 px-2 py-0.5 rounded border border-slate-800">
                  ⏱️ ${formatDuration(w.duration_seconds)}
                </span>
              </div>
              <div class="mt-3">
                ${repoDisplay}
                <div class="mt-1">
                  ${issueDisplay}
                </div>
              </div>
              <div class="mt-4 pt-3 border-t border-slate-800 flex justify-between items-center text-xs">
                <span class="font-mono text-slate-500">${w.name}</span>
                <div class="flex items-center gap-2">
                  <button onclick="openDrawer('${w.name}', '${w.repo}', '${w.issue}', true, '${w.log_url}', 'term')" class="px-2.5 py-1 bg-emerald-600 hover:bg-emerald-500 text-white rounded font-bold text-xs transition flex items-center gap-1 shadow-sm shadow-emerald-500/20 cursor-pointer">
                    <span>🖥️</span> Live Shell
                  </button>
                  <button onclick="openDrawer('${w.name}', '${w.repo}', '${w.issue}', true, '${w.log_url}', 'logs')" class="px-2.5 py-1 bg-blue-600/20 hover:bg-blue-600/30 text-blue-400 border border-blue-500/30 rounded font-semibold transition cursor-pointer">
                    📜 Logs
                  </button>
                  <button onclick="cancelExecution('${w.name}')" title="Worker abbrechen" class="px-2 py-1 bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/20 rounded transition cursor-pointer font-bold">
                    ⏹️
                  </button>
                </div>
              </div>
            </div>`;
          }).join('');
        }

        // Render History Table
        const historyBody = document.getElementById('history-table-body');
        historyBody.innerHTML = data.recent.slice(0, 15).map(w => {
          let badge = '';
          if (w.status === 'SUCCESS') badge = '<span class="px-2 py-0.5 rounded text-xs font-semibold bg-emerald-500/10 text-emerald-400 border border-emerald-500/20">SUCCESS</span>';
          else if (w.status === 'FAILED') badge = '<span class="px-2 py-0.5 rounded text-xs font-semibold bg-rose-500/10 text-rose-400 border border-rose-500/20">FAILED</span>';
          else if (w.status === 'RUNNING') badge = '<span class="px-2 py-0.5 rounded text-xs font-semibold bg-blue-500/10 text-blue-400 border border-blue-500/20">RUNNING</span>';
          else badge = `<span class="px-2 py-0.5 rounded text-xs font-semibold bg-slate-700 text-slate-300">${w.status}</span>`;

          const repoLink = (w.repo && w.repo !== 'Unknown' && w.repo !== 'Ad-hoc Shell')
            ? `<a href="https://github.com/${w.repo}" target="_blank" class="hover:text-blue-400 font-medium">${w.repo}</a>`
            : '<span class="text-slate-400 font-mono text-xs">Ad-hoc Shell</span>';
          const issueLink = (w.issue && w.issue !== 'N/A' && w.issue !== 'Shell')
            ? `<a href="https://github.com/${w.repo}/issues/${w.issue}" target="_blank" class="hover:text-blue-400 font-mono font-semibold">#${w.issue}</a>`
            : '<span class="text-emerald-400 font-mono text-xs">Shell</span>';

          return `
            <tr class="hover:bg-slate-800/30 transition">
              <td class="py-3 px-4">${badge}</td>
              <td class="py-3 px-4">${repoLink}</td>
              <td class="py-3 px-4">${issueLink}</td>
              <td class="py-3 px-4 font-mono text-xs text-slate-400">${formatDuration(w.duration_seconds)}</td>
              <td class="py-3 px-4 text-xs text-slate-400">${formatTime(w.created_at)}</td>
              <td class="py-3 px-4 text-right space-x-2">
                <button onclick="openDrawer('${w.name}', '${w.repo}', '${w.issue}', ${w.status === 'RUNNING'}, '${w.log_url}', 'logs')" class="px-2.5 py-1 bg-slate-800 hover:bg-slate-700 text-blue-400 hover:text-blue-300 rounded border border-slate-700 font-medium text-xs transition cursor-pointer">
                  📜 Logs ansehen
                </button>
              </td>
            </tr>`;
        }).join('');

      } catch (err) {
        console.error("Dashboard error:", err);
      }
    }

    let currentXterm = null;
    let currentFitAddon = null;
    let currentXtermWs = null;

    function switchDrawerTab(tab) {
      const logsDiv = document.getElementById('drawer-logs');
      const termDiv = document.getElementById('drawer-terminal');
      const logsBtn = document.getElementById('tab-logs-btn');
      const termBtn = document.getElementById('tab-term-btn');

      if (tab === 'logs') {
        logsDiv.classList.remove('hidden');
        termDiv.classList.add('hidden');
        logsBtn.className = 'px-3 py-1 rounded text-xs font-semibold bg-slate-800 text-white transition cursor-pointer';
        termBtn.className = 'px-3 py-1 rounded text-xs font-semibold text-slate-400 hover:text-white transition flex items-center gap-1 cursor-pointer';
      } else {
        logsDiv.classList.add('hidden');
        termDiv.classList.remove('hidden');
        termBtn.className = 'px-3 py-1 rounded text-xs font-semibold bg-emerald-600 text-white transition flex items-center gap-1 cursor-pointer';
        logsBtn.className = 'px-3 py-1 rounded text-xs font-semibold text-slate-400 hover:text-white transition cursor-pointer';
        if (activeDrawerExecution) {
          initXterm(activeDrawerExecution);
        }
      }
    }

    function fitTerminal() {
      if (!currentFitAddon || !currentXterm) return;
      try {
        currentFitAddon.fit();
        if (currentXtermWs && currentXtermWs.readyState === WebSocket.OPEN) {
          currentXtermWs.send(JSON.stringify({ resize: [currentXterm.cols, currentXterm.rows] }));
        }
      } catch (e) {}
    }

    function initXterm(executionName) {
      if (currentXtermWs) {
        currentXtermWs.close();
        currentXtermWs = null;
      }
      const termDiv = document.getElementById('drawer-terminal');
      termDiv.innerHTML = '';

      currentXterm = new Terminal({
        cursorBlink: true,
        theme: {
          background: '#020617',
          foreground: '#f8fafc',
          cursor: '#10b981',
          selectionBackground: '#334155'
        },
        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace',
        fontSize: 14,
        lineHeight: 1.25
      });
      currentFitAddon = new FitAddon.FitAddon();
      currentXterm.loadAddon(currentFitAddon);
      currentXterm.open(termDiv);

      // Multiple fits to account for drawer slide-in animation
      setTimeout(fitTerminal, 60);
      setTimeout(fitTerminal, 200);
      setTimeout(fitTerminal, 400);

      if (window.ResizeObserver) {
        new ResizeObserver(() => fitTerminal()).observe(termDiv);
      }
      window.addEventListener('resize', fitTerminal);

      const protocol = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
      const wsUrl = `${protocol}//${window.location.host}/ws/client/${executionName}?key=monkey2026`;
      currentXterm.writeln('\\x1b[36m⚡ Connecting to live container shell on Cloud Run...\\x1b[0m');

      try {
        currentXtermWs = new WebSocket(wsUrl);
        currentXtermWs.onopen = () => {
          currentXterm.writeln('\\x1b[32m✔ Connected! Terminal attached to container PTY.\\x1b[0m\\r\\n');
          fitTerminal();
        };
        currentXtermWs.onmessage = (e) => {
          currentXterm.write(e.data);
        };
        currentXtermWs.onclose = () => {
          currentXterm.writeln('\\r\\n\\x1b[33mContainer terminal session disconnected.\\x1b[0m');
        };
        currentXtermWs.onerror = () => {
          currentXterm.writeln('\\r\\n\\x1b[31mTerminal connection error.\\x1b[0m');
        };

        currentXterm.onData(data => {
          if (currentXtermWs && currentXtermWs.readyState === WebSocket.OPEN) {
            currentXtermWs.send(data);
          }
        });
      } catch (err) {
        currentXterm.writeln('\\r\\n\\x1b[31mFailed to open WebSocket: ' + err + '\\x1b[0m');
      }
    }

    let isDrawerExpanded = false;
    function toggleDrawerExpand() {
      isDrawerExpanded = !isDrawerExpanded;
      const panel = document.getElementById('drawer-panel');
      if (isDrawerExpanded) {
        panel.classList.remove('max-w-[95vw]');
        panel.classList.add('max-w-full');
      } else {
        panel.classList.remove('max-w-full');
        panel.classList.add('max-w-[95vw]');
      }
      setTimeout(fitTerminal, 150);
    }

    async function openDrawer(executionName, repo, issue, isRunning, logUrl, initialTab = 'logs') {
      activeDrawerExecution = executionName;
      const drawer = document.getElementById('log-drawer');
      const isShell = !issue || issue === 'Shell' || issue === 'N/A';
      document.getElementById('drawer-title').textContent = isShell
        ? `${repo || 'Ad-hoc'} (Live Shell)`
        : `${repo} #${issue}`;
      document.getElementById('drawer-subtitle').textContent = executionName;
      document.getElementById('drawer-gcp-link').href = logUrl || '#';
      document.getElementById('drawer-logs').textContent = 'Lade Logs...';

      const cancelBtn = document.getElementById('drawer-cancel-btn');
      if (isRunning) {
        cancelBtn.classList.remove('hidden');
      } else {
        cancelBtn.classList.add('hidden');
      }

      drawer.classList.remove('hidden');
      drawer.classList.add('flex');

      switchDrawerTab(initialTab);
      await fetchDrawerLogs();

      if (drawerPollInterval) clearInterval(drawerPollInterval);
      if (isRunning) {
        drawerPollInterval = setInterval(fetchDrawerLogs, 2500);
      }
    }

    function closeDrawer() {
      activeDrawerExecution = null;
      if (drawerPollInterval) clearInterval(drawerPollInterval);
      if (currentXtermWs) {
        currentXtermWs.close();
        currentXtermWs = null;
      }
      const drawer = document.getElementById('log-drawer');
      drawer.classList.add('hidden');
      drawer.classList.remove('flex');
    }

    async function fetchDrawerLogs() {
      if (!activeDrawerExecution) return;
      try {
        const res = await apiFetch(`/api/logs/${activeDrawerExecution}`);
        const data = await res.json();
        const logsDiv = document.getElementById('drawer-logs');
        logsDiv.textContent = data.logs || 'No logs yet...';
        logsDiv.scrollTop = logsDiv.scrollHeight;
      } catch (err) {
        console.error("Logs error:", err);
      }
    }

    async function cancelExecution(executionName) {
      if (!confirm(`Worker ${executionName} wirklich abbrechen?`)) return;
      try {
        await apiFetch(`/api/cancel/${executionName}`, { method: 'POST' });
        await fetchStatus();
      } catch (err) {
        alert("Fehler beim Abbrechen: " + err);
      }
    }

    async function cancelCurrentExecution() {
      if (activeDrawerExecution) {
        await cancelExecution(activeDrawerExecution);
        closeDrawer();
      }
    }

    function openLaunchModal() {
      const modal = document.getElementById('launch-modal');
      modal.classList.remove('hidden');
      modal.classList.add('flex');
      const input = document.getElementById('launch-shell-repo');
      if (input) setTimeout(() => input.focus(), 50);
    }

    function closeLaunchModal() {
      const modal = document.getElementById('launch-modal');
      modal.classList.add('hidden');
      modal.classList.remove('flex');
    }

    function toggleLaunchModal() {
      const modal = document.getElementById('launch-modal');
      if (modal.classList.contains('hidden')) {
        openLaunchModal();
      } else {
        closeLaunchModal();
      }
    }

    async function submitLaunch() {
      const submitBtn = document.getElementById('modal-submit-btn');
      submitBtn.disabled = true;
      submitBtn.innerHTML = '<span>⏳</span> Starte...';

      try {
        const repoInput = document.getElementById('launch-shell-repo');
        const repoVal = repoInput ? repoInput.value.trim() : '';

        const res = await apiFetch('/api/launch', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ interactive: true, repo: repoVal || null })
        });

        const text = await res.text();
        let d;
        try {
          d = JSON.parse(text);
        } catch (e) {
          throw new Error(`Server antwortete nicht mit JSON (${res.status}): ${text}`);
        }

        if (res.ok && d.status === 'ok') {
          closeLaunchModal();
          await fetchStatus();

          // Wait for worker to appear and auto-open terminal
          let attempts = 0;
          const checkAndOpen = setInterval(async () => {
            attempts++;
            const statusRes = await apiFetch('/api/status');
            const statusData = await statusRes.json();
            if (statusData.running && statusData.running.length > 0) {
              const latest = statusData.running[0];
              clearInterval(checkAndOpen);
              openDrawer(latest.name, latest.repo, latest.issue, true, latest.log_url, 'term');
            } else if (attempts >= 15) {
              clearInterval(checkAndOpen);
            }
          }, 1200);
        } else {
          alert("Fehler beim Starten: " + (d.message || d.detail || JSON.stringify(d)));
        }
      } catch (err) {
        alert("Fehler: " + err.message);
      } finally {
        submitBtn.disabled = false;
        submitBtn.innerHTML = '<span>⚡</span> Shell Starten';
      }
    }

    // Auto-fetch on load and poll every 4 seconds
    fetchStatus();
    setInterval(fetchStatus, 4000);
  </script>
</body>
</html>
"""


LOGIN_HTML = """<!DOCTYPE html>
<html lang="de" class="dark">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>🔒 AI Swarm Mission Control - Login</title>
  <script src="https://cdn.tailwindcss.com"></script>
  <script src="https://accounts.google.com/gsi/client" async defer></script>
</head>
<body class="bg-slate-950 text-slate-100 min-h-screen flex items-center justify-center p-4">
  <div class="max-w-sm w-full bg-slate-900 border border-slate-800 rounded-2xl p-8 shadow-2xl space-y-6 text-center">
    <div class="text-4xl animate-bounce">🐝</div>
    <div>
      <h1 class="text-xl font-bold text-white tracking-tight">AI Swarm Mission Control</h1>
      <p class="text-xs text-slate-400 mt-1">Geschützter Zugriff auf Cloud Run Cluster</p>
    </div>

    <!-- Google Sign-In -->
    <div id="g_id_onload"
         data-client_id="309392925177-mqn08n6algrkbk2pl59pc36c5clliq3n.apps.googleusercontent.com"
         data-callback="handleGoogleLogin"
         data-auto_prompt="false">
    </div>
    <div class="flex justify-center">
      <div class="g_id_signin" data-type="standard" data-theme="filled_black" data-size="large" data-shape="rectangular" data-logo_alignment="left" data-width="280"></div>
    </div>

    <div class="relative flex py-1 items-center">
      <div class="flex-grow border-t border-slate-800"></div>
      <span class="flex-shrink mx-3 text-xs text-slate-500 font-mono">ODER MIT PIN</span>
      <div class="flex-grow border-t border-slate-800"></div>
    </div>

    <form onsubmit="handleLogin(event)" class="space-y-4">
      <div>
        <input type="password" id="pin-input" placeholder="PIN eingeben..." required autofocus
          class="w-full text-center bg-slate-950 border border-slate-700 focus:border-blue-500 rounded-xl px-4 py-3 text-lg font-mono text-white tracking-widest focus:outline-none transition">
      </div>
      <div id="error-msg" class="text-xs text-rose-400 hidden">Falscher PIN oder Zugriff verweigert.</div>
      <button type="submit" id="login-btn"
        class="w-full bg-blue-600 hover:bg-blue-500 text-white font-semibold py-3 rounded-xl transition shadow-lg shadow-blue-500/20 text-sm cursor-pointer">
        Dashboard Entsperren
      </button>
    </form>
    <p class="text-xs text-slate-500 font-mono">Tipp: Bookmarke mit ?key=&lt;PIN&gt;</p>
  </div>
  <script>
    async function handleGoogleLogin(response) {
      const err = document.getElementById('error-msg');
      err.classList.add('hidden');
      try {
        const res = await fetch('/api/auth/google', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ credential: response.credential })
        });
        if (res.ok) {
          window.location.reload();
        } else {
          const d = await res.json();
          err.textContent = d.detail || 'Google Login verweigert';
          err.classList.remove('hidden');
        }
      } catch (e) {
        err.textContent = 'Verbindungsfehler bei Google Login';
        err.classList.remove('hidden');
      }
    }

    async function handleLogin(e) {
      e.preventDefault();
      const pin = document.getElementById('pin-input').value.trim();
      const btn = document.getElementById('login-btn');
      const err = document.getElementById('error-msg');
      err.classList.add('hidden');
      btn.disabled = true;
      btn.textContent = 'Prüfe...';
      try {
        const res = await fetch('/api/login', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ pin })
        });
        if (res.ok) {
          window.location.reload();
        } else {
          err.textContent = 'Falscher PIN. Bitte erneut versuchen.';
          err.classList.remove('hidden');
          btn.disabled = false;
          btn.textContent = 'Dashboard Entsperren';
        }
      } catch (e) {
        err.textContent = 'Verbindungsfehler beim Login';
        err.classList.remove('hidden');
        btn.disabled = false;
        btn.textContent = 'Dashboard Entsperren';
      }
    }
  </script>
</body>
</html>
"""


@app.get("/", response_class=HTMLResponse)
def dashboard(request: Request) -> HTMLResponse:
    if check_dashboard_auth(request):
        resp = HTMLResponse(content=DASHBOARD_HTML)
        if request.query_params.get("key") == DASHBOARD_PIN:
            resp.set_cookie(
                "swarm_session",
                DASHBOARD_PIN,
                max_age=86400 * 30,
                httponly=True,
                samesite="lax",
            )
        return resp
    return HTMLResponse(content=LOGIN_HTML)
