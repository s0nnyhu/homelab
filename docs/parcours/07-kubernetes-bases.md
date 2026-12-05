# 07 — Kubernetes : les bases, avec kind

> **Machines** : devbox (sur pve1) · **Durée** : 12–15 h (plusieurs sessions) · **Prérequis** : 06 · **Faisable sans le Geekom** ✅

## 🎯 Objectif

Comprendre **comment pense Kubernetes** et maîtriser ses objets de base, sur un cluster jetable qui tourne dans la devbox grâce à **kind** (*Kubernetes IN Docker* : chaque nœud du cluster est un conteneur Docker). Le Mac ne sert que de terminal.

Plan :
1. Pourquoi Kubernetes, et comment il pense
2. Installer les outils et créer le cluster
3. Explorer le cluster
4. Pods, Deployments, ReplicaSets
5. Services : joindre ses pods
6. ConfigMaps, Secrets, Namespaces
7. Probes : la santé des applis
8. Ressources : requests, limits, QoS
9. Placement : labels, taints, tolerations, affinités (le pool « spot »)
10. Mises à jour et retours en arrière

---

## Partie 1 — Pourquoi Kubernetes, et comment il pense

### 🧠 Les notions

Avec Docker Compose (chapitre 06), tu as vu les limites : une seule machine, pas de répartition de charge, si la machine tombe tout tombe. **Kubernetes** gère des conteneurs sur **un ensemble de machines** et s'occupe de :
- **placer** les conteneurs sur les machines qui ont la place ;
- les **relancer** s'ils plantent, les **déplacer** si une machine tombe ;
- les **joindre** par un nom stable et répartir la charge entre leurs copies ;
- les **mettre à jour** sans coupure, et revenir en arrière.

### L'idée centrale : l'état désiré et la boucle de réconciliation

On ne dit pas à Kubernetes **quoi faire** (« lance 3 conteneurs »), on lui décrit **l'état voulu** (« je veux 3 copies de cette appli »). Des **contrôleurs** comparent en permanence l'état voulu à l'état réel et agissent pour les rapprocher :

```
        ┌────────────────────────────────────────────┐
        │                                            ▼
   état désiré           comparer          état réel du cluster
   (3 réplicas)  ───▶  « il en manque 1 »  ───▶  (2 pods vivants)
        ▲                                            │
        │            agir : créer un pod             │
        └────────────────────────────────────────────┘
                     (en boucle, sans fin)
```

C'est **déclaratif** : tu écris un fichier YAML, tu l'appliques, Kubernetes s'occupe du reste — et continue de s'en occuper si quelque chose change ensuite. C'est la même philosophie que Terraform, Ansible ou Argo CD.

### L'architecture

```
┌──────────────────────── Control plane (le cerveau) ────────────────────────┐
│                                                                             │
│  kube-apiserver  ◀── tout passe par lui (kubectl, contrôleurs, kubelets)     │
│        │                                                                    │
│      etcd          base de données clé-valeur : TOUT l'état du cluster       │
│  kube-scheduler    choisit sur quel nœud placer chaque nouveau pod           │
│  kube-controller-manager   les contrôleurs (Deployments, nœuds, …)          │
└─────────────────────────────────────────────────────────────────────────────┘
          │ API
┌─────────▼──────── Worker ─────────┐   ┌─────────────── Worker ────────────┐
│ kubelet : fait tourner les pods   │   │ kubelet                            │
│ containerd : le moteur            │   │ containerd                         │
│ kube-proxy : réseau des Services  │   │ kube-proxy                         │
│  [pod] [pod] [pod]                │   │  [pod] [pod]                       │
└───────────────────────────────────┘   └────────────────────────────────────┘
```

> 🏢 **Dans l'entreprise** : sur GKE, Google gère le control plane (on ne voit ni etcd, ni l'apiserver). Les nœuds sont des VM regroupées en **node pools**, dont certains sont des VM **spot** (moins chères, mais que Google peut reprendre à tout moment). On va reproduire ça.

