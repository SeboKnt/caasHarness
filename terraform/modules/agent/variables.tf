variable "project_id" { type = string }
variable "region" { type = string }
variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "labels" { type = map(string) }

variable "github_repo" {
  description = "GitHub repository in owner/name form."
  type        = string
}

variable "agent_image" { type = string }
variable "dispatcher_image" { type = string }

variable "agent_service_account" { type = string }
variable "dispatcher_service_account" { type = string }
variable "scheduler_service_account" { type = string }

variable "github_token_secret_id" { type = string }
variable "freellmapi_api_key_secret_id" { type = string }

variable "freellmapi_base_url" {
  description = "OpenAI-compatible base URL, including /v1."
  type        = string
}

variable "opencode_models" {
  description = "Comma-separated OpenCode model fallback chain."
  type        = string
  default     = "fusion"
}

variable "test_command" {
  description = "Optional command the entrypoint runs after the agent; empty disables it."
  type        = string
  default     = ""
}

variable "agent_timeout_seconds" {
  type    = number
  default = 3300
}

variable "agent_cpu" {
  type    = string
  default = "2"
}

variable "agent_memory" {
  type    = string
  default = "4Gi"
}

variable "dispatch_schedule" {
  type    = string
  default = "*/2 * * * *"
}

variable "scheduler_time_zone" {
  type    = string
  default = "Etc/UTC"
}

variable "max_started_per_tick" {
  type    = number
  default = 2
}

variable "max_concurrent_jobs" {
  type    = number
  default = 2
}

variable "stale_running_minutes" {
  type    = number
  default = 90
}

variable "dispatcher_invoker_members" {
  description = "IAM members allowed to invoke the dispatcher manually (e.g. user:you@example.com)."
  type        = list(string)
  default     = []
}

variable "dispatcher_invoker_emails" {
  description = "Email addresses the dispatcher accepts in OIDC tokens."
  type        = list(string)
  default     = []
}

variable "enable_iap" {
  description = "Enable Identity-Aware Proxy on the dispatcher Cloud Run service."
  type        = bool
  default     = true
}

variable "iap_client_id" {
  description = "Custom OAuth client ID for external IAP access."
  type        = string
  default     = ""
}

variable "iap_client_secret" {
  description = "Custom OAuth client secret for external IAP access."
  type        = string
  default     = ""
  sensitive   = true
}

variable "iap_accessor_members" {
  description = "IAM members allowed to access the dispatcher through Identity-Aware Proxy."
  type        = list(string)
  default     = []
}
