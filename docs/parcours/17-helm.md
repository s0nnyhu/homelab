# 17 — Helm et les environnements

> **Machines** : cluster k8s, devbox · **Durée** : 10–12 h · **Prérequis** : 14, 16 · **Piste** : 🏢 miroir de l'entreprise

## 🎯 Objectif

Déployer le projet « liens » avec **Helm**, selon le modèle exact de l'entreprise :
- un **chart de bibliothèque** partagé (les modèles communs) ;
- des charts d'application **minces** qui s'appuient dessus ;
- des **valeurs en couches** (commun → environnement) ;
- **un dossier (ou dépôt) de déploiement par environnement** qui ne contient que des valeurs ;
- des **migrations** de base de données en hook ;
- **Skaffold** pour la boucle de développement.

Après ce chapitre, tu pourras lire et modifier les dépôts de déploiement de l'entreprise sans hésiter.

---

## 🧠 Les notions

### Le problème que résout Helm

Au chapitre 16, l'appli `hello` tenait en un fichier YAML. Pour « liens » en trois environnements, il faudrait copier des centaines de lignes en ne changeant que quelques valeurs (réplicas, domaines, ressources). **Helm** fait du YAML Kubernetes **paramétrable** :

```
 chart (modèles + valeurs par défaut)  +  tes valeurs  ──helm──▶  manifestes Kubernetes  ──▶  cluster
```

### Le vocabulaire

| Terme | Ce que c'est |
|---|---|
| **Chart** | un paquet : `Chart.yaml` (identité, version), `values.yaml` (valeurs par défaut), `templates/` (modèles) |
| **Release** | une installation d'un chart dans un cluster, avec un nom (`helm install liens-api …`) et un **historique** de révisions |
| **Values** | les paramètres ; plusieurs fichiers `-f a.yaml -f b.yaml` sont **fusionnés**, le dernier gagne |
| **Repository** | un serveur de charts (ou un registre OCI) |
| **Library chart** | un chart **sans ressources**, qui ne fournit que des **modèles nommés** réutilisables par d'autres charts |

### Le langage des modèles

Les modèles utilisent le moteur de templates de Go, enrichi de fonctions (bibliothèque Sprig) :

| Syntaxe | Rôle |
|---|---|
| `{{ .Values.replicas }}` | insérer une valeur |
| `{{ .Release.Name }}`, `{{ .Chart.Name }}` | informations sur la release et le chart |
| `{{- … -}}` | supprimer les espaces/retours à la ligne avant/après |
| `{{ if … }} … {{ end }}`, `{{ range … }}` | conditions et boucles |
| `{{ define "nom" }} … {{ end }}` | définir un **modèle nommé** (dans un `_helpers.tpl`) |
| `{{ include "nom" . }}` | l'utiliser, en lui passant un contexte |
| `{{ toYaml .Values.resources \| nindent 12 }}` | convertir une structure en YAML **et l'indenter** de 12 espaces |
| `{{ default "x" .Values.y }}`, `{{ required "msg" .Values.z }}` | valeur par défaut ; valeur obligatoire |

> 💡 **Le point `.`** est le contexte courant. Dans un `range`, il change ; `$` désigne toujours le contexte racine.

### La fusion des valeurs : le piège des listes

```yaml
# common.yaml                 # prod.yaml                  # résultat (-f common -f prod)
resources:                    resources:                   resources:
  requests: { cpu: 50m }        limits: { cpu: 1 }           requests: { cpu: 50m }   ← fusion
env:                          env:                           limits: { cpu: 1 }
  - { name: A, value: "1" }     - { name: B, value: "2" }  env:
                                                             - { name: B, value: "2" } ← A a DISPARU
```

Les **dictionnaires** sont fusionnés ; les **listes** sont **remplacées**. C'est pourquoi les bons charts utilisent des dictionnaires (`env: { A: "1" }`) plutôt que des listes pour ce qui doit pouvoir être complété par couche.

### Les hooks

