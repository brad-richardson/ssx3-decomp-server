# SPDX-License-Identifier: MIT

variable "config_profile" {
  description = "Profile in ~/.oci/config to use."
  type        = string
  default     = "DEFAULT"
}

variable "region" {
  description = "OCI region. Always Free instances only exist in the tenancy's home region."
  type        = string
}

variable "tenancy_ocid" {
  description = "OCID of the tenancy. The budget has to live there."
  type        = string
}

variable "compartment_ocid" {
  description = "OCID of the compartment for the network and the instance. The tenancy's own OCID works too."
  type        = string
}

variable "availability_domain" {
  description = "Availability domain, as `oci iam availability-domain list` prints it."
  type        = string
}

variable "ssh_public_key_path" {
  description = "SSH public key for the image's ubuntu user."
  type        = string
}

variable "admin_cidrs" {
  description = "Who can reach ssh. Empty: nobody."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for cidr in var.admin_cidrs : can(cidrhost(cidr, 0)) && !endswith(cidr, "/0")])
    error_message = "admin_cidrs must be valid CIDRs and not open to the world."
  }
}

variable "player_cidrs" {
  description = "Who can reach the game ports. Empty: nobody."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for cidr in var.player_cidrs : can(cidrhost(cidr, 0))])
    error_message = "player_cidrs must be valid CIDRs."
  }
}

variable "lobby_tcp_ports" {
  description = "The lobby, game and buddy ports from lobby.toml."
  type        = list(number)
  default     = [11000, 10901, 13505]
}

variable "relay_udp_start" {
  description = "relay.port_start from lobby.toml."
  type        = number
  default     = 3658
}

variable "relay_udp_end" {
  description = "relay.port_end from lobby.toml."
  type        = number
  default     = 4657
}

variable "state_udp_ports" {
  description = "state_sync ports from lobby.toml, if you turn that on."
  type        = list(number)
  default     = []
}

variable "ocpus" {
  description = "Arm cores."
  type        = number
  default     = 1
}

variable "memory_gb" {
  description = "Memory in GB."
  type        = number
  default     = 6
}

variable "boot_volume_gb" {
  description = "Boot volume size in GB."
  type        = number
  default     = 50
}

variable "os_version" {
  description = "Ubuntu LTS version. The newest image of it is used."
  type        = string
  default     = "26.04"
}

variable "instance_name" {
  description = "Display name of the instance."
  type        = string
  default     = "ssx3-lobby"
}

variable "budget_amount" {
  description = "Monthly amount to alert at, in the tenancy's currency."
  type        = number
  default     = 10
}

variable "budget_alert_email" {
  description = "Who gets the budget alerts (comma-separated)."
  type        = string
}

variable "deploy_api_public_key_path" {
  description = "Public key file for the deploy CI user's OCI API key. Empty: no key is created. The private key is never a Terraform input."
  type        = string
  default     = ""
}

variable "bastion_client_cidrs" {
  description = "Who may SSH to the Bastion endpoint itself (session use also needs the deploy identity and session key). World-open by default because hosted CI runner addresses are ephemeral."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = alltrue([for cidr in var.bastion_client_cidrs : can(cidrhost(cidr, 0))])
    error_message = "bastion_client_cidrs must contain valid CIDRs."
  }
}
