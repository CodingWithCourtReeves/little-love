#!/usr/bin/env bash
# scripts/dev-down.sh: closes what this checkout started, and removes what finished work left.
#
#   scripts/dev-down.sh                      stop this checkout's api server, tunnels, simulators
#                                            and containers. Its database and photos stay.
#   scripts/dev-down.sh --wipe               the same, then delete this worktree's database,
#                                            photos, network and image. For merged or dropped work.
#   scripts/dev-down.sh --gone               list what deleted worktrees left in Docker
#   scripts/dev-down.sh --delete <name>...   remove those, by the names --gone lists
#
# --wipe and --delete are permanent. A dev database can hold the test phones' accounts, and
# losing it means signing up and pairing them again. --wipe refuses the main checkout.

set -euo pipefail
unset GIT_DIR GIT_WORK_TREE

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/dev-lib.sh
source "$ROOT/scripts/dev-lib.sh"
LABEL=com.docker.compose.project
NL=$'\n'

# Bash drops `set -e` inside $(...), so the functions below return on each failure: a step that
# failed must never make a live worktree look deleted.

# The compose project dev-env.sh gives the checkout at $1.
project_of() (
  cd "$1" && source "$ROOT/scripts/dev-env.sh" &&
    [[ "$COMPOSE_PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] && echo "$COMPOSE_PROJECT_NAME"
)

# Whether the lines in $1 include the line $2.
has_line() { [[ "$NL$1$NL" == *"$NL$2$NL"* ]]; }

git_folder() { (cd "$ROOT" && cd "$(git rev-parse "$1")" && pwd -P); }

# The project of every checkout whose folder exists, one per line.
live_projects() {
  local worktrees line path mine all="" IFS=$'\n'
  worktrees="$(git -C "$ROOT" worktree list --porcelain)" || return 1
  set -f
  for line in $worktrees; do
    path="${line#worktree }"
    if [[ "$path" == "$line" || ! -d "$path" ]]; then continue; fi
    line="$(project_of "$path")" || { echo "Couldn't read the worktree at $path." >&2; return 1; }
    all+="$line$NL"
  done
  mine="$(project_of "$ROOT")" || return 1
  if ! has_line "$all" "$mine"; then echo "Couldn't read the worktrees." >&2; return 1; fi
  printf '%s' "$all"
}

# What deleted worktrees left, one "<kind> <project>" per line. Projects have no common prefix
# here, so only a container made from this repo's folder proves that one is little-love's:
#   ours    has such a container, and that folder is gone
#   unsure  only volumes are left, named the way this repo and other apps on this Mac name them
leftovers() {
  local main live containers volumes line project dir seen="" IFS=$'\n'
  main="$(git_folder --git-common-dir)" || return 1
  main="${main%/.git}"
  live="$(live_projects)" || return 1
  containers="$(docker ps -a --filter "label=$LABEL" \
    --format "{{.Label \"$LABEL\"}} {{.Label \"$LABEL.working_dir\"}}")" || return 1
  volumes="$(docker volume ls --filter "label=$LABEL" \
    --format "{{.Label \"$LABEL\"}} {{.Name}}")" || return 1
  set -f
  for line in $containers; do
    project="${line%% *}" dir="${line#* }"
    if has_line "$live$NL$seen" "$project" || [[ -d "$dir" ]]; then continue; fi
    if [[ "$dir" != "$main/"* ]]; then continue; fi
    seen+="$project$NL"
    echo "ours $project"
  done
  for line in $volumes; do
    project="${line%% *}"
    case "${line#* }" in "${project}_pgdata" | "${project}_miniodata") ;; *) continue ;; esac
    if has_line "$live$NL$seen" "$project" || has_container "$containers" "$project"; then continue; fi
    seen+="$project$NL"
    echo "unsure $project"
  done
}
has_container() { [[ "$NL$1" == *"$NL$2 "* ]]; }

# Removes project $1's containers, networks, volumes and api image. Any further arguments go to
# `docker rm`: without -f, Docker refuses a container that is running.
remove() {
  local project="$1" containers networks volumes images
  shift
  containers="$(docker ps -aq --filter "label=$LABEL=$project")"
  networks="$(docker network ls --filter "label=$LABEL=$project" --format '{{.Name}}')"
  volumes="$(docker volume ls --filter "label=$LABEL=$project" --format '{{.Name}}')"
  images="$(docker image ls -q "$project-api")"
  if [[ -z "$containers$networks$volumes$images" ]]; then
    echo "Nothing in Docker to remove for $project."
    return
  fi
  # Docker's ids and names have no spaces, so each splits into one argument.
  # shellcheck disable=SC2086
  {
    if [[ -n "$containers" ]]; then docker rm -v "$@" $containers >/dev/null; fi
    if [[ -n "$networks" ]]; then docker network rm $networks >/dev/null; fi
    if [[ -n "$volumes" ]]; then docker volume rm $volumes >/dev/null; fi
    if [[ -n "$images" ]]; then docker image rm "$project-api" >/dev/null; fi
  }
  echo "Removed $project."
}

need_docker() {
  if docker_answers; then return; fi
  echo "Docker isn't answering, so nothing in it was ${1}. Start or restart Docker Desktop, then run this again." >&2
  exit 1
}

# Fails unless this is a worktree whose database no other worktree shares.
check_wipe() {
  local project live line sharing=0
  if [[ "$(git_folder --git-dir)" == "$(git_folder --git-common-dir)" ]]; then
    echo "$ROOT is the main checkout, so its database is kept. Nothing was stopped or removed." >&2
    exit 1
  fi
  project="$(project_of "$ROOT")"
  live="$(live_projects)"
  for line in $live; do
    if [[ "$line" == "$project" ]]; then sharing=$((sharing + 1)); fi
  done
  if [[ $sharing -ne 1 ]]; then
    echo "Another worktree uses $project too. Nothing was stopped or removed." >&2
    exit 1
  fi
}

stop() {
  local project containers
  stop_own_processes "$ROOT"
  stop_own_simulators "$ROOT"
  echo "Stopped this checkout's api server, tunnels and simulators."
  need_docker stopped
  project="$(project_of "$ROOT")"
  containers="$(docker ps -aq --filter "label=$LABEL=$project")"
  if [[ -n "$containers" ]]; then
    (cd "$ROOT" && COMPOSE_PROJECT_NAME="$project" docker compose -f docker-compose.yml \
      -f docker-compose.minio.yml down --remove-orphans)
  fi
  echo "No containers are left for $project."
}

usage() {
  echo "Usage: scripts/dev-down.sh [--wipe | --gone | --delete <name>...]" >&2
  exit 2
}

if [[ $# -eq 0 ]]; then
  stop
  echo "Its database and photos are kept. Once the work is merged or dropped: scripts/dev-down.sh --wipe"
elif [[ "$1" == --wipe && $# -eq 1 ]]; then
  check_wipe
  stop
  remove "$(project_of "$ROOT")" -f
elif [[ "$1" == --gone && $# -eq 1 ]]; then
  need_docker listed
  found="$(leftovers)"
  ours="$(sed -n 's/^ours //p' <<<"$found")"
  unsure="$(sed -n 's/^unsure //p' <<<"$found")"
  for name in $ours; do
    if [[ -n "$(docker ps -q --filter "label=$LABEL=$name")" ]]; then
      echo "$name (still running)"
    else
      echo "$name"
    fi
  done
  if [[ -z "$ours" ]]; then echo "Nothing left behind."; fi
  if [[ -n "$unsure" ]]; then
    echo "Only stored data is left of these, so they may be another app's. This script won't delete them:"
    echo "  ${unsure//$NL/$NL  }"
  fi
elif [[ "$1" == --delete && $# -gt 1 ]]; then
  shift
  need_docker removed
  found="$(leftovers)"
  for name in "$@"; do
    if [[ -z "$name" ]] || ! has_line "$found" "ours $name"; then
      echo "--gone doesn't list '$name'. Nothing was removed." >&2
      exit 1
    fi
    if [[ -n "$(docker ps -q --filter "label=$LABEL=$name")" ]]; then
      echo "'$name' is still running. Nothing was removed." >&2
      exit 1
    fi
  done
  for name in "$@"; do remove "$name"; done
else
  usage
fi
