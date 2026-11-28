variable "region" {
  type    = string
  default = "us-east-1"
}

variable "project" {
  type    = string
  default = "canary-lab"
}

variable "allowed_cidr" {
  description = "CIDR allowed to reach the ALB on port 80 (your public IP /32)"
  type        = string
}

variable "instance_type" {
  type    = string
  default = "t3.micro"
}

variable "fleet_size" {
  description = "Number of long-lived nginx instances moved between TG-v1 and TG-v2"
  type        = number
  default     = 4
}

variable "initial_version" {
  description = "App version installed on the fleet at first boot"
  type        = string
  default     = "v1"
}

variable "github_repo" {
  description = "owner/name of the repo whose main branch may start rollouts"
  type        = string
  default     = "xjg2010go/myrepo"
}

variable "canary_5xx_threshold" {
  description = "Target 5xx count per minute on the canary TG that aborts a rollout"
  type        = number
  default     = 5
}

variable "stickiness_duration" {
  description = "Target group stickiness duration in seconds (1-604800)"
  type        = number
  default     = 3600
}
