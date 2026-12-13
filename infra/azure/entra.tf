# =============================================================================
# Authentication: Microsoft Entra ID app registrations
#   * photoshare-api : the protected API, exposes scope Photos.ReadWrite
#   * photoshare-web : the SPA, signs users in with MSAL.js
# =============================================================================

data "azuread_client_config" "current" {}

resource "random_uuid" "scope_id" {}

resource "azuread_application" "api" {
  display_name     = "photoshare-${var.project_suffix}-api"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  api {
    # v2 tokens: iss = https://login.microsoftonline.com/<tenant>/v2.0, aud = client id.
    # Google Workload Identity Federation trusts exactly this issuer (infra/gcp).
    requested_access_token_version = 2

    oauth2_permission_scope {
      id                         = random_uuid.scope_id.result
      value                      = "Photos.ReadWrite"
      type                       = "User"
      enabled                    = true
      admin_consent_display_name = "Read and write your photos"
      admin_consent_description  = "Allows the app to read and upload photos on behalf of the signed-in user."
      user_consent_display_name  = "Read and write your photos"
      user_consent_description   = "Allows the app to read and upload your photos."
    }
  }

  lifecycle {
    ignore_changes = [identifier_uris] # managed by azuread_application_identifier_uri
  }
}

resource "azuread_application_identifier_uri" "api" {
  application_id = azuread_application.api.id
  identifier_uri = "api://${azuread_application.api.client_id}"
}

resource "azuread_service_principal" "api" {
  client_id = azuread_application.api.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

resource "azuread_application" "web" {
  display_name     = "photoshare-${var.project_suffix}-web"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  single_page_application {
    redirect_uris = [
      "${local.web_origin}/",
      "http://localhost:8080/",
    ]
  }

  required_resource_access {
    resource_app_id = azuread_application.api.client_id
    resource_access {
      id   = random_uuid.scope_id.result
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "web" {
  client_id = azuread_application.web.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

# Pre-authorise the SPA so users are not shown a consent prompt for our own API
resource "azuread_application_pre_authorized" "web" {
  application_id       = azuread_application.api.id
  authorized_client_id = azuread_application.web.client_id
  permission_ids       = [random_uuid.scope_id.result]
}
