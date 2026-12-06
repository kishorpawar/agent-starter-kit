### Add-on: VM deploys (versioned releases)

Read `docs/agents/DEPLOY.md` before touching `deploy/`, the deploy workflows or a
systemd unit.

- **Every schema change must survive a rollback.** Rollback switches code, never the
  database. Expand first (add a column, table, nullable field), contract in a *later*
  release once no kept release reads the old shape. A drop, rename, type change or new
  `NOT NULL` in the same release as the code that needs it is a broken rollback.
- **A model change ships with its migration file.** `deploy/db-changes.sh` only sees
  files; an ORM model edited without `makemigrations` / an Alembic revision is
  invisible to the approver. Keep the CI check listed in `deploy/db-changes.conf`.
  A new migration folder or framework goes into `deploy/db-changes.conf` in the same PR.
- **The health endpoint reports the version.** `GET` health → `{"version": "<VERSION file>"}`.
  It is how a deploy tells the new process from the old one; never hardcode or cache it
  across releases.
- **Untracked runtime files are listed, not assumed.** A file the app needs that git
  does not track (`.env`, keys, per-box config) goes in `shared/` and `shared/LINKS`.
  Paths that must outlive a release (uploads, schedule state, sockets) live in `shared/`
  too, never inside a release directory: old releases are pruned.
- **Never install into a live release.** Dependencies go into a new release directory;
  `pip install` / `npm install` under a running worker is how a half-written package
  takes production down.
- **Memory limits:** measure the idle footprint before setting `MemoryHigh`. Throttled
  at start-up, the app misses the health gate and every deploy rolls back.
- **Trust forwarded headers from the proxy only** (`forwarded_allow_ips`, `trust proxy`).
  `*` lets any caller forge its IP.
