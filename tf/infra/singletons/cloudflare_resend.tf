# Lets Resend send Cedar's email from gpo.ca. Copy each value from the domain's
# page in Resend. An empty value creates no record.
locals {
  resend_dns = {
    dkim = "" # TXT for resend._domainkey
    spf  = "" # TXT for send
    mx   = "" # MX for send
  }
}

resource "cloudflare_record" "resend__domainkey_gpo_ca" {
  count   = local.resend_dns.dkim == "" ? 0 : 1
  zone_id = cloudflare_zone.gpo_ca.id
  name    = "resend._domainkey.gpo.ca"
  content = local.resend_dns.dkim
  type    = "TXT"
  ttl     = 300
}

resource "cloudflare_record" "spf_send_gpo_ca" {
  count   = local.resend_dns.spf == "" ? 0 : 1
  zone_id = cloudflare_zone.gpo_ca.id
  name    = "send.gpo.ca"
  content = local.resend_dns.spf
  type    = "TXT"
  ttl     = 300
}

resource "cloudflare_record" "mx_send_gpo_ca" {
  count    = local.resend_dns.mx == "" ? 0 : 1
  zone_id  = cloudflare_zone.gpo_ca.id
  name     = "send.gpo.ca"
  content  = local.resend_dns.mx
  priority = 10
  type     = "MX"
  ttl      = 300
}
