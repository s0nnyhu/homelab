# 21 — Données opérées et sauvegardes

> **Machines** : cluster k8s, stockage-1 (Garage) · **Durée** : 15–20 h · **Prérequis** : 16, 17, 20 · **Piste** : 🏢 miroir (MongoDB, Redis, RabbitMQ, Elasticsearch) + 🅱 marché (PostgreSQL, Kafka)

## 🎯 Objectif

Les applis sans état, c'est facile : on les tue, elles reviennent. **Les données, c'est le vrai difficile** : une erreur et c'est perdu. Ce chapitre remplace les bases « simples » du chapitre 17 par des déploiements **hautement disponibles**, gérés par des **opérateurs**, avec des **sauvegardes testées** et des objectifs chiffrés de perte et de durée de coupure.

---

## 🧠 Les notions

### RPO et RTO

Deux chiffres que tout SRE doit pouvoir donner pour chaque donnée :

```
          dernière sauvegarde        incident           service rétabli
 ────────────────●──────────────────────✖─────────────────────●──────────▶ temps
                 ◀────── RPO ──────────▶◀──────── RTO ────────▶
          données perdues au pire       durée de la coupure
```

- **RPO** (*Recovery Point Objective*) : combien de données peut-on **perdre** au maximum ?
- **RTO** (*Recovery Time Objective*) : combien de temps peut-on rester **coupé** ?

Objectifs du lab pour PostgreSQL : **RPO ≤ 5 min**, **RTO < 15 min**.

### Les opérateurs

Un **opérateur** est un contrôleur Kubernetes qui **encode le savoir d'un administrateur** de base de données : on décrit « je veux un PostgreSQL à 3 instances avec sauvegarde continue », et l'opérateur crée les pods, configure la réplication, gère la bascule en cas de panne, lance les sauvegardes. C'est la boucle de réconciliation (chapitre 07) appliquée à une base.

```
 Cluster (objet personnalisé)  « 3 instances, sauvegarde vers S3 »
        │ l'opérateur réconcilie
        ▼
 primaire ──réplication──▶ réplique 1
     │      ──réplication──▶ réplique 2
     └── journaux (WAL) envoyés en continu vers S3 (Garage)
 si le primaire tombe : l'opérateur promeut une réplique (failover)
```

### Réplication, failover, split-brain

