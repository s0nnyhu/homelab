# 00 — La méthode : comment on avance

> **Durée** : 15 min de lecture · **À relire** : quand tu veux

## Le principe : un parcours guidé

On avance **ensemble**. Chaque chapitre t'explique ce qu'on va faire, pourquoi, et comment, étape par étape :

```
① Les notions ──▶ ② Pas à pas ──▶ ③ Vérification ──▶ ④ On casse ──▶ ⑤ Journal
   (expliquées       (commandes       (ce que tu dois    (panne           (ce que tu
   en détail)        commentées)      voir à l'écran)    volontaire)      as compris)
```

1. **Les notions** : chaque concept nouveau est expliqué en détail, avec des schémas, *avant* de taper la moindre commande.
2. **Pas à pas** : chaque commande est donnée **et expliquée** (à quoi sert chaque option).
3. **Vérification** : après chaque étape, ce que tu dois voir, et comment le vérifier.
4. **On casse** : une panne volontaire, son diagnostic et sa réparation, expliqués. C'est là qu'on apprend le plus.
5. **Journal** : quelques lignes avec *tes* mots sur ce que tu as compris.

## Trois habitudes qui font la différence

1. **Tape les commandes, ne les colle pas.** Ça paraît lent, mais c'est en tapant qu'on retient les options et qu'on remarque ce qu'on ne comprend pas.
2. **Lis la sortie des commandes.** La plupart des réponses sont dans ce qui s'affiche. Si une ligne t'intrigue, demande.
3. **Réponds aux questions de compréhension** en fin de chapitre avant d'ouvrir les réponses (elles sont repliées).

## Comment lire les blocs du parcours

````markdown
```bash
# Sur pve1 (le prompt indique où taper la commande)
qm list
```
````

Le commentaire en tête de chaque bloc indique **où** taper la commande :

| Commentaire | Où |
|---|---|
| `# Sur le Mac` | Le terminal de ton Mac |
| `# Sur pve1` / `# Sur pve2` | Un shell sur le nœud Proxmox (`ssh pve1` ou bouton **Shell** de l'interface) |
| `# Sur la devbox` | La VM de pilotage (`ssh devbox`), à partir du chapitre 02 |
| `# Dans la VM xxx` | Une autre VM précise |

Les blocs marqués **✅ Vérification** montrent ce que tu dois obtenir. Si tu obtiens autre chose : **stop**, on regarde ensemble avant de continuer.

Les encadrés :

> 💡 **À savoir** — une précision utile.
>
> ⚠️ **Attention** — un piège fréquent ou une action risquée.
>
> 🏢 **Dans l'entreprise** — comment l'équipe DevOps de ton entreprise fait (ou pourquoi elle fait autrement).

## Les livrables qui restent

| Livrable | Où | Quand |
|---|---|---|
| **Journal** | `docs/journal/AAAA-MM-JJ-sujet.md` | À chaque session, 5–10 lignes |
| **ADR** (fiche de décision) | `docs/adr/NNNN-titre.md` | À chaque choix d'outil ou d'architecture |
| **Runbook** (procédure d'intervention) | `docs/runbooks/sujet.md` | Pour chaque panne qu'on sait réparer |
| **Post-mortem** | `docs/postmortems/AAAA-MM-JJ-incident.md` | Après chaque incident (à partir du ch. 23) |

### Modèle de journal

```markdown
# 2026-11-20 — Template cloud-init
## Fait
## Compris (avec mes mots)
## Pas compris / à creuser
## Cassé et réparé
```

### Modèle d'ADR

```markdown
# 0001 — Titre de la décision
- Statut : accepté
- Date : 2026-11-20
## Contexte       — quel problème, quelles contraintes
## Options        — au moins 2, avec avantages / inconvénients
## Décision       — ce qu'on choisit
## Conséquences   — ce que ça implique
## Et l'entreprise ? — ce qu'elle a choisi, et pourquoi
```

## Les règles du lab

1. **Le Mac est un poste de travail** : terminal, éditeur, navigateur. Rien ne tourne dessus ; tout tourne sur pve1 / pve2.
2. **Tout finit dans Git** à partir du chapitre 05 (sauf l'installation de Proxmox et ce qui est fait « à la main pour comprendre »).
3. **Snapshot** avant toute opération risquée.
4. **Lab ≠ services perso** : on casse le lab, jamais Jellyfin ni n8n (ch. 26).
5. **Confidentialité** : aucun code, nom interne, domaine ou secret de l'entreprise dans un dépôt public.
6. **100 % gratuit** : logiciels libres ou auto-hébergés.

## Si quelque chose ne marche pas

1. Relis le message d'erreur en entier (souvent, la dernière ligne n'est pas la cause : remonte).
2. Vérifie que tu es sur la bonne machine (le prompt).
3. Copie-moi la commande **et** sa sortie complète : on diagnostique ensemble.
