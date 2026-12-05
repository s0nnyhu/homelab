# 11 — Terragrunt : organiser l'infrastructure en couches

> **Machines** : devbox · **Durée** : 5–6 h · **Prérequis** : 10 · **Piste** : 🏢 miroir de l'entreprise

## 🎯 Objectif

Comprendre **pourquoi** l'équipe DevOps de l'entreprise utilise Terragrunt, et savoir lire et écrire une infrastructure découpée en **couches** et en **environnements**, sans copier-coller de configuration.

---

## 🧠 Les notions

### Le problème que résout Terragrunt

Avec Terraform seul, dès qu'on a plusieurs environnements (lab, dev, prod) et plusieurs couches (réseau, VM, Kubernetes…), on finit par **dupliquer** :

```
envs/
├── dev/
│   ├── providers.tf     ← identique à prod, sauf une URL
│   ├── backend.tf       ← identique, sauf le chemin du state
│   └── main.tf
└── prod/
    ├── providers.tf     ← copié-collé
    ├── backend.tf       ← copié-collé
    └── main.tf          ← presque identique à dev
```

Et un seul gros state par environnement devient lent et dangereux (un `apply` sur le réseau peut toucher les VM).

**Terragrunt** est une surcouche fine de Terraform/OpenTofu qui :
1. **génère** les fichiers répétitifs (providers, backend) depuis un fichier racine ;
2. découpe l'infrastructure en **petites unités** indépendantes, chacune avec **son propre state** ;
3. gère les **dépendances** entre unités (la couche VM lit les sorties de la couche réseau) ;
4. lance une commande sur **toutes les unités, dans le bon ordre** (`run-all`, ou `--all` dans les versions récentes).

### La structure

```
infra/
├── root.hcl                  ← commun à TOUT : provider, backend, valeurs globales
├── lab/
│   ├── env.hcl               ← commun à l'environnement "lab"
│   ├── socle/                ← une UNITÉ (un state) : DNS, PKI, stockage S3… (chapitre 13)
│   │   └── terragrunt.hcl
│   ├── vms-test/             ← une autre unité
│   │   └── terragrunt.hcl
│   └── k8s/                  ← une autre (chapitre 16)
│       └── terragrunt.hcl
└── (prod/ … plus tard)
modules/                      ← les modules Terraform réutilisables (inchangés)
└── proxmox-vm/
```

Chaque `terragrunt.hcl` d'unité dit essentiellement : « utilise **ce module**, avec **ces entrées**, en héritant de la configuration commune ».

### Les blocs principaux

| Bloc | Rôle |
|---|---|
| `include "root" { path = find_in_parent_folders("root.hcl") }` | hériter de la configuration d'un fichier parent |
| `terraform { source = "…" }` | le module à utiliser |
| `inputs = { … }` | les valeurs des variables du module |
| `generate "provider" { … }` | écrire un fichier `.tf` (ex. `provider.tf`) avant chaque commande |
| `remote_state { … }` | configurer le backend du state (et le générer) |
| `dependency "x" { config_path = "../x" }` | lire les **sorties** d'une autre unité |
| `locals { … }` | valeurs calculées, lecture de fichiers communs (`read_terragrunt_config`) |

> 🏢 **Dans l'entreprise** : l'infrastructure GCP est organisée en couches avec Terragrunt (projets, réseaux, clusters, plateformes…), et les pipelines lancent des `terragrunt run-all apply`. Après ce chapitre, ouvre (en lecture) leurs dépôts d'infrastructure : la structure te sera familière.

---

## 🛠️ Pas à pas

### Étape 1 — Installer Terragrunt

```bash
# Sur la devbox
V=$(curl -s https://api.github.com/repos/gruntwork-io/terragrunt/releases/latest | jq -r .tag_name)
curl -Lo /tmp/terragrunt "https://github.com/gruntwork-io/terragrunt/releases/download/${V}/terragrunt_linux_amd64"
sudo install /tmp/terragrunt /usr/local/bin/terragrunt
terragrunt --version
```

