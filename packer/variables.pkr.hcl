variable "proxmox_url" {
  type        = string
  description = "Proxmox API URL, e.g. https://pve1.lan:8006/api2/json"
}

variable "proxmox_token_id" {
  type        = string
  description = "API token ID, e.g. packer@pve!packer"
}

variable "proxmox_token_secret" {
  type      = string
  sensitive = true
}

variable "proxmox_insecure" {
  type    = bool
  default = true
}

variable "proxmox_node" {
  type        = string
  description = "Proxmox node the template is built on"
}

variable "template_vm_id" {
  type    = number
  default = 9000
}

variable "template_name" {
  type    = string
  default = "ubuntu-2404-template"
}

variable "iso_file" {
  type        = string
  description = "ISO already on Proxmox storage"
  default     = "local:iso/ubuntu-24.04.3-live-server-amd64.iso"
}

variable "iso_checksum" {
  type        = string
  description = "sha256:<hash> of the ISO, or \"none\" to skip"
  default     = "none"
}

variable "iso_storage_pool" {
  type    = string
  default = "local"
}

variable "vm_storage_pool" {
  type    = string
  default = "local-lvm"
}

variable "disk_size" {
  type    = string
  default = "20G"
}

variable "bridge" {
  type    = string
  default = "vmbr0"
}

variable "vlan_tag" {
  type    = string
  default = ""
}

variable "http_bind_address" {
  type        = string
  description = "IP of the machine running Packer, reachable from the VM during install"
  default     = "0.0.0.0"
}

variable "ssh_username" {
  type    = string
  default = "ubuntu"
}

variable "ssh_password" {
  type        = string
  sensitive   = true
  description = "Temporary build password (password login is disabled again by Ansible)"
}

variable "ssh_password_hash" {
  type        = string
  sensitive   = true
  description = "SHA-512 crypt of ssh_password: mkpasswd -m sha-512 (or openssl passwd -6)"
}

variable "ssh_public_key" {
  type        = string
  description = "Public key baked into the template user"
}

variable "timezone" {
  type    = string
  default = "Etc/UTC"
}
