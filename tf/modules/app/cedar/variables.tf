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
  description = "Workload Identity pool that gpo/gpo-monolith CI authenticates through."
}
