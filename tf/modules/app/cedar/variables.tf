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
