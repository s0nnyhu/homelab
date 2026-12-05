# 14 — Le projet fil rouge : une vraie application

> **Machines** : devbox, 2 nouvelles VM (« legacy » et bastion) · **Durée** : 15–20 h · **Prérequis** : 06, 12, 13

## 🎯 Objectif

Construire **un produit réaliste**, petit mais complet, qui sera déployé, surveillé, cassé et réparé dans tous les chapitres suivants. Sans application, un lab n'a ni trafic, ni vraies pannes, ni vraies données : c'est ce projet qui rend tout le reste concret.

**Le produit** : **« liens »**, un raccourcisseur d'URL avec statistiques de clics.

---

## 🧠 Les notions

### L'architecture

```
 Navigateur
     │  https://liens.lab.home.arpa
     ▼
 ┌────────────┐  /api/*, /r/*   ┌──────────────────┐   ┌──────────────┐
 │ web        │ ──────────────▶ │ api              │──▶│ PostgreSQL   │  liens, compteurs
 │ (Next.js)  │                 │ (Python FastAPI) │   └──────────────┘
 └────────────┘                 │                  │──▶┌──────────────┐
                                │                  │   │ Redis        │  cache des redirections
                                └────────┬─────────┘   └──────────────┘
                                         │ publie « un clic »
                                         ▼
                                ┌──────────────────┐
                                │ RabbitMQ         │  file « clics »
                                └────────┬─────────┘
                                         ▼
                                ┌──────────────────┐   ┌──────────────┐
                                │ worker (Go)      │──▶│ MongoDB      │  événements bruts
                                │                  │──▶│ PostgreSQL   │  compteur +1
                                └────────┬─────────┘   └──────────────┘
                                         │ tous les 100 clics : file « alertes »
                                         ▼
                                ┌──────────────────┐
                                │ notifier (Node)  │──▶ ntfy (notification sur ton téléphone)
                                └──────────────────┘
```

Pourquoi ce découpage ? Il reprend volontairement des briques de l'entreprise (**Go, MongoDB, Redis, RabbitMQ**) et du marché (**PostgreSQL, Next.js**), et il crée de **vrais problèmes** d'exploitation :
- **cache** : que se passe-t-il si Redis tombe ?
- **file de messages** : les clics sont-ils perdus si RabbitMQ ou le worker tombe ?
- **plusieurs bases** : sauvegardes, cohérence ;
- **asynchronisme** : le compteur affiché a un léger retard sur la réalité.

### Les principes « Twelve-Factor App »

Douze règles pour des applis faciles à déployer et à exploiter. Les plus importantes ici :

| Principe | Concrètement |
|---|---|
| **Configuration dans l'environnement** | aucune adresse ni mot de passe dans le code : tout passe par des variables d'environnement |
| **Processus sans état** | rien n'est gardé en mémoire ou sur disque local entre deux requêtes ; on peut lancer 1 ou 10 copies |
| **Logs = flux sur la sortie standard** | l'appli écrit ses logs sur `stdout`, la plateforme les collecte (chapitre 22) |
| **Arrêt propre** | gérer `SIGTERM` (chapitre 03) |
| **Dépendances explicites** | `requirements.txt`, `go.mod`, `package.json` versionnés |

### Les trois points d'observation de chaque service

| Endpoint | Question | Utilisé par |
|---|---|---|
| `/healthz` | « le processus répond-il ? » | liveness probe |
| `/readyz` | « peux-tu servir (base, cache… joignables) ? » | readiness probe |
| `/metrics` | « combien de requêtes, d'erreurs, quelle latence ? » | Prometheus (chapitre 22) |

---

## 🛠️ Pas à pas

### Étape 1 — La structure

```bash
# Sur la devbox
cd ~/homelab && git switch -c feat/projet-liens
mkdir -p apps/liens/{api,worker,notifier,web,charge}
cd apps/liens
```

### Étape 2 — L'API (Python, FastAPI)

```bash
cat > api/requirements.txt <<'EOF'
fastapi==0.115.*
uvicorn[standard]==0.32.*
psycopg[binary,pool]==3.2.*
redis==5.*
pika==1.3.*
prometheus-client==0.21.*
EOF
```

