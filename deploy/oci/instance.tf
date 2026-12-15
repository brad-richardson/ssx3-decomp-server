# SPDX-License-Identifier: MIT
# One Arm instance that fits OCI's Always Free allowance with the default size.

data "oci_core_images" "ubuntu" {
  compartment_id           = var.compartment_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = var.os_version
  shape                    = "VM.Standard.A1.Flex"
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"

  # Full images only: the Minimal ones lack parts of cloud-init.
  filter {
    name   = "display_name"
    values = ["^Canonical-Ubuntu-${var.os_version}-aarch64-.*"]
    regex  = true
  }
}

resource "oci_core_instance" "lobby" {
  compartment_id      = var.compartment_ocid
  availability_domain = var.availability_domain
  display_name        = var.instance_name
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    ocpus         = var.ocpus
    memory_in_gbs = var.memory_gb
  }

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu.images[0].id
    boot_volume_size_in_gbs = var.boot_volume_gb
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.lobby.id
    assign_public_ip = true
    display_name     = "ssx3-lobby-vnic"
  }

  # Managed Bastion SSH sessions need the agent Bastion plugin.
  agent_config {
    plugins_config {
      name          = "Bastion"
      desired_state = "ENABLED"
    }
  }

  metadata = {
    ssh_authorized_keys = file(pathexpand(var.ssh_public_key_path))
    user_data           = filebase64("${path.module}/cloud-init.yaml")
  }

  lifecycle {
    # A newer Ubuntu image or an edited cloud-init.yaml would otherwise replace
    # a running host on the next apply, and so would another availability
    # domain. To rebuild it on purpose, in the domain from terraform.tfvars:
    # tofu apply -replace=oci_core_instance.lobby
    ignore_changes = [
      availability_domain,
      source_details[0].source_id,
      metadata["user_data"],
    ]
  }
}