---

## Partie 2 — Installer les outils et créer le cluster

### 🛠️ Pas à pas

**kubectl**, le client en ligne de commande, depuis le dépôt officiel de Kubernetes (choisis la version mineure actuelle sur https://kubernetes.io/releases) :

```bash
# Sur la devbox
K8S_MINOR=v1.34      # adapte à la dernière version stable
curl -fsSL https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/Release.key \
  | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list >/dev/null
sudo apt update && sudo apt install -y kubectl
kubectl version --client
```

**kind**, **k9s** (interface en terminal) et **stern** (logs de plusieurs pods à la fois), depuis leurs pages de versions GitHub. On récupère automatiquement le numéro de la dernière version :

```bash
# Sur la devbox : une petite fonction pour lire la dernière version d'un projet GitHub
derniere() { curl -s "https://api.github.com/repos/$1/releases/latest" | jq -r .tag_name; }

# kind
V=$(derniere kubernetes-sigs/kind)
curl -Lo /tmp/kind "https://kind.sigs.k8s.io/dl/${V}/kind-linux-amd64"
sudo install /tmp/kind /usr/local/bin/kind

# k9s
V=$(derniere derailed/k9s)
curl -Lo /tmp/k9s.deb "https://github.com/derailed/k9s/releases/download/${V}/k9s_linux_amd64.deb"
sudo apt install -y /tmp/k9s.deb

# stern
V=$(derniere stern/stern)
curl -L "https://github.com/stern/stern/releases/download/${V}/stern_${V#v}_linux_amd64.tar.gz" | tar xz -C /tmp stern
sudo install /tmp/stern /usr/local/bin/stern

kind version && k9s version --short && stern --version
```

> 💡 `${V#v}` retire le `v` au début de la version (`v1.31.0` → `1.31.0`), parce que le nom du fichier de stern n'en a pas.

L'autocomplétion de kubectl et l'alias `k` (indispensables au quotidien) :

```bash
# Sur la devbox
cat >> ~/.bashrc <<'EOF'
source <(kubectl completion bash)
alias k=kubectl
complete -o default -F __start_kubectl k
EOF
source ~/.bashrc
```

### La configuration du cluster

On crée un cluster avec **1 control plane et 2 workers**, dont un **« spot »** (comme dans l'entreprise) :
- le worker `standard` porte le label `pool=standard` ;
- le worker `spot` porte le label `pool=spot` **et** une **taint** `pool=spot:NoSchedule` (expliquée en partie 9 : en résumé, les pods n'y vont que s'ils l'acceptent explicitement).

```bash
# Sur la devbox
mkdir -p ~/homelab/k8s/kind && cd ~/homelab/k8s/kind
cat > kind-config.yaml <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: lab
nodes:
  - role: control-plane
  - role: worker
    labels:
      pool: standard
  - role: worker
    labels:
      pool: spot
    kubeadmConfigPatches:
      - |
        kind: JoinConfiguration
        nodeRegistration:
          taints:
            - key: pool
              value: spot
              effect: NoSchedule
EOF
kind create cluster --config kind-config.yaml
```

| Élément | Rôle |
|---|---|
| `nodes:` | la liste des nœuds, chacun étant un conteneur Docker |
| `labels:` | étiquettes posées sur le nœud |
| `kubeadmConfigPatches` | kind utilise **kubeadm** pour monter le cluster ; ici on lui passe un morceau de configuration pour ajouter la taint au moment où le nœud rejoint le cluster |

✅ Au bout d'une minute environ : `Have a nice day! 👋`

```bash
# Sur la devbox
kubectl get nodes -o wide --show-labels
```

✅ Trois nœuds `Ready` : `lab-control-plane`, `lab-worker`, `lab-worker2`, avec les labels `pool=standard` et `pool=spot`.

```bash
# Sur la devbox : la taint du nœud spot
kubectl describe node lab-worker2 | grep -A2 Taints
```

---

## Partie 3 — Explorer le cluster

### 🛠️ Pas à pas

```bash
# Sur la devbox : les nœuds sont des conteneurs Docker
docker ps --format "table {{.Names}}\t{{.Image}}"
```

```bash
# Sur la devbox : tous les pods de tous les namespaces
kubectl get pods -A -o wide
```

Ce que tu vois dans le namespace `kube-system` :

| Pod | Rôle |
|---|---|
| `etcd-lab-control-plane` | la base de données de tout l'état du cluster |
| `kube-apiserver-…` | le point d'entrée unique de l'API |
| `kube-scheduler-…` | place les nouveaux pods sur les nœuds |
| `kube-controller-manager-…` | les contrôleurs (réconciliation) |
| `kube-proxy-…` (un par nœud) | programme les règles réseau des Services sur chaque nœud |
| `coredns-…` (×2) | le DNS interne du cluster |
| `kindnet-…` (un par nœud) | le plugin réseau (**CNI**) de kind : relie les pods entre eux |

Pourquoi les composants du control plane ne tournent-ils que sur `lab-control-plane` ? Parce que ce nœud porte une taint :

```bash
kubectl describe node lab-control-plane | grep -A2 Taints
# node-role.kubernetes.io/control-plane:NoSchedule
```

Tes applis n'iront jamais dessus — sauf à l'accepter explicitement. C'est le même mécanisme que pour le nœud spot.

Où est etcd « physiquement » ?

```bash
docker exec lab-control-plane ls /var/lib/etcd/member
docker exec lab-control-plane ls /etc/kubernetes/manifests
```

Le second dossier contient les **manifestes statiques** : le kubelet du control plane lance directement ces pods au démarrage (c'est ainsi que le control plane démarre sans control plane ; on l'étudiera au chapitre 15).

Les outils pour explorer :

```bash
kubectl explain pod.spec.containers        # la documentation de chaque champ, dans le terminal
kubectl api-resources | head -30           # tous les types d'objets connus
k9s                                        # interface interactive (":pods", ":nodes", "?" pour l'aide, ":q" pour quitter)
```

---

## Partie 4 — Pods, Deployments, ReplicaSets

### 🧠 Les notions

**L'anatomie d'un objet Kubernetes** — tous les objets suivent le même modèle :

```yaml
apiVersion: apps/v1          # le groupe et la version de l'API
kind: Deployment             # le type d'objet
metadata:                    # identité : nom, namespace, labels
  name: web
  labels:
    app: web
spec:                        # l'état DÉSIRÉ (ce que tu écris)
  ...
status:                      # l'état RÉEL (rempli par Kubernetes, ne jamais l'écrire)
  ...
```

Les trois niveaux pour faire tourner une appli :

```
Deployment  « je veux 3 copies de web:1.0, mises à jour progressivement »
    │ crée et gère
    ▼
ReplicaSet  « je maintiens exactement 3 pods identiques »
    │ crée et gère
    ▼
Pod ×3      un ou plusieurs conteneurs qui partagent le réseau (même IP) et des volumes
```

- Le **Pod** est la plus petite unité : il est **jetable**. S'il meurt, il n'est pas « réparé », il est **remplacé** par un nouveau (nouvelle IP, nouveau nom).
- Le **ReplicaSet** garantit le nombre de copies.
- Le **Deployment** gère les **versions** : à chaque mise à jour, il crée un nouveau ReplicaSet et bascule progressivement.

> ⚠️ On ne crée **jamais** de Pod « nu » en production : s'il meurt, personne ne le recrée.

### 🛠️ Pas à pas

```bash
# Sur la devbox
mkdir -p ~/homelab/k8s/kind/apps && cd ~/homelab/k8s/kind/apps
cat > web-deployment.yaml <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  labels:
    app: web
spec:
  replicas: 4
  selector:
    matchLabels:
      app: web             # le Deployment gère les pods qui portent ce label
  template:                # le modèle des pods à créer
    metadata:
      labels:
        app: web           # doit correspondre au selector
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports:
            - containerPort: 80
EOF
kubectl apply -f web-deployment.yaml
kubectl get deployments,replicasets,pods -o wide
```

✅ 1 Deployment, 1 ReplicaSet, 4 pods `Running`… **tous sur `lab-worker`** (le nœud standard). Ni le control plane, ni le nœud spot : leurs taints les excluent.

```bash
# Sur la devbox : la réconciliation en direct
kubectl get pods -l app=web -w &        # -w : surveiller les changements
kubectl delete pod $(kubectl get pod -l app=web -o name | head -1 | cut -d/ -f2)
```

✅ Un nouveau pod apparaît **immédiatement** : le ReplicaSet a constaté qu'il en manquait un. Arrête la surveillance avec `kill %1`.

```bash
# Sur la devbox : changer le nombre de copies
kubectl scale deployment web --replicas=2
kubectl get pods -l app=web
```

> 💡 `kubectl scale` est **impératif** (tu donnes un ordre). Le fichier YAML dit toujours `replicas: 4` : au prochain `kubectl apply`, il y en aura de nouveau 4. C'est la raison pour laquelle on modifie **les fichiers** (et Git), pas le cluster directement.

```bash
kubectl apply -f web-deployment.yaml     # retour à 4
```

---

## Partie 5 — Services : joindre ses pods

### 🧠 Les notions

Les pods ont des IP qui **changent** à chaque recréation. Un **Service** fournit une **adresse stable** (IP + nom DNS) et **répartit** le trafic entre les pods qui correspondent à son **sélecteur de labels** :

```
                     Service « web »  (IP fixe 10.96.x.x, DNS web.default.svc.cluster.local)
                       selector: app=web
              ┌──────────────┼──────────────┐
              ▼              ▼              ▼
          pod app=web    pod app=web    pod app=web     (les "endpoints" du Service)
```

| Type de Service | Accessible depuis | Usage |
|---|---|---|
| `ClusterIP` (défaut) | l'intérieur du cluster | communication entre services |
| `NodePort` | un port (30000–32767) sur **chaque nœud** | tests, accès simple |
| `LoadBalancer` | une IP externe fournie par l'infrastructure (cloud, MetalLB) | exposition réelle (chapitre 16) |

### 🛠️ Pas à pas

```bash
# Sur la devbox
cat > web-service.yaml <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: web
spec:
  selector:
    app: web
  ports:
    - port: 80          # le port du Service
      targetPort: 80    # le port des conteneurs
EOF
kubectl apply -f web-service.yaml
kubectl get service web
kubectl get endpointslices -l kubernetes.io/service-name=web
```

✅ La liste des endpoints contient les **4 IP des pods**.

Tester depuis l'intérieur du cluster, avec un pod temporaire :

```bash
# Sur la devbox
kubectl run test --rm -it --image=busybox:1.36 --restart=Never -- sh
# DANS le pod :
wget -qO- http://web | head -4               # par le nom court (même namespace)
nslookup web.default.svc.cluster.local       # le nom DNS complet, servi par CoreDNS
exit
```

Accéder au Service **depuis le Mac** : `kubectl port-forward` ouvre un tunnel de la devbox vers le Service, et un tunnel SSH le prolonge jusqu'au Mac :

```bash
# Sur la devbox
kubectl port-forward service/web 8090:80
```

```bash
# Sur le Mac (autre terminal) : tunnel SSH local 8090 → devbox:8090
ssh -L 8090:localhost:8090 devbox
```

✅ http://localhost:8090 dans le navigateur du Mac affiche la page nginx.

---

## Partie 6 — ConfigMaps, Secrets, Namespaces

### 🧠 Les notions

- **ConfigMap** : de la configuration (variables, fichiers) **séparée de l'image**. La même image tourne en dev et en prod, seule la configuration change.
- **Secret** : pareil, pour les données sensibles. ⚠️ Un Secret est seulement **encodé en base64**, pas chiffré : quiconque peut lire les Secrets du namespace peut les décoder. On les protégera au chapitre 20.
- **Namespace** : une séparation logique du cluster (par équipe, par environnement). Les noms d'objets sont uniques **par namespace** ; les droits et les quotas s'appliquent par namespace.

On injecte une ConfigMap ou un Secret dans un pod de deux façons : en **variables d'environnement**, ou en **fichiers** montés dans un dossier.

### 🛠️ Pas à pas

```bash
# Sur la devbox
kubectl create namespace demo
cat > config.yaml <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: web-config
  namespace: demo
data:
  index.html: |
    <h1>Servi par Kubernetes</h1>
    <p>Contenu provenant d'une ConfigMap.</p>
---
apiVersion: v1
kind: Secret
metadata:
  name: web-secret
  namespace: demo
type: Opaque
stringData:                 # stringData : en clair dans le fichier, Kubernetes encode en base64
  API_KEY: "super-secret-de-demo"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: demo
spec:
  replicas: 2
  selector:
    matchLabels: { app: web }
  template:
    metadata:
      labels: { app: web }
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          env:
            - name: API_KEY
              valueFrom:
                secretKeyRef: { name: web-secret, key: API_KEY }
          volumeMounts:
            - name: html
              mountPath: /usr/share/nginx/html
      volumes:
        - name: html
          configMap:
            name: web-config
EOF
kubectl apply -f config.yaml
```

```bash
# Sur la devbox : vérifier
POD=$(kubectl -n demo get pod -l app=web -o name | head -1)
kubectl -n demo exec $POD -- cat /usr/share/nginx/html/index.html
kubectl -n demo exec $POD -- printenv API_KEY
kubectl -n demo get secret web-secret -o jsonpath='{.data.API_KEY}' | base64 -d ; echo
```

✅ La dernière commande montre que n'importe qui ayant le droit de lire le Secret peut le décoder.

Modifier la ConfigMap à chaud :

```bash
kubectl -n demo edit configmap web-config       # change le texte, enregistre
# attends ~1 minute, puis :
kubectl -n demo exec $POD -- cat /usr/share/nginx/html/index.html
```

✅ Le fichier monté finit par changer (sous une minute), **sans redémarrer le pod**. En revanche, une **variable d'environnement** ne change jamais dans un pod déjà lancé : il faut le recréer (`kubectl rollout restart`).

---

## Partie 7 — Probes : la santé des applis

### 🧠 Les notions

Le kubelet peut tester régulièrement chaque conteneur :

| Probe | Question posée | Si échec |
|---|---|---|
| **readiness** | « es-tu prêt à recevoir du trafic ? » | le pod est **retiré du Service** (plus de trafic), mais pas tué |
| **liveness** | « es-tu toujours vivant ? » | le conteneur est **redémarré** |
| **startup** | « as-tu fini de démarrer ? » | tant qu'elle n'a pas réussi, les deux autres sont suspendues (protège les applis lentes à démarrer) |

> ⚠️ Une liveness probe trop agressive est dangereuse : une appli lente (mais vivante) se fait tuer en boucle, et sous forte charge, **tous** les pods peuvent redémarrer en même temps.

### 🛠️ Pas à pas

Ajoute dans `web-deployment.yaml`, sous le conteneur `nginx` (au même niveau que `ports:`) :

```yaml
          readinessProbe:
            httpGet: { path: /, port: 80 }
            periodSeconds: 5
            failureThreshold: 2
          livenessProbe:
            httpGet: { path: /, port: 80 }
            initialDelaySeconds: 10
            periodSeconds: 10
            failureThreshold: 3
```

```bash
kubectl apply -f web-deployment.yaml
kubectl describe pod -l app=web | grep -E "Liveness|Readiness"
```

---

## Partie 8 — Ressources : requests, limits, QoS

### 🧠 Les notions

| | `requests` | `limits` |
|---|---|---|
| Sens | ce dont le conteneur a **besoin** (réservé) | le **maximum** autorisé |
| Utilisé par | le **scheduler** pour choisir un nœud qui a la place | le **noyau** (cgroups) pendant l'exécution |
| Dépassement CPU | — | le conteneur est **ralenti** (*throttling*) |
| Dépassement mémoire | — | le conteneur est **tué** (`OOMKilled`) |

Unités : CPU en **millicores** (`250m` = un quart de cœur), mémoire en `Mi`/`Gi`.

Les **classes de QoS**, qui décident qui est tué en premier quand un nœud manque de mémoire :

| Classe | Condition | Priorité de survie |
|---|---|---|
| `Guaranteed` | requests = limits pour CPU et mémoire, sur tous les conteneurs | la plus haute |
| `Burstable` | des requests, mais pas égales aux limits | moyenne |
| `BestEffort` | ni requests ni limits | tué en premier |

> 🏢 **Dans l'entreprise**, les values Helm de chaque service définissent ses requests/limits. Ce sont elles qui déterminent combien de pods tiennent sur un nœud… et donc la facture GCP.

### 🛠️ Pas à pas

Ajoute sous le conteneur `nginx` de `web-deployment.yaml` :

```yaml
          resources:
            requests: { cpu: 50m, memory: 32Mi }
            limits:   { cpu: 200m, memory: 64Mi }
```

```bash
kubectl apply -f web-deployment.yaml
kubectl get pod -l app=web -o custom-columns=NOM:.metadata.name,QOS:.status.qosClass
kubectl describe node lab-worker | grep -A8 "Allocated resources"
```

✅ Les pods sont `Burstable`, et le nœud affiche le total des requests réservées.

---

## Partie 9 — Placement : labels, taints, tolerations, affinités

### 🧠 Les notions

Deux mécanismes **complémentaires** :

| Mécanisme | Posé sur | Effet | Analogie |
|---|---|---|---|
| **Taint** | un **nœud** | **repousse** les pods qui ne la tolèrent pas | « réservé au personnel » |
| **Toleration** | un **pod** | l'**autorise** à aller sur un nœud tainté (sans l'y obliger) | le badge du personnel |
| **nodeSelector / affinité** | un **pod** | l'**attire** (ou l'oblige à aller) sur certains nœuds | « je travaille dans ce bâtiment » |

Pour qu'un pod aille **uniquement** sur le nœud spot, il faut **les deux** : la toleration (pour avoir le droit d'y aller) **et** le nodeSelector (pour ne pas aller ailleurs).

