# heroky: every decision, and why

A walk through the repository and the reasoning behind each choice, written
as the questions someone is likely to ask.

---

## The sixty-second version

heroky is a platform-as-a-service on bare Arch Linux. You `git push` to a
server and your app is live, with its own Linux user, a systemd unit, cgroup
limits, an nginx server block, TLS, config vars, immutable releases and
instant rollback. No Docker, no Kubernetes, no cloud, no Ansible.

It also ships its own chaos tests (`heroky-break`, twelve faults) and its own
health checks (`heroky-doctor`, sixteen checks), and the health checks are
scored against the faults so the detection rate is a measurement rather
than a claim.

The purpose is understanding. Every feature a platform hides is implemented
here with the plain Linux primitive underneath it.

---

## The file-by-file tour

### `bin/`

| File | What it does |
|---|---|
| `heroky` | The CLI. Dispatches `apps:*`, `config:*`, `db:*`, `tls:*`, `backup:*`, `releases`, `rollback`, `logs`, `ps`. Also the entry point the deploy hook calls as `_deploy`. |
| `heroky-break` | Injects one of twelve faults. Calls `require_lab_host` before anything else. |
| `heroky-doctor` | Runs the checks, prints PASS/WARN/FAIL, exits 0/1/2. `--porcelain` for scripts. |

**Why is it `heroky-break` and not `break`?** Because `break` is a bash
reserved word. A command named `break` can never be invoked as a bare word —
the shell consumes it first. I found this by installing it and watching
`break --list` return "only meaningful in a `for', `while', or `until' loop".
`heroky break <fault>` dispatches to it for ergonomics.

### `lib/`

| File | What it does |
|---|---|
| `common.sh` | Logging, `die`, the `require_lab_host` guard, and the `ensure_*` idempotency helpers. |
| `checks.sh` | The sixteen health checks. One function each, returning 0/1/2. |
| `apps.sh` | App lifecycle: create, deploy, release, roll back, destroy, nginx rendering, TLS. |
| `buildpack.sh` | Detect python or static, build it, write `.heroky/start`. |
| `db.sh` | Postgres role and database per app, plus the lock-down. |
| `backup.sh` | Archive, dump, ship, prune, restore. |

**Why does `common.sh` not set `set -euo pipefail`?** Because it is sourced,
never executed. A library that changes the caller's shell options is a
library that breaks the caller. The top-level scripts set it themselves.

**What does `set -euo pipefail` actually do?**

- `-e` — exit on any unhandled non-zero status.
- `-u` — treat an unset variable as an error, so a typo in a variable name
  fails loudly instead of expanding to an empty string. This is the one that
  prevents `rm -rf "$PREFX/stuff"` from becoming `rm -rf /stuff`.
- `-o pipefail` — a pipeline fails if *any* stage fails, not just the last.
  Without it, `false | tee log` succeeds.

It bit me twice, and both are worth knowing:

1. `tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20` — when `head` has what it
   needs it exits, `tr` gets SIGPIPE, and `pipefail` turns that into a fatal
   error. Fixed by reading a bounded amount first: `head -c 64 /dev/urandom |
   base64 | tr -dc ... | cut -c1-20`.
2. `doctor` exits 2 by design when it finds a failure. The scoreboard script
   called it in a pipeline, and `set -e` killed the script the moment
   anything was actually wrong — exactly when it was needed. Fixed with an
   explicit `|| true` and a comment saying why.

### `templates/`

| File | What it does |
|---|---|
| `app@.service` | One systemd template unit for every app. |
| `heroky.slice` | The cgroup grouping every app, with a combined ceiling. |
| `post-receive` | The git hook that turns a push into a deploy. |
| `nginx-proxy{,-tls}.conf.tmpl` | Server block for a process-based app. |
| `nginx-static{,-tls}.conf.tmpl` | Server block for a built static app. |
| `nginx-default.conf.tmpl` | The catch-all that claims `default_server`. |
| `heroky-doctor.{service,timer,cron}` | Scheduling, both ways, for comparison. |
| `heroky-backup.{service,timer}` | The nightly backup. |

