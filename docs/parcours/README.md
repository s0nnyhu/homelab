# Parcours homelab DevOps / SRE

> Tout ce qu'on va faire, chapitre par chapitre, **en mode guidé** : chaque notion nouvelle est expliquée, chaque commande est détaillée, avec la documentation officielle.
> La vue d'ensemble (état du lab, adressage, pistes) est dans [../PLAN.md](../PLAN.md).

**Comment lire un chapitre** : 🎯 Objectif → 🧠 Les notions → 🛠️ Pas à pas (commandes commentées, ✅ vérifications) → 💥 On casse → ❓ Questions (réponses repliées) → 📝 Journal → 📚 Doc officielle.

**Règles du jeu** ([00 — La méthode](00-methode.md)) : on avance ensemble, tu tapes les commandes ; tout est gratuit ; le Mac est un poste de travail, tout tourne sur pve1 / pve2.

**Deux pistes** : 🏢 **miroir** (reproduire la stack de l'équipe DevOps de l'entreprise pour la comprendre) et 🅱 **marché** (ce qu'elle n'utilise pas mais qu'un très bon DevOps/SRE doit connaître). Les choix de la piste marché s'appuient sur une [analyse de 40 offres d'emploi](../marche/analyse-offres-2026-11.md).

---

## Partie I — Les fondations *(faisable maintenant, sur le HP seul)*

| # | Chapitre | Ce que tu y apprends | Durée | Fait |
|---|---|---|---|---|
| 00 | [La méthode](00-methode.md) | comment on avance, les livrables | 15 min | ☐ |
| 01 | [Prendre en main Proxmox](01-proxmox.md) | KVM vs LXC, pont réseau, stockages, CLI et API, powertop, premier conteneur | 2–3 h | ☐ |
| 02 | [Première VM : template cloud-init et devbox](02-devbox.md) | image cloud, cloud-init, VirtIO, agent QEMU, type de CPU, snapshot vs sauvegarde | 3–4 h | ☐ |
| 03 | [Linux pour le DevOps](03-linux.md) | processus et signaux, systemd, disques, SSH, **namespaces et cgroups**, Bash | 8–10 h | ☐ |
| 04 | [Le réseau pour le DevOps](04-reseau.md) | couches, IP et routes, TCP, DNS, HTTP/TLS, nftables, tcpdump, méthode de diagnostic | 6–8 h | ☐ |
| 05 | [Git et GitHub comme en entreprise](05-git-github.md) | dépôt `homelab`, PR, pre-commit, gitleaks, GitHub Actions, Renovate | 5–6 h | ☐ |
| 06 | [Docker et les conteneurs](06-docker.md) | images et couches, Dockerfile multi-stage, volumes, réseaux, Compose, registre, Trivy | 8–10 h | ☐ |
| 07 | [Kubernetes : les bases, avec kind](07-kubernetes-bases.md) | réconciliation, objets, Services, probes, ressources, **taints/tolerations (pool spot)**, rolling update | 12–15 h | ☐ |

## Partie II — L'infrastructure par le code *(Geekom nécessaire)*

| # | Chapitre | Ce que tu y apprends | Durée | Fait |
|---|---|---|---|---|
| 08 | [Le Geekom et le cluster Proxmox](08-cluster-proxmox.md) | quorum, migration, sauvegardes NFS, panne d'un nœud | 4–5 h | ☐ |
| 09 | [Packer](09-packer.md) | infrastructure immuable, autoinstall Ubuntu, compte d'automatisation, direnv | 6–8 h | ☐ |
| 10 | [Terraform (OpenTofu)](10-terraform.md) | plan/apply, state, modules, `for_each`, dérive, import, `moved`, tflint, Checkov | 10–12 h | ☐ |
| 11 | [Terragrunt](11-terragrunt.md) 🏢 | couches, génération, dépendances, `run --all` | 5–6 h | ☐ |
| 12 | [Ansible](12-ansible.md) | inventaire, rôles, idempotence, handlers, Vault, Molecule, `make lab-up` | 10–12 h | ☐ |
| 13 | [Les services socle](13-services-socle.md) | DNS (AdGuard), PKI (step-ca), Caddy, S3 (Garage), Forgejo, Zot, state distant | 12–15 h | ☐ |

## Partie III — Le produit et Kubernetes

| # | Chapitre | Ce que tu y apprends | Durée | Fait |
|---|---|---|---|---|
| 14 | [Le projet fil rouge « liens »](14-projet-fil-rouge.md) | 5 services (Python, Go, Node, Next.js), files de messages, Twelve-Factor, k6, CI, serveur legacy + bastion | 15–20 h | ☐ |
| 15 | [Kubernetes à la main : kubeadm](15-kubeadm.md) | PKI, pods statiques, CNI, etcd (sauvegarde/restauration), mise à niveau | 10–12 h | ☐ |
| 16 | [Le cluster Kubernetes durable](16-cluster-k8s.md) | k3s HA, kube-vip, **Cilium**, **Gateway API**, cert-manager, Longhorn, RBAC, Gatekeeper/Kyverno, **OpenShift** | 15–20 h | ☐ |
| 17 | [Helm et les environnements](17-helm.md) 🏢 | chart de bibliothèque, valeurs en couches, dépôt par environnement, hooks, Skaffold | 10–12 h | ☐ |

## Partie IV — Livrer

| # | Chapitre | Ce que tu y apprends | Durée | Fait |
|---|---|---|---|---|
| 18 | [Forgejo, Tekton et ton orchestrateur en Go](18-tekton.md) 🏢 | Tasks, Pipelines, Triggers, Kaniko, statuts de commit, **orchestrateur avec file Redis** | 20–25 h | ☐ |
| 19 | [GitHub Actions, GitLab CI, Jenkins, Argo CD](19-cicd-gitops.md) | runners ARC, GitLab CE, Jenkins (aperçu), **GitOps**, ApplicationSet, promotion, push vs pull | 15–20 h | ☐ |
| 20 | [Secrets et sécurité (DevSecOps)](20-securite.md) | **Vault + External Secrets** 🏢, SOPS, SAST/SCA/DAST, SBOM, cosign, Pod Security, NetworkPolicies | 15–20 h | ☐ |

## Partie V — Exploiter

| # | Chapitre | Ce que tu y apprends | Durée | Fait |
|---|---|---|---|---|
| 21 | [Données opérées et sauvegardes](21-donnees.md) | RPO/RTO, opérateurs, CloudNativePG (PITR), MongoDB, RabbitMQ, Elasticsearch, KEDA, Kafka, Velero | 15–20 h | ☐ |
| 22 | [Observabilité](22-observabilite.md) | Prometheus/PromQL, Loki, Tempo, OpenTelemetry, tableaux de bord en code, alertes → téléphone | 15–20 h | ☐ |
| 23 | [SRE](23-sre.md) | SLO et error budget, **générateur d'incidents**, post-mortems, canary (Argo Rollouts), chaos, k6, DORA, IA | 20–25 h | ☐ |
| 24 | [Le cloud sans payer](24-cloud.md) | traduction GCP/AWS/Azure, **Keycloak SSO**, Workload Identity, LocalStack, Azurite, FinOps | 12–15 h | ☐ |

## Partie VI — Prouver, puis profiter

| # | Chapitre | Ce que tu y apprends | Durée | Fait |
|---|---|---|---|---|
| 25 | [L'examen final](25-examen-final.md) | tout reconstruire en moins d'une heure, revue externe, contribution open source | 15–20 h | ☐ |
| 26 | [La zone stable](26-zone-stable.md) | Jellyfin (Quick Sync), n8n, **ton serveur MCP**, agents IA isolés, WireGuard | libre | ☐ |

**Total indicatif : environ 300 à 380 heures.** Pas de date cible : un chapitre est terminé quand ses vérifications passent.

---

## Dépendances entre chapitres

```
00 → 01 → 02 ─┬─ 03 → 04 ─┐
              ├─ 05 ──────┼─▶ 06 → 07
              │           │
 (Geekom)     └─ 08 → 09 → 10 → 11 → 12 → 13 ─┬─▶ 14 ──────────────┐
                                               │                    ▼
                                               ├─▶ 15 → 16 → 17 → 18 → 19 → 20 → 21 → 22 → 23 → 25
                                               │                                  └──▶ 24
                                               └─▶ 26 (dès le 13, hors du cluster de lab)
```

- **03, 04, 05** peuvent se faire dans l'ordre que tu veux après le 02.
- Le **code** du projet fil rouge (14) peut commencer dès le 06 ; son déploiement attend le 13.
- La **zone stable** (26) peut démarrer dès que le DNS et la PKI existent (13).

## Où en est-on ?

- ✅ Proxmox installé sur pve1 (`192.168.1.10`), dépôts configurés, accès SSH par clé, plage DHCP de la Freebox réduite à `.100–.199`
- ⏳ Prochaine étape : chapitre 01
- ⏳ Geekom en attente de livraison
