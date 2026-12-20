"""Verify HTTPS proxying with independent public and backend ports."""
import contextlib
import http.client
import http.cookiejar
import http.server
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def check_reverse_proxy(binaries):
    with tempfile.TemporaryDirectory(prefix="lemongate-proxy-") as directory, contextlib.ExitStack() as cleanup:
        root = Path(directory)
        admin, regular, password = [secrets.token_hex(24) for _ in range(3)]
        seen = []

        class Lemonade(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self.respond()

            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length", "0")))
                self.respond()

            def respond(self):
                auth = self.headers.get("Authorization")
                seen.append((self.path, auth, self.headers.get("Origin")))
                valid = auth in ("Bearer " + admin, "Bearer " + regular)
                self.send_response(200 if valid else 401)
                streaming = self.path.endswith("/chat/completions") and valid
                self.send_header("Content-Type", "text/event-stream" if streaming else "application/json")
                self.end_headers()
                if streaming:
                    for event in (b'data: {"choices":[]}\n\n', b'data: [DONE]\n\n'):
                        self.wfile.write(event)
                        self.wfile.flush()
                else:
                    self.wfile.write(b'{"data":[]}')

        def start(server):
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            cleanup.callback(thread.join, timeout=5)
            cleanup.callback(server.server_close)
            cleanup.callback(server.shutdown)

        backend = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Lemonade)
        start(backend)
        port = free_port()
        proxy_port = free_port()
        while proxy_port == port:
            proxy_port = free_port()
        public = f"https://localhost:{proxy_port}"
        direct = f"https://127.0.0.1:{port}"
        same_host = f"https://localhost:{port}"
        state = root / "state"
        for name, value in (("admin", admin), ("password", password)):
            (root / name).write_text(value)
            (root / name).chmod(0o600)
        subprocess.run([binaries[0], "init", "--state", str(state), "--origin", public,
                        "--alias", direct, "--alias", same_host, "--alias", "https://localhost", "--listen-port", str(port),
                        "--upstream", f"http://127.0.0.1:{backend.server_port}",
                        "--admin-key-file", str(root / "admin"), "--password-file", str(root / "password")],
                       check=True, capture_output=True, timeout=15)
        log = cleanup.enter_context(tempfile.TemporaryFile())
        process = subprocess.Popen([binaries[0], "run", "--state", str(state), "--authcrunch", binaries[2], "--adapter", binaries[1]], stdout=log, stderr=log)

        def stop():
            process.terminate()
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        cleanup.callback(stop)
        ca = state / "data/caddy/pki/authorities/local/root.crt"
        deadline = time.monotonic() + 20
        while not ca.exists():
            if process.poll() is not None:
                log.seek(0)
                raise AssertionError("proxy fixture runtime exited: " + log.read().decode())
            assert time.monotonic() < deadline, "CA creation timed out"
            time.sleep(0.05)
        upstream_tls = ssl.create_default_context(cafile=str(ca))
        while True:
            connection = http.client.HTTPSConnection("127.0.0.1", port, context=upstream_tls, timeout=2)
            try:
                connection.request("GET", "/ping/", headers={"Host": urllib.parse.urlsplit(direct).netloc})
                response = connection.getresponse()
                assert response.status == 200 and json.loads(response.read())["status"] == "ok"
                break
            except OSError:
                assert process.poll() is None and time.monotonic() < deadline, "backend HTTPS readiness timed out"
                time.sleep(0.05)
            finally:
                connection.close()

        class Proxy(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self.forward()

            def do_POST(self):
                self.forward()

            def forward(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                headers = dict(self.headers)
                # Exercise a proxy that does not supply usable forwarding metadata.
                headers.update({"X-Forwarded-Host": "attacker.invalid", "X-Forwarded-Proto": "http", "Forwarded": "host=attacker.invalid;proto=http"})
                connection = http.client.HTTPSConnection("127.0.0.1", port, context=upstream_tls, timeout=10)
                try:
                    connection.request(self.command, self.path, body=body, headers=headers)
                    response = connection.getresponse()
                    self.send_response(response.status)
                    for key, value in response.getheaders():
                        if key.lower() not in ("transfer-encoding", "connection"):
                            self.send_header(key, value)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.close_connection = True
                    while chunk := response.read1(65536):
                        self.wfile.write(chunk)
                        self.wfile.flush()
                finally:
                    connection.close()

        cert, key = root / "proxy.crt", root / "proxy.key"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                        "-keyout", str(key), "-out", str(cert)], check=True, capture_output=True, timeout=15)
        front_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        front_tls.load_cert_chain(cert, key)
        proxy = http.server.ThreadingHTTPServer(("127.0.0.1", proxy_port), Proxy)
        proxy.socket = front_tls.wrap_socket(proxy.socket, server_side=True)
        start(proxy)
        client_tls = ssl.create_default_context(cafile=str(ca))
        client_tls.load_verify_locations(cafile=str(cert))
        jar = http.cookiejar.CookieJar()
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(jar), urllib.request.HTTPSHandler(context=client_tls))

        def request(origin, path, form=None, headers=None):
            data = urllib.parse.urlencode(form).encode() if form is not None else None
            values = {"Origin": origin, "Referer": origin + "/auth/"}
            values.update(headers or {})
            try:
                response = opener.open(urllib.request.Request(origin + path, headers=values, data=data), timeout=10)
            except urllib.error.HTTPError as error:
                response = error
            with response:
                return response.status, response.read(), response.headers, response.url

        for origin in (public, direct, same_host):
            status, body, _, url = request(origin, "/ping/")
            assert status == 200 and json.loads(body)["status"] == "ok" and url == origin + "/ping/"
            assert request(origin, "/v1/models")[0] == 401
            assert request(origin, "/v1/models", headers={"Authorization": "Bearer wrong"})[0] == 401
            for path in ("/v1/models", "/api/v1/models", "/v1/stats", "/api/v1/stats", "/metrics"):
                assert request(origin, path, headers={"Authorization": "Bearer " + regular})[0] == 200, (origin, path)
                assert seen[-1][1] == "Bearer " + regular
            assert request(origin, "/internal/params", headers={"Authorization": "Bearer " + regular})[0] == 403
            status, body, _, url = request(origin, "/_lemongate/connect")
            assert status == 200 and url.startswith(origin + "/auth/"), ("wrong login origin", url)
        for host in ("localhost", "localhost:443"):
            connection = http.client.HTTPSConnection("127.0.0.1", port, context=upstream_tls, timeout=10)
            try:
                connection.request("GET", "/_lemongate/connect", headers={"Host": host, "Origin": "https://localhost"})
                response = connection.getresponse()
                assert response.status in (302, 303) and response.getheader("Location").startswith("https://localhost/auth/"), "default public port was rewritten to the backend port"
                response.read()
            finally:
                connection.close()
        for bad_host in ("attacker.invalid", f"localhost:{free_port()}"):
            assert request(public, "/ping/", headers={"Host": bad_host})[0] == 421
        assert request(public, "/auth/login", {"username": "admin", "realm": "local"}, {"Origin": direct})[0] == 403
        status, body, _, url = request(public, "/auth/login", {"username": "admin", "realm": "local"})
        assert status == 200 and url.startswith(public + "/auth/")
        sandbox = re.search(rb'name="sandbox_id"[^>]*value="([^"]+)"', body).group(1).decode()
        action = re.search(rb'action="([^"]+/password-auth)"', body).group(1).decode()
        status, _, _, url = request(public, action, {"secret": password, "sandbox_id": sandbox})
        assert status == 200 and url.startswith(public + "/"), ("password login escaped proxy", url)
        token = next(cookie for cookie in jar if cookie.name == "AUTHP_ACCESS_TOKEN")
        assert token.secure and not token.domain_specified and token.has_nonstandard_attr("HttpOnly")
        assert request(public, "/internal/set", {"value": "test"})[0] == 200
        assert seen[-1][1:] == ("Bearer " + admin, public)
        assert request(public, "/internal/set", {"value": "test"}, {"Origin": direct})[0] == 403
        status, body, _, _ = request(public, "/_lemongate/connection")
        assert status == 200 and json.loads(body)["fingerprint"]
        assert public.encode() in request(public, "/_lemongate/connect")[1]
        assert request(public, "/_lemongate/ca.crt")[1] == ca.read_bytes()
        for path in ("/v1/chat/completions", "/api/v1/chat/completions"):
            status, body, headers, _ = request(public, path, {"model": "fixture", "stream": "true"}, {"Authorization": "Bearer " + regular})
            assert status == 200 and headers.get_content_type() == "text/event-stream" and body.endswith(b"data: [DONE]\n\n")
        assert request(public, "/auth/logout")[0] == 200
        assert request(public, "/internal/params")[0] == 401
        print("PASS: HTTPS reverse proxy, public/listen ports, native keys, browser login/logout, origin/Host guards and streaming")


if __name__ == "__main__":
    check_reverse_proxy([os.environ[name] for name in ("LEMONGATE_BINARY_TEST", "LEMONGATE_ADAPTER_TEST", "LEMONGATE_AUTHCRUNCH_TEST")])