Les effets possibles d'une taint :
- `NoSchedule` : les nouveaux pods sans toleration ne sont pas placés ici ;
- `PreferNoSchedule` : on évite si possible ;
- `NoExecute` : en plus, les pods **déjà là** sans toleration sont **expulsés**.

### 🛠️ Pas à pas : un traitement « batch » sur le nœud spot

```bash
# Sur la devbox
cat > batch-deployment.yaml <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: batch
spec:
  replicas: 3
  selector:
    matchLabels: { app: batch }
  template:
    metadata:
      labels: { app: batch }
    spec:
      nodeSelector:
        pool: spot                 # n'aller QUE sur les nœuds pool=spot
      tolerations:
        - key: pool
          operator: Equal
          value: spot
          effect: NoSchedule       # avoir le DROIT d'aller sur un nœud tainté pool=spot
      containers:
        - name: worker
          image: busybox:1.36
          command: ["sh", "-c", "while true; do echo traitement; sleep 5; done"]
          resources:
            requests: { cpu: 10m, memory: 16Mi }
            limits:   { cpu: 50m, memory: 32Mi }
EOF
kubectl apply -f batch-deployment.yaml
kubectl get pods -o wide -l app=batch
```

✅ Les 3 pods `batch` sont sur `lab-worker2` (le nœud spot).

