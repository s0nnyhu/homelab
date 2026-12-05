# 06 — Docker et les conteneurs

> **Machines** : devbox · **Durée** : 8–10 h · **Prérequis** : 03, 04, 05 · **Faisable sans le Geekom** ✅

## 🎯 Objectif

Maîtriser les conteneurs **avant** Kubernetes : construire de bonnes images, les faire tourner, les relier entre elles, les publier, les sécuriser. Kubernetes ne fait qu'orchestrer des conteneurs ; si l'image est mauvaise, rien ne la sauvera.

Plan :
1. Images, conteneurs, registres
2. Installer Docker proprement
3. Faire tourner des conteneurs
4. Construire une image : le Dockerfile
5. Le multi-stage et les bonnes pratiques
6. Volumes et réseaux
7. Docker Compose
8. Registre et scan de sécurité

---

## Partie 1 — Images, conteneurs, registres

### 🧠 Les notions

| Notion | Analogie | Ce que c'est |
|---|---|---|
| **Image** | un moule, une recette figée | un empilement de **couches** de fichiers en lecture seule + des métadonnées (commande de démarrage, variables, port…) |
| **Conteneur** | un gâteau sorti du moule | une image **en cours d'exécution** : un processus isolé (namespaces + cgroups, chapitre 03) + une fine couche **inscriptible** |
| **Registre** | une bibliothèque de moules | un serveur qui stocke et distribue les images (Docker Hub, GHCR, Artifact Registry…) |

Les **couches** :

```
┌─────────────────────────────┐  couche inscriptible (propre à CE conteneur, perdue à sa suppression)
├─────────────────────────────┤
│ COPY app /app               │  couche 3
│ RUN apt install python3     │  couche 2   ← image (lecture seule, partagée
│ debian:13-slim              │  couche 1      entre tous les conteneurs)
└─────────────────────────────┘
```

- Chaque instruction du Dockerfile qui modifie des fichiers crée une **couche**.
- Les couches sont **partagées** : dix conteneurs de la même image n'occupent la place de l'image qu'une fois.
- Les couches sont **mises en cache** lors du build : si rien n'a changé dans une étape, Docker la réutilise.

**Nom d'une image** : `registre/dépôt:tag` → `ghcr.io/moi/api:1.2.0`. Sans registre : Docker Hub. Sans tag : `latest`.

> ⚠️ Un **tag** est une étiquette **mobile** (`latest` change tout le temps, `1.2` aussi). Le **digest** (`@sha256:3f9a…`) désigne un contenu exact et immuable. En production, on veut savoir **exactement** ce qui tourne.

**Qui fait quoi ?**

```
docker (CLI) ──▶ dockerd (démon) ──▶ containerd ──▶ runc ──▶ processus isolé
                                         ▲
                           Kubernetes parle directement à containerd (via CRI)
```

Docker est un outil pour **les humains** (construire, tester). Kubernetes n'utilise pas Docker : il parle directement à **containerd**. Les images, elles, sont au format standard **OCI** et fonctionnent partout.

> 🏢 **Dans l'entreprise** : les images sont construites **dans Kubernetes** par **Kaniko** ou **BuildKit** (sans démon Docker), puis poussées dans **Artifact Registry** (GCP). Les tags sont des **empreintes de commit Git** : on sait exactement quel code tourne. On fera pareil.

---

## Partie 2 — Installer Docker proprement

### 🛠️ Pas à pas

