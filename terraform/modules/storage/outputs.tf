output "artifact_repository_id" {
  value = google_artifact_registry_repository.agents.repository_id
}

output "artifact_repository_url" {
  value = "${google_artifact_registry_repository.agents.location}-docker.pkg.dev/${google_artifact_registry_repository.agents.project}/${google_artifact_registry_repository.agents.repository_id}"
}
