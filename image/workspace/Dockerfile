# The sandbox image: everything a task needs to work, and nothing it does not.
#
# One file, four layers. The steps are ordered so that what changes rarely is early: the base
# system, then the harness, then the verification toolchain, then the configuration. A version bump
# rebuilds its layer and the ones below it, and nothing above — that is the whole reason buildah
# was chosen over a from-scratch rootfs.
#
# Built on the Devbox by `tools/image-build.sh` (buildah, `--network host`), exported as an OCI
# archive, then loaded into `msb` and pinned by digest. A laptop with Docker builds the same file.
#
# Why an image at all, rather than agents installing what they need: the verification a task goes
# through runs *inside* this image. Two verdicts are only comparable if both tasks saw the same
# tools, so the toolchain is pinned here — and recorded in the workspace's meta.json (digest
# included) when the sandbox is created.

ARG BASE=debian:bookworm-slim
FROM ${BASE}

ENV DEBIAN_FRONTEND=noninteractive

# --- 1. the base system ------------------------------------------------------------------------
# docker.io comes from Debian: no third-party repository, no pinning dance, and the daemon's
# storage is a private disk that msb creates per workspace (`--mount-owned`), not a host path.
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends \
      bash ca-certificates coreutils curl file git git-lfs gnupg jq less \
      openssh-client procps python3 python3-venv python3-pip \
      ripgrep unzip vim-tiny xz-utils build-essential make \
      docker.io containerd iptables \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/* \
 && git lfs install --system --skip-repo \
 && mkdir -p /root/.ssh /workspace \
 && chmod 700 /root/.ssh

# --- 2. the harness ----------------------------------------------------------------------------
# Node is a release tarball (Debian's is too old for Pi), Pi and ast-grep come from npm, where the
# registry carries the integrity hash. ast-grep publishes no checksum file of its own, which is why
# it is installed this way rather than as a release asset.
ARG NODE_VERSION=22.23.5
ARG PI_VERSION=latest
ARG ASTGREP_VERSION=0.51.2
RUN node_archive="node-v${NODE_VERSION}-linux-x64.tar.xz" \
 && mkdir -p /tmp/node \
 && cd /tmp/node \
 && curl -fsSL -o SHASUMS256.txt "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" \
 && grep " ${node_archive}\$" SHASUMS256.txt > node.sum \
 && curl -fsSL -o "$node_archive" "https://nodejs.org/dist/v${NODE_VERSION}/${node_archive}" \
 && sha256sum -c --quiet node.sum \
 && tar -xJf "$node_archive" -C /usr/local --strip-components=1 --exclude CHANGELOG.md --exclude LICENSE \
 && cd / && rm -rf /tmp/node \
 && npm config set fund false --global \
 && npm config set update-notifier false --global \
 && npm install --global --no-audit --no-fund "@earendil-works/pi-coding-agent@${PI_VERSION}" \
 && npm install --global --no-audit --no-fund "@ast-grep/cli@${ASTGREP_VERSION}" \
 && npm cache clean --force

# --- 3. the verification toolchain -------------------------------------------------------------
# Every release asset is checked against the sum its publisher ships. A tool that ships none does
# not enter the image (ast-grep is the exception above, verified by npm).
ARG TOFU_VERSION=1.13.9
ARG TOFU_SHA=b34b327cc1ef07178207b6f2cd1f5276537d3e5b7be316500f6dac50d4c0a857
ARG TFLINT_VERSION=0.66.0
ARG TFLINT_SHA=22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e
ARG TRIVY_VERSION=0.76.2
ARG TRIVY_SHA=bc0fc726e017b8927a62b2d3531d7a84ee01769daf5c99ed866dced54089fdbf
ARG GITLEAKS_VERSION=8.30.1
ARG GITLEAKS_SHA=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
ARG SOPS_VERSION=3.13.3
ARG SOPS_SHA=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
ARG ANSIBLE_LINT_VERSION=25.9.2
RUN set -eu; cd /tmp; \
    fetch() { curl -fsSL --retry 3 -o "$3" "$1"; echo "$2  $3" | sha256sum -c --quiet -; }; \
    fetch "https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}/tofu_${TOFU_VERSION}_linux_amd64.tar.gz" "$TOFU_SHA" tofu.tar.gz; \
      tar -xzf tofu.tar.gz -C /usr/local/bin tofu; \
    fetch "https://github.com/terraform-linters/tflint/releases/download/v${TFLINT_VERSION}/tflint_linux_amd64.zip" "$TFLINT_SHA" tflint.zip; \
      unzip -q -o tflint.zip -d /usr/local/bin tflint; \
    fetch "https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}/trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz" "$TRIVY_SHA" trivy.tar.gz; \
      tar -xzf trivy.tar.gz -C /usr/local/bin trivy; \
    fetch "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz" "$GITLEAKS_SHA" gitleaks.tar.gz; \
      tar -xzf gitleaks.tar.gz -C /usr/local/bin gitleaks; \
    fetch "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.amd64" "$SOPS_SHA" /usr/local/bin/sops; \
    chmod 0755 /usr/local/bin/tofu /usr/local/bin/tflint /usr/local/bin/trivy /usr/local/bin/gitleaks /usr/local/bin/sops; \
    rm -f tofu.tar.gz tflint.zip trivy.tar.gz gitleaks.tar.gz; \
    python3 -m venv /opt/ansible-lint \
 && /opt/ansible-lint/bin/pip install --quiet --no-cache-dir "ansible-lint==${ANSIBLE_LINT_VERSION}" \
 && ln -sf /opt/ansible-lint/bin/ansible-lint /usr/local/bin/ansible-lint \
 && ln -sf /opt/ansible-lint/bin/ansible-playbook /usr/local/bin/ansible-playbook

# Pi packages, installed here rather than at each sandbox start: a task should not wait on npm, and
# the image should not depend on the registry being reachable when an agent boots. The list is the
# `packages` array of settings.json — one source, the file that is copied right after.
#
# NOT `@juicesharp/rpiv-ask-user-question` here: it asks a question and waits for an answer. Nobody
# answers a sandboxed agent — the bot that started it never will — so in the default profile it would
# block work rather than help it. It lives in the `interactive` profile, which the helper overlays
# when an operator asks for it (`create --profile interactive`).
COPY settings.json /tmp/settings.json
RUN set -eu; jq -r '.packages[]' /tmp/settings.json | while read -r pkg; do pi install "$pkg"; done

# --- 4. configuration, then the effect check ---------------------------------------------------
# Pi talks to the host's gateway, never to a provider: the alias table decides the model, and its
# key is a placeholder the gateway ignores. `host.microsandbox.internal` is the guest's name for the
# host, and the sandbox's network policy allows exactly that port.
COPY models.json /root/.pi/agent/models.json
COPY devbox-warmup.sh /usr/local/bin/devbox-warmup
COPY verify-tools.sh /usr/local/bin/verify-tools
# The settings are a file, not a jq filter spread over lines: a single `"` broken across a line
# continuation ends the instruction, and the build fails on an unterminated quote (measured). The
# same file is what the helper merges a profile into, so there is one description of the defaults.
RUN chmod 0600 /root/.pi/agent/models.json \
 && chmod 0755 /usr/local/bin/devbox-warmup /usr/local/bin/verify-tools \
 && install -m 0600 /tmp/settings.json /root/.pi/agent/settings.json \
 && rm -f /tmp/settings.json \
 && verify-tools

# Where Orca opens the workspace. The clone is mounted at the same absolute path it has on the host.
WORKDIR /workspace
CMD ["/bin/bash"]