On utilise le dépôt **officiel** de Docker (même méthode qu'au chapitre 05 pour GitHub CLI) :

```bash
# Sur la devbox
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt update
sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

| Paquet | Rôle |
|---|---|
| `docker-ce` | le démon `dockerd` |
| `docker-ce-cli` | la commande `docker` |
| `containerd.io` | le moteur d'exécution |
| `docker-buildx-plugin` | le constructeur **BuildKit** (`docker build` moderne) |
| `docker-compose-plugin` | `docker compose` |

Utiliser Docker sans `sudo` :

```bash
# Sur la devbox
sudo usermod -aG docker $USER
newgrp docker            # appliquer le nouveau groupe dans ce terminal (ou se reconnecter)
docker run --rm hello-world
```

> ⚠️ **Sécurité** : être dans le groupe `docker` revient à être **root** sur la machine (on va le démontrer en partie 8). Acceptable sur la devbox, à ne jamais faire sur un serveur partagé.

### Docker et ton pare-feu nftables

Docker écrit ses propres règles de pare-feu (pour publier les ports et faire le NAT des conteneurs). Or la première ligne de ton `/etc/nftables.conf` (chapitre 04) est `flush ruleset` : à chaque redémarrage de nftables, elle **efface aussi les règles de Docker**, et les conteneurs perdent le réseau.

Corrige-la pour ne vider **que ta table** :

```bash
# Sur la devbox : remplacer "flush ruleset" par la suppression de ta seule table
sudo sed -i 's/^flush ruleset$/table inet filtre\ndelete table inet filtre/' /etc/nftables.conf
head -5 /etc/nftables.conf
sudo nft -c -f /etc/nftables.conf && sudo systemctl restart nftables && sudo systemctl restart docker
```

> 💡 L'astuce `table inet filtre` puis `delete table inet filtre` : la première ligne crée la table si elle n'existe pas (sinon la suppression échouerait), la seconde la supprime. Ensuite, le fichier la recrée proprement. Les tables de Docker ne sont pas touchées.

---

## Partie 3 — Faire tourner des conteneurs

### 🛠️ Pas à pas

```bash
# Sur la devbox : un serveur web nginx
docker run -d --name web -p 8080:80 nginx:1.27-alpine
```

| Option | Rôle |
|---|---|
| `-d` | en arrière-plan (*detached*) |
| `--name web` | un nom (sinon Docker en invente un) |
| `-p 8080:80` | publier le port **80 du conteneur** sur le port **8080 de la devbox** |
| `nginx:1.27-alpine` | l'image (variante `alpine` : basée sur Alpine Linux, très petite) |

Ouvre le port 8080 dans nftables (ajoute `tcp dport 8080 ip saddr 192.168.1.0/24 accept` avant la ligne `counter log…`, puis `sudo systemctl reload nftables`), et visite http://192.168.1.20:8080 depuis le Mac.

> 💡 En fait, tu verras peut-être la page **même sans** ouvrir le port : les ports publiés par Docker passent par la chaîne `forward` (après une traduction d'adresse), pas par `input`. C'est un piège de sécurité classique : **publier un port Docker l'expose, quel que soit ton pare-feu `input`**. Pour ne l'exposer qu'à la devbox : `-p 127.0.0.1:8080:80`.

Les commandes du quotidien :

```bash
# Sur la devbox
docker ps                         # conteneurs en cours (-a : y compris arrêtés)
docker logs web                   # sortie du conteneur (-f : en continu)
docker exec -it web sh            # ouvrir un shell DANS le conteneur
docker inspect web | less         # toute la configuration (IP, montages, variables…)
docker stats --no-stream          # consommation CPU / mémoire
docker top web                    # processus du conteneur
```

Le conteneur, vu de l'hôte (lien avec le chapitre 03) :

```bash
# Sur la devbox : le processus nginx est un processus normal de la devbox
ps -ef | grep "nginx: master"
# Ses namespaces
sudo ls -l /proc/$(docker inspect -f '{{.State.Pid}}' web)/ns
```

Arrêter et supprimer :

```bash
docker stop web      # envoie SIGTERM, puis SIGKILL après 10 s
docker rm web
```

---

## Partie 4 — Construire une image : le Dockerfile

### 🧠 Les notions

Les instructions principales :

| Instruction | Rôle |
|---|---|
| `FROM` | l'image de départ |
| `WORKDIR` | le dossier de travail (créé si besoin) |
| `COPY` | copier des fichiers depuis le **contexte de build** (ton dossier) |
| `RUN` | exécuter une commande **au build** (crée une couche) |
| `ENV` | une variable d'environnement |
| `EXPOSE` | documenter le port écouté (n'ouvre rien) |
| `USER` | l'utilisateur qui exécutera le processus |
| `CMD` / `ENTRYPOINT` | la commande lancée **au démarrage** du conteneur |

### 🛠️ Pas à pas : une petite API en Go

```bash
# Sur la devbox
mkdir -p ~/labs/docker/hello-go && cd ~/labs/docker/hello-go
cat > main.go <<'EOF'
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
)

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		host, _ := os.Hostname()
		fmt.Fprintf(w, "Bonjour depuis %s\n", host)
	})
	http.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, "ok")
	})
	log.Printf("écoute sur :%s", port)
	log.Fatal(http.ListenAndServe(":"+port, nil))
}
EOF
cat > go.mod <<'EOF'
module hello-go

