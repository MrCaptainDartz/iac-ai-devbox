# IAC AI Devbox

OpenTofu + Ansible that turn a **Proxmox VE** virtual machine into a hardened, multi-project
**AI development hub**: a **Paseo** ADE daemon that stays up 24/7 (Web UI, Desktop, Mobile, CLI),
one **`msb` microVM per workspace** (both coding and PM) transparently wired through Paseo's
**Launch-wrap** hooks (`paseo-msb`), a git SSH relay that keeps forge keys out of those VMs, and an
inference gateway that keeps model provider keys on the host.

The machine is disposable (`tofu destroy` + `tofu apply`), and so is this repository's design:
nothing is written to migrate or repair an existing installation — every run builds a clean Devbox
from scratch.

---

## Architecture

```
Mac / Mobile client (thin client — can be turned off anytime)
  └── WireGuard / LAN ──► http://<vm>:6767 (Paseo Web UI + WebSocket, password protected)

Proxmox VE VM (Ubuntu, cpu_type = host → /dev/kvm)
├── Account `paseo` (orchestrator daemon — NO forge tokens, NO /dev/kvm, nftables egress filter;
│   │               holds orchestrator credentials `PASEO_PASSWORD` + `endpoint_ed25519` + narrow sudo,
│   │               which is why `paseo-msb` is FAIL-CLOSED and runs ZERO agents/terminals on the host)
│   ├── paseo-server.service (127.0.0.1:6767 + LAN:6767, UFW scoped to private/WG CIDR, relay disabled)
│   ├── Plugin `paseo-msb` (fail-closed Launch-wrap hooks + UI Sandbox profile selector: `Code` vs `PM`)
│   ├── /opt/paseo-bin/git (relays any git command on microVM clones INSIDE the microVM — zero host git)
│   ├── /home/paseo/pm/        (PM project anchor → defaults to `pm` microVM profile)
│   └── /home/paseo/projects/  (imported repos → defaults to `code` microVM profile)
│       └── sudo -n -u devbox devbox-workspace create|resume|suspend|destroy|import (`exec` & `--allow` forbidden)
│       └── /usr/local/bin/devbox-wrap ──► loopback SSH 127.0.0.1:2300-2399
│
├── Account `devbox` (sandbox owner — /dev/kvm, `msb`, /etc/devbox/*.token 0640 root:devbox, home 0710)
│   ├── Profile `code` microVM (libkrun + KVM, `devbox/workspace:1`: Pi + dockerd + 16 tools)
│   │   ├── Standalone git clone (zero shared `.git` with other projects or worktrees)
│   │   ├── Network default DENY: public:443, host:4000 (LiteLLM), host:2222 (git-broker),
│   │   │   DNS, and declared forge API host:443 (NEVER LAN, NEVER Paseo 6767; Paseo MCP token stripped)
│   │   └── Forge API token injected outside the guest via `msb --secret FORGE_TOKEN:passthrough=...`
│   └── Profile `pm` microVM (libkrun + KVM, lean 2 GiB, no dockerd)
│       ├── Isolated workspace + persistent `/pm-memory` mount (shared `AGENTS.md` / PM notes)
│       ├── Network default DENY: public:443, host:4000 (LiteLLM), host:6767 (Paseo `/mcp/agents`
│       │   with capability token), DNS (NEVER LAN, NEVER git-broker:2222, NEVER forge tokens)
│       └── Extra `devbox_import_project` tool (runs `devbox-import` on host without giving host/sudo access)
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
   - `code` microVMs never receive Paseo's MCP bearer token (`devbox-wrap` strips it fail-closed and
     `msb` blocks `host:6767`).
2. **The forge enforces merge control.** `main` is protected against direct push and merges stay human.
3. **Standalone clone + microVM per workspace.** Every project workspace gets its own kernel,
   its own `dockerd`, its own ports, and its own standalone `.git` directory. Both `pi` (and its
   `read`/`write`/`edit`/`bash` tools), interactive terminals, and setup/teardown commands run
   inside the microVM via Paseo's `Launch wrap`.
4. **Loopback-only workspace SSH endpoints & scoped UFW.** `127.0.0.1:2300-2399` are never opened on
   the LAN; Paseo `6767/tcp` is password-protected and restricted in UFW via `paseo_server_ufw_allow_from`
   (default `10.0.0.0/8`, never `Anywhere`).
5. **Fail-closed sandboxing & zero host-side `git` on guest trees.**
   - `paseo-msb` refuses (`throw`) any workspace, agent, terminal, or command that does not resolve
     to an isolated `code` or `pm` microVM.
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

Rebuilding from scratch:

```bash
cd iac && tofu destroy -auto-approve && tofu apply -auto-approve
cd ../ansible
ansible-playbook -i inventory/inventory.yml playbook.yml
ansible-playbook -i inventory/inventory.yml audit.yml
```

If using Ollama `:cloud` models, run the one-time interactive sign-in after a fresh rebuild:

```bash
ssh ubuntu@<vm> "sudo ollama signin"
```

---

## Operating Paseo + `paseo-msb`

1. **Open Paseo** in your browser (or Paseo Desktop / Mobile app) over WireGuard:
   - URL: `http://<vm-ip>:6767/`
   - Password: `cat output/paseo-password.txt` (generated once on the control node, `0600`, gitignored).
