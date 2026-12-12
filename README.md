# IAC AI Devbox

OpenTofu + Ansible that turn a **Proxmox VE** virtual machine into a hardened, 24/7 **AI development hub** built around **Paseo** and **microsandbox (`msb`)**.

### Why this exists

Running autonomous coding agents with cloud LLMs usually forces an uncomfortable trade-off: either you babysit every tool call, or you hand the agent your SSH keys, forge tokens, and LAN access.

**IAC AI Devbox** removes that trade-off:
- **Zero real credentials inside any agent.** Forge SSH keys, forge API tokens, and LLM provider keys live in separate host accounts and are injected or relayed *outside* the microVM.
- **One KVM microVM per workspace.** Every task gets its own Linux kernel, standalone Git clone, and Docker daemon — archiving the workspace destroys the microVM and revokes its single-repo key.
- **Always-on VM, thin client laptop.** Everything runs 24/7 on your Proxmox VM; Paseo Desktop on your Mac/laptop is just a remote screen you can close anytime.
- **Disposable by design.** No migration scripts: `tofu destroy && tofu apply` + `ansible-playbook` rebuilds a clean Devbox from scratch.

---

## Who holds what?

Every secret and capability is isolated in its own Linux account or microVM boundary:

| Component / Account | Role | Holds | Cannot access |
|---|---|---|---|
| **Laptop (Paseo Desktop)** | Thin client (UI / CLI) | Operator SSH key + Paseo daemon password | Working clones, forge keys, KVM |
| **`paseo`** *(host account)* | Runs Paseo daemon + `paseo-msb` plugin | `PASEO_PASSWORD`, loopback microVM SSH key, narrow `sudo` to create/destroy sandboxes | Forge SSH keys, forge API tokens, LLM provider keys, `/dev/kvm`, LAN (`nftables` drop), `devbox-workspace exec` |
| **`devbox`** *(host account)* | Owns KVM microVMs (`msb`) & workspaces | `/dev/kvm`, `/etc/devbox/<forge>.token` (`0640`), workspace clones | Forge SSH account key, LLM provider keys, Paseo DB/password |
| **`git-broker`** *(host account)* | Loopback SSH Git relay (`127.0.0.1:2222`) | Forge machine-account SSH key (`0700`) | Forge API tokens, microVMs, LLM keys |
| **`infer-gateway`** *(host account)* | Loopback LiteLLM proxy (`127.0.0.1:4000`) | LLM / Ollama `:cloud` credentials (`0700`) | Forge keys, microVMs, Paseo |
| **`Worker` microVM** *(KVM guest)* | Autonomous coding + Docker | Ephemeral 1-repo relay SSH key + optional placeholder `FORGE_TOKEN` (substituted *outside* the VM only toward the forge) | Real forge SSH key, real forge token, LLM keys, LAN, Paseo `6767`, other repos over SSH *(scope `FORGE_TOKEN` on the forge if HTTPS/API is enabled)* |
| **`Worker (LAN)` microVM** *(KVM guest)* | Operator-controlled IaC / LAN tasks (`LAN` badge) | Same as `Worker` + operator-approved RFC1918 egress rules (`private` or CIDR/port allowlist) | Real forge SSH key, real forge token, LLM keys, Paseo `6767`, host loopback (`host`), non-approved LAN targets |
| **`Bot` microVM** *(KVM guest)* | 24/7 orchestrator / planner | Persistent `/workspace`, read-only `/projects:ro` mirrors, Paseo MCP token (with `create_workspace` hidden) | Any Git push key, any forge token, LLM keys, LAN, `PASEO_PASSWORD`, creating `Bot` workspaces (LAN workers require human approval) |

---

## Architecture

