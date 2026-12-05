# 12 — Ansible : configurer les machines

> **Machines** : devbox + VM de test · **Durée** : 10–12 h · **Prérequis** : 11 · **Piste** : 🅱 marché (très demandé dans les offres)

## 🎯 Objectif

Terraform **crée** les machines ; **Ansible** les **configure** : paquets, utilisateurs, sécurité, services, fichiers de configuration. À la fin : des **rôles** Ansible testés automatiquement, un inventaire alimenté par Terraform, et une seule commande `make lab-up` qui crée **et** configure tout le lab.

Ansible apparaît dans environ une offre DevOps sur cinq : c'est un des outils les plus rentables à maîtriser.

---

## 🧠 Les notions

### Comment fonctionne Ansible

```
 devbox (« nœud de contrôle »)                      machines cibles
 ┌────────────────────────────┐        SSH        ┌──────────────────┐
 │ inventaire  (quelles cibles)│ ───────────────▶  │ test-1           │
 │ playbook    (quoi faire)    │   envoie de petits │ (Python suffit,  │
 │ rôles       (briques)       │   programmes,      │  aucun agent)    │
 │ variables                   │   les exécute,     ├──────────────────┤
 │                             │   récupère le      │ test-2           │
 │ ansible-playbook site.yml   │   résultat         │                  │
 └────────────────────────────┘                    └──────────────────┘
```

- **Sans agent** : rien à installer sur les cibles, à part Python (présent sur Ubuntu). Tout passe par **SSH**.
- **Push** : c'est la devbox qui pousse la configuration quand on lance la commande.

### Le vocabulaire

| Terme | Ce que c'est |
|---|---|
| **Inventaire** | la liste des machines, rangées en **groupes** |
| **Module** | une action élémentaire : `apt`, `copy`, `template`, `user`, `service`, `lineinfile`… (il en existe des milliers) |
| **Tâche** (*task*) | un appel de module avec ses paramètres |
| **Playbook** | un fichier YAML qui associe des **groupes** de machines à des **tâches** ou des **rôles** |
| **Rôle** | un dossier réutilisable qui regroupe tâches, fichiers, modèles, variables, handlers |
| **Handler** | une tâche lancée **seulement si** une autre a changé quelque chose (ex. redémarrer SSH si sa config a changé) |
| **Facts** | les informations collectées automatiquement sur chaque cible (OS, IP, mémoire…) |
| **Collection** | un paquet de modules et rôles (ex. `community.general`, `ansible.posix`) |

### L'idempotence : la règle d'or

Une tâche Ansible décrit un **état** (« le paquet nginx est installé », « cette ligne est dans ce fichier »), pas une action. Lancée une deuxième fois, elle ne fait **rien** si l'état est déjà bon, et l'affiche : `ok` (rien à faire) ou `changed` (modifié).

> ⚠️ Les modules `command` et `shell` exécutent une commande **à chaque fois** : ils ne sont pas idempotents par nature. À n'utiliser qu'en dernier recours, avec `creates:` ou `changed_when:`.

### La précédence des variables (simplifiée)

Une même variable peut être définie à plusieurs endroits. Du plus faible au plus fort :

```
defaults du rôle  <  group_vars/all  <  group_vars/<groupe>  <  host_vars/<machine>  <  vars du playbook  <  -e en ligne de commande
```

Règle pratique : **valeurs par défaut dans `defaults/` du rôle**, ajustements par groupe dans `group_vars/`, exceptions par machine dans `host_vars/`.

> 🏢 **Dans l'entreprise**, Ansible est peu utilisé (tout est conteneurisé sur GKE). Mais dès qu'il y a des **VM** (serveurs hors Kubernetes, bastions, machines « legacy »), c'est l'outil standard du marché, et beaucoup d'offres le demandent.

---

## 🛠️ Pas à pas

### Étape 1 — Installer Ansible

```bash
# Sur la devbox : ansible complet (avec les collections courantes) via pipx
pipx install --include-deps ansible
pipx inject ansible jmespath      # utile pour certains filtres
pipx install ansible-lint
ansible --version
```

### Étape 2 — La structure du dossier

