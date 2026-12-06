# Incident log

Twelve faults injected into `lab1` with `heroky-break`, diagnosed by hand, and
written up. Every command and every piece of output below is real, captured
from the lab.

The rule I followed: **diagnose before healing.** `heroky-break` records what it
injected in `/var/lib/heroky/break.state`, and `doctor` is forbidden from
reading that file — otherwise the detection scoreboard in
[docs/doctor-scoreboard.md](docs/doctor-scoreboard.md) would be measuring
nothing.

Before every drill: `virsh snapshot-create-as lab1 healthy-nginx`. The reliable
undo is `virsh snapshot-revert lab1 healthy-nginx`; `heroky-break --heal <fault>`
is the fast path.

---

## 1. Disk full

**Symptom.** Writes to `/srv` fail. Any deploy would die halfway.

```
$ df -h | grep /srv
/dev/vdb1       2.0G  2.0G     0 100% /srv

$ sudo sh -c 'echo test > /srv/apps-would-go-here'
sh: line 1: echo: write error: No space left on device
```

**Diagnosis.** First rule out inodes, because "no space left on device" is the
same error for both causes:

```
$ df -i /srv
/dev/vdb1      131072      15 131057    1% /srv     <- inodes are fine
```

So it is bytes. Now find the culprit — and here I made the classic mistake:

```
$ sudo du -sh /srv/* | sort -rh | head -3
16K	/srv/lost+found
0	/srv/apps-would-go-here
```

16K? The glob `/srv/*` **does not match dotfiles**, and the ballast was in
`/srv/.break/`. Two ways to do it properly:

```
$ sudo du -xh --max-depth=1 /srv | sort -rh | head -3
2.0G	/srv/.break
2.0G	/srv
16K	/srv/lost+found

$ sudo find /srv -type f -size +100M -exec ls -lh {} \; | awk '{print $5, $9}'
1.9G /srv/.break/ballast
103M /srv/.break/ballast2
```

**Root cause.** A 1.9 G ballast file written into a hidden directory.

**Fix.** Delete it. `df` reflects it immediately.

**What `doctor` checks.** Used percentage of every mounted filesystem, warning
at 80% and failing at 90%.

**Lesson.** `du -sh dir/*` silently skips hidden entries. Use
`du -xh --max-depth=1 dir`, and `-x` so it stops at filesystem boundaries
instead of wandering into other mounts.

---

## 2. Inodes exhausted

**Symptom.** Cannot create a file, yet there is 1.9 G free.

**Diagnosis.** The two `df` modes disagree, which is the entire tell:

```
$ df -h /srv
/dev/vdb1       2.0G  3.5M  1.9G   1% /srv      <- 1% of bytes used

$ df -i /srv
/dev/vdb1      131072 130972    100  100% /srv  <- 100% of inodes used
```

Then find which directory is hoarding them:

```
$ sudo find /srv -xdev -type d -exec sh -c 'echo $(find "$1" -maxdepth 1 | wc -l) "$1"' _ {} \;
130959 /srv/.break-inodes
5 /srv
1 /srv/lost+found
```

**Root cause.** 130,958 empty files. An ext4 filesystem gets a fixed number of
inodes when it is created — roughly one per 16 KB — and that number cannot be
grown afterwards.

**Fix.** Delete the files. Permanently: `mkfs.ext4 -i 8192` for a filesystem
expected to hold many small files, or move the workload (session files, mail
spools, npm caches) onto its own filesystem.

**What `doctor` checks.** Inode usage per filesystem, alongside byte usage.

**Lesson.** "No space left on device" has two causes. `df -i` distinguishes
them in one command, and it is the one people forget.

---

## 3. Runaway CPU

**Symptom.** Everything feels slow.

**Diagnosis.**

```
$ nproc
4
$ ps -eo pid,pcpu,comm --sort=-pcpu | head -5
    PID %CPU COMMAND
    943  100 bash
    945  100 bash
    947  100 bash
    949  100 bash
```

