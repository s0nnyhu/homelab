variable "proxmox_url" {
  type    = string
  default = env("PROXMOX_URL")
}

variable "proxmox_token_id" {
  type    = string
  default = env("PROXMOX_TOKEN_ID")
}

variable "proxmox_token_secret" {
  type      = string
  default   = env("PROXMOX_TOKEN_SECRET")
  sensitive = true # jamais affiché dans les journaux
}

variable "node" {
  type        = string
  description = "Nœud Proxmox où construire le template"
  default     = "pve1"
}

variable "vm_id" {
  type    = number
  default = 9000
}

variable "iso_file" {
  type    = string
  default = "local:iso/ubuntu-24.04.3-live-server-amd64.iso"
}

variable "ssh_password" {
  type      = string
  default   = env("PACKER_SSH_PASSWORD")
  sensitive = true
}
