# Elections Ontario elector list extracts: the original files as received, and the
# BigQuery dataset loaded from them by gpo/data's warehouse/elections-ontario/load_electors.sh.
# Toronto region keeps elector data in Canada.

resource "google_storage_bucket" "source" {
  name     = "gpo-elections-ontario-source-${var.environment}"
  location = var.region

  public_access_prevention    = "enforced"
  uniform_bucket_level_access = true

  # Rarely read: kept so the tables can be rebuilt from the exact files received.
  storage_class = "ARCHIVE"

  # No retention lock: elector data may have to be destroyed on request.
  soft_delete_policy {
    retention_duration_seconds = 90 * 24 * 60 * 60
  }
}

resource "google_bigquery_dataset" "elections_ontario" {
  dataset_id    = "elections_ontario"
  friendly_name = "Elections Ontario"
  description   = "Elector list extracts from Elections Ontario. Contains personal information."
  location      = var.region
}