**Expérience** : retire le `nodeSelector` (garde la toleration), réapplique : les pods se répartissent sur les **deux** workers. La toleration **autorise**, elle n'**oblige** pas.

Les **affinités** sont une version plus riche du nodeSelector (opérateurs `In`, `NotIn`, préférences pondérées) :

```yaml
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference:
                matchExpressions:
                  - { key: pool, operator: In, values: [spot] }
```

Ici : « **de préférence** sur spot, sinon ailleurs » — idéal pour une charge qui supporte l'interruption mais doit tourner quand même.

> 🏢 C'est exactement le modèle de l'entreprise : les charges qui supportent d'être interrompues (traitements, workers) tolèrent les nœuds spot ; les API critiques restent sur les nœuds standard. Et un **PodDisruptionBudget** (chapitre 16) garantit qu'il reste toujours un minimum de pods quand un nœud spot disparaît.

---

## Partie 10 — Mises à jour et retours en arrière

### 🧠 Les notions

Quand tu changes l'image d'un Deployment, il fait un **rolling update** : il crée un nouveau ReplicaSet, monte progressivement les nouveaux pods et descend les anciens, en respectant :
- `maxSurge` : combien de pods **en plus** du nombre voulu pendant la mise à jour ;
- `maxUnavailable` : combien de pods **en moins** au maximum.

