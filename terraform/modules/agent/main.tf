locals {
  common_labels = merge(var.labels, {
    environment = var.environment
    managed_by  = "terraform"
    system      = "ai-software-lab"
    component   = "agent"
  })
}

resource "google_cloud_run_v2_service" "dispatcher" {
  name     = "${var.name_prefix}-${var.environment}-dispatcher"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"
  labels   = local.common_labels

  lifecycle {
    ignore_changes = [
      client,
      client_version,
      scaling,
      template[0].containers[0].image,
    ]
  }

  template {
    service_account = var.dispatcher_service_account
    timeout         = "300s"

    scaling {
      min_instance_count = 0
      max_instance_count = 1
    }

    containers {
      image = var.dispatcher_image

      ports {
        container_port = 8080
      }

      env {
        name  = "GCP_PROJECT_ID"
        value = var.project_id
      }
      env {
        name  = "GCP_REGION"
        value = var.region
      }
      env {
        name  = "GITHUB_REPO"
        value = var.github_repo
      }
      env {
        name  = "AGENT_JOB_NAME"
        value = google_cloud_run_v2_job.agent.name
      }
      env {
        name  = "SCHEDULER_SA_EMAIL"
        value = var.scheduler_service_account
      }
      env {
        name  = "ALLOWED_INVOKER_EMAILS"
        value = join(",", var.dispatcher_invoker_emails)
      }
      env {
        name  = "MAX_STARTED_PER_TICK"
        value = tostring(var.max_started_per_tick)
      }
      env {
        name  = "MAX_CONCURRENT"
        value = tostring(var.max_concurrent_jobs)
      }
      env {
        name  = "STALE_RUNNING_MINUTES"
        value = tostring(var.stale_running_minutes)
      }
      env {
        name  = "AUTO_DISPATCH_ALL_ISSUES"
        value = "true"
      }
      env {
        name = "GITHUB_TOKEN"
        value_source {
          secret_key_ref {
            secret  = var.github_token_secret_id
            version = "latest"
          }
        }
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }
}

resource "google_cloud_run_v2_job" "agent" {
  name     = "${var.name_prefix}-${var.environment}-agent"
  location = var.region
  labels   = local.common_labels

  template {
    task_count  = 1
    parallelism = 1

    template {
      service_account = var.agent_service_account
      timeout         = "${var.agent_timeout_seconds}s"
      max_retries     = 0

      containers {
        image = var.agent_image

        env {
          name  = "GITHUB_REPO"
          value = var.github_repo
        }
        env {
          name  = "GCP_PROJECT_ID"
          value = var.project_id
        }
        env {
          name  = "GCP_REGION"
          value = var.region
        }
        env {
          name  = "FREELMAPI_BASE_URL"
          value = var.freellmapi_base_url
        }
        env {
          name  = "IAP_CLIENT_ID"
          value = var.iap_client_id
        }
        env {
          name  = "OPENCODE_MODELS"
          value = var.opencode_models
        }
        env {
          name  = "TEST_COMMAND"
          value = var.test_command
        }
        env {
          name = "GITHUB_TOKEN"
          value_source {
            secret_key_ref {
              secret  = var.github_token_secret_id
              version = "latest"
            }
          }
        }
        env {
          name = "FREELLMAPI_API_KEY"
          value_source {
            secret_key_ref {
              secret  = var.freellmapi_api_key_secret_id
              version = "latest"
            }
          }
        }
        env {
          name  = "GITHUB_APP_ID"
          value = "6211144"
        }
        env {
          name = "GITHUB_APP_PRIVATE_KEY"
          value_source {
            secret_key_ref {
              secret  = "ai-lab-github-app-private-key"
              version = "latest"
            }
          }
        }

        resources {
          limits = {
            cpu    = var.agent_cpu
            memory = var.agent_memory
          }
        }
      }
    }
  }
}

data "google_project" "current" {
  project_id = var.project_id
}

# IAP service agent must be able to invoke Cloud Run to forward authenticated traffic.
resource "google_cloud_run_v2_service_iam_member" "iap_service_agent_invoker" {
  count    = var.enable_iap ? 1 : 0
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_service.dispatcher.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:service-${data.google_project.current.number}@gcp-sa-iap.iam.gserviceaccount.com"
}

# Grant users and service accounts access through Identity-Aware Proxy.
resource "google_iap_web_cloud_run_service_iam_member" "iap_accessors" {
  for_each               = var.enable_iap ? toset(var.iap_accessor_members) : toset([])
  project                = var.project_id
  location               = var.region
  cloud_run_service_name = google_cloud_run_v2_service.dispatcher.name
  role                   = "roles/iap.httpsResourceAccessor"
  member                 = each.value
}

# Ensure Cloud Run service has IAP enabled via gcloud.
resource "terraform_data" "enable_iap" {
  count = var.enable_iap ? 1 : 0

  triggers_replace = [
    google_cloud_run_v2_service.dispatcher.id,
  ]

  provisioner "local-exec" {
    command = "gcloud run services update ${google_cloud_run_v2_service.dispatcher.name} --region=${var.region} --project=${var.project_id} --iap --quiet"
  }
}

# Bind custom external OAuth client to IAP if provided.
resource "terraform_data" "configure_iap_oauth" {
  count = var.enable_iap && var.iap_client_id != "" && var.iap_client_secret != "" ? 1 : 0

  triggers_replace = [
    var.iap_client_id,
    google_cloud_run_v2_service.dispatcher.id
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
      gcloud iap settings set "$tmpfile" --project=${var.project_id} --resource-type=cloud-run --region=${var.region} --service=${google_cloud_run_v2_service.dispatcher.name} --quiet
      rm -f "$tmpfile"
    EOT
  }
}

resource "google_cloud_run_v2_service_iam_member" "scheduler_invoker" {
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_service.dispatcher.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${var.scheduler_service_account}"
}

resource "google_cloud_run_v2_service_iam_member" "human_invoker" {
  for_each = toset(var.dispatcher_invoker_members)
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_service.dispatcher.name
  role     = "roles/run.invoker"
  member   = each.value
}

resource "google_cloud_scheduler_job" "dispatch" {
  name      = "${var.name_prefix}-${var.environment}-dispatch"
  region    = var.region
  schedule  = var.dispatch_schedule
  time_zone = var.scheduler_time_zone

  http_target {
    uri         = "${google_cloud_run_v2_service.dispatcher.uri}/tick"
    http_method = "POST"

    oidc_token {
      service_account_email = var.scheduler_service_account
    }
  }

  attempt_deadline = "300s"

  depends_on = [google_cloud_run_v2_service_iam_member.scheduler_invoker]
}
