# SPDX-License-Identifier: MIT
# A public subnet and the security list, the one place that decides who can
# connect: admin_cidrs for ssh, player_cidrs for the game ports. Both are empty
# by default, so nothing is open.

locals {
  player_tcp = setproduct(var.lobby_tcp_ports, var.player_cidrs)
  player_udp = setproduct(
    concat(
      [{ min = var.relay_udp_start, max = var.relay_udp_end }],
      [for port in var.state_udp_ports : { min = port, max = port }],
    ),
    var.player_cidrs,
  )
}

resource "oci_core_vcn" "lobby" {
  compartment_id = var.compartment_ocid
  cidr_blocks    = ["10.0.0.0/16"]
  display_name   = "ssx3-lobby-vcn"
  dns_label      = "ssx3lobby"
}

resource "oci_core_internet_gateway" "lobby" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.lobby.id
  display_name   = "ssx3-lobby-igw"
  enabled        = true
}

resource "oci_core_route_table" "lobby" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.lobby.id
  display_name   = "ssx3-lobby-rt"

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.lobby.id
  }
}

resource "oci_core_security_list" "lobby" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.lobby.id
  display_name   = "ssx3-lobby-seclist"

  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }

  dynamic "ingress_security_rules" {
    for_each = toset(var.admin_cidrs)
    content {
      source   = ingress_security_rules.value
      protocol = "6" # TCP
      tcp_options {
        min = 22
        max = 22
      }
    }
  }

  # Bastion (bastion.tf): its private endpoint may reach SSH only.
  ingress_security_rules {
    source   = local.bastion_subnet_cidr
    protocol = "6" # TCP
    tcp_options {
      min = 22
      max = 22
    }
  }

  dynamic "ingress_security_rules" {
    for_each = local.player_tcp
    content {
      source   = ingress_security_rules.value[1]
      protocol = "6" # TCP
      tcp_options {
        min = ingress_security_rules.value[0]
        max = ingress_security_rules.value[0]
      }
    }
  }

  dynamic "ingress_security_rules" {
    for_each = local.player_udp
    content {
      source   = ingress_security_rules.value[1]
      protocol = "17" # UDP
      udp_options {
        min = ingress_security_rules.value[0].min
        max = ingress_security_rules.value[0].max
      }
    }
  }
}

resource "oci_core_subnet" "lobby" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.lobby.id
  cidr_block                 = "10.0.1.0/24"
  display_name               = "ssx3-lobby-subnet"
  dns_label                  = "lobby"
  route_table_id             = oci_core_route_table.lobby.id
  security_list_ids          = [oci_core_security_list.lobby.id]
  prohibit_public_ip_on_vnic = false
}