Les pods ne reçoivent du trafic qu'une fois **ready** (readiness probe) : c'est ce qui rend la mise à jour **sans coupure**.

### 🛠️ Pas à pas

```bash
# Sur la devbox : passer à une nouvelle version
kubectl set image deployment/web nginx=nginx:1.28-alpine
kubectl rollout status deployment/web
kubectl get replicasets -l app=web       # l'ancien ReplicaSet est gardé, à 0 pod
kubectl rollout history deployment/web
```

```bash
# Une mauvaise version : une image qui n'existe pas
kubectl set image deployment/web nginx=nginx:9.99-nexistepas
kubectl get pods -l app=web             # ErrImagePull / ImagePullBackOff sur les nouveaux pods
```

✅ Les **anciens pods continuent de servir** : le rolling update s'arrête dès que les nouveaux pods ne deviennent pas ready. Aucune coupure.

```bash
kubectl rollout undo deployment/web      # retour à la version précédente
kubectl rollout status deployment/web
```

Remets ensuite l'image d'origine **dans le fichier YAML** et réapplique : le fichier doit rester la source de vérité.

### Tout dans Git, recréable en 2 minutes

```bash
# Sur la devbox : des raccourcis dans le Makefile du dépôt
cat >> ~/homelab/Makefile <<'EOF'

kind-up: ## Crée le cluster kind et déploie les applis d'exemple
	kind create cluster --config k8s/kind/kind-config.yaml
	kubectl apply -f k8s/kind/apps/

kind-down: ## Détruit le cluster kind
	kind delete cluster --name lab
EOF
cd ~/homelab && make kind-down && time make kind-up
```

