# Install with rootless Podman

This is the manual installation. For automatic setup, use the [quick start](getting-started.md).

## 1. Prepare the account and credentials

Complete [manual account setup](manual-account-setup.md). Reuse your existing Lemonade API keys, or choose new ones. Save three different values, each at least 16 characters:

| Value | Used by |
| --- | --- |
| `LEMONADE_API_KEY` | Lemonade and your API clients. |
| `LEMONADE_ADMIN_API_KEY` | Lemonade and LemonGate; use the same value in both. |
| Browser password | Your LemonGate login. |

## 2. Run interactive setup

From your normal server account, open a terminal as `lemongate`. Skip this step if you are already in that account:

```bash
sudo -H -u lemongate env \
  XDG_RUNTIME_DIR="/run/user/$(id -u lemongate)" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u lemongate)/bus" \
  bash -c 'cd "$HOME" && exec bash'
```

Copy the commands below into that new terminal. Run `exit` when finished to return to your normal account.

Use your server's hostname and choose an HTTPS port:

```bash
SERVER_NAME=$(hostname -s)
HTTPS_PORT=8443
IMAGE=ghcr.io/streaming-tech/lemongate:latest
podman run --rm -it --network host --hostname "$SERVER_NAME" \
  -v lemongate-state:/state \
  "$IMAGE" init --port "$HTTPS_PORT" \
  --alias "https://${SERVER_NAME}.local:${HTTPS_PORT}" \
  --alias "https://${SERVER_NAME}.home.arpa:${HTTPS_PORT}"
```

Enter the **same `LEMONADE_ADMIN_API_KEY`** chosen above, then your separate browser password. Setup prints the saved HTTPS addresses. [Name lookup](networking.md) must be configured separately; direct IP access does not need DNS.

## 3. Start LemonGate

Still in the `lemongate` terminal:

```bash
podman create --name lemongate --network host \
  -v lemongate-state:/state "$IMAGE" run
mkdir -p "$HOME/.config/systemd/user"
cat > "$HOME/.config/systemd/user/lemongate.service" <<'UNIT'
# Managed by LemonGate install.sh
[Unit]
Description=LemonGate secure Lemonade portal
[Service]
ExecStart=/usr/bin/podman start --attach lemongate
ExecStop=/usr/bin/podman stop --ignore --time 10 lemongate
Restart=always
RestartSec=5
TimeoutStopSec=30
[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable --now lemongate
podman logs --tail 100 lemongate
exit
```

The service starts the container at boot. If Podman is installed elsewhere, replace `/usr/bin/podman` in the unit with the output of `command -v podman`.

## 4. Configure native Lemonade

Back in your normal server terminal, follow [Linux server setup](linux-server.md). Set both API keys and allow the HTTPS addresses printed by LemonGate. Keep Lemonade's own listener on loopback.

## 5. Trust and connect

[Allow the HTTPS port](troubleshooting.md#open-the-https-port), then open a saved HTTPS address in your laptop’s browser. [Verify any certificate warning](trust.md#set-up-a-harness-from-the-menu) before signing in. Open the green corner leaf → **Connect a harness** to download the CA and follow the client setup instructions.

The green corner leaf opens Connect a harness, the API Console, logout and version information. [Connect an API client](trust.md#connect-a-harness) using Lemonade's regular key.

## Reconfigure

For an installer-managed Podman or binary installation, use the [guided configuration](upgrades.md#change-settings):

```bash
curl -fsSL --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/Streaming-Tech/lemongate/master/install.sh | sudo bash -s -- --configure
```

Enter keeps each saved value. This also updates native Lemonade’s allowed origins and changed API keys for you.

### Manual alternative

Back up [the state volume](upgrades.md#1-back-up) first.

From your normal server account, open a terminal as `lemongate`. Skip this step if you are already in that account:

```bash
sudo -H -u lemongate env \
  XDG_RUNTIME_DIR="/run/user/$(id -u lemongate)" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u lemongate)/bus" \
  bash -c 'cd "$HOME" && exec bash'
```

Copy the commands below into that new terminal. Run `exit` when finished to return to your normal account.

```bash
IMAGE=$(podman inspect --format '{{.Image}}' lemongate)
systemctl --user stop lemongate
podman run --rm -it --network host -v lemongate-state:/state "$IMAGE" init
systemctl --user start lemongate
exit
```

Press Enter to keep an existing value. Users and the CA are preserved. If changing the admin key or HTTPS addresses, update [native Lemonade's settings](linux-server.md) too. A browser-password change affects only LemonGate.

For other methods, see [binary bundles](binary.md) or [Docker options](docker.md). Host networking uses the configured port directly; container `-p` mappings do not change it.
