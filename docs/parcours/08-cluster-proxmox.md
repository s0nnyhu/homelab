# 08 — Le Geekom et le cluster Proxmox

> **Machines** : pve1, pve2 · **Durée** : 4–5 h · **Prérequis** : 01, 02 · **Geekom nécessaire**

## 🎯 Objectif

Installer Proxmox sur le Geekom (**pve2**), réunir les deux machines en **un cluster** (une seule interface, des VM qui passent d'une machine à l'autre), mettre en place les sauvegardes automatiques, et comprendre le **quorum**, une notion clé des systèmes distribués qu'on retrouvera avec etcd et Kubernetes.

---

## 🧠 Les notions

### Ce qu'apporte un cluster Proxmox

| Sans cluster | Avec cluster |
|---|---|
| deux interfaces web séparées | une seule interface pour les deux nœuds |
| des ID de VM qui peuvent se chevaucher | des ID uniques sur tout le cluster |
| déplacer une VM = sauvegarder puis restaurer | **migration** en un clic (même à chaud) |
| configuration dupliquée | configuration partagée (stockages, sauvegardes, utilisateurs, pare-feu) |

### Comment les nœuds se coordonnent

- **Corosync** : un protocole de communication entre les nœuds ; chacun sait en permanence qui est vivant.
- **pmxcfs** : le système de fichiers de cluster de Proxmox, monté sur `/etc/pve`. Tout ce qui y est écrit est répliqué **instantanément** sur tous les nœuds (configurations des VM, stockages, utilisateurs…).

### Le quorum : la règle de la majorité

Imagine que le câble réseau entre les deux nœuds soit coupé. Chaque nœud croit que l'autre est mort. Si **les deux** continuaient à modifier la configuration (ou à démarrer la même VM), on aurait deux versions contradictoires : c'est le **split-brain**, la pire situation d'un système distribué.

La parade : une décision n'est valide que si **une majorité** de nœuds (plus de la moitié des votes) est d'accord. C'est le **quorum**.

| Nœuds (votes) | Majorité nécessaire | Pannes tolérées |
|---|---|---|
| 1 | 1 | 0 |
| **2** | **2** | **0** |
| 3 | 2 | 1 |
| 5 | 3 | 2 |

Avec **2 nœuds**, la majorité est 2 : si **un seul** tombe, l'autre n'a plus le quorum. Il passe alors en **lecture seule** : les VM déjà lancées continuent de tourner, mais on ne peut plus démarrer de VM ni modifier la configuration. C'est pour ça qu'on dit qu'un cluster de 2 nœuds ne tolère **aucune** panne.

> 💡 C'est la même raison pour laquelle etcd (la base de Kubernetes) tourne toujours avec un nombre **impair** de membres : 3 ou 5. Avec 4 membres, on tolère autant de pannes qu'avec 3 (une seule), pour plus de coût.

### Les solutions pour 2 nœuds

