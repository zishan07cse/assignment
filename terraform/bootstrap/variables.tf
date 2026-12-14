variable "region" {
  type    = string
  default = "us-east-1"
}

variable "name_prefix" {
  type    = string
  default = "devops-task"
}

variable "ecr_repository_name" {
  type    = string
  default = "devops-task"
}

variable "github_repository" {
  description = "OWNER/REPO allowed to assume the CI role via OIDC"
  type        = string
}
