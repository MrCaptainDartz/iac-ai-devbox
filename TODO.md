# 📋 Roadmap & Architecture — Sandbox d'agent IA

Document récapitulatif : état déployé, modèle de composants, et feuille de route **dans l'ordre d'implémentation**.

> **Ce projet est une sandbox générique et composable**, pas une solution pour un cas d'usage particulier. Le socle (contrôle d'egress + gateway d'inférence) est toujours déployé ; le broker git est l'extension d'une Devbox ; et le harnais s'installe **dans une microVM**, une par tâche (Phase 14). Voir §2.

---

## 🎯 0. Principes directeurs

### Objectif du projet

Fournir une **sandbox d'exécution pour agent IA**, réutilisable et opensourcable, avec trois propriétés non négociables :

1. **Harness-agnostic.** Hermes, OpenClaw, Smolagents, ou n'importe quoi d'autre. Le socle ne présuppose rien du harnais : il sécurise l'environnement d'exécution autour de lui, et l'installation est un **provider interchangeable**. `dev_name` est une variable (déjà propagée partout, ex. `podman_rootless_dev_name: "{{ dev_name }}"`). Aucun chemin, nom d'unité ou utilisateur ne doit être codé en dur.
2. **Composable.** Chaque capacité est un rôle activable par un flag, dans le style existant (`inference_gateway_enabled`, `ollama_enabled`, `security_hardening_*_enabled`). Rien d'obligatoire au-delà du socle.
3. **Sans spécificité de déploiement.** Aucune valeur propre à une installation dans le code ou la doc : hôtes, IP, modèles, providers, allowlists, entrypoints et clés sont des variables. Un utilisateur doit pouvoir déployer sans modifier un template.

> **Le projet livre des implémentations, pas seulement des abstractions.** Exactement comme `ollama` est *une* implémentation possible de l'inférence (derrière la table d'alias du gateway), le projet **livrera un** provider d'installation de harnais (`harness_provider: hermes`), à créer en Phase 13. C'est une commodité assumée, pas une entorse au principe : le socle reste agnostique, et supporter un autre harnais consiste à ajouter un rôle provider — le chemin prévu, documenté en Phase 13.

### Ce que la sécurité doit réellement protéger

Le durcissement système actuel (SSH, fail2ban, auditd, AppArmor, sysctl, gVisor) protège bien **la VM**. Ce n'est pas là qu'est le risque principal.

La menace réelle : **le LLM est manipulé** (injection de prompt via du contenu non fiable, ou mésalignement) et utilise **ses propres pouvoirs légitimes**. Un agent injecté n'a pas besoin de s'échapper d'un conteneur — il a un shell et un accès réseau. Le durcissement système n'y répond pas ; la **limitation des pouvoirs** si.

### Les deux invariants

1. **Pas de droit d'application.** L'agent peut *proposer*, jamais *appliquer*. En GitOps, une branche ne déploie rien : le dommage exige un merge, et le merge est un geste humain. La protection de branche côté forge est le contrôle porteur.
2. **Aucun credential dans la zone où le modèle s'exécute.** Règle générale de composition :

> **Un composant vit dans la zone agent tant qu'il ne détient aucun secret. Dès qu'il en détient un, il rejoint la zone de confiance** — utilisateur système dédié, sans droits, qui n'exécute jamais de code produit par le modèle.

C'est cette règle qui rend le broker optionnel : s'il n'y a aucun secret à détenir, il n'y a pas de zone de confiance à déployer.

### Corrections de cadre (affirmations fausses du README/TODO actuel)

| Affirmation | Réalité |
|---|---|
| Le diagramme montre l'agent *dans* un sandbox de conteneurs | Historiquement le processus agent tournait **nu** sur la VM. Depuis la Phase 14 il tourne dans une **microVM** (noyau propre), par tâche — mais `orca serve` et le démon `msb` restent nus sur l'hôte, et c'est pourquoi le contrôle porte aussi sur leurs **pouvoirs** (egress, credentials). |
| « Bloquer l'egress via UFW pour l'utilisateur de l'agent » | **UFW ne filtre pas par utilisateur** — il n'expose pas le match `owner`. Ça se fait en nftables (`meta skuid`) ou via `before.rules` (Phase 1). |
| « Le fournisseur d'inférence lié à `127.0.0.1` empêche l'exposition réseau » | Vrai pour l'**entrée**. Si le provider route vers un service distant, la sortie dépend du contrôle d'egress (Phase 1 → Phase 3). Le projet doit rendre les deux cas possibles. |
| Une allowlist git filtrée par méthode HTTP | `git clone` **et** `git push` sont tous deux des `POST` (`git-upload-pack` / `git-receive-pack`). Lecture/écriture se distinguent par le **chemin**, pas par la méthode. |

### Arbitrages documentés (génériques)

À ne pas re-litiger sans raison nouvelle. Laissés à l'appréciation de l'utilisateur, pas verrouillés par le projet.

- **Généricité de l'egress.** Un broker est spécifique à un cas d'usage ; un proxy à allowlist configurable est le primitif qui permet à **n'importe quel** déploiement de déclarer sa politique sans écrire de code. Les deux coexistent : le réseau (Phase 1) est le socle, le proxy (Phase 3) est la couche d'adaptation, les brokers (Phases 4-5) sont les intégrations étroites.
- **Inférence distante.** Si le provider est distant (API), le contenu des prompts sort du périmètre : la *destination* est filtrable par le proxy (niveau 1), le *contenu* ne l'est qu'avec interception TLS (niveau 2). Le projet ne l'interdit ni ne le favorise.
- **Une seule VM.** La frontière interne entre les deux zones est faible (même noyau). Acceptable tant qu'aucun secret d'infrastructure n'entre en jeu.
- **Jeton de forge injecté par proxy.** Jamais dans l'espace d'adressage du harnais, jamais dans son environnement. Le bornage vient de la protection de branche, pas du proxy.

