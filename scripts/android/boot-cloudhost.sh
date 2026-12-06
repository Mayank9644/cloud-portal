#!/data/data/com.termux/files/usr/bin/bash
# Termux:Boot entry point (audit P0-4). Install with:
#   mkdir -p ~/.termux/boot && cp scripts/android/boot-cloudhost.sh ~/.termux/boot/10-cloudhost.sh
# Open the Termux:Boot app once after installing it, or Android will not
# deliver the boot broadcast.
export PATH=/data/data/com.termux/files/usr/bin:/system/bin:${PATH:-}
export PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
export SVDIR="${SVDIR:-$PREFIX/var/service}"
if [ -z "${HOME:-}" ] || [ "$HOME" = "/data/user/0/com.termux" ] || [ "$HOME" = "/data/data/com.termux" ]; then
    export HOME="/data/data/com.termux/files/home"
fi
HOME_DIR="$HOME"
mkdir -p "$HOME_DIR/apps/logs"
termux-wake-lock 2>/dev/null || true

for envf in "$HOME_DIR/apps/local.env" "$HOME_DIR/apps/cloud-portal/scripts/local.env"; do
    [ -f "$envf" ] && { set -a; . "$envf"; set +a; }
done

{
    echo "[$(date)] boot-cloudhost: wake-lock acquired"
    if command -v sv >/dev/null 2>&1 && [ -d "$SVDIR/cloudhost-daemon" ]; then
        if ! sv status "$SVDIR/cloudhost-daemon" >/dev/null 2>&1 \
            && ! { [ -s "$PREFIX/var/run/service-daemon.pid" ] && kill -0 "$(cat "$PREFIX/var/run/service-daemon.pid" 2>/dev/null)" 2>/dev/null; } \
            && ! pgrep -f '/bin/runsvdir ' >/dev/null 2>&1 \
            && command -v service-daemon >/dev/null 2>&1; then
            service-daemon start || true
            sleep 2
        fi
        for svc in cloudhost-daemon cloudhost-watchdog cloudhost-sync avatar-ops nifty-analyzer tunnel-nifty tunnel-avatar tunnel-daemon tunnel-named; do
            if [ -d "$SVDIR/$svc" ] && [ ! -f "$SVDIR/$svc/down" ]; then
                sv up "$svc" 2>/dev/null || true
            fi
        done
        if [ "${START_SSHD:-0}" = "1" ]; then
            sv up sshd 2>/dev/null || pgrep sshd >/dev/null 2>&1 || sshd || true
        fi
        echo "[$(date)] boot-cloudhost: runit services signalled"
    else
        bash "$HOME_DIR/apps/start_services.sh"
        echo "[$(date)] boot-cloudhost: tmux supervisor started"
    fi
} >> "$HOME_DIR/apps/logs/boot.log" 2>&1
