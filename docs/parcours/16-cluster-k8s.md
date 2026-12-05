# 16 — Le cluster Kubernetes durable

> **Machines** : 6 VM (pve1 + pve2) · **Durée** : 15–20 h · **Prérequis** : 13, 15 · **Piste** : 🏢 miroir + 🅱 marché

## 🎯 Objectif

Construire **le** cluster du lab, celui qui hébergera le projet fil rouge et tous les outils des chapitres suivants. Il doit être **reproductible par le code** et ressembler, dans ses principes, à ce que fait l'entreprise sur GKE :
- un control plane **hautement disponible** (3 nœuds) ;
- des **pools de nœuds**, dont un pool **spot** ;
- l'exposition par la **Gateway API** ;
- des **certificats automatiques** ;
- du **stockage persistant** répliqué ;
- des **politiques** de sécurité à l'admission.

En fin de chapitre : une comparaison avec **OpenShift**, très présent dans les offres d'emploi des grands comptes.

---

## 🧠 Les notions

### L'architecture cible

```
                         IP virtuelle de l'API : 192.168.1.50 (kube-vip)
                 ┌──────────────────────┼──────────────────────┐
 pve1     ┌──────▼─────┐         ┌──────▼─────┐         ┌──────▼─────┐
          │ k8s-cp1 .51│         │ k8s-cp2 .52│         │ k8s-cp3 .53│   control plane + etcd (×3)
          └────────────┘         └────────────┘         └────────────┘
 pve2     ┌────────────┐         ┌────────────┐         ┌────────────┐
          │ k8s-w1  .54│         │ k8s-w2  .55│         │ k8s-w3  .56│
          │ standard   │         │ standard   │         │ SPOT (taint)│
          └────────────┘         └────────────┘         └────────────┘
                    Services exposés : 192.168.1.200 – .229 (Cilium LB-IPAM)
```

### La distribution : k3s

**k3s** (CNCF) est un Kubernetes **complet et certifié**, packagé en un seul binaire, simple à installer et léger. On l'utilise avec :
- **etcd intégré** sur 3 serveurs (haute disponibilité) ;
- ses composants par défaut (Flannel, Traefik, ServiceLB) **désactivés**, remplacés par Cilium et la Gateway API, pour coller aux pratiques du marché.

> 💡 Autres choix possibles : **Talos Linux** (un OS immuable dédié à Kubernetes, sans SSH, piloté par API : excellent mais un outil de plus à apprendre), **kubeadm** (chapitre 15, plus de travail manuel), **RKE2** (version « durcie » de k3s). Rédige l'ADR de ton choix.

### L'IP virtuelle de l'API (kube-vip)

