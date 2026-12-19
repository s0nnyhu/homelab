.DEFAULT_GOAL := help

help: ## Affiche cette aide
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

lint: ## Lance toutes les vérifications pre-commit
	pre-commit run --all-files

check-lab: ## Vérifie que le lab répond
	./scripts/check-lab.sh

kind-up: ## Crée le cluster kind et déploie les applis d'exemple
	kind create cluster --config k8s/kind/kind-config.yaml
	kubectl apply -f k8s/kind/apps/

kind-down: ## Détruit le cluster kind
	kind delete cluster --name lab
