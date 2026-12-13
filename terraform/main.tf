resource "proxmox_virtual_environment_vm" "node" {
  for_each = var.vms

  name        = each.key
  node_name   = each.value.node
  vm_id       = each.value.vm_id
  description = "Managed by Terraform (${each.value.role})"
  tags        = ["terraform", "k8s", replace(each.value.role, "_", "-")]

  on_boot         = true
  started         = true
  stop_on_destroy = true

  # Required for the disk's iothread to take effect (provider default is virtio-scsi-pci)
  scsi_hardware = "virtio-scsi-single"

  clone {
    vm_id     = var.template_vm_id
    node_name = var.template_node
    full      = true
  }

  agent {
    enabled = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory
    floating  = coalesce(each.value.memory_min, each.value.memory)
  }

  disk {
    datastore_id = var.datastore
    interface    = var.disk_interface
    size         = each.value.disk
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge  = var.bridge
    model   = "virtio"
    vlan_id = var.vlan_id
  }

  operating_system {
    type = "l26"
  }

  initialization {
    datastore_id = var.datastore

    ip_config {
      ipv4 {
        address = "${each.value.ip}/${var.cidr_prefix}"
        gateway = var.gateway
      }
    }

    dns {
      domain  = var.dns_domain
      servers = var.dns_servers
    }

    user_account {
      username = var.ssh_username
      keys     = var.ssh_public_keys
    }
  }

  lifecycle {
    # Rebuilding the template must not force every VM to be re-cloned
    ignore_changes = [clone]
  }
}

locals {
  by_role = {
    for role in ["loadbalancer", "control_plane", "worker"] :
    role => { for name, vm in var.vms : name => vm.ip if vm.role == role }
  }
}

resource "local_file" "ansible_inventory" {
  filename        = "${path.module}/../ansible/inventory/hosts.ini"
  file_permission = "0644"
  content = templatefile("${path.module}/templates/hosts.ini.tftpl", {
    loadbalancers = local.by_role["loadbalancer"]
    control_plane = local.by_role["control_plane"]
    workers       = local.by_role["worker"]
    ssh_user      = var.ssh_username
    ssh_key       = var.ssh_private_key_file
  })

  depends_on = [proxmox_virtual_environment_vm.node]
}
