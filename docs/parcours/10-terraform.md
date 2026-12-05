# 10 — Terraform (OpenTofu) : l'infrastructure par le code

> **Machines** : devbox, pve1, pve2 · **Durée** : 10–12 h · **Prérequis** : 09

## 🎯 Objectif

Créer, modifier et détruire des VM Proxmox **uniquement en écrivant du code**. À la fin : un **module** réutilisable `proxmox-vm`, un environnement `lab` qui crée plusieurs VM réparties sur les deux nœuds, et la maîtrise des notions qui font la différence en entreprise : **le state**, la **dérive**, l'**import**, le **refactoring** sans casse.

---

## 🧠 Les notions

### Déclaratif : on décrit le résultat, pas les étapes

| Impératif (script) | Déclaratif (Terraform) |
|---|---|
| « crée une VM, puis une deuxième, puis… » | « je veux ces 3 VM avec ces caractéristiques » |
| relancer le script = recréer des doublons | relancer = **rien** ne se passe si tout est déjà conforme |
| ne sait pas supprimer ce qu'on retire du script | supprime ce qui n'est plus dans le code |

### Le cycle de travail

```
  écrire le code (.tf)
        │
   tofu init      télécharge les providers et modules
        │
   tofu plan      compare le CODE, le STATE et la RÉALITÉ → affiche ce qui va changer
        │         (+ créer, ~ modifier, - détruire, -/+ remplacer)
   tofu apply     applique le plan (après confirmation)
        │
   tofu destroy   détruit tout ce que gère cette configuration
```

> 💡 **Toujours lire le plan.** C'est la ligne de défense principale : un `-/+` (remplacement) sur une base de données, ça veut dire « je vais la détruire et en recréer une vide ».

### Le state : la mémoire de Terraform

Terraform garde dans un fichier **state** (`terraform.tfstate`) la correspondance entre ton code et les objets réels :

```
code :  resource "proxmox_virtual_environment_vm" "this"   (clé "web-1")
state : module.vms["web-1"].…this  →  VM 131 sur pve1, 2 cœurs, 2 Go, IP .31, …
réel :  la VM 131 existe dans Proxmox
```

Sans state, Terraform ne saurait pas que la VM 131 « est » `web-1` : il en créerait une nouvelle.

Ce qu'il faut savoir sur le state :
- il peut contenir des **données sensibles** (mots de passe, clés) en clair : on ne le met **jamais** dans Git ;
- il doit être **partagé** dans une équipe (stockage distant : GCS, S3… ici Garage au chapitre 13) ;
- il doit être **verrouillé** pendant un `apply`, pour que deux personnes ne modifient pas en même temps.

> 🏢 **Dans l'entreprise** : le state est dans des buckets **GCS**, et les `apply` sont lancés par des **pipelines Tekton**, pas depuis les laptops. Terragrunt (chapitre 11) organise tout ça.

### Les briques du langage HCL

| Brique | Rôle | Exemple |
|---|---|---|
| `terraform { required_providers }` | quels providers, quelles versions | `bpg/proxmox ~> 0.80` |
| `provider` | configuration de connexion | URL de Proxmox |
| `resource` | un objet **géré** (créé, modifié, détruit) | une VM |
| `data` | un objet **lu** seulement | un nœud, une image existante |
| `variable` | une **entrée** | le nombre de cœurs |
| `output` | une **sortie** | l'IP de la VM |
| `locals` | des valeurs calculées | une table nom → IP |
| `module` | un ensemble réutilisable de ressources | « une VM standard » |

### `count` ou `for_each` ?

Pour créer plusieurs exemplaires d'une ressource :
- `count = 3` : des exemplaires **numérotés** `[0]`, `[1]`, `[2]`. Si tu retires celui du milieu, Terraform **décale** les numéros et veut modifier/recréer ceux qui suivent. Dangereux.
- `for_each = { "web-1" = …, "web-2" = … }` : des exemplaires **nommés**. Retirer `web-1` ne touche pas `web-2`. **À privilégier.**

### Terraform ou OpenTofu ?

En 2023, HashiCorp a changé la licence de Terraform (BSL, plus restrictive). La communauté a créé **OpenTofu**, un fork **open source** (fondation Linux), compatible : mêmes fichiers `.tf`, mêmes providers, commande `tofu` au lieu de `terraform`. On utilise OpenTofu (gratuit et libre) ; tout ce que tu apprends ici s'applique **à l'identique** à Terraform, qu'utilise l'entreprise.

