#!/usr/bin/env python3
"""Exercise reviewed AuthCrunch + LemonGate binaries using synthetic loopback state.

Set LEMONGATE_AUTHCRUNCH_TEST, LEMONGATE_BINARY_TEST and LEMONGATE_ADAPTER_TEST.
No third-party Python packages, real Lemonade, GPU, keys or identity provider needed.
"""

import base64
import hashlib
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

from integration_aliases import check_aliases
from integration_reverse_proxy import check_reverse_proxy
from integration_setup import check_setup


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def main():
    binaries = [
        os.environ[name]
        for name in (
            "LEMONGATE_BINARY_TEST",
            "LEMONGATE_ADAPTER_TEST",
            "LEMONGATE_AUTHCRUNCH_TEST",
        )
    ]
    binaries = [str(Path(value).resolve(strict=True)) for value in binaries]
    with tempfile.TemporaryDirectory(prefix="lemongate-integration-") as directory:
        root = Path(directory)
        admin, regular, password = [secrets.token_hex(24) for _ in range(3)]
        seen = []

        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                auth = self.headers.get("Authorization")
                seen.append((self.path, auth, self.headers.get("Cookie")))
                self.send_response(
                    200 if auth in ("Bearer " + admin, "Bearer " + regular) else 401
                )
                self.send_header(
                    "Content-Type",
                    "text/html" if self.path == "/" else "application/json",
                )
                self.end_headers()
                if self.path == "/":
                    self.wfile.write(
                        b"<!doctype html><html><head><title>Lemonade fixture</title></head><body>Models</body></html>"
                    )
                else:
                    self.wfile.write(b'{"data":[]}')

        backend = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        backend_thread = threading.Thread(target=backend.serve_forever, daemon=True)
        backend_thread.start()
        port = free_port()
        origin = f"https://127.0.0.1:{port}"
        for name, value in [("admin", admin), ("password", password)]:
            path = root / name
            path.write_text(value)
            path.chmod(0o600)
        state = root / "state"
        subprocess.run(
            [
                binaries[0],
                "init",
                "--managed-secrets",
                "--authcrunch",
                binaries[2],
                "--state",
                str(state),
                "--origin",
                origin,
                "--username",
                "gate-owner",
                "--upstream",
                f"http://127.0.0.1:{backend.server_port}",
                "--admin-key-file",
                str(root / "admin"),
                "--password-file",
                str(root / "password"),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        saved = json.loads((state / "config.json").read_text())
        assert not saved.get("password_file") and saved["password_hash"].startswith(
            "bcrypt:14:"
        ), "file-based setup retained a plaintext browser-password reference"
        ca = state / "data/caddy/pki/authorities/local/root.crt"
        with tempfile.TemporaryFile() as log:
            process = subprocess.Popen(
                [
                    binaries[0],
                    "run",
                    "--state",
                    str(state),
                    "--authcrunch",
                    binaries[2],
                    "--adapter",
                    binaries[1],
                ],
                stdout=log,
                stderr=log,
            )
            try:
                deadline = time.monotonic() + 15
                while not ca.exists():
                    assert process.poll() is None, (
                        "runtime exited before certificate creation"
                    )
                    assert time.monotonic() < deadline, "certificate creation timed out"
                    time.sleep(0.05)
                ctx = ssl.create_default_context(cafile=str(ca))
                jar = http.cookiejar.CookieJar()
                opener = urllib.request.build_opener(
                    urllib.request.ProxyHandler({}),
                    urllib.request.HTTPCookieProcessor(jar),
                    urllib.request.HTTPSHandler(context=ctx),
                )

                def request(path, form=None, headers=None, client=opener):
                    h = {"Origin": origin, "Referer": origin + "/auth/"}
                    h.update(headers or {})
                    data = (
                        None if form is None else urllib.parse.urlencode(form).encode()
                    )
                    try:
                        response = client.open(
                            urllib.request.Request(origin + path, data=data, headers=h),
                            timeout=5,
                        )
                    except urllib.error.HTTPError as error:
                        response = error
                    with response:
                        return response.status, response.read(), response.headers

                while True:
                    try:
                        status, _, _ = request("/auth/")
                        if status == 200:
                            break
                    except (OSError, urllib.error.URLError):
                        pass
                    assert time.monotonic() < deadline, "portal startup timed out"
                    time.sleep(0.05)
                status, body, headers = request("/v1/models")
                assert (
                    status == 401 and headers.get_content_type() == "application/json"
                ), (status, headers.get_content_type())
                status, body, _ = request("/_lemongate/ca.crt")
                assert status == 200 and body == ca.read_bytes(), "public CA download failed"
                assert request(
                    "/_lemongate/ca.crt",
                    headers={"Authorization": "Bearer " + regular},
                )[0] == 200, "public CA route depended on API credentials"
                assert request("/_lemongate/ca.crt", form={})[0] == 405
                for path in ("/_lemongate/connection", "/_lemongate/connect.js"):
                    assert b"data-local-auto" in request(path)[1], path
                    assert request(
                        path, headers={"Authorization": "Bearer " + regular}
                    )[0] == 403, path
                status, body, _ = request("/auth/login")
                assert status == 200 and b"<title>LemonGate -" in body
                assert b'type="hidden" name="username" value="gate-owner"' in body
                assert b"data-local-auto" in body
                assert b"<h1" not in body and b"<h2" not in body
                for unused in (
                    b"show-qrcode",
                    b"/qrcode/",
                    b"/register/",
                    b"/forgot/",
                    b"/help/",
                ):
                    assert unused not in body, "unsupported login navigation rendered"
                logo_path = (
                    re.search(rb'<img[^>]+src="([^"]+)"', body).group(1).decode()
                )
                assert logo_path == "/auth/assets/images/lemongate.png"
                status, logo, headers = request(logo_path)
                assert status == 200 and logo.startswith(b"\x89PNG\r\n\x1a\n")
                assert headers.get_content_type() == "image/png"
                status, css, headers = request("/auth/assets/css/custom.css")
                assert status == 200 and b"--brand-primary: #ffe047" in css
                assert headers.get_content_type() == "text/css"
                assert (
                    subprocess.check_output(
                        [binaries[0], "origins", "--state", str(state)]
                    )
                    .decode()
                    .strip()
                    == origin
                )
                _, body, _ = request(
                    "/auth/login", {"username": "gate-owner", "realm": "local"}
                )
                assert b"<title>LemonGate -" in body
                assert b"<h1" not in body and b"<h2" not in body
                assert len(re.findall(rb"<button\b", body)) == 1
                assert b'type="submit"' in body
                assert b'type="reset"' not in body and b'type="text"' not in body
                sandbox = (
                    re.search(rb'name="sandbox_id"[^>]*value="([^"]+)"', body)
                    .group(1)
                    .decode()
                )
                action = (
                    re.search(rb'action="([^"]+/password-auth)"', body)
                    .group(1)
                    .decode()
                )
                status, body, _ = request(
                    action,
                    {"secret": password, "sandbox_id": sandbox},
                    {"Accept": "text/html"},
                )
                assert status == 200 and b"Lemonade fixture" in body
                assert body.count(b"/_lemongate/session.js") == 1, (
                    "login did not open proxied Lemonade"
                )
                asset_version = re.search(rb'/_lemongate/session.js\?v=([a-f0-9]{16})', body).group(1).decode()
                token = next(
                    cookie for cookie in jar if cookie.name == "AUTHP_ACCESS_TOKEN"
                )
                assert (
                    token.secure
                    and token.has_nonstandard_attr("HttpOnly")
                    and not token.domain_specified
                )
                payload = json.loads(
                    base64.urlsafe_b64decode(token.value.split(".")[1] + "===")
                )
                assert 11 * 3600 <= payload["exp"] - payload["iat"] <= 12 * 3600, (
                    "unexpected access-token lifetime"
                )
                assert (
                    token.expires is not None
                    and 11 * 3600 <= token.expires - time.time() <= 12 * 3600
                )
                second_jar = http.cookiejar.CookieJar()
                second_browser = urllib.request.build_opener(
                    urllib.request.ProxyHandler({}),
                    urllib.request.HTTPCookieProcessor(second_jar),
                    urllib.request.HTTPSHandler(context=ctx),
                )
                _, second_body, _ = request(
                    "/auth/login",
                    {"username": "gate-owner", "realm": "local"},
                    client=second_browser,
                )
                second_sandbox = (
                    re.search(rb'name="sandbox_id"[^>]*value="([^"]+)"', second_body)
                    .group(1)
                    .decode()
                )
                second_action = (
                    re.search(rb'action="([^"]+/password-auth)"', second_body)
                    .group(1)
                    .decode()
                )
                assert (
                    request(
                        second_action,
                        {"secret": password, "sandbox_id": second_sandbox},
                        client=second_browser,
                    )[0]
                    == 200
                )
                second_token = next(
                    cookie
                    for cookie in second_jar
                    if cookie.name == "AUTHP_ACCESS_TOKEN"
                )
                assert second_token.value != token.value, (
                    "browsers reused one session token"
                )
                assert request("/_lemongate/connect")[0] == 200, (
                    "second login invalidated first browser"
                )
                status, body, _ = request("/_lemongate/connect")
                assert status == 200 and admin.encode() not in body
                for asset in ("session.js", "session.css", "console.js", "connect.js"):
                    status, body, _ = request("/_lemongate/" + asset + "?v=" + asset_version)
                    assert status == 200 and body and admin.encode() not in body
                status, body, _ = request(
                    "/auth/portal?redirect_url=https://outside.invalid/",
                    headers={"Accept": "text/html"},
                )
                assert status == 200 and b"Lemonade fixture" in body
                status, certificate, headers = request("/_lemongate/ca.crt")
                assert status == 200 and certificate == ca.read_bytes()
                assert headers["Content-Disposition"] == (
                    'attachment; filename="lemongate-root.crt"'
                )
                assert headers["Cache-Control"] == "no-store"
                assert b"PRIVATE KEY" not in certificate
                status, metadata, headers = request("/_lemongate/connection")
                digest = hashlib.sha256(
                    ssl.PEM_cert_to_DER_cert(ca.read_text())
                ).hexdigest().upper()
                expected = ":".join(digest[i : i + 2] for i in range(0, len(digest), 2))
                assert status == 200 and json.loads(metadata) == {"fingerprint": expected}
                assert headers["Cache-Control"] == "no-store"
                assert (
                    request(
                        "/v1/models", headers={"Authorization": "Bearer " + regular}
                    )[0]
                    == 200
                )
                assert seen[-1][1] == "Bearer " + regular and seen[-1][2] is None
                for path in ("/api/v1/models", "/v1/stats", "/api/v1/stats", "/metrics"):
                    status, _, _ = request(
                        path, headers={"Authorization": "Bearer " + regular}
                    )
                    assert status == 200, (path, status)
                    expected_path = (
                        path.removeprefix("/api")
                        if path.startswith("/api/v1/")
                        else path
                    )
                    assert seen[-1][0] == expected_path
                    assert seen[-1][1] == "Bearer " + regular and seen[-1][2] is None
                    assert (
                        request(path, headers={"Authorization": "Bearer wrong"})[0]
                        == 401
                    )
                for path in ("/api/v1/models/test/options", "/api/v1/set_params"):
                    assert (
                        request(path, headers={"Authorization": "Bearer " + regular})[0]
                        == 403
                    )
                assert (
                    request("/v1/models", headers={"Authorization": "Bearer wrong"})[0]
                    == 401
                )
                assert (
                    request("/v1/pull", headers={"Authorization": "Bearer " + regular})[
                        0
                    ]
                    == 403
                )
                assert (
                    request(
                        "/auth/login",
                        {"username": "admin"},
                        {"Content-Type": "multipart/form-data; boundary=x"},
                    )[0]
                    == 415
                )
                for path in (
                    "/auth/profile",
                    "/auth/profile/assets/app.js",
                    "/auth/%70rofile/",
                    "/auth/operator/",
                    "/auth/documents/",
                    "/auth/api/users",
                    "/auth/register/local",
                    "/auth/forgot/local",
                    "/auth/help/local",
                    "/auth/qrcode/login.png",
                ):
                    assert request(path)[0] == 403, (
                        "unneeded portal application exposed"
                    )
                status, _, headers = request(
                    "/v1/models", headers={"Cookie": "AUTHP_ACCESS_TOKEN=forged"}
                )
                assert (
                    status == 401 and headers.get_content_type() == "application/json"
                ), (status, headers.get_content_type())
                copied = token.value
                request("/auth/logout")
                assert not any(cookie.name == "AUTHP_ACCESS_TOKEN" for cookie in jar), (
                    "logout retained access cookie"
                )
                assert (
                    request("/_lemongate/connect", client=second_browser)[0] == 200
                ), "logout invalidated a different browser"
                status, body, _ = request("/", headers={"Accept": "text/html"})
                assert status == 200 and b"data-local-auto" in body
                assert b"/_lemongate/session.js" not in body, (
                    "logged-out browser reached Lemonade"
                )
                assert request("/_lemongate/ca.crt")[1] == ca.read_bytes(), (
                    "public CA download unavailable after logout"
                )
                for path in ("/_lemongate/connection", "/_lemongate/connect.js"):
                    assert b"data-local-auto" in request(path)[1], path
                # Stateless access JWTs remain usable until expiry: this is an
                # explicit bounded limitation, not claimed immediate revocation.
                assert (
                    request(
                        "/_lemongate/connect",
                        headers={"Cookie": "AUTHP_ACCESS_TOKEN=" + copied},
                    )[0]
                    == 200
                )
                assert all(item[2] is None for item in seen)
                exported = subprocess.check_output(
                    [binaries[0], "export-ca", "--state", str(state)]
                )
                assert exported == ca.read_bytes()
                print(
                    "PASS: local login, CA trust/export, native-key separation, policy, portal guards, logout lifetime"
                )
            finally:
                process.terminate()
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                backend.shutdown()
                backend.server_close()
                backend_thread.join(timeout=5)
            log.seek(0)
            contents = log.read()
            assert all(
                secret.encode() not in contents for secret in (admin, regular, password)
            ), "secret appeared in runtime logs"

    check_reverse_proxy(binaries)
    check_aliases(binaries)
    check_setup(binaries)


if __name__ == "__main__":
    main()
