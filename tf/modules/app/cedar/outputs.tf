output "hostname" {
  value = cloudflare_dns_record.cedar.name
}

output "ci_service_account_email" {
  value = google_service_account.ci.email
}
