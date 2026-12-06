#!/usr/bin/env bash
# Python build hook: own virtualenv per release, install, smoke-test.
# Runs from the release root with deploy/build.env loaded (see release.sh).
set -euo pipefail
[ "${PY_APP_DIR:-}" ] || { echo "python hook: PY_APP_DIR not set in deploy/build.env; skipping"; exit 0; }

python="${PYTHON:-python3}"
echo "  venv ($("$python" --version 2>&1))"
"$python" -m venv .venv
.venv/bin/pip install --quiet --upgrade pip
# Run pip from the release root, not PY_APP_DIR: relative paths inside a
# requirements file (a vendored wheel) resolve against the cwd.
.venv/bin/pip install --quiet -r "$PY_APP_DIR/${PY_REQUIREMENTS:-requirements.txt}"

for bin in ${PY_REQUIRED_BINS:-}; do
  [ -x ".venv/bin/$bin" ] || { echo "  $bin missing from the venv; add it to ${PY_REQUIREMENTS:-requirements.txt}" >&2; exit 1; }
done

export PATH="$RELEASE_DIR/.venv/bin:$PATH"
# Optional build step, e.g. Django: python manage.py collectstatic --noinput
if [ "${PY_BUILD:-}" ]; then (cd "$PY_APP_DIR" && bash -c "$PY_BUILD"); fi

# The smoke test runs while the old release is still serving, so a broken import
# fails the deploy instead of the restart. Make it the same import the server does.
if [ "${PY_SMOKE:-}" ]; then
  echo "  smoke: $PY_SMOKE"
  (cd "$PY_APP_DIR" && timeout 180 bash -c "$PY_SMOKE")
else
  echo "  WARNING: PY_SMOKE not set; a broken import will only show up after the switch" >&2
fi
