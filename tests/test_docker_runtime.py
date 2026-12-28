import os
import re
import socket
import socketserver
import stat
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENTRYPOINT = ROOT / "docker" / "entrypoint.sh"
SYSTEMCTL_MOCK = ROOT / "docker" / "bin" / "systemctl"
APT_JS = ROOT / "avian" / "frontend" / "apt.js"
DOCKERFILE = ROOT / "Dockerfile"
COMPOSE_FILE = ROOT / "docker-compose.yml"


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _xmlrpc_response(state_name: str, pid: int = 123) -> bytes:
    if state_name == "__PID__":
        body = (
            "<?xml version='1.0'?>"
            "<methodResponse><params><param><value>"
            f"<int>{pid}</int>"
            "</value></param></params></methodResponse>"
        )
    else:
        body = (
            "<?xml version='1.0'?>"
            "<methodResponse><params><param><value><struct>"
            f"<member><name>statename</name><value><string>{state_name}</string></value></member>"
            f"<member><name>pid</name><value><int>{pid}</int></value></member>"
            "</struct></value></param></params></methodResponse>"
        )
    return body.encode("utf-8")


class _FakeSupervisorHandler(socketserver.StreamRequestHandler):
    def handle(self) -> None:
        headers = {}
        while True:
            line = self.rfile.readline()
            if not line or line in (b"\r\n", b"\n"):
                break
            if b":" in line:
                key, value = line.decode("latin1").split(":", 1)
                headers[key.strip().lower()] = value.strip()
        length = int(headers.get("content-length", "0"))
        body = self.rfile.read(length).decode("utf-8", errors="replace") if length else ""
        if "supervisor.getPID" in body:
            payload = _xmlrpc_response("__PID__", pid=100)
        else:
            payload = _xmlrpc_response(self.server.fake_state, pid=42)
        response = (
            "HTTP/1.0 200 OK\r\n"
            "Content-Type: text/xml\r\n"
            f"Content-Length: {len(payload)}\r\n"
            "\r\n"
        ).encode("latin1") + payload
        self.wfile.write(response)
        self.wfile.flush()


class _FakeSupervisorServer(socketserver.UnixStreamServer):
    allow_reuse_address = True

    def __init__(self, socket_path: str):
        self.fake_state = "RUNNING"
        super().__init__(socket_path, _FakeSupervisorHandler)


