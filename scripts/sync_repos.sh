#!/data/data/com.termux/files/usr/bin/bash
# Safe multi-repo synchronization & selective hot-reload helper.
# Shared by github_auto_deploy.sh (auto mode) and host_daemon.py (manual git_sync).
# Never runs blind `git reset --hard`; preserves live runtime state (sessions,
# published queue flags) across upstream fast-forward pulls and restarts ONLY
# services whose code/assets actually changed.
set -u
export PATH=/data/data/com.termux/files/usr/bin:${PATH:-}
export GIT_TERMINAL_PROMPT=0

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
APPS="${APPS:-$HOME_DIR/apps}"
LOG_DIR="${LOG_DIR:-$APPS/logs}"
mkdir -p "$LOG_DIR"

log_sync() {
    echo "[$(date)] [sync-repos] $*" >> "$LOG_DIR/github_sync.log"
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

restart_unit() {
    local unit="$1" pattern="$2"
    local svdir="${SVDIR:-/data/data/com.termux/files/usr/var/service}"
    if command -v sv >/dev/null 2>&1 && [ -d "$svdir/$unit/supervise" ]; then
        sv restart "$unit" >/dev/null 2>&1 || true
    else
        pkill -f "$pattern" 2>/dev/null || true
    fi
}

pip_sync_requirements() {
    local name="$1" dir="$2"
    if [ ! -f "$dir/requirements.txt" ] || [ ! -x "$dir/.venv_linux/bin/pip" ]; then
        return 0
    fi
    if command -v proot-distro >/dev/null 2>&1; then
        log_sync "Installing updated requirements for $name..."
        proot-distro login ubuntu --shared-tmp -- bash -c "cd '$dir' && ./.venv_linux/bin/pip install -q --timeout 30 -r requirements.txt" >> "$LOG_DIR/github_sync.log" 2>&1 \
            || log_sync "WARN: pip install had errors for $name (continuing restart)"
    fi
}

sync_one_repo() {
    local name="$1" dir="$2"
    if [ ! -d "$dir/.git" ]; then
        echo "$name: skipped (not a git repo)"
        return 0
    fi

    local before after stashed=0 backup_dir="" portal_locked=0
    before=$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")

    if [ "$name" = "cloud-portal" ]; then
        if acquire_portal_lock; then
            portal_locked=1
        else
            log_sync "WARN: busy lock on $dir; skipping cycle at $before"
            echo "$name: busy ($before)"
            return 0
        fi
    fi

    if ! git -C "$dir" fetch origin main --quiet 2>>"$LOG_DIR/github_sync.log"; then
        [ "$portal_locked" -eq 1 ] && release_portal_lock
        log_sync "ERROR: git fetch origin main failed in $dir"
        echo "$name: error (fetch failed at $before)"
        return 1
    fi

    local remote_sha local_sha
    local_sha=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "")
    remote_sha=$(git -C "$dir" rev-parse origin/main 2>/dev/null || echo "")
    if [ -n "$local_sha" ] && [ "$local_sha" = "$remote_sha" ]; then
        [ "$portal_locked" -eq 1 ] && release_portal_lock
        echo "$name: up-to-date ($before)"
        return 0
    fi

    # Preserve phone live runtime state for AvatarOps before pulling code updates
    if [ "$name" = "avatar-ops" ]; then
        backup_dir="$APPS/.sync_backup_avatar_$$"
        mkdir -p "$backup_dir/sessions"
        cp -a "$dir/data/sessions/"*.json "$backup_dir/sessions/" 2>/dev/null || true
        cp -a "$dir/data/queue.json" "$backup_dir/queue.json" 2>/dev/null || true
    fi

    # Stash tracked runtime edits (logs, sessions, kill_switch) so ff-only succeeds
    if [ -n "$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
        git -C "$dir" stash push --quiet -m "cloudhost-runtime-$before" 2>>"$LOG_DIR/github_sync.log" && stashed=1 || true
    fi

    if ! git -C "$dir" pull --ff-only origin main --quiet 2>>"$LOG_DIR/github_sync.log"; then
        if [ "$stashed" -eq 1 ]; then
            git -C "$dir" stash pop --quiet 2>/dev/null || true
        fi
        rm -rf "$backup_dir" 2>/dev/null || true
        [ "$portal_locked" -eq 1 ] && release_portal_lock
        log_sync "ERROR: git pull --ff-only origin main failed in $dir (at $before)"
        echo "$name: error (non-fast-forward or pull failed at $before)"
        return 1
    fi

    if [ "$stashed" -eq 1 ]; then
        git -C "$dir" stash drop --quiet 2>/dev/null || true
    fi
    [ "$portal_locked" -eq 1 ] && release_portal_lock

    # Restore phone live IG sessions and merge real published queue items cleanly
    if [ "$name" = "avatar-ops" ] && [ -d "$backup_dir" ]; then
        cp -a "$backup_dir/sessions/"*.json "$dir/data/sessions/" 2>/dev/null || true
        if [ -f "$backup_dir/queue.json" ] && [ -f "$dir/data/queue.json" ]; then
            python3 - "$backup_dir/queue.json" "$dir/data/queue.json" << 'PYMERGE' 2>/dev/null || true
import json, sys
from pathlib import Path
old_q = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
new_q = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
live = {p["id"]: p for p in old_q if isinstance(p, dict) and p.get("id") and p.get("status") == "published" and not p.get("is_simulated")}
changed = False
for p in new_q:
    pid = p.get("id")
    if pid in live:
        for k in ("status", "published_at", "is_simulated", "live_url", "ig_media_pk", "posted_by"):
            if k in live[pid] and p.get(k) != live[pid][k]:
                p[k] = live[pid][k]
                changed = True
if changed:
    Path(sys.argv[2]).write_text(json.dumps(new_q, indent=2), encoding="utf-8")
PYMERGE
        fi
        rm -rf "$backup_dir" 2>/dev/null || true
    fi

    after=$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")
    log_sync "Updated $name: $before -> $after"
    git -C "$dir" gc --auto --quiet 2>/dev/null || true

    local changed_files needs_restart=0
    changed_files=$(git -C "$dir" diff --name-only "$local_sha" HEAD 2>/dev/null || true)

    if [ "$name" = "cloud-portal" ]; then
        if [ -f "$dir/scripts/install.sh" ]; then
            bash "$dir/scripts/install.sh" >> "$LOG_DIR/github_sync.log" 2>&1 || true
        fi
        if echo "$changed_files" | grep -qE "^(host_daemon\.py|scripts/)"; then
            needs_restart=1
            nohup bash -c "sleep 2; if command -v sv >/dev/null 2>&1 && [ -d \"\${SVDIR:-/data/data/com.termux/files/usr/var/service}/cloudhost-daemon/supervise\" ]; then sv restart cloudhost-daemon >/dev/null 2>&1; else pkill -f 'host_daemon\.py$'; fi" </dev/null >/dev/null 2>&1 &
        fi
        if echo "$changed_files" | grep -qE "^scripts/(tunnel_watchdog|run_tunnel.*)\.sh$"; then
            restart_unit "cloudhost-watchdog" 'tunnel_watchdog\.sh'
        fi
    elif [ "$name" = "nifty-analyzer" ]; then
        if echo "$changed_files" | grep -qE "^requirements\.txt$"; then
            pip_sync_requirements "$name" "$dir"
        fi
        if echo "$changed_files" | grep -qE "^(app\.py|config\.py|requirements\.txt|analysis/|data/[^/]+\.py|templates/|static/)"; then
            needs_restart=1
            restart_unit "nifty-analyzer" "^\./\.venv_linux/bin/.*gunicorn"
        fi
    elif [ "$name" = "avatar-ops" ]; then
        if echo "$changed_files" | grep -qE "^requirements\.txt$"; then
            pip_sync_requirements "$name" "$dir"
        fi
        if echo "$changed_files" | grep -qE "^(server\.py|config\.py|requirements\.txt|engine/|static/|data/queue\.json|data/avatars\.json|WEEK_.*\.md)"; then
            needs_restart=1
            restart_unit "avatar-ops" "^\./\.venv_linux/bin/python3 server\.py"
        fi
    fi

    if [ "$needs_restart" -eq 1 ]; then
        log_sync "Signalled hot-reload for $name ($before -> $after)"
        echo "$name: updated ($before -> $after, restarted)"
    else
        echo "$name: updated ($before -> $after)"
    fi
    return 0
}

main() {
    local any_fail=0
    local out_lines=""
    for spec in \
        "cloud-portal|$APPS/cloud-portal" \
        "nifty-analyzer|$APPS/nifty-analyzer" \
        "avatar-ops|$APPS/avatar-ops"; do
        local name="${spec%%|*}" dir="${spec##*|}" res rc=0
        res=$(sync_one_repo "$name" "$dir") || rc=$?
        if [ "$rc" -ne 0 ]; then any_fail=1; fi
        out_lines="${out_lines}${res}\n"
    done
    printf "%b" "$out_lines"
    return "$any_fail"
}

if [ "${SYNC_REPOS_SOURCE_ONLY:-0}" != "1" ]; then
    main "$@"
fi
