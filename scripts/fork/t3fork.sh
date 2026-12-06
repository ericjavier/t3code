#!/usr/bin/env bash
# Personal fork workflow, one command:
#   1. preflight   tools, disk, clean tree on main
#   2. sync        merge upstream/main (pingdotgg) into your main
#   3. install     workspace dependencies
#   4. gates       CI's fast checks on your fork's changes (check:changed vs upstream)
#   5. build       "T3 Code Fork" macOS app (own bundle id, ~/.t3-fork, own profile)
#   6. install     replace /Applications/T3 Code Fork.app and open it
#   7. push        your main to origin (your fork) once everything passed
#
# Usage: scripts/fork/t3fork.sh [--no-sync] [--no-push] [--no-open]
set -euo pipefail

FLAVOR="fork"
APP_NAME="T3 Code Fork"
BUNDLE_ID="com.t3tools.t3code.fork"
BRANCH="main"
UPSTREAM_REF="upstream/main"
INSTALL_DIR="/Applications"
MIN_FREE_GB=10
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

sync=1 push=1 open_app=1
for arg in "$@"; do
  case "$arg" in
    --no-sync) sync=0 ;;
    --no-push) push=0 ;;
    --no-open) open_app=0 ;;
    -h | --help)
      sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $arg (see --help)" >&2
      exit 2
      ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
OUT_DIR="release/$FLAVOR"
LOG_DIR="$ROOT/$OUT_DIR/logs"
started=$(date +%s)

bold=$'\033[1m' green=$'\033[32m' red=$'\033[31m' dim=$'\033[2m' reset=$'\033[0m'
step() { printf '\n%s==> %s%s\n' "$bold" "$1" "$reset"; }
ok() { printf '%s  ✓ %s%s\n' "$green" "$1" "$reset"; }
die() {
  printf '\n%s✗ %s%s\n' "$red" "$1" "$reset" >&2
  exit 1
}

# pnpm rewrites pnpm-lock.yaml on this machine by only dropping its own @pnpm/exe
# entries. A diff with no added lines is that churn; anything else is a real change.
discard_lockfile_churn() {
  if ! git diff --quiet -- pnpm-lock.yaml && [ -z "$(git diff -- pnpm-lock.yaml | grep -E '^\+[^+]' || true)" ]; then
    git checkout -- pnpm-lock.yaml
  fi
}

# The global vp can be older than the repo's pinned vite-plus; prefer the repo's.
use_repo_vp() {
  if [ -x "$ROOT/node_modules/.bin/vp" ]; then
    export PATH="$ROOT/node_modules/.bin:$PATH"
  fi
}

run_logged() {
  local name="$1"
  shift
  local log="$LOG_DIR/$name.log"
  if ! "$@" >"$log" 2>&1; then
    tail -40 "$log" >&2
    die "$name failed. Full log: $log"
  fi
}

# --- 1. preflight -----------------------------------------------------------
step "Preflight"
[ "$(uname -s)" = "Darwin" ] && [ "$(uname -m)" = "arm64" ] || die "This script builds for Apple Silicon macOS."
for tool in git vp cargo rustup xcode-select codesign plutil ditto osascript; do
  command -v "$tool" >/dev/null 2>&1 || die "Missing '$tool' on PATH."
done
xcode-select -p >/dev/null 2>&1 || die "Xcode command line tools are missing: run xcode-select --install"
rustup target list --installed | grep -qx aarch64-apple-darwin ||
  die "Rust target missing: run rustup target add aarch64-apple-darwin"
free_gb=$(df -g "$ROOT" | awk 'NR==2 {print $4}')
[ "$free_gb" -ge "$MIN_FREE_GB" ] || die "Only ${free_gb}GB free; need ${MIN_FREE_GB}GB."
git remote get-url upstream >/dev/null 2>&1 || die "No 'upstream' remote (git remote add upstream https://github.com/pingdotgg/t3code.git)."
git remote get-url origin >/dev/null 2>&1 || die "No 'origin' remote pointing at your fork."
[ "$(git branch --show-current)" = "$BRANCH" ] || die "Switch to $BRANCH first (git switch $BRANCH)."
discard_lockfile_churn
[ -z "$(git status --porcelain)" ] || {
  git status --short >&2
  die "Commit or stash your changes first, so the build matches what gets pushed."
}
mkdir -p "$LOG_DIR"
ok "macOS arm64, toolchain present, ${free_gb}GB free, clean $BRANCH"

