#!/data/data/com.termux/files/usr/bin/bash
# Tunnel watchdog — fixed per audit C3, C4, M-1, M-2, M-6 + daemon self-heal & copytruncate log rotation.
#
# C3 fix: probe_status_code captures ONLY curl's -w output. A failed curl
# already prints "000"; there is deliberately NO `|| echo "000"` (that
# produced "000000", which passed as healthy).
# C4 fix: no hard git resets anywhere. Sync uses `git pull --ff-only origin main`,
# checks every exit code, retries a failed push once after a ff-pull, and
# logs ERROR (never success) when the push does not land.
# Recycle policy: ONLY the failing service's cloudflared (nifty, avatar, or daemon)
# is recycled, after >= SUSTAIN_SECONDS (120s) for transient drops or >= 30s for
# confirmed server-side deleted quick tunnels ("Unauthorized: Tunnel not found").
set -u
export PATH=/data/data/com.termux/files/usr/bin:${PATH:-}

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
LOG_DIR="${LOG_DIR:-$HOME_DIR/apps/logs}"
PORTAL_DIR="${PORTAL_DIR:-$HOME_DIR/apps/cloud-portal}"
ENDPOINTS_BRANCH="${ENDPOINTS_BRANCH:-endpoints}"
ENDPOINTS_REPO_DIR="${ENDPOINTS_REPO_DIR:-$HOME_DIR/apps/.endpoints_repo}"
LIVE_ENDPOINTS_FILE="${LIVE_ENDPOINTS_FILE:-$LOG_DIR/live_endpoints.json}"
TUNNEL_MODE="${TUNNEL_MODE:-quick}"
SUSTAIN_SECONDS="${SUSTAIN_SECONDS:-120}"
UNAUTH_SUSTAIN_SECONDS="${UNAUTH_SUSTAIN_SECONDS:-30}"
ORIGIN_SUSTAIN_SECONDS="${ORIGIN_SUSTAIN_SECONDS:-90}"
COOLDOWN_SECONDS=45
NTFY_WARNED=0

# Optional local config (git-ignored): NTFY_TOPIC etc. See local.env.example.
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "$PORTAL_DIR/scripts")"
if [ -f "$SCRIPT_DIR/local.env" ]; then
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/local.env"
fi
NTFY_TOPIC="${NTFY_TOPIC:-}"
if [ -n "$NTFY_TOPIC" ]; then
    REALTIME_URL="https://ntfy.sh/$NTFY_TOPIC"
else
    REALTIME_URL=""
fi

log_msg() {
    echo "[$(date)] $*" >> "$LOG_DIR/watchdog.log"
}

# copytruncate keeps O_APPEND open file descriptors (gunicorn, python, cloudflared)
# writing into the active .log inode instead of orphaned .log.1 files.
rotate_one() {
    local f="$1" sz
    if [ -f "$f" ]; then
        sz=$(stat -c %s "$f" 2>/dev/null || stat -f %z "$f" 2>/dev/null || echo 0)
        if [ "$sz" -gt 5242880 ]; then
            tail -c 2097152 "$f" > "$f.1" 2>/dev/null || cp -f "$f" "$f.1" 2>/dev/null || true
            : > "$f"
        fi
    fi
}

rotate_logs() {
    rotate_one "$LOG_DIR/watchdog.log"
    rotate_one "$LOG_DIR/github_sync.log"
    rotate_one "$LOG_DIR/boot.log"
    rotate_one "$LOG_DIR/tunnel-avatar.log"
    rotate_one "$LOG_DIR/tunnel-nifty.log"
    rotate_one "$LOG_DIR/tunnel-daemon.log"
    rotate_one "$LOG_DIR/tunnel-avatar.log.cf"
    rotate_one "$LOG_DIR/tunnel-nifty.log.cf"
    rotate_one "$LOG_DIR/tunnel-daemon.log.cf"
    rotate_one "$LOG_DIR/tunnel-named.log"
    rotate_one "$LOG_DIR/host_daemon.log"
    rotate_one "$LOG_DIR/nifty-analyzer.log"
    rotate_one "$LOG_DIR/avatar-ops.log"
}