### `provision/`

| File | What it does |
|---|---|
| `build-vm.sh` | Creates a VM and installs Arch into it, unattended. |
| `lab1.sh` | Turns a bare Arch box into the platform. Idempotent. |
| `lab2.sh` | The backup server. Idempotent. |
| `nftables.conf` | The firewall ruleset. |
| `sync.sh`, `ssh-alias.sh`, `host-hosts.sh` | Developer-side helpers. |

---

## Design decisions

### Why a systemd template unit instead of one unit per app?

`app@.service` is a single file. `systemctl start app@demo-api` sets `%i` to
`demo-api`, and `User=%i`, `EnvironmentFile=/srv/apps/%i/env` and
`WorkingDirectory=/srv/apps/%i/current` all follow from it.

Without templates, creating an app would mean generating another unit file,
and changing a hardening option would mean regenerating all of them — with
the drift that implies. One file means every app gets the same security
properties by construction.

### Why is flipping the symlink two commands?

```bash
ln -sfn "$release" "$home/.current.tmp"
mv -Tf "$home/.current.tmp" "$home/current"
```

Because `ln -sfn` on an **existing** symlink is not atomic. It unlinks the
old one and creates a new one — two syscalls, with a window in between where
`current` does not exist. A request arriving in that window gets a 404 or a
502.

`mv -T` over an existing path is a single `rename(2)`, which POSIX requires
to be atomic. There is no instant at which a reader sees a missing or
half-written `current`. `-T` matters too: without it, `mv` would move the
symlink *into* the target directory rather than replacing it.

This is the same trick behind atomic file writes (`write to tmp, rename over`)
and it is why `rename()` is restricted to a single filesystem.

### Why are releases immutable?

Because that is what makes rollback instant. The previous release still has
its virtualenv and its build output sitting on disk, so rolling back is one
symlink flip and a restart — **0.19 seconds measured**, versus a full
rebuild. It also means a deploy can never half-apply: either the new release
is complete and the symlink moves, or it does not and nothing changed.

Keeping five is the tradeoff. Each python release carries its own venv, so
disk use is real.

### Why does the build run as the app user?

A build runs arbitrary code from the repository — `setup.py`, npm lifecycle
scripts, whatever a dependency does at install time. None of that should run
as root. `runuser -u "$app"` drops to the app's own uid first, so the worst a
malicious dependency can do is corrupt the app it belongs to.

### Why does the git user have a sudoers rule at all?

The hook runs as `git`, which needs to create directories owned by other
users, write systemd units and reload nginx. Rather than give it root:

```
git ALL=(root) NOPASSWD: /usr/local/bin/heroky _deploy *
```

One command, one subcommand. Someone who steals the deploy key can deploy;
they cannot add a user or read `/etc/shadow`. The git user's shell is
`git-shell`, which accepts `git-receive-pack` and refuses an interactive
login.

**The honest weakness:** the wildcard means they can pass any argument to
`_deploy`. `validate_app_name` constrains it to `[a-z0-9-]{1,32}`, so it
cannot become a path traversal, but a sudoers wildcard is always worth
scrutinising. A stricter version would list each app explicitly, or use a
dedicated setuid-free helper with no arguments.

### Why is the env file 600, and why does that matter?

Config vars hold database passwords and API keys. Mode 600 owned by the app's
uid means only that app and root can read it. Demonstrated:

```console
$ sudo -u demo-web cat /srv/apps/demo-api/env
cat: /srv/apps/demo-api/env: Permission denied
```

systemd reads `EnvironmentFile=` as root *before* dropping to `User=`, so the
restrictive mode costs nothing.

### Why `envsubst` with an explicit variable list?

```bash
envsubst '${APP} ${PORT}' < template > output
```

Bare `envsubst` substitutes **every** `$NAME` it finds. nginx configs are
full of nginx's own runtime variables — `$host`, `$remote_addr`,
`$proxy_add_x_forwarded_for`, `$uri`. Without the explicit list they would all
be replaced with empty strings, and the result would be a config that loads
fine and silently sends empty headers.

### Why `nginx -t` before every reload?

