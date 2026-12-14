variable "environment" {
  description = "Deployment environment name"
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be 'staging' or 'production'."
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "architecture" {
  description = "CPU architecture of the instance (the image is published for both)"
  type        = string
  default     = "x86_64"
  validation {
    condition     = contains(["x86_64", "arm64"], var.architecture)
    error_message = "architecture must be x86_64 or arm64."
  }
}

variable "instance_type" {
  description = "Must match var.architecture (t3.* = x86_64, t4g.* = arm64)"
  type        = string
  default     = "t3.micro"
}

variable "ecr_repository_name" {
  type    = string
  default = "devops-task"
}

variable "allowed_ingress_cidrs" {
  description = "CIDRs allowed to reach the app port. Tighten for staging."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "host_port" {
  description = "Port exposed on the instance"
  type        = number
  default     = 80
}

variable "app_port" {
  description = "Port the container listens on"
  type        = number
  default     = 8080
}

variable "log_level" {
  type    = string
  default = "info"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for container logs"
  type        = number
  default     = 14
}

variable "root_volume_gb" {
  type    = number
  default = 8
}
