# Order of application: infra/azure FIRST, then this stack.
# This stack reads the Azure outputs (API URL, front-end origin, Entra IDs).

data "terraform_remote_state" "azure" {
  backend = "azurerm"
  config = {
    resource_group_name  = var.azure_state_resource_group
    storage_account_name = var.azure_state_storage_account
    container_name       = "tfstate"
    key                  = "azure.tfstate"
    use_azuread_auth     = true
  }
  # Lets `terraform plan` work on a PR before Azure has ever been applied
  defaults = {
    web_url                   = "https://placeholder.invalid"
    api_base_url              = "https://placeholder.invalid/api"
    tenant_id                 = "00000000-0000-0000-0000-000000000000"
    api_client_id             = "00000000-0000-0000-0000-000000000000"
    api_identity_principal_id = "00000000-0000-0000-0000-000000000000"
    callback_secret           = "placeholder"
  }
}

data "google_project" "this" {}

locals {
  name  = "photoshare-${var.project_suffix}"
  azure = data.terraform_remote_state.azure.outputs
}

resource "google_project_service" "apis" {
  for_each = toset([
    "storage.googleapis.com",
    "cloudfunctions.googleapis.com",
    "run.googleapis.com",
    "cloudbuild.googleapis.com",
    "artifactregistry.googleapis.com",
    "eventarc.googleapis.com",
    "pubsub.googleapis.com",
    "secretmanager.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
    "logging.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

# =============================================================================
# Object storage: private Cloud Storage bucket
# =============================================================================

resource "google_storage_bucket" "media" {
  name                        = "${local.name}-media" # referenced by infra/azure
  location                    = var.gcp_region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced" # never public
  force_destroy               = true       # lets `terraform destroy` clean up after the demo

  # Browser uploads go straight to the bucket with a V4 signed URL
  cors {
    origin          = [local.azure.web_url, "http://localhost:8080"]
    method          = ["PUT", "GET"]
    response_header = ["Content-Type", "x-goog-content-length-range"]
    max_age_seconds = 3000
  }

  depends_on = [google_project_service.apis]
}

# =============================================================================
# Cross-cloud trust: Azure Function managed identity -> Google service account
# No Google keys exist anywhere. The Function gets an Entra token for its own
# API app and exchanges it at Google STS (Workload Identity Federation).
# =============================================================================

resource "google_iam_workload_identity_pool" "azure" {
  workload_identity_pool_id = "${local.name}-azure"
  display_name              = "Azure API (${var.project_suffix})"
  depends_on                = [google_project_service.apis]
}

resource "google_iam_workload_identity_pool_provider" "entra" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.azure.workload_identity_pool_id
  workload_identity_pool_provider_id = "entra"
  display_name                       = "Microsoft Entra ID"

  oidc {
    issuer_uri        = "https://login.microsoftonline.com/${local.azure.tenant_id}/v2.0"
    allowed_audiences = [local.azure.api_client_id]
  }

  attribute_mapping = {
    "google.subject" = "assertion.sub"
  }
  # Only the Function's managed identity may use this provider
  attribute_condition = "assertion.sub == '${local.azure.api_identity_principal_id}'"
}

resource "google_service_account" "api" {
  account_id   = "photoshare-api" # email referenced by infra/azure
  display_name = "PhotoShare Azure API (federated)"
}

resource "google_service_account_iam_member" "api_wif" {
  service_account_id = google_service_account.api.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principal://iam.googleapis.com/${google_iam_workload_identity_pool.azure.name}/subject/${local.azure.api_identity_principal_id}"
}

# V4 signed URLs are signed through the IAM signBlob API, so the SA must be
# allowed to create tokens/signatures for itself
resource "google_service_account_iam_member" "api_self_sign" {
  service_account_id = google_service_account.api.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.api.email}"
}

resource "google_storage_bucket_iam_member" "api" {
  bucket = google_storage_bucket.media.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.api.email}"
}

