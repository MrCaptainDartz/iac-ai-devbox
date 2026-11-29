# IAC AI Devbox

OpenTofu + Ansible that turn a **Proxmox VE** virtual machine into a hardened, multi-project
**AI development hub**: an Orca ADE runtime that stays up, one **microVM per task** for the agents,
a git relay that keeps every key out of those VMs, and one inference gateway that keeps the model
provider's key on the host.

The machine is disposable (`tofu destroy` + `apply`), and so is the repository's assumption: nothing
here is written to repair an existing installation. What it does is build one.

---

## 🎯 What it builds

1. **The VM (OpenTofu)**: Ubuntu Cloud-Init on Proxmox VE, `qemu-guest-agent`, Virtio-RNG, optional
   GPU/PCI passthrough. **`cpu_type = "host"`** is required: the sandboxes boot through KVM, and a
   masked CPU type hides the virtualization extensions (measured: no `/dev/kvm`, `msb doctor` fails).
2. **Two host accounts, because one of them runs model output.**
   - **`orca`** runs `orca serve`, its terminals and its bots — so it runs what a model wrote. It
     reads `/etc/devbox` (nothing), the relay's key (nothing), the provider's key (nothing), and it
     is **not in the `kvm` group**: a compromised orchestrator cannot even open a VM.
   - **`devbox`** owns microsandbox, the workspaces and the forge API tokens, and is the only
     account in `kvm`. The two meet through one sudoers rule — `orca` may run the workspace helper
     as `devbox`, which returns a port and never a secret.
3. **Two secrecy accounts, one per component that needs a key**:
   - `infer-gateway` — the loopback **inference gateway** (LiteLLM on `127.0.0.1:4000`), which holds
     the provider key and the alias table (`author`, `verifier`, …);
   - `git-broker` — the **git relay** (SSH front on `127.0.0.1:2222`), which holds the deployment key
     and re-originates each session to the forge.
   Neither runs model-produced code, their homes are `0700`, and neither host account can read them —
   the audit checks that.
4. **One microVM per workspace** (`microsandbox`/`msb`, libkrun + KVM): each task gets its own kernel,
   its own `git clone`, and its own Docker daemon, with Pi as the agent. A sandbox reaches the host's
   loopback services only through two declared ports (`4000` gateway, `2222` relay), never the LAN,
   never another workspace, never Orca's own API. The single internal exception is its **forge's API
   host**, allowed by name and needed for the pull request — one destination, pinned by a `msb`
   network rule, and mirrored by one declared exception in the host's egress filter (the sandbox's
   outbound proxy runs as `dev`, so it is the host filter that carries the packet). *(Phase 14,
   design decided and measured.)*
   The router is an **Orca bot** — a name, a purpose, a memory, schedules, and one worker per task —
   so no orchestrator has to be written (Phase 17).
5. **Egress policy (nftables, per uid)**: the dev account reaches the **public internet** directly and
   the inside **only where declared** — RFC1918, CGNAT, link-local and their IPv6 equivalents are
   dropped, except the one internal `host:port` a sandbox needs for its forge API; name resolution
   goes to the declared resolver only. The loopback stays an allowlist of doors, so the
   provider's own port cannot be reached around the gateway.
6. **The forge as the real bound**: the agent pushes branches through the relay; `main` is protected
   against direct push, and `enable_merge_whitelist` keeps merges human. That is what limits a
   compromised runtime — not the VM's own walls.
7. **A deterministic toolchain, inside the image**: `opentofu`, `tflint`, `trivy`, `sops`, `age`,
   `gitleaks`, `ast-grep` (`sg`), `ansible-lint` and the harness — pinned by version, each release
   asset verified against its publisher's checksum, and `verify-tools` proves them runnable **at build
   time and again inside every live workspace**. The host keeps only what it operates with: the agent's
   tools are not installed twice, at two versions, in two places.
8. **Host hardening**: SSH keys only (no passwords, no root, post-quantum kex), UFW + Fail2ban,
   unattended-upgrades, sysctl/AppArmor/auditd, `limits.d` anti-DoS, umask `027`.

---

## 🛠 Prerequisites

