#!/data/data/com.termux/files/usr/bin/bash
# Cloud Host supervisor (tmux). Hardened per audit + Dec 6 upgrades:
# - loads scripts/local.env (or apps/local.env) safely before spawning tmux;
# - verifies required binaries and FAILS LOUDLY instead of faking success;
# - uses ./.venv_linux/bin/python3 -m gunicorn with --max-requests to prevent
#   yfinance SQLite FD exhaustion & swap bloat;
# - uses capped exponential backoff on app windows;
# - supervises all 8 windows cleanly (avatar-ops, nifty-analyzer, host-daemon,
#   github-sync, tunnel-avatar, tunnel-nifty, tunnel-daemon, watchdog).
set -u
export PATH=/data/data/com.termux/files/usr/bin:${PATH:-}
export TMPDIR=/data/data/com.termux/files/usr/tmp
export TZ="${TZ:-Asia/Kolkata}"
if [ -z "${HOME:-}" ] || [ "$HOME" = "/data/user/0/com.termux" ] || [ "$HOME" = "/data/data/com.termux" ]; then
    export HOME="/data/data/com.termux/files/home"
fi
HOME_DIR="$HOME"
APPS="$HOME_DIR/apps"
LOGS="$APPS/logs"
mkdir -p "$LOGS"

for envf in "$APPS/local.env" "$APPS/cloud-portal/scripts/local.env"; do
    if [ -f "$envf" ]; then
        set -a
        # shellcheck disable=SC1090
        . "$envf"
        set +a
    fi
done
TUNNEL_MODE="${TUNNEL_MODE:-quick}"

missing=0
for bin in tmux python3 cloudflared proot-distro curl git; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "ERROR: required binary not found: $bin" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    echo "ERROR: refusing to start with missing dependencies (see docs/ANDROID-HOST.md)." >&2
    exit 1
fi

if command -v termux-wake-lock >/dev/null 2>&1; then termux-wake-lock || true; fi
if [ "${START_SSHD:-0}" = "1" ]; then
    pgrep sshd >/dev/null 2>&1 || sshd || echo "WARN: sshd failed to start" >&2
fi

echo "[$(date)] Initializing 24/7 Cloud Host Supervisor on Samsung Galaxy Z Fold3 (mode=$TUNNEL_MODE)..."

PREFIX_DIR="${PREFIX:-/data/data/com.termux/files/usr}"
export SVDIR="${SVDIR:-$PREFIX_DIR/var/service}"
_runit_active=0
if command -v sv >/dev/null 2>&1 && [ -d "$SVDIR/cloudhost-daemon" ]; then
    if sv status "$SVDIR/cloudhost-daemon" >/dev/null 2>&1 \
        || { [ -s "$PREFIX_DIR/var/run/service-daemon.pid" ] && kill -0 "$(cat "$PREFIX_DIR/var/run/service-daemon.pid" 2>/dev/null)" 2>/dev/null; } \
        || pgrep -f '/bin/runsvdir ' >/dev/null 2>&1; then
        _runit_active=1
    fi
fi
if [ "$_runit_active" -eq 1 ]; then
    tmux kill-session -t cloudhost 2>/dev/null || true
    for svc in cloudhost-daemon avatar-ops nifty-analyzer cloudhost-sync cloudhost-watchdog; do
        [ -d "$SVDIR/$svc" ] && sv restart "$svc" >/dev/null 2>&1 || true
    done
    if [ "$TUNNEL_MODE" = "named" ]; then
        [ -d "$SVDIR/tunnel-named" ] && sv restart tunnel-named >/dev/null 2>&1 || true
    else
        for svc in tunnel-avatar tunnel-nifty tunnel-daemon; do
            [ -d "$SVDIR/$svc" ] && sv restart "$svc" >/dev/null 2>&1 || true
        done
    fi
    echo "[$(date)] runit (termux-services) restarted cleanly for all enabled cloudhost units."
    exit 0
fi

# Terminate the previous session and ONLY our own stale processes.
tmux kill-session -t cloudhost 2>/dev/null || true
pkill -9 -f "apps/nifty-analyzer.*gunicorn|gunicorn app:app" 2>/dev/null || true
pkill -9 -f "apps/avatar-ops.*server\.py" 2>/dev/null || true
pkill -9 -f "cloud-portal/host_daemon.py" 2>/dev/null || true
pkill -9 -f "apps/tunnel_watchdog.sh|cloud-portal/scripts/tunnel_watchdog.sh" 2>/dev/null || true
pkill -9 -f "apps/github_auto_deploy.sh|cloud-portal/scripts/github_auto_deploy.sh" 2>/dev/null || true
pkill -9 -f "cloudflared tunnel.*127\.0\.0\.1:(5001|8080|8088)" 2>/dev/null || true
for _w in 1 2 3 4 5; do
    pgrep -f "^\./\.venv_linux/bin/(python3|.*gunicorn)|host_daemon\.py$|^cloudflared tunnel" >/dev/null 2>&1 || break
    sleep 0.2