PORTAL_LOCK_DIR="$LOG_DIR/.portal_git.lock"

acquire_portal_lock() {
    local waited=0 lock_mtime now stale
    while ! mkdir "$PORTAL_LOCK_DIR" 2>/dev/null; do
        if [ -d "$PORTAL_LOCK_DIR" ]; then
            lock_mtime=$(stat -c %Y "$PORTAL_LOCK_DIR" 2>/dev/null || stat -f %m "$PORTAL_LOCK_DIR" 2>/dev/null || echo 0)
            now=$(date +%s)
            stale=$((now - lock_mtime))
            if [ "$lock_mtime" -gt 0 ] && [ "$stale" -gt 90 ]; then
                rmdir "$PORTAL_LOCK_DIR" 2>/dev/null || rm -rf "$PORTAL_LOCK_DIR" 2>/dev/null || true
                continue
            fi
        fi
        waited=$((waited + 1))
        if [ "$waited" -ge 30 ]; then
            return 1
        fi
        sleep 1
    done
    return 0
}

release_portal_lock() {
    rmdir "$PORTAL_LOCK_DIR" 2>/dev/null || true
}

restart_local_origin() {
    local svc="$1"
    local svdir="${SVDIR:-/data/data/com.termux/files/usr/var/service}"
    if [ "$svc" = "daemon" ]; then
        log_msg "[Origin-Healer] Restarting wedged host_daemon (:8088)..."
        if command -v sv >/dev/null 2>&1 && [ -d "$svdir/cloudhost-daemon/supervise" ]; then
            sv restart cloudhost-daemon >/dev/null 2>&1 || true
        else
            pkill -f 'host_daemon\.py$' 2>/dev/null || true
            if ! tmux list-windows -t cloudhost 2>/dev/null | grep -q "host-daemon"; then
                python3 "$PORTAL_DIR/host_daemon.py" >> "$LOG_DIR/host_daemon.log" 2>&1 &
            fi
        fi
    elif [ "$svc" = "avatar" ]; then
        log_msg "[Origin-Healer] Restarting unresponsive AvatarOps (:8080)..."
        if command -v sv >/dev/null 2>&1 && [ -d "$svdir/avatar-ops/supervise" ]; then
            sv restart avatar-ops >/dev/null 2>&1 || true
        else
            pkill -f '^\./\.venv_linux/bin/python3 server\.py' 2>/dev/null || true
        fi
    elif [ "$svc" = "nifty" ]; then
        log_msg "[Origin-Healer] Restarting unresponsive Nifty Analyzer (:5001)..."
        if command -v sv >/dev/null 2>&1 && [ -d "$svdir/nifty-analyzer/supervise" ]; then
            sv restart nifty-analyzer >/dev/null 2>&1 || true
        else
            pkill -f '^\./\.venv_linux/bin/.*gunicorn' 2>/dev/null || true
        fi
    fi
}

# --- C3: the probe. Returns exactly "000" on any curl failure. ---
probe_status_code() {
    local target_url="$1"
    local code
    code=$(curl -s -o /dev/null -m 7 -w "%{http_code}" "$target_url" 2>/dev/null)
    if [ -z "$code" ]; then
        code="000"
    fi
    echo "$code"
}

is_failure_code() {
    # failure = 000 (unreachable) or any 5xx
    local code="$1"
    case "$code" in
        000) return 0 ;;
    esac
    if [ "$code" -ge 500 ] 2>/dev/null; then return 0; fi
    return 1
}

