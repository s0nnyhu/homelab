# 23 — SRE : fiabilité, incidents, livraison progressive

> **Machines** : tout le lab · **Durée** : 20–25 h, puis en continu · **Prérequis** : 19, 21, 22 · **Piste** : 🅱 marché — le cœur du métier SRE

## 🎯 Objectif

Tout ce qui précède construit une plateforme. Ce chapitre apprend à l'**exploiter** comme un SRE :
- définir ce que « fiable » veut dire, **en chiffres** (SLI, SLO, error budget) ;
- réagir à des **pannes que tu n'as pas choisies** (le générateur d'incidents) ;
- apprendre de chaque incident (**post-mortems**) ;
- **livrer sans casser** (canary avec retour arrière automatique) ;
- trouver les limites du système (**tests de charge**, **chaos engineering**) ;
- mesurer la performance de livraison (**métriques DORA**) ;
- utiliser l'**IA** comme assistant d'exploitation, sans lui confier les clés.

---

## 🧠 Les notions

### SLI, SLO, SLA, error budget

| Terme | Définition | Exemple pour « liens » |
|---|---|---|
| **SLI** (*indicator*) | une **mesure** de la qualité vue par l'utilisateur | proportion de redirections réussies ; proportion servies en moins de 300 ms |
| **SLO** (*objective*) | l'**objectif** fixé sur ce SLI, sur une période | 99,5 % de redirections réussies sur 30 jours glissants |
| **SLA** (*agreement*) | un **engagement contractuel** (avec pénalités) | — (pas de client payant) |
| **Error budget** | ce qu'on a le **droit** de rater : 100 % − SLO | 0,5 % des redirections sur 30 jours |

Pourquoi **pas 100 %** ? Parce que c'est impossible et infiniment coûteux, et que l'utilisateur ne voit pas la différence entre 99,99 % et 100 % (son propre Wi-Fi est moins fiable). Le budget d'erreur rend le compromis explicite :
- budget **disponible** → on peut livrer vite, expérimenter ;
- budget **épuisé** → on gèle les nouveautés et on travaille sur la fiabilité.

### Le taux de consommation (*burn rate*)

Plutôt que d'alerter sur « le SLO est violé » (trop tard), on alerte quand le budget **se consomme trop vite** :

| Burn rate | Signification | Budget de 30 jours épuisé en… | Réaction |
|---|---|---|---|
| 1 | consommation « normale » | 30 jours | aucune |
| 6 | 6× trop vite | 5 jours | ticket (alerte lente) |
| 14,4 | 14× trop vite | ~2 jours | **on réveille quelqu'un** (alerte rapide) |

On combine une fenêtre **longue** (1 h) et une **courte** (5 min) pour que l'alerte soit fiable **et** s'arrête vite une fois le problème résolu.

### La gestion d'incident

Pendant un incident, même seul, on suit un rituel :
1. **Détecter** (une alerte, idéalement pas un utilisateur).
2. **Prendre en charge** : noter l'heure, ouvrir une note de chronologie.
3. **Atténuer d'abord, comprendre ensuite** : un retour arrière qui rétablit le service vaut mieux qu'un diagnostic parfait pendant que tout est en panne.
4. **Communiquer** (dans une équipe : un canal, des mises à jour régulières).
5. **Clore**, puis rédiger le **post-mortem**.

### Le post-mortem sans blâme

On cherche **comment le système a permis l'erreur**, pas qui l'a faite. La méthode des **5 pourquoi** remonte des symptômes à la cause racine :

> Les redirections échouaient. **Pourquoi ?** L'API ne joignait plus Postgres. **Pourquoi ?** Le pool de connexions était épuisé. **Pourquoi ?** Le worker gardait des connexions ouvertes. **Pourquoi ?** Une erreur faisait sortir la boucle sans libérer la connexion. **Pourquoi ?** Aucun test ne couvrait ce cas. → Actions : corriger, ajouter le test, alerter sur l'utilisation du pool.

### La livraison progressive

