variable "ingress_ip_address" {
  type        = string
  description = "The GKE Ingress IP."
}

variable "cloudflare_zone" {
  type        = object({ id = string, zone = string })
  description = "The cloudflare zone on which to create DNS records."
}

variable "github_workload_identity_pool_name" {
  type        = string
  description = "Workload Identity pool that gpo/cedar CI authenticates through."
}

variable "environment" {
  type        = string
  description = "stage or prod; part of bucket names."
}

variable "enable_ci" {
  type        = bool
  default     = true
  description = "Create the account gpo/cedar CI deploys with. Off in prod, which only runs promoted images."
}

variable "backup_alert_email" {
  type        = string
  sensitive   = true
  description = "Address that hears about a night without a backup. Sensitive, because plans are posted on a public repository."
}

variable "backup_retention" {
  type        = object({ daily_days = number, monthly_days = number })
  description = "Days to keep the nightly database dumps, and the one kept from each month. Uploaded files have no expiry."

  validation {
    condition     = var.backup_retention.daily_days >= 7 && var.backup_retention.monthly_days >= 31
    error_message = "Keep daily dumps for at least 7 days and monthly dumps for at least 31."
  }
}