```bash
# Sur la devbox
cd ~/homelab && git switch -c feat/ansible
mkdir -p ansible/{inventaires,group_vars/all,host_vars,playbooks,roles}
cat > ansible/ansible.cfg <<'EOF'
[defaults]
inventory = inventaires/lab.yml
roles_path = roles
# acceptable dans un lab : les VM sont recréées souvent, leurs clés d'hôte changent
host_key_checking = False
stdout_callback = yaml
# nombre de machines traitées en parallèle
forks = 10
interpreter_python = auto_silent
vault_password_file = ~/.ansible-vault-pass

[ssh_connection]
# moins de connexions SSH : beaucoup plus rapide
pipelining = True
EOF
# le mot de passe du coffre Ansible Vault (expliqué à l'étape 8), hors du dépôt
test -f ~/.ansible-vault-pass || { openssl rand -base64 32 > ~/.ansible-vault-pass; chmod 600 ~/.ansible-vault-pass; }
```

L'inventaire `inventaires/lab.yml` a été **généré par Terragrunt** au chapitre 11. Vérifie-le :

```bash
cd ~/homelab/ansible
ansible-inventory --graph
ansible all -m ping
```

✅ `test-1 | SUCCESS => "ping": "pong"` pour chaque VM. (Le module `ping` d'Ansible n'est pas un ping réseau : il vérifie la connexion SSH **et** la présence de Python.)

### Étape 3 — Les commandes ad hoc

Avant d'écrire des playbooks, on peut lancer un module directement :

```bash
# Sur la devbox, dans ~/homelab/ansible
ansible all -m setup -a "filter=ansible_distribution*"   # les facts : quelle distribution ?
ansible all -m command -a "uptime"
ansible all -m apt -a "name=htop state=present" --become  # --become = sudo
ansible all -m apt -a "name=htop state=present" --become  # 2e fois : "changed": false
```

✅ La deuxième installation affiche `changed: false` : l'idempotence en action.

### Étape 4 — Un premier rôle : `base`

On crée un rôle qui applique la configuration de base à **toutes** les machines du lab : paquets, fuseau horaire, durcissement SSH, pare-feu, mises à jour de sécurité automatiques.

```bash
# Sur la devbox
cd ~/homelab/ansible/roles
ansible-galaxy role init base
tree base
```

Le squelette :

| Dossier | Contenu |
|---|---|
| `tasks/main.yml` | les tâches |
| `handlers/main.yml` | les handlers |
| `defaults/main.yml` | les variables par défaut (faciles à surcharger) |
| `vars/main.yml` | des variables internes (difficiles à surcharger) |
| `templates/` | des fichiers **Jinja2** (`.j2`) avec des variables |
| `files/` | des fichiers copiés tels quels |
| `meta/main.yml` | métadonnées, dépendances |

Les variables par défaut :

```bash
cat > base/defaults/main.yml <<'EOF'
---
base_timezone: Europe/Paris
base_packages:
  - curl
  - vim
  - htop
  - jq
  - unattended-upgrades
  - nftables
base_ssh_port: 22
base_ssh_allowed_networks:
  - 192.168.1.0/24
base_extra_tcp_ports: []        # ports supplémentaires à ouvrir, par groupe ou par machine
EOF
```

Les tâches :

```bash
cat > base/tasks/main.yml <<'EOF'
---
- name: Installer les paquets de base
  ansible.builtin.apt:
    name: "{{ base_packages }}"
    state: present
    update_cache: true
    cache_valid_time: 3600        # ne pas refaire "apt update" si fait il y a moins d'une heure

- name: Régler le fuseau horaire
  community.general.timezone:
    name: "{{ base_timezone }}"

- name: Durcir la configuration SSH
  ansible.builtin.template:
    src: sshd-durcissement.conf.j2
    dest: /etc/ssh/sshd_config.d/10-durcissement.conf
    owner: root
    group: root
    mode: "0644"
    validate: /usr/sbin/sshd -t -f %s     # refuser un fichier invalide AVANT de le mettre en place
  notify: Recharger SSH

- name: Configurer le pare-feu nftables
  ansible.builtin.template:
    src: nftables.conf.j2
    dest: /etc/nftables.conf
    mode: "0644"
    validate: /usr/sbin/nft -c -f %s
  notify: Recharger nftables

- name: Activer nftables
  ansible.builtin.service:
    name: nftables
    state: started
    enabled: true

- name: Activer les mises à jour de sécurité automatiques
  ansible.builtin.copy:
    dest: /etc/apt/apt.conf.d/20auto-upgrades
    content: |
      APT::Periodic::Update-Package-Lists "1";
      APT::Periodic::Unattended-Upgrade "1";
    mode: "0644"
EOF
```

