# 01 — Prendre en main Proxmox

> **Machines** : pve1 · **Durée** : 2–3 h · **Prérequis** : Proxmox installé, IP `192.168.1.10`, `ssh pve1` fonctionne · **Faisable sans le Geekom** ✅

## 🎯 Objectif

Comprendre **ce qu'est** Proxmox sous le capot (et pas seulement cliquer dans son interface), savoir l'utiliser en ligne de commande, et le préparer pour tourner 24 h/24 : redémarrage automatique, économie d'énergie, premier conteneur LXC.

---

## 🧠 Les notions

### Proxmox, c'est quoi exactement ?

Proxmox VE n'est pas un système magique : c'est une **Debian Linux** sur laquelle on a ajouté :

```
┌──────────────────────────────────────────────────────────┐
│ Interface web (port 8006)  +  API REST  +  outils CLI     │  ← Proxmox
│      (pveproxy)                (pvesh)      (qm, pct...)  │
├───────────────────────────┬──────────────────────────────┤
│ KVM / QEMU                │ LXC                           │
│ machines virtuelles       │ conteneurs système            │
├───────────────────────────┴──────────────────────────────┤
│ Noyau Linux (avec le module kvm)                          │
├──────────────────────────────────────────────────────────┤
│ Debian 13 « trixie »                                      │
└──────────────────────────────────────────────────────────┘
```

- **KVM** (Kernel-based Virtual Machine) est un module du noyau Linux qui utilise les instructions de virtualisation du processeur (**VT-x**, que tu as activé dans le BIOS). **QEMU** émule le reste de la machine (disque, carte réseau, écran…). Ensemble, ils font tourner des **VM** : chacune a son propre noyau, son propre système. Isolation forte.
- **LXC** fait tourner des **conteneurs système** : ils partagent le noyau de l'hôte, mais ont leurs propres processus, réseau et fichiers. Beaucoup plus légers qu'une VM (démarrage en 1 s, quelques Mo de RAM), mais isolation plus faible et **Linux uniquement**.

| | VM (KVM) | Conteneur LXC | Conteneur Docker |
|---|---|---|---|
| Noyau | le sien | celui de l'hôte | celui de l'hôte |
| Contenu typique | un OS complet | un OS complet (sans noyau) | **une** application |
| Démarrage | 10–30 s | ~1 s | < 1 s |
| Isolation | forte | moyenne | moyenne |
| Usage dans le lab | nœuds Kubernetes, devbox | petits services (DNS, Jellyfin) | les applis, dans Kubernetes |

### Le réseau : le pont `vmbr0`

Ta carte réseau physique (`nic0`) est branchée dans un **pont** (*bridge*) Linux appelé `vmbr0`. Un pont, c'est un **switch virtuel** : toutes les VM et conteneurs branchés dessus sont sur le même réseau que ta box, comme s'ils étaient des appareils physiques.

```
             Freebox (192.168.1.254)
                     │
              câble Ethernet
                     │
pve1 ┌───────────── nic0 ─────────────┐
     │           vmbr0 (switch)        │  IP du nœud : 192.168.1.10
     │     │           │          │    │
     │   VM 120     LXC 200    VM 121  │  chacune avec sa propre IP
     └────────────────────────────────┘
```

### Le stockage : `local` et `local-lvm`

| Stockage | Type | Contient | Analogie |
|---|---|---|---|
| `local` | dossier (`/var/lib/vz`) | ISO, modèles de conteneurs, sauvegardes, snippets | un disque dur avec des fichiers |
| `local-lvm` | LVM *thin* | les **disques** des VM et des conteneurs | des disques virtuels |

> 💡 **Thin provisioning** : un disque de VM de 40 Go sur `local-lvm` n'occupe réellement que ce qui est écrit dedans. Pratique, mais on peut « promettre » plus d'espace qu'il n'en existe : à surveiller.

### Les outils en ligne de commande

| Outil | Sert à |
|---|---|
| `qm` | gérer les **VM** (créer, démarrer, configurer…) |
| `pct` | gérer les **conteneurs LXC** |
| `pvesm` | gérer les **stockages** |
| `pvesh` | appeler l'**API** Proxmox depuis le shell (tout ce que fait l'interface) |
| `pveam` | télécharger des **modèles** de conteneurs LXC |
| `pvecm` | gérer le **cluster** (chapitre 08) |

> 🏢 **Dans l'entreprise** : sur GCP, l'équivalent de tout ça est caché derrière l'API Google Cloud et la console web. Le principe est le même : une API, une interface qui l'appelle, des outils CLI. Comprendre que « l'interface web n'est qu'un client de l'API » est une idée qui servira partout (Kubernetes, cloud, Terraform…).

---

## 🛠️ Pas à pas

### Étape 1 — Faire le tour du système

```bash
# Sur le Mac
ssh pve1
```

```bash
# Sur pve1 : quelle version de Proxmox et de Debian ?
pveversion
cat /etc/debian_version
```

```bash
# Sur pve1 : les ressources de la machine
nproc          # nombre de cœurs logiques
free -h        # mémoire (-h = lisible par un humain : Go, Mo)
lsblk          # les disques et leurs partitions
```