| Stratégie | Principe |
|---|---|
| **Rolling update** (chapitre 07) | remplacer les pods progressivement ; tout le monde voit la nouvelle version à la fin |
| **Blue/green** | deux environnements complets ; on bascule tout le trafic d'un coup, retour instantané |
| **Canary** | envoyer **une petite part** du trafic (10 %) à la nouvelle version, **mesurer**, puis augmenter — ou annuler automatiquement |
| **Feature flags** | livrer le code éteint, l'activer pour certains utilisateurs (OpenFeature, utilisé dans l'entreprise) |

### Les métriques DORA

Quatre mesures, issues de dix ans de recherche (*Accelerate*), qui distinguent les équipes performantes :

| Métrique | Question |
|---|---|
| **Fréquence de déploiement** | combien de mises en production par jour / semaine ? |
| **Délai de mise en production** | combien de temps entre un commit et sa mise en production ? |
| **Taux d'échec des changements** | quelle part des déploiements provoque un incident ou un retour arrière ? |
| **Temps de rétablissement** | combien de temps pour rétablir le service après un incident ? |

### Le *toil*

Le travail manuel, répétitif, sans valeur durable, qui grandit avec le système (redémarrer un service à la main chaque semaine, créer des comptes à la main…). Un SRE le **mesure** et l'**élimine** par l'automatisation.

---

## 🛠️ Pas à pas

### Étape 1 — Définir les SLO de « liens »

Écris `docs/slo.md` :

| SLI | Mesure (PromQL) | SLO (30 jours) |
|---|---|---|
| Disponibilité des redirections | part des réponses `/r/{code}` qui ne sont pas des 5xx | **99,5 %** |
| Latence des redirections | part des réponses `/r/{code}` en moins de 300 ms | **95 %** |
| Fraîcheur des statistiques | part du temps où la file `clics` contient moins de 1000 messages | **99 %** |

Et la **politique d'error budget** : « si le budget de disponibilité passe sous 25 %, plus de nouvelle fonctionnalité en prod jusqu'au retour au-dessus de 50 % ; les efforts vont à la fiabilité ».

### Étape 2 — Générer les règles avec Sloth

Écrire à la main les règles multi-fenêtres est fastidieux : **Sloth** (gratuit) les génère à partir d'une description simple.

```bash
helm repo add sloth https://slok.github.io/sloth && helm repo update
helm install sloth sloth/sloth -n observabilite
```

```yaml
# k8s/plateforme/observabilite/slo/liens.yaml
apiVersion: sloth.slok.dev/v1
kind: PrometheusServiceLevel
metadata:
  name: liens
  namespace: observabilite
spec:
  service: liens
  slos:
    - name: redirections-disponibilite
      objective: 99.5
      description: "Les redirections ne renvoient pas d'erreur serveur."
      sli:
        events:
          errorQuery: sum(rate(liens_requetes_total{route="/r/{code}", code=~"5.."}[{{.window}}]))
          totalQuery: sum(rate(liens_requetes_total{route="/r/{code}"}[{{.window}}]))
      alerting:
        name: LiensDisponibiliteSLO
        pageAlert:   { labels: { severity: critical } }   # burn rate rapide : notification immédiate
        ticketAlert: { labels: { severity: warning } }    # burn rate lent
```

✅ Sloth crée une `PrometheusRule` avec les SLI à plusieurs fenêtres et les alertes de burn rate. Importe le tableau de bord Grafana officiel de Sloth : budget restant, burn rate, historique.

### Étape 3 — Le générateur d'incidents 🎲

Le lab est trop **calme** : c'est toi qui décides quand ça casse. En entreprise, non. On écrit un programme qui, **à un moment aléatoire de la semaine**, déclenche **une** panne au hasard, **sans te prévenir**.

Spécification (en Go ou en Python, dans `apps/chaos/`) :
- un `CronJob` toutes les heures ; à chaque exécution, une probabilité de **1/40** de déclencher (≈ 4 incidents par semaine) ;
- une liste de pannes possibles, chacune réversible :

