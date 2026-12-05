# 02 — Première VM : un template cloud-init et la devbox

> **Machines** : pve1, Mac · **Durée** : 3–4 h · **Prérequis** : 01 · **Faisable sans le Geekom** ✅

## 🎯 Objectif

À la fin de ce chapitre, tu as :
- un **template** Ubuntu 24.04 prêt à être cloné (ID 9000) ;
- une VM **devbox** (ID 120, IP `192.168.1.20`) : ton poste de pilotage du lab, d'où partiront Terraform, Ansible, kubectl… ;
- `ssh devbox` qui marche depuis le Mac ;
- une sauvegarde de la devbox, restaurée au moins une fois.

On fait tout **à la main**, en comprenant chaque option. Au chapitre 09, Packer refera la même chose automatiquement : il faut d'abord savoir ce qu'on automatise.

---

## 🧠 Les notions

### ISO d'installation ou image cloud ?

| | ISO d'installation | Image cloud |
|---|---|---|
| Ce que c'est | un **installateur** | un disque **déjà installé**, minimal |
| Premier démarrage | questions (langue, disque, utilisateur…) | se configure **tout seul** |
| Durée | 10–20 min, interactif | 30 s, automatique |
| Utilisé par | les humains | les clouds (GCP, AWS…), Terraform, toi à partir de maintenant |

L'image cloud Ubuntu est un fichier `.img` (format **qcow2**) qu'on importe comme disque de VM.

### cloud-init : la VM qui se configure seule

**cloud-init** est un programme présent dans toutes les images cloud. À chaque démarrage, il cherche une **source de données** ; s'il en trouve une nouvelle (premier démarrage), il applique ce qu'elle contient.

Avec Proxmox, la source de données est un petit **lecteur CD virtuel** que Proxmox génère et attache à la VM :

```
 Proxmox (onglet Cloud-Init de la VM)               VM au premier démarrage
 ┌──────────────────────────────┐                  ┌──────────────────────────┐
 │ utilisateur : sonny           │   lecteur CD     │ cloud-init lit le CD :    │
 │ clé SSH     : ssh-ed25519 ... │ ───────────────▶ │  • crée l'utilisateur     │
 │ IP          : 192.168.1.20/24 │   « cloudinit »  │  • installe la clé SSH    │
 │ passerelle  : 192.168.1.254   │                  │  • configure le réseau    │
 │ DNS         : 192.168.1.254   │                  │  • agrandit le disque     │
 └──────────────────────────────┘                  └──────────────────────────┘
```

Le CD contient trois types de données :
- **user-data** : utilisateurs, clés, paquets, commandes ;
- **network-config** : configuration réseau ;
- **meta-data** : identité de l'instance (si elle change, cloud-init considère que c'est un « premier démarrage »).

Proxmox remplit ces données à partir de l'onglet **Cloud-Init**. On peut aussi fournir des fichiers à soi (**snippets**) pour aller plus loin : c'est ce qu'on fera pour installer l'agent QEMU.

### Template et clone

Un **template** est une VM figée : on ne peut plus la démarrer, seulement la **cloner**.

```
 Template 9000 (Ubuntu + réglages)
        │ clone
        ├──────▶ VM 120 devbox   (cloud-init : IP .20, 4 cœurs, 8 Go)
        ├──────▶ VM 121 test     (cloud-init : IP .21, 2 cœurs, 2 Go)
        └──────▶ ...
```

- **Clone complet** (*full clone*) : copie indépendante du disque. Le template peut être supprimé ensuite.
- **Clone lié** (*linked clone*) : la VM ne stocke que ses **différences** avec le template. Rapide et économe, mais dépend du template pour toujours.

On utilisera des clones complets : les VM doivent pouvoir vivre sans le template (et migrer d'un nœud à l'autre).

### VirtIO : des périphériques « conscients » d'être virtuels

Émuler un vrai disque SATA ou une vraie carte réseau Intel, c'est lent : la VM croit parler à du matériel, et QEMU doit tout traduire. Avec **VirtIO**, la VM sait qu'elle est virtualisée et dialogue directement avec l'hyperviseur, sans traduction. Résultat : beaucoup plus rapide. Les images cloud Ubuntu ont les pilotes VirtIO intégrés.

On utilisera :
- `virtio-scsi-single` comme contrôleur de disque (un contrôleur par disque, permet le multi-threading des entrées/sorties) ;
- `virtio` comme modèle de carte réseau.

