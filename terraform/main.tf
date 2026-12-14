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
  run_invoker_members = distinct(concat(
    var.freellm_invoker_members,
    ["serviceAccount:${module.security.service_accounts.agent}"],
  ))

  depends_on = [google_project_service.required, module.security]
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
