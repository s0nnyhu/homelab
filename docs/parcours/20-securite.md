# 20 — Secrets et sécurité (DevSecOps)

> **Machines** : cluster k8s, devbox · **Durée** : 15–20 h · **Prérequis** : 16, 19 · **Piste** : 🏢 miroir (Vault + External Secrets) + 🅱 marché (SOPS, chaîne logicielle, SAST/DAST)

## 🎯 Objectif

1. **Plus aucun secret** en clair dans Git ni créé à la main dans le cluster : **Vault** + **External Secrets Operator** (le modèle de l'entreprise), et **SOPS** pour les secrets d'amorçage.
2. Une **chaîne logicielle sécurisée** : analyse du code (SAST), des dépendances et des images (Trivy), inventaire (SBOM), **signature** des images, et refus des images non signées dans le cluster.
3. Un cluster **durci** : Pod Security, NetworkPolicies, audit CIS.

---

## 🧠 Les notions

### Pourquoi un Secret Kubernetes ne suffit pas

Un `Secret` est seulement **encodé en base64** (chapitre 07) : quiconque peut le lire peut le décoder, il est stocké en clair dans etcd (sauf chiffrement au repos), et on ne peut pas le mettre dans Git. Il faut une **source de vérité** sécurisée pour les secrets.

### Vault

**HashiCorp Vault** est un coffre-fort à secrets :

| Notion | Rôle |
|---|---|
| **Moteur de secrets** (*secrets engine*) | une façon de stocker ou générer des secrets : **KV v2** (clé-valeur versionné), **database** (génère des identifiants **temporaires** de base de données), **PKI** (émet des certificats)… |
| **Méthode d'authentification** (*auth method*) | comment un client prouve son identité : **Kubernetes** (un pod présente le jeton de son ServiceAccount), **OIDC** (un humain via Keycloak), **AppRole** (une machine hors cluster : Ansible, CI) |
| **Politique** (*policy*) | ce qu'une identité a le droit de lire/écrire, chemin par chemin |
| **Seal / unseal** | au démarrage, Vault est **scellé** : ses données sont chiffrées et il ne peut pas les lire. Il faut des **clés de descellement** (méthode de Shamir : 3 clés sur 5, par exemple) pour l'ouvrir |
| **Audit** | journal de **chaque** accès |

### External Secrets Operator (ESO)

**ESO** fait le lien entre Vault et Kubernetes :

```
 Vault  (kv/liens/dev : database-password = …)
   ▲  ESO s'authentifie avec son ServiceAccount (auth Kubernetes)
   │
 ClusterSecretStore « vault »      ← où et comment lire
 ExternalSecret « liens-urls »     ← quoi lire, et quel Secret Kubernetes créer
   │
   ▼
 Secret Kubernetes « liens-urls »  ← créé et rafraîchi automatiquement par ESO
   │
 les pods l'utilisent normalement
```

> 🏢 **Dans l'entreprise** : exactement ce modèle. Les charts Tekton ont un dossier `templates/external-secrets/` : des `ExternalSecret` qui tirent les secrets de Vault. Les humains s'authentifient en OIDC, les machines en AppRole.

### SOPS

**SOPS** (CNCF) chiffre les **valeurs** d'un fichier YAML/JSON (pas les clés), avec une clé **age** (ou une clé cloud KMS). Le fichier chiffré **peut aller dans Git**.

```yaml
# secret.enc.yaml (dans Git)
vault_unseal_hint: ENC[AES256_GCM,data:9fK2…,type:str]
sops:
  age:
    - recipient: age1qz…
```

Usage typique : les secrets **d'amorçage**, ceux dont on a besoin **avant** que Vault existe (le jeton k3s, les identifiants de Garage…).

### La chaîne logicielle (*supply chain*)

```
 code ──▶ SAST (Semgrep) ──▶ dépendances (Trivy fs) ──▶ build ──▶ image ──▶ scan (Trivy image)
                                                                    │
                                                         SBOM (Syft) + signature (cosign)
                                                                    │
                                                                    ▼
 cluster : Kyverno vérifie la signature à l'admission ──▶ image non signée = REFUSÉE
 en production : DAST (OWASP ZAP) attaque l'appli qui tourne
```

| Sigle | Ce que c'est | Outil gratuit |
|---|---|---|
| **SAST** | analyse **statique** du code source (injections, mauvaises pratiques) | Semgrep (édition communautaire) |
| **SCA** | analyse des **dépendances** (bibliothèques vulnérables) | Trivy (`trivy fs`) |
| **SBOM** | inventaire de **tout** ce que contient une image (paquets, versions) | Syft |
| **Signature** | prouver **qui** a construit l'image et qu'elle n'a pas été modifiée | cosign (Sigstore) |
| **DAST** | analyse **dynamique** : attaquer l'appli qui tourne | OWASP ZAP |

---

## 🛠️ Pas à pas

### Étape 1 — Vault en haute disponibilité

```bash
helm repo add hashicorp https://helm.releases.hashicorp.com && helm repo update
mkdir -p ~/homelab/k8s/plateforme/vault
cat > ~/homelab/k8s/plateforme/vault/values.yaml <<'EOF'
server:
  ha:
    enabled: true
    replicas: 3
    raft:
      enabled: true            # stockage intégré, répliqué entre les 3 pods (consensus Raft)
      setNodeId: true
  dataStorage:
    storageClass: longhorn
    size: 2Gi
  auditStorage:
    enabled: true
    storageClass: longhorn
ui:
  enabled: true
injector:
  enabled: false               # on utilise ESO, pas l'injecteur
EOF
helm install vault hashicorp/vault -n vault --create-namespace -f ~/homelab/k8s/plateforme/vault/values.yaml
kubectl -n vault get pods            # vault-0..2 : Running mais 0/1 Ready (scellés)
```

> 💡 Vault utilise **Raft**, un algorithme de consensus : comme etcd et le quorum Proxmox, il lui faut une **majorité** de membres (2 sur 3).

**Initialiser et desceller** (une seule fois) :

```bash
kubectl -n vault exec vault-0 -- vault operator init -key-shares=5 -key-threshold=3 -format=json > /tmp/vault-init.json
jq -r '.unseal_keys_b64[]' /tmp/vault-init.json      # 5 clés de descellement
jq -r '.root_token' /tmp/vault-init.json             # le jeton root
```

> ⚠️ **Range immédiatement** les 5 clés et le jeton root dans ton gestionnaire de mots de passe (ou chiffre le fichier avec SOPS, étape 4), puis supprime `/tmp/vault-init.json`. Sans 3 de ces clés, les données de Vault sont **définitivement perdues** au prochain redémarrage.

```bash
for pod in vault-0 vault-1 vault-2; do
  [ "$pod" != vault-0 ] && kubectl -n vault exec $pod -- vault operator raft join http://vault-0.vault-internal:8200
  for i in 0 1 2; do
    kubectl -n vault exec $pod -- vault operator unseal "$(jq -r ".unseal_keys_b64[$i]" /tmp/vault-init.json)"
  done
done
kubectl -n vault get pods       # 3 pods 1/1 Ready
```

Expose l'interface (`vault.admin.k8s.lab.home.arpa`, Service `vault-ui` port 8200) et installe la CLI sur la devbox (`sudo apt install vault`, dépôt HashiCorp du chapitre 09) :

```bash
export VAULT_ADDR=https://vault.admin.k8s.lab.home.arpa
vault login            # jeton root (uniquement pour la configuration initiale)
vault status
```

### Étape 2 — Configurer Vault

```bash
# Un moteur KV v2 pour les secrets applicatifs
vault secrets enable -path=kv kv-v2
vault kv put kv/liens/dev postgres-password="$(openssl rand -hex 16)" rabbitmq-password="$(openssl rand -hex 16)"
vault kv get kv/liens/dev

# L'authentification Kubernetes : Vault vérifie les jetons de ServiceAccount auprès de l'API
vault auth enable kubernetes
vault write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443

# Une politique : lecture seule sur kv/liens/*
vault policy write liens-lecture - <<'EOF'
path "kv/data/liens/*" {
  capabilities = ["read"]
}
EOF

# Un rôle : le ServiceAccount "external-secrets" peut obtenir la politique liens-lecture
vault write auth/kubernetes/role/eso \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=liens-lecture \
  ttl=1h
```

> 💡 Note le chemin de politique `kv/data/liens/*` : avec KV v2, les données sont sous `data/` (et l'historique sous `metadata/`). C'est une source d'erreur classique.

### Étape 3 — External Secrets Operator

```bash
helm repo add external-secrets https://charts.external-secrets.io && helm repo update
helm install external-secrets external-secrets/external-secrets -n external-secrets --create-namespace
cat <<'EOF' | kubectl apply -f -
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: vault
spec:
  provider:
    vault:
      server: http://vault.vault.svc:8200
      path: kv
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes
          role: eso
          serviceAccountRef:
            name: external-secrets
            namespace: external-secrets
EOF
kubectl get clustersecretstore vault      # STATUS: Valid
```

> 💡 Vérifie la version d'API d'ESO (`v1` ou `v1beta1`) avec `kubectl api-resources | grep external`.

Remplace le Secret `liens-urls` créé à la main au chapitre 17 :

```yaml
# deploiements/liens-dev/secrets.yaml (versionné dans Git : il ne contient AUCUN secret)
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: liens-urls
  namespace: liens-dev
spec:
  refreshInterval: 5m
  secretStoreRef: { kind: ClusterSecretStore, name: vault }
  target:
    name: liens-urls
    template:
      data:
        database-url: "postgresql://liens:{{ .pg }}@postgres:5432/liens"
        rabbitmq-url: "amqp://liens:{{ .rmq }}@rabbitmq:5672/"
        mongo-url: "mongodb://mongo:27017"
  data:
    - { secretKey: pg,  remoteRef: { key: liens/dev, property: postgres-password } }
    - { secretKey: rmq, remoteRef: { key: liens/dev, property: rabbitmq-password } }
```

✅ `kubectl -n liens-dev get externalsecret liens-urls` → `SecretSynced`. Fais pareil pour le Secret des dépendances (`liens-deps`), et ajoute ces fichiers aux Applications Argo CD.

**Rotation** : `vault kv put kv/liens/dev postgres-password=…` → au plus 5 minutes plus tard, le Secret Kubernetes change. Mais les pods ne relisent pas une variable d'environnement : il faut les redémarrer (ou utiliser **Reloader**, un petit contrôleur gratuit qui redémarre les pods quand leur Secret change). Pour Postgres, il faut aussi changer le mot de passe **dans la base** : c'est ce que fait automatiquement le moteur **database** de Vault (identifiants temporaires) — un excellent exercice d'approfondissement.

### Étape 4 — SOPS pour les secrets d'amorçage

```bash
# Sur la devbox
sudo apt install -y age
V=$(curl -s https://api.github.com/repos/getsops/sops/releases/latest | jq -r .tag_name)
curl -Lo /tmp/sops "https://github.com/getsops/sops/releases/download/${V}/sops-${V}.linux.amd64"
sudo install /tmp/sops /usr/local/bin/sops

mkdir -p ~/.config/sops/age
age-keygen -o ~/.config/sops/age/keys.txt
grep "public key" ~/.config/sops/age/keys.txt
```

> ⚠️ La clé **privée** age (`keys.txt`) doit être sauvegardée **hors du lab** (gestionnaire de mots de passe). Sans elle, plus aucun fichier chiffré n'est lisible.

```bash
cat > ~/homelab/.sops.yaml <<'EOF'
creation_rules:
  - path_regex: secrets/.*\.yaml$
    age: age1COLLE-ICI-TA-CLE-PUBLIQUE
EOF
mkdir -p ~/homelab/secrets
cat > ~/homelab/secrets/amorcage.yaml <<'EOF'
garage_access_key: GK...
garage_secret_key: ...
vault_unseal_keys:
  - ...
EOF
cd ~/homelab && sops --encrypt --in-place secrets/amorcage.yaml
cat secrets/amorcage.yaml          # valeurs chiffrées, clés lisibles
sops secrets/amorcage.yaml         # ouvre l'éditeur avec les valeurs déchiffrées
```

✅ Ce fichier peut aller dans Git. Retire `secrets/` du `.gitignore` s'il y est, et vérifie que **gitleaks** ne le signale pas (les valeurs sont chiffrées).

Ansible sait lire des fichiers SOPS (collection `community.sops`) : remplace progressivement Ansible Vault par SOPS pour avoir **un seul** système. Rédige `docs/adr/0009-vault-et-sops.md` : qui fait quoi.

### Étape 5 — Un registre authentifié

Zot accepte une authentification `htpasswd`. Dans le rôle `socle` :

```bash
# Sur la devbox : générer les identifiants (stocke-les dans Vault : kv/plateforme/registre)
docker run --rm httpd:2 htpasswd -Bbn ci "$(openssl rand -hex 16)"
```

Ajoute le fichier `htpasswd` au rôle, et dans `zot-config.json` :

```json
"http": {
  "address": "0.0.0.0", "port": "5000",
  "auth": { "htpasswd": { "path": "/etc/zot/htpasswd" } },
  "accessControl": {
    "repositories": { "**": { "anonymousPolicy": ["read"], "policies": [{ "users": ["ci"], "actions": ["read", "create", "update", "delete"] }] } }
  }
}
```

Lecture anonyme (les nœuds tirent les images sans identifiants), écriture réservée à `ci`. Mets à jour Kaniko (Secret `docker-config` monté dans `/kaniko/.docker/config.json`) et GitLab/GitHub en conséquence.

### Étape 6 — La chaîne logicielle dans la CI

Ajoute ces étapes au workflow de construction des images (chapitre 14 / 19) :

```yaml
      # SAST : analyse du code source
      - name: Semgrep
        run: |
          pip install semgrep
          semgrep scan --config auto --error apps/liens/${{ matrix.service }}

      # SCA : dépendances vulnérables
      - name: Trivy (dépendances)
        uses: aquasecurity/trivy-action@0.28.0
        with:
          scan-type: fs
          scan-ref: apps/liens/${{ matrix.service }}
          severity: CRITICAL,HIGH
          exit-code: "1"
          ignore-unfixed: true

      # ... build et push de l'image (inchangé) ...

      # SBOM : l'inventaire de l'image, joint en artefact
      - name: Syft
        uses: anchore/sbom-action@v0
        with:
          image: ghcr.io/${{ github.repository_owner }}/liens-${{ matrix.service }}:${{ github.sha }}
          format: spdx-json
          output-file: sbom-${{ matrix.service }}.spdx.json

      # Signature : cosign, avec une paire de clés stockée dans les secrets GitHub
      - uses: sigstore/cosign-installer@v3
      - name: Signer l'image
        env:
          COSIGN_KEY: ${{ secrets.COSIGN_PRIVATE_KEY }}
          COSIGN_PASSWORD: ${{ secrets.COSIGN_PASSWORD }}
        run: |
          IMAGE=ghcr.io/${{ github.repository_owner }}/liens-${{ matrix.service }}
          DIGEST=$(docker buildx imagetools inspect $IMAGE:${{ github.sha }} --format '{{json .Manifest.Digest}}' | tr -d '"')
          cosign sign --yes --key env://COSIGN_KEY $IMAGE@$DIGEST
          cosign attest --yes --key env://COSIGN_KEY --type spdxjson --predicate sbom-${{ matrix.service }}.spdx.json $IMAGE@$DIGEST
```

Générer la paire de clés (une fois) :

```bash
# Sur la devbox
cosign generate-key-pair                 # crée cosign.key (privée, chiffrée) et cosign.pub (publique)
gh secret set COSIGN_PRIVATE_KEY < cosign.key
gh secret set COSIGN_PASSWORD            # le mot de passe choisi
mv cosign.pub ~/homelab/docs/pki/cosign.pub && rm cosign.key
```

> 💡 On signe le **digest** (`@sha256:…`), jamais un tag : un tag peut être déplacé, un digest non. Il existe aussi une signature **sans clé** (*keyless*, via l'OIDC de GitHub et le journal public Rekor) : à essayer ensuite.

```bash
# Vérifier une signature
cosign verify --key ~/homelab/docs/pki/cosign.pub ghcr.io/<toi>/liens-api:<sha>
```

### Étape 7 — Refuser les images non signées (Kyverno)

```yaml
# k8s/plateforme/kyverno/verifier-signatures.yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: images-signees
spec:
  validationFailureAction: Enforce
  webhookTimeoutSeconds: 30
  rules:
    - name: verifier-cosign
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [liens-prod]
      verifyImages:
        - imageReferences: ["ghcr.io/<TON-PSEUDO>/liens-*"]
          mutateDigest: true              # remplace le tag par le digest vérifié
          attestors:
            - entries:
                - keys:
                    publicKeys: |
                      COLLE-ICI-LE-CONTENU-DE-cosign.pub
```

✅ Un pod `liens-prod` avec une image non signée est **refusé** à l'admission, avec un message clair.

### Étape 8 — Durcir le cluster

**Pod Security Admission** (intégré à Kubernetes) : trois niveaux, `privileged`, `baseline`, `restricted`, appliqués par **label de namespace** :

```bash
kubectl label namespace liens-prod pod-security.kubernetes.io/enforce=restricted
kubectl label namespace liens-dev  pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/warn=restricted
```

Le chart `commun` (chapitre 17) applique déjà `runAsNonRoot`, `drop: [ALL]`, `seccompProfile` : les pods passent. Essaie un `kubectl run test --image=nginx -n liens-prod` : refusé (root, capacités).

**NetworkPolicies « tout refuser par défaut »**, puis autorisations explicites :

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: tout-refuser, namespace: liens-prod }
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: api-depuis-gateway-et-web, namespace: liens-prod }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: liens-api } }
  ingress:
    - from:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: gateways } }
        - podSelector: { matchLabels: { app.kubernetes.io/name: liens-web } }
      ports: [{ port: 8000 }]