- **Réplication** : le primaire envoie ses modifications aux répliques (en continu).
- **Failover** : si le primaire tombe, une réplique est **promue** primaire, et les clients sont redirigés.
- **Split-brain** (encore lui) : si l'ancien primaire revient en se croyant toujours primaire, deux nœuds acceptent des écritures. Les opérateurs l'évitent (*fencing* : isoler l'ancien primaire).

### Sauvegarde logique, physique, PITR

| Type | Principe | Restaurer… |
|---|---|---|
| **Logique** (`pg_dump`, `mongodump`) | exporter les données sous forme de requêtes / documents | lent sur de gros volumes, mais portable |
| **Physique** | copier les fichiers de la base + les **journaux de transactions** (WAL) | rapide |
| **PITR** (*Point-In-Time Recovery*) | sauvegarde physique de base + **tous** les WAL depuis | **à n'importe quelle seconde** (« juste avant le `DELETE` malheureux ») |

### La règle 3-2-1

**3** copies des données, sur **2** supports différents, dont **1** hors site. Et le plus important : **une sauvegarde non testée n'existe pas.**

> 🏢 **Dans l'entreprise** : MongoDB, Redis, Elasticsearch et RabbitMQ sont opérés sur Kubernetes, avec des pipelines de restauration de sauvegardes et de migration. Tu vas pratiquer chacune de ces briques.

---

## 🛠️ Pas à pas

### Étape 1 — PostgreSQL avec CloudNativePG

```bash
helm repo add cnpg https://cloudnative-pg.github.io/charts && helm repo update
helm install cnpg cnpg/cloudnative-pg -n cnpg-system --create-namespace
```

Un bucket Garage pour les sauvegardes Postgres, et une clé dédiée :

```bash
# Sur stockage-1
garage bucket create pg-sauvegardes
garage key create cnpg
garage bucket allow --read --write pg-sauvegardes --key cnpg
```

Range la clé dans Vault (`kv/plateforme/cnpg`) et crée un `ExternalSecret` `cnpg-s3` (clés `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY`) dans `liens-dev`.

Le cluster PostgreSQL :

```yaml
# deploiements/liens-dev/postgres.yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: liens-pg
  namespace: liens-dev
spec:
  instances: 3                      # 1 primaire + 2 répliques
  imageName: ghcr.io/cloudnative-pg/postgresql:17
  storage:
    storageClass: longhorn
    size: 5Gi
  bootstrap:
    initdb:
      database: liens
      owner: liens
  affinity:
    enablePodAntiAffinity: true      # une instance par nœud
    topologyKey: kubernetes.io/hostname
  backup:
    retentionPolicy: "7d"
    barmanObjectStore:
      destinationPath: s3://pg-sauvegardes/liens-dev
      endpointURL: https://s3.lab.home.arpa
      endpointCA: { name: lab-ca, key: root_ca.crt }     # ConfigMap/Secret contenant la racine du lab
      s3Credentials:
        accessKeyId:     { name: cnpg-s3, key: ACCESS_KEY_ID }
        secretAccessKey: { name: cnpg-s3, key: ACCESS_SECRET_KEY }
      wal:
        compression: gzip
---
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata:
  name: liens-pg-quotidien
  namespace: liens-dev
spec:
  schedule: "0 0 2 * * *"            # tous les jours à 2 h (format à 6 champs : secondes en premier)
  cluster: { name: liens-pg }
```

> 💡 Les versions récentes de CloudNativePG déplacent la sauvegarde vers un **plugin** (*Barman Cloud Plugin*) avec un objet `ObjectStore` séparé. Le principe est identique ; suis la doc de ta version.

```bash
kubectl apply -f ~/homelab/deploiements/liens-dev/postgres.yaml
kubectl -n liens-dev get cluster liens-pg -w
kubectl -n liens-dev get pods -l cnpg.io/cluster=liens-pg -L role
```

✅ Trois pods, l'un avec le rôle `primary`, deux `replica`. CNPG crée trois Services : `liens-pg-rw` (écriture, toujours le primaire), `liens-pg-ro` (lecture, les répliques), `liens-pg-r` (toutes). Il crée aussi un Secret `liens-pg-app` avec l'URL de connexion.

Fais pointer l'API et le worker vers `liens-pg-rw` (la valeur `database-url` de l'ExternalSecret, ou directement la clé `uri` du Secret `liens-pg-app`), et supprime l'ancien StatefulSet `postgres`.

> 💡 Le plugin `kubectl cnpg` (`kubectl krew install cnpg`) donne `kubectl cnpg status liens-pg` : état de la réplication, retard des répliques, dernière sauvegarde.

### Étape 2 — MongoDB

L'opérateur officiel (*MongoDB Controllers for Kubernetes*, édition communautaire) :

```bash
helm repo add mongodb https://mongodb.github.io/helm-charts && helm repo update
helm install mongodb-operator mongodb/mongodb-kubernetes -n mongodb --create-namespace \
  --set operator.watchNamespace='*'
```

```yaml
# deploiements/liens-dev/mongo.yaml
apiVersion: mongodbcommunity.mongodb.com/v1
kind: MongoDBCommunity
metadata:
  name: liens-mongo
  namespace: liens-dev
spec:
  members: 3                        # un replica set de 3
  type: ReplicaSet
  version: "8.0.4"
  security:
    authentication:
      modes: ["SCRAM"]
  users:
    - name: liens
      db: admin
      passwordSecretRef: { name: liens-mongo-password }   # créé par un ExternalSecret depuis Vault
      roles:
        - { name: readWrite, db: liens }
      scramCredentialsSecretName: liens-mongo-scram
  statefulSet:
    spec:
      volumeClaimTemplates:
        - metadata: { name: data-volume }
          spec:
            storageClassName: longhorn
            resources: { requests: { storage: 5Gi } }
```

