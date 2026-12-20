"""Exercise terminal setup, state retention and password rotation with AuthCrunch."""

import contextlib
import copy
import errno
import http.cookiejar
import http.server
import json
import os
import pty
import re
import secrets
import select
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path


class TerminalSetup:
    """Give init a controlling terminal and keep its transcript private."""

    def __init__(self, args):
        self.master, slave = pty.openpty()
        self.initial = termios.tcgetattr(self.master)
        self.transcript = bytearray()
        self.cursor = 0
        self.secrets = []
        # A tiny first-party wrapper attaches the already-created terminal after
        # Popen safely creates the session; no preexec_fn runs amid HTTP threads.
        wrapper = (
            "import fcntl,os,sys,termios; "
            "fcntl.ioctl(0,termios.TIOCSCTTY,0); "
            "os.execv(sys.argv[1],sys.argv[1:])"
        )
        try:
            self.process = subprocess.Popen(
                [sys.executable, "-c", wrapper, *args],
                stdin=slave,
                stdout=slave,
                stderr=slave,
                start_new_session=True,
            )
        finally:
            os.close(slave)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGTERM)
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(self.process.pid, signal.SIGKILL)
                self.process.wait(timeout=5)
        os.close(self.master)

    def read(self, timeout=0.1):
        if not select.select([self.master], [], [], timeout)[0]:
            return False
        try:
            chunk = os.read(self.master, 65536)
        except OSError as error:
            if error.errno == errno.EIO:
                return False
            raise
        self.transcript.extend(chunk)
        return bool(chunk)

    def expect(self, marker, timeout=25):
        deadline = time.monotonic() + timeout
        while True:
            offset = self.transcript.find(marker, self.cursor)
            if offset >= 0:
                self.cursor = offset + len(marker)
                return
            assert self.process.poll() is None, (
                "interactive setup exited before the expected prompt"
            )
            assert time.monotonic() < deadline, (
                "interactive setup did not reach the expected prompt"
            )
            self.read()

    def answer(self, marker, answer, secret=False):
        self.expect(marker)
        if secret:
            deadline = time.monotonic() + 5
            while termios.tcgetattr(self.master)[3] & termios.ECHO:
                assert time.monotonic() < deadline, (
                    "secret prompt left terminal echo on"
                )
                self.read(0.01)
            if answer:
                self.secrets.append(answer.encode())
        os.write(self.master, answer.encode() + b"\n")

    def finish(self, success=True):
        deadline = time.monotonic() + 30
        while self.process.poll() is None:
            assert time.monotonic() < deadline, "interactive setup did not exit"
            self.read()
        while self.read(0):
            pass
        if success:
            assert self.process.returncode == 0, "interactive setup failed"
        else:
            assert self.process.returncode != 0, (
                "cancelled setup unexpectedly succeeded"
            )
        assert all(value not in self.transcript for value in self.secrets), (
            "secret appeared in interactive terminal output"
        )
        restored = termios.tcgetattr(self.master)
        assert restored[3] & termios.ECHO == self.initial[3] & termios.ECHO, (
            "terminal echo was not restored"
        )
        return bytes(self.transcript)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def state_snapshot(state):
    """Exclude the lock and runtime socket; compare persistent bytes."""
    return {
        str(path.relative_to(state)): path.read_bytes()
        for path in state.rglob("*")
        if path.is_file() and path.name != ".run.lock"
    }


def setup_args(binaries, state, origin=None, upstream=None):
    args = [
        binaries[0],
        "init",
        "--state",
        str(state),
        "--authcrunch",
        binaries[2],
    ]
    if origin is not None:
        args += ["--origin", origin]
    if upstream is not None:
        args += ["--upstream", upstream]
    return args


def enter_configuration_defaults(terminal):
    terminal.answer(b"Public HTTPS origin", "")
    terminal.answer(b"Additional HTTPS origins", "")
    terminal.answer(b"Loopback Lemonade URL", "")