- A **Proxmox VE** cluster with an API token, and a directory datastore with `snippets` enabled.
- **OpenTofu** (or Terraform) and **Ansible** (with `community.general`:
  `ansible-galaxy collection install -r ansible/requirements.yml`).
- An **ssh-agent** loaded with a key that opens `root@<proxmox-node>`: the provider uploads the
  Cloud-Init snippet over SSH.
- A **forge** reachable over SSH from the VM (Forgejo, GitLab, GitHub) and one write deploy key per
  repository you declare. No SaaS account is needed anywhere else — `msb` is Apache-2.0 and local.

---

## ⚙️ Configuration

```bash
cp iac/terraform.tfvars.example iac/terraform.tfvars
cp ansible/inventory/inventory.yml.example ansible/inventory/inventory.yml
cp ansible/group_vars/all.yml.example ansible/group_vars/all.yml
```

### 1. Infrastructure (`iac/terraform.tfvars`)

- `proxmox_api_url` / `proxmox_api_token`, `ssh_public_key`;
- `vm_config`: node, bridge/address/gateway, `cpu_cores`, `memory_mb`, `disk_*`;
- **`cpu_type = "host"`** — without it the guest sees no `/dev/kvm` and no sandbox can boot.

### 2. Inventory (`ansible/inventory/inventory.yml`)

`ansible_host` = the VM's address, `ansible_user: ubuntu`.

### 3. Settings (`ansible/group_vars/all.yml`)

**Dev account and egress**

- `dev_name` (default `dev`), `dev_ssh_keys` (extra public keys), `ssh_allow_tcp_forwarding`.
- `security_hardening_fail2ban_ignoreip`: sources Fail2ban never bans. The SSH jail is *aggressive* —
  a connection that never authenticated already counts — so declare the control node.
- `dev_egress_filter_enabled` (default `true`), `dev_egress_loopback_extra_ports` (empty: the Orca
  endpoint is no longer a loopback door — the app reaches it over the LAN, see below). **22 and 53
  are never doors** — a pre-flight assertion refuses them before the filter is applied.

**Orca runtime**

- `orca_server_enabled` (default `false`; the Devbox profile sets `true`), `orca_server_port` (`6768`,
  the one port the LAN may reach), `orca_server_local_port` (`6769`), `orca_server_bind`
  (`127.0.0.1`), `orca_server_pairing_name` / `_address`
  (`devbox.infra-dev.local` / `wss://devbox.infra-dev.local:6768`).
- `orca serve` knows `--bind`, so the runtime listens on **loopback only**; what faces the LAN is
  nginx, terminating TLS. The certificate is **self-signed, 10 years**, generated on the control
  machine into `ansible/files/devbox-tls/` (gitignored) so a rebuilt VM keeps the one the Mac has
  already trusted, with SANs `DNS:devbox.infra-dev.local` and `IP:10.20.53.3`. The name matters: the
  VM can change address without reissuing anything.

**Sandboxes (`msb`)**

- `devbox_msb_enabled` (default `false`), `devbox_workspace_ssh_port_base` / `_span` (`2300`, 100):
  the endpoints Orca dials are allocated inside that range — the only range the host firewall opens
  besides `22` and `6768`.
- `devbox-workspace create … [--profile <name>] [--allow <target>]`: `--profile interactive` is the
  same image with the extension that asks the operator a question (never in the default profile — an
  autonomous agent has nobody to answer); `--allow` is per-workspace network opt-in, translated into
  `msb --net-rule allow@<target>` (`10.20.53.0/24`, `10.20.4.253:tcp:443`, …), recorded in `meta.json`
  and shown by `ls`.

**Inference**

- `ollama_enabled` + `ollama_signin_required` + `ollama_models`: Ollama is the authenticated **client**
  for the `:cloud` models; no model runs on this VM. The signin is interactive — the first deployment
  stops there by design.
- `inference_gateway_enabled`, `inference_gateway_port` (`4000`), `inference_gateway_upstream_url`,
  `inference_gateway_models`: the **alias table**, four names — `fast-cloud`, `deep-cloud`,
  `fast-local`, `cyber-local` (capability + location). The agent asks for a name, never a provider
  model; the provider key stays in `infer-gateway`'s home. A model the deployment did not declare is
  refused in 400, and `litellm_settings.drop_params: true` drops the OpenAI fields a provider does
  not know (`ollama_chat does not support parameters: ['store']` came back as a 400, measured) — that
  translation is the point of the alias.

