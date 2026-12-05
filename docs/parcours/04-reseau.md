# 04 — Le réseau pour le DevOps

> **Machines** : devbox, Mac · **Durée** : 6–8 h · **Prérequis** : 03 · **Faisable sans le Geekom** ✅

## 🎯 Objectif

Comprendre **tout ce qui se passe** entre le moment où tu tapes `curl https://github.com` et celui où la page s'affiche, et savoir le prouver avec des outils. C'est la base de tout diagnostic « ça ne répond pas » — dans un cluster Kubernetes comme chez un fournisseur cloud.

Plan :
1. Le modèle en couches
2. Adresses IP, masques, routes et ARP
3. TCP, UDP et les ports
4. DNS
5. HTTP et TLS
6. Le pare-feu avec nftables
7. Capturer le trafic avec tcpdump
8. La méthode de diagnostic

---

## Partie 1 — Le modèle en couches

### 🧠 Les notions

Le réseau fonctionne en **couches** : chacune rend un service à celle du dessus et ignore les détails de celle du dessous.

| Couche | Rôle | Exemples | Outil de diagnostic |
|---|---|---|---|
| 7 — Application | ce que veut l'appli | HTTP, DNS, SSH | `curl`, `dig` |
| 6/5 — Présentation, session | chiffrement | **TLS** | `openssl s_client` |
| 4 — Transport | entre deux **programmes** (ports) | **TCP**, **UDP** | `ss`, `nc` |
| 3 — Réseau | entre deux **machines** (adresses IP), même lointaines | **IP**, ICMP | `ping`, `ip route`, `traceroute` |
| 2 — Liaison | entre deux machines **du même réseau local** (adresses MAC) | Ethernet, **ARP** | `ip neigh` |
| 1 — Physique | le signal | câble, Wi-Fi | voyant, `ip link` |

Chaque couche **encapsule** la précédente, comme des enveloppes dans des enveloppes :

```
[ Ethernet [ IP [ TCP [ TLS [ HTTP : GET / ] ] ] ] ]
  MAC src/dst  IP src/dst  ports  chiffré   la requête
```

> 💡 **La règle du diagnostic** : on part du bas. Pas de lien physique → inutile de regarder le DNS.

---

## Partie 2 — Adresses IP, masques, routes et ARP

### 🧠 Les notions

**Adresse IP et masque** : `192.168.1.20/24` signifie :
- l'adresse de la devbox : `192.168.1.20` ;
- `/24` : les **24 premiers bits** désignent le réseau (`192.168.1.`), les 8 derniers la machine (`.20`). Le réseau contient donc les adresses `192.168.1.0` à `192.168.1.255` (256 adresses, dont `.0` pour le réseau et `.255` pour la diffusion).

| Notation | Masque | Adresses | Exemple d'usage |
|---|---|---|---|
| `/32` | 255.255.255.255 | 1 | une seule machine |
| `/24` | 255.255.255.0 | 256 | ton réseau local |
| `/16` | 255.255.0.0 | 65 536 | le réseau des pods d'un cluster Kubernetes |
| `/8` | 255.0.0.0 | 16 millions | `10.0.0.0/8`, réseau privé |

**Adresses privées** (non routées sur Internet) : `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`. Ta Freebox fait du **NAT** : elle remplace l'adresse privée de tes appareils par son adresse publique quand ils vont sur Internet.

**La table de routage** répond à la question « pour joindre telle IP, par où passer ? » :
- si l'IP est dans **mon réseau** (`192.168.1.0/24`) → je l'envoie directement ;
- sinon → je l'envoie à la **passerelle par défaut** (`192.168.1.254`, la Freebox).

**ARP** : pour envoyer une trame Ethernet à `192.168.1.254`, il faut son **adresse MAC**. La machine crie sur le réseau « qui a `192.168.1.254` ? » et la Freebox répond « moi, MAC `38:07:16:…` ». Le résultat est mis en cache.

### 🛠️ Pas à pas

```bash
# Sur la devbox
ip -br addr            # adresses
ip route               # table de routage
ip neigh               # cache ARP (IP ↔ MAC des voisins)
```

✅ Dans `ip route`, tu dois voir :
- `default via 192.168.1.254 dev eth0` → la passerelle par défaut ;
- `192.168.1.0/24 dev eth0 ... src 192.168.1.20` → le réseau local, joignable directement.

```bash
# Sur la devbox : par où passerait un paquet vers une IP donnée ?
ip route get 1.1.1.1         # via la passerelle
ip route get 192.168.1.10    # direct, sur eth0
```

