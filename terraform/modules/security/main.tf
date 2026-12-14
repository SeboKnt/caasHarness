locals {
  common_labels = merge(var.labels, {
    environment = var.environment
    managed_by  = "terraform"
    system      = "ai-software-lab"
  })

  # Secret containers only. Values are uploaded out-of-band (gcloud/CI) unless
  # create_secret_versions=true.
  secrets = {
    "freellmapi-api-key"        = "API key for the FreeLLMAPI router"
    "github-token"              = "GitHub token for issues, branches and PRs"
    "freellmapi-encryption-key" = "Encryption key for FreeLLMAPI data at rest"
  }
}

resource "google_service_account" "agent" {
  account_id   = "${var.name_prefix}-${var.environment}-agent"
  display_name = "AI Lab OpenCode agent job"
  description  = "Runs one OpenCode agent container per GitHub issue."
}

resource "google_service_account" "dispatcher" {
  account_id   = "${var.name_prefix}-${var.environment}-dispatch"
  display_name = "AI Lab issue dispatcher"
  description  = "Lists GitHub issues and starts agent job executions."
}

resource "google_service_account" "scheduler" {
  account_id   = "${var.name_prefix}-${var.environment}-sched"
  display_name = "AI Lab Cloud Scheduler invoker"
  description  = "Invokes the dispatcher on a schedule."
}

resource "google_secret_manager_secret" "secrets" {
  for_each  = local.secrets
  secret_id = "${var.name_prefix}-${var.environment}-${each.key}"
  labels    = local.common_labels

  replication {
    auto {}
  }
}

locals {
  secret_values = {
    "freellmapi-api-key"        = var.freellmapi_api_key
    "github-token"              = var.github_token
    "freellmapi-encryption-key" = var.freellmapi_encryption_key
  }
}

resource "google_secret_manager_secret_version" "versions" {
  for_each    = var.create_secret_versions ? local.secret_values : {}
  secret      = google_secret_manager_secret.secrets[each.key].id
  secret_data = each.value
}

# Agent runtime: write logs/metrics, pull the image, read its secrets.
resource "google_project_iam_member" "agent_roles" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/artifactregistry.reader",
  ])
  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.agent.email}"
}

# Dispatcher: list executions and start the agent job with env overrides.
resource "google_project_iam_member" "dispatcher_roles" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/run.jobsExecutorWithOverrides",
    "roles/run.viewer",
  ])
  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.dispatcher.email}"
}

resource "google_service_account_iam_member" "dispatcher_can_run_agent" {
  service_account_id = google_service_account.agent.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.dispatcher.email}"
}

# The job generates a Cloud Run ID token for FreeLLMAPI from the metadata
# server. Granting the SA permission on itself keeps that explicit.
resource "google_service_account_iam_member" "agent_can_sign_self" {
  service_account_id = google_service_account.agent.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.agent.email}"
}

resource "google_secret_manager_secret_iam_member" "agent_secret_access" {
  for_each = toset([
    "freellmapi-api-key",
    "github-token",
  ])
  secret_id = google_secret_manager_secret.secrets[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.agent.email}"
}

resource "google_secret_manager_secret_iam_member" "dispatcher_secret_access" {
  secret_id = google_secret_manager_secret.secrets["github-token"].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.dispatcher.email}"
}

# Cloud Scheduler mints an OIDC token for the scheduler service account, so its
# service agent needs Token Creator on that account.
data "google_project" "current" {
  project_id = var.project_id
}

resource "google_service_account_iam_member" "scheduler_agent_token_creator" {
  service_account_id = google_service_account.scheduler.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:service-${data.google_project.current.number}@gcp-sa-cloudscheduler.iam.gserviceaccount.com"
}
