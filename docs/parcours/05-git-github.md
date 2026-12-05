# 05 — Git et GitHub comme en entreprise

> **Machines** : devbox, Mac · **Durée** : 5–6 h · **Prérequis** : 02 · **Faisable sans le Geekom** ✅

## 🎯 Objectif

Créer le dépôt **`homelab`**, qui contiendra tout le lab (code, configuration, documentation), et le faire fonctionner **comme dans une équipe** dès le premier commit :
- on ne pousse jamais directement sur `main` : tout passe par une **Pull Request** ;
- des **vérifications automatiques** avant chaque commit (pre-commit) et sur chaque PR (GitHub Actions) ;
- **aucun secret** ne peut atteindre GitHub ;
- les dépendances se mettent à jour toutes seules (**Renovate**).

---

## 🧠 Les notions

### Comment Git stocke ton travail

Git n'enregistre pas des « différences » : chaque **commit** est une **photo complète** du projet, plus un lien vers le commit parent.

```
   A ◀── B ◀── C ◀── D        ← main
               ▲
               └── E ◀── F    ← ma-branche
                         ▲
                        HEAD   (là où tu es)
```

- Un **commit** = une photo + un message + un auteur + le(s) parent(s), identifié par une empreinte (`a3f9c21…`).
- Une **branche** n'est qu'une **étiquette** qui pointe vers un commit. Créer une branche ne copie rien.
- **HEAD** = « où je suis maintenant ».
- Les trois zones :

```
répertoire de travail ──git add──▶ index (staging) ──git commit──▶ historique
   (tes fichiers)                  (ce qui ira dans                (les commits)
                                    le prochain commit)
```

### Merge ou rebase ?

Deux façons d'intégrer `ma-branche` dans `main` quand les deux ont avancé :

```
merge :                          rebase puis merge (historique linéaire) :
A─B─C─D───────M   main           A─B─C─D─E'─F'   main
     └─E─F───┘                   (E et F sont « rejoués » au-dessus de D)
```

- **merge** : crée un commit de fusion `M`. Fidèle à l'histoire réelle, mais l'historique devient touffu.
- **rebase** : réécrit `E` et `F` au-dessus de `D` (nouvelles empreintes `E'`, `F'`). Historique linéaire, lisible.

> ⚠️ **Règle** : on ne rebase **jamais** une branche que d'autres personnes utilisent (on réécrit des commits qu'ils ont déjà). Sur **ta** branche de travail, c'est parfait.

### Le flux de travail : *trunk-based*

On utilise une seule branche durable, `main`, et des **branches courtes** (quelques heures à quelques jours) :

```
1. git switch -c feat/devbox-nftables     ← une branche par sujet
2. commits…
3. git push → Pull Request sur GitHub
4. la CI vérifie, tu relis
5. fusion dans main, la branche est supprimée
```

### Conventional Commits

Un format de message de commit lisible par les humains **et** les outils :

```
type(portée optionnelle): description courte à l'impératif

feat(devbox): ajoute le pare-feu nftables
fix(ci): corrige le chemin du workflow lint
docs(adr): ADR 0001 sur le type de CPU
chore(deps): met à jour gitleaks
```

| Type | Usage |
|---|---|
| `feat` | nouvelle fonctionnalité |
| `fix` | correction |
| `docs` | documentation |
| `chore` | maintenance, dépendances |
| `refactor` | réorganisation sans changement de comportement |
| `ci` | pipelines |

### pre-commit, gitleaks, GitHub Actions, Renovate

| Outil | Quand | Rôle |
|---|---|---|
| **pre-commit** | avant chaque `git commit`, sur ta machine | lance des vérifications (YAML valide, espaces en trop, scripts shell…) |
| **gitleaks** | dans pre-commit **et** dans la CI | détecte les secrets (clés, mots de passe, tokens) |
| **GitHub Actions** | sur chaque push / PR, sur les serveurs de GitHub | relance les vérifications : on ne peut pas les contourner |
| **Renovate** | en continu | ouvre des PR quand une dépendance a une nouvelle version |