go 1.23
EOF
```

**Version naïve** du Dockerfile :

```bash
cat > Dockerfile.naif <<'EOF'
FROM golang:1.23
WORKDIR /app
COPY . .
RUN go build -o hello .
CMD ["./hello"]
EOF
docker build -f Dockerfile.naif -t hello-go:naif .
docker images hello-go
```

✅ Regarde la taille : **environ 800 Mo à 1 Go**. L'image contient tout le compilateur Go… pour faire tourner un binaire de quelques Mo.

```bash
docker run -d --name hello -p 8081:8080 hello-go:naif
curl localhost:8081
docker rm -f hello
```

---

## Partie 5 — Le multi-stage et les bonnes pratiques

### 🧠 Les notions

Le **multi-stage** : plusieurs `FROM` dans un même Dockerfile. On **compile** dans une première étape (avec tous les outils), puis on **copie uniquement le résultat** dans une image finale minuscule.

```
Étape "build" (golang:1.23, ~800 Mo)         Étape finale (distroless, ~2 Mo)
  compile → /out/hello  ─────── COPY ──────▶  /hello  + rien d'autre
                                              (pas de shell, pas d'apt, pas de compilateur)
```

Les bonnes pratiques :
1. **Image de base minimale** : `distroless`, `alpine`, `-slim`, voire `scratch` (vide) pour un binaire Go statique. Moins de fichiers = moins de failles.
2. **Utilisateur non-root** (`USER`) : si l'appli est compromise, l'attaquant n'est pas root dans le conteneur.
3. **Ordre des instructions pour le cache** : ce qui change rarement (dépendances) **avant** ce qui change souvent (code).
4. **`.dockerignore`** : ne pas envoyer `.git`, les secrets, les fichiers inutiles dans le contexte de build.
5. **Versions épinglées** : `golang:1.23`, pas `golang:latest`.

### 🛠️ Pas à pas

```bash
# Sur la devbox, dans ~/labs/docker/hello-go
cat > Dockerfile <<'EOF'
# ---- Étape 1 : compilation ----
FROM golang:1.23 AS build
WORKDIR /src
# Les dépendances d'abord : cette couche reste en cache tant que go.mod ne change pas
COPY go.mod ./
RUN go mod download
# Puis le code
COPY . .
# Binaire statique (CGO_ENABLED=0), sans informations de débogage (-s -w)
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /out/hello .

# ---- Étape 2 : image finale ----
FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/hello /hello
EXPOSE 8080
USER nonroot:nonroot
ENTRYPOINT ["/hello"]
EOF

cat > .dockerignore <<'EOF'
.git
Dockerfile*
*.md
EOF

docker build -t hello-go:1.0 .
docker images hello-go
```

✅ L'image `1.0` fait **quelques Mo** au lieu de ~1 Go.

```bash
# Sur la devbox : vérifier qu'elle tourne en non-root, et qu'il n'y a pas de shell
docker run -d --name hello -p 8081:8080 hello-go:1.0
curl localhost:8081
docker exec hello id          # échoue : il n'y a même pas la commande id
docker inspect -f '{{.Config.User}}' hello-go:1.0    # nonroot:nonroot
docker rm -f hello
```

Le cache en action :

```bash
# Modifie le message dans main.go, puis
docker build -t hello-go:1.1 .
```

✅ La sortie affiche `CACHED` pour `go mod download` : seules les étapes **après** le changement sont refaites.

```bash
# Voir les couches d'une image
docker history hello-go:naif
docker history hello-go:1.0
```

### Une API Python, pour comparer

```bash
# Sur la devbox
mkdir -p ~/labs/docker/hello-py && cd ~/labs/docker/hello-py
cat > app.py <<'EOF'
from fastapi import FastAPI
import socket

app = FastAPI()

@app.get("/")
def racine():
    return {"message": f"Bonjour depuis {socket.gethostname()}"}

@app.get("/healthz")
def sante():
    return {"status": "ok"}
EOF
cat > requirements.txt <<'EOF'
fastapi==0.115.*
uvicorn[standard]==0.32.*
EOF
cat > Dockerfile <<'EOF'
FROM python:3.12-slim AS base
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app

FROM base AS deps
COPY requirements.txt .
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt

FROM base
COPY --from=deps /install /usr/local
COPY app.py .
RUN useradd --system --uid 10001 app
USER 10001
EXPOSE 8000
HEALTHCHECK --interval=10s --timeout=2s CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:8000/healthz')"
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8000"]
EOF
docker build -t hello-py:1.0 .
docker run -d --name hello-py -p 8082:8000 hello-py:1.0
sleep 15 && docker ps        # la colonne STATUS affiche "(healthy)"
curl localhost:8082
docker rm -f hello-py
```

Points à remarquer :
- `PYTHONUNBUFFERED=1` : les logs sortent immédiatement (sinon ils restent en mémoire tampon et n'apparaissent pas dans `docker logs`) ;
- `--host 0.0.0.0` : écouter sur **toutes** les interfaces du conteneur (le piège n° 3 du chapitre 04) ;
- `HEALTHCHECK` : Docker teste régulièrement l'appli. Kubernetes a son propre mécanisme (les *probes*, chapitre 07).

---

## Partie 6 — Volumes et réseaux

### 🧠 Les notions

La couche inscriptible d'un conteneur **disparaît avec lui**. Pour garder des données :

| Type | Syntaxe | Où sont les données | Usage |
|---|---|---|---|
| **Volume** | `-v donnees:/var/lib/postgresql/data` | géré par Docker (`/var/lib/docker/volumes/`) | bases de données, données persistantes |
| **Bind mount** | `-v /home/sonny/site:/usr/share/nginx/html` | un dossier précis de l'hôte | développement, fichiers de config |
| **tmpfs** | `--tmpfs /tmp` | en mémoire | fichiers temporaires |

**Réseaux** : par défaut, les conteneurs sont sur le réseau `bridge`. Sur un réseau **créé par toi**, Docker fournit un **DNS interne** : les conteneurs se joignent **par leur nom**.

### 🛠️ Pas à pas

```bash
# Sur la devbox : un réseau et un volume
docker network create labnet
docker volume create redis-data

docker run -d --name redis --network labnet -v redis-data:/data redis:7-alpine redis-server --appendonly yes
docker run --rm --network labnet redis:7-alpine redis-cli -h redis SET compteur 42
docker run --rm --network labnet redis:7-alpine redis-cli -h redis GET compteur
```

✅ Le second conteneur joint le premier **par son nom** (`-h redis`) et lit `42`.

```bash
# Les données survivent à la suppression du conteneur
docker rm -f redis
docker run -d --name redis --network labnet -v redis-data:/data redis:7-alpine redis-server --appendonly yes
docker run --rm --network labnet redis:7-alpine redis-cli -h redis GET compteur   # toujours 42
docker rm -f redis
```

---

## Partie 7 — Docker Compose

### 🧠 Les notions

**Docker Compose** décrit **plusieurs conteneurs** et leurs liens dans un fichier YAML, et les lance d'une commande. C'est l'outil idéal pour le développement local, et pour de petits déploiements sur une seule machine.

> 🏢 **Dans l'entreprise** : certains serveurs hors Kubernetes sont déployés en **docker compose** (et Docker Swarm) via SSH. On reproduira ce cas au chapitre 14.

### 🛠️ Pas à pas : l'API Python + un compteur Redis

```bash
# Sur la devbox
mkdir -p ~/labs/docker/compose && cd ~/labs/docker/compose
cp ../hello-py/{Dockerfile,requirements.txt} .
echo "redis==5.*" >> requirements.txt
cat > app.py <<'EOF'
import os, socket
import redis
from fastapi import FastAPI

app = FastAPI()
r = redis.Redis(host=os.environ.get("REDIS_HOST", "localhost"), port=6379)

@app.get("/")
def racine():
    visites = r.incr("visites")
    return {"message": f"Bonjour depuis {socket.gethostname()}", "visites": visites}

@app.get("/healthz")
def sante():
    return {"status": "ok"}
EOF
cat > compose.yaml <<'EOF'
services:
  api:
    build: .
    ports:
      - "8083:8000"
    environment:
      REDIS_HOST: redis
    depends_on:
      redis:
        condition: service_healthy
    deploy:
      resources:
        limits:
          memory: 256M
    restart: unless-stopped

  redis:
    image: redis:7-alpine
    command: ["redis-server", "--appendonly", "yes"]
    volumes:
      - redis-data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      retries: 5
    restart: unless-stopped

volumes:
  redis-data:
EOF
docker compose up -d --build
docker compose ps
curl localhost:8083 ; curl localhost:8083
```

✅ Le compteur `visites` augmente à chaque appel.

| Clé | Rôle |
|---|---|
| `build: .` | construire l'image depuis le Dockerfile du dossier |
| `depends_on … service_healthy` | démarrer l'API seulement quand Redis répond à son healthcheck |
| `deploy.resources.limits.memory` | limite mémoire (un cgroup, chapitre 03) |
| `restart: unless-stopped` | relancer le conteneur s'il plante ou si la machine redémarre |

```bash
docker compose logs -f api      # les logs d'un service
docker compose up -d --scale api=3 --no-recreate   # échoue : le port 8083 ne peut pas être pris 3 fois
docker compose down             # tout arrêter (ajoute -v pour supprimer aussi les volumes)
```

> 💡 L'échec du `--scale` illustre une limite de Compose : pas de répartition de charge intégrée entre plusieurs copies. C'est un des problèmes que Kubernetes résout (les *Services*).

---

## Partie 8 — Registre et scan de sécurité

### 🛠️ Pas à pas : un registre local

```bash
# Sur la devbox
docker run -d --name registre -p 5000:5000 -v registre-data:/var/lib/registry registry:2
docker tag hello-go:1.0 localhost:5000/hello-go:1.0
docker push localhost:5000/hello-go:1.0
curl -s localhost:5000/v2/_catalog
curl -s localhost:5000/v2/hello-go/tags/list
```

✅ Le catalogue liste `hello-go` avec le tag `1.0`. (Au chapitre 13, on montera un vrai registre avec TLS et authentification.)

### Scanner une image avec Trivy

**Trivy** recherche les vulnérabilités connues (CVE) dans les paquets d'une image.

```bash
# Sur la devbox : Trivy lui-même tourne en conteneur
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v trivy-cache:/root/.cache \
  aquasec/trivy:latest image --severity HIGH,CRITICAL hello-go:naif

docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v trivy-cache:/root/.cache \
  aquasec/trivy:latest image --severity HIGH,CRITICAL hello-go:1.0
```

✅ L'image naïve (basée sur une Debian complète avec le compilateur) affiche **des dizaines** de vulnérabilités ; l'image distroless, **zéro ou presque**. C'est l'argument le plus concret en faveur des images minimales.

---

## 💥 On casse

<details>
<summary>1. Un conteneur qui s'arrête aussitôt démarré</summary>

```bash
docker run -d --name court ubuntu:24.04
docker ps -a        # Exited (0)
```

- Pourquoi : un conteneur vit **tant que son processus principal vit**. La commande par défaut de `ubuntu` est `bash`, qui se termine aussitôt sans terminal.
- Leçon : le processus principal ne doit pas « partir en arrière-plan » (pas de service lancé en démon dans un conteneur).

</details>

<details>
<summary>2. L'appli n'est pas joignable depuis l'extérieur du conteneur</summary>

```bash
docker run -d --name py-local -p 8084:8000 hello-py:1.0 uvicorn app:app --host 127.0.0.1 --port 8000
curl localhost:8084      # "Connection reset" ou "Empty reply"
```

- Diagnostic : `docker exec py-local python -c "import socket; print(socket.gethostname())"` marche, mais l'appli écoute sur `127.0.0.1` **du conteneur**, qui n'est pas joignable depuis l'extérieur.
- Réparation : `--host 0.0.0.0`.

</details>

<details>
<summary>3. OOM : limite mémoire dépassée</summary>

```bash
docker run --rm --memory 50m python:3.12-slim python -c "x = bytearray(200*1024*1024)"
echo $?             # 137 = 128 + 9 : tué par SIGKILL
```

- `docker inspect` sur un conteneur arrêté montre `"OOMKilled": true`.
- Le code **137** est à retenir : dans Kubernetes, il signale presque toujours un OOM.

</details>

<details>
<summary>4. Le disque se remplit d'images</summary>

```bash
docker system df            # place prise par images, conteneurs, volumes, cache de build
docker system prune         # supprime ce qui n'est plus utilisé (demande confirmation)
docker builder prune        # le cache de build
```

- Leçon : sur une machine de build, le nettoyage doit être **automatique** (on le fera dans la CI).

</details>

<details>
<summary>5. Pourquoi « groupe docker = root »</summary>

```bash
docker run --rm -v /:/hote alpine cat /hote/etc/shadow
```

- Un simple utilisateur du groupe `docker` lit le fichier des mots de passe de l'hôte : il peut monter n'importe quel dossier de la machine dans un conteneur où il est root.
- Leçon : l'accès au démon Docker (`/var/run/docker.sock`) doit être traité comme un accès root. C'est aussi pourquoi l'entreprise construit ses images avec **Kaniko**, sans démon Docker.

</details>

---

## ❓ Questions de compréhension

1. Pourquoi copier `go.mod` et télécharger les dépendances **avant** de copier le code ?
2. Que gagne-t-on avec une image distroless, en plus de la taille ?
3. Un conteneur s'arrête avec le code 137 : que s'est-il probablement passé ?
4. Pourquoi publier un port avec `-p 8080:80` peut-il contourner ton pare-feu ?
5. Pourquoi utiliser un **digest** plutôt qu'un tag en production ?

<details>
<summary>Réponses</summary>

1. Pour profiter du cache : tant que `go.mod` ne change pas, la couche des dépendances est réutilisée, et seule la compilation est refaite quand le code change.
2. Une **surface d'attaque** réduite : pas de shell, pas de gestionnaire de paquets, très peu de bibliothèques, donc beaucoup moins de vulnérabilités et d'outils pour un attaquant.
3. Il a été tué par `SIGKILL` (137 = 128 + 9), très souvent par le noyau pour **dépassement de mémoire** (OOM).
4. Docker crée ses propres règles de traduction d'adresse ; le trafic vers un port publié passe par la chaîne `forward`, pas par `input` où sont tes règles.
5. Un tag peut être déplacé vers une autre image ; un digest désigne un contenu précis et immuable. On sait exactement ce qui tourne, et on peut revenir en arrière à l'identique.

</details>

## 📝 Journal

Les tailles et le nombre de vulnérabilités de `hello-go:naif` vs `hello-go:1.0`, ce que fait chaque ligne du Dockerfile multi-stage. Pousse `~/labs/docker` dans le dépôt (`apps/exemples/`), via une PR.

## 📚 Doc officielle

- Docker — installation sur Ubuntu : https://docs.docker.com/engine/install/ubuntu/
- Dockerfile reference : https://docs.docker.com/reference/dockerfile/
- Bonnes pratiques de build : https://docs.docker.com/build/building/best-practices/
- Multi-stage : https://docs.docker.com/build/building/multi-stage/
- Compose : https://docs.docker.com/compose/
- Images distroless : https://github.com/GoogleContainerTools/distroless
- Trivy : https://trivy.dev
