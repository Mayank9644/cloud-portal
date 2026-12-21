"""C3 regression test for scripts/tunnel_watchdog.sh probe_status_code.

The audit bug: a failed curl produced "000000" (curl's own 000 plus
`|| echo 000`), which the watchdog then treated as healthy.
These tests source the watchdog with WATCHDOG_SOURCE_ONLY=1 (so the main
loop does not run) and call the real probe function from bash.
"""
import http.server
import os
import subprocess
import threading
import unittest

REPO = os.path.dirname(os.path.abspath(__file__))
WATCHDOG = os.path.join(REPO, "scripts", "tunnel_watchdog.sh")


def probe(url):
    env = dict(os.environ)
    env["WATCHDOG_SOURCE_ONLY"] = "1"
    script = f'source "{WATCHDOG}" >/dev/null 2>&1; probe_status_code "{url}"'
    out = subprocess.run(
        ["bash", "-c", script], capture_output=True, text=True, timeout=30, env=env
    )
    return out.stdout.strip()


class StatusHandler(http.server.BaseHTTPRequestHandler):
    code = 200

    def do_GET(self):
        self.send_response(self.code)
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, *args):
        pass


class TestWatchdogProbe(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.servers = {}
        for name, code in (("ok", 200), ("err", 500)):
            handler = type(f"H{code}", (StatusHandler,), {"code": code})
            srv = http.server.HTTPServer(("127.0.0.1", 0), handler)
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            cls.servers[name] = srv

    @classmethod
    def tearDownClass(cls):
        for srv in cls.servers.values():
            srv.shutdown()
            srv.server_close()

    def test_dead_port_is_exactly_000(self):
        # A port nothing listens on: curl fails outright.
        code = probe("http://127.0.0.1:9/")  # port 9 discard, closed in practice
        if code != "000":
            # Fallback dead port: bind then close to get a free port number.
            import socket
            s = socket.socket()
            s.bind(("127.0.0.1", 0))
            dead = s.getsockname()[1]
            s.close()
            code = probe(f"http://127.0.0.1:{dead}/")
        self.assertEqual(code, "000")  # NOT "000000" (the C3 bug)

    def test_http_200(self):
        port = self.servers["ok"].server_address[1]
        self.assertEqual(probe(f"http://127.0.0.1:{port}/"), "200")

    def test_http_500(self):
        port = self.servers["err"].server_address[1]
        self.assertEqual(probe(f"http://127.0.0.1:{port}/"), "500")

    def test_rotate_one_preserves_inode_and_creates_backup(self):
        import tempfile
        with tempfile.TemporaryDirectory() as td:
            log_path = os.path.join(td, "sample.log")
            with open(log_path, "wb") as f:
                f.write(b"x" * (5 * 1024 * 1024 + 5000))
            inode_before = os.stat(log_path).st_ino
            script = f'source "{WATCHDOG}" >/dev/null 2>&1; rotate_one "{log_path}"'
            env = dict(os.environ, WATCHDOG_SOURCE_ONLY="1")
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, timeout=15)
            self.assertEqual(res.returncode, 0, res.stderr)
            inode_after = os.stat(log_path).st_ino
            self.assertEqual(inode_before, inode_after)
            self.assertEqual(os.path.getsize(log_path), 0)
            self.assertTrue(os.path.exists(log_path + ".1"))
            self.assertEqual(os.path.getsize(log_path + ".1"), 2097152)

    def test_watchdog_monitors_daemon_tunnel(self):
        with open(WATCHDOG, "r", encoding="utf-8") as f:
            src = f.read()
        self.assertIn("daemon", src)
        self.assertIn("8088", src)
        self.assertIn("^cloudflared tunnel.*127\\.0\\.0\\.1:", src)

    def test_portal_lock_acquire_and_stale_recovery(self):
        import tempfile, time
        with tempfile.TemporaryDirectory() as td:
            lock_dir = os.path.join(td, ".portal_git.lock")
            os.mkdir(lock_dir)
            old = time.time() - 180
            os.utime(lock_dir, (old, old))
            script = f'LOG_DIR="{td}" WATCHDOG_SOURCE_ONLY=1 source "{WATCHDOG}" >/dev/null 2>&1; acquire_portal_lock && echo ACQUIRED && release_portal_lock'
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=10)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "ACQUIRED")
            self.assertFalse(os.path.exists(lock_dir))

    def test_log_tail_since_start_ignores_stale_disconnects(self):
        import tempfile
        with tempfile.TemporaryDirectory() as td:
            lp = os.path.join(td, "tunnel-avatar.log")
            with open(lp, "w", encoding="utf-8") as f:
                f.write(
                    "[Sun] Starting tunnel-avatar\n"
                    "ERR connection with edge closed\n"
                    "[Mon] Starting tunnel-avatar (127.0.0.1:8080)...\n"
                    "INF Registered tunnel connection connIndex=0\n"
                )
            script = f'WATCHDOG_SOURCE_ONLY=1 source "{WATCHDOG}" >/dev/null 2>&1; log_tail_since_start "{lp}"'
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=10)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("Registered tunnel connection", res.stdout)
            self.assertNotIn("connection with edge closed", res.stdout)

    def test_publish_endpoints_uses_single_commit_orphan_branch(self):
        import tempfile
        with tempfile.TemporaryDirectory() as td:
            bare_remote = os.path.join(td, "remote.git")
            portal_dir = os.path.join(td, "portal")
            ep_repo = os.path.join(td, "ep_repo")
            log_dir = os.path.join(td, "logs")
            os.makedirs(log_dir)

            subprocess.run(["git", "init", "--bare", "-q", bare_remote], check=True)
            subprocess.run(["git", "clone", "-q", bare_remote, portal_dir], check=True)
            subprocess.run(["git", "-C", portal_dir, "config", "user.name", "Test"], check=True)
            subprocess.run(["git", "-C", portal_dir, "config", "user.email", "t@example.com"], check=True)
            with open(os.path.join(portal_dir, "endpoints.json"), "w") as f:
                f.write('{"avatar_ops_url":"https://init.trycloudflare.com"}\n')
            subprocess.run(["git", "-C", portal_dir, "add", "endpoints.json"], check=True)
            subprocess.run(["git", "-C", portal_dir, "commit", "-m", "init", "-q"], check=True)
            subprocess.run(["git", "-C", portal_dir, "branch", "-M", "main"], check=True)
            subprocess.run(["git", "-C", portal_dir, "push", "-q", "origin", "main"], check=True)
            main_sha_before = subprocess.check_output(["git", "-C", portal_dir, "rev-parse", "HEAD"], text=True).strip()

            env = dict(
                os.environ,
                WATCHDOG_SOURCE_ONLY="1",
                PORTAL_DIR=portal_dir,
                LOG_DIR=log_dir,
                ENDPOINTS_REPO_DIR=ep_repo,
                ENDPOINTS_BRANCH="endpoints",
            )
            script = (
                f'source "{WATCHDOG}" >/dev/null 2>&1; '
                f'publish_endpoints "https://av1.trycloudflare.com" "https://nf1.trycloudflare.com" "https://dm1.trycloudflare.com" && '
                f'publish_endpoints "https://av2.trycloudflare.com" "https://nf2.trycloudflare.com" "https://dm2.trycloudflare.com"'
            )
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, timeout=30)
            self.assertEqual(res.returncode, 0, res.stderr)

            # main stays completely untouched; endpoints branch holds exactly 1 commit with latest URLs.
            main_sha_after = subprocess.check_output(["git", "-C", portal_dir, "rev-parse", "HEAD"], text=True).strip()
            self.assertEqual(main_sha_before, main_sha_after)
            status_out = subprocess.check_output(["git", "-C", portal_dir, "status", "--porcelain"], text=True).strip()
            self.assertEqual(status_out, "")

            ep_count = subprocess.check_output(
                ["git", "--git-dir", bare_remote, "rev-list", "--count", "endpoints"], text=True
            ).strip()
            self.assertEqual(ep_count, "1")
            ep_blob = subprocess.check_output(
                ["git", "--git-dir", bare_remote, "show", "endpoints:endpoints.json"], text=True
            )
            self.assertIn("https://av2.trycloudflare.com", ep_blob)
            self.assertIn("https://dm2.trycloudflare.com", ep_blob)


if __name__ == "__main__":
    unittest.main()
