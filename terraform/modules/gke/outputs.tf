output "cluster_name" {
  description = "Name of the GKE cluster."
  value       = google_container_cluster.primary.name
}

output "cluster_endpoint" {
  description = "Endpoint for connecting to the GKE cluster master."
  value       = google_container_cluster.primary.endpoint
}

output "cluster_ca_certificate" {
  description = "Public CA certificate used by clients to authenticate to the cluster endpoint."
  value       = google_container_cluster.primary.master_auth[0].cluster_ca_certificate
  sensitive   = true
}

output "network_name" {
  description = "Name of the VPC network."
  value       = google_compute_network.vpc.name
}

output "network_id" {
  description = "ID of the VPC network."
  value       = google_compute_network.vpc.id
}

output "subnetwork_name" {
  description = "Name of the subnetwork hosting the GKE cluster."
  value       = google_compute_subnetwork.subnet.name
}

output "subnetwork_id" {
  description = "ID of the subnetwork hosting the GKE cluster."
  value       = google_compute_subnetwork.subnet.id
}

output "node_service_account" {
  description = "Service account email attached to the GKE worker nodes."
  value       = google_service_account.gke_nodes.email
}
