# LemonGate

A reverse proxy that adds **HTTPS and a browser password login** to [Lemonade Server](https://github.com/lemonade-sdk/lemonade) on your LAN. Lemonade already validates API keys; LemonGate keeps the admin key on the server so you do not enter it for each browser request.

**[Website & documentation](https://Streaming-Tech.github.io/lemongate/)** · [Quick start](https://Streaming-Tech.github.io/lemongate/docs/getting-started/) · [Releases](https://github.com/Streaming-Tech/lemongate/releases)

- HTTPS for hostnames and IP addresses, with a configurable port and automatic certificate renewal.
- Password-only browser login; API clients keep using Lemonade’s regular key.
- API Console with a live endpoint reference for calls not yet covered by the Web UI.
- A guided [Connect a harness](docs/harnesses.md) dialog with CA download, optional per-user trust setup and client settings.
- Optional Prometheus metrics forwarding. Lemonade stays on loopback.

## Quick start or upgrade

Install [native Lemonade](https://lemonade-server.ai/docs/guide/install/linux/) using your distro package, **not Snap**. Then run with sudo access:

```bash
curl -fsSL --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/Streaming-Tech/lemongate/master/install.sh | sudo bash
```

Requires native Linux, systemd and sudo/root access. The installer creates a `lemongate` service account, configures Lemonade and enables startup at boot. It prefers rootless Podman and falls back to a binary bundle.

**Rerun the same command to upgrade**, keeping your settings, credentials and CA. [Allow the HTTPS port](docs/troubleshooting.md#open-the-https-port), then use the browser’s green corner leaf → **Connect a harness** to [download the CA and configure your client](docs/trust.md).

Add `-s -- --configure` after `sudo bash` to change addresses, aliases or credentials. Add `-s -- --setup-metrics-forwarding` to set up or change metrics forwarding. See [installer options and examples](docs/upgrades.md#change-settings).

## API Console

Open the green leaf menu → **API Console** to use native API features not yet exposed in Lemonade’s Web UI, including model aliases. For example, create model aliases in Lemonade 2026.50.10. Edit JSON requests and read responses beside the live API reference. [Console guide](docs/api-console.md).

![LemonGate API Console with a request editor and live endpoint reference](docs/screenshots/api-console.png)

## Screenshots

**Sign in with your browser password.**

![LemonGate password-only login](docs/screenshots/login.png)

**Manage Lemonade, with sign-out in the corner leaf menu.**

![Lemonade chat interface with the LemonGate leaf logout menu open](docs/screenshots/logout-menu.png)

## Manual installation with Podman

Follow [the installation guide](docs/install.md), in order:

1. [Create the service account](docs/manual-account-setup.md), then choose two API keys and a separate browser password.
2. Initialise and start LemonGate.
3. Install native Lemonade with those keys and the generated origin settings.
4. Sign in through your browser and open **Connect a harness** to download the CA and configure your client.

Linux amd64 is supported by the container; [binary bundles](docs/binary.md#linux-binary-bundle) also include arm64. [Releases](https://github.com/Streaming-Tech/lemongate/releases) contain checksummed downloads.

## Manual upgrade with Podman

Follow [upgrade and recovery](docs/upgrades.md) for backup, container replacement and rollback. **Keep your state volume.** Interactive setup can update a stopped installation without resetting it.

## Guides

| Task | Guide |
| --- | --- |
| Run commands as the service account | [Service account terminal](docs/service-account.md) |
| Install/configure native Lemonade, including systemd keys | [Linux server setup](docs/linux-server.md) |
| Start LemonGate with copyable commands | [Podman installation](docs/install.md) |
| Use `.local`, `.home.arpa`, IP addresses and LAN firewall rules | [LAN names and Avahi](docs/networking.md) |
| Trust the CA and connect a harness | [Client setup](docs/trust.md) |
| Initialise from mounted files without a terminal | [Automation](docs/automation.md) |
| Change addresses and ports | [Configuration options](docs/usage.md) |
| Diagnose startup, login or connection problems | [Troubleshooting](docs/troubleshooting.md) |
| Scrape native Prometheus metrics with vmagent | [Monitoring](docs/monitoring.md) |
| Understand API permissions and session limits | [Security model](docs/security.md) |

Alternative installs: [binary bundle](docs/binary.md) · [Docker/Compose](docs/docker.md). Optional [OIDC login](docs/oidc.md).

Release application changes by [bumping VERSION in a PR](docs/releases.md). Merging that PR to `master` runs the automated release workflow.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for code standards, checks, commits and PR guidance.

```bash
npm --prefix website ci --ignore-scripts
make check
```

LemonGate’s Go components use the standard library. Releases include pinned AuthCrunch and its required [third-party licences and inventories](third_party/README.md); no model weights are bundled. LemonGate is MIT licensed.
