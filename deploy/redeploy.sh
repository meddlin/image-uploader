#!/usr/bin/env bash
#
# Redeploy the image uploader on the Docker VM after a `git pull`:
#
#   git pull
#   ./deploy/redeploy.sh
#
# It checks the tools, git credentials and .env first, builds the new image
# while the current version keeps serving, backs up the SQLite volume, swaps
# versions, health-checks the result, and rolls back on its own if the new
# version doesn't come up. Every run writes a full log to deploy/logs/.
#
# Run with --help for options. docs/docker-vm-deployment.md has the walkthrough.

if [ -z "${BASH_VERSION:-}" ]; then
  echo "This script needs bash. Run it as: ./deploy/redeploy.sh" >&2
  exit 1
fi

set -Eeuo pipefail

# --- Settings (each can be overridden from the environment) -----------------

BACKUP_DIR="${BACKUP_DIR:-$HOME/image-uploader-backups}"
BACKUPS_TO_KEEP="${BACKUPS_TO_KEEP:-10}"
IMAGES_TO_KEEP="${IMAGES_TO_KEEP:-3}"
LOGS_TO_KEEP="${LOGS_TO_KEEP:-30}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"
MIN_FREE_GB="${MIN_FREE_GB:-3}"

IMAGE_REPO="image-uploader"
IMAGE_LABEL="org.opencontainers.image.title=image-uploader"
COMPOSE_FILE="deploy/docker-compose.yml"
ENV_FILE=".env"
COMPOSE_HINT="docker compose --env-file .env -f deploy/docker-compose.yml"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

