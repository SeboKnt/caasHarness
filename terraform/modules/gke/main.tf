locals {
  common_labels = merge(var.labels, {
    environment = var.environment
    managed_by  = "terraform"
    system      = "ai-software-lab"
  })
}

# ---------------------------------------------------------------------------
# VPC Network & Subnetwork
# ---------------------------------------------------------------------------
resource "google_compute_network" "vpc" {
  name                    = "${var.name_prefix}-${var.environment}-vpc"
  auto_create_subnetworks = false
  project                 = var.project_id
  description             = "VPC network for ${var.name_prefix} GKE cluster and services"
}

resource "google_compute_subnetwork" "subnet" {
  name                     = "${var.name_prefix}-${var.environment}-subnet"
  ip_cidr_range            = "10.10.0.0/24"
  region                   = var.gke_region
  network                  = google_compute_network.vpc.id
  project                  = var.project_id
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.11.0.0/16"
  }

  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.12.0.0/20"
  }
}

resource "google_compute_firewall" "allow_internal" {
  name        = "${var.name_prefix}-${var.environment}-allow-internal"
  network     = google_compute_network.vpc.name
  project     = var.project_id
  description = "Allow internal communication within the VPC subnet and pod/service ranges"

  allow {
    protocol = "icmp"
  }

  allow {
    protocol = "tcp"
    ports    = ["0-65535"]
  }

  allow {
    protocol = "udp"
    ports    = ["0-65535"]
  }

  source_ranges = [
    "10.10.0.0/24",
    "10.11.0.0/16",
    "10.12.0.0/20",
  ]
}

# ---------------------------------------------------------------------------
# Service Account for GKE Nodes (Least Privilege)
# ---------------------------------------------------------------------------
resource "google_service_account" "gke_nodes" {
  account_id   = substr("${var.name_prefix}-${var.environment}-gke-node", 0, 30)
  display_name = "GKE Node Pool Service Account"
  project      = var.project_id
}

resource "google_project_iam_member" "gke_node_roles" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/monitoring.viewer",
    "roles/stackdriver.resourceMetadata.writer",
    "roles/artifactregistry.reader",
  ])

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.gke_nodes.email}"
}

# ---------------------------------------------------------------------------
# GKE Cluster (Zonal Standard Cluster - covered by GCP $74.40/mo free credit)
# ---------------------------------------------------------------------------
resource "google_container_cluster" "primary" {
  name     = "${var.name_prefix}-${var.environment}-gke"
  location = var.gke_zone
  project  = var.project_id

  # Zonal cluster management fee is credited 100% by Google Cloud's monthly $74.40 free tier credit.
  # Terraform best practice: remove the default node pool and create a separately managed node pool.
  remove_default_node_pool = true
  initial_node_count       = 1

  network    = google_compute_network.vpc.name
  subnetwork = google_compute_subnetwork.subnet.name

  networking_mode = "VPC_NATIVE"
  ip_allocation_policy {
    cluster_secondary_range_name  = google_compute_subnetwork.subnet.secondary_ip_range[0].range_name
    services_secondary_range_name = google_compute_subnetwork.subnet.secondary_ip_range[1].range_name
  }

  node_config {
    machine_type = var.gke_machine_type
    disk_size_gb = var.gke_disk_size_gb
    disk_type    = var.gke_disk_type
  }

  deletion_protection = var.gke_deletion_protection
  resource_labels     = local.common_labels

  depends_on = [
    google_compute_subnetwork.subnet,
    google_project_iam_member.gke_node_roles,
  ]
}

# ---------------------------------------------------------------------------
# GKE Node Pool (1 Node with e2-micro & 30GB pd-standard - Always Free Tier)
# ---------------------------------------------------------------------------
resource "google_container_node_pool" "primary_nodes" {
  name       = "${var.name_prefix}-${var.environment}-node-pool"
  location   = var.gke_zone
  cluster    = google_container_cluster.primary.name
  project    = var.project_id
  node_count = var.gke_node_count

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    preemptible  = false
    spot         = false
    machine_type = var.gke_machine_type
    disk_size_gb = var.gke_disk_size_gb
    disk_type    = var.gke_disk_type

    service_account = google_service_account.gke_nodes.email
    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform"
    ]

    labels = local.common_labels

    metadata = {
      disable-legacy-endpoints = "true"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }
}
