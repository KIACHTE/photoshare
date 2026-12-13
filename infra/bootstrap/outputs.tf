locals {
  gh_vars = {
    AZURE_CLIENT_ID       = azuread_application.ci.client_id
    AZURE_TENANT_ID       = data.azurerm_client_config.current.tenant_id
    AZURE_SUBSCRIPTION_ID = var.azure_subscription_id
    AZURE_LOCATION        = var.azure_location
    TF_STATE_RG           = azurerm_resource_group.state.name
    TF_STATE_SA           = azurerm_storage_account.state.name
    GCP_PROJECT_ID        = var.gcp_project_id
    GCP_PROJECT_NUMBER    = data.google_project.current.number
    GCP_REGION            = var.gcp_region
    GCP_WIF_PROVIDER      = google_iam_workload_identity_pool_provider.github.name
    GCP_CI_SA             = google_service_account.ci.email
    TF_STATE_GCS_BUCKET   = google_storage_bucket.state.name
    PROJECT_SUFFIX        = var.project_suffix
  }
}

output "github_variables" {
  description = "GitHub -> Settings -> Secrets and variables -> Actions -> Variables (none of them is a secret)"
  value       = local.gh_vars
}

output "gh_cli_commands" {
  description = "Same values as gh CLI commands"
  value       = join("\n", [for k, v in local.gh_vars : "gh variable set ${k} --body \"${v}\""])
}
