output "service_url" { value = google_cloud_run_v2_service.freellmapi.uri }
output "service_name" { value = google_cloud_run_v2_service.freellmapi.name }
output "data_bucket_name" { value = google_storage_bucket.data.name }

output "service_account_email" { value = google_service_account.freellm.email }
