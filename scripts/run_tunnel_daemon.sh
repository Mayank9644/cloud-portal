#!/data/data/com.termux/files/usr/bin/bash
# Quick-tunnel runner for host daemon (:8088). Delegates to shared run_tunnel.sh.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "/data/data/com.termux/files/home/apps")"
exec bash "$SCRIPT_DIR/run_tunnel.sh" daemon 8088 "${TUNNEL_DAEMON_LOG:-/data/data/com.termux/files/home/apps/logs/tunnel-daemon.log}"
