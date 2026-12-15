# SPDX-License-Identifier: MIT
output "lobby_address" {
  description = "Public IPv4 of the host: lobby.advertise_ip, and what players connect to."
  value       = oci_core_instance.lobby.public_ip
}

output "ssh_command" {
  description = "How to log in."
  value       = "ssh ubuntu@${oci_core_instance.lobby.public_ip}"
}

output "bastion_ocid" {
  description = "OCID of the deploy Bastion (the deploy environment's OCI_BASTION_OCID)."
  value       = oci_bastion_bastion.deploy.id
}

output "deploy_user_ocid" {
  description = "OCID of the deploy-only IAM user (the deploy environment's OCI_USER_OCID)."
  value       = oci_identity_user.deploy.id
}

output "deploy_api_key_fingerprint" {
  description = "Fingerprint of the deploy API key once deploy_api_public_key_path is set (OCI_FINGERPRINT); null before that."
  value       = length(oci_identity_api_key.deploy) > 0 ? oci_identity_api_key.deploy[0].fingerprint : null
}