# =============================================================================
# Secret for the function -> Azure callback (value generated in infra/azure)
# =============================================================================

resource "google_secret_manager_secret" "callback" {
  secret_id = "${local.name}-callback-secret"
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "callback" {
  secret      = google_secret_manager_secret.callback.id
  secret_data = local.azure.callback_secret
}

# =============================================================================
# Event-driven function: object finalized -> Cloud Run function (thumbnail)
# =============================================================================

resource "google_service_account" "fn" {
  account_id   = "photoshare-thumbnailer"
  display_name = "PhotoShare thumbnailer function"
}

resource "google_storage_bucket_iam_member" "fn" {
  bucket = google_storage_bucket.media.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.fn.email}"
}

resource "google_secret_manager_secret_iam_member" "fn" {
  secret_id = google_secret_manager_secret.callback.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.fn.email}"
}

# Eventarc delivers events as this identity
resource "google_project_iam_member" "fn_event_receiver" {
  project = var.gcp_project_id
  role    = "roles/eventarc.eventReceiver"
  member  = "serviceAccount:${google_service_account.fn.email}"
}

resource "google_project_iam_member" "fn_run_invoker" {
  project = var.gcp_project_id
  role    = "roles/run.invoker"
  member  = "serviceAccount:${google_service_account.fn.email}"
}

# Cloud Storage publishes the events through Pub/Sub
data "google_storage_project_service_account" "gcs" {
  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "gcs_pubsub" {
  project = var.gcp_project_id
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${data.google_storage_project_service_account.gcs.email_address}"
}

# Dedicated build identity (avoids depending on the default compute SA's roles)
resource "google_service_account" "build" {
  account_id   = "photoshare-build"
  display_name = "PhotoShare function build"
}

resource "google_project_iam_member" "build" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/artifactregistry.writer",
    "roles/storage.objectViewer",
  ])
  project = var.gcp_project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.build.email}"
}

resource "google_storage_bucket" "source" {
  name                        = "${local.name}-fn-source"
  location                    = var.gcp_region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true
  depends_on                  = [google_project_service.apis]
}

data "archive_file" "fn" {
  type        = "zip"
  source_dir  = "${path.module}/../../gcp_function"
  output_path = "${path.module}/.build/function.zip"
  excludes    = ["__pycache__"]
}

resource "google_storage_bucket_object" "fn" {
  name   = "thumbnailer-${data.archive_file.fn.output_md5}.zip" # new name -> redeploy
  bucket = google_storage_bucket.source.name
  source = data.archive_file.fn.output_path
}

resource "google_cloudfunctions2_function" "thumbnailer" {
  name     = "${local.name}-thumbnailer"
  location = var.gcp_region

  build_config {
    runtime         = "python312"
    entry_point     = "on_upload"
    service_account = google_service_account.build.id
    source {
      storage_source {
        bucket = google_storage_bucket.source.name
        object = google_storage_bucket_object.fn.name
      }
    }
  }

  service_config {
    available_memory      = "512M"
    timeout_seconds       = 60
    max_instance_count    = 3
    min_instance_count    = 0 # scale to zero
    service_account_email = google_service_account.fn.email
    environment_variables = {
      CALLBACK_URL       = "${local.azure.api_base_url}/photos/callback"
      CALLBACK_SECRET_ID = google_secret_manager_secret.callback.id # projects/<n>/secrets/<id>
    }
  }

  event_trigger {
    trigger_region        = var.gcp_region
    event_type            = "google.cloud.storage.object.v1.finalized"
    retry_policy          = "RETRY_POLICY_DO_NOT_RETRY"
    service_account_email = google_service_account.fn.email
    event_filters {
      attribute = "bucket"
      value     = google_storage_bucket.media.name
    }
  }

  depends_on = [
    google_project_iam_member.build,
    google_project_iam_member.gcs_pubsub,
    google_project_iam_member.fn_event_receiver,
    google_project_iam_member.fn_run_invoker,
    google_secret_manager_secret_iam_member.fn,
  ]
}