> 💡 Les noms de chart et d'objets de l'opérateur MongoDB ont changé récemment ; vérifie la doc de la version installée. La **sauvegarde** Mongo se fait ici par un `CronJob` qui lance `mongodump --archive --gzip` et envoie l'archive dans un bucket Garage (`aws s3 cp` ou `rclone`) : écris-le, c'est un bon exercice.

### Étape 3 — RabbitMQ

```bash
kubectl apply -f https://github.com/rabbitmq/cluster-operator/releases/latest/download/cluster-operator.yml
```

```yaml
# deploiements/liens-dev/rabbitmq.yaml
apiVersion: rabbitmq.com/v1beta1
kind: RabbitmqCluster
metadata:
  name: liens-rmq
  namespace: liens-dev
spec:
  replicas: 3
  persistence:
    storageClassName: longhorn
    storage: 2Gi
  rabbitmq:
    additionalConfig: |
      default_queue_type = quorum
```

Les **files quorum** sont répliquées sur les 3 nœuds avec un consensus Raft : un message confirmé survit à la perte d'un nœud. L'opérateur crée un Secret `liens-rmq-default-user` avec les identifiants.

Ajoute une **file de lettres mortes** (*dead letter queue*) : les messages que le worker rejette (illisibles) y sont déplacés au lieu d'être perdus. Déclare-la côté appli, ou avec l'opérateur *Messaging Topology* (objets `Queue`, `Policy`).

### Étape 4 — Redis

Pour « liens », Redis n'est qu'un **cache** : s'il disparaît, l'appli continue (chapitre 14). Une instance unique **suffit** — c'est un choix d'architecture à justifier, pas un oubli :

