# 24 — Le cloud sans payer : identité, concepts cloud et émulation

> **Machines** : cluster k8s, devbox · **Durée** : 12–15 h · **Prérequis** : 13, 20 · **Piste** : 🏢 miroir (GCP) + 🅱 marché (AWS, Azure)

## 🎯 Objectif

Les offres d'emploi demandent un cloud public (Azure, AWS, GCP). On reste **100 % gratuit** : on ne peut pas utiliser les vrais clouds, mais on peut :
1. comprendre leurs **concepts communs** et savoir **traduire** de l'un à l'autre ;
2. monter l'**identité** comme dans le cloud : authentification unique (SSO) avec **Keycloak**, identités de charges de travail ;
3. apprendre les **API** d'AWS avec **LocalStack**, et du stockage Azure avec **Azurite**, pilotées par **Terraform** ;
4. faire du **FinOps** : savoir ce que coûte chaque appli.

La limite est assumée : rien ne remplace un vrai IAM ou un vrai réseau cloud. C'est là que la **lecture des dépôts de l'entreprise** (GCP) prend le relais.

---

## 🧠 Les notions

### La table de traduction des clouds

| Concept | GCP (entreprise) | AWS | Azure | Dans ton lab |
|---|---|---|---|---|
| Organisation des ressources | Organisation → Dossiers → **Projets** | Organisation → **Comptes** | Tenant → Abonnements → **Groupes de ressources** | cluster Proxmox, namespaces |
| Identité et droits | **IAM** (rôles sur des ressources) | **IAM** (politiques JSON) | **Entra ID** + RBAC | Keycloak, RBAC k8s, rôles Proxmox |
| Comptes de machines | **Service Accounts** | **IAM Roles** | **Managed Identities** | ServiceAccounts k8s, jetons Proxmox |
| Identité des pods | **Workload Identity** | **IRSA / Pod Identity** | **Workload Identity** | auth Kubernetes de Vault |
| Réseau | **VPC** (global), sous-réseaux, règles de pare-feu | **VPC** (régional), Security Groups | **VNet**, NSG | `vmbr0`, nftables, NetworkPolicies |
| VM | Compute Engine | EC2 | Virtual Machines | Proxmox + Terraform |
| Kubernetes managé | **GKE** | EKS | AKS | k3s |
| Stockage objet | **GCS** | **S3** | Blob Storage | Garage |
| Registre d'images | **Artifact Registry** | ECR | ACR | Zot |
| Files de messages | **Pub/Sub** | SQS / SNS | Service Bus | RabbitMQ |
| Secrets | Secret Manager | Secrets Manager | Key Vault | Vault |
| DNS | Cloud DNS | Route 53 | Azure DNS | AdGuard |
| Supervision | Cloud Monitoring | CloudWatch | Azure Monitor | Prometheus, Grafana |
| IaC native | — (Terraform) | CloudFormation | ARM / **Bicep** | Terraform |

> 💡 Savoir **traduire** un concept d'un cloud à l'autre, c'est ce qu'on attend d'un DevOps confirmé. Les noms changent, les principes (moindre privilège, identité des charges, réseau privé, stockage objet) restent.

### L'identité : OIDC et le SSO

**OIDC** (*OpenID Connect*) est le protocole standard d'authentification moderne (« Se connecter avec Google »). Un **fournisseur d'identité** (Keycloak, Entra ID, Google…) authentifie l'utilisateur et délivre un **jeton** signé (JWT) contenant son identité et ses **groupes** ; les applications font confiance à ce jeton.

```
 Toi ──▶ Grafana : « je veux entrer »
          Grafana ──▶ redirige vers Keycloak
 Toi ──▶ Keycloak : identifiant + mot de passe (+ 2FA)
          Keycloak ──▶ redirige vers Grafana avec un jeton { user: sonny, groups: [admins] }
          Grafana vérifie la signature du jeton, et donne les droits du groupe « admins »
```

Un seul compte pour **tous** les outils, des droits pilotés par les **groupes**, et la révocation d'un accès en un point unique.

### Workload Identity : des identités sans clés

