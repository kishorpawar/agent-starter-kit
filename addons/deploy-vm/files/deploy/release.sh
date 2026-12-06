#!/usr/bin/env bash
# Versioned releases on one VM: every deploy is an immutable directory, the live
# one is a symlink, rollback is a symlink swap. Runs ON the box; the deploy
# workflows copy it there and call it, so a change here ships with the release.
#
#   release.sh init                        create the layout under $DEPLOY_ROOT
#   release.sh deploy   <version> <sha>    build, (migrate), switch, health-gate
#   release.sh rollback <version>          switch back to an already-built release
#   release.sh list                        built releases, the live one marked
#
# $DEPLOY_ROOT (required, e.g. /opt/myapp):
#   repo.git/              bare repo; the workflow pushes each release commit here
#   releases/<version>/    code + its own deps, VERSION, REVISION, .complete
#   current -> releases/<version>    what every systemd unit runs
#   shared/LINKS           untracked files to symlink into each release
#   shared/deploy.env      per-box settings (below)
#   release_history.log    one line per deploy / rollback / failed attempt
#
# Two config files, split by who owns the fact:
#   deploy/build.env (in the repo)  what the app IS: app dirs, build/smoke commands
#   shared/deploy.env (on the box)  where it RUNS: units, health probe, migrations
# Full design: docs/agents/DEPLOY.md

set -euo pipefail

ROOT="${DEPLOY_ROOT:?set DEPLOY_ROOT (e.g. /opt/myapp)}"
RELEASES="$ROOT/releases"
SHARED="$ROOT/shared"
REPO="$ROOT/repo.git"
CURRENT="$ROOT/current"
HISTORY="$ROOT/release_history.log"

if [ -f "$SHARED/deploy.env" ]; then
  # shellcheck disable=SC1091
  . "$SHARED/deploy.env"
fi

API_UNIT="${API_UNIT:-}"
# Units stopped before the switch and started after it (workers, schedulers).
# Stopping them first means no job runs half on the old code, half on the new.
WORKER_UNITS="${WORKER_UNITS:-}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8000/health}"
# Some apps reject Host: 127.0.0.1 (Django ALLOWED_HOSTS, TrustedHostMiddleware).
HEALTH_HOST="${HEALTH_HOST:-}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
# Optional. Runs inside the NEW release, after it is built and BEFORE the switch,
# while the old release still serves -- so every migration must be backward
# compatible (expand now, contract in a later release). Empty = migrations are
# applied by hand; the deploy workflow lists them for the approver instead.
MIGRATE_CMD="${MIGRATE_CMD:-}"

log() { echo "[release] $*"; }
die() {
  echo "[release] ERROR: $*" >&2
  exit 1
}

check_version() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid version '$1'"
}

lock() {
  # The workflows share a concurrency group, but a human can SSH in.
  command -v flock >/dev/null || die "flock not found (util-linux)"
  exec 9>"$ROOT/.release.lock"
  flock -w 900 9 || die "another release operation holds $ROOT/.release.lock"
}

live_version() {
  if [ -L "$CURRENT" ]; then
    basename "$(readlink "$CURRENT")"
  fi
}

units() {
  local verb="$1" unit
  for unit in $WORKER_UNITS; do
    sudo systemctl "$verb" "$unit" || log "warn: could not $verb $unit"
  done
}

start_workers() { units start; } # from the EXIT trap too; starting a running unit is a no-op

report_workers() {
  local unit
  for unit in $WORKER_UNITS; do
    if systemctl is-active --quiet "$unit"; then log "  $unit active"; else log "  WARNING: $unit is NOT active"; fi
  done
}