Dis à Terragrunt d'utiliser OpenTofu (ajoute à `~/homelab/.envrc`, puis `direnv allow`) :

```bash
export TG_TF_PATH=tofu
```

> 💡 Les noms de variables et de commandes de Terragrunt ont évolué récemment (`run-all` → `run --all`, variables `TERRAGRUNT_*` → `TG_*`). Si une commande de ce chapitre est refusée, `terragrunt --help` indique le nom actuel.

### Étape 2 — Le fichier racine

```bash
# Sur la devbox
cd ~/homelab && git switch -c feat/terragrunt
mkdir -p infra/lab/vms-test
git mv terraform/modules modules     # les modules sortent de terraform/
```

```bash
cat > infra/root.hcl <<'EOF'
# Configuration commune à toutes les unités

locals {
  env_vars = read_terragrunt_config(find_in_parent_folders("env.hcl"))
  env      = local.env_vars.locals.env
}

# Génère un provider.tf identique dans chaque unité
generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOT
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
  EOT
}

# State local pour l'instant, rangé par environnement et par unité.
# Au chapitre 13, on passera sur Garage (backend S3) en changeant seulement ce bloc.
remote_state {
  backend = "local"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = {
    path = "${get_parent_terragrunt_dir()}/.state/${path_relative_to_include()}/terraform.tfstate"
  }
}

# Entrées communes à toutes les unités
inputs = {
  ssh_keys = [
    trimspace(file(pathexpand("~/.ssh/id_ed25519.pub"))),
    "COLLE-ICI-LA-CLE-PUBLIQUE-DU-MAC",
  ]
}
EOF
echo "infra/.state/" >> .gitignore
```

| Fonction | Rôle |
|---|---|
| `find_in_parent_folders("x")` | remonte les dossiers jusqu'à trouver le fichier `x` |
| `read_terragrunt_config(…)` | lit un autre fichier HCL et expose ses `locals` |
| `get_parent_terragrunt_dir()` | le dossier du fichier racine |
| `path_relative_to_include()` | le chemin de l'unité par rapport au fichier racine (ex. `lab/vms-test`) → un state **par unité** |

### Étape 3 — L'environnement et une unité

```bash
cat > infra/lab/env.hcl <<'EOF'
locals {
  env = "lab"
}
EOF
```

Le module `proxmox-vm` crée **une** VM. Pour une unité qui en crée plusieurs, on fait un petit module « groupe de VM » qui appelle le premier avec `for_each` :

```bash
mkdir -p modules/vm-group
cat > modules/vm-group/main.tf <<'EOF'
variable "vms" {
  type = map(object({
    node      = string
    vm_id     = number
    ip        = string
    cores     = optional(number, 2)
    memory_mb = optional(number, 2048)
    disk_gb   = optional(number, 20)
  }))
}

variable "ssh_keys" {
  type = list(string)
}

variable "tags" {
  type    = list(string)
  default = []
}

module "vm" {
  source   = "../proxmox-vm"
  for_each = var.vms

  name      = each.key
  node      = each.value.node
  vm_id     = each.value.vm_id
  ip_cidr   = each.value.ip
  cores     = each.value.cores
  memory_mb = each.value.memory_mb
  disk_gb   = each.value.disk_gb
  ssh_keys  = var.ssh_keys
  tags      = var.tags
}

output "ips" {
  value = { for nom, vm in module.vm : nom => vm.ip }
}
EOF
```

> 💡 `optional(number, 2)` : un attribut facultatif avec une valeur par défaut. Très utile pour des objets de configuration.

```bash
cat > infra/lab/vms-test/terragrunt.hcl <<'EOF'
include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "${get_repo_root()}/modules/vm-group"
}

inputs = {
  tags = ["lab", "test"]
  vms = {
    "test-1" = { node = "pve1", vm_id = 131, ip = "192.168.1.31/24" }
    "test-2" = { node = "pve2", vm_id = 132, ip = "192.168.1.32/24" }
  }
}
EOF
```

