# Agent Starter Kit

Drop-in setup for a new repo worked on by coding agents (Claude Code, Codex, Cursor,
Gemini CLI, Copilot). Distilled from what held up on a production FastAPI + Postgres
fintech backend: the practices worth copying, and guard rails against the mistakes it
made.

It is built from parts, so it stays agent- and stack-agnostic:

```
core/            every repo: AGENTS.md, SOUL.md, agent pointer files, the shared
                 check script + hook wiring, pre-commit, tasks/, docs/agents/
stacks/python/   black + flake8, pip-audit, pytest isolation (conftest.py)
stacks/node/     prettier + eslint (typescript-eslint), npm/pnpm/yarn audit,
                 vitest/jest isolation (setup-env.ts)
stacks/flutter/  dart format + dart analyze, osv-scanner, flutter test isolation
                 (flutter_test_config.dart)
addons/web-api/  response-contract + ownership rules, ownership test (py / ts)
addons/postgres/ RLS-first, migration and canonical-definition rules
addons/deploy-vm/
                 versioned releases on one VM (systemd + nginx): health-gated
                 switch, automatic revert, one-click rollback, per-stack build
                 hooks (python / node), framework-agnostic DB-change listing
```

## Install

```bash
# Python API on Postgres
~/workspace/agent-starter-kit/install.sh /path/to/repo --stack python --addon web-api --addon postgres

# Next.js / Node frontend or API
~/workspace/agent-starter-kit/install.sh /path/to/repo --stack node

# Flutter app
~/workspace/agent-starter-kit/install.sh /path/to/repo --stack flutter

# Deployed to a VM with systemd (any of the above + deploy-vm)
~/workspace/agent-starter-kit/install.sh /path/to/repo --stack python --addon postgres --addon deploy-vm

# Monorepo: stacks combine
~/workspace/agent-starter-kit/install.sh /path/to/repo --stack python --stack node --addon web-api
```

`--dry-run` lists what would be added. Existing files are never overwritten without
`--force`; skipped ones are listed for a manual merge.

The installer:
- copies core, each stack's files, and each add-on's files (plus its per-stack files,
  e.g. the Python or TypeScript ownership test),
- appends each add-on's per-stack blocks (`addons/<a>/<stack>/append/<path>`) to the
  file at `<path>`, e.g. one settings block per stack in `deploy/build.env`,
- builds **one AGENTS.md**: core rules, then each stack's and add-on's section,
- merges each stack's allowed commands into `.claude/settings.json`.

## How it stays agnostic

**One instruction file.** AGENTS.md is read natively by Codex, Cursor and others.
`CLAUDE.md` and `GEMINI.md` import it (`@AGENTS.md`); `.github/copilot-instructions.md`
points to it. Rules are added to AGENTS.md only.

**One check script.** `.agents/hooks/check-files.sh <files>` runs every installed
`.agents/hooks/stacks/<stack>.sh`; each formats and lints the extensions it owns and
ignores the rest. Everything calls this one script:

| Caller | Wiring | When |
|--------|--------|------|
| Claude Code | `.claude/settings.json` → `.claude/hooks/on-edit.sh` | after every Edit/Write; exit 2 makes the agent fix it |
| Any agent with an end-of-turn hook | point it at `.agents/hooks/check-changed.sh` | checks every changed file |
| Agents without hooks, and humans | pre-commit `agent-check` | every commit |

Adding a stack means adding one script; no YAML or JSON merging.

**One audit script.** `scripts/dep-check.sh` runs every `scripts/dep-check.d/*.sh` on
pre-push.

## Deploying to a VM (`deploy-vm`)

For apps run by systemd behind nginx on one VM. Containers or a PaaS have their own
release mechanism, and Flutter apps ship through the stores, so skip it there.

- Every deploy builds a new directory beside the live one; `current` is a symlink.
  The switch is health-gated: the new process must report **its own** version, or the
  box reverts to the previous release by itself. Rollback is a workflow button.
