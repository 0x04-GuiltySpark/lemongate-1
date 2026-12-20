# Quick start

LemonGate adds browser sign-in and HTTPS to a native [Lemonade Server](https://github.com/lemonade-sdk/lemonade). Harnesses use Lemonade’s regular API key; browser administration uses a separate password.

## 1. Install native Lemonade

Use the [official Linux installation guide](https://lemonade-server.ai/docs/guide/install/linux/) and your distribution’s native package, **not Snap or Docker**. Native installation lets Lemonade manage host backends and hardware directly. Install the package now; the guided installer below configures its keys and allowed origins for you.

You need Linux with systemd, sudo/root access and a supported native Lemonade service. The container supports amd64; binary bundles also support arm64.

## 2. Run the guided installer

Run on the same server as Lemonade:

```bash
curl -fsSL --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/Streaming-Tech/lemongate/master/install.sh | sudo bash
```

Choose your hostname, HTTPS port, two different API keys and a separate browser password. The installer creates the `lemongate` service account, prefers rootless Podman and falls back to a binary bundle. It configures native Lemonade and startup at boot. Add [metrics forwarding](monitoring.md#guided-setup) with `--setup-metrics-forwarding`.

Keep these credentials in your password manager:

| Credential | Use |
| --- | --- |
| `LEMONADE_API_KEY` | Harnesses and inference API clients. |
| `LEMONADE_ADMIN_API_KEY` | Server-side administration; keep it off clients. |
| LemonGate browser password | Sign in through the browser. |

## 3. Connect from your laptop

1. [Allow the configured HTTPS port](troubleshooting.md#open-the-https-port) through the server’s LAN firewall.
2. Open an HTTPS address printed by setup and sign in with your browser password. If it shows a certificate warning, [verify the server first](trust.md#set-up-a-harness-from-the-menu).
3. Open the green corner leaf → **Connect a harness** and download the CA certificate.
4. Follow the dialog to [configure certificate trust and your harness](trust.md), using the regular API key.

Hostname aliases need [LAN DNS or Avahi](networking.md); direct IP access needs neither. Open the green corner leaf for Connect a harness, the API Console, logout and version/update information.

## Upgrade or reconfigure

Rerun the same installer command to upgrade or reinstall. It retains your installation method, settings, credentials and CA. Add `-s -- --configure` after `sudo bash` to review addresses, aliases and credentials with saved defaults. [Installer options](upgrades.md#change-settings) include examples.

Prefer to do each step yourself? Start with [manual installation](install.md). For failures, see [troubleshooting](troubleshooting.md).
