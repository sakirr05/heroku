# Architecture

Two paths matter: what happens when you push, and what happens when a
request arrives.

## On disk

```
/srv/                          a separate disk, mounted by UUID from fstab
├── git/
│   └── demo-api.git/          bare repo, owned by the git user
│       └── hooks/post-receive the deploy trigger
├── apps/
│   └── demo-api/              751, owned by demo-api
│       ├── env                600 — config vars, readable only by the app
│       ├── shared/            the only path the app may write at runtime
│       ├── releases/
│       │   ├── 20261205205907/
│       │   └── 20261205210008/   immutable once built
│       └── current -> releases/20261205210008
└── backups/                   700, root — shipped to lab2 and pruned to 5

/opt/heroky/                   the platform itself (bin, lib, templates)
/etc/nginx/sites-enabled/      00-default.conf, then one file per app
/etc/systemd/system/           app@.service, heroky.slice, timers
/etc/heroky/tls/               the lab CA and per-app certificates, 600
```

`/srv` is a separate disk so that an app filling it cannot take down the
root filesystem — and so the disk-full incident is survivable rather than
fatal.

## The deploy path

```
git push lab1 main
      │
      ▼
sshd authenticates the deploy key as the git user
      │  git-shell: accepts git-receive-pack, refuses an interactive login
      ▼
objects land in /srv/git/demo-api.git, refs update
      │
      ▼
hooks/post-receive runs as git, reading "<old> <new> <ref>" on stdin
      │  ignores anything that is not the main branch
      ▼
sudo -n /usr/local/bin/heroky _deploy demo-api <sha>
      │  the ONLY command the git user may run as root
      ▼
mkdir releases/<utc timestamp>
git archive <sha> | tar -x        a clean tree, no .git inside the release
chown -R demo-api                 the app owns its own release
      │
      ▼
runuser -u demo-api -- lib/buildpack.sh
      │  the build runs UNPRIVILEGED: setup.py and npm lifecycle scripts
      │  are arbitrary code from the repo
      │
      ├── requirements.txt → python -m venv, pip install, write .heroky/start
      └── package.json     → npm ci, npm run build, find dist/, drop node_modules
      │
      ▼
render the nginx server block with envsubst, nginx -t
      │
      ▼
ln -sfn <release> .current.tmp        then        mv -Tf .current.tmp current
      │  two steps, because the second is a single atomic rename(2)
      ▼
systemctl restart app@demo-api        (or just reload nginx, for a static app)
      │
      ▼
prune to the last 5 releases
```

If anything fails before the symlink moves, the release directory is deleted
and the previous release keeps serving. The push reports failure; the site
does not notice.

## The request path

```
browser                https://demo-api.lab/
   │
   ▼
/etc/hosts on the developer's machine → 192.168.122.230
   │
   ▼
nftables                only 22, 80 and 443 reach the host at all
   │
   ▼
nginx     server_name demo-api.lab
   │      TLS terminates here; the lab CA signed the cert
   │
   ├── static app → root /srv/apps/demo-web/current/dist
   │                 try_files $uri $uri/ /index.html
   │                 (served straight off disk; no process involved)
   │
   └── proxied app → proxy_pass http://127.0.0.1:8551
                     X-Forwarded-Proto so the app knows it was https
         │
         ▼
   app@demo-api.service
         User=demo-api            its own uid
         EnvironmentFile=.../env  PORT and config vars
         WorkingDirectory=current resolved at start
         ExecStart=current/.heroky/start
         Slice=heroky.slice       MemoryMax=256M, CPUQuota=50%
         │
         ▼
   uvicorn, listening on 127.0.0.1:8551 only
```

The app's port is never open in the firewall and the app never binds a
public address. The only way in is through nginx.

## Why a port is derived, not stored

```bash
app_port() {
    sum="$(printf '%s' "$app" | cksum | cut -d' ' -f1)"
    echo $((8000 + (sum % 1000)))
}
```

The port is a pure function of the app's name. The nginx config and the
systemd unit both compute it and always agree, with nothing to keep in sync
and no allocation table to corrupt or restore. The cost is a possible
collision between two app names at scale, which a real platform solves with
a registry — the tradeoff is deliberate and documented rather than hidden.

## Isolation, layer by layer

| Boundary | Mechanism | What it stops |
|---|---|---|
| process | `User=%i`, one system account per app | reading another app's files |
| secrets | `env` at 600 owned by the app | reading another app's config vars |
| filesystem | `ProtectSystem=strict`, `ReadWritePaths=` only `shared/` | persisting anything outside its own directory |
| syscalls | `SystemCallFilter=@system-service` | `mount()`, `reboot()`, raw I/O |
| capabilities | `CapabilityBoundingSet=` (empty) | every capability, including file-ownership overrides |
| memory | `MemoryMax=256M` | one app OOM-killing the machine |
| CPU | `CPUQuota=50%`, `heroky.slice` at 200% | one app starving the others |
| network | nftables, apps on loopback | reaching anything but 22/80/443 |
| database | role per app, `CONNECT` revoked from `PUBLIC` | connecting to another app's database |

The one boundary that is **not** here is the filesystem image. Every app
shares the host's root filesystem, read-only. That is the honest gap between
this and a container, and it is what `RootDirectory=`/`RootImage=` — or
Docker — would add.

## Where the state lives

| State | Where | Backed up |
|---|---|---|
| source code | the bare git repo | yes |
| config vars | `apps/<app>/env` | yes |
| runtime data | `apps/<app>/shared/` | yes |
| database | PostgreSQL | yes, `pg_dump -Fc` |
| built releases | `apps/<app>/releases/` | **no** — rebuilt from the repo |
| TLS certificates | `/etc/heroky/tls` | no — reissued by the CA |

Backing up derived data is paying to store something you can regenerate. The
restore drill re-deploys from the restored repository, which is also the only
way to prove the repository backup is usable.