> ADR : « Redis est un cache non critique ; sa perte dégrade la latence mais pas le service. Pas de réplication, pas de sauvegarde. » Si un jour Redis stocke des **sessions** ou des **données**, on passera à un mode répliqué (Sentinel, ou l'opérateur de **Valkey**, le fork libre de Redis).

### Étape 5 — Elasticsearch (ECK)

> 🏢 L'entreprise synchronise MongoDB vers Elasticsearch pour la recherche. On reproduit le principe : une recherche plein texte sur les URL des liens.

```bash
helm repo add elastic https://helm.elastic.co && helm repo update
helm install elastic-operator elastic/eck-operator -n elastic-system --create-namespace
```

```yaml
apiVersion: elasticsearch.k8s.elastic.co/v1
kind: Elasticsearch
metadata:
  name: liens-es
  namespace: liens-dev
spec:
  version: 8.16.1
  nodeSets:
    - name: default
      count: 1                       # 1 nœud dans le lab (3 en vrai)
      config:
        node.store.allow_mmap: false
      podTemplate:
        spec:
          containers:
            - name: elasticsearch
              resources:
                requests: { memory: 2Gi, cpu: 500m }
                limits: { memory: 2Gi }
      volumeClaimTemplates:
        - metadata: { name: elasticsearch-data }
          spec:
            storageClassName: longhorn
            resources: { requests: { storage: 10Gi } }
```

Exercice : faire indexer chaque nouveau lien par le worker (ou par un petit service de synchronisation qui lit les événements Mongo) et ajouter un endpoint `GET /api/recherche?q=` à l'API. Configure les **snapshots** Elasticsearch vers un bucket Garage (dépôt de type `s3`).

### Étape 6 — KEDA : adapter le nombre de workers à la file

Le HPA (chapitre 16) se base sur le CPU ; mais le bon signal pour le worker, c'est **la longueur de la file**. **KEDA** fait de l'autoscaling sur des événements (files, métriques, cron…), jusqu'à **zéro** pod quand il n'y a rien à faire.

```bash
helm repo add kedacore https://kedacore.github.io/charts && helm repo update
helm install keda kedacore/keda -n keda --create-namespace
```

```yaml
# deploiements/liens-dev/keda-worker.yaml
apiVersion: keda.sh/v1alpha1
kind: TriggerAuthentication
metadata: { name: rabbitmq, namespace: liens-dev }
spec:
  secretTargetRef:
    - { parameter: host, name: liens-urls, key: rabbitmq-url }
---
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: { name: liens-worker, namespace: liens-dev }
spec:
  scaleTargetRef: { name: liens-worker }
  minReplicaCount: 1
  maxReplicaCount: 10
  triggers:
    - type: rabbitmq
      metadata:
        queueName: clics
        mode: QueueLength
        value: "100"            # un worker par tranche de 100 messages en attente
      authenticationRef: { name: rabbitmq }
```

✅ Arrête le worker, lance k6 (chapitre 14) : la file grossit ; redémarre le worker : KEDA monte jusqu'à 10 réplicas, la file se vide, puis il redescend.

### Étape 7 — Kafka (aperçu avec Strimzi)

**Kafka** n'est pas une file : c'est un **journal distribué** d'événements. Les messages ne sont pas supprimés quand ils sont lus ; plusieurs consommateurs lisent le même flux à leur rythme, et on peut **rejouer** l'historique.

| | RabbitMQ | Kafka |
|---|---|---|
| Modèle | file : un message est consommé puis supprimé | journal : les messages restent (rétention), chacun lit à son rythme |
| Usage typique | tâches à traiter, commandes | flux d'événements, analytics, intégration entre systèmes |
| Rejouer l'historique | non | oui |

```bash
kubectl create namespace kafka
kubectl apply -f 'https://strimzi.io/install/latest?namespace=kafka' -n kafka
kubectl apply -f https://strimzi.io/examples/latest/kafka/kafka-single-node.yaml -n kafka
kubectl -n kafka wait kafka/my-cluster --for=condition=Ready --timeout=300s
```

Produis et consomme quelques messages avec les conteneurs d'exemple de la doc Strimzi (*Quick Start*). Puis détruis le namespace : Kafka est gourmand, on ne le garde pas.

### Étape 8 — Velero : sauvegarder les objets Kubernetes

GitOps restaure la **configuration** ; Velero sauvegarde **objets et volumes** d'un namespace, et peut le restaurer ailleurs.

```bash
# Sur stockage-1 : un bucket et une clé
garage bucket create velero && garage key create velero && garage bucket allow --read --write velero --key velero
```

```bash
# Sur la devbox
cat > /tmp/velero-credentials <<'EOF'
[default]
aws_access_key_id=GK...
aws_secret_access_key=...
EOF
helm repo add vmware-tanzu https://vmware-tanzu.github.io/helm-charts && helm repo update
kubectl create namespace velero
kubectl -n velero create secret generic cloud-credentials --from-file=cloud=/tmp/velero-credentials && rm /tmp/velero-credentials
helm install velero vmware-tanzu/velero -n velero \
  --set configuration.backupStorageLocation[0].name=garage \
  --set configuration.backupStorageLocation[0].provider=aws \
  --set configuration.backupStorageLocation[0].bucket=velero \
  --set configuration.backupStorageLocation[0].config.region=garage \
  --set configuration.backupStorageLocation[0].config.s3ForcePathStyle=true \
  --set configuration.backupStorageLocation[0].config.s3Url=https://s3.lab.home.arpa \
  --set credentials.existingSecret=cloud-credentials \
  --set deployNodeAgent=true \
  --set initContainers[0].name=velero-plugin-for-aws \
  --set initContainers[0].image=velero/velero-plugin-for-aws:v1.11.0 \
  --set initContainers[0].volumeMounts[0].mountPath=/target \
  --set initContainers[0].volumeMounts[0].name=plugins
```

Installe la CLI `velero`, puis :

```bash
velero backup create liens-dev-test --include-namespaces liens-dev --default-volumes-to-fs-backup
velero backup describe liens-dev-test --details
velero schedule create liens-quotidien --schedule="0 3 * * *" --include-namespaces liens-dev,liens-prod --ttl 168h
```

> 💡 `--default-volumes-to-fs-backup` : le *node agent* copie le **contenu** des volumes (avec Kopia) vers le bucket. Pour les bases de données, on préfère **leur propre** sauvegarde (CNPG, mongodump), cohérente au niveau transactionnel ; Velero couvre le reste.

### Étape 9 — Les sauvegardes Proxmox et la copie hors site

Rappel du chapitre 08 : les sauvegardes vzdump des VM sont sur pve2. Pour respecter **3-2-1** sans payer :
- une **copie hors site** : un disque USB branché sur pve2 de temps en temps (ou chez un proche) — un `rsync` ou un `rclone` planifié des dossiers de sauvegarde et du bucket Garage ;
- et/ou **Proxmox Backup Server** (gratuit) sur une 3ᵉ machine : sauvegardes **dédupliquées** et incrémentales, très efficaces.

Écris `docs/adr/0010-strategie-de-sauvegarde.md` : pour chaque donnée (Postgres, Mongo, RabbitMQ, Elasticsearch, Vault, Garage, VM), le RPO, le RTO, la méthode, l'emplacement des copies.

### Étape 10 — Le test de restauration automatique

Une sauvegarde non testée n'existe pas. Un `CronJob` mensuel qui :
1. crée un cluster CNPG **temporaire** dans un namespace `test-restauration`, en restaurant depuis la sauvegarde (`bootstrap.recovery`) ;
2. vérifie qu'une requête simple fonctionne (`SELECT count(*) FROM liens`) et que le résultat est plausible ;
3. supprime le cluster temporaire ;
4. échoue bruyamment (alerte, chapitre 22) si une étape rate.

```yaml
# extrait : un cluster restauré depuis la sauvegarde
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: { name: restauration-test, namespace: test-restauration }
spec:
  instances: 1
  storage: { storageClass: longhorn, size: 5Gi }
  bootstrap:
    recovery:
      source: liens-pg
  externalClusters:
    - name: liens-pg
      barmanObjectStore:
        destinationPath: s3://pg-sauvegardes/liens-dev
        endpointURL: https://s3.lab.home.arpa
        endpointCA: { name: lab-ca, key: root_ca.crt }
        s3Credentials:
          accessKeyId:     { name: cnpg-s3, key: ACCESS_KEY_ID }
          secretAccessKey: { name: cnpg-s3, key: ACCESS_SECRET_KEY }
```

---

## 💥 On casse

<details>
<summary>1. Le primaire PostgreSQL tombe pendant le trafic</summary>

- Lance k6, puis `kubectl -n liens-dev delete pod <le-pod-primary>`.
- CNPG promeut une réplique en quelques secondes ; le Service `liens-pg-rw` pointe vers le nouveau primaire. Mesure le nombre de requêtes en erreur dans le résumé k6 et la durée de la bascule (`kubectl cnpg status liens-pg`).

</details>

<details>
<summary>2. Le DELETE malheureux → PITR</summary>

```bash
kubectl -n liens-dev exec -it liens-pg-1 -- psql -U postgres -d liens -c "SELECT now(), count(*) FROM liens;"
# note l'heure exacte, attends une minute, puis :
kubectl -n liens-dev exec -it liens-pg-1 -- psql -U postgres -d liens -c "DELETE FROM liens;"
```

- Restaure dans un **nouveau** cluster avec `bootstrap.recovery` et `recoveryTarget: { targetTime: "<l'heure notée>" }`.
- Vérifie le nombre de liens, puis bascule l'appli sur le cluster restauré. Chronomètre : c'est ton **RTO réel**.

</details>

<details>
<summary>3. La file RabbitMQ saturée</summary>

- Arrête le worker (`kubectl scale … --replicas=0`, et suspends le ScaledObject KEDA), lance k6 pendant 5 minutes.
- Observe la file dans l'interface RabbitMQ. Réactive : KEDA monte les workers, la file se vide. Combien de temps pour résorber ?

</details>

<details>
<summary>4. Un namespace entier supprimé → Velero</summary>

- `kubectl delete namespace liens-dev` (avec Argo CD en pause pour ce test, sinon il recrée les objets vides).
- `velero restore create --from-backup liens-dev-test` : objets **et** volumes reviennent.

</details>

<details>
<summary>5. Une sauvegarde corrompue</summary>

- Supprime quelques fichiers WAL dans le bucket `pg-sauvegardes`.
- Ton test de restauration mensuel doit **échouer** et alerter. S'il passe, il ne teste pas assez.

</details>

---

## ❓ Questions de compréhension

1. Définis RPO et RTO avec un exemple.
2. Que fait un opérateur que ne fait pas un simple StatefulSet ?
3. Pourquoi le PITR permet-il de revenir « juste avant » une erreur ?
4. Redis sans réplication ni sauvegarde : faute ou choix ? Dans quel cas ce serait une faute ?
5. Différence fondamentale entre RabbitMQ et Kafka ?
6. Pourquoi les sauvegardes des bases ne passent-elles pas uniquement par Velero ?

<details>
<summary>Réponses</summary>

1. RPO : perte de données maximale acceptable (sauvegarde toutes les heures → jusqu'à 1 h de données perdues). RTO : durée de coupure maximale acceptable (15 min pour restaurer et rebasculer).
2. Il encode le savoir d'exploitation : configuration de la réplication, détection de panne et bascule, sauvegardes, mises à jour sans coupure, gestion des utilisateurs. Un StatefulSet ne fait que lancer des pods avec une identité et un volume stables.
3. Parce qu'on dispose d'une sauvegarde de base **et de tous les journaux de transactions** depuis : on rejoue les transactions jusqu'à l'instant choisi, et on s'arrête avant l'erreur.
4. Un choix, s'il n'est qu'un cache (sa perte dégrade la latence, pas le service). Une faute s'il stocke des données qu'on ne sait pas reconstruire (sessions, paniers, files).
5. RabbitMQ est une file : un message consommé est supprimé. Kafka est un journal : les messages restent pendant la rétention, plusieurs consommateurs les lisent indépendamment et peuvent rejouer.
6. Une copie de fichiers d'une base en cours d'écriture peut être **incohérente** ; les outils natifs (CNPG, mongodump) produisent des sauvegardes cohérentes au niveau transactionnel, et permettent le PITR.

</details>

## 📝 Journal

Ton tableau RPO/RTO par donnée, ton temps réel de PITR, ce que KEDA change pour le worker.

## 📚 Doc officielle

- CloudNativePG : https://cloudnative-pg.io/documentation/current/ (sauvegarde, recovery, failover)
- MongoDB sur Kubernetes : https://www.mongodb.com/docs/kubernetes/
- RabbitMQ Cluster Operator : https://www.rabbitmq.com/kubernetes/operator/operator-overview · files quorum : https://www.rabbitmq.com/docs/quorum-queues
- ECK : https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s
- KEDA — RabbitMQ : https://keda.sh/docs/latest/scalers/rabbitmq-queue/
- Strimzi : https://strimzi.io/quickstarts/
- Velero : https://velero.io/docs/
- Proxmox Backup Server : https://pbs.proxmox.com/docs/
