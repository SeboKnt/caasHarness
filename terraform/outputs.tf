output "dispatcher_url" {
  description = "HTTPS URL of the private dispatcher Cloud Run service."
  value       = module.agent.dispatcher_url
}

output "agent_job_name" {
  description = "Cloud Run Job that runs one OpenCode agent per GitHub issue."
  value       = module.agent.agent_job_name
}

output "scheduler_job_name" {
  description = "Cloud Scheduler job that ticks the dispatcher."
  value       = module.agent.scheduler_job_name
}

output "artifact_repository_url" {
  description = "Artifact Registry Docker repository URL."
  value       = module.storage.artifact_repository_url
}

output "freellmapi_url" {
  description = "URL of the private FreeLLMAPI Cloud Run service."
  value       = module.freellm.service_url
}

output "service_accounts" {
  description = "Service account emails by role."
  value       = module.security.service_accounts
}

output "secret_ids" {
  description = "Secret Manager secret IDs (values are uploaded out of band)."
  value       = module.security.secret_ids
}
