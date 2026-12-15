# SPDX-License-Identifier: MIT
# Deploy access through OCI Bastion: one Bastion in its own private
# subnet, one deploy-only IAM user/group/policy/API key, and (in
# network.tf) one security-list rule allowing that bastion subnet to
# reach TCP 22 on the instance. The instance is touched only to enable
# the Oracle Cloud Agent Bastion plugin (instance.tf), which managed
# SSH sessions require.
#
# This mirrors the lab's live infra/oci/bastion.tf for people running
# their own copy; on Brad's host the lab folder is the live state and
# this copy is never applied separately.
#
# Nothing here creates an OCI API private key: generate the deploy
# keypair outside Terraform and set var.deploy_api_public_key_path to
# the public key file before apply. The private key belongs only in
# the deploy environment's secret store.

locals {
  bastion_subnet_cidr = "10.0.2.0/24"
  deploy_group_name   = "ssx3-lobby-deployers"
}

resource "oci_core_security_list" "bastion" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.lobby.id
  display_name   = "ssx3-lobby-bastion-seclist"

  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }
}

resource "oci_core_subnet" "bastion" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.lobby.id
  cidr_block                 = local.bastion_subnet_cidr
  display_name               = "ssx3-lobby-bastion-subnet"
  dns_label                  = "bastion"
  route_table_id             = oci_core_route_table.lobby.id
  security_list_ids          = [oci_core_security_list.bastion.id]
  prohibit_public_ip_on_vnic = true
}

resource "oci_bastion_bastion" "deploy" {
  compartment_id               = var.compartment_ocid
  target_subnet_id             = oci_core_subnet.bastion.id
  bastion_type                 = "STANDARD"
  name                         = "ssx3-lobby-deploy"
  client_cidr_block_allow_list = var.bastion_client_cidrs
  max_session_ttl_in_seconds   = 3600
}

# Deploy-only identity (tenancy-level resources, hence tenancy_ocid).
# It can create and use bastion sessions and read what session creation
# needs; nothing else, and no console password.
resource "oci_identity_user" "deploy" {
  compartment_id = var.tenancy_ocid
  name           = "ssx3-lobby-deploy"
  description    = "CI deploy identity for ssx3-lobby (Bastion sessions only)."
}

resource "oci_identity_user_capabilities_management" "deploy" {
  user_id                      = oci_identity_user.deploy.id
  can_use_api_keys             = true
  can_use_auth_tokens          = false
  can_use_console_password     = false
  can_use_customer_secret_keys = false
  can_use_smtp_credentials     = false
}

resource "oci_identity_group" "deploy" {
  compartment_id = var.tenancy_ocid
  name           = local.deploy_group_name
  description    = "CI deploy identities for ssx3-lobby (Bastion sessions only)."
}

resource "oci_identity_user_group_membership" "deploy" {
  user_id  = oci_identity_user.deploy.id
  group_id = oci_identity_group.deploy.id
}

resource "oci_identity_api_key" "deploy" {
  count     = var.deploy_api_public_key_path == "" ? 0 : 1
  user_id   = oci_identity_user.deploy.id
  key_value = file(var.deploy_api_public_key_path)
}

resource "oci_identity_policy" "deploy" {
  compartment_id = var.tenancy_ocid
  name           = "ssx3-lobby-deploy-bastion"
  description    = "Deploy CI may only create/use Bastion sessions to the ssx3-lobby bastion/instance."
  statements = [
    "Allow group ${local.deploy_group_name} to manage bastion-session in compartment id ${var.compartment_ocid}",
    "Allow group ${local.deploy_group_name} to use bastion in compartment id ${var.compartment_ocid}",
    "Allow group ${local.deploy_group_name} to inspect bastion in compartment id ${var.compartment_ocid}",
    "Allow group ${local.deploy_group_name} to read instance in compartment id ${var.compartment_ocid}",
  ]
}
