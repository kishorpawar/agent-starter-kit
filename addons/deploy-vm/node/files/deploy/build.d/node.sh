#!/usr/bin/env bash
# Node build hook: clean install from the lockfile, build, optional prune, smoke-test.
# Runs from the release root with deploy/build.env loaded (see release.sh).
set -euo pipefail
[ "${NODE_APP_DIR:-}" ] || { echo "node hook: NODE_APP_DIR not set in deploy/build.env; skipping"; exit 0; }
cd "$NODE_APP_DIR"
echo "  node $(node --version)"

# Install exactly the lockfile; never resolve new versions on the box.
if [ -f pnpm-lock.yaml ]; then pnpm install --frozen-lockfile
elif [ -f yarn.lock ]; then yarn install --frozen-lockfile
elif [ -f package-lock.json ]; then npm ci --no-audit --no-fund
else echo "  no lockfile in $NODE_APP_DIR; refusing to resolve versions on the box" >&2; exit 1; fi

bash -c "${NODE_BUILD:-npm run build --if-present}"
if [ "${NODE_PRUNE:-0}" = 1 ]; then npm prune --omit=dev; fi

if [ "${NODE_SMOKE:-}" ]; then
  echo "  smoke: $NODE_SMOKE"
  timeout 180 bash -c "$NODE_SMOKE"
else
  echo "  WARNING: NODE_SMOKE not set; a broken build will only show up after the switch" >&2
fi
