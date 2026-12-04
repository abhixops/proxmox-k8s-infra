packer {
  required_plugins {
    proxmox = {
      version = ">= 1.2.2"
      source  = "github.com/hashicorp/proxmox"
    }
  }
}

source "proxmox-iso" "ubuntu" {
  # --- Proxmox connection ---
  proxmox_url              = var.proxmox_url
  username                 = var.proxmox_token_id
  token                    = var.proxmox_token_secret
  insecure_skip_tls_verify = var.proxmox_insecure
  node                     = var.proxmox_node

  # --- Template identity ---
  vm_id                = var.template_vm_id
  vm_name              = var.template_name
  template_description = "Ubuntu Server 24.04 LTS, built by Packer on ${timestamp()}"
  tags                 = "ubuntu;template;packer"

  # --- Installer ISO (upload it to Proxmox ISO storage first) ---
  boot_iso {
    type             = "scsi"
    iso_file         = var.iso_file
    iso_checksum     = var.iso_checksum
    iso_storage_pool = var.iso_storage_pool
    unmount          = true
  }

  # --- Hardware ---
  os              = "l26"
  bios            = "seabios"
  machine         = "q35"
  cpu_type        = "host"
  cores           = 2
  memory          = 2048
  qemu_agent      = true
  scsi_controller = "virtio-scsi-single"

  disks {
    type         = "scsi"
    disk_size    = var.disk_size
    storage_pool = var.vm_storage_pool
    format       = "raw"
    io_thread    = true
    discard      = true
    ssd          = true
  }

  network_adapters {
    model    = "virtio"
    bridge   = var.bridge
    vlan_tag = var.vlan_tag
  }

  # Cloud-init drive so Terraform can inject IPs, users and SSH keys on clone
  cloud_init              = true
  cloud_init_storage_pool = var.vm_storage_pool

  # --- Ubuntu autoinstall over Packer's HTTP server ---
  http_content = {
    "/meta-data" = ""
    "/user-data" = templatefile("${path.root}/http/user-data.pkrtpl.hcl", {
      username        = var.ssh_username
      password_hash   = var.ssh_password_hash
      ssh_public_key  = var.ssh_public_key
      timezone        = var.timezone
    })
  }
  http_bind_address = var.http_bind_address
  http_port_min     = 8802
  http_port_max     = 8802

  boot_wait = "10s"
  boot_command = [
    "c<wait>",
    "linux /casper/vmlinuz --- autoinstall ds=\"nocloud-net;seedfrom=http://{{ .HTTPIP }}:{{ .HTTPPort }}/\"",
    "<enter><wait>",
    "initrd /casper/initrd",
    "<enter><wait>",
    "boot<enter>"
  ]

  # --- Packer SSH (temporary password login during build only) ---
  ssh_username = var.ssh_username
  ssh_password = var.ssh_password
  ssh_timeout  = "30m"
  ssh_pty      = true
}

build {
  name    = "ubuntu-2404-template"
  sources = ["source.proxmox-iso.ubuntu"]

  # Wait for cloud-init from the installer to finish before touching anything
  provisioner "shell" {
    inline = [
      "while [ ! -f /var/lib/cloud/instance/boot-finished ]; do echo 'Waiting for cloud-init...'; sleep 2; done",
    ]
  }

  provisioner "file" {
    source      = "${path.root}/files/99-pve.cfg"
    destination = "/tmp/99-pve.cfg"
  }

  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S -E bash '{{ .Path }}'"
    script          = "${path.root}/scripts/cleanup.sh"
  }
}