> 🏢 **Dans l'entreprise** : la forge est **Gitea** (auto-hébergée) et la CI **Tekton**. Les principes sont identiques : PR, revue, statuts de commit, CI obligatoire. On utilise GitHub ici parce qu'il est gratuit, très demandé sur le marché, et qu'un dépôt public sert de vitrine. On montera une forge Gitea/Forgejo au chapitre 13 et Tekton au chapitre 18.

---

## 🛠️ Pas à pas

### Étape 1 — Configurer Git sur la devbox

Le dépôt vivra **sur la devbox** (c'est elle qui lancera Terraform, Ansible, kubectl). Pour éditer confortablement depuis le Mac, utilise l'extension **Remote - SSH** de VS Code (gratuite) : elle ouvre les fichiers de la devbox comme s'ils étaient locaux.

```bash
# Sur la devbox
git config --global user.name "Ton Nom"
git config --global user.email "ton-adresse@exemple.com"   # l'adresse de ton compte GitHub
git config --global init.defaultBranch main
git config --global pull.rebase true          # git pull fait un rebase plutôt qu'un merge
git config --global rebase.autoStash true     # met de côté les modifs non commitées pendant un rebase
git config --global core.editor vim           # ou nano
git config --global --list
```

> 💡 Si tu ne veux pas exposer ton adresse personnelle, GitHub fournit une adresse anonyme du type `12345+pseudo@users.noreply.github.com` (paramètres GitHub → *Emails*).

### Étape 2 — Installer GitHub CLI et s'authentifier

```bash
# Sur la devbox : ajouter le dépôt officiel de GitHub CLI
sudo mkdir -p -m 755 /etc/apt/keyrings
wget -qO- https://cli.github.com/packages/githubcli-archive-keyring.gpg \
  | sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null
sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
  | sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null
sudo apt update && sudo apt install -y gh
```

Ce qu'on vient de faire (c'est la **méthode standard** pour ajouter un dépôt de paquets tiers sur Debian/Ubuntu, on la reverra souvent) :
1. télécharger la **clé de signature** du dépôt dans `/etc/apt/keyrings/` ;
2. déclarer le dépôt dans `/etc/apt/sources.list.d/`, en précisant **quelle clé** doit avoir signé ses paquets (`signed-by`) ;
3. `apt update` puis installer.

```bash
# Sur la devbox : connexion à GitHub (choisis HTTPS ou SSH ; SSH conseillé)
gh auth login
```

