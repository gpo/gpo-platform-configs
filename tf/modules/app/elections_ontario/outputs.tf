output "source_bucket" {
  value = google_storage_bucket.source.name
}

output "dataset_id" {
  value = google_bigquery_dataset.elections_ontario.dataset_id
}