```bash
cat > api/app.py <<'EOF'
"""API du raccourcisseur de liens."""
import json
import logging
import os
import secrets
import string
import time

import pika
import redis
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import RedirectResponse
from prometheus_client import Counter, Histogram, make_asgi_app
from psycopg_pool import ConnectionPool
from pydantic import BaseModel, HttpUrl

# --- Configuration (Twelve-Factor : tout vient de l'environnement) ---
DATABASE_URL = os.environ["DATABASE_URL"]
REDIS_URL = os.environ.get("REDIS_URL", "redis://localhost:6379/0")
RABBITMQ_URL = os.environ.get("RABBITMQ_URL", "amqp://guest:guest@localhost:5672/")
CACHE_TTL = int(os.environ.get("CACHE_TTL_SECONDES", "3600"))

logging.basicConfig(level=logging.INFO, format='{"niveau":"%(levelname)s","message":"%(message)s"}')
log = logging.getLogger("api")

pool = ConnectionPool(DATABASE_URL, min_size=1, max_size=10, open=False)
cache = redis.Redis.from_url(REDIS_URL, socket_timeout=0.5)

# --- Métriques Prometheus ---
REQUETES = Counter("liens_requetes_total", "Requêtes HTTP", ["route", "code"])
LATENCE = Histogram("liens_requete_duree_secondes", "Durée des requêtes", ["route"])
CACHE = Counter("liens_cache_total", "Accès au cache", ["resultat"])  # hit / miss / erreur

app = FastAPI(title="liens")
app.mount("/metrics", make_asgi_app())


class NouveauLien(BaseModel):
    url: HttpUrl


@app.on_event("startup")
def demarrage():
    pool.open(wait=True)
    with pool.connection() as conn:
        conn.execute(
            """CREATE TABLE IF NOT EXISTS liens (
                   code TEXT PRIMARY KEY,
                   url TEXT NOT NULL,
                   clics BIGINT NOT NULL DEFAULT 0,
                   cree_le TIMESTAMPTZ NOT NULL DEFAULT now())"""
        )
    log.info("API démarrée")


@app.on_event("shutdown")
def arret():
    pool.close()
    log.info("API arrêtée proprement")


@app.middleware("http")
async def mesurer(request: Request, call_next):
    debut = time.perf_counter()
    reponse = await call_next(request)
    route = request.scope.get("route").path if request.scope.get("route") else "inconnue"
    LATENCE.labels(route).observe(time.perf_counter() - debut)
    REQUETES.labels(route, str(reponse.status_code)).inc()
    return reponse


def publier_clic(code: str):
    """Publie un événement « clic » dans RabbitMQ. Un échec ne doit pas casser la redirection."""
    try:
        connexion = pika.BlockingConnection(pika.URLParameters(RABBITMQ_URL))
        canal = connexion.channel()
        canal.queue_declare(queue="clics", durable=True)
        canal.basic_publish(
            exchange="",
            routing_key="clics",
            body=json.dumps({"code": code, "horodatage": time.time()}),
            properties=pika.BasicProperties(delivery_mode=2),  # message persistant
        )
        connexion.close()
    except Exception as erreur:  # noqa: BLE001
        log.warning(f"clic perdu pour {code} : {erreur}")


@app.post("/api/liens", status_code=201)
def creer(lien: NouveauLien):
    code = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(6))
    with pool.connection() as conn:
        conn.execute("INSERT INTO liens (code, url) VALUES (%s, %s)", (code, str(lien.url)))
    return {"code": code, "url": str(lien.url)}


@app.get("/r/{code}")
def rediriger(code: str):
    url = None
    try:
        url = cache.get(f"lien:{code}")
        CACHE.labels("hit" if url else "miss").inc()
    except redis.RedisError:
        CACHE.labels("erreur").inc()  # Redis indisponible : on continue sans cache
    if url:
        url = url.decode()
    else:
        with pool.connection() as conn:
            ligne = conn.execute("SELECT url FROM liens WHERE code = %s", (code,)).fetchone()
        if not ligne:
            raise HTTPException(status_code=404, detail="lien inconnu")
        url = ligne[0]
        try:
            cache.setex(f"lien:{code}", CACHE_TTL, url)
        except redis.RedisError:
            pass
    publier_clic(code)
    return RedirectResponse(url, status_code=302)


@app.get("/api/liens/{code}")
def statistiques(code: str):
    with pool.connection() as conn:
        ligne = conn.execute("SELECT url, clics, cree_le FROM liens WHERE code = %s", (code,)).fetchone()
    if not ligne:
        raise HTTPException(status_code=404, detail="lien inconnu")
    return {"code": code, "url": ligne[0], "clics": ligne[1], "cree_le": ligne[2].isoformat()}


@app.get("/healthz")
def sante():
    return {"status": "ok"}


@app.get("/readyz")
def pret():
    try:
        with pool.connection() as conn:
            conn.execute("SELECT 1")
    except Exception:  # noqa: BLE001
        raise HTTPException(status_code=503, detail="base indisponible")
    return {"status": "pret"}
EOF
```

