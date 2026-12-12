# SPDX-License-Identifier: MIT
output "lobby_address" {
  description = "Public IPv4 of the host: lobby.advertise_ip, and what players connect to."
  value       = oci_core_instance.lobby.public_ip
}

output "ssh_command" {
  description = "How to log in."
  value       = "ssh ubuntu@${oci_core_instance.lobby.public_ip}"
}
