# heroky: milestone log

47 of 50 milestones complete — **94%**.

Each row records the milestone, how it was proved, and where the evidence
lives. "Done when" is the check that had to pass before the milestone
counted.

## Phase 1 — Foundations and the lab (1–11, 22%)

| # | Milestone | Done when |
|---|---|---|
| 1 | Project home: repo layout, git init, README, .gitignore | `git log --oneline` shows the first commit |
| 2 | Reading the system: the filesystem hierarchy | [docs/linux-map.md](docs/linux-map.md) |
| 3 | Finding things: find, grep, pipes, redirection | [docs/find-cheatsheet.md](docs/find-cheatsheet.md) |
| 4 | First script, PATH, shell startup files | `hello` runs from `/tmp`; `which hello` resolves into the repo |
| 5 | Permissions, ownership, umask, groups | per-app users and the 600 env file, proved in milestone 35 |
| 6 | Virtualization: qemu, libvirt, the default network | `virsh list --all` works; `virsh net-info default` active |
| 7 | Create lab1 and partition its disk | `sfdisk`, `mkfs.fat`, `mkfs.ext4` on `/dev/nbd0` |
| 8 | Install Arch: pacstrap, genfstab, arch-chroot, systemd-boot | VM boots off disk, `hostnamectl` shows lab1 |
| 9 | Admin user, sudo, systemd-networkd, key-based SSH | `ssh lab1` logs in with a key and no password |
| 10 | Hardening and snapshots | `ssh root@lab1` → `Permission denied (publickey)`; snapshot `clean-base` |
| 11 | Second disk mounted at /srv via fstab UUID | `findmnt /srv` survives a reboot |

Evidence: [docs/lab1-install.md](docs/lab1-install.md),
[provision/build-vm.sh](provision/build-vm.sh)

## Phase 2 — Observe and break (12–24, 48%)

| # | Milestone | Done when |
|---|---|---|
| 12 | First service: nginx enabled and serving | `curl -I localhost` → 200, `systemctl is-enabled nginx` |
| 13 | Processes, signals, load average vs core count | load climbs 0.32 → 2.27 under four hogs on four cores |
| 14 | Disk and memory: df, du, free | the largest directories found in one pipeline |
| 15 | Text processing I: generate traffic, analyse the access log | one pipeline prints the top 5 URLs with counts |
| 16 | Text processing II: awk and sed | [docs/log-report.md](docs/log-report.md) |
| 17 | `break` skeleton, the lab-only guard, disk-full | refuses on the host with exit 3; CI asserts it |
| 18 | Runaway CPU and a memory hog | OOM kill found in `journalctl -k` with `CONSTRAINT_MEMCG` |
| 19 | Wrong permissions → nginx 403 | diagnosed with `ls -ld` and `namei -l` |
| 20 | Port already taken, and a broken nginx config | `ss -ltnp` names the squatter; `nginx -t` names the line |
| 21 | Broken DNS versus broken network | by-IP works, by-name fails vs `Network is unreachable` |
| 22 | Inodes exhausted, and a deleted file held open | `df -i` at 100% with 1% bytes; `lsof +L1` shows NLINK 0 |
| 23 | Missing fstab mount, and a crash-looping service | `findmnt` empty; `NRestarts` climbing |
| 24 | `break --random` and the snapshot workflow | 13 incidents documented; revert restores a healthy lab1 |

Evidence: [INCIDENTS.md](INCIDENTS.md) — 13 postmortems with real output,
including one unplanned outage.

## Phase 3 — `doctor` (25–30, 60%)

| # | Milestone | Done when |
|---|---|---|
| 25 | `doctor` skeleton: functions, exit codes, PASS/WARN/FAIL | runs and prints a summary line |
| 26 | System checks: load, memory, disk, inodes | each turns red under the matching fault |
| 27 | Service, port and HTTP checks | failed units, wrong port owner, bad status detected |
| 28 | Log checks: 5xx rate, OOM kills, phantom disk use | scoreboard reaches **12 of 12** |
| 29 | Tests: bats and shellcheck | 22 tests pass; `shellcheck -x` clean; CI runs both |
| 30 | Scheduling: a systemd timer and a cron job, compared | both have run and logged; comparison in the templates |

Evidence: [docs/doctor-scoreboard.md](docs/doctor-scoreboard.md) — including
the three misses on the first run and why each was a real bug. Tag `v0.1`.

## Phase 4 — `git push` deploys (31–40, 80%)

| # | Milestone | Done when |
|---|---|---|
| 31 | Git server and idempotency | the push succeeds; a second provision run reports `changes: 0` |
| 32 | `post-receive` and atomic releases | two pushes, two releases, `current` on the newest |
| 33 | Per-app Linux users | each app has its own uid, directories and ownership |
| 34 | systemd template unit | `systemctl status app@demo-api` running as `demo-api` |
| 35 | Config vars | the app sees the new value; another user is denied the env file |
| 36 | Python buildpack | a pushed FastAPI app answers through nginx |
| 37 | nginx per app, rendered with envsubst | `curl -H 'Host: demo-api.lab'` reaches the app |
| 38 | Static buildpack | a pushed Vite app is served from `dist/` off disk |
| 39 | Rollback and release pruning | rolled back in **0.188s**; only the last 5 kept |
| 40 | HTTPS with a self-signed CA | `curl --cacert` verifies; http redirects to https |

Evidence: [docs/architecture.md](docs/architecture.md). Tag `v0.2`.

## Phase 5 — Production-grade (41–47, 94%)

| # | Milestone | Done when |
|---|---|---|
| 41 | Firewall: nftables, only 22/80/443 | 8551, 9999, 3000 and 5432 blocked from the host |
| 42 | Sandboxing the app unit | `systemd-analyze security`: **9.2 UNSAFE → 1.5 OK** |
| 43 | Resource limits and slices | OOM at exactly 256 MiB; four loops throttled to 50.0% of a core |
| 44 | PostgreSQL add-on | each app refused `CONNECT` on the other's database |
| 45 | Backups to a second machine | tar+zstd and pg_dump, rsynced to lab2, on a timer |
| 46 | Restore drill, timed | total loss → both apps serving in **31s**, 7/7 rows intact |
| 47 | Monitoring | Prometheus and Grafana; dashboard screenshot in docs |

Evidence: [docs/security-hardening.md](docs/security-hardening.md),
[docs/restore-drill.md](docs/restore-drill.md),
[docs/monitoring.md](docs/monitoring.md).

## Phase 6 — Packaging and shipping (48–50)

| # | Milestone | State |
|---|---|---|
| 48 | PKGBUILD, makepkg, namcap | not started |
| 49 | A signed pacman repository served over nginx | not started |
| 50 | CI plus a timed rebuild from scratch | CI done; the timed rebuild is not |

CI already runs `shellcheck -x` and `bats` in an `archlinux` container, and
asserts that the fault injector refuses to run there.

## What the faults taught

The twelve injected faults and the one real outage are the part of this
project with the most carry-over. Each one is written up in
[INCIDENTS.md](INCIDENTS.md) with the commands used, the real output, and the
lesson — including:

- `du -sh dir/*` silently skips dotfiles; `du -xh --max-depth=1 dir` does not
- "no space left on device" has two causes, and `df -i` separates them in one command
- load average is a lagging one-minute average and is meaningless without the core count
- a failed `nginx -t` is a latent outage: the old config keeps serving
- on a systemd box, `/etc/resolv.conf` is usually not where resolution is decided
- `lsof +L1` finds the space that `du` cannot see
- a mount point that becomes a plain directory is silent data loss
- thin-provisioned disks must be sized for their maximum, not their current size
