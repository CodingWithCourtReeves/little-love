# shellcheck shell=bash
# scripts/dev-lib.sh
# Shared by sim-couple.sh, dev-phones.sh and dev-down.sh. Source it; it only defines functions.

# Runs a command, but gives up after $1 seconds. macOS has no `timeout`.
with_limit() {
  local seconds="$1"
  shift
  perl -e 'alarm shift; exec @ARGV or exit 127' "$seconds" "$@"
}

# Whether Docker answers. When Docker Desktop is stuck, every docker command hangs instead of
# failing, so ask this before the first one.
docker_answers() { with_limit 10 docker ps -q >/dev/null 2>&1; }

# The dev programs started from checkout $1, one process id per line: the api server, the ngrok
# tunnels and `flutter run`. It goes by each program's working folder, so another worktree's
# server is never taken for this one's, and a stale pid file can't point at a stranger.
own_processes() {
  local root="$1" pid path args dir
  root="$(cd "$root" && pwd -P)" || return 1
  while read -r pid path; do
    case "${path##*/}" in
      littlelove-api) ;;
      cargo | ngrok | dart | dartvm)
        args="$(ps -o args= -p "$pid" 2>/dev/null)" || continue
        case "$args" in
          *"cargo run -p littlelove-api"* | *"ngrok start llove-"* | *"flutter_tools.snapshot run"*) ;;
          *) continue ;;
        esac
        ;;
      *) continue ;;
    esac
    dir="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
    if [[ "$dir" == "$root" || "$dir" == "$root/app" || "$dir" == "$root/server" ]]; then
      echo "$pid"
    fi
  done < <(ps -Axo pid=,comm=)
}

# Stops them, and waits until they are gone so their ports are free.
stop_own_processes() {
  local root="$1" pids pid
  pids="$(own_processes "$root")" || return 1
  for pid in $pids; do kill "$pid" 2>/dev/null || true; done
  for _ in $(seq 1 20); do
    local left=""
    for pid in $pids; do if kill -0 "$pid" 2>/dev/null; then left=yes; fi; done
    if [[ -z "$left" ]]; then return 0; fi
    sleep 0.25
  done
  echo "Still running after being asked to stop: ${pids//$'\n'/ }" >&2
  return 1
}

# Shuts down the simulators sim-couple.sh booted from checkout $1. One that was already on when
# the script ran is not in the list, so it stays on.
stop_own_simulators() {
  local list="$1/.dev/booted-sims" udid
  if [[ ! -f "$list" ]]; then return 0; fi
  while read -r udid; do
    if [[ -z "$udid" ]]; then continue; fi
    with_limit 60 xcrun simctl shutdown "$udid" 2>/dev/null || true
  done < "$list"
  rm -f "$list"
}

# --- How busy the Mac is ---------------------------------------------------------------------
# It has 16 GB, a booted simulator takes about 2.5 GB, and CI runs on it too.

memory_free() { memory_pressure -Q | sed -n 's/.*free percentage: \([0-9]*\)%.*/\1/p'; }
load_now() { sysctl -n vm.loadavg | awk '{print int($2 + 0.5)}'; }

# Why another simulator would be too much right now. Prints nothing when there is room.
mac_too_busy() {
  local free load cpus ci
  # A local simulator build during a CI iOS build has locked up the simulators until a reboot.
  # Anchored to the program itself, so a shell whose command only mentions one doesn't count.
  # shellcheck disable=SC2009 # pgrep can't match two patterns.
  ci="$(ps -Axo args= | grep -E '^[^ ]*/xcodebuild |^[^ ]*/dart[^ ]* .*flutter_tools.snapshot build ios' |
    grep actions-runner || true)"
  if [[ -n "$ci" ]]; then
    echo "CI is building the iOS app on this Mac"
    return
  fi
  if [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 4 ]]; then
    echo "macOS says memory is critically low"
    return
  fi
  free="$(memory_free)"
  if [[ -n "$free" && "$free" -lt "${MIN_FREE_MEMORY:-20}" ]]; then
    echo "only $free% of memory is free"
    return
  fi
  load="$(load_now)" cpus="$(sysctl -n hw.ncpu)"
  if [[ "$load" -gt $((cpus * 2)) ]]; then
    echo "the load is $load on $cpus cores"
  fi
}

mac_status() { echo "memory free: $(memory_free)%, load: $(load_now) on $(sysctl -n hw.ncpu) cores"; }

# Waits for room before doing $1, up to WAIT_MINUTES (default 10), then fails.
wait_for_room() {
  local why deadline said=""
  deadline=$(($(date +%s) + ${WAIT_MINUTES:-10} * 60))
  while true; do
    why="$(mac_too_busy)"
    if [[ -z "$why" ]]; then return 0; fi
    if (($(date +%s) >= deadline)); then
      echo "✗ The Mac is too busy to $1: $why." >&2
      return 1
    fi
    # The numbers change each time; only a new reason is worth a line.
    if [[ "${why//[0-9]/}" != "$said" ]]; then echo "   waiting to $1: $why"; said="${why//[0-9]/}"; fi
    sleep "${POLL_SECONDS:-15}"
  done
}