Because a failed reload is a *latent* outage. nginx refuses to apply a broken
config and keeps serving the old one, so everything looks fine — until
something restarts it, and the site goes down with no related change. I
injected exactly this (incident 7): `nginx -t` failed, `systemctl reload`
failed, and `curl` still returned 200.

`doctor` therefore runs `nginx -t` as a check: the on-disk config being
invalid is a failure even while the running config is fine.

### Why a catch-all `default_server`?

nginx treats the **first** server block matching a `listen` as the default
for any request whose `Host` matches no `server_name`. Once per-app blocks
are included, whichever app sorts first silently becomes the default and
answers for unknown hostnames — I hit this, and `curl localhost` started
redirecting into an app. `00-default.conf` claims the role explicitly and
returns 404, plus a `/healthz` endpoint for the proxy itself that is
independent of any app.

### What makes a script idempotent, and why does it matter?

Running it twice is safe and the second run changes nothing. Every action is
guarded by a test of current state:

```bash
ensure_line() {
    grep -qxF "$line" "$file" && return 1
    printf '%s\n' "$line" >> "$file"
}
```

Without the guard, the second run appends a duplicate; after ten runs the
file is nonsense. `provision/lab1.sh` counts its changes and prints
`changes: 0` on a second run, which is the test.

The reason it matters: a non-idempotent script can only be run on a fresh
machine. An idempotent one can be run on a live server to converge it, which
is what makes it a description of the desired state rather than a one-shot
installer. That is the same idea as Ansible, Puppet and a Kubernetes
controller's reconcile loop.

The subtle part is **converging** rather than skipping. Arch's `git` package
already creates a `git` user with home `/`. The first version of my script
saw the user existed and moved on — and sshd then looked for
`authorized_keys` in the wrong place, so pushes failed. Idempotent means
"make it match", not "skip if present".

### Why does `break` have a hostname guard, and why does it fail closed?

Because it fills disks, kills services and deletes default routes. Run on a
laptop it would be a very bad afternoon.

```bash
host="$(cat /proc/sys/kernel/hostname 2>/dev/null || hostname 2>/dev/null || true)"
case "$host" in
    lab*) return 0 ;;
    *) exit 3 ;;
esac
```

It reads `/proc/sys/kernel/hostname` first because the `hostname` binary comes
from `inetutils` and may not be installed — which is exactly what happened on
my host, and the guard correctly refused rather than guessing. An unreadable
hostname is treated as "not a lab". CI asserts the refusal, so the guard
cannot silently regress.

### Why may `doctor` not read `break`'s state file?

`break` records what it injected in `/var/lib/heroky/break.state`. If
`doctor` read it, the scoreboard would be measuring whether one of my scripts
can read a file written by another of my scripts. It must find faults by
looking at the system.

The first scoreboard run scored **9 of 12**, and all three misses were real
bugs. The write-up keeps them.

### Why does `heroky-doctor.service` set `SuccessExitStatus=0 1 2`?

`doctor` exits 1 for warnings and 2 for failures. Both mean "it ran correctly
and found something", not "the unit failed".

Without this there is a feedback loop: a failing `doctor` marks its own unit
failed, and `doctor`'s `check_failed_units` then reports that failed unit —
so a single real problem makes the health checker permanently unhealthy and
hides what it actually found.

### Why a systemd timer rather than cron (and why ship both)?

Both are installed so the comparison is concrete. The timer wins on:

- **dependency ordering** — `After=network-online.target`; cron just fires.
- **catch-up** — `Persistent=true` runs a missed job at the next boot.
- **no overlap** — `OnUnitActiveSec=` measures from when the last run
  *finished*, so a slow run cannot stack on the next. `OnCalendar` would fire
  on wall clock regardless.
- **state** — `systemctl status` shows whether the last run succeeded. Cron
  has no such record.
- **logging** — output goes to the journal, tagged by unit. With cron you
  redirect to a file by hand.
- **sandboxing** — the same `Protect*` options as any unit.

Cron wins on being the same everywhere and fitting on one line.

### What does `MemoryMax=` actually do?

