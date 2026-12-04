#cloud-config
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard:
    layout: us
  timezone: ${timezone}
  ssh:
    install-server: true
    allow-pw: true
  # "direct" layout = plain ext4 root partition, so cloud-init growpart can
  # expand it when Terraform gives the clone a bigger disk. No swap (kubelet).
  storage:
    layout:
      name: direct
    swap:
      size: 0
  packages:
    - qemu-guest-agent
    - cloud-init
    - openssh-server
    - curl
    - ca-certificates
    - python3
  identity:
    hostname: ubuntu-template
    username: ${username}
    password: "${password_hash}"
  user-data:
    disable_root: true
    users:
      - name: ${username}
        groups: [adm, sudo]
        lock_passwd: false
        passwd: "${password_hash}"
        shell: /bin/bash
        sudo: ALL=(ALL) NOPASSWD:ALL
        ssh_authorized_keys:
          - ${ssh_public_key}
  late-commands:
    - curtin in-target -- systemctl enable qemu-guest-agent
    - echo '${username} ALL=(ALL) NOPASSWD:ALL' > /target/etc/sudoers.d/${username}
    - chmod 0440 /target/etc/sudoers.d/${username}