| Panne | Comment (dans le code) |
|---|---|
| un worker Kubernetes s'éteint | appel à l'API Proxmox : arrêter la VM `k8s-w1` ou `k8s-w2` (jeton Proxmox dédié, limité à `VM.PowerMgmt` sur ces VM) |
| latence vers Postgres | créer un objet `NetworkChaos` (Chaos Mesh, étape 6) de 500 ms pendant 20 min |
| volume qui se remplit | lancer un pod qui écrit dans un PVC jusqu'à 95 % |
| secret révoqué | changer un mot de passe dans Vault **sans** mettre à jour la base |
| mauvaise configuration | modifier une variable d'environnement dans le dépôt de déploiement `dev` (commit signé « chaos ») |
| certificat qui expire | réduire la durée de vie d'un certificat cert-manager à 10 min et casser son renouvellement |
| file saturée | réduire le worker à 0 et suspendre KEDA |

- il **journalise** ce qu'il a fait dans un bucket Garage `chaos-journal`, que tu ne lis **qu'après** avoir résolu l'incident ;
- un **interrupteur** (`ConfigMap` `chaos-actif: "false"`) pour le suspendre pendant tes vacances.

> ⚠️ Le générateur n'agit que sur le **lab** (namespaces `liens-dev`, `liens-prod`, workers), jamais sur la zone stable (chapitre 26), Proxmox lui-même, ni les sauvegardes. Son jeton Proxmox et son ServiceAccount Kubernetes ont des droits **strictement limités** à ces cibles : c'est un exercice de moindre privilège en soi.

### Étape 4 — Répondre aux incidents et écrire les post-mortems

À chaque alerte du générateur (ou de la vraie vie) :
1. note l'heure de l'alerte ;
2. diagnostique avec la méthode du chapitre 22 (alerte → tableau de bord → trace → logs) ;
3. **atténue** (rollback, redémarrage, bascule) ;
4. répare la cause ;
5. écris le post-mortem dans `docs/postmortems/` :

```markdown
# Incident 2026-12-03 — Redirections lentes
- Sévérité : 2 (dégradation)   - Durée : 14 h 02 → 14 h 31 (29 min)
- Budget d'erreur consommé : 18 % du budget mensuel de latence

## Résumé
## Impact (qui, quoi, combien de temps, quel SLO)
## Chronologie
| Heure | Événement |
|---|---|
| 14 h 02 | début (d'après les métriques) |
| 14 h 07 | alerte LiensLatenceElevee reçue |
| … | |
## Cause racine (5 pourquoi)
## Ce qui a bien marché / mal marché
## Actions (chaque action = un ticket ou une PR)
```

Objectif : **10** post-mortems, puis **20**.

### Étape 5 — Le canary avec Argo Rollouts

**Argo Rollouts** remplace le `Deployment` par un `Rollout` qui sait faire des canary, en s'appuyant sur la Gateway API pour répartir le trafic, et sur Prometheus pour **décider** de continuer ou d'annuler.

```bash
helm install argo-rollouts argo/argo-rollouts -n argo-rollouts --create-namespace \
  --set controller.trafficRouterPlugins[0].name=argoproj-labs/gatewayAPI \
  --set controller.trafficRouterPlugins[0].location=https://github.com/argoproj-labs/rollouts-plugin-trafficrouter-gatewayapi/releases/latest/download/gatewayapi-plugin-linux-amd64
```

L'analyse : « le taux de succès de la version canary doit rester au-dessus de 99 % » :

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AnalysisTemplate
metadata: { name: taux-succes, namespace: liens-prod }
spec:
  metrics:
    - name: taux-succes
      interval: 1m
      count: 5
      successCondition: result[0] >= 0.99
      failureLimit: 1
      provider:
        prometheus:
          address: http://kps-kube-prometheus-stack-prometheus.observabilite.svc:9090
          query: |
            sum(rate(liens_requetes_total{namespace="liens-prod", pod=~"liens-api-.*-canary.*", code!~"5.."}[2m]))
            / sum(rate(liens_requetes_total{namespace="liens-prod", pod=~"liens-api-.*-canary.*"}[2m]))