def enter_setup(terminal, admin, password, short_first=False):
    enter_configuration_defaults(terminal)
    terminal.answer(b"LEMONADE_ADMIN_API_KEY", "x7Q2z9" if short_first else admin, True)
    if short_first:
        terminal.expect(b"16")
        terminal.answer(b"LEMONADE_ADMIN_API_KEY", admin, True)
    terminal.answer(b"LemonGate browser password", password, True)
    if password:
        terminal.answer(b"Confirm", password, True)
    terminal.answer(b"Save", "y")
    return terminal.finish()


@contextlib.contextmanager
def portal(binaries, state, origin):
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
            deadline = time.monotonic() + 25
            while not ca.exists():
                assert process.poll() is None, "setup runtime exited before CA creation"
                assert time.monotonic() < deadline, (
                    "setup runtime CA creation timed out"
                )
                time.sleep(0.05)
            context = ssl.create_default_context(cafile=str(ca))
            while True:
                try:
                    status, _, _ = request(make_opener(context)[0], origin, "/auth/")
                    if status == 200:
                        break
                except (OSError, urllib.error.URLError):
                    pass
                assert process.poll() is None, "setup runtime exited during startup"
                assert time.monotonic() < deadline, "setup portal startup timed out"
                time.sleep(0.05)
            yield context
        finally:
            process.terminate()
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)


def make_opener(context):
    jar = http.cookiejar.CookieJar()
    return (
        urllib.request.build_opener(
            urllib.request.ProxyHandler({}),
            urllib.request.HTTPCookieProcessor(jar),
            urllib.request.HTTPSHandler(context=context),
        ),
        jar,
    )


def request(opener, origin, path, form=None):
    headers = {"Origin": origin, "Referer": origin + "/auth/"}
    data = None if form is None else urllib.parse.urlencode(form).encode()
    try:
        response = opener.open(
            urllib.request.Request(origin + path, data=data, headers=headers), timeout=5
        )
    except urllib.error.HTTPError as error:
        response = error
    with response:
        return response.status, response.read(), response.headers


def login(context, origin, password):
    opener, jar = make_opener(context)
    request(opener, origin, "/auth/")
    _, body, _ = request(
        opener, origin, "/auth/login", {"username": "admin", "realm": "local"}
    )
    sandbox = re.search(rb'name="sandbox_id"[^>]*value="([^"]+)"', body)
    action = re.search(rb'action="([^"]+/password-auth)"', body)
    assert sandbox is not None and action is not None, "admin login challenge missing"
    request(
        opener,
        origin,
        action.group(1).decode(),
        {"secret": password, "sandbox_id": sandbox.group(1).decode()},
    )
    return opener, any(cookie.name == "AUTHP_ACCESS_TOKEN" for cookie in jar)


