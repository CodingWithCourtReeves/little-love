#!/usr/bin/env bash
# scripts/sim-couple.sh — boot TWO iOS simulators as an already-paired couple
# (court + kaitlyn) against a LOCAL backend, for cross-"device" chat testing
# (e.g. message-edit round-trips) without the physical phones.
#
#   ./scripts/sim-couple.sh                 # iPhone 17 = court, iPhone 17 Pro = kaitlyn
#   ./scripts/sim-couple.sh --only court    # just one side, when the Mac is short of memory
#   COURT_SIM="iPhone 17" KAITLYN_SIM="iPhone Air" ./scripts/sim-couple.sh
#   ./scripts/sim-couple.sh load            # how busy the Mac is, and whether there's room
#   ./scripts/sim-couple.sh down            # stop the api and the simulators this booted
#                                           # (dev-down.sh also stops the containers)
#
# What it does: postgres+minio (docker) → api (cargo run, localhost, auto-migrates)
# → seed_couple (dev-only, feature-gated) creates+pairs the couple+room → build the
# app once per partner → install, turn the app lock off, and launch.
#
# Two simulators are allowed for this app, but the Mac has 16 GB and runs CI too. So before
# each build and boot it checks the memory, the load and CI, and waits up to WAIT_MINUTES
# (10) for room. It never touches another worktree's server or containers.
#
# The couple lives in a database of its own, littlelove_sim. Seeding gives the accounts
# "court" and "kaitlyn" the fixture's keys, which would lock out a phone signed in as either.
#
# Calling/video/push don't work on the simulator; this is for text chat and photos. The seed
# tool is gated behind the `dev-seed` cargo feature and refuses non-localhost DBs,
# so nothing here is reachable in production.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"
# shellcheck source=dev-env.sh
source "$SCRIPT_DIR/dev-env.sh"
# shellcheck source=dev-lib.sh
source "$SCRIPT_DIR/dev-lib.sh"

RUN_DIR="$ROOT_DIR/.dev"
mkdir -p "$RUN_DIR"
SERVER_LOG="$RUN_DIR/sim-server.log"
FIXTURE="$ROOT_DIR/scripts/dev-couple.json"

COURT_SIM="${COURT_SIM:-iPhone 17}"
KAITLYN_SIM="${KAITLYN_SIM:-iPhone 17 Pro}"
SERVER_URL="http://127.0.0.1:${API_PORT}"
DATABASE_URL="${DATABASE_URL%/*}/littlelove_sim"
# 9000/9001 belong to dev-phones.sh, whose tunnel always points there. A port per worktree
# lets this run beside another worktree's stack.
export MINIO_PORT=$((API_PORT - 7707 + 9100))
export MINIO_CONSOLE_PORT=$((API_PORT - 7707 + 9200))

ONLY=""
case "${1:-}" in
  "") ;;
  down)
    failed=0
    stop_own_simulators "$ROOT_DIR" || failed=1
    if serving_phones "$ROOT_DIR"; then
      echo "▶ left the api running: it is serving the phones"
      exit $failed
    fi
    stop_own_processes "$ROOT_DIR" api
    if [[ $failed -eq 0 ]]; then echo "▶ stopped the api and the simulators this script booted"; fi
    echo "  (postgres + minio left running; ./scripts/dev-down.sh stops them too)"
    exit $failed
    ;;
  load)
    mac_status
    why="$(mac_too_busy)"
    if [[ -n "$why" ]]; then echo "no room for another simulator: $why"; exit 1; fi
    echo "room for another simulator"
    exit 0
    ;;
  --only)
    ONLY="${2:-}"
    if [[ "$ONLY" != court && "$ONLY" != kaitlyn ]]; then echo "usage: $0 --only court|kaitlyn" >&2; exit 2; fi
    ;;
  *) echo "usage: $0 [--only court|kaitlyn | load | down]" >&2; exit 2 ;;
esac

if [[ "$COURT_SIM" == "$KAITLYN_SIM" ]]; then
  echo "✗ COURT_SIM and KAITLYN_SIM must be different devices (got '$COURT_SIM')." >&2
  exit 2
fi
if [[ ! -f "$FIXTURE" ]]; then
  echo "✗ $FIXTURE missing (the committed dev-couple fixture)." >&2
  exit 1