# --- 2. sync ------------------------------------------------------------------
before_sync=$(git rev-parse HEAD)
if [ "$sync" = 1 ]; then
  step "Sync with upstream"
  git fetch --quiet upstream
  git fetch --quiet origin
  if git rev-parse --verify --quiet "origin/$BRANCH" >/dev/null; then
    git merge --ff-only --quiet "origin/$BRANCH" 2>/dev/null ||
      git merge-base --is-ancestor "origin/$BRANCH" HEAD ||
      die "Your local $BRANCH and origin/$BRANCH have diverged. Reconcile them (git pull) and rerun."
  fi
  behind=$(git rev-list --count "HEAD..$UPSTREAM_REF")
  if [ "$behind" -gt 0 ]; then
    if ! git merge --no-edit --quiet -m "Merge $UPSTREAM_REF into fork" "$UPSTREAM_REF" >/dev/null; then
      conflicts=$(git diff --name-only --diff-filter=U)
      git merge --abort 2>/dev/null || true
      printf '%s\n' "$conflicts" >&2
      die "Upstream conflicts with your changes in the files above. Resolve with: git merge $UPSTREAM_REF (fix, git commit), then rerun."
    fi
    ok "merged $behind upstream commit(s)"
  else
    ok "already up to date with $UPSTREAM_REF"
  fi
  ahead=$(git rev-list --count "$UPSTREAM_REF..HEAD")
  printf '%s  your fork is %s commit(s) ahead of upstream%s\n' "$dim" "$ahead" "$reset"
fi

undo_hint() {
  if [ $? -ne 0 ] && [ "$(git rev-parse HEAD)" != "$before_sync" ]; then
    printf '%s  The upstream merge is only in your local %s (nothing was pushed or installed).\n  To undo it: git reset --hard %s%s\n' \
      "$dim" "$BRANCH" "$before_sync" "$reset" >&2
  fi
}
trap undo_hint EXIT

# --- 3. dependencies ----------------------------------------------------------
step "Install dependencies"
use_repo_vp
run_logged install vp install
use_repo_vp
discard_lockfile_churn
ok "dependencies installed"

# --- 4. gates -------------------------------------------------------------------
step "Gates (format, lint, knip, i18n, typecheck, tests for your changes)"
# Upstream's CI already covers upstream code; this checks your delta against it.
run_logged gates vp run check:changed "$UPSTREAM_REF" --compact
discard_lockfile_churn
grep -E '^[[:space:]]+(pass|FAIL|TIMEOUT)[[:space:]]' "$LOG_DIR/gates.log" | sed 's/^/  /' || true
ok "all gates passed"

# --- 5. build -------------------------------------------------------------------
step "Build $APP_NAME (takes a few minutes)"
run_logged build env T3CODE_DESKTOP_FLAVOR="$FLAVOR" \
  vp run dist:desktop:artifact --platform mac --target dir --arch arm64 --output-dir "$OUT_DIR"
discard_lockfile_churn
built_app="$ROOT/$OUT_DIR/mac-arm64/$APP_NAME.app"
[ -d "$built_app" ] || die "Build finished but $built_app is missing."

plist="$built_app/Contents/Info.plist"
[ "$(plutil -extract CFBundleIdentifier raw -o - "$plist")" = "$BUNDLE_ID" ] ||
  die "Built app has the wrong bundle id; it would collide with the stock app."
[ "$(plutil -extract LSEnvironment.T3CODE_DESKTOP_FLAVOR raw -o - "$plist" 2>/dev/null)" = "$FLAVOR" ] ||
  die "Built app is missing its flavor, so it would share ~/.t3 with the stock app."
if plutil -extract CFBundleURLTypes json -o - "$plist" | grep -q '"t3code"'; then
  die "Built app registers t3code:// links, which belong to the stock app."
fi
codesign --verify --deep --strict "$built_app" || die "Built app fails signature verification."
ok "built $(plutil -extract CFBundleShortVersionString raw -o - "$plist") ($(git rev-parse --short HEAD))"
trap - EXIT

# --- 6. install -----------------------------------------------------------------
step "Install to $INSTALL_DIR"
target="$INSTALL_DIR/$APP_NAME.app"
fork_running() { [ "$(osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null || echo false)" = "true" ]; }
was_running=0
if fork_running; then
  was_running=1
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null
  for _ in $(seq 1 30); do
    fork_running || break
    sleep 1
  done
  ! fork_running || die "$APP_NAME did not quit. Quit it and rerun with --no-sync."
fi
staging="$INSTALL_DIR/.$APP_NAME.app.installing"
rm -rf "$staging"
ditto "$built_app" "$staging"
rm -rf "$target"
mv "$staging" "$target"
"$LSREGISTER" -f "$target" >/dev/null 2>&1 || true
ok "installed $target"
if [ "$open_app" = 1 ] || [ "$was_running" = 1 ]; then
  open "$target"
  ok "opened $APP_NAME"
fi

# --- 7. push --------------------------------------------------------------------
if [ "$push" = 1 ]; then
  step "Push to your fork"
  if [ "$(git rev-parse HEAD)" = "$(git rev-parse --verify --quiet "origin/$BRANCH" || true)" ]; then
    ok "origin/$BRANCH already up to date"
  else
    git push --quiet origin "$BRANCH"
    ok "pushed $BRANCH to $(git remote get-url origin)"
  fi
fi

printf '\n%sDone in %ss.%s %s uses ~/.t3-%s; your stock T3 Code is untouched.\n' \
  "$bold" "$(($(date +%s) - started))" "$reset" "$APP_NAME" "$FLAVOR"
