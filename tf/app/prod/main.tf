module "cedar" {
  source                             = "../../modules/app/cedar"
  environment                        = local.environment
  cloudflare_zone                    = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools
  ingress_ip_address                 = data.terraform_remote_state.infra.outputs.gke_ingress_ip
  github_workload_identity_pool_name = data.terraform_remote_state.infra.outputs.github_workload_identity_pool_name
  enable_ci                          = false
  backup_retention                   = { daily_days = 30, monthly_days = 2192 } # six years
  backup_alert_email                 = data.sops_file.secrets.data["cedar_backup_alert_email"]
  providers = {
    google = google.gpo_eng
  }
}

module "grassroots" {
  source             = "../../modules/app/grassroots"
  cloudflare_zone    = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools
  environment        = local.environment
  ingress_ip_address = data.terraform_remote_state.infra.outputs.gke_ingress_ip

  providers = {
    google = google.gpo_eng
  }
}

module "superset" {
  source             = "../../modules/app/superset"
  cloudflare_zone    = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools
  ingress_ip_address = data.terraform_remote_state.infra.outputs.gke_ingress_ip
}

module "argocd" {
  source             = "../../modules/app/argocd"
  cloudflare_zone    = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools
  ingress_ip_address = data.terraform_remote_state.infra.outputs.gke_ingress_ip
  bootstrap_project  = data.terraform_remote_state.bootstrap.outputs.gcp_project_bootstrap.id
  providers = {
    google = google.gpo_eng
  }
}

module "external_secrets" {
  source = "../../modules/app/external_secrets"
  providers = {
    google = google.gpo_eng
  }
  secrets = [
    module.cert_manager.cf_gsm_secret_id,
  ]
}

module "cert_manager" {
  source      = "../../modules/app/cert_manager"
  environment = local.environment
  cloudflare_zones = [
    data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools,
  ]
  cloudflare_account_id = data.sops_file.secrets.data["cloudflare_account_id"]
  providers = {
    google = google.gpo_eng
  }
}

# Calls canopy's gpo-ca submodule directly: canopy itself is not deployed to prod.
module "gpo_ca" {
  source      = "../../modules/app/canopy/gpo-ca"
  environment = local.environment
  providers = {
    google = google.gpo_eng
  }
}
