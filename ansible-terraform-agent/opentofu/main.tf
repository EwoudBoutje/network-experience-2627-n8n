locals {
  spec    = jsondecode(var.deployment_spec_json)
  proxmox = local.spec.proxmox

  # for_each op de VM-sleutel: een VM toevoegen of weghalen raakt alleen die VM.
  vms = {
    for vm in local.spec.vms : vm.key => merge(vm, {
      template_vmid = try(vm.template_vmid, null)
      iso_file_id   = try(vm.iso_file_id, null)
      disk_format   = try(vm.disk_format, null)
    })
  }

  # Ansible controleert deze tags voordat het een VM configureert.
  tags = sort(["infra-agent", local.spec.deployment_id])
}

resource "proxmox_virtual_environment_vm" "vm" {
  for_each = local.vms

  name        = "${local.spec.deployment_id}-${each.key}"
  description = "Deployment ${local.spec.deployment_id}, VM ${each.key}. Beheerd door OpenTofu; niet manueel wijzigen."
  node_name   = local.proxmox.node
  vm_id       = each.value.vmid
  # Vaste pool, aangemaakt door de Proxmox-beheerder: het token heeft alleen daarbinnen rechten.
  pool_id = local.proxmox.pool
  # Bij een nieuwe VM zonder kloon controleert Proxmox tags buiten de pool om, en dat mag het token niet.
  # infra-tf zet ze daarom zelf, zodra de VM in de pool zit.
  tags = each.value.iso_file_id != null ? null : local.tags

  started = true
  on_boot = false

  # Een VM komt ofwel van een template (kloon), ofwel van een ISO die zichzelf installeert.
  dynamic "clone" {
    for_each = each.value.template_vmid != null ? [each.value.template_vmid] : []
    content {
      vm_id = clone.value
      full  = true
    }
  }

  dynamic "cdrom" {
    for_each = each.value.iso_file_id != null ? [each.value.iso_file_id] : []
    content {
      file_id   = cdrom.value
      interface = "ide2"
    }
  }

  # De lege schijf start niet op, dus de eerste keer start de ISO; daarna de schijf.
  boot_order = each.value.iso_file_id != null ? ["scsi0", "ide2"] : null

  # Tijdens de installatie reageert een VM niet op afsluiten.
  stop_on_destroy = each.value.iso_file_id != null

  agent {
    # IP-adressen komen via de guest agent: die zit in het template of wordt mee geïnstalleerd.
    enabled = true
    timeout = "10m"

    # Een installatie duurt te lang om op te wachten binnen apply; infra-tf volgt ze zelf op.
    dynamic "wait_for_ip" {
      for_each = each.value.iso_file_id != null ? [1] : []
      content {
        disabled = true
      }
    }
  }

  cpu {
    cores = each.value.cpu
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = each.value.memory_mb
  }

  disk {
    # Moet overeenkomen met de schijf van het template (cloud images: scsi0) en met iso/*.cfg (/dev/sda).
    datastore_id = local.proxmox.storage
    interface    = "scsi0"
    size         = each.value.disk_gb
    # Alleen voor een ISO op een map (dir, nfs): qcow2, want raw kan daar geen snapshots.
    file_format = each.value.disk_format
  }

  network_device {
    bridge  = local.proxmox.bridge
    vlan_id = try(local.proxmox.vlan, null)
  }

  operating_system {
    type = "l26"
  }

  # Cloud images verwachten vaak een seriële console.
  serial_device {}

  # Cloud-init, alleen voor templates. Bij een ISO staan deze instellingen in de ISO zelf.
  dynamic "initialization" {
    for_each = each.value.template_vmid != null ? [1] : []
    content {
      datastore_id = local.proxmox.storage

      ip_config {
        ipv4 {
          address = "dhcp"
        }
      }

      user_account {
        username = var.admin_username
        keys     = [trimspace(var.admin_ssh_public_key)]
      }
    }
  }

  lifecycle {
    ignore_changes = [tags]
  }
}
