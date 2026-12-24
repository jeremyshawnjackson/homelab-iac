resource "proxmox_virtual_environment_vm" "mgmt" {
  name      = "mgmt"
  node_name = var.node
  vm_id     = 200
  tags      = ["homelab", "mgmt"]

  # Last, after the cluster nodes. See the start order in k3s.tf.
  on_boot = true

  startup {
    order = 3
  }

  scsi_hardware = "virtio-scsi-single"

  clone {
    vm_id = var.template_id
    full  = true
  }

  agent {
    enabled = true # agent package installed by Ansible (roles/base)
  }

  cpu {
    cores = 2
    type  = "host"
  }

  # Ansible, kubectl and a kubeconfig, and no workload, so 2 GB covers the OS
  # with room to spare. Ballooning is off here too: floating defaults to 0,
  # which Proxmox reads as a disabled balloon driver, so this is a fixed
  # reservation like the cluster nodes'.
  memory {
    dedicated = 2048
  }

  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = 32
    discard      = "on"
    ssd          = true
    iothread     = true
  }

  network_device {
    bridge = "vmbr0"
  }

  initialization {
    datastore_id = "local-lvm"

    ip_config {
      ipv4 {
        address = var.mgmt_lan_ip
        gateway = var.lan_gateway
      }
    }

    dns {
      servers = ["1.1.1.1"]
    }

    user_account {
      username = "admin"
      keys     = [var.ssh_public_key]
    }
  }

  operating_system {
    type = "l26"
  }

  serial_device {}
}
