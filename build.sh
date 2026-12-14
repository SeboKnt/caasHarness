#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Build and deploy the GitHub-issues + OpenCode AI Lab.
#
# This is the only setup command you need:
#
#   ./build.sh
#
# It is idempotent. It will:
#   1. enable the required APIs and create the base infrastructure
#   2. build and push the agent and dispatcher images (pinned by digest)
#   3. apply the full Terraform stack, removing the old orchestrator stack
#   4. create the GitHub labels
#   5. reset SeboKnt/monkeyTogetherStrong to the second commit
#   6. close every pull request and delete every non-main branch
#   7. optionally create a bootstrap issue, tick the dispatcher and wait for
#      the agent to merge its own PR (BOOTSTRAP=1)
#
# Requirements: gcloud (authenticated), docker, gh (authenticated), terraform.
# ---------------------------------------------------------------------------
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${ROOT_DIR}/terraform"
BUILD_DIR="${ROOT_DIR}/.build"
mkdir -p "${BUILD_DIR}"

log()  { printf '\033[1;34m[build]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn ]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

tfvar() {
  local key="$1"
  sed -n -E "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" \
    "${TF_DIR}/terraform.tfvars" | head -1
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
PROJECT_ID="${PROJECT_ID:-$(tfvar project_id)}"
REGION="${REGION:-$(tfvar region)}"
ENVIRONMENT="${ENVIRONMENT:-$(tfvar environment)}"
NAME_PREFIX="${NAME_PREFIX:-$(tfvar name_prefix)}"
GITHUB_REPO_RAW="${GITHUB_REPO:-$(tfvar github_repo)}"

[[ -n "${PROJECT_ID}" ]] || die "project_id is empty"
[[ -n "${REGION}" ]] || die "region is empty"
[[ -n "${GITHUB_REPO_RAW}" ]] || die "github_repo is empty"

REPO_SLUG="${GITHUB_REPO_RAW#https://github.com/}"
REPO_SLUG="${REPO_SLUG#http://github.com/}"
REPO_SLUG="${REPO_SLUG%.git}"

ARTIFACT_REPO="${ARTIFACT_REPO:-${NAME_PREFIX}-${ENVIRONMENT}-agents}"
REGISTRY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${ARTIFACT_REPO}"
TAG="${TAG:-$(date -u +%Y%m%d-%H%M%S)}"
AGENT_IMAGE="${REGISTRY}/agent:${TAG}"
DISPATCHER_IMAGE="${REGISTRY}/dispatcher:${TAG}"
TARGET_COMMIT="${TARGET_COMMIT:-d98f7c62fa1a1af1819ba5cc11a52a9bfbf20618}"
BOOTSTRAP="${BOOTSTRAP:-0}"
VERIFY_TIMEOUT_MINUTES="${VERIFY_TIMEOUT_MINUTES:-40}"

log "project=${PROJECT_ID} region=${REGION} repo=${REPO_SLUG}"
log "agent image=${AGENT_IMAGE}"
log "dispatcher image=${DISPATCHER_IMAGE}"

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
for tool in gcloud gh terraform python3 curl; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

gcloud auth print-access-token >/dev/null 2>&1 || die "gcloud is not authenticated"
gh auth status >/dev/null 2>&1 || die "gh is not authenticated"

gcloud config set project "${PROJECT_ID}" >/dev/null

# ---------------------------------------------------------------------------
# 1. Base infrastructure: APIs, service accounts, secrets, Artifact Registry
# ---------------------------------------------------------------------------
log "initialising Terraform"
terraform -chdir="${TF_DIR}" init -input=false -upgrade >/dev/null

# ---------------------------------------------------------------------------
# 1a. Release deletion protection on resources that are being retired
# ---------------------------------------------------------------------------
# The old stack set deletion_protection = true on its Cloud Run job and
# services. Terraform destroys resources that are no longer in the
# configuration (even during the targeted base apply), but the provider refuses
# while the state says true. Patch the state and bump the serial so
# `terraform state push` accepts it. The value only matters for resources that
# are about to disappear.
STATE_TMP="$(mktemp -t ai-lab-state.XXXXXX)"
terraform -chdir="${TF_DIR}" state pull >"${STATE_TMP}" 2>/dev/null || true
if [[ -s "${STATE_TMP}" ]]; then
  RELEASED="$(python3 - "${STATE_TMP}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as handle:
    try:
        state = json.load(handle)
    except json.JSONDecodeError:
        print(0)
        sys.exit(0)

released = 0
for resource in state.get("resources", []):
    if resource.get("type") not in {
        "google_cloud_run_v2_job",
        "google_cloud_run_v2_service",
        "google_cloud_run_service",
    }:
        continue
    for instance in resource.get("instances", []):
        attributes = instance.get("attributes")
        if attributes and attributes.get("deletion_protection") is True:
            attributes["deletion_protection"] = False
            released += 1

if released:
    state["serial"] = int(state.get("serial", 0)) + 1
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(state, handle)

print(released)
PY
)"
  if [[ "${RELEASED}" != "0" ]]; then
    log "releasing deletion protection on ${RELEASED} retiring Cloud Run resource(s)"
    terraform -chdir="${TF_DIR}" state push "${STATE_TMP}"
  fi
fi
rm -f "${STATE_TMP}"

log "applying base infrastructure (APIs, IAM, secrets, registry)"
terraform -chdir="${TF_DIR}" apply -input=false -auto-approve \
  -target=google_project_service.required \
  -target=module.security \
  -target=module.storage

# ---------------------------------------------------------------------------
# 2. Build and push images with Cloud Build (linux/amd64, no local Docker)
# ---------------------------------------------------------------------------
log "building agent image with Cloud Build"
gcloud builds submit --project "${PROJECT_ID}" --timeout=20m \
  --tag "${AGENT_IMAGE}" "${ROOT_DIR}/services/agent" --quiet

log "building dispatcher image with Cloud Build"
gcloud builds submit --project "${PROJECT_ID}" --timeout=20m \
  --tag "${DISPATCHER_IMAGE}" "${ROOT_DIR}/services/dispatcher" --quiet

image_digest() {
  gcloud artifacts docker images describe \
    --project "${PROJECT_ID}" \
    --format 'value(image_summary.digest)' "$1"
}

AGENT_DIGEST="$(image_digest "${AGENT_IMAGE}")"
DISPATCHER_DIGEST="$(image_digest "${DISPATCHER_IMAGE}")"
[[ -n "${AGENT_DIGEST}" ]] || die "could not resolve the agent image digest"
[[ -n "${DISPATCHER_DIGEST}" ]] || die "could not resolve the dispatcher image digest"

AGENT_PINNED="${REGISTRY}/agent@${AGENT_DIGEST}"
DISPATCHER_PINNED="${REGISTRY}/dispatcher@${DISPATCHER_DIGEST}"

log "agent digest=${AGENT_DIGEST}"
log "dispatcher digest=${DISPATCHER_DIGEST}"

cat > "${TF_DIR}/images.auto.tfvars" <<EOF
agent_image      = "${AGENT_PINNED}"
dispatcher_image = "${DISPATCHER_PINNED}"
EOF

# ---------------------------------------------------------------------------
# 3. Empty legacy buckets so Terraform can delete them
# ---------------------------------------------------------------------------
for addr in \
  module.storage.google_storage_bucket.artifacts \
  module.storage.google_storage_bucket.logs_archive; do
  if terraform -chdir="${TF_DIR}" state list 2>/dev/null | grep -qx "${addr}"; then
    bucket="$(terraform -chdir="${TF_DIR}" state show -no-color "${addr}" 2>/dev/null \
      | awk -F'"' '/^ *name /{print $2; exit}' || true)"
    if [[ -n "${bucket}" ]]; then
      log "emptying legacy bucket gs://${bucket}"
      gsutil -m rm -r "gs://${bucket}/**" >/dev/null 2>&1 || warn "could not empty gs://${bucket}"
    fi
  fi
done

# ---------------------------------------------------------------------------
# 3b. Release deletion protection on the resources that are about to go away
# ---------------------------------------------------------------------------
# The old stack set deletion_protection = true on its Cloud Run job and
# services. Those resources are no longer in the configuration, so Terraform
# will destroy them - but the provider refuses while the state says true.
# Patch the state (the value only matters for resources being deleted) and bump
# the serial so `terraform state push` accepts it.
STATE_TMP="$(mktemp -t ai-lab-state.XXXXXX)"
terraform -chdir="${TF_DIR}" state pull >"${STATE_TMP}"
RELEASED="$(python3 - "${STATE_TMP}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as handle:
    state = json.load(handle)

released = 0
for resource in state.get("resources", []):
    if resource.get("type") not in {
        "google_cloud_run_v2_job",
        "google_cloud_run_v2_service",
        "google_cloud_run_service",
    }:
        continue
    for instance in resource.get("instances", []):
        attributes = instance.get("attributes")
        if attributes and attributes.get("deletion_protection") is True:
            attributes["deletion_protection"] = False
            released += 1

if released:
    state["serial"] = int(state.get("serial", 0)) + 1
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(state, handle)

print(released)
PY
)"
if [[ "${RELEASED}" != "0" ]]; then
  log "releasing deletion protection on ${RELEASED} retiring Cloud Run resource(s)"
  terraform -chdir="${TF_DIR}" state push "${STATE_TMP}"