class DockerRuntimeTest(unittest.TestCase):
    def test_shell_scripts_syntax_valid(self):
        for script in (ENTRYPOINT, SYSTEMCTL_MOCK):
            with self.subTest(script=str(script)):
                result = subprocess.run(
                    ["bash", "-n", str(script)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_systemctl_mock_falls_back_when_supervisor_socket_is_stale(self):
        with tempfile.TemporaryDirectory(prefix="avsock_") as tmp:
            sock_path = Path(tmp) / "supervisor.sock"
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.close()  # Leave stale socket file behind without unlinking
            self.assertTrue(sock_path.exists())

            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            _write_executable(
                bin_dir / "supervisorctl",
                "#!/usr/bin/env bash\nexit 99\n",
            )
            _write_executable(
                bin_dir / "pgrep",
                "#!/usr/bin/env bash\nexit 0\n",
            )

            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            env["SUPERVISOR_SOCK"] = str(sock_path)

            res_active = subprocess.run(
                ["bash", str(SYSTEMCTL_MOCK), "is-active", "--quiet", "php8.4-fpm.service"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_active.returncode, 0, res_active.stderr)

            res_status = subprocess.run(
                ["bash", str(SYSTEMCTL_MOCK), "status", "php8.4-fpm.service"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_status.returncode, 0, res_status.stderr)
            self.assertIn("active (running)", res_status.stdout)

            res_reload = subprocess.run(
                ["bash", str(SYSTEMCTL_MOCK), "reload", "caddy"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_reload.returncode, 0, res_reload.stderr)

    def test_systemctl_mock_uses_xmlrpc_without_supervisorctl(self):
        with tempfile.TemporaryDirectory(prefix="avsock_") as tmp:
            sock_path = Path(tmp) / "supervisor.sock"
            server = _FakeSupervisorServer(str(sock_path))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                bin_dir = Path(tmp) / "bin"
                bin_dir.mkdir()
                # Ensure supervisorctl is never invoked for is-active / status
                _write_executable(
                    bin_dir / "supervisorctl",
                    "#!/usr/bin/env bash\necho 'should not be called' >&2\nexit 99\n",
                )
                _write_executable(
                    bin_dir / "pgrep",
                    "#!/usr/bin/env bash\nexit 1\n",
                )

                env = os.environ.copy()
                env["PATH"] = f"{bin_dir}:{env['PATH']}"
                env["SUPERVISOR_SOCK"] = str(sock_path)

                server.fake_state = "RUNNING"
                res_running = subprocess.run(
                    ["bash", str(SYSTEMCTL_MOCK), "is-active", "php8.4-fpm.service"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res_running.returncode, 0, res_running.stderr)
                self.assertEqual(res_running.stdout.strip(), "active")

                res_status_running = subprocess.run(
                    ["bash", str(SYSTEMCTL_MOCK), "status", "php8.4-fpm.service"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res_status_running.returncode, 0, res_status_running.stderr)
                self.assertEqual(res_status_running.stdout.strip(), "Active: active (running)")

                server.fake_state = "FATAL"
                res_fatal = subprocess.run(
                    ["bash", str(SYSTEMCTL_MOCK), "is-active", "birdnet_analysis.service"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res_fatal.returncode, 3, res_fatal.stderr)
                self.assertEqual(res_fatal.stdout.strip(), "failed")

                res_status_fatal = subprocess.run(
                    ["bash", str(SYSTEMCTL_MOCK), "status", "birdnet_analysis.service"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res_status_fatal.returncode, 3, res_status_fatal.stderr)
                self.assertEqual(res_status_fatal.stdout.strip(), "Active: failed")

                server.fake_state = "STOPPED"
                res_stopped = subprocess.run(
                    ["bash", str(SYSTEMCTL_MOCK), "is-active", "livestream.service"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res_stopped.returncode, 3, res_stopped.stderr)
                self.assertEqual(res_stopped.stdout.strip(), "inactive")

                res_status_stopped = subprocess.run(
                    ["bash", str(SYSTEMCTL_MOCK), "status", "livestream.service"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res_status_stopped.returncode, 3, res_status_stopped.stderr)
                self.assertEqual(res_status_stopped.stdout.strip(), "Active: inactive (dead)")
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=2)

    def test_entrypoint_cleans_stale_supervisor_and_syncs_art_revision(self):
        text = ENTRYPOINT.read_text(encoding="utf-8")
        rm_pos = text.find("rm -f /var/run/supervisor.sock /var/run/supervisord.pid")
        caddy_pos = text.find("update_caddyfile.sh")
        self.assertNotEqual(rm_pos, -1)
        self.assertNotEqual(caddy_pos, -1)
        self.assertLess(rm_pos, caddy_pos)

        self.assertIn(
            'art_rev=$(cat "${my_dir}/avian/frontend/dims.json" "${my_dir}/avian/frontend/masks.json" | sha256sum | awk \'{print $1}\')',
            text,
        )
        self.assertIn('!= "$art_rev"', text)
        self.assertIn(
            "rm -f /run/php/php*.sock /run/php/avian-bundle-export-*.sock /run/php/php*.pid",
            text,
        )

    def test_dockerfile_and_compose_persist_avian_state(self):
        dockerfile = DOCKERFILE.read_text(encoding="utf-8")
        self.assertRegex(
            dockerfile,
            r'(?m)^VOLUME\s+\["/data",\s*"/var/lib/avian-visitors"\]$',
        )

        compose_text = COMPOSE_FILE.read_text(encoding="utf-8")
        try:
            import yaml
        except ImportError:
            yaml = None

        if yaml is not None:
            data = yaml.safe_load(compose_text)
            service_volumes = data["services"]["avianvisitors"]["volumes"]
            self.assertIn("avian_state:/var/lib/avian-visitors", service_volumes)
            self.assertIn("avian_state", data["volumes"])
        else:
            self.assertIn("avian_state:/var/lib/avian-visitors", compose_text)
            self.assertTrue(
                re.search(r"(?ms)^volumes:\s*\n\s+avian_state:\s*$", compose_text)
            )

    def test_frontend_system_poll_guards_against_overlap(self):
        js = APT_JS.read_text(encoding="utf-8")
        match = re.search(r"function renderAdminSystem\(\)\s*\{.*?\n  \}", js, re.S)
        self.assertIsNotNone(match)
        body = match.group(0)
        self.assertIn("var inFlight = false;", body)
        self.assertIn(
            "if (inFlight || requestView !== adminViewGeneration || adminSect !== 'system') return;",
            body,
        )
        self.assertIn("inFlight = true;", body)
        self.assertIn("inFlight = false;", body)


if __name__ == "__main__":
    unittest.main()
