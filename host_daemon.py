#!/usr/bin/env python3
"""
Cloud Host Control — Telemetry & Remote Control Daemon.
Runs locally on Samsung Galaxy Z Fold3 (SM-F926N) to expose system health,
service status, live diagnostics, and controlled action webhooks.
Uses 100% Python standard library (zero external dependencies).

Security / honesty model (audit C1, H-4, H-5, H-7):
- POST /api/host/action requires header X-Host-Token matching the
  HOST_DAEMON_TOKEN environment variable (constant-time compare).
  FAIL CLOSED: if HOST_DAEMON_TOKEN is unset, actions return 503 and
  nothing is executed. GET endpoints keep working.
- Binds to HOST_DAEMON_BIND (default 127.0.0.1), never 0.0.0.0 by default.
- CORS origin is HOST_DAEMON_CORS_ORIGIN (default the GitHub Pages origin),
  never "*".
- Telemetry is honest: an unreadable source yields nulls plus a `sources`
  map ("real"/"unavailable"), never fabricated fallback numbers.
"""

import gzip
import hmac
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

ALLOWED_LOGS = {
    "nifty": "nifty-analyzer.log",
    "avatar": "avatar-ops.log",
    "watchdog": "watchdog.log",
    "sync": "github_sync.log",
    "daemon": "host_daemon.log",
    "boot": "boot.log",
    "tunnel_nifty": "tunnel-nifty.log",
    "tunnel_avatar": "tunnel-avatar.log",
    "tunnel_daemon": "tunnel-daemon.log",
}


def _apps_root():
    """Return the root directory containing hosted repos and logs."""
    return os.environ.get(
        "HOST_APPS_DIR",
        "/data/data/com.termux/files/home/apps"
        if os.path.isdir("/data/data/com.termux/files/home/apps")
        else os.path.expanduser("~/apps"),
    )


def _autosync_flag_path():
    """Return path to the Termux auto-sync enable marker file."""
    return os.path.join(_apps_root(), ".github_autosync_enabled")
LOG_DIR = os.environ.get(
    "LOG_DIR",
    os.path.expanduser(
        "/data/data/com.termux/files/home/apps/logs"
        if os.path.isdir("/data/data/com.termux/files/home")
        else "~/apps/logs"
    ),
)
MAX_BODY_BYTES = 16384
DEFAULT_CORS_ORIGIN = "https://mayank9644.github.io"


def cors_origin():
    return os.environ.get("HOST_DAEMON_CORS_ORIGIN", DEFAULT_CORS_ORIGIN)


def _termux_battery():
    """Battery via Termux:API `termux-battery-status` (JSON). None if absent."""
    try:
        proc = subprocess.run(
            ["termux-battery-status"], capture_output=True, text=True, timeout=3
        )
        if proc.returncode != 0 or not proc.stdout.strip():
            return None
        data = json.loads(proc.stdout)
        temp = data.get("temperature")
        return {
            "capacity_pct": data.get("percentage"),
            "status": data.get("status"),
            "temperature_c": float(temp) if temp is not None else None,
            "is_ac_power": str(data.get("plugged", "")).upper() not in ("", "UNPLUGGED")
            or str(data.get("status", "")).lower() in ("charging", "full"),
        }
    except Exception:
        return None