fi

# Exact-name UDID of an available simulator (so "iPhone 17" doesn't match
# "iPhone 17 Pro").
udid_for() {
  xcrun simctl list devices available -j | python3 -c "
import json,sys
want=sys.argv[1]
data=json.load(sys.stdin)
for runtime in data['devices'].values():
    for d in runtime:
        if d.get('isAvailable') and d['name']==want:
            print(d['udid']); sys.exit(0)
sys.exit(1)
" "$1"
}

phrase_for() { # $1 = court|kaitlyn → its 12-word phrase from the fixture
  # Pass path + key as argv (not interpolated into the source) so a quote in the
  # path can't break the one-liner.
  python3 - "$FIXTURE" "$1" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))[sys.argv[2]]['phrase'])
PY
}

COURT_UDID="$(udid_for "$COURT_SIM")" || { echo "✗ no available simulator named '$COURT_SIM'" >&2; exit 1; }
KAITLYN_UDID="$(udid_for "$KAITLYN_SIM")" || { echo "✗ no available simulator named '$KAITLYN_SIM'" >&2; exit 1; }

echo "▶ $(mac_status)"
if ! docker_answers; then
  echo "✗ Docker isn't answering. Start or restart Docker Desktop, then run this again." >&2
  exit 1
fi

if serving_phones "$ROOT_DIR"; then
  echo "✗ This checkout is serving the phones. Run this from another worktree, or stop that" >&2
  echo "  first with ./scripts/dev-phones.sh down, if nobody is using it." >&2
  exit 1
fi
forget_off_simulators "$ROOT_DIR"
for side in court kaitlyn; do
  if [[ -n "$ONLY" && "$ONLY" != "$side" ]]; then continue; fi
  udid="$COURT_UDID"
  if [[ "$side" == kaitlyn ]]; then udid="$KAITLYN_UDID"; fi
  # Claimed here, not only at the boot: opening Simulator.app turns on the last one it showed.
  claim_if_off "$ROOT_DIR" "$udid"
  user="$(simulator_user "$ROOT_DIR" "$udid")"
  if [[ -n "$user" ]]; then
    echo "✗ $user is using $side's simulator." >&2
    echo "  Pick others with COURT_SIM and KAITLYN_SIM, or run ./scripts/dev-down.sh there." >&2
    exit 1
  fi
done

# An api left running by a prior run holds API_PORT, and so does dev-up.sh's api container. That
# one uses another database, so the app would find nobody there.
stop_own_processes "$ROOT_DIR" api
docker compose --progress quiet -f docker-compose.yml -f docker-compose.minio.yml stop api
if [[ -n "$(lsof -nP -iTCP:"$API_PORT" -sTCP:LISTEN -t 2>/dev/null)" ]]; then
  echo "✗ Port $API_PORT is taken, so the api server can't start. lsof -i :$API_PORT shows by what." >&2
  exit 1
fi

echo "▶ 1/5 postgres + minio (docker)…"
docker compose -f docker-compose.yml -f docker-compose.minio.yml up -d postgres minio minio-init >/dev/null
in_postgres() { docker compose exec -T postgres "$@" </dev/null; }
# Over TCP: while it sets itself up, Postgres answers on its socket only, then restarts.
for _ in $(seq 1 60); do
  if in_postgres pg_isready -q -h 127.0.0.1 -U littlelove; then break; fi
  sleep 1
done
if [[ -z "$(in_postgres psql -U littlelove -tAc "SELECT 1 FROM pg_database WHERE datname = 'littlelove_sim'")" ]]; then
  in_postgres createdb -U littlelove littlelove_sim
fi

echo "▶ 2/5 api server (cargo run → ${SERVER_URL}, auto-migrates)…"
PORT="$API_PORT" \
DATABASE_URL="$DATABASE_URL" \
R2_ACCOUNT_ID=local R2_BUCKET=littlelove-media \
R2_ACCESS_KEY_ID=littlelove R2_SECRET_ACCESS_KEY=devsecret123 \
R2_ENDPOINT="http://127.0.0.1:${MINIO_PORT}" \
  nohup cargo run -p littlelove-api > "$SERVER_LOG" 2>&1 &
