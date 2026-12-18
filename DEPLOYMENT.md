# Deployment

**Push to `main` deploys to <https://mission-employed.vanndavidteng.com>, as
soon as CI is green.** Nothing else deploys, and nothing needs doing by hand.

```
push to main ──► CI: frontend · backend · mcp tests
                        │  all green
                        ▼
                 deploy job  (GitHub environment "production", one at a time)
                        │  ssh with the deploy key
                        ▼
                 server runs scripts/deploy.sh:
                   git merge --ff-only origin/main
                   docker compose config   ← missing .env key? stop here
                   docker compose build    ← old containers still serving
                   docker compose up --wait
                   curl /, /api/health, /.well-known/oauth-protected-resource/mcp
                        │ any step fails
                        ▼
                   reset to the previous commit, rebuild, and go red
```

The workflow is the `deploy` job in [`.github/workflows/ci.yml`](.github/workflows/ci.yml).
What runs on the server is [`scripts/deploy.sh`](scripts/deploy.sh).

## Why it is built this way

AiCompliance deploys with `appleboy/ssh-action` running a pull-and-build
script. This setup follows the same idea and closes the gaps in it:

- **Tests gate the deploy.** The deploy job `needs` all three test jobs, so a
  red main does not ship. In AiCompliance, tests only run on PRs and a push to
  main deploys regardless.
- **The key GitHub holds can only deploy.** The server's `authorized_keys`
  pins the deploy key to one command:

  ```
  command="/home/ubuntu/traefik-projects/Mission-Employed/scripts/deploy.sh",restrict ssh-ed25519 AAAA… github-actions-deploy
  ```

  Whatever the client asks to run, sshd runs `deploy.sh`, with no shell, no pty
  and no forwarding. A leaked `DEPLOY_SSH_KEY` lets someone redeploy `main`,
  and nothing more. A plain root key in GitHub secrets would be a root shell on
  a server that hosts nine projects. The `production` environment also only
  hands its secrets to runs on `main`.
- **The host key is pinned.** `DEPLOY_KNOWN_HOSTS` holds the server's key and
  `StrictHostKeyChecking=yes` is on, so the runner cannot be tricked into
  sending the key to the wrong machine. The workflow uses plain `ssh`, and no
  third-party action ever sees the key.
- **The server is never silently overwritten.** The script uses
  `git merge --ff-only`, not `git stash && git pull`. If someone edited files
  on the server, the deploy fails and says so instead of hiding the edits in a
  stash.
- **Build before replacing.** Images are built while the old containers keep
  serving, so a broken Dockerfile or failed `npm ci` costs no downtime. The
  `.env` is checked first with `compose config`, which fails on a missing
  required key such as `MCP_OAUTH_SECRET`.
- **It checks the site came back, and rolls back if not.** Three URLs cover
  nginx and the SPA, Laravel, and the MCP connector. If they are not healthy
  within about a minute, the previous commit is rebuilt and the run goes red.
- **No overlapping deploys.** The job is in a `production` concurrency group,
  and the script takes a `flock` as well, for the case where someone runs it by
  hand while Actions is deploying.

## Monitoring

> **Off since 2026-12-18.** The Uptime workflow is disabled in GitHub
> (`disabled_manually`), because the runner kept opening `outage` issues
> while the site was up (2026-12-12, -15, -16 and -17; see the last limit
> below). Nothing watches the site until it is turned back on with
> `gh workflow enable uptime.yml` or an external monitor replaces it
> (`TASKS.md`). The rest of this section describes the workflow as it runs
> when enabled; the probe still works by hand.

**[`.github/workflows/uptime.yml`](.github/workflows/uptime.yml) probes the
live site from outside**, through Traefik and TLS, the same way a user reaches
it. It is scheduled every 10 minutes, but GitHub runs it far less often: see
the limits below. The probe is [`scripts/uptime-check.sh`](scripts/uptime-check.sh),
and it checks:

| Check | What it proves |
| --- | --- |
| `spa` — `/` contains `<div id="root">` | nginx is up and serving the built SPA |
| `api` — `/api/health` is 200 with `"status":"ok"` | Laravel is up, SQLite answers a query, `storage/` is writable |
| `mcp` — `/.well-known/oauth-protected-resource/mcp` | the MCP connector is up and routed |
| `tls` — certificate has ≥ 14 days left | Traefik's Let's Encrypt renewal is working |

When a check fails, the workflow opens **one** issue labelled `outage`, and
GitHub emails you about it. While the outage lasts, it comments only when
*what* is failing changes, not every 10 minutes. It closes the issue on
recovery. A failing run also goes red, so the Actions failure email arrives too.

**A failing run also records where the path broke.** It runs
[`scripts/uptime-diagnose.sh`](scripts/uptime-diagnose.sh) on the runner and
folds the output into the issue under *Network path from the runner*:

| Section | Read it as |
| --- | --- |
| Runner | If github.com and Cloudflare fail too, the runner had no internet. Not us. |
| DNS | The address the name resolved to, from the runner and from 1.1.1.1 and 8.8.8.8 |
| Connect | TCP to 22, 80 and 443. 22 is sshd on the host, so 22 connecting while 443 does not points at Docker or Traefik; nothing connecting means the box is off or the network dropped the runner |
| Request | Which phase of one HTTPS request stalled: connect, TLS, first byte |
| Path | `mtr` to port 443, hop by hop. Where the hops stop is where packets were lost |

For a baseline with the site up, use Actions → Uptime → *Run workflow* with
*diagnose* ticked. On 2026-12-16 a runner in AWS us-east-1 reached the server
in about 55 ms through Level3 (AS3356, Phoenix), Iron Mountain (AS12025) and
Cogent (AS174) to Hostinger (AS47583). Run the script by hand from anywhere;
it uses `mtr` only if it is installed.