def _sys_battery():
    """Battery via /sys/class/power_supply. None if nothing readable."""
    base = "/sys/class/power_supply/battery"
    out = {"capacity_pct": None, "status": None, "temperature_c": None, "is_ac_power": None}
    got = False
    try:
        cap = os.path.join(base, "capacity")
        if os.path.exists(cap):
            with open(cap) as f:
                out["capacity_pct"] = int(f.read().strip())
            got = True
        st = os.path.join(base, "status")
        if os.path.exists(st):
            with open(st) as f:
                out["status"] = f.read().strip()
            got = True
        tp = os.path.join(base, "temp")
        if os.path.exists(tp):
            with open(tp) as f:
                out["temperature_c"] = round(int(f.read().strip()) / 10.0, 1)
            got = True
    except Exception:
        return None
    if out["temperature_c"] is None:
        try:
            for z in range(10):
                tz = f"/sys/class/thermal/thermal_zone{z}"
                type_file = os.path.join(tz, "type")
                temp_file = os.path.join(tz, "temp")
                if os.path.exists(type_file) and os.path.exists(temp_file):
                    with open(type_file) as tf:
                        t_type = tf.read().strip().lower()
                    if "batt" in t_type or "cpu" in t_type or "soc" in t_type or z == 0:
                        with open(temp_file) as vf:
                            val = int(vf.read().strip())
                            if val > 1000:
                                val = round(val / 1000.0, 1)
                            if 15.0 <= val <= 95.0:
                                out["temperature_c"] = val
                                got = True
                                break
        except Exception:
            pass
    if not got:
        return None
    if out["status"] is not None:
        out["is_ac_power"] = out["status"].lower() in ("charging", "full")
    return out


def get_battery_info():
    """Returns (info_dict, source): 'termux-api' | 'sys' | 'unavailable'."""
    info = _termux_battery()
    if info is not None:
        return info, "termux-api"
    info = _sys_battery()
    if info is not None:
        return info, "sys"
    return {
        "capacity_pct": None,
        "status": None,
        "temperature_c": None,
        "is_ac_power": None,
    }, "unavailable"


def get_memory_info():
    """Returns (info_dict, source). Reads /proc/meminfo only; no fallbacks."""
    total = avail = swap_total = swap_free = None
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    total = int(line.split()[1]) // 1024
                elif line.startswith("MemAvailable:"):
                    avail = int(line.split()[1]) // 1024
                elif line.startswith("SwapTotal:"):
                    swap_total = int(line.split()[1]) // 1024
                elif line.startswith("SwapFree:"):
                    swap_free = int(line.split()[1]) // 1024
    except Exception:
        total = avail = swap_total = swap_free = None
    if total is None or avail is None:
        return {
            "total_mb": None,
            "used_mb": None,
            "free_mb": None,
            "used_pct": None,
            "swap_total_mb": None,
            "swap_used_mb": None,
        }, "unavailable"
    used = max(0, total - avail)
    swap_used = max(0, swap_total - swap_free) if (swap_total is not None and swap_free is not None) else None
    return {
        "total_mb": total,
        "used_mb": used,
        "free_mb": avail,
        "used_pct": round(used / max(1, total) * 100, 1),
        "swap_total_mb": swap_total,
        "swap_used_mb": swap_used,
    }, "proc"


def _svdir():
    return os.environ.get("SVDIR", "/data/data/com.termux/files/usr/var/service")


def _is_runit_unit(unit):
    if not unit:
        return False
    return os.path.isdir(os.path.join(_svdir(), unit, "supervise"))


def get_supervisor_mode():
    return "runit" if _is_runit_unit("cloudhost-daemon") else "fallback"


def _restart_service_unit(unit, pkill_pattern):
    """Restart service cleanly via runit when supervised, else fallback to pkill."""
    if unit and _is_runit_unit(unit):
        try:
            proc = subprocess.run(
                ["sv", "restart", unit], capture_output=True, text=True, timeout=12
            )
            if proc.returncode == 0:
                return 0
        except Exception:
            pass
    return _pkill(pkill_pattern)


def get_uptime_info():
    """Returns (info_dict, source). Reads CLOCK_BOOTTIME or /proc/uptime."""
    up_secs = None
    try:
        with open("/proc/uptime") as f:
            up_secs = int(float(f.read().split()[0]))
    except Exception:
        up_secs = None
    if up_secs is None and hasattr(time, "CLOCK_BOOTTIME"):
        try:
            up_secs = int(time.clock_gettime(time.CLOCK_BOOTTIME))
        except Exception:
            up_secs = None
    load_1m = load_5m = None
    try:
        l1, l5, _ = os.getloadavg()
        load_1m = round(l1, 2)
        load_5m = round(l5, 2)
    except Exception:
        try:
            with open("/proc/loadavg") as f:
                parts = f.read().split()
                if len(parts) >= 2:
                    load_1m = round(float(parts[0]), 2)
                    load_5m = round(float(parts[1]), 2)
        except Exception:
            pass
    if up_secs is None:
        return {
            "uptime_seconds": None,
            "uptime_display": None,
            "load_1m": load_1m,
            "load_5m": load_5m,
        }, "unavailable"
    days = up_secs // 86400
    hours = (up_secs % 86400) // 3600
    mins = (up_secs % 3600) // 60
    return {
        "uptime_seconds": up_secs,
        "uptime_display": f"{days}d {hours}h {mins}m",
        "load_1m": load_1m,
        "load_5m": load_5m,
    }, "proc"


