variable "proxmox_endpoint" {
  type        = string
  description = "e.g. https://pve1.lan:8006/"
}

variable "proxmox_api_token" {
  type        = string
  sensitive   = true
  description = "Format: user@realm!tokenid=secret"
}

variable "proxmox_insecure" {
  type    = bool
  default = true
}

variable "template_vm_id" {
  type    = number
  default = 9000
}

variable "template_node" {
  type        = string
  description = "Proxmox node that holds the Packer template"
}

variable "disk_interface" {
  type        = string
  default     = "scsi0"
  description = "Boot disk slot of the template (scsi0 for the Packer template; imported cloud images often use virtio0). It is resized in place on clone."

  validation {
    condition     = can(regex("^(scsi|virtio|sata|ide)[0-9]+$", var.disk_interface))
    error_message = "disk_interface must look like scsi0, virtio0, sata0 or ide0."
  }
}

variable "datastore" {
  type    = string
  default = "local-lvm"
}

variable "bridge" {
  type    = string
  default = "vmbr0"
}

variable "vlan_id" {
  type    = number
  default = null
}

variable "gateway" {
  type = string
}

variable "cidr_prefix" {
  type    = number
  default = 24
}

variable "dns_servers" {
  type    = list(string)
  default = ["1.1.1.1", "9.9.9.9"]
}

variable "dns_domain" {
  type    = string
  default = "lan"
}

variable "ssh_username" {
  type    = string
  default = "ubuntu"
}

variable "ssh_public_keys" {
  type = list(string)
}

variable "ssh_private_key_file" {
  type        = string
  default     = "~/.ssh/id_ed25519"
  description = "Written into the generated Ansible inventory"
}

variable "vms" {
  description = <<-EOT
    The cluster VMs. role is one of: loadbalancer, control_plane, worker.
    node = Proxmox node to place the VM on (spread them for real HA).
  EOT
  type = map(object({
    vm_id      = number
    role       = string
    node       = string
    ip         = string
    cores      = number
    memory     = number           # MiB
    memory_min = optional(number) # MiB balloon floor; omit to disable reclaim
    disk       = number           # GiB
  }))

  validation {
    condition     = alltrue([for v in var.vms : contains(["loadbalancer", "control_plane", "worker"], v.role)])
    error_message = "role must be loadbalancer, control_plane or worker."
  }

  validation {
    condition     = length([for v in var.vms : v if v.role == "control_plane"]) % 2 == 1
    error_message = "Use an odd number of control planes for etcd quorum."
  }
}