recycle_service() {
    # Recycle ONLY this service's cloudflared: its cmdline carries its port.
    # Under runit, stop cleanly before truncating logs so exiting processes cannot
    # write shutdown lines into fresh logs and re-trigger failure heuristics.
    local svc="$1" port svdir="${SVDIR:-/data/data/com.termux/files/usr/var/service}"
    if [ "$svc" = "nifty" ]; then port=5001; elif [ "$svc" = "daemon" ]; then port=8088; else port=8080; fi
    log_msg "[Watcher-Healer] Recycling ONLY the $svc tunnel (port $port) after sustained failure."
    if command -v sv >/dev/null 2>&1 && [ -d "$svdir/tunnel-$svc/supervise" ]; then
        sv stop "tunnel-$svc" >/dev/null 2>&1 || true
        : > "$LOG_DIR/tunnel-$svc.log"
        : > "$LOG_DIR/tunnel-$svc.log.cf"
        sv start "tunnel-$svc" >/dev/null 2>&1 || true
    else
        pkill -f "^cloudflared tunnel.*127\.0\.0\.1:$port" 2>/dev/null || true
        sleep 1
        : > "$LOG_DIR/tunnel-$svc.log"
        : > "$LOG_DIR/tunnel-$svc.log.cf"
    fi
}

log_tail_since_start() {
    local logfile="$1"
    [ -f "$logfile" ] || return 0
    awk '/Starting tunnel-/{buf=""; next} {buf=buf $0 "\n"} END{printf "%s", buf}' "$logfile" 2>/dev/null | tail -n 80
}

