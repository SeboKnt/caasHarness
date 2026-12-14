variable "project_id" { type = string }
variable "name_prefix" { type = string }
variable "environment" { type = string }
variable "labels" {
  type    = map(string)
  default = {}
}

variable "create_secret_versions" {
  type    = bool
  default = false
}

variable "freellmapi_api_key" {
  type      = string
  default   = ""
  sensitive = true
}

variable "github_token" {
  type      = string
  default   = ""
  sensitive = true
}

variable "freellmapi_encryption_key" {
  type      = string
  default   = ""
  sensitive = true
}