Ce qu'il faut remarquer dans ce code :
- **toute la configuration** vient de variables d'environnement ;
- si **Redis** tombe, l'API continue (plus lentement) : c'est une **dégradation gracieuse** ;
- si **RabbitMQ** tombe, la redirection marche mais le clic est **perdu** et journalisé : un choix conscient, à discuter (chapitre 23) ;
- `/readyz` vérifie la base, `/healthz` seulement le processus.

```bash
cat > api/Dockerfile <<'EOF'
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
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8000"]
EOF
```

### Étape 3 — Le worker (Go)

```bash
cat > worker/main.go <<'EOF'
// Worker : consomme les clics, les archive dans MongoDB et incrémente le compteur dans PostgreSQL.
package main

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	amqp "github.com/rabbitmq/amqp091-go"
	"go.mongodb.org/mongo-driver/v2/mongo"
	"go.mongodb.org/mongo-driver/v2/mongo/options"
)

type clic struct {
	Code       string  `json:"code"`
	Horodatage float64 `json:"horodatage"`
}

var (
	traites = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "liens_worker_clics_total", Help: "Clics traités",
	}, []string{"resultat"})
	duree = promauto.NewHistogram(prometheus.HistogramOpts{
		Name: "liens_worker_traitement_duree_secondes", Help: "Durée de traitement d'un clic",
	})
)

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	pg, err := pgxpool.New(ctx, os.Getenv("DATABASE_URL"))
	if err != nil {
		log.Error("connexion PostgreSQL", "erreur", err)
		os.Exit(1)
	}
	defer pg.Close()

	mg, err := mongo.Connect(options.Client().ApplyURI(os.Getenv("MONGO_URL")))
	if err != nil {
		log.Error("connexion MongoDB", "erreur", err)
		os.Exit(1)
	}
	evenements := mg.Database("liens").Collection("evenements")

	conn, err := amqp.Dial(os.Getenv("RABBITMQ_URL"))
	if err != nil {
		log.Error("connexion RabbitMQ", "erreur", err)
		os.Exit(1)
	}
	defer conn.Close()
	ch, _ := conn.Channel()
	ch.QueueDeclare("clics", true, false, false, false, nil)
	ch.QueueDeclare("alertes", true, false, false, false, nil)
	ch.Qos(10, 0, false) // au plus 10 messages non acquittés à la fois
	messages, _ := ch.Consume("clics", "worker", false, false, false, false, nil)

	// Métriques et santé
	go func() {
		http.Handle("/metrics", promhttp.Handler())
		http.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
		http.ListenAndServe(":9100", nil)
	}()

	log.Info("worker démarré")
	for {
		select {
		case <-ctx.Done():
			log.Info("SIGTERM reçu, arrêt propre")
			return
		case m := <-messages:
			debut := time.Now()
			var c clic
			if err := json.Unmarshal(m.Body, &c); err != nil {
				traites.WithLabelValues("invalide").Inc()
				m.Nack(false, false) // message illisible : on le jette (ou vers une file de lettres mortes)
				continue
			}
			if _, err := evenements.InsertOne(ctx, c); err != nil {
				traites.WithLabelValues("erreur").Inc()
				m.Nack(false, true) // on le remet dans la file pour réessayer
				continue
			}
			var total int64
			err := pg.QueryRow(ctx, "UPDATE liens SET clics = clics + 1 WHERE code = $1 RETURNING clics", c.Code).Scan(&total)
			if err != nil {
				traites.WithLabelValues("erreur").Inc()
				m.Nack(false, true)
				continue
			}
			if total%100 == 0 {
				corps, _ := json.Marshal(map[string]any{"code": c.Code, "clics": total})
				ch.PublishWithContext(ctx, "", "alertes", false, false, amqp.Publishing{Body: corps, DeliveryMode: amqp.Persistent})
			}
			m.Ack(false) // acquitter seulement quand TOUT a réussi
			traites.WithLabelValues("ok").Inc()
			duree.Observe(time.Since(debut).Seconds())
		}
	}
}
EOF
cat > worker/go.mod <<'EOF'
module liens/worker

go 1.23
EOF
# résoudre les dépendances avec un conteneur Go (pas besoin d'installer Go sur la devbox)
docker run --rm -v "$PWD/worker:/src" -w /src golang:1.23 go mod tidy
```

