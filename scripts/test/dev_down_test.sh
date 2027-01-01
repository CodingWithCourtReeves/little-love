#!/usr/bin/env bash
# scripts/test/dev_down_test.sh: tests for scripts/dev-down.sh and the checks in dev-lib.sh.
#
# Runs them in a throwaway repo with a fake `docker` and `xcrun` first on PATH. The fake
# containers, networks and volumes are lines in a file, so no real one is touched. The api
# servers it stops are stand-ins that only sleep.
#
# Usage: bash scripts/test/dev_down_test.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
pids=""
cleanup() {
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
failures=0

# expect <actual> <wanted> <label>
expect() {
  if [[ "$1" == "$2" ]]; then echo "  ok   $3"; else
    echo "  FAIL $3 (got '$1', want '$2')" >&2
    failures=$((failures + 1))
  fi
}

REPO="$TMP/repo"
mkdir -p "$TMP/bin" "$REPO/scripts" "$REPO/app"
cp "$ROOT"/scripts/dev-{down,env,lib}.sh "$REPO/scripts/"
cp "$ROOT"/docker-compose*.yml "$REPO/"
touch "$REPO/app/keep"
git -C "$REPO" init -q
git -C "$REPO" add -A
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm init
for name in kept Kept-2 deleted; do
  git -C "$REPO" worktree add -q --detach "$REPO/trees/$name"
done
rm -rf "$REPO/trees/deleted"
KEPT="$REPO/trees/kept"

# Each line of $STATE: <kind> <name> <project> <running|-> <the container's folder|->
export STATE="$TMP/state" LOG="$TMP/log"
cat > "$TMP/bin/docker" <<'D'
#!/usr/bin/env bash
# FAIL_ON: a pattern for the commands that fail, as when Docker isn't running.
# shellcheck disable=SC2053
if [[ -n "${FAIL_ON:-}" && "$*" == $FAIL_ON ]]; then echo "docker failed" >&2; exit 1; fi
if [[ "$1" == compose ]]; then # only ever `down` here: containers and networks, never volumes
  echo "$COMPOSE_PROJECT_NAME $*" >> "$LOG"
  sed -i.bak -E "/^(container|network) [^ ]+ $COMPOSE_PROJECT_NAME /d" "$STATE"
  exit 0
fi
case "$1" in ps | rm) kind=container ;; *) kind="$1" ;; esac
if [[ "$1" == rm || "${2:-}" == rm ]]; then
  echo "$*" >> "$LOG"
  for a in "$@"; do sed -i.bak "/^$kind $a /d" "$STATE"; done
  exit 0
fi
if [[ "$1 $2" == "image ls" ]]; then grep -o "^image ${*: -1} " "$STATE" || true; exit 0; fi
project="" running="" format='N'
while [[ $# -gt 0 ]]; do
  case "$1" in
    label=com.docker.compose.project=*) project="${1#label=com.docker.compose.project=}" ;;
    -q) running=running ;;
    --format) format="$2"; shift ;;
  esac
  shift
done
format="${format//'{{.Label "com.docker.compose.project.working_dir"}}'/D}"
format="${format//'{{.Label "com.docker.compose.project"}}'/P}"
format="${format//'{{.Name}}'/N}"
while read -r k name p r dir; do
  [[ "$k" == "$kind" ]] || continue
  [[ -z "$project" || "$p" == "$project" ]] || continue
  [[ -z "$running" || "$r" == running ]] || continue
  case "$format" in N) echo "$name" ;; "P D") echo "$p $dir" ;; "P N") echo "$p $name" ;; *) exit 9 ;; esac
done < "$STATE"
D
cat > "$TMP/bin/xcrun" <<'D'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
D
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"

reset() {
  : > "$LOG"
  cat > "$STATE" <<S
container c-repo repo running $REPO
volume repo_pgdata repo - -
container c-kept kept running $KEPT
network n-kept kept - -
volume kept_pgdata kept - -
volume kept_miniodata kept - -
image kept-api - - -
volume kept-2_pgdata kept-2 - -
container c-del deleted - $REPO/trees/deleted
network n-del deleted - -
volume deleted_pgdata deleted - -
container c-old old - $REPO/trees/old
volume old_miniodata old - -
volume old_pgdata old - -
container c-busy busy running $REPO/trees/busy
volume busy_pgdata busy - -
volume maybe_pgdata maybe - -
volume maybe_miniodata maybe - -
container c-shop shop - $TMP/shop
volume shop_pgdata shop - -
S
}
left() { cut -d' ' -f2 "$STATE" | tr '\n' ' ' | sed 's/ $//'; }
reset
all="$(left)"
# refuses <status> <label> <command...>: it fails with that status and removes nothing.
refuses() {
  local want="$1" label="$2" status=0
  shift 2
  reset
  "$@" >/dev/null 2>&1 || status=$?
  expect "$status $(left)" "$want $all" "$label"
}
down() { "$REPO/scripts/dev-down.sh" "$@"; }

echo "stopping"
reset
"$KEPT/scripts/dev-down.sh" >/dev/null
expect "$(left)" "${all/c-kept n-kept /}" "removes its containers and network, keeps its data"
reset
down >/dev/null
expect "$(left)" "${all/c-repo /}" "works in the main checkout, and keeps its data too"