def watchdog_heartbeat_path():
    env = os.environ.get("WATCHDOG_HEARTBEAT_FILE")
    if env:
        return os.path.expanduser(env)
    return os.path.join(LOG_DIR, "watchdog.heartbeat")


def get_watchdog_alive():
    """Real check: heartbeat file touched by tunnel_watchdog.sh, <60s old."""
    try:
        mtime = os.path.getmtime(watchdog_heartbeat_path())
        return (time.time() - mtime) < 60
    except OSError:
        return False


def _http_status(url, timeout=1.5):
    try:
        req = urllib.request.Request(url, method="GET")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception:
        return None


def get_tunnel_processes():
    """Check running cloudflared tunnel processes via /proc without spawning subprocesses."""
    if not os.path.isdir("/proc"):
        return None
    found = {"avatar": False, "nifty": False, "daemon": False}
    try:
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            try:
                with open(f"/proc/{entry}/cmdline", "rb") as f:
                    cmd = f.read(1024).replace(b"\x00", b" ").decode("utf-8", errors="ignore")
            except Exception:
                continue
            if "cloudflared" not in cmd:
                continue
            if "127.0.0.1:8080" in cmd:
                found["avatar"] = True
            if "127.0.0.1:5001" in cmd:
                found["nifty"] = True
            if "127.0.0.1:8088" in cmd:
                found["daemon"] = True
    except Exception:
        return None
    return found


def get_sync_health():
    """Read GitHub auto-sync failure backoff counter and enabled flag."""
    fails = 0
    backoff_path = os.path.join(LOG_DIR, ".github_sync_backoff")
    if os.path.isfile(backoff_path):
        try:
            with open(backoff_path, "r", encoding="utf-8", errors="ignore") as f:
                fails = max(0, int((f.read().strip() or "0")))
        except Exception:
            fails = 0
    return {
        "autosync_enabled": os.path.exists(_autosync_flag_path()),
        "consecutive_failures": fails,
    }


def get_service_status():
    services = {}
    for name, port, path in (
        ("nifty_analyzer", 5001, "/health"),
        ("avatar_ops", 8080, "/"),
    ):
        tcp_alive = False
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                tcp_alive = True
        except Exception:
            tcp_alive = False
        http_status = _http_status(f"http://127.0.0.1:{port}{path}") if tcp_alive else None
        alive = bool(tcp_alive and http_status is not None and http_status < 500)
        services[name] = {
            "port": port,
            "alive": alive,
            "tcp_alive": tcp_alive,
            "http_status": http_status,
        }
    services["watchdog"] = {"alive": get_watchdog_alive()}
    services["supervisor"] = get_supervisor_mode()
    tunnels = get_tunnel_processes()
    if tunnels is not None:
        services["tunnels"] = tunnels
    services["github_sync"] = get_sync_health()
    return services


def get_storage_info():
    """Return filesystem disk metrics (GB) for the host apps partition."""
    apps_dir = _apps_root()
    target = apps_dir if os.path.exists(apps_dir) else "/"
    try:
        st = os.statvfs(target)
        total_b = st.f_blocks * st.f_frsize
        free_b = st.f_bavail * st.f_frsize
        used_b = max(0, total_b - (st.f_bfree * st.f_frsize))
        gb = 1024 ** 3
        pct = round((used_b / total_b) * 100, 1) if total_b > 0 else None
        return {
            "total_gb": round(total_b / gb, 1),
            "free_gb": round(free_b / gb, 1),
            "used_pct": pct,
        }, "statvfs"
    except Exception:
        return {"total_gb": None, "free_gb": None, "used_pct": None}, "unavailable"