### qemu-guest-agent

Un petit service qui tourne **dans** la VM et permet à Proxmox de lui parler :
- afficher l'**adresse IP** de la VM dans l'interface ;
- l'**arrêter proprement** (au lieu de « débrancher la prise ») ;
- **figer le système de fichiers** pendant un snapshot ou une sauvegarde (cohérence des données).

Il faut l'activer **des deux côtés** : une option dans la VM Proxmox, et le paquet installé dans la VM.

### Le type de processeur

Proxmox peut présenter à la VM :
- **`host`** : exactement le processeur physique, avec toutes ses instructions. Performance maximale, mais une VM qui utilise des instructions du Geekom (13ᵉ génération) **ne peut pas migrer à chaud** vers le HP (10ᵉ génération) qui ne les a pas.
- **Un modèle générique** (`x86-64-v2-AES`, `x86-64-v3`…) : un jeu d'instructions commun. La VM peut migrer entre des processeurs différents.

| Niveau | Instructions notables | HP (i5-10500T) | Geekom (i9-13900H) |
|---|---|---|---|
| `x86-64-v2-AES` | SSE4.2, AES | ✅ | ✅ |
| `x86-64-v3` | + **AVX2**, FMA, BMI | ✅ | ✅ |
| `host` | tout le processeur | différent | différent |

**Choix du lab : `x86-64-v3`**. Les deux machines le supportent, il apporte AVX2 (utile pour certaines applis : compression, chiffrement, bases de données), et la migration reste possible. Tu le noteras dans ton premier ADR.

### Snapshot ou sauvegarde ?

| | Snapshot | Sauvegarde (vzdump) |
|---|---|---|
| Où | **sur le même disque** que la VM | dans un fichier, sur un stockage (ici `local`) |
| Vitesse | instantané | quelques minutes |
| Protège contre | une erreur de manipulation | une erreur **et** la perte de la VM |
| Ne protège pas contre | la mort du disque | la mort du disque **si la sauvegarde est dessus** (on y viendra) |
| Usage | « je teste un truc risqué » | « je dois pouvoir tout récupérer » |

---

## 🛠️ Pas à pas

### Étape 1 — Choisir le type de CPU : ton premier ADR

Crée sur le Mac un dossier de travail provisoire (il deviendra le dépôt Git au chapitre 05) :

```bash
# Sur le Mac
mkdir -p ~/dev/proxmox/homelab/docs/{adr,journal,runbooks,procedures}
```

Écris `~/dev/proxmox/homelab/docs/adr/0001-type-cpu-des-vm.md` avec le modèle du chapitre 00 : contexte (deux générations de processeurs Intel, migration voulue), options (`host`, `x86-64-v2-AES`, `x86-64-v3`), décision (`x86-64-v3`), conséquences.

### Étape 2 — Autoriser les « snippets » sur le stockage `local`

On aura besoin de déposer un fichier cloud-init personnalisé. Proxmox les appelle des **snippets**, et il faut autoriser ce type de contenu sur le stockage `local`.

```bash
# Sur pve1 : voir ce que le stockage local accepte actuellement
grep -A4 "^dir: local" /etc/pve/storage.cfg
```

Tu verras une ligne `content` du genre `iso,vztmpl,backup`. On y ajoute `snippets` (en gardant les autres) :

```bash
# Sur pve1 (garde les types déjà présents et ajoute snippets)
pvesm set local --content iso,vztmpl,backup,import,snippets
mkdir -p /var/lib/vz/snippets
```

> 💡 `import` est un type de contenu récent de Proxmox pour les images à importer. On l'ajoute au passage.

### Étape 3 — Télécharger l'image cloud et vérifier son intégrité

```bash
# Sur pve1
mkdir -p /root/images && cd /root/images
wget https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
wget https://cloud-images.ubuntu.com/noble/current/SHA256SUMS
```

