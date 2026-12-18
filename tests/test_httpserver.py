#!/usr/bin/env python3
"""Integration tests for the x86-64 FASM HTTP server.

Builds the real server from the repository source, runs it against a temporary
document root on a free port, and exercises static files, exec/.so, PHP via
PHP-FPM, request validation, limits, timeouts, logging and shutdown.

Run with:  python3 tests/test_httpserver.py -v
or:        tests/run_tests.sh
"""

import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
FPM_SOCKETS = [
    "/run/php/php-fpm.sock",
    "/run/php/php8.4-fpm.sock",
    "/tmp/php-fpm.sock",
]


def find_fasm():
    candidates = [
        os.environ.get("FASM"),
        str(REPO.parent / "fasm2" / "fasm2"),
        str(REPO / "fasm2" / "fasm2"),
        str(Path.home() / "fasm2" / "fasm2"),
        shutil.which("fasm2"),
        shutil.which("fasm"),
    ]
    for c in candidates:
        if c and Path(c).is_file() and os.access(c, os.X_OK):
            return str(c)
    raise RuntimeError("fasm2 compiler not found (set FASM=/path/to/fasm2)")


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def unix_connectable(path):
    if not os.path.exists(path):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(0.5)
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        s.close()


class Response:
    def __init__(self, data):
        self.raw = data
        head, sep, body = data.partition(b"\r\n\r\n")
        if not sep:
            head, body = data, b""
        lines = head.split(b"\r\n") if head else []
        if not lines or not lines[0].startswith(b"HTTP/1.1 "):
            raise AssertionError("malformed HTTP response: %r" % data[:200])
        parts = lines[0].decode("latin1").split(" ", 2)
        self.status = int(parts[1])
        self.reason = parts[2] if len(parts) > 2 else ""
        self.headers = {}
        self.header_list = []
        for line in lines[1:]:
            if b":" not in line:
                continue
            k, v = line.split(b":", 1)
            k = k.decode("latin1").lower()
            v = v.decode("latin1").strip()
            self.header_list.append((k, v))
            self.headers[k] = v
        self.body = body

    def header_count(self, name):
        return sum(1 for k, _ in self.header_list if k == name.lower())

    def text(self):
        return self.body.decode("utf-8", "replace")


def raw_exchange(port, payload, timeout=5.0, recv_timeout=None):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.settimeout(recv_timeout if recv_timeout is not None else timeout)
    try:
        s.sendall(payload)
        chunks = []
        while True:
            try:
                chunk = s.recv(65536)
            except socket.timeout:
                break
            except ConnectionResetError:
                break
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        s.close()


def read_response(sock, buf=b""):
    """Read one Content-Length framed response from a persistent socket."""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(65536)
        if not chunk:
            raise AssertionError("connection closed before response headers: %r" % buf)
        buf += chunk
    head, sep, rest = buf.partition(b"\r\n\r\n")
    length = 0
    for line in head.split(b"\r\n")[1:]:
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":", 1)[1].strip())
    while len(rest) < length:
        chunk = sock.recv(65536)
        if not chunk:
            raise AssertionError("connection closed during response body")
        rest += chunk
    raw = head + sep + rest[:length]
    return Response(raw), rest[length:]


def http_request(port, method, path, headers=None, body=b"", timeout=5.0):
    lines = ["%s %s HTTP/1.1" % (method, path), "Host: localhost", "Connection: close"]
    if headers:
        for k, v in headers.items():
            lines.append("%s: %s" % (k, v))
    if body:
        lines.append("Content-Length: %d" % len(body))
    payload = ("\r\n".join(lines) + "\r\n\r\n").encode("latin1") + body
    data = raw_exchange(port, payload, timeout=timeout)
    return Response(data)


def http_get(port, path, headers=None, timeout=5.0):
    return http_request(port, "GET", path, headers=headers, timeout=timeout)


class ServerProcess:
    def __init__(self, binary, cwd, port, log_path):
        self.binary = str(binary)
        self.cwd = str(cwd)
        self.port = port
        self.log_path = Path(log_path)
        self.proc = None
        self._log_fh = None

    def start(self):
        self._log_fh = open(self.log_path, "wb")
        self.proc = subprocess.Popen(
            [self.binary],
            cwd=self.cwd,
            stdout=self._log_fh,
            stderr=self._log_fh,
        )
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(
                    "server exited early with code %s" % self.proc.returncode
                )
            try:
                s = socket.create_connection(("127.0.0.1", self.port), timeout=0.2)
                s.close()
                return self
            except OSError:
                time.sleep(0.05)
        raise RuntimeError("server did not start listening on port %d" % self.port)

    def stop(self, sig=signal.SIGTERM, timeout=5.0):
        if self.proc is None:
            return None
        if self.proc.poll() is None:
            self.proc.send_signal(sig)
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            rc = self.proc.wait()
        if self._log_fh:
            self._log_fh.close()
            self._log_fh = None
        return rc


def start_php_fpm(tmp):
    fpm_bin = None
    for cand in (
        "/usr/sbin/php-fpm8.4",
        "/usr/sbin/php-fpm",
        shutil.which("php-fpm8.4"),
        shutil.which("php-fpm"),
    ):
        if cand and Path(cand).is_file():
            fpm_bin = cand
            break
    if not fpm_bin:
        raise RuntimeError("php-fpm executable not found")

    sock = "/tmp/php-fpm.sock"
    try:
        if os.path.exists(sock) and not unix_connectable(sock):
            os.unlink(sock)
    except OSError:
        pass

    conf = tmp / "php-fpm-test.conf"
    conf.write_text(
        "[global]\n"
        "pid = %s/php-fpm-test.pid\n"
        "error_log = %s/php-fpm-test-error.log\n"
        "daemonize = no\n"
        "[www]\n"
        "listen = %s\n"
        "listen.mode = 0666\n"
        "pm = dynamic\n"
        "pm.max_children = 5\n"
        "pm.start_servers = 2\n"
        "pm.min_spare_servers = 1\n"
        "pm.max_spare_servers = 3\n"
        "catch_workers_output = yes\n" % (tmp, tmp, sock)
    )
    out = open(tmp / "php-fpm-test.out", "wb")
    proc = subprocess.Popen(
        [fpm_bin, "-y", str(conf), "-F"],
        stdout=out,
        stderr=out,
        start_new_session=True,
    )
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out.close()
            raise RuntimeError("php-fpm exited early with code %s" % proc.returncode)
        if unix_connectable(sock):
            return proc, out, sock
        time.sleep(0.05)
    raise RuntimeError("php-fpm did not start listening on %s" % sock)


class HttpServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="httpserver-tests-"))
        os.chmod(cls.tmp, 0o755)
        cls.docroot = cls.tmp / "www"
        cls.docroot.mkdir(mode=0o755)
        cls.fasm = find_fasm()

        # --- document root fixture ---
        (cls.docroot / "index.php").write_text(
            '<?php echo "ROOT-PHP " . $_SERVER["REQUEST_URI"]; ?>\n'
        )
        (cls.docroot / "index.html").write_text("<html>ROOT-HTML</html>\n")
        (cls.docroot / "style.css").write_text("body{color:red}\n")
        (cls.docroot / "app.js").write_text("console.log('hi');\n")
        (cls.docroot / "data.json").write_text('{"ok":true}\n')
        (cls.docroot / "file.txt").write_text("hello static\n")
        (cls.docroot / "image.png").write_bytes(b"\x89PNG\r\n\x1a\nDATA")
        (cls.docroot / "blob.unknownext").write_bytes(b"B" * 20)
        (cls.docroot / "big.txt").write_bytes(b"0123456789" * 10)  # 100 bytes
        (cls.docroot / "hello world.txt").write_text("SPACED")
        (cls.docroot / ".secret").write_text("SECRET")
        (cls.docroot / "sub").mkdir(mode=0o755)
        (cls.docroot / "sub" / "ok.txt").write_text("SUBOK")
        (cls.docroot / "sub" / ".hidden").write_text("HIDDEN")
        (cls.tmp / "outside.txt").write_text("OUTSIDE")
        os.symlink(str(cls.tmp / "outside.txt"), str(cls.docroot / "link-out.txt"))
        os.symlink(str(cls.docroot / "file.txt"), str(cls.docroot / "link-in.txt"))
        os.symlink(str(cls.tmp), str(cls.docroot / "link-dir"))
        os.symlink(str(cls.tmp / "missing-target"), str(cls.docroot / "broken-link"))

        (cls.docroot / "htmldir").mkdir(mode=0o755)
        (cls.docroot / "htmldir" / "index.html").write_text("SUBINDEX")
        (cls.docroot / "phpdir").mkdir(mode=0o755)
        (cls.docroot / "phpdir" / "index.php").write_text(
            '<?php echo "PHPDIR " . ($_GET["x"] ?? ""); ?>\n'
        )
        (cls.docroot / "empty").mkdir(mode=0o755)

        echo_php = (
            "<?php\n"
            'echo "METHOD=" . $_SERVER["REQUEST_METHOD"] . "\\n";\n'
            'echo "PORT=" . $_SERVER["SERVER_PORT"] . "\\n";\n'
            'echo "URI=" . $_SERVER["REQUEST_URI"] . "\\n";\n'
            'echo "QS=" . $_SERVER["QUERY_STRING"] . "\\n";\n'
            'echo "GET=" . json_encode($_GET) . "\\n";\n'
            'echo "REMOTE=" . $_SERVER["REMOTE_ADDR"] . "\\n";\n'
            'echo "UA=" . ($_SERVER["HTTP_USER_AGENT"] ?? "") . "\\n";\n'
            'echo "CUSTOM=" . ($_SERVER["HTTP_X_CUSTOM_HEADER"] ?? "") . "\\n";\n'
            'echo "PROTO=" . $_SERVER["SERVER_PROTOCOL"] . "\\n";\n'
            'echo "GATEWAY=" . $_SERVER["GATEWAY_INTERFACE"] . "\\n";\n'
            'echo "CONTENT_LENGTH=" . ($_SERVER["CONTENT_LENGTH"] ?? "") . "\\n";\n'
            'echo "CONTENT_TYPE=" . ($_SERVER["CONTENT_TYPE"] ?? "") . "\\n";\n'
            'echo "BODY=" . file_get_contents("php://input") . "\\n";\n'
        )
        (cls.docroot / "echo.php").write_text(echo_php)
        (cls.docroot / "big.php").write_text(
            "<?php echo str_repeat('x', 5000); ?>\n"
        )
        (cls.docroot / "headers.php").write_text(
            "<?php\n"
            "http_response_code(isset($_GET['404']) ? 404 : 201);\n"
            "header('Content-Type: application/json');\n"
            "header('X-Test: yes');\n"
            "header('Content-Length: 999');\n"
            "header('Connection: keep-alive');\n"
            "echo '{\"ok\":true}';\n"
        )
        (cls.docroot / "hdrlen.php").write_text(
            "<?php echo isset($_SERVER['HTTP_X_LARGE_HEADER'])"
            " ? strlen($_SERVER['HTTP_X_LARGE_HEADER']) : 'missing'; ?>\n"
        )

        for name, content in (
            ("ok", "#!/bin/sh\nprintf EXEC-OK\n"),
            ("flood", "#!/bin/sh\nprintf ABCDEFGHIJKLMNOP; sleep 5\n"),
            ("hang", "#!/bin/sh\nsleep 30\n"),
        ):
            p = cls.docroot / name
            p.write_text(content)
            p.chmod(0o755)

        # deep path > 255 bytes (tests 64-bit path length and long FastCGI records)
        cls.deep = "/".join(["abcdefghijklmnopqrst"] * 15)
        deep_dir = cls.docroot / cls.deep
        deep_dir.mkdir(parents=True)
        (deep_dir / "deep.txt").write_text("DEEP")
        (deep_dir / "echo.php").write_text(echo_php)

        # --- build real binary ---
        cls.binary = cls.tmp / "http-under-test"
        res = subprocess.run(
            [cls.fasm, "httpserver.asm", str(cls.binary)],
            cwd=str(REPO),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            raise RuntimeError(
                "build failed:\n%s\n%s"
                % (res.stdout.decode("latin1"), res.stderr.decode("latin1"))
            )

        # --- ensure PHP-FPM is reachable ---
        cls.fpm_proc = None
        cls.fpm_out = None
        cls.fpm_sock = None
        if not any(unix_connectable(p) for p in FPM_SOCKETS):
            cls.fpm_proc, cls.fpm_out, cls.fpm_sock = start_php_fpm(cls.tmp)

        # --- main server (config: custom port, docroot without trailing slash, limits) ---
        cls.main_cwd = cls.tmp / "main-cwd"
        cls.main_cwd.mkdir(mode=0o755)
        cls.port = free_port()
        (cls.main_cwd / "server.conf").write_text(
            "port=%d\n"
            "docroot=%s\n"
            "max_php_response_size=2048\n"
            "max_static_file_size=64\n"
            "max_exec_output_size=8\n"
            "max_request_body_size=1024\n" % (cls.port, cls.docroot)
        )
        cls.main_log = cls.tmp / "main-server.log"
        cls.server = ServerProcess(cls.binary, cls.main_cwd, cls.port, cls.main_log)
        cls.server.start()

    @classmethod
    def tearDownClass(cls):
        try:
            cls.server.stop()
        except Exception:
            pass
        if cls.fpm_proc is not None:
            try:
                cls.fpm_proc.terminate()
                cls.fpm_proc.wait(timeout=3)
            except Exception:
                try:
                    cls.fpm_proc.kill()
                except Exception:
                    pass
            if cls.fpm_out:
                cls.fpm_out.close()
            if cls.fpm_sock and os.path.exists(cls.fpm_sock):
                try:
                    os.unlink(cls.fpm_sock)
                except OSError:
                    pass
        shutil.rmtree(str(cls.tmp), ignore_errors=True)

    def get(self, path, headers=None, timeout=5.0):
        return http_get(self.port, path, headers=headers, timeout=timeout)

    # ------------------------------------------------------------------
    # static files / response headers
    # ------------------------------------------------------------------
    def test_01_static_file_headers_and_body(self):
        r = self.get("/index.html")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.reason, "OK")
        self.assertEqual(r.headers.get("content-type"), "text/html")
        self.assertEqual(r.headers.get("content-length"), str(len(r.body)))
        self.assertEqual(r.body, b"<html>ROOT-HTML</html>\n")
        self.assertEqual(r.header_count("content-length"), 1)
        self.assertEqual(r.headers.get("connection"), "close")

    def test_02_mime_types(self):
        cases = {
            "/style.css": "text/css",
            "/app.js": "application/javascript",
            "/data.json": "application/json",
            "/file.txt": "text/plain",
            "/image.png": "image/png",
            "/blob.unknownext": "application/octet-stream",
        }
        for path, expected in cases.items():
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 200)
                self.assertEqual(r.headers.get("content-type"), expected)
                self.assertEqual(r.headers.get("content-length"), str(len(r.body)))

    def test_03_directory_index_static(self):
        for path in ("/htmldir/", "/htmldir"):
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 200)
                self.assertEqual(r.body, b"SUBINDEX")
        r = self.get("/")
        self.assertEqual(r.status, 200)
        self.assertIn(b"ROOT-PHP", r.body)  # root has index.php

    def test_04_missing_index_and_404(self):
        r = self.get("/empty/")
        self.assertEqual(r.status, 404)
        self.assertEqual(r.reason, "Not Found")
        self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertIn(b"Not Found", r.body)

        r = self.get("/does-not-exist.txt")
        self.assertEqual(r.status, 404)
        self.assertEqual(r.reason, "Not Found")
        self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertTrue(r.body)

    def test_05_static_truncation_content_length(self):
        r = self.get("/big.txt")
        self.assertEqual(r.status, 503)
        self.assertEqual(r.reason, "Service Unavailable")
        self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertIn(b"response exceeds configured size limit", r.body)

    def test_06_query_string_stripped_for_static(self):
        r = self.get("/file.txt?foo=bar&x=1")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"hello static\n")

    # ------------------------------------------------------------------
    # security / request validation
    # ------------------------------------------------------------------
    def test_07_path_traversal_400(self):
        for path in ("/../etc/passwd", "/foo/../bar", "/.."):
            with self.subTest(path=path):
                r = http_get(self.port, path)
                self.assertEqual(r.status, 400)
                self.assertEqual(r.reason, "Bad Request")
                self.assertEqual(r.headers.get("content-type"), "text/plain")
                self.assertIn(b"Bad Request", r.body)

    def test_08_url_length_limit(self):
        # max_url_len applies to the path after the leading '/'
        r = http_get(self.port, "/" + "a" * 901)
        self.assertEqual(r.status, 400)
        self.assertEqual(r.reason, "Bad Request")

        r = http_get(self.port, "/" + "a" * 900)
        self.assertEqual(r.status, 404)

    def test_09_malformed_request_lines_400(self):
        cases = [
            b"BROKEN\r\n\r\n",
            b"GET /nospace\r\n\r\n",
            b"GET\r\n\r\n",
            b"GET /" + b"a" * 1000 + b"\r\n\r\n",
        ]
        for payload in cases:
            with self.subTest(payload=payload[:30]):
                data = raw_exchange(self.port, payload)
                r = Response(data)
                self.assertEqual(r.status, 400)
                self.assertEqual(r.reason, "Bad Request")

        # A request over the 1023-byte read buffer must not crash/overrun the
        # server. Closing with unread bytes may reset the connection, so only
        # require a 400 if a response was readable.
        big = b"GET /" + b"a" * 1500 + b" HTTP/1.1\r\nHost: x\r\n\r\n"
        data = raw_exchange(self.port, big)
        if data:
            self.assertEqual(Response(data).status, 400)
        # server still healthy
        self.assertEqual(self.get("/file.txt").status, 200)

    def test_10_method_support_and_static_405(self):
        # HEAD is supported for static files: same Content-Length, no body.
        payload = (
            b"HEAD /index.html HTTP/1.1\r\nHost: localhost\r\n"
            b"Connection: close\r\n\r\n"
        )
        r = Response(raw_exchange(self.port, payload))
        self.assertEqual(r.status, 200)
        self.assertEqual(r.reason, "OK")
        self.assertEqual(r.body, b"")
        self.assertEqual(
            r.headers.get("content-length"),
            str(len(b"<html>ROOT-HTML</html>\n")),
        )

        # Static files only accept GET/HEAD; PHP methods are tested later.
        for method in ("POST", "PUT", "DELETE", "PATCH", "OPTIONS"):
            with self.subTest(method=method):
                payload = (
                    "%s /index.html HTTP/1.1\r\nHost: localhost\r\n"
                    "Content-Length: 0\r\n\r\n" % method
                ).encode("latin1")
                r = Response(raw_exchange(self.port, payload))
                self.assertEqual(r.status, 405)
                self.assertEqual(r.reason, "Method Not Allowed")
                allow = r.headers.get("allow", "")
                self.assertIn("GET", allow)
                self.assertIn("HEAD", allow)
                self.assertEqual(r.headers.get("content-type"), "text/plain")
                self.assertIn(b"Method Not Allowed", r.body)

    def test_11_early_disconnect_sigpipe_and_empty_read(self):
        # connect and close without sending anything
        for _ in range(3):
            s = socket.create_connection(("127.0.0.1", self.port), timeout=2)
            s.close()

        # send requests then reset the connection so server writes hit EPIPE
        for _ in range(5):
            s = socket.create_connection(("127.0.0.1", self.port), timeout=2)
            s.setsockopt(
                socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
            )
            s.sendall(
                b"GET /big.txt HTTP/1.1\r\nHost: localhost\r\n"
                b"Connection: close\r\n\r\n"
            )
            s.close()

        r = self.get("/file.txt")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"hello static\n")

    def test_12_bind_failure_leaves_running_server(self):
        res = subprocess.run(
            [str(self.binary)],
            cwd=str(self.main_cwd),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn(b"bind() failed", res.stderr)
        self.assertEqual(self.get("/file.txt").status, 200)

    # ------------------------------------------------------------------
    # concurrency / timeouts
    # ------------------------------------------------------------------
    def test_13_slow_client_does_not_block_others(self):
        idle = socket.create_connection(("127.0.0.1", self.port), timeout=2)
        try:
            t0 = time.monotonic()
            r = self.get("/file.txt", timeout=2.0)
            elapsed = time.monotonic() - t0
            self.assertEqual(r.status, 200)
            self.assertLess(elapsed, 2.0)
        finally:
            idle.close()

    def test_14_concurrent_requests(self):
        def one(i):
            r = self.get("/file.txt?n=%d" % i, timeout=5.0)
            return r.status, r.body

        with ThreadPoolExecutor(max_workers=6) as pool:
            results = list(pool.map(one, range(6)))
        for status, body in results:
            self.assertEqual(status, 200)
            self.assertEqual(body, b"hello static\n")

    def test_15_client_read_timeout_closes_connection(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=2)
        s.settimeout(15)
        t0 = time.monotonic()
        try:
            data = s.recv(1024)
            elapsed = time.monotonic() - t0
        finally:
            s.close()
        self.assertEqual(data, b"")
        self.assertGreaterEqual(elapsed, 8.5)
        self.assertLessEqual(elapsed, 13.5)
        self.assertEqual(self.get("/file.txt").status, 200)

    # ------------------------------------------------------------------
    # PHP / FastCGI
    # ------------------------------------------------------------------
    def test_16_php_environment_and_header_forwarding(self):
        r = self.get(
            "/echo.php?a=1&b=2",
            headers={
                "User-Agent": "TestAgent/1.0",
                "X-Custom-Header": "hello world",
            },
        )
        self.assertEqual(r.status, 200)
        self.assertTrue(r.headers.get("content-type", "").startswith("text/html"))
        vals = {}
        for line in r.text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                vals[k] = v
        self.assertEqual(vals.get("METHOD"), "GET")
        self.assertEqual(vals.get("PORT"), str(self.port))
        self.assertEqual(vals.get("URI"), "/echo.php?a=1&b=2")
        self.assertEqual(vals.get("QS"), "a=1&b=2")
        self.assertEqual(json.loads(vals.get("GET", "{}")), {"a": "1", "b": "2"})
        self.assertEqual(vals.get("REMOTE"), "127.0.0.1")
        self.assertEqual(vals.get("UA"), "TestAgent/1.0")
        self.assertEqual(vals.get("CUSTOM"), "hello world")
        self.assertEqual(vals.get("PROTO"), "HTTP/1.1")
        self.assertEqual(vals.get("GATEWAY"), "CGI/1.1")
        self.assertEqual(vals.get("CONTENT_LENGTH"), "0")

    def test_17_php_directory_index(self):
        for path in ("/phpdir/?x=5", "/phpdir?x=5"):
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 200)
                self.assertEqual(r.body.strip(), b"PHPDIR 5")

    def test_18_deep_path_static_and_php(self):
        url = "/%s/deep.txt" % self.deep
        self.assertGreater(len(url), 255)
        r = self.get(url)
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"DEEP")

        qs = "q=" + "z" * 300
        url = "/%s/echo.php?%s" % (self.deep, qs)
        r = self.get(url)
        self.assertEqual(r.status, 200)
        vals = {}
        for line in r.text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                vals[k] = v
        self.assertEqual(vals.get("URI"), url)
        self.assertEqual(vals.get("QS"), qs)

    def test_19_php_response_size_limit_503(self):
        r = self.get("/big.php")
        self.assertEqual(r.status, 503)
        self.assertEqual(r.reason, "Service Unavailable")
        self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertIn(b"response exceeds configured size limit", r.body)

    def test_20_unreachable_fpm_502_and_index_fallback(self):
        # Build a copy of the source whose FPM socket paths point nowhere,
        # so this test does not disturb a real running PHP-FPM.
        src = self.tmp / "nofpm-src"
        src.mkdir(mode=0o755)
        for name in (
            "httpserver.asm",
            "get_url.asm",
            "get_method.asm",
            "check_space_method.asm",
            "check_space_url.asm",
        ):
            shutil.copy2(str(REPO / name), str(src / name))
        for d in ("permissions", "helper"):
            shutil.copytree(str(REPO / d), str(src / d))

        text = (src / "httpserver.asm").read_text()
        missing = [
            "/tmp/hs-test-missing-fpm-%d-1.sock" % os.getpid(),
            "/tmp/hs-test-missing-fpm-%d-2.sock" % os.getpid(),
            "/tmp/hs-test-missing-fpm-%d-3.sock" % os.getpid(),
        ]
        for m in missing:
            if os.path.exists(m):
                os.unlink(m)
        text = text.replace("/run/php/php-fpm.sock", missing[0])
        text = text.replace("/run/php/php8.4-fpm.sock", missing[1])
        text = text.replace("/tmp/php-fpm.sock", missing[2])
        (src / "httpserver.asm").write_text(text)

        nofpm_bin = self.tmp / "http-nofpm"
        res = subprocess.run(
            [self.fasm, "httpserver.asm", str(nofpm_bin)],
            cwd=str(src),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            raise RuntimeError(res.stdout.decode("latin1") + res.stderr.decode("latin1"))

        cwd = self.tmp / "nofpm-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\nmax_php_response_size=2048\n"
            "max_static_file_size=64\nmax_exec_output_size=8\n"
            % (port, self.docroot)
        )
        log = self.tmp / "nofpm-server.log"
        srv = ServerProcess(nofpm_bin, cwd, port, log)
        srv.start()
        try:
            r = http_get(port, "/echo.php")
            self.assertEqual(r.status, 502)
            self.assertEqual(r.reason, "Bad Gateway")
            self.assertEqual(r.headers.get("content-type"), "text/plain")
            self.assertEqual(
                r.body,
                b"502 Bad Gateway: PHP-FPM is not reachable.",
            )

            # direct php dir without index.html -> 502
            r = http_get(port, "/phpdir/")
            self.assertEqual(r.status, 502)

            # root with index.php + index.html falls back to index.html
            r = http_get(port, "/")
            self.assertEqual(r.status, 200)
            self.assertEqual(r.body, b"<html>ROOT-HTML</html>\n")
        finally:
            srv.stop()

        text_log = log.read_text(errors="replace")
        self.assertIn('127.0.0.1 "GET /echo.php HTTP/1.1" 502', text_log)
        self.assertIn('127.0.0.1 "GET / HTTP/1.1" 200', text_log)

    # ------------------------------------------------------------------
    # executable / shared library
    # ------------------------------------------------------------------
    def test_21_exec_success_and_output_limit(self):
        r = self.get("/ok")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertEqual(r.body, b"EXEC-OK")

        t0 = time.monotonic()
        r = self.get("/flood", timeout=5.0)
        elapsed = time.monotonic() - t0
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"ABCDEFGH")
        self.assertLess(elapsed, 2.0)
        self.assertEqual(self.get("/file.txt").status, 200)

    def test_22_exec_hang_timeout(self):
        t0 = time.monotonic()
        r = self.get("/hang", timeout=15.0)
        elapsed = time.monotonic() - t0
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"")
        self.assertGreaterEqual(elapsed, 8.5)
        self.assertLessEqual(elapsed, 13.5)
        self.assertEqual(self.get("/file.txt").status, 200)

    def test_23_shared_library_exec(self):
        gcc = shutil.which("gcc") or shutil.which("cc")
        if not gcc:
            self.skipTest("no C compiler available for the .so test")
        csrc = self.tmp / "hello_so.c"
        csrc.write_text(
            "#include <unistd.h>\n"
            "void _start(void) { const char m[] = \"SO-OK\";"
            " write(1, m, 5); _exit(0); }\n"
        )
        so_path = self.docroot / "hello.so"
        res = subprocess.run(
            [gcc, "-shared", "-fPIC", "-nostartfiles", "-o", str(so_path), str(csrc)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            self.skipTest("failed to build .so: %s" % res.stderr.decode("latin1"))
        r = self.get("/hello.so")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"SO-OK")

    # ------------------------------------------------------------------
    # logging / configuration / shutdown
    # ------------------------------------------------------------------
    def test_24_access_log_format(self):
        marker = "logcheck=24"
        r = self.get("/file.txt?" + marker)
        self.assertEqual(r.status, 200)
        expected = '127.0.0.1 "GET /file.txt?%s HTTP/1.1" 200' % marker
        deadline = time.monotonic() + 1.0
        text = ""
        while time.monotonic() < deadline:
            text = self.main_log.read_text(errors="replace")
            if expected in text:
                break
            time.sleep(0.02)
        self.assertIn(expected, text)
        for line in text.splitlines():
            if line:
                self.assertRegex(
                    line, r'^127\.0\.0\.1 "[^"]*" \d{3}$'
                )

    def test_25_graceful_shutdown_sigterm_sigint(self):
        for sig in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(sig=sig.name):
                cwd = self.tmp / ("shutdown-%s" % sig.name)
                cwd.mkdir(mode=0o755)
                port = free_port()
                (cwd / "server.conf").write_text(
                    "port=%d\ndocroot=%s\n" % (port, self.docroot)
                )
                log = cwd / "server.log"
                srv = ServerProcess(self.binary, cwd, port, log)
                srv.start()
                self.assertEqual(http_get(port, "/file.txt").status, 200)
                rc = srv.stop(sig=sig, timeout=5.0)
                self.assertEqual(rc, 0)
                time.sleep(0.1)
                with self.assertRaises(OSError):
                    socket.create_connection(("127.0.0.1", port), timeout=0.5).close()

    def test_26_config_port_and_docroot_used(self):
        # server actually listens on the configured non-default port
        self.assertNotEqual(self.port, 8080)
        self.assertEqual(self.get("/file.txt").status, 200)
        # and serves from the configured temp docroot (not /var/www/html)
        r = self.get("/index.html")
        self.assertEqual(r.body, b"<html>ROOT-HTML</html>\n")

    def test_27_no_idle_zombies(self):
        r = self.get("/file.txt")
        self.assertEqual(r.status, 200)
        pid = self.server.proc.pid
        deadline = time.monotonic() + 2.0
        states = []
        while time.monotonic() < deadline:
            states = []
            try:
                kids = Path("/proc/%d/task/%d/children" % (pid, pid)).read_text().split()
            except OSError:
                kids = []
            for k in kids:
                try:
                    stat = Path("/proc/%s/stat" % k).read_text()
                    states.append(stat.rsplit(")", 1)[1].split()[0])
                except OSError:
                    pass
            if not any(s == "Z" for s in states):
                return
            time.sleep(0.02)
        self.fail("zombie connection children remain: %r" % states)


    def test_28_fpm_timeout_504_and_bad_response_502(self):
        # Point the server at a fake Unix-socket FPM with a 1s timeout via config.
        sock_path = "/tmp/hs-fake-fpm-%d.sock" % os.getpid()
        if os.path.exists(sock_path):
            os.unlink(sock_path)

        fake_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        fake_srv.bind(sock_path)
        fake_srv.listen(5)
        first_done = threading.Event()

        def fake_fpm():
            try:
                # first request: accept, read, stall until client times out
                conn, _ = fake_srv.accept()
                conn.recv(4096)
                time.sleep(1.6)
                conn.close()
                first_done.set()
                # second request: accept and close without any FastCGI reply
                conn, _ = fake_srv.accept()
                conn.recv(4096)
                conn.close()
            finally:
                fake_srv.close()

        t = threading.Thread(target=fake_fpm, daemon=True)
        t.start()

        cwd = self.tmp / "fakefpm-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\nmax_php_response_size=2048\n"
            "max_static_file_size=64\nmax_exec_output_size=8\n"
            "fpm_socket=%s\nfpm_timeout=1\n"
            % (port, self.docroot, sock_path)
        )
        log = self.tmp / "fakefpm-server.log"
        srv = ServerProcess(self.binary, cwd, port, log)
        srv.start()
        try:
            t0 = time.monotonic()
            r = http_get(port, "/echo.php", timeout=5.0)
            elapsed = time.monotonic() - t0
            self.assertEqual(r.status, 504)
            self.assertEqual(r.reason, "Gateway Timeout")
            self.assertIn(b"did not respond in time", r.body)
            self.assertGreaterEqual(elapsed, 0.8)
            self.assertLess(elapsed, 1.4)

            self.assertTrue(first_done.wait(timeout=3.0))
            r = http_get(port, "/echo.php", timeout=5.0)
            self.assertEqual(r.status, 502)
            self.assertEqual(r.reason, "Bad Gateway")
            self.assertIn(b"invalid response", r.body)
        finally:
            srv.stop()
            try:
                os.unlink(sock_path)
            except OSError:
                pass

    def test_29_php_status_and_headers_forwarded(self):
        r = self.get("/headers.php")
        self.assertEqual(r.status, 201)
        self.assertEqual(r.reason, "Created")
        self.assertEqual(r.headers.get("content-type"), "application/json")
        self.assertEqual(r.headers.get("x-test"), "yes")
        self.assertEqual(r.headers.get("content-length"), str(len(r.body)))
        self.assertEqual(r.header_count("content-length"), 1)
        self.assertEqual(r.headers.get("connection"), "close")
        self.assertEqual(r.body, b'{"ok":true}')

        r = self.get("/headers.php?404")
        self.assertEqual(r.status, 404)
        self.assertEqual(r.reason, "Not Found")
        self.assertEqual(r.headers.get("x-test"), "yes")
        self.assertEqual(r.headers.get("content-length"), str(len(r.body)))
        self.assertEqual(r.body, b'{"ok":true}')

    def test_30_shutdown_waits_for_inflight_child(self):
        # Use a 1s client read timeout via config so the test is quick.
        cwd = self.tmp / "shutdownwait-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\nclient_timeout=1\n" % (port, self.docroot)
        )
        log = cwd / "server.log"
        srv = ServerProcess(self.binary, cwd, port, log)
        srv.start()
        try:
            # Connect without sending anything: child blocks until its 1s timeout.
            slow = socket.create_connection(("127.0.0.1", port), timeout=2)
            time.sleep(0.2)
            t0 = time.monotonic()
            srv.proc.send_signal(signal.SIGTERM)
            rc = srv.proc.wait(timeout=5.0)
            elapsed = time.monotonic() - t0
            slow.close()
            self.assertEqual(rc, 0)
            self.assertGreaterEqual(elapsed, 0.5)
            self.assertLess(elapsed, 2.5)
        finally:
            if srv.proc.poll() is None:
                srv.proc.kill()
                srv.proc.wait()
            if srv._log_fh:
                srv._log_fh.close()
                srv._log_fh = None

    def test_31_connection_cap_returns_503(self):
        src = self.tmp / "cap-src"
        src.mkdir(mode=0o755)
        for name in (
            "httpserver.asm",
            "get_url.asm",
            "get_method.asm",
            "check_space_method.asm",
            "check_space_url.asm",
        ):
            shutil.copy2(str(REPO / name), str(src / name))
        for d in ("permissions", "helper"):
            shutil.copytree(str(REPO / d), str(src / d))
        text = (src / "httpserver.asm").read_text()
        text = text.replace("max_connections = 64", "max_connections = 2")
        (src / "httpserver.asm").write_text(text)
        bin_path = self.tmp / "http-cap"
        res = subprocess.run(
            [self.fasm, "httpserver.asm", str(bin_path)],
            cwd=str(src),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            raise RuntimeError(res.stdout.decode("latin1") + res.stderr.decode("latin1"))

        cwd = self.tmp / "cap-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\n" % (port, self.docroot)
        )
        log = cwd / "server.log"
        srv = ServerProcess(bin_path, cwd, port, log)
        srv.start()
        idle = []
        try:
            # ServerProcess.start() probes the port with a short-lived
            # connection; its child can still be alive briefly. Retry until
            # both idle connections have live children.
            pid = srv.proc.pid
            live_children = 0
            for _ in range(50):
                idle = [
                    socket.create_connection(("127.0.0.1", port), timeout=2)
                    for _ in range(2)
                ]
                deadline = time.monotonic() + 0.5
                while time.monotonic() < deadline:
                    try:
                        kids = Path("/proc/%d/task/%d/children" % (pid, pid)).read_text().split()
                    except OSError:
                        kids = []
                    live_children = 0
                    for k in kids:
                        try:
                            stat = Path("/proc/%s/stat" % k).read_text()
                            if stat.rsplit(")", 1)[1].split()[0] != "Z":
                                live_children += 1
                        except OSError:
                            pass
                    if live_children >= 2:
                        break
                    time.sleep(0.02)
                if live_children >= 2:
                    break
                for s in idle:
                    s.close()
                idle = []
                time.sleep(0.05)
            self.assertGreaterEqual(live_children, 2)
            r = http_get(port, "/file.txt", timeout=5.0)
            self.assertEqual(r.status, 503)
            self.assertIn(b"too many active connections", r.body)
            for s in idle:
                s.close()
            idle = []
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline:
                r = http_get(port, "/file.txt", timeout=5.0)
                if r.status == 200:
                    break
                time.sleep(0.05)
            self.assertEqual(r.status, 200)
        finally:
            for s in idle:
                s.close()
            srv.stop()

    def test_32_fragmented_request_and_large_header(self):
        # Send the request in tiny pieces with pauses between them.
        payload = (
            b"GET /file.txt HTTP/1.1\r\nHost: localhost\r\n"
            b"Connection: close\r\n\r\n"
        )
        s = socket.create_connection(("127.0.0.1", self.port), timeout=3)
        try:
            for i in range(0, len(payload), 7):
                s.sendall(payload[i : i + 7])
                time.sleep(0.005)
            chunks = []
            s.settimeout(3)
            while True:
                try:
                    c = s.recv(4096)
                except socket.timeout:
                    break
                if not c:
                    break
                chunks.append(c)
        finally:
            s.close()
        r = Response(b"".join(chunks))
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"hello static\n")

        # A header larger than the old 1023-byte request buffer is read and
        # forwarded to PHP intact.
        big = "a" * 2000
        r = self.get("/hdrlen.php", headers={"X-Large-Header": big})
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body.strip(), b"2000")

    def test_33_config_exec_timeout(self):
        cwd = self.tmp / "exectimeout-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\nexec_timeout=500\n" % (port, self.docroot)
        )
        log = cwd / "server.log"
        srv = ServerProcess(self.binary, cwd, port, log)
        srv.start()
        try:
            t0 = time.monotonic()
            r = http_get(port, "/hang", timeout=5.0)
            elapsed = time.monotonic() - t0
            self.assertEqual(r.status, 200)
            self.assertEqual(r.body, b"")
            self.assertGreaterEqual(elapsed, 0.4)
            self.assertLess(elapsed, 2.0)
            self.assertEqual(http_get(port, "/file.txt", timeout=5.0).status, 200)
        finally:
            srv.stop()

    # ------------------------------------------------------------------
    # Phase 1: strict parsing, HTTP methods/bodies, paths, keep-alive
    # ------------------------------------------------------------------
    def test_34_strict_parser_and_smuggling_defenses(self):
        bad = [
            b"GET /file.txt HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            b"POST /echo.php HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n",
            b"POST /echo.php HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip\r\nConnection: close\r\n\r\n",
            b"POST /echo.php HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: a\r\nX-Test: one\r\n two\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: a\r\nBad Header: x\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: a\r\nNoColon\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: a\r\nContent-Length: abc\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/1.1\r\nHost: a/b\r\nConnection: close\r\n\r\n",
            b"GET /file.txt http/1.1\r\nHost: a\r\nConnection: close\r\n\r\n",
            b"get /file.txt HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n",
            b"GET /file.txt HTTP/2.0\r\nHost: a\r\nConnection: close\r\n\r\n",
        ]
        for payload in bad:
            with self.subTest(payload=payload[:50]):
                r = Response(raw_exchange(self.port, payload))
                self.assertEqual(r.status, 400)
                self.assertEqual(r.reason, "Bad Request")
                self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertEqual(self.get("/file.txt").status, 200)

    def test_35_host_validation_and_http10(self):
        for host in ("localhost", "example.com:8080", "[::1]:8080"):
            with self.subTest(host=host):
                payload = (
                    "GET /file.txt HTTP/1.1\r\nHost: %s\r\n"
                    "Connection: close\r\n\r\n" % host
                ).encode("latin1")
                r = Response(raw_exchange(self.port, payload))
                self.assertEqual(r.status, 200)
                self.assertEqual(r.body, b"hello static\n")

        # HTTP/1.0 does not require Host and closes by default.
        r = Response(
            raw_exchange(self.port, b"GET /file.txt HTTP/1.0\r\n\r\n")
        )
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"hello static\n")
        self.assertEqual(r.headers.get("connection"), "close")

        # HTTP/1.0 with explicit keep-alive stays open across requests.
        s = socket.create_connection(("127.0.0.1", self.port), timeout=3)
        try:
            s.sendall(
                b"GET /file.txt HTTP/1.0\r\nHost: localhost\r\n"
                b"Connection: keep-alive\r\n\r\n"
            )
            r1, rem = read_response(s)
            self.assertEqual(r1.status, 200)
            self.assertEqual(r1.headers.get("connection"), "keep-alive")
            s.sendall(
                b"GET /index.html HTTP/1.0\r\nHost: localhost\r\n"
                b"Connection: close\r\n\r\n"
            )
            r2, rem = read_response(s, rem)
            self.assertEqual(r2.status, 200)
            self.assertEqual(r2.body, b"<html>ROOT-HTML</html>\n")
            self.assertEqual(r2.headers.get("connection"), "close")
        finally:
            s.close()

    def test_36_percent_decoding_and_path_normalization(self):
        ok = [
            ("/%66ile.txt", b"hello static\n"),
            ("/hello%20world.txt", b"SPACED"),
            ("/./file.txt", b"hello static\n"),
            ("//file.txt", b"hello static\n"),
            ("/sub//./ok.txt", b"SUBOK"),
        ]
        for path, body in ok:
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 200)
                self.assertEqual(r.body, body)

        bad = [
            "/%2e%2e/etc/passwd",
            "/%2e%2e%2fetc%2fpasswd",
            "/foo/../file.txt",
            "/..",
            "/%ZZ",
            "/%0",
            "/%00",
            "/%0d",
            "/%5cfile.txt",
            "/file.txt%00",
            "/..%2fetc/passwd",
        ]
        for path in bad:
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 400)
                self.assertEqual(r.reason, "Bad Request")

        forbidden = [
            "/.secret",
            "/%2esecret",
            "/sub/.hidden",
            "/sub/%2ehidden",
            "/.secret?x=1",
        ]
        for path in forbidden:
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 403)
                self.assertEqual(r.reason, "Forbidden")

    def test_37_symlink_protection(self):
        for path in (
            "/link-out.txt",
            "/link-in.txt",
            "/link-dir",
            "/link-dir/outside.txt",
            "/broken-link",
        ):
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, 403)
                self.assertEqual(r.reason, "Forbidden")
        self.assertEqual(self.get("/file.txt").body, b"hello static\n")

    def test_38_methods_request_bodies_and_head_php(self):
        def kv(r):
            vals = {}
            for line in r.text().splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    vals[k] = v
            return vals

        body = b"a=1&b=2"
        r = http_request(
            self.port,
            "POST",
            "/echo.php?x=1",
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            body=body,
        )
        self.assertEqual(r.status, 200)
        vals = kv(r)
        self.assertEqual(vals.get("METHOD"), "POST")
        self.assertEqual(vals.get("URI"), "/echo.php?x=1")
        self.assertEqual(vals.get("QS"), "x=1")
        self.assertEqual(vals.get("CONTENT_LENGTH"), "7")
        self.assertEqual(
            vals.get("CONTENT_TYPE"), "application/x-www-form-urlencoded"
        )
        self.assertEqual(vals.get("BODY"), "a=1&b=2")

        for method in ("PUT", "PATCH", "DELETE"):
            with self.subTest(method=method):
                r = http_request(
                    self.port,
                    method,
                    "/echo.php",
                    headers={"Content-Type": "text/plain"},
                    body=b"payload",
                )
                self.assertEqual(r.status, 200)
                vals = kv(r)
                self.assertEqual(vals.get("METHOD"), method)
                self.assertEqual(vals.get("CONTENT_LENGTH"), "7")
                self.assertEqual(vals.get("CONTENT_TYPE"), "text/plain")
                self.assertEqual(vals.get("BODY"), "payload")

        chunked = (
            b"POST /echo.php HTTP/1.1\r\nHost: localhost\r\n"
            b"Transfer-Encoding: chunked\r\nContent-Type: text/plain\r\n"
            b"Connection: close\r\n\r\n"
            b"5;ext=1\r\nhello\r\n6\r\n world\r\n"
            b"0\r\nX-Trailer: yes\r\n\r\n"
        )
        r = Response(raw_exchange(self.port, chunked))
        self.assertEqual(r.status, 200)
        vals = kv(r)
        self.assertEqual(vals.get("METHOD"), "POST")
        self.assertEqual(vals.get("CONTENT_LENGTH"), "11")
        self.assertEqual(vals.get("CONTENT_TYPE"), "text/plain")
        self.assertEqual(vals.get("BODY"), "hello world")

        # HEAD static returns headers/Content-Length with no body.
        payload = (
            b"HEAD /file.txt HTTP/1.1\r\nHost: localhost\r\n"
            b"Connection: close\r\n\r\n"
        )
        r = Response(raw_exchange(self.port, payload))
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"")
        self.assertEqual(
            r.headers.get("content-length"), str(len(b"hello static\n"))
        )

        # HEAD PHP runs the script but sends no body; Content-Length matches GET.
        get_php = self.get("/echo.php")
        self.assertEqual(get_php.status, 200)
        payload = (
            b"HEAD /echo.php HTTP/1.1\r\nHost: localhost\r\n"
            b"Connection: close\r\n\r\n"
        )
        r = Response(raw_exchange(self.port, payload))
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, b"")
        self.assertEqual(
            r.headers.get("content-length"),
            get_php.headers.get("content-length"),
        )
        self.assertTrue(r.headers.get("content-type", "").startswith("text/html"))
        self.assertEqual(self.get("/file.txt").status, 200)

    def test_39_request_body_size_limit_413(self):
        ok_body = b"x" * 1024
        r = http_request(self.port, "POST", "/echo.php", body=ok_body)
        self.assertEqual(r.status, 200)
        vals = {}
        for line in r.text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                vals[k] = v
        self.assertEqual(vals.get("CONTENT_LENGTH"), "1024")
        self.assertEqual(vals.get("BODY"), "x" * 1024)

        big_body = b"x" * 1025
        r = http_request(self.port, "POST", "/echo.php", body=big_body)
        self.assertEqual(r.status, 413)
        self.assertEqual(r.reason, "Payload Too Large")
        self.assertEqual(r.headers.get("content-type"), "text/plain")
        self.assertEqual(r.headers.get("connection"), "close")
        self.assertIn(b"Payload Too Large", r.body)

        chunked = (
            b"POST /echo.php HTTP/1.1\r\nHost: localhost\r\n"
            b"Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            b"401\r\n" + big_body + b"\r\n0\r\n\r\n"
        )
        r = Response(raw_exchange(self.port, chunked))
        self.assertEqual(r.status, 413)
        self.assertEqual(r.reason, "Payload Too Large")

    def test_40_keepalive_sequential_pipelined_and_body(self):
        # Sequential keep-alive requests on one socket.
        s = socket.create_connection(("127.0.0.1", self.port), timeout=3)
        try:
            s.sendall(b"GET /file.txt HTTP/1.1\r\nHost: localhost\r\n\r\n")
            r1, rem = read_response(s)
            self.assertEqual(r1.status, 200)
            self.assertEqual(r1.body, b"hello static\n")
            self.assertEqual(r1.headers.get("connection"), "keep-alive")

            s.sendall(b"GET /index.html HTTP/1.1\r\nHost: localhost\r\n\r\n")
            r2, rem = read_response(s, rem)
            self.assertEqual(r2.status, 200)
            self.assertEqual(r2.body, b"<html>ROOT-HTML</html>\n")
            self.assertEqual(r2.headers.get("connection"), "keep-alive")

            s.sendall(
                b"GET /style.css HTTP/1.1\r\nHost: localhost\r\n"
                b"Connection: close\r\n\r\n"
            )
            r3, rem = read_response(s, rem)
            self.assertEqual(r3.status, 200)
            self.assertEqual(r3.body, b"body{color:red}\n")
            self.assertEqual(r3.headers.get("connection"), "close")
            self.assertEqual(rem, b"")
            try:
                self.assertEqual(s.recv(1), b"")
            except ConnectionResetError:
                pass
        finally:
            s.close()

        # Pipelined POST with body followed by a static GET in one write.
        s = socket.create_connection(("127.0.0.1", self.port), timeout=3)
        try:
            payload = (
                b"POST /echo.php HTTP/1.1\r\nHost: localhost\r\n"
                b"Content-Length: 5\r\n\r\nhello"
                b"GET /file.txt HTTP/1.1\r\nHost: localhost\r\n"
                b"Connection: close\r\n\r\n"
            )
            s.sendall(payload)
            r1, rem = read_response(s)
            self.assertEqual(r1.status, 200)
            self.assertIn(b"BODY=hello\n", r1.body)
            self.assertEqual(r1.headers.get("connection"), "keep-alive")
            r2, rem = read_response(s, rem)
            self.assertEqual(r2.status, 200)
            self.assertEqual(r2.body, b"hello static\n")
            self.assertEqual(r2.headers.get("connection"), "close")
            self.assertEqual(rem, b"")
        finally:
            s.close()

    def test_41_keepalive_idle_timeout(self):
        cwd = self.tmp / "idle-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\nclient_timeout=1\n" % (port, self.docroot)
        )
        srv = ServerProcess(self.binary, cwd, port, cwd / "server.log")
        srv.start()
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=3)
            s.settimeout(5)
            try:
                s.sendall(b"GET /file.txt HTTP/1.1\r\nHost: localhost\r\n\r\n")
                r, rem = read_response(s)
                self.assertEqual(r.status, 200)
                self.assertEqual(r.headers.get("connection"), "keep-alive")
                t0 = time.monotonic()
                data = s.recv(1024)
                elapsed = time.monotonic() - t0
                self.assertEqual(data, b"")
                self.assertGreaterEqual(elapsed, 0.5)
                self.assertLessEqual(elapsed, 4.0)
            finally:
                s.close()
        finally:
            srv.stop()

    def test_42_security_headers_and_header_size_limit(self):
        for path, status in (
            ("/file.txt", 200),
            ("/echo.php", 200),
            ("/missing", 404),
            ("/.secret", 403),
        ):
            with self.subTest(path=path):
                r = self.get(path)
                self.assertEqual(r.status, status)
                self.assertEqual(r.headers.get("x-content-type-options"), "nosniff")
                self.assertEqual(r.headers.get("x-frame-options"), "DENY")
                self.assertEqual(r.headers.get("referrer-policy"), "no-referrer")
                self.assertIn(
                    "default-src 'self'",
                    r.headers.get("content-security-policy", ""),
                )

        cwd = self.tmp / "hdrlimit-cwd"
        cwd.mkdir(mode=0o755)
        port = free_port()
        (cwd / "server.conf").write_text(
            "port=%d\ndocroot=%s\nmax_request_header_size=200\n"
            % (port, self.docroot)
        )
        srv = ServerProcess(self.binary, cwd, port, cwd / "server.log")
        srv.start()
        try:
            self.assertEqual(http_get(port, "/file.txt").status, 200)
            big = (
                b"GET /file.txt HTTP/1.1\r\nHost: localhost\r\n"
                b"X-Pad: " + b"a" * 300 + b"\r\nConnection: close\r\n\r\n"
            )
            r = Response(raw_exchange(port, big))
            self.assertEqual(r.status, 400)
            self.assertEqual(http_get(port, "/file.txt").status, 200)
        finally:
            srv.stop()


if __name__ == "__main__":
    unittest.main(verbosity=2)