✅ Le cluster et les applis reviennent en moins de 2 minutes. Commite le tout via une PR.

---

## 💥 On casse

<details>
<summary>1. Un nœud disparaît — <code>docker stop lab-worker2</code></summary>

- Observe : `kubectl get nodes -w` → le nœud passe `NotReady` au bout d'environ 40 s.
- Les pods `batch` restent affichés `Running` (ou `Terminating`)… pendant **5 minutes** avant d'être recréés ailleurs (s'ils le peuvent : ici ils ne peuvent aller que sur un nœud spot, donc ils restent `Pending`).
- Pourquoi 5 minutes ? `kubectl get pod <pod-batch> -o yaml | grep -A4 tolerations` : Kubernetes a **ajouté automatiquement** des tolerations `node.kubernetes.io/not-ready` et `unreachable` avec `tolerationSeconds: 300`. C'est un délai de grâce (le nœud a peut-être juste une coupure réseau passagère).
- Réparation : `docker start lab-worker2`.

</details>

<details>
<summary>2. Un label cassé</summary>

- `kubectl label pod <un-pod-web> app=autre --overwrite`
- Le ReplicaSet ne « voit » plus ce pod (le selector ne correspond plus) → il en **crée un nouveau** pour revenir à 4.
- Le Service ne lui envoie plus de trafic non plus. Le pod orphelin continue de tourner : `kubectl get pods --show-labels`.
- Leçon : **tout** repose sur les labels et les selectors.