```bash
# Sur la devbox : le chemin jusqu'à une machine lointaine
sudo apt install -y traceroute mtr-tiny
mtr -rwc 5 1.1.1.1
```

`mtr` montre chaque **routeur** traversé : la Freebox en premier, puis le réseau de Free, puis Internet.

---

## Partie 3 — TCP, UDP et les ports

### 🧠 Les notions

Une IP désigne une **machine** ; un **port** (0–65535) désigne un **programme** sur cette machine. Une connexion est identifiée par 4 valeurs : IP source, port source, IP destination, port destination.

| | TCP | UDP |
|---|---|---|
| Connexion | oui (établie avant d'envoyer) | non |
| Fiabilité | garantie (accusés de réception, retransmission, ordre) | aucune |
| Usage | HTTP, SSH, bases de données | DNS (le plus souvent), streaming, VPN WireGuard |

L'établissement d'une connexion TCP, la **poignée de main en 3 temps** :

```
Client                     Serveur
  │ ── SYN ───────────────▶ │   « je veux me connecter »
  │ ◀──────────── SYN-ACK ── │   « d'accord »
  │ ── ACK ───────────────▶ │   « c'est parti »
  │      (données…)          │
```

Ce qu'on observe quand ça ne marche pas :
- **Connection refused** : la machine répond, mais **aucun programme n'écoute** sur ce port (elle renvoie un `RST`).
- **Timeout** : aucune réponse — machine éteinte, mauvaise route, ou **pare-feu** qui jette les paquets.

### 🛠️ Pas à pas

```bash
# Sur la devbox : quels programmes écoutent sur quels ports ?
sudo ss -tulpn
```

| Option | Rôle |
|---|---|
| `-t` / `-u` | TCP / UDP |
| `-l` | seulement les ports en écoute |
| `-p` | le processus propriétaire |
| `-n` | numéros (pas de résolution de noms) |

✅ Tu vois `sshd` sur `0.0.0.0:22` (toutes les interfaces) et `systemd-resolved` sur `127.0.0.53:53` (le résolveur DNS local).

```bash
# Sur la devbox : tester un port
nc -zv 192.168.1.10 8006     # ouvert : "succeeded"
nc -zv 192.168.1.10 8007     # fermé : "Connection refused"
nc -zv -w3 192.168.1.99 22   # IP inexistante : timeout après 3 s
```

Un mini-serveur pour voir les deux côtés :

```bash
# Sur la devbox, terminal 1 : écouter sur le port 9000
nc -l 9000
```

```bash
# Sur le Mac : se connecter et écrire
nc 192.168.1.20 9000
bonjour
```

Le texte apparaît dans le terminal de la devbox. Pendant ce temps, dans un 3ᵉ terminal sur la devbox, `ss -tn | grep 9000` montre la connexion établie, avec les 4 valeurs (IP:port de chaque côté).

---

## Partie 4 — DNS

### 🧠 Les notions

Le **DNS** traduit un nom (`github.com`) en adresse IP. C'est une base de données **hiérarchique** et **distribuée** :

```
Ta devbox ──▶ résolveur local (127.0.0.53, systemd-resolved)
                 └──▶ Freebox (192.168.1.254) — résolveur récursif
                         ├──▶ serveurs racine « . »        : « .com ? voyez ces serveurs »
                         ├──▶ serveurs de « com. »          : « github.com ? voyez ceux-là »
                         └──▶ serveurs de « github.com. »   : « github.com = 140.82.121.4 »
```

Les principaux **enregistrements** :

| Type | Contient | Exemple |
|---|---|---|
| `A` / `AAAA` | adresse IPv4 / IPv6 | `pve1.lab → 192.168.1.10` |
| `CNAME` | un alias vers un autre nom | `www → site.example.com` |
| `MX` | serveurs de mail | |
| `TXT` | texte libre (vérifications, défis ACME) | |
| `PTR` | IP → nom (résolution inverse) | |

Chaque réponse a un **TTL** (durée de mise en cache, en secondes). Un TTL long, c'est moins de requêtes mais des changements plus lents à se propager.

> 🏢 « It's always DNS » est une blague classique du métier : énormément d'incidents viennent du DNS (cache, TTL, mauvaise zone). Dans Kubernetes, chaque Service a un nom DNS (`mon-service.mon-namespace.svc.cluster.local`), servi par CoreDNS.

### 🛠️ Pas à pas

```bash
# Sur la devbox
sudo apt install -y dnsutils
dig github.com                    # réponse complète
dig +short github.com             # juste l'IP
dig github.com @1.1.1.1           # demander à un autre serveur DNS
dig +trace github.com             # suivre toute la chaîne depuis la racine
dig -x 1.1.1.1 +short             # résolution inverse
```

Dans `dig github.com`, lis la section `ANSWER SECTION` : le nom, le **TTL**, le type `A`, l'IP. Relance la commande : le TTL a **diminué** (la réponse vient du cache).

```bash
# Sur la devbox : quel serveur DNS la machine utilise-t-elle ?
resolvectl status
cat /etc/resolv.conf
```

`/etc/resolv.conf` pointe vers `127.0.0.53` (le résolveur local de systemd), qui lui-même interroge la Freebox (configurée par cloud-init au chapitre 02).

---

## Partie 5 — HTTP et TLS

### 🧠 Les notions

**HTTP** : une requête (méthode, chemin, en-têtes, corps) et une réponse (code, en-têtes, corps).

| Codes | Signification | Exemples |
|---|---|---|
| 2xx | succès | `200 OK`, `201 Created` |
| 3xx | redirection | `301` permanente, `302` temporaire |
| 4xx | erreur **du client** | `400` mauvaise requête, `401` non authentifié, `403` interdit, `404` introuvable |
| 5xx | erreur **du serveur** | `500` erreur interne, `502` mauvaise passerelle, `503` indisponible, `504` délai dépassé |

> 💡 `502` et `504` viennent souvent d'un **intermédiaire** (répartiteur de charge, Ingress Kubernetes) qui n'arrive pas à joindre l'appli derrière lui. C'est un indice précieux.

**TLS** (le « S » de HTTPS) chiffre la connexion et **prouve l'identité** du serveur grâce à un **certificat** :

```
Certificat de github.com
  signé par ── autorité intermédiaire
                 signée par ── autorité racine (installée dans ton système / navigateur)
```

Le client vérifie : la chaîne remonte-t-elle à une racine de confiance ? Le nom du certificat correspond-il au nom demandé ? Le certificat est-il encore valide (dates) ?

C'est exactement pour ça que l'interface Proxmox affiche un avertissement : son certificat est **auto-signé**, il ne remonte à aucune racine connue. On le réglera au chapitre 13 avec ta propre autorité de certification.

### 🛠️ Pas à pas

```bash
# Sur la devbox : une requête HTTP détaillée
curl -v https://github.com -o /dev/null
```

Lis la sortie dans l'ordre — c'est tout le chapitre en une commande :
1. `Trying 140.82.x.x:443` → **DNS** résolu, connexion **TCP** au port 443 ;
2. `TLS handshake` → négociation **TLS** ;
3. `Server certificate: subject: CN=github.com ... issuer: ...` → le **certificat** ;
4. `> GET / HTTP/2` → la **requête** ;
5. `< HTTP/2 200` → la **réponse**.

```bash
# Sur la devbox : examiner un certificat en détail
echo | openssl s_client -connect github.com:443 -servername github.com 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

```bash
# Sur la devbox : le certificat auto-signé de Proxmox
echo | openssl s_client -connect 192.168.1.10:8006 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
curl https://192.168.1.10:8006      # échoue : "self-signed certificate"
curl -k https://192.168.1.10:8006   # -k ignore la vérification (à éviter hors du lab)
```

✅ Pour Proxmox, `subject` et `issuer` désignent des autorités internes à Proxmox, que ton système ne connaît pas.

```bash
# Sur la devbox : mesurer où passe le temps d'une requête
curl -o /dev/null -s -w "dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s total=%{time_total}s\n" https://github.com
```

Très utile pour savoir si une lenteur vient du DNS, du réseau ou du serveur.

---

## Partie 6 — Le pare-feu avec nftables

### 🧠 Les notions

**nftables** est le pare-feu du noyau Linux (successeur d'iptables). Il est organisé en :
- **tables** (un espace de règles, ex. `inet filtre` pour IPv4 + IPv6) ;
- **chaînes** accrochées à un moment du trajet d'un paquet (`input` : paquets **pour** la machine, `output` : paquets **émis**, `forward` : paquets qui **traversent**) ;
- **règles** : une condition + une action (`accept`, `drop`, `reject`).

Une **politique** par défaut s'applique si aucune règle ne correspond. Une bonne pratique : **tout refuser en entrée**, puis autoriser explicitement.

Le **suivi de connexion** (*conntrack*) permet d'écrire « accepter les paquets des connexions **déjà établies** » : sans ça, les réponses à tes propres requêtes seraient bloquées.

> 🏢 Dans Kubernetes, les **NetworkPolicies** jouent le même rôle entre les pods (chapitre 16) ; dans le cloud, ce sont les **règles de pare-feu VPC** (GCP) ou les **Security Groups** (AWS).

### 🛠️ Pas à pas

> ⚠️ Comme pour SSH : garde une session ouverte, et prépare la console Proxmox en secours.

```bash
# Sur la devbox
sudo apt install -y nftables
sudo tee /etc/nftables.conf >/dev/null <<'EOF'
#!/usr/sbin/nft -f
flush ruleset

table inet filtre {
  chain input {
    type filter hook input priority 0; policy drop;

    iif "lo" accept                                  # la boucle locale
    ct state established,related accept              # réponses aux connexions existantes
    ct state invalid drop
    ip protocol icmp accept                          # ping
    ip6 nexthdr icmpv6 accept
    tcp dport 22 ip saddr 192.168.1.0/24 accept      # SSH depuis le réseau local seulement
    counter log prefix "nft-refuse: " drop           # journaliser puis refuser le reste
  }
  chain forward {
    type filter hook forward priority 0; policy accept;   # Docker en aura besoin (ch. 06)
  }
  chain output {
    type filter hook output priority 0; policy accept;
  }
}
EOF
```

```bash
# Sur la devbox : vérifier la syntaxe, puis appliquer
sudo nft -c -f /etc/nftables.conf && echo "syntaxe OK"
sudo systemctl enable --now nftables
sudo nft list ruleset
```

```bash
# Sur le Mac : tester
ssh devbox 'echo SSH OK'          # autorisé
nc -zv -w3 192.168.1.20 9000      # refusé (timeout)
```

```bash
# Sur la devbox : voir les paquets refusés
sudo journalctl -k | grep nft-refuse | tail
```

> 💡 Note la différence `drop` (on ne répond rien → **timeout** côté client) et `reject` (on répond « refusé » → **connection refused** immédiat). `drop` en entrée donne moins d'informations à un attaquant ; `reject` rend le diagnostic plus rapide en interne.

---

## Partie 7 — Capturer le trafic avec tcpdump

### 🧠 Les notions

**tcpdump** affiche les paquets qui passent sur une interface. C'est l'outil de dernier recours, celui qui ne ment jamais : si le paquet n'apparaît pas, il n'est pas arrivé.

### 🛠️ Pas à pas

```bash
# Sur la devbox, terminal 1 : capturer le trafic DNS
sudo tcpdump -ni eth0 port 53
```

```bash
# Sur la devbox, terminal 2
dig example.org
```

✅ Dans le terminal 1 : une requête `A? example.org.` vers `192.168.1.254`, puis la réponse avec l'IP.

```bash
# Sur la devbox, terminal 1 : la poignée de main TCP de SSH, depuis le Mac
sudo tcpdump -ni eth0 'tcp port 22 and tcp[tcpflags] & (tcp-syn|tcp-fin) != 0'
```

Ouvre une nouvelle connexion `ssh devbox` depuis le Mac : tu vois passer le `SYN` (flag `[S]`), le `SYN-ACK` (`[S.]`), puis, à la déconnexion, les `FIN` (`[F.]`).

```bash
# Sur la devbox : l'ARP en direct
sudo ip neigh flush all && sudo tcpdump -ni eth0 arp -c 4 &
ping -c1 192.168.1.254
```

Tu vois la question `Request who-has 192.168.1.254` et la réponse `Reply 192.168.1.254 is-at 38:07:16:...`.

---

## Partie 8 — La méthode de diagnostic

Quand « ça ne répond pas », on remonte les couches dans l'ordre. Garde cette fiche dans `docs/fiches/debug-reseau.md` :

| # | Question | Commande | Si ça échoue |
|---|---|---|---|
| 1 | Ai-je une interface active avec une IP ? | `ip -br addr` | câble, DHCP, config réseau |
| 2 | Ma passerelle répond-elle ? | `ping -c2 192.168.1.254` | réseau local, ARP (`ip neigh`) |
| 3 | Ai-je une route vers la cible ? | `ip route get <IP>` | table de routage |
| 4 | La cible répond-elle ? | `ping <IP>` (si ICMP autorisé) | machine éteinte, pare-feu |
| 5 | Le nom se résout-il ? | `dig +short <nom>` | DNS |
| 6 | Le port est-il ouvert ? | `nc -zv <IP> <port>` | refused = rien n'écoute ; timeout = pare-feu ou route |
| 7 | Le service écoute-t-il, et sur quelle adresse ? | sur la cible : `ss -tlpn` | service arrêté, écoute sur `127.0.0.1` seulement |
| 8 | TLS est-il valide ? | `openssl s_client` / `curl -v` | certificat expiré, mauvais nom, racine inconnue |
| 9 | Que répond l'appli ? | `curl -v` | code HTTP, journaux de l'appli |
| 10 | Le paquet arrive-t-il seulement ? | `tcpdump` | la preuve ultime |

---

## 💥 On casse

Prépare une session sans regarder, ou demande-moi de choisir. Pour chaque panne, applique la méthode de la partie 8.

<details>
<summary>1. Route par défaut supprimée — <code>sudo ip route del default</code></summary>

- Symptôme : le réseau local marche (`ssh` depuis le Mac OK), mais plus rien vers Internet (`ping 1.1.1.1` : `Network is unreachable`).
- Diagnostic : étape 3, `ip route` → plus de ligne `default`.
- Réparation : `sudo ip route add default via 192.168.1.254` (ou redémarrer : la config cloud-init la remet).

</details>

<details>
<summary>2. DNS cassé — mettre <code>nameserver 10.9.9.9</code> en tête d'un resolv.conf de test</summary>

- Pour le provoquer proprement : `sudo resolvectl dns eth0 10.9.9.9`.
- Symptôme : `ping 1.1.1.1` marche, `ping github.com` échoue (`Temporary failure in name resolution`).
- Diagnostic : étape 5 ; `dig github.com @192.168.1.254` marche → c'est le serveur configuré qui est mauvais.
- Réparation : `sudo resolvectl revert eth0`.

</details>

<details>
<summary>3. Service qui écoute sur la mauvaise adresse</summary>

- Provoquer : `python3 -m http.server 8080 --bind 127.0.0.1` sur la devbox, et autoriser le port 8080 dans nftables.
- Symptôme : `curl localhost:8080` marche sur la devbox, mais `curl 192.168.1.20:8080` depuis le Mac échoue (refused).
- Diagnostic : étape 7, `ss -tlpn` → `127.0.0.1:8080`, pas `0.0.0.0:8080`.
- Réparation : écouter sur `0.0.0.0`. (Erreur **très** fréquente avec les conteneurs.)

</details>

<details>
<summary>4. Pare-feu qui bloque</summary>

- Provoquer : retirer la règle SSH… depuis la console Proxmox uniquement !
- Symptôme côté Mac : timeout (pas refused).
- Diagnostic : `journalctl -k | grep nft-refuse` sur la devbox.

</details>

---

## ❓ Questions de compréhension

1. `Connection refused` ou `timeout` : que t'apprend chacun ?
2. Combien d'adresses dans un `/26` ?
3. Pourquoi faut-il la règle `ct state established,related accept` ?
4. Une appli répond `502 Bad Gateway` : où chercher en premier ?
5. Le TTL d'un enregistrement DNS est de 3600. Tu changes l'IP : combien de temps avant que tout le monde voie la nouvelle ?

<details>
<summary>Réponses</summary>

1. *Refused* : la machine est joignable mais rien n'écoute sur ce port. *Timeout* : aucune réponse — machine éteinte, route absente, ou pare-feu qui jette les paquets.
2. 2^(32−26) = **64** adresses (62 utilisables pour des machines).
3. Sinon, avec une politique `drop` en entrée, les **réponses** aux connexions que la machine ouvre elle-même (mises à jour, DNS…) seraient bloquées.
4. Du côté de l'**intermédiaire** (proxy, Ingress, répartiteur) : il n'arrive pas à joindre l'appli derrière lui. Vérifier que l'appli tourne et écoute sur le bon port.
5. Jusqu'à **une heure** (les caches qui ont la réponse la gardent jusqu'à expiration). D'où l'habitude de **baisser le TTL avant** un changement prévu.

</details>

## 📝 Journal

Ta fiche `docs/fiches/debug-reseau.md`, et en quelques lignes : le trajet complet d'un `curl https://…`.

## 📚 Doc officielle

- `man ip`, `man ss`, `man dig`, `man tcpdump`, `man nft`
- nftables wiki : https://wiki.nftables.org
- MDN — HTTP : https://developer.mozilla.org/fr/docs/Web/HTTP
- Julia Evans, *Networking! ACK!* et articles gratuits : https://jvns.ca