done

# Backoff wrapper injected into app windows: 2s -> 4 -> ... -> 30s cap.
BACKOFF_SNIPPET='b=2; while true; do %CMD% >> %LOG% 2>&1; echo "[$(date)] exited; restarting in ${b}s" >> %LOG%; sleep $b; b=$((b*2)); if [ $b -gt 30 ]; then b=30; fi; done'

# Window 0: Avatar Ops (:8080) — sources local.env inside PRoot so secrets never enter cmdline
AVATAR_CMD=$(printf '%s' "$BACKOFF_SNIPPET" | sed "s|%CMD%|proot-distro login ubuntu --shared-tmp -- bash -c \"set -a; [ -f $APPS/local.env ] \\&\\& . $APPS/local.env; [ -f $APPS/cloud-portal/scripts/local.env ] \\&\\& . $APPS/cloud-portal/scripts/local.env; set +a; cd $APPS/avatar-ops \\&\\& TZ=$TZ AVATAR_OPS_PORT=8080 ./.venv_linux/bin/python3 server.py\"|; s|%LOG%|$LOGS/avatar-ops.log|g")
tmux new-session -d -s cloudhost -n avatar-ops "$AVATAR_CMD"

# Window 1: Nifty Analyzer (:5001) — loopback-bound behind Cloudflare with ProxyFix + worker recycle
NIFTY_CMD=$(printf '%s' "$BACKOFF_SNIPPET" | sed "s|%CMD%|proot-distro login ubuntu --shared-tmp -- bash -c \"set -a; [ -f $APPS/local.env ] \\&\\& . $APPS/local.env; [ -f $APPS/cloud-portal/scripts/local.env ] \\&\\& . $APPS/cloud-portal/scripts/local.env; set +a; cd $APPS/nifty-analyzer \\&\\& TZ=$TZ OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES TRUST_PROXY=1 ./.venv_linux/bin/python3 -m gunicorn app:app --workers 1 --threads 8 --timeout 180 --graceful-timeout 30 --keep-alive 5 --max-requests 1200 --max-requests-jitter 120 --bind 127.0.0.1:5001\"|; s|%LOG%|$LOGS/nifty-analyzer.log|g")
tmux new-window -t cloudhost:1 -n nifty-analyzer "$NIFTY_CMD"

# Window 2: Host Daemon (:8088)
tmux new-window -t cloudhost:2 -n host-daemon "while true; do python3 $APPS/cloud-portal/host_daemon.py >> $LOGS/host_daemon.log 2>&1; sleep 5; done"

# Window 3: GitHub Auto-Deploy (battery-aware poller invoking sync_repos.sh)
tmux new-window -t cloudhost:3 -n github-sync "while true; do bash $APPS/cloud-portal/scripts/github_auto_deploy.sh >> $LOGS/github_sync.log 2>&1; sleep 5; done"

if [ "$TUNNEL_MODE" = "named" ]; then
    tmux new-window -t cloudhost:4 -n tunnel-named "while true; do bash $APPS/cloud-portal/scripts/run_named_tunnel.sh; sleep 3; done"
    NEXT=5
else
    tmux new-window -t cloudhost:4 -n tunnel-avatar "while true; do bash $APPS/cloud-portal/scripts/run_tunnel_avatar.sh; sleep 3; done"
    tmux new-window -t cloudhost:5 -n tunnel-nifty "while true; do bash $APPS/cloud-portal/scripts/run_tunnel_nifty.sh; sleep 3; done"
    tmux new-window -t cloudhost:6 -n tunnel-daemon "while true; do bash $APPS/cloud-portal/scripts/run_tunnel_daemon.sh; sleep 3; done"
    NEXT=7
fi

# Last window: watchdog (auto-respawns cleanly on upgrades)
tmux new-window -t cloudhost:$NEXT -n watchdog "while true; do bash $APPS/cloud-portal/scripts/tunnel_watchdog.sh; sleep 3; done"

if tmux has-session -t cloudhost 2>/dev/null; then
    echo "[$(date)] cloudhost session started: $(tmux list-windows -t cloudhost | wc -l) windows."
else
    echo "ERROR: tmux session cloudhost did not start." >&2
    exit 1
fi
