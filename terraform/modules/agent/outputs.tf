output "dispatcher_url" {
  value = google_cloud_run_v2_service.dispatcher.uri
}

output "agent_job_name" {
  value = google_cloud_run_v2_job.agent.name
}

output "scheduler_job_name" {
  value = google_cloud_scheduler_job.dispatch.name
}
