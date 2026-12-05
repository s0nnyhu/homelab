#!/usr/bin/env bash
# Vérifie que les éléments de base du lab répondent.
set -euo pipefail

ECHECS=0

verifier() {
  local description="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf '  ✅ %s\n' "$description"
  else
    printf '  ❌ %s\n' "$description"
    ECHECS=$((ECHECS + 1))
  fi
}

echo "Vérification du lab :"
verifier "pve1 répond au ping"         ping -c1 -W2 192.168.1.10
verifier "interface web pve1 (8006)"  curl -sk --max-time 5 https://192.168.1.10:8006
verifier "DNS fonctionne"             getent hosts github.com
verifier "disque / sous 80 %"         test "$(df --output=pcent / | tail -1 | tr -dc '0-9')" -lt 80

if [ "$ECHECS" -gt 0 ]; then
  echo "$ECHECS vérification(s) en échec"
  exit 1
fi
echo "Tout est OK"