---

## 🛠️ Pas à pas

### Étape 1 — Installer OpenTofu

```bash
# Sur la devbox : le script officiel, en mode "paquet deb" (il ajoute le dépôt apt d'OpenTofu)
curl --proto '=https' --tlsv1.2 -fsSL https://get.opentofu.org/install-opentofu.sh -o /tmp/install-opentofu.sh
less /tmp/install-opentofu.sh          # toujours lire un script avant de l'exécuter
chmod +x /tmp/install-opentofu.sh
/tmp/install-opentofu.sh --install-method deb
tofu version
```

### Étape 2 — Les variables de connexion

Le provider `bpg/proxmox` lit sa configuration dans des variables d'environnement. Ajoute à `~/homelab/.envrc` :

```bash
export PROXMOX_VE_ENDPOINT="https://192.168.1.10:8006/"
export PROXMOX_VE_API_TOKEN="${PROXMOX_TOKEN_ID}=${PROXMOX_TOKEN_SECRET}"
export PROXMOX_VE_INSECURE=true      # certificat auto-signé, corrigé au chapitre 13
```

```bash
# Sur la devbox
cd ~/homelab && direnv allow
git switch -c feat/terraform-vms
```

### Étape 3 — Une première VM, en un seul fichier

On commence simple, pour voir le cycle complet. On autorise sur la VM **deux clés** : celle du Mac et celle de la devbox (pour qu'Ansible puisse s'y connecter au chapitre 12).

```bash
# Sur la devbox : une clé SSH pour la devbox elle-même (si elle n'existe pas déjà)
test -f ~/.ssh/id_ed25519 || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
```

```bash
# Sur la devbox
mkdir -p ~/homelab/terraform/essai && cd ~/homelab/terraform/essai
cat > main.tf <<'EOF'
terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.80"
    }
  }
}

provider "proxmox" {}    # la configuration vient des variables d'environnement PROXMOX_VE_*

resource "proxmox_virtual_environment_vm" "essai" {
  name      = "essai-tofu"
  node_name = "pve1"
  vm_id     = 140

  clone {
    vm_id = 9000         # le template Packer
    full  = true
  }

  agent {
    enabled = true
  }

  cpu {
    cores = 2
    type  = "x86-64-v3"
  }

  memory {
    dedicated = 2048
  }

  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = 20
    discard      = "on"
    iothread     = true
    ssd          = true
  }

  initialization {
    ip_config {
      ipv4 {
        address = "192.168.1.40/24"
        gateway = "192.168.1.254"
      }
    }
    dns {
      servers = ["192.168.1.254"]
    }
    user_account {
      username = "sonny"
      keys = [
        trimspace(file(pathexpand("~/.ssh/id_ed25519.pub"))),   # pathexpand remplace ~ par le dossier personnel
        "COLLE-ICI-LA-CLE-PUBLIQUE-DU-MAC",   # contenu de ~/.ssh/homelab_ed25519.pub
      ]
    }
  }
}

output "ip" {
  value = "192.168.1.40"
}
EOF
```

> 💡 Vérifie la dernière version du provider sur https://search.opentofu.org/provider/bpg/proxmox et adapte `~> 0.80` si besoin.

```bash
# Sur la devbox
tofu init
tofu plan
```

Lis le plan : `+ create`, puis toutes les propriétés de la VM. Les valeurs `(known after apply)` ne seront connues qu'une fois la VM créée.

```bash
tofu apply           # tape "yes"
ssh sonny@192.168.1.40 hostname
```

✅ La VM `essai-tofu` existe dans Proxmox et répond en SSH.

Relance `tofu plan` : `No changes. Your infrastructure matches the configuration.` C'est l'**idempotence** : décrire deux fois le même état ne crée rien de plus.

Regarde le state :

```bash
tofu state list
tofu state show proxmox_virtual_environment_vm.essai | head -40
ls -l terraform.tfstate
```

Modifier : passe `dedicated = 2048` à `4096`, puis :

```bash
tofu plan            # "~ update in-place" : la mémoire change, la VM n'est pas recréée
tofu apply
```

Détruire :

```bash
tofu destroy         # "yes"
```

