# 03 — Linux pour le DevOps

> **Machines** : devbox · **Durée** : 8–10 h (en plusieurs sessions) · **Prérequis** : 02 · **Faisable sans le Geekom** ✅

## 🎯 Objectif

Savoir **descendre sous les abstractions**. Un pod Kubernetes qui plante, un conteneur qui ne démarre pas, un disque plein : à la fin, c'est toujours un processus Linux, un fichier, un service. Ce chapitre te donne les réflexes et les commandes du diagnostic Linux, et te montre qu'un conteneur n'est **qu'un processus Linux isolé**.

Plan :
1. Les processus et les signaux
2. systemd et les journaux
3. Fichiers, permissions et disques
4. Utilisateurs, sudo et SSH
5. Les conteneurs, vus du noyau : namespaces et cgroups
6. Bash pour automatiser

---

## Partie 1 — Les processus et les signaux

### 🧠 Les notions

Un **processus** est un programme en cours d'exécution. Chacun a :
- un **PID** (identifiant numérique) et un **PPID** (le PID de son parent) ;
- un **utilisateur** propriétaire ;
- un **état** : `R` (en cours), `S` (endormi, attend quelque chose), `D` (attend le disque, ininterruptible), `Z` (zombie : terminé, mais son parent n'a pas encore lu son code de retour).

Tous les processus descendent du **PID 1** (sur Ubuntu : `systemd`).

Un **signal** est un message envoyé à un processus :

| Signal | Numéro | Effet | Le processus peut-il l'ignorer ? |
|---|---|---|---|
| `SIGTERM` | 15 | « Termine-toi proprement » (ferme tes fichiers, finis tes requêtes) | oui (il peut l'intercepter) |
| `SIGKILL` | 9 | Le noyau tue le processus immédiatement | **non** |
| `SIGINT` | 2 | Ce qu'envoie **Ctrl+C** | oui |
| `SIGHUP` | 1 | « Ton terminal a disparu » ; souvent détourné pour « recharge ta configuration » | oui |

> 🏢 **Dans l'entreprise (et partout avec Kubernetes)** : quand Kubernetes arrête un pod, il envoie `SIGTERM`, attend 30 secondes (le *grace period*), puis envoie `SIGKILL`. Une appli qui ne gère pas `SIGTERM` perd ses requêtes en cours à chaque déploiement.

### 🛠️ Pas à pas

```bash
# Sur la devbox : tous les processus, avec leur parent
ps -ef --forest | head -40
```

`--forest` dessine l'arbre des parents : tu vois `systemd` (PID 1) en haut, puis `sshd`, puis ta session, puis ton shell.

```bash
# Sur la devbox : vue dynamique (q pour quitter)
htop
```

Dans htop : **F5** pour l'arbre, **F6** pour trier (par CPU, mémoire), **F9** pour envoyer un signal.

Expérimenter avec les signaux :

```bash
# Sur la devbox : un processus qui dort 10 minutes, en arrière-plan (&)
sleep 600 &
echo $!          # $! = PID du dernier processus lancé en arrière-plan
```

```bash
# Sur la devbox : lui envoyer SIGTERM (remplace 12345 par le PID affiché)
kill 12345       # kill envoie SIGTERM par défaut
jobs             # le sleep a disparu : "Terminated"
```

Un programme qui intercepte `SIGTERM` (comme une appli bien écrite) :

```bash
# Sur la devbox
cat > /tmp/gracieux.sh <<'EOF'
#!/usr/bin/env bash
trap 'echo "SIGTERM reçu, je termine proprement..."; sleep 2; echo "fini"; exit 0' TERM
echo "Je tourne (PID $$)"
while true; do sleep 1; done
EOF
chmod +x /tmp/gracieux.sh
/tmp/gracieux.sh &
```

```bash
# Sur la devbox : SIGTERM → il termine proprement
kill %1          # %1 = le premier job de ce shell
```

Relance-le, puis essaie `kill -9 %1` : il est tué **sans** afficher son message. C'est exactement ce que subit une appli quand Kubernetes perd patience.

---

## Partie 2 — systemd et les journaux

### 🧠 Les notions

**systemd** est le PID 1 : il démarre et surveille tous les services. Il raisonne en **unités** :

| Type d'unité | Extension | Rôle |
|---|---|---|
| service | `.service` | un programme (serveur SSH, Docker…) |
| timer | `.timer` | déclencher un service à heure fixe (remplace cron) |
| target | `.target` | un groupe d'unités (« démarrage normal », « réseau prêt ») |
| socket, mount, path… | | moins courants |

Les fichiers d'unités livrés par les paquets sont dans `/usr/lib/systemd/system/` ; **les tiens** vont dans `/etc/systemd/system/` (ils sont prioritaires).

**journald** collecte les journaux de tous les services ; on les lit avec `journalctl`.

### 🛠️ Pas à pas

```bash
# Sur la devbox : l'état d'un service
systemctl status ssh
```

Lis chaque ligne : `Loaded` (fichier d'unité, activé au démarrage ou non), `Active` (état et depuis quand), `Main PID`, puis les dernières lignes de journal.

```bash
# Sur la devbox : les commandes à connaître
systemctl list-units --type=service --state=running   # services qui tournent
systemctl list-unit-files --state=enabled              # services activés au démarrage
systemctl cat ssh                                       # afficher le fichier d'unité
systemctl --failed                                      # services en échec
```

Lire les journaux :

```bash
# Sur la devbox
journalctl -u ssh                  # journaux d'un service
journalctl -u ssh -f               # en continu (Ctrl+C pour arrêter)
journalctl -u ssh --since "1 hour ago"
journalctl -p err -b               # erreurs (-p = priorité) depuis le dernier démarrage (-b)
journalctl -k                      # messages du noyau
```

### Écrire son propre service + timer

On écrit un petit « collecteur » qui enregistre la charge de la machine chaque minute.

```bash
# Sur la devbox : le script
sudo tee /usr/local/bin/collecte-charge.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$(date -Is) charge=$(cut -d' ' -f1 /proc/loadavg) memoire_libre_mo=$(free -m | awk '/Mem:/ {print $7}')" >> /var/log/collecte-charge.log
EOF
sudo chmod +x /usr/local/bin/collecte-charge.sh
```

```bash
# Sur la devbox : l'unité service (ce qu'il faut lancer)
sudo tee /etc/systemd/system/collecte-charge.service >/dev/null <<'EOF'
[Unit]
Description=Enregistre la charge de la machine

[Service]
Type=oneshot
ExecStart=/usr/local/bin/collecte-charge.sh
EOF
```

```bash
# Sur la devbox : l'unité timer (quand le lancer)
sudo tee /etc/systemd/system/collecte-charge.timer >/dev/null <<'EOF'
[Unit]
Description=Lance collecte-charge chaque minute

[Timer]
OnCalendar=*-*-* *:*:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
```

| Ligne | Rôle |
|---|---|
| `OnCalendar=*-*-* *:*:00` | tous les jours, toutes les heures, à la seconde 00 de chaque minute |
| `Persistent=true` | si la machine était éteinte à l'heure prévue, rattraper au démarrage |
| `WantedBy=timers.target` | activer le timer au démarrage |

```bash
# Sur la devbox
sudo systemctl daemon-reload                # relire les fichiers d'unités
sudo systemctl enable --now collecte-charge.timer
systemctl list-timers | grep collecte
```

✅ Au bout de 2 minutes : `cat /var/log/collecte-charge.log` affiche deux lignes.

> 💡 **Pourquoi un timer plutôt que cron ?** Les journaux vont dans journald (`journalctl -u collecte-charge`), on voit la prochaine exécution (`list-timers`), on peut gérer les dépendances et le rattrapage. C'est la méthode moderne.

---

## Partie 3 — Fichiers, permissions et disques

### 🧠 Les notions

**Permissions** : chaque fichier a un propriétaire, un groupe, et trois jeux de droits :

```
-rwxr-x---  1  sonny  devops  1234  fichier.sh
 │└┬┘└┬┘└┬┘
 │ │  │  └── autres : rien
 │ │  └───── groupe devops : lecture + exécution
 │ └──────── propriétaire sonny : lecture + écriture + exécution
 └────────── type : - fichier, d dossier, l lien
```

En notation octale : `r=4, w=2, x=1` → `rwxr-x---` = `750`.

**Inode** : la « fiche » d'un fichier (propriétaire, droits, emplacement des données). Le **nom** du fichier n'est qu'une entrée de dossier pointant vers l'inode. Conséquence importante : si un programme a un fichier **ouvert** et qu'on supprime son nom, les données restent sur le disque tant que le programme ne l'a pas fermé.

### 🛠️ Pas à pas

```bash
# Sur la devbox
ls -l /etc/passwd /etc/shadow
```

`/etc/passwd` est lisible par tous (`-rw-r--r--`), `/etc/shadow` (les empreintes de mots de passe) seulement par root et le groupe `shadow`.

```bash
# Sur la devbox : changer les droits et le propriétaire
touch /tmp/test && chmod 640 /tmp/test && ls -l /tmp/test
sudo chown root:sudo /tmp/test && ls -l /tmp/test
```

Espace disque — les trois commandes du diagnostic :

```bash
# Sur la devbox
df -h                       # espace par système de fichiers
df -i                       # inodes : un disque peut être "plein" d'inodes avec de l'espace libre
sudo du -xh / --max-depth=1 2>/dev/null | sort -h | tail   # quels dossiers prennent de la place
```

Le piège du fichier supprimé mais encore ouvert (très fréquent avec les journaux) :

```bash
# Sur la devbox : créer un gros fichier et le garder ouvert
dd if=/dev/zero of=/tmp/gros bs=1M count=2000
tail -f /tmp/gros > /dev/null &
rm /tmp/gros
df -h /                     # l'espace n'est PAS libéré
sudo lsof +L1               # liste les fichiers supprimés mais encore ouverts
kill %1                     # on ferme le programme...
df -h /                     # ...et l'espace revient
```

---

## Partie 4 — Utilisateurs, sudo et SSH

### 🧠 Les notions

- **sudo** : exécuter une commande avec les droits d'un autre utilisateur (root par défaut), selon les règles de `/etc/sudoers` et `/etc/sudoers.d/`.
- **SSH** : connexion chiffrée. Côté serveur, le démon `sshd` est configuré par `/etc/ssh/sshd_config` et `/etc/ssh/sshd_config.d/*.conf`.
- **Authentification par clé** : ta clé **privée** reste sur le Mac ; la clé **publique** est dans `~/.ssh/authorized_keys` sur le serveur. Le serveur te lance un défi que seule la clé privée peut résoudre.

### 🛠️ Pas à pas : durcir SSH

Objectif : interdire les mots de passe et la connexion directe en root.

> ⚠️ **Règle d'or** : garde **une session SSH ouverte** pendant que tu modifies la configuration SSH, et teste depuis une **deuxième** session avant de fermer la première. Sinon, une erreur peut te bloquer dehors (et il faudra passer par la console Proxmox).

```bash
# Sur la devbox
sudo tee /etc/ssh/sshd_config.d/10-durcissement.conf >/dev/null <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
MaxAuthTries 3
EOF
```

```bash
# Sur la devbox : vérifier la syntaxe AVANT de recharger
sudo sshd -t && echo "configuration OK"
sudo systemctl reload ssh
```

```bash
# Sur le Mac, dans un NOUVEAU terminal (garde l'autre ouvert)
ssh devbox 'echo connexion OK'
ssh -o PubkeyAuthentication=no devbox    # doit être refusé : "Permission denied (publickey)"
```

✅ La connexion par clé marche, la connexion par mot de passe est refusée.

```bash
# Sur la devbox : la configuration réellement appliquée
sudo sshd -T | grep -E "passwordauthentication|permitrootlogin|maxauthtries"
```

---

## Partie 5 — Les conteneurs, vus du noyau

### 🧠 Les notions

Un conteneur n'existe pas en tant que tel dans le noyau Linux. C'est un **processus normal** auquel on applique deux mécanismes :

**1. Les namespaces : ce que le processus peut VOIR**

| Namespace | Isole |
|---|---|
| `pid` | les processus (le conteneur a son propre PID 1) |
| `net` | les interfaces réseau, IP, ports, routes |
| `mnt` | les points de montage (son propre `/`) |
| `uts` | le nom de machine |
| `ipc` | la communication inter-processus |
| `user` | les utilisateurs (root dans le conteneur ≠ root sur l'hôte) |
| `cgroup` | sa vue des cgroups |

**2. Les cgroups : ce que le processus peut CONSOMMER**

Les *control groups* limitent et mesurent CPU, mémoire, entrées/sorties, nombre de processus. Quand un conteneur dépasse sa limite mémoire, c'est le noyau qui le tue (**OOM kill**).

```
       Docker / containerd / Kubernetes
                    │  demandent au noyau :
        ┌───────────┴────────────┐
   namespaces                cgroups
  (ce qu'il voit)       (ce qu'il consomme)
        └───────────┬────────────┘
             un processus Linux
```

> 🏢 Les `requests` et `limits` de Kubernetes (que l'entreprise règle dans ses values Helm) se traduisent **directement** en réglages de cgroups sur le nœud.

### 🛠️ Pas à pas : un « conteneur » à la main

```bash
# Sur la devbox : un shell dans de nouveaux namespaces pid, mnt, uts et net
sudo unshare --pid --fork --mount-proc --uts --net bash
```

| Option | Rôle |
|---|---|
| `--pid --fork` | nouveau namespace de processus (le shell devient PID 1) |
| `--mount-proc` | remonter `/proc` pour que `ps` ne voie que ce namespace |
| `--uts` | pouvoir changer le nom de machine sans toucher à l'hôte |
| `--net` | nouveau namespace réseau, vide |

```bash
# DANS le nouveau shell
ps aux             # seulement 2 processus : bash (PID 1) et ps
hostname conteneur && hostname
ip addr            # seulement "lo", éteinte : aucun réseau
exit
```

```bash
# Sur la devbox : le nom de machine de l'hôte n'a pas changé
hostname
```

Limiter la mémoire avec un cgroup (via systemd, qui gère les cgroups) :

```bash
# Sur la devbox : lancer un processus limité à 100 Mo de RAM
sudo systemd-run --scope -p MemoryMax=100M -p MemorySwapMax=0 \
  python3 -c "x = bytearray(300 * 1024 * 1024); print('alloué')"
```

✅ Le processus est **tué** (`Killed`) avant d'afficher « alloué » : il a demandé 300 Mo, le cgroup en autorise 100.

```bash
# Sur la devbox : le noyau a laissé une trace
sudo journalctl -k --since "5 min ago" | grep -i "oom\|memory"
```

C'est exactement l'événement qu'on verra plus tard sous le nom `OOMKilled` dans Kubernetes.

---

## Partie 6 — Bash pour automatiser

### 🧠 Les notions

Un script Bash robuste commence presque toujours par :

```bash
#!/usr/bin/env bash
set -euo pipefail
```

| Option | Effet |
|---|---|
| `-e` | arrêter le script dès qu'une commande échoue |
| `-u` | erreur si on utilise une variable non définie (évite `rm -rf "$DOSSIER/"*` avec `DOSSIER` vide !) |
| `-o pipefail` | dans `a | b`, le pipeline échoue si `a` échoue (sinon seul le code de `b` compte) |

**Codes de retour** : `0` = succès, tout le reste = échec. `$?` contient le code de la dernière commande.

### 🛠️ Pas à pas : `check-lab.sh`

Un script qui vérifie l'état du lab, réutilisable plus tard dans une CI ou un monitoring.

```bash
# Sur la devbox
sudo apt install -y shellcheck
mkdir -p ~/scripts && cat > ~/scripts/check-lab.sh <<'EOF'
#!/usr/bin/env bash
# Vérifie que les éléments de base du lab répondent.
set -euo pipefail

ECHECS=0

verifier() {
  local description="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf '  ✅ %s\n' "$description"
  else
    printf '  ❌ %s\n' "$description"
    ECHECS=$((ECHECS + 1))
  fi
}

echo "Vérification du lab :"
verifier "pve1 répond au ping"         ping -c1 -W2 192.168.1.10
verifier "interface web pve1 (8006)"  curl -sk --max-time 5 https://192.168.1.10:8006
verifier "DNS fonctionne"             getent hosts github.com
verifier "disque / sous 80 %"         test "$(df --output=pcent / | tail -1 | tr -dc '0-9')" -lt 80

if [ "$ECHECS" -gt 0 ]; then
  echo "$ECHECS vérification(s) en échec"
  exit 1
fi
echo "Tout est OK"
EOF
chmod +x ~/scripts/check-lab.sh
```

```bash
# Sur la devbox
shellcheck ~/scripts/check-lab.sh && ~/scripts/check-lab.sh
echo "code de retour : $?"
```

Ce que montre ce script :
- une **fonction** (`verifier`) avec des paramètres (`$1`, puis `"$@"` pour le reste) ;
- `"$@"` exécute la commande passée en argument, en préservant les espaces ;
- un **compteur** et un **code de retour** qui permet à un autre programme de savoir si tout va bien.

> 💡 **shellcheck** détecte les erreurs classiques de Bash (guillemets oubliés, variables non protégées). Il sera dans la CI au chapitre 05.

---

## 💥 On casse : cinq pannes à diagnostiquer

Demande-moi d'en préparer une au hasard sur la devbox (sans te dire laquelle), ou provoque-les toi-même dans l'ordre. Pour chacune : le **symptôme**, la **démarche**, la **solution**.

<details>
<summary>1. « Le disque est plein mais je ne trouve rien »</summary>

- Symptôme : `df -h` à 100 %, `du` ne trouve pas de gros fichier.
- Démarche : `sudo lsof +L1` → un fichier supprimé encore ouvert par un processus.
- Solution : redémarrer (ou tuer) le processus qui le tient ouvert ; pour un journal, configurer sa rotation.

</details>

<details>
<summary>2. « Un service redémarre en boucle »</summary>

- Symptôme : `systemctl status x` affiche `activating (auto-restart)`.
- Démarche : `journalctl -u x -n 50` → lire la **première** erreur, pas la dernière.
- Solution : corriger la cause (fichier de config manquant, port déjà pris : `ss -tlpn`).

</details>

<details>
<summary>3. « Je ne peux plus me connecter en SSH »</summary>

- Démarche : console Proxmox (xterm.js) → `sudo sshd -t` (erreur de syntaxe ?), `journalctl -u ssh`, droits de `~/.ssh` (doit être `700`, `authorized_keys` en `600`).
- Solution : corriger, `sudo systemctl reload ssh`.

</details>

<details>
<summary>4. « Un programme est tué sans message »</summary>

- Démarche : `journalctl -k | grep -i oom` → le noyau l'a tué par manque de mémoire.
- Solution : plus de mémoire, une limite plus haute, ou corriger la fuite mémoire.

</details>

<details>
<summary>5. « Permission denied sur un script »</summary>

- Démarche : `ls -l` → pas de droit `x`, ou mauvais propriétaire ; `namei -l /chemin/complet` montre les droits de chaque dossier du chemin.
- Solution : `chmod +x`, ou corriger le propriétaire.

</details>

---

## ❓ Questions de compréhension

1. Pourquoi Kubernetes envoie-t-il `SIGTERM` puis `SIGKILL`, et pas directement `SIGKILL` ?
2. Que fait exactement `set -u`, et quel accident évite-t-il ?
3. Quelle est la différence entre un namespace et un cgroup ?
4. Pourquoi un timer systemd plutôt qu'une ligne cron ?
5. Pourquoi faut-il tester la config SSH depuis une deuxième session ?

<details>
<summary>Réponses</summary>

1. Pour laisser l'appli finir ses requêtes, fermer ses connexions et sauvegarder son état. `SIGKILL` ne peut pas être intercepté : c'est le dernier recours si l'appli ne s'arrête pas d'elle-même.
2. Il fait échouer le script si une variable non définie est utilisée. Exemple : `rm -rf "$DOSSIER/"*` avec `DOSSIER` vide deviendrait `rm -rf /*`.
3. Un namespace limite ce qu'un processus **voit** (processus, réseau, fichiers) ; un cgroup limite ce qu'il **consomme** (CPU, mémoire).
4. Journaux centralisés dans journald, prochaine exécution visible, rattrapage si la machine était éteinte, dépendances entre unités.
5. Si la nouvelle configuration est cassée, la session déjà ouverte reste active et permet de corriger. Sans elle, il faudrait passer par la console.

</details>

## 📝 Journal

Ce qu'est un conteneur vu du noyau (avec tes mots), les commandes de diagnostic que tu retiens, le piège du fichier supprimé encore ouvert.

## 📚 Doc officielle

- `man systemd.service`, `man systemd.timer`, `man journalctl`
- `man 7 namespaces`, `man 7 cgroups`, `man unshare`
- `man sshd_config`
- *The Linux Command Line* (William Shotts, gratuit) : https://linuxcommand.org/tlcl.php
- Bash : https://www.gnu.org/software/bash/manual/ et https://www.shellcheck.net
