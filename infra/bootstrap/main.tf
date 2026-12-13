# -----------------------------------------------------------------------------
# BOOTSTRAP STACK  (applied ONCE, by hand, from a laptop, with LOCAL state)
#
# Creates the chicken-and-egg resources that the CI pipeline itself needs:
#   * remote-state storage for both clouds
#   * GitHub OIDC trust (Azure federated credential + GCP Workload Identity Federation)
#   * budget alerts on both clouds
# Everything else is created by infra/azure and infra/gcp through GitHub Actions.
# -----------------------------------------------------------------------------

terraform {
  required_version = ">= 1.10"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.30" }
    azuread = { source = "hashicorp/azuread", version = "~> 3.4" }
    google  = { source = "hashicorp/google", version = "~> 6.0" }
  }
  # Local state on purpose: this stack creates the remote backends.
  # terraform.tfstate is git-ignored.
}

provider "azurerm" {
  features {}
  subscription_id = var.azure_subscription_id
  # The state account has shared keys disabled -> use Entra ID for data-plane calls
  storage_use_azuread = true
}

provider "azuread" {}

provider "google" {
  project               = var.gcp_project_id
  region                = var.gcp_region
  user_project_override = true # bill API calls (e.g. budgets) to this project
  billing_project       = var.gcp_project_id
}

data "azurerm_client_config" "current" {}
data "azurerm_subscription" "current" {}
data "google_project" "current" {}

locals {
  repo_full = "${var.github_owner}/${var.github_repo}"
  # GitHub's OIDC "sub" claim. Newer repos use the immutable form with numeric
  # IDs: repo:OWNER@OWNER_ID/REPO@REPO_ID:...  (set the two id variables).
  sub_prefix = var.github_repo_id == "" ? "repo:${local.repo_full}" : "repo:${var.github_owner}@${var.github_owner_id}/${var.github_repo}@${var.github_repo_id}"
  # Budget periods must start on the 1st of a month.
  budget_start = formatdate("YYYY-MM-01'T'00:00:00Z", timestamp())
}

# =============================================================================
# AZURE
# =============================================================================

resource "azurerm_resource_group" "state" {
  name     = "rg-photoshare-tfstate"
  location = var.azure_location
}

resource "azurerm_storage_account" "state" {
  name                            = "sttfstate${var.project_suffix}"
  resource_group_name             = azurerm_resource_group.state.name
  location                        = azurerm_resource_group.state.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false # Entra ID auth only

  blob_properties {
    versioning_enabled = true
  }
}

resource "azurerm_storage_container" "state" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.state.id
  container_access_type = "private"
}

# --- GitHub Actions identity in Entra ID (OIDC, no client secret) ------------

resource "azuread_application" "ci" {
  display_name = "photoshare-github-ci"
  owners       = [data.azurerm_client_config.current.object_id]
}

resource "azuread_service_principal" "ci" {
  client_id = azuread_application.ci.client_id
  owners    = [data.azurerm_client_config.current.object_id]
}

resource "azuread_application_federated_identity_credential" "pr" {
  application_id = azuread_application.ci.id
  display_name   = "github-pull-request"
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "${local.sub_prefix}:pull_request"
}

resource "azuread_application_federated_identity_credential" "main" {
  application_id = azuread_application.ci.id
  display_name   = "github-main"
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "${local.sub_prefix}:ref:refs/heads/main"
}

# Manage resources in the subscription.
resource "azurerm_role_assignment" "ci_contributor" {
  scope                = data.azurerm_subscription.current.id
  role_definition_name = "Contributor"
  principal_id         = azuread_service_principal.ci.object_id
}

# Create role assignments (Key Vault, Storage, ...) for the app's managed identity.
resource "azurerm_role_assignment" "ci_rbac_admin" {
  scope                = data.azurerm_subscription.current.id
  role_definition_name = "Role Based Access Control Administrator"
  principal_id         = azuread_service_principal.ci.object_id
}

# Read/write Terraform state with Entra ID auth.
resource "azurerm_role_assignment" "ci_state" {
  scope                = azurerm_storage_account.state.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.ci.object_id
}

