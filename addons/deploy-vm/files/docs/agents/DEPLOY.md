# Deploys: versioned releases on a VM

Every deploy is a numbered, immutable directory on the box; the live one is a
symlink; rollback is a symlink swap. For apps run by systemd behind nginx on one
VM. Containers or a PaaS have their own release mechanism; don't use this there.

| Piece | Where |
|---|---|
| Release manager (runs on the box) | `deploy/release.sh` |
| What the app is: dirs, build, smoke test | `deploy/build.env` (tracked) |
| Where it runs: units, health, migrations | `shared/deploy.env` (on the box) |
| Per-stack build | `deploy/build.d/<stack>.sh` |
| Schema changes in a release | `deploy/db-changes.sh` + `deploy/db-changes.conf` |
| Production / dev / rollback | `.github/workflows/{deploy,deploy-dev,rollback}.yml` |
| Unit and proxy templates | `deploy/systemd/*.example`, `deploy/nginx/*.example` |
| OS update settings | `deploy/os-updates/*.example` |

## Why

The usual first deploy is "ssh in, `git pull`, `pip install`, restart". It
mutates the only copy in place: a failed install leaves a half-written
environment serving traffic, nothing names what is running, a crash one
second after start counts as success, and rolling back means another pull
and install.

## Versions

| Box | Version | Tagged |
|---|---|---|
| production | `vYYYY.MM.DD.N` (`N` = that day's count, timezone `vars.RELEASE_TZ`) | annotated tag + GitHub Release |
| development | `dev-YYYYMMDD-<sha7>` | no |

Calendar versions: a semver bump can't be derived unless every commit message is
disciplined. A re-run for the same commit reuses its tag and the built release.

## Layout on the box

```
$DEPLOY_ROOT/
  repo.git/                bare repo; the workflow pushes each release commit here
  releases/<version>/      code + its own .venv / node_modules + VERSION + REVISION + .complete
  current -> releases/<version>
  shared/LINKS             repo-relative paths to symlink into every release
  shared/deploy.env        box settings
  shared/.env ...          untracked runtime files
  release_history.log
```

The box needs no credentials for the git host: the runner pushes the commit
over the same SSH connection it deploys with.

## What a deploy does

1. **prepare** (production): compute the version, push the tag, and list the
   schema changes since the last **published** release (below) in the job
   summary, where the approver sees them.
2. **deploy** (`environment: production`): push the commit to the box, copy
   `release.sh`, run `release.sh deploy <version> <sha>`:
   - **build** beside the live release: `git archive` → link `shared/` → each
     `deploy/build.d/*.sh` (install, required binaries, smoke test). Any failure
     stops here; production untouched.
   - **migrate** (only if `MIGRATE_CMD` is set): runs in the new release, before
     the switch, while the old release still serves.
   - **activate**: stop `WORKER_UNITS` → atomically repoint `current` → restart
     `API_UNIT` → poll the health URL until it reports **this** version. On
     timeout: repoint to the previous release, restart, exit non-zero. Workers
     restart on every exit path.
   - **prune** to `KEEP_RELEASES`, never the live one or the one it replaced.
3. **Publish the GitHub Release** only now. A tag without a Release was built but
   never went live. Only this workflow may create Releases.

Deploys and rollbacks share a concurrency group per box; `release.sh` also holds
a `flock` for manual runs.

## Schema changes, any framework

`deploy/db-changes.sh <base> <head>` diffs the paths listed in
`deploy/db-changes.conf` and prints markdown. The config has presets:

| Framework | Migration files | Model change without a migration (CI) |
|---|---|---|
| Raw SQL (Supabase, Flyway, dbmate) | `**/migrations/*.sql` | — |
| Django | `**/migrations/[0-9]*.py` | `manage.py makemigrations --check --dry-run` |
| Alembic (FastAPI, Litestar, Pyramid, Flask) | `**/alembic/versions/*.py`, `**/migrations/versions/*.py` | `alembic check` |
| Prisma | `prisma/migrations/**/migration.sql` | `prisma migrate diff --exit-code` |
| Knex / Sequelize / TypeORM / Drizzle | `**/migrations/*.[jt]s`, `drizzle/*.sql` | the tool's generate-and-diff |

Three things it does that a plain file list doesn't:
- **Base = last published release**, not the last tag, so a failed deploy's
  migrations are still listed next time.
- **`warn` patterns** flag added lines that drop, rename or narrow (`DROP COLUMN`,
  `RemoveField`, `op.drop_column`, `dropColumn`). Those break the release a
  rollback would return to.
- **Unconfigured says so.** With no `path` lines it prints "Not configured"
  instead of "None".

**Who applies them** is `mode` in the config:
- `manual`: applied by hand; the list tells the approver what must already be on
  production. Set nothing on the box.
- `on-deploy`: `MIGRATE_CMD` in `shared/deploy.env`, e.g.
  `python manage.py migrate --noinput`, `alembic upgrade head`,
  `npx prisma migrate deploy`. It runs before the switch, so the **old** code
  serves against the **new** schema for a moment; expand-only is not optional.

Either way, a rollback never runs a down-migration.

## The app side

1. Serve the version from the `VERSION` file in the release root, resolved
   through the symlink at start-up:

   ```python
   # FastAPI / Litestar
   VERSION = (Path(__file__).resolve().parents[N] / "VERSION").read_text().strip()

   @app.get("/health")
   def health(): return {"version": VERSION}
   ```
   ```python
   # Django: settings.py
   VERSION = (BASE_DIR.resolve().parent / "VERSION").read_text().strip()
   # urls.py
   path("health", lambda r: JsonResponse({"version": settings.VERSION}))
   ```
   ```ts
   // Express
   const VERSION = readFileSync(join(realpathSync(__dirname), "../VERSION"), "utf8").trim();
   app.get("/health", (_req, res) => res.json({ version: VERSION }));
   ```
   Locally there is no `VERSION` file; fall back to `"dev"`. Send the same value
   as your error tracker's `release`.
2. The health route must answer the probe's Host (`HEALTH_HOST`) and must not
   need auth or a database round trip that can time out.

## Box setup (once)

1. `scp deploy/release.sh box:` then `DEPLOY_ROOT=/opt/<app> bash release.sh init`.
2. Fill `shared/deploy.env` and `shared/LINKS`; put `.env` and other untracked
   files in `shared/`.
3. Install the units from `deploy/systemd/*.example`, paths through `current/`;
   `systemctl enable` them. Point nginx aliases through `current/`.
4. The deploy user needs passwordless `sudo systemctl {start,stop,restart}` for
   those units and `journalctl -u`.
5. GitHub: environments `production` and `development`, each with secrets
   `DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_SSH_KEY`, `DEPLOY_KNOWN_HOSTS`
   (`ssh-keyscan -H <host>`, fingerprint checked against the box console) and
   variable `DEPLOY_ROOT`; repository variable `RELEASE_TZ`. Add required
   reviewers to `production`.
6. Set up OS security updates (below).

**Moving an existing in-place box over:** read every path the units and nginx
use first (`systemctl cat`, `nginx -T`), and list each untracked file the app
reads. A missed nginx `alias` keeps pointing at the old checkout and 404s once it
is gone.

## OS security updates

Ubuntu's `unattended-upgrades` installs security updates daily but by default never
reboots, so a fixed kernel can sit installed while the box runs the vulnerable one.
Set the times in both files, then:

```bash
sudo cp deploy/os-updates/52-auto-reboot.example /etc/apt/apt.conf.d/52-auto-reboot
sudo mkdir -p /etc/systemd/system/apt-daily-upgrade.timer.d
sudo cp deploy/os-updates/apt-daily-upgrade.timer.override.conf.example \
  /etc/systemd/system/apt-daily-upgrade.timer.d/override.conf
sudo systemctl daemon-reload && sudo systemctl restart apt-daily-upgrade.timer
```

- **Every unit must be enabled** (`systemctl is-enabled`), or it stays down after an
  automatic reboot. Reboot a non-production box first.
- **Check what is running, not what is installed:** `uname -r` against the fixed
  version for that kernel package, and `ls /var/run/reboot-required`.
- **Long jobs that must not be interrupted:** upgrades can restart their unit
  mid-run. Exclude it in `/etc/needrestart/conf.d/50-<unit>.conf`:
  `$nrconf{override_rc}{qr(^<unit>\.service$)} = 0;`. It keeps the old libraries until
  its next restart, and an automatic reboot still stops it.

## Rolling back

Actions → **Rollback release** → box + version (blank lists). On the box:
`DEPLOY_ROOT=/opt/<app> bash ~/release.sh list | rollback <version>`.
It only reaches releases still on the box (`KEEP_RELEASES`).
