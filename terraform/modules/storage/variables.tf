variable "project_id" { type = string }
variable "region" { type = string }
variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "labels" { type = map(string) }
variable "artifact_repo_location" { type = string }
variable "artifact_repo_admin_members" {
  type    = list(string)
  default = []
}
variable "artifact_repo_writer_members" {
  type    = list(string)
  default = []
}
variable "artifact_repo_reader_members" {
  type    = list(string)
  default = []
}
