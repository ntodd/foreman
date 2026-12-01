# The agent release, and a stand-in for a remote Linux box for end-to-end
# tests: systemd, Docker Engine (docker-in-docker) and git.
#
#   docker build -f docker/box.Dockerfile --target agent-tarball -o tmp/agent .
#   docker build -f docker/box.Dockerfile --target box -t foreman-box .
#
# The agent release bundles ERTS, which links the build image's glibc and
# OpenSSL, so it only runs on systems at least that new. Build it on the
# oldest base boxes should support: jammy runs on Ubuntu 22.04+ and
# Debian 12+; trixie (OpenSSL 3.5) wouldn't start on Ubuntu 24.04.
ARG ELIXIR_IMAGE=hexpm/elixir:1.20.4-erlang-29.1.1-ubuntu-jammy-20260810
ARG RUNTIME_IMAGE=debian:trixie-20261005-slim
ARG GO_IMAGE=golang:1.26.11-bookworm

# The helper the Foreman feature installs for gh --attach
# (cli/cmd/foreman-gh-attach): a static binary for the architecture being
# built, so it runs in a devcontainer whatever its libc.
FROM ${GO_IMAGE} AS gh-attach
WORKDIR /src/cli
COPY cli/go.mod cli/go.sum ./
RUN go mod download
COPY cli/api api
COPY cli/internal/ghattach internal/ghattach
COPY cli/cmd/foreman-gh-attach cmd/foreman-gh-attach
RUN CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o /foreman-gh-attach ./cmd/foreman-gh-attach

# What carries an environment's VM between boxes (cli/cmd/foreman-move):
# a static binary the agent runs, in the release's priv/tools/vm.
FROM ${GO_IMAGE} AS foreman-move
WORKDIR /src/cli
COPY cli/go.mod cli/go.sum ./
RUN go mod download
COPY cli/internal/move internal/move
COPY cli/cmd/foreman-move cmd/foreman-move
RUN CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o /foreman-move ./cmd/foreman-move

FROM ${ELIXIR_IMAGE} AS agent
ARG FOREMAN_AGENT_VERSION=0.1.0
ARG FOREMAN_RELEASE_PUBLIC_KEY=
# The guest system image environment VMs boot (guest/build.sh): where the
# agent downloads it from, and the SHA-256 it checks it against.
ARG FOREMAN_GUEST_URL=
ARG FOREMAN_GUEST_SHA256=
ENV MIX_ENV=prod FOREMAN_AGENT_VERSION=${FOREMAN_AGENT_VERSION} FOREMAN_RELEASE_PUBLIC_KEY=${FOREMAN_RELEASE_PUBLIC_KEY} \
  FOREMAN_GUEST_URL=${FOREMAN_GUEST_URL} FOREMAN_GUEST_SHA256=${FOREMAN_GUEST_SHA256}
RUN apt-get update -y && apt-get install -y --no-install-recommends build-essential git ca-certificates curl \
  && rm -rf /var/lib/apt/lists/*
RUN mix local.hex --force && mix local.rebar --force
# What the release carries besides its own code (see rel/tools/bundle.sh).
COPY apps/foreman_agent/rel/tools /tools-src
RUN /tools-src/bundle.sh /tools
COPY --from=foreman-move /foreman-move /tools/vm/foreman-move
ENV FOREMAN_AGENT_TOOLS=/tools
WORKDIR /src
COPY apps/foreman_protocol apps/foreman_protocol
COPY features features
# In the feature, where its install script looks, so it ships in the
# release with the wrapper that runs it.
COPY --from=gh-attach /foreman-gh-attach features/src/foreman/bin/foreman-gh-attach
COPY apps/foreman_agent/mix.exs apps/foreman_agent/mix.lock apps/foreman_agent/
WORKDIR /src/apps/foreman_agent
RUN mix deps.get --only prod
COPY apps/foreman_agent/config config
RUN mix deps.compile
COPY apps/foreman_agent/c_src c_src
COPY apps/foreman_agent/lib lib
COPY apps/foreman_agent/priv priv
COPY apps/foreman_agent/rel rel
RUN mix release && cp _build/prod/foreman_agent-${FOREMAN_AGENT_VERSION}.tar.gz /foreman_agent.tar.gz

FROM scratch AS agent-tarball
COPY --from=agent /foreman_agent.tar.gz /

FROM ${RUNTIME_IMAGE} AS box
# What the install script expects of a box: systemd, Docker Engine with
# Compose, nftables (for the box firewall) and git, and conntrack, which
# frees an address a VM leaves at once. No Node: the agent
# brings devcontainers up itself. Nothing of Foreman's:
# e2e/linux/run.sh installs the agent with the control plane's install
# script, as on a real box.
RUN apt-get update -y \
  && apt-get install -y --no-install-recommends systemd systemd-sysv dbus ca-certificates curl gnupg git procps iptables nftables \
    iproute2 e2fsprogs util-linux conntrack \
  && install -m 0755 -d /etc/apt/keyrings \
  && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
  && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian trixie stable" > /etc/apt/sources.list.d/docker.list \
  && apt-get update -y \
  && apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin \
  && rm -rf /var/lib/apt/lists/* \
  && echo LANG=C.UTF-8 > /etc/locale.conf
# Nothing to log in on and no hardware; and, since the container is
# privileged on a host other jobs share, nothing that writes the host's
# kernel settings (sysctls, binfmt handlers, modules).
RUN systemctl mask getty.target console-getty.service systemd-udevd.service systemd-udevd-control.socket systemd-udevd-kernel.socket systemd-firstboot.service \
      systemd-sysctl.service systemd-binfmt.service proc-sys-fs-binfmt_misc.automount proc-sys-fs-binfmt_misc.mount systemd-modules-load.service
ENV container=docker
STOPSIGNAL SIGRTMIN+3
VOLUME /var/lib/docker /var/lib/containerd
CMD ["/sbin/init"]
