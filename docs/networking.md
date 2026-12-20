# Hostnames, IP addresses and Avahi

LemonGate can serve several addresses. Each needs a certificate, but name lookup is configured separately:

| Address | What it needs |
| --- | --- |
| Server IP | No DNS. Prefer a DHCP reservation or static address. |
| `hostname.local` | Avahi/mDNS on the LAN. |
| `hostname.home.arpa` | A LAN DNS record or hosts entry. |
| Bare hostname | LAN DNS/search settings or a hosts entry. |

LemonGate creates certificates for saved addresses; it does not create DNS records.

## Install Avahi on the server

From your **normal server account**, run the line for your distribution:

```bash
sudo dnf install avahi && sudo systemctl enable --now avahi-daemon  # Fedora/RHEL
sudo apt install avahi-daemon && sudo systemctl enable --now avahi-daemon  # Debian/Ubuntu
sudo pacman -S avahi && sudo systemctl enable --now avahi-daemon  # Arch
sudo zypper install avahi && sudo systemctl enable --now avahi-daemon  # openSUSE
```

Avahi advertises `hostname.local` to other devices on the same LAN. Check the actual name with `systemctl --no-pager status avahi-daemon`.

On firewalld, select your LAN zone and allow mDNS:

```bash
sudo firewall-cmd --get-active-zones
read -r -p 'LAN firewall zone: ' LAN_ZONE
sudo firewall-cmd --permanent --zone="$LAN_ZONE" --add-service=mdns
sudo firewall-cmd --reload
```

Other firewalls need mDNS UDP 5353. Allow LemonGate's [HTTPS TCP port](troubleshooting.md#open-the-https-port) too.

## Test from your laptop

On Linux, enter the **server's** short hostname:

```bash
read -r -p 'Server hostname: ' SERVER_NAME
getent hosts "${SERVER_NAME}.local"
```

If lookup fails, check the laptop's mDNS support and whether your Wi-Fi/VLAN allows multicast. Avahi does not cross isolated networks automatically. See [Avahi setup](https://wiki.archlinux.org/title/Avahi) for resolver details.

## Limit Avahi to the LAN interface

If it advertises unreachable container-bridge addresses, edit `/etc/avahi/avahi-daemon.conf` from your normal account. Add `allow-interfaces=YOUR_LAN_INTERFACE` under the existing `[server]` section, then restart Avahi:

```bash
ip -4 route show default
sudoedit /etc/avahi/avahi-daemon.conf
sudo systemctl restart avahi-daemon
```

## Add names to an existing installation

For interactive changes, use [reconfiguration](install.md#reconfigure). To set an explicit address list:

From your normal server account, open a terminal as `lemongate`. Skip this step if you are already in that account:

```bash
sudo -H -u lemongate env \
  XDG_RUNTIME_DIR="/run/user/$(id -u lemongate)" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u lemongate)/bus" \
  bash -c 'cd "$HOME" && exec bash'
```

Copy the commands below into that new terminal. Run `exit` when finished to return to your normal account.

```bash
SERVER_NAME=$(hostname -s)
HTTPS_PORT=8443
IMAGE=$(podman inspect --format '{{.Image}}' lemongate)
DEFAULT_IFACE=$(ip -4 route show default | awk '{print $5; exit}')
SERVER_IP=
if [ -n "$DEFAULT_IFACE" ]; then
  SERVER_IP=$(ip -4 addr show dev "$DEFAULT_IFACE" | awk '/inet / {sub(/\/.*/, "", $2); print $2; exit}')
fi
ORIGIN_ARGS=(--origin "https://${SERVER_NAME}:${HTTPS_PORT}"
  --alias "https://${SERVER_NAME}.local:${HTTPS_PORT}"
  --alias "https://${SERVER_NAME}.home.arpa:${HTTPS_PORT}")
if [ -n "$SERVER_IP" ]; then
  ORIGIN_ARGS+=(--alias "https://${SERVER_IP}:${HTTPS_PORT}")
fi
systemctl --user stop lemongate &&
  podman run --rm --network host -v lemongate-state:/state \
    "$IMAGE" configure "${ORIGIN_ARGS[@]}" && \
  systemctl --user start lemongate
exit
```

This replaces the alias list; include any other names you want to keep. Update [native Lemonade's allowed origins](linux-server.md#3-keep-the-listener-local-and-allow-the-proxy-origin) before using the new addresses.

## Behind an HTTPS reverse proxy

Use an independent listening port when a proxy exposes a different public port, such as HTTPS 443 → LemonGate HTTPS 8443. Follow the [reverse-proxy setup](reverse-proxy.md).
