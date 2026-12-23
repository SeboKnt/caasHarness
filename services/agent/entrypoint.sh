#!/usr/bin/env bash
# =============================================================================
# AI Lab: Agent Entrypoint
# Runs either directly on GitHub Actions (ubuntu-latest) or inside Cloud Run.
# =============================================================================
set -uo pipefail

log() { printf '[agent %s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

# If invoked via symlink 'run-agent' or with CLI arguments:
if [[ "$(basename "$0")" == "run-agent" || $# -gt 0 ]]; then
  if [[ $# -eq 1 && "$1" =~ ^[0-9]+$ ]]; then
    export ISSUE_NUMBER="$1"
  elif [[ $# -ge 2 ]]; then
    export GITHUB_REPO="$1"
    export ISSUE_NUMBER="$2"
  fi
  export INTERACTIVE="false"
  export RUN_AGENT_ACTIVE="true"
fi

INTERACTIVE="${INTERACTIVE:-false}"
ISSUE_NUMBER="${ISSUE_NUMBER:-}"
GITHUB_REPO="${GITHUB_REPO:-}"
STANDBY_TIMEOUT="${STANDBY_TIMEOUT:-300}"

# -----------------------------------------------------------------------------
# GitHub App Authentication (if GITHUB_APP_ID & GITHUB_APP_PRIVATE_KEY present)
# -----------------------------------------------------------------------------
if [[ -n "${GITHUB_APP_ID:-}" && -n "${GITHUB_APP_PRIVATE_KEY:-}" && -n "${GITHUB_REPO:-}" ]]; then
  log "Generating GitHub App installation token for ${GITHUB_REPO}..."
  APP_TOKEN="$(python3 - <<'PY' || true
import os, sys, time, json, urllib.request
try:
    import jwt
except ImportError:
    sys.exit(0)

app_id = os.environ.get("GITHUB_APP_ID")
private_key = os.environ.get("GITHUB_APP_PRIVATE_KEY")
repo = os.environ.get("GITHUB_REPO")
if not (app_id and private_key and repo):
    sys.exit(0)

now = int(time.time())
payload = {"iat": now - 60, "exp": now + 600, "iss": app_id}
encoded_jwt = jwt.encode(payload, private_key, algorithm="RS256")

req = urllib.request.Request(
    f"https://api.github.com/repos/{repo}/installation",
    headers={
        "Authorization": f"Bearer {encoded_jwt}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "caasHarness-App"
    }
)
try:
    with urllib.request.urlopen(req) as resp:
        inst_id = json.loads(resp.read().decode())["id"]
except Exception:
    sys.exit(0)

token_req = urllib.request.Request(
    f"https://api.github.com/app/installations/{inst_id}/access_tokens",
    headers={
        "Authorization": f"Bearer {encoded_jwt}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "caasHarness-App"
    },
    data=b"{}"
)
try:
    with urllib.request.urlopen(token_req) as resp:
        print(json.loads(resp.read().decode())["token"])
except Exception:
    sys.exit(0)
PY
)"
  if [[ -n "$APP_TOKEN" ]]; then
    DYNAMIC_GITHUB_TOKEN="$APP_TOKEN"
    log "GitHub App token generated successfully."
  fi
fi

export GITHUB_TOKEN="${DYNAMIC_GITHUB_TOKEN:-${GITHUB_TOKEN:-}}"
if [[ "$INTERACTIVE" != "true" && -n "$ISSUE_NUMBER" ]]; then
  : "${GITHUB_TOKEN:?GITHUB_TOKEN or GitHub App credentials are required}"
fi
export GH_TOKEN="${GITHUB_TOKEN:-}"
export PYTHONUNBUFFERED=1
export GIT_TERMINAL_PROMPT=0

# -----------------------------------------------------------------------------
# Cloud Run IAM / IAP Token for FreeLLMAPI if running inside GCP or with gcloud
# MUST run before starting terminal_bridge so child processes inherit the token!
# -----------------------------------------------------------------------------
if [[ -z "${GOOGLE_ID_TOKEN:-}" && -n "${FREELMAPI_BASE_URL:-}" && "$FREELMAPI_BASE_URL" == https://* ]]; then
  AUDIENCE="${IAP_CLIENT_ID:-${FREELMAPI_BASE_URL%/v1}}"
  TOKEN="$(curl -fsS -H 'Metadata-Flavor: Google' \
    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience=${AUDIENCE}&format=full" \
    2>/tmp/token-err.log || true)"
  if [[ -z "$TOKEN" ]] && command -v gcloud >/dev/null 2>&1; then
    TOKEN="$(gcloud auth print-identity-token --audiences="${AUDIENCE}" 2>/dev/null || true)"
  fi
  if [[ -n "$TOKEN" ]]; then
    export GOOGLE_ID_TOKEN="$TOKEN"
    log "Obtained Google ID token for FreeLLMAPI (${#TOKEN} chars, audience: ${AUDIENCE})."
  else
    log "Warning: Could not obtain Google ID token for ${AUDIENCE}."
    if [[ -s /tmp/token-err.log ]]; then
      log "Token error: $(cat /tmp/token-err.log)"
    fi
  fi
fi

# Export to shell profile so all interactive bash sessions have access
cat <<'EOF' > /tmp/profile_env.sh
if [[ -n "${FREELMAPI_BASE_URL:-}" ]]; then
  export FREELMAPI_BASE_URL="${FREELMAPI_BASE_URL}"
fi
if [[ -n "${FREELLMAPI_API_KEY:-}" ]]; then
  export FREELLMAPI_API_KEY="${FREELLMAPI_API_KEY}"
fi
if [[ -n "${GOOGLE_ID_TOKEN:-}" ]]; then
  export GOOGLE_ID_TOKEN="${GOOGLE_ID_TOKEN}"
fi
# Helper to refresh Google ID token before running opencode
refresh_google_id_token() {
  local aud="${IAP_CLIENT_ID:-${FREELMAPI_BASE_URL%/v1}}"
  if [[ -n "$aud" ]]; then
    local t
    t="$(curl -fsS -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience=${aud}&format=full" 2>/dev/null || true)"
    if [[ -n "$t" ]]; then
      export GOOGLE_ID_TOKEN="$t"
    fi
  fi
}
opencode() {
  refresh_google_id_token
  command opencode "$@"
}
EOF
cat /tmp/profile_env.sh >> "$HOME/.bashrc" 2>/dev/null || true
sudo cp /tmp/profile_env.sh /etc/profile.d/00-freellm.sh 2>/dev/null || true

REPO_DIR="${REPO_DIR:-$(pwd)}"
BRANCH="ai/issue-${ISSUE_NUMBER:-standby}"
MODELS="${OPENCODE_MODELS:-freellmapi/auto}"
TEST_COMMAND="${TEST_COMMAND:-}"
RESULT_FILE="/tmp/opencode-result.jsonl"
LOG_FILE="/tmp/opencode.log"
ISSUE_JSON="/tmp/issue.json"
ISSUE_MD="/tmp/issue.md"
PROMPT_FILE="/tmp/prompt.md"

add_label() {
  gh issue edit "$ISSUE_NUMBER" --repo "$GITHUB_REPO" --add-label "$1" >/dev/null 2>&1 || true
}
remove_label() {
  gh issue edit "$ISSUE_NUMBER" --repo "$GITHUB_REPO" --remove-label "$1" >/dev/null 2>&1 || true
}
comment() {
  local body="$1"
  printf '%s' "$body" | gh issue comment "$ISSUE_NUMBER" --repo "$GITHUB_REPO" --body-file - >/dev/null 2>&1 || true
}
cleanup() {
  if [[ -n "${ISSUE_NUMBER:-}" && -n "${GITHUB_REPO:-}" ]]; then
    remove_label "ai:running"
  fi
  if [[ -n "${BRIDGE_PID:-}" ]]; then
    kill "$BRIDGE_PID" >/dev/null 2>&1 || true
  fi
  if [[ "${RUN_AGENT_ACTIVE:-false}" != "true" && -S "/tmp/tmate/tmate.sock" ]]; then
    tmate -S /tmp/tmate/tmate.sock kill-session >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Interactive Terminal Bridge to Dispatcher Dashboard
# -----------------------------------------------------------------------------
if [[ -f "/usr/local/bin/terminal_bridge.py" ]]; then
  log "Starting interactive terminal bridge..."
  python3 /usr/local/bin/terminal_bridge.py &
  BRIDGE_PID=$!
fi

# -----------------------------------------------------------------------------
# Live Web Terminal (tmate) - Background (non-blocking)
# -----------------------------------------------------------------------------
if command -v tmate >/dev/null 2>&1; then
  mkdir -p "$HOME/.ssh" /tmp/tmate
  chmod 700 "$HOME/.ssh"
  if [[ ! -f "$HOME/.ssh/id_ed25519" ]]; then
    ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519" >/dev/null 2>&1 || true
  fi
  (
    tmate -S /tmp/tmate/tmate.sock new-session -d >/tmp/tmate/tmate.log 2>&1 || true
    if timeout 10s tmate -S /tmp/tmate/tmate.sock wait tmate-ready >/dev/null 2>&1; then
      TMATE_WEB="$(tmate -S /tmp/tmate/tmate.sock display -p '#{tmate_web}' 2>/dev/null || true)"
      TMATE_SSH="$(tmate -S /tmp/tmate/tmate.sock display -p '#{tmate_ssh}' 2>/dev/null || true)"
      if [[ -n "$TMATE_WEB" ]]; then
        printf '[agent %s] [TERMINAL_WEB] %s\n' "$(date -u +%H:%M:%S)" "$TMATE_WEB" >&2
        printf '[agent %s] [TERMINAL_SSH] %s\n' "$(date -u +%H:%M:%S)" "$TMATE_SSH" >&2
      fi
    else
      if [[ -s /tmp/tmate/tmate.log ]]; then
        printf '[agent %s] [tmate error] %s\n' "$(date -u +%H:%M:%S)" "$(cat /tmp/tmate/tmate.log)" >&2
      fi
    fi
  ) &
fi

# -----------------------------------------------------------------------------
# Setup OpenCode Config if not already in system/home config
# -----------------------------------------------------------------------------
CONFIG_DIR="${HOME}/.config/opencode"
mkdir -p "$CONFIG_DIR"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "$CONFIG_DIR/opencode.json" && -f "${SCRIPT_DIR}/opencode.json" ]]; then
  cp "${SCRIPT_DIR}/opencode.json" "$CONFIG_DIR/opencode.json"
fi
if [[ ! -f "$CONFIG_DIR/AGENTS.md" && -f "${SCRIPT_DIR}/AGENTS.md" ]]; then
  cp "${SCRIPT_DIR}/AGENTS.md" "$CONFIG_DIR/AGENTS.md"
fi

# Sanity check FreeLLMAPI connectivity
if [[ -n "${FREELMAPI_BASE_URL:-}" ]]; then
  HEALTH_URL="${FREELMAPI_BASE_URL%/v1}/health"
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    -H "Proxy-Authorization: Bearer ${GOOGLE_ID_TOKEN:-}" \
    -H "X-Serverless-Authorization: Bearer ${GOOGLE_ID_TOKEN:-}" \
    "$HEALTH_URL" 2>/dev/null || echo "000")
  log "FreeLLMAPI probe (${HEALTH_URL}): HTTP ${HTTP_CODE}"
fi
if [[ -n "${FREELMAPI_BASE_URL:-}" ]]; then
  HEALTH_URL="${FREELMAPI_BASE_URL%/v1}/health"
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    -H "Proxy-Authorization: Bearer ${GOOGLE_ID_TOKEN:-}" \
    -H "X-Serverless-Authorization: Bearer ${GOOGLE_ID_TOKEN:-}" \
    "$HEALTH_URL" 2>/dev/null || echo "000")
  log "FreeLLMAPI probe (${HEALTH_URL}): HTTP ${HTTP_CODE}"
fi

# -----------------------------------------------------------------------------
# Ensure run-agent and trigger-subtask helpers are available
# -----------------------------------------------------------------------------
mkdir -p "$HOME/.local/bin"
ln -sf /usr/local/bin/entrypoint.sh "$HOME/.local/bin/run-agent" 2>/dev/null || true

cat <<'EOF' > "$HOME/.local/bin/trigger-subtask"
#!/usr/bin/env bash
set -e
ISSUE_NUM="$1"
REPO="${2:-${GITHUB_REPO:-}}"
if [[ -z "$ISSUE_NUM" ]]; then
  echo "Usage: trigger-subtask <issue_number> [repo]" >&2
  exit 1
fi
DISPATCHER_HOST="${DISPATCHER_HOST:-ai-lab-dev-dispatcher-309392925177.europe-west3.run.app}"
curl -fsS -X POST "https://${DISPATCHER_HOST}/api/launch?key=monkey2026" \
  -H "Content-Type: application/json" \
  -d "{\"repo\": \"${REPO}\", \"issue\": ${ISSUE_NUM}, \"interactive\": false}"
echo "Triggered subtask #${ISSUE_NUM} for ${REPO} on Cloud Run!"
EOF
chmod +x "$HOME/.local/bin/trigger-subtask"
sudo cp "$HOME/.local/bin/trigger-subtask" /usr/local/bin/trigger-subtask 2>/dev/null || true

export PATH="$HOME/.local/bin:$PATH"

# -----------------------------------------------------------------------------
# Interactive Standby Mode: Wait up to STANDBY_TIMEOUT for user connection
# -----------------------------------------------------------------------------
if [[ "${INTERACTIVE:-false}" == "true" || -z "${ISSUE_NUMBER:-}" ]]; then
  STANDBY_TIMEOUT="${STANDBY_TIMEOUT:-1800}"
  log "================================================================================"
  log "⚡ INTERACTIVE SHELL MODE ACTIVATED ⚡"
  log "Waiting up to ${STANDBY_TIMEOUT}s for interactive terminal connection..."
  log "================================================================================"

  # If GITHUB_REPO is specified, clone it for the interactive session
  if [[ -n "${GITHUB_REPO:-}" && ! -d ".git" ]]; then
    gh auth setup-git >/dev/null 2>&1 || true
    CLONE_TARGET="/workspace/repo"
    mkdir -p /workspace
    rm -rf "$CLONE_TARGET"
    log "Cloning ${GITHUB_REPO} to ${CLONE_TARGET} for interactive session..."
    if gh repo clone "$GITHUB_REPO" "$CLONE_TARGET" -- --depth=50 >/dev/null 2>&1; then
      cd "$CLONE_TARGET"
      log "Repository cloned successfully. Ready in ${CLONE_TARGET}."
    else
      log "Notice: Could not clone ${GITHUB_REPO}. Proceeding in /workspace."
      cd /workspace
    fi
  else
    mkdir -p /workspace
    cd /workspace
  fi

  # Ensure tmate is ready and display connection details
  if command -v tmate >/dev/null 2>&1; then
    mkdir -p "$HOME/.ssh" /tmp/tmate
    chmod 700 "$HOME/.ssh"
    if [[ ! -f "$HOME/.ssh/id_ed25519" ]]; then
      ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519" >/dev/null 2>&1 || true
    fi
    if ! tmate -S /tmp/tmate/tmate.sock has-session 2>/dev/null; then
      tmate -S /tmp/tmate/tmate.sock new-session -d >/tmp/tmate/tmate.log 2>&1 || true
    fi
    if timeout 15s tmate -S /tmp/tmate/tmate.sock wait tmate-ready >/dev/null 2>&1; then
      TMATE_WEB="$(tmate -S /tmp/tmate/tmate.sock display -p '#{tmate_web}' 2>/dev/null || true)"
      TMATE_SSH="$(tmate -S /tmp/tmate/tmate.sock display -p '#{tmate_ssh}' 2>/dev/null || true)"
      if [[ -n "$TMATE_WEB" ]]; then
        printf '[agent %s] [TERMINAL_WEB] %s\n' "$(date -u +%H:%M:%S)" "$TMATE_WEB" >&2
        printf '[agent %s] [TERMINAL_SSH] %s\n' "$(date -u +%H:%M:%S)" "$TMATE_SSH" >&2
      fi
    fi

    cat <<WELCOME > /tmp/welcome.txt

================================================================================
  ⚡ AI Lab Agent — Interaktive Shell ⚡
================================================================================
  Arbeitsverzeichnis: $(pwd)
  Tools verfügbar:    opencode, git, gh, python3, bash, sudo, etc.

  Befehle:
    opencode                   -> OpenCode TUI starten
    opencode "<Anweisung>"     -> Agenten direkt beauftragen
    run-agent <issue_number>   -> Optional GitHub Issue ausführen

  Der Container bleibt aktiv, solange du im Terminal arbeitest.
  Bei Inaktivität schaltet er sich nach ${STANDBY_TIMEOUT}s automatisch ab.
================================================================================
WELCOME
    tmate -S /tmp/tmate/tmate.sock send-keys "clear; cat /tmp/welcome.txt" C-m 2>/dev/null || true
  fi

  ELAPSED=0
  CLIENT_CONNECTED=0
  touch /tmp/terminal_active

  while true; do
    TMATE_CLIENTS=0
    if command -v tmate >/dev/null 2>&1 && [[ -S "/tmp/tmate/tmate.sock" ]]; then
      TMATE_CLIENTS="$(tmate -S /tmp/tmate/tmate.sock list-clients 2>/dev/null | wc -l | xargs || echo 0)"
    fi

    BRIDGE_ACTIVE=0
    if [[ -f "/tmp/terminal_active" ]]; then
      LAST_MOD=$(stat -c %Y /tmp/terminal_active 2>/dev/null || date -r /tmp/terminal_active +%s 2>/dev/null || echo 0)
      NOW=$(date +%s)
      DIFF=$(( NOW - LAST_MOD ))
      if [[ "$DIFF" -lt 180 ]]; then
        BRIDGE_ACTIVE=1
      fi
    fi

    if [[ "$TMATE_CLIENTS" -gt 0 || "$BRIDGE_ACTIVE" -eq 1 ]]; then
      if [[ "$CLIENT_CONNECTED" -eq 0 ]]; then
        log "Client active in interactive terminal! Pausing standby countdown."
        CLIENT_CONNECTED=1
      fi
      ELAPSED=0
    else
      if [[ "$CLIENT_CONNECTED" -eq 1 ]]; then
        log "Client idle. Resuming standby countdown (${STANDBY_TIMEOUT}s)."
        CLIENT_CONNECTED=0
      fi
      ELAPSED=$((ELAPSED + 5))
      if [[ "$ELAPSED" -ge "$STANDBY_TIMEOUT" ]]; then
        log "Standby timeout (${STANDBY_TIMEOUT}s) reached with no active connection. Exiting."
        exit 0
      fi
    fi
    sleep 5
  done
  exit 0
fi

: "${ISSUE_NUMBER:?ISSUE_NUMBER is required}"
: "${GITHUB_REPO:?GITHUB_REPO is required (owner/name)}"
: "${GITHUB_TOKEN:?GITHUB_TOKEN or GitHub App credentials are required}"

# -----------------------------------------------------------------------------
# 1. Read Issue and Comments
# -----------------------------------------------------------------------------
log "Reading issue #${ISSUE_NUMBER} from ${GITHUB_REPO}"
if ! gh issue view "$ISSUE_NUMBER" --repo "$GITHUB_REPO" \
  --json number,title,body,author,labels,comments,state,url > "$ISSUE_JSON"; then
  log "Could not read issue #${ISSUE_NUMBER}. Check token permissions."
  exit 1
fi

python3 - "$ISSUE_JSON" > "$ISSUE_MD" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    issue = json.load(f)

author = (issue.get("author") or {}).get("login", "unknown")
labels = ", ".join(label["name"] for label in issue.get("labels", [])) or "none"
print(f"# Issue #{issue['number']}: {issue['title']}\n")
print(f"- URL: {issue.get('url', '')}")
print(f"- Author: @{author}")
print(f"- State: {issue.get('state', '')}")
print(f"- Labels: {labels}\n")
print("## Description\n")
print((issue.get("body") or "(no description)").strip())
comments = issue.get("comments") or []
if comments:
    print("\n## Conversation\n")
    for c in comments:
        who = (c.get("author") or {}).get("login", "unknown")
        created = c.get("createdAt", "")
        print(f"### @{who} ({created})\n")
        print((c.get("body") or "").strip())
        print()
PY

TITLE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["title"])' "$ISSUE_JSON")"
STATE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$ISSUE_JSON")"
log "Issue Title: ${TITLE} (State: ${STATE})"

if [[ "$STATE" == "CLOSED" ]]; then
  log "Issue #${ISSUE_NUMBER} is already closed. Skipping."
  exit 0
fi

add_label "ai:running"
remove_label "ai:failed"
remove_label "ai:needs-human"

# -----------------------------------------------------------------------------
# 2. Git setup & Branch creation
# -----------------------------------------------------------------------------
gh auth setup-git >/dev/null 2>&1 || true

# If not in git repo root, clone it
if [[ ! -d ".git" ]]; then
  CLONE_TARGET="/tmp/repo-${ISSUE_NUMBER}"
  rm -rf "$CLONE_TARGET"
  log "Cloning ${GITHUB_REPO} to ${CLONE_TARGET}..."
  gh repo clone "$GITHUB_REPO" "$CLONE_TARGET" -- --depth=50
  cd "$CLONE_TARGET"
  ln -sfn "$CLONE_TARGET" /workspace/repo 2>/dev/null || true
fi

git config user.name "AI Lab Agent"
git config user.email "ai-lab-agent@users.noreply.github.com"

git fetch origin --prune >/dev/null 2>&1 || true
if git show-ref --verify --quiet "refs/remotes/origin/${BRANCH}"; then
  log "Checking out existing branch ${BRANCH}"
  git checkout -B "$BRANCH" "origin/${BRANCH}" >/dev/null 2>&1
else
  log "Creating branch ${BRANCH} from origin/main"
  git checkout -B "$BRANCH" "origin/main" >/dev/null 2>&1
fi

# -----------------------------------------------------------------------------
# 3. Assemble Prompt
# -----------------------------------------------------------------------------
{
  cat <<EOF
You are the AI Lab autonomous engineer for GitHub issue #${ISSUE_NUMBER} in \`${GITHUB_REPO}\`.
Current branch: \`${BRANCH}\`.

## Operating Modes:
1. **Task Decomposition (Lead / Architect Mode)**:
   - If this issue is large, multifaceted, or contains multiple independent parts:
     Do NOT try to solve everything in one single run.
     Instead:
     a) Break the task down into clear, self-contained sub-issues.
     b) Create each sub-issue using GitHub CLI:
        \`gh issue create --repo ${GITHUB_REPO} --title "<Subtask title>" --body "Part of #${ISSUE_NUMBER}: <details>" --label "ai:task"\`
     c) Trigger processing for each subtask:
        \`gh workflow run ai-agent.yml --repo ${GITHUB_REPO} -f issue_number=<subtask_number>\`
     d) In this parent issue, post a summary comment listing all created sub-issues.
     e) If all sub-tasks are delegated and no immediate code changes are needed on this issue, close this issue or add \`ai:done\`.

2. **Implementation Mode (Focused Code Changes)**:
   - If this issue is a focused, actionable task:
     a) Implement the smallest correct change satisfying the requirements.
     b) Run tests or validation commands before committing.
     c) Commit on \`${BRANCH}\` with a clear message.
     d) Push: \`git push -u origin ${BRANCH}\`.
     e) Open a PR against \`main\`:
        \`gh pr create --repo ${GITHUB_REPO} --base main --head ${BRANCH} --title "AI: issue #${ISSUE_NUMBER} - ${TITLE}" --body "Closes #${ISSUE_NUMBER}"\`
     f) Merge the PR:
        \`gh pr merge --repo ${GITHUB_REPO} --squash --delete-branch --admin\`
     g) Comment with results and close the issue.

3. **Discussion / Blocker Mode**:
   - If clarification is needed or you are genuinely blocked:
     Leave a clear comment, add label \`ai:blocked\`, remove \`ai:task\`, and stop.

## Issue Details:
EOF
  cat "$ISSUE_MD"
} > "$PROMPT_FILE"

# -----------------------------------------------------------------------------
# 4. Run OpenCode with fallback & strict timeout
# -----------------------------------------------------------------------------
OPENCODE_TIMEOUT="${OPENCODE_TIMEOUT:-600s}"
MODEL_OK=0
IFS=',' read -r -a MODEL_LIST <<< "$MODELS"
for RAW_MODEL in "${MODEL_LIST[@]}"; do
  MODEL="$(printf '%s' "$RAW_MODEL" | xargs)"
  [[ -z "$MODEL" ]] && continue
  log "Running OpenCode with model: ${MODEL} (timeout: ${OPENCODE_TIMEOUT})"
  set +e
  if command -v tmux >/dev/null 2>&1; then
    # Run in a tmux session named 'opencode' so users can attach anytime via `tmux attach -t opencode`
    tmux kill-session -t opencode 2>/dev/null || true
    tmux new-session -d -s opencode "timeout ${OPENCODE_TIMEOUT} opencode run --standalone --auto --format default --session 'ses_issue_${ISSUE_NUMBER}' --model '${MODEL}' --title 'Issue #${ISSUE_NUMBER}: ${TITLE}' '$(cat "$PROMPT_FILE")' 2>&1 | tee /tmp/opencode-run.log; echo \$? > /tmp/opencode-exit"

    # Stream the output log in real-time to stdout/stderr for Cloud Logging
    ( tail -f -n 0 /tmp/opencode-run.log 2>/dev/null ) &
    TAIL_PID=$!

    while tmux has-session -t opencode 2>/dev/null; do
      sleep 1
    done
    kill "$TAIL_PID" 2>/dev/null || true
    EXIT_CODE=$(cat /tmp/opencode-exit 2>/dev/null || echo 1)
  else
    timeout "${OPENCODE_TIMEOUT}" opencode run --standalone --auto --format default \
        --session "ses_issue_${ISSUE_NUMBER}" \
        --model "$MODEL" \
        --title "Issue #${ISSUE_NUMBER}: ${TITLE}" \
        "$(cat "$PROMPT_FILE")" 2>&1 | tee /tmp/opencode-run.log
    EXIT_CODE=${PIPESTATUS[0]}
  fi
  set -e

  if [[ "$EXIT_CODE" -eq 0 ]]; then
    MODEL_OK=1
    break
  elif [[ "$EXIT_CODE" -eq 124 ]]; then
    log "Model ${MODEL} timed out after ${OPENCODE_TIMEOUT}."
  else
    log "Model ${MODEL} failed with exit code ${EXIT_CODE}."
  fi
done

if [[ "$MODEL_OK" -ne 1 ]]; then
  log "Notice: All models were attempted or OpenCode failed."
fi

# -----------------------------------------------------------------------------
# 5. Verify & Finalize (Safety Net)
# -----------------------------------------------------------------------------
# Check if issue was closed or planning completed
ISSUE_DATA="$(gh issue view "$ISSUE_NUMBER" --repo "$GITHUB_REPO" --json state,labels,comments 2>/dev/null || echo '{}')"
CURRENT_STATE="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("state", "OPEN"))' "$ISSUE_DATA" 2>/dev/null || echo OPEN)"
HAS_DECOMPOSITION="$(python3 -c '
import json,sys
data = json.loads(sys.argv[1])
comments = [c.get("body", "") for c in data.get("comments", [])]
text = " ".join(comments).lower()
print("true" if ("subtask" in text or "task decomposition" in text or "broken down" in text) else "false")
' "$ISSUE_DATA" 2>/dev/null || echo false)"

if [[ "$CURRENT_STATE" == "CLOSED" || "$HAS_DECOMPOSITION" == "true" ]]; then
  log "Issue #${ISSUE_NUMBER} planning/subtasks completed."
  gh issue close "$ISSUE_NUMBER" --repo "$GITHUB_REPO" >/dev/null 2>&1 || true
  add_label "ai:done"
  remove_label "ai:running"
  remove_label "ai:blocked"
  remove_label "ai:needs-human"
  remove_label "ai:failed"
  exit 0
fi

if ! git diff --quiet || ! git diff --cached --quiet; then
  git add -A
  git commit -m "AI: address issue #${ISSUE_NUMBER}" >/dev/null 2>&1 || true
fi

if git log --oneline "origin/main..HEAD" 2>/dev/null | grep -q .; then
  log "Pushing branch ${BRANCH}..."
  git push -u origin "$BRANCH" >/dev/null 2>&1 || log "Push failed"
fi

if [[ -n "$TEST_COMMAND" ]]; then
  log "Running tests: ${TEST_COMMAND}"
  if ! bash -lc "$TEST_COMMAND" >/tmp/test.log 2>&1; then
    comment "Tests failed for issue #${ISSUE_NUMBER}. Aborting auto-merge.

\`\`\`
$(tail -c 2500 /tmp/test.log)
\`\`\`"
    add_label "ai:failed"
    add_label "ai:needs-human"
    exit 1
  fi
fi

ISSUE_STATE="$(gh issue view "$ISSUE_NUMBER" --repo "$GITHUB_REPO" --json state --jq '.state' 2>/dev/null || echo OPEN)"
MERGED_PR="$(gh pr list --repo "$GITHUB_REPO" --state merged --search "issue #${ISSUE_NUMBER} in:title" --json number --jq '.[0].number // empty' 2>/dev/null || true)"

if [[ "$ISSUE_STATE" != "CLOSED" && -z "$MERGED_PR" ]]; then
  PR_NUMBER="$(gh pr list --repo "$GITHUB_REPO" --head "$BRANCH" --state open --json number --jq '.[0].number // empty' 2>/dev/null || true)"

  if [[ -z "$PR_NUMBER" ]] && git log --oneline "origin/main..HEAD" 2>/dev/null | grep -q .; then
    log "Creating PR..."
    gh pr create --repo "$GITHUB_REPO" --base main --head "$BRANCH" \
      --title "AI: issue #${ISSUE_NUMBER} - ${TITLE}" \
      --body "Closes #${ISSUE_NUMBER}

Automated change by AI agent." >/dev/null 2>&1 || true
    PR_NUMBER="$(gh pr list --repo "$GITHUB_REPO" --head "$BRANCH" --state open --json number --jq '.[0].number // empty' 2>/dev/null || true)"
  fi

  if [[ -n "$PR_NUMBER" ]]; then
    log "Merging PR #${PR_NUMBER}..."
    gh pr merge "$PR_NUMBER" --repo "$GITHUB_REPO" --squash --delete-branch --admin >/dev/null 2>&1 || true
    PR_STATE="$(gh pr view "$PR_NUMBER" --repo "$GITHUB_REPO" --json state --jq '.state' 2>/dev/null || echo OPEN)"
    if [[ "$PR_STATE" == "MERGED" ]]; then
      comment "Merged PR #${PR_NUMBER} for this issue. Branch deleted."
      add_label "ai:done"
      gh issue close "$ISSUE_NUMBER" --repo "$GITHUB_REPO" >/dev/null 2>&1 || true
      ISSUE_STATE="CLOSED"
    fi
  fi
fi

if [[ "$ISSUE_STATE" == "CLOSED" || -n "$MERGED_PR" ]]; then
  log "Issue #${ISSUE_NUMBER} completed successfully."
  add_label "ai:done"
  remove_label "ai:blocked"
  remove_label "ai:needs-human"
  remove_label "ai:failed"
  if [[ "${DEBUG_HOLD:-false}" == "true" ]]; then
    log "[DEBUG_HOLD] Keeping container alive for 15 minutes for interactive debugging session..."
    sleep 900
  fi
  exit 0
fi

log "Agent run ended without closing the issue."
add_label "ai:failed"
add_label "ai:needs-human"
# Keep ai:task so the task can be retried simply by removing ai:failed / ai:needs-human
if [[ "${DEBUG_HOLD:-false}" == "true" ]]; then
  log "[DEBUG_HOLD] Keeping failed container alive for 15 minutes for inspection..."
  sleep 900
fi
exit 1
