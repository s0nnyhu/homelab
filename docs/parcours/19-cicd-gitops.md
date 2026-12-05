# 19 — CI/CD du marché : GitHub Actions, GitLab CI, Jenkins et GitOps avec Argo CD

> **Machines** : cluster k8s, 1 VM temporaire (GitLab) · **Durée** : 15–20 h · **Prérequis** : 17, 18 · **Piste** : 🅱 marché

## 🎯 Objectif

Connaître les outils de CI/CD **les plus demandés sur le marché** et, surtout, savoir **comparer** les deux grands modèles de déploiement :

| | Modèle **push** (entreprise, chapitre 18) | Modèle **pull** / GitOps (Argo CD) |
|---|---|---|
| Qui applique les changements ? | le **pipeline**, qui a les droits sur le cluster | un **agent dans le cluster**, qui lit Git |
| Dérive (modif manuelle) | non détectée | détectée et corrigée |
| Retour arrière | relancer un pipeline | `git revert` |
| Droits sur le cluster | dans la CI | restent dans le cluster |

Plan :
1. GitHub Actions avancé et runners auto-hébergés dans Kubernetes (ARC)
2. GitLab CI (très présent en France)
3. Jenkins (aperçu : encore très répandu)
4. GitOps avec Argo CD
5. La promotion entre environnements
6. L'ADR « push ou pull »

---

## Partie 1 — GitHub Actions avancé et runners auto-hébergés

### 🧠 Les notions

**Runners hébergés vs auto-hébergés** : les runners de GitHub (`ubuntu-latest`) tournent chez GitHub et **ne peuvent pas joindre ton réseau local** (Proxmox, Zot, le cluster). Pour déployer dans le lab, il faut des runners **auto-hébergés**, dans le lab.

**ARC** (*Actions Runner Controller*, maintenu par GitHub) crée des runners **éphémères dans Kubernetes** : un pod par job, détruit à la fin. Propre, sûr, et ça monte en charge tout seul.

> ⚠️ **Le danger des runners auto-hébergés sur un dépôt public** : n'importe qui peut ouvrir une PR depuis un fork, et si un workflow de cette PR tourne sur ton runner, il exécute **son code dans ton réseau**. Règles :
> - n'utiliser le runner auto-hébergé que pour des événements **de confiance** (`push` sur `main`, `workflow_dispatch`) ;
> - dans les réglages GitHub : *Settings → Actions → General → Fork pull request workflows* → **Require approval for all outside collaborators** ;
> - runners **éphémères**, dans un namespace isolé, avec des droits minimaux.

**Les fonctionnalités avancées** à connaître :

| Fonctionnalité | Rôle |
|---|---|
| **Workflows réutilisables** (`workflow_call`) | un workflow appelé par d'autres, avec des entrées |
| **Actions composites** | regrouper des étapes dans une action locale |
| **Environnements** (`environment: prod`) | règles de protection, approbation manuelle, secrets par environnement |
| **OIDC** | obtenir des identifiants cloud **temporaires** sans stocker de secret (très utilisé avec AWS/GCP) |
| **`concurrency`** | annuler les exécutions précédentes d'une même branche (l'équivalent de ton orchestrateur, en plus simple) |
| **Matrices, cache** | vus au chapitre 14 |

### 🛠️ Pas à pas : ARC

Crée un **jeton** GitHub (*Settings → Developer settings → Fine-grained tokens*) limité au dépôt `homelab`, avec la permission *Administration: Read and write* (nécessaire pour enregistrer des runners).

```bash
# Sur la devbox
kubectl create namespace arc-systems
kubectl create namespace arc-runners
kubectl -n arc-runners create secret generic github-arc --from-literal=github_token=<jeton>

helm install arc oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  -n arc-systems

helm install lab-runners oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  -n arc-runners \
  --set githubConfigUrl=https://github.com/<TON-PSEUDO>/homelab \
  --set githubConfigSecret=github-arc \
  --set minRunners=0 \
  --set maxRunners=3
kubectl -n arc-systems get pods
```

✅ Dans GitHub, *Settings → Actions → Runners* : le groupe `lab-runners` apparaît. `minRunners=0` : aucun pod tant qu'aucun job n'attend.

Un workflow qui l'utilise, **seulement** sur `main` ou à la demande :

