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

output "iap_browser_login_info" {
  description = "Status of Identity-Aware Proxy (IAP) browser login."
  value       = var.freellm_iap_client_id != "" ? "ACTIVE: IAP is secured with OAuth Client ID ${var.freellm_iap_client_id}. Browser login for ${join(", ", var.freellm_invoker_members)} is ready at ${module.freellm.service_url}." : "MANUAL SETUP REQUIRED: For direct browser login without localhost proxy, follow docs/IAP_SETUP.md to configure freellm_iap_client_id and freellm_iap_client_secret."
}

output "gke_cluster_name" {
  description = "Name of the GKE cluster."
  value       = module.gke.cluster_name
}

output "gke_cluster_endpoint" {
  description = "Endpoint for connecting to the GKE cluster master."
  value       = module.gke.cluster_endpoint
}

output "gke_network_name" {
  description = "Name of the VPC network hosting the GKE cluster."
  value       = module.gke.network_name
}

output "gke_subnetwork_name" {
  description = "Name of the subnetwork hosting the GKE cluster."
  value       = module.gke.subnetwork_name
}
