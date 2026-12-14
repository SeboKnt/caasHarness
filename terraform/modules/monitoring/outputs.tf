output "log_bucket_id" {
  value = google_logging_project_bucket_config.app_logs.id
}

output "budget_name" {
  value = var.budget_amount_usd > 0 ? google_billing_budget.monthly[0].name : null
}
