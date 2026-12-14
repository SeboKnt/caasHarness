resource "google_logging_project_bucket_config" "app_logs" {
  project        = var.project_id
  location       = "global"
  retention_days = var.log_retention_days
  bucket_id      = "${var.name_prefix}-${var.environment}-app-logs"
  description    = "Application log bucket for the AI Lab"
}

resource "google_monitoring_notification_channel" "email" {
  count        = var.notification_email != "" ? 1 : 0
  display_name = "AI Lab Ops Email"
  type         = "email"
  labels = {
    email_address = var.notification_email
  }
}

resource "google_billing_budget" "monthly" {
  count           = var.budget_amount_usd > 0 ? 1 : 0
  billing_account = var.billing_account
  display_name    = "${var.name_prefix}-${var.environment}-monthly-budget"

  amount {
    specified_amount {
      currency_code = "USD"
      units         = tostring(floor(var.budget_amount_usd))
      nanos         = floor((var.budget_amount_usd - floor(var.budget_amount_usd)) * 1000000000)
    }
  }

  dynamic "threshold_rules" {
    for_each = var.budget_alert_thresholds
    content {
      threshold_percent = threshold_rules.value
      spend_basis       = "CURRENT_SPEND"
    }
  }

  all_updates_rule {
    monitoring_notification_channels = var.notification_email != "" ? [google_monitoring_notification_channel.email[0].name] : []
    disable_default_iam_recipients   = false
  }
}
