# 22 — Observabilité : métriques, logs, traces, alertes

> **Machines** : cluster k8s, stockage-1 (Garage) · **Durée** : 15–20 h · **Prérequis** : 16, 21 · **Piste** : 🅱 marché (l'entreprise utilise Datadog, payant)

## 🎯 Objectif

**Voir** ce qui se passe dans le lab, et **être prévenu** quand ça va mal, avec la stack open source la plus demandée du marché :

| Pilier | Question | Outil |
|---|---|---|
| **Métriques** | « combien, à quelle vitesse, avec quelle latence ? » | Prometheus |
| **Logs** | « que s'est-il passé exactement ? » | Loki (+ Alloy pour la collecte) |
| **Traces** | « par où est passée cette requête, et où a-t-elle perdu du temps ? » | Tempo + OpenTelemetry |
| **Visualisation** | tableaux de bord, exploration | Grafana |
| **Alertes** | « réveille-moi si… » | Alertmanager → ntfy (téléphone) |

À la fin : d'une **alerte** à la **cause racine** en moins de 5 minutes, en passant d'un graphique à une trace puis aux logs.

---

## 🧠 Les notions

### Les trois piliers, et comment ils se relient

```
 Alerte : « taux d'erreur de l'API > 2 % »
     │
     ▼
 Métrique (Grafana) : les erreurs viennent de /r/{code}, depuis 14 h 02, latence p95 x10
     │  clic sur un point du graphique (« exemplar » : un trace_id attaché à la mesure)
     ▼
 Trace (Tempo) : api → postgres : 2,8 s sur la requête SELECT…
     │  clic « logs de cette trace » (même trace_id)
     ▼
 Logs (Loki) : "connexion au pool épuisée, 10/10 utilisées"   ← la cause
```

Le lien entre les trois : le **`trace_id`**, présent dans les traces, dans les logs (on l'y écrit) et attaché à certaines mesures.

### Prometheus

- **Modèle pull** : Prometheus **va chercher** (*scrape*) les métriques sur l'endpoint `/metrics` de chaque cible, toutes les 15–30 s.
- Une **série** = un nom + des **labels** : `liens_requetes_total{route="/r/{code}", code="302"}`.
- **Types** : `counter` (ne fait qu'augmenter : requêtes, erreurs), `gauge` (monte et descend : mémoire, taille de file), `histogram` (répartition en tranches : latences).
- **PromQL**, le langage de requête :

| Requête | Signification |
|---|---|
| `rate(liens_requetes_total[5m])` | requêtes **par seconde**, moyennées sur 5 min |
| `sum by (code) (rate(liens_requetes_total[5m]))` | idem, regroupé par code HTTP |
| `sum(rate(liens_requetes_total{code=~"5.."}[5m])) / sum(rate(liens_requetes_total[5m]))` | **taux d'erreur** |
| `histogram_quantile(0.95, sum by (le) (rate(liens_requete_duree_secondes_bucket[5m])))` | latence **p95** (95 % des requêtes sont plus rapides) |

> ⚠️ **La cardinalité** : chaque combinaison de labels crée une série. Un label `user_id` ou `code_du_lien` (des milliers de valeurs) peut créer des millions de séries et faire tomber Prometheus. Les labels doivent avoir **peu** de valeurs possibles.

### Les méthodes RED et USE

- **RED** pour les **services** : **R**ate (débit), **E**rrors (erreurs), **D**uration (latence).
- **USE** pour les **ressources** (CPU, disque, réseau) : **U**tilization, **S**aturation, **E**rrors.

### Alerter sur les symptômes

Une bonne alerte décrit ce que **subit l'utilisateur** (« 5 % des redirections échouent », « le p95 dépasse 1 s »), pas une cause supposée (« CPU à 80 % » : souvent sans impact). Chaque alerte doit être **actionnable** et avoir un **runbook**. Une alerte qui sonne pour rien finit ignorée : la **fatigue d'alerte** est un vrai risque.

### OpenTelemetry

**OpenTelemetry** (OTel, CNCF) est le **standard** d'instrumentation : des bibliothèques pour chaque langage qui produisent traces, métriques et logs dans un format commun (OTLP), et un **Collector** qui les reçoit, les transforme et les envoie vers n'importe quel outil (Tempo, Datadog, Jaeger…). Instrumenter en OTel, c'est ne pas être lié à un fournisseur.

> 🏢 **Dans l'entreprise**, **Datadog** fait tout cela en un service payant (agent sur chaque nœud, métriques, logs, APM). Construire l'équivalent toi-même te fera comprendre ce qu'il fait — et c'est la stack que tu rencontreras dans la majorité des autres entreprises.

---

## 🛠️ Pas à pas

### Étape 1 — kube-prometheus-stack

Ce chart installe Prometheus, Alertmanager, Grafana, les *exporters* standard (node-exporter sur chaque nœud, kube-state-metrics pour l'état des objets Kubernetes) et des **centaines** d'alertes et de tableaux de bord prêts à l'emploi.

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm repo update
mkdir -p ~/homelab/k8s/plateforme/observabilite
cat > ~/homelab/k8s/plateforme/observabilite/kps-values.yaml <<'EOF'
prometheus:
  prometheusSpec:
    retention: 15d
    storageSpec:
      volumeClaimTemplate:
        spec:
          storageClassName: longhorn
          resources: { requests: { storage: 20Gi } }
    # découvrir les ServiceMonitor / PodMonitor / PrometheusRule de TOUS les namespaces
    serviceMonitorSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    enableFeatures: [exemplar-storage]
grafana:
  adminPassword: change-moi-puis-mets-moi-dans-vault
  sidecar:
    dashboards:
      enabled: true
      searchNamespace: ALL          # charger les tableaux de bord déclarés en ConfigMap partout
  persistence:
    enabled: true
    storageClassName: longhorn
alertmanager:
  alertmanagerSpec:
    storage:
      volumeClaimTemplate:
        spec:
          storageClassName: longhorn
          resources: { requests: { storage: 1Gi } }
# k3s : ces composants n'exposent pas leurs métriques comme un kubeadm classique
kubeControllerManager: { enabled: false }
kubeScheduler: { enabled: false }
kubeProxy: { enabled: false }
EOF
helm install kps prometheus-community/kube-prometheus-stack -n observabilite --create-namespace \
  -f ~/homelab/k8s/plateforme/observabilite/kps-values.yaml
kubectl -n observabilite get pods
```

Expose Grafana sur la Gateway `admin` (`grafana.admin.k8s.lab.home.arpa`, Service `kps-grafana`, port 80), connecte-toi (`admin` + le mot de passe), et parcours les tableaux de bord *Kubernetes / Compute Resources / …* et *Node Exporter / Nodes*.

> 💡 Passe les mots de passe dans Vault + ESO (chapitre 20) et fais gérer tout ça par Argo CD (chapitre 19) dès que ça fonctionne.

### Étape 2 — Collecter les métriques du projet « liens »

Les services exposent déjà `/metrics` (chapitre 14). Un **ServiceMonitor** dit à Prometheus de les collecter. Ajoute-le au chart `commun` (chapitre 17), activable par une valeur :

```yaml
{{- define "commun.servicemonitor" -}}
{{- if .Values.metriques.enabled }}
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: {{ include "commun.nom" . }}
spec:
  selector:
    matchLabels:
      {{- include "commun.selecteur" . | nindent 6 }}
  endpoints:
    - port: {{ .Values.metriques.port | default "http" }}
      path: /metrics
      interval: 15s
{{- end }}
{{- end -}}
```

Pour le worker (métriques sur le port 9100, sans Service), utilise un **PodMonitor** ou ajoute un Service dédié. Dans Grafana, *Explore* → Prometheus :

```promql
sum by (route, code) (rate(liens_requetes_total[5m]))
```

✅ Les courbes du trafic k6 apparaissent.

### Étape 3 — Loki et Alloy : les logs

Loki stocke les logs dans Garage :

```bash
# Sur stockage-1
garage bucket create loki && garage key create loki && garage bucket allow --read --write loki --key loki
```

```bash
helm repo add grafana https://grafana.github.io/helm-charts && helm repo update
cat > ~/homelab/k8s/plateforme/observabilite/loki-values.yaml <<'EOF'
deploymentMode: SingleBinary         # un seul processus : suffisant pour le lab
loki:
  auth_enabled: false
  commonConfig:
    replication_factor: 1
  schemaConfig:
    configs:
      - from: "2024-01-01"
        store: tsdb
        object_store: s3
        schema: v13
        index: { prefix: index_, period: 24h }
  storage:
    type: s3
    bucketNames: { chunks: loki, ruler: loki, admin: loki }
    s3:
      endpoint: https://s3.lab.home.arpa
      region: garage
      accessKeyId: ${GARAGE_ACCESS_KEY}        # via un Secret et extraEnvFrom, voir la doc du chart
      secretAccessKey: ${GARAGE_SECRET_KEY}
      s3ForcePathStyle: true
  limits_config:
    retention_period: 168h
singleBinary:
  replicas: 1
  persistence: { storageClass: longhorn, size: 10Gi }
read: { replicas: 0 }
write: { replicas: 0 }
backend: { replicas: 0 }
EOF
helm install loki grafana/loki -n observabilite -f ~/homelab/k8s/plateforme/observabilite/loki-values.yaml
```

**Alloy** (le collecteur de Grafana) tourne sur chaque nœud, lit les logs des pods et les envoie à Loki avec les labels Kubernetes (namespace, pod, conteneur) :

```bash
cat > ~/homelab/k8s/plateforme/observabilite/alloy-values.yaml <<'EOF'
alloy:
  configMap:
    content: |
      discovery.kubernetes "pods" {
        role = "pod"
      }
      discovery.relabel "pods" {
        targets = discovery.kubernetes.pods.targets
        rule {
          source_labels = ["__meta_kubernetes_namespace"]
          target_label  = "namespace"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_name"]
          target_label  = "pod"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_container_name"]
          target_label  = "container"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"]
          target_label  = "app"
        }
      }
      loki.source.kubernetes "pods" {
        targets    = discovery.relabel.pods.output
        forward_to = [loki.process.json.receiver]
      }
      // extraire les champs des logs JSON (niveau, trace_id)
      loki.process "json" {
        stage.json {
          expressions = { niveau = "niveau", trace_id = "trace_id" }
        }
        stage.labels {
          values = { niveau = "" }
        }
        forward_to = [loki.write.local.receiver]
      }
      loki.write "local" {
        endpoint {
          url = "http://loki.observabilite.svc:3100/loki/api/v1/push"
        }
      }
controller:
  type: daemonset
EOF
helm install alloy grafana/alloy -n observabilite -f ~/homelab/k8s/plateforme/observabilite/alloy-values.yaml
```

Ajoute Loki comme source de données dans Grafana (*Connections → Data sources → Loki*, URL `http://loki.observabilite.svc:3100`, ou par les valeurs `grafana.additionalDataSources` du chart). Dans *Explore* :

```logql
{namespace="liens-dev", app="liens-api"} |= "clic perdu"
sum by (niveau) (count_over_time({namespace="liens-dev"} | json [5m]))
```

> 💡 **LogQL** : Loki n'indexe **que les labels** (pas le contenu des logs, contrairement à Elasticsearch), ce qui le rend très économique. On filtre d'abord par labels `{…}`, puis on cherche dans le texte (`|=`), on parse (`| json`), on agrège.

### Étape 4 — Tempo et OpenTelemetry : les traces

```bash
helm install tempo grafana/tempo -n observabilite \
  --set tempo.storage.trace.backend=local \
  --set persistence.enabled=true --set persistence.storageClassName=longhorn
```

(Pour aller plus loin : stockage S3 dans Garage, comme Loki.)

L'**OpenTelemetry Collector** reçoit les traces des applis (protocole OTLP) et les envoie à Tempo :

```bash
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts && helm repo update
cat > ~/homelab/k8s/plateforme/observabilite/otel-values.yaml <<'EOF'
mode: deployment
image:
  repository: otel/opentelemetry-collector-contrib
config:
  receivers:
    otlp:
      protocols:
        grpc: { endpoint: 0.0.0.0:4317 }
        http: { endpoint: 0.0.0.0:4318 }
  processors:
    batch: {}
  exporters:
    otlp/tempo:
      endpoint: tempo.observabilite.svc:4317
      tls: { insecure: true }
  service:
    pipelines:
      traces:
        receivers: [otlp]
        processors: [batch]
        exporters: [otlp/tempo]
EOF
helm install otel open-telemetry/opentelemetry-collector -n observabilite -f ~/homelab/k8s/plateforme/observabilite/otel-values.yaml
```

**Instrumenter l'API Python** — l'instrumentation **automatique** d'OpenTelemetry couvre FastAPI, psycopg, redis et pika sans toucher au code :

```text
# apps/liens/api/requirements.txt (ajouts)
opentelemetry-distro==0.49b*
opentelemetry-exporter-otlp==1.28.*
```

```dockerfile
# apps/liens/api/Dockerfile : à l'étape deps, après pip install
RUN PYTHONPATH=/install/lib/python3.12/site-packages /install/bin/opentelemetry-bootstrap -a requirements \
    | xargs pip install --no-cache-dir --prefix=/install
# et la commande de démarrage devient :
CMD ["opentelemetry-instrument", "uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8000"]
```

Les variables d'environnement (valeurs du dépôt de déploiement) :

```yaml
env:
  OTEL_SERVICE_NAME: liens-api
  OTEL_EXPORTER_OTLP_ENDPOINT: http://otel-opentelemetry-collector.observabilite.svc:4318
  OTEL_EXPORTER_OTLP_PROTOCOL: http/protobuf
  OTEL_PYTHON_LOG_CORRELATION: "true"     # ajoute trace_id aux logs Python
```

Pour le **worker Go**, l'instrumentation est manuelle (SDK `go.opentelemetry.io/otel`) : créer un *span* par message traité, et **extraire le contexte de trace** des en-têtes du message RabbitMQ (que l'API y aura injecté). C'est ce qui relie les deux moitiés de la trace à travers la file : un excellent exercice, qu'on fait ensemble.

Ajoute Tempo comme source de données dans Grafana, avec le lien **traces → logs** (*Trace to logs* : source Loki, filtrer par `trace_id`). Dans *Explore → Tempo*, cherche les traces de `liens-api` : tu vois chaque redirection décomposée (FastAPI → Redis → Postgres → RabbitMQ).

### Étape 5 — Des tableaux de bord en code

Un tableau de bord créé à la main dans Grafana est perdu si Grafana est réinstallé. On les **versionne** : un tableau de bord = un fichier JSON dans une ConfigMap portant le label `grafana_dashboard: "1"` (le *sidecar* de Grafana les charge automatiquement).

1. Construis dans Grafana un tableau de bord « liens — RED » : débit par route, taux d'erreur, latence p50/p95/p99, hits/miss du cache, longueur de la file `clics`, clics traités par le worker.
2. Exporte-le (*Share → Export → Save to file*).
3. Range-le dans `k8s/plateforme/observabilite/dashboards/liens-red.json`, et crée la ConfigMap avec Kustomize ou un petit chart :

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: dashboard-liens-red
  namespace: observabilite
  labels: { grafana_dashboard: "1" }
data:
  liens-red.json: |
    { … le contenu exporté … }
```

Fais de même pour un tableau de bord « plateforme » (nœuds, Longhorn, CNPG, RabbitMQ — ces projets fournissent des tableaux de bord officiels à importer).

### Étape 6 — Les alertes

Une alerte est une **PrometheusRule** :

```yaml
# k8s/plateforme/observabilite/alertes/liens.yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: liens
  namespace: observabilite
spec:
  groups:
    - name: liens
      rules:
        - alert: LiensTauxErreurEleve
          expr: |
            sum(rate(liens_requetes_total{code=~"5.."}[5m]))
              / sum(rate(liens_requetes_total[5m])) > 0.02
          for: 5m                       # la condition doit durer 5 min (évite les faux positifs)
          labels:
            severity: critical
          annotations:
            summary: "Plus de 2 % d'erreurs sur l'API liens"
            runbook_url: https://forge.lab.home.arpa/lab/homelab/src/branch/main/docs/runbooks/liens-taux-erreur.md

        - alert: LiensLatenceElevee
          expr: |
            histogram_quantile(0.95, sum by (le) (rate(liens_requete_duree_secondes_bucket{route="/r/{code}"}[5m]))) > 0.5
          for: 10m
          labels: { severity: warning }
          annotations:
            summary: "p95 des redirections au-dessus de 500 ms"

        - alert: LiensFileClicsBloquee
          expr: rabbitmq_queue_messages_ready{queue="clics"} > 1000
          for: 10m
          labels: { severity: warning }
          annotations:
            summary: "Plus de 1000 clics en attente : le worker ne suit pas"

        - alert: CertificatExpireBientot
          expr: probe_ssl_earliest_cert_expiry - time() < 3600 * 6
          for: 10m
          labels: { severity: critical }
          annotations:
            summary: "Le certificat de {{ $labels.instance }} expire dans moins de 6 h"
```

Écris **un runbook par alerte** dans `docs/runbooks/` (symptôme → vérifications → actions → escalade).

La dernière alerte utilise le **blackbox exporter** (sondes HTTP/TLS depuis l'extérieur des applis) : installe `prometheus-community/prometheus-blackbox-exporter` et déclare des `Probe` vers https://liens.k8s.lab.home.arpa, https://forge.lab.home.arpa, https://pve1.lab.home.arpa:8006…

### Étape 7 — Être prévenu sur son téléphone : ntfy

Déploie **ntfy** dans le cluster (image `binwiederhier/ntfy`, commande `serve`, exposé sur `ntfy.admin.k8s.lab.home.arpa`), installe l'application ntfy sur ton téléphone et abonne-toi au sujet `alertes` de ton serveur (accessible chez toi, ou via WireGuard au chapitre 26).

Configure Alertmanager (valeurs `alertmanager.config` du chart) :

```yaml
alertmanager:
  config:
    route:
      receiver: ntfy
      group_by: [alertname, namespace]
      group_wait: 30s          # attendre 30 s pour regrouper les alertes liées
      repeat_interval: 4h
      routes:
        - matchers: [alertname = "Watchdog"]
          receiver: "null"
    receivers:
      - name: "null"
      - name: ntfy
        webhook_configs:
          - url: "http://ntfy.ntfy.svc/alertes?tpl=yes&t={{.status}}%20{{.commonLabels.alertname}}&m={{range%20.alerts}}{{.annotations.summary}}%0A{{end}}"
            send_resolved: true
```

> 💡 ntfy sait mettre en forme le JSON reçu grâce à ses **modèles** (`tpl=yes`, puis `t=` pour le titre et `m=` pour le message, encodés dans l'URL). Vérifie la syntaxe dans la doc de ntfy (*Message templating*).

✅ Provoque une alerte (étape « On casse » n° 2) : une notification arrive sur ton téléphone, puis une seconde « resolved » quand c'est réparé.

### Étape 8 — Surveiller ce qui est hors du cluster

- **Proxmox** : `prometheus-pve-exporter` (un conteneur sur la devbox ou dans le cluster, avec un jeton Proxmox **en lecture seule**, rôle `PVEAuditor`) → état des nœuds, VM, stockages, sauvegardes.
- **Les VM** : node-exporter installé par un rôle Ansible sur `socle-1`, `stockage-1`… et déclaré dans Prometheus (`additionalScrapeConfigs` ou `ScrapeConfig`).
- **Garage, AdGuard, step-ca, Vault** : chacun expose des métriques (ou via le blackbox exporter).

### Étape 9 — Qui surveille la surveillance ?

Si tout le cluster tombe, Prometheus et Alertmanager tombent avec lui : **aucune** alerte ne partira. Le chart crée une alerte **Watchdog** qui sonne **en permanence** : il faut qu'un système **extérieur** au lab s'inquiète quand elle **cesse** d'arriver (*dead man's switch*). Options gratuites : un petit service sur une autre machine (la 3ᵉ machine du QDevice, par exemple, avec un script qui alerte si aucun signal n'est reçu depuis 10 minutes), ou l'offre gratuite d'un service comme healthchecks.io (logiciel libre, auto-hébergeable aussi). Rédige l'ADR.

### Étape 10 — L'ADR « open source ou Datadog »

`docs/adr/0011-observabilite-open-source-ou-datadog.md` : compare la stack que tu viens de construire et ce que tu vois de Datadog au travail : fonctionnalités, effort d'exploitation, coût (estimation à l'échelle de l'entreprise), dépendance au fournisseur, rôle d'OpenTelemetry pour rester libre de changer.

---

## 💥 On casse

<details>
<summary>1. L'explosion de cardinalité</summary>

- Ajoute un label `code_lien` à la métrique `liens_requetes_total` dans l'API, redéploie, lance k6.
- Dans Prometheus : `count({__name__=~"liens_.*"})` explose ; la mémoire de Prometheus grimpe (tableau de bord *Prometheus / Overview*).
- Retire le label. Leçon : les identifiants vont dans les **logs** et les **traces**, pas dans les labels de métriques.

</details>

<details>
<summary>2. Une latence inexpliquée : de l'alerte à la cause</summary>

- Ajoute une pause aléatoire dans le worker, ou ralentis Postgres (`kubectl exec` puis `SELECT pg_sleep(…)` dans une transaction qui verrouille la table `liens`).
- Pars **uniquement** de l'alerte reçue sur ton téléphone : tableau de bord → exemplar → trace → logs. Chronomètre : objectif **< 5 min**.

</details>

<details>
<summary>3. Alertmanager tombe</summary>

- `kubectl -n observabilite scale statefulset alertmanager-kps-kube-prometheus-st-alertmanager --replicas=0`
- Plus aucune alerte… t'en rends-tu compte ? C'est le rôle du Watchdog et du système extérieur.

</details>

<details>
<summary>4. Le disque de Prometheus se remplit</summary>

- Réduis le volume à 1 Gi sur un Prometheus de test et augmente la rétention.
- Prometheus finit par planter ou par supprimer de vieilles données. Une alerte `PrometheusDiskFull`… n'existe pas par défaut : ajoute-la (sur `kubelet_volume_stats_available_bytes`).

</details>

---

## ❓ Questions de compréhension

1. Quelle différence entre `rate()` et une simple valeur de compteur ?
2. Pourquoi la latence moyenne est-elle trompeuse ? Que montre un p95 ?
3. Pourquoi Loki n'indexe-t-il que les labels ?
4. Qu'est-ce qui relie une métrique, une trace et un log ?
5. Pourquoi alerter sur « 2 % d'erreurs » plutôt que sur « CPU > 80 % » ?
6. Si tout le lab tombe, comment le sais-tu ?

<details>
<summary>Réponses</summary>

1. Un compteur ne fait qu'augmenter depuis le démarrage : sa valeur brute n'a pas de sens. `rate()` calcule la **vitesse** d'augmentation par seconde sur une fenêtre, et gère les remises à zéro (redémarrages).
2. Une moyenne cache les cas lents : 99 requêtes à 10 ms et une à 10 s donnent une moyenne de 110 ms, qui ne correspond à aucune expérience réelle. Le p95 dit : « 95 % des requêtes sont plus rapides que cette valeur ».
3. Pour être **économique** : l'index reste petit, le contenu est compressé dans le stockage objet. La recherche dans le texte est plus lente qu'avec un index plein texte, mais largement suffisante une fois filtrée par labels.
4. Le **trace_id** : présent dans la trace, écrit dans les logs, et attaché à certaines mesures (exemplars).
5. Le taux d'erreur décrit ce que **subit l'utilisateur** ; un CPU à 80 % est souvent sans impact et génère des alertes inutiles (fatigue d'alerte).
6. Grâce à un **dead man's switch** : une alerte permanente (Watchdog) reçue par un système **extérieur**, qui alerte quand elle **cesse** d'arriver.

</details>

## 📝 Journal

Ton parcours alerte → tableau de bord → trace → logs (et son temps), tes 4 ou 5 requêtes PromQL/LogQL préférées, ton ADR face à Datadog.

## 📚 Doc officielle

- Prometheus : https://prometheus.io/docs/ (PromQL : *Querying basics*)
- kube-prometheus-stack : https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack
- Loki : https://grafana.com/docs/loki/latest/ · Alloy : https://grafana.com/docs/alloy/latest/ · Tempo : https://grafana.com/docs/tempo/latest/
- OpenTelemetry : https://opentelemetry.io/docs/ (Python : *zero-code instrumentation* ; Go : *getting started*)
- Alertmanager : https://prometheus.io/docs/alerting/latest/alertmanager/
- ntfy : https://docs.ntfy.sh
- *Site Reliability Engineering* (Google, gratuit), chapitre *Monitoring Distributed Systems* : https://sre.google/sre-book/monitoring-distributed-systems/