fi
rm -f "${STATE_TMP}"

# ---------------------------------------------------------------------------
# 4. Full apply: create the new stack, remove the old one
# ---------------------------------------------------------------------------
log "applying full stack (this removes the old orchestrator stack)"
terraform -chdir="${TF_DIR}" apply -input=false -auto-approve

DISPATCHER_URL="$(terraform -chdir="${TF_DIR}" output -raw dispatcher_url)"
AGENT_JOB_NAME="$(terraform -chdir="${TF_DIR}" output -raw agent_job_name)"
SCHEDULER_JOB_NAME="$(terraform -chdir="${TF_DIR}" output -raw scheduler_job_name)"
FREELMAPI_URL="$(terraform -chdir="${TF_DIR}" output -raw freellmapi_url)"
ARTIFACT_URL="$(terraform -chdir="${TF_DIR}" output -raw artifact_repository_url)"

log "dispatcher=${DISPATCHER_URL}"
log "agent job=${AGENT_JOB_NAME}"
log "scheduler=${SCHEDULER_JOB_NAME}"
log "freellmapi=${FREELMAPI_URL}"
log "registry=${ARTIFACT_URL}"

# Firestore is no longer used. Deletion is best-effort; the resource may have
# been left behind by the old stack.
if gcloud firestore databases describe --database='(default)' --project="${PROJECT_ID}" >/dev/null 2>&1; then
  log "deleting unused Firestore database"
  gcloud firestore databases delete --database='(default)' --project="${PROJECT_ID}" --quiet \
    >/dev/null 2>&1 || warn "could not delete Firestore (it may still hold data)"