Four processes at 100% on a 4-core box. The load average takes a minute to
catch up, which surprised me:

```
load immediately after injection:  0.32 0.07 0.02
load ~60 seconds later:            2.27 0.62 0.21
```

**Root cause.** Four `while :; do :; done` loops.

**Fix.** `systemctl stop break-cpu-{1..4}`.

**What `doctor` checks.** 1-minute load average against `nproc`: warn above
1× the core count, fail above 2×.

**Lesson.** Load average is an *exponentially damped average over one minute*,
not an instantaneous reading. Right after a spike it under-reports, so for
"what is happening right now" use `ps`/`top`, and read load average for
trend. And the number only means something next to the core count: load 4 is
saturated on this 4-core VM and idle on a 32-core host.

---

## 4. Memory hog and the OOM killer

**Symptom.** A process disappears with no error in its own logs.

**Diagnosis.** The kernel log is the only place this is recorded:

```
$ sudo journalctl -k | grep -iE 'out of memory|oom-kill|killed process'
kernel: python invoked oom-killer: gfp_mask=0xcc0(GFP_KERNEL), order=0, oom_score_adj=0
kernel: oom-kill:constraint=CONSTRAINT_MEMCG,...,oom_memcg=/system.slice/break-mem.service,task=python,pid=995,uid=0
kernel: Memory cgroup out of memory: Killed process 995 (python) total-vm:279572kB, anon-rss:261424kB
```

systemd records the manner of death on the unit:

```
$ systemctl status break-mem
     Active: failed (Result: oom-kill)
   Main PID: 995 (code=killed, signal=KILL)
```

**Root cause.** A Python loop appending 8 MB buffers forever, inside a cgroup
capped at `MemoryMax=256M`.

**Fix.** Stop the unit. Properly: cap the app and fix the leak.

**What `doctor` checks.** `journalctl -k` for OOM kills since boot, and any
unit in a `failed` state.

**Lesson.** `Result: oom-kill` is the fingerprint. `CONSTRAINT_MEMCG` means
the limit hit was a *cgroup* limit, not the machine running out — so only the
offending service died and nothing else was at risk. That is exactly why
[day 43](docs/architecture.md) puts `MemoryMax=` on every app unit: an app
that leaks takes itself down instead of taking the server down.

---

## 5. Wrong permissions → HTTP 403

**Symptom.** nginx returns 403 on every request. The process is healthy.

**Diagnosis.**

```
$ curl -s -o /dev/null -w '%{http_code}\n' localhost/
403

$ ls -ld /usr/share/nginx/html
d--------- 4 root root 4096 Dec  6 01:39 /usr/share/nginx/html
```

`namei -l` is the right tool, because a 403 can come from *any* component of
the path, not just the last one:

```
$ namei -l /usr/share/nginx/html/index.html
dr-xr-xr-x root root /
drwxr-xr-x root root usr
drwxr-xr-x root root share
drwxr-xr-x root root nginx
d--------- root root html
                      index.html - Permission denied
```

**Root cause.** Mode `000` on the document root. The worker runs as `http`
and needs `r-x` on every directory in the chain.

**Fix.** `chmod 755` on the directory.

**What `doctor` checks.** The HTTP status of the local endpoint, so a 403 is
caught without anyone reading a log.

**Lesson.** 403 is nearly always filesystem permissions, 404 is a path
problem, 502 is the upstream being down. `namei -l` prints the whole chain in
one line each — far faster than `ls -ld` on five directories. Directories need
the **execute** bit to be traversed; read alone is not enough.

---

## 6. Port already taken

**Symptom.** nginx will not start after a restart.

**Diagnosis.**

```
$ systemctl status nginx
     Active: activating (start)
nginx[1232]: [emerg] bind() to 0.0.0.0:80 failed (98: Address already in use)

$ sudo ss -ltnp | grep ':80 '
LISTEN 0 5 0.0.0.0:80 0.0.0.0:* users:(("python",pid=1223,fd=3))
```

**Root cause.** A stray `python -m http.server 80` holding the port.