✅ **Vérification** : `nproc` affiche **12** (6 cœurs × 2 threads), `free -h` environ **31 Gi** au total, `lsblk` montre ton NVMe (`nvme0n1`) découpé en partitions et volumes LVM (`pve-root`, `pve-swap`, `pve-data`…).

```bash
# Sur pve1 : le réseau
ip -br addr        # -br = vue courte : une ligne par interface
cat /etc/network/interfaces
```

✅ Tu dois retrouver `vmbr0` avec `192.168.1.10/24`, et `nic0` sans IP (normal : c'est le pont qui porte l'IP).

```bash
# Sur pve1 : les stockages
pvesm status
```

### Étape 2 — L'API, vue depuis le shell

Tout ce que fait l'interface web passe par l'API REST. `pvesh` permet de l'appeler directement :

```bash
# Sur pve1 : les nœuds du « cluster » (un seul pour l'instant)
pvesh get /nodes

# L'état détaillé du nœud
pvesh get /nodes/pve1/status

# La même chose en JSON (format utilisé par les scripts et Terraform)
pvesh get /nodes/pve1/status --output-format json-pretty
```

> 💡 Ouvre la doc de l'API dans ton navigateur : https://pve.proxmox.com/pve-docs/api-viewer/ — chaque chemin (`/nodes/{node}/qemu`…) correspond à une page de l'interface. Terraform (chapitre 10) utilisera exactement cette API.

### Étape 3 — Redémarrer tout seul après une coupure de courant

Un serveur du lab doit revenir seul après une coupure. Ça se règle dans le **BIOS du HP** :

1. Redémarre pve1 (`reboot`), appuie sur **F10** au démarrage.
2. Menu **Advanced → Power-On Options** (selon la version : *Boot Options*).
3. **After Power Loss** → **Power On**.
4. **F10** pour enregistrer et quitter.

✅ **Vérification** (quand tu le peux) : débranche la prise du HP, attends 10 s, rebranche. Il doit démarrer sans que tu touches au bouton.

### Étape 4 — Réduire la consommation avec powertop

**powertop** analyse ce qui empêche le processeur et les périphériques de passer en économie d'énergie, et peut appliquer les réglages optimaux.

```bash
# Sur pve1
apt update
apt install -y powertop
```

```bash
# Sur pve1 : mode « rapport » pendant 20 secondes, puis on regarde l'onglet "Tunables"
powertop
```

Dans powertop, utilise **Tab** pour passer d'un onglet à l'autre. L'onglet **Tunables** liste les réglages « Bad » (non optimisés). Quitte avec **q**.

Appliquer tous les réglages optimaux :

```bash
# Sur pve1
powertop --auto-tune
```

Ce réglage est perdu au redémarrage. On crée donc un **service systemd** qui le relance à chaque démarrage (systemd est expliqué en détail au chapitre 03 ; ici, retiens qu'un fichier `.service` décrit un programme que le système lance) :

```bash
# Sur pve1
cat > /etc/systemd/system/powertop.service <<'EOF'
[Unit]
Description=Réglages d'économie d'énergie powertop
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/powertop --auto-tune
RemainAfterExit=true

[Install]
WantedBy=multi-user.target
EOF
```

Ce que veut dire chaque ligne :

| Ligne | Signification |
|---|---|
| `After=multi-user.target` | lancer une fois le système démarré |
| `Type=oneshot` | le programme s'exécute puis se termine (ce n'est pas un service qui tourne en permanence) |
| `RemainAfterExit=true` | considérer le service comme « actif » même après la fin du programme |
| `WantedBy=multi-user.target` | l'activer au démarrage normal du système |

```bash
# Sur pve1 : recharger systemd, activer et lancer le service
systemctl daemon-reload
systemctl enable --now powertop.service
systemctl status powertop.service
```

✅ **Vérification** : `Active: active (exited)` en vert. C'est normal : le programme a fini son travail.

> ⚠️ **Attention** : `--auto-tune` active aussi la mise en veille automatique des périphériques USB. Si un jour un clavier USB branché sur le HP semble « mort », c'est sans doute ça.

### Étape 5 — Ton premier conteneur LXC

On crée un petit conteneur Debian, juste pour comprendre le fonctionnement (on le supprimera à la fin).

```bash
# Sur pve1 : mettre à jour la liste des modèles disponibles
pveam update

# Chercher les modèles Debian
pveam available --section system | grep debian
```

```bash
# Sur pve1 : récupérer le nom exact du modèle Debian 13 amd64 (il change à chaque mise à jour), puis le télécharger
MODELE=$(pveam available --section system | awk '/debian-13-standard.*amd64/ {print $2}' | tail -1)
echo "$MODELE"
pveam download local "$MODELE"
```

```bash
# Sur pve1 : créer le conteneur 200
pct create 200 "local:vztmpl/$MODELE" \
  --hostname test-lxc \
  --memory 512 \
  --cores 1 \
  --rootfs local-lvm:4 \
  --net0 name=eth0,bridge=vmbr0,ip=dhcp \
  --unprivileged 1 \
  --ssh-public-keys /root/.ssh/authorized_keys
```

