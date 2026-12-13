terraform {
  required_version = ">= 1.10"
  required_providers {
    google  = { source = "hashicorp/google", version = "~> 6.0" }
    archive = { source = "hashicorp/archive", version = "~> 2.7" }
  }

  # Partial config - bucket comes from -backend-config (CI) or backend.hcl (local)
  backend "gcs" {
    prefix = "gcp"
  }
}

provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region
  default_labels = {
    project = "photoshare"
    stack   = "gcp"
  }
}