2. **Import any new project (operator or PM bot — zero action on your Mac; auto-registered in Paseo):**
   ```bash
   # Internal forge repository (uses a temporary single-repo key, deleted immediately after clone)
   ssh paseo@<vm> "devbox-import --forge forgejo --repo Owner/name"

   # Public HTTPS repository or community fork (no forge token/key ever injected)
   ssh paseo@<vm> "devbox-import --url https://github.com/owner/repo.git"
   ```
3. **Create a workspace in Paseo** (manually in the UI or via a PM agent calling MCP `create_workspace` + `create_agent`):
   - In the *New workspace* screen, choose the **Sandbox profile** selector added by `paseo-msb`
     (the sidebar shows an `MSB`, `PM`, or red `HOST` badge on each workspace):
     - **`Code (isolated)`** (default for `/home/paseo/projects/*`): standalone Git clone + Docker microVM, zero access to Paseo `6767` or Paseo MCP tokens.
     - **`PM (orchestrator)`** (default for `/home/paseo/pm`): lean isolated microVM with Paseo `/mcp/agents` control, persistent `/pm-memory` mount (`/home/devbox/pm-memory` on host for `AGENTS.md` / notes), and `devbox_import_project` — zero access to Git push keys, forge tokens, `PASEO_PASSWORD`, `paseo.db`, or other microVMs' SSH keys.
   - Every Pi agent, terminal, and setup/teardown command transparently runs inside its workspace's microVM via `/usr/local/bin/devbox-wrap`.
   - Archiving the workspace in Paseo (`workspace.archive.after`) destroys the microVM, revokes its relay key (if any), and deletes its workspace directory (`/pm-memory` persists across PM sessions).
4. **Run autonomous PM bots 24/7 (100% isolated in microVMs):**
   - Create a workspace under the `pm` project (`/home/paseo/pm`) — or select **PM (orchestrator)** on any project.
   - The PM bot runs inside its own `msb` microVM with Paseo's orchestration MCP tools (`create_workspace`, `create_agent`, schedules, heartbeats), `/pm-memory`, and `devbox_import_project`; every coding worker it spawns gets its own isolated `code` microVM.
5. **Inspect or clean up sandboxes manually if needed:**
   ```bash
   ssh paseo@<vm> "sudo -n -u devbox devbox-workspace ls"
   ssh paseo@<vm> "sudo -n -u devbox devbox-workspace doctor"
   ssh paseo@<vm> "sudo -n -u devbox devbox-workspace prune --apply"
   ```
