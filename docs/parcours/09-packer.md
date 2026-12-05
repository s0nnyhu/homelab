# 09 — Packer : fabriquer les images par le code

> **Machines** : devbox, pve1, pve2 · **Durée** : 6–8 h · **Prérequis** : 02, 05, 08

## 🎯 Objectif

Remplacer la procédure manuelle du chapitre 02 par du **code** : un fichier Packer qui fabrique le template Ubuntu, identique sur pve1 et pve2, versionné dans Git, reconstructible à tout moment. Au passage : créer un **compte d'automatisation** Proxmox aux droits limités, et gérer ses secrets proprement.

---

## 🧠 Les notions

### Infrastructure immuable

Deux façons de faire évoluer des serveurs :

| Approche | Principe | Problème |
|---|---|---|
| **Mutable** | on installe un serveur, puis on le modifie au fil du temps (mises à jour, réglages à la main) | au bout d'un an, personne ne sait exactement ce qu'il contient ; deux serveurs « identiques » ne le sont plus (*dérive*) |
| **Immuable** | on fabrique une **image** par le code ; pour changer quelque chose, on **refabrique** l'image et on **remplace** les machines | il faut savoir refabriquer vite (d'où Packer) |

> 🏢 **Dans l'entreprise** : Packer fabrique les images de base des machines (il y a un pipeline dédié). Sur GKE, les nœuds eux-mêmes sont remplacés plutôt que modifiés lors des mises à jour.

### Packer

**Packer** (HashiCorp, gratuit) automatise la fabrication d'images :

```
            ┌────────────── Packer ──────────────┐
            │                                    │
 source  ──▶│ 1. crée une VM temporaire          │
 (ISO)      │ 2. installe l'OS (sans intervention)│
            │ 3. se connecte en SSH               │──▶ template Proxmox
            │ 4. exécute les "provisioners"       │    (ou image GCP, AMI AWS…)
            │ 5. nettoie, éteint, convertit       │
            └────────────────────────────────────┘
```

