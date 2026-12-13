variable "project_suffix" {
  type = string
}

variable "gcp_project_id" {
  type = string
}

variable "gcp_region" {
  type    = string
  default = "europe-west1"
}

# Where the Azure stack keeps its state (this stack reads its outputs)
variable "azure_state_resource_group" {
  type = string
}

variable "azure_state_storage_account" {
  type = string
}
