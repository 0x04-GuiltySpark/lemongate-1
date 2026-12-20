# Forward metrics to Prometheus

LemonGate can set up **vmagent** to collect Lemonade's metrics and forward them to your monitoring server.

## Grafana/Prometheus deployment

The supplied configuration aligns with the node labels and remote-write setup in [Josh5's Grafana/Prometheus project](https://github.com/Josh5/grafana-docker-swarm). Use that deployment's remote-write endpoint, or another Prometheus-compatible receiver. See its [node metrics collection stack](https://github.com/Josh5/grafana-docker-swarm/blob/master/docker-swarm-templates/docker-compose.node-metrics-collection-stack.yml) for the matching example.

## Guided setup

Run the installer with the metrics option:

```bash
curl -fsSL --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/Streaming-Tech/lemongate/master/install.sh | sudo bash -s -- --setup-metrics-forwarding
```

Enter the receiver settings below. On later runs with this flag, Enter keeps saved values; use `-` to remove basic authentication. Without the flag, upgrades retain these settings and refresh the existing collector without prompting.

| Prompt | Value |
| --- | --- |
| `METRICS_REMOTE_WRITE_URL` | Your receiver's HTTPS remote-write URL. |
| `METRICS_REMOTE_WRITE_BASIC_AUTH_USER` | Receiver username, if required. |
| `METRICS_REMOTE_WRITE_BASIC_AUTH_PASS` | Receiver password, if required. |
| `NODE_CLUSTER` | A group label for this server; default `default`. |

vmagent runs as `lemongate`, scrapes authenticated Lemonade over loopback and forwards over HTTPS. It requires Podman, even with a binary LemonGate installation.

| Default | Value |
| --- | --- |
| Scrape interval | 10 seconds. |
| `node_id`, `node_name` | Server hostname. |
| Timezone | Host timezone. |
| Local disk queue | Up to 1 GB per remote-write URL. |
| Diagnostics | `http://127.0.0.1:18429/targets` on the server. |

Rerun the installer to change forwarding settings. If you rotate the regular Lemonade key, update metrics setup too.

## Check the collector

From your normal server account, open a terminal as `lemongate`. Skip this step if you are already in that account:

```bash
sudo -H -u lemongate env \
  XDG_RUNTIME_DIR="/run/user/$(id -u lemongate)" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u lemongate)/bus" \
  bash -c 'cd "$HOME" && exec bash'
```

Copy the commands below into that new terminal. Run `exit` when finished to return to your normal account.

```bash
systemctl --user status lemongate-metrics
podman logs --tail 50 lemongate-metrics
curl -fsS http://127.0.0.1:18429/targets
```

In the receiving Grafana/Prometheus deployment, both queries should return `1`:

```promql
up{job="lemonade"}
lemonade_server_up{job="lemonade"}
```

## Compose alternative

Use [compose-vmagent.yml](https://github.com/Streaming-Tech/lemongate/blob/master/docs/stacks/compose-vmagent.yml) and its [sample files](https://github.com/Streaming-Tech/lemongate/tree/master/docs/stacks/vmagent) **instead of** the installer-managed collector:

1. Copy them to `/var/lib/lemongate/metrics-compose`, owned by `lemongate`.
2. Set the remote URL/credentials in `vmagent/args` and private credential files. Set node labels in `vmagent/prometheus.yml`.
3. From the `lemongate` terminal opened above, start with your Podman Compose provider:

```bash
VMAGENT_CONFIG_DIR=/var/lib/lemongate/metrics-compose/vmagent \
  podman compose -f /var/lib/lemongate/metrics-compose/compose-vmagent.yml up -d
```

For an existing external collector, scrape LemonGate's HTTPS `/metrics` with the regular API key, its public CA and `follow_redirects: false`. `/v1/stats` returns JSON, not Prometheus metrics.
