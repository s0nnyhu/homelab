# 13 — Les services socle : DNS, certificats, stockage S3, forge Git, registre

> **Machines** : 2 nouvelles VM (pve1, pve2) · **Durée** : 12–15 h · **Prérequis** : 12 · **Piste** : 🏢 miroir + 🅱 marché

## 🎯 Objectif

Mettre en place les **services de base** dont tout le reste du lab dépendra, en les hébergeant toi-même :

| Service | Outil | Rôle | Équivalent cloud / entreprise |
|---|---|---|---|
| DNS interne | **AdGuard Home** | des noms comme `forge.lab.home.arpa` | Cloud DNS |
| Autorité de certification | **step-ca** | des certificats HTTPS valides, renouvelés automatiquement | Let's Encrypt / CA Service |
| Reverse proxy | **Caddy** | HTTPS automatique devant chaque service | Load balancer HTTPS |
| Stockage objet S3 | **Garage** | stocker le state Terraform, les sauvegardes, les logs | GCS / S3 |
| Forge Git | **Forgejo** | dépôts Git auto-hébergés (fork de Gitea) | Gitea de l'entreprise |
| Registre d'images | **Zot** | stocker tes images de conteneurs | Artifact Registry |

À la fin : plus aucun avertissement de certificat (même sur Proxmox), et le state Terraform sur un stockage S3 partagé.

---

## 🧠 Les notions

### Pourquoi ces services d'abord ?

Ils doivent exister **avant** Kubernetes, puisque Kubernetes s'en servira (DNS, certificats, registre d'images, stockage). C'est le **problème de l'amorçage** (*bootstrap*) : on ne peut pas héberger dans Kubernetes ce dont Kubernetes a besoin pour démarrer. On les met donc sur des VM, gérées par Terraform et Ansible.

### Architecture

```
                         Mac, devbox, VM, futur cluster k8s
                                      │ DNS : 192.168.1.21
                                      ▼
 ┌──────────────── VM socle-1 (pve1, 192.168.1.21) ─────────────────┐
 │  AdGuard Home (DNS :53)   *.lab.home.arpa → 192.168.1.21          │
 │  step-ca (:9000)          autorité de certification ACME          │
 │  Caddy (:80, :443)  ──┬── forge.lab.home.arpa    → Forgejo        │
 │   (certificats auto   ├── registre.lab.home.arpa → Zot            │
 │    via step-ca)       ├── dns.lab.home.arpa      → AdGuard (admin)│
 │                       └── s3.lab.home.arpa       → Garage ────────┼──┐
 └───────────────────────────────────────────────────────────────────┘  │
 ┌──────────────── VM stockage-1 (pve2, 192.168.1.23) ──────────────┐   │
 │  Garage (API S3 :3900) — disque de données de 200 Go              │◀──┘
 └───────────────────────────────────────────────────────────────────┘
```

> 💡 Mettre plusieurs services sur une même VM crée un **point unique de défaillance** : si `socle-1` tombe, le DNS, les certificats et la forge tombent ensemble. C'est un compromis acceptable pour un lab ; écris-le dans l'ADR et on verra la redondance plus tard.

### Le DNS interne et `home.arpa`

`home.arpa` est un domaine **réservé** aux réseaux domestiques (RFC 8375) : il n'existera jamais sur Internet, aucun risque de conflit. On y crée une zone `lab.home.arpa`.

AdGuard Home sert de **résolveur** pour tout le réseau : il répond lui-même pour `*.lab.home.arpa`, et transmet le reste à des serveurs publics (ou à la Freebox). Bonus : il bloque les domaines publicitaires.

### Une autorité de certification à toi : la PKI

Au chapitre 04, tu as vu qu'un certificat est **signé** par une autorité, et qu'un navigateur fait confiance aux certificats dont la chaîne remonte à une **autorité racine** qu'il connaît. Pour tes services internes, tu deviens ta propre autorité :

```
Autorité racine du lab (clé très protégée, durée 10 ans)
   └── signe ── Autorité intermédiaire (step-ca l'utilise au quotidien)
                   └── signe ── certificats des services (durée 24 h, renouvelés automatiquement)
```