> 💡 **L'acquittement** est la notion clé des files de messages : RabbitMQ garde un message tant que le consommateur ne l'a pas acquitté (`Ack`). Si le worker plante en plein traitement, le message est redonné à un autre. Conséquence : un clic peut être traité **deux fois** (si le worker plante entre l'insertion Mongo et l'Ack). C'est la garantie « **au moins une fois** », la plus courante.

```bash
cat > worker/Dockerfile <<'EOF'
FROM golang:1.23 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /out/worker .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/worker /worker
USER nonroot:nonroot
EXPOSE 9100
ENTRYPOINT ["/worker"]
EOF
```

### Étape 4 — Le notifier (Node.js)

```bash
cat > notifier/package.json <<'EOF'
{
  "name": "liens-notifier",
  "version": "1.0.0",
  "type": "module",
  "main": "index.js",
  "dependencies": {
    "amqplib": "^0.10.4"
  }
}
EOF
cat > notifier/index.js <<'EOF'
// Notifier : envoie une notification ntfy quand un lien franchit un palier de clics.
import amqp from "amqplib";

const RABBITMQ_URL = process.env.RABBITMQ_URL ?? "amqp://guest:guest@localhost:5672/";
const NTFY_URL = process.env.NTFY_URL ?? "http://ntfy/liens";

const connexion = await amqp.connect(RABBITMQ_URL);
const canal = await connexion.createChannel();
await canal.assertQueue("alertes", { durable: true });

console.log(JSON.stringify({ niveau: "INFO", message: "notifier démarré" }));

canal.consume("alertes", async (msg) => {
  const { code, clics } = JSON.parse(msg.content.toString());
  try {
    await fetch(NTFY_URL, { method: "POST", body: `Le lien ${code} a atteint ${clics} clics 🎉` });
    canal.ack(msg);
  } catch (erreur) {
    console.error(JSON.stringify({ niveau: "ERREUR", message: String(erreur) }));
    canal.nack(msg, false, true);
  }
});

process.on("SIGTERM", async () => {
  console.log(JSON.stringify({ niveau: "INFO", message: "arrêt propre" }));
  await canal.close();
  await connexion.close();
  process.exit(0);
});
EOF
docker run --rm -v "$PWD/notifier:/app" -w /app node:22-alpine npm install --package-lock-only
cat > notifier/Dockerfile <<'EOF'
FROM node:22-alpine
WORKDIR /app
ENV NODE_ENV=production
COPY package.json package-lock.json ./
RUN npm ci --omit=dev
COPY index.js .
USER node
CMD ["node", "index.js"]
EOF
```

### Étape 5 — L'interface web (Next.js)