def check_setup(binaries):
    """Qualify the public interactive init path without external secret mounts."""
    with tempfile.TemporaryDirectory(prefix="lemongate-setup-") as directory:
        root = Path(directory)
        state = root / "state"
        admin, password, new_admin, new_password = [
            secrets.token_hex(24) for _ in range(4)
        ]
        origin = f"https://127.0.0.1:{free_port()}"
        seen = []
        current_admin = admin

        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                auth = self.headers.get("Authorization")
                seen.append(auth)
                self.send_response(200 if auth == "Bearer " + current_admin else 401)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"data":[]}')

        backend = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        backend_thread = threading.Thread(target=backend.serve_forever, daemon=True)
        backend_thread.start()
        try:
            initial = setup_args(
                binaries, state, origin, f"http://127.0.0.1:{backend.server_port}"
            )
            with TerminalSetup(initial) as terminal:
                enter_setup(terminal, admin, password, short_first=True)
            config = json.loads((state / "config.json").read_text())
            path = Path(config["admin_key_file"])
            assert path.is_relative_to(state), "admin key still needs an external mount"
            assert path.read_text().rstrip("\n") == admin
            assert path.stat().st_mode & 0o777 == 0o600
            assert path.parent.stat().st_mode & 0o777 == 0o700
            assert config.get("password_hash"), "managed password hash missing"
            assert not config.get("password_file"), "raw browser password file retained"
            assert all(
                password.encode() not in path.read_bytes()
                for path in state.rglob("*")
                if path.is_file()
            ), "raw browser password was persisted"
            assert not (root / "secrets").exists()

            with portal(binaries, state, origin) as context:
                opener, admitted = login(context, origin, password)
                assert admitted, "fresh managed password did not authenticate"
                assert request(opener, origin, "/v1/models")[0] == 200
                assert seen[-1] == "Bearer " + admin
                with TerminalSetup(setup_args(binaries, state)) as terminal:
                    terminal.finish(success=False)
            identity = (state / "signing-key").read_bytes()
            ca = (state / "data/caddy/pki/authorities/local/root.crt").read_bytes()
            users_path = state / "users.json"
            database = json.loads(users_path.read_text())
            original_admin = next(
                user for user in database["users"] if user["username"] == "admin"
            )
            retained = copy.deepcopy(original_admin)
            retained["id"] = str(uuid.uuid4())
            retained["username"] = "fixture-retained-user"
            retained["email_address"] = {
                "address": "retained@example.test",
                "domain": "example.test",
            }
            retained["email_addresses"] = [retained["email_address"].copy()]
            database["users"].append(retained)
            users_path.write_text(json.dumps(database))
            users = users_path.read_bytes()
            before = state_snapshot(state)
            with TerminalSetup(setup_args(binaries, state)) as terminal:
                enter_setup(terminal, "", "")
            assert state_snapshot(state) == before, "keep-default rerun changed state"

            for control in [b"\x03", b"\x04"]:
                with TerminalSetup(setup_args(binaries, state)) as terminal:
                    enter_configuration_defaults(terminal)
                    terminal.expect(b"LEMONADE_ADMIN_API_KEY")
                    deadline = time.monotonic() + 5
                    while termios.tcgetattr(terminal.master)[3] & termios.ECHO:
                        assert time.monotonic() < deadline
                        terminal.read(0.01)
                    os.write(terminal.master, control)
                    terminal.finish(success=False)
                assert state_snapshot(state) == before, "cancelled setup changed state"

            new_origin = f"https://127.0.0.1:{free_port()}"
            with TerminalSetup(setup_args(binaries, state, new_origin)) as terminal:
                enter_setup(terminal, new_admin, new_password)
            assert (state / "signing-key").read_bytes() == identity
            assert (
                state / "data/caddy/pki/authorities/local/root.crt"
            ).read_bytes() == ca
            assert (state / "users.json").read_bytes() == users
            current_admin = new_admin
            with portal(binaries, state, new_origin) as context:
                assert not login(context, new_origin, password)[1], (
                    "old browser password still authenticated after rotation"
                )
                opener, admitted = login(context, new_origin, new_password)
                assert admitted, "new browser password did not authenticate"
                assert request(opener, new_origin, "/v1/models")[0] == 200
                assert seen[-1] == "Bearer " + new_admin
            assert (state / "signing-key").read_bytes() == identity
            assert (
                state / "data/caddy/pki/authorities/local/root.crt"
            ).read_bytes() == ca
            rotated = json.loads(users_path.read_text())
            retained_after = next(
                user
                for user in rotated["users"]
                if user["username"] == "fixture-retained-user"
            )
            assert retained_after == retained, "rotation changed an unrelated user"
            before_restart = users_path.read_bytes()
            with portal(binaries, state, new_origin):
                pass
            assert users_path.read_bytes() == before_restart, (
                "unchanged restart rewrote the identity database"
            )
            # The installer's non-interactive credential path must take effect
            # in AuthCrunch, without replacing the CA or unrelated local users.
            admin_file, password_file = root / "updated-admin", root / "updated-password"
            admin_file.write_text(admin)
            password_file.write_text(password)
            for path in (admin_file, password_file):
                path.chmod(0o600)
            subprocess.run(
                [
                    binaries[0],
                    "configure",
                    "--state", str(state),
                    "--admin-key-file", str(admin_file),
                    "--password-file", str(password_file),
                    "--authcrunch", binaries[2],
                ],
                check=True,
                stdout=subprocess.DEVNULL,
                timeout=40,
            )
            current_admin = admin
            with portal(binaries, state, new_origin) as context:
                assert not login(context, new_origin, new_password)[1], (
                    "file-based rotation retained the previous password"
                )
                opener, admitted = login(context, new_origin, password)
                assert admitted, "file-based replacement password did not authenticate"
                assert request(opener, new_origin, "/v1/models")[0] == 200
                assert seen[-1] == "Bearer " + admin
            assert (state / "signing-key").read_bytes() == identity
            assert (state / "data/caddy/pki/authorities/local/root.crt").read_bytes() == ca
            file_rotated = json.loads(users_path.read_text())
            assert next(
                user for user in file_rotated["users"]
                if user["username"] == "fixture-retained-user"
            ) == retained
            current_admin = new_admin
            legacy_state = root / "legacy-state"
            legacy_admin_file, legacy_password_file = (
                root / "legacy-admin",
                root / "legacy-password",
            )
            legacy_admin_file.write_text(new_admin)
            legacy_password_file.write_text(password)
            legacy_origin = f"https://127.0.0.1:{free_port()}"
            subprocess.run(
                [
                    binaries[0],
                    "init",
                    "--state",
                    str(legacy_state),
                    "--origin",
                    legacy_origin,
                    "--upstream",
                    f"http://127.0.0.1:{backend.server_port}",
                    "--admin-key-file",
                    str(legacy_admin_file),
                    "--password-file",
                    str(legacy_password_file),
                ],
                check=True,
                capture_output=True,
            )
            with portal(binaries, legacy_state, legacy_origin) as context:
                assert login(context, legacy_origin, password)[1]
            legacy_signing = (legacy_state / "signing-key").read_bytes()
            legacy_ca = (
                legacy_state / "data/caddy/pki/authorities/local/root.crt"
            ).read_bytes()
            legacy_users = (legacy_state / "users.json").read_bytes()
            legacy_admin_file.unlink()
            legacy_password_file.unlink()
            with TerminalSetup(setup_args(binaries, legacy_state)) as terminal:
                enter_setup(terminal, new_admin, new_password)
            assert (legacy_state / "users.json").read_bytes() == legacy_users
            assert (legacy_state / "signing-key").read_bytes() == legacy_signing
            assert (
                legacy_state / "data/caddy/pki/authorities/local/root.crt"
            ).read_bytes() == legacy_ca
            migrated = json.loads((legacy_state / "config.json").read_text())
            assert migrated.get("password_hash") and not migrated.get("password_file")
            assert Path(migrated["admin_key_file"]).is_relative_to(legacy_state)
            with portal(binaries, legacy_state, legacy_origin) as context:
                assert not login(context, legacy_origin, password)[1]
                opener, admitted = login(context, legacy_origin, new_password)
                assert admitted
                assert request(opener, legacy_origin, "/v1/models")[0] == 200
            assert (legacy_state / "signing-key").read_bytes() == legacy_signing
            assert (
                legacy_state / "data/caddy/pki/authorities/local/root.crt"
            ).read_bytes() == legacy_ca
            print(
                "PASS: hidden setup, validation, retained state, cancellation, lock, password rotation and legacy migration"
            )
        finally:
            backend.shutdown()
            backend.server_close()
            backend_thread.join(timeout=5)