**Fix.** Stop the squatter, then start nginx.

**What `doctor` checks.** That the expected ports (80, 443) are listening
*and* that the owning process is the one expected.

**Lesson.** `ss -ltnp` answers "who holds this port" in one command:
`-l` listening, `-t` TCP, `-n` numeric, `-p` process. `netstat` is the
deprecated equivalent. Error 98 `EADDRINUSE` always means another process got
there first — or that the old instance has not finished shutting down.

---

## 7. Broken nginx config

**Symptom.** `systemctl reload nginx` fails, but the site keeps working.

**Diagnosis.**

```
$ sudo nginx -t
[emerg] unknown directive "this_is_not_a_directive" in /etc/nginx/nginx.conf:120
nginx: configuration file /etc/nginx/nginx.conf test failed

$ systemctl is-active nginx
active
$ curl -s -o /dev/null -w '%{http_code}\n' localhost/
200
```

**Root cause.** A junk directive appended to `nginx.conf`.

**Fix.** Remove the line, `nginx -t`, then reload.

**What `doctor` checks.** Runs `nginx -t` and fails if the on-disk config is
invalid, even while the running config is fine — because the next reload or
reboot would take the site down.

**Lesson.** A failed reload is a *latent* outage: nginx refuses to apply a
broken config and keeps serving the old one, so everything looks fine until
something restarts it. That is why `nginx -t` runs before every reload in
`lib/apps.sh`, and why "the site is up" is not evidence that the config on
disk is valid. The error message gives the file **and the line number** — read
it rather than guessing.

---

## 8. Broken DNS (and why it took three tries to break it)

**Symptom.** The app cannot reach anything by name. Every lookup hangs.

**Diagnosis.** The decisive test is by-IP versus by-name:

```
$ ping -c1 1.1.1.1        -> OK        the network is fine
$ ping -c1 archlinux.org  -> FAILED    so it is name resolution
$ dig +timeout=2 archlinux.org
;; communications error to 203.0.113.1#53: timed out
```

**Root cause.** The resolver was pointed at `203.0.113.1`, a documentation
address that goes nowhere.

**What I got wrong, twice.** My first version of this fault only rewrote
`/etc/resolv.conf` — and name resolution kept working:

```
$ grep ^hosts /etc/nsswitch.conf
hosts: mymachines resolve [!UNAVAIL=return] files myhostname dns
```

`resolve` comes before `dns`, so glibc hands lookups to **systemd-resolved**
over varlink, and resolved never reads `resolv.conf`. Only `dig`, which parses
`resolv.conf` itself, actually failed.

So I added a `DNS=` drop-in for resolved. Still worked — because resolved
prefers the **per-link** nameserver it learned over DHCP to any global
setting:

```
$ resolvectl query archlinux.org
archlinux.org: 209.126.35.79    -- link: enp1s0
```

Breaking it properly takes all three: the global `DNS=`, the per-link
override (`resolvectl dns enp1s0 203.0.113.1`), and a cache flush
(`resolvectl flush-caches`) so stale answers stop being served.

**Fix.** `resolvectl revert enp1s0`, remove the drop-in, restore the
`resolv.conf` symlink, restart resolved.

**What `doctor` checks.** A name lookup with a short timeout, kept distinct
from the connectivity check so the two failures never get confused.

**Lesson.** On a systemd machine, `/etc/resolv.conf` is often a *symlink to a
stub* and not the real configuration. The resolution order is: NSS →
`nss-resolve` → systemd-resolved → per-link DNS → global DNS → cache. Also:
**always diagnose a broken resolver with `timeout`.** A bare
`getent hosts example.com` hung for minutes against the black hole and had to
be killed — which is precisely how a broken resolver takes an application
down, by making every request hang rather than fail.

---

## 9. Broken network (versus broken DNS)

**Symptom.** Nothing off-subnet is reachable.

**Diagnosis.**

