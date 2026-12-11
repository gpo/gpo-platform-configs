output "pool_name" {
  description = "Full resource name of the pool, for principalSet members."
  value       = google_iam_workload_identity_pool.github.name
}

output "provider_name" {
  description = "Value for google-github-actions/auth workload_identity_provider."
  value       = google_iam_workload_identity_pool_provider.github.name
}
