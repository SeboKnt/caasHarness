variable "project_id" {
  description = "Google Cloud project ID."
  type        = string
}

variable "name_prefix" {
  description = "Prefix used for resource names."
  type        = string
  default     = "ai-lab"
}

variable "environment" {
  description = "Environment name (dev, staging, prod)."
  type        = string
  default     = "dev"
}

variable "labels" {
  description = "Common labels applied to supported resources."
  type        = map(string)
  default     = {}
}

variable "gke_region" {
  description = "Region for the GKE VPC subnet. Note: GCP Compute Engine Always Free tier for e2-micro is only available in us-central1, us-west1, or us-east1."
  type        = string
  default     = "us-central1"
}

variable "gke_zone" {
  description = "Zone for the GKE zonal cluster. Zonal cluster management fee is covered by GCP Free Tier credit ($74.40/mo)."
  type        = string
  default     = "us-central1-a"
}

variable "gke_machine_type" {
  description = "Machine type for the GKE node. e2-micro is part of GCP Always Free tier."
  type        = string
  default     = "e2-micro"
}

variable "gke_disk_size_gb" {
  description = "Disk size in GB for the GKE node. GCP Always Free tier provides up to 30 GB standard persistent disk."
  type        = number
  default     = 30
}

variable "gke_disk_type" {
  description = "Disk type for the GKE node. Must be pd-standard for Always Free tier."
  type        = string
  default     = "pd-standard"
}

variable "gke_node_count" {
  description = "Number of worker nodes. 1 node of e2-micro stays within Always Free tier limits."
  type        = number
  default     = 1
}

variable "gke_deletion_protection" {
  description = "Whether deletion protection is enabled on the cluster."
  type        = bool
  default     = false
}
