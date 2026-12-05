# 18 — CI/CD comme l'entreprise : Forgejo, Tekton et ton orchestrateur en Go

> **Machines** : cluster k8s, socle-1 (Forgejo) · **Durée** : 20–25 h · **Prérequis** : 13, 17 · **Piste** : 🏢 miroir de l'entreprise

## 🎯 Objectif

Reconstruire, en version simplifiée, **la chaîne CI/CD de l'entreprise** :

```
 push sur Forgejo ──webhook──▶ ton orchestrateur (Go) ──▶ PipelineRun Tekton ──▶ tests, build Kaniko,
                               « faut-il lancer ? quand ? »                       push au registre,
                               file d'attente Redis                               mise à jour du dépôt
                                                                                  de déploiement dev,
                                                                                  statut sur le commit
```

En la reconstruisant brique par brique, tu comprendras **pourquoi chaque brique existe**, et tu pourras lire (et contribuer à) leurs dépôts.

---

## 🧠 Les notions

### Tekton : la CI/CD faite de ressources Kubernetes

**Tekton** (CNCF, aussi la base d'OpenShift Pipelines) décrit les pipelines comme des **objets Kubernetes**. Chaque étape tourne dans un **conteneur**, dans un **pod**, dans ton cluster.

```
 Task          un ensemble d'étapes (steps) ; chaque step = un conteneur ; une Task = un pod
   │              ex. Task « kaniko-build » : step 1 build, step 2 écrire l'empreinte
 Pipeline      un graphe de Tasks (ordre, conditions, passage de résultats)
   │              ex. clone → test → build → mise-a-jour-deploiement
 TaskRun / PipelineRun   UNE exécution concrète, avec ses paramètres (quel commit, quelle branche)

 Workspace     un volume partagé entre les Tasks (ex. le code cloné)
 Params        des paramètres d'entrée ; Results : des sorties courtes (une empreinte, une URL)
```

### Tekton Triggers : réagir à un événement

```
 webhook HTTP ──▶ EventListener ──▶ Interceptor (vérifie la signature, filtre)
                                 ──▶ TriggerBinding (extrait des champs du JSON : commit, branche…)
                                 ──▶ TriggerTemplate (crée un PipelineRun avec ces valeurs)
```

### Pourquoi un orchestrateur maison ?

Les Triggers de Tekton créent un PipelineRun **à chaque** événement. À l'échelle d'une entreprise, ça pose des problèmes :
- 20 pushs en 2 minutes sur la même branche → 20 pipelines qui se marchent dessus ;
- le cluster saturé de pipelines ralentit tout le monde ;
- on veut lancer certains pipelines seulement si **certains fichiers** ont changé, ou seulement aux **heures ouvrées**.

D'où un composant qui reçoit les webhooks et **décide** : **conditions de création** (« ce pipeline concerne-t-il ce push ? ») et **conditions d'exécution** (« peut-on le lancer maintenant, ou faut-il attendre ? »), avec une **file d'attente**.

> 🏢 **Dans l'entreprise**, c'est exactement le rôle du moteur d'orchestration maison écrit en Go (webhooks Gitea → conditions → file Redis → PipelineRuns). Tu vas en écrire une version simplifiée **avant** de lire la leur.

### Construire des images dans Kubernetes : Kaniko

Dans un pod, pas de démon Docker (et lui donner accès à celui du nœud reviendrait à donner root, chapitre 06). **Kaniko** construit une image à partir d'un Dockerfile **en espace utilisateur**, sans démon, et la pousse vers un registre.

> 💡 Google a archivé le projet Kaniko en 2025 ; un fork maintenu existe (Chainguard), et **BuildKit en mode rootless** est l'alternative moderne. L'entreprise utilise les deux : on commence par Kaniko, tu essaieras BuildKit en variante.

---

## 🛠️ Pas à pas

### Étape 1 — Installer Tekton

```bash
# Sur la devbox
kubectl apply -f https://storage.googleapis.com/tekton-releases/pipeline/latest/release.yaml
kubectl apply -f https://storage.googleapis.com/tekton-releases/triggers/latest/release.yaml
kubectl apply -f https://storage.googleapis.com/tekton-releases/triggers/latest/interceptors.yaml
kubectl apply -f https://storage.googleapis.com/tekton-releases/dashboard/latest/release.yaml
kubectl -n tekton-pipelines get pods
```

> 💡 En vrai, on **épingle** une version (`…/previous/v1.x.y/release.yaml`) et on range le manifeste dans le dépôt. Fais-le une fois que tout marche.

La CLI `tkn` :

```bash
V=$(curl -s https://api.github.com/repos/tektoncd/cli/releases/latest | jq -r .tag_name)
curl -L "https://github.com/tektoncd/cli/releases/download/${V}/tkn_${V#v}_Linux_x86_64.tar.gz" | tar xz -C /tmp tkn
sudo install /tmp/tkn /usr/local/bin/tkn
```

Expose le **Dashboard** sur la Gateway `admin` (une `HTTPRoute` vers le Service `tekton-dashboard` du namespace `tekton-pipelines`, port 9097, nom `tekton.admin.k8s.lab.home.arpa`).

### Étape 2 — Un namespace et les accès

```bash
kubectl create namespace ci
```

Les pipelines ont besoin de :
- pousser des images dans **Zot** ;
- lire et écrire dans **Forgejo** (cloner, pousser dans le dépôt de déploiement, poser un statut).

Dans Forgejo (https://forge.lab.home.arpa) :
1. crée une organisation `lab`, et dedans les dépôts `homelab` (miroir **poussé** depuis la devbox : `git remote add forge …` puis `git push forge main`) et `deploiements` (le contenu de `~/homelab/deploiements`) ;
2. crée un utilisateur `ci` et un **jeton d'accès** (*Paramètres → Applications*) avec les droits dépôt en lecture/écriture.

```bash
kubectl -n ci create secret generic forgejo-ci --from-literal=token=<jeton>
# Zot : sans authentification pour l'instant (chapitre 20)
```

Forgejo doit faire confiance à la racine du lab pour appeler les webhooks en HTTPS. Dans le compose du rôle `socle`, ajoute au service `forgejo` :

```yaml
    environment:
      SSL_CERT_DIR: /etc/ssl/certs:/lab-ca
    volumes:
      - ./step/certs:/lab-ca:ro
```

### Étape 3 — Les Tasks

Une **Task** de clonage (on pourrait utiliser celles du *Tekton Hub*, mais écrire la sienne une fois aide à comprendre) :

```bash
mkdir -p ~/homelab/k8s/ci/tekton/{tasks,pipelines,triggers}
cat > ~/homelab/k8s/ci/tekton/tasks/git-clone.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: git-clone
  namespace: ci
spec:
  params:
    - name: url
    - name: revision
  workspaces:
    - name: source              # le dossier où cloner, partagé avec les Tasks suivantes
  results:
    - name: commit
  steps:
    - name: clone
      image: alpine/git:latest
      workingDir: $(workspaces.source.path)
      script: |
        #!/bin/sh
        set -eu
        git config --global --add safe.directory '*'
        git init -q .
        git remote add origin "$(params.url)"
        git fetch -q --depth 1 origin "$(params.revision)"
        git checkout -q FETCH_HEAD
        printf '%s' "$(git rev-parse HEAD)" > $(results.commit.path)
EOF
```

| Élément | Rôle |
|---|---|
| `$(params.url)` | substitué par Tekton avant l'exécution |
| `workspaces.source.path` | le chemin du volume partagé dans le conteneur |
| `$(results.commit.path)` | un fichier où écrire un **résultat**, lisible par les Tasks suivantes |

La Task de **tests** Go :

```bash
cat > ~/homelab/k8s/ci/tekton/tasks/go-test.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: go-test
  namespace: ci
spec:
  params:
    - name: chemin
  workspaces:
    - name: source
  steps:
    - name: test
      image: golang:1.23
      workingDir: $(workspaces.source.path)/$(params.chemin)
      script: |
        go vet ./...
        go test ./... -race -cover
EOF
```

La Task de **construction d'image** avec Kaniko, qui fait confiance à la racine du lab pour pousser vers Zot :

```bash
kubectl -n ci create configmap lab-ca --from-file=root_ca.crt=$HOME/homelab/docs/pki/root_ca.crt
cat > ~/homelab/k8s/ci/tekton/tasks/kaniko-build.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: kaniko-build
  namespace: ci
spec:
  params:
    - name: contexte
    - name: image                   # ex. registre.lab.home.arpa/liens/worker:<sha>
  workspaces:
    - name: source
  results:
    - name: digest
  steps:
    - name: build-push
      image: gcr.io/kaniko-project/executor:v1.23.2
      args:
        - --context=$(workspaces.source.path)/$(params.contexte)
        - --destination=$(params.image)
        - --digest-file=$(results.digest.path)
        - --registry-certificate=registre.lab.home.arpa=/lab-ca/root_ca.crt
        - --cache=true
        - --cache-repo=registre.lab.home.arpa/cache
      volumeMounts:
        - name: lab-ca
          mountPath: /lab-ca
  volumes:
    - name: lab-ca
      configMap:
        name: lab-ca
EOF
```

La Task qui **met à jour le dépôt de déploiement** dev (le modèle de l'entreprise : le pipeline pousse la nouvelle version dans les valeurs de l'environnement) :

```bash
cat > ~/homelab/k8s/ci/tekton/tasks/maj-deploiement.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: maj-deploiement
  namespace: ci
spec:
  params:
    - name: tag
    - name: fichier
      default: liens-dev/values/common.yaml
  steps:
    - name: commit
      image: alpine/git:latest
      env:
        - name: TOKEN
          valueFrom: { secretKeyRef: { name: forgejo-ci, key: token } }
      script: |
        #!/bin/sh
        set -eu
        apk add --no-cache yq >/dev/null
        export GIT_SSL_CAINFO=/lab-ca/root_ca.crt
        git clone -q "https://ci:${TOKEN}@forge.lab.home.arpa/lab/deploiements.git" /tmp/d
        cd /tmp/d
        yq -i ".image.tag = \"$(params.tag)\"" "$(params.fichier)"
        git -c user.name=ci -c user.email=ci@lab.home.arpa commit -am "deploy(dev): liens $(params.tag)"
        git push -q origin HEAD
      volumeMounts:
        - { name: lab-ca, mountPath: /lab-ca }
  volumes:
    - name: lab-ca
      configMap: { name: lab-ca }
EOF
```

Et une Task pour poser un **statut de commit** dans Forgejo (pending, success, failure), comme les statuts que pose la CI de l'entreprise sur Gitea :

```bash
cat > ~/homelab/k8s/ci/tekton/tasks/forgejo-statut.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: forgejo-statut
  namespace: ci
spec:
  params:
    - name: depot           # ex. lab/homelab
    - name: commit
    - name: etat            # pending | success | failure
    - name: description
      default: ""
  steps:
    - name: statut
      image: curlimages/curl:latest
      env:
        - name: TOKEN
          valueFrom: { secretKeyRef: { name: forgejo-ci, key: token } }
      script: |
        #!/bin/sh
        curl -sf --cacert /lab-ca/root_ca.crt -X POST \
          -H "Authorization: token ${TOKEN}" -H "Content-Type: application/json" \
          "https://forge.lab.home.arpa/api/v1/repos/$(params.depot)/statuses/$(params.commit)" \
          -d "{\"state\":\"$(params.etat)\",\"context\":\"tekton/ci-liens\",\"description\":\"$(params.description)\"}"
      volumeMounts:
        - { name: lab-ca, mountPath: /lab-ca }
  volumes:
    - name: lab-ca
      configMap: { name: lab-ca }
EOF
kubectl apply -f ~/homelab/k8s/ci/tekton/tasks/
```

### Étape 4 — Le Pipeline

```bash
cat > ~/homelab/k8s/ci/tekton/pipelines/ci-liens-worker.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: Pipeline
metadata:
  name: ci-liens-worker
  namespace: ci
spec:
  params:
    - name: depot-url
    - name: depot
    - name: revision
  workspaces:
    - name: source
  tasks:
    - name: statut-en-cours
      taskRef: { name: forgejo-statut }
      params:
        - { name: depot, value: $(params.depot) }
        - { name: commit, value: $(params.revision) }
        - { name: etat, value: pending }

    - name: clone
      taskRef: { name: git-clone }
      params:
        - { name: url, value: $(params.depot-url) }
        - { name: revision, value: $(params.revision) }
      workspaces: [{ name: source, workspace: source }]

    - name: tests
      runAfter: [clone]
      taskRef: { name: go-test }
      params: [{ name: chemin, value: apps/liens/worker }]
      workspaces: [{ name: source, workspace: source }]

    - name: build
      runAfter: [tests]
      taskRef: { name: kaniko-build }
      params:
        - { name: contexte, value: apps/liens/worker }
        - { name: image, value: "registre.lab.home.arpa/liens/worker:$(tasks.clone.results.commit)" }
      workspaces: [{ name: source, workspace: source }]

    - name: deploiement-dev
      runAfter: [build]
      taskRef: { name: maj-deploiement }
      params: [{ name: tag, value: $(tasks.clone.results.commit) }]

  finally:                      # s'exécute TOUJOURS, succès ou échec
    - name: statut-final
      taskRef: { name: forgejo-statut }
      params:
        - { name: depot, value: $(params.depot) }
        - { name: commit, value: $(params.revision) }
        - name: etat
          value: "$(tasks.status)"     # Succeeded / Failed / Completed
EOF
kubectl apply -f ~/homelab/k8s/ci/tekton/pipelines/
```

> 💡 `$(tasks.status)` vaut `Succeeded`, `Failed` ou `Completed` ; Forgejo attend `success` / `failure`. Ajoute à la Task `forgejo-statut` une petite conversion (`case`) : c'est un bon exercice.

Lancer à la main :

```bash
tkn pipeline start ci-liens-worker -n ci \
  -p depot-url=https://forge.lab.home.arpa/lab/homelab.git \
  -p depot=lab/homelab \
  -p revision=$(git -C ~/homelab rev-parse HEAD) \
  -w name=source,volumeClaimTemplateFile=<(echo '{"spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"1Gi"}}}}') \
  --showlog
```

✅ Les étapes s'enchaînent dans le terminal (et dans le Dashboard) ; l'image apparaît dans Zot ; un commit `deploy(dev): …` apparaît dans le dépôt `deploiements` ; le commit de `homelab` porte un statut dans Forgejo.

### Étape 5 — Les Triggers (version simple, sans orchestrateur)

```bash
kubectl -n ci create secret generic webhook-secret --from-literal=secret=$(openssl rand -hex 20)
cat > ~/homelab/k8s/ci/tekton/triggers/triggers.yaml <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata: { name: tekton-triggers, namespace: ci }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: tekton-triggers-eventlistener, namespace: ci }
subjects: [{ kind: ServiceAccount, name: tekton-triggers, namespace: ci }]
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: tekton-triggers-eventlistener-roles }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: tekton-triggers-eventlistener-ci }
subjects: [{ kind: ServiceAccount, name: tekton-triggers, namespace: ci }]
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: tekton-triggers-eventlistener-clusterroles }
---
apiVersion: triggers.tekton.dev/v1beta1
kind: TriggerBinding
metadata: { name: forgejo-push, namespace: ci }
spec:
  params:
    - { name: revision, value: $(body.after) }
    - { name: depot-url, value: $(body.repository.clone_url) }
    - { name: depot, value: $(body.repository.full_name) }
---
apiVersion: triggers.tekton.dev/v1beta1
kind: TriggerTemplate
metadata: { name: ci-liens-worker, namespace: ci }
spec:
  params: [{ name: revision }, { name: depot-url }, { name: depot }]
  resourcetemplates:
    - apiVersion: tekton.dev/v1
      kind: PipelineRun
      metadata:
        generateName: ci-liens-worker-
      spec:
        pipelineRef: { name: ci-liens-worker }
        params:
          - { name: revision, value: $(tt.params.revision) }
          - { name: depot-url, value: $(tt.params.depot-url) }
          - { name: depot, value: $(tt.params.depot) }
        workspaces:
          - name: source
            volumeClaimTemplate:
              spec: { accessModes: [ReadWriteOnce], resources: { requests: { storage: 1Gi } } }
---
apiVersion: triggers.tekton.dev/v1beta1
kind: EventListener
metadata: { name: forgejo, namespace: ci }
spec:
  serviceAccountName: tekton-triggers
  triggers:
    - name: push-main
      interceptors:
        - ref: { name: github }            # les webhooks Forgejo/Gitea sont compatibles avec ceux de GitHub
          params:
            - name: secretRef
              value: { secretName: webhook-secret, secretKey: secret }
            - { name: eventTypes, value: [push] }
        - ref: { name: cel }               # filtre : seulement la branche main
          params:
            - { name: filter, value: "body.ref == 'refs/heads/main'" }
      bindings: [{ ref: forgejo-push }]
      template: { ref: ci-liens-worker }
EOF
kubectl apply -f ~/homelab/k8s/ci/tekton/triggers/triggers.yaml
kubectl -n ci get svc el-forgejo
```

Expose `el-forgejo` (port 8080) par une HTTPRoute `hooks.admin.k8s.lab.home.arpa`. Dans Forgejo, sur le dépôt `homelab` : *Paramètres → Webhooks → Ajouter → Forgejo* : URL `https://hooks.admin.k8s.lab.home.arpa`, type JSON, secret = la valeur de `webhook-secret`, événement **Push**.

✅ Un `git push forge main` déclenche un PipelineRun (`tkn pipelinerun list -n ci`).

### Étape 6 — Ton orchestrateur en Go

Maintenant, on remplace l'EventListener (qui lance tout, tout de suite) par **ton** orchestrateur.

**Spécification :**
1. reçoit le webhook Forgejo et **vérifie la signature HMAC** (en-tête `X-Forgejo-Signature`) ;
2. lit `.ci/pipelines.yaml` dans le dépôt (via l'API Forgejo) : quels pipelines, pour quelles branches, quels chemins de fichiers ;
3. **condition de création** : la branche correspond, et au moins un fichier modifié correspond aux chemins ;
4. **condition d'exécution** : pas plus d'**un** PipelineRun en cours par couple (pipeline, branche), et pas plus de **N** au total dans le cluster ;
5. sinon : **file d'attente Redis** ; stratégie « remplacer » : si un run de même (pipeline, branche) attend déjà, le nouveau le **remplace** (inutile de tester un commit déjà dépassé) ;
6. une boucle relance la file toutes les 15 secondes ;
7. expose `/metrics` (runs créés, en attente, ignorés) et `/healthz`.

Le fichier de configuration côté dépôt :

```yaml
# .ci/pipelines.yaml (dans le dépôt homelab)
pipelines:
  - nom: ci-liens-worker
    branches: ["main"]
    chemins: ["apps/liens/worker/**"]
  - nom: ci-liens-api
    branches: ["main"]
    chemins: ["apps/liens/api/**"]
```

Le code (version de départ, à enrichir) :

```bash
mkdir -p ~/homelab/apps/orchestrateur && cd ~/homelab/apps/orchestrateur
cat > main.go <<'EOF'
// orchestrateur : décide si et quand lancer un pipeline Tekton à partir d'un webhook Forgejo.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/bmatcuk/doublestar/v4"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"github.com/redis/go-redis/v9"
	"gopkg.in/yaml.v3"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"
)

var gvrPipelineRun = schema.GroupVersionResource{Group: "tekton.dev", Version: "v1", Resource: "pipelineruns"}

type evenementPush struct {
	Ref     string `json:"ref"`
	After   string `json:"after"`
	Commits []struct {
		Added    []string `json:"added"`
		Modified []string `json:"modified"`
		Removed  []string `json:"removed"`
	} `json:"commits"`
	Repository struct {
		FullName string `json:"full_name"`
		CloneURL string `json:"clone_url"`
	} `json:"repository"`
}

type configCI struct {
	Pipelines []struct {
		Nom      string   `yaml:"nom"`
		Branches []string `yaml:"branches"`
		Chemins  []string `yaml:"chemins"`
	} `yaml:"pipelines"`
}

// demande = un pipeline à lancer (stocké tel quel dans Redis en JSON)
type demande struct {
	Pipeline string `json:"pipeline"`
	Branche  string `json:"branche"`
	Depot    string `json:"depot"`
	DepotURL string `json:"depot_url"`
	Commit   string `json:"commit"`
}

var (
	crees    = promauto.NewCounterVec(prometheus.CounterOpts{Name: "orchestrateur_runs_crees_total"}, []string{"pipeline"})
	ignores  = promauto.NewCounterVec(prometheus.CounterOpts{Name: "orchestrateur_evenements_ignores_total"}, []string{"raison"})
	enAttente = promauto.NewGauge(prometheus.GaugeOpts{Name: "orchestrateur_file_attente"})
)

type orchestrateur struct {
	log       *slog.Logger
	secret    []byte
	forgeURL  string
	forgeJeton string
	namespace string
	maxTotal  int
	k8s       dynamic.Interface
	rdb       *redis.Client
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	cfg, err := rest.InClusterConfig() // l'orchestrateur tourne dans le cluster, avec son ServiceAccount
	if err != nil {
		log.Error("config Kubernetes", "erreur", err)
		os.Exit(1)
	}
	o := &orchestrateur{
		log:        log,
		secret:     []byte(os.Getenv("WEBHOOK_SECRET")),
		forgeURL:   os.Getenv("FORGE_URL"),
		forgeJeton: os.Getenv("FORGE_TOKEN"),
		namespace:  os.Getenv("NAMESPACE"),
		maxTotal:   5,
		k8s:        dynamic.NewForConfigOrDie(cfg),
		rdb:        redis.NewClient(&redis.Options{Addr: os.Getenv("REDIS_ADDR")}),
	}

	go o.boucleFile(context.Background())

	http.HandleFunc("/webhook", o.webhook)
	http.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	http.Handle("/metrics", promhttp.Handler())
	log.Info("orchestrateur démarré")
	http.ListenAndServe(":8080", nil)
}

// webhook : vérifie la signature, applique les conditions de création, tente de lancer.
func (o *orchestrateur) webhook(w http.ResponseWriter, r *http.Request) {
	corps, _ := io.ReadAll(io.LimitReader(r.Body, 5<<20))
	if !o.signatureValide(corps, r.Header.Get("X-Forgejo-Signature")) {
		ignores.WithLabelValues("signature").Inc()
		http.Error(w, "signature invalide", http.StatusUnauthorized)
		return
	}
	var ev evenementPush
	if err := json.Unmarshal(corps, &ev); err != nil {
		http.Error(w, "JSON invalide", http.StatusBadRequest)
		return
	}
	branche := strings.TrimPrefix(ev.Ref, "refs/heads/")
	fichiers := fichiersModifies(ev)

	cfg, err := o.lireConfigCI(ev.Repository.FullName, ev.After)
	if err != nil {
		o.log.Warn("pas de .ci/pipelines.yaml", "depot", ev.Repository.FullName, "erreur", err)
		ignores.WithLabelValues("pas-de-config").Inc()
		w.WriteHeader(http.StatusAccepted)
		return
	}
	for _, p := range cfg.Pipelines {
		if !contient(p.Branches, branche) || !unCheminCorrespond(p.Chemins, fichiers) {
			ignores.WithLabelValues("conditions-creation").Inc()
			continue
		}
		d := demande{Pipeline: p.Nom, Branche: branche, Depot: ev.Repository.FullName, DepotURL: ev.Repository.CloneURL, Commit: ev.After}
		o.lancerOuMettreEnFile(r.Context(), d)
	}
	w.WriteHeader(http.StatusAccepted)
}

func (o *orchestrateur) signatureValide(corps []byte, signature string) bool {
	mac := hmac.New(sha256.New, o.secret)
	mac.Write(corps)
	attendu := hex.EncodeToString(mac.Sum(nil))
	return hmac.Equal([]byte(attendu), []byte(signature)) // comparaison en temps constant
}

// lancerOuMettreEnFile applique les conditions d'exécution.
func (o *orchestrateur) lancerOuMettreEnFile(ctx context.Context, d demande) {
	if o.peutLancer(ctx, d) {
		if err := o.creerPipelineRun(ctx, d); err == nil {
			return
		}
	}
	// Stratégie « remplacer » : une seule demande en attente par (pipeline, branche)
	cle := fmt.Sprintf("%s|%s", d.Pipeline, d.Branche)
	valeur, _ := json.Marshal(d)
	o.rdb.HSet(ctx, "orchestrateur:attente", cle, valeur)
	o.log.Info("mis en file d'attente", "pipeline", d.Pipeline, "branche", d.Branche, "commit", d.Commit)
}

func (o *orchestrateur) peutLancer(ctx context.Context, d demande) bool {
	runs, err := o.k8s.Resource(gvrPipelineRun).Namespace(o.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return false
	}
	total, memeCouple := 0, 0
	for _, run := range runs.Items {
		if termine(run) {
			continue
		}
		total++
		l := run.GetLabels()
		if l["orchestrateur/pipeline"] == d.Pipeline && l["orchestrateur/branche"] == d.Branche {
			memeCouple++
		}
	}
	return memeCouple == 0 && total < o.maxTotal
}

func termine(run unstructured.Unstructured) bool {
	conditions, _, _ := unstructured.NestedSlice(run.Object, "status", "conditions")
	for _, c := range conditions {
		if m, ok := c.(map[string]any); ok && m["type"] == "Succeeded" && m["status"] != "Unknown" {
			return true
		}
	}
	return false
}

func (o *orchestrateur) creerPipelineRun(ctx context.Context, d demande) error {
	run := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "tekton.dev/v1",
		"kind":       "PipelineRun",
		"metadata": map[string]any{
			"generateName": d.Pipeline + "-",
			"labels": map[string]any{
				"orchestrateur/pipeline": d.Pipeline,
				"orchestrateur/branche":  d.Branche,
			},
		},
		"spec": map[string]any{
			"pipelineRef": map[string]any{"name": d.Pipeline},
			"params": []any{
				map[string]any{"name": "revision", "value": d.Commit},
				map[string]any{"name": "depot-url", "value": d.DepotURL},
				map[string]any{"name": "depot", "value": d.Depot},
			},
			"workspaces": []any{map[string]any{
				"name": "source",
				"volumeClaimTemplate": map[string]any{"spec": map[string]any{
					"accessModes": []any{"ReadWriteOnce"},
					"resources":   map[string]any{"requests": map[string]any{"storage": "1Gi"}},
				}},
			}},
		},
	}}
	_, err := o.k8s.Resource(gvrPipelineRun).Namespace(o.namespace).Create(ctx, run, metav1.CreateOptions{})
	if err == nil {
		crees.WithLabelValues(d.Pipeline).Inc()
		o.log.Info("PipelineRun créé", "pipeline", d.Pipeline, "commit", d.Commit)
	}
	return err
}

// boucleFile relance régulièrement les demandes en attente.
func (o *orchestrateur) boucleFile(ctx context.Context) {
	for range time.Tick(15 * time.Second) {
		attente, err := o.rdb.HGetAll(ctx, "orchestrateur:attente").Result()
		if err != nil {
			continue
		}
		enAttente.Set(float64(len(attente)))
		for cle, valeur := range attente {
			var d demande
			json.Unmarshal([]byte(valeur), &d)
			if o.peutLancer(ctx, d) && o.creerPipelineRun(ctx, d) == nil {
				o.rdb.HDel(ctx, "orchestrateur:attente", cle)
			}
		}
	}
}

func (o *orchestrateur) lireConfigCI(depot, commit string) (*configCI, error) {
	url := fmt.Sprintf("%s/api/v1/repos/%s/raw/.ci/pipelines.yaml?ref=%s", o.forgeURL, depot, commit)
	req, _ := http.NewRequest(http.MethodGet, url, nil)
	req.Header.Set("Authorization", "token "+o.forgeJeton)
	rep, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer rep.Body.Close()
	if rep.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("code %d", rep.StatusCode)
	}
	var cfg configCI
	return &cfg, yaml.NewDecoder(rep.Body).Decode(&cfg)
}

func fichiersModifies(ev evenementPush) []string {
	var tous []string
	for _, c := range ev.Commits {
		tous = append(tous, c.Added...)
		tous = append(tous, c.Modified...)
		tous = append(tous, c.Removed...)
	}
	return tous
}

func unCheminCorrespond(motifs, fichiers []string) bool {
	if len(motifs) == 0 {
		return true
	}
	for _, m := range motifs {
		for _, f := range fichiers {
			if ok, _ := doublestar.Match(m, f); ok {
				return true
			}
		}
	}
	return false
}

func contient(liste []string, x string) bool {
	for _, v := range liste {
		if v == x {
			return true
		}
	}
	return false
}
EOF
cat > go.mod <<'EOF'
module lab/orchestrateur

go 1.23
EOF
docker run --rm -v "$PWD:/src" -w /src golang:1.23 go mod tidy
```

Les points importants de ce code :
- `hmac.Equal` : comparer une signature en **temps constant** (une comparaison classique laisserait fuiter, par le temps de réponse, combien de caractères sont corrects) ;
- le **client dynamique** de client-go manipule des objets d'un type quelconque (ici les PipelineRuns de Tekton) sans générer de code ;
- les **labels** posés sur les PipelineRuns permettent de compter « les runs en cours de ce couple » ;
- un `HSET` Redis par couple (pipeline, branche) implémente la stratégie « remplacer ».

**Ce qu'il reste à faire, comme exercices guidés** (on les fait ensemble) :
1. des **tests unitaires** pour `unCheminCorrespond`, `signatureValide`, `peutLancer` (avec un faux client dynamique : `k8s.io/client-go/dynamic/fake`) ;
2. une condition « heures ouvrées » configurable par pipeline ;
3. un Dockerfile (même modèle que le worker), un chart Helm (bibliothèque `commun`), un `ServiceAccount` avec un `Role` qui n'autorise **que** `get/list/create` sur les `pipelineruns` du namespace `ci` ;
4. remplacer le webhook Forgejo : il pointe désormais vers l'orchestrateur, plus vers l'EventListener.

### Étape 7 — Lire le moteur de l'entreprise

Maintenant que tu as écrit le tien, lis (en privé) le moteur d'orchestration de l'entreprise. Note :
- les conditions de création et d'exécution qu'il gère et que tu n'avais pas prévues ;
- ses stratégies de file d'attente ;
- comment il configure les pods des pipelines (annotations, nodeSelector vers des nœuds dédiés).

---

## 💥 On casse

<details>
<summary>1. 20 pushs en 10 secondes</summary>

```bash
for i in $(seq 1 20); do echo "// $i" >> apps/liens/worker/main.go; git commit -qam "test $i"; git push -q forge main; done
```

- Avec l'EventListener seul : **20 PipelineRuns** simultanés.
- Avec ton orchestrateur : **1** en cours, **1** en attente (le dernier commit), les autres remplacés. Vérifie avec `tkn pipelinerun list -n ci` et la métrique `orchestrateur_file_attente`.

</details>

<details>
<summary>2. Une signature invalide</summary>

- `curl -X POST https://…/webhook -H "X-Forgejo-Signature: abc" -d '{}'` → `401`, et `orchestrateur_evenements_ignores_total{raison="signature"}` augmente.

</details>

<details>
<summary>3. Redis redémarre</summary>

- Avec des demandes en attente, redémarre Redis **sans persistance** : la file est **perdue**.
- Solutions possibles : persistance Redis (AOF), ou reconstruire la file au démarrage à partir des derniers commits. Écris un ADR.

</details>

<details>
<summary>4. Kaniko manque de mémoire</summary>

- Ajoute `computeResources: { limits: { memory: 256Mi } }` au step Kaniko et construis l'image `web` (Next.js, gourmande).
- Le pod est `OOMKilled` : `tkn taskrun describe <run>` et `kubectl describe pod` le montrent. Fixe des ressources adaptées par Task.

</details>

---

## ❓ Questions de compréhension

1. Quelle est la différence entre une `Task`, un `Pipeline` et un `PipelineRun` ?
2. Pourquoi un orchestrateur entre le webhook et Tekton ?
3. Pourquoi comparer une signature HMAC en temps constant ?
4. Pourquoi Kaniko plutôt que monter le socket Docker du nœud ?
5. Que garantit le bloc `finally` d'un Pipeline ?
6. Ton orchestrateur est-il un point unique de défaillance ? Que se passe-t-il s'il tombe pendant un webhook ?

<details>
<summary>Réponses</summary>

1. La Task est un modèle d'étapes (un pod) ; le Pipeline enchaîne des Tasks ; le PipelineRun est une **exécution** concrète d'un Pipeline avec des paramètres.
2. Pour décider **si** un pipeline concerne un push (branche, chemins) et **quand** le lancer (concurrence, charge du cluster, horaires), avec une file d'attente — ce que les Triggers seuls ne font pas.
3. Une comparaison qui s'arrête au premier caractère différent répond plus vite pour une mauvaise signature que pour une presque bonne : un attaquant pourrait deviner la signature caractère par caractère en mesurant les temps.
4. Monter le socket Docker donne l'équivalent d'un accès **root** au nœud ; Kaniko construit en espace utilisateur, sans démon.
5. Ses Tasks s'exécutent **toujours**, que le pipeline réussisse ou échoue : idéal pour poser le statut final ou nettoyer.
6. Oui. S'il tombe, les webhooks reçus pendant la panne sont perdus (Forgejo peut les rejouer depuis son interface, et l'entreprise a d'ailleurs un pipeline dédié pour récupérer des événements). Pistes : plusieurs réplicas + Redis comme état partagé, ou rejeu des livraisons de webhooks.

</details>

## 📝 Journal

Le chemin complet d'un push jusqu'au déploiement en dev, avec tes mots ; ce que tu as découvert en lisant le moteur de l'entreprise (notes privées).

## 📚 Doc officielle

- Tekton Pipelines : https://tekton.dev/docs/pipelines/ · Triggers : https://tekton.dev/docs/triggers/
- Interceptors (GitHub, CEL) : https://tekton.dev/docs/triggers/interceptors/
- Kaniko : https://github.com/GoogleContainerTools/kaniko (archivé) · fork maintenu : https://github.com/chainguard-dev/kaniko
- Webhooks Forgejo : https://forgejo.org/docs/latest/user/webhooks/
- client-go, client dynamique : https://pkg.go.dev/k8s.io/client-go/dynamic
- go-redis : https://redis.uptrace.dev
