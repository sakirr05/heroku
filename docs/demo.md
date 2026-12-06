# Five-minute walkthrough

Every command here has been run; the outputs are real. Run them in order.

## 0. The lab

Both VMs are set to autostart, so they come back after the host reboots. If
they are ever down, this is the whole recovery:

```bash
sudo virsh start lab1 lab2
./provision/ssh-alias.sh lab1 lab2     # addresses come from DHCP
sudo ./provision/host-hosts.sh lab1 lab2
```

```console
$ virsh list --all
 Id   Name   State
 3    lab1   running

$ ssh lab1 hostname
lab1
```

Built from nothing by `provision/build-vm.sh`: `pacstrap` into a qcow2
attached to the host with `qemu-nbd`. See [lab1-install.md](lab1-install.md).

## 1. Is it healthy?

```console
$ ssh lab1 'sudo doctor'
...
16 of 16 checks passed - 0 warning(s), 0 failure(s)
$ echo $?
0
```

Sixteen checks, exit code 0. Usable from a timer, from cron, or from CI.

## 2. Break something, and find it

```console
$ ssh lab1 'sudo heroky-break --random'
==> injecting port-taken: squat on nginx's port so it cannot bind

$ ssh lab1 'sudo doctor --porcelain | grep -v PASS'
FAIL	listening ports

$ ssh lab1 'sudo doctor | grep -A1 "listening ports"'
 FAIL  listening ports   port 80 is held by python, expected nginx
```

`doctor` is not allowed to read what `break` injected. It found it by looking
at the system. Scoreboard: [12 of 12](doctor-scoreboard.md).

```console
$ ssh lab1 'sudo heroky-break --heal-all'
```

## 3. The guard

```console
$ ./bin/heroky-break disk-full          # on the laptop, not the lab
 fail refusing to run on host 'sakirr'
    This tool injects real faults and only runs on lab machines
    (hostname starting with 'lab'). Nothing was changed.
$ echo $?
3
```

CI asserts this exit code, so the guard cannot regress unnoticed.

## 4. Deploy with git push

```console
$ cd ~/os/heroky-apps/demo-api
$ git commit --allow-empty -m "ship it" && git push lab1 main
-----> received d2cab08a on main
-----> building demo-api
       python buildpack: creating a virtualenv
       installing dependencies
       using the Procfile web command
       current -> releases/20261205210008
       app@demo-api is running
-----> deployed demo-api
-----> http://demo-api.lab/
```

```console
$ curl --cacert ~/.heroky-lab-secrets/lab-ca.crt https://demo-api.lab/
{"app":"demo-api","greeting":"deployed by git push","host":"lab1","pid":4569}
```

## 5. What a dyno actually is

```console
$ ssh lab1 'systemctl show app@demo-api -p User -p Slice -p MemoryMax -p CPUQuotaPerSecUSec'
User=demo-api
Slice=heroky.slice
MemoryMax=268435456
CPUQuotaPerSecUSec=500ms

$ ssh lab1 'systemd-analyze security app@demo-api | tail -1'
→ Overall exposure level for app@demo-api.service: 1.5 OK :-)
```

Its own uid, 256 MB, half a core, and a 1.5 exposure score — against 9.2 for
the same app with no hardening. [How](security-hardening.md).

## 6. Config vars are secrets

```console
$ ssh lab1 'sudo heroky config:set demo-api GREETING="hello from the interview"'
  ok set GREETING
  ok restarted app@demo-api

$ curl -s --cacert ~/.heroky-lab-secrets/lab-ca.crt https://demo-api.lab/
{"greeting":"hello from the interview",...}

$ ssh lab1 'sudo -u demo-web cat /srv/apps/demo-api/env'
cat: /srv/apps/demo-api/env: Permission denied
```

## 7. Releases and rollback

```console
$ ssh lab1 'sudo heroky releases demo-api'
RELEASE            LIVE     BUILT
20261205210008     *        2026-12-06 02:30:14
20261205205907              2026-12-06 02:29:12

$ ssh lab1 'time sudo heroky rollback demo-api'
==> rolling back demo-api: 20261205210008 -> 20261205205907
real	0m0.188s
```

0.188 seconds, because the old release still has its venv on disk and the
switch is one atomic `rename(2)` over the `current` symlink.

## 8. The firewall

```console
$ for p in 22 80 443 8551 5432; do nc -z -w2 lab1 $p && echo "$p open" || echo "$p blocked"; done
22 open
80 open
443 open
8551 blocked
5432 blocked

$ ssh lab1 'sudo ss -ltnp | grep 8551'
LISTEN 127.0.0.1:8551 users:(("uvicorn",pid=355))
```

The app is listening — on loopback, behind nginx, unreachable directly.

## 9. Database isolation

```console
$ ssh lab1 'sudo runuser -u demo-api -- psql "$OTHER_APP_URL" -c "SELECT 1"'
FATAL:  permission denied for database "demo-web"
DETAIL:  User does not have CONNECT privilege.
```

Postgres grants `CONNECT` to `PUBLIC` by default, so the revoke is the whole
isolation story.

## 10. Prove the backups

```console
$ ssh lab1 'sudo tests/restore-drill.sh'
## Simulating total loss
    destroyed demo-api (user, directories, database, repo)
    destroyed demo-web (user, directories, database, repo)
    deleted lab1's local backup copies
    demo-api     HTTP 404

## Result
    apps serving again: 2 of 2
    database rows:      7 restored (was 7 before the loss)
    **time to restore:  31 seconds**
```

Everything destroyed, pulled back from the off-host copy, rebuilt from the
restored repository. [Full drill](restore-drill.md).

## 11. Idempotent provisioning

```console
$ ssh lab1 'sudo /opt/heroky/provision/lab1.sh | tail -2'
changes: 0 - the server already matches this script
```

## 12. The monitoring

```console
$ xdg-open http://grafana.lab/d/heroky-lab/heroky-lab1
```

![dashboard](img/grafana-dashboard.png)

Grafana binds to loopback only; nginx is the only route in.

## 13. It is all tested

```console
$ shellcheck -x bin/* lib/*.sh provision/*.sh tests/*.sh && echo clean
clean
$ bats tests/common.bats | tail -1
ok 22 every check function named in doctor actually exists
```