It sets the memory cgroup's limit. When the processes inside exceed it, the
kernel runs the OOM killer **scoped to that cgroup**:

```
oom-kill:constraint=CONSTRAINT_MEMCG,oom_memcg=/heroky.slice/cgtest-mem.service
Memory cgroup out of memory: Killed process 1248 (python)
Peak memory: 256 MiB (limit was 256 MiB)
```

`CONSTRAINT_MEMCG` is the key word: the machine still had 2.5 GB free. A
leaking app kills itself instead of taking the server down.

`CPUQuota=50%` writes `50000 100000` to `cpu.max` — 50 ms of every 100 ms
period. Four busy loops got exactly 50.0% of one core and were throttled 130
times. Unconstrained they would have taken all four cores.

The slice exists because per-app limits are not enough: twenty apps each
under 256 MiB can still exhaust a 2.8 GB machine.

### Why does `doctor` time out on every network check?

Because a health checker that hangs is worse than none — it stops reporting
at exactly the moment you need it. I learned this directly: while testing the
DNS fault, a bare `getent hosts example.com` against a black-hole resolver
hung for minutes and had to be killed. That is also precisely how a broken
resolver takes an application down: every request hangs rather than failing.

---

## Linux questions this project answers

### What actually happens on `ssh lab1`?

`~/.ssh/config` supplies the hostname, user and key. The client and server
negotiate, the server sends a challenge, the client signs it with the private
key, and the server verifies against `authorized_keys`. The private key never
leaves the client. heroky disables `PasswordAuthentication` and
`PermitRootLogin`, so a key is the only way in.

### Hard link versus symlink?

A hard link is another directory entry pointing at the same inode; the file
exists while any link remains. A symlink is a small file containing a path,
resolved at access time. `current` is a symlink because it must point across
to a release directory and be replaceable atomically — and because
`readlink` makes "what is live" inspectable.

### Why did `du` show nothing when `df` said 512 MB were used?

A deleted file held open. Unlinking removes the *name*; the inode and its
blocks survive while any file descriptor refers to it. `du` walks directory
entries, so a file with no name is invisible to it; `df` asks the filesystem,
which still counts the blocks. `lsof +L1` finds them — link count 0.

The real-world version is a log rotated out from under a daemon that never
reopened it, which is why logrotate has `copytruncate` and `postrotate`.

### Why can "no space left on device" happen with free space?

Inodes. An ext4 filesystem gets a fixed number at `mkfs` time (about one per
16 KB) and it cannot be grown afterwards. `df -h` showed 1% used while
`df -i` showed 100%.

### What does load average mean?

A one-minute exponentially damped average of runnable plus uninterruptible
processes. It is meaningless without the core count: load 4 saturates a
4-core VM and idles a 32-core host.

It also **lags**. Right after starting four busy loops the load still read
0.32; sixty seconds later, 2.27. For "what is happening now" use `ps` or
`top`; read load average for trend. This is why `doctor` warns at 0.7× cores
— N busy loops on N cores converge on exactly N, so a "greater than cores"
threshold never fires for the commonest saturation case. That bug cost a
missed detection in the first scoreboard run.

### What are the standard file descriptors and what does `2>&1` do?

0 stdin, 1 stdout, 2 stderr. `2>&1` makes fd 2 point at whatever fd 1 points
at. Order matters: `cmd >file 2>&1` sends both to the file, while
`cmd 2>&1 >file` sends stderr to the *old* stdout and only stdout to the file.

### How does DNS resolution actually work on a systemd box?

Not the way `/etc/resolv.conf` suggests. `/etc/nsswitch.conf` has:

```
hosts: mymachines resolve [!UNAVAIL=return] files myhostname dns
```

`resolve` comes **before** `dns`, so glibc hands lookups to systemd-resolved
over varlink, and resolved uses its own configuration — it never reads
`resolv.conf`. Breaking resolution properly took three things: the global
`DNS=`, the **per-link** nameserver (which DHCP sets and which overrides the
global one), and a cache flush. Only `dig`, which parses `resolv.conf`
itself, failed with the first attempt.

### DNS broken or network broken?

