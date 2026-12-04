#!/usr/bin/env bash
# Generalise the VM so every Terraform clone boots as a fresh machine.
set -euxo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get -y dist-upgrade
apt-get -y autoremove --purge
apt-get clean

# Cloud-init: use the Proxmox cloud-init drive, forget installer config
mv /tmp/99-pve.cfg /etc/cloud/cloud.cfg.d/99-pve.cfg
rm -f /etc/cloud/cloud.cfg.d/99-installer.cfg \
      /etc/cloud/cloud.cfg.d/90-installer-network.cfg \
      /etc/cloud/cloud.cfg.d/subiquity-disable-cloudinit-networking.cfg \
      /etc/cloud/cloud-init.disabled
rm -f /etc/netplan/00-installer-config*.yaml /etc/netplan/50-cloud-init.yaml
cloud-init clean --logs --seed

# Unique identity per clone
rm -f /etc/ssh/ssh_host_*
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -s /etc/machine-id /var/lib/dbus/machine-id

# Regenerate SSH host keys on first boot (cloud-init also does this; belt and braces)
cat >/etc/systemd/system/regen-ssh-host-keys.service <<'EOF'
[Unit]
Description=Regenerate SSH host keys
Before=ssh.service
ConditionPathExistsGlob=!/etc/ssh/ssh_host_*_key

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
EOF
systemctl enable regen-ssh-host-keys.service

# Logs, history, temp
find /var/log -type f -exec truncate -s 0 {} \;
rm -rf /tmp/* /var/tmp/*
rm -f /root/.bash_history /home/*/.bash_history
sync