```

Le `Rollout` (à ajouter au chart `commun` comme alternative au Deployment, activable par une valeur) :

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Rollout
metadata: { name: liens-api, namespace: liens-prod }
spec:
  replicas: 3
  selector: { matchLabels: { app.kubernetes.io/name: liens-api } }
  template: { … le même template de pod que le Deployment … }
  strategy:
    canary:
      canaryService: liens-api-canary
      stableService: liens-api-stable
      trafficRouting:
        plugins:
          argoproj-labs/gatewayAPI:
            httpRoute: liens-api
            namespace: liens-prod
      steps:
        - setWeight: 10
        - analysis: { templates: [{ templateName: taux-succes }] }
        - setWeight: 50
        - analysis: { templates: [{ templateName: taux-succes }] }
        - setWeight: 100
```

✅ Déploie une version **qui renvoie 500 sur 10 % des requêtes** (une variable d'environnement `TAUX_ERREUR` à ajouter à l'API) : le canary démarre à 10 %, l'analyse échoue, Argo Rollouts **annule tout seul** et revient à la version stable. Suis-le avec `kubectl argo rollouts get rollout liens-api -n liens-prod --watch` (plugin kubectl).

### Étape 6 — Chaos Mesh : le chaos planifié

Le générateur d'incidents est **imprévisible** ; **Chaos Mesh** sert aux **expériences** planifiées, avec une hypothèse.

```bash
helm repo add chaos-mesh https://charts.chaos-mesh.org && helm repo update
helm install chaos-mesh chaos-mesh/chaos-mesh -n chaos-mesh --create-namespace \
  --set chaosDaemon.runtime=containerd \
  --set chaosDaemon.socketPath=/run/k3s/containerd/containerd.sock
```

Une expérience, avec son **hypothèse écrite** avant de la lancer : « si un pod de l'API meurt toutes les 2 minutes, le SLO de disponibilité n'est pas affecté » :

```yaml
apiVersion: chaos-mesh.org/v1alpha1
kind: Schedule
metadata: { name: tuer-api, namespace: liens-prod }
spec:
  schedule: "*/2 * * * *"
  type: PodChaos
  historyLimit: 5
  concurrencyPolicy: Forbid
  podChaos:
    action: pod-kill
    mode: one
    selector:
      namespaces: [liens-prod]
      labelSelectors: { app.kubernetes.io/name: liens-api }
```

Laisse tourner une heure avec k6, regarde le tableau de bord SLO, puis conclus : hypothèse **confirmée** ou **réfutée** (et pourquoi). Trois expériences au minimum : `pod-kill` de l'API, `NetworkChaos` (latence) vers Postgres, `StressChaos` (CPU) sur un worker.

### Étape 7 — Le test de charge : trouver le point de rupture

Reprends le script k6 du chapitre 14, avec un scénario qui **augmente** la charge jusqu'à la rupture :

```javascript
export const options = {
  scenarios: {
    rupture: {
      executor: "ramping-arrival-rate",
      startRate: 50, timeUnit: "1s", preAllocatedVUs: 200, maxVUs: 1000,
      stages: [
        { target: 200, duration: "5m" },
        { target: 500, duration: "5m" },
        { target: 1000, duration: "5m" },
      ],
    },
  },
};
```