- **Où vit un credential : chez qui peut le frapper.** Ce qui est frappé par un service distant ne peut pas être *sourcé* depuis un coffre local — au mieux un second domicile, et le livrer supposerait que la VM lise un secret qu'elle n'a pas le droit de lire. Ce qui est écrit par le déploiement (un mot de passe de base, une clé d'API) peut l'avoir pour source. Entre les deux, ce qui est frappé **une fois puis illisible** (un PAT de forge, Phase 5) : la seule copie restante est celle du déploiement, donc le coffre y est à sa place. La consommation est un axe séparé : le domicile se choisit à la source, la livraison dépend du consommateur.

---

## 🏗️ 1. État déployé

La machine est **construite par le dépôt, de zéro** : elle a été détruite et recréée plusieurs fois
pendant la mise au point, et c'est le mode de livraison assumé (aucun rôle de migration ne répare une
installation existante). Dernier passage, sur VM vierge : **play 236 ok / 0 échec**, **audit 51/51**.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  Proxmox VE (KVM, cpu_type = host → /dev/kvm dans le guest)                  │
│  ┌───────────────────────────────────────────────────────────────────────┐  │
│  │  Devbox (Ubuntu 26.04 · UFW · Fail2ban · auditd · unattended-upgrades) │  │
│  │                                                                        │  │
│  │   ZONE DEV — exécute, ne détient aucun secret     uid=dev (0750)       │  │
│  │   • orca serve (runtime ADE, LAN 10.20.0.0/16, jeton d'appareil)       │  │
│  │   • msb (libkrun/KVM) → une microVM par workspace (Phase 14)           │  │
│  │   • egress : internet public OUI · LAN/CGNAT/link-local NON             │  │
│  │   • loopback : 3 portes — gateway 4000, relais 2222, API Orca 6768      │  │
│  │                                                                        │  │
│  │   COMPTES À CLÉ — aucun code produit par le modèle    (homes 0700)     │  │
│  │   • infer-gateway → clé du provider + table d'alias (127.0.0.1:4000)   │  │
│  │   • git-broker    → clé de déploiement + relais SSH (127.0.0.1:2222)   │  │
│  └───────────────────────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────────────────────┘
```

### Protections déjà actives

1. **Provisioning (OpenTofu)** : Cloud-Init, `qemu-guest-agent`, Virtio-RNG, passthrough PCI optionnel,
   et `cpu_type = "host"` — sans lui, pas de `/dev/kvm`, donc pas de sandbox.
2. **Hardening hôte** : SSH par clés (post-quantique, `AllowUsers`, pas de root), UFW + Fail2ban,
   unattended-upgrades, sysctl/AppArmor/auditd, `limits.d`, umask `027`.
3. **Compte `dev`** : non-root, home `0750`, linger systemd, sudoers limité à `systemctl restart` de
   son unité. C'est lui qui exécute — rien d'autre.
4. **Egress par uid** (`dev_egress`, table nftables chargée par `dev-egress.service`) : internet public
   joignable, **plages internes refusées** (RFC1918, CGNAT, link-local, ULA) **sauf une exception
   déclarée** — l'API de la forge, en un `hôte:port`, résolue au play et re-résolue par l'audit, parce
   que le proxy de `msb` tourne sous l'uid `dev` (mesuré 25/11/2026) —, résolution de noms par le
   résolveur **déclaré** (le stub `127.0.0.53`, mesuré), et le loopback réduit à une **allowlist de
   portes** (sans `6768`). Appliqué **tôt** dans le play et **jamais levé** : il autorise l'internet, donc le
   provisioning n'a plus besoin de fenêtre — plus de fail-open, plus de marqueur, plus d'alerte de
   fenêtre.
5. **Gateway d'inférence** (`inference-gateway.service`, compte `infer-gateway`) : alias obligatoire
   (`author`, `verifier`, …), clé du provider dans son home `0700`, port amont (`11434`) fermé à `dev`
   — donc la table d'alias ne se contourne pas.
6. **Relais git** (`git-broker-ssh.service`, compte `git-broker`) : façade SSH loopback dont le compte
   a **le relais pour shell** ; chaque session est reconstruite à partir du verbe et du dépôt reconnus,
   jamais rejouée. L'agent ne détient qu'une clé **factice** ; la clé de déploiement vit dans le home
   du relais. Le **jeton d'API** de la forge n'est pas un credential git : il reste sur l'hôte
   (`/etc/devbox/forge.token`, `0640 root:dev`) et n'entre dans la sandbox que sous forme de
   **placeholder substitué par `msb`** pour l'hôte de la forge — l'agent voit `$FORGE_TOKEN`, jamais
   la valeur, et le placeholder est refusé partout ailleurs.
7. **Runtime Orca** (`orca-server.service`, uid `dev`) : écoute LAN bornée par UFW aux réseaux
   déclarés, URL d'appairage publiée dans le journal (root-only). La porte loopback `6768` n'est plus
   justifiée par personne — et c'est mesuré : le CLI parle par **sockets unix**
   (`~/.config/orca/o-<pid>.sock`, `daemon/.p…`), 6768 ne sert qu'aux clients appairés. Porte et sonde
   d'audit (écrite pour `00-atlas`) sont donc à retirer.
8. **Runtime des sandboxes** (`msb`, phase 14) : installé, épinglé, vérifié par `msb doctor` **en tant
   que `dev`** ; `dev` est dans le groupe `kvm`. Les workspaces, eux, restent à câbler.
9. **Outillage, dans l'image** : binaires épinglés, sommes des éditeurs vérifiées, et **prouvés
   exécutables par `dev`** en fin de play.
10. **Audit** (`audit.yml`) : sondes d'**effet** — la table vivante et non `is-active`, les portes
    joignables depuis `dev`, l'internet joignable et l'intérieur non, les comptes à clé illisibles par
    `dev`, les écouteurs contre l'ensemble déclaré, le durcissement des unités, auditd, journal borné.

## 🧩 2. Modèle de composants

Chaque composant est un rôle activable, dans le style existant.

| Composant | Rôle | Flag | État |
|---|---|---|---|
| Contrôle de l'egress par uid | `dev_egress` | `dev_egress_filter_enabled` | **Socle**, déployé |
| Gateway d'inférence (clé du provider) | `inference_gateway` | `inference_gateway_enabled` | **Socle**, déployé |
| Client d'inférence (`:cloud` seulement) | `ollama` | `ollama_enabled` | Déployé, signin opérateur |
| Broker git (SSH ré-originé) | `git_broker` | `git_broker_enabled` | Déployé |
| Runtime Orca (`orca serve`) | `orca_server` | `orca_server_enabled` | Déployé (Phase 12) |
| Outillage de vérification | image `devbox/workspace` | `workspace_image_mode` | Déployé (dans l'image) |
| Runtime des sandboxes (`msb`) | `devbox` | `devbox_msb_enabled` | Déployé (runtime) — Phase 14 pour les workspaces |
| Pi (agent d'Orca) + skills `pstack`, **dans l'image** | `devbox` | — | Phase 13 |
| Aiguilleur : **bots Orca** + automatisations | aucun code | — | Phase 17 |
| Verrou de vérification (`auto-verify`) | extension Pi | — | Phase 15 |
| Filtre anti-fuite de secrets | extension Pi + callback gateway | — | Phase 16 |
| Règles de lint globales | `agent_lint_rules` | — | Phase 17 |
| Raccourcis | `Makefile` | — | Phase 18 |

**Trois invariants portent tout le reste** : le compte `dev` n'exécute que du code produit par le
modèle *dans une sandbox* ; les deux comptes qui détiennent une clé (`infer-gateway`, `git-broker`)
n'en exécutent aucun ; et la forge, pas la VM, borne ce qu'un agent peut appliquer.

**Assemblages :**

- *Devbox mono-projet* : socle + broker git + `orca_server` + une sandbox par workspace.
- *DevHub multi-projets* : le même, avec ~15 dépôts déclarés et **un bot Orca par domaine** (Phase 17).
- *Socle nu* (sans Devbox) : `dev_egress` + `inference_gateway`, rien d'autre.

### Variables (conventions existantes)

```yaml
# --- Zone agent (existant, agnostique) ---
dev_name: "dev"                  # le compte du runtime hôte : orca, msb, le helper
# L'entrypoint est la seule chose à renseigner côté harnais (Phase 13) :
# harness_exec_start: "/usr/local/bin/pi ..."

# --- Socle ---
dev_egress_filter_enabled: true   # filtre l'egress de la zone agent (portes loopback déclarées)
dev_egress_loopback_extra_ports: []  # 22 et 53 sont refusés par assertion, jamais des portes

# --- Moteur de conteneurs : rootless Podman + crun, aucun runtime OCI ajouté ---
podman_rootless_netns: ""            # défaut Podman ; le conteneur de worktree demande host lui-même

# --- Zone de confiance ---
broker_name: "broker"               # utilisateur système ; tout composant qui détient un secret

# --- Inférence : le provider est un choix de l'utilisateur ---
inference_gateway_enabled: true
inference_gateway_port: 4000
inference_gateway_upstream_url: "http://127.0.0.1:11434"  # amont local ; son port est fermé à l'agent
# Table d'alias obligatoire : alias vu par l'agent -> modèle réel du provider. Le préfixe
# choisit l'endpoint amont (ollama_chat/ pour le chat, ollama/ pour les embeddings).
inference_gateway_models:
  - alias: author
    model: "ollama_chat/<modèle-auteur>"
  - alias: verifier                  # famille de modèle DIFFÉRENTE de author
    model: "ollama_chat/<modèle-vérifieur>"
inference_gateway_debug_logging: false  # flux de débogage, pas une piste d'audit

# --- Client d'inférence : modèles :cloud uniquement, aucun modèle local sur la Devbox ---
ollama_enabled: true
ollama_signin_required: true         # OAuth interactif : le premier déploiement s'arrête là (Ph. 11)
ollama_models:
  - <modèle>:cloud

# --- Outillage de vérification (Phases 1 et 11) ---

# --- Extension : broker git (transport SSH ré-originé) ---
git_broker_enabled: true
git_broker_ssh_port: 2222           # façade SSH loopback : l'agent garde un git natif
git_broker_forge_ssh_user: git      # la même forme sur Forgejo, GitLab et GitHub
git_broker_forge_ssh_host: ""
git_broker_forge_ssh_port: 22       # ssh.github.com sert 443 quand 22 est filtré
git_broker_repos: []                # les seuls dépôts atteignables : ["owner/repo.git"]
git_broker_forge_host_key: ""       # la ligne known_hosts de la forge, épinglée (ssh-keyscan)
# La clé du COMPTE machine sur la forge (une par forge) : un secret, hors dépôt. Générée au premier
# play si elle manque, puis le play s'arrête pour qu'on enregistre sa moitié publique côté forge.
git_broker_forges:
  - name: forgejo
    key_src: "{{ playbook_dir }}/output/forgejo-bot.key"
# Le jeton d'API de la forge (pour que l'agent ouvre sa PR) n'est PAS un credential git : il reste
# sur l'hôte et n'entre dans la sandbox que substitué par msb (Phase 14).
git_broker_forges:
  - name: forgejo
    api_token_src: "{{ playbook_dir }}/files/forgejo.token"   # PR + LFS, par forge
devbox_internal_ca_src: ""          # CA racine de la forge, si elle n'est pas publiquement approuvée
```

### Ce que la Devbox ajoute, et où c'est décidé

| Sujet | Décision | Phase |
|---|---|---|
| Runtime de conteneurs | Rootless Podman + `crun`, **aucun** noyau utilisateur (gVisor, Sysbox) | 10 |
| Egress public | Proxy L7 **retiré** : internet joignable, intérieur refusé par nftables | 14 |
| Inférence | Ollama `:cloud` uniquement ; alias `author`/`verifier` de familles différentes | 11 |
| Serveur d'ADE | `orca serve` sous `uid=agent`, porte LAN, jamais une porte pour la zone agent | 12 |
| Harnais | Pi, configuré sur le gateway, skills `pstack` épinglées | 13 |
| Isolation par workspace | Une microVM `msb` par workspace, clone git par tâche, `provisioned-root` | 14 |
| Vérification | Hook `turn_end` : `verify.sh` + `/interrogate` multi-modèle, boucle bornée | 15 |
| Secrets | DLP dans l'extension Pi + callback `pre_call` du gateway ; plus de proxy d'injection HTTP | 16 |
| Règles communes | `/opt/agent-lint-rules` en lecture seule, règle méta anti-suppression | 17 |

## 🗺️ 3. Feuille de route

### Socle

#### ✅ Phase 0 — Corrections documentaires *(faite)*

- [x] Corriger les quatre affirmations du §0 dans le README et ce TODO.
- [x] Retirer du README la roadmap obsolète (« L7 Egress Proxy, Zero-Secret credential injection ») et la remplacer par le renvoi à §2.
- [x] Vérifier qu'aucune valeur propre à un déploiement ne figure dans les templates ou la doc.
  - **Corrigé** : `ollama_models` livrait `kimi-k2.7-code:cloud` (README + `all.yml.example`) → petit modèle local par défaut, les modèles distants passent en commentaire.
  - **Corrigé** : `variable "vm_config"` portait une topologie de VM **en défaut** (`vm-ai` sur `pve-node1`, `10.0.0.1/24`, `vlan_id 100`). Défaut supprimé → la variable devient requise ; la topologie vient de `terraform.tfvars`, où elle appartient.
  - **Laissé volontairement** : les IP d'exemple dans les `description` de `variables.tf` et dans `terraform.tfvars.example`. Un fichier d'exemple est fait pour ça, et ce ne sont pas des valeurs de déploiement réelles.

**Pourquoi en premier :** ces affirmations fausses créent un faux sentiment de sécurité — précisément ce qui fait qu'on ne met pas en place le contrôle qui manque.

#### ✅ Phase 1 — Contrôle de l'egress par uid *(faite)*

L'allowlist devient **structurelle** (topologie) au lieu d'être content-based : si la zone agent n'a pas de route, il n'y a rien à filtrer au L7. C'est le socle de la Phase 3.

**Ne dépend que de l'uid du harnais** (`dev_user` est déployé), pas de l'installation du harnais ni de son unité (Phase 13).

**Option A retenue** — table nftables dédiée, testable seule, indépendante d'UFW. UFW garde l'ingress et son propre OUTPUT ; les deux coexistent.

**Règles déployées.** Le snippet initial était incomplet sur trois points — IPv6, plages subuid, DNS — tous corrigés :

```nft
table inet dev_egress {
  chain output {
    type filter hook output priority -50; policy accept;

    # Aucune résolution de noms : le stub loopback relaie en amont sous son propre uid.
    meta skuid { <uids> } ip daddr 127.0.0.0/8 udp dport 53 counter drop
    meta skuid { <uids> } ip daddr 127.0.0.0/8 tcp dport 53 counter drop
    meta skuid { <uids> } ip6 daddr ::1 udp dport 53 counter drop
    meta skuid { <uids> } ip6 daddr ::1 tcp dport 53 counter drop

    # Loopback uniquement. Le `drop` a lieu dans le hook output local : l'émetteur
    # échoue immédiatement et rien ne fuit en réponse.
    # Le log throttlé est une règle SÉPARÉE : `limit` est un match, donc dans la
    # règle de drop il ferait sauter le drop au-delà du seuil (filtre ouvert).
    meta skuid { <uids> } ip daddr != 127.0.0.0/8 \
      limit rate 6/minute burst 12 packets log prefix "dev-egress-drop: "
    meta skuid { <uids> } ip daddr != 127.0.0.0/8 counter drop
    meta skuid { <uids> } ip6 daddr != ::1 counter drop
  }
}
```

`<uids>` = uid du harnais **+ ses plages subuid**, résolus à l'exécution (`id -u`, `/etc/subuid`) : l'uid n'est pas fixé par `dev_user`.

**Ce que les mesures ont établi** — plusieurs hypothèses sont tombées :

| Point | Résultat mesuré |
|---|---|
| Ordre des hooks | UFW est en `priority filter` (= 0) : le `drop` à `-50` passe avant et est **terminal**. UFW ne peut pas le court-circuiter. Vérifié. |
| Conteneurs (réseau propre) | Atteignent l'extérieur filtre levé, **timeout filtre actif** (A/B) : `meta skuid` couvre pasta/netavark. |
| Contournement `--network=host` | **Réel** : uid hôte mesuré **100999** (plage subuid), pas celui du harnais. C'est l'inclusion des plages subuid dans le jeu d'uids qui le bloque — et elle redevient structurante en Phase 14, le conteneur de worktree utilisant `--network=host` pour joindre les portes loopback. |
| Latence | Résolution bloquée mesurée à **~0 s** : le `drop` en hook output fait échouer `sendto` immédiatement. Le « ~5 s » supposé était faux. |
| Limiteur de log | `limit` est un **match** : placé dans la règle de drop, il fait sauter le `drop` au-delà du seuil — le filtre échouait **ouvert**. Mesuré sous charge : **37 paquets sur 50 acceptés**. Le log throttlé est donc une règle à part, et le `drop` inconditionnel. |
| Volume de test | Le défaut ci-dessus est passé inaperçu parce que tous les tests étaient à faible volume, sous le seuil du limiteur. **Tout limiteur de débit doit être testé au-dessus de son seuil.** |
| IPv6 | `ip daddr` ne matche que l'IPv4 : sans `ip6 daddr != ::1`, l'agent sort par IPv6. |

**Ordre dans le play : `dev_egress` est le DERNIER rôle** ; les `pre_tasks` lèvent le filtre pour la durée du run.

- [x] **Pas de migration UFW → nftables** : UFW reste pour l'ingress (fail2ban dépend de son action), l'egress par uid s'ajoute à côté.
- [x] Uid **numériques** dans la conf finale.
- [x] `dev_egress_filter_enabled: false` retire table, unité et fichier (vérifié : egress de l'agent rouvert).
- [x] Interaction UFW ↔ nftables vérifiée empiriquement, **reboot compris**.
- [x] Persistance par `dev-egress.service` dédiée (`oneshot`, `Before=network.target`), **jamais `nftables.service`** : le `/etc/nftables.conf` stock commence par `flush ruleset` et effacerait UFW au boot.
- [x] `ExecStartPost` vérifie que la table est chargée : un échec ne peut pas laisser la zone ouverte en silence.

**Le piège qui a failli passer.** Une unité `oneshot` + `RemainAfterExit` reste « active » indéfiniment : la table détruite par la levée n'était **pas** réappliquée, pendant que `systemctl is-active` répondait `active`. Le rôle lit désormais **la table vivante**. Un contrôle de sécurité doit vérifier l'**effet**, pas l'état déclaré.

**Fenêtre assumée.** Un run qui échoue avant le dernier rôle laisse la zone agent ouverte jusqu'au run suivant — prix de ce choix, retenu parce que le provisioning installe `nvm`/`npm` **en tant que harnais** et a besoin du réseau. La Phase 6 **doit** donc asserter dans `make audit` que la table est chargée, sinon la fenêtre est indétectable.

**Suites.** Phase 3 : le blocage DNS **reste** — le résolveur en zone de confiance annoncé ici ne s'est pas révélé nécessaire, et la raison est écrite au §4. Phase 13 : l'unité du harnais devra déclarer `After=dev-egress.service` — la couche `IPAddressDeny` reste utile en complément, elle ne remplace pas ce rôle. **Phase 12** : un serveur en écoute LAN sous l'uid `dev` a besoin d'accepter les réponses d'une connexion entrante (`ct state established,related`) **avant** le `drop` — sans quoi ses SYN-ACK sont jetés et le port paraît mort. C'est une règle de réponse, pas une porte : aucune sortie nouvelle ne s'ouvre.

**Constaté au passage, non traité ici :**

- **`-e dev_egress_filter_enabled=false`** passe la *chaîne* `"false"`, qu'Ansible refuse comme conditionnel. Utiliser la forme JSON. Vaut pour tous les flags `*_enabled`.
- **`nvm` exécute `npm update -g` sans condition** à chaque run : c'est ce qui rend la levée du filtre nécessaire, et une surface de supply chain à revoir (Phase 7).
- **`sudo -u {{ dev_name }}` depuis `/home/ubuntu`** échoue (`0750` sur les deux homes) : préfixer par `cd /tmp` ou `-H`.

#### ✅ Phase 2 — Gateway d'inférence *(faite)*

Composant qui rend le **provider d'inférence interchangeable** et qui soustrait au harnais jusqu'au **nom** des modèles : l'agent demande un rôle (`reasoning`, `execution`), la table d'alias traduit vers le modèle réel. Changer de provider ne touche pas la configuration de l'agent.

Implémentation : **litellm** (`inference-gateway.service`), HTTP simple sur `127.0.0.1:4000`, sans CA ni interception TLS (niveau 2 = Phase 3).

- [x] Reverse proxy loopback, HTTP simple : le provider peut être local (Ollama) ou distant, et c'est le gateway qui fait le TLS amont.
- [x] **Clé du provider détenue par le gateway**, référencée en `os.environ/...` depuis un fichier d'environnement en `0600` : ni dans le config, ni dans un diff, ni dans l'espace du harnais.
- [x] **Table d'alias obligatoire** — alias vu par l'agent → modèle réel. Un modèle non déclaré est refusé en **400** (`ProxyModelNotFoundError`) : c'est une allowlist stricte, sans mécanisme séparé.
- [x] **Zone de confiance** : le gateway tourne sous `broker`, jamais sous l'uid du harnais, **même sans clé** — un seul chemin de code, et l'agent ne peut ni l'arrêter ni lire sa config.
- [x] **Port amont fermé à la zone agent** (le port du provider n'est pas une porte déclarée de l'allowlist, qui dérive des ports des composants) : sans ça l'agent appelle Ollama en direct et la table d'alias ne restreint rien.
- [x] `inference_gateway_enabled: false` retire unité, config et venv **et rouvre le port amont** (vérifié). Rebond après reboot et réversibilité vérifiés sur la VM.
- [x] Le rôle `ollama` existant reste **inchangé** : le gateway est une couche au-dessus, pas un remplacement.

**Deux pièges d'ordre, trouvés par les tests de réversibilité :**

- **`trust_zone` tourne avant ses dépendants**, donc au tear-down `userdel` échoue (« user broker is currently used by process N ») : le service du gateway tourne encore sous cet uid. Le rôle arrête donc les unités listées dans `trust_zone_dependent_units` avant de supprimer le compte — vérifié : plus aucun processus sous un uid supprimé après coup.
- **Zone désactivée alors que le gateway la réclame** : le play échoue **proprement**, avec un message qui dit quoi faire (`trust_zone_enabled`, ou `inference_gateway_user`). Un échec bruyant vaut mieux qu'une unité déployée avec un `User=` inexistant.

**Ce que les mesures ont établi** — trois leviers supposés se sont révélés **inertes**, et c'est le genre d'erreur qui ne se voit pas à l'œil nu :

| Point | Résultat mesuré |
|---|---|
| Préfixe du provider | `ollama_chat/` frappe `/api/chat` (tool calling) ; `ollama/` frappe `/api/generate` — et **l'endpoint embeddings n'est mappé que pour `ollama/`**. Un préfixe unique ne peut donc pas servir un modèle de chat **et** un modèle d'embedding : le préfixe se déclare **par alias**. Constaté en 400 « Unmapped LLM provider for this endpoint ». |
| Quotas `rpm`/`tpm` | **Non appliqués** : 80 requêtes parallèles, 80 × 200. Ce sont des entrées de *routage*, pas un limiteur. |
| `max_parallel_requests` + `enable_pre_call_checks` | **Non appliqués** : 6 concurrentes passées pour une limite de 4. |
| `global_max_parallel_requests` | **Non appliqué** : 6 concurrentes pour une limite de 3. |
| `turn_off_message_logging` | Rien de visible ; `DETAILED_DEBUG` journalise bien le prompt (**5 occurrences**), mais au prix de **135 lignes de journal pour une seule requête** d'embedding. Flux de débogage, pas piste d'audit → le flag porte son vrai nom. |
| Interpréteur du venv | `uv` installe CPython sous **`/root`**, hors de portée de `broker` — et `ProtectHome=true` masque `/root` de toute façon. Le venv reste **root-owned** pour que le service ne puisse pas réécrire le code qu'il exécute (`ProtectSystem=strict`) : `UV_PYTHON_INSTALL_DIR` déplace l'interpréteur, et le groupe donne la lecture seule. |

**Ordre dans le play** : `trust_zone` puis `inference_gateway`, après `ollama` et avant `dev_egress` qui reste **dernier**.

**Corrigé après une review externe :** `api_base` n'est plus appliqué qu'aux modèles du provider **local** (`ollama`/`ollama_chat`) — un modèle distant partait sinon vers l'URL locale d'Ollama ; les règles de blocage du port amont couvrent désormais **IPv6** (`ip6 daddr ::1`, compteur vérifié à 4 paquets) alors que la leçon IPv6 de la Phase 1 n'y avait pas été appliquée ; un **pré-vol** dans `pre_tasks` valide la table d'alias **avant** la levée du filtre, pour qu'un run voué à l'échec n'ouvre pas la zone agent ; `broker_name == dev_name` est refusé (les deux zones fusionneraient sous un uid).

**Deux points de cette review ont été rejetés, mesures à l'appui** — à ne pas re-litiger sans fait nouveau :

| Point | Ce qui a été mesuré |
|---|---|
| Entourer les clés de guillemets dans `gateway.env` (« un `#` interne serait vu comme un commentaire ») | **Faux** : `PLAIN=ab#cd ef` se charge en `[ab#cd ef]`. Et la correction **dégraderait** le cas réel : un espace de fin collé avec la clé est supprimé sans guillemets (`[abc]`) mais **préservé** avec (`[abc ]`), ce qui casserait l'authentification. |
| Conditionner le chown récursif du venv à la version installée (« 30-60 s par run ») | **2,05 s** mesurées pour **20 018 fichiers**. Et le gating rouvrirait le trou « groupe changé, version inchangée » : `broker_name` modifié → accès perdu sans que rien ne le signale. |

**Défaut trouvé en corrigeant :** `.version` était écrit **après** le chown récursif, donc le run suivant devait rattraper — idempotence décalée d'un run à chaque changement de version. Le chown est désormais la dernière étape du bloc.

**Ce qui reste dehors, et pourquoi :**

- **Ordre canonique du préfixe** et **compression de la partie volatile** : ce sont des contrats du **harnais** — c'est le client qui construit la requête. Un proxy qui réécrit le contenu envoyé est un piège de débogage. À documenter en Phase 13, pas à implémenter ici.
- **Quotas de tokens** : litellm ne les applique pas sans Redis (suivi d'usage) ni base de données (budgets, clés virtuelles). Ce serait un composant de plus, avec son propre secret, pour une borne que la Phase 6 peut obtenir par l'observation. Décision : **pas de quota**, mesures ci-dessus à l'appui.
- **Redaction** : `turn_off_message_logging: true` est le défaut, mais aucun callback n'est configuré — c'est une protection **prospective**, pas un contrôle actif. Dit tel quel plutôt que présenté comme acquis.
- **Inférence cloud sans compte Ollama** : un modèle `:cloud` s'enregistre sans compte (`ollama pull` le déclare), mais l'inférence en exige un — mesuré le 20/09/2026, `POST /v1/chat/completions` sur un alias cloud répond **401**, relayé fidèlement par le gateway, parce que `ollama_signin_required: false` et aucune `api_key` par entrée. **Choix assumé** : la connexion est interactive, donc incompatible avec un provisionnement automatique. Un modèle strictement local n'est pas concerné — et la chaîne agent → gateway → amont, elle, est prouvée par ce même échange.

**Trouvaille à traiter en Phase 6.** Les routes d'administration de litellm sont sur le loopback, donc **joignables par l'agent** (`/health`, `/metrics`, `/key/*`). Sans base de données, `model_list` n'est pas modifiable à chaud et la clé du provider n'est jamais renvoyée : l'impact est faible, mais c'est un chemin que l'agent a et que `make audit` doit connaître. L'UI d'admin est désactivée.

### Brique d'adaptation

#### ⛔ Phase 3 — Proxy egress L7 *(retirée en Phase 14)*

Le proxy (mitmproxy, allowlist, deux niveaux) a été **retiré avec le proxy d'injection** quand la
Devbox est passée aux microVM : le harnais tourne **dans** la sandbox, donc le risque visé — un
harnais compromis, une attaque de chaîne d'approvisionnement — ne sort plus de la VM. La politique de
destination est passée à la sandbox (`msb`, deny par défaut, plus fine que l'allowlist ouverte à
`*`), et le refus de l'**intérieur** est resté au niveau réseau (`dev_egress`), là où il couvre tous
les processus de la zone quel que soit leur namespace. Le relais git, lui, reste : aucun proxy
n'injecte dans un canal chiffré.

Ce que la phase avait établi et qui reste vrai ailleurs dans le dépôt :

- **`limit` est un match, pas une action** : placé dans une règle de `drop`, il fait sauter le drop
  au-delà du seuil (mesuré : 37 paquets sur 50 acceptés). Tout limiteur doit être testé au-dessus de
  son seuil, et le log throttlé est une règle séparée.
- **IPv6 se filtre à part** : `ip daddr` ne matche que l'IPv4 ; sans règle `ip6`, on sort par IPv6.
- **Les plages subuid comptent** : un conteneur en `--network=host` émet depuis une plage subuid, pas
  depuis l'uid du compte — d'où l'inclusion des subuid dans le jeu filtré.
- **Vérifier l'effet, pas l'état déclaré** : une unité `oneshot` + `RemainAfterExit` reste « active »
  après que la table a été détruite ; le rôle lit la table vivante.

### Extensions optionnelles

> Chaque extension ajoute un broker à la zone de confiance. **Aucune n'est requise** : un agent purement conversationnel n'a besoin ni de l'une ni de l'autre.

#### ✅ Phase 5 — Broker git *(faite ; moitié HTTP retirée en Phase 14)*

Le git de l'agent passe par une **façade SSH loopback** (`git-broker-ssh.service`, `127.0.0.1:2222`,
sous l'uid de la zone de confiance) dont l'unique utilisateur a pour shell un **relais** qui
ré-origine chaque session vers la forge avec la **clé de déploiement**, jamais avec celle de l'agent.
L'agent ne détient qu'une clé factice (`~/.ssh/id_ed25519_placeholder`, alias `git-broker`) qui
n'ouvre que ce relais.

- [x] Le relais **reconstruit** la commande à partir du couple verbe/dépôt qu'il a reconnu : il ne
  rejoue jamais la chaîne de l'agent, et tout argument surnuméraire, tout verbe inconnu, tout dépôt
  non déclaré est refusé **et journalisé** (`refused:`).
- [x] Dépôts atteignables : `git_broker_repos` uniquement, avec un contrôle de forme (lettres,
  chiffres, `.`, `_`, `/`, `-`, pas de slash final, pas de doublon) qui échoue avant de construire
  un relais cassé.
- [x] Clé de déploiement : générée sous `output/` si absente, jamais lue par l'agent ; `known_hosts`
  épinglé sur la ligne de la forge (`git_broker_forge_host_key`).
- [x] Porte loopback déclarée : `2222` rejoint `dev_egress_loopback_allowed_ports` quand le broker
  est actif, et l'audit vérifie qu'elle **répond** et que la zone de confiance reste illisible.
- [x] `git_broker_enabled: false` retire unité, conf, clé et bloc `~/.ssh/config`, et la porte.

**Ce que la Phase 14 a retiré, puis remplacé.** La **moitié HTTP** du broker (API de la forge,
statut CI, LFS via `token_proxy`) est partie avec le proxy d'injection. Elle est remplacée, pas
perdue : le worktree atteint la forge par **sa propre frontière de credentials** — un secret `msb`,
où la sandbox ne voit qu'un placeholder et où la substitution se fait hors du guest, pour l'hôte de
la forge seulement.

- **LFS** *(fait et mesuré de bout en bout le 25/11/2026)* : le relais **sert
  `git-lfs-authenticate`** comme la spec l'exige — `download|upload` en 3 mots → JSON
  `{href, header, expires_at}`.
  - **Forme d'authentification mesurée** : Forgejo refuse `Authorization: token` **et** `Bearer`
    (401), et accepte **Basic** (200, jeton en position utilisateur comme en position mot de passe).
    Le relais émet donc `Basic base64("$MSB_FORGE_TOKEN:")` — et **`msb` décode le Basic, substitue,
    ré-encode** (mesuré séparément avec httpbin dans les deux positions). Le broker ne détient
    toujours aucun credential HTTP.
  - **Bout en bout dans une sandbox** (`CaptainDartz-org/test-lfs`) : `git lfs track "*.bin"`,
    200 KiB de `urandom`, commit → le blob versionné est un **pointeur** (`oid sha256:702f78cd…`),
    push d'une branche `agent/lfsprobe/probe` (upload) ; puis **clone neuf** dans une autre
    répertoire → `probe.bin` revient à **200000 octets** avec le **même SHA-256** (download). Branche
    de test supprimée, sandbox et session retirées.
  - Le jeton vit dans `ansible/files/<forge>.token` (un par forge, comme la clé de compte) et n'est
    jamais monté : la sonde d'audit vérifie que la réponse ne contient **que** le placeholder.
- **PR** : le jeton est substitué de la même façon, l'agent appelle `tea`/`curl` sur l'API réelle.

### Hygiène

#### 🌟 Phase 6 — Observabilité & vérifications

À faire **avant** d'installer le harnais (Phase 13) : rien ne doit tourner sans être audité.

**Tout reste sur la VM pour l'instant** : il n'y a pas encore de destinataire distant où expédier et analyser les journaux. Ils vivent donc dans journald (persistant, `SystemMaxUse=500M`, root) et dans `/var/log/audit`, que la zone agent ne peut ni lire ni écrire. Ce que ça coûte, dit franchement : un agent qui obtiendrait root pourrait effacer ses traces — c'est l'escalade que le reste du socle cherche à empêcher, mais ce n'est pas la même borne qu'un sink hors machine. L'expédition et l'analyse distantes sont une case à part, à rouvrir le jour où une cible existera ; d'ici là, leur absence est une faiblesse connue, pas un oubli.

- [x] **`make audit` — des sondes d'effet, pas d'état déclaré.** Livré : `ansible/audit.yml` et le rôle `audit`, read-only — 47 tâches vertes sur la VM. Il sonde depuis l'uid de `dev` (internet joignable, intérieur refusé, résolution par le résolveur déclaré, port 22 et port amont fermés, **portes déclarées joignables**), lit la table `dev_egress` vivante (pas `systemctl is-active`), inventorie les écouteurs contre l'ensemble déclaré, tente la lecture des fichiers des deux comptes à clé *en tant que `dev`*, et vérifie UFW, horloge, compte du gateway, durcissement et non-étranglement des unités, règles auditd, journal persistant, routes d'admin. **Test de mutation fait** : table détruite à la main → l'audit échoue sur la table (avec le geste à faire : `systemctl restart dev-egress`, un `start` ne fait rien), le moniteur crie CRITICAL, puis le filtre restauré, l'audit repasse. **Deux bugs de sonde trouvés en le testant** : une URL sans deux-points visait le port 80 et passait à vide ; l'inventaire comptait le runner dynamique du provider, désormais exclu (la sonde dédiée le couvre). Depuis la simplification du 16/11, il n'y a **plus de marqueur de play** à surveiller : le filtre n'est jamais levé. 51 sondes sur la VM vierge.
- [x] **Règles auditd `execve` sur l'uid du harnais** (et ses plages subuid) : `60-agent-execve.rules`, clé `agent-exec`, `execve` **et** `execveat`, b64 **et** b32, chargées et asserées. Mesuré : 50 commandes → 50 événements ; un lancement de conteneur → 22 événements hôtes (`podman`, `conmon`, `crun`…). **Ce que le retrait de gVisor change, et qu'il faut mesurer** : avec `crun`, les conteneurs partagent le noyau de l'hôte, donc l'`execve` **à l'intérieur** d'un conteneur devrait apparaître dans la même piste (les processus tournent sous les plages subuid, déjà couvertes). C'est une **visibilité gagnée**, pas une hypothèse : à vérifier par un lancement de conteneur et `ausearch -k agent-exec`, et à consigner ici.
- [x] **Cible commune des logs, sur la VM** : journald (persistant, plafonné, root) pour les unités de la zone de confiance et le proxy L7, `/var/log/audit` pour auditd (rotation 8 Mo × 5, mesurée). L'agent n'y lit rien : vérifié par l'audit (`find -readable` vide sur les répertoires de la zone de confiance, `journalctl -u egress-proxy` vide).
- [x] **Format minimal commun** : chaque composant écrit une ligne par événement dans le journal de son unité — le composant est le tag ou l'unité — préfixée par l'événement : `egress-allow:`/`egress-deny:`, `refused:`, et `AUDIT {json}` pour la piste des prompts. C'est la convention que le moniteur et le futur sink consomment.
- [x] **Rétention et bornes** : journald persistant plafonné (500 Mo) ; les cinq unités qui produisent des lignes d'audit portent `LogRateLimitIntervalSec=0`. Mesuré : 15 000 lignes émises d'un coup → **12 501 conservées** avec les défauts journald, **toutes avec le réglage** — sous flood, l'ancien comportement perdait la trace au moment précis où elle compte.
- [x] **Piste d'audit des prompts — décision explicite, et implémentée en opt-in.** `inference_gateway_log_prompts: false` par défaut ; à `true`, le gateway déploie `prompt_logger.py` et enregistre le callback qui écrit une ligne JSON par appel sur son journal — alias, modèle réel, call id, messages, réponse, usage — avec `turn_off_message_logging` désactivé pour que le contenu ne soit pas caviardé. Mesuré dans les deux sens : off → aucun callback, aucune ligne `AUDIT` ; on → succès et échec journalisés, alias lu dans `litellm_params.metadata.model_group`. Le volume est celui des prompts, borné par `SystemMaxUse`.
- [x] **Alerte locale, en attendant mieux** : `dev-audit-monitor` toutes les 5 minutes — table `dev_egress` absente → CRITICAL, écouteur loopback hors liste déclarée, écouteur **public** (le runner du provider n'est exempté que sur la boucle locale — mesuré : `public listener: 0.0.0.0:9988`), `egress-deny`, **rejets noyau** (`dev-egress-drop`) et refus du relais dans la fenêtre ; le runner dynamique d'Ollama est ignoré **sur le loopback seulement** (sa sonde dédiée existe). Le play annonce sa fenêtre par un marqueur frais que le moniteur respecte ; un marqueur de plus de 60 minutes déclenche une alerte, et le moniteur **ne le supprime plus** pour que l'audit le voie encore. Mesuré : marqueur ignoré, listener 9999 détecté, `egress-deny` détecté, table détruite → CRITICAL.
- [x] **Auditer les routes d'admin du gateway** : mesuré depuis l'uid agent — `/health/liveliness` **200**, `/metrics` **404**, `/key/info` **500** (pas de base de données). L'audit assère que la route de clé n'est pas ouverte ; rien d'autre n'est exposé.
- [ ] **Expédition distante — différée, condition de retour écrite.** Rien à faire tant qu'il n'y a pas de destinataire. À rouvrir le jour où une machine ou un service de logs existe : protocole (syslog/OTLP), buffer local si la cible est injoignable (journald persistant le permet déjà), et c'est **chez le destinataire** que vivent le stockage et les règles d'alerte.

**Faille trouvée en écrivant cette phase, et fermée : le contournement de la gateway par le runner Ollama.** Avec un modèle **local**, Ollama ne le sert pas lui-même : il lance un processus `llama-server` par modèle chargé, qui écoute sur un port **éphémère** choisi par le noyau (32768-60999). Mesuré : depuis l'uid agent, `GET /props`, `GET /v1/models` et `POST /completion` répondaient **200** — la table d'alias était contournable, et le port change à chaque chargement ou reboot, donc aucune liste de ports à bloquer ne pouvait tenir. Fermé par une **allowlist loopback** dans `dev_egress` : seules les portes déclarées (`2222`, `4000`, `8001`, `8002`, `8080`, selon les flags) sont joignables et tout le reste de la boucle locale tombe — le numéro du port n'entre plus dans l'équation. Vérifié : runner sur 37825 → expiration (`rc=124`) depuis l'agent, gateway 200, portes et rebours inchangés. L'audit et le moniteur redécouvrent le port courant à chaque passage, par le nom du processus. **L'UDP est couvert par la même allowlist** : aucune porte UDP n'étant déclarée, tout le loopback UDP tombe — DNS compris — et le mécanisme « ports bloqués », qui faisait doublon, a disparu.

**Review externe (deux relectures du code non commité) — corrigé, et ce qui est rejeté, mesures à l'appui.**

Corrigé : auditd couvre `execve` **et** `execveat` en b64 et b32 (les deux formes se chargent, vérifié) ; l'allowlist loopback couvre TCP **et** UDP, donc une tentative sur le port 22 — le symptôme qui compte — est **journalisée** par le noyau (`dev-egress-drop`, mesuré) au lieu d'être jetée en silence ; l'inventaire public ne peut plus masquer un écouteur par son nom de processus, et `llama-server` n'est exempté que sur la boucle locale (mesuré : `public listener: 0.0.0.0:9988`) ; la sonde du runner couvre **tous** les ports, pas le premier ; le journal de la zone de confiance est vérifié **pour chaque unité** au lieu du seul proxy (inactif par défaut) ; les routes d'admin sont élargies (`/key/*`, `/user/*` — aucun 200) ; les répertoires de secrets sont dérivés des variables (`trust_zone_home`, `git_broker_home`, `/var/log/audit` compris) au lieu d'être écrits en dur, dans les trois rôles, comme les listes de ports ; le mécanisme « ports bloqués » disparaît au profit de l'allowlist, qui couvre désormais **les deux protocoles** : aucune porte UDP n'étant déclarée, tout l'UDP loopback tombe (DNS compris) — un seul mécanisme, symétrique ; **le piège du déploiement, mesuré** : `udp` seul n'est pas une règle valide en nftables (`unexpected counter, expecting sport or dport`), le drop de tout l'UDP s'écrit `meta l4proto udp` — l'échec a laissé la zone ouverte le temps de la refermer à la main, puis de corriger et redéployer ; le moniteur suit les variables et les flags (plus de CRITICAL pour un filtre volontairement éteint), compte les **rejets noyau**, durcit son unité et ne supprime plus le marqueur périmé — l'audit le voit encore ; le marqueur est créé juste avant la levée du filtre (plus après un pré-vol qui échoue) et son seuil passe à 60 min ; la piste des prompts journalise `tool_calls`, le message d'erreur (`model_call_details["exception"]`, mesuré : l'exception remplace le `"None"` d'origine), un repli streaming, le compte d'embeddings, et plafonne la ligne sous le `LineMax` de journald avec une écriture atomique ; le retrait du callback est gardé par `inference_gateway_enabled` (une désactivation simultanée redémarrait une unité supprimée).

Rejeté, mesures à l'appui :

| Point | Ce qui a été mesuré |
|---|---|
| `PYTHONPATH` manquant pour le callback (« ModuleNotFoundError au démarrage ») | **Faux** : `get_instance_fn` charge le module **depuis le répertoire du fichier de config**, et la ligne `AUDIT` a été mesurée en vrai, `log_prompts: true` déployé. |
| Scoper `journalctl` du moniteur par unité (`-u git-broker-ssh`) contre la forge de tag par l'agent | **Perd le signal** : 0 ligne par unité contre 3 par tag `git-broker`. La forge de fausses alertes (jamais de suppression) reste possible, assumée. |

**Deuxième passe de revue — corrigé.** Le repli TCP était dissymétrique : sans aucune porte déclarée (gateway éteinte, tout le reste aussi), il ne restait que le drop UDP et la boucle TCP s'ouvrait — 22 compris. Désormais les deux protocoles ont le même repli : liste vide = tout le loopback tombe, jamais de boucle ouverte ; 22 et 53 ne sont des portes dans aucune configuration, et quand la gateway est éteinte son port amont **entre** dans la liste — c'est le sens documenté de `inference_gateway_enabled: false`, que la première allowlist avait cassé au passage. `dev_egress_loopback_extra_ports` permet de déclarer une porte supplémentaire sans réécrire l'expression, et les trois rôles en tiennent compte ; les types sont normalisés en chaînes. Le plafond de la ligne d'audit est compté **en octets** (32 000 caractères CJK valaient ~100 Ko et se faisaient recisailler par journald) et l'écriture boucle jusqu'à complet (`os.write` peut être partiel au-delà de `PIPE_BUF`). Les routes d'admin sont sondées **avec leur vraie méthode** (`POST /key/generate|update|delete` avec corps vide) — un `GET` sur une route `POST` ne prouvait rien. Le moniteur ne forke plus `awk` par socket, et un marqueur périmé re-alerte à chaque passage jusqu'au prochain play : c'est voulu. Enfin, « Result=success » était une observation d'exécution, pas une directive de l'unité — le durcissement, lui, est bien dans le fichier (`NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`). Deux derniers verrous : 22 et 53 ne peuvent plus être déclarés comme portes — un pré-vol les refuse **avant** la levée du filtre (mesuré : play arrêté, filtre toujours chargé), l'invariant est donc structurel et non documentaire ; et l'inventaire des écouteurs dérive le port du provider local de `inference_gateway_upstream_url` au lieu de supposer 11434 (vérifié avec un amont divergent : aucune fausse alerte).

#### 🌟 Phase 7 — Chaîne d'approvisionnement

- [ ] **Installeurs épinglés par version *et* par somme publiée** : `uv`, `msb` + `libkrunfw`, Orca,
  les skills `pstack` (SHA). Pas de `releases/latest` : c'est une dépendance non bornée. Le patron est
  écrit (`devbox_packages`, `devbox`, `orca_server`) — archive + fichier de sommes de l'éditeur +
  `sha256sum -c`, et un outil qui ne publie pas de somme doit être **nommé** pour être accepté.
- [ ] **L'image de sandbox** (Phase 14) : épinglée par digest, et si possible servie par un miroir
  interne. C'est la seule image que la Devbox exécute.
- [ ] Les `pip install` / `npm install` **dans les sandboxes** sont un point d'entrée pour un agent
  injecté : au minimum les journaliser, idéalement les restreindre à un miroir. Côté hôte, la surface a
  disparu avec `nvm` et le Python du compte.
- [ ] **Ce que la sandbox doit lire de la zone dev — et ce qu'il faut mesurer.** Le clone appartient à
  `dev` ; dans le guest, le root du microVM n'a pas forcément la même identité → `safe.directory` et
  `--mount-dir` avec `uid=/gid=` sont les deux leviers, à mesurer plutôt qu'à supposer.
- [ ] **Le contrat du workspace, écrit une fois pour les deux** : montages (clone, hooks vides en
  lecture seule, config SSH), politique réseau par ports, ressources (`--memory`, `--cpus`). À écrire
  dans le README à côté du contrat de l'agent, sinon la recipe et le rôle d'image divergeront.

### Devbox — le Hub multi-projets

Le socle des phases 0-7 est celui d'un agent unique confiné. Ce qui suit en fait une **Devbox** :
un runtime d'ADE qui survit à la fermeture du poste, un harnais dont la vérification n'est pas
facultative, un conteneur par worktree, et un aiguilleur pour ~15 dépôts séparés.

Ce que ces phases ne sont pas : une réécriture du socle. Les invariants des phases 1-5 restent la
base — zone agent sans credential, portes loopback déclarées, zone de confiance pour tout secret —
et toute brique ajoutée qui aurait besoin d'un secret rejoint la zone de confiance ou n'existe pas.

#### ✅ Phase 10 — Purge du socle Prod *(faite)*

But : obtenir un dépôt épuré, sans code mort de production, avant d'ajouter quoi que ce soit.

- [x] **gVisor supprimé, pas désactivé** : dépôt APT, clé, paquet `runsc`, wrapper
  `/usr/local/bin/runsc-wrapper`, `containers.conf.d/gvisor.conf`, et les variables
  `gvisor_enabled` / `gvisor_default` / `podman_gvisor_*` ont disparu. Le rôle est renommé
  `podman_rootless` et ne garde que Podman 5.x (`crun`), `podman-docker`, `podman-compose`, `uidmap`,
  `passt`/`slirp4netns`, `fuse-overlayfs`, `catatonit`, la délégation cgroup v2 et le socket user.
  *Pourquoi* : un noyau utilisateur détruit les performances I/O et interdit l'imbrication de
  namespaces dont dépend un Docker-dans-Docker ; Sysbox a des régressions de montage
  (`procfd`/`sysfs`) sur les noyaux récents avec `apparmor_restrict_unprivileged_userns=1`.
- [x] **Contrôle d'effet du rôle** : il lit `podman info` **comme l'agent** et échoue si l'engine
  n'est pas rootless, cgroup v2, `crun`, avec un stockage overlay/fuse-overlayfs. Un
  `systemctl is-active podman.socket` ne prouve rien de tout ça.
- [x] **`k8s_broker` et `observability_relay` supprimés** : dossiers, appels de rôle, `pre_tasks`
  (kubeconfig, upstreams, jeton Grafana), sondes d'audit, entrées de `trust_zone_dependent_units`,
  ports dérivés dans `dev_egress`, `dev_audit` et `audit`, variables dans les deux `group_vars`.
- [x] **Phase 7 « rôle d'image locale 100 % hors-ligne » retirée** : la Devbox tire ses images à
  travers le proxy L7, ce rôle n'a plus d'objet. *(Le proxy L7 lui-même a été retiré en Phase 14 : plus
  aucune image n'est tirée sur l'hôte, les sandboxes ont la leur.)*
- [x] **Aucune relique** : `grep -rn "gvisor\|runsc\|k8s_broker\|observability_relay"` ne rend plus
  rien hors documentation historique, et les fichiers de secrets locaux du broker k8s
  (`ansible/files/k8s-broker.kubeconfig`, `ansible/files/grafana.token`) ne sont plus référencés —
  à supprimer sur le poste de contrôle.

**Mesuré au premier déploiement réel (VM `vm-devbox`, Ubuntu 26.04, Podman 5.x)** : le contrôle
d'effet du rôle a **échoué comme prévu**, mais sur un détail que personne n'avait écrit : Podman 5 a
renommé `store.graphDriver` en `store.graphDriverName` (`graphDriver` est **null**). Le rôle lit
désormais les deux clés. *(Rôle retiré depuis : la Devbox n'a plus de moteur de conteneurs hôte.)* Ce que le même relevé a établi : `rootless=true`,
`cgroupVersion=v2`, `ociRuntime.name=crun`, `graphDriverName=overlay`, `cgroupManager=systemd` — le
moteur est bien dans la forme annoncée, et le contrôle d'effet a servi dès sa première exécution.

**Mesuré le 15/11/2026 sur `vm-devbox`** : `podman run --rm alpine uname -a` rend
`Linux ... 7.0.0-43-generic` — le noyau **hôte**, donc `crun` et aucun noyau utilisateur. L'image a
été **tirée à travers le proxy L7** en 1,5 s (le conteneur n'a aucune autre route), ce qui valide du
même coup la promesse « proxy ouvert à `*`, intérieur fermé ».

#### ✅ Phase 11 — Profil Devbox et outillage de vérification *(faite)*

But : les valeurs du profil, et les binaires que tout `verify.sh` appellera.

- [x] `dev_egress_proxy_enabled: true`, `dev_egress_proxy_allowlist: ["*"]` — l'agent atteint
  tout l'internet public, l'addon continue de refuser l'intérieur (RFC1918, Proxmox, serveur
  d'inférence de prod, cluster). Niveau 1 : aucune CA à distribuer.
- [x] `ollama_enabled: true`, `ollama_signin_required: true`, `ollama_models` **`:cloud` uniquement**
  — aucun modèle local sur la Devbox. Le commentaire du fichier dit pourquoi : le serveur
  d'inférence physique est réservé aux agents de production, qui ont le droit de lire des secrets.
- [x] Table d'alias `author` / `verifier` / `verifier-alt` sur **trois familles différentes** :
  le vérifieur ne peut pas être le même modèle que l'auteur, sinon la revue contradictoire ne
  contredit rien.
- [x] **L'environnement du proxy existe à trois endroits, depuis une seule source** :
  `/etc/agent-proxy.env` (0644, sans secret) est écrit par `dev_egress_proxy` ; les unités le
  lisent par `EnvironmentFile=-`, les conteneurs par `--env-file`, et
  `/etc/profile.d/egress-proxy.sh` le **source** au lieu de dupliquer les valeurs. `NO_PROXY`
  contient `127.0.0.1,localhost,::1` : sans ça, chaque appel au gateway partirait dans mitmproxy,
  qui refuse les destinations internes, et l'agent n'aurait plus de modèle du tout.
- [x] **Rôle `devbox_packages`** : `tofu`, `tflint`, `ansible-lint`, `trivy`, `sops`, `age`,
  `gitleaks`, `sg` (ast-grep), `jq`. Versions épinglées, chaque archive de release vérifiée contre
  le fichier de sommes publié par l'éditeur (`sha256sum -c --ignore-missing` sur le fichier entier),
  et `ast-grep` — qui ne publie aucune somme — doit être **nommé** dans
  `devbox_packages_unverified_ok`, sinon le play échoue : l'écart est déclaré, pas silencieux.
- [x] `ansible-lint` dans son propre environnement `uv` sous `/opt/devbox-tools` — **pas** sous
  `/root`, que l'agent ne peut pas lire : le linter doit être exécutable par l'agent, sinon
  `verify.sh` échoue à mi-revue pour une raison invisible. Python 3.13 et non 3.14 : les dépendances
  du contrôleur ansible-lint suivent avec retard, et un linter qui ne démarre pas casse la boucle
  qu'il est censé servir.
- [x] **Contrôle d'effet** : chaque binaire est lancé **en tant qu'agent** (`PATH` explicite, pas de
  shell hérité) et doit répondre en version. Un outil installé mais non exécutable par la zone agent
  est une panne qui n'apparaîtrait qu'à la première revue.

**Idempotence, mesurée sur le 3e passage** : `changed=6`, et chacun est connu — la levée et la
réapplication du filtre (par construction), `npm update -g` (Phase 1/7), et trois ré-assertions
récursives de permissions sur les environnements `uv` (le choix documenté en Phase 2 : un `chown`
récursif non gaté coûte ~2 s et ferme le trou « groupe modifié, version inchangée »). Aucune de ces
six n'est une dérive.

**Ce qui reste à mesurer / à trancher** :

- [x] **Mesuré le 15/11/2026** : `curl -s http://127.0.0.1:4000/v1/models` depuis l'agent rend
  exactement `author`, `verifier`, `verifier-alt` — rien d'autre. `ollama pull` des trois modèles
  `:cloud` **fonctionne sans compte** ; l'inférence, elle, répond **401** relayé par le gateway
  (`litellm.AuthenticationError … Model Group=verifier`), ce qui prouve la chaîne agent → gateway →
  Ollama et confirme la limite écrite en Phase 2 : le login est interactif, donc jamais automatisé.
- [x] Toolchain réellement exécutée par l'agent : `ansible-lint 25.9.2`, `sops 3.13.3`,
  `ast-grep 0.51.2`, `jq 1.8.1`, `tofu`/`tflint`/`trivy`/`gitleaks` — toutes rendent leur version
  sous `PATH` explicite, sans shell hérité.
- [x] **Échec réel corrigé** : `sops` n'existe pas dans Ubuntu 26.04 (`apt-cache policy` vide,
  `universe` actif) → passé en binaire de release épinglé + somme vérifiée, comme les autres.
- [ ] **Le `fetch` de Node ne lit pas `HTTP_PROXY`** (constat Phase 7). Pi est un outil Node : ses
  `web_fetch`/`web_search` doivent honorer le proxy, soit par un dispatcher explicite, soit par une
  variable propre à Pi. À vérifier en Phase 13, avec une requête réelle derrière le proxy.
- [x] **Les noms de modèles du brief étaient en partie faux (mesuré le 15/11/2026)** :
  `kimi-k2.7-code:cloud` existe et se tire ; `deepseek-v3.2:cloud` et `qwen3-coder:cloud` répondent
  `pull model manifest: file does not exist`. La liste réelle des modèles `:cloud` (ollama.com) donne
  `deepseek-v4-pro:cloud` et `glm-5.3:cloud`, retenus comme `verifier` et `verifier-alt` — trois
  familles distinctes (Moonshot, DeepSeek, Zhipu), ce que la revue contradictoire exige.
- [ ] Les versions épinglées de l'image ont été relevées le 11/11/2026 sur les releases
  amont ; les revalider au déploiement (`devbox_packages_ansible_lint_version` suit le même
  calendrier).

#### ✅ Phase 12 — `orca_server` : le runtime ADE 24/7 *(implémentée, à mesurer)*

But : `orca serve` sous `uid=agent`, joignable depuis le Mac et le téléphone sur le LAN, sans
devenir une porte pour ce que la VM héberge.

**Décidé** : écoute LAN (sous-réseau `10.20.0.0/16`, VLAN filtré par le routeur central), UFW
ouverte depuis ces réseaux seulement, appairage par `--pairing-address` sur l'adresse LAN. Pas de
reverse proxy public, pas de Tailscale : la défense en profondeur vient du VLAN, d'UFW et du filtre
d'egress.

**Ce que la source a établi, avant d'écrire une ligne** (relevé le 11/11/2026 sur `v1.4.259`) :

| Question | Réponse mesurée |
|---|---|
| Quel artefact pour un serveur headless ? | `orca-server-linux-x64.tar.gz` (61 Mio) **existe** et est publié avec `orca-server-sha256sums.txt` — distinct de l'AppImage de bureau (258 Mio). Pas de X11, pas d'Electron à faire tourner : c'est le bon artefact. |
| Où est le CLI ? | `orca-server-<ver>-linux-x64/bin/orca-ide` : un **script sh** de 524 octets qui résout sa racine par `readlink -f`, puis `ELECTRON_RUN_AS_NODE=1 exec <node fourni> orcad/out/cli/index.js "$@"`. Un symlink dans `/usr/local/bin` suffit, et c'est bien `orca-ide` le nom sous Linux (pas `orca`). |
| Un flag de bind ? | **Non** : la doc le dit explicitement (« There is no `--host` flag »). UFW est donc le seul bornage, et le play **lit** l'adresse réellement ouverte au lieu de la supposer. |
| `--supervise` ? | Documenté pour les gestionnaires de service ; l'unité le passe, avec `Restart=always` en second filet. |

**La trouvaille qui commande cette phase.** La table `dev_egress` supprime **toute** sortie non
loopback de l'uid agent — y compris les paquets de réponse d'une connexion entrante légitime. Un
`orca serve` en écoute LAN sous cet uid verrait ses SYN-ACK jetés et le port paraîtrait mort. La
règle ajoutée, **avant** le `drop` :

```nft
meta skuid { <uids> } ct state established,related accept
```

C'est une règle de **réponse**, pas une porte : aucune connexion sortante nouvelle ne s'ouvre, et un
SYN refusé par l'ingress n'atteint jamais `ESTABLISHED`, donc elle n'admet rien qu'UFW n'ait déjà
accepté.

- [x] Rôle `orca_server` : téléchargement de l'archive serveur, **vérification de la somme publiée**
  (`sha256sum -c --ignore-missing`, le même patron que `devbox_packages`), extraction sous
  `/opt/orca-server/<version>`, symlink `/usr/local/bin/orca-ide`.
- [x] Unité systemd `orca-server.service` : `User={{ dev_name }}`, `After=network-online.target
  dev-egress.service`, `EnvironmentFile=-/etc/agent-proxy.env`, `--supervise`, `Restart=always`,
  `ProtectSystem=strict` + `ReadWritePaths=<home> /run/user/%U`, `PrivateTmp`,
  `ProtectKernelTunables`, `ProtectKernelModules`, `RestrictSUIDSGID`, `CapabilityBoundingSet=`,
  `RestrictAddressFamilies=… AF_NETLINK`, `UMask=0027`, `MemoryMax`/`TasksMax`.
- [x] **Les dérogations de durcissement sont écrites dans l'unité, avec leur raison** :
  `NoNewPrivileges` absent (newuidmap est setuid — rootless Podman en a besoin), `PrivateDevices`
  absent (`/dev/fuse`), `ProtectControlGroups` absent (cgroupfs en repli), `RestrictNamespaces`
  absent (les conteneurs *sont* des namespaces), `MemoryDenyWriteExecute` absent (JIT de Node).
  L'audit **asserte** cette forme, `NoNewPrivileges=no` compris : une dérogation de record, pas un
  trou silencieux.
- [x] `orca_server_enabled`, `orca_server_port` (6768), `orca_server_allowed_networks`,
  `orca_server_pairing_address`, `orca_server_repos_root` ; UFW `allow` par réseau déclaré, et
  `delete` au tear-down (sans échouer si la règle n'a jamais existé).
- [x] **`0.0.0.0/0` refusé par assertion** : le runtime n'a pas de flag de bind, donc l'unique borne
  est la liste des réseaux — la laisser vide ou ouverte au monde annulerait le contrôle.
- [x] **`6768` n'est jamais une porte loopback** : assertion de pré-vol (avant la levée du filtre) et
  sonde d'audit qui la refuse **depuis l'uid agent** — donc aussi depuis un conteneur en
  `--network=host`, que le filtre couvre par les plages subuid.
- [x] Règle `ct state established,related accept` dans `dev_egress` (socle).
- [x] L'inventaire d'audit apprend la nouvelle surface au lieu de la contourner : `6768` rejoint les
  écouteurs **publics** attendus (`22` + `6768`), et **jamais** les portes loopback. Le moniteur
  local l'accepte en public et alerterait s'il apparaissait sur le loopback — c'est le sens de la
  branche, avec le commentaire qui dit pourquoi.
- [x] Contrôle d'effet du play : `orca-ide --version` **en tant qu'agent**, puis attente et lecture de
  l'écouteur réellement ouvert (`ss`), avec l'adresse rapportée.
- [x] Réversibilité : `orca_server_enabled: false` arrête et retire l'unité, les règles UFW, le
  symlink et `/opt/orca-server`, et **laisse** `~/.config/orca` (paire de clés d'appairage, registre
  d'appareils) en le disant : c'est une donnée de l'opérateur, pas du rôle.
- [x] `ansible/requirements.yml` déclare `community.general` : trois rôles en dépendent, rien ne le
  disait, et `ansible-lint` le signalait comme un défaut de code.

**Ce qui reste à mesurer sur la VM** — et qui peut corriger l'unité :

- [x] **Premier démarrage réel (15/11/2026)** : l'unité n'a pas démarré — mais la faute est à
  l'unité, pas au runtime : `ReadWritePaths=/run/user/%U` s'expanse en `/run/user/0` pour un service
  système (mesuré : `Failed to set up mount namespacing: /run/user/0: No such file or directory`,
  `status=226/NAMESPACE`). Le gabarit rend désormais **l'uid réel** et déclare
  `After=user-runtime-dir@<uid>.service`. Reste à vérifier : le démarrage effectif.
- [x] **Le jeu de durcissement tient avec rootless Podman (15/11/2026)** : `podman run --rm alpine`
  fonctionne depuis l'uid agent, l'unité tourne et `systemd-analyze security orca-server.service`
  donne **5.0 MEDIUM** — avec `NoNewPrivileges` absent, assumé et asserté par l'audit. Aucun autre
  retrait n'a été nécessaire.
- [x] **Adresse d'écoute réelle (15/11/2026)** : `orcad-server.js` écoute sur **`0.0.0.0:6768`**, donc
  le pairing LAN est possible, et UFW est bien le seul bornage — conforme au design. Mesuré au même
  moment : le runtime ouvre **un second port loopback, éphémère** (`127.0.0.1:40133`, pont interne —
  comme le runner d'Ollama). Ce n'est pas une porte (le filtre le coupe), et l'inventaire d'audit
  comme le moniteur l'exemptent désormais **par nom de processus**, jamais par numéro de port.
- [x] **Handshake entrant, les deux sens (15/11/2026)** : depuis le Mac, `curl http://10.20.53.3:6768/`
  répond **404** en 6 ms — donc UFW admet le LAN **et** la règle `ct state established,related`
  laisse passer la réponse (sans elle, expiration). Depuis l'uid agent, `127.0.0.1:6768` →
  **`rc=124`**. Et la preuve que rien d'autre ne s'est ouvert : proxy retiré de l'environnement,
  `curl https://example.com` → **000** et TCP brut vers `1.1.1.1:443` → **rc=124**.
- [x] **`--supervise` retiré, et c'est une mesure qui l'a imposé (15/11/2026)** : l'option force
  `"pairing":{"available":false,"reason":"hidden"}` (« this supervised server is not writing to a
  terminal »), donc **aucun moyen d'appairer un premier appareil** sur une machine sans terminal.
  Sans `--supervise`, `--json` publie une URL valide même sur un pipe ; systemd supervise déjà par
  `Restart=always`. Procédure d'appairage, à documenter dans le README :
  `journalctl -u orca-server | grep -o 'orca://pair?code=[^"]*' | tail -1` — l'URL porte un jeton
  d'appareil, le journal est root-only, et elle n'est valable que pour l'instance qui l'a émise.
- [x] **Bruit assumé** : le runtime tente de supprimer un `.orcad-stop-request` **dans son propre
  répertoire d'installation** (`EROFS` mesuré, journalisé, sans effet — l'arrêt passe par SIGTERM).
  Rendre ce répertoire inscriptible laisserait l'agent réécrire le runtime sous lequel il tourne :
  refusé, et écrit dans l'unité.
- [x] **Le moniteur local apprend la nouvelle surface** : après redéploiement, l'alerte
  `loopback listener not declared: 127.0.0.1:40133` **disparaît** (exemption par pid), et les alertes
  restantes sont celles des tests eux-mêmes (`egress denials`, `kernel drops`, et 1-2 `git relay
  refusals` **émis par les contrôles négatifs du play**). Bruit connu, documenté ici : chaque play
  produit 1-2 refus volontaires que le moniteur signale une fois.

#### 🌟 Phase 13 — Pi dans la sandbox (harnais + skills `pstack`)

But : que l'agent que les bots et Orca lancent soit **Pi**, installé dans **l'image de sandbox**,
branché sur la gateway, avec les skills `pstack`.

**Décidé le 25/11/2026** : Orca liste Pi parmi ses agents supportés (*auto-setup, hooks, status,
structured native chat*) et un bot peut le prendre en backend. Pi quitte donc l'hôte : il tourne là
où le workspace tourne, c'est-à-dire **dans le microVM** (Phase 14). Conséquence directe : plus de
`harness_service`, plus d'unité `{{ dev_name }}.service`, plus d'`EnvironmentFile`, plus d'entrée
sudoers `systemctl restart` — et donc **rien à durcir côté hôte** avec `systemd-analyze`. Le rôle
`devbox` (image) porte Pi ; le rôle `dev_user` perd son sudoers de harnais.

- [ ] **Image de sandbox** (Phase 14) : `pi` épinglé (npm, version figée) sur le `PATH` de
  l'utilisateur du clone, lisible et exécutable par lui — pas sous `/root`.
- [ ] **Configuration des modèles** : endpoint `http://host.microsandbox.internal:4000/v1` (la porte
  `4000` est déjà déclarée), clé factice (`gateway` ignore la clé côté client), alias `author` et
  `verifier`. Le nom exact des fichiers et des clés se lit dans `docs/models-configuration.md` du
  paquet Pi, pas dans une supposition : la phase commence par cette lecture.
- [ ] **Lancement par Orca** : les réglages de lancement d'un agent (*binaire, arguments,
  environnement*) s'éditent **sur l'hôte du workspace** — donc dans la sandbox. Pi étant
  auto-détecté, la question ouverte est : *une sandbox neuve hérite-t-elle ces réglages (fichier
  `~/.orca/…`, config Pi dans l'image), ou faut-il que l'image les embarque ?* À mesurer, et c'est
  ce qui décide si l'image peut être un artefact figé.
- [ ] **Skills `pstack`** (Lauren Tan / `@poteto`) — relevé le 11/11/2026 : ce n'est pas un dépôt
  autonome mais un **plugin du monorepo `cursor/plugins`**, branche `main`, dossier `pstack/`
  (version 0.15.42, licence MIT) : `skills/<nom>/SKILL.md` (+ `references/`), une cinquantaine
  d'entrées (`poteto-mode`, `interrogate`, `arena`, `architect`, `blast-radius`, `correct`,
  `create-verification-skill`, ...), auxquelles s'ajoutent `agents/` et `automations/` qui sont
  **Cursor-only**. Installation : `git clone --filter=blob:none --sparse` + `sparse-checkout set
  pstack`, commit épinglé (`pstack_commit`), puis copie des seuls `skills/*` dans le dossier de
  skills de Pi — un plugin Cursor n'est pas un format Pi, et les 50 skills sont la partie qui
  traverse. Le clone se fait **au build de l'image**, pas dans chaque sandbox.
- [ ] Ne pas lancer `/setup-pstack` à l'aveugle : ce skill écrit les **choix de modèles** de
  l'opérateur (Cursor : opus/fable/gemini) dans un fichier de règles. Sur la Devbox, c'est la table
  d'alias du gateway qui décide (`author`, `verifier`) ; l'image écrit donc la correspondance, et
  `/setup-pstack` sert au plus à vérifier que les skills trouvent leurs modèles.
  *À mesurer* : comment un skill pstack résout « le modèle » sous Pi — nom de modèle, alias de
  provider, ou variable d'environnement.
- [ ] `security_hardening` copie les `authorized_keys` de l'admin vers `dev` : rendre ce
  comportement **optionnel** et documenter qu'il fusionne les identités.
- [x] **Entrée sudoers `systemctl restart dev` retirée** *(fait le 22/11/2026)* : `orca` n'a plus
  qu'une seule règle — `(devbox) … devbox-workspace`. Mesuré : `sudo -n -l` ne montre que celle-là.

**À mesurer** : `pi` démarre **dans la sandbox**, lit sa config, joint la gateway par la porte
`4000`, et ses `web_fetch`/`web_search` sortent par l'internet public de la sandbox (plus de proxy,
donc plus de question de variable `HTTP_PROXY` — c'est ce qui clôt le point ouvert de la Phase 11).

#### 🌟 Phase 14 — Une microVM par workspace (microsandbox) *(design arrêté le 17/11/2026, à implémenter)*

**Mesuré le 29/11/2026 — la chaîne complète, une fois.** Une sandbox créée par le helper exécute
`pi -p` pour de vrai : la requête sort par la gateway, l'alias `deep-cloud` est traduit, et le
modèle répond. Le premier essai a renvoyé `400 litellm.UnsupportedParamsError: ollama_chat does not
support parameters: ['store']` — ce n'est ni la sandbox ni le réseau, c'est le provider qui refuse
un champ OpenAI que Pi envoie toujours : `litellm_settings: drop_params: true` est la raison d'être
de la couche d'alias, et il manquait.

**Le LAN est bloqué par le runtime, pas par nftables.** Dans la sandbox, `curl https://10.20.53.3`
répond `{"code":"network_policy_denied","domain":"…"}` : c'est `msb` qui filtre, **hors du guest**.
Conséquence : l'opt-in réseau est natif et appartient à celui qui crée le workspace —
`create --allow <cible>` (répétable, une cible par option, ni `,` ni `@` acceptés dans la valeur)
traduit en `--net-rule allow@<cible>`. Mesuré : `--allow 10.20.53.0/24` ouvre le TCP/22 de la VM
depuis la sandbox, laisse `10.20.4.253` (hors CIDR) en `deny`, et le port 9999 de la même IP en
`connection refused` — donc la règle ouvre un réseau, pas un port. `meta.json` porte `net: […]`,
`ls` l'affiche : une sandbox qui voit le LAN se voit à l'œil nu. `allow@public` reste le défaut
(TCP/443), `allow@private` est l'échappatoire assumée, et le pare-feu physique du site est la
seconde couche.

**Décidé le 29/11/2026 — l'endpoint d'Orca passe en `wss`.** Mesuré : l'app du Mac ne passe pas par un
socket unix, elle se connecte à `ws://10.20.53.3:6768` (URL d'appairage décodée : `endpoint`,
`deviceToken`, `scope: runtime`). Le port 6768 doit donc être joignable depuis le Mac — contrairement
à ce qui avait été conclu en retirant la porte. `orca serve` n'a pas de TLS propre mais accepte
`--bind <ip>` (ce que j'avais nié) et `--pairing-address wss://…` : le TLS est terminé par un reverse
proxy devant. DNS : `devbox.infra-dev.local` (joker `*.infra-dev.local → 10.20.53.3`, mesuré) pour que
l'IP de la VM puisse changer sans réémettre. Certificat **autosigné, 10 ans**, SAN `DNS` + `IP`,
généré par Ansible dans `ansible/files/devbox-tls/` (gitignoré) et conservé entre reconstructions —
la CA interne reste pour la forge, mais sa clé n'est pas dans le dépôt, donc elle ne peut pas servir
ici. Coût : un import dans le trousseau du Mac, une fois. Le nom est préféré à l'IP partout :
`--pairing-address` **et** l'hôte publié par la recipe.

**Trois pièges payés dans la même passe.**
- `msb exec` **lit stdin** : dans un script, le premier `exec` avale le reste du heredoc et tout ce
  qui suit disparaît sans erreur. D'où `</dev/null` sur chaque appel non interactif du helper.
- `msb create` n'a pas de `--workdir`, et le guest démarre dans le `WORKDIR` de l'image
  (`/workspace`), qui est vide : `git status` y répond `ENOENT`. Le helper pointe désormais
  `/workspace` sur le clone par un lien symbolique — un seul chemin veut dire la même chose des
  deux côtés.
- `jq` : `from_json` n'existe pas (c'est `fromjson`), et **toutes** les options (`--rawfile …`)
  doivent précéder le filtre. Deux erreurs silencieuses qui vidaient `resolved` du manifeste.

But : chaque workspace Orca — donc chaque worktree, donc chaque **tâche** — tourne dans sa propre
microVM, avec son propre dépôt git et son propre démon Docker. Un agent ne peut ni lire ni casser le
travail d'un autre, quel que soit le projet.

**Décision, et ce qui l'a fait basculer.** Trois mesures ont changé le design, chacune écrite plus bas :

| Mesure | Conséquence |
|---|---|
| `msb` fonctionne sur cette VM (`/dev/kvm` exposé par `cpu_type = "host"`, `msb doctor` vert) | le runtime est `microsandbox`, pas `sbx` (aucun compte, aucun démon, git fonctionne sur le checkout) |
| Orca crée ses worktrees sous **`~/orca/workspaces/<repo>/<nom>`** (mesuré : `/home/dev/orca/workspaces/t1/test-wt`) | une sandbox par *projet* devrait monter tout ce dossier → les worktrees d'un projet se verraient entre eux |
| Les worktrees liés **partagent le `.git` commun** | « une sandbox par worktree » avec des worktrees liés n'isole **rien** : refs, branches, `gc` et `rm -rf` du dossier projet restent partagés |

**Donc : une sandbox par workspace, avec un `git clone` par tâche, en `provisioned-root` (schéma 2).**
C'est le seul assemblage qui donne une isolation réelle (fichiers, `.git`, démon Docker), et c'est le
modèle natif d'Orca : une recipe se déclenche **par création de workspace**.

**Le contrat de la recipe, en SSH mode :**

- `create` reçoit `ORCA_REPO_BRANCH`, `ORCA_REPO_REF_HEAD` et `ORCA_VM_INSTANCE_ID`, et :
  1. clone le dépôt **à travers le relais** dans `/home/dev/work/<repo>/<instance>` — donc `origin`
     pointe déjà sur `ssh://git-broker/<owner>/<repo>.git`, aucun credential dans la sandbox ;
  2. `git fetch` du commit exact puis `git checkout -B <branche> <sha>` (le commit, pas la ref : pas
     de course avec un push amont) ;
  3. démarre la microVM : montage du **seul** clone au même chemin, du répertoire **vide en lecture
     seule** sur `<clone>/.git/hooks`, de la configuration SSH de la sandbox (alias `git-broker` →
     `host.microsandbox.internal:2222`, clé factice, `known_hosts`), et des règles de lint en `:ro` ;
  4. politique réseau par défaut **deny**, avec les seules portes utiles :
     `allow@public:tcp:443`, `allow@host:tcp:4000` (gateway), `allow@host:tcp:2222` (relais),
     `allow@dns`. **Aucune exception** : l'orchestrateur est un bot sur l'hôte, donc plus aucune
     sandbox n'a besoin de joindre l'API d'Orca (`6768`) ;
  5. `msb ssh authorize` de la clé générée par la recipe, puis `msb ssh serve <sandbox> --port <n>`
     (unité systemd `devbox-sandbox@<instance>.service`), et rend le JSON :
     `{schemaVersion: 2, checkoutMode: "provisioned-root", connection: {type: ssh, host: 127.0.0.1,
     port, username: root, identityFile, identitiesOnly: true}, projectRoot: <clone>}`.
- `destroy` retire la sandbox (`msb rm`), puis le clone **s'il est propre ou poussé** — jamais un
  clone avec du travail non commité : il est laissé en place et journalisé.
- `suspend`/`resume` → `msb stop`/`start` (l'état de la VM et les images Docker survivent).

#### Séparation des comptes — mesurée le 22/11/2026 sur une VM recréée de zéro

Trois solutions ont été pesées (Orca en microVM, bot sur une microVM-hôte, deux comptes) : la
première casse les recipes (pas de KVM imbriqué dans libkrun), la deuxième rouvre la porte `6768` et
ne protège que le bot, la troisième ne change rien à l'architecture et sort le jeton de portée.

**Appliqué** : `orca` (runtime, agents, bots, projets) et `devbox` (msb, workspaces, jetons) ; `kvm`
appartient au second seulement ; `orca` n'atteint `devbox` que par une règle sudoers sur le helper.
Mesuré sur la VM recréée (`tofu destroy` + `apply`) :

| Vérification | Résultat |
|---|---|
| `orca` lit `/etc/devbox/forgejo.token` | **Permission denied** |
| `orca` lit la clé de session d'un workspace | **Permission denied** |
| `orca` lit le clone d'un workspace | lecture autorisée (il affiche des diffs), écriture non |
| `orca` → `sudo -n -u devbox … create` | **JSON rendu**, port 2300 |
| `orca` dialle l'endpoint avec **sa** clé | `ssh-ok`, `FORGE_TOKEN=$MSB_FORGE_TOKEN` |
| `orca` dans le groupe `kvm` | **non** (`groups orca` → 0) |

Trois pièges payés, tous consignés : un home `0700` empêche Orca de traverser jusqu'à la clé
d'endpoint (`0750` sur le groupe partagé) ; **ssh refuse une clé privée `0640` appartenant à un autre
compte** (d'où une clé d'endpoint propre à Orca, autorisée une fois — msb autorise par runtime, pas
par sandbox) ; et toute sonde lancée avec `uv` doit avoir le `HOME` du compte, sinon `uv` ne
peut pas créer son cache.

Effet de bord : **l'exception interne de `dev_egress` disparaît** — c'est `devbox`, non filtré, qui
atteint l'API de la forge ; le compte `orca` n'a plus aucune raison d'aller dans le LAN.

#### Mesuré le 25/11/2026 (msb 0.7.16, Orca 1.4.266)

Déploiement : play **207 ok / 0 échec** (rôle `ollama` sauté, signin opérateur en attente), audit
**49/49**, `orca-ide` 1.4.266, `msb` 0.7.16. À savoir : le reboot de fin de play fait échouer la sonde
d'horloge de l'audit pendant ~1 min (`NTPSynchronized=no`) ; c'est un délai, pas une panne.

**a) Les secrets `msb` tiennent leurs promesses (vérifié, pas supposé).**
- Le guest voit `FORGE_TOKEN=$MSB_FORGE_TOKEN` — un placeholder littéral.
- Requête avec le placeholder vers `httpbin.org` (hôte autorisé, TLS intercepté) : httpbin reçoit
  **`Bearer valeur-reelle-12345`**. La substitution se fait bien **hors du guest**.
- Le même en-tête vers `postman-echo.com` (réseau autorisé, secret non autorisé) : **403 immédiat**,
  alors qu'une requête **sans** placeholder passe (200) — c'est la politique de secret qui bloque.
- `passthrough=host.microsandbox.internal` : le placeholder envoyé à la gateway ne casse pas le tour
  (200). Sans lui, un placeholder collé dans un prompt ferait échouer l'appel à la gateway.
- Syntaxe de 0.7.16 : `--secret 'ENV[:OPTIONS]@HOST[,HOST]'`, valeur lue dans l'environnement **au
  start** et stockée comme référence ; `ENV=VALUE@HOST` est **refusé** (pas de valeur inline).

**b) La forge est joignable — trois choses manquaient.**
- `git.infra-services.local` → **10.20.4.253** (autre VLAN que la VM), **443** seul ouvert, cert
  `CN=*.infra-services.local` émis par **`CN=Infra Services Internal Root CA`**.
- La VM **ne fait pas confiance** à cette CA (`verify error:num=19:self-signed certificate in
  certificate chain`) → à importer (`/usr/local/share/ca-certificates/` + `update-ca-certificates`,
  via `devbox_internal_ca_src`) ; `msb` en hérite (trust de l'hôte par défaut).
- **DNS** : le gateway DNS de la sandbox interroge des résolveurs publics par défaut → `NXDOMAIN` sur
  `.local` ; et `--dns-nameserver 10.20.53.254` rend `SERVFAIL` **même pour `httpbin.org`**. Ce qui
  marche : `--dns-nameserver 127.0.0.53` (le stub de l'hôte, déjà le « résolveur déclaré » du filtre)
  **+ `--no-dns-rebind-protection`** (une réponse vers un RFC1918 est refusée par défaut).
- Avec `curl` dans la sandbox, l'appel au placeholder rend **401 Forgejo** : DNS interne, interception
  TLS avec CA interne, substitution et API fonctionnent de bout en bout.

**c) L'interception TLS est nécessaire et ne se remplace pas par le SNI.** Le placeholder est dans
`Authorization`, donc chiffré : le SNI dit la destination, pas le contenu. `--tls-bypass` **désactive**
la substitution pour l'hôte visé (mesuré : handshake cassé, aucune injection), et il n'existe pas de
bypass inversé (« tout sauf un hôte ») : l'interception couvre **tout** le 443 de la sandbox. Ce n'est
pas une régression — c'est dans la frontière du runtime, avec vérification amont.

**d) ⚠️ Le vrai obstacle : `dev_egress` tue la connexion amont de `msb`.** Le proxy de `msb` tourne
**en `dev`** sur l'hôte, donc sa connexion à `10.20.4.253:443` tombe dans `ip daddr 10.0.0.0/8 drop`
(compteur : 66 paquets). Symptôme côté sandbox : handshake OK puis **timeout, 0 octet reçu** — pas une
erreur franche, ce qui rend le diagnostic lent. Preuve inverse : une règle `accept` posée à la main
(retirée aussitôt) fait passer le même `curl` en **401 Forgejo**.

**e) `6768` n'est pas utilisé par le CLI.** Sockets unix (`~/.config/orca/o-<pid>.sock`,
`daemon/.p<suffix>`) ; 6768 est le listener TCP des clients appairés. Porte loopback **et** sonde
d'audit (écrite pour `00-atlas`) sont à retirer. Le pont `127.0.0.1:35081` est l'éphémère déjà connu.
Pour mémoire (d) : les réglages d'agent d'un hôte Orca vivent dans une **SQLite**
(`~/.config/orca/profiles/<profil>/profile-state.db`), pas dans un fichier déployable — donc une
sandbox neuve doit porter la **config de Pi** (fichiers du harnais), et non compter sur les réglages
de lancement d'Orca.

**Ce qu'un runtime compromis peut faire — l'analyse qui a tranché (17/11/2026).** Elle suppose les
deux réglages Forgejo en place, et le compte de l'agent **hors** des deux listes :

| Action d'Orca compromis | Possible ? | Borné par |
|---|---|---|
| lire le clone de la tâche | oui | rien — c'est son workspace |
| pousser une branche sur ce dépôt | oui | clé de déploiement scopée **un** dépôt (à faire : une clé par dépôt) |
| pousser sur `main` | non | `enable_push` + whitelist humaine, `push_whitelist_deploy_keys` off |
| merger une PR | non | `enable_merge_whitelist` sans le compte de l'agent — **la protection de branche ne suffit pas** : un merge écrit sur `main` par une autre route |
| supprimer le dépôt, changer réglages/webhooks | non | compte **Write**, pas Admin |
| **ouvrir une PR** | **oui**, par l'agent lui-même | secret `msb` : le guest n'a qu'un placeholder, substitué pour la forge et pour elle seule |
| réécrire une branche de feature | oui | rien — la proposition disparaît, rien n'est appliqué |
| toucher un autre workspace | non | une microVM par workspace, un clone par tâche |
| **exfiltrer les secrets de CI** | **oui** | **rien côté VM** : un workflow poussé tourne avec les secrets du dépôt — à traiter côté forge |
| lire la clé du provider | non | elle vit dans le home de `infer-gateway`, `0700` |
| exfiltrer le jeton forge | **oui depuis l'hôte** (risque assumé), **non depuis une sandbox** | le jeton vit dans `/etc/devbox/forge.token` (`0640 root:dev`, jamais monté) et n'entre dans le guest que substitué ; le placeholder, lui, est **refusé** vers tout autre hôte (`secret_policy_denied`) |

Conséquence : la séparation `dev` / comptes à clé **reste utile** (elle protège le provider), mais
c'est la **forge** qui borne ce qu'un agent peut appliquer — pas la VM. Et c'est cohérent avec la
décision « agents autonomes **jusqu'à** la PR » : l'agent pousse, ouvre la PR par le relais, et la
forge refuse le merge (cf. §4).

**Ce qui doit être écrit, dans l'ordre :**

- [x] **Sonde d'audit LFS** — `git-lfs-authenticate` répond `{href, header, expires_at}` avec le *(faite : décode le `Basic` et exige le placeholder.)*
  placeholder, et refuse `merge` / un dépôt voisin *(la réponse est déjà mesurée à la main ; la sonde
  attend `devbox-workspace ls`, qui exposera les sessions à l'audit — sans inscription, l'audit ne
  connaît aucun dépôt à interroger, et une sonde qui ne sait pas quoi demander ne prouve rien)*.
- [x] **La PR passe par l'API de la forge, avec un secret `msb`** — décidé le 25/11/2026, et c'est *(mécanisme en place et prouvé par LFS — même en-tête ; le test `tea` viendra avec l'image.)*
  plus simple que le helper `devbox-pr` qu'on avait écrit puis retiré. `msb` sait substituer un
  **placeholder** par la vraie valeur **hors du guest** : l'agent voit `$FORGE_TOKEN` (une chaîne
  inerte), l'appelle comme il appellerait `gh`, et le proxy de `msb` remplace au moment où la requête
  part, **pour un hôte autorisé seulement**, après contrôle DNS + identité TLS. Conséquences :
  aucun helper à apprendre pour le modèle, toute l'API est disponible (PR, commentaires, labels,
  reviews), et une fuite est **bloquée par construction** (violation action) au lieu de dépendre
  d'une convention.
  - Le fichier `--secret-conf` (syntaxe de **0.7.16**, épinglé le 25/11/2026 : *a map of secret names to secret
    definitions* ; la forme `--secret NAME@host` de la doc est plus récente) est écrit par
    `devbox-workspace` à partir de `/etc/devbox/forge.token` (`0640 root:dev`,
    `api_token_src` de la forge, `no_log`) : `FORGE_TOKEN: {value: ${FORGE_TOKEN},
    allow: [<forge>], substitution: {headers: true, header_fields: [authorization]},
    violation_action: block-and-log, passthrough: [host.microsandbox.internal]}`. **Jamais**
    `query` ni `body` ; **jamais** une valeur en clair (le CLI refuse, et une valeur inline serait
    persistée dans la config hôte de `msb`). Le `passthrough` n'est pas décoratif : sans lui, un
    placeholder collé dans un prompt ferait **bloquer** l'appel à la gateway — donc le tour de
    l'agent ; avec lui, il voyage inerte, ce qui est exactement ce qu'on veut.
  - **`gh` ne marchera pas**, et c'est le seul point où ta remarque tombe juste : `gh` ne parle
    qu'à GitHub (et GHES). Pour Forgejo, c'est `tea` (la CLI Gitea, dont Forgejo est un fork) qui
    s'installe dans l'image — `tea login add --url https://<forge> --token $FORGE_TOKEN` stocke le
    **placeholder** dans sa config, pas le jeton, ce qui règle la question du stockage. À défaut,
    `curl` sur `/api/v1` (l'API Gitea/Forgejo, publique et connue du modèle).
  - **La condition est réseau, pas cryptographique** : la forge est interne
    (`git.infra-services.local`, SSH 2222) et une sandbox n'atteint pas le LAN. Il faut donc **une
    règle explicite** — `allow@<forge>:tcp:443` + `--tls-intercept` (obligatoire pour une règle par
    nom d'hôte ; le mode strict échoue fermé) — donc mesurer : HTTPS servi avec un certificat au bon
    nom, CA amont reconnue (`trust_host_cas`) si elle est interne, et résolution du nom dans le guest.
    Si la forge n'a pas de TLS exploitable : `allow plain-HTTP substitution`, plus faible (aucun
    contrôle d'identité) mais la destination reste épinglée et le placeholder reste inerte.
  - **Pourquoi l'interception, alors que le SNI porte le nom ?** Parce que le SNI dit *où* va la
    connexion, pas *ce qu'il y a dedans* : le placeholder est dans l'en-tête `Authorization`, donc
    **chiffré**. Une règle réseau par nom peut se contenter du SNI (`--net-strict=false`), mais la
    substitution d'un secret doit lire et réécrire la requête — « bypassed TLS … cannot receive
    injected credentials ». L'interception de `msb` est cadrée : CA dédiée par sandbox, certificat
    par hôte, et **connexion amont vérifiée** (trust de l'hôte, ou `--tls-upstream-ca-cert-for
    '<forge>=…'` si la CA est interne) ; `--tls-bypass` existe pour les clients qui épinglent.
    À mesurer : intercepter 443 pour **tout** le sandbox, ou n'intercepter que la forge
    (`--tls-bypass '*'` + intercept) — la seconde est préférable, la première reste dans la
    frontière du runtime, pas un proxy d'hôte.
  - **Le relais garde git** : un jeton de forge est valable sur **toute** l'instance, là où la clé de
    déploiement scopée par dépôt bornait le push. On ne troque donc pas le relais contre
    `git push https://…` : deux mécanismes, deux natures — SSH pour git, secret `msb` pour l'API.
- [x] **`dev_egress_internal_allow` — une exception déclarée, un hôte:port.** *(Appliqué le
  25/11/2026.)* Mesuré après play : `dev` → `10.20.4.253:443` = **403** (autorisé), `dev` → forge **:22**
  = fermé, `dev` → `6768` = fermé, et **une seule** règle `accept` dans la table. L'audit re-résout le
  nom et compare à la table vivante (2 nouvelles sondes, vertes). Sans elle, les secrets
  `msb` ne servent à rien (mesure d). Forme : `[{host: git.infra-services.local, port: 443}]`, le nom
  résolu **au play**, règle `accept` **avant** le drop `10/8`, journalisée, et une sonde d'audit qui
  **re-résout** et échoue si l'IP a bougé (le nom est la source de vérité, pas la valeur figée).
  L'invariant change de forme : `dev` n'est plus « jamais l'intérieur » mais « **uniquement**
  l'intérieur déclaré » — la même logique que les portes loopback. Alternatives écartées : un tunnel
  SSH par `git-broker` vers 443, ou un SOCKS sur l'hôte (les deux gardent `dev` étanche mais ajoutent
  un composant, une porte et un point de panne).
- [x] **Une clé de relais par sandbox, et un dépôt par clé** — la réponse à « comment je dis que *(fait : clé d'instance, ligne `--forge/--repo`, helper privilégié, refus du dépôt voisin mesuré.)*
  *cette* sandbox écrit sur *ce* dépôt ». Aujourd'hui la clé factice est commune : toute sandbox qui
  la détient peut pousser sur n'importe quel dépôt de `git_broker_repos`. Correctif, sans nouveau
  composant :
  - `devbox-workspace create` génère un **couple de clés par instance**, monte la privée dans la
    sandbox (`~/.ssh/id_ed25519`, `known_hosts` déjà en place) ;
  - un helper **privilégié** (`devbox-relay-key add|rm`, root, `0755`, une entrée sudoers
    `NOPASSWD` restreinte à ces deux verbes) écrit une ligne dans l'`AuthorizedKeysFile` du relais :
    `command="/opt/git-broker/bin/relay --forge forgejo --repo owner/repo.git",restrict
    ssh-ed25519 AAAA… devbox:<instance>`. Le helper valide la forme (instance, forge déclarée,
    `owner/name`, clé qui parse) — **pas** une autorisation : la forge la porte ;
  - le relais **ignore ce que le client demande comme chemin** : il compare le chemin demandé au
    `--repo` forcé et refuse tout écart ; il ne voit jamais les branches (elles voyagent dans le
    flux pkt-line), donc la politique de branches est celle de la forge (`main` protégée, whitelist) ;
  - `destroy` retire la ligne (même helper), et l'audit compare le nombre de lignes `command=` au
    nombre de sandboxes vivantes : une ligne orpheline est un échec.
  - *Alternative notée, pas retenue* : un **certificat SSH** par workspace signé par une CA de
    l'hôte, avec `force-command` en option critique (le client ne peut pas la surcharger). Plus
    propre à révoquer, mais ça ajoute une CA et un chemin de signature — à rouvrir si
    l'`authorized_keys` devient pénible à quinze sandboxes.
  - Côté forge, la clé de déploiement reste **par dépôt** (`git_broker_repos` devient une liste de
    `{repo, key_src}`, le relais choisit la clé par dépôt) : si le relais tombe, il tombe avec toutes
    ses clés — inévitable, c'est le seul détenteur — mais la forge continue de refuser `main` et le
    merge.
- [x] **Le helper `devbox-workspace`** *(écrit et mesuré le 25/11/2026)* — remplace `devbox-sandbox`
  et son modèle par projet. Verbes : `create` (clé d'instance + clone via le relais + `checkout -B`
  sur le SHA + sandbox + unité + JSON), `serve` (interne), `ls [--json]`, `suspend`/`resume`,
  `destroy`, `prune [--apply]`, `doctor`, `exec`. **Cycle mesuré** : `create` →
  `{schemaVersion: 2, port: 2300, projectRoot: …}` ; **la branche garde le nom demandé**
  (`feat/timeout`, vérifié dans le clone et dans `meta.json` — le préfixe `agent/<instance>/` a été
  retiré : il désynchronisait forge, PR et barre latérale d'Orca pour un bénéfice nul, la sécurité
  venant de la clé, de la forge et du refus de fast-forward) ;
  `core.hooksPath=/nonexistent-hooks` ; SSH sur 2300 → `ssh-ok` et `FORGE_TOKEN=$MSB_FORGE_TOKEN`
  (placeholder, jamais le token) ; `suspend` → `paused` ; `resume` → **même port**, JSON ré-émis ;
  `destroy` **supprime toujours** et **dit ce qu'il jette** (fichiers modifiés, commits non poussés,
  stashes), après une première version qui refusait : un refus bloque l'appel d'Orca (l'UI attend que
  `destroy` réussisse), et une « corbeille » a été essayée puis retirée — un cycle de vie à maintenir
  (âge, disque, prune) pour du travail qui, par définition, n'a pas été poussé. Le filet reste la
  forge : ce qui est poussé survit, le reste est un essai abandonné. Trois pièges payés : `find | head` tue le script sous `pipefail` ;
  `CapabilityBoundingSet=` est refusé dans une **unité utilisateur** (218/CAPABILITIES, boucle de
  restart) ; `/etc/git-broker/` est `0750` — la table des forges va donc dans `/etc/devbox/`.
      `create <repo> <branch> <sha> <instance>`, `destroy <instance>`, `serve <instance>`, `prune`,
      `ls`. Allocation du port d'écoute dans `2300-2399` (premier libre, journalisé).
- [ ] **L'image de sandbox** *(prochaine brique)* : `devbox/workspace:1` n'existe pas encore — le
  helper a été validé avec `alpine` (les montages `--mount-file` créent bien les répertoires du
  guest, mesuré). Il faut git, ssh, node+pi, python, docker, `tea`, la toolchain, `~/.ssh` prêt, et
  `git-lfs` : git, ssh, node, python, docker + la toolchain de vérification
      (`tofu`, `tflint`, `ansible-lint`, `trivy`, `sops`, `age`, `gitleaks`, `sg`, `jq`) — construite
      une fois, snapshotée, puis restaurée par `create` (`msb snap`) : démarrage quasi instantané.
- [ ] **La recette `orca.yaml`** (`environmentRecipes`) + les scripts `create`/`destroy`/`suspend`/
      `resume` dans `examples/orca/`, avec `passEnv` réduit et `timeoutSeconds`.
- [x] **La CA interne dans le trust de la VM** *(rôle écrit le 25/11/2026)* : `devbox_internal_ca_src`
  → `/usr/local/share/ca-certificates/` + `update-ca-certificates`, échec explicite si le chemin est
  déclaré et le fichier absent. Le fichier vit dans `ansible/files/infra-root-ca.pem` **hors git**
  (`.gitignore`), c'est la PKI de ce déploiement, pas du dépôt. Mesuré avant : `num=19:self-signed
  certificate in chain`.
- [x] **Le DNS de la sandbox, explicite** *(mesuré le 25/11/2026, à câbler dans `devbox-workspace`)* : *(câblé dans `devbox-workspace` : `--dns-nameserver 127.0.0.53` + `--no-dns-rebind-protection`.)*
  `--dns-nameserver 127.0.0.53` (le stub de l'hôte) et `--no-dns-rebind-protection`. Sans les deux :
  `NXDOMAIN` sur `.local` et `SERVFAIL` **même** sur un nom public ; le `10.20.53.254` du lien ne
  répond pas aux requêtes transférées.
- [x] **Les trois fichiers SSH de la sandbox**, générés par Ansible dans `/etc/devbox/sandbox/` *(générés par le helper dans `<instance>/.devbox/` et montés : alias, clé, `known_hosts` renommé.)*
      (config avec l'alias `git-broker` → `host.microsandbox.internal:2222`, clé **factice**,
      `known_hosts` épinglé) et montés en lecture seule.
- [x] **Le répertoire de hooks vide** en lecture seule sur `<clone>/.git/hooks` (mesurer que le *(remplacé : `msb` 0.7.16 n'a **aucun** montage en lecture seule — mesuré. `core.hooksPath` du clone pointe sur `/nonexistent-hooks`, et `developer_config` ferme les hooks de l'hôte.)*
      montage imbriqué est accepté, et que `git commit` fonctionne sans hooks).
- [ ] **Sondes du secret** : dans une sandbox, `FORGE_TOKEN` vaut bien le placeholder et **pas** le
  jeton ; une requête vers un hôte non autorisé portant le placeholder est **bloquée** (code
  `secret_policy_denied`) ; la config hôte de `msb` (dans le home de `dev`) ne contient que la
  référence `${FORGE_TOKEN}`, jamais la valeur ; `/etc/devbox/forge.token` n'est monté nulle part.
- [x] **Montage et propriété** *(mesuré le 25/11/2026)* : un répertoire monté depuis l'hôte arrive
  dans le guest en **uid 0** (répertoire **et** fichiers), donc git ne voit pas de « dubious
  ownership » — `safe.directory` est inutile, et c'est heureux : cette clé ne peut pas être posée
  dans le clone (git l'ignore exprès, sinon un dépôt s'auto-blanchirait).
- [x] **Une sandbox ne peut pas joindre une autre sandbox** *(mesuré le 25/11/2026)* : avec la
  politique réelle (host 4000/2222, DNS), un `netcat` vers le port SSH publié d'une voisine
  (`host.microsandbox.internal:2399`, et `127.0.0.1:2399` qui est son propre loopback) est **refusé**
  dans les deux cas. Chaque microVM a son netns ; le seul chemin vers l'hôte est la liste de portes.
- [ ] **Sondes d'audit** : chaque sandbox *en cours* voit **un seul** clone (`msb exec … ls
      /home/dev/work | wc -l` = 1) ; son endpoint SSH répond ; aucune sandbox ne joint le LAN ;
      `msb ls` ne contient que des instances connues.
- [x] **Réversibilité** : supprimer un workspace dans Orca retire la sandbox et le clone ; `prune` *(fait : `destroy` supprime sandbox + clone + ligne du relais ; `prune` retire les lignes orphelines.)*
      enlève les sandboxes orphelines (instance inconnue d'Orca) et leurs clones.

**Ce qui reste à mesurer — et qui peut encore bouger :**

- [ ] **Le sélecteur de recipe** (« Run on » → recette) est un geste de l'app desktop : à faire une
      fois sur le Mac. Rien ne prouve aujourd'hui qu'un `orca serve` headless le propose.
- [x] **Montages** *(mesuré le 25/11/2026)* : `--mount-file` crée le répertoire parent dans le
  guest et accepte une source possédée par `dev` ; le montage imbriqué d'un répertoire n'est plus
  nécessaire (hooks par `core.hooksPath`). Reste à mesurer : rien.
- [ ] La consommation réelle par sandbox avec la toolchain complète (`msb metrics`), pour ajuster
      `--memory`.

<details>
<summary>Relevé de mesures qui a mené à cette décision (gardé pour ne pas le re-litiger)</summary>

**Ce que `sbx` fait mieux, sans discussion.** Un **microVM par sandbox**, noyau propre, **moteur
Docker privé** : c'est plus fort qu'un conteneur, et ça supprime tout le bricolage DinD (pas de
`/dev/fuse`, pas de `--security-opt unconfined`, pas de Podman imbriqué). Les credentials sont
injectés **à la frontière réseau** (valeur sentinelle dans le VM, vraie valeur côté hôte, en-tête
réécrit après la sortie) — la même idée que `token_proxy`, généralisée. La politique réseau est
*déni par défaut*, par sandbox, appliquée au microVM. Le workspace monté en passthrough (virtiofs)
conserve les fichiers sur l'hôte, donc les diffs restent visibles. `sbxenv.yaml` et les *kits*
remplacent avantageusement une recipe maison, et un store de skills partagé existe déjà.

**Ce que la VM a mesuré, dans l'ordre :**

| Point | Résultat |
|---|---|
| Installation | `docker-sbx` v0.51.0 s'installe sur Ubuntu 26.04 (dépôt apt Docker, `REPO_ONLY=1`), **sans Docker Desktop**. Local gratuit, y compris commercial. |
| Virtualisation imbriquée | **Disponible** : `cpu_type = "x86-64-v2-AES"` masquait VMX/SVM (0 dans `/proc/cpuinfo`, pas de `/dev/kvm`) ; passé en `"host"`, le guest expose `svm`, charge `kvm_amd`, crée `/dev/kvm`. Le nœud Proxmox autorise donc l'imbrication. |
| `sbx diagnose` (agent dans le groupe `kvm`, daemon lancé) | Hyperviseur **OK** ; restent `Authentication — not signed in` et `Global network policy — not initialized`. |
| `sbx login` | **Échoue sur ce dispositif** : d'abord DNS refusé par le filtre (`lookup login.docker.com … operation not permitted`), puis, proxy fourni, `Client.Timeout` — et avec un **proxy bidon** (`127.0.0.1:9999`) la même erreur, alors qu'un client qui lit la variable échouerait immédiatement en `connection refused` — indice fort que **`sbx` n'utilise ni `HTTP_PROXY` ni `HTTPS_PROXY`**. `curl` via mitmproxy atteint pourtant `login.docker.com` (404 sur un GET) : le proxy et le filtre ne sont pas en cause. |
| Trafic du sandbox | Le proxy côté hôte tourne sous l'uid appelant : sous le filtre par uid, il n'a **aucune** route directe. `sbx` suppose une machine dont l'hôte a un egress normal. |

**« Avec des microVM, le proxy internet ne sert plus à rien ? » — question posée, réponse non.**
Le proxy n'a jamais protégé contre l'**évasion** d'un conteneur : il protège contre les **pouvoirs
légitimes** d'un agent manipulé (§0 : « un agent injecté n'a pas besoin de s'échapper d'un
conteneur — il a un shell et un accès réseau »). Or un microVM ne retire aucun pouvoir à l'agent :
il change seulement la frontière *autour* de lui. Ce qui décide, c'est **où le processus tourne** :

| Processus | Zone | Couvert par `dev_egress` + proxy ? |
|---|---|---|
| `orca serve` (runtime, terminaux, agents qu'il lance) | hôte, uid agent | **oui** — et il ne disparaît pas dans un scénario sbx |
| Un orchestrateur Pi dans `00-atlas` (hors sandbox) | hôte, uid agent | oui |
| `git`/`podman`/`uv`/`nvm` que l'agent lance depuis l'hôte | hôte, uid agent | oui |
| Le trafic du sandbox lui-même | proxy sbx côté hôte | **non** — politique sbx (deny par défaut) |

Autrement dit : sbx **remplace le contrôle de destination pour le trafic sandboxé** (et le fait
mieux que notre allowlist ouverte à `*`), mais il ne couvre **pas** la zone agent de l'hôte, qui
reste la plus grande surface — c'est elle qui a un shell, un runtime d'ADE et des outils. Supprimer
le proxy reviendrait à donner à `orca serve` et à ses terminaux un accès direct à Internet **et au
LAN**. Deux contrôles indépendants valent mieux qu'un, surtout quand l'un est un plan de contrôle
tiers qu'on ne vérifie pas.

Ce que sbx rendrait effectivement inutile : le raisonnement « le conteneur partage le noyau, donc… »,
donc le plomberie DinD. Pas le filtre, pas le proxy.

**Ce qu'il remplacerait, et ce qu'il ne remplacerait pas :**

| Brique | Verdict |
|---|---|
| Isolation par worktree (Phase 14) | **Oui**, et en mieux — microVM au lieu de conteneur, moteur privé au lieu de DinD. |
| `token_proxy` pour HTTPS (API forge, LFS) | **Partiellement** : le modèle sentinelle couvre l'injection d'en-têtes, pas les bornes par préfixe de dépôt ni le refus de la route de merge, qu'on a écrits pour une forge auto-hébergée. |
| `git_broker` (SSH ré-originé) | **Non** : sbx proxyfie du HTTP(S). La forge de ce déploiement ne sert **que** SSH, et aucun proxy ne peut injecter dans un canal chiffré — c'est la raison d'être du relais. |
| `inference_gateway` + DLP | **Non**, sans rapport. |
| Filtre d'egress par uid (socle) | **Non** — sauf à lui confier la politique réseau du sandbox, ce qui suppose un uid dédié avec un egress direct : un **nouveau zone**, pas une suppression de contrôle. |

**Une limite de conception, écrite par Docker** et qui touche précisément le brief : en mode
« host worktree » (celui qui donne des diffs visibles sur le worktree), le sandbox **n'a pas accès à
git** — il ne monte que le worktree, pas le `.git` parent, donc pas de `commit`, `branch` ou
`status`. Les modes qui gardent git sont le montage direct (pas d'isolation entre worktrees du même
dépôt), le clone (`--clone`) et le mountless (git OK, mais les fichiers ne sont plus sur l'hôte en
direct). Aucun ne réunit les trois propriétés du brief.

**Autres coûts, dits franchement** : un **compte Docker** (OAuth device flow) requis même en local —
première dépendance SaaS de la chaîne de confiance de ce dépôt ; un microVM + un moteur par worktree
(2-4 GiB chacun sur une VM de 16 GiB) ; deux moteurs de politique réseau à tenir cohérents ; et un
rythme de version soutenu (v0.51 → v0.53 en quelques jours).

**Conditions de retour — (1) et (2) sont caduques depuis la décision : le proxy est retiré plutôt que contourné.**

1. `sbx` honore un **proxy HTTPS** pour son plan de contrôle *et* le trafic des sandboxes — le filtre
   par uid resterait alors la borne extérieure, et `dev_egress_proxy` la seule sortie ;
2. ou on accepte un **uid dédié `sbx`** avec son propre egress, documenté comme une zone à part, la
   politique interne du sandbox devenant le contrôle de second rang ;
3. les 15 dépôts sont accessibles **sans le relais SSH** (forge servant HTTPS avec jetons scopés),
   sinon `git_broker` reste de toute façon ;
4. le budget mémoire accepte un microVM par worktree, et le compte Docker est acceptable pour
   l'équipe.

Tant que (1) ou (2) n'est pas vrai, `sbx` ne peut pas tourner sur cette VM sans **ouvrir un egress
direct** à l'uid agent — c'est-à-dire sans défaire le contrôle que la Phase 1 a construit.

**Le jeton par projet — noté, pas encore décidé.** Aujourd'hui le broker git détient **une** clé de
déploiement et **un** jeton, valables pour tous les dépôts de `git_broker_repos` : la borne est la
liste, pas le projet. L'idée visée est qu'un conteneur de worktree ne puisse agir que sur **son**
projet — donc une clé de déploiement (écriture) et un jeton (API/LFS) **par** dépôt déclaré, choisis
par le worktree et non par l'agent. Deux formes possibles, à trancher quand l'isolation sera mesurée :
(a) le conteneur reçoit l'alias d'un relais qui ne connaît que son dépôt (le relais choisit la clé,
l'agent ne sait rien) ; (b) le proxy d'injection route par préfixe de dépôt, comme il route déjà par
préfixe d'endpoint. La (a) est la plus proche de l'invariant — l'agent ne détient toujours rien — et
elle a un coût : un alias SSH et une entrée de proxy par projet. **Ne pas l'implémenter avant la
Phase 14** : elle n'a de sens que si un conteneur par worktree existe réellement.

**Ce qui doit être mesuré avant de figer ce choix** — et qui peut le renverser :
1. une recipe se déclenche-t-elle depuis un `orca serve` **headless** (la doc dit « local desktop
   host » pour les environnements par workspace) ?
2. `checkoutMode: provisioned-root` (schéma 2) est-il accepté sur un worktree **déjà** créé par la
   recipe, avec un `projectRoot` monté ?
3. les panneaux Orca (Source Control, historique de session) survivent-ils au mode SSH — enjeu des
   issues `stablyai/orca#22229` et `#10946`, que la recette amont documente comme vides ?
Si (3) casse l'affichage de l'avancement des sous-agents, l'arbitrage redevient explicite : soit on
garde l'isolation et on perd des panneaux, soit on assume le montage hôte sans conteneur — la VM
étant déjà durcie. **Ne pas trancher sans la mesure.**


</details>

#### 🌟 Phase 15 — Le verrou de vérification (`auto-verify`)

But : que l'agent Dev ne puisse pas terminer un tour sans que son travail soit vérifié — pas une
consigne dans un prompt, un **hook**.

**Le mécanisme, vérifié dans la doc du paquet Pi** : `pi.on("turn_end", …)` est une frontière
actionnable : le handler peut rendre `{ entries, continue: true }`, ce qui ajoute des entrées et
force un tour de plus. La doc avertit qu'un `continue: true` inconditionnel boucle indéfiniment — le
compteur de boucles n'est donc pas une politesse, c'est la condition de sortie.

- [ ] Extension TypeScript `auto-verify` déployée par Ansible dans
  `~/.pi/agent/extensions/auto-verify/` (fichiers en lecture seule pour l'agent : c'est le contrôle
  qui doit résister à l'agent qu'il vérifie).
- [ ] **Étape A — déterministe et anti-triche** : refuser un diff qui touche `.agents/**` ou les
  configurations de lint (comparaison à `origin/main`) ; lancer les règles globales de
  `/opt/agent-lint-rules` ; exécuter `git show origin/main:.agents/verify.sh | bash` (jamais le
  fichier du worktree : sinon l'agent réécrit son propre juge). `rc != 0` → blocage, sortie
  réinjectée.
- [ ] **Étape B — adversaire multi-modèle** : si A passe, `POST /v1/chat/completions` sur
  `http://127.0.0.1:4000/v1` avec l'alias **`verifier`**, contexte vierge, `git diff` + intention +
  sortie de `verify.sh`.

  **Correction de cadre, mesurée sur la source** : `/interrogate` **n'émet pas** de
  `ACT_ON`/`CONSIDER`/`NOTED`/`DISMISSED`. Ce skill (dans `pstack/skills/interrogate/SKILL.md`)
  décrit une **fan-out d'adversaires dans des worktrees** et rend `Intent` / `Findings` (chacun
  prouvé par une exécution : commande, sortie obtenue, sortie attendue) / `Dropped`. Deux
  conséquences :
  1. la taxonomie en quatre classes est **la nôtre** : `Findings` → `ACT_ON` (un écart prouvé à
     l'intention), `Dropped` ou « no verified findings » → `NOTED`, et `CONSIDER` est ce que le
     vérifieur signale comme risque non prouvé. Le prompt de l'extension reprend le brief
     d'`/interrogate` (périmètre, intention, « laisse dehors ce que tu n'as pas exécuté ») et
     demande explicitement ce classement ;
  2. un `POST /v1/chat/completions` **ne peut pas exécuter** : le vérifieur est un **lecteur
     adversarial**, pas un moteur de preuve. La preuve par l'exécution reste l'Étape A
     (`verify.sh`) et les tests du conteneur. Ne pas prétendre le contraire dans le journal du hook.
  Escalade si le lecteur seul ne suffit pas : lancer un **worker Pi réel** (boucle d'outils) sur
  l'alias `verifier` dans un worktree secondaire — c'est ce que fait `arena`, et c'est un coût
  d'un agent complet par revue, à décider sur mesure.
- [ ] **Étape C — verdict** : `ACT_ON > 0` et boucles `< 3` → blocage + réinjection des points ;
  `ACT_ON == 0` → `TREE_HASH` marqué `VERIFIED`, l'agent peut finir. Au-delà de 3 boucles, l'agent
  s'arrête avec un rapport qui nomme les points non traités (une boucle infinie n'est pas une
  garantie, c'est une panne).
- [ ] `TREE_HASH` = `git stash create` (ou `git write-tree` + index), jamais le SHA du dernier
  commit : le travail non commité est précisément ce qu'on vérifie.
- [ ] Le hook ne se déclenche que sur un tour qui a produit des modifications (`toolResults` non
  vide), sinon il tourne aussi sur les réponses conversationnelles et double le coût en appels.
- [ ] Journal : une ligne par verdict (`autoverify: VERIFIED <hash>`, `autoverify: BLOCKED act_on=N`)
  sur le journal de l'unité/du processus, pour que l'audit puisse compter les blocages.
- [ ] Sonde d'audit : extension présente, non inscriptible par l'agent, et un `ACT_ON` factice
  provoque bien un `continue`.

**À mesurer** : le coût réel (deux appels par tour), et le comportement quand le gateway est
indisponible — le hook doit **échouer fermé** (pas de vérification possible = pas de fin de tour
tranquille), avec un message qui dit quoi faire.

#### 🌟 Phase 16 — Anti-fuite de secrets (DLP harnais + gateway)

But : qu'un secret lu par mégarde ne parte pas vers un modèle cloud.

**Décidé** : deux barrières, à deux endroits — l'extension Pi (ce que l'agent *lit*) et un callback
LiteLLM `pre_call` (ce que le gateway *envoie*). Aucune ne voit le trafic du proxy L7 : ce n'est pas
un DLP réseau, et le dire vaut mieux que le laisser croire.

- [ ] Extension `secret-guard` : hook `tool_call` sur `read` et `bash` — refuser `*.tfstate*`,
  `*.key`, `*.pem`, `.env` **non chiffré** (un fichier SOPS porte `sops:` dans ses métadonnées : il
  est autorisé), et les chemins de la zone de confiance.
- [ ] Caviardage à haute entropie dans les sorties d'outil (clés, jetons, mots de passe) avant que
  le contenu n'entre dans le contexte — le mécanisme exact (`tool_result` vs `message_end`) se lit
  dans `docs/extensions.md`, pas au feeling.
- [ ] Callback `inference_gateway` : `files/secret_scrubber.py`, enregistré en `callbacks`, `pre_call`
  réécrit `data["messages"]` — clés privées (`-----BEGIN … PRIVATE KEY-----`), `ghp_`/`glpat-`/
  `sk-`/`AKIA`, `Authorization: Bearer …`, et les mots de passe de chaîne de connexion.
- [ ] **Le filtre est un dernier recours, pas une permission** : le rôle `inference_gateway` refuse
  de démarrer si `secret_scrubber.py` est absent alors que la clé est activée.
- [ ] Mesure dans les deux sens : un faux secret dans un fichier lu → bloqué ; un faux secret collé
  dans un prompt → caviardé côté gateway (journal `AUDIT` si `log_prompts` est actif, sinon capture
  au niveau du provider de test).
- [ ] Sondes d'audit : l'extension est chargée, le callback est enregistré, et une requête contenant
  un motif de clé connue ne sort pas intacte.

#### 🌟 Phase 17 — Les bots Orca (l'aiguilleur) et les règles de lint

But : remplacer l'aiguilleur qu'on allait écrire à la main par le **bot Orca**, et garder des règles
communes que l'agent ne peut pas désactiver.

**Prérequis** : `orca_server_version` passe à **1.4.266** — les bots sont apparus en **1.4.265**
(2026-11-19), et la VM était épinglée sur 1.4.259. Les sommes publiées sont vérifiées par le rôle,
donc le bump se prouve au prochain play.

**Décidé le 25/11/2026** : `00-atlas` disparaît. Un **bot** est exactement ce qu'on voulait coder —
un nom, un *purpose*, une **mémoire** (fichiers Markdown dans son dossier), des **automatisations**
planifiées, et un **worker par tâche** (une session d'agent dans son propre worktree, donc dans sa
sandbox), les PR revenant au bot. Les docs recommandent d'ailleurs un **serveur appairé** pour un bot
toujours allumé : c'est notre `orca serve`. Rien à écrire, donc — mais quatre choses à décider et à
prouver.

- [ ] **Le bot vit sur la VM**, dans `~/.orca/bots/<nom>` (mesuré : `orca bot list --json` le dit
  lui-même ; le *purpose* est le premier paragraphe de `SOUL.md`, la mémoire est à côté) — `0700`,
  chez `dev`. C'est un actif de plus à faire lire par les sondes, pas un composant à durcir.
- [ ] **Il se crée dans l'app, pas par Ansible** : `orca bot create` ne fait que *proposer* le bot au
  propriétaire, « created only when they accept ». Donc c'est un geste de l'opérateur, comme le
  sélecteur de recipe ; le rôle Ansible, lui, prépare le terrain (projets, `0700`) et l'audit le
  vérifie.
- [ ] **Planification sans écrire de scheduler** — mesuré dans `orca automations create --help` :
  `--bot <nom> [--agent pi] [--runs-in new|chat] [--results-to chat|thread|none]`, plus `--trigger`,
  `--time`, `--timezone`, `--precheck`, `--workspace-mode`, `--base-branch`, `--extra-agent-args`.
  Le job vise donc **le bot**, pas un agent : c'est le bot qui décide du worker.
  `--precheck` est le « gate » d'Atlas — une commande bon marché dont l'échec **saute** le run.
  On crée `--disabled`, on vérifie, puis `orca automations edit <id> --enabled --json`.
- [x] **Préfixe de branche retiré du contrat** *(mesuré le 25/11/2026)* : `git-receive-pack`
  n'expose aucun nom de ref dans sa ligne de commande — les refs voyagent dans le flux pkt-line. Le
  relais ne peut donc pas les filtrer sans devenir un proxy git. Le préfixe reste une
  **convention** (la branche sur laquelle `create` fait le checkout), pas une barrière ; `main` est
  protégée par la forge. Une barrière non vérifiée vaut moins que pas de barrière.
- [x] **Modèle « clé partagée » retiré** *(fait le 25/11/2026)* : plus de clé factice commune, plus de
  liste `git_broker_repos`, plus de config SSH dans la zone dev. **Mesuré de bout en bout** :
  `devbox-relay-key add teste2e forgejo MrCaptainDartz/k3s-cluster.git <clé>` écrit
  `command="/opt/git-broker/bin/relay --forge forgejo --repo MrCaptainDartz/k3s-cluster.git"` ;
  `git ls-remote` rend `HEAD` + `refs/heads/main` ; le **même** `ls-remote` vers
  `MrCaptainDartz/autre-repo.git` est **refusé** ; `rm` retire la ligne. Le play teste en plus les
  trois refus : session nue, forge inconnue, dépôt voisin.
- [x] **Porte loopback `6768` retirée** *(fait le 25/11/2026)*. Mesure préalable : le CLI parle par
  **sockets unix** ; la sonde d'audit qui exigeait la porte est **inversée** — elle vérifie maintenant
  que la zone **ne peut pas** ouvrir `6768` (vert).
- [ ] **Sans connecteurs** (décision du 25/11/2026) : pas de Slack, pas de GitHub, pas de Linear,
  donc **pas de compte Orca, pas d'Orca Cloud**, aucun contenu qui transite par un tiers. Le bot
  reste joignable depuis le desktop appairé et par ses horaires.
- [ ] **La PR reste autonome, le merge non** : le worker ouvre la PR **lui-même** avec le
  placeholder `msb` (Phase 14) — l'agent utilise `tea` comme il utiliserait `gh`, et le jeton réel
  n'entre jamais dans le guest. `enable_merge_whitelist` sans le compte de l'agent reste ce qui
  empêche un agent de valider sa propre proposition.
- [ ] **`--provider pi` est-il un chemin réel ?** Pi est listé comme agent supporté, et l'agent est
  lancé « comme une commande dans un terminal » : à mesurer qu'un worker de bot dans une sandbox
  (SSH + recipe) démarre bien Pi de la sandbox et pas de l'hôte.
- [ ] Rôle `agent_lint_rules` : `/opt/agent-lint-rules/` (root, `0755`, monté `:ro` dans les
  sandboxes) — `.sgconfig.yml`, et les règles ast-grep, chacune avec un message **prescriptif**
  (« utilisez `if err != nil` », pas « erreur de lint »).
- [ ] **Règle méta** : `eslint-disable`, `@ts-ignore`, `# noqa`, `skip_ansible_lint`,
  `tfsec:ignore`, `nosec` sont interdits. Une règle qui peut être désactivée par un commentaire ne
  borne rien.
- [ ] Règles IaC de base : `tofu fmt`/`tflint` attendus, pas de `command` là où un module existe,
  pas de `state` en clair dans un dépôt, `sensitive = true` sur une sortie secrète.
- [ ] `examples/` : les `.agents/verify.sh` d'exemple (IaC : fmt/tflint/ansible-lint/trivy config ;
  Web : lint/tests/build ; Embarqué : build croisée + tests unitaires), `set -euo pipefail`, aucune
  dépendance réseau, code de sortie = verdict, **versionné dans le dépôt** (le hook le lit depuis
  `origin/main`).
- [ ] **Sondes d'audit du bot** : `orca bot list --json` depuis `dev` (le bot existe, son dossier est
  en `0700`), `orca orchestration send --to bot:<nom> "<question triviale>"` rend une réponse
  (sonder l'effet, pas la déclaration), et `orca automations list --json` ne montre **aucune**
  automation activée qui n'ait été créée sciemment.
- [ ] Sonde d'audit des règles : elles sont présentes, non inscriptibles par l'agent, et un fichier
  contenant `# noqa` échoue bien.

#### ✅ Simplification après les microVM *(faite le 16/11/2026)*

**Le critère, énoncé une fois.** Un microVM protège **ce qui tourne dedans**. Tout ce qui tourne sur
l'hôte reste à découvert : `orca serve`, ses terminaux, le démon `msb`, le helper. C'est cette
frontière-là qui décide de ce qu'on garde, pas l'existence des sandboxes.

**Ce qui est tombé, et pourquoi c'était devenu inutile :** la **levée du filtre d'egress** pendant
les runs, son marqueur `/run/dev-audit/play-active`, la fenêtre d'alerte du moniteur et la sonde
« marqueur périmé » de l'audit. Tout ce dispositif n'existait que parce que le filtre **bloquait
l'internet** et que le provisioning (nvm, uv, pip) en avait besoin : une levée = une fenêtre
fail-open, d'où le marqueur et les alertes. Depuis la Phase 14 le filtre **autorise le public** et ne
refuse que l'intérieur ; le filtre est donc appliqué **tôt** (juste après `firewall`) et **jamais
levé**. Les portes viennent des flags, pas de ce qui tourne, donc le ruleset est complet dès le
départ. Mesuré : play **242 ok / 0 échec** sans levée, audit **51/51**, et une VM fraîche n'a plus
aucune fenêtre.

**Ce que le microVM ne couvre pas — et qui justifie les deux couches gardées.** « Tout tourne dans
une VM » est presque vrai : sur l'hôte, en `agent`, il reste `orca serve` (un bundle Node d'une
soixantaine de Mo, exposé au LAN, authentifié par jeton d'appareil et jamais audité), ses terminaux
hôte quand un workspace n'est pas couvert par la recipe, le `git` qu'Orca lance pour créer et lire les
worktrees, et `msb`. La surface n'a pas disparu : elle s'est déplacée de « l'agent » vers « le runtime
d'ADE ». Trois conséquences concrètes :

1. **`trust_zone` reste la seule chose entre un Orca compromis et la clé du provider** (facturation,
   accès modèles) ou la clé de déploiement (ré-origination forge). Coût : un utilisateur, deux unités,
   zéro entretien. Sans elle, la config LiteLLM et sa clé vivent dans `/home/dev`.
2. **`dev_egress` ne sert plus à filtrer l'agent, mais l'hôte** : (a) l'amont du provider (`11434`)
   reste fermé, donc la table d'alias demeure le seul chemin **même pour un Orca compromis** ;
   (b) les plages internes restent inatteignables, donc pas de pivot vers Proxmox ni les autres VLAN.
   Il n'empêche pas l'exfiltration par internet — assumé — et son coût a baissé : plus de levée, plus
   de fenêtre, plus de marqueur.
3. **Le trou que le microVM ne ferme pas** : la sandbox monte le projet en lecture-écriture, donc
   l'agent peut écrire `.git/hooks/*` ; un `git commit` lancé **côté hôte** (par Orca) exécuterait ce
   hook hors VM. Une ligne le ferme : `core.hooksPath` du compte agent pointé sur un répertoire vide.
   À faire dans `developer_config`, avec la même logique que le reste des configs globales.

**Ce qui reste, et ce que ça coûte :**

| Couche | Ce qu'elle protège encore | Verdict |
|---|---|---|
| `trust_zone` (gateway + broker git) | la clé du provider et la clé de déploiement, contre **tout shell de l'hôte** (les terminaux d'Orca tournent en `agent`) | **garder** — coût : 1 utilisateur, 2 unités. La retirer mettrait la config LiteLLM et la clé dans `/home/dev` |
| `git_broker` (relais SSH) | le seul chemin git sans credential **dans la sandbox** — un microVM ne protège pas une clé qu'on lui donne | **garder** |
| `dev_egress` | l'hôte : refus des plages internes, portes loopback déclarées (l'amont du gateway reste fermé) | **garder, réduit** — deux règles utiles, plus de fenêtre |
| `audit` + moniteur | la preuve que tout ce qui précède tient | **garder** |
| `dev_audit` (execve) | l'hôte, pas la sandbox (l'execve intéressant est dans le VM) | **garder** (bon marché) |
| `podman_rootless` | plus rien : les worktrees ont leur propre dockerd dans la sandbox | **supprimé** |
| `security_hardening`, UFW, fail2ban | la VM elle-même, seul périmètre qui n'a pas changé | **garder** |