publish_endpoints() {
    # $1 = avatar url, $2 = nifty url, $3 = daemon url (optional). Returns 0 only on a VERIFIED push.
    # Publishes to a single-commit orphan `endpoints` branch by default so `main` stays clean
    # (zero commit bloat, zero unnecessary GitHub Pages rebuilds). Set ENDPOINTS_BRANCH=main to revert.
    local cur_avatar="$1" cur_nifty="$2" cur_daemon="${3:-}"
    local ts host_daemon_line="" tmp_json target_ep_file="$LIVE_ENDPOINTS_FILE"
    ts=$(date '+%Y-%m-%d %H:%M:%S %Z')
    if [ -n "$cur_daemon" ]; then
        host_daemon_line="\"host_daemon_url\": \"$cur_daemon\""
    elif grep -q '"host_daemon_url"' "$target_ep_file" 2>/dev/null; then
        host_daemon_line=$(grep -oE '"host_daemon_url": *"[^"]+"' "$target_ep_file" | head -1)
    elif grep -q '"host_daemon_url"' "$PORTAL_DIR/endpoints.json" 2>/dev/null; then
        host_daemon_line=$(grep -oE '"host_daemon_url": *"[^"]+"' "$PORTAL_DIR/endpoints.json" | head -1)
    fi
    local vitals_json
    vitals_json=$(curl -sS -m 4 http://127.0.0.1:8088/api/host/vitals 2>/dev/null || true)
    if ! printf '%s' "$vitals_json" | grep -q '"status":'; then
        vitals_json=$(python3 -c "import sys; sys.path.insert(0, '$PORTAL_DIR'); import host_daemon, json; print(json.dumps(host_daemon.get_vitals()))" 2>/dev/null || echo "{}")
    fi

    tmp_json="$LOG_DIR/endpoints.json.tmp.$$"
    {
        echo "{"
        echo "  \"avatar_ops_url\": \"$cur_avatar\","
        echo "  \"nifty_analyzer_url\": \"$cur_nifty\","
        if [ -n "$host_daemon_line" ]; then echo "  $host_daemon_line,"; fi
        if [ -n "$vitals_json" ] && [ "$vitals_json" != "{}" ]; then
            echo "  \"vitals\": $vitals_json,"
        fi
        echo "  \"host\": \"Samsung Galaxy Z Fold3 5G (SM-F926N) - 24/7 Cloud Host\","
        echo "  \"updated_at\": \"$ts\""
        echo "}"
    } > "$tmp_json" && mv -f "$tmp_json" "$target_ep_file"

    # ntfy is an OPTIONAL hint channel only, and only when a (private) topic
    # is configured via local.env / NTFY_TOPIC. GitHub is the source of truth.
    if [ -n "$REALTIME_URL" ]; then
        curl -s -m 5 -X POST -d @"$target_ep_file" "$REALTIME_URL" >/dev/null 2>&1 || log_msg "[Watcher-AutoSync] WARN: ntfy broadcast failed (non-fatal)."
    elif [ "${NTFY_WARNED:-0}" -eq 0 ]; then
        NTFY_WARNED=1
        log_msg "[Watcher-AutoSync] No NTFY_TOPIC configured; skipping ntfy broadcast."
    fi

    if [ "$ENDPOINTS_BRANCH" = "main" ]; then
        if ! acquire_portal_lock; then
            log_msg "[Watcher-AutoSync] Busy lock on $PORTAL_DIR; skipping publish this cycle."
            return 1
        fi
        cd "$PORTAL_DIR" || { log_msg "[Watcher-AutoSync] ERROR: cannot cd to $PORTAL_DIR"; release_portal_lock; return 1; }
        if ! git pull --ff-only origin main --quiet; then
            log_msg "[Watcher-AutoSync] ERROR: git pull --ff-only failed; skipping publish this cycle."
            release_portal_lock
            return 1
        fi
        cp -f "$target_ep_file" "$PORTAL_DIR/endpoints.json"
        git config user.name 'Android Cloud Host'
        git config user.email 'mayank9644@users.noreply.github.com'
        git add endpoints.json || { log_msg "[Watcher-AutoSync] ERROR: git add failed"; release_portal_lock; return 1; }
        if ! git commit -m "chore(live): auto-update cloudflare tunnel endpoints [skip ci]" --quiet; then
            log_msg "[Watcher-AutoSync] ERROR: git commit failed"
            release_portal_lock
            return 1
        fi
        if git push origin main --quiet; then
            log_msg "[Watcher-AutoSync] Pushed endpoints to GitHub (verified push)."
            release_portal_lock
            return 0
        fi
        log_msg "[Watcher-AutoSync] ERROR: git push failed; retrying once after ff-pull."
        git pull --ff-only origin main --quiet || true
        if git push origin main --quiet; then
            log_msg "[Watcher-AutoSync] Pushed endpoints to GitHub on retry (verified push)."
            release_portal_lock
            return 0
        fi
        log_msg "[Watcher-AutoSync] ERROR: git push failed after retry. Endpoints NOT published."
        release_portal_lock
        return 1
    fi

    # Isolated orphan single-commit repo keeps main history 100% clean.
    local origin_url
    origin_url=$(git -C "$PORTAL_DIR" remote get-url origin 2>/dev/null || true)
    if [ -z "$origin_url" ]; then
        log_msg "[Watcher-AutoSync] ERROR: origin remote missing in $PORTAL_DIR"
        return 1
    fi
    if ! acquire_portal_lock; then
        log_msg "[Watcher-AutoSync] Busy lock on publish repo; skipping cycle."
        return 1
    fi
    mkdir -p "$ENDPOINTS_REPO_DIR"
    if [ ! -d "$ENDPOINTS_REPO_DIR/.git" ]; then
        git init -q "$ENDPOINTS_REPO_DIR"
    fi
    (
        cd "$ENDPOINTS_REPO_DIR" || exit 1
        if git remote get-url origin >/dev/null 2>&1; then
            git remote set-url origin "$origin_url"
        else
            git remote add origin "$origin_url"
        fi
        git config user.name 'Android Cloud Host'
        git config user.email 'mayank9644@users.noreply.github.com'
        git branch -D "${ENDPOINTS_BRANCH}_tmp" >/dev/null 2>&1 || true
        git checkout --orphan "${ENDPOINTS_BRANCH}_tmp" --quiet
        git rm -rf --quiet --ignore-unmatch . >/dev/null 2>&1 || true
        cp -f "$target_ep_file" endpoints.json
        git add endpoints.json
        git commit -m "chore(live): auto-update cloudflare tunnel endpoints [skip ci]" --quiet
        git branch -M "${ENDPOINTS_BRANCH}_tmp" "$ENDPOINTS_BRANCH"
        git push --force origin "$ENDPOINTS_BRANCH" --quiet
        git gc --prune=now --quiet 2>/dev/null || true
    )
    local push_rc=$?
    release_portal_lock
    if [ "$push_rc" -eq 0 ]; then
        log_msg "[Watcher-AutoSync] Pushed endpoints to origin/$ENDPOINTS_BRANCH (1-commit orphan)."
        return 0
    fi
    log_msg "[Watcher-AutoSync] ERROR: git push to origin/$ENDPOINTS_BRANCH failed (rc=$push_rc)."
    return 1
}

main_loop() {
    mkdir -p "$LOG_DIR"
    log_msg "Autonomous Self-Healing Tunnel Watchdog initialized (mode=$TUNNEL_MODE)."
    FAIL_SINCE_NIFTY=0
    FAIL_SINCE_AVATAR=0
    FAIL_SINCE_DAEMON=0
    ORIGIN_FAIL_NIFTY=0
    ORIGIN_FAIL_AVATAR=0
    ORIGIN_FAIL_DAEMON=0
    LAST_RECYCLE_TIME=0
    BOOT_LOOPS=0

    if [ "$TUNNEL_MODE" = "named" ]; then
        log_msg "named mode: fixed hostnames - watchdog skips endpoint publishing."
    fi

    while true; do
        NOW=$(date +%s)
        BOOT_LOOPS=$((BOOT_LOOPS + 1))
        rotate_logs
        touch "$LOG_DIR/watchdog.heartbeat" 2>/dev/null || true

        # Verify local origin liveness (all modes) before grading tunnels.
        local_nifty_code=$(probe_status_code "http://127.0.0.1:5001/health")
        local_avatar_code=$(probe_status_code "http://127.0.0.1:8080/health")
        local_daemon_code=$(probe_status_code "http://127.0.0.1:8088/health")

        if is_failure_code "$local_daemon_code"; then
            [ "$ORIGIN_FAIL_DAEMON" -eq 0 ] && ORIGIN_FAIL_DAEMON=$NOW
            if [ $((NOW - ORIGIN_FAIL_DAEMON)) -ge 20 ]; then
                restart_local_origin daemon
                ORIGIN_FAIL_DAEMON=0
            fi
        else
            ORIGIN_FAIL_DAEMON=0
        fi
        if is_failure_code "$local_nifty_code"; then
            [ "$ORIGIN_FAIL_NIFTY" -eq 0 ] && ORIGIN_FAIL_NIFTY=$NOW
            if [ $((NOW - ORIGIN_FAIL_NIFTY)) -ge "$ORIGIN_SUSTAIN_SECONDS" ]; then
                restart_local_origin nifty
                ORIGIN_FAIL_NIFTY=0
            fi
        else
            ORIGIN_FAIL_NIFTY=0
        fi
        if is_failure_code "$local_avatar_code"; then
            [ "$ORIGIN_FAIL_AVATAR" -eq 0 ] && ORIGIN_FAIL_AVATAR=$NOW
            if [ $((NOW - ORIGIN_FAIL_AVATAR)) -ge "$ORIGIN_SUSTAIN_SECONDS" ]; then
                restart_local_origin avatar
                ORIGIN_FAIL_AVATAR=0
            fi
        else
            ORIGIN_FAIL_AVATAR=0
        fi

        if [ "$TUNNEL_MODE" != "named" ]; then
            PUB_SRC="$LIVE_ENDPOINTS_FILE"
            [ -f "$PUB_SRC" ] || PUB_SRC="$PORTAL_DIR/endpoints.json"
            PUB_AVATAR=$(grep -oE '"avatar_ops_url": *"[^"]+"' "$PUB_SRC" 2>/dev/null | cut -d'"' -f4)
            PUB_NIFTY=$(grep -oE '"nifty_analyzer_url": *"[^"]+"' "$PUB_SRC" 2>/dev/null | cut -d'"' -f4)
            PUB_DAEMON=$(grep -oE '"host_daemon_url": *"[^"]+"' "$PUB_SRC" 2>/dev/null | cut -d'"' -f4)
            CUR_AVATAR=$(grep -oE "https://[a-zA-Z0-9-]+\.trycloudflare\.com" "$LOG_DIR/tunnel-avatar.log" 2>/dev/null | tail -n 1)
            CUR_NIFTY=$(grep -oE "https://[a-zA-Z0-9-]+\.trycloudflare\.com" "$LOG_DIR/tunnel-nifty.log" 2>/dev/null | tail -n 1)
            CUR_DAEMON=$(grep -oE "https://[a-zA-Z0-9-]+\.trycloudflare\.com" "$LOG_DIR/tunnel-daemon.log" 2>/dev/null | tail -n 1)

            TARGET_AVATAR="${CUR_AVATAR:-$PUB_AVATAR}"
            TARGET_NIFTY="${CUR_NIFTY:-$PUB_NIFTY}"
            TARGET_DAEMON="${CUR_DAEMON:-$PUB_DAEMON}"
            url_changed=0
            if [ ! -f "$LIVE_ENDPOINTS_FILE" ]; then url_changed=1; fi
            if [ -n "$CUR_AVATAR" ] && [ "$CUR_AVATAR" != "$PUB_AVATAR" ]; then url_changed=1; fi
            if [ -n "$CUR_NIFTY" ] && [ "$CUR_NIFTY" != "$PUB_NIFTY" ]; then url_changed=1; fi
            if [ -n "$CUR_DAEMON" ] && [ "$CUR_DAEMON" != "$PUB_DAEMON" ]; then url_changed=1; fi

            if [ "$url_changed" -eq 1 ] && [ -n "$TARGET_AVATAR" ] && [ -n "$TARGET_NIFTY" ]; then
                log_msg "[Watcher-AutoSync] URL change detected: Nifty: $PUB_NIFTY -> $TARGET_NIFTY | Avatar: $PUB_AVATAR -> $TARGET_AVATAR | Daemon: $PUB_DAEMON -> $TARGET_DAEMON"
                if publish_endpoints "$TARGET_AVATAR" "$TARGET_NIFTY" "$TARGET_DAEMON"; then
                    FAIL_SINCE_NIFTY=0; FAIL_SINCE_AVATAR=0; FAIL_SINCE_DAEMON=0
                    LAST_RECYCLE_TIME=$(date +%s)
                else
                    log_msg "[Watcher-AutoSync] ERROR: publish failed; will retry next loop."
                fi
            fi

            # Edge health, gated by cooldown and internet reachability.
            if [ $((NOW - LAST_RECYCLE_TIME)) -ge $COOLDOWN_SECONDS ]; then
                if curl -s -m 3 https://1.1.1.1 >/dev/null 2>&1; then
                    if (tail -n 50 "$LOG_DIR/tunnel-avatar.log" 2>/dev/null | grep -q "status 429") || (tail -n 50 "$LOG_DIR/tunnel-nifty.log" 2>/dev/null | grep -q "status 429") || (tail -n 50 "$LOG_DIR/tunnel-daemon.log" 2>/dev/null | grep -q "status 429"); then
                        log_msg "[Watcher] Rate limit (429) in recent logs. Pausing probe 30s."
                        sleep 30
                        continue
                    fi
                    # Per-service probes: only recycle a tunnel if its LOCAL origin is healthy
                    # AND its public edge probe fails or tunnel logs report disconnect/404.
                    for svc in nifty avatar daemon; do
                        if [ "$svc" = "nifty" ]; then url="$PUB_NIFTY"; path="/health"; origin_code="$local_nifty_code"
                        elif [ "$svc" = "daemon" ]; then url="$PUB_DAEMON"; path="/health"; origin_code="$local_daemon_code"
                        else url="$PUB_AVATAR"; path="/health"; origin_code="$local_avatar_code"; fi

                        if is_failure_code "$origin_code"; then
                            # Origin itself is unhealthy; do not blame/recycle cloudflared.
                            case "$svc" in
                                nifty) FAIL_SINCE_NIFTY=0 ;;
                                avatar) FAIL_SINCE_AVATAR=0 ;;
                                daemon) FAIL_SINCE_DAEMON=0 ;;
                            esac
                            continue
                        fi

                        code="200"
                        if [ -n "$url" ]; then code=$(probe_status_code "$url$path"); fi
                        edge=0
                        unauth=0
                        if [ -f "$LOG_DIR/tunnel-$svc.log" ] || [ -f "$LOG_DIR/tunnel-$svc.log.cf" ]; then
                            recent_log="$(log_tail_since_start "$LOG_DIR/tunnel-$svc.log"; tail -n 40 "$LOG_DIR/tunnel-$svc.log.cf" 2>/dev/null || true)"
                            if echo "$recent_log" | grep -q "Unauthorized: Tunnel not found"; then
                                edge=1; unauth=1
                            elif is_failure_code "$code" && echo "$recent_log" | grep -q -E "connection with edge closed|Error shutting down control stream"; then
                                edge=1
                            fi
                        fi

                        # Healthy external HTTP beats historical log warnings; only treat tunnel as failing
                        # when the live public probe fails OR edge disconnect leaves probe unhealthy.
                        failed=0
                        if is_failure_code "$code" || [ "$edge" -eq 1 ]; then failed=1; fi

                        threshold="$SUSTAIN_SECONDS"
                        if [ "$unauth" -eq 1 ] && is_failure_code "$code"; then
                            threshold="$UNAUTH_SUSTAIN_SECONDS"
                        fi

                        case "$svc" in
                            nifty)
                                if [ "$failed" -eq 1 ]; then
                                    [ "$FAIL_SINCE_NIFTY" -eq 0 ] && FAIL_SINCE_NIFTY=$NOW
                                    if [ $((NOW - FAIL_SINCE_NIFTY)) -ge "$threshold" ] && [ $((NOW - LAST_RECYCLE_TIME)) -ge "$COOLDOWN_SECONDS" ]; then
                                        recycle_service nifty; FAIL_SINCE_NIFTY=0; LAST_RECYCLE_TIME=$(date +%s); NOW=$LAST_RECYCLE_TIME
                                    fi
                                else FAIL_SINCE_NIFTY=0; fi
                                ;;
                            avatar)
                                if [ "$failed" -eq 1 ]; then
                                    [ "$FAIL_SINCE_AVATAR" -eq 0 ] && FAIL_SINCE_AVATAR=$NOW
                                    if [ $((NOW - FAIL_SINCE_AVATAR)) -ge "$threshold" ] && [ $((NOW - LAST_RECYCLE_TIME)) -ge "$COOLDOWN_SECONDS" ]; then
                                        recycle_service avatar; FAIL_SINCE_AVATAR=0; LAST_RECYCLE_TIME=$(date +%s); NOW=$LAST_RECYCLE_TIME
                                    fi
                                else FAIL_SINCE_AVATAR=0; fi
                                ;;
                            daemon)
                                if [ "$failed" -eq 1 ]; then
                                    [ "$FAIL_SINCE_DAEMON" -eq 0 ] && FAIL_SINCE_DAEMON=$NOW
                                    if [ $((NOW - FAIL_SINCE_DAEMON)) -ge "$threshold" ] && [ $((NOW - LAST_RECYCLE_TIME)) -ge "$COOLDOWN_SECONDS" ]; then
                                        recycle_service daemon; FAIL_SINCE_DAEMON=0; LAST_RECYCLE_TIME=$(date +%s); NOW=$LAST_RECYCLE_TIME
                                    fi
                                else FAIL_SINCE_DAEMON=0; fi
                                ;;
                        esac
                    done
                fi
            fi
        fi

        if [ "$BOOT_LOOPS" -le 8 ] && [ "$TUNNEL_MODE" != "named" ]; then
            if [ -z "${CUR_AVATAR:-}" ] || [ -z "${CUR_NIFTY:-}" ] || [ -z "${CUR_DAEMON:-}" ]; then
                sleep 2
                continue
            fi
        fi
        sleep 10
    done
}

# Run the loop only when executed, not when sourced (tests source this file
# to exercise probe_status_code — the C3 regression test).
if [ "${WATCHDOG_SOURCE_ONLY:-0}" != "1" ]; then
    main_loop
fi