### Étape 4 — Un module réutilisable

Un **module** est un dossier de fichiers `.tf` avec des **entrées** (variables) et des **sorties** (outputs). On en fait un pour « une VM standard du lab ».

```bash
# Sur la devbox
rm -rf ~/homelab/terraform/essai
mkdir -p ~/homelab/terraform/modules/proxmox-vm && cd ~/homelab/terraform/modules/proxmox-vm
```

```bash
cat > versions.tf <<'EOF'
terraform {
  required_version = ">= 1.8"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.80"
    }
  }
}
EOF
```

```bash
cat > variables.tf <<'EOF'
variable "name" {
  type        = string
  description = "Nom de la VM"
}

variable "node" {
  type        = string
  description = "Nœud Proxmox (pve1 ou pve2)"
  validation {
    condition     = contains(["pve1", "pve2"], var.node)
    error_message = "Le nœud doit être pve1 ou pve2."
  }
}

variable "vm_id" {
  type = number
}

variable "template_ids" {
  type        = map(number)
  description = "ID du template sur chaque nœud"
  default     = { pve1 = 9000, pve2 = 9001 }
}

variable "cores" {
  type    = number
  default = 2
}

variable "memory_mb" {
  type    = number
  default = 2048
  validation {
    condition     = var.memory_mb >= 512 && var.memory_mb <= 16384
    error_message = "La mémoire doit être comprise entre 512 Mo et 16 Go."
  }
}

variable "disk_gb" {
  type    = number
  default = 20
}

variable "ip_cidr" {
  type        = string
  description = "IP avec masque, ex. 192.168.1.31/24"
}

variable "gateway" {
  type    = string
  default = "192.168.1.254"
}

variable "dns_servers" {
  type    = list(string)
  default = ["192.168.1.254"]
}

variable "ssh_keys" {
  type = list(string)
}

variable "username" {
  type    = string
  default = "sonny"
}

variable "tags" {
  type    = list(string)
  default = []
}
EOF
```

```bash
cat > main.tf <<'EOF'
resource "proxmox_virtual_environment_vm" "this" {
  name      = var.name
  node_name = var.node
  vm_id     = var.vm_id
  tags      = sort(concat(["terraform"], var.tags))

  clone {
    vm_id = var.template_ids[var.node]
    full  = true
  }

  agent {
    enabled = true
  }

  cpu {
    cores = var.cores
    type  = "x86-64-v3"
  }

  memory {
    dedicated = var.memory_mb
  }

  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = var.disk_gb
    discard      = "on"
    iothread     = true
    ssd          = true
  }

  initialization {
    ip_config {
      ipv4 {
        address = var.ip_cidr
        gateway = var.gateway
      }
    }
    dns {
      servers = var.dns_servers
    }
    user_account {
      username = var.username
      keys     = var.ssh_keys
    }
  }

  lifecycle {
    ignore_changes = [initialization[0].user_account]   # ne pas recréer la VM si on ajoute une clé
  }
}
EOF
```

```bash
cat > outputs.tf <<'EOF'
output "name" {
  value = proxmox_virtual_environment_vm.this.name
}

output "ip" {
  value = split("/", var.ip_cidr)[0]
}

output "node" {
  value = var.node
}
EOF
```

