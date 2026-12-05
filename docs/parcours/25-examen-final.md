# 25 — L'examen final : tout reconstruire

> **Machines** : tout le lab · **Durée** : 15–20 h · **Prérequis** : tous les chapitres précédents · **Piste** : validation technique

## 🎯 Objectif

Prouver, chiffres à l'appui, que **tout** le lab est maîtrisé et décrit par le code :

> **« À partir de deux Proxmox vierges, une seule commande reconstruit tout le lab — infrastructure, Kubernetes, plateforme, applis, données — en moins d'une heure, sans intervention manuelle non documentée. »**

C'est le test ultime d'une infrastructure bien faite, et ce que les équipes appellent un **exercice de reprise après sinistre** (*disaster recovery*).

---

## 🧠 Les notions

### Ce que « reconstruire » veut dire

```
 Proxmox vierge (pve1, pve2) + le dépôt Git + les secrets d'amorçage (SOPS) + les sauvegardes (hors site)
      │  make bootstrap
      ▼
 1. Packer          → templates Ubuntu sur les deux nœuds
 2. Terragrunt      → VM socle, stockage, cluster k8s
 3. Ansible         → configuration de base, services socle, k3s
 4. Amorçage k8s    → Cilium, Argo CD
 5. Argo CD         → toute la plateforme (cert-manager, Longhorn, Vault, ESO, observabilité…) et les applis
 6. Restauration    → Vault (descellement), PostgreSQL (CNPG depuis S3), Mongo, Velero…
 7. Vérifications   → check-lab, tests de bout en bout, SLO au vert
```

### Ce qui ne peut pas être dans Git

Trois choses doivent exister **en dehors** du lab pour le reconstruire :
1. **les secrets d'amorçage** : la clé age (SOPS), les clés de descellement de Vault, le jeton Proxmox — dans ton gestionnaire de mots de passe ;
2. **les sauvegardes** : une copie **hors site** (disque USB, chapitre 21) ;
3. **la copie du dépôt Git** : GitHub (et le miroir Forgejo, qui disparaît avec le lab).

Tout le reste doit pouvoir être **recréé**.

---

## 🛠️ Pas à pas

### Étape 1 — Écrire `make bootstrap`

Assemble les morceaux des chapitres précédents dans un script **idempotent** (`scripts/bootstrap.sh`), appelé par le Makefile, qui :
- vérifie les prérequis (outils installés, variables d'environnement, clé age présente, Proxmox joignable) et s'arrête avec un message clair sinon ;
- déchiffre les secrets d'amorçage avec SOPS ;
- enchaîne les étapes 1 à 7 ci-dessus, en affichant l'heure de début et de fin de chacune ;
- **s'arrête au premier échec**, en disant quelle étape a échoué et comment reprendre.

```makefile
bootstrap: ## Reconstruit tout le lab depuis des Proxmox vierges
	./scripts/bootstrap.sh

verifier: ## Vérifie que tout le lab fonctionne (tests de bout en bout)
	./scripts/verifier.sh
```

Le script `verifier.sh` regroupe : `check-lab.sh` (chapitre 03), `kubectl get nodes` (tous `Ready`), `argocd app list` (toutes `Synced/Healthy`), un parcours utilisateur réel sur « liens » (créer un lien, suivre la redirection, vérifier que le compteur augmente), les sondes du blackbox exporter, et l'état des SLO.

### Étape 2 — Le grand ménage (répétition)

Commence par une **répétition partielle** : détruis seulement le cluster Kubernetes (`terragrunt destroy` de l'unité `k8s`) et reconstruis-le. Note **chaque** intervention manuelle : chacune est un bug à corriger dans le code.

### Étape 3 — L'exercice complet

1. Vérifie que les sauvegardes sont **à jour et hors site** (et que tu sais les lire depuis une autre machine).
2. Réinstalle Proxmox sur pve1 et pve2 (ou, version plus douce : supprime toutes les VM et tous les stockages, sauf Proxmox lui-même).
3. Reforme le cluster Proxmox (chapitre 08 : la seule partie manuelle admise, avec l'installation de Proxmox).
4. Lance le chronomètre, puis `make bootstrap`.
5. Lance `make verifier`.

✅ **Réussite** : tout revient en **moins de 60 minutes**, avec zéro intervention manuelle non documentée, **trois fois de suite**.

### Étape 4 — Le compte rendu

Rédige `docs/exercice-reprise.md`, comme un post-mortem :
- la durée totale et par étape ;
- chaque intervention manuelle, et l'action qui l'a supprimée ;
- le RPO réel (quelles données ont été perdues entre la dernière sauvegarde et la destruction) ;
- ce qui serait différent en cas de **vraie** catastrophe (les deux machines détruites : il faudrait d'abord racheter le matériel !).

Planifie cet exercice **une fois par trimestre** : une procédure de reprise qui n'est pas exercée ne fonctionne pas le jour où on en a besoin.

### Étape 5 — La revue technique externe

Demande à 2 ou 3 personnes compétentes (des collègues de l'équipe DevOps, une communauté technique) de relire le dépôt `homelab` : architecture, sécurité, lisibilité. Traite leurs retours en PR. C'est le meilleur moyen de découvrir tes angles morts.

### Étape 6 — Expliquer pour vérifier qu'on a compris

Pour chaque grande partie du parcours, écris un **article technique** dans `docs/articles/` (ou un blog gratuit sur GitHub Pages) : le problème, la solution, les pièges rencontrés. Si tu ne peux pas l'expliquer simplement, c'est qu'un point reste flou : on le reprend ensemble.

Et si l'occasion se présente, **présente ton lab à l'équipe DevOps** de l'entreprise : ce que tu as reproduit de leur stack, les comparaisons (Tekton face à GitHub Actions, push face à pull, Datadog face à l'open source), et ce que tu en as appris. C'est aussi le meilleur moyen d'avoir leurs retours.

### Étape 7 — Une contribution open source

Tu as utilisé des dizaines de projets libres. Contribue à l'un d'eux : une correction dans une documentation (souvent le plus utile), un exemple, une petite correction de bug (le provider Terraform `bpg/proxmox`, un chart Helm, Garage, un rôle Ansible…). Lis leur `CONTRIBUTING.md`, commence petit.

---

## ❓ Questions de bilan (à te poser à toi-même)

1. Que ferais-tu différemment si tu recommençais le lab de zéro ?
2. Qu'est-ce qui, dans ton lab, ne passerait **pas** à l'échelle d'une vraie entreprise (100 développeurs, 3 régions), et pourquoi ?
3. Quels sont les trois **points uniques de défaillance** restants, et comment les supprimer ?
4. Quelles trois améliorations concrètes proposerais-tu à l'équipe DevOps de l'entreprise, et à quel coût ?

## 📝 Journal

Le compte rendu de l'exercice, tes réponses aux questions de bilan.

## 📚 Doc officielle

- Google SRE Workbook — *Disaster recovery testing* (via le chapitre *Managing Incidents* et les ressources DiRT) : https://sre.google/workbook/
- Argo CD — *Cluster Bootstrapping* : https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/
- Open Source Guides — *How to Contribute* : https://opensource.guide/how-to-contribute/