Un **hook** est une ressource que Helm crée à un moment précis du cycle de vie (`pre-install`, `pre-upgrade`, `post-install`…), typiquement un **Job** de migration de base de données qui doit réussir **avant** que la nouvelle version de l'appli démarre.

> 🏢 **Dans l'entreprise** : un chart commun de bibliothèque fournit les modèles (Deployment, Service, HTTPRoute, HPA, PDB, CronJob…) ; chaque service a un chart mince ; les dépôts `…-deployment-<env>-<région>` contiennent `values/common.yaml` et des valeurs par extension. C'est ce qu'on reproduit.

---

## 🛠️ Pas à pas

### Étape 1 — Les dépendances du projet dans le cluster

Avant l'appli, il lui faut ses bases. Pour l'instant, des versions **simples** (une instance chacune) ; on les remplacera par des opérateurs hautement disponibles au chapitre 21.

```bash
# Sur la devbox
cd ~/homelab && git switch -c feat/helm-liens
mkdir -p k8s/apps/liens-deps
```

Écris `k8s/apps/liens-deps/deps.yaml` avec, dans un namespace `liens-dev` : un `Secret` (mots de passe), et pour **PostgreSQL**, **MongoDB**, **RabbitMQ** un `StatefulSet` d'un réplica avec un `volumeClaimTemplates` (stockage Longhorn) et un `Service`, et pour **Redis** un `Deployment` + `Service`. Exemple pour PostgreSQL :

```yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: postgres
  namespace: liens-dev
spec:
  serviceName: postgres
  replicas: 1
  selector:
    matchLabels: { app: postgres }
  template:
    metadata:
      labels: { app: postgres }
    spec:
      containers:
        - name: postgres
          image: postgres:17-alpine
          env:
            - { name: POSTGRES_DB, value: liens }
            - { name: POSTGRES_USER, value: liens }
            - name: POSTGRES_PASSWORD
              valueFrom: { secretKeyRef: { name: liens-deps, key: postgres-password } }
            - { name: PGDATA, value: /var/lib/postgresql/data/pgdata }
          ports: [{ containerPort: 5432 }]
          readinessProbe: { exec: { command: ["pg_isready", "-U", "liens"] } }
          volumeMounts: [{ name: data, mountPath: /var/lib/postgresql/data }]
  volumeClaimTemplates:
    - metadata: { name: data }
      spec:
        accessModes: [ReadWriteOnce]
        resources: { requests: { storage: 5Gi } }
---
apiVersion: v1
kind: Service
metadata:
  name: postgres
  namespace: liens-dev
spec:
  selector: { app: postgres }
  ports: [{ port: 5432 }]
```

> 💡 Un **StatefulSet** donne à chaque pod une **identité stable** (`postgres-0`) et **son propre volume**, qui le suit s'il est recréé. C'est l'objet des applications avec état. On l'approfondit au chapitre 21.

Fais de même pour MongoDB (`mongo:8`, port 27017), RabbitMQ (`rabbitmq:4-management-alpine`, ports 5672/15672, avec `RABBITMQ_DEFAULT_USER/PASS` depuis le Secret) et Redis (`redis:7-alpine`). Applique, et vérifie que tout est `Running`.

### Étape 2 — Le chart de bibliothèque `commun`

```bash
mkdir -p ~/homelab/charts && cd ~/homelab/charts
helm create commun && rm -rf commun/templates/* commun/values.yaml
cat > commun/Chart.yaml <<'EOF'
apiVersion: v2
name: commun
description: Modèles communs pour les applications du lab
type: library            # pas de ressources : seulement des modèles nommés
version: 0.1.0
EOF
```

Les petits utilitaires (noms et labels) :

```bash
cat > commun/templates/_utils.tpl <<'EOF'
{{/* Nom complet de l'application */}}
{{- define "commun.nom" -}}
{{- default .Release.Name .Values.nom | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Labels standard, recommandés par Kubernetes */}}
{{- define "commun.labels" -}}
app.kubernetes.io/name: {{ include "commun.nom" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- with .Values.equipe }}
equipe: {{ . }}
{{- end }}
{{- end -}}

{{/* Labels de sélection : ne doivent JAMAIS changer après la création */}}
{{- define "commun.selecteur" -}}
app.kubernetes.io/name: {{ include "commun.nom" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
EOF
```