```
$ ping -c1 192.168.122.1   -> OK          gateway is reachable
$ ping -c1 1.1.1.1
ping: connect: Network is unreachable      <- note: not a timeout

$ ip route show | grep default || echo '(no default route)'
(no default route)

$ tracepath -m 3 1.1.1.1
 1:  send failed
```

**Root cause.** The default route was deleted.

**Fix.** `ip route add default via 192.168.122.1 dev enp1s0`, or restart
`systemd-networkd` and let DHCP put it back.

**What `doctor` checks.** Presence of a default route, plus reachability of
the gateway.

**Lesson.** These two failures look identical to a user and are trivial to
tell apart at the shell:

| Test | DNS broken | Network broken |
|---|---|---|
| `ping 1.1.1.1` | works | `Network is unreachable` |
| `ping name` | fails | fails |
| `ip route` | has a default | no default |

`Network is unreachable` is the kernel saying it has no route to try —
instantly distinguishable from a timeout, which means packets went out and
nothing came back.

---

## 10. Deleted file still held open

**Symptom.** `df` says 512 M is used. `du` cannot find it. The classic
"disk full but nothing is there".

**Diagnosis.**

```
$ df -h /srv
/dev/vdb1       2.0G  513M  1.4G  28% /srv
$ sudo du -xsh /srv
20K	/srv
```

A 512 M discrepancy. `lsof +L1` lists open files whose link count is below 1:

```
$ sudo lsof +L1
COMMAND   PID USER FD  TYPE DEVICE  SIZE/OFF NLINK NODE NAME
sleep    1753 root  3r  REG  254,17 536870912     0   13 /srv/.break-held (deleted)
```

`NLINK 0` and `(deleted)` are the answer.

**Root cause.** A process holds fd 3 on a file that has been unlinked. On
Unix, deleting a file removes the *name*; the inode and its blocks survive as
long as any file descriptor refers to it.

**Fix.** Stop the process holding it. Space returns instantly. If the process
must keep running, truncate through its fd:
`: > /proc/<pid>/fd/3`.

**What `doctor` checks.** The gap between `df` usage and `du` usage, which
surfaces this without needing to know what to look for.

**Lesson.** `du` walks directory entries, so a file with no name is invisible
to it. `df` asks the filesystem, which still counts the blocks. The usual
real-world version is a log file rotated out from under a daemon that never
reopened it — which is why `logrotate` has `copytruncate` and
`postrotate … reload`.

---

## 11. Missing fstab mount

**Symptom.** Everything "works", but app data is being written to the wrong
disk and will be lost on the next proper boot.

**Diagnosis.**

```
$ findmnt /srv
(nothing)

$ grep -n srv /etc/fstab
14:#UUID=e82c849b-...	/srv	ext4	defaults	0 2

$ df -h /srv
/dev/vda2       8.3G  2.5G  5.4G  32% /     <- /srv is now just a dir on /
```

**Root cause.** The `/srv` entry was commented out and the filesystem
unmounted. `/srv` still exists as a plain directory, so writes succeed —
onto the root filesystem.

**Fix.** Uncomment the line, `systemctl daemon-reload`, `mount /srv`.

**What `doctor` checks.** That every expected mount point is actually a mount
point, not merely a directory.

**Lesson.** This is the most dangerous fault here, because nothing fails. A
mount point that quietly becomes a directory is silent data loss: writes land
on the wrong disk and vanish at the next reboot when the real filesystem
mounts over them. `findmnt /srv` returns nothing for a directory and a row for
a mount — which is why it is a better check than `ls /srv`. Mount by **UUID**,
never by `/dev/vdb1`, because device names are assigned in discovery order and
can change.

---

## 12. Crash-looping service

**Symptom.** A unit is never "running" for long and the journal repeats.

**Diagnosis.**

```
$ systemctl status break-crashloop
     Active: activating (auto-restart) (Result: exit-code)
    Process: 1976 ExecStart=/usr/bin/bash -c "..." (code=exited, status=1/FAILURE)

$ systemctl show break-crashloop -p NRestarts
NRestarts=3

$ sudo journalctl -u break-crashloop -n 6
systemd[1]: Started A service that cannot start (injected by break).
bash[1976]: cannot reach the database
systemd[1]: break-crashloop.service: Main process exited, code=exited, status=1/FAILURE
systemd[1]: break-crashloop.service: Failed with result 'exit-code'.
```