### Étape 4 — Utiliser Terragrunt

Détruis d'abord les VM du chapitre 10 (`make vms-destroy`), pour repartir proprement.

```bash
# Sur la devbox
cd ~/homelab/infra/lab/vms-test
terragrunt init
terragrunt plan
terragrunt apply
terragrunt output ips
```

Regarde ce que Terragrunt a fabriqué :

```bash
ls -la .terragrunt-cache/*/*/          # le module copié, avec provider.tf et backend.tf générés
ls ~/homelab/infra/.state/lab/vms-test/
```

✅ Le code du module n'a pas bougé ; Terragrunt l'a copié dans un cache, y a ajouté `provider.tf` et `backend.tf`, puis a lancé `tofu`.

### Étape 5 — Une dépendance entre unités

Créons une seconde unité qui **dépend** de la première : par exemple, un fichier d'inventaire Ansible généré à partir des IP des VM (on s'en servira au chapitre 12).

```bash
mkdir -p ~/homelab/modules/ansible-inventory ~/homelab/infra/lab/inventaire
cat > ~/homelab/modules/ansible-inventory/main.tf <<'EOF'
terraform {
  required_providers {
    local = { source = "hashicorp/local", version = "~> 2.5" }
  }
}

variable "groupes" {
  type        = map(map(string))
  description = "groupe → (nom → IP)"
}

variable "chemin" {
  type = string
}

resource "local_file" "inventaire" {
  filename = var.chemin
  content = yamlencode({
    all = {
      vars     = { ansible_user = "sonny" }
      children = {
        for groupe, hotes in var.groupes : groupe => {
          hosts = { for nom, ip in hotes : nom => { ansible_host = ip } }
        }
      }
    }
  })
}
EOF
```

```bash
cat > ~/homelab/infra/lab/inventaire/terragrunt.hcl <<'EOF'
include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "${get_repo_root()}/modules/ansible-inventory"
}

dependency "vms_test" {
  config_path = "../vms-test"
  mock_outputs = {                       # valeurs factices pour "plan" quand vms-test n'existe pas encore
    ips = { "exemple" = "192.0.2.1" }
  }
}

inputs = {
  groupes = {
    test = dependency.vms_test.outputs.ips
  }
  chemin = "${get_repo_root()}/ansible/inventaires/lab.yml"
}
EOF
```

> 💡 Cette unité utilise le provider `local` en plus : le `provider.tf` généré par la racine déclare `proxmox` ; Terraform fusionne les `required_providers`. Si Terragrunt se plaint, déclare `local` aussi dans le bloc `generate` du `root.hcl`.

```bash
# Sur la devbox : tout l'environnement lab, dans l'ordre des dépendances
cd ~/homelab/infra/lab
terragrunt run --all plan        # (anciennes versions : terragrunt run-all plan)
terragrunt run --all apply
cat ~/homelab/ansible/inventaires/lab.yml
```

✅ Terragrunt affiche l'**ordre** : `vms-test` d'abord, puis `inventaire`. Le fichier d'inventaire contient les IP réelles des VM.

```bash
# Sur la devbox : le graphe des dépendances
terragrunt dag graph 2>/dev/null || terragrunt graph-dependencies
```

### Étape 6 — Makefile et CI

Remplace les cibles `vms-*` du `Makefile` par :

```makefile
lab-plan: ## Plan de tout l'environnement lab
	cd infra/lab && terragrunt run --all plan

lab-apply: ## Applique tout l'environnement lab
	cd infra/lab && terragrunt run --all apply

lab-destroy: ## Détruit tout l'environnement lab
	cd infra/lab && terragrunt run --all destroy
```

Dans la CI, ajoute la vérification du format HCL de Terragrunt :