| Option | Signification |
|---|---|
| `200` | l'**ID** du conteneur (unique sur le nœud / le cluster) |
| `--rootfs local-lvm:4` | un disque racine de 4 Go sur `local-lvm` |
| `--net0 ...bridge=vmbr0,ip=dhcp` | une carte réseau branchée sur le pont, IP donnée par la Freebox |
| `--unprivileged 1` | conteneur **non privilégié** : le root du conteneur n'est pas le root de l'hôte (bien plus sûr) |
| `--ssh-public-keys` | autoriser les mêmes clés SSH que celles de root sur pve1 (dont la tienne) |

```bash
# Sur pve1 : démarrer et regarder
pct start 200
pct list
pct exec 200 -- ip -br addr     # exécuter une commande DANS le conteneur
```

✅ **Vérification** : le conteneur a une IP entre `192.168.1.100` et `.199` (la plage DHCP de la Freebox).

Observe à quel point c'est léger :

```bash
# Sur pve1 : la mémoire utilisée par le conteneur
pct exec 200 -- free -h
# Et le noyau : c'est celui de l'hôte !
pct exec 200 -- uname -r
uname -r
```

✅ Les deux `uname -r` affichent **le même noyau** : c'est la différence fondamentale avec une VM.

Entre dans le conteneur :

```bash
# Sur pve1
pct enter 200
# tu es maintenant root DANS le conteneur
ps aux        # très peu de processus : il ne tourne presque rien
exit
```

### Étape 6 — Snapshot et nettoyage

```bash
# Sur pve1 : un snapshot, une bêtise, un retour en arrière
pct snapshot 200 avant-betise
pct exec 200 -- rm -rf /usr/bin/apt
pct exec 200 -- apt --version        # erreur : apt a disparu
pct rollback 200 avant-betise
pct start 200
pct exec 200 -- apt --version        # apt est revenu
```

```bash
# Sur pve1 : supprimer le conteneur de test
pct stop 200
pct destroy 200
```

---

## 💥 On casse : le câble réseau

1. Ouvre l'interface web (https://192.168.1.10:8006) et, dans un terminal, lance `ping 192.168.1.10` sur le Mac.
2. **Débranche le câble Ethernet** du HP pendant 30 secondes, puis rebranche-le.

**Ce que tu vas observer** : le ping échoue (`Request timeout`), l'interface web affiche une erreur de connexion. Au rebranchement, tout revient seul en quelques secondes.

**Diagnostic** (sur l'écran du HP, ou après coup en SSH) :

```bash
# Sur pve1 : les messages du noyau sur la carte réseau
journalctl -k --since "10 min ago" | grep -iE "nic0|link"
```

Tu verras des lignes `Link is Down` puis `Link is Up`. Le noyau détecte la perte de « lien » (le signal électrique), le pont `vmbr0` perd son port, puis tout reprend. Aucune configuration n'est perdue, parce que l'IP est **statique** dans `/etc/network/interfaces`.

> 💡 C'est la première brique du diagnostic réseau : **couche physique d'abord** (le lien est-il là ?), puis IP, puis le reste. On approfondit au chapitre 04.

---

## ❓ Questions de compréhension

1. Quelle est la différence fondamentale entre une VM et un conteneur LXC ?
2. Pourquoi `nic0` n'a-t-elle pas d'adresse IP ?
3. Tu veux stocker une ISO d'Ubuntu : `local` ou `local-lvm` ?
4. Que se passerait-il si le service powertop n'avait pas `RemainAfterExit=true` ?

<details>
<summary>Réponses</summary>

1. Une VM a **son propre noyau** (KVM émule une machine complète) ; un conteneur LXC **partage le noyau de l'hôte** et n'isole que les processus, le réseau et les fichiers. D'où la légèreté du conteneur… et son isolation plus faible.
2. Parce qu'elle est un simple « port » du pont `vmbr0`. C'est le pont qui porte l'IP du nœud ; la carte physique ne fait que transporter les trames.
3. `local` : c'est un stockage de type dossier, fait pour les fichiers (ISO, modèles, sauvegardes). `local-lvm` ne contient que des disques de VM/conteneurs.
4. systemd considérerait le service comme « arrêté » dès la fin de `powertop --auto-tune`. Ça marcherait quand même, mais `systemctl status` afficherait `inactive (dead)`, ce qui est trompeur pour la surveillance.

</details>

## 📝 Journal

Dans `docs/journal/` (tu peux le créer dès maintenant dans un dossier local, il ira dans Git au chapitre 05) : ce qu'est Proxmox sous le capot, VM vs LXC, ce que tu as vu en débranchant le câble.

## 📚 Doc officielle

- Proxmox VE — *Administration Guide* : https://pve.proxmox.com/pve-docs/pve-admin-guide.html (chapitres *Network Configuration*, *Proxmox VE Storage*, *Proxmox Container Toolkit*)
- API Viewer : https://pve.proxmox.com/pve-docs/api-viewer/
- `man qm`, `man pct`, `man pvesh`
- powertop : `man powertop`