```bash
cat > web/package.json <<'EOF'
{
  "name": "liens-web",
  "version": "1.0.0",
  "private": true,
  "scripts": { "dev": "next dev", "build": "next build", "start": "next start" },
  "dependencies": { "next": "15.0.3", "react": "19.0.0", "react-dom": "19.0.0" }
}
EOF
cat > web/next.config.mjs <<'EOF'
const API_URL = process.env.API_URL ?? "http://api:8000";

/** @type {import('next').NextConfig} */
export default {
  output: "standalone", // un serveur autonome minimal, idéal pour une image Docker
  async rewrites() {
    return [
      { source: "/api/:chemin*", destination: `${API_URL}/api/:chemin*` },
      { source: "/r/:code", destination: `${API_URL}/r/:code` },
    ];
  },
};
EOF
mkdir -p web/app
cat > web/app/layout.js <<'EOF'
export const metadata = { title: "liens" };
export default function Layout({ children }) {
  return (<html lang="fr"><body style={{ fontFamily: "sans-serif", maxWidth: 600, margin: "40px auto" }}>{children}</body></html>);
}
EOF
cat > web/app/page.js <<'EOF'
"use client";
import { useState } from "react";

export default function Accueil() {
  const [url, setUrl] = useState("");
  const [resultat, setResultat] = useState(null);

  async function raccourcir(e) {
    e.preventDefault();
    const reponse = await fetch("/api/liens", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url }),
    });
    setResultat(await reponse.json());
  }

  return (
    <main>
      <h1>liens</h1>
      <form onSubmit={raccourcir}>
        <input value={url} onChange={(e) => setUrl(e.target.value)} placeholder="https://…" style={{ width: "70%" }} />
        <button type="submit">Raccourcir</button>
      </form>
      {resultat?.code && (
        <p>Lien court : <a href={`/r/${resultat.code}`}>{`${location.origin}/r/${resultat.code}`}</a></p>
      )}
    </main>
  );
}
EOF
docker run --rm -v "$PWD/web:/app" -w /app node:22-alpine npm install --package-lock-only
cat > web/Dockerfile <<'EOF'
FROM node:22-alpine AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci

FROM node:22-alpine AS build
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
RUN npm run build

FROM node:22-alpine
WORKDIR /app
ENV NODE_ENV=production PORT=3000 HOSTNAME=0.0.0.0
COPY --from=build /app/.next/standalone ./
COPY --from=build /app/.next/static ./.next/static
USER node
EXPOSE 3000
CMD ["node", "server.js"]
EOF
```

> 💡 Vérifie les dernières versions de Next.js et React sur https://nextjs.org ; les `rewrites` font de Next.js un mini reverse proxy vers l'API, ce qui évite les problèmes de CORS.

### Étape 6 — Tout lancer avec Docker Compose

```bash
cat > compose.yaml <<'EOF'
services:
  web:
    build: ./web
    ports: ["8088:3000"]
    environment:
      API_URL: http://api:8000
    depends_on: [api]

  api:
    build: ./api
    environment:
      DATABASE_URL: postgresql://liens:liens@postgres:5432/liens
      REDIS_URL: redis://redis:6379/0
      RABBITMQ_URL: amqp://liens:liens@rabbitmq:5672/
    depends_on:
      postgres: { condition: service_healthy }
      rabbitmq: { condition: service_healthy }

  worker:
    build: ./worker
    environment:
      DATABASE_URL: postgresql://liens:liens@postgres:5432/liens
      MONGO_URL: mongodb://mongo:27017
      RABBITMQ_URL: amqp://liens:liens@rabbitmq:5672/
    depends_on:
      rabbitmq: { condition: service_healthy }
      api: { condition: service_started }
    restart: unless-stopped

  notifier:
    build: ./notifier
    environment:
      RABBITMQ_URL: amqp://liens:liens@rabbitmq:5672/
      NTFY_URL: http://ntfy/liens
    depends_on:
      rabbitmq: { condition: service_healthy }
    restart: unless-stopped

  postgres:
    image: postgres:17-alpine
    environment: { POSTGRES_USER: liens, POSTGRES_PASSWORD: liens, POSTGRES_DB: liens }
    volumes: [pg-data:/var/lib/postgresql/data]
    healthcheck: { test: ["CMD", "pg_isready", "-U", "liens"], interval: 5s, retries: 10 }

  redis:
    image: redis:7-alpine

  rabbitmq:
    image: rabbitmq:4-management-alpine
    environment: { RABBITMQ_DEFAULT_USER: liens, RABBITMQ_DEFAULT_PASS: liens }
    ports: ["15672:15672"]          # interface d'administration
    healthcheck: { test: ["CMD", "rabbitmq-diagnostics", "-q", "ping"], interval: 10s, retries: 10 }

  mongo:
    image: mongo:8
    volumes: [mongo-data:/data/db]

  ntfy:
    image: binwiederhier/ntfy
    command: serve
    ports: ["8089:80"]

volumes:
  pg-data:
  mongo-data:
EOF
docker compose up -d --build
docker compose ps
```