```
Mac client (thin client — can be turned off anytime)
  └── ssh://paseo@<vm> (OpenSSH PermitOpen 127.0.0.1:6767 only + Paseo password)

Proxmox VE VM (Ubuntu, cpu_type = host → /dev/kvm)
├── Account `paseo` (orchestrator daemon — NO forge tokens, NO /dev/kvm, nftables egress filter;
│   │               holds orchestrator credentials `PASEO_PASSWORD` + `endpoint_ed25519` + narrow sudo,
│   │               which is why `paseo-msb` is FAIL-CLOSED and runs ZERO agents/terminals on the host)
│   ├── paseo-server.service (127.0.0.1:6767 loopback only, port 6767 closed in UFW, relay disabled)
│   ├── Plugin `paseo-msb` (fail-closed Launch-wrap hooks + `Projects` UI screen + `Worker` vs `Bot` selector)
│   ├── /opt/paseo-bin/git (relays any git command on microVM clones INSIDE the microVM — zero host git)
│   ├── /home/paseo/bot/      (bot project anchor → defaults to `bot` microVM profile)
│   └── /home/paseo/projects/ (imported repos under `<forge>/<owner>/<name>` → defaults to `worker` profile)
│       └── sudo -n -u devbox devbox-workspace create|archive|resume|suspend|destroy|import (`exec` & `--allow` forbidden)
│       └── /usr/local/bin/devbox-wrap ──► loopback SSH 127.0.0.1:2300-2399
│
├── Account `devbox` (sandbox owner — /dev/kvm, `msb`, /etc/devbox/*.token 0640 root:devbox, home 0710)
│   ├── Profile `worker` microVM (libkrun + KVM, `devbox/workspace:1`: Pi + dockerd + dev toolchain)
│   │   ├── Standalone git clone (zero shared `.git` with other projects or worktrees)
│   │   ├── Network default DENY: public:443, host:4000 (LiteLLM), host:2222 (git-broker),
│   │   │   DNS, and declared forge API host:443 (NEVER LAN, NEVER Paseo 6767; Paseo MCP token stripped)
│   │   └── Forge API token injected outside the guest via `msb --secret FORGE_TOKEN:passthrough=...`
│   └── Profile `bot` microVM (libkrun + KVM, lean 2 GiB, no dockerd)
│       ├── Persistent per-bot `/workspace` + read-only `/projects:ro` mount of all imported repos
│       ├── Network default DENY: public:443, host:4000 (LiteLLM), host:6767 (Paseo `/mcp/agents`
│       │   with capability token), DNS (NEVER LAN, NEVER git-broker:2222, NEVER forge tokens)
│       └── Extra `devbox_import_project`, `devbox_sync_projects` & `devbox_create_workspace` tools (non-bot profiles only; built-in `create_workspace` hidden)
│
├── Account `git-broker` (home 0700 — forge SSH account keys)
│   └── 127.0.0.1:2222 SSH relay (3 verbs only: upload-pack, receive-pack, lfs-authenticate;
│       1 ephemeral session key per microVM, locked to 1 repository)
│
└── Account `infer-gateway` (home 0700 — provider keys / Ollama :cloud)
    └── 127.0.0.1:4000 LiteLLM alias table (`fast-cloud`, `deep-cloud`, `fast-local`, `cyber-local`)
```

### Security invariants

1. **No real credential inside any coding agent's microVM.**
   - Forge SSH deploy key stays in `git-broker` (`0700`); each microVM gets a single-repo session key.
   - Forge API token stays in `/etc/devbox/<forge>.token` (`0640 root:devbox`) and is substituted by
     `msb` *outside* the guest only towards the forge host (`block-and-log` elsewhere).
   - LLM provider keys stay in `infer-gateway` (`0700`); microVMs only see aliases on
     `host.microsandbox.internal:4000` (forwarded to host `127.0.0.1:4000`).
   - Public HTTPS repos / community forks (`--forge public`) boot with **zero** forge keys, **zero**
     API tokens, **zero** internal network rules, and SSRF protection (internal/CGNAT IPs and HTTP
     redirects refused at clone time).
   - `worker` microVMs never receive Paseo's MCP bearer token (`devbox-wrap` strips it fail-closed and
     `msb` blocks `host:6767`).
2. **The forge enforces merge control.** `main` is protected against direct push and merges stay human.
3. **Standalone clone + microVM per workspace.** Every project workspace gets its own kernel,
   its own `dockerd`, its own ports, and its own standalone `.git` directory. Both `pi` (and its
   `read`/`write`/`edit`/`bash` tools), interactive terminals, and `paseo.json` workspace scripts run
   inside the microVM via Paseo's `Launch wrap`.