Le modèle de Deployment, avec des **valeurs par défaut sûres** :

```bash
cat > commun/templates/_deployment.tpl <<'EOF'
{{- define "commun.deployment" -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ include "commun.nom" . }}
  labels:
    {{- include "commun.labels" . | nindent 4 }}
spec:
  {{- if not .Values.autoscaling.enabled }}
  replicas: {{ .Values.replicas }}
  {{- end }}
  selector:
    matchLabels:
      {{- include "commun.selecteur" . | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "commun.labels" . | nindent 8 }}
      annotations:
        # redémarrer les pods si la configuration change
        checksum/config: {{ toJson .Values.env | sha256sum }}
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile: { type: RuntimeDefault }
      {{- if .Values.spot.autorise }}
      tolerations:
        - { key: pool, operator: Equal, value: spot, effect: NoSchedule }
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference:
                matchExpressions: [{ key: pool, operator: In, values: [spot] }]
      {{- end }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              {{- include "commun.selecteur" . | nindent 14 }}
      containers:
        - name: {{ include "commun.nom" . }}
          image: "{{ .Values.image.repository }}:{{ required "image.tag est obligatoire" .Values.image.tag }}"
          {{- with .Values.args }}
          args: {{ toYaml . | nindent 12 }}
          {{- end }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: {{ .Values.readOnlyRootFilesystem }}
            capabilities: { drop: [ALL] }
          {{- with .Values.port }}
          ports:
            - name: http
              containerPort: {{ . }}
          {{- end }}
          env:
            {{- range $nom, $valeur := .Values.env }}
            - name: {{ $nom }}
              value: {{ $valeur | quote }}
            {{- end }}
            {{- range $nom, $ref := .Values.envSecrets }}
            - name: {{ $nom }}
              valueFrom:
                secretKeyRef: { name: {{ $ref.secret }}, key: {{ $ref.cle }} }
            {{- end }}
          {{- with .Values.probes.readiness }}
          readinessProbe: {{ toYaml . | nindent 12 }}
          {{- end }}
          {{- with .Values.probes.liveness }}
          livenessProbe: {{ toYaml . | nindent 12 }}
          {{- end }}
          resources:
            {{- toYaml .Values.resources | nindent 12 }}
{{- end -}}
EOF
```

> 💡 Note `env` sous forme de **dictionnaire** (`range $nom, $valeur`) : chaque couche de valeurs peut **ajouter** une variable sans effacer les autres (le piège des listes).

Service, HTTPRoute, PDB, HPA :

```bash
cat > commun/templates/_service.tpl <<'EOF'
{{- define "commun.service" -}}
{{- if .Values.port }}
apiVersion: v1
kind: Service
metadata:
  name: {{ include "commun.nom" . }}
  labels:
    {{- include "commun.labels" . | nindent 4 }}
spec:
  selector:
    {{- include "commun.selecteur" . | nindent 4 }}
  ports:
    - name: http
      port: 80
      targetPort: http
{{- end }}
{{- end -}}
EOF

cat > commun/templates/_httproute.tpl <<'EOF'
{{- define "commun.httproute" -}}
{{- if .Values.route.enabled }}
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: {{ include "commun.nom" . }}
  labels:
    {{- include "commun.labels" . | nindent 4 }}
spec:
  parentRefs:
    - name: {{ .Values.route.gateway }}
      namespace: gateways
      {{- with .Values.route.listener }}
      sectionName: {{ . }}
      {{- end }}
  hostnames:
    - {{ required "route.hostname est obligatoire" .Values.route.hostname | quote }}
  rules:
    {{- range .Values.route.chemins }}
    - matches: [{ path: { type: PathPrefix, value: {{ . | quote }} } }]
      backendRefs: [{ name: {{ include "commun.nom" $ }}, port: 80 }]
    {{- end }}
{{- end }}
{{- end -}}
EOF

cat > commun/templates/_resilience.tpl <<'EOF'
{{- define "commun.pdb" -}}
{{- if .Values.pdb.enabled }}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ include "commun.nom" . }}
spec:
  minAvailable: {{ .Values.pdb.minAvailable }}
  selector:
    matchLabels:
      {{- include "commun.selecteur" . | nindent 6 }}
{{- end }}
{{- end -}}

{{- define "commun.hpa" -}}
{{- if .Values.autoscaling.enabled }}
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ include "commun.nom" . }}
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: {{ include "commun.nom" . }} }
  minReplicas: {{ .Values.autoscaling.min }}
  maxReplicas: {{ .Values.autoscaling.max }}
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: {{ .Values.autoscaling.cpu }} } }
{{- end }}
{{- end -}}
EOF
```