SERVER_PID=$!

echo -n "   waiting for api health"
for _ in $(seq 1 90); do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then break; fi
  if curl -s -o /dev/null -w '%{http_code}' "$SERVER_URL/health" 2>/dev/null | grep -q 200; then break; fi
  echo -n "."; sleep 1
done
echo
# A health check can be answered by something else on the port, so look at ours too.
if ! kill -0 "$SERVER_PID" 2>/dev/null || ! curl -s -o /dev/null -w '%{http_code}' "$SERVER_URL/health" 2>/dev/null | grep -q 200; then
  echo "✗ api did not become healthy. Log tail:" >&2; tail -30 "$SERVER_LOG" >&2; stop_own_processes "$ROOT_DIR" api; exit 1
fi

echo "▶ 3/5 seed + pair the couple (dev-only)…"
DATABASE_URL="$DATABASE_URL" \
  cargo run -p littlelove-api --features dev-seed --bin seed_couple -- "$FIXTURE"

echo "▶ 4/5 build + install per partner…"
# Flutter's Platform.environment is empty on iOS, so the seeded identity must be
# baked at build time with --dart-define (one build per partner). Builds are
# incremental after the first, so the second partner is quick.
APP="$ROOT_DIR/app/build/ios/iphonesimulator/Runner.app"
open -a Simulator

boot() { # $1 = udid  $2 = display name
  if booted "$1"; then return; fi
  wait_for_room "boot $2"
  # Before the boot, so a run that is killed halfway still gets it shut down.
  claim_if_off "$ROOT_DIR" "$1"
  # A second simulator sometimes refuses its first boot with "Invalid argument", then boots
  # fine. And bootstatus can hang on one that did boot, hence the limits.
  for _ in 1 2 3; do
    with_limit 120 xcrun simctl boot "$1" 2>/dev/null || true
    if booted "$1"; then break; fi
    sleep 5
  done
  with_limit 180 xcrun simctl bootstatus "$1" >/dev/null 2>&1 || true
  if ! booted "$1"; then echo "✗ $2 didn't boot." >&2; exit 1; fi
}

build_install_launch() { # $1 = udid  $2 = display name  $3 = court|kaitlyn
  local udid="$1" name="$2" user="$3"
  wait_for_room "build for $name"
  echo "   • building @$user → $name"
  ( cd app && flutter build ios --debug --simulator \
      --dart-define=LLOVE_SERVER="$SERVER_URL" \
      --dart-define=LLOVE_DEV_USERNAME="$user" \
      --dart-define=LLOVE_DEV_PHRASE="$(phrase_for "$user")" )
  local bundle container
  bundle="$(plutil -extract CFBundleIdentifier raw "$APP/Info.plist")"
  boot "$udid" "$name"
  xcrun simctl install "$udid" "$APP"
  # The app lock is on by default and asks for a passcode the simulator doesn't have. Its
  # setting lives in the app's own container, which `defaults write <bundle id>` misses.
  container="$(xcrun simctl get_app_container "$udid" "$bundle" data)"
  xcrun simctl spawn "$udid" defaults write \
    "$container/Library/Preferences/$bundle" flutter.appLock.enabled -bool false
  xcrun simctl launch --terminate-running-process "$udid" "$bundle" >/dev/null
  echo "     installed + launched on $name"
}

echo "▶ 5/5 launch…"
if [[ "$ONLY" != kaitlyn ]]; then build_install_launch "$COURT_UDID" "$COURT_SIM" court; fi
if [[ "$ONLY" != court ]]; then build_install_launch "$KAITLYN_UDID" "$KAITLYN_SIM" kaitlyn; fi

cat <<EOF

▶ ready. $(mac_status)
  api:      $SERVER_URL   (log: $SERVER_LOG)
  court:    $COURT_SIM ($COURT_UDID)
  kaitlyn:  $KAITLYN_SIM ($KAITLYN_UDID)
  ${ONLY:+Only $ONLY was started. }The couple is signed in and paired. Send a message on one, edit it, watch it update
  on the other (with the "edited" marker).

  Re-launch after a code change: re-run this script (identities persist per sim).
  When you're done: ./scripts/dev-down.sh stops the api, simulators and containers.
EOF