4. **Loopback-only Paseo & workspace SSH endpoints.** Only port `22/tcp` is exposed on the LAN:
   `paseo-server` listens exclusively on `127.0.0.1:6767` (reached via OpenSSH `Match User paseo`
   with `PermitOpen 127.0.0.1:6767 localhost:6767` + `PASEO_PASSWORD`), and workspace endpoints
   `127.0.0.1:2300-2399` are never opened on the LAN.
5. **Fail-closed sandboxing & zero host-side `git` on guest trees.**
   - `paseo-msb` refuses (`throw`) any workspace, agent, terminal, or command that does not resolve
     to an isolated `worker` or `bot` microVM.
   - `/opt/paseo-bin/git` relays every `git` command targeting `/home/devbox/work/*` **inside that
     workspace's microVM** over loopback SSH, and `devbox-workspace destroy` never runs host `git`
     on a guest-writable clone (eliminating `.git/config` `filter.*`/`textconv`/`gpg.program` RCE).

---

## Prerequisites

- A **Proxmox VE** host with API token and a datastore with `snippets` enabled.
- **OpenTofu** and **Ansible** (`ansible-galaxy collection install -r ansible/requirements.yml`).
- An **ssh-agent** loaded with your operator key.
- A forge reachable over SSH from the VM (e.g. Forgejo) with one machine-account SSH key and API
  token (`write:repository`).

---

## Configuration & Deployment

```bash
cp iac/terraform.tfvars.example iac/terraform.tfvars
cp ansible/inventory/inventory.yml.example ansible/inventory/inventory.yml
cp ansible/group_vars/all.yml.example ansible/group_vars/all.yml
```

Then deploy from scratch:

```bash
cd iac && tofu init && tofu apply
cd ../ansible
ansible-playbook -i inventory/inventory.yml playbook.yml
ansible-playbook -i inventory/inventory.yml audit.yml
```

Fast targeted updates (e.g. plugin or helper edits without running `apt upgrade`):

```bash
ansible-playbook -i inventory/inventory.yml playbook.yml --tags paseo
ansible-playbook -i inventory/inventory.yml playbook.yml --tags devbox
ansible-playbook -i inventory/inventory.yml playbook.yml --tags image -e workspace_image_mode=always   # refresh latest Pi & extensions
```

By default, `devbox-image-refresh.timer` also refreshes `devbox/workspace:1` daily at `04:00` (new sandboxes pick up the updated image without affecting running microVMs).

Rebuilding from scratch:

```bash
cd iac && tofu destroy -auto-approve && tofu apply -auto-approve
cd ../ansible
ansible-playbook -i inventory/inventory.yml playbook.yml
ansible-playbook -i inventory/inventory.yml audit.yml
```

If using Ollama `:cloud` models, open the sign-in URL exported by the playbook:

```bash
cat ansible/output/ollama-signin-url.txt
```

---

## Operating Paseo + `paseo-msb`

1. **Connect Paseo Desktop** on your Mac via **Settings → Add host → Remote SSH**:
   - Destination: `ssh://paseo@<vm-ip>` (key-based SSH; `sshd` scopes local forwarding to `127.0.0.1:6767` only)
   - Daemon password: `cat ansible/output/paseo-password.txt` (generated once on the control node, `0600`, gitignored).
2. **Import, sync, or delete projects from the Paseo UI** (open **Projects** in the sidebar), via a bot (`devbox_import_project` / `devbox_sync_projects`), or over SSH:
   ```bash
   ssh paseo@<vm> "devbox-import --forge forgejo --repo Owner/name"
   ssh paseo@<vm> "devbox-import --url https://github.com/owner/repo.git"
   ssh paseo@<vm> "devbox-import --sync [forge/Owner/name]"
   ```
