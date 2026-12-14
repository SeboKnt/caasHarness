variable "project_id" {
  description = "Google Cloud project ID."
  type        = string
}

variable "region" {
  description = "Default region for regional resources (Frankfurt = europe-west3)."
  type        = string
  default     = "europe-west3"
}

variable "environment" {
  description = "Environment name (dev, staging, prod)."
  type        = string
  default     = "dev"
}

variable "name_prefix" {
  description = "Prefix used for resource names."
  type        = string
  default     = "ai-lab"
}

variable "labels" {
  description = "Common labels applied to supported resources."
  type        = map(string)
  default     = {}
}

variable "enable_apis" {
  description = "Enable the required Google Cloud APIs in the project."
  type        = bool
  default     = true
}

variable "artifact_repo_location" {
  description = "Artifact Registry location for the agent and dispatcher images."
  type        = string
  default     = "europe-west3"
}

# ---------------------------------------------------------------------------
# Application images. `build.sh` writes these into images.auto.tfvars after it
# pushes the images, pinned by digest.
# ---------------------------------------------------------------------------
variable "agent_image" {
  description = "Full image reference for the OpenCode agent Cloud Run Job."
  type        = string
  default     = ""
}

variable "dispatcher_image" {
  description = "Full image reference for the issue dispatcher Cloud Run service."
  type        = string
  default     = ""
}

variable "freellmapi_image" {
  description = "Container image for the FreeLLMAPI model gateway."
  type        = string
  default     = "ghcr.io/tashfeenahmed/freellmapi:latest"
}

# ---------------------------------------------------------------------------
# GitHub
# ---------------------------------------------------------------------------
variable "github_repo" {
  description = "GitHub repository in owner/name form (a full URL is also accepted)."
  type        = string
}

variable "freellmapi_base_url" {
  description = "OpenAI-compatible base URL (including /v1). Leave empty to use the deployed FreeLLMAPI service URL + /v1."
  type        = string
  default     = ""
}

variable "freellm_invoker_members" {
  description = "IAM members allowed to invoke FreeLLMAPI, e.g. [\"user:you@gmail.com\"]. The agent service account is always added."
  type        = list(string)
  default     = []
}

variable "freellm_enable_iap" {
  description = "Enable Identity-Aware Proxy on FreeLLMAPI for browser access with Google account."
  type        = bool
  default     = true
}

variable "freellm_iap_client_id" {
  description = "Custom OAuth client ID for external IAP access."
  type        = string
  default     = ""
}

variable "freellm_iap_client_secret" {
  description = "Custom OAuth client secret for external IAP access."
  type        = string
  default     = ""
  sensitive   = true
}

# ---------------------------------------------------------------------------
# Agent and dispatcher behaviour
# ---------------------------------------------------------------------------
variable "opencode_models" {
  description = "Comma-separated OpenCode model fallback chain in provider/model form, e.g. \"freellmapi/fusion,freellmapi/auto\"."
  type        = string
  default     = "freellmapi/fusion"
}

variable "test_command" {
  description = "Optional command the agent entrypoint runs after the model run. Empty disables the safety-net test run."
  type        = string
  default     = ""
}

variable "agent_timeout_seconds" {
  description = "Maximum runtime of one agent job execution. Keep at or below the 60 minute Cloud Run Job limit."
  type        = number
  default     = 3300
}

variable "agent_cpu" {
  description = "CPU limit for the agent job container."
  type        = string
  default     = "2"
}

variable "agent_memory" {
  description = "Memory limit for the agent job container."
  type        = string
  default     = "4Gi"
}

variable "dispatch_schedule" {
  description = "Cron schedule for the dispatcher tick."
  type        = string
  default     = "*/2 * * * *"
}

variable "scheduler_time_zone" {
  description = "Time zone for Cloud Scheduler."
  type        = string
  default     = "Etc/UTC"
}

variable "max_started_per_tick" {
  description = "Maximum number of agent jobs started by a single dispatcher tick."
  type        = number
  default     = 2
}

variable "max_concurrent_jobs" {
  description = "Maximum number of simultaneously running agent jobs."
  type        = number
  default     = 2
}

variable "stale_running_minutes" {
  description = "Release an ai:running claim after this many minutes so a crashed job cannot block an issue forever."
  type        = number
  default     = 90
}

variable "dispatcher_invoker_members" {
  description = "IAM members allowed to invoke the dispatcher manually, e.g. [\"user:you@gmail.com\"]."
  type        = list(string)
  default     = []
}

variable "dispatcher_invoker_emails" {
  description = "Email addresses the dispatcher accepts in OIDC tokens (in addition to the scheduler service account)."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Observability and budget
# ---------------------------------------------------------------------------
variable "log_retention_days" {
  description = "Log bucket retention in days."
  type        = number
  default     = 30
}

variable "budget_amount_usd" {
  description = "Monthly budget amount in USD. Set to 0 to disable the budget."
  type        = number
  default     = 0
}

variable "billing_account" {
  description = "Billing account ID. Required only when budget_amount_usd > 0."
  type        = string
  default     = ""
}

variable "budget_alert_thresholds" {
  description = "Budget alert thresholds as fractions of the budget."
  type        = list(number)
  default     = [0.5, 0.8, 0.95, 1.0]
}

# ---------------------------------------------------------------------------
# Secrets. Keep create_secret_versions = false and upload values directly to
# Secret Manager; the bootstrap script does this for you.
# ---------------------------------------------------------------------------
variable "create_secret_versions" {
  description = "Store secret values in Terraform state. Keep false and upload values directly to Secret Manager."
  type        = bool
  default     = false
}

variable "freellmapi_api_key" {
  description = "Initial FreeLLMAPI unified API key. Prefer creating the version directly in Secret Manager."
  type        = string
  default     = ""
  sensitive   = true
}

variable "github_token" {
  description = "GitHub token with repo scope used by the agent and dispatcher."
  type        = string
  default     = ""
  sensitive   = true
}

variable "freellmapi_encryption_key" {
  description = "FreeLLMAPI ENCRYPTION_KEY."
  type        = string
  default     = ""
  sensitive   = true
}

# ---------------------------------------------------------------------------
# GKE Always Free Cluster & VPC
# ---------------------------------------------------------------------------
variable "gke_region" {
  description = "Region for GKE VPC subnet. Note: GCP Compute Engine Always Free tier for e2-micro is available in us-central1, us-west1, or us-east1."
  type        = string
  default     = "us-central1"
}

variable "gke_zone" {
  description = "Zone for GKE zonal cluster. Zonal cluster management fee is covered 100% by GCP monthly $74.40 free credit."
  type        = string
  default     = "us-central1-a"
}

variable "gke_machine_type" {
  description = "Machine type for the GKE node. e2-micro is part of GCP Always Free tier."
  type        = string
  default     = "e2-micro"
}

variable "gke_disk_size_gb" {
  description = "Disk size in GB for the GKE node. GCP Always Free tier covers up to 30 GB standard persistent disk."
  type        = number
  default     = 30
}

variable "gke_disk_type" {
  description = "Disk type for the GKE node. Must be pd-standard for Always Free tier."
  type        = string
  default     = "pd-standard"
}

variable "gke_node_count" {
  description = "Number of worker nodes in the pool. 1 node of e2-micro stays within Always Free tier limits."
  type        = number
  default     = 1
}

variable "gke_deletion_protection" {
  description = "Whether deletion protection is enabled on the GKE cluster."
  type        = bool
  default     = false
}
