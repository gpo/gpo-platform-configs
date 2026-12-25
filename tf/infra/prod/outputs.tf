output "cloudflare_zone_gpo_tools" {
  value = {
    id   = cloudflare_zone.gpo_tools.id,
    zone = cloudflare_zone.gpo_tools.zone
  }
}

output "gke_ingress_ip" {
  value = module.gke.ingress_ip
}

output "image_repository_uri" {
  value = module.gar.repository_uri
}

output "github_workload_identity_pool_name" {
  value = module.github_oidc.pool_name
}

output "github_workload_identity_provider_name" {
  value = module.github_oidc.provider_name
}
