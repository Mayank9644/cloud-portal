#!/data/data/com.termux/files/usr/bin/bash
# Shared Quick-Tunnel runner parameterized by service name and local port.
# Usage: run_tunnel.sh <svc_name> <local_port> [log_file]
# Preserves distinguishing `--url http://127.0.0.1:<port>` on the cloudflared
# cmdline so tunnel_watchdog.sh can target individual tunnels on failure.
set -u
export PATH=/data/data/com.termux/files/usr/bin:${PATH:-}

SVC="${1:?service name required}"
PORT="${2:?local port required}"
LOG_DIR="${LOG_DIR:-/data/data/com.termux/files/home/apps/logs}"
LOG_FILE="${3:-$LOG_DIR/tunnel-$SVC.log}"
mkdir -p "$(dirname "$LOG_FILE")"

copytruncate_log() {
    local f="$1" sz
    if [ -f "$f" ]; then
        sz=$(stat -c %s "$f" 2>/dev/null || stat -f %z "$f" 2>/dev/null || echo 0)
        if [ "$sz" -gt 5242880 ]; then
            tail -c 2097152 "$f" > "$f.1" 2>/dev/null || cp -f "$f" "$f.1" 2>/dev/null || true
            : > "$f"
        fi
    fi
}

BACKOFF=3
while true; do
    copytruncate_log "$LOG_FILE"
    copytruncate_log "$LOG_FILE.cf"
    echo "[$(date)] Starting tunnel-$SVC (127.0.0.1:$PORT)..." >> "$LOG_FILE"
    START_TS=$(date +%s)
    cloudflared tunnel --no-autoupdate --protocol http2 --grace-period 5s --logfile "$LOG_FILE.cf" --url "http://127.0.0.1:$PORT" >> "$LOG_FILE" 2>&1
    END_TS=$(date +%s)
    ELAPSED=$((END_TS - START_TS))
    if [ "$ELAPSED" -gt 120 ]; then BACKOFF=3; fi
    if tail -n 50 "$LOG_FILE" 2>/dev/null | grep -q "status 429"; then
        DELAY=$BACKOFF
        if [ "$DELAY" -lt 30 ]; then DELAY=30; fi
        echo "[$(date)] [tunnel-$SVC] Rate limited (429). Sleeping ${DELAY}s..." >> "$LOG_FILE"
    else
        DELAY=$BACKOFF
        echo "[$(date)] [tunnel-$SVC] Exited after ${ELAPSED}s. Sleeping ${DELAY}s..." >> "$LOG_FILE"
    fi
    sleep "$DELAY"
    BACKOFF=$((BACKOFF * 2))
    if [ "$BACKOFF" -gt 60 ]; then BACKOFF=60; fi
done