resource "azurerm_role_assignment" "me_state" {
  scope                = azurerm_storage_account.state.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Microsoft Graph: let CI create/manage the app registrations it owns
# (the SPA + API registrations in infra/azure). Needs tenant admin consent,
# which this assignment *is* - so the person applying must be a tenant admin.
data "azuread_service_principal" "msgraph" {
  client_id = "00000003-0000-0000-c000-000000000000"
}

resource "azuread_app_role_assignment" "ci_graph" {
  app_role_id         = data.azuread_service_principal.msgraph.app_role_ids["Application.ReadWrite.OwnedBy"]
  principal_object_id = azuread_service_principal.ci.object_id
  resource_object_id  = data.azuread_service_principal.msgraph.object_id
}

# --- Budget alert -------------------------------------------------------------

resource "azurerm_consumption_budget_subscription" "budget" {
  name            = "photoshare-budget"
  subscription_id = data.azurerm_subscription.current.id
  amount          = var.budget_amount_usd
  time_grain      = "Monthly"

  time_period {
    start_date = local.budget_start
  }

  notification {
    enabled        = true
    threshold      = 50
    operator       = "GreaterThan"
    threshold_type = "Actual"
    contact_emails = [var.budget_email]
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThan"
    threshold_type = "Forecasted"
    contact_emails = [var.budget_email]
  }

  lifecycle {
    ignore_changes = [time_period]
  }
}

# =============================================================================
# GOOGLE CLOUD
# =============================================================================

resource "google_project_service" "bootstrap" {
  for_each = toset([
    "cloudresourcemanager.googleapis.com",
    "serviceusage.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
    "storage.googleapis.com",
    "billingbudgets.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

resource "google_storage_bucket" "state" {
  name                        = "photoshare-${var.project_suffix}-tfstate"
  location                    = var.gcp_region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  versioning {
    enabled = true
  }
  depends_on = [google_project_service.bootstrap]
}

# --- GitHub Actions identity in Google Cloud (Workload Identity Federation) ---

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "photoshare-github"
  display_name              = "GitHub Actions"
  depends_on                = [google_project_service.bootstrap]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github"
  display_name                       = "GitHub OIDC"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
  attribute_mapping = {
    "google.subject"          = "assertion.sub"
    "attribute.repository"    = "assertion.repository"
    "attribute.repository_id" = "assertion.repository_id"
    "attribute.ref"           = "assertion.ref"
  }
  # Only this repository can use the provider
  attribute_condition = var.github_repo_id == "" ? "assertion.repository == '${local.repo_full}'" : "assertion.repository_id == '${var.github_repo_id}'"
}

resource "google_service_account" "ci" {
  account_id   = "photoshare-ci"
  display_name = "GitHub Actions CI/CD"
  depends_on   = [google_project_service.bootstrap]
}

resource "google_service_account_iam_member" "ci_wif" {
  service_account_id = google_service_account.ci.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/${var.github_repo_id == "" ? "attribute.repository/${local.repo_full}" : "attribute.repository_id/${var.github_repo_id}"}"
}

# The project exists only for this app, so CI gets Owner on it (needs to manage
# IAM, Workload Identity pools, Secret Manager, Cloud Functions, ...)
resource "google_project_iam_member" "ci_owner" {
  project = var.gcp_project_id
  role    = "roles/owner"
  member  = "serviceAccount:${google_service_account.ci.email}"
}

# --- Budget alert ---------------------------------------------------------------

resource "google_billing_budget" "budget" {
  billing_account = var.gcp_billing_account
  display_name    = "photoshare-budget"

  budget_filter {
    projects = ["projects/${data.google_project.current.number}"]
  }

  amount {
    specified_amount {
      currency_code = var.gcp_budget_currency
      units         = tostring(var.gcp_budget_amount)
    }
  }

  threshold_rules {
    threshold_percent = 0.5
  }
  threshold_rules {
    threshold_percent = 1.0
    spend_basis       = "FORECASTED_SPEND"
  }

  depends_on = [google_project_service.bootstrap]
}