- Config is split by owner: `deploy/build.env` (tracked) says what the app is;
  `shared/deploy.env` on the box says where it runs.
- `deploy/db-changes.sh` lists the migrations a release carries, for whoever approves
  it, and flags drops and renames. Uncomment your framework in
  `deploy/db-changes.conf` (raw SQL, Django, Alembic, Prisma, Knex, Drizzle, ...);
  left unconfigured it says "Not configured", never "None".
- The app serves `{"version": ...}` from the release's `VERSION` file.

Box setup, the app-side snippet per framework and the rollback rules:
`docs/agents/DEPLOY.md` in the installed repo.

## Adding another stack

Create `stacks/<name>/` with:
- `files/.agents/hooks/stacks/<name>.sh`: takes one file path; exit 0 for extensions
  it doesn't own; format in place; exit non-zero with lint output on stderr. If the
  toolchain isn't installed: warn and exit 0, **unless `AGENT_CHECK_STRICT=1`** (set by
  pre-commit), then exit 1, so a commit never passes just because nothing ran. Copy
  the `missing()` helper from an existing stack script.
- `files/scripts/dep-check.d/<name>.sh`: vulnerability audit, non-zero on findings.
- `files/...`: lint config and a test-isolation file that blocks real network/service
  access *by default*.
- `AGENTS.section.md`: a `### Stack: <name>` section with commands and rules.
- `claude-permissions.json`: a JSON array of allowed Bash commands.

To make it deployable with `deploy-vm`, also add
`addons/deploy-vm/<name>/files/deploy/build.d/<name>.sh` (install, build, smoke test;
exit 0 when its app dir isn't set) and `addons/deploy-vm/<name>/append/deploy/build.env`
(its settings block).

## The habits that make it work

The files are scaffolding. The value comes from five habits:

1. **One instruction file.** Add rules only to AGENTS.md.
2. **Corrections become rules.** Every user correction → dated entry in
   `tasks/lessons.md` → recurring themes get folded into AGENTS.md "Hard-Won Rules".
3. **Feature docs are read before touching.** Each non-obvious feature gets a doc from
   the template, plus one line in `docs/INDEX.md` saying when to read it. AGENTS.md
   points at the index and doesn't list the docs, so it stays small.
4. **Done means proven.** Tests fail without the fix, checks pass on every edit, a
   security review on sensitive diffs, every response field traced to its source.
5. **Spend context on the task, not the setup.** `/clear` between unrelated tasks;
   give file paths, symbols and the exact error (or Sentry ID) instead of "it's
   broken"; batch follow-ups into one message; lower `/effort` for mechanical edits;
   enable only the plugins the repo needs; archive shipped entries from the memory
   index. Details: `docs/agents/TOOLING.md` → "Context cost".

## Mistakes this kit is built to prevent

- **Production credentials reaching tests.** Each stack's isolation file makes this
  impossible by default instead of something an agent has to remember. The Claude
  settings also deny reading `.env`.
- **A broken full test suite.** Once the baseline is red, "run only touched files"
  becomes permanent and regressions hide. Keep the suite green from the first commit.
- **Lint with no config.** Whole-tree lint becomes noise nobody reads. Every stack
  ships its lint config.
- **Instruction files drifting.** One source, pointers elsewhere.
- **Instruction files bloating.** The production repo's AGENTS.md reached 47 KB
  (~12k tokens on every turn), mostly a paragraph per feature doc. The kit keeps
  feature docs in `docs/INDEX.md` and sets a ~20 KB budget for AGENTS.md. See
  `docs/agents/TOOLING.md` → "Context cost" for plugins and memory.
- **Deploys that can't be undone.** An in-place `git pull` + install leaves a
  half-written environment serving traffic. `deploy-vm` builds beside the live
  release, keeps the rollback target even through re-runs and failed builds, and
  its AGENTS.md section requires migrations that the previous release survives
  (rollback never undoes one).
- **Skills documented but not present.** If AGENTS.md lists a skill, check the folder
  has it. See `core/files/docs/agents/TOOLING.md` for what's worth installing.
