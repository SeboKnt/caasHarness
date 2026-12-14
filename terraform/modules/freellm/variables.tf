variable "project_id" { type = string }
variable "region" { type = string }
variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "labels" { type = map(string) }
variable "encryption_key_secret_id" { type = string }
variable "image" {
  type    = string
  default = "ghcr.io/tashfeenahmed/freellmapi:latest"
}

variable "run_invoker_members" {
  description = "IAM members allowed to invoke FreeLLMAPI (e.g. serviceAccount:... or user:...)."
  type        = list(string)
  default     = []
}

variable "iap_accessor_members" {
  description = "IAM members allowed to access FreeLLMAPI through Identity-Aware Proxy (e.g. user:... or serviceAccount:...)."
  type        = list(string)
  default     = []
}

variable "enable_iap" {
  description = "Whether to enable Identity-Aware Proxy on the FreeLLMAPI Cloud Run service."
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