**Secrecy accounts**

- `inference_gateway_user` (default `infer-gateway`), `git_broker_user` (default `git-broker`): each
  must differ from `dev` and from each other — a pre-flight refuses a shared account.

**Git relay**

- `git_broker_enabled`, `git_broker_ssh_port` (`2222`), `git_broker_forge_ssh_{user,host,port}`,
  `git_broker_forge_host_key` (**pinned** `known_hosts` line), `git_broker_repos` (the only reachable
  `key_src` per forge (the machine account's SSH key; generated under `output/` when absent, then the
  play stops so you can register its public half) and `api_token_src` per forge (the API token that
  opens pull requests and moves LFS objects — `write:repository`, never in the repo; written
  `/etc/devbox/<name>.token`, `0640 root:dev`, and handed to `msb` as an **environment
  reference** at sandbox creation, so the sandbox config holds `${FORGE_TOKEN}` and never the value).
  Its own `AuthorizedKeysFile`, because the placeholder key must open nothing but this front.

**System**

- `system_timezone_value`, `essential_packages_extra`, `system_reboot_on_kernel_update`.

---

## 🚀 Deployment

```bash
cd iac && tofu init && tofu apply          # 1. the VM
cd ../ansible
ansible-playbook -i inventory/inventory.yml playbook.yml   # 2. the machine
ansible-playbook -i inventory/inventory.yml audit.yml      # 3. the effect probes
```

The relay needs **one account key per forge** (`git_broker_forges[].key_src`). A missing key is
generated on the control node and the play **stops there**, so its public half can be registered on
the forge, on a machine account with write access to the projects it should reach — the forge's own
settings are the only place that access is granted. Run the play again when the key is registered.

Register that key on a **machine account** (`devbox-bot`), never on a person's account: the token
that opens pull requests and moves LFS objects (`api_token_src` in the same forge entry, scope
`write:repository`) is created there too, so a forge is one identity to revoke. If the
repository still carries an older **per-repository deploy key**, remove it once the account key is
in place — two paths to the same power is one too many.

The Ollama sign-in is **not** a stop: the play completes, the inference path answers `401`, and the
audit reports it as pending until an operator runs `ollama signin` on the VM. Three things stay
operator gestures because Orca only accepts them from the app: pairing the runtime, creating a
**bot** (`orca bot create` merely *proposes* it), and choosing the recipe in **Run on**.

The play applies the egress filter **early** (right after the firewall) and **never lifts it**: it
allows the public internet, so provisioning no longer needs a window. A run that dies leaves the zone
filtered, not open.

---

**Rebuilding the VM** is unattended as long as these live outside git, and they do:

| State | Where | Lost = |
|---|---|---|
| forge account key | `ansible/output/forgejo-bot.key` | re-register it on the forge's machine account |
| forge API token | `ansible/files/forgejo.token` | regenerate the token on the forge |
| internal root CA | `ansible/files/infra-services-ca.pem` | re-export it from the forge's chain |
| projects, repos, addresses | `ansible/group_vars/all.yml`, `iac/terraform.tfvars` | a deployment that describes nothing |

Everything else is rebuilt by `tofu apply` + the play. The one thing that cannot follow a rebuild is
the Ollama sign-in: it is an OAuth gesture inside the VM, so it is repeated by hand, and nothing
waits on it.

## 🖥 Operating it

**One microVM per workspace (recipe).** `orca.yaml` at the repository root declares how Orca builds a
workspace for this project:

```bash
orca vm recipe doctor devbox --repo-path . --provision    # runs it, checks the answer, cleans up
```

Nothing has to be configured per project: the recipe reads `owner/name`, the branch and the commit
from the clone Orca opened, hands them to `devbox-workspace` on the VM, and returns the endpoint.
Two consequences worth knowing. A commit that was never pushed is refused — the forge is the bound,
not the VM. And the Mac needs no relay: it reaches Forgejo directly on **2222** (22 is the ingress
host's own sshd, 443 is closed), while the *sandbox* reaches it only through the relay.

The second entry, `devbox-internal`, is the same workspace with the internal network opened. Its
policy is the argument list on the `create:` line — one target each (`10.20.4.253:tcp:443`,
`10.20.53.0/24`, or the group `private` if you truly mean every RFC1918 address). An `internal`
creation with no target is refused rather than widened, and whatever was granted is recorded in the
workspace metadata and shown by `devbox-workspace ls`.

**Pair a client.** The runtime has no terminal, so it runs with `--json`: the ready event, pairing URL
included, lands in its journal on every start. It advertises `wss://devbox.infra-dev.local:6768`; the
Mac must trust the certificate once (`sudo security add-trusted-cert -d -r trustRoot -k
/Library/Keychains/System.keychain ansible/files/devbox-tls/devbox.infra-dev.local.crt`), otherwise the
app cannot validate it — a WebSocket has no "accept anyway" dialog.

```bash
ssh ubuntu@<vm> "sudo journalctl -u orca-server | grep -o 'orca://pair?code=[^\"]*' | tail -1"
```

Paste it into the Orca desktop app (**Add Server**), or into the mobile app once the desktop has it.
The URL embeds a device token — a secret, root-only journal, valid for the instance that emitted it.

**Work on a project.** The projects live under `/home/orca/projects/<repo>` on the host. With a recipe,
a workspace gets its **own clone** and its **own microVM**, through one helper:

```bash
# from the Orca account, which is what the recipe does:
sudo -n -u devbox devbox-workspace create --forge forgejo --repo Owner/name --branch feat/x --sha <commit> --instance ab12
# -> {"schemaVersion": 2, "checkoutMode": "provisioned-root", "connection": {...}, "projectRoot": "..."}
devbox-workspace ls [--json]     # what exists, where, and what state it is in
devbox-workspace suspend|resume  # freeze a VM and give back the same endpoint
devbox-workspace destroy   # deletes the VM, the relay line and the clone; says what it discards
devbox-workspace prune|doctor    # stale relay lines; runtime, relay, token, image
```

`create` is the whole contract: it registers the workspace's own key in the relay for **that one
repository**, checks out the commit on the branch the recipe named, boots the microVM with the
measured flags, and prints the JSON Orca dials. The branch keeps **its** name — prefixing it would
desynchronise the forge, the PR and Orca's sidebar — and safety comes from the key (one repository),
the forge (`main` protected) and git itself (a diverged branch refuses a plain push). A sandbox with no image can still be
created — but nothing useful runs in it: the image is the next piece.

**Git, and who holds what.**

| Acteur | Rôle |
|---|---|
| Orca (`dev`) | owns projects and workspaces, shows diffs, runs git **inside the sandbox** for recipe workspaces |
| the sandbox | its own clone: `status`/`diff`/`commit`/`push` run there, hooks included — never on the host |
| the relay (`git-broker`) | the only holder of the forge's account keys: **one session key per sandbox**, each forced to **one repository**, so a sandbox can only push where its own key says. Nothing but git crosses it — and branches are the forge's business, not the relay's |
| a **`msb` secret** (in the sandbox) | the forge API token enters the sandbox as a placeholder only: `msb` substitutes the real value, outside the guest, for the forge's host and no other |
| the forge | `main` protected, `enable_merge_whitelist` without the agent → a proposal can never become a deployment |

`pull`/`push` go through the relay, which serves **exactly three verbs** — `git-upload-pack`,
`git-receive-pack` and `git-lfs-authenticate`, all real protocol commands — and knows which sandbox
it is talking to: each workspace gets its own key, mapped in the relay to exactly one repository. A
sandbox that steals its own key gets no more than "push to my repository". **LFS is answered the way
`git-lfs` specifies it** — an href plus a header — and that header carries the **placeholder**, so
the broker hands out no credential and the sandbox substitutes the token towards the forge's host
only.

**The pull request is an API call the agent makes itself**, and the credential never travels with
it: the sandbox receives a `msb` secret
— a placeholder, substituted with the real token by `msb` *outside* the guest, only towards the
forge's host, after DNS and TLS identity checks, with `block-and-log` on any other destination.
Interception is needed because the placeholder sits in the `Authorization` header: SNI tells `msb`
where a connection goes, not what it carries, so only a terminated TLS session can be rewritten.
`msb` verifies the upstream certificate, and `--tls-bypass` keeps it out of hosts that pin theirs. So
the agent works with `tea` (the Gitea/Forgejo CLI, which Forgejo inherits; `gh` speaks GitHub only)
or plain `curl` on `/api/v1`, exactly as it would on GitHub — and what it can read is useless
outside the allowed host. Two credentials, two natures: SSH deploy key for git, API token for the
forge API.

---

## 🔒 Security model, and what it does not claim

```
Dev zone (uid dev: no provider key, no git key)
  orca serve  ·  msb  ·  one microVM per workspace
      │ loopback doors only: 4000 gateway · 2222 relay
      │ egress: public internet YES · LAN / CGNAT / link-local NO · DNS = declared resolver
      ▼
Secrecy accounts
  infer-gateway  → provider key + alias table        git-broker → deployment key + relay
  /etc/devbox    → forge API token → handed to msb as an env reference, never mounted
```

- **The boundary for agents is the microVM.** An agent (and its harness) runs inside its own kernel,
  with its own git and Docker: a supply-chain compromise of the harness stays there. That is why the
  L7 egress proxy and the credential-injection proxy were removed (Phases 3 and 5) — the sandbox's
  own deny-by-default policy and the host's nftables refusal of internal ranges cover what they did.
- **The secrecy accounts exist for the host, not the sandbox.** `orca serve` runs on the host and
  accepts connections; the provider key and the deployment key are the only things worth taking there.
  Two system accounts, two units — cheaper than the machinery needed to remove them (measured).
- **What a compromised runtime can do**: read its projects, push branches, rewrite feature branches.
  What it cannot do, because the *forge* says so: push to `main`, merge a pull request, delete a
  repository, or reach a repository outside `git_broker_repos` (one key per repository is the next
  step, Phase 14). It *can* open a pull request with the API token it never actually sees, and
  nothing can merge one.
  Residual, accepted:
  CI secrets (a pushed workflow runs with the repository's secrets — a forge-side problem), and the
  credential itself is readable by the dev account since there is no injection proxy any more.
- **What is not claimed**: one VM, so host processes share a kernel; the sandbox protects what runs
  *inside* it, not `orca serve`. There is no central log sink — journals are local and bounded.

---

## 📋 Status

- **Done and measured** on a fresh VM (deleted and recreated by OpenTofu): phases 0-12 — egress
  filter, inference gateway, git relay, Orca runtime, the Devbox toolchain, the audit — plus the
  simplifications: no L7 proxy, no token proxy, no host container engine, no `nvm`, accounts renamed
  to what they are (`dev`, `infer-gateway`, `git-broker`).
**The sandbox image.** Built on the VM by `buildah` (no Docker daemon, layered cache) from
`image/workspace/`, loaded into `msb`, and pinned by digest in the runtime manifest together with the
versions it resolved — `PI_VERSION=latest` included, recorded as `pi=1.6.0` rather than assumed. The
image ships Pi with `rpiv-todo`, `pi-web-search` and `pi-processes`; **not**
`rpiv-ask-user-question`, which waits for an answer no sandboxed agent will get — it lives in the
`interactive` profile, which the helper overlays on demand. `verify-tools` checks sixteen binaries at
build time and again inside every live workspace, so "the tools are there" is a verdict, not a claim.

- **Next**: Phase 14 (one microVM per workspace: helper, sandbox image, recipe, `msb` secret for the
  forge API), then 13
  (Pi and `pstack` **inside** the sandbox image), 15 (the deterministic verification lock), 16 (secret
  DLP), 17 (Orca bots as the router, plus the shared lint rules), 18 (Makefile).
- Phase order, invariants, measurements and the decisions taken (with what was rejected and why) are
  in [TODO.md](TODO.md).

---

## 🙌 Acknowledgments

Inspired by the [openclaw-ansible](https://github.com/openclaw/openclaw-ansible/) repository.
