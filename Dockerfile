# syntax=docker/dockerfile:1.7
#
# Hermes Agent on Render, pre-baked with Render tooling.
#
# Extends the upstream NousResearch/hermes-agent image with:
#   - A bundle of Render-focused skills mounted via skills.external_dirs
#   - A cont-init.d step (05-render-tools) that registers the Render MCP
#     server in config.yaml, starts the public health gate, and joins
#     the team Tailscale tailnet when TAILSCALE_AUTHKEY is set - see
#     scripts/cont-init-render-tools.sh for why this is a cont-init.d
#     script and not a custom ENTRYPOINT (short version: this image uses
#     s6-overlay; overriding ENTRYPOINT bypasses its supervision tree
#     entirely and silently breaks the dashboard/gateway services)
#   - A health-gate shim on the public port: the real dashboard/API bind
#     127.0.0.1 only, so the public onrender.com URL only ever gets a
#     plain health check, never the app itself
#
# We deliberately do NOT install the `render` CLI. This image is configured
# around the Render MCP server; installing extra CLIs should be a conscious
# operator choice, not something the agent does as an automatic fallback.
#
# Pin the upstream tag here. Bump and redeploy to upgrade Hermes.
# v2026.5.7 (the original template default) pre-dates the June 2026
# dashboard auth-gate hardening (see upstream SECURITY.md: an
# unauthenticated public dashboard was the entry point for a real
# SSH-backdoor campaign that month) and does not support
# HERMES_DASHBOARD_PUBLIC_URL / basic auth. v2026.9.24 includes that
# hardening and switched the base image to s6-overlay - see the
# cont-init.d note above, this is NOT a drop-in replacement for v2026.5.x.
ARG HERMES_IMAGE=docker.io/nousresearch/hermes-agent:v2026.9.24
FROM ${HERMES_IMAGE}

# Workarounds for upstream issues that prevent the dashboard's Chat tab
# from connecting on hosted deploys. Baked into the image so the runtime
# command stays simple. See render.yaml comments + the README for context.
#   - chown: dashboard runs as `hermes` but ui-tui/ + node_modules/ ship root-owned
#   - touch ink-bundle.js: short-circuits _hermes_ink_bundle_stale()
#   - touch entry.js: bumps mtime above source .ts files so _tui_build_needed() returns False
USER root
RUN chown -R hermes:hermes /opt/hermes/ui-tui /opt/hermes/node_modules \
 && mkdir -p /opt/hermes/ui-tui/packages/hermes-ink/dist /opt/hermes/ui-tui/dist \
 && touch /opt/hermes/ui-tui/packages/hermes-ink/dist/ink-bundle.js \
          /opt/hermes/ui-tui/dist/entry.js \
 && chown -R hermes:hermes /opt/hermes/ui-tui

# Tailscale client. Started by the cont-init.d step at boot, no-op unless
# TAILSCALE_AUTHKEY is set at runtime. Official install script picks the
# right package for the base distro.
RUN curl -fsSL https://tailscale.com/install.sh | sh

# Pull the official Render skill bundle from github.com/render-oss/skills
# at a pinned commit. Mounted via skills.external_dirs at boot, so the
# upstream Hermes skills-sync flow never touches these files. To upgrade,
# bump RENDER_SKILLS_REF (a commit SHA, tag, or branch) and rebuild.
ARG RENDER_SKILLS_REPO=render-oss/skills
ARG RENDER_SKILLS_REF=1b8496570748203351f628b2ae738805ac2c23d5
RUN set -eu; \
    tmp="$(mktemp -d)"; \
    url="https://codeload.github.com/${RENDER_SKILLS_REPO}/tar.gz/${RENDER_SKILLS_REF}"; \
    curl -fsSL --retry 3 -o "${tmp}/skills.tar.gz" "${url}"; \
    tar -xzf "${tmp}/skills.tar.gz" -C "${tmp}"; \
    extracted="$(find "${tmp}" -maxdepth 2 -type d -name 'skills' | head -n 1)"; \
    test -n "${extracted}" || { echo "could not find skills/ in tarball" >&2; exit 1; }; \
    install -d -o hermes -g hermes -m 0755 /opt/render-tools/skills-upstream; \
    cp -a "${extracted}/." /opt/render-tools/skills-upstream/; \
    chown -R hermes:hermes /opt/render-tools/skills-upstream; \
    rm -rf "${tmp}"; \
    echo "${RENDER_SKILLS_REPO}@${RENDER_SKILLS_REF}" > /opt/render-tools/skills-upstream/.source

# Local overlay: a Hermes-specific `render-on-hermes` skill that tells
# the agent the MCP server is pre-wired (so skip "install MCP" from
# upstream skills) and that the CLI is deliberately absent (so don't
# try to invoke it). Listed FIRST in skills.external_dirs so same-named
# overlays would shadow upstream entries.
COPY --chown=hermes:hermes skills/ /opt/render-tools/skills-local/

# Our boot-time logic: config patch, health gate, Tailscale join. Wired
# in as a cont-init.d step (NOT a custom ENTRYPOINT - see the note at
# the top of this file and scripts/cont-init-render-tools.sh). Numbered
# 05- so it runs after Hermes's own 01-hermes-setup and
# 02-reconcile-profiles cont-init.d scripts.
COPY --chown=root:root scripts/patch-config.py /opt/render-tools/patch-config.py
COPY --chown=root:root scripts/health-gate.py /opt/render-tools/health-gate.py
COPY --chown=root:root --chmod=0755 scripts/cont-init-render-tools.sh /etc/cont-init.d/05-render-tools
RUN chmod 0755 /opt/render-tools/patch-config.py /opt/render-tools/health-gate.py

# Pre-create the dir the patcher writes to so chown works cleanly on
# first boot. The mounted disk replaces this empty dir at runtime;
# baking it just keeps the image self-contained for any non-disk use.
RUN install -d -o hermes -g hermes -m 0755 /opt/data

# ENTRYPOINT stays the base image's own
# `["/opt/hermes/docker/entrypoint-dispatch.sh"]` (exec's s6-overlay's
# /init, full supervision tree, our cont-init.d step included). We only
# set CMD: the base image's own default is `CMD []`, which main-wrapper.sh
# resolves to the interactive agent REPL - fine on a real terminal, but on
# Render (no TTY) it prints its banner and exits immediately ("Input is
# not a terminal", "Goodbye!"). `gateway run` is the headless, persistent
# form - the same one the pre-s6-overlay image used.
CMD ["gateway", "run"]
