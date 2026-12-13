data "azurerm_client_config" "current" {}

locals {
  name = "photoshare-${var.project_suffix}"

  # Google Cloud names (created by infra/gcp with exactly these values)
  gcs_bucket   = "photoshare-${var.project_suffix}-media"
  gcp_wif_pool = "photoshare-${var.project_suffix}-azure"
  gcp_sa_email = "photoshare-api@${var.gcp_project_id}.iam.gserviceaccount.com"

  # e.g. https://stwebxxxx.z36.web.core.windows.net (no trailing slash)
  web_origin = trimsuffix(azurerm_storage_account.web.primary_web_endpoint, "/")
}

resource "azurerm_resource_group" "main" {
  name     = "rg-${local.name}"
  location = var.location
}

# =============================================================================
# Front end: Azure Storage static website
# (Static Web Apps is not offered in any region the Azure for Students
#  "Allowed resource deployment regions" policy permits - see README)
# =============================================================================

resource "azurerm_storage_account" "web" {
  name                            = "stweb${var.project_suffix}"
  resource_group_name             = azurerm_resource_group.main.name
  location                        = azurerm_resource_group.main.location
  account_tier                    = "Standard"
  account_kind                    = "StorageV2"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false # only the $web static site is public
}

resource "azurerm_storage_account_static_website" "web" {
  storage_account_id = azurerm_storage_account.web.id
  index_document     = "index.html"
  error_404_document = "index.html" # SPA fallback
}

