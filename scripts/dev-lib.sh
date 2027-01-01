# shellcheck shell=bash
# scripts/dev-lib.sh
# Shared by sim-couple.sh, dev-phones.sh and dev-down.sh. Source it; it only defines functions.

# Runs a command, but kills it after $1 seconds. macOS has no `timeout`. It has to be a real
# kill: docker ignores the alarm signal, so an alarm alone would leave it hanging.
with_limit() {
  local seconds="$1"
  shift
  perl -e '
    my $seconds = shift;
    my $pid = fork;
    exit 126 unless defined $pid;
    if (!$pid) { exec @ARGV or exit 127 }
    $SIG{ALRM} = sub { kill "KILL", $pid; waitpid $pid, 0; exit 124 };
    alarm $seconds;
    waitpid $pid, 0;
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$seconds" "$@"
}

# Whether Docker answers. When Docker Desktop is stuck, every docker command hangs instead of
# failing, so ask this before the first one.
docker_answers() { with_limit 10 docker ps -q >/dev/null 2>&1; }

# This repo's dev programs of the given kinds, from any checkout, one "<pid> <folder>" per line.
#   api      the api server, and the `cargo run` that starts it
#   tunnels  the ngrok tunnels to the phones
#   flutter  `flutter run`, as used for hot reload
dev_processes() {
  local pid path args kind
  while read -r pid path; do
    case "${path##*/}" in
      littlelove-api) kind=api ;;
      cargo | ngrok | dart | dartvm)
        args="$(ps -o args= -p "$pid" 2>/dev/null)" || continue
        case "$args" in
          *"cargo run -p littlelove-api"*) kind=api ;;
          *"ngrok start llove-"*) kind=tunnels ;;
          *"flutter_tools.snapshot run"*) kind=flutter ;;
          *) continue ;;
        esac
        ;;
      *) continue ;;
    esac
    if [[ " $* " != *" $kind "* ]]; then continue; fi
    echo "$pid $(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
  done < <(ps -Axo pid=,comm=)
}

# The process ids of those started from checkout $1. It goes by each program's working folder,
# so another worktree's server is never taken for this one's, and a stale pid file can't point
# at a stranger.
own_processes() {
  local root pid dir
  root="$(cd "$1" && pwd -P)" || return 1
  shift
  while read -r pid dir; do
    if [[ "$dir" == "$root" || "$dir" == "$root/app" || "$dir" == "$root/server" ]]; then
      echo "$pid"
    fi
  done < <(dev_processes "$@")
}

# Stops checkout $1's programs of the given kinds, and waits until their ports are free.
stop_own_processes() {
  local pids pid
  pids="$(own_processes "$@")" || return 1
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

# The ngrok tunnels to the phones that checkout $1 didn't start, as "<pid> <folder>".
other_tunnels() {
  local own pid dir
  own="$(own_processes "$1" tunnels)" || return 1
  while read -r pid dir; do
    if [[ $'\n'"$own"$'\n' != *$'\n'"$pid"$'\n'* ]]; then echo "$pid $dir"; fi
  done < <(dev_processes tunnels)
}

# Whether the phones are using checkout $1's api server: it has the tunnels, or its server is the
# one on 7707 that another checkout's tunnels point to.
serving_phones() {
  local own pid
  if [[ -n "$(own_processes "$1" tunnels)" ]]; then return 0; fi
  if [[ -z "$(dev_processes tunnels)" ]]; then return 1; fi
  own="$(own_processes "$1" api)"
  for pid in $(lsof -nP -iTCP:7707 -sTCP:LISTEN -t 2>/dev/null); do
    if [[ $'\n'"$own"$'\n' == *$'\n'"$pid"$'\n'* ]]; then return 0; fi
  done
  return 1
}

# The simulators that are on. Fails when simctl does, or hangs, which says nothing about them.
simulators_on() { with_limit 60 xcrun simctl list devices booted </dev/null; }

# Whether simulator $1 is on.
booted() {
  local on
  on="$(simulators_on)" || return 1
  [[ "$on" == *"$1"* ]]
}

# Shuts down the simulators sim-couple.sh booted from checkout $1. One that was already on when
# the script ran is not in the list, so it stays on. Fails if one may still be on, and keeps it
# in the list for the next try.
stop_own_simulators() {
  local list="$1/.dev/booted-sims" udid on left=""
  if [[ ! -f "$list" ]]; then return 0; fi
  while read -r udid; do
    if [[ -z "$udid" ]]; then continue; fi
    with_limit 60 xcrun simctl shutdown "$udid" 2>/dev/null </dev/null || true
    if ! on="$(simulators_on)" || [[ "$on" == *"$udid"* ]]; then left+="$udid"$'\n'; fi
  done < "$list"
  if [[ -z "$left" ]]; then rm -f "$list"; return 0; fi
  printf '%s' "$left" > "$list"
  echo "Simulators that may still be on after being asked to shut down: ${left//$'\n'/ }" >&2
  return 1
}

# Every checkout of this repo, as seen from $1.
checkouts() { git -C "$1" worktree list --porcelain | sed -n 's/^worktree //p'; }

# Takes simulator $2 out of checkout $1's list.
forget_simulator() {
  local list="$1/.dev/booted-sims" rest
  if [[ ! -f "$list" ]]; then return 0; fi
  rest="$(grep -vxF "$2" "$list" || true)"
  if [[ -n "$rest" ]]; then echo "$rest" > "$list"; else rm -f "$list"; fi
}

# Notes that checkout $1 is booting simulator $2. It is off now, so whoever had it listed is done
# with it (a restart of the Mac turns them all off), and mustn't shut it down later.
claim_simulator() {
  local path
  while read -r path; do forget_simulator "$path" "$2"; done < <(checkouts "$1")
  echo "$2" >> "$1/.dev/booted-sims"
}

# The same, if simulator $2 is off. Fails when that can't be checked.
claim_if_off() {
  local on
  if ! on="$(simulators_on)"; then
    echo "✗ The simulators aren't answering. Restarting the Mac is the reliable fix." >&2
    return 1
  fi
  if [[ "$on" != *"$2"* ]]; then claim_simulator "$1" "$2"; fi
}

# Takes the simulators that are off out of checkout $1's list.
forget_off_simulators() {
  local on udid
  if [[ ! -f "$1/.dev/booted-sims" ]]; then return 0; fi
  on="$(simulators_on)" || return 0
  for udid in $(<"$1/.dev/booted-sims"); do
    if [[ "$on" != *"$udid"* ]]; then forget_simulator "$1" "$udid"; fi
  done
}

# The folder of another worktree of $1 that booted simulator $2, if there is one.
simulator_user() {
  local root path
  root="$(cd "$1" && pwd -P)" || return 1
  while read -r path; do
    if [[ "$path" != "$root" ]] && grep -qxF "$2" "$path/.dev/booted-sims" 2>/dev/null; then
      echo "$path"
      return 0
    fi
  done < <(checkouts "$root")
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