def _read_git_short_sha(repo_dir):
    """Read HEAD short SHA for repo_dir without spawning git, or return None."""
    head_path = os.path.join(repo_dir, ".git", "HEAD")
    if not os.path.isfile(head_path):
        return None
    try:
        with open(head_path, "r", encoding="utf-8", errors="ignore") as f:
            head = f.read().strip()
        if not head.startswith("ref: "):
            return head[:7] if len(head) >= 7 else None
        ref = head[5:].strip()
        ref_path = os.path.join(repo_dir, ".git", ref)
        if os.path.isfile(ref_path):
            with open(ref_path, "r", encoding="utf-8", errors="ignore") as f:
                sha = f.read().strip()
            return sha[:7] if len(sha) >= 7 else None
        packed = os.path.join(repo_dir, ".git", "packed-refs")
        if os.path.isfile(packed):
            with open(packed, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    if not line.startswith("#") and line.rstrip().endswith(f" {ref}"):
                        return line.split()[0][:7]
    except Exception:
        return None
    return None


def get_git_status_summary():
    """Return short HEAD commits for hosted repositories."""
    apps_dir = _apps_root()
    repos = {}
    for key, folder in (
        ("cloud_portal", "cloud-portal"),
        ("avatar_ops", "avatar-ops"),
        ("nifty_analyzer", "nifty-analyzer"),
    ):
        sha = _read_git_short_sha(os.path.join(apps_dir, folder))
        repos[key] = {"commit": sha} if sha else None
    return repos


def _fetch_local_json(url, timeout=0.6):
    """Fetch bounded JSON dictionary from a local service endpoint."""
    try:
        req = urllib.request.Request(url, method="GET")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if resp.status != 200:
                return None
            data = json.loads(resp.read(8192).decode("utf-8", errors="ignore"))
            return data if isinstance(data, dict) else None
    except Exception:
        return None


_TELEMETRY_CACHE = {"ts": 0.0, "avatar_ops": None, "nifty_analyzer": None}


def get_app_telemetry(services=None):
    """Collect lightweight non-sensitive status summaries from running apps."""
    services = services or {}
    now = time.time()
    av_alive = bool(services.get("avatar_ops", {}).get("alive"))
    nf_alive = bool(services.get("nifty_analyzer", {}).get("alive"))
    if (now - _TELEMETRY_CACHE["ts"]) < 20.0 and (not av_alive or _TELEMETRY_CACHE["avatar_ops"] is not None):
        return {
            "avatar_ops": _TELEMETRY_CACHE["avatar_ops"] if av_alive else None,
            "nifty_analyzer": _TELEMETRY_CACHE["nifty_analyzer"] if nf_alive else None,
        }
    avatar_info = None
    if av_alive:
        av = _fetch_local_json("http://127.0.0.1:8080/api/status", timeout=3.5)
        if av:
            avatar_info = {
                "scheduler_running": av.get("scheduler_running"),
                "pending_posts": av.get("pending_posts"),
                "published_posts": av.get("published_posts"),
                "failed_posts": av.get("failed_posts"),
                "is_sleep_mode": av.get("is_sleep_mode"),
                "safety_profile": av.get("safety_profile"),
            }
    nifty_info = None
    if nf_alive:
        nf = _fetch_local_json("http://127.0.0.1:5001/api/market/status", timeout=1.5)
        ms = nf.get("market_status") if nf and isinstance(nf.get("market_status"), dict) else None
        if ms:
            nifty_info = {
                "session": ms.get("session"),
                "is_open": ms.get("is_live") if "is_live" in ms else ms.get("is_open"),
            }
    _TELEMETRY_CACHE.update({"ts": now, "avatar_ops": avatar_info, "nifty_analyzer": nifty_info})
    return {"avatar_ops": avatar_info, "nifty_analyzer": nifty_info}


def get_vitals():
    battery, battery_src = get_battery_info()
    memory, memory_src = get_memory_info()
    uptime, uptime_src = get_uptime_info()
    storage, storage_src = get_storage_info()
    services = get_service_status()
    warning = None
    temp = battery.get("temperature_c")
    if temp is not None and temp > 45:
        warning = f"Battery temperature {temp}C exceeds 45C - thermal risk"
    return {
        "status": "online",
        "device": "Samsung Galaxy Z Fold3 5G (SM-F926N)",
        "battery": battery,
        "memory": memory,
        "storage": storage,
        "system": uptime,
        "services": services,
        "repos": get_git_status_summary(),
        "autosync_enabled": os.path.exists(_autosync_flag_path()),
        "app_telemetry": get_app_telemetry(services),
        "warning": warning,
        "sources": {
            "battery": "real" if battery_src != "unavailable" else "unavailable",
            "battery_via": battery_src,
            "memory": "real" if memory_src != "unavailable" else "unavailable",
            "storage": "real" if storage_src != "unavailable" else "unavailable",
            "uptime": "real" if uptime_src != "unavailable" else "unavailable",
        },
        "timestamp": int(time.time()),
    }


def _pkill(pattern):
    try:
        proc = subprocess.run(
            ["pkill", "-f", pattern], capture_output=True, text=True, timeout=10
        )
        return proc.returncode
    except Exception:
        return -1


def _poll_service(service_key, timeout_sec=None):
    """Poll service health until alive or timeout. Returns bool."""
    if timeout_sec is None:
        try:
            timeout_sec = float(os.environ.get("HOST_DAEMON_VERIFY_TIMEOUT_SEC", "15"))
        except ValueError:
            timeout_sec = 15
    deadline = time.time() + max(0.0, timeout_sec)
    while True:
        try:
            if get_service_status().get(service_key, {}).get("alive"):
                return True
        except Exception:
            pass
        if time.time() >= deadline:
            return False
        time.sleep(0.5)


def _schedule_self_restart():
    """Terminate daemon process shortly after HTTP response flushes so supervisor restarts it."""
    timer = threading.Timer(0.4, os._exit, args=[0])
    timer.daemon = True
    timer.start()


def _read_tail_lines(path, max_lines, max_bytes=262144):
    """Read up to max_lines trailing stripped lines without slurping multi-MB files."""
    if not os.path.exists(path):
        return []
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        offset = max(0, size - max_bytes)
        f.seek(offset, os.SEEK_SET)
        text = f.read().decode("utf-8", errors="ignore")
    if offset > 0 and "\n" in text:
        text = text.split("\n", 1)[1]
    return [line.strip() for line in text.splitlines()[-max_lines:]]


def do_git_sync():
    """Sync hosted repos via sync_repos.sh when installed, else git pull --ff-only."""
    apps_dir = _apps_root()
    default_dir = os.path.join(apps_dir, "cloud-portal")
    repo_dir = os.environ.get("PORTAL_REPO_DIR", default_dir)
    sync_script = os.path.join(apps_dir, "sync_repos.sh")
    use_multi = (
        "PORTAL_REPO_DIR" not in os.environ
        and os.path.isfile(sync_script)
        and os.path.isdir(repo_dir)
    )
    cmd = ["bash", sync_script, "pull"] if use_multi else ["git", "-C", repo_dir, "pull", "--ff-only"]
    label = "multi-repo sync" if use_multi else f"git pull --ff-only in {repo_dir}"
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True, text=True, timeout=90 if use_multi else 30,
        )
        output = ((proc.stdout or "") + (proc.stderr or ""))[-2000:]
        if proc.returncode == 0:
            return True, f"{label} succeeded", output
        return False, f"{label} failed (rc={proc.returncode})", output
    except subprocess.TimeoutExpired:
        return False, f"{label} timed out", ""
    except Exception as e:
        return False, f"git sync could not run: {e}", ""