### Outillage

#### 🌟 Phase 18 — Raccourcis développeur (`Makefile`)

- [ ] `make deploy` : `tofu apply` puis `ansible-playbook`.
- [ ] `make lint` : `tofu fmt -check`, `tofu validate`, `ansible-lint`.
  *(La dépendance `community.general` est déclarée dans `ansible/requirements.yml` depuis la
  Phase 12 : `ansible-galaxy collection install -r ansible/requirements.yml` avant de linter.)*
- [ ] `make ssh` : SSH en tant que harnais.
- [ ] `make restart` : redémarre l'unité du harnais (Phase 13).
- [ ] `make audit` : lance les vérifications de la Phase 6.
- [ ] `make containers` : liste les conteneurs de worktree, leur projet et leur état (Phase 14).
- [ ] `make secrets` : `gitleaks detect` sur le dépôt courant (Phase 11 + 17).
- [ ] `make skills` : met à jour les skills `pstack` en vérifiant le SHA épinglé (Phase 13).

## 🚫 4. Décisions écartées (et quand les revisiter)

| Écarté | Raison | Condition de retour |
|---|---|---|
| Migration complète UFW → nftables | UFW gère bien l'ingress, est déployé, et fail2ban utilise son action `ufw`. | Jamais nécessaire : les deux coexistent (Phase 1). |
| Retirer la loopback (`127.0.0.1/8`) de `fail2ban ignoreip` | La prison est en `mode = aggressive` : une connexion qui **ne s'authentifie pas** compte déjà comme un échec, donc cinq clés proposées par la zone agent poseraient un ban UFW sur `127.0.0.1` qui couperait **tout** l'accès loopback au port 22 — celui de l'opérateur comme les sessions loopback du play. Ce qui rend l'exemption inoffensive : `AuthenticationMethods publickey` + `PasswordAuthentication no`, il n'y a donc rien à deviner, seulement à limiter — et l'`sshd` système garde pour cela les pénalités de source d'OpenSSH 10 (`authfail:5`, mesurées au §5). | Le jour où une authentification par mot de passe serait activée : l'exemption loopback et elle ne peuvent pas coexister (`security_hardening_ssh_password_authentication`). |
| Vault / OpenBao / SPIFFE / OIDC apiserver | Se justifie quand il y a des secrets d'infrastructure à protéger. Complexité non testée = risque en soi. | Le jour où un vrai secret entre dans le périmètre. |
| Seconde VM pour les comptes à clé (`infer-gateway`, `git-broker`) | Même noyau, donc frontière interne faible — mais ces comptes n'exécutent **aucun** code produit par le modèle, et leurs homes sont en `0700`. Une seconde VM doublerait le coût de gestion pour un gain nul tant que la clé volée ne donne pas d'autre pouvoir que celui du relais. | Quand un secret d'infrastructure (cluster, cloud, base) entrerait dans le périmètre. |
| Outbox + broker de branches (`git am`, `format-patch`) | Surdimensionné : en GitOps, une branche est inoffensive. L'invariant est « pas de droit d'application ». La validation se fait en CI sur la PR (Phase 5). | Si le harnais doit agir **sans validation humaine** — aucun proxy ne peut distinguer une bonne proposition d'une mauvaise. |
| Une clé SSH utilisable dans la zone agent (clé de déploiement en écriture, bornée par la protection de branche) | C'est la tentation la moins chère, et elle viole §0 : la clé serait **exfiltrable et réutilisable depuis l'extérieur**, donc un credential persistant à révoquer — là où celle du broker ne quitte jamais la VM. | Une forge sans aucune protection de branche, où le bornage n'existerait de toute façon plus. |
| Ligne de repli `SSH_ORIGINAL_COMMAND` dans le relais | **Morte, et pas seulement aujourd'hui** : sshd ne pose cette variable que sous une commande *forcée*, et il exécute alors la commande forcée par `<shell> -c` — `argv[2]` est donc **non vide** et la variable n'est jamais lue (`man sshd_config`, *ForceCommand*). Elle ne peut pas sauver la bascule qu'elle semble protéger, et le contrôle d'effet du rôle (`ls-remote` sous l'uid du harnais) casserait bruyamment si la commande arrivait un jour ailleurs. | Jamais : le chemin n'existe pas. |
| Clause `/+$` du contrôle d'unicité des dépôts (`git_broker_repos`) | **Morte** : l'item voisin de la même assertion refuse tout `/` final (`select('search', '/$') \| length == 0`), donc retirer les slashes finaux ne peut jamais changer le verdict — mesuré sur huit formes d'entrée, slash final et doublon avec slash final compris (verdicts identiques). Le message d'échec annonçait pourtant « a trailing slash are dropped » : il est corrigé, et la condition tient désormais sur **une ligne** (143 car.). | Le jour où l'item « pas de slash final » quitterait ce `that:`. |
| Ajouter le verbe `git-upload-archive` au relais (`git archive --remote`) | **Forgejo l'accepte** (`allowedCommands` → `AccessModeRead`, comme `git-upload-pack`), donc l'ajouter ouvrirait réellement quelque chose — et ça n'apporterait rien : par défaut `git-upload-archive` ne sert qu'un arbre pointé **directement par une ref**, ou un sous-arbre `ref:path`, c'est-à-dire exactement ce que l'agent a déjà par `clone`. Le seul gain serait la bande passante d'une extraction sans copie, or l'agent est précisément celui qui doit en détenir une pour proposer une branche. Et le rayon dépend d'un réglage **côté forge** — `uploadarchive.allowUnreachable`, défaut `false`, dont git dit lui-même qu'il protège « the privacy of objects that have been removed from history but may not yet have been pruned » : à `true`, un client demande des sha1 arbitraires, donc l'historique réécrit. Enfin GitHub **refuse** ce verbe et le git-HTTP ne le transporte pas : ce serait une capacité dépendante de la forge, à l'inverse de la raison qui a fait choisir SSH. | Le jour où un harnais exigerait `git archive --remote` (extraire un sous-arbre d'un très gros dépôt sans le cloner) : l'implémentation est **un mot** dans le `case` du relais — `$# -eq 2` tient, les arguments de l'archive passent dans le protocole — et il faut alors **vérifier sur la forge** que `uploadarchive.allowUnreachable` est à `false`. |
| Reprise (migration) d'une VM déjà provisionnée après un renommage de compte (`harness_name` → `agent_name`, puis `agent_name` → `dev_name`) | Le compte est créé **par nom**, jamais renommé : une reprise devrait connaître le nom précédent et le raisonner dans chaque rôle, pour trois artefacts indexés par ce nom (`/etc/subuid` et `/etc/subgid` en `lineinfile`, `/etc/sudoers.d/<nom>`, `/var/lib/systemd/linger/<nom>`) — et la VM de dev se recrée. | Le jour où une VM **en service** devrait changer de nom de compte : `userdel -r` de l'ancien, retrait des trois artefacts, puis le play. |
| Écrire nous-mêmes la plage subuid/subgid de l'agent (`lineinfile`, plage fixe `100000:65536`) | **Retiré le 20/09/2026** : `useradd` alloue déjà une plage à la création — `/etc/login.defs` de l'image la déclare (`SUB_UID_MIN 100000`, `SUB_UID_COUNT 65536`, idem GID), vérifié par un compte jetable (`useradd` écrit la ligne, `userdel -r` la retire). La plage fixe du rôle était **celle d'`ubuntu`** : le jeu d'uids filtré incluait donc `100000-165535`, ce qui filtrait les conteneurs d'`ubuntu` avec ceux de l'agent, et faisait partager un espace d'uid aux deux acteurs. | Le jour où une image cesserait de déclarer `SUB_UID_*` : `podman` refuse alors de démarrer un conteneur rootless (échec bruyant, pas un filtre contourné), et l'allocation redevient une tâche explicite. |
| **Docker Sandboxes (`sbx`)** comme runtime des workspaces | **Étudié et écarté le 17/11/2026**, remplacé par `microsandbox`. `sbx` isole mieux qu'un conteneur (microVM, noyau et moteur Docker propres) et injecte les credentials à la frontière réseau, mais son plan de contrôle exige un **egress direct** (mesuré : il ignore `HTTPS_PROXY`, même avec un proxy bidon), il impose un compte Docker, il coûte 2-4 GiB par sandbox, et son mode « host worktree » **retire git au sandbox**. `msb` fait la même chose sans compte, sans démon, et git fonctionne sur le checkout monté. | Le jour où Docker proxifie son plan de contrôle, ou si une fonction de `sbx` manquait vraiment à `msb` (snapshots live, forking). Détail mesuré en Phase 14. |
| **Compte unique** (`dev` pour tout : runtime, gateway, relais git) à la place de la zone de confiance | **Tenté le 17/11/2026, mesuré, retiré.** Supprimer un compte a coûté cinq changements : le relais passe de « le shell du compte EST le relais » à `ForceCommand` + `SSH_ORIGINAL_COMMAND` (une chaîne choisie par le client, à re-valider), un `authorized_keys` séparé pour que la clé factice n'ouvre pas le port 22 de l'hôte, un `ProtectHome` à revoir, la gateway qui refuse de démarrer (litellm démarre puis n'écoute pas), et la perte des sondes d'audit « le dev ne lit rien de la zone ». Un compte système + un `User=` coûte moins que tout ça. | Le jour où le relais n'aura plus besoin d'un shell propre — c'est-à-dire si l'on remplaçait le relais par autre chose. Ce n'est pas une piste de simplification. |
| **Proxy egress L7** (mitmproxy) et **proxy d'injection de credentials** (nginx) | **Adoptés puis retirés (Phase 14)** : le harnais tourne désormais dans un microVM, donc le proxy ne protège plus ce qu'il visait — et les sandboxes ont leur propre politique réseau, deny par défaut, plus fine que l'allowlist ouverte à `*` qu'on tenait. Le retrait a aussi supprimé la moitié HTTP du broker git (API, LFS) et l'injection de jeton forge. | Si un agent devait agir **sans** sandbox, ou si un jeton devait être non-exfiltrable : le proxy d'injection est le seul à donner ces deux propriétés. |
| **Faire passer l'API de la forge par le relais git**, par un proxy HTTP, ou par un helper sur l'hôte (`devbox-pr`) | Le relais est une façade **git** transparente ; y greffer un verbe d'API fait porter deux natures de credentials au même compte. Un proxy ou un helper, eux, demandent d'apprendre une interface au modèle et de coder chaque route. | **Remplacés le 25/11/2026 par les secrets `msb`** (Phase 14) : placeholder dans le guest, substitution hors du guest, hôte autorisé et vérifié, violations bloquées. L'agent appelle l'API réelle (`tea`, `curl`) comme il en a l'habitude. | Si `msb` abandonnait les secrets ou si la forge n'exposait aucun TLS exploitable **et** qu'on refuse la substitution en clair. |
| Serveurs MCP devant les relais (la forge, demain autre chose) | **Le protocole ne déplace ni le placement ni la borne.** Ce qui protège le jeton est l'uid et le home `0700` de la zone de confiance, pas l'interface — et un serveur MCP en **stdio** est lancé par le client, donc *dans la zone agent, avec le credential dedans* : l'invariant tombe. « Proposer, jamais appliquer » ne s'exprime pas davantage en MCP, où un serveur exposant `merge_pr` déplacerait la politique dans la **disponibilité d'un outil** — plus fragile que la protection de branche, qui tient même si l'outil existe. Le gain réel (découvrabilité, champs typés, réponses bornées) ne se paie que sur les capacités en **forme de question métier**, pas sur les CLI natives que le modèle connaît déjà (git, kubectl) ni sur les API où l'agent doit pouvoir demander n'importe quoi (PromQL). | Le jour où une réponse **bornée et connue d'avance** manquerait vraiment — l'Alertmanager, dont l'API v2 est peu représentée dans l'entraînement, est le meilleur candidat. Alors : un frontal **mince et sans secret**, qui appelle le loopback où l'injection a lieu, et qui peut donc vivre dans la zone agent sans casser l'invariant. Jamais un serveur tiers avec le jeton dedans, et jamais avant qu'un besoin mesuré le justifie. |

---

## ⚡ 5. Guide de reprise rapide

### 🔗 Accès SSH

```bash
ssh <admin>@<vm_ip>              # admin
ssh {{ dev_name }}@<vm_ip>   # zone agent
```

### 🚑 Accès perdu, sans console

Aucun compte de la VM n'a de mot de passe : la console Proxmox n'est **pas** une porte de secours. L'agent invité QEMU en est une — il est provisionné par ce projet :

```bash
qm list                          # le VMID
qm guest exec <vmid> -- /bin/bash -c 'systemctl is-active ssh; fail2ban-client status sshd | tail -6; uptime -p'
qm guest exec <vmid> -- /usr/bin/fail2ban-client set sshd unbanip <votre-ip>   # ban fail2ban
qm guest exec <vmid> -- /usr/bin/systemctl start ssh                           # sshd arrêté
# Un mot de passe de console, sans toucher à SSH (PasswordAuthentication reste à no) :
qm guest exec <vmid> -- /bin/bash -c "echo '<compte>:<mot-de-passe>' | chpasswd"
```

**Le piège, mesuré** : la prison SSH est en `mode = aggressive` — une connexion qui **ne s'authentifie pas** compte déjà comme un échec. Cinq échecs dans les dix minutes précédentes (un test de port répété suffit, et une VM qui redémarre en produit aussi) valent **une heure de ban**. D'où `security_hardening_fail2ban_ignoreip`, qui doit nommer le poste de contrôle.

**L'autre piège, mesuré** : `ufw limit 22/tcp` compte **6 connexions neuves par 30 s et par source** (`recent`, `hit_count 6`). Une rafale de sessions — une campagne de vérifications qui enchaîne les `ssh`, par exemple — se voit refuser la suivante, et le refus est un **`Connection refused` immédiat**, à ne pas confondre avec un ban : celui-ci retombe seul en une trentaine de secondes, là où le ban fail2ban tient une heure et exige `unbanip`.

**Le troisième, mesuré le 21/09/2026** : un play interrompu **après** la levée du filtre d'egress laisse la zone agent **ouverte** (`nft list tables` sans `inet dev_egress`), et `systemctl start dev-egress` **ne la referme pas** — l'unité `oneshot` est déjà `active (exited)`, donc `start` ne fait rien. Le geste est `systemctl restart dev-egress`, à confirmer par `nft list chain inet dev_egress output | grep -c 'tcp dport !='` (**attendu : 4 règles**). La fenêtre a duré une dizaine de minutes le temps d'un diagnostic : c'est le mode d'échec que le §0 assume (*fail-open*) pour un run qui casse avant `dev_egress`, et il vaut mieux le reconnaître vite que de croire la zone fermée.

**Le second piège, mesuré** : l'`sshd` **système** garde les pénalités de source d'OpenSSH 10 (`persourcepenalties … authfail:5 min:15 max:600`). Une connexion qui n'authentifie pas compte comme un échec, chaque échec ajoute 5 s de refus **pour votre IP**, et un client qui réessaie en boucle (agent SSH vide, `BatchMode=yes`) **entretient** la pénalité : `Permission denied (publickey)` *après* que le serveur a reconnu la clé (`Server accepts key`). Il n'y a rien à débloquer — **attendre** une quinzaine de secondes suffit, et réessayer ne fait que prolonger. Preuve dans le journal : `journalctl -u ssh | grep srclimit`.

### 🧪 Vérifications de santé

```bash
# Depuis le poste de contrôle : sondes d'effet, lecture seule.
ansible-playbook -i inventory/inventory.yml audit.yml

# Zone dev — ce qui doit passer…
ssh <admin>@<vm> "sudo -u dev -H bash -lc '
  curl -s http://127.0.0.1:4000/v1/models | jq -r \".data[].id\"        # les alias DÉCLARÉS, rien d'autre
  curl -m 4 -sS -o /dev/null https://example.com && echo internet-ok   # internet public autorisé
  getent hosts example.com                                              # résout (résolveur déclaré)
  timeout 3 bash -c \"exec 3<>/dev/tcp/127.0.0.1/6768\"; echo orca=\$?    # 0  : porte déclarée (API Orca)
  timeout 3 bash -c \"exec 3<>/dev/tcp/127.0.0.1/11434\"; echo up=\$?     # 124: amont fermé, table d’alias obligatoire
  timeout 3 bash -c \"exec 3<>/dev/tcp/10.20.53.254/443\"; echo lan=\$?   # 124: intérieur refusé
'"

# Le relais git : l’agent pousse, ne détient rien, n’obtient aucun shell
ssh <admin>@<vm> "sudo -u dev -H git ls-remote ssh://git-broker/<owner>/<repo>.git | head -3"
ssh <admin>@<vm> "sudo -u dev -H ssh git-broker id"                      # refusé, et journalisé
ssh <admin>@<vm> "sudo journalctl -t git-broker -n 5"

# Le filtre : chargé, et quelles portes ?
ssh <admin>@<vm> "sudo nft list chain inet dev_egress output | grep -oE 'tcp dport != \{[^}]*\}'"

# Les sandboxes et le runtime
ssh <admin>@<vm> "sudo -u dev -H env MSB_LIBKRUNFW_PATH=/opt/microsandbox/lib/libkrunfw-linux-x86_64.so msb doctor"
ssh <admin>@<vm> "sudo -u dev -H msb ls"
ssh <admin>@<vm> "sudo journalctl -u orca-server | grep -o 'orca://pair?code=[^\"]*' | tail -1"

# Les comptes à clé : rien de lisible par dev
ssh <admin>@<vm> "sudo -u dev find /var/lib/infer-gateway /var/lib/git-broker -readable 2>/dev/null | head"

# Durcissement des unités qui portent une clé
ssh <admin>@<vm> "systemd-analyze security inference-gateway.service | tail -2"
ssh <admin>@<vm> "systemd-analyze security git-broker-ssh.service | tail -2"

# Validation locale du code
tofu -chdir=iac validate && ansible-lint
```

### 📌 Point de départ recommandé

**Phases 0 à 12 faites et mesurées sur `vm-devbox`** (VM 105, `10.20.53.3/24` sur `vmbr53`,
6 vCPU / 16 GiB / 120 GiB) : play sans échec, audit entièrement vert — le nombre de sondes grandit
avec chaque phase, c'est le vert qui compte, pas le compte. **Phase 14 décidée** : une microVM
`microsandbox` par workspace, proxy internet et proxy d'injection **retirés** (le code, pas seulement
les flags) — mesuré sur la VM : internet `rc=0`, LAN `rc=124`, DNS par le stub `127.0.0.53`, `6768`
joignable depuis l'uid `dev`, `8080`/`8002` disparus.

Ce que le premier déploiement réel a établi, et qui reste vrai : la toolchain de vérification est
exécutable **en tant que `dev`** ; le pairing Orca est joignable depuis le Mac (`404` en 6 ms, donc la
règle `ct state` fonctionne) et n'expose que les alias `author`/`verifier` (l'inférence répond `401`
tant que `ollama signin` n'est pas fait) ; `msb` fonctionne sur cette VM **si** `cpu_type = "host"`
et `dev` dans le groupe `kvm`.

Ce qu'il a corrigé au passage : `sops` n'existe plus dans Ubuntu 26.04 ; `systemd` expanse `%U` en
`0` dans `ReadWritePaths` d'une unité système ; `orcad-server` ouvre un port loopback **éphémère**
dont le nom de processus est `MainThread` ; deux des trois noms de modèles `:cloud` du brief
n'existent pas ; le résolveur effectif est le stub `127.0.0.53`, pas l'amont déclaré ; `msb doctor`
écrit sur **stderr** ; et `--supervise` cache l'URL d'appairage.

**Restent à implémenter** : la Phase 14 (les workspaces — le code de ce qui est décidé ci-dessus),
puis 13 (harnais Pi + `pstack`), 15 (verrou de vérification), 16 (DLP), 17 (atlas et règles de lint),
18 (Makefile).
