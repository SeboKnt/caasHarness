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

data "google_project" "current" {
  project_id = var.project_id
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

# IAP service agent must be able to invoke Cloud Run to forward authenticated traffic.
resource "google_cloud_run_v2_service_iam_member" "iap_service_agent_invoker" {
  count    = var.enable_iap ? 1 : 0
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_service.freellmapi.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:service-${data.google_project.current.number}@gcp-sa-iap.iam.gserviceaccount.com"
}

# Grant users and service accounts access through Identity-Aware Proxy.
resource "google_iap_web_cloud_run_service_iam_member" "iap_accessors" {
  for_each               = var.enable_iap ? toset(var.iap_accessor_members) : toset([])
  project                = var.project_id
  location               = var.region
  cloud_run_service_name = google_cloud_run_v2_service.freellmapi.name
  role                   = "roles/iap.httpsResourceAccessor"
  member                 = each.value
}

# Ensure Cloud Run service has IAP enabled via gcloud.
resource "terraform_data" "enable_iap" {
  count = var.enable_iap ? 1 : 0

  triggers_replace = [
    google_cloud_run_v2_service.freellmapi.id,
  ]

  provisioner "local-exec" {
    command = "gcloud run services update ${google_cloud_run_v2_service.freellmapi.name} --region=${var.region} --project=${var.project_id} --iap --quiet"
  }
}

# Bind custom external OAuth client to IAP if provided.
resource "terraform_data" "configure_iap_oauth" {
  count = var.enable_iap && var.iap_client_id != "" && var.iap_client_secret != "" ? 1 : 0

  triggers_replace = [
    var.iap_client_id,
    google_cloud_run_v2_service.freellmapi.id
  ]

  provisioner "local-exec" {
    command = <<-EOT
      tmpfile=$(mktemp)
      cat <<EOF > "$tmpfile"
access_settings:
  oauth_settings:
    client_id: ${var.iap_client_id}
    client_secret: ${var.iap_client_secret}
EOF
      gcloud iap settings set "$tmpfile" --project=${var.project_id} --quiet
      gcloud iap settings set "$tmpfile" --project=${var.project_id} --resource-type=cloud-run --region=${var.region} --service=${google_cloud_run_v2_service.freellmapi.name} --quiet
      rm -f "$tmpfile"
    EOT
  }
}

resource "google_cloud_run_v2_service" "freellmapi" {
  name     = "${var.name_prefix}-${var.environment}-freellmapi"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"
  labels   = local.common_labels

  lifecycle {
    ignore_changes = [
      client,
      client_version,
      scaling,
    ]
  }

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
        name  = "PROXY_RATE_LIMIT_RPM"
        value = "0"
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