### Étape 3 — Un chart d'application mince : `liens-api`

```bash
cd ~/homelab/charts
helm create liens-api && rm -rf liens-api/templates/*
cat > liens-api/Chart.yaml <<'EOF'
apiVersion: v2
name: liens-api
description: API du raccourcisseur de liens
type: application
version: 0.1.0
dependencies:
  - name: commun
    version: 0.1.0
    repository: file://../commun
EOF
```

Les valeurs par défaut (sûres et documentées) :

```bash
cat > liens-api/values.yaml <<'EOF'
nom: liens-api
equipe: liens
image:
  repository: ghcr.io/TON-PSEUDO/liens-api
  tag: ""                    # obligatoire : fourni par le dépôt de déploiement
replicas: 2
port: 8000
readOnlyRootFilesystem: true
env: {}
envSecrets: {}
spot:
  autorise: false            # l'API est critique : pas sur les nœuds spot par défaut
probes:
  readiness: { httpGet: { path: /readyz, port: http }, periodSeconds: 5 }
  liveness:  { httpGet: { path: /healthz, port: http }, initialDelaySeconds: 10 }
resources:
  requests: { cpu: 100m, memory: 128Mi }
  limits:   { cpu: 500m, memory: 256Mi }
route:
  enabled: false
  gateway: internal
  listener: ""
  hostname: ""
  chemins: ["/api", "/r"]
pdb:
  enabled: true
  minAvailable: 1
autoscaling:
  enabled: false
  min: 2
  max: 6
  cpu: 70
migrations:
  enabled: true
EOF
```

Les modèles de l'appli **appellent** ceux de la bibliothèque :

```bash
cat > liens-api/templates/ressources.yaml <<'EOF'
{{ include "commun.deployment" . }}
---
{{ include "commun.service" . }}
---
{{ include "commun.httproute" . }}
---
{{ include "commun.pdb" . }}
---
{{ include "commun.hpa" . }}
EOF
```

Le **hook de migration**, propre à l'API :

```bash
cat > liens-api/templates/migration-job.yaml <<'EOF'
{{- if .Values.migrations.enabled }}
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ include "commun.nom" . }}-migration-{{ .Release.Revision }}
  annotations:
    "helm.sh/hook": pre-install,pre-upgrade          # AVANT d'installer ou de mettre à jour l'appli
    "helm.sh/hook-weight": "0"
    "helm.sh/hook-delete-policy": before-hook-creation,hook-succeeded
spec:
  backoffLimit: 2
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: migration
          image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"
          command: ["python", "-c", "import app; app.demarrage()"]
          env:
            {{- range $nom, $valeur := .Values.env }}
            - { name: {{ $nom }}, value: {{ $valeur | quote }} }
            {{- end }}
            {{- range $nom, $ref := .Values.envSecrets }}
            - name: {{ $nom }}
              valueFrom: { secretKeyRef: { name: {{ $ref.secret }}, key: {{ $ref.cle }} } }
            {{- end }}
{{- end }}
EOF
```