1. **Un QDevice** : un troisième « votant » très léger (un service `corosync-qnetd`) sur une autre machine (Raspberry Pi, NAS, ou n'importe quel Linux qui tourne en permanence). Il ne fait tourner aucune VM, il vote seulement. Le cluster a alors 3 votes : il tolère la perte d'un nœud.
2. **Procédure manuelle** : quand un nœud est en panne **pour de bon**, on dit au survivant d'accepter un seul vote : `pvecm expected 1`. À faire **uniquement** quand on est sûr que l'autre est vraiment arrêté.

### Migration

- **Migration à chaud** (*online*) : la VM continue de tourner pendant que sa mémoire (et, avec un stockage local, son disque) est copiée vers l'autre nœud. Quelques millisecondes d'interruption à la fin.
- Avec un **stockage local** (notre cas : `local-lvm` sur chaque machine), le disque entier doit être copié : ça prend plus de temps qu'avec un stockage partagé (NAS, Ceph).
- Le **type de CPU** de la VM doit être supporté par les deux nœuds (d'où `x86-64-v3`, chapitre 02).

---

## 🛠️ Pas à pas

### Étape 1 — Installer Proxmox sur le Geekom

Avec la même clé USB qu'au départ :

1. **BIOS** du Geekom (touche **Suppr** ou **F2** au démarrage) :
   - *Advanced → CPU Configuration* → **Intel (VMX) Virtualization Technology** : *Enabled* ;
   - *Chipset → System Agent (SA) Configuration* → **VT-d** : *Enabled* ;
   - *Power* (ou *Chipset → PCH*) → **Restore on AC Power Loss** : *Power On* ;
   - enregistrer (**F4** ou *Save & Exit*).
2. Démarrer sur la clé (**F7**), **Install Proxmox VE (Graphical)** :
   - disque : le NVMe de 2 To, **ext4** ;
   - nom : **`pve2.home.lan`** ;
   - réseau : IP **`192.168.1.11/24`**, passerelle et DNS **`192.168.1.254`** ;
   - cocher **Pin network interface names** ;
   - câble Ethernet branché.
3. Retirer la clé au redémarrage.

> ⚠️ **Ne crée aucune VM ni aucun conteneur sur pve2** avant qu'il ait rejoint le cluster : un nœud qui rejoint doit être **vide** (sinon conflits d'ID et de configuration).

### Étape 2 — Configurer pve2 comme pve1

Dans l'interface de pve2 (https://192.168.1.11:8006) : **Updates → Repositories** → désactiver `pve-enterprise` et `ceph … enterprise` → **Add → No-Subscription** → **Updates → Refresh → Upgrade**.

Depuis le Mac, la clé SSH et le raccourci :

```bash
# Sur le Mac
ssh-copy-id -i ~/.ssh/homelab_ed25519.pub root@192.168.1.11
cat >> ~/.ssh/config <<'EOF'

Host pve2
    HostName 192.168.1.11
    User root
    IdentityFile ~/.ssh/homelab_ed25519
    IdentitiesOnly yes
EOF
ssh pve2 'hostname; grep -c vmx /proc/cpuinfo; dmesg | grep -i -m2 -e DMAR -e IOMMU'
```

✅ `pve2`, un nombre > 0 (VT-x actif), et des lignes `DMAR` (VT-d actif).

Applique aussi le service **powertop** du chapitre 01 sur pve2.

### Étape 3 — Créer le cluster sur pve1

```bash
# Sur pve1
pvecm create lab
pvecm status
```

✅ `Quorate: Yes`, 1 nœud, 1 vote. (Tu peux aussi le faire dans l'interface : *Datacenter → Cluster → Create Cluster*.)

### Étape 4 — Faire rejoindre pve2

```bash
# Sur pve2 : rejoindre le cluster en donnant l'adresse de pve1
pvecm add 192.168.1.10
```

La commande demande le **mot de passe root de pve1** (une seule fois, pour échanger les clés), puis l'empreinte de son certificat : réponds `yes`.

> 💡 Par l'interface : sur pve1, *Datacenter → Cluster → Join Information → Copy Information* ; sur pve2, *Datacenter → Cluster → Join Cluster*, colle, mot de passe de pve1.

```bash
# Sur pve1
pvecm status
pvecm nodes
```

✅ `Nodes: 2`, `Expected votes: 2`, `Quorate: Yes`. Recharge l'interface de pve1 : **pve1 et pve2** apparaissent sous *Datacenter*.

> ⚠️ L'interface de pve2 a changé de certificat en rejoignant le cluster : ton navigateur affichera un nouvel avertissement, c'est normal.

### Étape 5 — Le template sur pve2

Le template 9000 est sur le stockage **local** de pve1 : pve2 ne peut pas le cloner directement. Deux possibilités :
- refaire les étapes 3 à 8 du chapitre 02 sur pve2 avec l'ID **9001** (bon exercice : c'est ce que Packer automatisera au chapitre 09) ;
- ou cloner 9000 **vers** pve2 : `qm clone 9000 9001 --name tpl-ubuntu-2404 --full --target pve2` puis `qm template 9001` (sur pve2).

### Étape 6 — Migrer la devbox, aller et retour

```bash
# Sur pve1 : migration à chaud de la devbox vers pve2, disque local compris
time qm migrate 120 pve2 --online --with-local-disks
```

| Option | Rôle |
|---|---|
| `--online` | sans arrêter la VM |
| `--with-local-disks` | copier aussi le disque (stockage non partagé) |

Pendant la migration, garde un `ping 192.168.1.20` ouvert sur le Mac et une session `ssh devbox` : au plus une ou deux réponses perdues à la toute fin.

```bash
# Sur pve2 : la ramener
qm migrate 120 pve1 --online --with-local-disks
```

✅ Note les durées dans ton journal.

### Étape 7 — Sauvegardes automatiques

Le Geekom a 2 To : on y crée un espace de sauvegarde, **partagé en réseau** avec **NFS**, pour que les sauvegardes des VM de pve1 ne soient plus sur le même disque qu'elles.

> 💡 **NFS** (*Network File System*) permet à une machine de monter un dossier d'une autre machine comme s'il était local. Proxmox sait utiliser un partage NFS comme stockage, accessible depuis tous les nœuds.

```bash
# Sur pve2 : le serveur NFS et le dossier partagé
apt install -y nfs-kernel-server
mkdir -p /srv/sauvegardes
echo "/srv/sauvegardes 192.168.1.10(rw,sync,no_subtree_check,no_root_squash) 192.168.1.11(rw,sync,no_subtree_check,no_root_squash)" >> /etc/exports
exportfs -ra
exportfs -v
```

| Option d'export | Rôle |
|---|---|
| `192.168.1.10(...)` | seules ces machines peuvent monter le partage |
| `rw` | lecture et écriture |
| `sync` | les écritures sont confirmées une fois réellement sur disque (plus lent, plus sûr) |
| `no_root_squash` | root sur pve1 reste root sur le partage (nécessaire pour que Proxmox écrive ses sauvegardes) |

```bash
# Sur pve1 (la configuration du cluster est partagée : une seule fois suffit)
pvesm add nfs sauvegardes --server 192.168.1.11 --export /srv/sauvegardes --content backup
pvesm status
```

✅ Le stockage `sauvegardes` apparaît, **actif sur les deux nœuds**.

Puis, dans l'interface : *Datacenter → Backup → Add* :
- *Storage* : **sauvegardes** ; *Schedule* : `02:00` ; *Selection mode* : **All** (toutes les VM) ;
- *Mode* : **Snapshot** ; *Compression* : **ZSTD** ;
- onglet *Retention* : **Keep Daily 7, Keep Weekly 4**.

Lance la tâche une fois à la main (**Run now**) et vérifie le résultat dans *Datacenter → pve2 → sauvegardes → Backups*.

> ⚠️ Les sauvegardes des VM **de pve2** sont maintenant sur pve2 lui-même : la mort du NVMe du Geekom emporterait ces VM **et** leurs sauvegardes. On complétera avec une copie hors des machines au chapitre 21.

> 💡 On reviendra sur la règle **3-2-1** au chapitre 21 : 3 copies, sur 2 supports, dont 1 hors site.

### Étape 8 — Notifications

*Datacenter → Notifications* : Proxmox peut envoyer des alertes (sauvegarde échouée, disque…) par mail, Gotify ou **webhook**. On branchera **ntfy** (notifications sur le téléphone, gratuit, auto-hébergé) au chapitre 22. Pour l'instant, vérifie que la cible par défaut `mail-to-root` existe.

---

## 💥 On casse : la perte d'un nœud

### Panne 1 — pve2 s'éteint brutalement

1. Sur pve2, débranche la prise (ou `echo o > /proc/sysrq-trigger` pour un arrêt brutal).
2. Sur pve1 :

```bash
pvecm status          # Quorate: No — "Activity blocked"
qm start 999          # même une VM existante refusera de démarrer : "cluster not ready - no quorum?"
touch /etc/pve/test   # "Permission denied" : /etc/pve est en lecture seule
qm list               # mais les VM déjà démarrées tournent toujours (la devbox répond en SSH)
```

**Diagnostic** : sans majorité, pve1 se protège du split-brain en bloquant toute modification.

**Réparation provisoire** (seulement parce que tu **sais** que pve2 est vraiment éteint) :

```bash
# Sur pve1
pvecm expected 1
pvecm status          # Quorate: Yes
```

3. Rallume pve2. Il rejoint le cluster tout seul ; `pvecm status` redevient `Expected votes: 2`.

> ⚠️ **Le danger de `pvecm expected 1`** : si les deux nœuds sont simplement **séparés** (câble coupé) et qu'on fait `expected 1` **des deux côtés**, chacun se croit seul maître : split-brain garanti. On ne l'utilise que quand l'autre nœud est **certainement arrêté**.

### Panne 2 — Le câble réseau de pve2 débranché 2 minutes

Différence avec la panne 1 : pve2 est **vivant mais isolé**. Observe `pvecm status` **des deux côtés** (sur pve2 via son écran) : aucun des deux n'a le quorum, les deux bloquent. Au rebranchement, tout revient sans intervention. C'est le comportement voulu : dans le doute, personne ne décide.

### Écris le runbook

`docs/runbooks/noeud-proxmox-injoignable.md` : symptômes, comment vérifier si l'autre nœud est vraiment éteint, quand utiliser `pvecm expected 1`, comment revenir à la normale.

---

## 🗳️ Décision : QDevice ou pas ?

Rédige `docs/adr/0002-quorum-deux-noeuds.md`. Les options :

| Option | Pour | Contre |
|---|---|---|
| **QDevice** sur un Raspberry Pi ou un autre Linux toujours allumé | le cluster tolère la perte d'un nœud, automatiquement | il faut une 3ᵉ machine (même minuscule) |
| QDevice dans un conteneur **sur pve1** | aucune machine en plus | inutile : si pve1 tombe, le QDevice tombe avec |
| **Procédure manuelle** (`pvecm expected 1`) | rien à installer | intervention humaine à chaque panne ; risque de split-brain si mal utilisée |

Si tu as une 3ᵉ machine qui tourne en permanence, la mise en place est simple :

```bash
# Sur la 3ᵉ machine (Debian/Ubuntu)
apt install corosync-qnetd
# Sur pve1 ET pve2
apt install corosync-qdevice
# Sur pve1
pvecm qdevice setup <IP-de-la-3e-machine>
pvecm status          # Expected votes: 3
```

---

## ❓ Questions de compréhension

1. Pourquoi un cluster de 2 nœuds ne tolère-t-il aucune panne ?
2. Que se passe-t-il pour les VM déjà démarrées quand le quorum est perdu ?
3. Pourquoi un QDevice hébergé sur pve1 ne sert à rien ?
4. Pourquoi faut-il que pve2 soit vide pour rejoindre le cluster ?
5. Pourquoi etcd tourne-t-il avec 3 ou 5 membres, et pas 4 ?

<details>
<summary>Réponses</summary>

1. La majorité de 2 votes est 2 : dès qu'un nœud manque, le survivant n'a qu'un vote sur deux, pas la majorité.
2. Elles **continuent de tourner**. Seules les opérations de gestion (démarrer, modifier, migrer) sont bloquées.
3. Si pve1 tombe, le QDevice tombe avec lui : pve2 se retrouve avec 1 vote sur 3, toujours sans majorité.
4. Sa configuration `/etc/pve` est **remplacée** par celle du cluster ; des VM existantes entreraient en conflit d'ID ou seraient perdues.
5. Avec 4 membres, la majorité est 3 : on ne tolère qu'**une** panne, comme avec 3 membres. Un nombre pair coûte plus sans améliorer la tolérance.

</details>

## 📝 Journal

Le quorum avec tes mots, les durées de migration, ce que tu as observé en éteignant pve2.

## 📚 Doc officielle

- *Cluster Manager* : https://pve.proxmox.com/pve-docs/chapter-pvecm.html
- *Corosync External Vote Support* (QDevice) : https://pve.proxmox.com/pve-docs/chapter-pvecm.html#_corosync_external_vote_support
- *Proxmox Cluster File System* : https://pve.proxmox.com/pve-docs/chapter-pmxcfs.html
- *Backup and Restore* : https://pve.proxmox.com/pve-docs/chapter-vzdump.html