> ⚠️ Les mots de passe `liens/liens` sont acceptables **uniquement** pour le développement local. Dès le chapitre 16, ils viendront de Secrets Kubernetes, puis de Vault (chapitre 20).

Ouvre les ports 8088, 8089 et 15672 dans le pare-feu de la devbox (ou utilise des tunnels SSH), puis :

```bash
# Sur la devbox : créer un lien, suivre la redirection, lire les stats
CODE=$(curl -s -X POST localhost:8088/api/liens -H 'Content-Type: application/json' -d '{"url":"https://example.org"}' | jq -r .code)
curl -sI localhost:8088/r/$CODE | grep -i location
sleep 2 && curl -s localhost:8088/api/liens/$CODE | jq
```

✅ La redirection pointe vers `https://example.org`, et `clics` vaut **1** (le worker a traité le message). Abonne-toi au sujet `liens` sur http://192.168.1.20:8089 (ou avec l'application ntfy sur ton téléphone, en pointant vers ton serveur).

### Étape 7 — Le générateur de trafic (k6)

Sans utilisateurs, pas de vraies métriques. **k6** simule du trafic réaliste.

```bash
cat > charge/trafic.js <<'EOF'
import http from "k6/http";
import { check, sleep } from "k6";

const BASE = __ENV.BASE_URL || "http://localhost:8088";

export const options = {
  scenarios: {
    createurs: { executor: "constant-arrival-rate", rate: 1, timeUnit: "5s", duration: "10m", preAllocatedVUs: 2, exec: "creer" },
    visiteurs: { executor: "ramping-arrival-rate", startRate: 5, timeUnit: "1s", preAllocatedVUs: 20,
                 stages: [{ target: 20, duration: "3m" }, { target: 50, duration: "2m" }, { target: 5, duration: "5m" }],
                 exec: "visiter" },
  },
  thresholds: {
    http_req_failed: ["rate<0.01"],            // moins de 1 % d'erreurs
    "http_req_duration{scenario:visiteurs}": ["p(95)<300"],  // 95 % des redirections en moins de 300 ms
  },
};

const codes = [];

export function creer() {
  const r = http.post(`${BASE}/api/liens`, JSON.stringify({ url: `https://example.org/${Math.random()}` }),
                      { headers: { "Content-Type": "application/json" } });
  check(r, { "créé (201)": (x) => x.status === 201 });
  if (r.status === 201) codes.push(r.json("code"));
}

export function visiter() {
  if (codes.length === 0) { creer(); return; }
  const code = codes[Math.floor(Math.random() * codes.length)];
  const r = http.get(`${BASE}/r/${code}`, { redirects: 0 });
  check(r, { "redirige (302)": (x) => x.status === 302 });
  sleep(0.1);
}
EOF
docker run --rm --network host -v "$PWD/charge:/scripts" grafana/k6 run /scripts/trafic.js
```

✅ k6 affiche un résumé : nombre de requêtes, taux d'erreur, percentiles de latence (`p(95)`), et si les **seuils** sont respectés. Ces seuils préfigurent les **SLO** du chapitre 23.

### Étape 8 — La CI : construire et publier les images

```yaml
# .github/workflows/liens.yml
name: liens

on:
  pull_request:
    paths: ["apps/liens/**"]
  push:
    branches: [main]
    paths: ["apps/liens/**"]

permissions:
  contents: read
  packages: write        # publier sur GHCR

