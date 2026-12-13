output "bucket" {
  value = google_storage_bucket.media.name
}

output "function_name" {
  value = google_cloudfunctions2_function.thumbnailer.name
}

output "api_service_account" {
  value = google_service_account.api.email
}

output "wif_provider" {
  value = google_iam_workload_identity_pool_provider.entra.name
}