**Root cause.** `ExecStart` exits 1 and `Restart=always` starts it again
forever.

**Fix.** Read the application's own log line — here `cannot reach the
database` — and fix that. The restart loop is a symptom, not the bug.

**What `doctor` checks.** Units in a `failed` state, and `NRestarts` above a
threshold for app units, which catches a service that is flapping rather than
cleanly dead.

**Lesson.** `activating (auto-restart)` means "crash-looping", and it is easy
to miss because the unit is never simply `failed`. `NRestarts` is the number
to watch. `Restart=always` without `StartLimitIntervalSec`/`StartLimitBurst`
hides a broken service behind a busy restart loop forever; with them, systemd
eventually gives up and the unit goes `failed`, which is far more visible.

---

## Scoreboard

Each fault injected again with `doctor` running against it:
[docs/doctor-scoreboard.md](docs/doctor-scoreboard.md).

---

## 13. The host ran out of disk and killed both VMs

This one was not injected. It happened while building day 47, and it is the
most instructive failure here because nothing in the lab caused it.

**Symptom.** `lab1` stopped responding to ping. Not slow — gone. SSH, HTTP
and HTTPS all timed out at once.

**Diagnosis.** Nothing inside the VM could be checked, because the VM was
unreachable. So the next place to look was the layer underneath:

```
$ sudo virsh list --all
 Id   Name   State
 -    lab1   shut off
 -    lab2   shut off

$ df -h /home
/dev/nvme0n1p9   48G   47G  650M  99% /home

$ ls -lh /home/vms/
7.9G  lab1.qcow2
2.6G  lab2.qcow2
640M  lab1-srv.qcow2
```

Both VMs had shut off at the same moment, which is the giveaway: two
independent machines do not crash together unless something they share
failed. The shared thing was the host filesystem holding their disks.

**Root cause.** qcow2 images are **sparse and grow on write**. `lab1.qcow2`
was created with a 9 G virtual size but started at a few hundred megabytes,
and grew as Arch, node_modules, the vite builds, Postgres, Prometheus and
Grafana were installed. Add `lab2`, three VM snapshots, and the host was at
99%. When qemu could not write, the guests lost their disks and halted.

I had checked free space *before* creating the VMs and concluded there was
enough. That check was worthless, because it measured the images at creation
time rather than their maximum size.

**Fix.** Reclaimed 3.2 G: removed `lab2` (rebuildable from
`provision/build-vm.sh` in one command, and its backups also exist locally on
lab1) and deleted the redundant `healthy-nginx` snapshot. Then started lab1:

```
$ sudo journalctl -k -b | grep -ciE 'ext4.*error|I/O error|remount-ro'
0
```

No filesystem damage — ext4's journal replayed cleanly on boot, which is
exactly what journalling is for. `doctor` reported 16/16 and both apps were
serving again.

**What `doctor` would and would not have caught.** It runs *on lab1* and
checks lab1's filesystems, which were fine — the full disk was the host's.
A health check that only runs inside the thing being monitored cannot see
the layer it sits on. That is the same blind spot a container has about its
node, and a VM has about its hypervisor.

**Lessons.**

- **Provision for the maximum size of a thin-provisioned disk, not its
  current size.** Three 9 G images on a disk with 11 G free is overcommitted
  whether or not it looks fine today. The same trap applies to thin LVM,
  to cloud volumes with burst credits, and to any `--sparse` image.
- **Snapshots are not free.** Each internal qcow2 snapshot retains the blocks
  it diverged from, so they grow silently as the guest changes.
- **Simultaneous failure of independent systems points at a shared
  dependency.** The useful question was not "what is wrong with lab1" but
  "what do lab1 and lab2 have in common".
- **Monitor the layer below.** The platform needs a check that runs on the
  host, not only inside the guests.
