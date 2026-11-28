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

# Traffic split. Weights are relative (0-999).
variable "v1_weight" {
  type    = number
  default = 90
}

variable "v2_weight" {
  type    = number
  default = 10
}

# false removes TG-v2 from the forward action entirely (hard rollback).
variable "v2_enabled" {
  type    = bool
  default = true
}

variable "stickiness_enabled" {
  type    = bool
  default = true
}

variable "stickiness_duration" {
  description = "Target group stickiness duration in seconds (1-604800)"
  type        = number
  default     = 3600
}