Les handlers :

```bash
cat > base/handlers/main.yml <<'EOF'
---
- name: Recharger SSH
  ansible.builtin.service:
    name: ssh
    state: reloaded

- name: Recharger nftables
  ansible.builtin.service:
    name: nftables
    state: reloaded
EOF
```

Les modèles **Jinja2** (`{{ variable }}` pour insérer une valeur, `{% for %}` pour une boucle) :

```bash
cat > base/templates/sshd-durcissement.conf.j2 <<'EOF'
# Géré par Ansible (rôle base) — toute modification manuelle sera écrasée
Port {{ base_ssh_port }}
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
MaxAuthTries 3
EOF

cat > base/templates/nftables.conf.j2 <<'EOF'
#!/usr/sbin/nft -f
# Géré par Ansible (rôle base)
table inet filtre
delete table inet filtre

table inet filtre {
  chain input {
    type filter hook input priority 0; policy drop;
    iif "lo" accept
    ct state established,related accept
    ct state invalid drop
    ip protocol icmp accept
    ip6 nexthdr icmpv6 accept
{% for reseau in base_ssh_allowed_networks %}
    tcp dport {{ base_ssh_port }} ip saddr {{ reseau }} accept
{% endfor %}
{% for port in base_extra_tcp_ports %}
    tcp dport {{ port }} accept
{% endfor %}
    counter log prefix "nft-refuse: " drop
  }
  chain forward {
    type filter hook forward priority 0; policy accept;
  }
  chain output {
    type filter hook output priority 0; policy accept;
  }
}
EOF
```

| Élément | Rôle |
|---|---|
| `notify: Recharger SSH` | déclenche le handler **seulement si** la tâche a changé quelque chose |
| `validate:` | Ansible teste le nouveau fichier (`%s` = fichier temporaire) avant de remplacer l'ancien : une erreur de syntaxe ne peut pas te bloquer dehors |
| `community.general.timezone` | un module d'une **collection** (nom complet : collection.module) |

### Étape 5 — Le playbook

```bash
# Sur la devbox
cat > ~/homelab/ansible/playbooks/site.yml <<'EOF'
---
- name: Configuration de base de toutes les machines
  hosts: all
  become: true            # exécuter les tâches avec sudo
  roles:
    - base
EOF
cd ~/homelab/ansible
ansible-playbook playbooks/site.yml --check --diff     # simulation : montre ce qui changerait
ansible-playbook playbooks/site.yml
```

✅ Premier passage : beaucoup de `changed`. Le récapitulatif `PLAY RECAP` donne le compte par machine.

```bash
ansible-playbook playbooks/site.yml
```

✅ Deuxième passage : **`changed=0`** partout. Si ce n'est pas le cas, une tâche n'est pas idempotente : trouve-la.

### Étape 6 — Variables par groupe

Imaginons que les VM du groupe `test` doivent aussi exposer le port 8080 :

```bash
mkdir -p ~/homelab/ansible/group_vars
cat > ~/homelab/ansible/group_vars/test.yml <<'EOF'
---
base_extra_tcp_ports:
  - 8080
EOF
ansible-playbook playbooks/site.yml --diff --limit test-1
```

✅ Le `--diff` montre la ligne ajoutée dans `nftables.conf`, et le handler `Recharger nftables` s'exécute.

### Étape 7 — Un deuxième rôle : `docker`