</details>

<details>
<summary>3. OOMKilled</summary>

```bash
kubectl run gourmand --image=python:3.12-slim --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"gourmand","image":"python:3.12-slim","command":["python","-c","x=bytearray(200*1024*1024); import time; time.sleep(60)"],"resources":{"limits":{"memory":"64Mi"}}}]}}'
kubectl get pod gourmand -w
kubectl describe pod gourmand | grep -A3 "Last State"
```

- `Reason: OOMKilled`, `Exit Code: 137` (comme au chapitre 06). `kubectl delete pod gourmand`.

</details>

<details>
<summary>4. Un pod qui reste Pending</summary>

```bash
kubectl run enorme --image=nginx:1.27-alpine --overrides='{"spec":{"containers":[{"name":"enorme","image":"nginx:1.27-alpine","resources":{"requests":{"memory":"64Gi"}}}]}}'
kubectl describe pod enorme | tail -5
```

- Événement : `0/3 nodes are available: ... Insufficient memory`. Le scheduler ne trouve aucun nœud avec 64 Gi libres. `kubectl delete pod enorme`.

</details>

<details>
<summary>5. Readiness vs liveness</summary>

- Casse la page d'accueil d'un pod : `kubectl exec <pod-web> -- rm /usr/share/nginx/html/index.html`.
- La readiness échoue (403/404) → le pod sort des endpoints (`kubectl get endpointslices`), **sans** redémarrer d'abord…
- …puis la liveness échoue aussi (même chemin `/`) → le conteneur **redémarre** (colonne `RESTARTS`), et l'image d'origine remet le fichier.
- Leçon : en vrai, on donne souvent un chemin **différent** aux deux probes (`/readyz` vérifie les dépendances, `/healthz` seulement que le processus répond).

