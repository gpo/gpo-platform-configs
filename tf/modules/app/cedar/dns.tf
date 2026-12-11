locals {
  hostname = "cedar.${var.cloudflare_zone.zone}"
}

resource "cloudflare_dns_record" "cedar" {
  zone_id = var.cloudflare_zone.id
  name    = local.hostname
  content = var.ingress_ip_address
  type    = "A"
  ttl     = 300
  proxied = false
}

moved {
  from = cloudflare_dns_record.tax_receipts
  to   = cloudflare_dns_record.cedar
}
