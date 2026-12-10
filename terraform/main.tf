terraform {
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "0.9.9"
    }
  }
}

provider "libvirt" {
  uri = "qemu:///system"
}

locals {
  name         = "coolify"
  username     = "server"
  cpu          = 4
  ram          = 4096
  disk         = 20
  ssh_key      = "~/.ssh/id_coolify.pub"
  ssh_host_key = "~/.ssh/coolify_host_ed25519"
}

resource "libvirt_pool" "coolify" {
  name   = local.name
  type   = "dir"
  target = { path = "/var/lib/libvirt/images/coolify" }
}

resource "libvirt_volume" "ubuntu" {
  name     = "${local.name}.qcow2"
  pool     = libvirt_pool.coolify.name
  capacity = local.disk * 1024 * 1024 * 1024

  target = {
    format = { type = "qcow2" }
  }

  create = {
    content = {
      url = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
    }
  }
}

# Uploading a qcow2 image preserves its original virtual size. Resize it after
# upload and before boot so cloud-init can grow the root filesystem.
resource "terraform_data" "resize_ubuntu" {
  triggers_replace = [libvirt_volume.ubuntu.id]

  lifecycle {
    replace_triggered_by = [libvirt_volume.ubuntu]
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -eu
      capacity=$(virsh -c qemu:///system vol-info --pool '${libvirt_pool.coolify.name}' '${libvirt_volume.ubuntu.name}' --bytes | awk '/^Capacity:/ {print $2}')
      [ -n "$capacity" ]
      if [ "$capacity" -lt ${local.disk * 1024 * 1024 * 1024} ]; then
        virsh -c qemu:///system vol-resize --pool '${libvirt_pool.coolify.name}' '${libvirt_volume.ubuntu.name}' ${local.disk}G
      fi
    EOT
  }
}

resource "libvirt_cloudinit_disk" "init" {
  name = "${local.name}-init"

  meta_data = yamlencode({
    instance-id    = local.name
    local-hostname = local.name
  })

  user_data = "#cloud-config\n${yamlencode({
    users = [{
      name   = local.username
      groups = ["sudo"]
      shell  = "/bin/bash"
      sudo   = "ALL=(ALL) NOPASSWD:ALL"
      ssh_authorized_keys = [
        trimspace(file(pathexpand(local.ssh_key)))
      ]
    }]
    ssh_pwauth = false
    ssh_keys = {
      ed25519_private = file(pathexpand(local.ssh_host_key))
      ed25519_public  = trimspace(file(pathexpand("${local.ssh_host_key}.pub")))
    }
  })}"
}

resource "libvirt_volume" "cloudinit" {
  name = "${local.name}-init.iso"
  pool = libvirt_pool.coolify.name

  create = {
    content = {
      url = libvirt_cloudinit_disk.init.path
    }
  }
}

resource "libvirt_domain" "vm" {
  depends_on  = [terraform_data.resize_ubuntu]
  name        = local.name
  type        = "kvm"
  vcpu        = local.cpu
  memory      = local.ram
  memory_unit = "MiB"
  running     = true

  features = { acpi = true }

  os = {
    type         = "hvm"
    type_arch    = "x86_64"
    type_machine = "q35"
  }

  devices = {
    serials = [{ target = { type = "isa-serial", port = 0 } }]

    disks = [
      {
        source = {
          file = { file = libvirt_volume.ubuntu.path }
        }
        target = { dev = "vda", bus = "virtio" }
        driver = { type = "qcow2" }
      },
      {
        device = "cdrom"
        source = {
          volume = {
            pool   = libvirt_volume.cloudinit.pool
            volume = libvirt_volume.cloudinit.name
          }
        }
        target = { dev = "sda", bus = "sata" }
      }
    ]

    interfaces = [{
      model   = { type = "virtio" }
      source  = { user = {} }
      backend = { type = "passt" }
      port_forward = [{
        proto = "tcp"
        ranges = [
          { start = 2222, to = 22 },
          { start = 8000 },
          { start = 8080, to = 80 },
          { start = 8443, to = 443 },
          { start = 6001 },
          { start = 6002 },
        ]
      }]
    }]
  }
}