jobs:
  image:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        service: [api, worker, notifier, web]     # un job par service, en parallèle
    steps:
      - uses: actions/checkout@v4
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        if: github.event_name == 'push'
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}
      - uses: docker/build-push-action@v6
        with:
          context: apps/liens/${{ matrix.service }}
          push: ${{ github.event_name == 'push' }}
          load: ${{ github.event_name != 'push' }}
          tags: ghcr.io/${{ github.repository_owner }}/liens-${{ matrix.service }}:${{ github.sha }}
          cache-from: type=gha,scope=${{ matrix.service }}
          cache-to: type=gha,mode=max,scope=${{ matrix.service }}
      - uses: aquasecurity/trivy-action@0.28.0
        with:
          image-ref: ghcr.io/${{ github.repository_owner }}/liens-${{ matrix.service }}:${{ github.sha }}
          severity: CRITICAL,HIGH
          exit-code: "1"
          ignore-unfixed: true
```

| Élément | Rôle |
|---|---|
| `paths:` | ne lancer ce workflow que si le code du projet a changé |
| `matrix` | un job **par service**, en parallèle |
| `tags: …:${{ github.sha }}` | l'image est étiquetée avec l'**empreinte du commit**, comme dans l'entreprise |
| `cache-from/to: type=gha` | réutiliser les couches entre deux exécutions |
| Trivy `exit-code: "1"` | **bloquer** si une vulnérabilité critique ou haute corrigeable est trouvée |

### Étape 9 — Le serveur « legacy » derrière un bastion

> 🏢 **Dans l'entreprise**, certains services tournent hors Kubernetes, en docker compose sur des serveurs, qu'on ne joint qu'**à travers un bastion** (une machine d'entrée unique, très surveillée). On reproduit ce cas.

```
 devbox ──SSH──▶ bastion (192.168.1.26) ──SSH──▶ legacy-1 (192.168.1.27)
                 seule machine joignable          n'accepte SSH QUE depuis le bastion
```

1. Une unité Terragrunt `infra/lab/legacy` avec deux VM : `bastion` (pve1, `.26`, 1 cœur, 1 Go) et `legacy-1` (pve2, `.27`, 2 cœurs, 4 Go). Ajoute-les à l'inventaire dans un groupe `legacy` et un groupe `bastion`.
2. Pour `legacy-1`, n'autorise SSH **que depuis le bastion** :

```yaml
# ansible/host_vars/legacy-1.yml
base_ssh_allowed_networks:
  - 192.168.1.26/32
base_extra_tcp_ports: [8088]
```

3. Dis à Ansible de passer par le bastion :

```yaml
# ansible/group_vars/legacy.yml
ansible_ssh_common_args: "-o ProxyJump=sonny@192.168.1.26"
```

4. Un playbook `playbooks/legacy.yml` qui installe Docker et déploie le projet avec les images de GHCR :

```yaml
---
- name: Déployer liens sur le serveur legacy
  hosts: legacy
  become: true
  roles:
    - role: docker
      vars: { docker_users: [sonny] }
  tasks:
    - name: Dossier de l'application
      ansible.builtin.file: { path: /opt/liens, state: directory, mode: "0755" }

    - name: Fichier compose de production (images publiées, pas de build)
      ansible.builtin.template:
        src: ../templates/liens-compose.yaml.j2
        dest: /opt/liens/compose.yaml
        mode: "0644"

    - name: Démarrer
      community.docker.docker_compose_v2:
        project_src: /opt/liens
        pull: always
        state: present
