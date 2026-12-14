output "service_accounts" {
  description = "Service account emails by role."
  value = {
    agent      = google_service_account.agent.email
    dispatcher = google_service_account.dispatcher.email
    scheduler  = google_service_account.scheduler.email
  }
}

output "secret_ids" {
  description = "Secret Manager secret IDs (not values)."
  value       = { for k, v in google_secret_manager_secret.secrets : k => v.secret_id }
}

output "secret_resource_ids" {
  description = "Secret Manager resource IDs for Cloud Run secret references."
  value       = { for k, v in google_secret_manager_secret.secrets : k => v.id }
}