Le **problème** : un pod qui doit accéder à un service cloud a besoin d'identifiants. Une clé stockée dans un Secret peut fuir, et dure des années.
La **solution** (Workload Identity, IRSA…) : le pod présente le **jeton de son ServiceAccount Kubernetes** (signé par le cluster) ; le cloud, qui fait confiance au cluster, l'échange contre des identifiants **temporaires**. **Aucune clé stockée.**

C'est exactement ce que tu as fait avec Vault au chapitre 20 (auth Kubernetes) : ESO présente son jeton de ServiceAccount et reçoit un accès limité et temporaire.

> 🏢 **Dans l'entreprise** : les charges de travail sur GKE utilisent des Service Accounts GCP (il y a même une option pour l'activer dans les valeurs de déploiement), et des outils gèrent les rôles IAM (fabriques de projets et de rôles en Terraform).

### FinOps

Dans le cloud, chaque ressource coûte. Le **FinOps** consiste à rendre ces coûts **visibles** (qui consomme quoi), **attribués** (par équipe, par appli), et **optimisés** (nœuds spot, bon dimensionnement, extinction de ce qui ne sert pas).

---

## 🛠️ Pas à pas

### Étape 1 — Keycloak

```bash
# Keycloak a besoin d'une base : un petit cluster CloudNativePG (chapitre 21)
kubectl create namespace identite
cat <<'EOF' | kubectl apply -f -
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: { name: keycloak-pg, namespace: identite }
spec:
  instances: 2
  storage: { storageClass: longhorn, size: 2Gi }
  bootstrap: { initdb: { database: keycloak, owner: keycloak } }
EOF
```

Déploie Keycloak avec l'**opérateur Keycloak** (officiel) :

```bash
V=$(curl -s https://api.github.com/repos/keycloak/keycloak/releases/latest | jq -r .tag_name)
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/${V}/kubernetes/keycloaks.k8s.keycloak.org-v1.yml
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/${V}/kubernetes/keycloakrealmimports.k8s.keycloak.org-v1.yml
kubectl -n identite apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/${V}/kubernetes/kubernetes.yml
```

```yaml
apiVersion: k8s.keycloak.org/v2alpha1
kind: Keycloak
metadata: { name: keycloak, namespace: identite }
spec:
  instances: 1
  db:
    vendor: postgres
    host: keycloak-pg-rw
    database: keycloak
    usernameSecret: { name: keycloak-pg-app, key: username }
    passwordSecret: { name: keycloak-pg-app, key: password }
  http:
    httpEnabled: true                   # TLS terminé par la Gateway
  hostname:
    hostname: https://sso.admin.k8s.lab.home.arpa
  proxy:
    headers: xforwarded
```

Expose-le (`sso.admin.k8s.lab.home.arpa`). Récupère le mot de passe administrateur initial (`kubectl -n identite get secret keycloak-initial-admin -o jsonpath='{.data.password}' | base64 -d`) et, dans la console :
1. crée un **realm** `lab` ;
2. crée les **groupes** `admins` et `devs` ;
3. crée ton utilisateur, mets-le dans `admins`, active l'**authentification à deux facteurs** (OTP) ;
4. dans *Client scopes*, ajoute un *mapper* **Group Membership** (nom de claim `groups`, sans chemin complet) au scope `profile` : les jetons contiendront tes groupes.

> 💡 Exporte ensuite la configuration du realm et fais-la gérer par un `KeycloakRealmImport` versionné (ou par le **provider Terraform Keycloak**) : la configuration de l'identité aussi doit être du code.

### Étape 2 — Le SSO partout