| Test | DNS | Network |
|---|---|---|
| `ping 1.1.1.1` | works | `Network is unreachable` |
| `ping a-name` | fails | fails |
| `ip route` | default present | no default |

`Network is unreachable` is the kernel saying it has no route to try, which
is instantly distinguishable from a timeout — a timeout means packets left
and nothing came back.

### 403 versus 404 versus 502?

403 is almost always filesystem permissions, 404 a path problem, 502 the
upstream being down. For a 403, `namei -l /path/to/file` prints every
component's mode in one shot — a 403 can come from any directory in the
chain, not just the file. Directories need the **execute** bit to be
traversed; read alone is not enough.

---

## "Why not just use Docker?"

The honest answer is: for packaging and filesystem isolation, you should.
What this project shows is that most of what people attribute to containers
is plain Linux, and predates Docker by years.

| heroky | Docker | Kubernetes |
|---|---|---|
| `MemoryMax=256M` | `--memory=256m` | `resources.limits.memory` |
| `CPUQuota=50%` | `--cpus=0.5` | `resources.limits.cpu` |
| `User=%i` | `USER` | `securityContext.runAsUser` |
| `NoNewPrivileges=yes` | `--security-opt=no-new-privileges` | `allowPrivilegeEscalation: false` |
| `CapabilityBoundingSet=` | `--cap-drop=ALL` | `capabilities.drop: [ALL]` |
| `SystemCallFilter=` | the default seccomp profile | `seccompProfile` |
| `ProtectSystem=strict` | read-only image layers | `readOnlyRootFilesystem` |
| `PrivateTmp=`, `ProtectHome=` | mount namespaces | the same, via the runtime |
| `Restart=always` | `--restart=always` | a ReplicaSet |
| release + symlink flip | a new image tag | a rolling Deployment update |
| `heroky rollback` | `docker run <old tag>` | `kubectl rollout undo` |
| nginx server block | a published port | a Service plus Ingress |
| `env` at 600 | `--env-file` | a Secret |
| `heroky.slice` | — | a namespace `ResourceQuota` |

Docker and systemd use the **same kernel features**: cgroups for limits,
namespaces for isolation, seccomp for syscalls, capabilities for privilege.

What containers genuinely add, and heroky does not have:

1. **Filesystem isolation by image.** Every app here shares the host root
   filesystem (read-only). `RootDirectory=`/`RootImage=` would close this,
   and that is essentially what a container image is.
2. **Dependency packaging.** A container ships its own libc. Here, upgrading
   Python on the host can break every python app at once.
3. **Portability.** An image runs anywhere; these units run on this Arch box.

And KubeVela, which I contribute to, sits one layer above all of this: an
Application resource describes the app, and controllers reconcile it into
Deployments, Services and Ingresses — the same reconcile-to-desired-state
loop that an idempotent provisioning script implements by hand.

---

## Things that went wrong, and what they taught

These are in the repository on purpose. Each is a real failure with real
output.

| What broke | Cause | Lesson |
|---|---|---|
| Deploy aborted on the second push | `app_write_nginx` returns 1 for "unchanged"; a bare call under `set -e` killed the deploy | A return-code convention and `set -e` have to be designed together |
| A failed deploy became a rollback target | the release directory survived a failure after the build | A release should exist only if it was once live |
| `curl localhost` redirected into an app | an app's server block silently became nginx's `default_server` | Claim `default_server` explicitly |
| `break dns-broken` did not break DNS | NSS routes to systemd-resolved, and the per-link DHCP nameserver beats the global one | Know the real resolution path, not the folk version |
| `doctor` missed the CPU hog | threshold was `load > cores`; N loops on N cores converge on exactly N | Pick thresholds from how the metric behaves, not from intuition |
| `doctor` missed the squatted port | the check asked "is anything listening", and the squatter was | Check *who* holds the resource |
| `doctor` missed the crash loop | it scanned only `app@*` units, then an off-by-one in `substr($0, 12)` read every `NRestarts` as 0 | `sub(/^Name=/, "")` has no fencepost to get wrong |
| `pg_restore` failed | it runs as `postgres`, which cannot read root's 700 backup directory | Redirect on stdin; root opens the file and passes the descriptor |
| The restore invalidated its own credential | it minted a new password while the restored env held the old `DATABASE_URL` | Restore the credential, do not regenerate it |
| The restore drill contradicted itself | it computed the verdict from one set of probes and printed a later set | Sample once, report that sample |
| Grafana ignored its provisioning | `provisioning = conf/provisioning` resolves relative to the working directory | Relative paths in config files are resolved against something — find out what |
| **Both VMs died at once** | the host filesystem hit 99%; qcow2 images are sparse and grow on write | Provision for a thin disk's *maximum* size; simultaneous failure points at a shared dependency |