Avec 3 control planes, à quelle adresse parle kubectl ? Si on choisit `k8s-cp1` et qu'il tombe, plus d'accès. **kube-vip** fait porter une **IP virtuelle** (`.50`) par l'un des control planes ; s'il tombe, un autre la reprend en quelques secondes (élection d'un leader).

### Cilium : le réseau, la sécurité, l'exposition

**Cilium** est un CNI basé sur **eBPF** (des programmes chargés directement dans le noyau Linux, très performants). Il remplace ici plusieurs composants à la fois :

| Fonction | Sans Cilium | Avec Cilium |
|---|---|---|
| réseau des pods (CNI) | Flannel | ✅ Cilium |
| Services (répartition de charge interne) | kube-proxy (iptables) | ✅ Cilium (eBPF), plus rapide |
| IP externes des Services `LoadBalancer` | MetalLB | ✅ Cilium LB-IPAM + annonces L2 |
| Gateway API | Envoy Gateway, Traefik… | ✅ Cilium (Envoy intégré) |
| NetworkPolicies | Calico… | ✅ Cilium |
| observabilité réseau | — | ✅ **Hubble** |

**Les annonces L2** : pour qu'un appareil du réseau joigne `192.168.1.200`, quelqu'un doit répondre aux requêtes ARP (« qui a .200 ? », chapitre 04). Cilium élit un nœud qui répond : la Freebox, le Mac, etc., envoient alors le trafic vers ce nœud.

### La Gateway API

L'ancien objet `Ingress` mélangeait tout dans un seul fichier. La **Gateway API** sépare les rôles :

```
 GatewayClass  « l'implémentation » (ici : cilium)           ← fournie par la plateforme
      │
 Gateway       « un point d'entrée » : IP, ports, certificats ← géré par l'équipe plateforme
      │           (ex. gateway "internal", "admin")
 HTTPRoute     « mes routes » : nom d'hôte, chemins → Service  ← gérée par chaque équipe applicative
```

> 🏢 **Dans l'entreprise**, c'est exactement le modèle des values de déploiement : `useHTTPRoutes: true`, des gateways `internal` et `admin` dans un namespace `gateways`. Chaque appli déclare ses `HTTPRoute`, la plateforme gère les Gateways.

### cert-manager

**cert-manager** demande et renouvelle automatiquement des certificats (ACME, comme Caddy au chapitre 13), et les range dans des Secrets Kubernetes. Un `ClusterIssuer` décrit **où** demander (ici : ton step-ca) ; un `Certificate` (ou une annotation sur une Gateway) décrit **quoi** demander.

### Longhorn : le stockage persistant

Un pod qui écrit sur son disque local perd ses données s'il change de nœud. **Longhorn** crée des volumes **répliqués** sur plusieurs nœuds : si un nœud tombe, le volume est toujours disponible ailleurs.

```
 PersistentVolumeClaim « je veux 5 Go »  ──▶  StorageClass longhorn  ──▶  volume Longhorn
                                                                           ├── réplique sur k8s-w1
                                                                           └── réplique sur k8s-w2
```

### La résilience des applis

| Objet | Rôle |
|---|---|
| **PodDisruptionBudget** (PDB) | « garde toujours au moins N pods de cette appli » pendant les interruptions **volontaires** (drain, mise à jour de nœud) |
| **PriorityClass** | quand la place manque, les pods de faible priorité sont expulsés en premier |
| **topologySpreadConstraints** | répartir les pods sur plusieurs nœuds (ne pas mettre tous les œufs dans le même panier) |
| **HorizontalPodAutoscaler** (HPA) | ajuster le nombre de pods selon la charge (CPU, mémoire, métriques) |

### Les politiques d'admission

Quand on crée un objet, l'apiserver peut le soumettre à un **contrôleur d'admission** qui l'accepte, le refuse ou le modifie. Deux outils populaires :
- **OPA Gatekeeper** (utilisé dans l'entreprise) : règles écrites en **Rego**, un langage dédié.
- **Kyverno** : règles écrites en **YAML**, plus accessibles.

---

## 🛠️ Pas à pas

### Étape 1 — Les VM

```bash
# Sur la devbox
cd ~/homelab && git switch -c feat/cluster-k8s
mkdir -p infra/lab/k8s
cat > infra/lab/k8s/terragrunt.hcl <<'EOF'
include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "${get_repo_root()}/modules/vm-group"
}

inputs = {
  tags = ["lab", "k8s"]
  vms = {
    "k8s-cp1" = { node = "pve1", vm_id = 151, ip = "192.168.1.51/24", cores = 2, memory_mb = 4096, disk_gb = 30 }
    "k8s-cp2" = { node = "pve1", vm_id = 152, ip = "192.168.1.52/24", cores = 2, memory_mb = 4096, disk_gb = 30 }
    "k8s-cp3" = { node = "pve1", vm_id = 153, ip = "192.168.1.53/24", cores = 2, memory_mb = 4096, disk_gb = 30 }
    "k8s-w1"  = { node = "pve2", vm_id = 154, ip = "192.168.1.54/24", cores = 4, memory_mb = 8192, disk_gb = 30, data_disk_gb = 100 }
    "k8s-w2"  = { node = "pve2", vm_id = 155, ip = "192.168.1.55/24", cores = 4, memory_mb = 8192, disk_gb = 30, data_disk_gb = 100 }
    "k8s-w3"  = { node = "pve2", vm_id = 156, ip = "192.168.1.56/24", cores = 4, memory_mb = 8192, disk_gb = 30, data_disk_gb = 100 }
  }
}
EOF
```

Le disque de données des workers servira à Longhorn. Mets à jour l'unité `inventaire` avec trois groupes : `k8s_servers` (cp1-3), `k8s_agents_standard` (w1, w2), `k8s_agents_spot` (w3), et un groupe parent `k8s`.

```bash
cd infra/lab && terragrunt run --all apply
cd ~/homelab/ansible && ansible-playbook playbooks/site.yml --limit k8s
```

> 💡 **Ressources** : pve1 porte la devbox (8 Go), `socle-1` (3 Go) et les 3 control planes (12 Go) ; pve2 porte `stockage-1` et les 3 workers (24 Go). Éteins les VM qui ne servent pas (`legacy`, `vms-test`) avec `terragrunt destroy` : elles se recréent en une commande.

### Étape 2 — Préparer les nœuds (Ansible)

Pour les nœuds Kubernetes, le pare-feu nftables du rôle `base` gênerait Cilium : on autorise tout le trafic **entre les nœuds du cluster** et le port de l'API depuis le réseau local, et la sécurité réseau des pods sera gérée par Cilium.

```yaml
# ansible/group_vars/k8s.yml
---
base_extra_tcp_ports: [6443]
base_trusted_networks:
  - 192.168.1.50/32
  - 192.168.1.51/32
  - 192.168.1.52/32
  - 192.168.1.53/32
  - 192.168.1.54/32
  - 192.168.1.55/32
  - 192.168.1.56/32
  - 10.42.0.0/16        # réseau des pods
  - 10.43.0.0/16        # réseau des Services
```

Ajoute au modèle nftables du rôle `base` une boucle qui accepte tout depuis `base_trusted_networks` (`ip saddr {{ reseau }} accept`), et une variable par défaut `base_trusted_networks: []`. Longhorn a besoin d'**open-iscsi** sur les workers : ajoute un rôle `k8s-prep` qui installe `open-iscsi` et `nfs-common`, active `iscsid`, et monte le disque de données sur `/var/lib/longhorn` (même méthode que le rôle `stockage` du chapitre 13).

### Étape 3 — Le rôle `k3s`

```bash
cd ~/homelab/ansible/roles && ansible-galaxy role init k3s
cat > k3s/defaults/main.yml <<'EOF'
---
k3s_version: v1.34.1+k3s1             # https://github.com/k3s-io/k3s/releases
k3s_vip: 192.168.1.50
k3s_first_server: k8s-cp1
k3s_token: "{{ vault_k3s_token }}"    # défini dans group_vars/all/secrets.yml (Ansible Vault)
k3s_node_labels: []
k3s_node_taints: []
EOF
```

Génère le jeton du cluster et range-le dans le coffre :

```bash
cd ~/homelab/ansible
ansible-vault edit group_vars/all/secrets.yml
# ajoute :  vault_k3s_token: "<résultat de : openssl rand -hex 32>"
```

```bash
mkdir -p roles/k3s/templates
cat > roles/k3s/templates/config.yaml.j2 <<'EOF'
# Géré par Ansible (rôle k3s)
token: "{{ k3s_token }}"
{% if 'k8s_servers' in group_names %}
{% if inventory_hostname == k3s_first_server %}
cluster-init: true                        # le premier serveur crée le cluster etcd
{% else %}
server: https://{{ hostvars[k3s_first_server].ansible_host }}:6443
{% endif %}
tls-san:
  - {{ k3s_vip }}
  - api.k8s.lab.home.arpa
flannel-backend: none                     # Cilium fera le réseau
disable-network-policy: true
disable-kube-proxy: true                  # Cilium remplace kube-proxy
disable:
  - traefik
  - servicelb
node-taint:
  - "node-role.kubernetes.io/control-plane=true:NoSchedule"
{% else %}
server: https://{{ k3s_vip }}:6443
{% endif %}
node-ip: {{ ansible_host }}
{% if k3s_node_labels %}
node-label:
{% for label in k3s_node_labels %}
  - "{{ label }}"
{% endfor %}
{% endif %}
{% if k3s_node_taints and 'k8s_servers' not in group_names %}
node-taint:
{% for taint in k3s_node_taints %}
  - "{{ taint }}"
{% endfor %}
{% endif %}
EOF
```

```bash
cat > roles/k3s/tasks/main.yml <<'EOF'
---
- name: Dossier de configuration de k3s
  ansible.builtin.file:
    path: /etc/rancher/k3s
    state: directory
    mode: "0755"

- name: Configuration de k3s
  ansible.builtin.template:
    src: config.yaml.j2
    dest: /etc/rancher/k3s/config.yaml
    mode: "0600"

- name: Télécharger le script d'installation officiel
  ansible.builtin.get_url:
    url: https://get.k3s.io
    dest: /usr/local/bin/k3s-install.sh
    mode: "0755"

- name: Installer k3s (serveur ou agent)
  ansible.builtin.command:
    cmd: /usr/local/bin/k3s-install.sh
    creates: /usr/local/bin/k3s
  environment:
    INSTALL_K3S_VERSION: "{{ k3s_version }}"
    INSTALL_K3S_EXEC: "{{ 'server' if 'k8s_servers' in group_names else 'agent' }}"
EOF
```

Les labels et taints par groupe :

```bash
cat > group_vars/k8s_agents_standard.yml <<'EOF'
---
k3s_node_labels: ["pool=standard"]
EOF
cat > group_vars/k8s_agents_spot.yml <<'EOF'
---
k3s_node_labels: ["pool=spot"]
k3s_node_taints: ["pool=spot:NoSchedule"]
EOF
```

Le playbook `playbooks/k3s.yml`, dans le bon ordre : **premier serveur**, puis les autres serveurs, puis les agents.

```yaml
---
- name: Premier serveur
  hosts: k8s-cp1
  become: true
  roles: [k3s]

- name: Autres serveurs (un par un)
  hosts: k8s_servers:!k8s-cp1
  become: true
  serial: 1
  roles: [k3s]

- name: Agents
  hosts: k8s_agents_standard:k8s_agents_spot
  become: true
  roles: [k3s]
```

> ⚠️ Les agents rejoignent via l'IP virtuelle `.50`, qui n'existe qu'**après** l'installation de kube-vip (étape 4). Lance d'abord les deux premiers plays (`--limit k8s_servers`), fais l'étape 4, puis lance le playbook complet.

```bash
ansible-playbook playbooks/k3s.yml --limit k8s_servers
ssh sonny@192.168.1.51 'sudo k3s kubectl get nodes'
```

✅ Trois nœuds `NotReady` (pas de CNI) : c'est normal.

Récupère le kubeconfig sur la devbox :

```bash
ssh sonny@192.168.1.51 'sudo cat /etc/rancher/k3s/k3s.yaml' > ~/.kube/lab.config
sed -i 's/127.0.0.1/192.168.1.51/' ~/.kube/lab.config    # temporaire : on passera sur la VIP
chmod 600 ~/.kube/lab.config
echo 'export KUBECONFIG=~/.kube/lab.config' >> ~/homelab/.envrc && direnv allow ~/homelab
kubectl get nodes
```

### Étape 4 — L'IP virtuelle avec kube-vip

k3s applique automatiquement tout manifeste déposé dans `/var/lib/rancher/k3s/server/manifests/`. On y met kube-vip, en **DaemonSet** sur les control planes :

```bash
# Sur la devbox : générer le manifeste avec l'image officielle
KVVERSION=$(curl -s https://api.github.com/repos/kube-vip/kube-vip/releases/latest | jq -r .tag_name)
docker run --rm ghcr.io/kube-vip/kube-vip:$KVVERSION manifest daemonset \
  --interface eth0 --address 192.168.1.50 --inCluster --taint --controlplane --arp --leaderElection \
  > /tmp/kube-vip.yaml
curl -s https://kube-vip.io/manifests/rbac.yaml > /tmp/kube-vip-rbac.yaml
kubectl apply -f /tmp/kube-vip-rbac.yaml -f /tmp/kube-vip.yaml
```

> 💡 Vérifie le nom de l'interface réseau des VM (`ip -br addr` sur un nœud) : `eth0` ou `ens18`.

kube-vip ne démarre qu'une fois le réseau des pods en place… qui arrive à l'étape suivante. On y revient juste après.

### Étape 5 — Cilium (avec Helm)

**Helm** est le gestionnaire de paquets de Kubernetes ; on l'étudiera en détail au chapitre 17. Ici, on l'utilise pour installer des composants.

```bash
# Sur la devbox : installer Helm
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 -o /tmp/get-helm.sh
less /tmp/get-helm.sh && bash /tmp/get-helm.sh
helm version
```

La **Gateway API** n'est pas incluse dans Kubernetes : ses définitions (CRD) s'installent à part, **avant** Cilium :

```bash
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.3.0/standard-install.yaml
```

> 💡 Vérifie la version de la Gateway API attendue par ta version de Cilium dans la doc de Cilium (*Gateway API support*).

Les valeurs de Cilium, versionnées dans le dépôt :

```bash
mkdir -p ~/homelab/k8s/plateforme/cilium
cat > ~/homelab/k8s/plateforme/cilium/values.yaml <<'EOF'
k8sServiceHost: 192.168.1.51        # l'API (on passera sur la VIP ensuite)
k8sServicePort: 6443
kubeProxyReplacement: true          # remplace kube-proxy
ipam:
  mode: kubernetes                  # utiliser les plages de pods attribuées par Kubernetes (10.42.0.0/16)
operator:
  replicas: 2
l2announcements:
  enabled: true                     # répondre aux ARP pour les IP des Services LoadBalancer
externalIPs:
  enabled: true
gatewayAPI:
  enabled: true
hubble:
  relay:
    enabled: true
  ui:
    enabled: true
k8sClientRateLimit:
  qps: 30
  burst: 50
EOF
helm repo add cilium https://helm.cilium.io && helm repo update
helm install cilium cilium/cilium --namespace kube-system -f ~/homelab/k8s/plateforme/cilium/values.yaml
kubectl -n kube-system rollout status daemonset/cilium
kubectl get nodes
```

✅ Les nœuds passent `Ready`. kube-vip démarre à son tour :

```bash
kubectl -n kube-system get pods -l app.kubernetes.io/name=kube-vip-ds -o wide
ping -c2 192.168.1.50
```

Bascule maintenant sur la VIP : dans `~/.kube/lab.config`, remplace `192.168.1.51` par `192.168.1.50` ; dans les values de Cilium, `k8sServiceHost: 192.168.1.50` puis `helm upgrade cilium cilium/cilium -n kube-system -f …`. Puis ajoute les agents :

```bash
cd ~/homelab/ansible && ansible-playbook playbooks/k3s.yml
kubectl get nodes -L pool
```

✅ Six nœuds `Ready` ; la colonne `POOL` affiche `standard` ou `spot` pour les workers.

### Étape 6 — Les IP externes (LB-IPAM et annonces L2)

```bash
cat > ~/homelab/k8s/plateforme/cilium/ip-pool.yaml <<'EOF'
apiVersion: cilium.io/v2alpha1
kind: CiliumLoadBalancerIPPool
metadata:
  name: lab
spec:
  blocks:
    - start: 192.168.1.200
      stop: 192.168.1.229
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: lab
spec:
  loadBalancerIPs: true
  interfaces:
    - ^eth[0-9]+          # adapte si l'interface s'appelle ens18
  nodeSelector:
    matchExpressions:
      - key: node-role.kubernetes.io/control-plane
        operator: DoesNotExist
EOF
kubectl apply -f ~/homelab/k8s/plateforme/cilium/ip-pool.yaml
```

> 💡 Les versions d'API (`v2alpha1`) des objets Cilium évoluent : vérifie avec `kubectl api-resources | grep -i cilium`.

### Étape 7 — Le DNS des services Kubernetes

Les services du cluster auront des noms en `*.k8s.lab.home.arpa`, qui pointeront vers la Gateway (IP `192.168.1.200`). Dans AdGuard : *Filtres → Réécritures DNS* → ajouter `*.k8s.lab.home.arpa` → `192.168.1.200`. (La règle la plus précise l'emporte sur `*.lab.home.arpa`.)

```bash
dig +short test.k8s.lab.home.arpa      # 192.168.1.200
```

> 💡 Alternative : **external-dns**, qui crée automatiquement un enregistrement DNS pour chaque `HTTPRoute`. AdGuard n'a pas de fournisseur officiel (il existe un *webhook* communautaire) ; le joker suffit pour le lab. external-dns est très utilisé avec les DNS des clouds (Cloud DNS, Route 53) : à connaître.

### Étape 8 — cert-manager, branché sur step-ca

```bash
helm repo add jetstack https://charts.jetstack.io && helm repo update
helm install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --set crds.enabled=true \
  --set config.apiVersion=controller.config.cert-manager.io/v1alpha1 \
  --set config.kind=ControllerConfiguration \
  --set config.enableGatewayAPI=true
```

Le `ClusterIssuer` : il doit faire confiance à la racine de ton step-ca (`caBundle`, en base64) :

```bash
CA=$(base64 -w0 ~/homelab/docs/pki/root_ca.crt)
mkdir -p ~/homelab/k8s/plateforme/cert-manager
cat > ~/homelab/k8s/plateforme/cert-manager/clusterissuer.yaml <<EOF
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: step-ca
spec:
  acme:
    server: https://step.lab.home.arpa:9000/acme/acme/directory
    caBundle: ${CA}
    privateKeySecretRef:
      name: step-ca-compte
    solvers:
      - http01:
          gatewayHTTPRoute:
            parentRefs:
              - name: internal
                namespace: gateways
                kind: Gateway
EOF
kubectl apply -f ~/homelab/k8s/plateforme/cert-manager/clusterissuer.yaml
kubectl get clusterissuer step-ca
```

✅ `READY: True`.

### Étape 9 — Les Gateways `internal` et `admin`

Comme dans l'entreprise : un namespace `gateways`, une Gateway par usage.

```bash
mkdir -p ~/homelab/k8s/plateforme/gateways
cat > ~/homelab/k8s/plateforme/gateways/gateways.yaml <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: gateways
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: internal
  namespace: gateways
  annotations:
    cert-manager.io/cluster-issuer: step-ca     # cert-manager crée les certificats des listeners
spec:
  gatewayClassName: cilium
  addresses:
    - type: IPAddress
      value: 192.168.1.200
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces: { from: All }
    - name: liens
      protocol: HTTPS
      port: 443
      hostname: liens.k8s.lab.home.arpa
      tls:
        mode: Terminate
        certificateRefs:
          - name: liens-tls
      allowedRoutes:
        namespaces: { from: All }
    - name: hello
      protocol: HTTPS
      port: 443
      hostname: hello.k8s.lab.home.arpa
      tls:
        mode: Terminate
        certificateRefs:
          - name: hello-tls
      allowedRoutes:
        namespaces: { from: All }
EOF
kubectl apply -f ~/homelab/k8s/plateforme/gateways/gateways.yaml
kubectl -n gateways get gateway internal
kubectl -n gateways get certificate
```

✅ La Gateway a l'adresse `192.168.1.200` et `PROGRAMMED: True` ; les certificats passent `READY: True` au bout d'une minute.

> 💡 Ajoute de la même façon une Gateway `admin` (IP `.201`, pour Grafana, Argo CD, Hubble…) avec une réécriture DNS `*.admin.k8s.lab.home.arpa` → `.201`.

### Étape 10 — Une appli de test : `hello`, avec spot, PDB et HPA

L'image `hello-go` poussée dans Zot au chapitre 13.

```bash
mkdir -p ~/homelab/k8s/apps/hello
cat > ~/homelab/k8s/apps/hello/hello.yaml <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: hello
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: hello
  namespace: hello
spec:
  replicas: 3
  selector:
    matchLabels: { app: hello }
  template:
    metadata:
      labels: { app: hello }
    spec:
      # Préférer les nœuds spot (moins chers), mais accepter les nœuds standard
      tolerations:
        - { key: pool, operator: Equal, value: spot, effect: NoSchedule }
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference:
                matchExpressions: [{ key: pool, operator: In, values: [spot] }]
      # Ne pas mettre toutes les copies sur le même nœud
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels: { app: hello }
      containers:
        - name: hello
          image: registre.lab.home.arpa/exemples/hello-go:1.0
          ports: [{ containerPort: 8080 }]
          resources:
            requests: { cpu: 50m, memory: 32Mi }
            limits:   { cpu: 500m, memory: 64Mi }
          readinessProbe: { httpGet: { path: /healthz, port: 8080 } }
          livenessProbe:  { httpGet: { path: /healthz, port: 8080 }, initialDelaySeconds: 5 }
---
apiVersion: v1
kind: Service
metadata:
  name: hello
  namespace: hello
spec:
  selector: { app: hello }
  ports: [{ port: 80, targetPort: 8080 }]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: hello
  namespace: hello
spec:
  parentRefs:
    - { name: internal, namespace: gateways, sectionName: hello }
  hostnames: [hello.k8s.lab.home.arpa]
  rules:
    - backendRefs: [{ name: hello, port: 80 }]
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: hello
  namespace: hello
spec:
  minAvailable: 2
  selector:
    matchLabels: { app: hello }
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: hello
  namespace: hello
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: hello }
  minReplicas: 3
  maxReplicas: 10
  metrics:
    - type: Resource
      resource:
        name: cpu
        target: { type: Utilization, averageUtilization: 60 }
EOF
kubectl apply -f ~/homelab/k8s/apps/hello/hello.yaml
kubectl -n hello get pods -o wide
curl https://hello.k8s.lab.home.arpa
```

✅ Réponse `Bonjour depuis hello-…` en **HTTPS valide**, sans `-k`. Les pods sont majoritairement sur `k8s-w3` (spot), avec au moins un ailleurs grâce à la contrainte de répartition.

> 💡 Pour que les nœuds puissent tirer des images de `registre.lab.home.arpa`, ils doivent faire confiance à la racine du lab : c'est le cas si le rôle `base` distribue la racine (chapitre 13) **et** que containerd a été redémarré après.

### Étape 11 — Longhorn

```bash
helm repo add longhorn https://charts.longhorn.io && helm repo update
helm install longhorn longhorn/longhorn -n longhorn-system --create-namespace \
  --set defaultSettings.defaultDataPath=/var/lib/longhorn \
  --set persistence.defaultClassReplicaCount=2 \
  --set defaultSettings.createDefaultDiskLabeledNodes=false
kubectl -n longhorn-system rollout status deploy/longhorn-driver-deployer
kubectl get storageclass
```

✅ Une StorageClass `longhorn (default)`. Teste avec un PVC et un pod qui écrit dedans, puis supprime le pod et recrée-le sur un autre nœud : les données sont toujours là.

### Étape 12 — RBAC : un utilisateur « développeur »

```bash
cat > ~/homelab/k8s/plateforme/rbac-dev.yaml <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dev
  namespace: hello
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: dev-edit
  namespace: hello
subjects:
  - kind: ServiceAccount
    name: dev
    namespace: hello
roleRef:
  kind: ClusterRole
  name: edit                # rôle prédéfini : tout gérer dans le namespace, sauf les droits
  apiGroup: rbac.authorization.k8s.io
EOF
kubectl apply -f ~/homelab/k8s/plateforme/rbac-dev.yaml
kubectl auth can-i delete pods -n hello --as=system:serviceaccount:hello:dev     # yes
kubectl auth can-i delete pods -n kube-system --as=system:serviceaccount:hello:dev  # no
kubectl auth can-i create rolebindings -n hello --as=system:serviceaccount:hello:dev  # no
```

> 💡 `kubectl auth can-i … --as=…` est l'outil pour **vérifier** des droits sans se connecter avec le compte. Le principe : **Role/ClusterRole** = un ensemble de droits ; **RoleBinding** = « tel sujet a tel rôle dans tel namespace ».

### Étape 13 — Politiques : Gatekeeper puis Kyverno

**Gatekeeper** (miroir de l'entreprise) :

```bash
helm repo add gatekeeper https://open-policy-agent.github.io/gatekeeper/charts && helm repo update
helm install gatekeeper gatekeeper/gatekeeper -n gatekeeper-system --create-namespace
# un modèle de contrainte prêt à l'emploi, issu de la bibliothèque officielle
kubectl apply -f https://raw.githubusercontent.com/open-policy-agent/gatekeeper-library/master/library/general/requiredlabels/template.yaml
cat <<'EOF' | kubectl apply -f -
apiVersion: constraints.gatekeeper.sh/v1beta1
kind: K8sRequiredLabels
metadata:
  name: deploiements-avec-equipe
spec:
  match:
    kinds: [{ apiGroups: ["apps"], kinds: ["Deployment"] }]
    namespaces: ["hello"]
  parameters:
    labels: [{ key: equipe }]
EOF
kubectl -n hello create deployment test --image=nginx    # refusé : label "equipe" manquant
```

Lis le modèle (`template.yaml`) : la règle est écrite en **Rego**. Puis désinstalle Gatekeeper (`helm uninstall gatekeeper -n gatekeeper-system`) et fais la même chose avec **Kyverno** :

```bash
helm repo add kyverno https://kyverno.github.io/kyverno/ && helm repo update
helm install kyverno kyverno/kyverno -n kyverno --create-namespace
cat <<'EOF' | kubectl apply -f -
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: label-equipe-obligatoire
spec:
  validationFailureAction: Enforce
  rules:
    - name: exiger-equipe
      match:
        any:
          - resources:
              kinds: [Deployment]
              namespaces: [hello]
      validate:
        message: "Le label 'equipe' est obligatoire."
        pattern:
          metadata:
            labels:
              equipe: "?*"
EOF
kubectl -n hello create deployment test --image=nginx    # refusé, avec le message
```

Rédige `docs/adr/0006-gatekeeper-ou-kyverno.md`. On garde **Kyverno** pour la suite (vérification des signatures d'images au chapitre 20).

### Étape 14 — Tout versionner

Toutes les commandes `helm install` de ce chapitre doivent être reproductibles : range chaque fichier de valeurs dans `k8s/plateforme/<composant>/values.yaml`, et écris un script `scripts/plateforme-install.sh` (ou des cibles Makefile) qui les rejoue dans l'ordre. Au chapitre 19, **Argo CD** remplacera ce script.

---

## 🔴 Et OpenShift ?

**OpenShift** (Red Hat) est une distribution Kubernetes « tout compris », très présente dans les banques, assurances, administrations et grandes ESN. Si tu maîtrises Kubernetes, tu maîtrises 80 % d'OpenShift ; voici les 20 % qui changent :

| Kubernetes « standard » | OpenShift | Remarque |
|---|---|---|
| `kubectl` | `oc` (compatible kubectl, plus des commandes en plus) | `oc login`, `oc new-app`, `oc adm` |
| Namespace | **Project** | un namespace avec des métadonnées et des droits par défaut |
| Ingress / Gateway API | **Route** (historique), Gateway API (récent) | les Routes précèdent l'Ingress, avec TLS intégré |
| Pod Security Standards | **SecurityContextConstraints (SCC)** | par défaut, les conteneurs tournent avec un **UID aléatoire non-root** : beaucoup d'images Docker Hub échouent (celles qui supposent root) |
| Helm, manifests | + **Operators** via **OLM** (OperatorHub) | installation et cycle de vie des composants par des opérateurs |
| registre externe | **registre intégré** + **ImageStreams** | des « pointeurs » d'images qui peuvent déclencher des redéploiements |
| CI externe | **OpenShift Pipelines** (= **Tekton** !), OpenShift GitOps (= **Argo CD**) | tu les verras aux chapitres 18 et 19 |
| construction d'images | **Source-to-Image (S2I)**, BuildConfig | construire une image depuis le code source sans Dockerfile |
| interface | **console web** très complète | |

**Pour pratiquer gratuitement** : le **Red Hat Developer Sandbox** (gratuit, avec un compte Red Hat, cluster OpenShift partagé pendant 30 jours renouvelables) suffit pour découvrir `oc`, les Projects, les Routes et les SCC. **OpenShift Local** (anciennement CRC) tourne sur une machine, mais demande ~10–16 Go de RAM : possible sur le Geekom pour une session.

**Exercice** : déploie l'image `hello-go` sur le Developer Sandbox avec `oc new-app`, expose-la avec `oc expose` (une Route), et note ce qui diffère. Essaie ensuite une image qui tourne en root (`nginx:latest`) : observe l'erreur liée aux SCC, et corrige avec `nginxinc/nginx-unprivileged`.

---

## 💥 On casse

<details>
<summary>1. Le nœud spot disparaît pendant le trafic</summary>

- Lance une boucle `while true; do curl -s -o /dev/null -w "%{http_code} " https://hello.k8s.lab.home.arpa; sleep 0.5; done`.
- Éteins brutalement `k8s-w3` : `ssh pve2 qm stop 156`.
- Les pods sur `k8s-w3` deviennent injoignables ; la readiness et Cilium retirent leurs endpoints : quelques erreurs au plus, puis tout le trafic va aux pods restants (grâce à la répartition, il y en a ailleurs). Au bout de 5 minutes, les pods perdus sont recréés sur les nœuds standard (la toleration le permet).
- C'est **exactement** ce qui arrive quand GCP reprend un nœud spot. Rallume : `ssh pve2 qm start 156`.

</details>

<details>
<summary>2. Un, puis deux control planes tombent</summary>

- Éteins `k8s-cp1` : la VIP passe sur un autre nœud (`ping 192.168.1.50` : une ou deux pertes), `kubectl` continue de fonctionner.
- Éteins aussi `k8s-cp2` : etcd n'a plus que 1 membre sur 3, **plus de quorum** (chapitre 08) : `kubectl` échoue (`etcdserver: request timed out`). Les applis **continuent de tourner** (le trafic passe), mais on ne peut plus rien changer.
- Rallume les deux.

</details>

<details>
<summary>3. Le drain bloqué par un PDB</summary>

- `kubectl scale deployment hello -n hello --replicas=2` (avec `minAvailable: 2`).
- `kubectl drain k8s-w1 --ignore-daemonsets` : le drain **attend** indéfiniment (`Cannot evict pod as it would violate the pod's disruption budget`).
- Leçon : un PDB trop strict bloque la maintenance. Remets 3 réplicas : le drain passe.

</details>

<details>
<summary>4. Une NetworkPolicy qui coupe tout</summary>

- Applique une politique « tout refuser » dans le namespace `hello` : `kubectl apply -f -` avec un `NetworkPolicy` vide (`podSelector: {}`, `policyTypes: [Ingress]`).
- `curl https://hello.k8s.lab.home.arpa` échoue (la Gateway ne joint plus les pods).
- Diagnostic avec **Hubble** : `cilium hubble port-forward &` puis `hubble observe -n hello --verdict DROPPED` (installe la CLI `hubble`). Tu vois exactement les flux refusés.
- Ajoute une règle qui autorise le trafic venant de la Gateway, puis supprime la politique.

</details>

---

## ❓ Questions de compréhension

1. À quoi sert l'IP virtuelle de l'API, et que se passe-t-il si le nœud qui la porte tombe ?
2. Quels composants Cilium remplace-t-il dans ce cluster ?
3. Pourquoi la Gateway API sépare-t-elle `Gateway` et `HTTPRoute` ?
4. Pourquoi 3 control planes sur le **même** nœud Proxmox ne protègent-ils pas de tout ?
5. Quelle est la différence entre un PDB et une PriorityClass ?
6. Une image tourne parfaitement sur k3s mais échoue sur OpenShift avec « permission denied ». Pourquoi, probablement ?

<details>
<summary>Réponses</summary>

1. À joindre l'API par une adresse unique, indépendante du control plane qui la porte. Si ce nœud tombe, un autre est élu et reprend l'IP en quelques secondes.
2. Le CNI (Flannel), kube-proxy, le fournisseur d'IP externes (MetalLB/ServiceLB), le contrôleur d'entrée (Traefik) via la Gateway API, et il apporte les NetworkPolicies et Hubble.
3. Pour séparer les responsabilités : la plateforme gère les points d'entrée (IP, ports, certificats), chaque équipe gère ses routes sans pouvoir casser celles des autres.
4. Parce que si **pve1** tombe, les 3 control planes tombent ensemble : etcd perd tout son quorum. Il faudrait répartir les control planes sur 3 machines physiques.
5. Le PDB protège contre les interruptions **volontaires** (drain) en garantissant un minimum de pods ; la PriorityClass décide **qui est expulsé** quand les ressources manquent.
6. OpenShift lance les conteneurs avec un **UID aléatoire non-root** (SCC `restricted`) ; une image qui suppose être root (écrire dans `/var/run`, écouter sur le port 80…) échoue.

</details>

## 📝 Journal

Le schéma de ton cluster, le rôle de chaque composant (kube-vip, Cilium, cert-manager, Longhorn, Kyverno), et ton ADR sur la distribution.

## 📚 Doc officielle

- k3s — haute disponibilité avec etcd intégré : https://docs.k3s.io/datastore/ha-embedded
- kube-vip : https://kube-vip.io/docs/
- Cilium — remplacement de kube-proxy, LB-IPAM, L2, Gateway API : https://docs.cilium.io
- Gateway API : https://gateway-api.sigs.k8s.io
- cert-manager — ACME et Gateway API : https://cert-manager.io/docs/
- Longhorn : https://longhorn.io/docs/
- RBAC : https://kubernetes.io/docs/reference/access-authn-authz/rbac/
- Gatekeeper : https://open-policy-agent.github.io/gatekeeper/website/docs/ · Kyverno : https://kyverno.io/docs/
- OpenShift : https://docs.openshift.com · Developer Sandbox : https://developers.redhat.com/developer-sandbox
