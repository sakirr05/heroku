# Restore drill

A backup that has never been restored is a hope, not a backup. This is the
real thing, run on `lab1` by `tests/restore-drill.sh`, and the output below is
verbatim.

The drill is deliberately harsh:

- every app is destroyed: Linux user, directories, releases, bare git repo
  **and** database
- lab1's own local copies of the backups are deleted too, so the restore has
  to pull from `lab2` over ssh. Restoring from a local copy would prove
  nothing about the leg that matters when the machine itself is what failed.

What gets restored, and what gets rebuilt:

| Restored from backup | Rebuilt from what was restored |
|---|---|
| config vars (`env`, mode 600) | the release directory |
| the bare git repo | the python venv |
| `shared/` runtime data | `node_modules` and the vite build |
| the database (`pg_dump -Fc`) | the nginx server block |

Release directories are **not** backed up. They are derived: everything in
them can be rebuilt from the repo. Re-deploying from the restored repo is
also the only way to prove the repo backup is actually usable — a restore
that only copied directories back would pass while the repo was corrupt.

## Three bugs this drill found

Running it was worth more than reading it. In order:

1. **`pg_restore` could not read the dump.** It runs as the `postgres` user,
   and `/srv/backups` is mode 700 owned by root — `Permission denied`. Fixed
   by redirecting the file on stdin, so root opens it and hands over the
   descriptor; no permissions had to be loosened.
2. **The restore invalidated its own credential.** It called `db_create`,
   which mints a *new* random password, while the restored `env` file still
   held the old `DATABASE_URL`. The app came back up and could not reach its
   own database. Now `db_restore_credentials` reads the password out of the
   restored URL and sets the role to match.
3. **The drill lied to itself.** It computed the verdict from one set of HTTP
   probes and printed a second, later set, so the summary said "2 of 2" while
   the lines above it showed a 404. Each app is now sampled once and that
   sample is what gets reported. There is also a wait loop, because
   `systemctl reload nginx` returns as soon as systemd signals the master,
   while nginx swaps workers asynchronously.

The third one is the one worth remembering: a test whose failures are
measurement artefacts trains you to ignore it.

## The drill

```
# Restore drill on lab1, 2026-12-06T02:59:24+05:30

## Before

    demo-api     HTTP 301
    demo-web     HTTP 301
    demo-api database: 7 row(s) in visits
    newest backup: 20261205212923

## Simulating total loss

    destroyed demo-api (user, directories, database, repo)
    destroyed demo-web (user, directories, database, repo)
    deleted lab1's local backup copies

    verifying the loss is real:
    demo-api     HTTP 404
    demo-web     HTTP 404
    0 apps remain in /srv/apps

## Restore (timed)

### Pulling the backup back from 192.168.122.15
    recovered backup 20261205212923 from 192.168.122.15

### Restoring
    ==> restoring from 20261205212923
      ok checksums verified
    ==> restoring demo-api
      ok restored config vars and shared data for demo-api
      ok restored the git repo for demo-api
      ok restored the database role for demo-api with its backed-up credential
      ok restored database demo-api
    ==> deploying demo-api from main
    ==> building as user demo-api
    ==> python buildpack: creating a virtualenv
    ==> installing dependencies
    ==> using the Procfile web command
    ==> python build complete (port 8551)
      ok wrote /etc/nginx/sites-enabled/demo-api.conf
      ok current -> releases/20261205212926
      ok app@demo-api is running
      ok deployed demo-api release 20261205212926
      ok redeployed demo-api from the restored repo
    ==> restoring demo-web
      ok restored config vars and shared data for demo-web
      ok restored the git repo for demo-web
      ok restored the database role for demo-web with its backed-up credential
      ok restored database demo-web
    ==> deploying demo-web from main
    ==> building as user demo-web
    ==> static buildpack: installing node dependencies
    warn no package-lock.json; falling back to npm install
    ==> running npm run build
    vite v5.4.21 building for production...
    transforming...
    ✓ 29 modules transformed.
    rendering chunks...
    computing gzip size...
    dist/index.html                  0.33 kB │ gzip:  0.24 kB
    dist/assets/index-DSg3amg3.js  142.93 kB │ gzip: 46.00 kB
    ✓ built in 386ms
    ==> document root: dist
    ==> removed node_modules (41M) - build output is all that is served
    ==> static build complete
      ok wrote /etc/nginx/sites-enabled/demo-web.conf
      ok current -> releases/20261205212936
      ok deployed demo-web release 20261205212936
      ok redeployed demo-web from the restored repo
      ok restore from 20261205212923 complete

### Waiting until both apps serve traffic
    2 of 2 apps answering

## After

    demo-api     HTTP 301
    demo-web     HTTP 301
    demo-api database: 7 row(s) in visits (was 7)
    config vars recovered:
        5

## Result

    apps serving again: 2 of 2
    database rows:      7 restored (was 7 before the loss)
    **time to restore:  31 seconds** (pull, restore, rebuild, until serving)

    Both apps and the database came back intact.
```
