locals {
  common_labels = merge(var.labels, {
    environment = var.environment
    managed_by  = "terraform"
    system      = "ai-software-lab"
    component   = "freellmapi"
  })
}

resource "random_id" "suffix" {
  byte_length = 3
}

resource "google_service_account" "freellm" {
  account_id   = "${var.name_prefix}-${var.environment}-freellm"
  display_name = "FreeLLMAPI Cloud Run service account"
}

resource "google_storage_bucket" "data" {
  name                        = "${var.name_prefix}-${var.environment}-freellm-data-${random_id.suffix.hex}"
  location                    = var.region
  uniform_bucket_level_access = true
  force_destroy               = false
  labels                      = local.common_labels
}

resource "google_storage_bucket_iam_member" "data_access" {
  bucket = google_storage_bucket.data.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.freellm.email}"
}

resource "google_secret_manager_secret_iam_member" "encryption_key_access" {
  secret_id = var.encryption_key_secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.freellm.email}"
}

# Private Cloud Run service: callers need run.invoker. The agent job and the
# owner's Google account are the only intended callers.
resource "google_cloud_run_v2_service_iam_member" "invokers" {
  for_each = toset(var.run_invoker_members)
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_service.freellmapi.name
  role     = "roles/run.invoker"
  member   = each.value
}

resource "google_cloud_run_v2_service" "freellmapi" {
  name     = "${var.name_prefix}-${var.environment}-freellmapi"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"
  labels   = local.common_labels

  template {
    service_account = google_service_account.freellm.email
    timeout         = "300s"

    scaling {
      min_instance_count = 0
      max_instance_count = 2
    }

    containers {
      image = var.image

      ports {
        container_port = 3001
      }

      env {
        name  = "NODE_ENV"
        value = "production"
      }

      env {
        name = "ENCRYPTION_KEY"
        value_source {
          secret_key_ref {
            secret  = var.encryption_key_secret_id
            version = "latest"
          }
        }
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
        cpu_idle = true
      }

      volume_mounts {
        name       = "data"
        mount_path = "/app/server/data"
      }

      startup_probe {
        http_get {
          path = "/api/ping"
          port = 3001
        }
        initial_delay_seconds = 10
        timeout_seconds       = 5
        period_seconds        = 10
        failure_threshold     = 10
      }

      liveness_probe {
        http_get {
          path = "/api/ping"
          port = 3001
        }
        period_seconds    = 30
        timeout_seconds   = 5
        failure_threshold = 3
      }
    }

    volumes {
      name = "data"
      gcs {
        bucket    = google_storage_bucket.data.name
        read_only = false
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }
}
