# Monitoring

![heroky lab1 dashboard](img/grafana-dashboard.png)

Prometheus, node_exporter and Grafana on `lab1`, provisioned by
`provision/lab1.sh`. The screenshot is real: the CPU spike is two busy loops
started to give the graph something to show.

## How the pieces fit

```
node_exporter  :9100  ──┐
                        ├── Prometheus :9090 ── Grafana :3000 ── nginx ── you
Prometheus     :9090  ──┘        (scrapes)        (queries)     (proxies)
```

Prometheus **pulls**. An exporter is just an HTTP endpoint serving a text
format at `/metrics`; there is no agent, no queue and no outbound
authentication. That is the opposite of statsd-style push, and it is why
adding a target is three lines of YAML.

Prometheus also scrapes itself. That sounds redundant until a graph goes
blank and you need to tell "the target is down" apart from "Prometheus is
down".

## Everything binds to loopback

```
$ ss -ltnp | grep -E '3000|9090|9100'
127.0.0.1:3000   grafana
127.0.0.1:9090   prometheus
127.0.0.1:9100   node_exporter
```

None of these ports is open in the firewall, and none is reachable from the
host:

```
$ nc -z lab1 3000   ->  blocked
```

Grafana is reached through nginx on `grafana.lab`, the same way the apps
are. Two independent controls: even if the firewall were flushed, the
services are not listening on an external address.

Grafana defaults to `0.0.0.0:3000`. The `GF_SERVER_HTTP_ADDR` override lives
in a **systemd drop-in**, not in `/etc/grafana.ini`, because the package owns
that file and a `pacman -Syu` can replace it or leave a `.pacnew` to merge by
hand. Drop-ins survive upgrades untouched.

## Provisioning, not clicking

The datasource and the dashboard are files under
`/etc/grafana/provisioning`, so a rebuilt server comes back with its
dashboard already present. Nobody has to remember which buttons were
pressed.

One trap cost twenty minutes: `grafana.ini` ships
`provisioning = conf/provisioning`, and that path is resolved **relative to
Grafana's working directory** (`/var/lib/grafana`). The files in
`/etc/grafana/provisioning` were simply never read. The only evidence was a
log line about `/var/lib/grafana/conf/provisioning` not existing — the API
just returned an empty list, with no error. Fixed by setting
`GF_PATHS_PROVISIONING` to an absolute path.

## What the panels show, and why these four

| Panel | Query | Why |
|---|---|---|
| CPU used | `100 - (avg(rate(node_cpu_seconds_total{mode="idle"}[2m])) * 100)` | Measured as "not idle". `rate()` over a counter, because `node_cpu_seconds_total` only ever increases. |
| Memory used | `(1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100` | `MemAvailable`, not `MemFree`. Free memory on a healthy Linux box is near zero because the kernel uses the rest for cache; `MemAvailable` is the number that means anything. |
| Disk used | `(1 - node_filesystem_avail_bytes / node_filesystem_size_bytes) * 100` | A gauge with thresholds at 80 and 90, matching `doctor`'s. |
| Load vs cores | `node_load1` and `count(node_cpu_seconds_total{mode="idle"})` | Load is meaningless without the core count, so both are on one axis. |

The thresholds deliberately match `bin/doctor`. Two sources of truth that
disagree about what "too full" means is worse than either alone.

## Grafana and doctor are not redundant

They answer different questions:

- **`doctor`** answers "is this machine healthy *right now*", returns an exit
  code, and runs from a timer with no browser involved. It is what a script
  or an alert consumes.
- **Grafana** answers "what changed, and when". It is for the human looking
  at a trend after the alert fired.

`doctor` would have caught every incident in `INCIDENTS.md`. Grafana would
have shown you the hour before each one.