| Élément | Rôle |
|---|---|
| `validation { … }` | refuser une valeur incorrecte **avant** de toucher à quoi que ce soit |
| `var.template_ids[var.node]` | choisir le template selon le nœud (9000 sur pve1, 9001 sur pve2) |
| `lifecycle { ignore_changes }` | ignorer certains changements (ici, éviter qu'un ajout de clé ne recrée la VM) |
| `split("/", …)[0]` | une **fonction** : découpe `192.168.1.31/24` et garde `192.168.1.31` |

### Étape 5 — L'environnement `lab`, avec `for_each`

```bash
# Sur la devbox
mkdir -p ~/homelab/terraform/envs/lab && cd ~/homelab/terraform/envs/lab
```

```bash
cat > providers.tf <<'EOF'
terraform {
  required_version = ">= 1.8"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.80"
    }
  }
}

provider "proxmox" {}
EOF
```

```bash
cat > variables.tf <<'EOF'
variable "ssh_keys" {
  type        = list(string)
  description = "Clés publiques autorisées sur toutes les VM"
}
EOF
```

```bash
cat > main.tf <<'EOF'
locals {
  vms = {
    "test-1" = { node = "pve1", vm_id = 131, ip = "192.168.1.31/24", cores = 2, memory_mb = 2048 }
    "test-2" = { node = "pve2", vm_id = 132, ip = "192.168.1.32/24", cores = 2, memory_mb = 2048 }
    "test-3" = { node = "pve2", vm_id = 133, ip = "192.168.1.33/24", cores = 1, memory_mb = 1024 }
  }
}

module "vms" {
  source   = "../../modules/proxmox-vm"
  for_each = local.vms

  name      = each.key
  node      = each.value.node
  vm_id     = each.value.vm_id
  ip_cidr   = each.value.ip
  cores     = each.value.cores
  memory_mb = each.value.memory_mb
  ssh_keys  = var.ssh_keys
  tags      = ["lab", "test"]
}
EOF
```

```bash
cat > outputs.tf <<'EOF'
output "vms" {
  description = "Nom → IP de chaque VM (servira d'inventaire à Ansible)"
  value       = { for nom, vm in module.vms : nom => vm.ip }
}
EOF
```

Les valeurs des variables, dans un fichier `terraform.tfvars` (lu automatiquement) :

```bash
cat > terraform.tfvars <<EOF
ssh_keys = [
  "$(cat ~/.ssh/id_ed25519.pub)",
  "COLLE-ICI-LA-CLE-PUBLIQUE-DU-MAC",
]
EOF
```

> 💡 Des clés **publiques** ne sont pas des secrets : ce fichier peut aller dans Git.

```bash
# Sur la devbox
tofu init
tofu plan              # 3 to add
tofu apply
tofu output vms
```

✅ Trois VM, réparties sur pve1 et pve2, chacune joignable en SSH depuis la devbox :

```bash
for ip in 31 32 33; do ssh -o StrictHostKeyChecking=accept-new sonny@192.168.1.$ip hostname; done
```

> 💡 `for nom, vm in module.vms : nom => vm.ip` est une **expression for** : elle construit une table à partir d'une autre. On s'en sert beaucoup pour passer des informations d'un outil à l'autre.

### Étape 6 — Un Makefile pour les commandes du quotidien

Ajoute au `Makefile` du dépôt :

```makefile
TF_LAB := terraform/envs/lab

vms-plan: ## Affiche les changements prévus sur les VM du lab
	tofu -chdir=$(TF_LAB) plan

vms-up: ## Crée / met à jour les VM du lab
	tofu -chdir=$(TF_LAB) apply

vms-destroy: ## Détruit les VM du lab
	tofu -chdir=$(TF_LAB) destroy
```

```bash
cd ~/homelab && make vms-destroy && time make vms-up
```

✅ Note le temps de recréation complète dans ton journal.

### Étape 7 — Qualité du code dans la CI

**tflint** (erreurs et mauvaises pratiques) et **Checkov** (sécurité) :

```bash
# Sur la devbox : tflint
curl -s https://raw.githubusercontent.com/terraform-linters/tflint/master/install_linux.sh -o /tmp/tflint.sh
less /tmp/tflint.sh && bash /tmp/tflint.sh
# Checkov (outil Python)
pipx install checkov
```

```bash
cd ~/homelab/terraform
tofu fmt -recursive -check      # le format (tofu fmt -recursive pour corriger)
tflint --recursive
checkov -d . --framework terraform --quiet
```

Ajoute un job au workflow GitHub Actions (nouvelle PR) :

```yaml
  terraform:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: opentofu/setup-opentofu@v1
      - uses: terraform-linters/setup-tflint@v4
      - name: fmt, validate, tflint
        run: |
          tofu fmt -recursive -check terraform/
          for dir in terraform/modules/* terraform/envs/*; do
            tofu -chdir="$dir" init -backend=false
            tofu -chdir="$dir" validate
          done
          tflint --recursive --chdir=terraform
      - name: checkov
        uses: bridgecrewio/checkov-action@master
        with:
          directory: terraform
          framework: terraform
```

---

## 💥 On casse

<details>
<summary>1. La dérive : quelqu'un modifie une VM à la main</summary>

- Dans l'interface Proxmox, passe la mémoire de `test-1` à 4096.
- `make vms-plan` → `~ memory { dedicated = 4096 -> 2048 }` : Terraform a détecté la **dérive** et propose de revenir au code.
- Deux choix : appliquer (le code gagne), ou modifier le code pour adopter le changement. Jamais laisser une dérive non traitée.

</details>

<details>
<summary>2. Une VM supprimée à la main</summary>

- `ssh pve2 'qm stop 133 && qm destroy 133'`
- `make vms-plan` → `+ create` pour `test-3` : Terraform constate qu'elle n'existe plus et la recréera.

</details>

<details>
<summary>3. Le state perdu → import</summary>

```bash
cd ~/homelab/terraform/envs/lab
cp terraform.tfstate /tmp/sauvegarde.tfstate
rm terraform.tfstate
tofu plan                 # veut CRÉER 3 VM… qui existent déjà (échouera : ID déjà pris)
```

Ré-associer les VM existantes au code avec des blocs `import` (ajoute-les dans `imports.tf`) :

```hcl
import {
  to = module.vms["test-1"].proxmox_virtual_environment_vm.this
  id = "pve1/131"
}
import {
  to = module.vms["test-2"].proxmox_virtual_environment_vm.this
  id = "pve2/132"
}
import {
  to = module.vms["test-3"].proxmox_virtual_environment_vm.this
  id = "pve2/133"
}
```

```bash
tofu plan      # "3 to import", et idéalement 0 to add/destroy
tofu apply
rm imports.tf
```

- Leçon : sans state, Terraform est aveugle. D'où le state **distant et sauvegardé** (chapitre 13).

</details>

<details>
<summary>4. Renommer sans tout recréer : <code>moved</code></summary>

- Renomme la clé `"test-1"` en `"app-1"` dans `local.vms`.
- `tofu plan` → `-` détruire `test-1`, `+` créer `app-1` : Terraform croit que ce sont deux objets différents.
- Ajoute :

```hcl
moved {
  from = module.vms["test-1"]
  to   = module.vms["app-1"]
}
```

- `tofu plan` → plus de destruction (seul le nom de la VM change, en place). Le bloc `moved` documente le refactoring dans le code.

</details>

<details>
<summary>5. count au lieu de for_each</summary>

- Dans un essai à part, crée 3 VM avec `count = 3` et une liste d'IP, puis retire l'élément du milieu de la liste.
- `tofu plan` → Terraform veut **modifier ou recréer** la 3ᵉ VM (qui devient la 2ᵉ). Avec `for_each`, seule la VM retirée est touchée.

</details>

---

## ❓ Questions de compréhension

1. Que compare `tofu plan` ?
2. Pourquoi le state ne doit-il pas aller dans Git ?
3. Que signifie `-/+` dans un plan, et pourquoi faut-il s'en méfier ?
4. Pourquoi préférer `for_each` à `count` ?
5. À quoi sert un bloc `moved` ?
6. Pourquoi une `validation` sur une variable ?

<details>
<summary>Réponses</summary>

1. Le **code**, le **state** et la **réalité** (Terraform rafraîchit l'état réel des objets via l'API) ; il en déduit les actions nécessaires.
2. Il peut contenir des données sensibles en clair, et il doit être partagé et verrouillé — ce que Git ne fait pas.
3. **Remplacement** : destruction puis recréation. Pour une VM avec des données, ça veut dire perte des données.
4. Les exemplaires sont identifiés par une **clé stable** au lieu d'un numéro : en retirer un ne décale pas les autres.
5. À renommer ou déplacer une ressource dans le code **sans** la détruire et la recréer.
6. Pour refuser une valeur absurde **avant** tout changement, avec un message clair, au lieu d'une erreur obscure de l'API au milieu d'un `apply`.

</details>

## 📝 Journal

Le cycle init/plan/apply, ce qu'est le state, ton temps de recréation des VM, ce que tu as appris avec l'import et `moved`.

## 📚 Doc officielle

- OpenTofu : https://opentofu.org/docs/ (langage : *The OpenTofu Language*)
- Provider bpg/proxmox : https://registry.terraform.io/providers/bpg/proxmox/latest/docs (ressource `proxmox_virtual_environment_vm`)
- Blocs `import` et `moved` : https://opentofu.org/docs/language/import/ · https://opentofu.org/docs/language/modules/develop/refactoring/
- tflint : https://github.com/terraform-linters/tflint · Checkov : https://www.checkov.io
