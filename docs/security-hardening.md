# Sandboxing and resource limits

What `templates/app@.service` buys, measured rather than asserted. All output
here is real, from `lab1` with `demo-api` deployed.

## 1. Sandboxing: 9.2 UNSAFE → 1.5 OK

`systemd-analyze security` scores a unit from 0 (locked down) to 10 (can do
anything). To get an honest "before", I installed the same app under a second
unit with no hardening directives at all — just `User=`, `WorkingDirectory=`,
`EnvironmentFile=` and `ExecStart=` — and measured both.

```
$ systemd-analyze security app-unhardened@demo-api.service | tail -1
→ Overall exposure level for app-unhardened@demo-api.service: 9.2 UNSAFE :-{

$ systemd-analyze security app@demo-api.service | tail -1
→ Overall exposure level for app@demo-api.service: 1.5 OK :-)
```

The app serves identical traffic in both cases. Nothing was given up for the
score.

### What the unhardened unit was exposing

```
✗ SystemCallFilter=~@swap        Service does not filter system calls      0.2
✗ SystemCallFilter=~@reboot      Service does not filter system calls      0.2
✗ SystemCallFilter=~@raw-io      Service does not filter system calls      0.2
✗ SystemCallFilter=~@privileged  Service does not filter system calls      0.2
✗ SystemCallFilter=~@mount       Service does not filter system calls      0.2
✗ UMask=                         Files are world-readable by default       0.1
```

A web app with no syscall filter can call `reboot()`, `mount()` and raw I/O.
It will never need to. The filter is not about expecting the app to try — it
is about what an attacker who gets code execution inside it can reach.

### Which directives did the work

Roughly in order of how much each moved the number:

| Directive | Why it matters here |
|---|---|
| `CapabilityBoundingSet=` (empty) | The single biggest win. An app listening on a high port needs **no** capabilities — `CAP_NET_BIND_SERVICE` is only required below 1024, and heroky allocates from 8000. Dropping all of them removed about twenty separate findings at once. |
| `SystemCallFilter=@system-service` | An allow-list, not a deny-list. Anything outside the set returns `EPERM` rather than being added to a blocklist someone has to maintain. |
| `ProtectSystem=strict` | The entire filesystem becomes read-only, which is why the unit has to name `ReadWritePaths=/srv/apps/%i/shared`. An app that cannot write to `/etc` cannot persist a backdoor there. |
| `PrivateTmp=yes` | A private `/tmp`, so two apps cannot see each other's temporary files or collide on predictable names. |
| `ProtectHome=yes` | `/home` is invisible. An app has no business reading developers' home directories. |
| `NoNewPrivileges=yes` | No `setuid` binary can raise privileges, so even a vulnerable `sudo` on the box is unreachable from inside. |
| `ProtectProc=invisible`, `ProcSubset=pid` | `/proc` shows only this app's own processes, so one app cannot enumerate what else runs on the host. |
| `UMask=0077` | Files the app creates are readable only by the app. |

### What is left, and why

```
✗ RestrictAddressFamilies=~AF_(INET|INET6)   may allocate Internet sockets   0.3
✗ SystemCallFilter=~@privileged              @privileged is in @system-service 0.2
✗ RestrictAddressFamilies=~AF_UNIX           may allocate local sockets      0.1
✗ RootDirectory=/RootImage=                  runs within the host's root     0.1
✗ MemoryDenyWriteExecute=                    may create W+X memory mappings  0.1
```

These are the irreducible ones for this workload:

- **Internet sockets** — it is a web server. Removing this removes the app.
- **AF_UNIX** — needed to talk to the journal.
- **`@privileged` inside `@system-service`** — systemd's own curated set
  includes a few privileged calls. Narrowing it further would mean
  maintaining a bespoke allow-list per app, which breaks on the first
  dependency upgrade.
- **Host root directory** — fixing this means `RootDirectory=` or
  `RootImage=`, i.e. giving each app its own filesystem image. That is
  essentially what a container does, and it is the honest answer to "why
  would I use Docker instead": this is the boundary where hand-rolled
  isolation stops and image-based isolation starts.
- **`MemoryDenyWriteExecute`** — deliberately left off. CPython's JIT-free
  interpreter is fine with it, but many native wheels are not, and an app
  that will not start is worse than one point of exposure.

## 2. Resource limits: the cgroup actually holds

From `tests/cgroup-containment.sh`, which reads the limits off the live unit
rather than hardcoding them.

```
App:          demo-api
Slice:        heroky.slice
MemoryMax:    268435456 bytes (256 MiB)
CPUQuota:     50% of one core
Machine has:  2830 MiB, 4 cores
```

### Memory

A process allocating 8 MiB at a time, forever, as the app's own user:

```
Result:       oom-kill
Peak memory:  256 MiB (limit was 256 MiB)

kernel: oom-kill:constraint=CONSTRAINT_MEMCG,...,
        oom_memcg=/heroky.slice/cgtest-mem.service,
        task_memcg=/heroky.slice/cgtest-mem.service,task=python,pid=1248,uid=967
kernel: Memory cgroup out of memory: Killed process 1248 (python)
        total-vm:279576kB, anon-rss:261520kB
```

Peak memory equals the limit exactly, and the machine still had over 2 GB
free. `CONSTRAINT_MEMCG` is the important word: the kernel killed it because
of a **cgroup** limit, not because the machine was out of memory. A leaking
app takes itself down and nothing else — which is the difference between one
app's bug and an outage.

### CPU

Four busy loops, each trying to occupy a whole core, under a 50% quota:

```
cpu.max:   50000 100000          (50,000us of every 100,000us period)

Over 10 seconds of wall clock they were allowed:
    50.0% of one core  (5000903 microseconds of CPU)
    throttled 130 times, for 45374597 microseconds in total
```

Unconstrained, those four loops would have taken 400% — all four cores. They
got exactly 50.0%. `nr_throttled=130` is the kernel's own count of how many
times it stopped them, which is what makes this a measurement rather than a
claim.

### The slice

```
/                                     176      -   381.2M
system.slice                           18      -    96.8M
heroky.slice                            6      -    73.1M
heroky.slice/app@demo-api.service       1      -      34M
```

Per-app limits alone are not enough: twenty apps each within a 256 MiB cap
can still exhaust a 2.8 GB machine. `heroky.slice` caps all of them together
at 1 GB and 200% CPU, so the platform has a ceiling independent of how many
apps are deployed.

## How this maps to containers

Every mechanism here is the same one a container runtime uses — Docker and
Kubernetes did not invent any of it:

| heroky | Docker | Kubernetes |
|---|---|---|
| `MemoryMax=256M` | `--memory=256m` | `resources.limits.memory` |
| `CPUQuota=50%` | `--cpus=0.5` | `resources.limits.cpu` |
| `Slice=heroky.slice` | — | a namespace `ResourceQuota` |
| `User=%i` | `USER` in the Dockerfile | `securityContext.runAsUser` |
| `NoNewPrivileges=yes` | `--security-opt=no-new-privileges` | `allowPrivilegeEscalation: false` |
| `ProtectSystem=strict` | a read-only image layer | `readOnlyRootFilesystem: true` |
| `SystemCallFilter=` | the default seccomp profile | `seccompProfile` |
| `CapabilityBoundingSet=` | `--cap-drop=ALL` | `capabilities.drop: ["ALL"]` |

The one row with no equivalent is `RootDirectory=`/`RootImage=`: filesystem
isolation by image. That is the genuine thing containers add on top of what
is here, and the reason the honest answer to "why not Docker" is "packaging
and filesystem isolation", not "resource limits".
