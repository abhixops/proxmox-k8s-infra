output "vms" {
  value = { for name, vm in var.vms : name => "${vm.ip} (${vm.role} on ${vm.node})" }
}

output "inventory_file" {
  value = abspath(local_file.ansible_inventory.filename)
}