Suis les questions : *GitHub.com* → *SSH* → *Generate a new SSH key* (gh crée une clé pour la devbox et l'ajoute à ton compte) → *Login with a web browser* (ouvre le lien sur le Mac et colle le code affiché).

```bash
# Sur la devbox
gh auth status
ssh -T git@github.com      # "Hi <pseudo>! You've successfully authenticated"
```

### Étape 3 — Créer le dépôt et sa structure

```bash
# Sur la devbox
mkdir -p ~/homelab && cd ~/homelab
git init
mkdir -p docs/{adr,journal,runbooks,postmortems,procedures,fiches} \
         packer terraform ansible k8s apps scripts .github/workflows
touch packer/.gitkeep terraform/.gitkeep ansible/.gitkeep k8s/.gitkeep apps/.gitkeep
```

> 💡 Git ne suit pas les dossiers vides : le fichier `.gitkeep` (une convention, pas une fonctionnalité de Git) permet de garder la structure.

Récupérer les documents déjà écrits (ADR 0001, journal, procédure, script) :

```bash
# Sur le Mac
scp -r ~/dev/proxmox/homelab/docs/* devbox:~/homelab/docs/
scp -r ~/dev/proxmox/parcours devbox:~/homelab/docs/parcours
```

```bash
# Sur la devbox
cp ~/scripts/check-lab.sh ~/homelab/scripts/
```

Le fichier `.gitignore` (ce que Git doit ignorer) :

```bash
# Sur la devbox
cat > ~/homelab/.gitignore <<'EOF'
# Secrets et environnements locaux
.env
.envrc
*.pem
*.key
secrets/

# Terraform / OpenTofu
.terraform/
*.tfstate
*.tfstate.*
*.tfplan
crash.log

# Divers
.DS_Store
*.swp
EOF
```

Un `README.md` minimal :

```bash
# Sur la devbox
cat > ~/homelab/README.md <<'EOF'
# homelab

Mon lab DevOps / SRE sur deux mini PC Proxmox.

- `docs/` — journal, décisions (ADR), procédures, runbooks
- `packer/` `terraform/` `ansible/` — l'infrastructure par le code
- `k8s/` — Kubernetes
- `apps/` — le projet fil rouge
EOF
```

> ⚠️ **Confidentialité** : ce dépôt sera **public**. Avant le premier commit, vérifie qu'aucun fichier ne contient de nom, domaine, chemin ou détail interne à ton entreprise :
> ```bash
> grep -rniE "nom-de-l-entreprise|domaine-interne" ~/homelab || echo "rien trouvé"
> ```

### Étape 4 — Premier commit

```bash
# Sur la devbox
cd ~/homelab
git status                 # fichiers non suivis en rouge
git add .
git status                 # fichiers prêts à être commités, en vert
git commit -m "chore: structure initiale du dépôt homelab"
git log --oneline
```

### Étape 5 — Publier sur GitHub

```bash
# Sur la devbox : crée le dépôt public sur GitHub, l'associe comme "origin" et pousse
gh repo create homelab --public --source=. --remote=origin --push
gh repo view --web           # affiche l'URL (ouvre-la sur le Mac)
```

### Étape 6 — pre-commit et gitleaks

**pre-commit** est un outil Python ; on l'installe avec **pipx** (qui isole chaque outil Python dans son propre environnement, sans polluer le système) :

```bash
# Sur la devbox
sudo apt install -y pipx
pipx ensurepath && source ~/.bashrc
pipx install pre-commit
pre-commit --version
```

La configuration, à la racine du dépôt :

```bash
# Sur la devbox
cat > ~/homelab/.pre-commit-config.yaml <<'EOF'
repos:
  - repo: https://github.com/pre-commit/pre-commit-hooks
    rev: v5.0.0
    hooks:
      - id: trailing-whitespace        # espaces en fin de ligne
      - id: end-of-file-fixer          # une ligne vide en fin de fichier
      - id: check-yaml                 # YAML valide
        args: [--allow-multiple-documents]
      - id: check-added-large-files    # pas de fichier énorme par erreur
      - id: check-merge-conflict       # pas de marqueurs <<<<<<< oubliés
      - id: detect-private-key         # pas de clé privée

  - repo: https://github.com/gitleaks/gitleaks
    rev: v8.21.2
    hooks:
      - id: gitleaks                   # détection de secrets

  - repo: https://github.com/shellcheck-py/shellcheck-py
    rev: v0.10.0.1
    hooks:
      - id: shellcheck                 # analyse des scripts shell
EOF
```

```bash
# Sur la devbox
cd ~/homelab
pre-commit autoupdate        # met chaque "rev" à la dernière version disponible
pre-commit install           # installe le crochet .git/hooks/pre-commit
pre-commit run --all-files   # lance tout une première fois
```

✅ Certaines vérifications vont « échouer » en **corrigeant** des fichiers (espaces en fin de ligne…). C'est normal : relance `pre-commit run --all-files` jusqu'à ce que tout soit `Passed`.

> 💡 `pre-commit autoupdate` est la bonne habitude : les numéros de version écrits dans ce cours vieilliront ; la commande prend toujours la dernière.

### Étape 7 — Travailler par branche et Pull Request

À partir de maintenant, **plus jamais de commit direct sur `main`**.

```bash
# Sur la devbox
git switch -c ci/pre-commit
git add .pre-commit-config.yaml
git add -u                   # les fichiers modifiés par pre-commit
git commit -m "ci: ajoute pre-commit avec gitleaks et shellcheck"
git push -u origin ci/pre-commit     # -u : relie la branche locale à la branche distante
gh pr create --fill                  # --fill : titre et description tirés du commit
gh pr view --web
```

Sur GitHub, regarde l'onglet **Files changed** de la PR, relis-toi, puis fusionne :

```bash
# Sur la devbox
gh pr merge --squash --delete-branch    # squash : la PR devient un seul commit sur main
git switch main && git pull
```

### Étape 8 — La CI avec GitHub Actions

Un **workflow** est un fichier YAML dans `.github/workflows/`. Il décrit **quand** se déclencher, et quels **jobs** exécuter, chacun composé d'**étapes** (*steps*), sur une machine fournie par GitHub (un **runner**).

```bash
# Sur la devbox
git switch -c ci/workflow-lint
cat > ~/homelab/.github/workflows/lint.yml <<'EOF'
name: lint

on:
  pull_request:          # à chaque PR
  push:
    branches: [main]     # et à chaque push sur main

permissions:
  contents: read         # le workflow n'a besoin que de lire le code

jobs:
  pre-commit:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0             # tout l'historique (gitleaks en a besoin)
      - uses: actions/setup-python@v5
        with:
          python-version: "3.12"
      - uses: pre-commit/action@v3.0.1
EOF
git add .github/workflows/lint.yml
git commit -m "ci: workflow lint sur chaque PR"
git push -u origin ci/workflow-lint
gh pr create --fill
gh pr checks --watch        # suivre l'exécution de la CI en direct
```

| Élément | Rôle |
|---|---|
| `on:` | les déclencheurs |
| `permissions:` | les droits du jeton du workflow — **toujours le minimum** |
| `runs-on: ubuntu-latest` | une VM Ubuntu fournie par GitHub, détruite après le job |
| `uses: actions/checkout@v4` | une **action** réutilisable (ici : récupérer le code) |

✅ Le check `lint / pre-commit` passe au vert. Fusionne la PR.

### Étape 9 — Protéger `main`

Sur GitHub : **Settings → Rules → Rulesets → New branch ruleset** :
- *Ruleset name* : `protection-main` ; *Enforcement status* : **Active** ;
- *Target branches* : **Include default branch** ;
- cocher **Restrict deletions**, **Require linear history**, **Block force pushes** ;
- cocher **Require a pull request before merging** (0 approbation requise : tu es seul) ;
- cocher **Require status checks to pass** → ajouter `pre-commit` ;
- enregistrer.

✅ Vérification :

```bash
# Sur la devbox : tenter un push direct sur main
git switch main
echo "test" >> README.md && git commit -am "test: push direct"
git push          # refusé : "Changes must be made through a pull request"
git reset --hard origin/main    # annuler ce commit local
```

### Étape 10 — Renovate

1. Va sur https://github.com/apps/renovate → **Install** → choisis **Only select repositories** → `homelab`.
2. Renovate ouvre une PR **Configure Renovate** qui ajoute un fichier `renovate.json`. Fusionne-la.
3. Dans les jours qui suivent, il ouvrira des PR pour mettre à jour les actions GitHub et les crochets pre-commit.

Pour regrouper les mises à jour mineures et éviter le bruit, remplace `renovate.json` par (via une PR, évidemment) :

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["config:recommended"],
  "timezone": "Europe/Paris",
  "schedule": ["before 6am on monday"],
  "packageRules": [
    {
      "matchUpdateTypes": ["minor", "patch"],
      "groupName": "mises à jour mineures"
    }
  ]
}
```

### Étape 11 — Un Makefile comme point d'entrée

Un **Makefile** donne des commandes courtes et documentées pour tout le projet (`make lint`, plus tard `make lab-up`…).

```bash
# Sur la devbox (attention : les lignes de commande d'un Makefile commencent par une TABULATION, pas des espaces)
cat > ~/homelab/Makefile <<'EOF'
.DEFAULT_GOAL := help