Vérifier la **somme de contrôle** (une « empreinte » du fichier : si un seul octet change, l'empreinte change complètement) :

```bash
# Sur pve1
sha256sum --check --ignore-missing SHA256SUMS
```

| Option | Rôle |
|---|---|
| `--check` | comparer les fichiers avec les empreintes listées |
| `--ignore-missing` | ignorer les fichiers listés dans `SHA256SUMS` qu'on n'a pas téléchargés |

✅ **Vérification** : `noble-server-cloudimg-amd64.img: OK`

> ⚠️ Ici, l'empreinte et l'image viennent du **même serveur**. Ça protège contre un téléchargement corrompu, pas contre un serveur piraté. Pour ça, il faudrait aussi vérifier la **signature GPG** du fichier `SHA256SUMS` (`SHA256SUMS.gpg`). On le fera avec Packer.

### Étape 4 — Créer la VM 9000

```bash
# Sur pve1
qm create 9000 \
  --name tpl-ubuntu-2404 \
  --ostype l26 \
  --cpu x86-64-v3 \
  --cores 2 \
  --memory 2048 \
  --scsihw virtio-scsi-single \
  --net0 virtio,bridge=vmbr0 \
  --agent enabled=1
```

| Option | Signification |
|---|---|
| `9000` | l'ID. Convention du lab : `9000+` pour les templates, `100+` pour les VM |
| `--ostype l26` | système Linux récent (noyau 2.6+) : Proxmox adapte quelques réglages par défaut |
| `--cpu x86-64-v3` | le type de processeur choisi dans l'ADR |
| `--cores 2 --memory 2048` | 2 cœurs, 2 Go (les clones auront leurs propres valeurs) |
| `--scsihw virtio-scsi-single` | contrôleur de disque VirtIO, un par disque |
| `--net0 virtio,bridge=vmbr0` | une carte réseau VirtIO branchée sur le pont |
| `--agent enabled=1` | activer le canal de communication avec qemu-guest-agent |

### Étape 5 — Importer le disque

```bash
# Sur pve1
qm set 9000 --scsi0 local-lvm:0,import-from=/root/images/noble-server-cloudimg-amd64.img,discard=on,ssd=1,iothread=1
```

| Partie | Signification |
|---|---|
| `--scsi0` | le premier disque sur le contrôleur SCSI |
| `local-lvm:0,import-from=...` | créer le disque sur `local-lvm` **en important** l'image (le `0` veut dire « taille : celle de l'image ») |
| `discard=on` | quand la VM supprime des fichiers, l'espace est rendu à `local-lvm` (indispensable avec le *thin provisioning*) |
| `ssd=1` | indiquer à la VM que c'est un SSD (elle optimise ses écritures) |
| `iothread=1` | un thread dédié aux entrées/sorties de ce disque (va avec `virtio-scsi-single`) |

### Étape 6 — Ajouter le lecteur cloud-init, l'ordre de démarrage et la console série

```bash
# Sur pve1
qm set 9000 --ide2 local-lvm:cloudinit
qm set 9000 --boot order=scsi0
qm set 9000 --serial0 socket --vga serial0
```

| Commande | Rôle |
|---|---|
| `--ide2 local-lvm:cloudinit` | crée le lecteur CD virtuel où Proxmox écrira les données cloud-init |
| `--boot order=scsi0` | démarrer sur le disque (et pas chercher un CD ou le réseau) |
| `--serial0 socket --vga serial0` | une console **série** : les images cloud Ubuntu envoient leur affichage sur le port série. Dans l'interface, la console de la VM utilisera xterm.js (copier-coller possible) |

```bash
# Sur pve1 : relire la configuration complète
qm config 9000
```

✅ **Vérification** : tu dois retrouver `agent: enabled=1`, `boot: order=scsi0`, `cpu: x86-64-v3`, `ide2: local-lvm:vm-9000-cloudinit,media=cdrom`, `scsi0: local-lvm:vm-9000-disk-0,...`, `serial0: socket`.

### Étape 7 — Le snippet cloud-init pour l'agent QEMU

L'image cloud Ubuntu **n'inclut pas** qemu-guest-agent. On demande à cloud-init de l'installer au premier démarrage, avec un fichier *vendor-data* :

```bash
# Sur pve1
cat > /var/lib/vz/snippets/qemu-agent.yaml <<'EOF'
#cloud-config
package_update: true
packages:
  - qemu-guest-agent
runcmd:
  - systemctl enable --now qemu-guest-agent
EOF
```

| Ligne | Rôle |
|---|---|
| `#cloud-config` | **obligatoire** en première ligne : indique à cloud-init le format du fichier |
| `package_update: true` | faire un `apt update` |
| `packages:` | paquets à installer |
| `runcmd:` | commandes à lancer à la fin du premier démarrage |

```bash
# Sur pve1 : attacher ce fichier comme « vendor-data » au template
qm set 9000 --cicustom "vendor=local:snippets/qemu-agent.yaml"
```

