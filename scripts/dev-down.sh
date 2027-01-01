#!/usr/bin/env bash
# scripts/dev-down.sh: closes what this checkout started, and removes what finished work left.
#
#   scripts/dev-down.sh                      stop this checkout's api server, tunnels, flutter
#                                            run, simulators and containers. Its database and photos stay.
#   scripts/dev-down.sh --wipe               the same, then delete this worktree's database,
#                                            photos, network and image. For merged or dropped work.
#   scripts/dev-down.sh --gone               list what deleted worktrees left in Docker
#   scripts/dev-down.sh --delete <name>...   remove those, by the names --gone lists
#
# A project in Docker is named after its folder alone, so another app in a folder of the same
# name shares the name. Each command checks which folder the containers came from first, and
# notes their volumes in .git/dev-projects, to know them once the containers are gone.
#
# --wipe and --delete are permanent. A dev database can hold the test phones' accounts, and
# losing it means signing up and pairing them again. --wipe refuses the main checkout.

set -euo pipefail
unset GIT_DIR GIT_WORK_TREE

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=scripts/dev-lib.sh
source "$ROOT/scripts/dev-lib.sh"
LABEL=com.docker.compose.project
NL=$'\n'

# Bash drops `set -e` inside $(...), so the functions below return on each failure: a step that
# failed must never make a live worktree look deleted.

