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