fi

# ---------------------------------------------------------------------------
# 5. GitHub labels
# ---------------------------------------------------------------------------
log "ensuring GitHub labels"
ensure_label() {
  gh label create "$1" --repo "${REPO_SLUG}" --color "$2" --description "$3" --force >/dev/null
}
ensure_label "ai:task"         "0E8A16" "Queued for the OpenCode agent"
ensure_label "ai:running"      "1D76DB" "The agent is working on this issue"
ensure_label "ai:done"         "6F42C1" "Completed by the agent"
ensure_label "ai:blocked"      "D93F0B" "Blocked; needs a human decision"
ensure_label "ai:needs-human"  "FBCA04" "Agent stopped and asked for help"
ensure_label "ai:failed"       "B60205" "The agent run failed"

# ---------------------------------------------------------------------------
# 6. Reset the work repository to the second commit and clean it up
# ---------------------------------------------------------------------------
log "resetting ${REPO_SLUG} to ${TARGET_COMMIT}"
WORK_CLONE="${BUILD_DIR}/monkey"
rm -rf "${WORK_CLONE}"
gh repo clone "${REPO_SLUG}" "${WORK_CLONE}" -- --quiet

if ! git -C "${WORK_CLONE}" cat-file -e "${TARGET_COMMIT}^{commit}" 2>/dev/null; then
  die "commit ${TARGET_COMMIT} does not exist in ${REPO_SLUG}"
fi

# Close every open pull request first.
OPEN_PRS="$(gh pr list --repo "${REPO_SLUG}" --state open --json number --jq '.[].number')"
if [[ -n "${OPEN_PRS}" ]]; then
  log "closing $(printf '%s\n' "${OPEN_PRS}" | wc -l | tr -d ' ') open pull request(s)"
  while IFS= read -r pr; do
    [[ -z "${pr}" ]] && continue
    gh pr close "${pr}" --repo "${REPO_SLUG}" --delete-branch >/dev/null 2>&1 \
      || gh pr close "${pr}" --repo "${REPO_SLUG}" >/dev/null 2>&1 || true
  done <<< "${OPEN_PRS}"
fi

# Force main to the second commit.
git -C "${WORK_CLONE}" fetch --quiet origin "${TARGET_COMMIT}"
git -C "${WORK_CLONE}" push --force origin "${TARGET_COMMIT}:refs/heads/main"
git -C "${WORK_CLONE}" checkout --quiet -B main "${TARGET_COMMIT}"

# Delete every remote branch except main.
BRANCHES="$(git -C "${WORK_CLONE}" ls-remote --heads origin \
  | awk '{print $2}' | sed 's#refs/heads/##' | grep -vx 'main' || true)"
