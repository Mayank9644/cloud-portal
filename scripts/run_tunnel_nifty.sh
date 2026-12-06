#!/data/data/com.termux/files/usr/bin/bash
# Quick-tunnel runner for nifty (:5001). Delegates to shared run_tunnel.sh.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "/data/data/com.termux/files/home/apps")"
exec bash "$SCRIPT_DIR/run_tunnel.sh" nifty 5001 "${TUNNEL_NIFTY_LOG:-/data/data/com.termux/files/home/apps/logs/tunnel-nifty.log}"
