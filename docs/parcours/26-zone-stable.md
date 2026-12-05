# 26 — La zone stable : tes services perso

> **Machines** : pve1 / pve2 (LXC et VM dédiés) · **Durée** : selon tes envies · **Prérequis** : 13 (DNS, PKI) ; idéalement 21 (sauvegardes) et 22 (supervision) · **Piste** : plaisir 🎉

## 🎯 Objectif

Le cluster du lab est fait pour être **cassé** (générateur d'incidents, examen final…). Tes services du quotidien — films, automatisations, agents IA, ton propre serveur MCP — ne doivent **pas** tomber avec lui. On crée une **zone stable**, séparée, en appliquant tout ce que le lab t'a appris : par le code, sauvegardée, supervisée, accessible de l'extérieur **sans** exposer de service sur Internet.

---

## 🧠 Les notions

### Séparer le lab et la « prod perso »

| | Lab | Zone stable |
|---|---|---|
| But | apprendre, casser, reconstruire | servir au quotidien |
| Générateur d'incidents | ✅ actif | ❌ exclu |
| Hébergement | cluster k3s, VM jetables | **LXC** et VM dédiés, hors du cluster |
| Gestion | Terragrunt `infra/lab/` | Terragrunt `infra/stable/` (unités et states séparés) |
| Sauvegardes | oui | **oui, prioritaires** |

### Les conteneurs LXC pour les services légers

Un conteneur LXC (chapitre 01) consomme beaucoup moins qu'une VM : idéal pour des services simples et toujours allumés. Avec Terraform : la ressource `proxmox_virtual_environment_container` du provider `bpg/proxmox`.

### Le passthrough du GPU pour Jellyfin

Le transcodage vidéo (convertir un film à la volée pour ton téléphone) est très lourd pour le processeur… sauf si on utilise le **circuit vidéo intégré** du processeur Intel (**Quick Sync**). On donne au conteneur l'accès au périphérique `/dev/dri` de l'hôte : le transcodage passe de 100 % de CPU à quelques pour cent.

### L'accès extérieur sans exposer de services : WireGuard

Ouvrir un port vers Jellyfin ou n8n sur Internet, c'est s'exposer aux robots qui scannent en permanence. À la place, un **VPN** : ton téléphone rejoint ton réseau domestique par un tunnel chiffré, et accède aux services comme s'il était chez toi. **WireGuard** est simple, rapide et moderne ; **un seul port UDP** est ouvert sur la Freebox, et il ne répond qu'aux appareils qui possèdent une clé autorisée.

```
 Téléphone (4G) ──tunnel WireGuard (UDP 51820)──▶ Freebox ──▶ LXC wireguard ──▶ réseau 192.168.1.0/24
                                                                                 (Jellyfin, n8n, ntfy, Grafana…)
```

### Les agents IA : isoler ce qui agit

Un agent IA qui **exécute des actions** (Hermes Agent, OpenClaw, ou tout agent « qui a des outils ») peut se tromper ou être manipulé (*prompt injection* : un contenu qu'il lit lui donne des instructions malveillantes). Règle : il tourne dans une **VM isolée**, avec un réseau **restreint**, des comptes **dédiés** aux droits minimaux, et **aucun** accès aux secrets ou à l'administration du lab.

---

## 🛠️ Pas à pas

### Étape 1 — Une unité Terragrunt séparée

```bash
mkdir -p ~/homelab/infra/stable/services ~/homelab/modules/proxmox-lxc
printf 'locals {\n  env = "stable"\n}\n' > ~/homelab/infra/stable/env.hcl
```

Crée un module `proxmox-lxc` (sur le modèle de `proxmox-vm`, avec la ressource `proxmox_virtual_environment_container` : modèle Debian 13 téléchargé au chapitre 01, `unprivileged = true`, disque, réseau, clés SSH, `features { nesting = true }` pour les conteneurs qui font tourner Docker). Puis une unité `infra/stable/services` :

| Service | Type | Nœud | IP | Ressources |
|---|---|---|---|---|
| `wireguard` | LXC | pve1 | `.60` | 1 cœur, 256 Mo |
| `jellyfin` | LXC (privilégié pour le GPU, ou non privilégié avec mappage) | pve2 | `.61` | 4 cœurs, 4 Go, disque médias |
| `n8n` | LXC + Docker | pve1 | `.62` | 2 cœurs, 2 Go |
| `statut` | LXC (Uptime Kuma) | pve1 | `.63` | 1 cœur, 512 Mo |
| `ia` | **VM** (isolation forte) | pve2 | `.64` | 4 cœurs, 8 Go |

Exclus explicitement ces VMID et ces nœuds/ressources du générateur d'incidents (chapitre 23), et ajoute-les à la tâche de sauvegarde Proxmox **avec une rétention plus longue**.

### Étape 2 — WireGuard

Pour apprendre, la configuration à la main ; pour le confort, **wg-easy** (interface web gratuite) fait la même chose.

```bash
# Dans le LXC wireguard (Debian)
apt install -y wireguard qrencode
cd /etc/wireguard && umask 077
wg genkey | tee serveur.key | wg pubkey > serveur.pub
wg genkey | tee telephone.key | wg pubkey > telephone.pub
cat > wg0.conf <<EOF
[Interface]
Address = 10.8.0.1/24
ListenPort = 51820
PrivateKey = $(cat serveur.key)
# Faire passer le trafic des clients vers le réseau local (NAT)
PostUp   = nft add table ip wg; nft add chain ip wg post '{ type nat hook postrouting priority 100; }'; nft add rule ip wg post ip saddr 10.8.0.0/24 oifname "eth0" masquerade
PostDown = nft delete table ip wg

[Peer]
# téléphone
PublicKey = $(cat telephone.pub)
AllowedIPs = 10.8.0.2/32
EOF
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-wireguard.conf && sysctl --system
systemctl enable --now wg-quick@wg0
```

| Élément | Rôle |
|---|---|
| `wg genkey` / `wg pubkey` | une paire de clés par machine ; seule la clé **publique** est partagée |
| `AllowedIPs` (côté serveur) | l'adresse du tunnel attribuée à ce client |
| `masquerade` | les clients du tunnel sortent sur le réseau local avec l'IP du LXC |

La configuration du téléphone :

```bash
cat > telephone.conf <<EOF
[Interface]
PrivateKey = $(cat telephone.key)
Address = 10.8.0.2/32
DNS = 192.168.1.21

[Peer]
PublicKey = $(cat serveur.pub)
Endpoint = <ton-IP-publique-ou-nom-dynamique>:51820
AllowedIPs = 192.168.1.0/24, 10.8.0.0/24
PersistentKeepalive = 25
EOF
qrencode -t ansiutf8 < telephone.conf      # à scanner avec l'application WireGuard
```

> 💡 `AllowedIPs = 192.168.1.0/24` côté téléphone : seul le trafic vers ton réseau passe par le tunnel (*split tunnel*) ; le reste va directement sur Internet.

Dans Freebox OS : *Paramètres → Gestion des ports* → rediriger **UDP 51820** vers `192.168.1.60`. Ton IP publique Free est en général fixe (vérifie-le dans Freebox OS) ; sinon, un nom dynamique gratuit.

✅ En 4G (Wi-Fi coupé), active le tunnel : https://grafana.admin.k8s.lab.home.arpa s'ouvre sur ton téléphone.

### Étape 3 — Jellyfin avec Quick Sync

Vérifie d'abord le circuit vidéo sur le Geekom :

```bash
# Sur pve2
ls -l /dev/dri                 # card0 / card1 et renderD128
```

Donne l'accès au périphérique au conteneur (dans l'interface : *LXC → Resources → Add → Device Passthrough* → `/dev/dri/renderD128`, avec le GID du groupe `render` du conteneur ; ou la propriété `device_passthrough` dans Terraform). Dans le conteneur :

```bash
apt install -y curl gnupg
curl -fsSL https://repo.jellyfin.org/install-debuntu.sh -o /tmp/jellyfin.sh && less /tmp/jellyfin.sh && bash /tmp/jellyfin.sh
usermod -aG render jellyfin && systemctl restart jellyfin
```

Dans l'interface de Jellyfin (http://192.168.1.61:8096, ou via Caddy : `jellyfin.lab.home.arpa`) : *Tableau de bord → Lecture → Transcodage* → **Intel QuickSync (QSV)**, active le décodage matériel pour H.264/HEVC.

✅ Lance une lecture qui force le transcodage (qualité réduite) et observe sur pve2 : `intel_gpu_top` (paquet `intel-gpu-tools`) montre le circuit vidéo au travail, et le CPU reste calme.

### Étape 4 — n8n

```yaml
# /opt/n8n/compose.yaml dans le LXC n8n (déployé par un rôle Ansible)
services:
  n8n:
    image: docker.n8n.io/n8nio/n8n:latest
    restart: unless-stopped
    ports: ["5678:5678"]
    environment:
      N8N_HOST: n8n.lab.home.arpa
      N8N_PROTOCOL: https
      WEBHOOK_URL: https://n8n.lab.home.arpa/
      DB_TYPE: postgresdb
      DB_POSTGRESDB_HOST: postgres
      DB_POSTGRESDB_DATABASE: n8n
      DB_POSTGRESDB_USER: n8n
      DB_POSTGRESDB_PASSWORD: ${N8N_DB_PASSWORD}       # depuis Vault/SOPS
      N8N_ENCRYPTION_KEY: ${N8N_ENCRYPTION_KEY}        # chiffre les identifiants stockés : à sauvegarder !
      GENERIC_TIMEZONE: Europe/Paris
    volumes: ["n8n-data:/home/node/.n8n"]
    depends_on: [postgres]
  postgres:
    image: postgres:17-alpine
    restart: unless-stopped
    environment: { POSTGRES_DB: n8n, POSTGRES_USER: n8n, POSTGRES_PASSWORD: "${N8N_DB_PASSWORD}" }
    volumes: ["pg-data:/var/lib/postgresql/data"]
volumes: { n8n-data: {}, pg-data: {} }
```

Ajoute `n8n.lab.home.arpa` au Caddyfile du socle (`reverse_proxy 192.168.1.62:5678`). Premier flux utile : **« si une sauvegarde Proxmox échoue, envoie une notification ntfy »** (Proxmox envoie un webhook à n8n, chapitre 08 → n8n formate et transmet à ntfy). Deuxième idée : un flux qui résume chaque matin les alertes de la nuit.

> ⚠️ Sauvegarde la base **et** `N8N_ENCRYPTION_KEY` : sans la clé, les identifiants enregistrés dans tes flux sont illisibles après restauration.

### Étape 5 — Ton serveur MCP pour le lab

Le **Model Context Protocol** (MCP) permet à un assistant IA d'utiliser des **outils** que tu définis. On construit un serveur MCP **en lecture seule** sur le lab : l'assistant peut **regarder**, jamais **modifier**.

```python
# apps/mcp-lab/serveur.py
"""Serveur MCP en lecture seule pour observer le lab."""
import os

import httpx
from kubernetes import client, config
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("lab")
config.load_incluster_config()            # tourne dans le cluster, avec un ServiceAccount en lecture seule
coeur = client.CoreV1Api()
PROMETHEUS = os.environ.get("PROMETHEUS_URL", "http://kps-kube-prometheus-stack-prometheus.observabilite.svc:9090")


@mcp.tool()
def pods_en_erreur(namespace: str = "") -> list[dict]:
    """Liste les pods qui ne sont pas en état Running/Succeeded."""
    pods = coeur.list_namespaced_pod(namespace) if namespace else coeur.list_pod_for_all_namespaces()
    return [
        {"namespace": p.metadata.namespace, "pod": p.metadata.name, "phase": p.status.phase}
        for p in pods.items
        if p.status.phase not in ("Running", "Succeeded")
    ]


@mcp.tool()
def logs(namespace: str, pod: str, lignes: int = 50) -> str:
    """Renvoie les dernières lignes de logs d'un pod (maximum 200)."""
    return coeur.read_namespaced_pod_log(pod, namespace, tail_lines=min(lignes, 200))


@mcp.tool()
def alertes_actives() -> list[dict]:
    """Liste les alertes Prometheus en cours."""
    reponse = httpx.get(f"{PROMETHEUS}/api/v1/alerts", timeout=10).json()
    return [
        {"alerte": a["labels"].get("alertname"), "etat": a["state"], "resume": a["annotations"].get("summary", "")}
        for a in reponse["data"]["alerts"]
    ]


if __name__ == "__main__":
    mcp.run(transport="streamable-http")
```

Ce qui fait sa sécurité :
- un **ServiceAccount** lié à un `ClusterRole` qui n'autorise que `get`/`list` sur `pods` et `pods/log` — **pas** de `secrets`, **pas** d'écriture ;
- une **limite** sur la taille des réponses (200 lignes de logs) ;
- exposé uniquement en interne (Gateway `admin`, accessible chez toi ou via WireGuard), avec une **authentification** (un jeton dans un en-tête, vérifié par un middleware, ou l'OIDC de Keycloak) ;
- chaque appel **journalisé** (Loki).

Construis-le avec ta chaîne CI/CD (image signée, chart Helm `commun`, déployé par Argo CD), puis connecte-le à un assistant IA compatible MCP. Demande-lui : « y a-t-il des pods en erreur dans le lab, et pourquoi ? ». Il lit, il explique ; **c'est toi** qui décides et qui agis.

> 💡 Le SDK Python MCP évolue vite : vérifie la doc (paquet `mcp`, classe `FastMCP`, transports disponibles).

### Étape 6 — Les agents IA (Hermes, OpenClaw…) dans la VM `ia`

Installe-les en suivant leur documentation officielle, **dans la VM `ia`** uniquement, avec ces garde-fous :
1. **Réseau** : un pare-feu nftables (rôle `base`) qui n'autorise en sortie que ce dont l'agent a besoin (le fournisseur de modèle, ou un Ollama local, et les API que tu lui ouvres) ; **aucun** accès à Proxmox, à Vault, à l'API Kubernetes, au réseau d'administration.
2. **Comptes dédiés** : si l'agent doit utiliser un service (n8n, un dépôt Git), un compte à lui, avec des droits minimaux et révocables.
3. **Pas de secrets du lab** dans la VM.
4. **Journalisation** de ce qu'il fait (logs envoyés à Loki).
5. **Snapshot** avant chaque essai : si l'agent fait n'importe quoi, retour arrière en 10 secondes.

Rédige `docs/adr/0012-isolation-des-agents-ia.md` : les risques (*prompt injection*, actions destructrices, fuite de données) et tes protections.

> 💡 Le Geekom (i9, 32 Go) peut faire tourner de petits modèles **en local** avec **Ollama** (gratuit) : pratique pour garder les données chez toi, au prix de modèles moins puissants.

### Étape 7 — Une page de statut

**Uptime Kuma** (LXC `statut`) surveille tous les services (HTTP, ping, ports, certificats) et affiche une page de statut : Jellyfin, n8n, Grafana, Forgejo, « liens » en prod… avec des notifications ntfy. C'est le complément « vu de l'extérieur » de Prometheus.

---

## 💥 On casse

<details>
<summary>1. Le cluster de lab est détruit</summary>

- Pendant l'examen final (chapitre 25), vérifie que Jellyfin, n8n, WireGuard et Uptime Kuma **ne sont pas affectés**. S'ils le sont, une dépendance cachée existe (DNS ? certificats ? stockage ?) : trouve-la et documente-la.

</details>

<details>
<summary>2. Le serveur WireGuard tombe pendant que tu es en déplacement</summary>

- Arrête le LXC `wireguard` depuis la maison, puis essaie de te connecter en 4G : plus aucun accès.
- Que prévoir ? (Un second point d'accès, un redémarrage automatique, une alerte ntfy qui passe par Internet…) Écris le runbook.

</details>

<details>
<summary>3. Restaurer n8n</summary>

- Supprime le LXC `n8n`, puis restaure-le depuis la sauvegarde Proxmox. Tes flux fonctionnent-ils, avec leurs identifiants ? (Si non : la clé de chiffrement manquait.)

</details>

---

## ❓ Questions de compréhension

1. Pourquoi séparer la zone stable du cluster de lab, au lieu de tout mettre dans Kubernetes ?
2. Pourquoi WireGuard plutôt que d'ouvrir les ports de Jellyfin et n8n ?
3. Que permet le passthrough de `/dev/dri` ?
4. Quels droits exacts donnes-tu à ton serveur MCP, et pourquoi pas plus ?
5. Que peut faire un agent IA compromis dans ta VM `ia`, et qu'est-ce qui l'en empêche ?

<details>
<summary>Réponses</summary>

1. Le lab est cassé volontairement (générateur d'incidents, reconstructions) ; les services du quotidien doivent rester disponibles et ne pas dépendre de ce qu'on casse.
2. Un seul port, qui ne répond qu'aux clés autorisées (invisible pour les scanners), au lieu de plusieurs applications web exposées, chacune avec ses failles potentielles.
3. Au conteneur d'utiliser le circuit vidéo intégré du processeur (Quick Sync) pour le transcodage, au lieu du CPU.
4. Lecture seule sur les pods et leurs logs, et lecture des alertes ; pas d'accès aux Secrets ni d'écriture. Un assistant IA peut être manipulé par un contenu qu'il lit : s'il ne peut que lire, il ne peut rien casser.
5. Il ne peut agir que dans la VM et vers les destinations autorisées par le pare-feu, avec les comptes dédiés aux droits minimaux. Il n'a ni secrets du lab, ni accès à Proxmox, Vault ou Kubernetes ; et un snapshot permet d'annuler ce qu'il a fait.

</details>

## 📝 Journal

Le schéma de ta zone stable, ce qui la rend indépendante du lab, et tes règles pour les agents IA.

## 📚 Doc officielle

- Proxmox — conteneurs et passthrough de périphériques : https://pve.proxmox.com/pve-docs/chapter-pct.html
- WireGuard : https://www.wireguard.com/quickstart/ · wg-easy : https://github.com/wg-easy/wg-easy
- Jellyfin — accélération matérielle Intel : https://jellyfin.org/docs/general/post-install/transcoding/hardware-acceleration/intel
- n8n auto-hébergé : https://docs.n8n.io/hosting/
- Model Context Protocol : https://modelcontextprotocol.io · SDK Python : https://github.com/modelcontextprotocol/python-sdk
- Ollama : https://ollama.com · Uptime Kuma : https://github.com/louislam/uptime-kuma
