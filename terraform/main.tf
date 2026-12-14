locals {
  common_labels = merge(var.labels, {
    environment = var.environment
    system      = "ai-software-lab"
    managed_by  = "terraform"
  })

  # Accept "owner/name", a GitHub URL, and an optional .git suffix.
  github_repo_slug = trimsuffix(
    trimprefix(
      trimprefix(var.github_repo, "https://github.com/"),
      "http://github.com/"
    ),
    ".git"
  )

  required_apis = [
    "run.googleapis.com",
    "cloudbuild.googleapis.com",
    "artifactregistry.googleapis.com",
    "cloudscheduler.googleapis.com",
    "secretmanager.googleapis.com",
    "iamcredentials.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "cloudbilling.googleapis.com",
    "billingbudgets.googleapis.com",
    "iam.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "serviceusage.googleapis.com",
    "sts.googleapis.com",
    "iap.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
  ]
}

resource "google_project_service" "required" {
  for_each = var.enable_apis ? toset(local.required_apis) : toset([])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

data "google_project" "current" {
  project_id = var.project_id
}

module "security" {
  source                    = "./modules/security"
  project_id                = var.project_id
  name_prefix               = var.name_prefix
  environment               = var.environment
  labels                    = local.common_labels
  create_secret_versions    = var.create_secret_versions
  freellmapi_api_key        = var.freellmapi_api_key
  github_token              = var.github_token
  freellmapi_encryption_key = var.freellmapi_encryption_key

  depends_on = [google_project_service.required]
}

module "storage" {
  source                 = "./modules/storage"
  project_id             = var.project_id
  region                 = var.region
  name_prefix            = var.name_prefix
  environment            = var.environment
  labels                 = local.common_labels
  artifact_repo_location = var.artifact_repo_location
  artifact_repo_reader_members = [
    module.security.service_accounts.agent,
  ]
  artifact_repo_writer_members = [
    "${data.google_project.current.number}@cloudbuild.gserviceaccount.com",
  ]

  depends_on = [google_project_service.required]
}

module "freellm" {
  source                   = "./modules/freellm"
  project_id               = var.project_id
  region                   = var.region
  name_prefix              = var.name_prefix
  environment              = var.environment
  labels                   = local.common_labels
  image                    = var.freellmapi_image
  encryption_key_secret_id = module.security.secret_resource_ids["freellmapi-encryption-key"]
  enable_iap               = var.freellm_enable_iap
  iap_client_id            = var.freellm_iap_client_id
  iap_client_secret        = var.freellm_iap_client_secret
  run_invoker_members = distinct(concat(
    var.freellm_invoker_members,
    ["serviceAccount:${module.security.service_accounts.agent}"],
  ))
  iap_accessor_members = distinct(concat(
    var.freellm_invoker_members,
    [
      "serviceAccount:${module.security.service_accounts.agent}",
      "serviceAccount:${module.security.service_accounts.dispatcher}",
    ],
  ))

  depends_on = [google_project_service.required, module.security]
}

# ---------------------------------------------------------------------------
# Sanity check: Ensure IAP OAuth credentials are documented & set if IAP is on
# ---------------------------------------------------------------------------
check "iap_credentials_configured" {
  assert {
    condition     = !var.freellm_enable_iap || (var.freellm_iap_client_id != "" && var.freellm_iap_client_secret != "")
    error_message = "Identity-Aware Proxy (IAP) is enabled, but freellm_iap_client_id or freellm_iap_client_secret is not set. Browser logins for external Google accounts (@gmail.com) will fail at OAuth consent. See docs/IAP_SETUP.md for the 2-minute setup guide."
  }
}

module "agent" {
  source                       = "./modules/agent"
  project_id                   = var.project_id
  region                       = var.region
  name_prefix                  = var.name_prefix
  environment                  = var.environment
  labels                       = local.common_labels
  github_repo                  = local.github_repo_slug
  agent_image                  = var.agent_image
  dispatcher_image             = var.dispatcher_image
  agent_service_account        = module.security.service_accounts.agent
  dispatcher_service_account   = module.security.service_accounts.dispatcher
  scheduler_service_account    = module.security.service_accounts.scheduler
  github_token_secret_id       = module.security.secret_resource_ids["github-token"]
  freellmapi_api_key_secret_id = module.security.secret_resource_ids["freellmapi-api-key"]
  freellmapi_base_url          = var.freellmapi_base_url != "" ? var.freellmapi_base_url : "${module.freellm.service_url}/v1"
  opencode_models              = var.opencode_models
  test_command                 = var.test_command
  agent_timeout_seconds        = var.agent_timeout_seconds
  agent_cpu                    = var.agent_cpu
  agent_memory                 = var.agent_memory
  dispatch_schedule            = var.dispatch_schedule
  scheduler_time_zone          = var.scheduler_time_zone
  max_started_per_tick         = var.max_started_per_tick
  max_concurrent_jobs          = var.max_concurrent_jobs
  stale_running_minutes        = var.stale_running_minutes
  dispatcher_invoker_members   = var.dispatcher_invoker_members
  dispatcher_invoker_emails    = var.dispatcher_invoker_emails
  enable_iap                   = var.freellm_enable_iap
  iap_client_id                = var.freellm_iap_client_id
  iap_client_secret            = var.freellm_iap_client_secret
  iap_accessor_members         = distinct(concat(
    var.dispatcher_invoker_members,
    [
      "serviceAccount:${module.security.service_accounts.scheduler}",
    ],
  ))

  depends_on = [google_project_service.required, module.freellm, module.storage]
}

module "monitoring" {
  source                  = "./modules/monitoring"
  project_id              = var.project_id
  name_prefix             = var.name_prefix
  environment             = var.environment
  log_retention_days      = var.log_retention_days
  budget_amount_usd       = var.budget_amount_usd
  billing_account         = var.billing_account
  budget_alert_thresholds = var.budget_alert_thresholds
  notification_email      = ""

  depends_on = [google_project_service.required]
}

module "gke" {
  source                  = "./modules/gke"
  project_id              = var.project_id
  name_prefix             = var.name_prefix
  environment             = var.environment
  labels                  = local.common_labels
  gke_region              = var.gke_region
  gke_zone                = var.gke_zone
  gke_machine_type        = var.gke_machine_type
  gke_disk_size_gb        = var.gke_disk_size_gb
  gke_disk_type           = var.gke_disk_type
  gke_node_count          = var.gke_node_count
  gke_deletion_protection = var.gke_deletion_protection

  depends_on = [google_project_service.required]
}
