# heroky

[![ci](https://github.com/sakirr05/heroku/actions/workflows/ci.yml/badge.svg)](https://github.com/sakirr05/heroku/actions/workflows/ci.yml)

A mini-Heroku built on bare Arch Linux, from scratch. `git push` and your app
is live — no Docker, no Kubernetes, no cloud, no configuration management.
Just systemd, nginx, git hooks, cgroups, nftables and PostgreSQL, wired
together with bash.

The point is not to replace Heroku. It is to build the thing every platform
hides, so that a Kubernetes `Deployment` stops looking like magic and starts
looking like a systemd unit with cgroup limits wearing a YAML costume.

```console
$ git push lab1 main
-----> received 8d77b36a on main
-----> building demo-api
       python buildpack: creating a virtualenv
       installing dependencies
       using the Procfile web command
       current -> releases/20261205210008
       app@demo-api is running
-----> deployed demo-api
-----> http://demo-api.lab/
```

## What happens during that push

```mermaid
flowchart TB
    dev["developer<br/>git push lab1 main"]

    subgraph lab1["lab1 — Arch Linux VM"]
        direction TB
        repo["bare repo<br/>/srv/git/demo-api.git<br/><i>owned by the git user</i>"]
        hook["post-receive hook<br/><i>runs as git, unprivileged</i>"]
        sudo["sudo heroky _deploy<br/><i>one allowed command</i>"]
        bp{"buildpack<br/>detect"}
        py["venv + pip<br/>writes .heroky/start"]
        st["npm ci + vite build<br/>writes dist/"]
        rel["releases/20261205210008<br/><i>immutable</i>"]
        cur["current<br/><i>symlink, flipped by rename(2)</i>"]
        unit["app@demo-api.service<br/>User=demo-api · 256M · 50% CPU"]
        ngx["nginx<br/>demo-api.lab → :8551<br/>demo-web.lab → dist/"]
    end

    user["browser<br/>https://demo-api.lab"]

    dev -->|ssh| repo --> hook --> sudo --> bp
    bp -->|requirements.txt| py --> rel
    bp -->|package.json| st --> rel
    rel --> cur
    cur --> unit
    cur --> ngx
    unit --> ngx
    ngx --> user
```

Nothing in that diagram is novel. Every box is a standard Linux feature:

| Heroku calls it | heroky uses | 
|---|---|
| `git push heroku main` | a bare git repo and a `post-receive` hook over OpenSSH |
| buildpack | an `if` statement looking for `requirements.txt` or `package.json` |
| dyno | a systemd template unit running as its own Linux user |
| dyno isolation and limits | one uid per app, cgroups (`MemoryMax=`, `CPUQuota=`), `SystemCallFilter=` |
| config vars | an `EnvironmentFile=` at mode 600, owned by the app |
| release, rollback | a timestamped directory and a symlink flipped with `rename(2)` |
| router | nginx, one server block per app |
| Heroku Postgres | a role and database per app, with `CONNECT` revoked from `PUBLIC` |
| `heroku logs --tail` | `journalctl -u app@<name> -f` |
| Heroku CLI | `bin/heroky` |

## Watch it

A 74-second recording of the whole loop — health check, inject a fault,
detect it, push a deploy, roll back, firewall, idempotent provisioning,
lint and tests:

```bash
asciinema play docs/casts/heroky-demo.cast
```

## Try it

```bash
# 1. Build the lab from nothing. Installs Arch into a qcow2 attached to the
#    host with qemu-nbd: sfdisk, pacstrap, genfstab, arch-chroot, systemd-boot.
sudo ./provision/build-vm.sh lab1 --role platform
./provision/ssh-alias.sh lab1
sudo ./provision/host-hosts.sh lab1

# 2. Turn a bare Arch box into the platform. Idempotent: run it twice and
#    the second run reports "changes: 0".
./provision/sync.sh lab1
ssh lab1 'sudo /opt/heroky/provision/lab1.sh'

# 3. Create an app and push to it.
ssh lab1 'sudo heroky apps:create demo-api'
cd examples/demo-api && git init -b main && git add -A && git commit -m init
git remote add lab1 git@lab1:/srv/git/demo-api.git
git push lab1 main

curl -H 'Host: demo-api.lab' http://lab1/
```

## The CLI

```console
$ heroky apps
APP                  BUILDPACK  PORT     STATE      RELEASES
demo-api             python     8551     active     1
demo-web             static     8538     static     1
```

| | |
|---|---|
| `heroky apps:create <app>` | system user, directories, 600 env file, bare repo |
| `heroky config:set <app> K=V` | write a config var and restart |
| `heroky releases <app>` | list releases, newest first |
| `heroky rollback <app>` | flip back to the previous release (**0.19s** measured) |
| `heroky logs <app> -f` | `journalctl` for that app |
| `heroky db:create <app>` | a Postgres role and database, `DATABASE_URL` injected |
| `heroky tls:enable <app>` | issue a cert from the lab CA, redirect http to https |
| `heroky backup:run` | archive, dump, ship to the backup host |
| `heroky doctor` | 16 health checks, exit 0/1/2 |
| `heroky-break <fault>` | inject a fault — **lab machines only** |

## break and doctor

The platform ships its own chaos tests and its own health checks.

`heroky-break` injects twelve faults that mirror real outages: a full disk,
exhausted inodes, a CPU hog, a cgroup OOM, a 403 from bad permissions, a
squatted port, an invalid nginx config, poisoned DNS, a deleted default
route, a deleted-but-open file, an unmounted `/srv`, and a crash-looping
unit. It refuses to run anywhere except a host named `lab*`, and that guard
is tested in CI.

`heroky-doctor` has to find them without being told:

```console
$ doctor
heroky doctor  lab1  2026-12-06T02:36:04+05:30

 PASS  load average      1-minute load 0.04 across 4 cores (warn >2.8, fail >6)
 PASS  disk space        /srv                          11% used   /dev/vdb1
 PASS  inodes            /srv                           5% of inodes used
 PASS  expected mounts   /srv is a mount point (/dev/vdb1)
 PASS  failed units      no failed units
 PASS  listening ports   port 80    held by nginx
                         port 443   held by nginx
 PASS  nginx config      nginx -t: config on disk is valid
 PASS  dns resolution    resolved archlinux.org via NSS
 PASS  oom kills         no OOM kills since boot
 PASS  phantom disk use  /srv: df says 187M used, du finds 186M (gap 1M)
 PASS  apps              demo-api         unit active, port 8551 -> HTTP 200
                         demo-web         static, HTTP 301

16 of 16 checks passed - 0 warning(s), 0 failure(s)
```

Current score: **12 of 12 faults detected**
([scoreboard](docs/doctor-scoreboard.md)). The first run scored 9, and all
three misses were bugs in the checks — the write-up keeps them rather than
quietly fixing the number.

## Measured, not asserted

| | |
|---|---|
| systemd sandboxing | `systemd-analyze security`: **9.2 UNSAFE → 1.5 OK** ([how](docs/security-hardening.md)) |
| memory limit | a leaking process peaks at exactly 256 MiB and is OOM-killed with 2.5 GB free on the machine |
| CPU limit | four busy loops get **50.0% of one core**, throttled 130 times |
| rollback | **0.19s** to the previous release |
| restore from off-host backup | **31s** from total loss to both apps serving ([drill](docs/restore-drill.md)) |
| provisioning | second run: **changes: 0** |
| firewall | 22/80/443 open; 8551, 9999, 3000, 5432 blocked |
| database isolation | each app refused `CONNECT` on the other's database |

## Documentation

| | |
|---|---|
| [docs/architecture.md](docs/architecture.md) | the deploy path and the request path, end to end |
| [docs/interview-qa.md](docs/interview-qa.md) | every design decision and why |
| [INCIDENTS.md](INCIDENTS.md) | 13 incidents, diagnosed by hand, with real output |
| [docs/doctor-scoreboard.md](docs/doctor-scoreboard.md) | detection results, including the misses |
| [docs/security-hardening.md](docs/security-hardening.md) | sandboxing and cgroups, measured |
| [docs/restore-drill.md](docs/restore-drill.md) | destroy everything, restore from lab2, timed |
| [docs/monitoring.md](docs/monitoring.md) | Prometheus and Grafana |
| [docs/lab1-install.md](docs/lab1-install.md) | the scripted Arch install, command by command |
| [docs/log-report.md](docs/log-report.md) | reading an nginx log from the shell |
| [docs/demo.md](docs/demo.md) | a five-minute walkthrough |
| [docs/casts/heroky-demo.cast](docs/casts/heroky-demo.cast) | the same thing recorded |

## Layout

```
bin/        heroky, heroky-break, heroky-doctor
lib/        common, checks, apps, buildpack, db, backup
templates/  app@.service, nginx server blocks, post-receive, timers
provision/  build-vm.sh, lab1.sh, lab2.sh, nftables.conf, sync.sh
tests/      bats suite, detection scoreboard, cgroup and restore drills
examples/   a FastAPI app and a Vite app
docs/       the above
```

## State

Milestones 1–47 of 50 complete (**94%**). `shellcheck -x` clean across every
script, 22 bats tests passing, and CI runs both on an `archlinux` container
plus an assertion that the fault injector still refuses to run there.

Remaining: a PKGBUILD, a signed pacman repository, and a timed rebuild from
scratch.
