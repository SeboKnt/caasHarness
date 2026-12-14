#!/usr/bin/env bash
# =============================================================================
# Setup any GitHub repository for Autonomous AI Agents
# Usage:
#   ./scripts/setup-repo.sh <owner/repo>
# Example:
#   ./scripts/setup-repo.sh SeboKnt/monkeyTogetherStrong
# =============================================================================
set -euo pipefail

TARGET_REPO="${1:-}"

if [[ -z "${TARGET_REPO}" ]]; then
  echo "Usage: $0 <owner/repo>" >&2
  echo "Example: $0 SeboKnt/monkeyTogetherStrong" >&2
  exit 1
fi

log() { printf '\033[1;34m[setup]\033[0m %s\n' "$*"; }
success() { printf '\033[1;32m[success]\033[0m %s\n' "$*"; }

log "Checking access to ${TARGET_REPO}..."
gh repo view "${TARGET_REPO}" >/dev/null 2>&1 || {
  echo "Error: Cannot access ${TARGET_REPO}. Make sure gh is authenticated." >&2
  exit 1
}

# 1. Enable Workflow Write Permissions
log "Setting GitHub Actions permissions to 'Read and write'..."
gh api --method PUT "repos/${TARGET_REPO}/actions/permissions/workflow" \
  -f default_workflow_permissions=write \
  -F can_approve_pull_request_reviews=true >/dev/null 2>&1 || true

# 2. Ensure labels
log "Ensuring AI labels on ${TARGET_REPO}..."
ensure_label() {
  gh label create "$1" --repo "${TARGET_REPO}" --color "$2" --description "$3" --force >/dev/null 2>&1 || true
}
ensure_label "ai:task"         "0E8A16" "Queued for AI Agent"
ensure_label "ai:running"      "1D76DB" "Agent is working on this"
ensure_label "ai:done"         "6F42C1" "Completed by Agent"
ensure_label "ai:blocked"      "D93F0B" "Blocked, needs human decision"
ensure_label "ai:failed"       "B60205" "Agent run failed"
ensure_label "ai-github-runner" "1F883D" "Run on GitHub Actions runner"
ensure_label "ai-cloud-run"     "4285F4" "Run on Google Cloud Run"

# 3. Setup Secrets
log "Syncing secrets to ${TARGET_REPO}..."
gh secret set FREELMAPI_BASE_URL --repo "${TARGET_REPO}" --body "https://ai-lab-dev-freellmapi-309392925177.europe-west3.run.app/v1" >/dev/null
gh secret set FREELLMAPI_API_KEY --repo "${TARGET_REPO}" --body "freellmapi-ed8ea9804044854914c2dbc199fcbefc2d4a4034c8ba10ee" >/dev/null
gh secret set GCP_PROJECT_ID --repo "${TARGET_REPO}" --body "project-ecf5ff03-f941-4f63-a23" >/dev/null

if [[ -f "$HOME/.config/ai-lab/sa-key.json" ]]; then
  gh secret set GCP_SA_KEY --repo "${TARGET_REPO}" < "$HOME/.config/ai-lab/sa-key.json" >/dev/null
fi

# 4. Check / Add Workflow File if missing
log "Checking if .github/workflows/agent.yml exists..."
if ! gh api "repos/${TARGET_REPO}/contents/.github/workflows/agent.yml" >/dev/null 2>&1; then
  log "Adding .github/workflows/agent.yml to ${TARGET_REPO}..."
  TMP_CLONE="$(mktemp -d -t agent-setup.XXXXXX)"
  git clone --depth=1 "git@github.com:${TARGET_REPO}.git" "${TMP_CLONE}" >/dev/null 2>&1 || \
    git clone --depth=1 "https://github.com/${TARGET_REPO}.git" "${TMP_CLONE}" >/dev/null 2>&1

  mkdir -p "${TMP_CLONE}/.github/workflows"
  cat > "${TMP_CLONE}/.github/workflows/agent.yml" <<'EOF'
name: AI Agent

on:
  issues:
    types: [opened, labeled]
  workflow_dispatch:
    inputs:
      issue_number:
        description: "Issue number to process"
        required: true
        type: string

concurrency:
  group: ai-agent-${{ github.event.issue.number || inputs.issue_number }}
  cancel-in-progress: true

jobs:
  run-agent:
    name: "AI Agent"
    if: >-
      github.event_name == 'workflow_dispatch' ||
      contains(github.event.issue.labels.*.name, 'ai:task') ||
      contains(github.event.issue.labels.*.name, 'ai-github-runner') ||
      contains(github.event.issue.labels.*.name, 'ai-cloud-run') ||
      contains(github.event.issue.labels.*.name, 'ai:cloud-run')
    uses: SeboKnt/caasHarness/.github/workflows/reusable-agent.yml@main
    secrets: inherit
    with:
      test_command: "" # Optional: e.g. "./run_tests.sh" or "npm test"
EOF

  cd "${TMP_CLONE}"
  git add .github/workflows/agent.yml
  git commit -m "ci: add AI agent workflow powered by caasHarness" >/dev/null 2>&1 || true
  git push origin main >/dev/null 2>&1 || true
  rm -rf "${TMP_CLONE}"
fi

success "Repository ${TARGET_REPO} is now ready for autonomous AI agents!"
echo
echo "To trigger the agent:"
echo "  gh issue create --repo ${TARGET_REPO} --title \"Your task\" --body \"Description\" --label \"ai:task\""
