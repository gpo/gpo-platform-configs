output "cedar" {
  description = "All outputs required for kubernetes/cedar."
  value = {
    statefulset = {
      image_repository_uri = data.terraform_remote_state.infra.outputs.image_repository_uri
      hostname             = module.cedar.hostname
      # Kubernetes refuses to change the size on an existing StatefulSet.
      receipts_disk_size = "20Gi"
    }
    httproute = {
      hostname         = module.cedar.hostname
      gateway_listener = "tls" # in kubernetes/gateway/prod/gateway.yaml
    }
    serviceaccount = {
      backup_service_account_email = module.cedar.backup_service_account_email
    }
    backup = {
      backup_bucket = module.cedar.backup_bucket
    }
  }
}

output "grassroots" {
  description = "All outputs required for kubernetes/grassroots."
  sensitive   = true
  value = {
    secret = {
      vite_backend_host  = "https://${module.grassroots.hostname}/api"
      vite_frontend_host = "https://${module.grassroots.hostname}"
      webhook_host       = "https://${module.grassroots.hostname}"
    }
    deployment = {
      image_repository_uri = data.terraform_remote_state.infra.outputs.image_repository_uri
    }
    httproute = {
      hostname = module.grassroots.hostname
    }
  }
}

output "superset" {
  description = "All outputs required for kubernetes/superset."
  value = {
    httproute = {
      hostname = module.superset.hostname
    }
    values = {
      image_repository_uri = data.terraform_remote_state.infra.outputs.image_repository_uri
    }
  }
}

output "canopy" {
  description = "All outputs required for kubernetes/canopy."
  value = {
    deployment = {
      image_repository_uri = data.terraform_remote_state.infra.outputs.image_repository_uri
    }
    secret = {
      environment = local.environment
    }
  }
}

output "gateway" {
  description = "All outputs required for kubernetes/gateway."
  value = {
    wildcard-cert = {
      hostname = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools.zone
    }
    gateway = {
      hostname = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools.zone
    }
    redirect = {
      hostname = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools.zone
    }
  }
}

output "argocd" {
  description = "All outputs from the superset module."
  value = {
    values = {
      hostname = module.argocd.hostname
    }
  }
}

output "argocd-apps" {
  description = "All outputs for argocd-apps."
  value = {
    application = {
      environment = local.environment
    }
  }
}

output "external-secrets" {
  description = "All outputs for external-secrets."
  value = {
    values = {
      service_account_email = module.external_secrets.service_account.email
    }
    secret-store = {
      environment = local.environment
    }
  }
}
