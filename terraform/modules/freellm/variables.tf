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