> 💡 Ici, la « migration » se contente de créer la table (fonction `demarrage()` du chapitre 14). Dans un vrai projet, ce serait **Alembic** (Python), **golang-migrate** ou **Flyway**, avec des migrations numérotées et rétrocompatibles (*expand / contract*).

Un **schéma de valeurs** pour refuser les erreurs :

```bash
cat > liens-api/values.schema.json <<'EOF'
{
  "$schema": "https://json-schema.org/draft-07/schema#",
  "type": "object",
  "required": ["image", "replicas"],
  "properties": {
    "replicas": { "type": "integer", "minimum": 1, "maximum": 20 },
    "image": {
      "type": "object",
      "required": ["repository", "tag"],
      "properties": { "tag": { "type": "string" } }
    },
    "spot": { "type": "object", "properties": { "autorise": { "type": "boolean" } } }
  }
}
EOF
```

Construire, vérifier, voir le résultat :

```bash
cd ~/homelab/charts/liens-api
helm dependency build              # copie le chart commun dans charts/
helm lint . --set image.tag=test
helm template test . --set image.tag=test | less
```

✅ `helm template` affiche le Deployment, le Service, le PDB et le Job de migration, **générés** à partir de la bibliothèque. C'est la commande de débogage n° 1 (la même que dans le README du dépôt Tekton de l'entreprise).

Crée de la même façon `liens-worker` (pas de port ni de route, `spot.autorise: true`, `readOnlyRootFilesystem: true`), `liens-notifier` et `liens-web` (port 3000, route sur `/`).

### Étape 4 — Les dossiers de déploiement par environnement

Le modèle de l'entreprise : **un dossier (ou dépôt) par environnement**, qui ne contient **que des valeurs**.

```bash
mkdir -p ~/homelab/deploiements/liens-{dev,prod}/values
cd ~/homelab/deploiements

# Valeurs communes à tous les services de l'environnement dev
cat > liens-dev/values/common.yaml <<'EOF'
image:
  tag: "COLLE-ICI-UN-SHA-DE-COMMIT-PUBLIE"   # la version déployée
env:
  REDIS_URL: redis://redis:6379/0
envSecrets:
  DATABASE_URL: { secret: liens-urls, cle: database-url }
  RABBITMQ_URL: { secret: liens-urls, cle: rabbitmq-url }
  MONGO_URL:    { secret: liens-urls, cle: mongo-url }
EOF

# Valeurs spécifiques à l'API en dev
cat > liens-dev/values/liens-api.yaml <<'EOF'
replicas: 1
spot:
  autorise: true             # en dev, tout peut aller sur spot
route:
  enabled: true
  listener: liens
  hostname: liens.k8s.lab.home.arpa
pdb:
  enabled: false
EOF
```

Le Secret `liens-urls` (les URL de connexion avec mots de passe) est créé à la main pour l'instant :

```bash
kubectl -n liens-dev create secret generic liens-urls \
  --from-literal=database-url='postgresql://liens:<mot-de-passe>@postgres:5432/liens' \
  --from-literal=rabbitmq-url='amqp://liens:<mot-de-passe>@rabbitmq:5672/' \
  --from-literal=mongo-url='mongodb://mongo:27017'
```

> ⚠️ C'est le dernier Secret créé à la main : au chapitre 20, ils viendront de **Vault** via **External Secrets**.

Déployer :

```bash
cd ~/homelab
helm upgrade --install liens-api charts/liens-api -n liens-dev \
  -f deploiements/liens-dev/values/common.yaml \
  -f deploiements/liens-dev/values/liens-api.yaml
kubectl -n liens-dev get pods,jobs
helm -n liens-dev history liens-api
```

✅ Le Job de migration s'exécute **avant** les pods de l'API. Déploie les trois autres services de la même façon, puis :

```bash
curl -s -X POST https://liens.k8s.lab.home.arpa/api/liens -H 'Content-Type: application/json' -d '{"url":"https://example.org"}'
```