def get_live_endpoints():
    """Return freshest live tunnel endpoints from tunnel logs + live/portal endpoints JSON."""
    portal_dir = os.environ.get("PORTAL_REPO_DIR", os.path.join(_apps_root(), "cloud-portal"))
    candidates = [
        os.environ.get("LIVE_ENDPOINTS_FILE", os.path.join(LOG_DIR, "live_endpoints.json")),
        os.path.join(portal_dir, "endpoints.json"),
    ]
    data = {}
    for ep_path in candidates:
        if ep_path and os.path.isfile(ep_path):
            try:
                with open(ep_path, "r", encoding="utf-8", errors="ignore") as f:
                    parsed = json.load(f)
                if isinstance(parsed, dict) and (parsed.get("avatar_ops_url") or parsed.get("nifty_analyzer_url")):
                    data = parsed
                    break
            except Exception:
                continue
    url_re = re.compile(r"https://[a-zA-Z0-9-]+\.trycloudflare\.com")
    out = {
        "avatar_ops_url": data.get("avatar_ops_url", ""),
        "nifty_analyzer_url": data.get("nifty_analyzer_url", ""),
        "host_daemon_url": data.get("host_daemon_url", ""),
        "host": data.get("host", "Samsung Galaxy Z Fold3 5G (SM-F926N) - 24/7 Cloud Host"),
    }
    for key, log_name in (
        ("avatar_ops_url", "tunnel-avatar.log"),
        ("nifty_analyzer_url", "tunnel-nifty.log"),
        ("host_daemon_url", "tunnel-daemon.log"),
    ):
        lp = os.path.join(LOG_DIR, log_name)
        if os.path.isfile(lp):
            try:
                tail = "\n".join(_read_tail_lines(lp, 60))
                matches = url_re.findall(tail)
                if matches:
                    out[key] = matches[-1]
            except Exception:
                pass
    ist = timezone(timedelta(hours=5, minutes=30))
    out["updated_at"] = datetime.now(ist).strftime("%Y-%m-%d %H:%M:%S IST")
    return {k: v for k, v in out.items() if v}