```yaml
# .github/workflows/deploiement-lab.yml
name: deploiement-lab
on:
  push:
    branches: [main]
    paths: ["deploiements/**"]
  workflow_dispatch:

concurrency:
  group: deploiement-lab
  cancel-in-progress: false      # ne jamais annuler un déploiement en cours

permissions:
  contents: read

jobs:
  verifier:
    runs-on: lab-runners          # le nom du scale set ARC
    steps:
      - uses: actions/checkout@v4
      - name: Vérifier l'accès au lab
        run: |
          curl -sI https://registre.lab.home.arpa/v2/ | head -1
          curl -sI https://pve1.lab.home.arpa:8006 | head -1
```

✅ Pendant le job, un pod apparaît dans `arc-runners`, puis disparaît.

> 💡 Le pod runner doit faire confiance à la racine du lab et utiliser le DNS interne : configure le *template* du scale set (valeurs Helm `template.spec`) pour monter la ConfigMap `lab-ca` et ajouter la racine au magasin de certificats.

### Workflow réutilisable

Factorise la construction d'images du chapitre 14 en un workflow réutilisable :

```yaml
# .github/workflows/_image.yml
name: image (réutilisable)
on:
  workflow_call:
    inputs:
      service: { type: string, required: true }
      contexte: { type: string, required: true }

jobs:
  image:
    runs-on: ubuntu-latest
    permissions: { contents: read, packages: write }
    steps:
      - uses: actions/checkout@v4
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        with: { registry: ghcr.io, username: "${{ github.actor }}", password: "${{ secrets.GITHUB_TOKEN }}" }
      - uses: docker/build-push-action@v6
        with:
          context: ${{ inputs.contexte }}
          push: true
          tags: ghcr.io/${{ github.repository_owner }}/${{ inputs.service }}:${{ github.sha }}
```

```yaml
# appel depuis un autre workflow
jobs:
  api:
    uses: ./.github/workflows/_image.yml
    with: { service: liens-api, contexte: apps/liens/api }
```

---

## Partie 2 — GitLab CI

### 🧠 Les notions

**GitLab** est une forge complète (dépôts, CI/CD, registre, tickets), très utilisée en France, souvent **auto-hébergée** dans les entreprises. Sa CI se décrit dans un seul fichier `.gitlab-ci.yml` :

| GitLab CI | GitHub Actions | Tekton |
|---|---|---|
| `stages:` + `jobs` | `jobs:` (avec `needs:`) | Tasks dans un Pipeline |
| `script:` | `run:` | `script:` d'un step |
| `image:` par job | `container:` / actions | `image:` par step |
| **GitLab Runner** (shell, Docker, **Kubernetes**) | runners | pods |
| `rules:` / `only:` | `on:` / `if:` | interceptors CEL |
| `artifacts:`, `cache:` | `actions/upload-artifact`, `actions/cache` | workspaces |
| `environment:` | `environment:` | — |

### 🛠️ Pas à pas

GitLab CE (gratuit) demande au moins **4 Go de RAM** (6 conseillés). On le monte sur une VM **temporaire**, le temps du chapitre :