usage() {
  cat <<EOF
Usage: ./deploy/redeploy.sh [options]

Run this on the VM after \`git pull\`. It checks the setup, builds the new
version while the current one keeps running, backs up the database, swaps
versions, checks that the app responds, and rolls back if it doesn't.

Options:
  --skip-backup   Don't back up the SQLite database before switching versions.
  --no-cache      Build the image from scratch, ignoring Docker's build cache.
  --no-pull       Don't check Docker Hub for newer Node and Caddy images
                  (use this when the VM can't reach the internet).
  -h, --help      Show this help.

Environment overrides:
  BACKUP_DIR        Where database backups go     (default: ~/image-uploader-backups)
  BACKUPS_TO_KEEP   Database backups to keep      (default: 10)
  IMAGES_TO_KEEP    App images to keep            (default: 3)
  HEALTH_TIMEOUT    Seconds to wait for the app   (default: 90)

Each run writes a full log to deploy/logs/redeploy-<date>-<time>.log.
EOF
}

SKIP_BACKUP=0
NO_CACHE=0
NO_PULL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-backup) SKIP_BACKUP=1 ;;
    --no-cache) NO_CACHE=1 ;;
    --no-pull) NO_PULL=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

# --- Logging ----------------------------------------------------------------

RUN_ID="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="$REPO_ROOT/deploy/logs"
LOG_DIR_FALLBACK=0
if ! mkdir -p "$LOG_DIR" 2>/dev/null || [ ! -w "$LOG_DIR" ]; then
  LOG_DIR="${TMPDIR:-/tmp}/image-uploader-deploy-logs"
  LOG_DIR_FALLBACK=1
  mkdir -p "$LOG_DIR"
fi
LOG_FILE="$LOG_DIR/redeploy-$RUN_ID.log"
: >"$LOG_FILE"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  BOLD=$'\033[1m' DIM=$'\033[2m' RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' RESET=$'\033[0m'
else
  BOLD="" DIM="" RED="" GREEN="" YELLOW="" RESET=""
fi

STEP=0
TOTAL_STEPS=8
CURRENT_STEP="getting started"
WARNINGS=""
OUTPUT_START=1

# What is running right now, so a failure can say so (and roll back if needed):
#   untouched    the version from before this run is still running
#   none         nothing was deployed before this run
#   stopped      the old version is stopped and the new one isn't up yet
#   new          the new version is running
#   rolled-back  the new version failed and the old one is running again
#   down         nothing is running
APP_STATE="untouched"
ROLLBACK_ON_FAILURE=0
PREVIOUS_IMAGE_ID=""
PREVIOUS_IMAGE_NAME=""
PREVIOUS_RUNNING=0
DATA_VOLUME=""
BACKUP_FILE=""
HEALTH_PROBLEM=""
PROXY_PROBLEM=""
PROXY_PORT=""

log() { printf '%s\n' "$@" >>"$LOG_FILE"; }

step() {
  STEP=$((STEP + 1))
  CURRENT_STEP="$1"
  printf '\n%s[%d/%d] %s%s\n' "$BOLD" "$STEP" "$TOTAL_STEPS" "$1" "$RESET"
  log "" "=== [$STEP/$TOTAL_STEPS] $1 ($(date '+%Y-%m-%d %H:%M:%S')) ==="
}

ok() {
  printf '  %s✓%s %s\n' "$GREEN" "$RESET" "$1"
  log "  ok: $1"
}

note() {
  printf '  %s\n' "$1"
  log "  $1"
}

# Prefixes every line of $2 with $1.
indent() { printf '%s\n' "$2" | sed "s/^/$1/"; }

# warn <message> [detail lines...]
warn() {
  local message="$1" line
  shift
  printf '  %s! %s%s\n' "$YELLOW" "$message" "$RESET"
  log "  WARNING: $message"
  for line in "$@"; do
    indent "    " "$line"
    log "$(indent "    " "$line")"
  done
  WARNINGS="${WARNINGS}  ! ${message}"$'\n'
}

say_err() {
  local line
  for line in "$@"; do
    printf '%s\n' "$line" >&2
    log "$line"
  done
}

# Runs a command with its output going only to the log, so the terminal stays
# readable. On failure, `fail --output` shows the last lines it printed.
run_logged() {
  log "\$ $*"
  OUTPUT_START=$(($(wc -l <"$LOG_FILE") + 1))
  local rc=0
  "$@" >>"$LOG_FILE" 2>&1 </dev/null || rc=$?
  [ "$rc" -eq 0 ] || log "(exit code $rc)"
  return "$rc"
}

output_tail() {
  tail -n +"$OUTPUT_START" "$LOG_FILE" | tail -n "$1" | sed 's/^/    │ /' || true
}

# Does the last run_logged command's output match this extended regex?
output_has() {
  tail -n +"$OUTPUT_START" "$LOG_FILE" | grep -iE -- "$1" >/dev/null
}

# The last command's output lines that match the regex, without BuildKit's
# "#12 3.456 " prefixes and without repeats.
output_matches() {
  tail -n +"$OUTPUT_START" "$LOG_FILE" | grep -iE -- "$1" |
    sed -E 's/^(#[0-9]+ )?[0-9]+\.[0-9]+ //' | awk '!seen[$0]++' |
    tail -n "$2" | sed 's/^/  │ /' || true
}

# fail [--output] <title> [detail lines...]
# Prints a readable error, rolls back if the old version was already stopped,
# says what is running now, points to the log, and exits.
fail() {
  trap - ERR INT TERM
  set +e
  local show_output=0 title tail_lines=""
  if [ "${1:-}" = "--output" ]; then
    show_output=1
    shift
    # Read it before this function adds its own lines to the log.
    tail_lines="$(output_tail 15)"
  fi
  title="$1"
  shift

  printf '\n%s%s✖ %s%s\n' "$RED" "$BOLD" "$title" "$RESET" >&2
  log "" "FAILED: $title"
  say_err "  (step $STEP of $TOTAL_STEPS: $CURRENT_STEP)"
  if [ $# -gt 0 ]; then
    say_err ""
    local line
    for line in "$@"; do say_err "$(indent "  " "$line")"; done
  fi
  if [ "$show_output" -eq 1 ] && [ -n "$tail_lines" ]; then
    # Already in the log, so only print it.
    printf '\n  Last lines of output:\n%s%s%s\n' "$DIM" "$tail_lines" "$RESET" >&2
  fi

  [ "$ROLLBACK_ON_FAILURE" -eq 1 ] && rollback

  say_err ""
  case "$APP_STATE" in
    untouched)
      if [ "$PREVIOUS_RUNNING" -eq 1 ]; then
        say_err "  Nothing was changed: the current version ($PREVIOUS_IMAGE_NAME) is still running."
      else
        say_err "  Nothing was changed, so the app is in the same state as before this deploy."
      fi
      ;;
    none)
      say_err "  Nothing was running before this deploy, and nothing is running now."
      ;;
    new)
      say_err "  The new version of the app is running."
      ;;
    rolled-back)
      say_err "  Rolled back: the previous version is running again."
      ;;
    *)
      if [ -n "$PREVIOUS_IMAGE_ID" ]; then
        say_err "  The app is DOWN: rolling back to the previous version also failed." \
          "  → Start the previous version by hand (from $REPO_ROOT):" \
          "      IMAGE_UPLOADER_IMAGE=$IMAGE_REPO:rollback $COMPOSE_HINT up -d app"
      else
        say_err "  The app isn't working, and there's no earlier version to go back to."
      fi
      if [ -n "$BACKUP_FILE" ]; then
        say_err "  → Database backup from before this deploy: $BACKUP_FILE" \
          "    (\"Restore a database backup\" in docs/docker-vm-deployment.md)"
      fi
      ;;
  esac
  say_err "" "  Full log: $LOG_FILE"
  exit 1
}

on_unexpected_error() {
  fail "Unexpected error" \
    "The command \`$3\` (redeploy.sh line $2) failed with exit code $1." \
    "This is probably a bug in the script or an unusual setup; the log has the details."
}
trap 'on_unexpected_error $? $LINENO "$BASH_COMMAND"' ERR
trap 'fail "Deploy interrupted" "The deploy was cancelled (Ctrl-C or a stop signal)."' INT TERM

compose() { docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"; }

need() {
  command -v "$1" >/dev/null 2>&1 || fail "$1 isn't installed" "$2"
}

with_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$@"
  else
    shift
    "$@"
  fi
}

# Reads KEY from .env the way Docker Compose does: the last assignment wins,
# `export`, surrounding quotes, inline comments and Windows line endings are
# stripped.
env_value() {
  awk -v key="$1" -v q="'" '
    { sub(/\r$/, "") }
    /^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/ {
      line = $0
      sub(/^[[:space:]]*(export[[:space:]]+)?/, "", line)
      name = line
      sub(/[[:space:]]*=.*/, "", name)
      if (name == key) { value = line; sub(/^[^=]*=[[:space:]]*/, "", value); found = 1 }
    }
    END {
      if (!found) exit
      first = substr(value, 1, 1)
      if (first == "\"" || first == q) {
        sub(/[[:space:]]+$/, "", value)
        if (length(value) >= 2 && substr(value, length(value), 1) == first) {
          value = substr(value, 2, length(value) - 2)
        }
      } else {
        sub(/[[:space:]]+#.*$/, "", value)
        sub(/[[:space:]]+$/, "", value)
      }
      print value
    }' "$ENV_FILE"
}

save_app_logs() {
  log "" "--- App container output ($1), last 200 lines ---"
  compose logs --no-color --tail=200 app >>"$LOG_FILE" 2>&1 || true
  log "--- end of app container output ---"
}

# Node script run inside the app container. Opening /assets makes the app
# create any missing SQLite tables and read the catalog, so a pass means the
# database is usable too. Exit 2 = not listening yet, 1 = answered with an error.
PROBE_JS='
(async () => {
  for (const path of ["/", "/assets"]) {
    let res;
    try {
      res = await fetch("http://127.0.0.1:3000" + path, {
        redirect: "manual",
        signal: AbortSignal.timeout(15000)
      });
    } catch (error) {
      console.log(path + " is not answering yet (" + (error.cause?.code || error.name) + ")");
      process.exit(2);
    }
    if (res.status >= 400) {
      console.log(path + " returned HTTP " + res.status);
      process.exit(1);
    }
  }
})();
'

# Waits for the app container to stay up and answer HTTP requests.
# Sets HEALTH_PROBLEM when it gives up.
wait_for_app() {
  local deadline=$((SECONDS + $1)) cid state result rc http_errors=0
  HEALTH_PROBLEM="the app didn't answer within $1 seconds"
  while [ "$SECONDS" -lt "$deadline" ]; do
    cid="$(compose ps -q app 2>/dev/null || true)"
    state=""
    [ -z "$cid" ] || state="$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$cid" 2>/dev/null || true)"
    case "$state" in
      "running 0")
        rc=0
        result="$(compose exec -T app node -e "$PROBE_JS" 2>&1 </dev/null)" || rc=$?
        [ "$rc" -eq 0 ] && return 0
        HEALTH_PROBLEM="${result##*$'\n'}"
        if [ "$rc" -eq 1 ]; then
          http_errors=$((http_errors + 1))
          [ "$http_errors" -ge 3 ] && return 1
        fi
        ;;
      running* | restarting* | exited* | dead*)
        HEALTH_PROBLEM="the app crashed while starting (container status: ${state%% *})"
        return 1
        ;;
    esac
    sleep 2
  done
  return 1
}

# Checks that Caddy serves the app on the published host port.
check_proxy() {
  local mapping url code="" i
  mapping="$(compose port caddy 80 2>/dev/null || true)"
  PROXY_PORT="${mapping##*:}"
  if [ -z "$PROXY_PORT" ]; then
    PROXY_PROBLEM="Caddy isn't publishing port 80 (the caddy container may not be running)"
    return 1
  fi
  url="http://127.0.0.1:$PROXY_PORT/"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if command -v curl >/dev/null 2>&1; then
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)"
    elif command -v wget >/dev/null 2>&1; then
      code="000"
      wget -q -O /dev/null -T 10 "$url" 2>/dev/null && code="200"
    else
      warn "Skipped the check through Caddy: neither curl nor wget is installed" \
        "Install one so future deploys can test the full path: sudo apt install curl"
      return 0
    fi
    case "$code" in
      2?? | 3??) return 0 ;;
    esac
    log "  attempt $i: $url answered HTTP $code"
    sleep 2
  done
  if [ "$code" = "000" ]; then
    PROXY_PROBLEM="nothing answered at $url"
  else
    PROXY_PROBLEM="$url answered with HTTP $code"
  fi
  return 1
}

rollback() {
  ROLLBACK_ON_FAILURE=0
  if [ -z "$PREVIOUS_IMAGE_ID" ]; then
    APP_STATE="down"
    return 0
  fi
  say_err "" "  Rolling back to the previous version…"
  save_app_logs "the version that failed"
  export IMAGE_UPLOADER_IMAGE="$IMAGE_REPO:rollback"
  if run_logged compose up -d --no-deps app && wait_for_app 60; then
    docker tag "$IMAGE_REPO:rollback" "$IMAGE_REPO:latest" >>"$LOG_FILE" 2>&1
    APP_STATE="rolled-back"
  else
    APP_STATE="down"
  fi
}

# ============================================================================

printf '%sImage uploader redeploy%s\n' "$BOLD" "$RESET"
printf '%sLog: %s%s\n' "$DIM" "$LOG_FILE" "$RESET"
log "Image uploader redeploy, $(date '+%Y-%m-%d %H:%M:%S')" \
  "User: $(id -un) ($(id -u)), host: $(hostname), folder: $REPO_ROOT" \
  "Options: skip-backup=$SKIP_BACKUP no-cache=$NO_CACHE no-pull=$NO_PULL"

# --- 1. Tools and Docker ----------------------------------------------------

step "Check tools and Docker access"

if [ "$LOG_DIR_FALLBACK" -eq 1 ]; then
  warn "Can't write to $REPO_ROOT/deploy/logs, so logs go to $LOG_DIR"
fi

if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOG_DIR/.redeploy.lock"
  flock -n 9 || fail "Another deploy is already running" \
    "Only one deploy can run at a time. Wait for the other one to finish, then try again." \
    "→ Its log is the newest file in $LOG_DIR"
fi

for required in Dockerfile "$COMPOSE_FILE" deploy/Caddyfile; do
  [ -f "$required" ] || fail "$required is missing" \
    "This checkout looks incomplete. Run the script from a full clone of the repository."
done

need git "→ Install it: sudo apt install git"
need docker "→ Install Docker Engine: https://docs.docker.com/engine/install/"

run_logged docker compose version || fail "The Docker Compose plugin is missing" \
  "This script uses \`docker compose\` (v2). The old standalone docker-compose isn't supported." \
  "→ Install it: sudo apt install docker-compose-plugin  (or docker-compose-v2 on Ubuntu's docker.io)"

run_logged docker buildx version || fail "Docker Buildx is missing" \
  "The Dockerfile needs BuildKit, which comes with the Buildx plugin." \
  "→ Install it: sudo apt install docker-buildx-plugin  (or docker-buildx on Ubuntu's docker.io)"

if ! run_logged docker version --format 'Docker server {{.Server.Version}}'; then
  if output_has 'permission denied'; then
    fail "Your user isn't allowed to use Docker" \
      "$(id -un) can't talk to the Docker daemon." \
      "→ Add yourself to the docker group: sudo usermod -aG docker $(id -un)" \
      "→ Then log out and back in (or run: newgrp docker) and run this script again."
  fi
  fail --output "Can't reach the Docker daemon" \
    "Docker is installed but doesn't seem to be running." \
    "→ Start it: sudo systemctl start docker" \
    "→ Start it on every boot: sudo systemctl enable docker"
fi
export DOCKER_BUILDKIT=1
ok "git $(git --version | awk '{print $3}'), Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?'), Compose $(docker compose version --short 2>/dev/null || echo '?')"

if [ "$(id -u)" -eq 0 ]; then
  warn "Running as root" \
    "Git uses root's credentials and SSH keys here, not your user's, and new files will be owned by root." \
    "Prefer running as your normal user (in the docker group) without sudo."
fi

docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
[ -n "$docker_root" ] && [ -d "$docker_root" ] || docker_root="$REPO_ROOT"
free_kb="$(df -Pk "$docker_root" 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
if [ -n "$free_kb" ]; then
  free_gb=$((free_kb / 1024 / 1024))
  if [ "$free_gb" -lt "$MIN_FREE_GB" ]; then
    warn "Only ${free_gb} GB of disk space is free for Docker; the build may run out" \
      "See what Docker is using: docker system df" \
      "Free some up: docker builder prune -f && docker image prune -f"
  else
    ok "${free_gb} GB of disk space free"
  fi
fi

# --- 2. Git -----------------------------------------------------------------

step "Check git credentials and the checkout"

if ! git_error="$(git rev-parse --is-inside-work-tree 2>&1)"; then
  case "$git_error" in
    *"dubious ownership"*)
      fail "Git refuses to use this folder because another user owns it" \
        "Folder owner: $(ls -ld "$REPO_ROOT" | awk '{print $3}'). You are: $(id -un)." \
        "→ Run the script as the folder's owner, or, if you trust the folder:" \
        "    git config --global --add safe.directory $REPO_ROOT"
      ;;
    *)
      fail "$REPO_ROOT isn't a git checkout" \
        "Git said: $git_error" \
        "→ Clone the repository with git so \`git pull\` can update it."
      ;;
  esac
fi

git_dir="$(git rev-parse --git-dir)"
if [ -f "$git_dir/MERGE_HEAD" ] || [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
  conflicted="$(git diff --name-only --diff-filter=U | sed 's/^/  /')"
  [ -n "$conflicted" ] || conflicted="  (none listed)"
  fail "The last git pull didn't finish (a merge or rebase is in progress)" \
    "Files with conflicts:" "$conflicted" \
    "→ Undo the pull: git merge --abort  (or git rebase --abort)" \
    "→ Or fix the files, \`git add\` them, and finish with git commit (or git rebase --continue)."
fi

branch="$(git symbolic-ref --short -q HEAD || true)"
upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
remote="origin"
if [ -n "$upstream" ]; then
  remote="$(git config --get "branch.$branch.remote" || echo "${upstream%%/*}")"
elif [ -z "$branch" ]; then
  warn "This checkout isn't on a branch (detached HEAD), so \`git pull\` won't update it" \
    "Switch back to your branch: git switch main"
else
  warn "Branch '$branch' doesn't track a remote branch, so a plain \`git pull\` won't work" \
    "Set it once: git branch --set-upstream-to=origin/$branch"
fi

if ! remote_url="$(git remote get-url "$remote" 2>/dev/null)"; then
  fail "This checkout has no git remote named '$remote'" \
    "\`git pull\` needs a remote to download updates from." \
    "→ Add it: git remote add $remote <repository URL>"
fi
# Hide any password or token embedded in the URL.
safe_url="$(printf '%s' "$remote_url" | sed -E 's#://[^/@]+@#://***@#')"
if [ "$safe_url" != "$remote_url" ]; then
  warn "The '$remote' URL has a password or token in it, stored in plain text in .git/config" \
    "A credential helper or an SSH deploy key is safer."
fi

ssh_target="git@github.com"
case "$remote_url" in
  http://* | https://*) transport="https" ;;
  ssh://*) transport="ssh" ssh_target="$(printf '%s' "${remote_url#ssh://}" | sed -E 's#[/:].*##')" ;;
  *@*:*) transport="ssh" ssh_target="${remote_url%%:*}" ;;
  *) transport="other" ;;
esac
if [ "$transport" = "ssh" ]; then
  need ssh "This remote uses SSH. → Install the client: sudo apt install openssh-client"
fi

ssh_command="${GIT_SSH_COMMAND:-$(git config --get core.sshCommand || echo ssh)}"
log "Remote: $remote ($safe_url), transport: $transport, credential helper: $(git config --get credential.helper || echo none)"

# Fetch with every password prompt turned off: if git can't get in without
# asking, a later `git pull` would stop and ask too.
fetch_rc=0
run_logged with_timeout 90 env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never \
  GIT_SSH_COMMAND="$ssh_command -o BatchMode=yes -o ConnectTimeout=15" \
  git fetch --prune --quiet "$remote" || fetch_rc=$?
if [ "$fetch_rc" -ne 0 ]; then
  title="Git can't download updates from '$remote' ($safe_url)"
  root_hint=""
  if [ "$(id -u)" -eq 0 ]; then
    root_hint="→ You're running as root, so git used root's credentials. Try again as your normal user, without sudo."
  fi
  if [ "$fetch_rc" -eq 124 ]; then
    fail "$title" "Git got no answer within 90 seconds." \
      "→ Check the VM's network and DNS, e.g.: git ls-remote $remote" ${root_hint:+"$root_hint"}
  elif output_has 'Permission denied \(publickey'; then
    fail --output "$title: the SSH key was rejected" \
      "This remote uses SSH, and the server didn't accept any key this VM offered." \
      "→ See which key is offered and whether it works: ssh -T $ssh_target" \
      "→ No key yet? Create one: ssh-keygen -t ed25519 -C image-uploader-vm" \
      "→ Add the public key (~/.ssh/id_ed25519.pub) to the repository's Deploy keys (read-only is enough)." \
      ${root_hint:+"$root_hint"}
  elif output_has 'Host key verification failed'; then
    fail --output "$title: SSH doesn't trust the server yet" \
      "This VM has never connected to the git server over SSH, and the script won't accept a new host key for you." \
      "→ Connect once, check the fingerprint, and answer 'yes': ssh -T $ssh_target" \
      ${root_hint:+"$root_hint"}
  elif output_has 'could not read (username|password)|terminal prompts disabled|authentication failed|invalid username or password|error: 40[13]'; then
    fail --output "$title: no saved git credentials" \
      "This remote uses HTTPS and git has no saved login for it, or the saved token expired." \
      "A plain \`git pull\` would stop and ask for a username and password." \
      "Credential helper: $(git config --get credential.helper || echo 'none configured')" \
      "→ With the GitHub CLI: gh auth login, then gh auth setup-git" \
      "→ Or save a personal access token: git config --global credential.helper store," \
      "  then run \`git pull\` once and paste the token as the password." \
      "→ Or switch to SSH with a deploy key: git remote set-url $remote git@github.com:<owner>/<repo>.git" \
      ${root_hint:+"$root_hint"}
  elif output_has 'repository not found|does not appear to be a git repository|not found'; then
    fail --output "$title: repository not found" \
      "The server says the repository doesn't exist. For a private repository, that's also what" \
      "it says when the credentials in use can't see it." \
      "→ Check the URL: git remote -v" \
      "→ Check that this VM's key or token has access to the repository." \
      ${root_hint:+"$root_hint"}
  elif output_has 'could not resolve host|name or service not known|temporary failure in name resolution|network is unreachable|connection (timed out|refused)|failed to connect'; then
    fail --output "$title: can't reach the server" \
      "→ Check the VM's network connection and DNS settings."
  else
    fail --output "$title" ${root_hint:+"$root_hint"}
  fi
fi
ok "Git can fetch from '$remote' ($safe_url) without asking for a password"

head_sha="$(git rev-parse HEAD)"
short_sha="$(git rev-parse --short=12 HEAD)"
subject="$(git log -1 --format=%s)"
if [ -n "$upstream" ]; then
  behind="$(git rev-list --count "HEAD..$upstream")"
  ahead="$(git rev-list --count "$upstream..HEAD")"
  if [ "$behind" -gt 0 ]; then
    warn "This checkout is $behind commit(s) behind $upstream" \
      "Did you forget to \`git pull\`? Deploying what's checked out now ($short_sha) anyway."
  fi
  if [ "$ahead" -gt 0 ]; then
    warn "This checkout has $ahead local commit(s) that aren't on $upstream"
  fi
fi

changed="$(git status --porcelain --untracked-files=no)"
image_tag="$short_sha"
if [ -n "$changed" ]; then
  image_tag="$short_sha-dirty"
  warn "Uncommitted changes to tracked files will be built into this deploy:" \
    "$(printf '%s\n' "$changed" | awk 'NR <= 5 { print substr($0, 4) }')"
fi
NEW_IMAGE="$IMAGE_REPO:$image_tag"
branch_note=""
[ -z "$branch" ] || branch_note=" (branch $branch)"
ok "Deploying $short_sha \"$subject\"$branch_note"

# --- 3. Configuration -------------------------------------------------------

step "Check the deployment settings (.env)"

if [ ! -f "$ENV_FILE" ]; then
  fail "There's no .env file in $REPO_ROOT" \
    "The app's settings and AWS keys live in that file, and it isn't in git." \
    "→ Create it with at least these lines (see \"Configure the VM\" in docs/docker-vm-deployment.md):" \
    "    IMAGE_UPLOADER_IMAGE=image-uploader:latest" \
    "    AWS_ACCESS_KEY_ID=..." \
    "    AWS_SECRET_ACCESS_KEY=..." \
    "    AWS_REGION=us-east-1" \
    "    S3_BUCKET=..." \
    "    PUBLIC_BASE_URL=https://..." \
    "→ Then lock it down: chmod 600 .env"
fi

if grep -q $'\r' "$ENV_FILE"; then
  warn ".env has Windows line endings" "Convert it: sed -i 's/\\r\$//' .env"
fi

missing=""
placeholders=""
for key in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY S3_BUCKET PUBLIC_BASE_URL; do
  value="$(env_value "$key")"
  if [ -z "$value" ]; then
    missing="$missing $key"
    continue
  fi
  case "$value" in
    replace-me | your-images-bucket | https://cdn.example.com) placeholders="$placeholders $key" ;;
  esac
done
if [ -n "$missing" ] || [ -n "$placeholders" ]; then
  fail "Some required settings in .env are missing or still placeholders" \
    ${missing:+"Missing or empty:${missing}"} \
    ${placeholders:+"Still the example value:${placeholders}"} \
    "→ Edit $REPO_ROOT/.env and fill these in, then run this script again."
fi

public_base_url="$(env_value PUBLIC_BASE_URL)"
case "$public_base_url" in
  http://* | https://*) ;;
  *)
    fail "PUBLIC_BASE_URL in .env isn't a full URL" \
      "It is \"$public_base_url\", but the app only accepts a full URL such as https://cdn.example.com," \
      "and every page fails without one." \
      "→ Fix the PUBLIC_BASE_URL line in .env."
    ;;
esac

s3_visibility="$(env_value S3_VISIBILITY)"
case "$s3_visibility" in
  "" | policy | public-read-acl) ;;
  *)
    fail "S3_VISIBILITY in .env must be \"policy\" or \"public-read-acl\"" \
      "It is \"$s3_visibility\"." "→ Fix the S3_VISIBILITY line in .env."
    ;;
esac

env_perms="$(ls -l "$ENV_FILE" | cut -c1-10)"
case "$env_perms" in
  ????r????? | ???????r??)
    warn ".env holds AWS keys but other users on this VM can read it" "Lock it down: chmod 600 .env"
    ;;
esac

env_image="$(env_value IMAGE_UPLOADER_IMAGE)"
if [ "$env_image" != "$IMAGE_REPO:latest" ]; then
  warn "IMAGE_UPLOADER_IMAGE in .env is \"${env_image:-unset}\"" \
    "This script deploys the image it builds and ignores that value, but manual" \
    "\`docker compose ... up\` commands would switch back to it. To keep them in sync," \
    "set IMAGE_UPLOADER_IMAGE=$IMAGE_REPO:latest in .env."
fi

# Compose uses the shell's value over .env, so every compose call in this
# script uses the image built below.
export IMAGE_UPLOADER_IMAGE="$NEW_IMAGE"

run_logged compose config --quiet || fail --output "Docker Compose rejected the configuration" \
  "Either deploy/docker-compose.yml or a value in .env is invalid; the output below says which." \
  "→ Check it by hand: $COMPOSE_HINT config --quiet"

# Read the project name without printing the resolved config (it holds secrets).
project="$(compose config 2>/dev/null | awk '/^name:/ && !seen { print $2; seen = 1 }')"
ok "Settings look complete (Compose project \"$project\")"

previous_cid="$(compose ps -a -q app 2>/dev/null || true)"
if [ -n "$previous_cid" ]; then
  PREVIOUS_IMAGE_ID="$(docker inspect -f '{{.Image}}' "$previous_cid")"
  PREVIOUS_IMAGE_NAME="$(docker inspect -f '{{.Config.Image}}' "$previous_cid")"
  previous_revision="$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$previous_cid" 2>/dev/null || true)"
  case "$previous_revision" in
    "" | "<no value>") ;;
    *) PREVIOUS_IMAGE_NAME="$PREVIOUS_IMAGE_NAME, commit ${previous_revision:0:12}" ;;
  esac
  DATA_VOLUME="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{.Name}}{{end}}{{end}}' "$previous_cid")"
  previous_status="$(docker inspect -f '{{.State.Status}}' "$previous_cid")"
  if [ "$previous_status" = "running" ]; then
    PREVIOUS_RUNNING=1
    ok "Current version: $PREVIOUS_IMAGE_NAME (running)"
  else
    warn "The app container exists but isn't running (status: $previous_status)" \
      "This deploy will replace it. Its last output is saved in the log."
    save_app_logs "before this deploy"
  fi
else
  DATA_VOLUME="${project}_image-uploader-data"
  # A different project name (folder, -p flag or COMPOSE_PROJECT_NAME) would
  # start the app with a new, empty database next to the real one.
  other_volumes="$(docker volume ls -q --filter name=image-uploader-data | grep -vxF "$DATA_VOLUME" || true)"
  if [ -n "$other_volumes" ]; then
    fail "Found image uploader data that belongs to a different Compose project" \
      "This script manages Compose project \"$project\", which has no app container yet," \
      "but these Docker volumes already hold image uploader data:" \
      "$(indent "  " "$other_volumes")" \
      "Deploying now would start the app with an empty database instead of that data." \
      "→ If one of them is your real data, add COMPOSE_PROJECT_NAME=<the part before _image-uploader-data> to .env." \
      "→ If you don't need them, delete them: docker volume rm <name>"
  fi
  APP_STATE="none"
  note "No existing deployment found; this is a first-time deploy."
fi

# --- 4. Build ---------------------------------------------------------------

step "Build the new version (the current version keeps running)"
note "Building $NEW_IMAGE. This can take several minutes, especially the first time."
note "To watch it, run in another terminal: tail -f $LOG_FILE"

build_args=(build --progress=plain
  --label "$IMAGE_LABEL"
  --label "org.opencontainers.image.revision=$head_sha"
  --tag "$NEW_IMAGE")
[ "$NO_PULL" -eq 1 ] || build_args+=(--pull)
[ "$NO_CACHE" -eq 0 ] || build_args+=(--no-cache)
build_args+=(.)

if ! run_logged docker "${build_args[@]}"; then
  # Tell failures apart by which Dockerfile step failed.
  if output_has 'no space left on device'; then
    fail --output "The build ran out of disk space" \
      "→ See what Docker is using: docker system df" \
      "→ Free space: docker builder prune -f && docker image prune -f, then run this script again."
  elif output_has 'npm run build" did not complete'; then
    build_errors="$(output_matches 'error TS[0-9]+|type error|failed to (compile|type check)|module not found|syntaxerror|^(#[0-9]+ )?[0-9.]+ +error:' 10)"
    [ -n "$build_errors" ] || build_errors="  (the log has the full compiler output)"
    fail "The app doesn't build at commit $short_sha" \
      "The code at this commit has an error, so it can't be deployed:" \
      "$build_errors" \
      "→ Check that \`npm run build\` passes on your dev machine, push a fix, then pull and run this again."
  elif output_has 'failed to resolve source metadata|failed to do request|tls handshake timeout|i/o timeout|temporary failure in name resolution|network is unreachable|eai_again|etimedout|econnreset|enotfound'; then
    fail --output "The build couldn't download what it needs" \
      "It couldn't reach Docker Hub (for the Node base image) or the npm registry (for packages)." \
      "→ Check the VM's internet connection and DNS, then run this script again." \
      "→ If only Docker Hub is unreachable and you've built here before: ./deploy/redeploy.sh --no-pull"
  elif output_has 'npm ci" did not complete'; then
    fail --output "Installing the app's npm packages failed" \
      "→ If package.json changed without package-lock.json, run \`npm install\` on your dev machine," \
      "  commit the updated package-lock.json, then \`git pull\` and run this script again."
  else
    fail --output "Building the Docker image failed" \
      "→ The log has the full build output; search it for the first line starting with ERROR." \
      "→ To rule out a stale build cache: ./deploy/redeploy.sh --no-cache"
  fi
fi
ok "Built $NEW_IMAGE"

if [ "$NO_PULL" -eq 0 ]; then
  run_logged compose pull --quiet caddy ||
    warn "Couldn't check for a newer Caddy image; keeping the current one" "The log has the details."
fi

# --- 5. Stop and back up ----------------------------------------------------

step "Stop the app and back up the database"

if [ "$APP_STATE" = "none" ]; then
  note "First deploy: nothing to stop or back up."
else
  docker tag "$PREVIOUS_IMAGE_ID" "$IMAGE_REPO:rollback"
  ROLLBACK_ON_FAILURE=1
  APP_STATE="stopped"
  run_logged compose stop app || fail --output "Couldn't stop the running app"
  ok "Stopped the app (the site is down until step 7 finishes)"

  if [ "$SKIP_BACKUP" -eq 1 ]; then
    warn "Skipped the database backup (--skip-backup)"
  elif [ -z "$DATA_VOLUME" ]; then
    warn "Skipped the database backup: the app has no Docker volume mounted at /app/data"
  else
    mkdir -p "$BACKUP_DIR" 2>>"$LOG_FILE" || fail "Couldn't create the backup folder $BACKUP_DIR" \
      "→ Pick another folder: BACKUP_DIR=/some/folder ./deploy/redeploy.sh"
    BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"
    backup_name="image-uploader-data-$RUN_ID.tgz"
    # The app is stopped, so the SQLite files (including the WAL) are consistent.
    run_logged docker run --rm --user 0:0 --entrypoint sh \
      -v "$DATA_VOLUME:/data:ro" -v "$BACKUP_DIR:/backup" "$NEW_IMAGE" \
      -c "tar czf /backup/$backup_name -C /data . && chown $(id -u):$(id -g) /backup/$backup_name" ||
      fail --output "Couldn't back up the database" \
        "→ Check that $BACKUP_DIR has free space and is writable." \
        "→ To deploy without a backup (not recommended): ./deploy/redeploy.sh --skip-backup"
    [ -s "$BACKUP_DIR/$backup_name" ] || fail "The database backup came out empty" \
      "Expected a file at $BACKUP_DIR/$backup_name."
    BACKUP_FILE="$BACKUP_DIR/$backup_name"
    ok "Backed up the database to $BACKUP_FILE ($(du -h "$BACKUP_FILE" | cut -f1))"

    { ls -1t "$BACKUP_DIR"/image-uploader-data-*.tgz 2>/dev/null || true; } |
      tail -n +"$((BACKUPS_TO_KEEP + 1))" |
      while IFS= read -r old_backup; do
        rm -f "$old_backup" && log "Removed old backup $old_backup"
      done
  fi
fi

# --- 6. Start ---------------------------------------------------------------

step "Start the new version"

# From here on, a failure puts the previous version back (or, on a first
# deploy, reports that nothing is working).
ROLLBACK_ON_FAILURE=1
if ! run_logged compose up -d --remove-orphans; then
  if output_has 'address already in use|port is already allocated'; then
    fail --output "Couldn't start: another program is already using port 80" \
      "→ See what's using it: sudo ss -ltnp 'sport = :80'" \
      "→ Stop that program, then run this script again."
  fi
  fail --output "Couldn't start the new version" \
    "→ Check the container status: $COMPOSE_HINT ps -a"
fi
APP_STATE="new"

# Caddy reads deploy/Caddyfile through a bind mount. `git pull` replaces the
# file rather than editing it in place, so a running Caddy keeps seeing the old
# one; recreate the container when the contents differ.
if live_caddyfile="$(compose exec -T caddy cat /etc/caddy/Caddyfile 2>/dev/null </dev/null)" &&
  [ "$live_caddyfile" != "$(cat deploy/Caddyfile)" ]; then
  note "deploy/Caddyfile changed; restarting Caddy to load it…"
  run_logged compose up -d --no-deps --force-recreate caddy ||
    fail --output "Couldn't restart Caddy with the new Caddyfile" \
      "→ Check Caddy's output: $COMPOSE_HINT logs --tail=50 caddy"
fi
ok "Started $NEW_IMAGE"

# --- 7. Database and health -------------------------------------------------

step "Apply database changes and check the app"
note "The app creates any missing SQLite tables on first use; opening /assets triggers"
note "that and reads the catalog, so this also checks the database."

if ! wait_for_app "$HEALTH_TIMEOUT"; then
  save_app_logs "new version"
  app_tail="$(compose logs --no-color --tail=12 app 2>&1 | sed 's/^/  │ /' || true)"
  fail "The new version isn't working: $HEALTH_PROBLEM" \
    "Last lines from the app:" "$app_tail" \
    "→ Common causes: a bad value in .env, or a code or database change that fails at startup." \
    "→ The failed version's full output is saved in the log below." \
    "→ After fixing it (in .env, or with a new commit you pull), run this script again."
fi
ROLLBACK_ON_FAILURE=0
ok "The app answers on / and /assets, and the database is ready"

if ! check_proxy; then
  fail "The app is running, but Caddy isn't serving it: $PROXY_PROBLEM" \
    "→ Check Caddy's output: $COMPOSE_HINT logs --tail=50 caddy" \
    "→ Check the Caddyfile: $COMPOSE_HINT exec caddy caddy validate --config /etc/caddy/Caddyfile" \
    "→ Check that nothing else uses port ${PROXY_PORT:-80}: sudo ss -ltnp 'sport = :${PROXY_PORT:-80}'"
fi
[ -z "$PROXY_PORT" ] || ok "Caddy serves the app on port $PROXY_PORT"

# --- 8. Clean up ------------------------------------------------------------

step "Clean up"

docker tag "$NEW_IMAGE" "$IMAGE_REPO:latest"

# Keep the new image plus the newest (IMAGES_TO_KEEP - 1) older ones.
removed_images=0
older_images=0
while IFS= read -r tag; do
  case "$tag" in
    latest | rollback | "<none>" | "$image_tag") continue ;;
  esac
  older_images=$((older_images + 1))
  if [ "$older_images" -ge "$IMAGES_TO_KEEP" ]; then
    if docker rmi "$IMAGE_REPO:$tag" >>"$LOG_FILE" 2>&1; then
      removed_images=$((removed_images + 1))
    fi
  fi
done < <(docker images "$IMAGE_REPO" --format '{{.Tag}}' 2>/dev/null || true)
run_logged docker image prune -f --filter "label=$IMAGE_LABEL" ||
  warn "Couldn't remove leftover build images; the log has the details"
run_logged docker builder prune -f --filter until=720h ||
  warn "Couldn't trim Docker's build cache; the log has the details"
ok "Removed $removed_images old app image(s) and trimmed build leftovers"

{ ls -1t "$LOG_DIR"/redeploy-*.log 2>/dev/null || true; } |
  tail -n +"$((LOGS_TO_KEEP + 1))" |
  while IFS= read -r old_log; do rm -f "$old_log"; done

# --- Summary ----------------------------------------------------------------

trap - ERR INT TERM
elapsed="$((SECONDS / 60))m $((SECONDS % 60))s"
lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
site_url="http://${lan_ip:-localhost}"
[ "${PROXY_PORT:-80}" = "80" ] || site_url="$site_url:$PROXY_PORT"

printf '\n%s%s✓ Deployed %s%s "%s"\n\n' "$GREEN" "$BOLD" "$short_sha" "$RESET" "$subject"
printf '  Open:     %s\n' "$site_url"
printf '  Image:    %s\n' "$NEW_IMAGE"
[ -z "$BACKUP_FILE" ] || printf '  Backup:   %s\n' "$BACKUP_FILE"
printf '  Log:      %s\n' "$LOG_FILE"
printf '  Took:     %s\n' "$elapsed"
if [ -n "$WARNINGS" ]; then
  printf '\n  %sWarnings to look at:%s\n%s' "$YELLOW" "$RESET" "$WARNINGS"
fi
printf '\n  Handy commands (run from %s):\n' "$REPO_ROOT"
printf '    App output:  %s logs -f app\n' "$COMPOSE_HINT"
if [ -n "$PREVIOUS_IMAGE_ID" ]; then
  printf '    Roll back:   IMAGE_UPLOADER_IMAGE=%s:rollback %s up -d app\n' "$IMAGE_REPO" "$COMPOSE_HINT"
fi
log "" "Deployed $NEW_IMAGE in $elapsed."
