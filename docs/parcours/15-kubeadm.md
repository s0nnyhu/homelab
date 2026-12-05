# 15 — Kubernetes « à la main » avec kubeadm

> **Machines** : 3 VM jetables · **Durée** : 10–12 h · **Prérequis** : 07, 12 · **Piste** : 🅱 marché (niveau CKA) — comprendre ce que GKE cache

## 🎯 Objectif

Monter un cluster Kubernetes **pièce par pièce**, pour comprendre ce que les services managés (GKE dans l'entreprise) cachent : les certificats, etcd, le démarrage du control plane, le réseau des pods, la mise à jour d'un cluster. Puis le **jeter** : le cluster durable viendra au chapitre 16. C'est aussi le cœur de la certification **CKA**.

---

## 🧠 Les notions

### Ce que fait kubeadm

**kubeadm** est l'outil officiel pour amorcer un cluster. Il ne crée pas les machines et n'installe pas les paquets : il **configure** un nœud pour qu'il devienne control plane ou worker.

```
                kubeadm init (sur le control plane)
                         │
   1. vérifications préalables (swap, ports, modules noyau…)
   2. génère la PKI           → /etc/kubernetes/pki/  (CA, certificats de l'apiserver, d'etcd…)
   3. génère les kubeconfig    → /etc/kubernetes/*.conf (identités de chaque composant et de l'admin)
   4. écrit les manifestes statiques → /etc/kubernetes/manifests/ (etcd, apiserver, scheduler, controller-manager)
   5. le kubelet lance ces pods statiques → le control plane démarre
   6. installe CoreDNS et kube-proxy
   7. affiche la commande « kubeadm join » pour les workers
```

### Les pods statiques : l'œuf et la poule résolus

Comment le control plane peut-il démarrer, si c'est lui qui dit au kubelet quels pods lancer ? Réponse : le **kubelet** surveille un **dossier** (`/etc/kubernetes/manifests/`) et lance **directement** les pods qui y sont décrits, sans demander à l'apiserver. Ce sont les **pods statiques**. Le control plane est ainsi un ensemble de pods statiques sur le nœud de contrôle.

### La PKI du cluster

Chaque composant s'authentifie avec un **certificat** signé par la **CA du cluster** :

```
                       CA du cluster (/etc/kubernetes/pki/ca.crt)
          ┌────────────────┬──────────────┼──────────────┬─────────────────┐
     apiserver      apiserver→kubelet   controller-mgr   scheduler    admin (kubectl)
                                                          
                       CA d'etcd (/etc/kubernetes/pki/etcd/ca.crt)
                  ┌────────────┴────────────┐
             serveur etcd             apiserver→etcd (client)
```

Ces certificats **expirent au bout d'un an** (sauf la CA : 10 ans). Une mise à jour du cluster les renouvelle ; un cluster jamais mis à jour finit par tomber le jour de leur expiration. C'est un incident classique.

### Le CNI : le réseau des pods

Kubernetes impose un modèle réseau (chaque pod a une IP, tous les pods se joignent sans NAT) mais ne l'implémente pas. C'est le rôle d'un plugin **CNI** (*Container Network Interface*) : Flannel, Calico, Cilium… Sans CNI, les nœuds restent `NotReady`.

### Le runtime : containerd

Le kubelet ne lance pas les conteneurs lui-même : il parle à un **runtime** via l'interface **CRI**. On utilise **containerd**. Un point technique crucial : containerd et le kubelet doivent utiliser le **même pilote de cgroups** (`systemd` sur un système avec systemd).

---

## 🛠️ Pas à pas

### Étape 1 — Trois VM avec Terragrunt

Une unité `infra/lab/cka` : `cka-cp1` (pve1, `.41`), `cka-w1` (pve2, `.42`), `cka-w2` (pve2, `.43`), chacune 2 cœurs, 4 Go, 20 Go. Ajoute un groupe `cka` à l'inventaire, applique, puis le rôle `base` d'Ansible.

> 💡 Ici, on prépare les nœuds **à la main**, commande par commande, pour comprendre. À la fin du chapitre, tu transformeras ces commandes en rôle Ansible.

### Étape 2 — Préparer chaque nœud (les 3 VM)

**Désactiver le swap** : le kubelet refuse de démarrer avec du swap actif (par défaut), car il fausse la gestion de la mémoire.

```bash
# Sur cka-cp1, cka-w1 et cka-w2
sudo swapoff -a
sudo sed -i '/\sswap\s/ s/^/#/' /etc/fstab
```

**Modules noyau et réglages réseau** :

```bash
cat <<'EOF' | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
sudo modprobe overlay && sudo modprobe br_netfilter

cat <<'EOF' | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sudo sysctl --system
```

| Réglage | Pourquoi |
|---|---|
| `overlay` | le système de fichiers des couches d'images |
| `br_netfilter` + `bridge-nf-call-iptables` | que le trafic qui traverse un pont Linux passe par les règles de pare-feu (kube-proxy en a besoin) |
| `ip_forward` | que la machine **route** des paquets entre interfaces (pods ↔ réseau) |

**containerd**, avec le pilote de cgroups `systemd` :

```bash
sudo apt update && sudo apt install -y containerd
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sudo systemctl restart containerd && systemctl is-active containerd
```

**kubelet, kubeadm, kubectl** (même dépôt qu'au chapitre 07) :

```bash
K8S_MINOR=v1.33      # volontairement une version en dessous de la dernière : on fera la mise à jour à l'étape 7
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list
sudo apt update && sudo apt install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl      # empêcher une mise à jour accidentelle par apt upgrade
```

> 💡 `apt-mark hold` est important : une mise à jour non contrôlée du kubelet peut casser un cluster. On met à jour Kubernetes **volontairement**, dans un ordre précis (étape 7).

**Le pare-feu** : Kubernetes utilise de nombreux ports (6443 apiserver, 2379-2380 etcd, 10250 kubelet, ports du CNI…). Pour ce cluster jetable, autorise tout le trafic entre les trois nœuds dans `host_vars`/`group_vars` du groupe `cka` (une règle `ip saddr { 192.168.1.41, 192.168.1.42, 192.168.1.43 } accept` dans le modèle nftables), plus 6443 depuis la devbox.

### Étape 3 — `kubeadm init` sur le control plane

```bash
# Sur cka-cp1
sudo kubeadm init \
  --pod-network-cidr=10.244.0.0/16 \
  --apiserver-advertise-address=192.168.1.41
```

| Option | Rôle |
|---|---|
| `--pod-network-cidr` | la plage d'IP des **pods** (doit correspondre à la configuration du CNI ; `10.244.0.0/16` est celle de Flannel par défaut) |
| `--apiserver-advertise-address` | l'IP sur laquelle l'apiserver écoute et se présente |

Lis toute la sortie : tu y vois chaque phase (`[certs]`, `[kubeconfig]`, `[control-plane]`, `[etcd]`…) et, à la fin, **la commande `kubeadm join`**. Copie-la.

```bash
# Sur cka-cp1 : utiliser le kubeconfig administrateur
mkdir -p ~/.kube
sudo cp /etc/kubernetes/admin.conf ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config
kubectl get nodes
kubectl get pods -n kube-system
```

✅ Le nœud est `NotReady`, et les pods CoreDNS sont `Pending` : **normal**, il n'y a pas encore de CNI.

### Étape 4 — Le CNI (Flannel)

```bash
# Sur cka-cp1
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
kubectl get pods -n kube-flannel -w
```

✅ Au bout de quelques secondes : le pod Flannel est `Running`, le nœud passe `Ready`, CoreDNS démarre.

### Étape 5 — Joindre les workers

```bash
# Sur cka-w1 et cka-w2 : la commande copiée à l'étape 3
sudo kubeadm join 192.168.1.41:6443 --token <token> --discovery-token-ca-cert-hash sha256:<empreinte>
```

| Élément | Rôle |
|---|---|
| `--token` | un jeton temporaire (24 h) pour s'authentifier lors de l'adhésion |
| `--discovery-token-ca-cert-hash` | l'empreinte de la CA du cluster : le worker vérifie qu'il parle au **bon** cluster (protection contre une usurpation) |

> 💡 Jeton expiré ? `sudo kubeadm token create --print-join-command` sur le control plane en génère un nouveau.

```bash
# Sur cka-cp1
kubectl get nodes -o wide
```

✅ Trois nœuds `Ready`. Copie le kubeconfig sur la devbox (`scp` de `~/.kube/config`, à mettre dans `~/.kube/cka.config` et utiliser avec `export KUBECONFIG=~/.kube/cka.config`).

### Étape 6 — Explorer les entrailles

```bash
# Sur cka-cp1 : les manifestes statiques
ls /etc/kubernetes/manifests/
sudo cat /etc/kubernetes/manifests/kube-apiserver.yaml | grep -E "^\s+- --" | head -30
```

Repère les options : `--etcd-servers`, `--client-ca-file`, `--tls-cert-file`, `--service-cluster-ip-range`…

```bash
# Les certificats et leur expiration
sudo kubeadm certs check-expiration
sudo openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -subject -issuer -ext subjectAltName
```

✅ L'apiserver a un certificat valable **un an**, avec plusieurs noms (`kubernetes`, `kubernetes.default.svc`, l'IP du nœud…).

```bash
# Le kubeconfig : qui suis-je pour le cluster ?
grep client-certificate-data ~/.kube/config | awk '{print $2}' | base64 -d | openssl x509 -noout -subject
```

✅ `O = kubeadm:cluster-admins` (ou `system:masters` selon la version) : ton identité est **dans le certificat**, et ce groupe a tous les droits.

```bash
# Les conteneurs, vus du runtime (sans passer par Kubernetes)
sudo crictl --runtime-endpoint unix:///run/containerd/containerd.sock ps
```

> 💡 `crictl` est l'outil de dernier recours quand l'apiserver ne répond plus : il interroge directement containerd.

Déploie une appli de test (le Deployment `web` du chapitre 07) et vérifie qu'elle tourne sur les workers.

### Étape 7 — Sauvegarder et restaurer etcd

```bash
# Sur cka-cp1 : installer le client etcd
sudo apt install -y etcd-client

# Sauvegarde
sudo ETCDCTL_API=3 etcdctl snapshot save /root/etcd-sauvegarde.db \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key
sudo etcdutl snapshot status /root/etcd-sauvegarde.db -w table 2>/dev/null || sudo ETCDCTL_API=3 etcdctl snapshot status /root/etcd-sauvegarde.db -w table
```

Les options `--cacert/--cert/--key` : etcd n'accepte que des clients munis d'un certificat signé par **sa** CA.

Simule une catastrophe, puis restaure :

```bash
kubectl delete deployment web          # « oups »
# Restaurer la sauvegarde dans un nouveau dossier de données
sudo etcdutl snapshot restore /root/etcd-sauvegarde.db --data-dir /var/lib/etcd-restaure 2>/dev/null \
  || sudo ETCDCTL_API=3 etcdctl snapshot restore /root/etcd-sauvegarde.db --data-dir /var/lib/etcd-restaure
# Faire pointer le pod statique etcd vers ce dossier
sudo sed -i 's#/var/lib/etcd#/var/lib/etcd-restaure#g' /etc/kubernetes/manifests/etcd.yaml
# Le kubelet détecte le changement et redémarre etcd (1 à 2 minutes)
sleep 90 && kubectl get deployment web
```

✅ Le Deployment `web` est **revenu**.

### Étape 8 — Mettre à niveau le cluster

On passe de la version 1.33 à 1.34. L'ordre est **impératif** : d'abord le control plane, puis les workers un par un, sans jamais sauter de version mineure.

**Sur le control plane** :

```bash
# Sur cka-cp1 : pointer le dépôt vers la version suivante
sudo sed -i 's/v1.33/v1.34/g' /etc/apt/sources.list.d/kubernetes.list
sudo curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.34/deb/Release.key | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
sudo apt update && apt-cache madison kubeadm | head -3

# 1) mettre à jour kubeadm
sudo apt-mark unhold kubeadm && sudo apt install -y kubeadm='1.34.*' && sudo apt-mark hold kubeadm
# 2) vérifier le plan, puis l'appliquer
sudo kubeadm upgrade plan
sudo kubeadm upgrade apply v1.34.X       # la version exacte affichée par le plan
# 3) vider le nœud, mettre à jour kubelet et kubectl, le remettre en service
kubectl drain cka-cp1 --ignore-daemonsets
sudo apt-mark unhold kubelet kubectl && sudo apt install -y kubelet='1.34.*' kubectl='1.34.*' && sudo apt-mark hold kubelet kubectl
sudo systemctl daemon-reload && sudo systemctl restart kubelet
kubectl uncordon cka-cp1
```

| Commande | Rôle |
|---|---|
| `kubectl drain` | **évacue** les pods du nœud (respectant les PodDisruptionBudgets) et le marque non planifiable |
| `kubectl cordon` / `uncordon` | marquer un nœud non planifiable / de nouveau planifiable |
| `kubeadm upgrade apply` | met à jour le control plane **et renouvelle ses certificats** |

**Sur chaque worker, l'un après l'autre** :

```bash
# Depuis cka-cp1 (ou la devbox)
kubectl drain cka-w1 --ignore-daemonsets --delete-emptydir-data
# Sur cka-w1
sudo sed -i 's/v1.33/v1.34/g' /etc/apt/sources.list.d/kubernetes.list
sudo curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.34/deb/Release.key | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
sudo apt update
sudo apt-mark unhold kubeadm kubelet && sudo apt install -y kubeadm='1.34.*' kubelet='1.34.*' && sudo apt-mark hold kubeadm kubelet
sudo kubeadm upgrade node
sudo systemctl daemon-reload && sudo systemctl restart kubelet
# Depuis cka-cp1
kubectl uncordon cka-w1
```

Pendant toute la mise à jour, garde une boucle qui interroge l'appli de test (`while true; do curl -s -o /dev/null -w "%{http_code}\n" http://<service>; sleep 1; done`) : avec 2 réplicas ou plus et un PDB, elle ne doit **jamais** être coupée.

✅ `kubectl get nodes` : les trois nœuds en `v1.34.x`.

### Étape 9 — Transformer en code, puis jeter

1. Écris `docs/procedures/cluster-kubeadm.md` avec toutes les commandes.
2. Crée un rôle Ansible `k8s-node-prep` qui fait l'étape 2 (swap, modules, sysctl, containerd, paquets avec `hold`). Teste-le avec Molecule.
3. Détruis les VM : `cd infra/lab/cka && terragrunt destroy`.

---

## 💥 On casse

<details>
<summary>1. Le scheduler disparaît</summary>

- `sudo mv /etc/kubernetes/manifests/kube-scheduler.yaml /tmp/`
- Les pods existants tournent toujours, mais tout **nouveau** pod reste `Pending` sans aucun événement de placement (`kubectl describe` : pas de ligne `Scheduled`).
- `kubectl get pods -n kube-system` : plus de pod `kube-scheduler`.
- Remets le fichier : le kubelet relance le scheduler, les pods en attente sont placés.

</details>

<details>
<summary>2. L'apiserver ne démarre plus</summary>

- Ajoute une option invalide dans `/etc/kubernetes/manifests/kube-apiserver.yaml` (ex. `- --option-qui-nexiste-pas`).
- `kubectl` ne répond plus (`connection refused`). Comment diagnostiquer sans kubectl ?
  - `sudo crictl ps -a | grep apiserver` → le conteneur redémarre en boucle ;
  - `sudo crictl logs <id>` → `unknown flag: --option-qui-nexiste-pas` ;
  - `sudo journalctl -u kubelet -n 50`.
- Corrige le fichier : l'apiserver revient.

</details>

<details>
<summary>3. Le kubelet d'un worker s'arrête</summary>

- `sudo systemctl stop kubelet` sur `cka-w1`.
- ~40 s : le nœud passe `NotReady`. ~5 min : les pods sont recréés ailleurs (tolérance `not-ready` de 300 s, vue au chapitre 07).
- Redémarre le kubelet.

</details>

<details>
<summary>4. Les certificats expirent</summary>

- Sur une VM de test, avance l'horloge d'un an et un jour : `sudo timedatectl set-ntp false && sudo date -s "+366 days"`.
- `kubectl` : `x509: certificate has expired or is not yet valid`.
- Réparation : `sudo kubeadm certs renew all`, puis redémarrer les pods statiques (déplacer les manifestes hors du dossier puis les remettre) et recopier `admin.conf`.
- Remets l'heure : `sudo timedatectl set-ntp true`.

</details>

---

## ❓ Questions de compréhension

1. Comment le control plane démarre-t-il, si c'est lui qui distribue les pods ?
2. Pourquoi les nœuds restent-ils `NotReady` avant l'installation d'un CNI ?
3. Pourquoi faut-il le même pilote de cgroups pour containerd et le kubelet ?
4. Dans quel ordre met-on à jour un cluster, et pourquoi ne saute-t-on pas de version ?
5. Que fait `kubectl drain`, et qu'est-ce qui peut le bloquer ?
6. Une sauvegarde etcd contient-elle les Secrets ? Sous quelle forme ?

<details>
<summary>Réponses</summary>

1. Grâce aux **pods statiques** : le kubelet lance directement les manifestes du dossier `/etc/kubernetes/manifests/`, sans passer par l'apiserver.
2. Parce que le réseau des pods n'est pas configuré : le kubelet signale que le réseau n'est pas prêt, et aucun pod (dont CoreDNS) ne peut obtenir d'IP.
3. Sinon, les deux gèrent les ressources des conteneurs de manière incohérente (deux gestionnaires de cgroups concurrents), ce qui provoque instabilités et redémarrages.
4. Le control plane d'abord, puis les workers un par un. Kubernetes ne garantit la compatibilité qu'entre versions **mineures voisines** (un kubelet ne doit pas être plus récent que l'apiserver, ni trop ancien).
5. Il évacue les pods du nœud et le rend non planifiable. Il est bloqué si l'évacuation violerait un **PodDisruptionBudget**, ou par des pods non gérés par un contrôleur (il faut `--force`).
6. Oui, et **en clair** (encodés en base64) par défaut, sauf si le chiffrement d'etcd au repos a été activé. La sauvegarde est donc aussi sensible que le cluster lui-même.

</details>

## 📝 Journal

Les phases de `kubeadm init` avec tes mots, la PKI du cluster, le temps de ta mise à jour, ce que tu as fait quand l'apiserver ne répondait plus.

## 📚 Doc officielle

- Créer un cluster avec kubeadm : https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/
- Installer kubeadm : https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/install-kubeadm/
- Mettre à jour un cluster kubeadm : https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/
- Certificats : https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/
- Exploiter etcd : https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/
- *Kubernetes The Hard Way* (pour aller encore plus loin) : https://github.com/kelseyhightower/kubernetes-the-hard-way
- Scénarios CKA gratuits : https://killercoda.com/killer-shell-cka
