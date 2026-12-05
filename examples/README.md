# Demo apps

Two apps that exercise the two buildpacks.

| App | Trigger file | Buildpack | How it runs |
|---|---|---|---|
| `demo-api` | `requirements.txt` | python | venv + uvicorn under `app@demo-api.service`, nginx proxies to it |
| `demo-web` | `package.json` | static | `npm ci && npm run build`, nginx serves `dist/` off disk |

Neither is deployed from this directory. Each is pushed from its own git
repository, which is what `git push lab1 main` requires:

```bash
cp -r examples/demo-api ~/os/heroky-apps/demo-api
cd ~/os/heroky-apps/demo-api
git init -b main && git add -A && git commit -m "demo-api"
git remote add lab1 git@lab1:/srv/git/demo-api.git
git push lab1 main
```