Lance-le depuis un pod dans le cluster (opérateur **k6** de Grafana, ou un simple Job). Pendant le test, observe Grafana : **quel composant cède en premier** (CPU de l'API ? connexions Postgres ? Redis ? la Gateway ?). Élargis ce goulot (réplicas, pool de connexions, cache…), relance. Note les résultats dans `docs/capacite.md` : c'est un **plan de capacité**.

### Étape 8 — Les métriques DORA du projet

Calcule-les pour « liens » sur un mois :
- **fréquence de déploiement** : nombre de commits de promotion dans `deploiements/liens-prod` ;
- **délai de mise en production** : écart entre l'heure du commit applicatif et l'heure de son déploiement en prod (les deux sont dans Git) ;
- **taux d'échec** : déploiements suivis d'un revert ou d'un incident (post-mortems) / total ;
- **temps de rétablissement** : médiane des durées de tes post-mortems.

Un petit script (Python, `apps/dora/`) qui lit l'historique Git et `docs/postmortems/`, et expose ces chiffres en métriques Prometheus → un tableau de bord Grafana.

### Étape 9 — L'IA comme assistant d'exploitation

Les offres d'emploi le mentionnent de plus en plus. Bien utilisée, l'IA accélère le diagnostic ; mal utilisée, elle exécute des commandes dangereuses ou divulgue des secrets.

1. **Diagnostic assisté** : **k8sgpt** (gratuit, CNCF sandbox) analyse les objets en erreur du cluster et explique les problèmes ; il peut fonctionner avec un modèle **local** (via Ollama sur le Geekom), sans envoyer de données à l'extérieur.
2. **Un serveur MCP en lecture seule** pour le lab : il expose à un assistant IA des outils **limités** (« lister les pods en erreur », « lire les 50 dernières lignes de logs d'un pod », « lire l'état d'une alerte »), avec un ServiceAccount en **lecture seule** et sans accès aux Secrets. Tu le construiras au chapitre 26.
3. Règles écrites dans un ADR : l'IA **propose**, l'humain **décide et exécute** ; aucune donnée sensible (Secrets, journaux contenant des données personnelles) n'est envoyée à un service externe ; tout ce qu'elle fait est journalisé.

---

## 💥 On casse

Ici, c'est le **générateur d'incidents** qui casse, en continu. Active-le, et laisse-le tourner un mois.

---

## ❓ Questions de compréhension

1. Pourquoi un SLO de 100 % est-il une mauvaise idée ?
2. Que mesure un burn rate de 14,4, et quelle réaction appelle-t-il ?
3. Pendant un incident, pourquoi atténuer avant de comprendre ?
4. Ton canary reçoit 10 % du trafic pendant 2 minutes. Est-ce suffisant pour juger ? De quoi cela dépend-il ?
5. Quelle différence entre le générateur d'incidents et une expérience Chaos Mesh ?
6. Cite deux exemples de *toil* dans ton lab, et comment les éliminer.

<details>
<summary>Réponses</summary>

1. C'est impossible à atteindre, extrêmement coûteux à approcher, invisible pour l'utilisateur au-delà d'un certain point, et ça interdit toute prise de risque (donc toute évolution).
2. Que le budget d'erreur mensuel se consomme 14,4 fois trop vite : il serait épuisé en ~2 jours. C'est une alerte **urgente** (on intervient tout de suite).
3. Parce que chaque minute de panne consomme du budget et touche des utilisateurs ; un retour arrière ou une bascule rétablit le service vite, et on comprend ensuite à tête reposée, avec toutes les données.
4. Ça dépend du **volume** : avec 5 requêtes/s, 10 % pendant 2 minutes = 60 requêtes, trop peu pour distinguer 99 % de 99,5 %. Il faut assez d'événements pour que la différence soit statistiquement significative : allonger la durée ou augmenter le trafic.
5. Le générateur est **imprévisible** et simule la réalité (on ne sait pas ce qui va casser ni quand) ; Chaos Mesh sert à des **expériences** planifiées, avec une hypothèse écrite à confirmer ou réfuter.
6. Par exemple : desceller Vault à la main après chaque redémarrage (→ auto-unseal) ; promouvoir une version en copiant un tag à la main (→ PR automatique) ; reconstruire les templates Packer à la main (→ pipeline mensuel).

</details>

## 📝 Journal

Tes SLO, ton premier post-mortem, le point de rupture trouvé par k6, et tes métriques DORA du mois.

## 📚 Doc officielle

- Google SRE — livres gratuits : https://sre.google/books/ (*SRE Book* et *SRE Workbook* : chapitres SLO, alerting on SLOs, postmortem culture)
- Sloth : https://sloth.dev
- Argo Rollouts : https://argoproj.github.io/argo-rollouts/ · plugin Gateway API : https://rollouts-plugin-trafficrouter-gatewayapi.readthedocs.io
- Chaos Mesh : https://chaos-mesh.org/docs/
- k6 : https://grafana.com/docs/k6/latest/
- DORA : https://dora.dev
- k8sgpt : https://k8sgpt.ai · OpenFeature : https://openfeature.dev