# The compose project dev-env.sh gives the checkout at $1. Exits with 3 for a folder whose name
# compose refuses, like v1.2: that checkout can't have anything in Docker. That goes by the folder
# itself, so a command failing in dev-env.sh can't pass for it.
project_of() (
  if [[ ! "${1##*/}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then exit 3; fi
  cd "$1" && source "$ROOT/scripts/dev-env.sh" || exit 1
  [[ "$COMPOSE_PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] && echo "$COMPOSE_PROJECT_NAME"
)
own_project() {
  project_of "$ROOT" && return
  echo "Couldn't get a Docker project name from the folder ${ROOT##*/}, so Docker was left alone." >&2
  return 1
}

# Whether the lines in $1 include the line $2.
has_line() { [[ "$NL$1$NL" == *"$NL$2$NL"* ]]; }

git_folder() { (cd "$ROOT" && cd "$(git rev-parse "$1")" && pwd -P); }

# The names of project $1's database and photo volumes.
volumes_of() {
  local all
  all="$(docker volume ls --filter "label=$LABEL=$1" --format '{{.Name}}')" || return 1
  grep -xE "$1_(pgdata|miniodata)" <<<"$all" || true
}
# The same, each with the time it was made, so a later volume of the same name isn't taken for it.
dated_volumes_of() {
  local names
  names="$(volumes_of "$1")" || return 1
  # shellcheck disable=SC2086 # Docker's names have no spaces.
  if [[ -n "$names" ]]; then docker volume inspect --format '{{.Name}} {{.CreatedAt}}' $names; fi
}

# The volumes this repo's projects had, noted while their containers still proved whose they were.
# noted: whether that is so for all of project $1's volumes.
noted() {
  local volumes line
  volumes="$(dated_volumes_of "$1")" || return 1
  if [[ -z "$volumes" || ! -f "$NOTED" ]]; then return 1; fi
  while IFS= read -r line; do
    if ! grep -qxF "$line" "$NOTED"; then return 1; fi
  done <<<"$volumes"
}
note() {
  local volumes
  volumes="$(dated_volumes_of "$1")" || return 1
  forget "$1"
  if [[ -n "$volumes" ]]; then echo "$volumes" >> "$NOTED"; fi
}
forget() {
  if [[ ! -f "$NOTED" ]]; then return 0; fi
  grep -vE "^$1_(pgdata|miniodata) " "$NOTED" > "$NOTED.new" || true
  mv "$NOTED.new" "$NOTED"
}

# Fails if project $1 has a container that wasn't made from this checkout.
check_ours() {
  local dirs dir
  dirs="$(docker ps -a --filter "label=$LABEL=$1" --format "{{.Label \"$LABEL.working_dir\"}}")" || return 1
  if [[ -z "$dirs" ]]; then return 0; fi
  while IFS= read -r dir; do
    if [[ "$dir" == "$ROOT" || (-d "$dir" && "$(cd "$dir" && pwd -P)" == "$ROOT") ]]; then continue; fi
    echo "Docker also has containers named $1 from ${dir:-an unknown folder}. Left them all alone." >&2
    return 1
  done <<<"$dirs"
}

# The project of every checkout whose folder exists, one per line.
live_projects() {
  local worktrees line path mine status all="" IFS=$'\n'
  worktrees="$(git -C "$ROOT" worktree list --porcelain)" || return 1
  set -f
  for line in $worktrees; do
    path="${line#worktree }"
    if [[ "$path" == "$line" || ! -d "$path" ]]; then continue; fi
    status=0
    line="$(project_of "$path")" || status=$?
    if [[ $status -eq 3 ]]; then continue; fi
    if [[ $status -ne 0 ]]; then echo "Couldn't read the worktree at $path." >&2; return 1; fi
    all+="$line$NL"
  done
  mine="$(own_project)" || return 1
  if ! has_line "$all" "$mine"; then echo "Couldn't read the worktrees." >&2; return 1; fi
  printf '%s' "$all"
}

# What deleted worktrees left, one "<kind> <project>" per line:
#   ours    every container came from a folder of this repo that is gone, or there are none left
#           and dev-down.sh noted the volumes when it removed them
#   unsure  it may be another app's: only volumes are left, or another folder uses the name too
leftovers() {
  local main live containers volumes line project dir mixed="" seen="" IFS=$'\n'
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
    if [[ -d "$dir" || "$dir" != "$main/"* ]]; then mixed+="$project$NL"; fi
  done
  for line in $containers; do
    project="${line%% *}" dir="${line#* }"
    if has_line "$live$NL$seen" "$project" || [[ -d "$dir" || "$dir" != "$main/"* ]]; then continue; fi
    seen+="$project$NL"
    if has_line "$mixed" "$project"; then echo "unsure $project"; else echo "ours $project"; fi
  done
  for line in $volumes; do
    project="${line%% *}"
    case "${line#* }" in "${project}_pgdata" | "${project}_miniodata") ;; *) continue ;; esac
    if has_line "$live$NL$seen" "$project" || has_container "$containers" "$project"; then continue; fi
    seen+="$project$NL"
    if noted "$project"; then echo "ours $project"; else echo "unsure $project"; fi
  done
}
has_container() { [[ "$NL$1" == *"$NL$2 "* ]]; }

# Removes project $1's containers, networks, two volumes and api image. Any further arguments go to
# `docker rm`: without -f, Docker refuses a container that is running.
remove() {
  local project="$1" containers networks volumes images
  shift
  note "$project" # so a run that fails halfway can be finished
  containers="$(docker ps -aq --filter "label=$LABEL=$project")"
  networks="$(docker network ls --filter "label=$LABEL=$project" --format '{{.Name}}')"
  volumes="$(volumes_of "$project")"
  images="$(docker image ls -q "$project-api")"
  if [[ -z "$containers$networks$volumes$images" ]]; then
    echo "Nothing in Docker to remove for $project."
    forget "$project"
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
  forget "$project"
  echo "Removed $project."
}

need_docker() {
  if docker_answers; then return; fi
  echo "Docker isn't answering, so nothing in it was ${1}. Start or restart Docker Desktop, then run this again." >&2
  exit 1
}

# Fails unless this is a worktree, and the data under its name is its own.
check_wipe() {
  local project live line containers volumes sharing=0
  if [[ "$(git_folder --git-dir)" == "$(git_folder --git-common-dir)" ]]; then
    echo "$ROOT is the main checkout, so its database is kept. Nothing was stopped or removed." >&2
    exit 1
  fi
  project="$(own_project)"
  live="$(live_projects)"
  for line in $live; do
    if [[ "$line" == "$project" ]]; then sharing=$((sharing + 1)); fi
  done
  if [[ $sharing -ne 1 ]]; then
    echo "Another worktree uses $project too. Nothing was stopped or removed." >&2
    exit 1
  fi
  need_docker removed
  check_ours "$project"
  containers="$(docker ps -aq --filter "label=$LABEL=$project")"
  volumes="$(docker volume ls --filter "label=$LABEL=$project" --format '{{.Name}}')"
  if [[ -z "$containers" && -n "$volumes" ]] && ! noted "$project"; then
    echo "Can't tell whether the data named $project is this worktree's. Nothing was removed." >&2
    echo "If it is, start it once with scripts/dev-up.sh, then run this again." >&2
    exit 1
  fi
}

stop() {
  local project containers failed=""
  # One that won't stop mustn't keep the rest running.
  stop_own_processes "$ROOT" api tunnels flutter || failed=yes
  stop_own_simulators "$ROOT" || failed=yes
  if [[ -z "$failed" ]]; then
    echo "Stopped this checkout's api server, tunnels, flutter run and simulators."
  fi
  need_docker stopped
  project="$(own_project)"
  check_ours "$project"
  containers="$(docker ps -aq --filter "label=$LABEL=$project")"
  if [[ -n "$containers" ]]; then
    note "$project"
    (cd "$ROOT" && COMPOSE_PROJECT_NAME="$project" docker compose -f docker-compose.yml \
      -f docker-compose.minio.yml down --remove-orphans)
  fi
  echo "No containers are left for $project."
  if [[ -n "$failed" ]]; then
    echo "Not everything stopped, see above. Run this again once it has." >&2
    exit 1
  fi
}

usage() {
  echo "Usage: scripts/dev-down.sh [--wipe | --gone | --delete <name>...]" >&2
  exit 2
}

NOTED="$(git_folder --git-common-dir)/dev-projects"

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
  if [[ -n "$ours" ]]; then
    echo "A worktree that was renamed shows up here under its old name, so check before deleting."
  else
    echo "Nothing left behind."
  fi
  if [[ -n "$unsure" ]]; then
    echo "These may be another app's, so this script won't delete them:"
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