Pour la **prod** : un namespace `liens-prod`, ses propres dépendances, et des valeurs différentes : `replicas: 3`, `spot.autorise: false` pour l'API, `pdb.enabled: true` avec `minAvailable: 2`, `autoscaling.enabled: true`, hostname `liens-prod.k8s.lab.home.arpa` (ajoute le listener correspondant sur la Gateway).

> 💡 La **promotion** d'une version de dev vers prod = copier le `image.tag` validé de `liens-dev/values/common.yaml` vers `liens-prod/values/common.yaml`, par une **PR**. C'est ce que l'entreprise fait avec ses dépôts de déploiement, et ce qu'Argo CD automatisera au chapitre 19.

### Étape 5 — Tester les charts dans la CI

```yaml
  helm:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: azure/setup-helm@v4
      - name: lint et rendu de chaque chart
        run: |
          for chart in charts/liens-*; do
            helm dependency build "$chart"
            helm lint "$chart" --set image.tag=ci
            helm template ci "$chart" --set image.tag=ci > /tmp/$(basename "$chart").yaml
          done
      - name: valider les manifestes contre les schémas Kubernetes
        run: |
          curl -sL https://github.com/yannh/kubeconform/releases/latest/download/kubeconform-linux-amd64.tar.gz | tar xz
          ./kubeconform -strict -ignore-missing-schemas -summary /tmp/*.yaml
```

### Étape 6 — Publier les charts dans le registre (OCI)

Les registres d'images savent aussi stocker des charts Helm (format **OCI**) :

```bash
cd ~/homelab/charts
helm package liens-api
helm push liens-api-0.1.0.tgz oci://registre.lab.home.arpa/charts
helm show chart oci://registre.lab.home.arpa/charts/liens-api --version 0.1.0
```

### Étape 7 — Skaffold : la boucle de développement

