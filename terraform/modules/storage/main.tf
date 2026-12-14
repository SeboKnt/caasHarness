locals {
  common_labels = merge(var.labels, {
    environment = var.environment
    managed_by  = "terraform"
    system      = "ai-software-lab"
  })
}

resource "google_artifact_registry_repository" "agents" {
  location      = var.artifact_repo_location
  repository_id = "${var.name_prefix}-${var.environment}-agents"
  description   = "OpenCode agent and dispatcher container images"
  format        = "DOCKER"
  labels        = local.common_labels

  cleanup_policies {
    id     = "keep-recent"
    action = "KEEP"
    most_recent_versions {
      keep_count = 10
    }
  }
}

resource "google_artifact_registry_repository_iam_member" "readers" {
  for_each   = toset(var.artifact_repo_reader_members)
  project    = google_artifact_registry_repository.agents.project
  location   = google_artifact_registry_repository.agents.location
  repository = google_artifact_registry_repository.agents.name
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${each.value}"
}

resource "google_artifact_registry_repository_iam_member" "writers" {
  for_each   = toset(var.artifact_repo_writer_members)
  project    = google_artifact_registry_repository.agents.project
  location   = google_artifact_registry_repository.agents.location
  repository = google_artifact_registry_repository.agents.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${each.value}"
}