- Une **source** (*builder*) dit **où** et **à partir de quoi** construire : ici `proxmox-iso` (une VM Proxmox démarrée sur l'ISO d'installation d'Ubuntu).
- Les **provisioners** disent **quoi** faire dans la VM (commandes shell, Ansible…).
- Le langage est le **HCL** (HashiCorp Configuration Language), le même que Terraform au chapitre 10 : ce chapitre est aussi une introduction à sa syntaxe.

### L'installation automatique d'Ubuntu (« autoinstall »)

L'ISO d'installation d'Ubuntu Server sait s'installer **sans aucune question** si on lui fournit un fichier de réponses **autoinstall** (au format cloud-init). Packer démarre la VM sur l'ISO, **tape au clavier** une option de démarrage qui dit « va chercher ton fichier de réponses sur ce serveur web », et sert ce fichier avec un petit serveur HTTP intégré :

```
 devbox (Packer)                                   VM temporaire (sur pve1)
 ┌──────────────────────┐   API Proxmox            ┌──────────────────────────┐
 │ packer build         │ ───────────────────────▶ │ démarre sur l'ISO Ubuntu  │
 │                      │   frappes clavier (VNC)  │ menu GRUB : "autoinstall  │
 │                      │ ───────────────────────▶ │  ds=nocloud-net;s=http:// │
 │ serveur HTTP :8100   │ ◀── GET /user-data ───── │  192.168.1.20:8100/"      │
 │ (dossier http/)      │                          │ installe Ubuntu seul      │
 │                      │ ──── SSH ──────────────▶ │ provisioners, nettoyage   │
 └──────────────────────┘                          └──────────────────────────┘
```

Conséquence importante : la VM doit pouvoir **joindre la devbox** sur le port du serveur HTTP. Ton pare-feu nftables (chapitre 04) devra l'autoriser.

### Comptes d'automatisation et jetons d'API

On ne donne **jamais** le mot de passe root à un outil. On crée :
- un **utilisateur** dédié (`automation@pve`, dans le *realm* Proxmox `pve`, sans accès au système Linux) ;
- un **rôle** contenant uniquement les **privilèges** nécessaires (créer des VM, les configurer, utiliser les stockages…) ;
- un **jeton d'API** (*API token*) pour cet utilisateur : une clé secrète qu'on peut révoquer à tout moment, sans toucher au compte.

C'est le **principe du moindre privilège** : si le jeton fuit, l'attaquant ne peut faire que ce que le rôle permet.

### Les secrets sur la devbox : direnv

Le jeton ne doit **jamais** être dans Git. On le met dans un fichier `.envrc` (ignoré par Git, voir le `.gitignore` du chapitre 05) que **direnv** charge automatiquement quand tu entres dans le dossier, et décharge quand tu en sors.

---

## 🛠️ Pas à pas

### Étape 1 — Créer le compte d'automatisation

```bash
# Sur pve1 (la configuration des utilisateurs est partagée dans le cluster)
pveum role add Automatisation -privs "VM.Allocate VM.Clone VM.Audit VM.PowerMgmt VM.Migrate VM.Console \
VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory \
VM.Config.Network VM.Config.Options VM.GuestAgent.Audit \
Datastore.Allocate Datastore.AllocateSpace Datastore.AllocateTemplate Datastore.Audit \
Sys.Audit Sys.Console Sys.Modify SDN.Use Pool.Allocate"

pveum user add automation@pve --comment "Packer, Terraform"
pveum acl modify / --users automation@pve --roles Automatisation
pveum user token add automation@pve iac --privsep 0
```

| Commande | Rôle |
|---|---|
| `role add … -privs` | crée le rôle avec la liste de privilèges |
| `user add automation@pve` | un utilisateur du realm `pve` (interne à Proxmox, pas un compte Linux) |
| `acl modify / …` | donne ce rôle à l'utilisateur sur tout le cluster (`/`) |
| `token add … iac --privsep 0` | crée le jeton `iac` ; `--privsep 0` : le jeton a **les mêmes droits** que l'utilisateur |

✅ La dernière commande affiche un tableau avec `full-tokenid` (`automation@pve!iac`) et `value` (un UUID). **Copie la valeur maintenant** : elle ne sera plus jamais affichée.

> 💡 Si plus tard Packer ou Terraform échoue avec `Permission check failed (…, VM.Xxx)`, le message nomme le privilège manquant : ajoute-le au rôle avec `pveum role modify Automatisation -privs "…" -append 1`. Les noms de privilèges évoluent un peu entre versions de Proxmox.

### Étape 2 — Installer Packer et direnv sur la devbox

Le dépôt officiel de HashiCorp (Packer, et plus tard d'autres outils) :

```bash
# Sur la devbox
wget -O- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/hashicorp.gpg
echo "deb [signed-by=/etc/apt/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null
sudo apt update && sudo apt install -y packer direnv
echo 'eval "$(direnv hook bash)"' >> ~/.bashrc && source ~/.bashrc
packer version
```

### Étape 3 — Les secrets dans `.envrc`

```bash
# Sur la devbox
cd ~/homelab
git switch -c feat/packer-ubuntu
cat > .envrc <<'EOF'
# Chargé par direnv — NE JAMAIS COMMITER (voir .gitignore)
export PROXMOX_URL="https://192.168.1.10:8006/api2/json"
export PROXMOX_TOKEN_ID="automation@pve!iac"
export PROXMOX_TOKEN_SECRET="colle-ici-la-valeur-du-jeton"
EOF
direnv allow
echo "$PROXMOX_TOKEN_ID"
git status        # .envrc ne doit PAS apparaître (il est dans .gitignore)
```

✅ direnv affiche `direnv: loading ~/homelab/.envrc`, et `git status` n'affiche pas `.envrc`.

Tester le jeton avec un simple appel à l'API :

```bash
# Sur la devbox
curl -sk -H "Authorization: PVEAPIToken=${PROXMOX_TOKEN_ID}=${PROXMOX_TOKEN_SECRET}" \
  "${PROXMOX_URL}/nodes" | jq '.data[].node'
```

✅ `"pve1"` et `"pve2"`.

### Étape 4 — Télécharger l'ISO d'Ubuntu Server sur les deux nœuds

Choisis la dernière version 24.04.x sur https://releases.ubuntu.com/24.04/ (fichier `ubuntu-24.04.x-live-server-amd64.iso`).

```bash
# Sur pve1 puis sur pve2 (adapte le numéro de version)
VERSION=24.04.3
cd /var/lib/vz/template/iso
wget https://releases.ubuntu.com/24.04/ubuntu-${VERSION}-live-server-amd64.iso
wget -qO- https://releases.ubuntu.com/24.04/SHA256SUMS | grep live-server | sha256sum --check
```

✅ `ubuntu-24.04.x-live-server-amd64.iso: OK` sur chaque nœud.

### Étape 5 — Ouvrir le port du serveur HTTP de Packer

```bash
# Sur la devbox : dans /etc/nftables.conf, chaîne input, ajoute avant la ligne "counter log ..."
#   tcp dport 8100 ip saddr 192.168.1.0/24 accept   # serveur HTTP de Packer
sudo vim /etc/nftables.conf
sudo nft -c -f /etc/nftables.conf && sudo systemctl reload nftables
```

### Étape 6 — Le fichier de réponses autoinstall

```bash
# Sur la devbox
mkdir -p ~/homelab/packer/ubuntu-2404/http && cd ~/homelab/packer/ubuntu-2404
```

Un mot de passe **temporaire** pour l'utilisateur de construction (il sera verrouillé à la fin) — on génère son empreinte :

```bash
# Sur la devbox
openssl passwd -6 'packer-build'
```

Copie l'empreinte (`$6$…`) dans le fichier suivant :

```bash
# Sur la devbox
cat > http/user-data <<'EOF'
#cloud-config
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard:
    layout: fr
  timezone: Europe/Paris
  identity:
    hostname: ubuntu-template
    username: packer
    password: "COLLE-ICI-L-EMPREINTE"
  ssh:
    install-server: true
    allow-pw: true
  storage:
    layout:
      name: direct
  packages:
    - qemu-guest-agent
    - cloud-init
  late-commands:
    - echo 'packer ALL=(ALL) NOPASSWD:ALL' > /target/etc/sudoers.d/packer
    - chmod 440 /target/etc/sudoers.d/packer
EOF
touch http/meta-data
```

| Clé | Rôle |
|---|---|
| `identity` | l'utilisateur créé pendant l'installation (Packer s'en servira pour se connecter) |
| `ssh.install-server` | installer le serveur SSH (Packer en a besoin) |
| `storage.layout: direct` | utiliser tout le disque, sans LVM (plus simple à agrandir) |
| `packages` | paquets installés pendant l'installation |
| `late-commands` | commandes en fin d'installation ; `/target` est le futur système |

> 💡 Le fichier `meta-data` doit exister (même vide) : c'est une exigence de la source de données cloud-init « NoCloud ».

### Étape 7 — Le code Packer

```bash
# Sur la devbox : les plugins nécessaires
cat > versions.pkr.hcl <<'EOF'
packer {
  required_plugins {
    proxmox = {
      source  = "github.com/hashicorp/proxmox"
      version = "~> 1.2"
    }
  }
}
EOF
```

`~> 1.2` signifie « 1.2 ou plus, mais pas 2.0 » : on accepte les corrections et les petites évolutions, pas les changements majeurs qui pourraient casser le code.

```bash
# Sur la devbox : les variables
cat > variables.pkr.hcl <<'EOF'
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
  sensitive = true          # jamais affiché dans les journaux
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
EOF
```

```bash
# Sur la devbox : la source et le build
cat > ubuntu.pkr.hcl <<'EOF'
locals {
  date_build = formatdate("YYYY-MM-DD", timestamp())
}

source "proxmox-iso" "ubuntu" {
  # --- Connexion à Proxmox ---
  proxmox_url              = var.proxmox_url
  username                 = var.proxmox_token_id
  token                    = var.proxmox_token_secret
  insecure_skip_tls_verify = true     # certificat auto-signé (corrigé au chapitre 13)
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

  cloud_init              = true          # ajoute le lecteur cloud-init au template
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
  ssh_password = "packer-build"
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
EOF
```

Les points clés de ce fichier :

| Bloc / clé | Rôle |
|---|---|
| `locals` | des valeurs calculées (ici la date du build) |
| `source "proxmox-iso" "ubuntu"` | *type* de source et *nom* qu'on lui donne |
| `var.xxx` | référence à une variable |
| `boot_command` | les **frappes clavier** envoyées au menu GRUB : `e` pour éditer l'entrée, descendre à la ligne du noyau, aller en fin de ligne, ajouter l'option autoinstall, `F10` pour démarrer |
| `{{ .HTTPIP }}:{{ .HTTPPort }}` | remplacés par Packer : l'IP de la devbox et le port de son serveur HTTP |
| `\\;` | le `;` doit être échappé, sinon GRUB coupe la ligne |
| `build { provisioner "shell" … }` | les étapes exécutées dans la VM, dans l'ordre |
| `machine-id`, clés SSH d'hôte | doivent être **uniques par machine** : on les supprime, chaque clone les régénérera |

### Étape 8 — Initialiser, vérifier, construire

```bash
# Sur la devbox, dans packer/ubuntu-2404
packer init .          # télécharge le plugin proxmox
packer fmt .           # met en forme les fichiers (indentation, alignement)
packer validate .      # vérifie la syntaxe et la cohérence
```

Le template 9000 manuel existe déjà : supprime-le (la devbox est un **clone complet**, elle n'en dépend pas).

```bash
# Sur pve1
qm destroy 9000
```

```bash
# Sur la devbox : construire (10 à 20 minutes)
packer build .
```

Pendant le build, ouvre la **console** de la VM 9000 dans l'interface Proxmox : tu vois Packer taper la commande dans GRUB, puis l'installation se dérouler toute seule.

✅ La fin affiche `Build 'proxmox-iso.ubuntu' finished` et le template 9000 apparaît dans l'interface, avec la description datée.

### Étape 9 — Construire aussi sur pve2

```bash
# Sur la devbox (supprime d'abord le 9001 du chapitre 08 s'il existe : ssh pve2 qm destroy 9001)
packer build -var node=pve2 -var vm_id=9001 .
```

> 💡 Le même code, avec deux variables différentes : c'est tout l'intérêt. Au chapitre 22, une CI pourra reconstruire les templates chaque mois, avec les dernières mises à jour.

### Étape 10 — Tester un clone

```bash
# Sur pve1
qm clone 9000 130 --name test-packer --full
qm set 130 --ciuser sonny --sshkeys /root/homelab_ed25519.pub --ipconfig0 ip=192.168.1.30/24,gw=192.168.1.254 --nameserver 192.168.1.254
qm resize 130 scsi0 20G
qm start 130
```

```bash
# Sur le Mac, au bout d'une minute (la clé autorisée est celle du Mac)
ssh -i ~/.ssh/homelab_ed25519 sonny@192.168.1.30 'hostname; df -h /; systemctl is-active qemu-guest-agent'
```

> 💡 Au chapitre 10, Terraform autorisera aussi la clé SSH de la devbox sur chaque VM créée, pour qu'Ansible puisse s'y connecter depuis la devbox.

✅ Le nom de machine est celui du clone, le disque fait 20 Go, l'agent est actif. Détruis le clone : `qm stop 130 && qm destroy 130`.

Commite et ouvre la PR :

```bash
# Sur la devbox
cd ~/homelab
git add packer/
git commit -m "feat(packer): template Ubuntu 24.04 pour Proxmox"
git push -u origin feat/packer-ubuntu && gh pr create --fill
```

### Étape 11 — Packer dans la CI

Ajoute une étape au workflow `lint.yml` (nouvelle branche, nouvelle PR) pour vérifier le format et la validité du code Packer à chaque PR :

```yaml
  packer:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: hashicorp/setup-packer@main
      - name: packer fmt et validate
        working-directory: packer/ubuntu-2404
        env:
          PROXMOX_URL: https://exemple.invalid/api2/json
          PROXMOX_TOKEN_ID: ci@pve!ci
          PROXMOX_TOKEN_SECRET: factice
        run: |
          packer init .
          packer fmt -check .
          packer validate .
```

> 💡 La CI de GitHub ne peut pas joindre ton Proxmox (réseau local) : on ne fait que **valider** le code, avec des valeurs factices. La construction réelle se fera depuis le lab (runner auto-hébergé, chapitre 19).

---

## 💥 On casse

<details>
<summary>1. Le pare-feu bloque le serveur HTTP de Packer</summary>

- Retire la règle du port 8100 et relance un build.
- Symptôme : dans la console, l'installateur démarre mais n'est **pas** automatique (il pose les questions habituelles), ou attend indéfiniment. Packer finit en `Timeout waiting for SSH`.
- Diagnostic : sur la devbox, `sudo journalctl -k | grep nft-refuse | grep 8100` ; ou `sudo tcpdump -ni eth0 port 8100` pendant le build.
- Leçon : un outil d'automatisation qui « bloque » est souvent un problème **réseau**.

</details>

<details>
<summary>2. Un privilège manquant</summary>

- Retire `VM.Config.Cloudinit` du rôle : `pveum role modify Automatisation -privs "<la liste sans ce privilège>"`.
- Relance le build : erreur `Permission check failed (/vms/9000, VM.Config.Cloudinit)`.
- Leçon : lire l'erreur, ajouter **exactement** ce qui manque — pas « donner Administrator pour que ça marche ».

</details>

<details>
<summary>3. Un build qui échoue au milieu</summary>

- Ajoute une commande qui échoue (`exit 1`) dans un provisioner, relance.
- Packer **supprime la VM temporaire** par défaut. Pour déboguer, relance avec `packer build -on-error=ask .` : en cas d'erreur, il te demande s'il faut nettoyer ou garder la VM pour l'examiner.

</details>

<details>
<summary>4. Deux clones avec le même machine-id</summary>

- Construis une image **sans** l'étape `truncate -s 0 /etc/machine-id`, clone-la deux fois, démarre les deux.
- Symptôme : les deux VM reçoivent **la même IP** par DHCP (le DHCP identifie les machines par un identifiant dérivé du machine-id) et se battent pour l'adresse.
- Leçon : une image doit être **généralisée** avant d'être clonée.

</details>

---

## ❓ Questions de compréhension

1. Quelle différence entre infrastructure mutable et immuable ?
2. Pourquoi un compte `automation@pve` avec un rôle limité, plutôt que `root@pam` ?
3. Pourquoi la VM en cours d'installation doit-elle pouvoir joindre la devbox ?
4. Pourquoi supprimer `/etc/machine-id` et les clés SSH d'hôte avant de convertir en template ?
5. Que signifie `version = "~> 1.2"` ?

<details>
<summary>Réponses</summary>

1. Mutable : on modifie les serveurs en place, ils dérivent avec le temps. Immuable : on refabrique une image et on remplace les serveurs ; chaque machine correspond exactement à du code versionné.
2. Moindre privilège : si le jeton fuit, l'attaquant ne peut faire que ce que permet le rôle, et on révoque le jeton sans toucher au reste.
3. Elle télécharge son fichier de réponses (`user-data`) sur le serveur HTTP que Packer fait tourner sur la devbox.
4. Ce sont des identités **uniques** : sans ça, tous les clones auraient le même identifiant (conflits DHCP, journaux mélangés) et les mêmes clés SSH (une machine pourrait se faire passer pour une autre).
5. Toute version ≥ 1.2 et < 2.0 : on accepte les évolutions mineures, pas les changements majeurs.

</details>

## 📝 Journal

Ce qui se passe pendant un `packer build`, dans l'ordre ; le temps de construction ; ce que tu as appris sur le moindre privilège.

## 📚 Doc officielle

- Packer : https://developer.hashicorp.com/packer/docs
- Plugin Proxmox (source `proxmox-iso`) : https://developer.hashicorp.com/packer/integrations/hashicorp/proxmox/latest/components/builder/iso
- Ubuntu autoinstall : https://canonical-subiquity.readthedocs-hosted.com/en/latest/reference/autoinstall-reference.html
- Proxmox — utilisateurs, rôles, jetons : https://pve.proxmox.com/pve-docs/chapter-pveum.html
- direnv : https://direnv.net
