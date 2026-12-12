# SPDX-License-Identifier: MIT
terraform {
  required_version = ">= 1.6.0"

  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 7.0"
    }
  }
}

# Credentials come from ~/.oci/config, never from this folder.
provider "oci" {
  config_file_profile = var.config_profile
  region              = var.region
}
