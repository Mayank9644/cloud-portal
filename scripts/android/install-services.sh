#!/data/data/com.termux/files/usr/bin/bash
# Create termux-services (runit) units so daemon/watchdog/apps/tunnels are
# supervised natively OUTSIDE tmux (audit H-3, P0-4), with full local.env
# sourcing and identical log file paths under ~/apps/logs/.
set -eu
export PATH=/data/data/com.termux/files/usr/bin:/system/bin:${PATH:-}
PREFIX_DIR="${PREFIX:-/data/data/com.termux/files/usr}"
HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
APP_DIR="${APP_DIR:-$HOME_DIR/apps/cloud-portal}"
SERVICE_ROOT="$PREFIX_DIR/var/service"

for envf in "$HOME_DIR/apps/local.env" "$APP_DIR/scripts/local.env"; do
    if [ -f "$envf" ]; then
        set -a
        # shellcheck disable=SC1090
        . "$envf"
        set +a
    fi
done
TUNNEL_MODE="${TUNNEL_MODE:-quick}"

if ! command -v sv >/dev/null 2>&1; then
    echo "ERROR: termux-services not installed. Run: pkg install termux-services" >&2
    exit 1
fi
mkdir -p "$HOME_DIR/apps/logs"

make_service() {
    # $1 name, $2 exec line, $3 optional log file path, $4 optional mode (e.g. "proot")
    local name="$1" line="$2" logfile="${3:-}" mode="${4:-}"
    local dir="$SERVICE_ROOT/$name"
    rm -rf "$dir/log"
    mkdir -p "$dir"
    {
        echo '#!/data/data/com.termux/files/usr/bin/bash'
        echo 'export PATH=/data/data/com.termux/files/usr/bin:/system/bin'
        echo "export HOME=\"$HOME_DIR\""
        echo "export TMPDIR=\"$PREFIX_DIR/tmp\""
        echo 'export TZ="${TZ:-Asia/Kolkata}"'
        echo 'export PYTHONUNBUFFERED=1'
        echo "for envf in \"$HOME_DIR/apps/local.env\" \"$APP_DIR/scripts/local.env\"; do"
        echo '    [ -f "$envf" ] && { set -a; . "$envf"; set +a; }'
        echo 'done'
        if [ -n "$logfile" ]; then
            echo "exec >> \"$logfile\" 2>&1"
        fi
        echo "exec $line"
    } > "$dir/run"
    chmod +x "$dir/run"
    if [ "$mode" = "proot" ]; then
        mkdir -p "$dir/control"
        cat > "$dir/control/t" <<'CTRL_EOF'
#!/data/data/com.termux/files/usr/bin/bash
# proot ignores SIGTERM; forward TERM to guest child so proot --kill-on-exit stops cleanly.
SV_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROOT_PID="$(cat "$SV_DIR/supervise/pid" 2>/dev/null || true)"
[ -n "$PROOT_PID" ] || exit 1
CHILDREN="$(pgrep -P "$PROOT_PID" 2>/dev/null || true)"
for cpid in $CHILDREN; do
    kill -TERM "$cpid" 2>/dev/null || true
done
for _ in 1 2 3 4 5 6 7 8 9; do
    kill -0 "$PROOT_PID" 2>/dev/null || exit 0
    sleep 0.5
done
for cpid in $CHILDREN; do
    pkill -KILL -P "$cpid" 2>/dev/null || true
    kill -KILL "$cpid" 2>/dev/null || true
done
kill -KILL "$PROOT_PID" 2>/dev/null || true
exit 0
CTRL_EOF
        chmod +x "$dir/control/t"
    else
        rm -f "$dir/control/t"
    fi
    echo "created service: $name"
}

make_service cloudhost-daemon \
    "python3 $APP_DIR/host_daemon.py" \
    "$HOME_DIR/apps/logs/host_daemon.log"

make_service cloudhost-watchdog \
    "bash $APP_DIR/scripts/tunnel_watchdog.sh"

make_service cloudhost-sync \
    "bash $APP_DIR/scripts/github_auto_deploy.sh" \
    "$HOME_DIR/apps/logs/github_sync.log"

make_service avatar-ops \
    "proot-distro login ubuntu --shared-tmp -- bash -c 'set -a; [ -f $HOME_DIR/apps/local.env ] && . $HOME_DIR/apps/local.env; [ -f $APP_DIR/scripts/local.env ] && . $APP_DIR/scripts/local.env; set +a; cd $HOME_DIR/apps/avatar-ops && TZ=Asia/Kolkata AVATAR_OPS_PORT=8080 exec ./.venv_linux/bin/python3 server.py'" \
    "$HOME_DIR/apps/logs/avatar-ops.log" \
    "proot"

make_service nifty-analyzer \
    "proot-distro login ubuntu --shared-tmp -- bash -c 'set -a; [ -f $HOME_DIR/apps/local.env ] && . $HOME_DIR/apps/local.env; [ -f $APP_DIR/scripts/local.env ] && . $APP_DIR/scripts/local.env; set +a; cd $HOME_DIR/apps/nifty-analyzer && TZ=Asia/Kolkata OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES TRUST_PROXY=1 exec ./.venv_linux/bin/python3 -m gunicorn app:app --workers 1 --threads 8 --timeout 180 --graceful-timeout 5 --keep-alive 5 --max-requests 1200 --max-requests-jitter 120 --bind 127.0.0.1:5001'" \
    "$HOME_DIR/apps/logs/nifty-analyzer.log" \
    "proot"

if [ "$TUNNEL_MODE" = "named" ]; then
    make_service tunnel-named "bash $APP_DIR/scripts/run_named_tunnel.sh"
    sv-disable tunnel-avatar tunnel-nifty tunnel-daemon 2>/dev/null || true
else
    make_service tunnel-avatar "bash $APP_DIR/scripts/run_tunnel_avatar.sh"
    make_service tunnel-nifty "bash $APP_DIR/scripts/run_tunnel_nifty.sh"
    make_service tunnel-daemon "bash $APP_DIR/scripts/run_tunnel_daemon.sh"
    [ -e "$SERVICE_ROOT/tunnel-named" ] && sv-disable tunnel-named 2>/dev/null || true
fi

for svc in cloudhost-daemon cloudhost-watchdog cloudhost-sync avatar-ops nifty-analyzer; do
    sv-enable "$svc" 2>/dev/null || true
done
if [ "$TUNNEL_MODE" = "named" ]; then
    sv-enable tunnel-named 2>/dev/null || true
else
    sv-enable tunnel-avatar tunnel-nifty tunnel-daemon 2>/dev/null || true
fi
echo "Services installed under $SERVICE_ROOT. Check with: sv status $SERVICE_ROOT/cloudhost-*"
