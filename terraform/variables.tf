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
  type        = bool
  default     = true
  description = "Skip TLS certificate verification for the Proxmox API. Fine for the default self-signed cert; set false once the API has a trusted cert."
}

variable "template_vm_id" {
  type        = number
  default     = 9000
  description = "VM ID of the Packer-built template to clone"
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
  type        = string
  default     = "local-lvm"
  description = "Proxmox storage for the VM disks and the cloud-init drive"
}

variable "bridge" {
  type        = string
  default     = "vmbr0"
  description = "Proxmox bridge the VM NICs attach to"
}

variable "vlan_id" {
  type        = number
  default     = null
  description = "VLAN tag for the VM NICs; null for untagged"

  validation {
    condition     = var.vlan_id == null ? true : (var.vlan_id >= 1 && var.vlan_id <= 4094)
    error_message = "vlan_id must be null or between 1 and 4094."
  }
}

variable "gateway" {
  type        = string
  description = "IPv4 default gateway for the VMs"

  validation {
    condition     = can(regex("^\\d+\\.\\d+\\.\\d+\\.\\d+$", var.gateway)) && can(cidrhost("${var.gateway}/32", 0))
    error_message = "gateway must be a plain IPv4 address."
  }
}

variable "cidr_prefix" {
  type        = number
  default     = 24
  description = "Prefix length of the VM subnet (24 = 255.255.255.0)"

  validation {
    condition     = var.cidr_prefix >= 8 && var.cidr_prefix <= 30
    error_message = "cidr_prefix must be between 8 and 30."
  }
}

variable "dns_servers" {
  type        = list(string)
  default     = ["1.1.1.1", "9.9.9.9"]
  description = "DNS resolvers written into cloud-init"
}

variable "dns_domain" {
  type        = string
  default     = "lan"
  description = "DNS search domain written into cloud-init"
}

variable "ssh_username" {
  type        = string
  default     = "ubuntu"
  description = "User cloud-init creates; Ansible connects as this user"
}

variable "ssh_public_keys" {
  type        = list(string)
  description = "Public keys authorized for ssh_username. Password login is disabled, so at least one is required."

  validation {
    condition     = length(var.ssh_public_keys) > 0
    error_message = "Provide at least one SSH public key, or the VMs will be unreachable."
  }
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
    memory_min enables balloon reclaim down to that floor. Leave it unset on
    control_plane and worker VMs: the kubelet assumes node memory does not
    shrink, and reclaim can trigger unexpected pod evictions.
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

  validation {
    condition     = length(distinct([for v in var.vms : v.vm_id])) == length(var.vms)
    error_message = "vm_id values must be unique."
  }

  validation {
    condition     = length(distinct([for v in var.vms : v.ip])) == length(var.vms)
    error_message = "ip values must be unique."
  }

  validation {
    condition     = alltrue([for v in var.vms : can(regex("^\\d+\\.\\d+\\.\\d+\\.\\d+$", v.ip)) && can(cidrhost("${v.ip}/32", 0))])
    error_message = "Each ip must be a plain IPv4 address without a /prefix (cidr_prefix is added for you)."
  }

  validation {
    condition     = alltrue([for v in var.vms : v.memory_min == null ? true : v.memory_min <= v.memory])
    error_message = "memory_min must be less than or equal to memory."
  }
}
