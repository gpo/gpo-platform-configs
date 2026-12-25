output "hostname" {
  value = cloudflare_dns_record.cedar.name
}

output "ci_service_account_email" {
  value = one(google_service_account.ci[*].email)
}

output "backup_bucket" {
  value = google_storage_bucket.backups.name
}

output "backup_service_account_email" {
  value = google_service_account.backup.email
}
