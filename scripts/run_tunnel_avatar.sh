#!/data/data/com.termux/files/usr/bin/bash
# Quick-tunnel runner for avatar (:8080). Delegates to shared run_tunnel.sh.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "/data/data/com.termux/files/home/apps")"
exec bash "$SCRIPT_DIR/run_tunnel.sh" avatar 8080 "${TUNNEL_AVATAR_LOG:-/data/data/com.termux/files/home/apps/logs/tunnel-avatar.log}"