if [[ -n "${BRANCHES}" ]]; then
  log "deleting $(printf '%s\n' "${BRANCHES}" | wc -l | tr -d ' ') branch(es)"
  while IFS= read -r branch; do
    [[ -z "${branch}" ]] && continue
    git -C "${WORK_CLONE}" push --quiet origin --delete "${branch}" >/dev/null 2>&1 || true
  done <<< "${BRANCHES}"
fi

log "repository now at $(git -C "${WORK_CLONE}" rev-parse --short HEAD) with $(git -C "${WORK_CLONE}" ls-remote --heads origin | wc -l | tr -d ' ') branch(es)"

# ---------------------------------------------------------------------------
# 7. Optional end-to-end verification
# ---------------------------------------------------------------------------
if [[ "${BOOTSTRAP}" == "1" ]]; then
  log "creating bootstrap issue"
  ISSUE_URL="$(gh issue create --repo "${REPO_SLUG}" \
    --title "Document the issue-driven agent workflow in README.md" \
    --label "ai:task" \
    --body "Add a short section to README.md that explains the current workflow:

- Work is requested by opening a GitHub issue and adding the \`ai:task\` label.
- A Cloud Scheduler tick calls the private dispatcher.
- The dispatcher claims one issue and starts an OpenCode agent Cloud Run Job.
- The agent implements the change on \`ai/issue-<number>\`, runs the tests, opens a PR, merges it, comments here, and closes this issue.
- \`ai:running\`, \`ai:done\`, \`ai:blocked\`, \`ai:failed\`, and \`ai:needs-human\` describe the state.

Keep it under 20 lines. Do not change anything else.")"
  ISSUE_NUMBER="${ISSUE_URL##*/}"
  log "bootstrap issue #${ISSUE_NUMBER}: ${ISSUE_URL}"

  log "ticking the dispatcher"
  IDENTITY_TOKEN="$(gcloud auth print-identity-token --audiences="${DISPATCHER_URL}")"
  curl -fsS -X POST "${DISPATCHER_URL}/tick" \
    -H "Authorization: Bearer ${IDENTITY_TOKEN}" \
    -H "Content-Type: application/json" | python3 -m json.tool || warn "dispatcher tick failed"

  log "waiting up to ${VERIFY_TIMEOUT_MINUTES} minutes for the agent to close issue #${ISSUE_NUMBER}"
  deadline=$(( $(date +%s) + VERIFY_TIMEOUT_MINUTES * 60 ))
  while (( $(date +%s) < deadline )); do
    state="$(gh issue view "${ISSUE_NUMBER}" --repo "${REPO_SLUG}" --json state --jq '.state')"
    if [[ "${state}" == "CLOSED" ]]; then
      log "issue #${ISSUE_NUMBER} is closed; the end-to-end loop works"
      gh issue view "${ISSUE_NUMBER}" --repo "${REPO_SLUG}" --comments | tail -40
      break
    fi
    sleep 30
  done
  if [[ "${state:-OPEN}" != "CLOSED" ]]; then
    warn "issue #${ISSUE_NUMBER} is still open after ${VERIFY_TIMEOUT_MINUTES} minutes"
    warn "inspect: gcloud run jobs executions list --job ${AGENT_JOB_NAME} --region ${REGION}"
    warn "logs:    gcloud logging read 'resource.type=\"cloud_run_job\" AND resource.labels.job_name=\"${AGENT_JOB_NAME}\"' --limit 100"
    exit 1
  fi
fi

cat <<EOF

$(printf '\033[1;32m[done]\033[0m') Deployment complete.

  dispatcher        ${DISPATCHER_URL}
  agent job         ${AGENT_JOB_NAME}
  scheduler         ${SCHEDULER_JOB_NAME}
  freellmapi        ${FREELMAPI_URL}
  artifact registry ${ARTIFACT_URL}

Open a new issue at https://github.com/${REPO_SLUG}/issues/new and add the
ai:task label. The dispatcher picks it up within two minutes.

Local access to the private services:

  gcloud run services proxy ${NAME_PREFIX}-${ENVIRONMENT}-dispatcher --region ${REGION} --port 8081

Manual tick:

  TOKEN=\$(gcloud auth print-identity-token --audiences=${DISPATCHER_URL})
  curl -X POST ${DISPATCHER_URL}/tick -H "Authorization: Bearer \$TOKEN"

Agent logs:

  gcloud logging read 'resource.type="cloud_run_job" AND resource.labels.job_name="${AGENT_JOB_NAME}"' --limit 200 --format='value(textPayload)'
EOF