```bash
cd ~/homelab/ansible/roles && ansible-galaxy role init docker
cat > docker/tasks/main.yml <<'EOF'
---
- name: Créer le dossier des clés apt
  ansible.builtin.file:
    path: /etc/apt/keyrings
    state: directory
    mode: "0755"

- name: Télécharger la clé du dépôt Docker
  ansible.builtin.get_url:
    url: https://download.docker.com/linux/ubuntu/gpg
    dest: /etc/apt/keyrings/docker.asc
    mode: "0644"

- name: Ajouter le dépôt Docker
  ansible.builtin.apt_repository:
    repo: >-
      deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc]
      https://download.docker.com/linux/ubuntu {{ ansible_distribution_release }} stable
    filename: docker
    state: present

- name: Installer Docker
  ansible.builtin.apt:
    name:
      - docker-ce
      - docker-ce-cli
      - containerd.io
      - docker-buildx-plugin
      - docker-compose-plugin
    state: present
    update_cache: true

- name: Démarrer Docker
  ansible.builtin.service:
    name: docker
    state: started
    enabled: true

- name: Ajouter les utilisateurs au groupe docker
  ansible.builtin.user:
    name: "{{ item }}"
    groups: docker
    append: true
  loop: "{{ docker_users }}"
EOF
cat > docker/defaults/main.yml <<'EOF'
---
docker_users: []
EOF
```

> 💡 `{{ ansible_distribution_release }}` est un **fact** (ici `noble`) collecté automatiquement. C'est la traduction Ansible de la commande `$(. /etc/os-release && echo $VERSION_CODENAME)` du chapitre 06.

Utilise ce rôle seulement sur le groupe `test`, en ajoutant au playbook :

```yaml
- name: Docker sur les machines de test
  hosts: test
  become: true
  roles:
    - role: docker
      vars:
        docker_users: [sonny]
```

### Étape 8 — Les secrets avec Ansible Vault

**Ansible Vault** chiffre des fichiers de variables avec un mot de passe. Le fichier chiffré peut aller dans Git.

```bash
# Sur la devbox : le mot de passe du coffre, hors du dépôt
# le fichier ~/.ansible-vault-pass a été créé à l'étape 2, et ansible.cfg pointe dessus

cd ~/homelab/ansible
ansible-vault create group_vars/all/secrets.yml
# dans l'éditeur : exemple_mot_de_passe: "ne-pas-le-mettre-en-clair"
cat group_vars/all/secrets.yml           # illisible : $ANSIBLE_VAULT;1.1;AES256…
ansible-vault view group_vars/all/secrets.yml
```

> 💡 On fera mieux au chapitre 20 avec **Vault** (HashiCorp) et **SOPS**. Ansible Vault reste très répandu et utile à connaître.

### Étape 9 — Tester les rôles avec Molecule

**Molecule** teste un rôle dans un environnement jetable (ici un conteneur Docker sur la devbox) : il crée l'environnement, applique le rôle, vérifie l'**idempotence** (un 2ᵉ passage sans changement), lance des vérifications, puis détruit tout.

```bash
# Sur la devbox
pipx install molecule
pipx inject molecule molecule-plugins[docker]
cd ~/homelab/ansible/roles/base
molecule init scenario --driver-name docker
```

Remplace `molecule/default/molecule.yml` :

```yaml
---
driver:
  name: docker
platforms:
  - name: ubuntu-test
    image: geerlingguy/docker-ubuntu2404-ansible:latest   # image Ubuntu avec systemd, faite pour les tests
    command: ""
    privileged: true
    cgroupns_mode: host
    volumes:
      - /sys/fs/cgroup:/sys/fs/cgroup:rw
provisioner:
  name: ansible
verifier:
  name: ansible
```

Et `molecule/default/verify.yml` :

```yaml
---
- name: Vérifications
  hosts: all
  become: true
  tasks:
    - name: SSH n'accepte pas les mots de passe
      ansible.builtin.command: sshd -T
      register: sshd
      changed_when: false
      failed_when: "'passwordauthentication no' not in sshd.stdout"

    - name: nftables est actif
      ansible.builtin.service_facts:

    - name: Vérifier l'état de nftables
      ansible.builtin.assert:
        that: ansible_facts.services['nftables.service'].state == 'running'
```

```bash
molecule test
```

✅ La séquence `create → converge → idempotence → verify → destroy` se termine sans erreur. L'étape **idempotence** échoue si une tâche affiche `changed` au second passage.

### Étape 10 — Qualité et CI

```bash
cd ~/homelab/ansible && ansible-lint
```

Ajoute un job à la CI :

```yaml
  ansible:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - run: pip install ansible ansible-lint molecule "molecule-plugins[docker]"
      - run: ansible-lint
        working-directory: ansible
      - run: molecule test
        working-directory: ansible/roles/base
```

### Étape 11 — Une seule commande pour tout le lab