Tu installes **une seule fois** le certificat racine sur tes machines (Mac, devbox, nœuds Proxmox) : ensuite, tous les certificats émis par step-ca sont reconnus.

### ACME : des certificats automatiques

**ACME** est le protocole de Let's Encrypt, que step-ca parle aussi. Un client (Caddy, Proxmox, cert-manager…) demande un certificat pour `forge.lab.home.arpa` ; l'autorité vérifie que le client contrôle bien ce nom (défi **HTTP-01** : « mets ce jeton à cette adresse sur le port 80 » ; ou **DNS-01** : « crée cet enregistrement TXT »), puis délivre le certificat. Tout est automatique, renouvellement compris.

> 💡 Des certificats **courts** (24 h) sont plus sûrs : un certificat volé devient vite inutilisable. Ça n'est possible que parce que le renouvellement est automatique.

### Le stockage objet (S3)

Un stockage **objet** n'est pas un système de fichiers : on y range des **objets** (un contenu + des métadonnées) dans des **buckets**, via une API HTTP. L'API **S3** (d'Amazon) est devenue le standard : Terraform, Loki, Velero, les sauvegardes… savent tous l'utiliser.

**Garage** est un stockage S3 libre, léger, conçu pour l'auto-hébergement (projet français, Deuxfleurs). On l'utilise plutôt que MinIO, dont l'édition communautaire a été restreinte en 2025.

---

## 🛠️ Pas à pas

### Étape 1 — Les deux VM, par Terragrunt

Ajoute une option de **disque de données** au module `proxmox-vm` (pour la VM de stockage). Dans `modules/proxmox-vm/variables.tf` :

```hcl
variable "data_disk_gb" {
  type        = number
  default     = 0
  description = "Taille d'un second disque de données (0 = pas de disque)"
}
```

Dans `modules/proxmox-vm/main.tf`, à l'intérieur de la ressource, après le premier bloc `disk` :

```hcl
  dynamic "disk" {
    for_each = var.data_disk_gb > 0 ? [1] : []
    content {
      datastore_id = "local-lvm"
      interface    = "scsi1"
      size         = var.data_disk_gb
      discard      = "on"
      iothread     = true
      ssd          = true
    }
  }
```

> 💡 Un bloc **`dynamic`** génère zéro, un ou plusieurs blocs selon une liste : ici, un disque seulement si `data_disk_gb > 0`. Reporte aussi la variable dans `modules/vm-group` (`data_disk_gb = optional(number, 0)` et `data_disk_gb = each.value.data_disk_gb`).

La nouvelle unité :

```bash
# Sur la devbox
cd ~/homelab && git switch -c feat/services-socle
mkdir -p infra/lab/socle
cat > infra/lab/socle/terragrunt.hcl <<'EOF'
include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "${get_repo_root()}/modules/vm-group"
}

inputs = {
  tags = ["lab", "socle"]
  vms = {
    "socle-1"    = { node = "pve1", vm_id = 121, ip = "192.168.1.21/24", cores = 2, memory_mb = 3072 }
    "stockage-1" = { node = "pve2", vm_id = 123, ip = "192.168.1.23/24", cores = 2, memory_mb = 2048, data_disk_gb = 200 }
  }
}
EOF
cd infra/lab/socle && terragrunt apply
```

Ajoute le groupe `socle` à l'unité `inventaire` (une seconde `dependency` vers `../socle`, et `socle = dependency.socle.outputs.ips` dans `groupes`), puis :

```bash
cd ~/homelab/infra/lab && terragrunt run --all apply
cd ~/homelab/ansible && ansible-playbook playbooks/site.yml   # rôle base sur les nouvelles VM
```

### Étape 2 — Le rôle Ansible `socle`

Les services tourneront en **conteneurs** avec Docker Compose, déployés par Ansible.

Sur `socle-1`, le port 53 est déjà pris par le résolveur local d'Ubuntu (`systemd-resolved`). Il faut le libérer pour AdGuard. Et le pare-feu doit laisser passer DNS, HTTP(S) et step-ca.

```bash
# Sur la devbox
cat > ~/homelab/ansible/host_vars/socle-1.yml <<'EOF'
---
base_extra_tcp_ports: [53, 80, 443, 3000, 9000]
base_extra_udp_ports: [53]
EOF
```

Ajoute la gestion des ports UDP au rôle `base` : une variable `base_extra_udp_ports: []` dans `defaults/main.yml`, et dans `templates/nftables.conf.j2`, à côté de la boucle TCP :

```jinja
{% for port in base_extra_udp_ports %}
    udp dport {{ port }} accept
{% endfor %}
```

Le rôle :

```bash
cd ~/homelab/ansible/roles && ansible-galaxy role init socle
mkdir -p socle/templates
```

```bash
cat > socle/defaults/main.yml <<'EOF'
---
socle_dir: /opt/socle
socle_domain: lab.home.arpa
socle_ip: 192.168.1.21
socle_stockage_ip: 192.168.1.23
socle_ca_name: "Lab Home CA"
EOF
```

```bash
cat > socle/tasks/main.yml <<'EOF'
---
- name: Libérer le port 53 (désactiver le résolveur local de systemd)
  ansible.builtin.copy:
    dest: /etc/systemd/resolved.conf.d/pas-de-stub.conf
    content: |
      [Resolve]
      DNSStubListener=no
    mode: "0644"
  notify: Redémarrer systemd-resolved

# Sans le "stub" (127.0.0.53), /etc/resolv.conf doit pointer vers la liste des vrais serveurs DNS
- name: Utiliser directement les serveurs DNS configurés
  ansible.builtin.file:
    src: /run/systemd/resolve/resolv.conf
    dest: /etc/resolv.conf
    state: link
    force: true

- name: Créer les dossiers
  ansible.builtin.file:
    path: "{{ socle_dir }}/{{ item }}"
    state: directory
    mode: "0755"
  loop: [adguard/work, adguard/conf, step, caddy/data, caddy/config, forgejo, zot]

- name: Dossier step-ca appartenant à l'utilisateur du conteneur (uid 1000)
  ansible.builtin.file:
    path: "{{ socle_dir }}/step"
    owner: "1000"
    group: "1000"
    mode: "0755"

- name: Fichier docker compose
  ansible.builtin.template:
    src: compose.yaml.j2
    dest: "{{ socle_dir }}/compose.yaml"
    mode: "0644"
  notify: Relancer le socle

- name: Configuration de Caddy
  ansible.builtin.template:
    src: Caddyfile.j2
    dest: "{{ socle_dir }}/caddy/Caddyfile"
    mode: "0644"
  notify: Relancer le socle

- name: Configuration de Zot
  ansible.builtin.template:
    src: zot-config.json.j2
    dest: "{{ socle_dir }}/zot/config.json"
    mode: "0644"
  notify: Relancer le socle

- name: Démarrer les services
  community.docker.docker_compose_v2:
    project_src: "{{ socle_dir }}"
    state: present
EOF
```

```bash
cat > socle/handlers/main.yml <<'EOF'
---
- name: Redémarrer systemd-resolved
  ansible.builtin.service:
    name: systemd-resolved
    state: restarted

- name: Relancer le socle
  community.docker.docker_compose_v2:
    project_src: "{{ socle_dir }}"
    state: restarted
EOF
```

Le fichier Compose :

```bash
cat > socle/templates/compose.yaml.j2 <<'EOF'
# Géré par Ansible (rôle socle)
services:
  adguard:
    image: adguard/adguardhome:latest
    restart: unless-stopped
    ports:
      - "53:53/tcp"
      - "53:53/udp"
      - "3000:3000/tcp"            # assistant d'installation, puis interface d'admin
    volumes:
      - ./adguard/work:/opt/adguardhome/work
      - ./adguard/conf:/opt/adguardhome/conf

  step-ca:
    image: smallstep/step-ca:latest
    restart: unless-stopped
    ports:
      - "9000:9000"
    environment:
      DOCKER_STEPCA_INIT_NAME: "{{ socle_ca_name }}"
      DOCKER_STEPCA_INIT_DNS_NAMES: "step.{{ socle_domain }},step-ca,localhost"
      DOCKER_STEPCA_INIT_ACME: "true"              # active le provisioner ACME
      DOCKER_STEPCA_INIT_REMOTE_MANAGEMENT: "true"
    volumes:
      - ./step:/home/step

  caddy:
    image: caddy:2
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./caddy/Caddyfile:/etc/caddy/Caddyfile:ro
      - ./step/certs/root_ca.crt:/etc/caddy/root_ca.crt:ro
      - ./caddy/data:/data
      - ./caddy/config:/config
    depends_on: [step-ca]

  forgejo:
    image: codeberg.org/forgejo/forgejo:11
    restart: unless-stopped
    environment:
      FORGEJO__server__ROOT_URL: "https://forge.{{ socle_domain }}/"
      FORGEJO__server__SSH_PORT: "2222"
      FORGEJO__database__DB_TYPE: sqlite3
    ports:
      - "2222:22"
    volumes:
      - ./forgejo:/data

  zot:
    image: ghcr.io/project-zot/zot-linux-amd64:latest
    restart: unless-stopped
    volumes:
      - ./zot/config.json:/etc/zot/config.json:ro
      - zot-data:/var/lib/registry

volumes:
  zot-data:
EOF
```

La configuration de Caddy :

```bash
cat > socle/templates/Caddyfile.j2 <<'EOF'
# Géré par Ansible (rôle socle)
{
	# demander les certificats à step-ca (ACME) plutôt qu'à Let's Encrypt
	acme_ca https://step-ca:9000/acme/acme/directory
	acme_ca_root /etc/caddy/root_ca.crt
}

forge.{{ socle_domain }} {
	reverse_proxy forgejo:3000
}

registre.{{ socle_domain }} {
	reverse_proxy zot:5000
}

dns.{{ socle_domain }} {
	reverse_proxy adguard:3000
}

s3.{{ socle_domain }} {
	reverse_proxy {{ socle_stockage_ip }}:3900
}
EOF
```

Et celle de Zot (minimale, on ajoutera l'authentification au chapitre 20) :

```bash
cat > socle/templates/zot-config.json.j2 <<'EOF'
{
  "storage": { "rootDirectory": "/var/lib/registry", "gc": true },
  "http": { "address": "0.0.0.0", "port": "5000" },
  "log": { "level": "info" }
}
EOF
```

Ajoute au playbook `site.yml` :

```yaml
- name: Services socle
  hosts: socle-1
  become: true
  roles:
    - role: docker
      vars: { docker_users: [sonny] }
    - socle
```

```bash
# Sur la devbox
ansible-galaxy collection install community.docker
cd ~/homelab/ansible && ansible-playbook playbooks/site.yml --limit socle-1
ssh sonny@192.168.1.21 'cd /opt/socle && docker compose ps'
```

✅ Les cinq conteneurs sont `running` (Caddy affichera des erreurs de certificat tant que le DNS n'est pas configuré : normal).

### Étape 3 — Configurer AdGuard Home

1. Ouvre http://192.168.1.21:3000 depuis le Mac : l'assistant d'installation démarre.
2. *Interface web d'administration* : toutes les interfaces, **port 3000** ; *Serveur DNS* : toutes les interfaces, port 53.
3. Crée un identifiant et un mot de passe administrateur (note-les dans ton gestionnaire de mots de passe).
4. *Paramètres → Paramètres DNS → Serveurs DNS amont* : `https://dns.quad9.net/dns-query` et `192.168.1.254` (DNS chiffré vers Quad9, Freebox en secours) → **Appliquer**.
5. *Filtres → Réécritures DNS → Ajouter* :

| Domaine | Réponse |
|---|---|
| `*.lab.home.arpa` | `192.168.1.21` (tout passe par Caddy) |
| `pve1.lab.home.arpa` | `192.168.1.10` |
| `pve2.lab.home.arpa` | `192.168.1.11` |
| `devbox.lab.home.arpa` | `192.168.1.20` |
| `socle-1.lab.home.arpa` | `192.168.1.21` |
| `stockage-1.lab.home.arpa` | `192.168.1.23` |

```bash
# Sur la devbox : tester le nouveau DNS directement
dig +short forge.lab.home.arpa @192.168.1.21     # 192.168.1.21
dig +short pve2.lab.home.arpa @192.168.1.21      # 192.168.1.11
dig +short github.com @192.168.1.21              # une IP publique : la résolution externe marche
```

**Faire utiliser ce DNS par tout le réseau** : dans Freebox OS, *Paramètres → DHCP → Serveurs DNS* : DNS 1 = `192.168.1.21`. Pour les VM gérées par Terraform, passe `dns_servers = ["192.168.1.21"]` dans le module (valeur par défaut) et réapplique. Sur la devbox : `sudo resolvectl dns eth0 192.168.1.21` (ou modifie son cloud-init).

> ⚠️ Si tu mets la Freebox en DNS 2, certains appareils l'interrogeront parfois **au lieu** d'AdGuard et ne résoudront pas les noms `lab.home.arpa`. Pour un comportement prévisible, un seul DNS — et un runbook pour le jour où `socle-1` tombe.

### Étape 4 — La PKI : récupérer et installer la racine

```bash
# Sur la devbox : l'empreinte et le certificat racine créés par step-ca au premier démarrage
ssh sonny@192.168.1.21 'docker compose -f /opt/socle/compose.yaml logs step-ca | grep -iE "fingerprint|password"'
mkdir -p ~/homelab/docs/pki
scp sonny@192.168.1.21:/opt/socle/step/certs/root_ca.crt ~/homelab/docs/pki/root_ca.crt
openssl x509 -in ~/homelab/docs/pki/root_ca.crt -noout -subject -dates
```

> 💡 Le certificat **racine public** peut aller dans Git (c'est son but : être distribué). La **clé privée** (dans `/opt/socle/step/secrets/`) ne doit jamais quitter `socle-1`. Le mot de passe affiché dans les journaux protège cette clé : note-le dans ton gestionnaire de mots de passe.

Installer la racine :

```bash
# Sur la devbox (Ubuntu) — idem sur pve1 et pve2 (Debian)
sudo cp ~/homelab/docs/pki/root_ca.crt /usr/local/share/ca-certificates/lab-home-ca.crt
sudo update-ca-certificates
curl -sI https://forge.lab.home.arpa | head -1    # HTTP/2 200, SANS -k
```

Pour pve1 et pve2, copie le fichier puis lance `update-ca-certificates` (ou ajoute une tâche au rôle `base` qui distribue la racine à toutes les machines : c'est mieux, fais-le).

```bash
# Sur le Mac : ajouter la racine au trousseau système, approuvée
scp devbox:~/homelab/docs/pki/root_ca.crt /tmp/lab-home-ca.crt
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain /tmp/lab-home-ca.crt
```

Configure aussi le DNS du Mac (via la Freebox, ou *Réglages Système → Réseau → DNS* : `192.168.1.21`).

✅ https://forge.lab.home.arpa s'ouvre dans le navigateur du Mac **sans avertissement**. Clique sur le cadenas : le certificat est émis par « Lab Home CA Intermediate CA » et expire dans **24 heures**.

### Étape 5 — Des certificats valides pour Proxmox

Proxmox sait demander ses certificats en ACME. Dans l'interface :

1. *Datacenter → ACME → Accounts → Add* :
   - *Account Name* : `lab` ; *ACME Directory* : **Custom** → `https://step.lab.home.arpa:9000/acme/acme/directory` ;
   - accepte les conditions, enregistre.
2. *pve1 → System → Certificates → ACME → Add* : *Challenge Type* **HTTP**, *Domain* `pve1.lab.home.arpa`. *Using Account* : `lab`. **Order Certificates Now**.
3. Même chose sur pve2 avec `pve2.lab.home.arpa`.

> 💡 Le défi HTTP-01 : step-ca appelle `http://pve1.lab.home.arpa/.well-known/acme-challenge/…` ; Proxmox ouvre temporairement le port 80 pour répondre. Le DNS (AdGuard) et la racine installée sur les nœuds doivent donc être en place.

✅ https://pve1.lab.home.arpa:8006 : plus d'avertissement. Proxmox renouvellera seul (il vérifie chaque jour ; avec des certificats de 24 h, step-ca doit autoriser une durée plus longue pour Proxmox, sinon renouvellement quotidien — c'est très bien ainsi).

Tu peux maintenant retirer `insecure_skip_tls_verify` (Packer) et `PROXMOX_VE_INSECURE` (Terraform), et utiliser `https://pve1.lab.home.arpa:8006/` dans `.envrc`.

### Étape 6 — Garage, le stockage S3

Le rôle `stockage` pour `stockage-1` :

```bash
cd ~/homelab/ansible/roles && ansible-galaxy role init stockage
cat > stockage/defaults/main.yml <<'EOF'
---
stockage_dir: /opt/garage
stockage_data_device: /dev/sdb       # le second disque (vérifie avec lsblk)
EOF
cat > stockage/tasks/main.yml <<'EOF'
---
- name: Système de fichiers sur le disque de données
  community.general.filesystem:
    fstype: ext4
    dev: "{{ stockage_data_device }}"

- name: Monter le disque de données
  ansible.posix.mount:
    path: "{{ stockage_dir }}/data"
    src: "{{ stockage_data_device }}"
    fstype: ext4
    opts: defaults,noatime
    state: mounted

- name: Dossier des métadonnées
  ansible.builtin.file:
    path: "{{ stockage_dir }}/meta"
    state: directory
    mode: "0755"

- name: Secret RPC de Garage (généré une seule fois)
  ansible.builtin.shell: openssl rand -hex 32 > {{ stockage_dir }}/rpc_secret
  args:
    creates: "{{ stockage_dir }}/rpc_secret"

- name: Lire le secret RPC
  ansible.builtin.slurp:
    src: "{{ stockage_dir }}/rpc_secret"
  register: rpc_secret

- name: Configuration de Garage
  ansible.builtin.template:
    src: garage.toml.j2
    dest: "{{ stockage_dir }}/garage.toml"
    mode: "0600"
  notify: Relancer Garage

- name: Fichier compose
  ansible.builtin.copy:
    dest: "{{ stockage_dir }}/compose.yaml"
    content: |
      services:
        garage:
          image: dxflrs/garage:v2.1.0
          restart: unless-stopped
          network_mode: host
          volumes:
            - ./garage.toml:/etc/garage.toml:ro
            - ./meta:/var/lib/garage/meta
            - ./data:/var/lib/garage/data
    mode: "0644"
  notify: Relancer Garage

- name: Démarrer Garage
  community.docker.docker_compose_v2:
    project_src: "{{ stockage_dir }}"
    state: present
EOF
mkdir -p stockage/templates
cat > stockage/templates/garage.toml.j2 <<'EOF'
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "lmdb"
replication_factor = 1

rpc_bind_addr = "[::]:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "{{ rpc_secret.content | b64decode | trim }}"

[s3_api]
s3_region = "garage"
api_bind_addr = "[::]:3900"
root_domain = ".s3.lab.home.arpa"

[admin]
api_bind_addr = "127.0.0.1:3903"
EOF
cat > stockage/handlers/main.yml <<'EOF'
---
- name: Relancer Garage
  community.docker.docker_compose_v2:
    project_src: "{{ stockage_dir }}"
    state: restarted
EOF
echo "base_extra_tcp_ports: [3900]" > ~/homelab/ansible/host_vars/stockage-1.yml
```

> 💡 Vérifie la dernière version de Garage sur https://garagehq.deuxfleurs.fr et adapte le tag de l'image.

Ajoute au playbook un play `hosts: stockage-1` avec les rôles `docker` et `stockage`, puis :

```bash
ansible-galaxy collection install ansible.posix
ansible-playbook playbooks/site.yml --limit stockage-1
```

Initialiser Garage (une seule fois) :

```bash
# Sur stockage-1 (ssh sonny@192.168.1.23)
alias garage='docker compose -f /opt/garage/compose.yaml exec garage /garage'
garage status                                   # note l'ID du nœud (début de la ligne)
garage layout assign -z maison -c 190G <ID-du-nœud>
garage layout apply --version 1
garage bucket create tfstate
garage bucket create sauvegardes
garage key create tofu                          # affiche Key ID et Secret key : NOTE-LES
garage bucket allow --read --write --owner tfstate --key tofu
```

| Commande | Rôle |
|---|---|
| `layout assign -z maison -c 190G` | déclarer ce nœud dans la « zone » `maison` avec 190 Go de capacité |
| `layout apply` | appliquer la disposition (Garage sait répartir les données sur plusieurs nœuds) |
| `key create` | une paire d'identifiants S3 (comme une clé d'accès AWS) |
| `bucket allow` | les droits de cette clé sur ce bucket |

### Étape 7 — Le state Terraform sur S3

Ajoute à `~/homelab/.envrc` (avec les valeurs de la clé `tofu`) :

```bash
export AWS_ACCESS_KEY_ID="GK..."
export AWS_SECRET_ACCESS_KEY="..."
```

Remplace le bloc `remote_state` de `infra/root.hcl` :

```hcl
remote_state {
  backend = "s3"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = {
    bucket                      = "tfstate"
    key                         = "${path_relative_to_include()}/terraform.tfstate"
    region                      = "garage"
    endpoints                   = { s3 = "https://s3.lab.home.arpa" }
    use_path_style              = true
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    use_lockfile                = true     # verrou stocké dans le bucket
  }
}
```

| Option | Pourquoi |
|---|---|
| `endpoints`, `use_path_style` | ce n'est pas AWS : on donne l'adresse de Garage et le style d'URL `https://s3…/bucket/clé` |
| `skip_*` | ne pas appeler les services propres à AWS (vérification de compte, région…) |
| `use_lockfile` | verrouiller le state pendant un `apply` grâce à un fichier dans le bucket |

Migrer les states existants :

```bash
# Sur la devbox, pour chaque unité (vms-test, inventaire, socle)
cd ~/homelab/infra/lab/socle && terragrunt init -migrate-state
```

Réponds `yes` : le state local est copié dans le bucket. Vérifie :

```bash
cd ~/homelab/infra/lab && terragrunt run --all plan     # aucun changement
```

> ⚠️ **L'œuf et la poule** : l'unité `socle` crée la VM qui héberge… le stockage de son propre state. Si `stockage-1` est perdu, il faut pouvoir recréer cette unité **sans** son state distant (temporairement en local, ou avec `import`). Écris cette procédure dans `docs/runbooks/amorcage-state.md` : c'est une vraie question d'architecture, que toutes les équipes rencontrent.

### Étape 8 — Forgejo et Zot

- Ouvre https://forge.lab.home.arpa : l'assistant d'installation de Forgejo apparaît (laisse SQLite), crée le compte administrateur.
- Crée un **miroir** de ton dépôt GitHub : *+ → Nouvelle migration → GitHub*, URL de `homelab`, coche **Ce dépôt sera un miroir**. Forgejo le synchronisera régulièrement.
- Teste le registre :

```bash
# Sur la devbox
docker tag hello-go:1.0 registre.lab.home.arpa/exemples/hello-go:1.0
docker push registre.lab.home.arpa/exemples/hello-go:1.0
curl -s https://registre.lab.home.arpa/v2/_catalog
```

✅ Le push passe **en HTTPS, sans configuration « insecure »** : Docker fait confiance au certificat parce que la racine du lab est installée sur la devbox (`sudo systemctl restart docker` si besoin).

---

## 💥 On casse

<details>
<summary>1. Le DNS interne tombe</summary>

- `ssh sonny@192.168.1.21 'docker compose -f /opt/socle/compose.yaml stop adguard'`
- Observe : plus aucun nom ne se résout sur les appareils qui l'utilisent… **y compris sur Internet** (le Mac n'a plus de DNS du tout).
- C'est le risque d'un DNS unique. Écris `docs/runbooks/dns-interne-indisponible.md` (redémarrer le conteneur, repasser temporairement sur la Freebox) et note l'idée d'un **second** AdGuard sur pve2 pour plus tard.

</details>

<details>
<summary>2. Un certificat expiré</summary>

- Arrête step-ca, et regarde l'heure d'expiration d'un certificat : `echo | openssl s_client -connect forge.lab.home.arpa:443 2>/dev/null | openssl x509 -noout -enddate`.
- Au bout de 24 h sans step-ca, Caddy ne peut plus renouveler : le navigateur affiche `NET::ERR_CERT_DATE_INVALID`, `curl` refuse.
- Leçon : des certificats courts **exigent** une autorité toujours disponible, et une **alerte** sur l'expiration (chapitre 22).

</details>

<details>
<summary>3. Le bucket du state disparaît</summary>

- Sauvegarde d'abord : `garage bucket ... ` n'a pas de corbeille ! Télécharge les states (`aws s3 cp --recursive` ou `rclone`) avant le test.
- Supprime le bucket, lance `terragrunt run --all plan` : erreur d'accès au state.
- Restaure depuis ta copie. Leçon : le state doit être **sauvegardé** et le bucket **versionné** (Garage ne supporte pas le versionnage S3 : d'où une sauvegarde régulière, chapitre 21).

</details>

---

## ❓ Questions de compréhension

1. Pourquoi ces services sont-ils sur des VM et pas dans Kubernetes ?
2. Pourquoi utiliser `home.arpa` plutôt qu'un domaine inventé comme `.lab` ?
3. Pourquoi une autorité intermédiaire entre la racine et les certificats des services ?
4. Que se passe-t-il, concrètement, pendant un défi ACME HTTP-01 ?
5. Pourquoi peut-on mettre `root_ca.crt` dans Git, mais pas la clé privée de step-ca ?
6. Comment recréer le stockage du state si le state de son unité est lui-même dedans ?

<details>
<summary>Réponses</summary>

1. Kubernetes en a besoin pour démarrer (DNS, certificats, images, stockage) : on ne peut pas les héberger dans ce qui en dépend (amorçage).
2. `home.arpa` est réservé aux réseaux domestiques : il ne sera jamais attribué sur Internet. Un domaine inventé pourrait un jour exister publiquement (c'est arrivé avec `.dev`) et créer des conflits.
3. La clé racine peut rester **hors ligne**, très protégée ; si l'intermédiaire est compromise, on la révoque et on en signe une nouvelle sans redistribuer la racine à toutes les machines.
4. Le client demande un certificat pour un nom ; l'autorité lui donne un jeton ; le client le publie à `http://<nom>/.well-known/acme-challenge/<jeton>` ; l'autorité résout le nom, va chercher le jeton, et s'il correspond, délivre le certificat.
5. Le certificat racine est **public** par nature (il sert à vérifier). La clé privée permet de **signer** des certificats : qui la possède peut se faire passer pour n'importe quel service du lab.
6. En gardant une procédure d'amorçage : recréer l'unité avec un state **local** temporaire (ou `import`), puis migrer son state vers le stockage une fois celui-ci revenu.

</details>

## 📝 Journal

Le schéma de tes services socle, la chaîne de confiance de ta PKI avec tes mots, la procédure d'amorçage du state.

## 📚 Doc officielle

- AdGuard Home : https://github.com/AdguardTeam/AdGuardHome/wiki
- step-ca : https://smallstep.com/docs/step-ca/ (et l'image Docker : https://hub.docker.com/r/smallstep/step-ca)
- Caddy — ACME avec une autorité personnalisée : https://caddyserver.com/docs/caddyfile/options#acme-ca
- Garage : https://garagehq.deuxfleurs.fr/documentation/
- OpenTofu — backend S3 : https://opentofu.org/docs/language/settings/backends/s3/
- Forgejo : https://forgejo.org/docs/latest/ · Zot : https://zotregistry.dev
- Proxmox — certificats ACME : https://pve.proxmox.com/wiki/Certificate_Management
- RFC 8375 (`home.arpa`) : https://www.rfc-editor.org/rfc/rfc8375