help: ## Affiche cette aide
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

lint: ## Lance toutes les vérifications pre-commit
	pre-commit run --all-files

check-lab: ## Vérifie que le lab répond
	./scripts/check-lab.sh
EOF
make
```

✅ `make` affiche la liste des commandes avec leur description. Commite-le via une PR.

---

## 💥 On casse

### Panne 1 — Un secret dans un commit

```bash
# Sur la devbox
git switch -c test/secret
echo 'aws_secret_access_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY12"' > config-test.txt
git add config-test.txt
git commit -m "test: secret"
```

✅ pre-commit **bloque** le commit : `gitleaks ... Failed` avec le fichier et la ligne.

Et si on contourne pre-commit ?

```bash
git commit --no-verify -m "test: secret"    # --no-verify saute les crochets locaux
git push -u origin test/secret
gh pr create --fill
gh pr checks --watch
```

✅ La **CI échoue** sur gitleaks : la PR ne peut pas être fusionnée (ruleset). Nettoyage :

```bash
gh pr close --delete-branch
git switch main && git branch -D test/secret
```

> ⚠️ **Dans la vraie vie**, un secret poussé sur un dépôt public doit être considéré comme **compromis**, même si tu supprimes le commit tout de suite : des robots scannent GitHub en permanence. La seule réponse correcte : **révoquer** le secret (changer le mot de passe, désactiver la clé), puis nettoyer l'historique.

### Panne 2 — « J'ai perdu mon travail » → reflog

```bash
# Sur la devbox
git switch -c test/reflog
echo "travail important" > important.txt && git add . && git commit -m "feat: travail important"
git reset --hard HEAD~1      # on "perd" le commit
ls important.txt             # disparu
git reflog                   # l'historique de tous les déplacements de HEAD
```

Repère la ligne `commit: feat: travail important` et son empreinte, puis :

```bash
git reset --hard <empreinte>
ls important.txt             # revenu
git switch main && git branch -D test/reflog
```

> 💡 Le **reflog** garde la trace de tout ce que HEAD a pointé pendant environ 90 jours. Un commit n'est presque jamais vraiment perdu.

### Panne 3 — Un conflit de fusion

```bash
# Sur la devbox
git switch -c test/conflit-a && echo "version A" > conflit.txt && git add . && git commit -m "test: A"
git switch main && git switch -c test/conflit-b && echo "version B" > conflit.txt && git add . && git commit -m "test: B"
git rebase test/conflit-a     # conflit !
cat conflit.txt               # marqueurs <<<<<<< ======= >>>>>>>
```

Édite le fichier pour garder ce que tu veux (et supprimer les marqueurs), puis :

```bash
git add conflit.txt
git rebase --continue
git log --oneline -3
git switch main && git branch -D test/conflit-a test/conflit-b
```

---

## ❓ Questions de compréhension

1. Qu'est-ce qu'une branche, concrètement, pour Git ?
2. Pourquoi ne faut-il pas rebaser une branche partagée ?
3. Pourquoi relancer pre-commit dans la CI s'il tourne déjà en local ?
4. Un secret a été poussé sur un dépôt public : que fais-tu, dans quel ordre ?
5. Pourquoi `permissions: contents: read` dans le workflow ?

<details>
<summary>Réponses</summary>

1. Une simple étiquette (un fichier contenant l'empreinte d'un commit). Créer une branche ne copie aucun fichier.
2. Le rebase crée de **nouveaux** commits (nouvelles empreintes). Les autres ont encore les anciens : leurs historiques divergent et les fusions deviennent pénibles.
3. Parce que les crochets locaux se contournent (`--no-verify`) ou peuvent ne pas être installés. La CI est le seul contrôle qu'on ne peut pas sauter.
4. 1) **Révoquer/changer** le secret immédiatement ; 2) vérifier s'il a été utilisé (journaux) ; 3) nettoyer l'historique ; 4) comprendre pourquoi il est passé et corriger (gitleaks, `.gitignore`).
5. Principe du moindre privilège : si une action utilisée par le workflow était compromise, elle ne pourrait pas modifier le dépôt avec le jeton du workflow.

</details>

## 📝 Journal

Ton premier vrai journal **dans le dépôt** : `docs/journal/AAAA-MM-JJ-git.md`, commité via une PR.

## 📚 Doc officielle

- *Pro Git* (gratuit, en français) : https://git-scm.com/book/fr/v2
- GitHub CLI : https://cli.github.com/manual
- GitHub Actions : https://docs.github.com/actions (dont *Security hardening*)
- Rulesets : https://docs.github.com/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets
- pre-commit : https://pre-commit.com · gitleaks : https://github.com/gitleaks/gitleaks · Renovate : https://docs.renovatebot.com
- Conventional Commits : https://www.conventionalcommits.org/fr