```makefile
lab-up: ## Crée et configure tout le lab
	cd infra/lab && terragrunt run --all apply --non-interactive
	cd ansible && ansible-playbook playbooks/site.yml
```

```bash
cd ~/homelab && make lab-destroy && time make lab-up
```

✅ Les VM sont recréées **et** configurées, sans intervention. Note le temps.

---

## 💥 On casse

<details>
<summary>1. La dérive de configuration</summary>

- Sur `test-1`, modifie à la main `/etc/ssh/sshd_config.d/10-durcissement.conf` (passe `PasswordAuthentication yes`).
- `ansible-playbook playbooks/site.yml --check --diff --limit test-1` → Ansible montre la différence et la **corrigerait**.
- Lance sans `--check` : le fichier est remis en état, SSH rechargé.
- Leçon : relancer Ansible régulièrement (en CI planifiée, par exemple) remet les machines en conformité.

</details>

<details>
<summary>2. Une tâche non idempotente</summary>

- Ajoute au rôle `base` : `- ansible.builtin.shell: echo "passage" >> /var/log/passages.log`
- `molecule test` échoue à l'étape *idempotence*.
- Correction : supprimer la tâche, ou utiliser un module adapté (`lineinfile`), ou `changed_when: false` si la commande ne modifie vraiment rien.

</details>

<details>
<summary>3. Une configuration SSH invalide</summary>

- Ajoute une ligne invalide dans `sshd-durcissement.conf.j2` (ex. `Portt 22`).
- Le playbook **échoue sur la tâche** grâce à `validate:`, et l'ancien fichier reste en place : tu n'es pas bloqué dehors.
- Retire `validate:` pour voir la différence… sur une VM de test que tu peux recréer avec Terraform.

</details>

<details>
<summary>4. Une machine injoignable</summary>

- Éteins `test-2` (`ssh pve2 qm stop 132`), lance le playbook.
- `test-2 : UNREACHABLE`, mais les autres machines sont traitées normalement.
- Relancer seulement les machines en échec : `ansible-playbook playbooks/site.yml --limit @playbooks/site.retry` (si `retry_files_enabled` est activé), ou `--limit test-2`.

</details>

---

## ❓ Questions de compréhension

1. Pourquoi dit-on qu'Ansible est « sans agent » ?
2. Qu'est-ce que l'idempotence, et comment la vérifier ?
3. Quand un handler s'exécute-t-il ?
4. Où mettre la valeur par défaut d'une variable de rôle ? Et une valeur propre à un groupe ?
5. Ansible ou cloud-init : qui fait quoi ?
6. À quoi sert `validate:` sur un `template` ?

<details>
<summary>Réponses</summary>

1. Rien n'est installé en permanence sur les cibles : Ansible se connecte en SSH, envoie de petits programmes Python, les exécute et les supprime.
2. Relancer la même configuration ne change rien si l'état est déjà bon. On le vérifie en lançant deux fois : le second passage doit afficher `changed=0` (c'est ce que fait l'étape *idempotence* de Molecule).
3. À la fin du play (ou d'un `flush_handlers`), et seulement si une tâche qui l'a notifié a affiché `changed`.
4. Dans `defaults/main.yml` du rôle ; dans `group_vars/<groupe>.yml` pour un groupe.
5. cloud-init fait le **strict minimum au premier démarrage** (utilisateur, clé, réseau) ; Ansible applique et maintient **toute la configuration** ensuite, et peut être relancé à volonté.
6. À tester le nouveau fichier avant de remplacer l'ancien : une erreur de syntaxe n'est jamais mise en place.

</details>

## 📝 Journal

L'idempotence avec tes mots, la structure d'un rôle, ton temps de `make lab-up`.

## 📚 Doc officielle

- Ansible : https://docs.ansible.com/ansible/latest/ (*Getting started*, *Playbook guide*, *Roles*)
- Précédence des variables : https://docs.ansible.com/ansible/latest/playbook_guide/playbooks_variables.html#variable-precedence-where-should-i-put-a-variable
- Index des modules : https://docs.ansible.com/ansible/latest/collections/index_module.html
- Molecule : https://ansible.readthedocs.io/projects/molecule/
- ansible-lint : https://ansible.readthedocs.io/projects/lint/
- Rôles de Jeff Geerling (excellents exemples à lire) : https://github.com/geerlingguy