```

Le modèle `templates/liens-compose.yaml.j2` reprend `compose.yaml`, en remplaçant chaque `build: ./xxx` par `image: ghcr.io/<toi>/liens-xxx:{{ liens_version }}`. La variable `liens_version` (une empreinte de commit) se passe au lancement :

```bash
ansible-playbook playbooks/legacy.yml -e liens_version=<sha-du-commit>
```

✅ Le projet tourne sur `legacy-1`, déployé **à travers le bastion**, et `ssh sonny@192.168.1.27` direct depuis la devbox est refusé (timeout).

---

## 💥 On casse

<details>
<summary>1. Redis tombe</summary>

- `docker compose stop redis` pendant que k6 tourne.
- Les redirections **continuent** (latence un peu plus haute : chaque requête va en base). La métrique `liens_cache_total{resultat="erreur"}` grimpe (`curl localhost:8000/metrics` dans le conteneur api).
- Leçon : le cache est une **optimisation**, pas une dépendance. C'est un choix d'architecture.

</details>

<details>
<summary>2. RabbitMQ tombe</summary>

- `docker compose stop rabbitmq` : les redirections marchent, mais les logs de l'API affichent `clic perdu`. Les compteurs n'augmentent plus.
- Redémarre RabbitMQ : les clics **pendant la coupure** sont définitivement perdus.
- Question pour le chapitre 23 : est-ce acceptable ? Sinon, quelles solutions (file locale de secours, *outbox pattern*…) ?

</details>

<details>
<summary>3. Le worker tombe</summary>

- `docker compose stop worker` : les clics **s'accumulent** dans la file (interface RabbitMQ, http://…:15672, onglet *Queues*). Rien n'est perdu.
- Redémarre : la file se vide, les compteurs rattrapent. C'est tout l'intérêt d'une file entre deux services.

</details>

<details>
<summary>4. Une migration qui casse l'ancienne version</summary>

- Imagine qu'une nouvelle version de l'API renomme la colonne `clics` en `nb_clics` et l'applique au démarrage. Pendant un déploiement progressif, l'**ancienne** version (qui tourne encore) et le **worker** cherchent `clics` : erreurs.
- La bonne méthode, **expand / contract** : 1) ajouter la nouvelle colonne, écrire dans les deux ; 2) migrer les lectures ; 3) supprimer l'ancienne colonne, plus tard. On l'appliquera avec les hooks Helm (chapitre 17).

</details>

---

## ❓ Questions de compréhension

1. Pourquoi toute la configuration passe-t-elle par des variables d'environnement ?
2. Que garantit l'acquittement (`Ack`) d'un message, et pourquoi un clic peut-il être compté deux fois ?
3. Pourquoi `/readyz` et `/healthz` sont-ils différents ?
4. Pourquoi étiqueter les images avec l'empreinte du commit plutôt que `latest` ?
5. À quoi sert un bastion ?

<details>
<summary>Réponses</summary>

1. La même image peut tourner dans tous les environnements (dev, prod) avec une configuration différente, et aucun secret n'est dans le code ni dans l'image.
2. Que le message ne sera supprimé de la file qu'une fois **entièrement** traité. Si le worker plante entre l'écriture et l'acquittement, le message est redonné : il est traité une seconde fois (« au moins une fois »).
3. `/healthz` dit si le processus vit (sinon : redémarrage) ; `/readyz` dit s'il peut servir (base joignable). Si la base tombe, on ne veut pas redémarrer tous les pods en boucle, juste arrêter de leur envoyer du trafic.
4. On sait exactement quel code tourne, on peut revenir à une version précise, et un même tag ne désigne jamais deux contenus différents.
5. À concentrer les accès d'administration en un seul point d'entrée, surveillé et durci, au lieu d'exposer SSH sur toutes les machines.

</details>

## 📝 Journal

Le schéma de « liens » avec tes mots, ce qui se passe quand chaque composant tombe, les résultats de k6 (requêtes/s, p95).

## 📚 Doc officielle

- The Twelve-Factor App (en français) : https://12factor.net/fr/
- FastAPI : https://fastapi.tiangolo.com · psycopg 3 : https://www.psycopg.org/psycopg3/docs/
- RabbitMQ — tutoriels et acquittements : https://www.rabbitmq.com/tutorials · https://www.rabbitmq.com/docs/confirms
- Go — amqp091 : https://github.com/rabbitmq/amqp091-go · driver MongoDB : https://www.mongodb.com/docs/drivers/go/current/
- Next.js — sortie standalone : https://nextjs.org/docs/app/api-reference/config/next-config-js/output
- k6 : https://grafana.com/docs/k6/latest/
- GitHub Actions — build-push-action : https://github.com/docker/build-push-action