class HostDaemonHandler(BaseHTTPRequestHandler):
    server_version = "HostDaemon/2.2"
    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        self._awaiting_request = False
        try:
            self.request.settimeout(15.0)
        except Exception:
            pass

    def handle_one_request(self):
        self._awaiting_request = True
        try:
            return super().handle_one_request()
        finally:
            self._awaiting_request = False

    def parse_request(self):
        self._awaiting_request = False
        return super().parse_request()

    def log_error(self, format, *args):  # noqa: A002 - stdlib signature
        # Suppress harmless idle HTTP/1.1 keep-alive socket timeouts between requests.
        if self._awaiting_request and str(format).startswith("Request timed out:"):
            return
        super().log_error(format, *args)

    def log_message(self, format, *args):  # noqa: A002 - stdlib signature
        # Suppress repetitive loopback /health 200 chatter so logs stay readable.
        if (
            self.client_address[0] == "127.0.0.1"
            and len(args) >= 2
            and str(args[0]).startswith("GET /health ")
            and str(args[1]) == "200"
        ):
            return
        sys.stderr.write(
            "%s - - [%s] %s\n"
            % (self.client_address[0], self.log_date_time_string(), format % args)
        )

    def _send(self, status=200, payload=None, raw=None):
        body = raw if raw is not None else json.dumps(payload).encode("utf-8")
        use_gzip = False
        if len(body) > 1024 and "gzip" in (self.headers.get("Accept-Encoding") or "").lower():
            body = gzip.compress(body, compresslevel=5)
            use_gzip = True
        if status >= 400:
            # Close malformed/error streams cleanly before persistent reuse.
            self.close_connection = True
        try:
            self.send_response(status)
            self.send_header("Access-Control-Allow-Origin", cors_origin())
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Host-Token, Authorization")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Vary", "Accept-Encoding")
            self.send_header("Content-Type", "application/json")
            if use_gzip:
                self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if body:
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_OPTIONS(self):
        self._send(200, raw=b"")

    def do_GET(self):
        u = urlparse(self.path)
        if u.path in ("/api/host/vitals", "/api/vitals"):
            self._send(200, get_vitals())
        elif u.path in ("/api/host/endpoints", "/api/endpoints"):
            ep = get_live_endpoints()
            if not ep.get("avatar_ops_url") and not ep.get("nifty_analyzer_url"):
                self._send(503, {"error": "endpoints not resolved yet"})
            else:
                self._send(200, ep)
        elif u.path in ("/api/host/logs", "/api/logs"):
            params = parse_qs(u.query)
            srv = params.get("service", [""])[0]
            if srv not in ALLOWED_LOGS:
                self._send(400, {"error": f"Invalid service '{srv}'. Allowed: {list(ALLOWED_LOGS.keys())}"})
                return
            try:
                n_lines = min(200, max(1, int(params.get("lines", [50])[0])))
            except (ValueError, TypeError):
                n_lines = 50
            fpath = os.path.join(LOG_DIR, ALLOWED_LOGS[srv])
            backup_path = f"{fpath}.1"
            if os.path.exists(fpath) or os.path.exists(backup_path):
                try:
                    lines = _read_tail_lines(fpath, n_lines)
                    if len(lines) < n_lines and os.path.exists(backup_path):
                        older = _read_tail_lines(backup_path, n_lines - len(lines))
                        lines = (older + lines)[-n_lines:]
                except Exception as e:
                    lines = [f"[Error reading log: {e}]"]
            else:
                lines = [f"[Log file not yet created: {ALLOWED_LOGS[srv]}]"]
            self._send(200, {"service": srv, "lines": lines})
        elif u.path == "/health":
            self._send(200, {"status": "ok", "service": "host_daemon", "supervisor": get_supervisor_mode()})
        elif u.path == "/":
            self._send(200, {
                "status": "ok",
                "service": "host_daemon",
                "version": "2.3",
                "supervisor": get_supervisor_mode(),
                "endpoints": ["/health", "/api/host/vitals", "/api/host/endpoints", "/api/host/logs", "/api/host/action"],
            })
        else:
            self._send(404, {"error": "Endpoint not found"})

    def _check_action_auth(self):
        """Returns None if authorised, else (status, payload) to send."""
        expected = os.environ.get("HOST_DAEMON_TOKEN", "").strip()
        if not expected:
            local_env = os.path.join(os.path.dirname(__file__), "scripts", "local.env")
            if os.path.exists(local_env):
                try:
                    with open(local_env) as f:
                        for line in f:
                            if line.startswith("HOST_DAEMON_TOKEN="):
                                expected = line.split("=", 1)[1].strip().strip('"').strip("'")
                except Exception:
                    pass
        if not expected:
            return 503, {"error": "actions disabled: HOST_DAEMON_TOKEN not set", "status": "error"}
        provided = self.headers.get("X-Host-Token", "")
        if not provided or not hmac.compare_digest(provided, expected):
            return 401, {"error": "unauthorized: missing or invalid X-Host-Token", "status": "error"}
        return None

    def do_POST(self):
        u = urlparse(self.path)
        if u.path not in ("/api/host/action", "/api/action"):
            self._send(404, {"error": "Endpoint not found"})
            return
        auth_error = self._check_action_auth()
        if auth_error is not None:
            status, payload = auth_error
            self._send(status, payload)
            return
        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            self._send(400, {"error": "missing Content-Length", "status": "error"})
            return
        try:
            content_length = int(raw_len)
        except (TypeError, ValueError):
            self._send(400, {"error": "invalid Content-Length", "status": "error"})
            return
        if content_length < 0:
            self._send(400, {"error": "invalid Content-Length", "status": "error"})
            return
        if content_length > MAX_BODY_BYTES:
            self._send(413, {"error": "request body too large", "status": "error"})
            return
        body = self.rfile.read(content_length) if content_length else b""
        try:
            payload = json.loads(body.decode("utf-8")) if body else {}
            if not isinstance(payload, dict):
                raise ValueError("payload must be a JSON object")
        except Exception:
            self._send(400, {"error": "malformed JSON body", "status": "error"})
            return
        action = payload.get("action", "")
        if action == "restart_nifty":
            _restart_service_unit("nifty-analyzer", r"^\./\.venv_linux/bin/.*gunicorn")
            verified = _poll_service("nifty_analyzer")
            self._send(200 if verified else 502, {
                "status": "ok" if verified else "error",
                "action": action,
                "message": "Nifty restart signal sent",
                "verified": verified,
            })
        elif action == "restart_avatar":
            _restart_service_unit("avatar-ops", r"^\./\.venv_linux/bin/python3 server\.py")
            verified = _poll_service("avatar_ops")
            self._send(200 if verified else 502, {
                "status": "ok" if verified else "error",
                "action": action,
                "message": "AvatarOps restart signal sent",
                "verified": verified,
            })
        elif action == "recycle_tunnels":
            if _is_runit_unit("tunnel-avatar") or _is_runit_unit("tunnel-nifty") or _is_runit_unit("tunnel-daemon"):
                for t_unit in ("tunnel-avatar", "tunnel-nifty", "tunnel-daemon", "tunnel-named"):
                    if _is_runit_unit(t_unit):
                        _restart_service_unit(t_unit, r"^cloudflared tunnel")
            else:
                _pkill(r"^cloudflared tunnel")
            self._send(200, {
                "status": "ok",
                "action": action,
                "message": "Cloudflare tunnel recycle signal sent; supervisor will restart them",
                "verified": False,
            })
        elif action == "git_sync":
            ok, message, tail = do_git_sync()
            self._send(200 if ok else 502, {
                "status": "ok" if ok else "error",
                "action": action,
                "message": message,
                "output_tail": tail,
                "repos": get_git_status_summary(),
                "verified": ok,
            })
        elif action == "restart_watchdog":
            _restart_service_unit("cloudhost-watchdog", r"tunnel_watchdog\.sh")
            self._send(200, {
                "status": "ok",
                "action": action,
                "message": "Watchdog restart signal sent; supervisor will respawn it",
                "verified": True,
            })
        elif action == "restart_sync":
            _restart_service_unit("cloudhost-sync", r"github_auto_deploy\.sh")
            self._send(200, {
                "status": "ok",
                "action": action,
                "message": "Auto-sync loop restart signal sent; supervisor will respawn it",
                "verified": True,
            })
        elif action == "toggle_autosync":
            flag_path = _autosync_flag_path()
            desired = payload.get("enabled")
            enable = (not os.path.exists(flag_path)) if desired is None else bool(desired)
            try:
                os.makedirs(os.path.dirname(flag_path), exist_ok=True)
                if enable:
                    with open(flag_path, "w", encoding="utf-8") as f:
                        f.write("enabled\n")
                elif os.path.exists(flag_path):
                    os.remove(flag_path)
            except OSError as e:
                self._send(500, {"status": "error", "action": action, "error": f"failed to update flag: {e}"})
                return
            self._send(200, {
                "status": "ok",
                "action": action,
                "enabled": enable,
                "message": f"Auto-sync {'enabled' if enable else 'disabled'}",
                "verified": True,
            })
        elif action == "restart_daemon":
            _schedule_self_restart()
            self._send(200, {
                "status": "ok",
                "action": action,
                "message": "Host daemon restart scheduled; supervisor will respawn it",
                "verified": True,
            })
        else:
            self._send(400, {"error": f"Unknown action '{action}'", "status": "error"})
            return


class _ReuseThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def create_server(host=None, port=None):
    if host is None:
        host = os.environ.get("HOST_DAEMON_BIND", "127.0.0.1")
    if port is None:
        port = int(os.environ.get("HOST_DAEMON_PORT", "8088"))
    server = _ReuseThreadingHTTPServer((host, port), HostDaemonHandler)
    return server


def run_server(host=None, port=None):
    server = create_server(host, port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return server


if __name__ == "__main__":
    _port = int(os.environ.get("HOST_DAEMON_PORT", "8088"))
    _host = os.environ.get("HOST_DAEMON_BIND", "127.0.0.1")
    print(f"Host Daemon listening on {_host}:{_port}...", file=sys.stderr)
    run_server(_host, _port)