```yaml
      - name: terragrunt hclfmt
        run: |
          V=$(curl -s https://api.github.com/repos/gruntwork-io/terragrunt/releases/latest | jq -r .tag_name)
          curl -sLo /usr/local/bin/terragrunt "https://github.com/gruntwork-io/terragrunt/releases/download/${V}/terragrunt_linux_amd64"
          chmod +x /usr/local/bin/terragrunt
          terragrunt hcl format --check --working-dir infra || terragrunt hclfmt --check --terragrunt-working-dir infra
```

### Étape 7 — Lire le Terragrunt de l'entreprise

Ouvre (en lecture, sur ton poste de travail) un dépôt d'infrastructure de l'entreprise et réponds dans ton journal :
1. Où est le fichier racine ? Que génère-t-il ?
2. Comment sont découpés environnements et couches ?
3. Où est stocké le state (backend) ?
4. Quelles `dependency` existent entre couches ?
5. Trois bonnes idées à reprendre dans ton lab.

> ⚠️ Confidentialité : ces réponses restent dans tes notes **privées**, pas dans le dépôt public.

---

## 💥 On casse

<details>
<summary>1. Une sortie renommée casse une dépendance</summary>

- Dans `modules/vm-group`, renomme l'output `ips` en `adresses`, puis `terragrunt run --all apply`.
- L'unité `inventaire` échoue : `Unsupported attribute "ips"`.
- Leçon : les **sorties** d'un module sont un **contrat** avec ceux qui l'utilisent. On ne les renomme pas sans prévenir (ni sans versionner le module).

</details>

<details>
<summary>2. <code>run --all apply</code> qui échoue au milieu</summary>

- Mets une IP invalide dans `vms-test` (ex. `192.168.1.300/24`) et lance `run --all apply`.
- `vms-test` échoue ; `inventaire` (qui en dépend) **n'est pas lancé**. Corrige et relance : seules les unités en échec ou impactées changent.
- Leçon : de petites unités limitent le **rayon d'impact** d'une erreur.

</details>

<details>
<summary>3. Le cache corrompu</summary>

- Symptôme typique : comportement étrange après avoir modifié un module. Solution : `find ~/homelab/infra -type d -name .terragrunt-cache -prune -exec rm -rf {} +` puis relancer.

</details>

---

## ❓ Questions de compréhension

1. Quels sont les deux grands problèmes de Terraform seul que résout Terragrunt ?
2. Pourquoi un state **par unité** plutôt qu'un seul gros state ?
3. À quoi servent les `mock_outputs` ?
4. Que fait `generate "provider"` ?
5. Terragrunt a-t-il encore un intérêt avec les fonctionnalités récentes d'OpenTofu (variables dans le backend, etc.) ? Argumente.

<details>
<summary>Réponses</summary>

1. La **duplication** de configuration (providers, backend) entre environnements, et le **manque d'orchestration** entre plusieurs états (ordre, dépendances, commandes groupées).
2. Plans plus rapides, rayon d'impact limité (un `apply` sur une couche ne peut pas casser une autre), droits séparables, verrouillage moins bloquant.
3. À pouvoir lancer `plan` sur une unité dont la dépendance n'a pas encore été créée (ses sorties n'existent pas encore).
4. Il écrit un fichier `provider.tf` dans chaque unité avant d'exécuter Terraform, à partir d'une seule définition centrale.
5. Réponse ouverte. OpenTofu réduit la duplication (variables dans le backend, fonctions, tests), mais l'orchestration multi-états (`run --all`, dépendances, génération) reste le point fort de Terragrunt. Le coût : un outil et une couche d'abstraction de plus à maîtriser.

</details>

## 📝 Journal

La structure de ton dossier `infra/` avec tes mots, et tes réponses (privées) sur le Terragrunt de l'entreprise.

## 📚 Doc officielle

- Terragrunt : https://terragrunt.gruntwork.io/docs/
- Référence des blocs et fonctions : https://terragrunt.gruntwork.io/docs/reference/hcl/
- Dépendances : https://terragrunt.gruntwork.io/docs/features/stacks/