`/api/health` returns **503** as soon as the database or storage check fails,
so `deploy.sh` rolls back a deploy that boots but cannot reach its data. The
reason goes to the log and never into the response. Laravel logs to stderr in
production, so errors are in:

```bash
ssh vps 'cd /home/ubuntu/traefik-projects/Mission-Employed && timeout 30 docker compose logs --since 1h laravel'
```

Keep the `timeout` on every `docker logs` on this server. A `docker logs`
that hangs keeps dockerd at 100% of a core for as long as the client lives,
and a client left behind by a dropped SSH session lives for days. Twice
(2026-11-23 and 2026-12-12) that got the VM throttled by Hostinger and took
every site on it down. The cause was a host logrotate rule truncating
Docker's own log files, removed on 2026-12-14. Docker rotates them itself
(`/etc/docker/daemon.json`: 10m × 3), so do not add one back.

Run the probe by hand from anywhere with `scripts/uptime-check.sh`, or trigger
it through Actions → Uptime → *Run workflow*.

Limits worth knowing:

- **GitHub's cron is best effort, and in practice sparse.** Across the 97 runs
  from 2026-09-24 to 2026-10-13, the median gap between runs was about 5
  hours and the longest about 10, despite the 10-minute schedule. An outage
  can go unnoticed for hours, so treat this as a backstop, not an alarm. A
  real external monitor is a follow-up in `TASKS.md`. Runs also
  pause if the repo has had no activity for 60 days. GitHub emails before it
  happens and the Actions tab says so after; `gh workflow enable uptime.yml`
  turns it back on. While the project is parked this is a tracked item in
  `TASKS.md`.
- The monitor runs inside GitHub. If GitHub Actions itself is down, nothing
  alerts you.
- **One runner failing to connect is not proof the site was down.** On
  2026-12-12 at 10:38 and 2026-12-15 at 02:08 UTC the runner could not open a
  connection while the server was idle and healthy, and on 2026-12-15 a
  crawler reached the same Traefik mid-failure. Check the diagnostics before
  treating an alert as an outage.

## Backups

**Every night at 03:17 UTC the server snapshots the SQLite database** with
[`scripts/backup.sh`](scripts/backup.sh), from `/etc/cron.d/mission-employed-backup`:

```
17 3 * * * root /home/ubuntu/traefik-projects/Mission-Employed/scripts/backup.sh >> /var/log/mission-employed-backup.log 2>&1
```

The host has no `sqlite3`, so the snapshot is taken inside the running
`laravel` container with `VACUUM INTO`, which is consistent even mid-write.
Each one is gzipped to `/root/backups/mission-employed/db/` and kept 30 days.
They live on the same disk as the volume, so they cover a bad migration, a
deleted record or a `docker compose down -v`, not the loss of the server.

Take one by hand before anything risky:

```bash
ssh vps /home/ubuntu/traefik-projects/Mission-Employed/scripts/backup.sh
```

**Restore:** stop Laravel so nothing writes, swap the file on the volume, start
it again, and check `/api/health`:

```bash
ssh vps
cd /home/ubuntu/traefik-projects/Mission-Employed
docker compose -f docker-compose.yml -f docker-compose.prod.yml stop laravel
gunzip -c /root/backups/mission-employed/db/database-<stamp>.sqlite.gz \
  > /var/lib/docker/volumes/mission-employed_laravel_data/_data/database.sqlite
docker compose -f docker-compose.yml -f docker-compose.prod.yml start laravel
```

## Everyday operations

**Deploy:** push or merge to `main`, then watch Actions → CI → deploy.

**Redeploy without a new commit** (for example after changing the server `.env`):
Actions → CI → *Run workflow* on `main`. Tests run first. Or from a machine
with access:

```bash
ssh vps /home/ubuntu/traefik-projects/Mission-Employed/scripts/deploy.sh
```

**Roll back:** `git revert` the bad commit on `main` and push. That goes
through tests and the normal path, and leaves history honest. In an
emergency, on the server, `git reset --hard <good sha>` followed by the
compose commands from `deploy.sh`. The next push to main will then fail to
fast-forward until the server is back on main's history
(`git reset --hard origin/main`), which is deliberate.

**A deploy failed with "Not possible to fast-forward":** someone changed
files on the server. `ssh vps`, `cd` into the project, look at `git status` /
`git log origin/main..`, keep or discard deliberately, and re-run.

## Secrets and configuration

| Where | Name | What |
| --- | --- | --- |
| GitHub environment `production` | `DEPLOY_SSH_KEY` | Private half of the deploy key (ed25519) |
| | `DEPLOY_KNOWN_HOSTS` | `ssh-keyscan` of the server, checked against the fingerprint in `~/.ssh/config` |
| | `DEPLOY_HOST` | The server's IP |
| Server `.env` (not in git) | `APP_KEY`, `GEMINI_API_KEY`, `ADMIN_EMAIL`, `ADMIN_PASSWORD`, … | Laravel |
| | `MCP_PUBLIC_URL`, `MCP_OAUTH_SECRET` | The MCP connector. Rotating the secret signs every connector out |

The server `.env` is never touched by a deploy. Change it over `ssh vps`,
then redeploy.

**Rotating the deploy key:**

```bash
ssh-keygen -t ed25519 -N '' -C github-actions-deploy -f deploy_key
```

Then:

1. Replace the `github-actions-deploy` line in the server's
   `/root/.ssh/authorized_keys`, keeping the `command="…",restrict` prefix.
2. Run `gh secret set DEPLOY_SSH_KEY --env production < deploy_key`.
3. Delete the local `deploy_key` files.
