# Holds Cedar's Resend key, webhook signing secret, and sender. The value is added
# by hand with kubernetes/cedar/oneoff/email-secret.sh, so that it is in neither
# the repository nor the state. Production only: stage never sends real email.
resource "google_secret_manager_secret" "cedar_email" {
  provider  = google.gpo_eng
  secret_id = "cedar-email"

  replication {
    auto {}
  }
}

# Not in the external_secrets module's list: that list takes names, so nothing
# would make the secret exist before the grant on it.
resource "google_secret_manager_secret_iam_member" "cedar_email" {
  provider  = google.gpo_eng
  secret_id = google_secret_manager_secret.cedar_email.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${module.external_secrets.service_account.email}"
}
