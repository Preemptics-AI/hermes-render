#!/bin/sh
# Render-tools cont-init step. Runs as root during s6-overlay's cont-init
# phase, after Hermes's own /etc/cont-init.d/01-hermes-setup (UID remap,
# chown, config seed) and 02-reconcile-profiles - this file is installed
# as /etc/cont-init.d/05-render-tools so it always runs after those.
#
# cont-init.d scripts must exit promptly; anything long-running here is
# backgrounded with `&`. Never fails the boot - every step below warns
# and continues on error rather than aborting cont-init.
#
# Replaces the old approach (a custom ENTRYPOINT wrapping tini + this
# logic + `exec docker/entrypoint.sh`). That pattern is for the pre-s6
# image generation only; on s6-overlay it bypasses /init entirely, which
# silently breaks the image's own supervised main-hermes/dashboard
# services (see commit history / setup-and-testing.md for what that
# looked like in practice: gosu missing, chown failing, tailscaled never
# starting, s6 stopping its own services mid-boot).
#
# This specific image's cont-init.d runner (the "legacy-cont-init" s6-rc
# service) execs each script with a near-empty shell environment - only
# PATH/PWD/RC_NAME, confirmed by dumping `env` here in a prior deploy.
# None of Render's container env vars (TAILSCALE_AUTHKEY included) reach
# this script through normal shell inheritance. s6-overlay still records
# every container env var as one file per variable under
# /run/s6/container_environment/ (the same source `with-contenv` reads
# from) - read directly from there instead of relying on inheritance.

set -eu

CONTENV_DIR="/run/s6/container_environment"
contenv() {
  # Prints the named container env var, or nothing if absent.
  [ -f "${CONTENV_DIR}/$1" ] && cat "${CONTENV_DIR}/$1" || true
}

HERMES_HOME="$(contenv HERMES_HOME)"
DATA_DIR="${HERMES_HOME:-/opt/data}"
PATCHER="/opt/render-tools/patch-config.py"
HEALTH_GATE="/opt/render-tools/health-gate.py"
TAILSCALE_AUTHKEY="$(contenv TAILSCALE_AUTHKEY)"
TAILSCALE_HOSTNAME="$(contenv TAILSCALE_HOSTNAME)"
HERMES_DASHBOARD_PORT="$(contenv HERMES_DASHBOARD_PORT)"
API_SERVER_PORT="$(contenv API_SERVER_PORT)"

mkdir -p "${DATA_DIR}"

# Patch config.yaml (idempotent - only INSERTs the Render MCP server and
# skills.external_dirs, never overwrites user edits). Runs as root here;
# chown the result back to hermes so the dashboard/gateway (which run as
# hermes) can still write to it afterward. No gosu needed - we're already
# root during cont-init, unlike the old tini-based entrypoint.
if [ -x "${PATCHER}" ]; then
  if ! python3 "${PATCHER}" "${DATA_DIR}/config.yaml"; then
    echo "[render-tools] warning: config patch failed; continuing with unmodified config" >&2
  fi
  chown hermes:hermes "${DATA_DIR}/config.yaml" 2>/dev/null || true
else
  echo "[render-tools] warning: ${PATCHER} not found or not executable; skipping" >&2
fi

# Public health gate: always on, regardless of Tailscale. The only process
# bound to a public interface (0.0.0.0:10000, Render's detected port).
# Answers GET /api/status by relaying to the real dashboard on loopback;
# 403 on everything else. See render.yaml / Dockerfile comments.
if [ -x "${HEALTH_GATE}" ]; then
  ( python3 "${HEALTH_GATE}" > "${DATA_DIR}/health-gate.log" 2>&1 & ) || \
    echo "[render-tools] warning: health gate failed to start" >&2
else
  echo "[render-tools] warning: ${HEALTH_GATE} not found or not executable; public port is NOT gated" >&2
fi

# Join the team tailnet, if TAILSCALE_AUTHKEY is set. State persists on
# the mounted disk so the same node identity survives restarts. Render
# gives this container no TUN device, so tailscaled runs in
# userspace-networking mode; `tailscale serve` proxies the tailnet
# address to the real dashboard/API port (loopback-only) instead of
# relying on a real network interface.
if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  echo "[render-tools] TAILSCALE_AUTHKEY is set (length=${#TAILSCALE_AUTHKEY}); joining tailnet"
else
  echo "[render-tools] TAILSCALE_AUTHKEY is unset or empty; skipping Tailscale entirely"
fi

if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  TS_STATE_DIR="${DATA_DIR}/tailscale"
  mkdir -p "${TS_STATE_DIR}"
  ( /usr/sbin/tailscaled \
      --state="${TS_STATE_DIR}/tailscaled.state" \
      --tun=userspace-networking \
      --socks5-server=localhost:1055 \
      > "${TS_STATE_DIR}/tailscaled.log" 2>&1 & )
  sleep 3
  echo "[render-tools] running: tailscale up --hostname=${TAILSCALE_HOSTNAME:-hermes-render}"
  if tailscale up \
      --authkey="${TAILSCALE_AUTHKEY}" \
      --hostname="${TAILSCALE_HOSTNAME:-hermes-render}" \
      --accept-routes; then
    echo "[render-tools] tailscale up succeeded"
    if ! tailscale serve --bg --http=80 "${HERMES_DASHBOARD_PORT:-10001}"; then
      echo "[render-tools] warning: tailscale serve (dashboard) failed; continuing" >&2
    fi
    # Second mapping: the API server (/v1/chat/completions) listens loopback-only on its
    # own port, separate from the dashboard, so it needs its own tailnet-facing port too.
    # Still tailnet-only - same access boundary as the dashboard mapping above, no public
    # exposure. Lets a Promptfoo provider reach it from any team member's machine.
    if ! tailscale serve --bg --http="${API_SERVER_PORT:-8642}" "${API_SERVER_PORT:-8642}"; then
      echo "[render-tools] warning: tailscale serve (api_server) failed; continuing" >&2
    fi
  else
    echo "[render-tools] warning: tailscale up failed (exit $?); continuing without tailnet access" >&2
  fi
fi

exit 0