link_shared() {
  local rel="$1" manifest="$SHARED/LINKS" path
  [ -f "$manifest" ] || die "missing $manifest"
  while IFS= read -r path || [ -n "$path" ]; do
    path="${path%%#*}"
    path="${path#"${path%%[![:space:]]*}"}"
    path="${path%"${path##*[![:space:]]}"}"
    path="${path%/}"
    [ -n "$path" ] || continue
    case "$path" in /* | *..*) die "LINKS entry must be a repo-relative path: '$path'" ;; esac
    [ -e "$SHARED/$path" ] || die "shared/$path is listed in LINKS but does not exist"
    # Tracked AND listed means the repo and the box disagree about who owns it.
    [ ! -e "$rel/$path" ] || die "'$path' is tracked in git AND listed in shared/LINKS"
    mkdir -p "$(dirname "$rel/$path")"
    ln -s "$SHARED/$path" "$rel/$path"
  done <"$manifest"
}

build() {
  local version="$1" sha="$2" rel="$RELEASES/$1" hook

  if [ -f "$rel/.complete" ]; then
    [ "$(cat "$rel/REVISION")" = "$sha" ] ||
      die "release $version already exists at $(cat "$rel/REVISION"), not $sha"
    log "release $version already built at $sha; reusing it"
    return
  fi

  # The workflow pushes the commit here; fall back to fetching if the bare repo
  # has a remote (a box with its own read-only deploy key).
  if ! git -C "$REPO" cat-file -e "$sha^{commit}" 2>/dev/null && [ -n "$(git -C "$REPO" remote)" ]; then
    log "fetching $sha"
    git -C "$REPO" remote update --prune >/dev/null
  fi
  git -C "$REPO" cat-file -e "$sha^{commit}" 2>/dev/null || die "commit $sha not found in $REPO"

  # Build at the final path, not a temp dir: virtualenv entry points and some
  # node binaries hard-code their absolute path. `.complete` marks a usable release.
  rm -rf "$rel"
  mkdir -p "$rel"
  git -C "$REPO" archive "$sha" | tar -x -C "$rel"
  echo "$version" >"$rel/VERSION"
  echo "$sha" >"$rel/REVISION"
  link_shared "$rel"

  [ -f "$rel/deploy/build.env" ] || die "deploy/build.env missing from the release"
  shopt -s nullglob
  local hooks=("$rel"/deploy/build.d/*.sh)
  shopt -u nullglob
  [ ${#hooks[@]} -gt 0 ] || die "no build hooks in deploy/build.d/"
  for hook in "${hooks[@]}"; do
    log "build: $(basename "$hook")"
    # Hooks run from the release root with build.env loaded. A non-zero exit
    # stops the deploy with production untouched.
    # shellcheck disable=SC1091 # build.env comes from the release being built
    (cd "$rel" && set -a && . deploy/build.env && set +a && RELEASE_DIR="$rel" bash "$hook") ||
      die "build hook $(basename "$hook") failed; nothing was switched"
  done

  touch "$rel/.complete"
  log "built $version"
}

migrate() {
  local rel="$RELEASES/$1"
  [ -n "$MIGRATE_CMD" ] || return 0
  log "migrate: $MIGRATE_CMD"
  # PATH puts the release's own tools first (.venv/bin, node_modules/.bin).
  (cd "$rel" && PATH="$rel/.venv/bin:$rel/node_modules/.bin:$PATH" bash -c "$MIGRATE_CMD") ||
    die "migration failed; the old release is still live. Check what was applied before retrying"
}

switch_to() {
  # Rename over the old link so `current` never disappears, not even briefly.
  ln -sfn "releases/$1" "$ROOT/.current.tmp"
  mv -Tf "$ROOT/.current.tmp" "$CURRENT"
}

healthy() {
  # True only once the health URL reports THIS version. A 200 from the previous
  # process still draining, or from a crashed-then-restarted old binary, is not it.
  local version="$1" deadline=$((SECONDS + HEALTH_TIMEOUT)) body
  local hdr=()
  [ -z "$HEALTH_HOST" ] || hdr=(-H "Host: $HEALTH_HOST")
  while [ "$SECONDS" -lt "$deadline" ]; do
    if body="$(curl -fsS --max-time 5 ${hdr[@]+"${hdr[@]}"} "$HEALTH_URL" 2>/dev/null)" &&
      printf '%s' "$body" | tr -d ' \n\t' | grep -qF "\"version\":\"$version\""; then
      return 0
    fi
    sleep 2
  done
  return 1
}

activate() {
  local version="$1" action="$2" rel="$RELEASES/$1" prev
  [ -n "$API_UNIT" ] || die "set API_UNIT in $SHARED/deploy.env"
  [ -f "$rel/.complete" ] || die "release $version is not built (run: release.sh list)"
  prev="$(live_version)"

  trap start_workers EXIT
  units stop

  log "switching ${prev:-<none>} -> $version"
  switch_to "$version"
  if sudo systemctl restart "$API_UNIT" && healthy "$version"; then
    log "$version is live"
    echo "$(date -Is 2>/dev/null || date) $action $version $(cat "$rel/REVISION") prev=${prev:-none} by=${RELEASE_ACTOR:-unknown}" >>"$HISTORY"
  else
    log "$version did not report healthy within ${HEALTH_TIMEOUT}s"
    sudo journalctl -u "$API_UNIT" -n 50 --no-pager 2>/dev/null || true
    if [ -z "$prev" ] || [ "$prev" = "$version" ]; then
      die "no other release to revert to; manual intervention required"
    fi
    log "reverting to $prev"
    switch_to "$prev"
    sudo systemctl restart "$API_UNIT" || true
    if healthy "$prev"; then log "reverted; $prev is live"; else log "WARNING: $prev did not report healthy either"; fi
    echo "$(date -Is 2>/dev/null || date) failed-$action $version reverted-to=$prev by=${RELEASE_ACTOR:-unknown}" >>"$HISTORY"
    exit 1
  fi

  start_workers
  report_workers
}

prune() {
  # Failed builds (no .complete) are never worth keeping, and must not use up
  # KEEP_RELEASES slots. Of the complete ones keep the newest $KEEP_RELEASES,
  # plus always the live one and the last DIFFERENT release that was live before
  # it (the rollback target). Read it from all of history, not the last line: a
  # re-run of the live version records prev=<itself>.
  local live prev dir name
  live="$(live_version)"
  prev="$(grep -o ' prev=[^ ]*' "$HISTORY" 2>/dev/null | sed 's/ prev=//' | grep -vx -e "$live" -e none | tail -n 1 || true)"
  for dir in "$RELEASES"/*/; do
    [ -d "$dir" ] && [ ! -f "$dir/.complete" ] && { log "pruning failed build $(basename "$dir")"; rm -rf "$dir"; }
  done
  # shellcheck disable=SC2012
  ls -1dt "$RELEASES"/*/ 2>/dev/null | tail -n +"$((KEEP_RELEASES + 1))" | while read -r dir; do
    name="$(basename "$dir")"
    [ "$name" = "$live" ] || [ "$name" = "$prev" ] && continue
    log "pruning $name"
    rm -rf "$dir"
  done
}

list() {
  local live dir name
  live="$(live_version)"
  # shellcheck disable=SC2012
  ls -1dt "$RELEASES"/*/ 2>/dev/null | while read -r dir; do
    name="$(basename "$dir")"
    if [ ! -f "$dir/.complete" ]; then
      printf '   %-28s (incomplete build)\n' "$name"
      continue
    fi
    printf '%s %-28s %s\n' "$([ "$name" = "$live" ] && echo '*' || echo ' ')" "$name" "$(cut -c1-12 "$dir/REVISION")"
  done
  if [ -f "$HISTORY" ]; then
    echo
    echo "recent activity:"
    tail -n 10 "$HISTORY"
  fi
}

init() {
  [ ! -e "$REPO" ] || die "$REPO already exists"
  mkdir -p "$RELEASES" "$SHARED"
  git init --bare --quiet "$REPO"
  [ -f "$SHARED/LINKS" ] || printf '# repo-relative paths to symlink from shared/ into every release, e.g.\n# .env\n' >"$SHARED/LINKS"
  [ -f "$SHARED/deploy.env" ] || cat >"$SHARED/deploy.env" <<'ENV'
API_UNIT=            # systemd unit serving HTTP, e.g. myapp
WORKER_UNITS=        # space-separated, stopped/started around a switch; empty = none
HEALTH_URL=http://127.0.0.1:8000/health
HEALTH_HOST=         # Host header the app accepts, if it rejects 127.0.0.1
HEALTH_TIMEOUT=90
KEEP_RELEASES=5
MIGRATE_CMD=         # empty = migrations applied by hand
ENV
  log "layout created under $ROOT; fill $SHARED/deploy.env and $SHARED/LINKS"
}

check_layout() {
  [ -d "$REPO" ] && [ -f "$SHARED/LINKS" ] || die "$ROOT is not in the release layout; run: release.sh init"
  # Never run from inside a release: prune may delete it.
  cd "$ROOT"
}

cmd="${1:-}"
case "$cmd" in
  init) init ;;
  deploy)
    [ $# -eq 3 ] || die "usage: release.sh deploy <version> <commit-sha>"
    check_version "$2"
    [[ "$3" =~ ^[0-9a-f]{40}$ ]] || die "commit must be a full 40-char sha, got '$3'"
    check_layout
    lock
    build "$2" "$3"
    migrate "$2"
    activate "$2" deploy
    prune
    ;;
  rollback)
    [ $# -eq 2 ] || die "usage: release.sh rollback <version>"
    check_version "$2"
    check_layout
    lock
    activate "$2" rollback
    ;;
  list) list ;;
  *) die "usage: release.sh {init | deploy <version> <sha> | rollback <version> | list}" ;;
esac