# CI uploads the site with its Entra identity (az storage blob upload-batch --auth-mode login)
resource "azurerm_role_assignment" "web_deployer" {
  scope                = azurerm_storage_account.web.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

# =============================================================================
# Identity used by the Function App (storage, Key Vault, Cosmos, Google Cloud)
# =============================================================================

resource "azurerm_user_assigned_identity" "api" {
  name                = "id-${local.name}-api"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
}

# =============================================================================
# Database: Cosmos DB (free tier, keyless - Entra RBAC only)
# =============================================================================

resource "azurerm_cosmosdb_account" "db" {
  name                         = "cosmos-${local.name}"
  resource_group_name          = azurerm_resource_group.main.name
  location                     = azurerm_resource_group.main.location
  offer_type                   = "Standard"
  kind                         = "GlobalDocumentDB"
  free_tier_enabled            = true
  local_authentication_enabled = false # no account keys -> nothing to leak

  consistency_policy {
    consistency_level = "Session"
  }

  geo_location {
    location          = azurerm_resource_group.main.location
    failover_priority = 0
  }
}

resource "azurerm_cosmosdb_sql_database" "db" {
  name                = "photoshare"
  resource_group_name = azurerm_resource_group.main.name
  account_name        = azurerm_cosmosdb_account.db.name
  throughput          = 400 # within the 1000 RU/s free allowance
}

resource "azurerm_cosmosdb_sql_container" "photos" {
  name                = "photos"
  resource_group_name = azurerm_resource_group.main.name
  account_name        = azurerm_cosmosdb_account.db.name
  database_name       = azurerm_cosmosdb_sql_database.db.name
  partition_key_paths = ["/userId"]
}

# Built-in "Cosmos DB Built-in Data Contributor"
resource "azurerm_cosmosdb_sql_role_assignment" "api" {
  resource_group_name = azurerm_resource_group.main.name
  account_name        = azurerm_cosmosdb_account.db.name
  role_definition_id  = "${azurerm_cosmosdb_account.db.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
  principal_id        = azurerm_user_assigned_identity.api.principal_id
  scope               = azurerm_cosmosdb_account.db.id
}

# =============================================================================
# Secrets: Key Vault (RBAC mode)
# =============================================================================

resource "azurerm_key_vault" "kv" {
  name                       = "kv-${local.name}"
  resource_group_name        = azurerm_resource_group.main.name
  location                   = azurerm_resource_group.main.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  soft_delete_retention_days = 7
  purge_protection_enabled   = false
}

# Whoever runs Terraform (the CI identity) may write secrets
resource "azurerm_role_assignment" "kv_deployer" {
  scope                = azurerm_key_vault.kv.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# The API may read secrets
resource "azurerm_role_assignment" "kv_api" {
  scope                = azurerm_key_vault.kv.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

# RBAC assignments take a moment to propagate
resource "time_sleep" "kv_rbac" {
  depends_on      = [azurerm_role_assignment.kv_deployer]
  create_duration = "60s"
}

# Shared secret the Google Cloud function presents when it calls back into the API.
# Generated here, never written in code. infra/gcp copies it into Secret Manager.
resource "random_password" "callback" {
  length  = 48
  special = false
}

resource "azurerm_key_vault_secret" "callback" {
  name         = "callback-secret"
  value        = random_password.callback.result
  key_vault_id = azurerm_key_vault.kv.id
  depends_on   = [time_sleep.kv_rbac]
}

# =============================================================================
# Backend: Azure Functions (Flex Consumption, Python)
# =============================================================================

resource "azurerm_storage_account" "func" {
  name                            = "stfunc${var.project_suffix}"
  resource_group_name             = azurerm_resource_group.main.name
  location                        = azurerm_resource_group.main.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
}

resource "azurerm_storage_container" "deploy" {
  name                  = "deploy"
  storage_account_id    = azurerm_storage_account.func.id
  container_access_type = "private"
}

# The function host talks to its storage with the managed identity (no keys)
resource "azurerm_role_assignment" "func_blob" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_role_assignment" "func_queue" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_role_assignment" "func_table" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_log_analytics_workspace" "logs" {
  name                = "log-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  daily_quota_gb      = 0.1 # hard cap to keep it free
}

resource "azurerm_application_insights" "api" {
  name                = "appi-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  workspace_id        = azurerm_log_analytics_workspace.logs.id
  application_type    = "web"
}

resource "azurerm_service_plan" "func" {
  name                = "asp-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  os_type             = "Linux"
  sku_name            = "FC1" # Flex Consumption: scales to zero
}

resource "azurerm_function_app_flex_consumption" "api" {
  name                = "func-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  service_plan_id     = azurerm_service_plan.func.id

  storage_container_type            = "blobContainer"
  storage_container_endpoint        = "${azurerm_storage_account.func.primary_blob_endpoint}${azurerm_storage_container.deploy.name}"
  storage_authentication_type       = "UserAssignedIdentity"
  storage_user_assigned_identity_id = azurerm_user_assigned_identity.api.id

  runtime_name           = "python"
  runtime_version        = "3.11"
  maximum_instance_count = 40
  instance_memory_in_mb  = 2048

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.api.id]
  }

  site_config {
    application_insights_connection_string = azurerm_application_insights.api.connection_string
    cors {
      allowed_origins = [local.web_origin, "http://localhost:8080"]
    }
  }

  # Only non-secret configuration here. The callback secret is read from
  # Key Vault at runtime; Cosmos and Google Cloud are reached through the managed identity.
  app_settings = {
    AzureWebJobsStorage__accountName = azurerm_storage_account.func.name
    AzureWebJobsStorage__credential  = "managedidentity"
    AzureWebJobsStorage__clientId    = azurerm_user_assigned_identity.api.client_id

    AZURE_CLIENT_ID    = azurerm_user_assigned_identity.api.client_id
    TENANT_ID          = data.azurerm_client_config.current.tenant_id
    API_CLIENT_ID      = azuread_application.api.client_id
    COSMOS_ENDPOINT    = azurerm_cosmosdb_account.db.endpoint
    COSMOS_DATABASE    = azurerm_cosmosdb_sql_database.db.name
    COSMOS_CONTAINER   = azurerm_cosmosdb_sql_container.photos.name
    KEY_VAULT_URL      = azurerm_key_vault.kv.vault_uri
    GCP_PROJECT_ID     = var.gcp_project_id
    GCP_PROJECT_NUMBER = var.gcp_project_number
    GCP_WIF_POOL       = local.gcp_wif_pool
    GCP_WIF_PROVIDER   = "entra"
    GCP_SA_EMAIL       = local.gcp_sa_email
    GCS_BUCKET         = local.gcs_bucket
  }

  depends_on = [
    azurerm_role_assignment.func_blob,
    azurerm_role_assignment.func_queue,
    azurerm_role_assignment.func_table,
  ]
}
