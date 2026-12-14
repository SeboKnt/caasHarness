variable "project_id" { type = string }
variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "log_retention_days" { type = number }
variable "budget_amount_usd" { type = number }
variable "billing_account" { type = string }
variable "budget_alert_thresholds" { type = list(number) }
variable "notification_email" {
  description = "Optional email for budget notifications. If empty, no email channel is created."
  type        = string
  default     = ""
}