```

Écris les règles pour chaque flux du schéma du chapitre 14 (api → postgres, redis, rabbitmq ; worker → rabbitmq, mongo, postgres…), et vérifie avec **Hubble** qu'aucun flux légitime n'est refusé.

**Audit CIS avec kube-bench** :

```bash
kubectl apply -f https://raw.githubusercontent.com/aquasecurity/kube-bench/main/job.yaml
kubectl logs job/kube-bench | less
```

Corrige au moins cinq points signalés `[FAIL]` (ou justifie dans un ADR pourquoi tu ne le fais pas : certains ne s'appliquent pas à k3s).

### Étape 9 — DAST avec OWASP ZAP

```bash
# Sur la devbox : une analyse de base de l'appli en dev (non intrusive)
docker run --rm -v /etc/ssl/certs:/etc/ssl/certs:ro ghcr.io/zaproxy/zaproxy:stable \
  zap-baseline.py -t https://liens.k8s.lab.home.arpa -r rapport.html
```

Lis le rapport : en-têtes de sécurité manquants (`Content-Security-Policy`, `X-Content-Type-Options`…), cookies… Corrige ce qui est pertinent (dans Next.js ou au niveau de la Gateway), et ajoute l'analyse dans un pipeline planifié.

> ⚠️ N'utilise ZAP **que sur tes propres applis**. Analyser un site sans autorisation est illégal.

---

## 💥 On casse

<details>
<summary>1. Vault redémarre et reste scellé</summary>

- `kubectl -n vault delete pod vault-0 vault-1 vault-2`
- Les pods redémarrent **scellés** (`0/1 Ready`). ESO ne peut plus lire : `kubectl get externalsecret -A` → erreurs. **Les Secrets déjà créés restent** : les applis continuent de tourner.
- Descelle avec 3 clés. Écris `docs/runbooks/vault-scelle.md`. Piste d'amélioration : le **descellement automatique** (*auto-unseal*) via un KMS ou un autre Vault.

</details>

<details>
<summary>2. Le jeton d'ESO révoqué</summary>

- `vault write auth/kubernetes/role/eso … policies=default` (politique sans droits).
- `kubectl describe externalsecret liens-urls -n liens-dev` → `permission denied`. Remets la bonne politique.

</details>

<details>
<summary>3. Une image non signée en prod</summary>

- Pousse une image construite à la main (sans signature) et mets son tag dans `liens-prod`.
- Argo CD tente de synchroniser ; Kyverno refuse les pods ; l'ancienne version continue de tourner. Le message d'erreur est visible dans Argo CD.

</details>

<details>
<summary>4. Une CVE critique sur l'image de base</summary>

- Simule : force Trivy à échouer sur une CVE donnée, ou utilise une vieille image de base (`python:3.9-slim` d'il y a deux ans).
- Combien de temps pour : détecter (CI ou scan planifié), reconstruire **toutes** les images concernées, les déployer ? Le SBOM te dit **quelles** images contiennent le paquet vulnérable. Note le temps : c'est un indicateur réel de maturité.

</details>

---

## ❓ Questions de compréhension

1. Pourquoi un Secret Kubernetes n'est-il pas « secret » ?
2. Que se passe-t-il pour les applis quand Vault est scellé ?
3. Pourquoi SOPS **et** Vault, plutôt que l'un des deux ?
4. Pourquoi signer le digest plutôt que le tag ?
5. Que protège une signature cosign, et que ne protège-t-elle pas ?
6. Différence entre SAST, SCA et DAST ?

<details>
<summary>Réponses</summary>

1. Il est seulement encodé en base64, stocké en clair dans etcd par défaut, et lisible par quiconque a le droit `get secrets` dans le namespace.
2. Elles continuent de tourner avec les Secrets déjà synchronisés ; seules la création et la rotation de secrets sont bloquées jusqu'au descellement.
3. Vault ne peut pas stocker les secrets nécessaires à son **propre** démarrage (amorçage) ; SOPS couvre ces secrets-là dans Git, Vault couvre le reste avec des accès contrôlés, audités, et des secrets dynamiques.
4. Un tag peut être déplacé vers une autre image ; le digest désigne un contenu immuable. Signer un tag ne prouverait rien sur ce qui sera tiré demain.
5. Elle prouve que l'image a été signée par le détenteur de la clé (ta CI) et n'a pas été modifiée depuis. Elle ne prouve pas que le code est **sûr** : une image signée peut contenir une faille ou une dépendance piégée.
6. SAST : analyse du **code source** sans l'exécuter. SCA : analyse des **dépendances** connues comme vulnérables. DAST : attaque de l'appli **qui tourne**, comme un attaquant de l'extérieur.

</details>

## 📝 Journal

Le schéma Vault → ESO → Secret → pod, la chaîne logicielle complète, ce que tu as corrigé avec kube-bench et ZAP.

## 📚 Doc officielle

- Vault : https://developer.hashicorp.com/vault/docs (Kubernetes auth, KV v2, Raft, Seal/Unseal)
- Vault sur Kubernetes (Helm) : https://developer.hashicorp.com/vault/docs/platform/k8s/helm
- External Secrets Operator : https://external-secrets.io
- SOPS : https://getsops.io · age : https://github.com/FiloSottile/age
- Trivy : https://trivy.dev · Syft : https://github.com/anchore/syft · cosign : https://docs.sigstore.dev
- Kyverno — vérification d'images : https://kyverno.io/docs/writing-policies/verify-images/
- Pod Security Standards : https://kubernetes.io/docs/concepts/security/pod-security-standards/
- kube-bench : https://github.com/aquasecurity/kube-bench · OWASP ZAP : https://www.zaproxy.org/docs/
- Semgrep : https://semgrep.dev/docs/