1. Une unité Terragrunt `infra/lab/gitlab` : VM `gitlab-1` sur pve1, `.28`, 4 cœurs, 6 Go, 40 Go. (Éteins d'abord ce qui ne sert pas.)
2. Installe GitLab avec Docker Compose (via un petit rôle Ansible ou à la main) :

```yaml
# /opt/gitlab/compose.yaml sur gitlab-1
services:
  gitlab:
    image: gitlab/gitlab-ce:latest
    hostname: gitlab.lab.home.arpa
    restart: unless-stopped
    environment:
      GITLAB_OMNIBUS_CONFIG: |
        external_url 'http://gitlab.lab.home.arpa'
        gitlab_rails['gitlab_shell_ssh_port'] = 2224
        puma['worker_processes'] = 2
        sidekiq['concurrency'] = 5
        prometheus_monitoring['enable'] = false
    ports: ["80:80", "2224:22"]
    shm_size: 256m
    volumes:
      - ./config:/etc/gitlab
      - ./logs:/var/log/gitlab
      - ./data:/var/opt/gitlab
```

3. Ajoute une réécriture DNS `gitlab.lab.home.arpa` → `192.168.1.28` dans AdGuard (elle doit l'emporter sur le joker `*.lab.home.arpa`). Le premier démarrage prend 3 à 5 minutes ; le mot de passe initial de `root` : `docker compose exec gitlab cat /etc/gitlab/initial_root_password`.
4. Crée un projet `liens`, pousses-y `apps/liens`.

Le **runner GitLab dans Kubernetes** : dans GitLab, *projet → Settings → CI/CD → Runners → New project runner* (coche *Run untagged jobs*) → copie le **jeton d'authentification** (`glrt-…`).

```bash
# Sur la devbox
helm repo add gitlab https://charts.gitlab.io && helm repo update
kubectl create namespace gitlab-runner
helm install gitlab-runner gitlab/gitlab-runner -n gitlab-runner \
  --set gitlabUrl=http://gitlab.lab.home.arpa \
  --set runnerToken=glrt-XXXXXXXX \
  --set rbac.create=true \
  --set runners.config='[[runners]]
  [runners.kubernetes]
    namespace = "gitlab-runner"
    image = "alpine:3.20"'
kubectl -n gitlab-runner get pods
```

Le pipeline GitLab, équivalent à celui de Tekton :

```yaml
# .gitlab-ci.yml (à la racine du projet liens)
stages: [test, build]

variables:
  IMAGE: registre.lab.home.arpa/liens/worker:$CI_COMMIT_SHORT_SHA

test-worker:
  stage: test
  image: golang:1.23
  script:
    - cd worker
    - go vet ./...
    - go test ./... -cover
  rules:
    - changes: [worker/**/*]

build-worker:
  stage: build
  image:
    name: gcr.io/kaniko-project/executor:v1.23.2-debug   # la variante -debug contient un shell
    entrypoint: [""]
  script:
    - /kaniko/executor
      --context "$CI_PROJECT_DIR/worker"
      --destination "$IMAGE"
      --skip-tls-verify-registry registre.lab.home.arpa
  rules:
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
      changes: [worker/**/*]
```

> 💡 `--skip-tls-verify-registry` est un raccourci pour le lab : en vrai, monte la racine du lab dans le job (comme au chapitre 18). Fais-le en exercice.

✅ Un push déclenche le pipeline : *CI/CD → Pipelines* montre les deux étapes, et un pod de job apparaît dans `gitlab-runner`.

Quand tu as fini : sauvegarde ce qui t'intéresse et **détruis** la VM (`terragrunt destroy`) pour libérer la RAM.

---

## Partie 3 — Jenkins (aperçu)

### 🧠 Les notions

**Jenkins** est le doyen de la CI (depuis 2011), encore présent dans beaucoup d'entreprises (souvent en « legacy »). Ses pipelines s'écrivent dans un **Jenkinsfile** en Groovy :

```groovy
pipeline {
  agent { kubernetes { yaml '''
    spec:
      containers:
        - name: golang
          image: golang:1.23
          command: ["sleep"]
          args: ["infinity"]
  ''' } }
  stages {
    stage('Test') {
      steps { container('golang') { sh 'cd apps/liens/worker && go test ./...' } }
    }
  }
  post { failure { echo 'Échec : notifier l’équipe' } }
}
```

Ce qu'il faut en retenir : très flexible (des milliers de plugins), mais **maintenance lourde** (mises à jour des plugins, sécurité, contrôleur central à état) ; les équipes migrent souvent vers GitLab CI, GitHub Actions ou Tekton.

### 🛠️ Pour le voir tourner (1 heure)

```bash
# Sur la devbox : un Jenkins jetable
docker run -d --name jenkins -p 8090:8080 jenkins/jenkins:lts
docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
```

Ouvre http://192.168.1.20:8090 (tunnel SSH ou règle de pare-feu), installe les plugins suggérés, crée un job *Pipeline* avec un Jenkinsfile simple (`agent any`, un stage qui fait `echo`), lance-le. Puis `docker rm -f jenkins`.

---

## Partie 4 — GitOps avec Argo CD

### 🧠 Les notions

**GitOps** : **Git est la seule source de vérité** de ce qui tourne. Un agent dans le cluster **compare en permanence** Git et le cluster, et **réconcilie** (la boucle du chapitre 07, appliquée au déploiement lui-même).

```
 Git (dépôt deploiements)                      Cluster
 ┌──────────────────────────┐   Argo CD lit    ┌──────────────────────────────┐
 │ liens-dev/values/...      │ ◀──────────────  │ Argo CD                       │
 │   image.tag: 3f9a1c2      │                  │  compare Git ↔ cluster        │
 └──────────────────────────┘                  │  OutOfSync ? → applique       │
        ▲                                      │  modif manuelle ? → corrige   │
        │ le pipeline (ou une PR humaine)       └──────────────────────────────┘
        │ change le tag
```

| Objet Argo CD | Rôle |
|---|---|
| **Application** | « déploie **ceci** (un chart, un dossier de manifestes, depuis tel dépôt) **là** (tel cluster, tel namespace) » |
| **AppProject** | regroupe des Applications et limite ce qu'elles peuvent faire (dépôts, namespaces, types de ressources autorisés) |
| **ApplicationSet** | **génère** des Applications à partir d'un modèle (un par environnement, un par dossier…) |
| **Sync** | appliquer l'état de Git ; **auto-sync** = automatiquement ; **self-heal** = corriger la dérive ; **prune** = supprimer ce qui n'est plus dans Git |
| **App of apps** | une Application qui déploie… d'autres Applications : toute la plateforme décrite dans Git |

### 🛠️ Pas à pas

**Installer Argo CD :**

```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update
mkdir -p ~/homelab/k8s/plateforme/argocd
cat > ~/homelab/k8s/plateforme/argocd/values.yaml <<'EOF'
configs:
  params:
    server.insecure: true          # TLS terminé par la Gateway
  tls:
    certificates:                  # faire confiance à Forgejo (racine du lab)
      forge.lab.home.arpa: |
        COLLE-ICI-LE-CONTENU-DE-root_ca.crt
EOF
helm install argocd argo/argo-cd -n argocd --create-namespace -f ~/homelab/k8s/plateforme/argocd/values.yaml
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Expose `argocd-server` (port 80) sur la Gateway `admin` : `argocd.admin.k8s.lab.home.arpa`. Installe la CLI :

```bash
V=$(curl -s https://api.github.com/repos/argoproj/argo-cd/releases/latest | jq -r .tag_name)
curl -Lo /tmp/argocd "https://github.com/argoproj/argo-cd/releases/download/${V}/argocd-linux-amd64"
sudo install /tmp/argocd /usr/local/bin/argocd
argocd login argocd.admin.k8s.lab.home.arpa --grpc-web --username admin
```

**Déclarer les dépôts** (Forgejo, avec le jeton `ci` en lecture) :

```bash
argocd repo add https://forge.lab.home.arpa/lab/homelab.git --username ci --password <jeton>
argocd repo add https://forge.lab.home.arpa/lab/deploiements.git --username ci --password <jeton>
```

**Une Application multi-sources** : le **chart** vient du dépôt `homelab`, les **valeurs** du dépôt `deploiements` — exactement la séparation du chapitre 17.

```yaml
# k8s/argocd/apps/liens-api-dev.yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: liens-api-dev
  namespace: argocd
spec:
  project: default
  destination:
    server: https://kubernetes.default.svc
    namespace: liens-dev
  sources:
    - repoURL: https://forge.lab.home.arpa/lab/homelab.git
      targetRevision: main
      path: charts/liens-api
      helm:
        valueFiles:
          - $valeurs/liens-dev/values/common.yaml
          - $valeurs/liens-dev/values/liens-api.yaml
    - repoURL: https://forge.lab.home.arpa/lab/deploiements.git
      targetRevision: main
      ref: valeurs                # ce dépôt est référencé par "$valeurs" ci-dessus
  syncPolicy:
    automated:
      prune: true                 # supprimer ce qui a disparu de Git
      selfHeal: true              # corriger les modifications manuelles
    syncOptions: [CreateNamespace=true]
```

```bash
kubectl apply -f ~/homelab/k8s/argocd/apps/liens-api-dev.yaml
argocd app get liens-api-dev
```

✅ L'Application est `Synced` et `Healthy`. Dans l'interface, tu vois l'arbre des ressources (Deployment → ReplicaSet → Pods, Service, HTTPRoute…).

> ⚠️ Les releases Helm installées à la main au chapitre 17 entrent en conflit : désinstalle-les (`helm uninstall …`) avant de laisser Argo CD les gérer.

**Un ApplicationSet** : une Application par (service × environnement), générée automatiquement :

```yaml
# k8s/argocd/applicationsets/liens.yaml
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: liens
  namespace: argocd
spec:
  goTemplate: true
  generators:
    - matrix:
        generators:
          - list:
              elements:
                - { env: dev }
                - { env: prod }
          - list:
              elements:
                - { service: liens-api }
                - { service: liens-worker }
                - { service: liens-notifier }
                - { service: liens-web }
  template:
    metadata:
      name: "{{ .service }}-{{ .env }}"
    spec:
      project: default
      destination:
        server: https://kubernetes.default.svc
        namespace: "liens-{{ .env }}"
      sources:
        - repoURL: https://forge.lab.home.arpa/lab/homelab.git
          targetRevision: main
          path: "charts/{{ .service }}"
          helm:
            valueFiles:
              - "$valeurs/liens-{{ .env }}/values/common.yaml"
              - "$valeurs/liens-{{ .env }}/values/{{ .service }}.yaml"
        - repoURL: https://forge.lab.home.arpa/lab/deploiements.git
          targetRevision: main
          ref: valeurs
      syncPolicy:
        automated: { prune: true, selfHeal: true }
        syncOptions: [CreateNamespace=true]
```

✅ Huit Applications apparaissent (4 services × 2 environnements).

**L'app of apps** : une Application racine qui déploie tout le dossier `k8s/argocd/` (Applications, ApplicationSets) et, progressivement, les composants de plateforme (cert-manager, Longhorn, Kyverno, observabilité…), chacun en Application pointant vers son chart officiel + tes `values.yaml` du dépôt.

```yaml
# k8s/argocd/racine.yaml — la seule chose qu'on applique à la main
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: racine
  namespace: argocd
spec:
  project: default
  destination: { server: https://kubernetes.default.svc, namespace: argocd }
  source:
    repoURL: https://forge.lab.home.arpa/lab/homelab.git
    targetRevision: main
    path: k8s/argocd
    directory: { recurse: true, exclude: racine.yaml }
  syncPolicy:
    automated: { prune: true, selfHeal: true }
```

> 💡 Cilium (le réseau) et Argo CD lui-même restent installés par le script d'amorçage : si Argo CD gère le réseau et casse le réseau, il ne peut plus se réparer. C'est encore une question d'**amorçage**.

---

## Partie 5 — La promotion entre environnements

```
 commit sur main ──▶ Tekton : tests, build, image :sha ──▶ MAJ de liens-dev/values/common.yaml
                                                              │ (commit automatique)
                                                              ▼
                                                    Argo CD déploie en dev (auto-sync)
                                                              │ vérifications, tests
                                                              ▼
                                       PR humaine : copier le tag vers liens-prod/values/common.yaml
                                                              │ revue, fusion
                                                              ▼
                                                    Argo CD déploie en prod
 retour arrière = git revert du commit de promotion ─────────▶ Argo CD revient à l'ancienne version
```

Le pipeline Tekton du chapitre 18 met déjà à jour `liens-dev`. Ajoute à Tekton (ou à GitHub Actions) une Task `proposer-promotion` qui ouvre une **PR** Forgejo vers `liens-prod` (API `POST /api/v1/repos/{owner}/{repo}/pulls`), et protège la branche `main` du dépôt `deploiements` dans Forgejo (revue obligatoire).

> 💡 **Argo CD Image Updater** peut aussi détecter une nouvelle image dans le registre et mettre à jour Git tout seul. Pratique pour `dev`, à éviter pour `prod` où l'on veut une décision humaine.

---

## Partie 6 — L'ADR « push ou pull »

Rédige `docs/adr/0008-push-ou-pull.md` en comparant ton pipeline Tekton (modèle de l'entreprise) et Argo CD sur six critères :

| Critère | Push (Tekton applique) | Pull (Argo CD) |
|---|---|---|
| Sécurité (où sont les droits sur le cluster ?) | | |
| Détection de dérive | | |
| Retour arrière | | |
| Visibilité de l'état | | |
| Complexité / composants à exploiter | | |
| Multi-cluster | | |

Termine par : « L'entreprise devrait-elle passer à Argo CD ? » — avec le coût de migration et ce qu'elle y gagnerait. C'est exactement le genre de question qu'on pose à un DevOps confirmé.

---

## 💥 On casse

<details>
<summary>1. Une modification manuelle en prod</summary>

- `kubectl -n liens-prod scale deployment liens-api --replicas=1`
- Avec `selfHeal: true` : Argo CD remet le nombre de Git en quelques secondes. Désactive `selfHeal`, recommence : l'Application passe `OutOfSync` (la dérive est **visible**) mais n'est pas corrigée.

</details>

<details>
<summary>2. Un manifeste invalide poussé dans Git</summary>

- Mets `replicas: "trois"` dans les valeurs de dev et pousse.
- Argo CD affiche une erreur de synchronisation (`ComparisonError` ou échec du schéma) ; **l'appli en place continue de tourner**. Corrige par un nouveau commit (ou `git revert`).

</details>

<details>
<summary>3. Le namespace supprimé</summary>

- `kubectl delete namespace liens-dev`
- Argo CD recrée tout (namespace, déploiements…) depuis Git. Les **données** (volumes Longhorn des bases), elles, sont perdues : GitOps restaure la configuration, pas les données (chapitre 21).

</details>

<details>
<summary>4. Une PR de fork qui vise ton runner</summary>

- Avec un second compte GitHub, ouvre une PR qui modifie un workflow pour `runs-on: lab-runners` et lance `curl https://pve1.lab.home.arpa:8006`.
- Avec le réglage *Require approval*, le workflow attend ton approbation : **ne l'approuve pas**. Leçon : sur un dépôt public, un runner auto-hébergé est une porte d'entrée.

</details>

---

## ❓ Questions de compréhension

1. Pourquoi les runners de GitHub ne suffisent-ils pas pour déployer dans le lab ?
2. Quels risques présente un runner auto-hébergé sur un dépôt public, et comment les limiter ?
3. En GitOps, où sont les droits d'écriture sur le cluster ?
4. Que font `prune` et `selfHeal` ?
5. Pourquoi ne pas laisser Argo CD gérer le CNI du cluster ?
6. GitOps restaure-t-il les données d'une base supprimée ?

<details>
<summary>Réponses</summary>

1. Ils tournent chez GitHub, sur Internet : ils ne peuvent pas joindre les adresses privées du lab (Proxmox, registre, cluster).
2. Un contributeur externe pourrait exécuter du code dans ton réseau via une PR. On limite : runner réservé aux événements de confiance (push sur main), approbation obligatoire des PR externes, runners éphémères et isolés, droits minimaux.
3. **Dans le cluster**, chez l'agent (Argo CD). La CI n'a besoin que du droit d'écrire dans Git.
4. `prune` supprime du cluster ce qui n'est plus dans Git ; `selfHeal` annule les modifications manuelles en réappliquant l'état de Git.
5. Si une mauvaise synchronisation casse le réseau, Argo CD ne peut plus joindre l'API ni Git pour se corriger. Les briques d'amorçage restent hors de sa gestion.
6. Non : GitOps restaure la **configuration**. Les données se protègent par des sauvegardes (chapitre 21).

</details>

## 📝 Journal

Ton tableau comparatif GitHub Actions / GitLab CI / Jenkins / Tekton, et ton ADR « push ou pull ».

## 📚 Doc officielle

- ARC : https://docs.github.com/actions/hosting-your-own-runners/managing-self-hosted-runners-with-actions-runner-controller
- Sécurité des runners auto-hébergés : https://docs.github.com/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions
- Workflows réutilisables : https://docs.github.com/actions/sharing-automations/reusing-workflows
- GitLab CI : https://docs.gitlab.com/ci/ · GitLab Runner sur Kubernetes : https://docs.gitlab.com/runner/install/kubernetes/
- Jenkins : https://www.jenkins.io/doc/book/pipeline/
- Argo CD : https://argo-cd.readthedocs.io (dont *Multiple Sources*, *ApplicationSet*, *Cluster Bootstrapping*)
- Principes OpenGitOps : https://opengitops.dev