> 💡 Pourquoi `vendor` et pas `user` ? Les données `user` remplaceraient celles que Proxmox génère (utilisateur, clé SSH…). Les données `vendor` s'**ajoutent** : on garde l'onglet Cloud-Init de Proxmox pour l'utilisateur et le réseau, et notre snippet installe l'agent.

### Étape 8 — Convertir en template

```bash
# Sur pve1
qm template 9000
```

✅ Dans l'interface, l'icône de la VM 9000 change (une feuille de papier) : c'est un template.

> 📝 **Note dans `docs/procedures/creer-template-cloud-init.md`** toutes les commandes des étapes 2 à 8, avec une phrase pour chacune. Ce sera le cahier des charges de Packer.

### Étape 9 — Cloner la devbox

D'abord, copier ta clé publique SSH sur pve1 :

```bash
# Sur le Mac
scp ~/.ssh/homelab_ed25519.pub pve1:/root/homelab_ed25519.pub
```

```bash
# Sur pve1 : clone complet du template
qm clone 9000 120 --name devbox --full
```

```bash
# Sur pve1 : ressources et cloud-init de la devbox
qm set 120 --cores 4 --memory 8192
qm set 120 --ciuser sonny --sshkeys /root/homelab_ed25519.pub
qm set 120 --ipconfig0 ip=192.168.1.20/24,gw=192.168.1.254
qm set 120 --nameserver 192.168.1.254 --searchdomain home.lan
qm set 120 --ciupgrade 1
qm resize 120 scsi0 40G
```

| Commande | Rôle |
|---|---|
| `--ciuser sonny` | nom de l'utilisateur créé par cloud-init (choisis le tien) |
| `--sshkeys` | clé(s) publique(s) autorisée(s) pour cet utilisateur |
| `--ipconfig0 ip=…,gw=…` | IP fixe de la 1ʳᵉ carte réseau, et passerelle |
| `--nameserver` / `--searchdomain` | serveur DNS et domaine de recherche |
| `--ciupgrade 1` | mettre à jour les paquets au premier démarrage |
| `qm resize 120 scsi0 40G` | agrandir le disque à 40 Go (cloud-init agrandira la partition tout seul) |

> 💡 Pas de mot de passe : on se connecte **uniquement** par clé SSH. Si un jour tu as besoin de la console sans réseau, tu pourras ajouter `--cipassword`.

### Étape 10 — Premier démarrage

```bash
# Sur pve1
qm start 120
```

Dans l'interface, ouvre la **Console** de la VM 120 : tu vois défiler le démarrage et les messages `cloud-init`. Le premier démarrage prend 1 à 3 minutes (mises à jour + installation de l'agent).

```bash
# Sur pve1 : au bout de 2–3 minutes, demander l'IP à l'agent
qm agent 120 network-get-interfaces | grep -A2 '"ip-address"' | head
```

✅ **Vérification** : l'agent répond et tu vois `192.168.1.20`. Dans l'interface, l'onglet **Summary** de la VM affiche aussi l'IP.

### Étape 11 — `ssh devbox` depuis le Mac

Ajoute à `~/.ssh/config` sur le Mac :

```
Host devbox
    HostName 192.168.1.20
    User sonny
    IdentityFile ~/.ssh/homelab_ed25519
    IdentitiesOnly yes
```

```bash
# Sur le Mac
ssh devbox
```

✅ Tu es connecté, sans mot de passe.

```bash
# Sur la devbox : ce que cloud-init a fait
cloud-init status --long          # doit dire "status: done"
df -h /                           # environ 39 Go : le disque a bien été agrandi
systemctl status qemu-guest-agent # active (running)
```

### Étape 12 — Les outils de base

On installe seulement le socle. Les outils spécialisés (Docker, kubectl, Terraform…) seront installés dans les chapitres qui les présentent.

```bash
# Sur la devbox
sudo apt update
sudo apt install -y git curl wget make jq unzip tree htop vim tmux bash-completion
```

### Étape 13 — Snapshot et sauvegarde

```bash
# Sur pve1 : un snapshot « état propre »
qm snapshot 120 socle-ok --description "Devbox installée, outils de base"
```

```bash
# Sur pve1 : une sauvegarde complète sur le stockage local
vzdump 120 --storage local --mode snapshot --compress zstd
```