</details>

---

## ❓ Questions de compréhension

1. Explique la boucle de réconciliation en deux phrases.
2. Pourquoi ne crée-t-on jamais de Pod nu en production ?
3. Que se passe-t-il quand un conteneur dépasse sa limite CPU ? Et sa limite mémoire ?
4. Pourquoi faut-il **à la fois** une toleration et un nodeSelector pour cibler le nœud spot ?
5. Pendant un rolling update vers une image cassée, l'appli est-elle coupée ? Pourquoi ?
6. Où est stocké tout l'état du cluster ?

<details>
<summary>Réponses</summary>

1. On déclare un état désiré ; des contrôleurs comparent sans cesse cet état à la réalité et agissent pour corriger les écarts.
2. Parce qu'un Pod n'est recréé par personne s'il meurt ou si son nœud tombe. Un Deployment (via son ReplicaSet) le remplace automatiquement.
3. CPU : il est **ralenti** (throttling), pas tué. Mémoire : il est **tué** par le noyau (`OOMKilled`, code 137).
4. La toleration donne le **droit** d'aller sur le nœud tainté ; le nodeSelector **oblige** à y aller. L'une sans l'autre : soit le pod ne peut pas y aller, soit il peut aller partout.
5. Non : les nouveaux pods ne deviennent jamais *ready*, donc le Deployment ne retire pas les anciens (limite `maxUnavailable`) et le Service continue de leur envoyer le trafic.
6. Dans **etcd**, sur le control plane.

</details>

## 📝 Journal

La boucle de réconciliation avec tes mots, la différence taint/toleration/nodeSelector, ce que tu as observé en arrêtant le nœud spot.

## 📚 Doc officielle

- Concepts : https://kubernetes.io/fr/docs/concepts/
- Taints et tolerations : https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/
- Requests et limits : https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/
- Probes : https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/
- kind : https://kind.sigs.k8s.io/docs/user/configuration/
- Aide-mémoire kubectl : https://kubernetes.io/fr/docs/reference/kubectl/cheatsheet/
- Scénarios gratuits dans le navigateur : https://killercoda.com/kubernetes
