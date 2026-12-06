#!/data/data/com.termux/files/usr/bin/bash
# Battery-aware GitHub auto-deploy: pulls portal, Nifty Analyzer, and AvatarOps
# via scripts/sync_repos.sh ONLY when `.github_autosync_enabled` is present.
# Backs off cleanly on errors instead of spinning.
set -u
export PATH=/data/data/com.termux/files/usr/bin:${PATH:-}

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
APPS="${APPS:-$HOME_DIR/apps}"
LOG_DIR="${LOG_DIR:-$APPS/logs}"
PORTAL_DIR="${PORTAL_DIR:-$APPS/cloud-portal}"
mkdir -p "$LOG_DIR"

INTERVAL="${GITHUB_SYNC_INTERVAL:-300}"
FAIL_FILE="$LOG_DIR/.github_sync_backoff"
FLAG_FILE="$APPS/.github_autosync_enabled"
SYNC_HELPER="$PORTAL_DIR/scripts/sync_repos.sh"
if [ ! -f "$SYNC_HELPER" ]; then
    SYNC_HELPER="$APPS/sync_repos.sh"
fi

log_msg() { echo "[$(date)] [github-sync] $*" >> "$LOG_DIR/github_sync.log"; }

backoff_sleep() {
    local fails=0
    if [ -f "$FAIL_FILE" ]; then fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0); fi
    fails=$((fails + 1)); echo "$fails" > "$FAIL_FILE"
    local delay=$((60 * fails)); if [ "$delay" -gt 900 ]; then delay=900; fi
    log_msg "failure #$fails; backing off ${delay}s"
    sleep "$delay"
}

if [ ! -f "$FLAG_FILE" ]; then
    # Battery Saver mode: do zero git/network polling when auto-sync is OFF
    sleep 30
    exit 0
fi

if [ ! -f "$SYNC_HELPER" ]; then
    log_msg "ERROR: sync_repos.sh not found at $SYNC_HELPER"
    backoff_sleep
    exit 1
fi

out=$(bash "$SYNC_HELPER" 2>&1)
rc=$?
if [ -n "$out" ]; then
    while IFS= read -r line; do
        [ -n "$line" ] && log_msg "$line"
    done <<< "$out"
fi

if [ "$rc" -ne 0 ]; then
    backoff_sleep
    exit 1
fi

echo 0 > "$FAIL_FILE"
sleep "$INTERVAL"