3. **Create a workspace in Paseo** (manually in the UI, or via a bot calling `devbox_create_workspace` + `create_agent`):
   - In the *New workspace* screen, choose the **Sandbox profile** selector added by `paseo-msb`
     (the sidebar shows a `WORKER`, orange `LAN`, `BOT`, or red `HOST` badge on each workspace; total non-archived sandboxes are capped by `devbox_workspace_max_sandboxes`, default `12`, and idle workers auto-stop after `devbox_workspace_idle_stop_hours`, default `4`h):
     - **`Worker`** (default for `/home/paseo/projects/*`): standalone Git clone + Docker microVM, zero access to Paseo `6767` or LAN. Bots can run multiple agents in parallel inside the same Worker microVM.
     - **`Worker (LAN)`** (enabled by default, controlled by `devbox_workspace_lan_enabled`): same as `Worker` plus explicit RFC1918 egress rules (defaults to `private` from the UI with a clickable **LAN scope** editor for narrower CIDRs/ports). Bots cannot create `Worker (LAN)` unilaterally — they call `devbox_create_lan_workspace({ project, lanAllow, reason })`, which sends a Paseo notification and opens an in-chat approval card where you can review, edit the `lanAllow` rules, approve, or deny.
     - **`Bot`** (default for `/home/paseo/bot`, auto-registered in Paseo, UI-only): lean isolated microVM with Paseo `/mcp/agents` control, its own persistent `/workspace`, read-only `/projects/<forge>/<owner>/<name>` access to all imported repos, and `devbox_import_project` / `devbox_sync_projects` / `devbox_create_workspace` / `devbox_create_lan_workspace` (built-in `create_workspace` is hidden via `agents.providers.pi.paseoTools.disabledTools`) — zero access to Git push keys, forge tokens, `PASEO_PASSWORD`, `paseo.db`, or other microVMs' SSH keys. Bots can never create `Bot` workspaces, host worktrees, subagents, or terminals inside a `Bot` microVM.
   - **HTTP previews**: open the **Preview** panel (globe icon) on any Worker workspace to forward a microVM port (`3000`, `5173`, etc.) to host loopback `127.0.0.1:2400-2499` and open it directly inside Paseo Desktop's built-in Browser tab (zero LAN ports opened; tunnels auto-stop when the workspace is archived or its project is deleted). Closing the Browser tab or Desktop leaves the tunnel running: stop it from the Preview panel when done, since an active preview counts as SSH activity and excludes the worker from idle auto-stop.
   - **Interactive vs autonomous Pi**: `rpiv-ask-user-question` is **enabled by default** for all human sessions (Chat Pi, Terminal Pi, and manual `pi` inside a terminal) and **always disabled** on bot-spawned agents (or when you toggle **`Ask questions`** off in the composer).
   - Every Pi agent, terminal, and workspace script transparently runs inside its workspace's microVM via `/usr/local/bin/devbox-wrap` (note: Paseo's worktree setup/teardown hooks do not run since microVMs replace host worktrees; keep `paseo.json` committed in your repo rather than editing it in Paseo's project settings screen).
   - Archiving the workspace in Paseo (`workspace.archive.after`) stops the microVM, revokes its relay key, and keeps up to `devbox_workspace_max_archived` (default `8`) stopped archives so accidental archives can be restored from Paseo's **Archived** bar; older archives beyond the limit are destroyed automatically.
4. **Run autonomous bots 24/7 (100% isolated in microVMs):**
   - Create a permanent workspace per bot under `/home/paseo/bot` (or select **Bot** on any project).
   - Each bot keeps its own notes/`AGENTS.md` in `/workspace`, which is bind-mounted from `/home/devbox/work/_bot/<name>/<instance>/repo` on the host VM (so Proxmox VM backups include it as long as the bot workspace is kept; evicting an archived bot beyond `devbox_workspace_max_archived` deletes the directory).
   - Each bot reads any repo in `/projects:ro`, syncs mirrors on demand, and spawns isolated `worker` microVMs across repositories via `devbox_create_workspace` + `create_agent`.
5. **Inspect or clean up sandboxes manually if needed:**
   ```bash
   ssh paseo@<vm> "sudo -n -u devbox devbox-workspace ls"
   ssh paseo@<vm> "sudo -n -u devbox devbox-workspace doctor"
   ssh paseo@<vm> "sudo -n -u devbox devbox-workspace prune --apply"
   ```
