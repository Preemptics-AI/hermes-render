#!/bin/sh
# Entrypoint wrapper for the render-tools image.
#
# Runs as root (PID-1 child of tini). On every boot it:
#   1. Ensures /opt/data exists and is owned by hermes:hermes.
#   2. Runs the config patcher as the hermes user. The patcher is
#      idempotent: it only INSERTs the Render MCP server and the
#      skills.external_dirs entry; it never overwrites user edits.
#   3. Starts the public health gate on the externally-reachable port
#      (see render.yaml for the port split). This is the only thing an
#      internet user, without the tailnet, can ever reach.
#   4. Joins the team Tailscale tailnet, if TAILSCALE_AUTHKEY is set, so
#      the real dashboard/API (loopback-only) is reachable over the
#      tailnet via `tailscale serve`. No-op if unset.
#   5. Exec's the upstream entrypoint chain with the original args
#      (default CMD is `gateway run`).
#
# The upstream entrypoint also chowns /opt/data and drops to the hermes
# user via gosu for the gateway process. Our chown here is redundant in
# the happy path but harmless, and it lets the patcher run on a fresh
# disk that hasn't been chowned yet.

set -eu

DATA_DIR="${HERMES_HOME:-/opt/data}"
PATCHER="/opt/render-tools/patch-config.py"
HEALTH_GATE="/opt/render-tools/health-gate.py"

# Make sure the data dir exists and the hermes user can write to it
# before we run the patcher. Idempotent — if /opt/data is already a
# mounted, chowned disk this is a no-op.
mkdir -p "${DATA_DIR}"
if ! chown -R hermes:hermes "${DATA_DIR}" 2>/dev/null; then
  echo "[render-tools] warning: could not chown ${DATA_DIR}; continuing" >&2
fi

# Patch config.yaml. We never fail the boot on a patch error — the agent
# can still run without the Render MCP server registered, and the user
# can always add it manually from the dashboard.
if [ -x "${PATCHER}" ]; then
  if ! gosu hermes "${PATCHER}" "${DATA_DIR}/config.yaml"; then
    echo "[render-tools] warning: config patch failed; continuing with unmodified config" >&2
  fi
else
  echo "[render-tools] warning: ${PATCHER} not found or not executable; skipping" >&2
fi

# Public health gate: always on, regardless of Tailscale. It is the only
# process bound to a public interface (0.0.0.0). It answers Render's own
# health check (GET /api/status) by relaying it to the real dashboard on
# loopback, and returns 403 for every other path, so an internet user
# without tailnet access gets nothing usable from the public URL.
if [ -x "${HEALTH_GATE}" ]; then
  ( python3 "${HEALTH_GATE}" > "${DATA_DIR}/health-gate.log" 2>&1 & ) || \
    echo "[render-tools] warning: health gate failed to start" >&2
else
  echo "[render-tools] warning: ${HEALTH_GATE} not found or not executable; public port is NOT gated" >&2
fi

# Join the team tailnet. State persists on the mounted disk so the same
# node identity survives restarts. Render gives this container no TUN
# device, so tailscaled runs in userspace-networking mode and `tailscale
# serve` proxies the tailnet address to the real dashboard/API port
# (loopback-only, see HERMES_DASHBOARD_PORT in render.yaml) rather than
# relying on a real network interface. Never fails the boot — the agent
# is still reachable over the tailnet being down just means no tailnet
# path, not a broken container.
if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  TS_STATE_DIR="${DATA_DIR}/tailscale"
  mkdir -p "${TS_STATE_DIR}"
  ( /usr/sbin/tailscaled \
      --state="${TS_STATE_DIR}/tailscaled.state" \
      --tun=userspace-networking \
      --socks5-server=localhost:1055 \
      > "${TS_STATE_DIR}/tailscaled.log" 2>&1 & )
  sleep 2
  if tailscale up \
      --authkey="${TAILSCALE_AUTHKEY}" \
      --hostname="${TAILSCALE_HOSTNAME:-hermes-render}" \
      --accept-routes; then
    if ! tailscale serve --bg --http=80 "${HERMES_DASHBOARD_PORT:-10001}"; then
      echo "[render-tools] warning: tailscale serve failed; continuing" >&2
    fi
  else
    echo "[render-tools] warning: tailscale up failed; continuing without tailnet access" >&2
  fi
fi

# Hand off to the upstream entrypoint. The upstream script handles
# privilege drop, dashboard backgrounding, and the actual gateway exec.
exec /opt/hermes/docker/entrypoint.sh "$@"
