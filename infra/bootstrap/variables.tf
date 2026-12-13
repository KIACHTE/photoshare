variable "azure_subscription_id" {
  type        = string
  description = "Azure subscription ID (az account show --query id -o tsv)"
}

variable "azure_location" {
  type    = string
  default = "polandcentral"
}

variable "gcp_project_id" {
  type        = string
  description = "Google Cloud project ID (created by hand, with billing linked)"
}

variable "gcp_region" {
  type    = string
  default = "europe-west1"
}

variable "gcp_billing_account" {
  type        = string
  description = "Billing account ID, e.g. 012345-6789AB-CDEF01"
}

variable "gcp_budget_amount" {
  type        = number
  description = "Budget in the billing account's currency (e.g. 200 TRY ~ 5 USD)"
  default     = 5
}

variable "gcp_budget_currency" {
  type        = string
  description = "Must match the billing account currency"
  default     = "USD"
}

variable "project_suffix" {
  type        = string
  description = "Short unique suffix (3-8 lowercase letters/digits) used in globally unique names"
  validation {
    condition     = can(regex("^[a-z0-9]{3,8}$", var.project_suffix))
    error_message = "Use 3-8 lowercase letters or digits."
  }
}

variable "github_owner" {
  type        = string
  description = "GitHub user or organisation that owns the repo"
}

variable "github_repo" {
  type        = string
  description = "GitHub repository name"
}

variable "github_owner_id" {
  type        = string
  description = "Numeric GitHub owner id (gh api repos/OWNER/REPO --jq .owner.id). Empty = classic OIDC subject"
  default     = ""
}

variable "github_repo_id" {
  type        = string
  description = "Numeric GitHub repo id (gh api repos/OWNER/REPO --jq .id). Empty = classic OIDC subject"
  default     = ""
}

variable "budget_email" {
  type        = string
  description = "Where budget alerts are sent"
}

variable "budget_amount_usd" {
  type    = number
  default = 5
}
