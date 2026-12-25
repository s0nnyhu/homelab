locals {
  date_build = formatdate("YYYY-MM-DD", timestamp())
}

source "proxmox-iso" "ubuntu" {
  # --- Connexion à Proxmox ---
  proxmox_url              = var.proxmox_url
  username                 = var.proxmox_token_id
  token                    = var.proxmox_token_secret
  insecure_skip_tls_verify = true # certificat auto-signé (corrigé au chapitre 13)
  node                     = var.node

  # --- La VM temporaire ---
  vm_id                = var.vm_id
  vm_name              = "tpl-ubuntu-2404"
  template_description = "Ubuntu 24.04 — construit par Packer le ${local.date_build}"
  os                   = "l26"
  cpu_type             = "x86-64-v3"
  cores                = 2
  memory               = 2048
  qemu_agent           = true
  scsi_controller      = "virtio-scsi-single"

  disks {
    type         = "scsi"
    storage_pool = "local-lvm"
    disk_size    = "10G"
    discard      = true
    io_thread    = true
    ssd          = true
  }

  network_adapters {
    model  = "virtio"
    bridge = "vmbr0"
  }

  boot_iso {
    type     = "scsi"
    iso_file = var.iso_file
    unmount  = true
  }

  cloud_init              = true # ajoute le lecteur cloud-init au template
  cloud_init_storage_pool = "local-lvm"

  # --- L'installation automatique ---
  http_directory = "http"
  http_port_min  = 8100
  http_port_max  = 8100
  boot_wait      = "10s"
  boot_command = [
    "<wait>e<wait>",
    "<down><down><down><end>",
    " autoinstall ds=nocloud-net\\;s=http://{{ .HTTPIP }}:{{ .HTTPPort }}/",
    "<f10>"
  ]

  # --- Connexion SSH une fois installé ---
  ssh_username = "packer"
  ssh_password = var.ssh_password
  ssh_timeout  = "30m"
}

build {
  sources = ["source.proxmox-iso.ubuntu"]

  # Attendre que cloud-init ait terminé le premier démarrage
  provisioner "shell" {
    inline = ["cloud-init status --wait || true"]
  }

  # Mises à jour et outils de base
  provisioner "shell" {
    execute_command = "sudo -E bash '{{ .Path }}'"
    inline = [
      "export DEBIAN_FRONTEND=noninteractive",
      "apt-get update",
      "apt-get -y full-upgrade",
      "apt-get -y install curl vim htop jq",
      "systemctl enable qemu-guest-agent"
    ]
  }

  # Nettoyage : rendre l'image « générique » pour qu'elle puisse être clonée
  provisioner "shell" {
    execute_command = "sudo -E bash '{{ .Path }}'"
    inline = [
      # laisser cloud-init gérer le réseau des clones (l'installateur l'avait désactivé)
      "rm -f /etc/cloud/cloud.cfg.d/99-installer.cfg /etc/cloud/cloud.cfg.d/subiquity-disable-cloudinit-networking.cfg",
      "rm -f /etc/netplan/00-installer-config.yaml /etc/netplan/50-cloud-init.yaml",
      # oublier l'identité de cette machine
      "cloud-init clean --logs --seed",
      "truncate -s 0 /etc/machine-id",
      "rm -f /var/lib/dbus/machine-id",
      "rm -f /etc/ssh/ssh_host_*",
      "apt-get -y autoremove --purge && apt-get clean",
      # verrouiller l'utilisateur de construction
      "passwd -l packer",
      "rm -f /etc/sudoers.d/packer"
    ]
  }
}