**Skaffold** (utilisé dans l'entreprise pour le monorepo) surveille ton code ; à chaque modification, il **reconstruit** l'image, la **pousse** et **redéploie** via Helm, en quelques secondes.

```bash
# Sur la devbox
curl -Lo /tmp/skaffold https://storage.googleapis.com/skaffold/releases/latest/skaffold-linux-amd64
sudo install /tmp/skaffold /usr/local/bin/skaffold
cd ~/homelab/apps/liens
cat > skaffold.yaml <<'EOF'
apiVersion: skaffold/v4beta11
kind: Config
metadata:
  name: liens
build:
  artifacts:
    - image: registre.lab.home.arpa/liens/worker
      context: worker
  tagPolicy:
    gitCommit: {}
deploy:
  helm:
    releases:
      - name: liens-worker
        chartPath: ../../charts/liens-worker
        namespace: liens-dev
        valuesFiles:
          - ../../deploiements/liens-dev/values/common.yaml
          - ../../deploiements/liens-dev/values/liens-worker.yaml
        setValueTemplates:
          image.repository: "{{.IMAGE_REPO_registre_lab_home_arpa_liens_worker}}"
          image.tag: "{{.IMAGE_TAG_registre_lab_home_arpa_liens_worker}}"
profiles:
  - name: prod
    deploy:
      helm:
        releases:
          - name: liens-worker
            chartPath: ../../charts/liens-worker
            namespace: liens-prod
EOF
skaffold dev
```

Modifie un message de log dans `worker/main.go` et enregistre : Skaffold reconstruit et redéploie automatiquement, et affiche les logs du nouveau pod. `Ctrl+C` nettoie tout.

> 💡 La syntaxe exacte de `setValueTemplates` dépend de la version de Skaffold ; `skaffold fix` met à jour un fichier ancien.

### Étape 8 — Lire le chart commun de l'entreprise

Ouvre (en lecture, en privé) le chart de bibliothèque de l'entreprise et compare-le au tien : quels modèles fournit-il que tu n'as pas (CronJob, ServiceAccount, ConfigMap…) ? Comment gère-t-il les valeurs par environnement ? Note 3 idées à reprendre.

---

## 💥 On casse

<details>
<summary>1. Une liste écrasée par une couche</summary>

- Remplace `env` par une **liste** dans le chart (`env: [{name: A, value: "1"}]`), et ajoute une autre liste `env` dans les valeurs de dev.
- `helm template` → la variable `A` a disparu.
- Leçon : dictionnaires pour ce qui se complète par couche ; `helm template` pour vérifier le rendu réel.

</details>

<details>
<summary>2. Un hook de migration qui échoue</summary>

- Mets une mauvaise URL de base dans le Secret, puis `helm upgrade`.
- Le Job échoue, la commande `helm upgrade` échoue, et **les anciens pods restent en place** (la nouvelle version n'est pas déployée). `helm history` montre une révision `failed`.
- Corrige le Secret et relance. Leçon : le hook `pre-upgrade` protège l'appli d'une base dans un état inattendu.

</details>

<details>
<summary>3. <code>helm rollback</code> ne rembobine pas la base</summary>

- Fais un `helm upgrade` avec une nouvelle version, puis `helm rollback liens-api 1`.
- Les pods reviennent à l'ancienne version… mais **les migrations de base, elles, ne sont pas annulées**. Si la nouvelle version avait supprimé une colonne, l'ancienne plante.
- Leçon : les migrations doivent être **rétrocompatibles** (*expand / contract*) ; un rollback Helm ne touche pas aux données.

</details>

<details>
<summary>4. Une indentation cassée</summary>

- Retire un `nindent` dans un modèle.
- `helm template` échoue avec `error converting YAML to JSON` et un numéro de ligne… du fichier **rendu**. Utilise `helm template --debug` pour voir le rendu incomplet et trouver l'endroit.

</details>

---

## ❓ Questions de compréhension

1. Quelle différence entre un chart de bibliothèque et un chart d'application ?
2. Pourquoi `env` est-il un dictionnaire dans notre chart commun ?
3. Que fait l'annotation `checksum/config` sur le template des pods ?
4. Pourquoi les labels de sélection ne doivent-ils jamais changer ?
5. `helm rollback` restaure-t-il les données d'une base ?
6. Quel est l'intérêt d'un dossier (ou dépôt) de déploiement par environnement ?

<details>
<summary>Réponses</summary>

1. Une bibliothèque ne crée aucune ressource : elle fournit des **modèles nommés** réutilisés par des charts d'application, qui, eux, produisent les ressources.
2. Parce que les dictionnaires sont **fusionnés** entre couches de valeurs, alors que les listes sont **remplacées** : une couche d'environnement peut ainsi ajouter une variable sans effacer les autres.
3. Elle change dès que la configuration change, ce qui modifie le template des pods et déclenche un **redémarrage progressif** (sinon, un changement de variable ne serait pas pris en compte).
4. Le `selector` d'un Deployment est **immuable** : le modifier impose de supprimer et recréer le Deployment (coupure). Et un selector modifié ne reconnaîtrait plus les pods existants.
5. Non : il restaure les **manifestes** Kubernetes de la révision précédente. Les données et les migrations déjà appliquées restent.
6. Chaque environnement a sa propre source de vérité, avec son historique, ses droits (qui peut déployer en prod) et ses revues ; la promotion devient une PR explicite.

</details>

## 📝 Journal

Le rôle de chaque morceau (bibliothèque, chart mince, valeurs par couche, dépôt d'environnement), et ce que tu as trouvé en comparant avec le chart de l'entreprise (notes privées).

## 📚 Doc officielle

- Helm — guide des modèles : https://helm.sh/docs/chart_template_guide/
- Bonnes pratiques : https://helm.sh/docs/chart_best_practices/
- Library charts : https://helm.sh/docs/topics/library_charts/
- Hooks : https://helm.sh/docs/topics/charts_hooks/
- Fonctions Sprig : https://masterminds.github.io/sprig/
- Skaffold : https://skaffold.dev/docs/ · kubeconform : https://github.com/yannh/kubeconform
