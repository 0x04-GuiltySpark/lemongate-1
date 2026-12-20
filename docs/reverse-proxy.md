# Behind an HTTPS reverse proxy

A proxy on the same host or another host can forward HTTPS to LemonGate. Keep the public URL separate from LemonGate’s listening port:

```text
Browser → https://ai.example.net:443
        → HTTPS proxy → https://SERVER_IP:8443
                      → LemonGate → native Lemonade on loopback
```

Set **`--listen-port 8443`** and include the public URL in LemonGate’s configured origins. Direct IP and hostname URLs can remain available on the same listener. Without this option, each origin keeps using its own port, as before.

## Configure LemonGate

Run on the Lemonade server:

```bash
curl -fsSL --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/Streaming-Tech/lemongate/master/install.sh | sudo bash -s -- --configure
```

Keep the primary URL and existing aliases, adding your proxy’s public URL (for example `https://ai.example.net`) to **Additional HTTPS URLs**. Set **HTTPS listen port** to `8443`, or your chosen internal port. Press Enter to retain credentials.

The installer applies aliases to both LemonGate and native Lemonade, then restarts them. The CA and users are retained. You do not need to edit the container or Lemonade’s JSON file separately.

For non-interactive or binary setup, `init` and `configure` both accept `--listen-port`. The saved setting is `listen_port`; `0` restores the original behaviour of listening on each public origin’s port. The override requires internal HTTPS. `configure --alias` replaces the alias list, so include all aliases you want to retain.

## Configure your proxy

| Setting | Value |
| --- | --- |
| Browser-facing URL | Your configured public HTTPS origin, such as `https://ai.example.net` |
| Upstream | `https://SERVER_IP:8443` |
| HTTP Host header | Preserve the browser’s hostname and public port |
| Upstream certificate trust | Trust LemonGate’s CA and verify against the upstream IP or configured hostname |
| Streaming and WebSockets | Forward without response buffering; enable WebSocket upgrades |

LemonGate does not derive its public URL from `Forwarded` or `X-Forwarded-*` headers. It matches the HTTP Host header against explicit origins, checks the browser Origin and builds login URLs from that selected origin. Unconfigured hosts and ports return HTTP 421; cross-origin requests remain blocked.

The upstream TLS name can match the configured upstream address; it is separate from the HTTP Host header. Turning off upstream certificate checks or TLS SNI does not make an unconfigured public Host valid.

## Check it

Open the public URL in a browser and sign in. Check `/ping/` through the proxy, then try model discovery with your regular Lemonade API key and a streaming request from your harness. Direct configured URLs should continue working too.

Harnesses using the public URL must trust the **proxy’s browser-facing certificate**. LemonGate’s downloaded CA is for direct connections to LemonGate; it does not replace the proxy’s CA. See [certificate trust](trust.md).