The last one is the one I would raise myself. I checked free space before
creating the VMs and concluded there was room — but I measured the images at
creation, not at their 9 GB maximum. ext4's journal replayed cleanly and
nothing was lost, but `doctor` could not have caught it: it runs *inside*
lab1 and cannot see the layer it sits on. That is the same blind spot a
container has about its node.

---

## Known limitations

Worth stating before being asked.

1. **No filesystem isolation between apps.** They share the host root,
   read-only. `RootImage=` would fix it.
2. **One server.** No scheduler, no multi-host anything. Adding a second node
   means service discovery and shared storage — which is where Kubernetes
   starts earning its complexity.
3. **One process per app.** No `web`/`worker` scaling; the Procfile's `web`
   line is all that is honoured.
4. **Ports are derived by hash**, so two app names could collide. A registry
   would fix it; the tradeoff is documented rather than hidden.
5. **Zero-downtime deploys are not guaranteed for proxied apps.**
   `systemctl restart` stops the old process before the new one is ready, so
   there is a sub-second window of 502s. Real zero-downtime needs two ports
   and an nginx upstream switch, or socket activation.
6. **The sudoers rule uses a wildcard.** Constrained by
   `validate_app_name`, but an explicit list would be stricter.
7. **Self-signed TLS.** Fine for a lab; a public deployment needs ACME.
8. **No alerting.** `doctor` reports, Grafana displays, but nothing pages
   anyone. Alertmanager is the missing piece.
9. **No host-level monitoring.** Incident 13 proved the gap.

---

## Questions I would ask me

**"Walk me through what happens when you run `git push lab1 main`."**
See the deploy path in [architecture.md](architecture.md). The short version:
sshd authenticates the key as the `git` user, whose shell is `git-shell`;
objects land in the bare repo; `post-receive` reads `<old> <new> <ref>` on
stdin and ignores anything but `main`; it calls `sudo heroky _deploy`, the
single command it is permitted; that checks the tree out into a timestamped
release with `git archive`, builds it as the app's own user, renders the
nginx config, flips `current` with an atomic rename, restarts the unit and
prunes old releases.

**"Your app is returning 502. Walk me through it."**
502 means nginx could not reach the upstream, so the app is down or not
listening. `systemctl status app@demo-api` and `heroky logs demo-api` first —
if it is in `activating (auto-restart)` it is crash-looping, and the journal
has the application's own error. If the unit is active, check it is listening
where nginx expects: `ss -ltnp | grep 8551`. If it is listening, check nginx's
own error log for the upstream address. `doctor` collapses all of that into
one command.

**"How do you know your health checks work?"**
I inject each of twelve faults and record whether `doctor` notices, diffing
against a baseline so a lingering failure cannot give later faults spurious
credit. It scores 12/12 now and scored 9/12 first — the three misses are
documented with their causes.

**"What would you do differently?"**
Size the host disk for the maximum size of thin-provisioned images, add a
health check that runs *outside* the VMs, and implement zero-downtime deploys
with two ports and an upstream switch rather than `systemctl restart`.

**"What is the single thing you would keep from this?"**
That the abstractions are thin. "Dyno" is a systemd unit. "Buildpack" is an
`if` statement. "Rollback" is a symlink. Knowing that means that when a
platform breaks, there is always a layer underneath to go and look at — and
incident 13 is the proof, because the thing that broke was not in the
platform at all.
