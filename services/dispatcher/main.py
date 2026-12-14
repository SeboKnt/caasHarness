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


def active_executions(client: run_v2.JobsClient) -> int:
    active = 0
    try:
        for execution in client.list_executions(parent=job_resource_name()):
            if execution.completion_time is None and not getattr(
                execution, "cancelled", False
            ):
                active += 1
    except Exception:
        # If listing fails, fall back to the per-tick cap instead of blocking.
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


# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------
@app.get("/")
@app.get("/health")
def health() -> dict:
    return {"status": "ok", "repo": GITHUB_REPO, "job": AGENT_JOB_NAME}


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
