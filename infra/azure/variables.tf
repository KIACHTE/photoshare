variable "project_suffix" {
  type        = string
  description = "Same suffix as the bootstrap stack"
}

variable "location" {
  type    = string
  default = "polandcentral"
}


# Values needed to build the Google-side names deterministically. Azure is
# applied BEFORE Google Cloud, so it cannot read GCP outputs - it computes them.
variable "gcp_project_id" {
  type = string
}

variable "gcp_project_number" {
  type = string
}
