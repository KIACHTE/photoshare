output "resource_group" {
  value = azurerm_resource_group.main.name
}

output "function_app_name" {
  value = azurerm_function_app_flex_consumption.api.name
}

output "api_base_url" {
  value = "https://${azurerm_function_app_flex_consumption.api.default_hostname}/api"
}

output "web_storage_account" {
  value = azurerm_storage_account.web.name
}

output "web_url" {
  value = local.web_origin
}

output "tenant_id" {
  value = data.azurerm_client_config.current.tenant_id
}

output "api_client_id" {
  value = azuread_application.api.client_id
}

output "web_client_id" {
  value = azuread_application.web.client_id
}

# Used by infra/gcp to trust the Function's managed identity (token "sub" claim)
output "api_identity_principal_id" {
  value = azurerm_user_assigned_identity.api.principal_id
}

# Copied by infra/gcp into Secret Manager for the Cloud Run function
output "callback_secret" {
  value     = random_password.callback.result
  sensitive = true
}