| Option | Rôle |
|---|---|
| `--mode snapshot` | sauvegarder **sans arrêter** la VM (l'agent fige le système de fichiers quelques secondes) |
| `--compress zstd` | compression rapide et efficace |

```bash
# Sur pve1 : où est la sauvegarde ?
ls -lh /var/lib/vz/dump/
```

---

## 💥 On casse

### Panne 1 — Une bêtise dans la devbox → snapshot

```bash
# Sur la devbox
sudo rm -rf /usr/bin/git /usr/bin/make
git --version     # command not found
```

Réparation :

```bash
# Sur pve1
qm rollback 120 socle-ok
qm start 120
```

```bash
# Sur le Mac
ssh devbox git --version     # git est revenu
```

> 💡 Le rollback ramène **tout** à l'état du snapshot, y compris ce que tu aurais fait de bien entre-temps. C'est pour ça qu'on en fait un juste avant une opération risquée, pas « une fois de temps en temps ».

### Panne 2 — La VM a disparu → sauvegarde

```bash
# Sur pve1 : on supprime complètement la devbox (la sauvegarde existe, vérifie-le d'abord avec ls /var/lib/vz/dump/)
qm stop 120
qm destroy 120 --purge
```

Chronomètre la restauration :

```bash
# Sur pve1 : restaurer depuis le fichier de sauvegarde (adapte le nom)
qmrestore /var/lib/vz/dump/vzdump-qemu-120-*.vma.zst 120 --storage local-lvm
qm start 120
```

✅ `ssh devbox` refonctionne. Note le temps de restauration dans ton journal.

### Panne 3 — Mauvaise IP dans cloud-init

1. Change l'IP : `qm set 120 --ipconfig0 ip=192.168.1.25/24,gw=192.168.1.254`
2. Redémarre la VM : `qm reboot 120`
3. `ssh devbox` (qui pointe sur `.20`) ne répond plus… mais la VM est bien en `.25`.

**Pourquoi ça marche ?** Proxmox regénère le lecteur cloud-init ; cloud-init applique la nouvelle configuration réseau à chaque démarrage. Remets `.20` et redémarre pour revenir à la normale. Retiens : **la configuration cloud-init est vivante**, ce n'est pas qu'une affaire de premier démarrage pour le réseau.

---

## ❓ Questions de compréhension

1. Pourquoi a-t-on attaché le snippet en `vendor` plutôt qu'en `user` ?
2. Que se passerait-il si on avait choisi le type de CPU `host` ?
3. Tu supprimes le template 9000 : la devbox continue-t-elle de fonctionner ?
4. Pourquoi la sauvegarde sur `local` ne protège-t-elle pas contre la panne du NVMe ?
5. À quoi sert `discard=on` ?

<details>
<summary>Réponses</summary>

1. Un fichier `user` **remplace** les données générées par Proxmox (utilisateur, clé SSH). Le fichier `vendor` s'y **ajoute** : on garde l'onglet Cloud-Init pour l'identité et le réseau.
2. La VM aurait vu toutes les instructions du processeur physique. Sur un cluster avec des processeurs différents, une migration à chaud vers un nœud qui n'a pas ces instructions échouerait (ou planterait la VM).
3. Oui : c'est un **clone complet**, son disque est indépendant. Avec un clone lié, ce serait impossible.
4. Parce que `local` est **sur le même NVMe** que la VM. Si le disque meurt, la VM et sa sauvegarde meurent ensemble. Il faudra une copie ailleurs (sur le Geekom, puis hors des machines : chapitre 21).
5. Quand la VM efface des fichiers, elle prévient le stockage (commande TRIM), et `local-lvm` récupère l'espace. Sans ça, un disque *thin* ne fait que grossir.

</details>

## 📝 Journal

Ce qu'est cloud-init et comment Proxmox lui passe ses données, la différence clone complet / lié, snapshot / sauvegarde, ton temps de restauration.

## 📚 Doc officielle

- Proxmox — *Cloud-Init Support* : https://pve.proxmox.com/wiki/Cloud-Init_Support
- Proxmox — *qm(1)* : https://pve.proxmox.com/pve-docs/qm.1.html
- Proxmox — *Backup and Restore* : https://pve.proxmox.com/pve-docs/chapter-vzdump.html
- cloud-init : https://cloudinit.readthedocs.io (sections *User data formats*, *Module reference*)
- Images cloud Ubuntu : https://cloud-images.ubuntu.com