Pour chaque outil, un **client** OIDC dans Keycloak (*Clients → Create client*, type *OpenID Connect*, *Client authentication* activée, URL de redirection de l'outil) :

| Outil | URL de redirection | Configuration côté outil |
|---|---|---|
| **Grafana** | `https://grafana.admin.k8s.lab.home.arpa/login/generic_oauth` | valeurs du chart : `grafana.ini.auth.generic_oauth` (+ `role_attribute_path: contains(groups[*], 'admins') && 'Admin' \|\| 'Viewer'`) |
| **Argo CD** | `https://argocd.admin.k8s.lab.home.arpa/auth/callback` | `configs.cm.oidc.config` + `configs.rbac` (`g, admins, role:admin`) |
| **Forgejo** | `https://forge.lab.home.arpa/user/oauth2/keycloak/callback` | *Administration → Sources d'authentification → OAuth2 → OpenID Connect* |
| **Vault** | `https://vault.admin.k8s.lab.home.arpa/ui/vault/auth/oidc/oidc/callback` | `vault auth enable oidc` + un rôle qui associe le groupe `admins` à une politique |
| **Proxmox** | `https://pve1.lab.home.arpa:8006` | *Datacenter → Permissions → Realms → Add → OpenID Connect* |

Exemple pour Vault :

```bash
vault auth enable oidc
vault write auth/oidc/config \
  oidc_discovery_url="https://sso.admin.k8s.lab.home.arpa/realms/lab" \
  oidc_client_id="vault" oidc_client_secret="<secret du client>" \
  default_role="admin"
vault write auth/oidc/role/admin \
  bound_audiences="vault" user_claim="sub" groups_claim="groups" \
  allowed_redirect_uris="https://vault.admin.k8s.lab.home.arpa/ui/vault/auth/oidc/oidc/callback" \
  policies="admin" bound_claims='{"groups":["admins"]}'
```

✅ Un seul compte, avec 2FA, pour Grafana, Argo CD, Forgejo, Vault et Proxmox. Retirer ton utilisateur du groupe `admins` retire tes droits partout (au plus tard à l'expiration des jetons).

> ⚠️ **Garde un accès de secours** (*break glass*) sur chaque outil : le compte `admin` local de Grafana, `root@pam` de Proxmox, le jeton root de Vault (dans ton gestionnaire de mots de passe). Si Keycloak tombe, c'est ce qui te permet de réparer. Teste-les une fois par trimestre.

### Étape 3 — kubectl avec ton identité Keycloak

L'apiserver de k3s peut faire confiance à Keycloak : ajoute à la configuration des serveurs (rôle Ansible `k3s`) :

```yaml
kube-apiserver-arg:
  - "oidc-issuer-url=https://sso.admin.k8s.lab.home.arpa/realms/lab"
  - "oidc-client-id=kubernetes"
  - "oidc-username-claim=preferred_username"
  - "oidc-groups-claim=groups"
  - "oidc-ca-file=/usr/local/share/ca-certificates/lab-home-ca.crt"
```

Côté client, le plugin **kubelogin** (`kubectl krew install oidc-login`) ouvre le navigateur pour s'authentifier. Un `ClusterRoleBinding` donne `cluster-admin` au groupe `admins`, et un `RoleBinding` donne `edit` au groupe `devs` sur `liens-dev` seulement. Tu n'utilises plus le kubeconfig administrateur au quotidien : il devient ton accès de secours.

### Étape 4 — AWS avec LocalStack

**LocalStack** (édition communautaire gratuite) émule les API d'AWS en local : S3, SQS, SNS, DynamoDB, IAM, Lambda, Secrets Manager…

```bash
# Sur la devbox
docker run -d --name localstack -p 4566:4566 -v /var/run/docker.sock:/var/run/docker.sock localstack/localstack
pipx install awscli-local[ver1]          # la commande "awslocal" : la CLI AWS pointée sur LocalStack
awslocal s3 mb s3://test && awslocal s3 ls
```

Du Terraform pour AWS, pointé sur LocalStack :

```bash
mkdir -p ~/homelab/terraform/aws-localstack && cd ~/homelab/terraform/aws-localstack
cat > main.tf <<'EOF'
terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.0" }
  }
}

provider "aws" {
  region                      = "eu-west-3"          # Paris
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  s3_use_path_style           = true
  endpoints {
    s3       = "http://localhost:4566"
    sqs      = "http://localhost:4566"
    iam      = "http://localhost:4566"
    dynamodb = "http://localhost:4566"
  }
}

# Un bucket pour les exports de statistiques
resource "aws_s3_bucket" "exports" {
  bucket = "liens-exports"
}

resource "aws_s3_bucket_versioning" "exports" {
  bucket = aws_s3_bucket.exports.id
  versioning_configuration { status = "Enabled" }
}

# Une file SQS (l'équivalent AWS de la file "clics"), avec une file de lettres mortes
resource "aws_sqs_queue" "clics_dlq" {
  name = "liens-clics-dlq"
}

resource "aws_sqs_queue" "clics" {
  name = "liens-clics"
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.clics_dlq.arn
    maxReceiveCount     = 3
  })
}

# Un rôle IAM avec une politique de moindre privilège : lire la file et écrire dans le bucket
resource "aws_iam_role" "worker" {
  name = "liens-worker"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy" "worker" {
  role = aws_iam_role.worker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage"], Resource = aws_sqs_queue.clics.arn },
      { Effect = "Allow", Action = ["s3:PutObject"], Resource = "${aws_s3_bucket.exports.arn}/*" },
    ]
  })
}
EOF
tofu init && tofu apply
awslocal sqs list-queues
checkov -d . --quiet                     # l'analyse de sécurité marche aussi sur du Terraform AWS
```

Lis attentivement la **politique IAM** : actions précises, ressources précises (ARN). C'est le cœur du travail sur AWS. Exercice : ajoute une politique trop large (`"Action": "*"`, `"Resource": "*"`) et vois Checkov la signaler.

> 💡 Ce que LocalStack ne t'apprend **pas** : le vrai réseau AWS (VPC, sous-réseaux, routage), EKS (dans l'édition gratuite), la facturation, les quotas, les vraies latences. Lis la documentation de ces services : l'IaC reste la même.

### Étape 5 — Azure avec Azurite (stockage) et la lecture de Bicep

**Azurite** émule le stockage Azure (Blob, Queue, Table) :

```bash
docker run -d --name azurite -p 10000:10000 -p 10001:10001 mcr.microsoft.com/azure-storage/azurite
```

Utilise-le avec le SDK Python Azure (`azure-storage-blob`) pour écrire un export de statistiques dans un conteneur Blob : la même fonction que l'export S3, avec l'API Azure. Puis lis un exemple de template **Bicep** (le langage d'IaC natif d'Azure) dans la documentation Microsoft, et traduis-le mentalement en Terraform (provider `azurerm`) : ressource, paramètres, sorties. Les offres « Azure DevOps » demandent souvent les deux.

### Étape 6 — GCP : les émulateurs et la lecture des dépôts de l'entreprise

```bash
# Émulateur Pub/Sub officiel
docker run -d --name pubsub -p 8085:8085 gcr.io/google.com/cloudsdktool/google-cloud-cli:emulators \
  gcloud beta emulators pubsub start --host-port=0.0.0.0:8085
# Émulateur GCS
docker run -d --name gcs -p 4443:4443 fsouza/fake-gcs-server -scheme http
```

Exercice : adapte le notifier pour publier aussi dans Pub/Sub émulé (`PUBSUB_EMULATOR_HOST=localhost:8085`, bibliothèque `@google-cloud/pubsub`).

Puis, **en lecture et en privé**, étudie l'organisation GCP de l'entreprise dans ses dépôts d'infrastructure : comment les projets sont créés (fabrique de projets), comment les rôles IAM sont attribués (fabrique de rôles), comment les clusters GKE et leurs node pools sont décrits, comment fonctionne l'identité des charges de travail. Fais-en un schéma dans tes notes privées.

### Étape 7 — FinOps avec OpenCost

```bash
helm repo add opencost https://opencost.github.io/opencost-helm-chart && helm repo update
helm install opencost opencost/opencost -n opencost --create-namespace \
  --set opencost.prometheus.internal.serviceName=kps-kube-prometheus-stack-prometheus \
  --set opencost.prometheus.internal.namespaceName=observabilite \
  --set opencost.prometheus.internal.port=9090
```

OpenCost estime le coût de chaque namespace, déploiement et pod à partir des ressources consommées et d'un **prix unitaire** (CPU/heure, Go de RAM/heure) que tu configures : prends par exemple les prix d'une VM e2 de GCP, pour estimer ce que coûterait le lab dans le cloud de l'entreprise.

Exercices :
1. Quel namespace « coûte » le plus ? Pourquoi ?
2. Compare les **requests** et la **consommation réelle** (tableau de bord Grafana *Kubernetes / Compute Resources / Namespace*) : quelles applis sont **surdimensionnées** ? Ajuste leurs requests.
3. Ajoute des **ResourceQuotas** par namespace (`liens-dev` : 4 CPU, 8 Gi maximum en requests) : un dépassement est refusé à la création.
4. Estime le gain mensuel si les workers de `liens-dev` tournaient sur des nœuds spot (environ 60–80 % moins chers chez les trois clouds).

---

## 💥 On casse

<details>
<summary>1. Keycloak tombe</summary>

- `kubectl -n identite scale keycloak keycloak --replicas=0` (ou arrête le pod).
- Qui peut encore se connecter, et à quoi ? Les sessions déjà ouvertes durent jusqu'à l'expiration de leurs jetons ; les nouvelles connexions SSO échouent.
- Utilise tes accès de secours. Écris `docs/runbooks/keycloak-indisponible.md`.

</details>

<details>
<summary>2. Un utilisateur retiré du groupe admins</summary>

- Retire-toi du groupe `admins`, puis reconnecte-toi à Grafana et Argo CD : tu n'es plus qu'en lecture.
- Combien de temps une **session déjà ouverte** garde-t-elle ses droits ? (Durée de vie des jetons d'accès, réglable dans le realm.) Compromis sécurité / confort.

</details>

<details>
<summary>3. Une politique IAM trop large</summary>

- Dans le Terraform LocalStack, remplace la politique du worker par `Action: "*"`, `Resource: "*"`.
- `checkov` le signale (et `tflint` avec les règles AWS). Leçon : le moindre privilège se **vérifie automatiquement** dans la CI.

</details>

---

## ❓ Questions de compréhension

1. Traduis « Service Account GCP » en AWS et en Azure.
2. Que contient un jeton OIDC, et pourquoi l'application peut-elle lui faire confiance ?
3. Quel problème résout Workload Identity ?
4. Pourquoi garder des accès de secours locaux quand on a un SSO ?
5. Cite deux choses que LocalStack ne peut pas t'apprendre sur AWS.
6. Une appli demande 2 CPU en requests et en utilise 0,2. Quel est le problème, côté FinOps ?

<details>
<summary>Réponses</summary>

1. AWS : un **IAM Role** (assumé par une ressource) ; Azure : une **Managed Identity**.
2. L'identité de l'utilisateur, ses groupes, l'émetteur, l'audience, la date d'expiration ; il est **signé** par le fournisseur d'identité, dont l'application connaît la clé publique (publiée à une adresse standard).
3. Donner des droits cloud à un pod **sans stocker de clé** : le pod présente le jeton de son ServiceAccount, échangé contre des identifiants temporaires.
4. Parce que le SSO est un **point unique de défaillance** : s'il tombe ou est mal configuré, il faut pouvoir entrer quand même pour réparer.
5. Par exemple : le vrai réseau (VPC, routage, latences), la facturation et les quotas, EKS dans l'édition gratuite, le comportement réel des pannes de zone.
6. Le scheduler **réserve** 2 CPU sur un nœud : ces 1,8 CPU inutilisés sont payés pour rien et empêchent d'autres pods d'être placés. Il faut ajuster les requests à la consommation réelle (avec une marge).

</details>

## 📝 Journal

Ta table de traduction des clouds complétée, le schéma de ton SSO, ce que tu as appris en lisant l'organisation GCP de l'entreprise (notes privées).

## 📚 Doc officielle

- Keycloak : https://www.keycloak.org/documentation · opérateur : https://www.keycloak.org/operator/installation
- OIDC : https://openid.net/developers/how-connect-works/
- Kubernetes et OIDC : https://kubernetes.io/docs/reference/access-authn-authz/authentication/#openid-connect-tokens · kubelogin : https://github.com/int128/kubelogin
- LocalStack : https://docs.localstack.cloud · Azurite : https://learn.microsoft.com/azure/storage/common/storage-use-azurite
- Émulateurs GCP : https://cloud.google.com/pubsub/docs/emulator
- Comparaison des services cloud (Google) : https://cloud.google.com/docs/get-started/aws-azure-gcp-service-comparison
- OpenCost : https://opencost.io/docs/