# Not a copy of `sleep`: macOS kills copies of its own programs.
echo 'int sleep(int); int main(void) { return sleep(300); }' | cc -x c -o "$TMP/littlelove-api" -
(cd "$KEPT" && exec "$TMP/littlelove-api") & mine=$!
(cd "$REPO" && exec "$TMP/littlelove-api") & theirs=$!
(cd "$KEPT" && exec sleep 300) & other=$!
pids="$mine $theirs $other"
sleep 0.5
mkdir -p "$KEPT/.dev"
printf 'SIM-1\nSIM-2\n' > "$KEPT/.dev/booted-sims"
reset
"$KEPT/scripts/dev-down.sh" >/dev/null
alive() { if kill -0 "$1" 2>/dev/null; then echo yes; else echo no; fi; }
expect "$(alive $mine)" no "stops its own api server"
expect "$(alive $theirs)" yes "leaves another checkout's api server alone"
expect "$(alive $other)" yes "leaves other programs in its folder alone"
expect "$(grep -c '^simctl shutdown SIM-' "$LOG")" 2 "shuts down the simulators it booted"
: > "$LOG"
"$KEPT/scripts/dev-down.sh" >/dev/null
expect "$(grep -c simctl "$LOG" || true)" 0 "doesn't shut them down twice"

(cd "$KEPT" && exec "$TMP/littlelove-api") & mine=$!
pids+=" $mine"
sleep 0.5
refuses 1 "says so when Docker doesn't answer" env FAIL_ON='*' "$KEPT/scripts/dev-down.sh"
expect "$(alive $mine)" no "still stops the api server then"

echo "--wipe"
reset
"$KEPT/scripts/dev-down.sh" --wipe >/dev/null
expect "$(left)" "${all/c-kept n-kept kept_pgdata kept_miniodata kept-api /}" \
  "removes its data and image as well, and no more"
refuses 1 "refuses the main checkout" down --wipe
cd "$KEPT"
refuses 1 "goes by where the script is, not the current folder" "$REPO/scripts/dev-down.sh" --wipe
cd "$TMP"
git -C "$REPO" worktree add -q --detach "$TMP/more/Kept"
refuses 1 "refuses a project another worktree shares" "$KEPT/scripts/dev-down.sh" --wipe
git -C "$REPO" worktree remove "$TMP/more/Kept"

echo "--gone"
reset
expect "$(down --gone | tr '\n' '|')" \
  "deleted|old|busy (still running)|Only stored data is left of these, so they may be another app's. This script won't delete them:|  maybe|" \
  "lists what deleted worktrees left, and what it can't be sure of"
expect "$(left)" "$all" "removes nothing"

echo "--delete"
reset
down --delete deleted old >/dev/null
rest="${all/c-del n-del deleted_pgdata c-old old_miniodata old_pgdata /}"
expect "$(left)" "$rest" "removes only what was named"
for name in kept repo busy maybe shop ""; do
  refuses 1 "refuses '$name', and what was named with it" down --delete old "$name"
done
refuses 2 "needs a name" down --delete
refuses 2 "refuses an empty argument" down ""
for call in "ps -a *" "volume ls*"; do
  refuses 1 "stops when 'docker $call' fails" env FAIL_ON="$call" "$REPO/scripts/dev-down.sh" --delete old
done
mv "$REPO/.git" "$REPO/.git-away"
refuses 1 "stops when git can't list the worktrees" down --delete old
mv "$REPO/.git-away" "$REPO/.git"

echo "how busy the Mac is"
# busy <free %> <pressure level> <load> [<a running program>]: what mac_too_busy says.
busy() {
  (
    # shellcheck source=../dev-lib.sh
    source "$ROOT/scripts/dev-lib.sh"
    fake_free="$1" fake_level="$2" fake_load="$3" fake_program="${4:-}"
    memory_pressure() { echo "System-wide memory free percentage: $fake_free%"; }
    sysctl() { case "$2" in *pressure*) echo "$fake_level" ;; *loadavg) echo "{ $fake_load 1 1 }" ;; *) echo 10 ;; esac; }
    ps() { echo "$fake_program"; }
    mac_too_busy
  )
}
expect "$(busy 45 1 5.48)" "" "has room on an ordinary day"
expect "$(busy 12 1 5.48)" "only 12% of memory is free" "stops for low memory"
expect "$(busy 45 4 5.48)" "macOS says memory is critically low" "stops when macOS warns"
expect "$(busy 45 1 31.2)" "the load is 31 on 10 cores" "stops for a heavy load"
expect "$(busy 45 1 5 "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -workspace /Users/x/actions-runner/_work/a")" \
  "CI is building the iOS app on this Mac" "stops for CI's iOS build"
expect "$(busy 45 1 5 "/Users/x/actions-runner/bin/Runner.Listener run")" "" "ignores an idle CI runner"
expect "$(busy 45 1 5 "/bin/zsh -c grep /usr/bin/xcodebuild /Users/x/actions-runner")" "" \
  "ignores a command that only mentions them"

if [[ $failures -gt 0 ]]; then echo "$failures failed" >&2; exit 1; fi
echo "all passed"
