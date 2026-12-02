#!/bin/bash
# Runs scripted scenarios against the debug build, each on a fresh fixture
# home, with the stand-in agent in place of Grok. Nothing here touches ~/.grok.
#
#   Tests/Scenarios/run.sh                 every scenario in the list below
#   Tests/Scenarios/run.sh a1 "b1 90 ACP_PEER_IGNORE_TERM=1"
#
# Each argument is: name [seconds [ENV=value ...]]. A window opens for each run.
# Build first with `swift build`. Results go to $SCRATCH/logs/<name>.jsonl, one
# JSON line per step with the app's state.
#
# A scenario passes when the app ran every step and quit by itself, no step
# timed out, failed to find what it was to click, or had an `expect:` that did
# not hold, and no agent was left running. The script exits 1 if any failed.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRATCH="${SCRATCH:-${TMPDIR:-/tmp}/gdesk-scenarios}"
# APP names another build of the app to run the scenarios against (it has to
# be a debug build: the driver is compiled out of a release one).
APP="${APP:-$ROOT/.build/debug/GDesk}"
mkdir -p "$SCRATCH/logs" "$SCRATCH/t"
[ -x "$APP" ] || { echo "build first: swift build" >&2; exit 1; }

# The stand-in agent, started the way the app starts Grok.
cat > "$SCRATCH/fake-grok" <<AGENT
#!/bin/bash
# Asked what it is, it answers as Grok Build does: the app tries each grok it
# finds this way before taking it for one it can talk to.
if [ "\$1 \$2" = "agent --help" ]; then
  printf 'Run Grok without the interactive UI\n\nCommands:\n  stdio     Run the agent over stdio\n'
  exit 0
fi
export ACP_PEER_UNIQUE_IDS=1
export ACP_PEER_WRITE_HISTORY=1
exec /usr/bin/python3 "$ROOT/Tests/GrokDeskCoreTests/acp_peer.py" "$SCRATCH/logs/peer.log"
AGENT
chmod +x "$SCRATCH/fake-grok"

# Two files some scenarios attach: a text file, and an image one pixel square.
mkdir -p "$SCRATCH/smoke-project"
echo "Notes for the scenarios." > "$SCRATCH/smoke-project/README.md"
python3 - "$SCRATCH/smoke-project/pixel.png" <<'PY'
import base64, sys
open(sys.argv[1], "wb").write(base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg=="))
PY

FAILED=""
COUNT=0
PEERS="acp_peer.py $SCRATCH/logs/peer.log"

one() {
  local name="$1" limit="${2:-90}"; shift; [ $# -gt 0 ] && shift
  COUNT=$((COUNT + 1))
  python3 "$HERE/make_fixture.py" "$SCRATCH/home" dark >/dev/null
  # What a scenario needs done to the fixture before the app starts.
  [ -f "$HERE/steps/$name.setup" ] && SCRATCH="$SCRATCH" bash "$HERE/steps/$name.setup"
  find "$SCRATCH/logs" -name 'peer.log.prompts.*' -delete
  : > "$SCRATCH/logs/peer.log"
  local log="$SCRATCH/logs/$name.jsonl"; rm -f "$log"
  sed "s#@SCRATCH@#$SCRATCH#g" "$HERE/steps/$name.txt" > "$SCRATCH/t/$name.txt"
  # Every scenario gets the fixture home, the stand-in agent and a sign-in
  # taken as given. What a scenario names itself comes after and wins, so
  # one about the first run can take any of them away: SIGNED_OUT=1 leaves
  # the sign-in to be found (or not) in the home, and keeps the app from
  # opening anything in the browser.
  local signed="GROK_DESK_ASSUME_SIGNED_IN=1"
  case " $* " in *" SIGNED_OUT=1 "*) signed="GROK_DESK_NO_BROWSER=1" ;; esac
  rm -rf "$SCRATCH/nohome"; mkdir -p "$SCRATCH/nohome"
  env GROK_HOME="$SCRATCH/home" GROK_DESK_GROK="$SCRATCH/fake-grok" $signed "$@" \
    GROK_DESK_SCRIPT="$(cat "$SCRATCH/t/$name.txt")" GROK_DESK_SCRIPT_LOG="$log" "$APP" >"$SCRATCH/logs/$name.out" 2>&1 &
  local pid=$! killed=0
  for _ in $(seq 1 $((limit * 2))); do kill -0 $pid 2>/dev/null || break; sleep 0.5; done
  if kill -0 $pid 2>/dev/null; then killed=1; kill $pid; fi
  wait $pid 2>/dev/null
  local code=$?
  # The app has gone. So must every agent it started have.
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "$PEERS" >/dev/null || break; sleep 0.3; done
  local left; left=$(pgrep -f "$PEERS" | wc -l | tr -d ' ')
  [ "$left" != "0" ] && pkill -9 -f "$PEERS"
  python3 "$HERE/verdict.py" "$log" "$name" "$SCRATCH/t/$name.txt" "$code" "$killed" "$left" || FAILED="$FAILED $name"
}

if [ $# -eq 0 ]; then
  set -- "a1 90" "a2 90 ACP_PEER_REWIND_DELAY=3 GROK_DESK_REWIND_TIMEOUT=1" "a3 90 ACP_PEER_REWIND_DELAY=3" "a4 90" \
    "a5 60 ACP_PEER_REJECT_CONFIG=1" "a6 90 GROK_DESK_WRITE_LIMIT=3000" "a7 60" "a8 30" "a9 40 ACP_PEER_IGNORE_TERM=1" \
    "b1 90 ACP_PEER_IGNORE_TERM=1 ACP_PEER_REWIND_DELAY=3" "b2 60 GROK_DESK_STOP_GRACE=1 ACP_PEER_IGNORE_TERM=1" \
    "b3 90 ACP_PEER_CONFIG_DELAY=2" "b4 60 ACP_PEER_CONFIG_DELAY=30" "b6 90" "b7 90" "b8 60" \
    "c1 60" "c1b 60 GROK_DESK_HISTORY_DELAY=2" "c2 60 GROK_DESK_LIST_DELAY=2" "c3 60" "c4 60" "c4b 60 ACP_PEER_MARKER_DELAY=0.6" \
    "c5 60 ACP_PEER_CONFIG_DELAY=1.5 ACP_PEER_REJECT_VALUE=low" "c6a 60 ACP_PEER_CONFIG_EMPTY=1" "c6b 60 ACP_PEER_CONFIG_KEEPS=1" \
    "c7 60" "c8 40 GROK_DESK_LIST_DELAY=1.5 GROK_DESK_FLIP_HELPERS=1" "c9 60 ACP_PEER_MARKER_DELAY=3" "c10 60 ACP_PEER_MARKER_DIES=1" \
    "c3b 60" "c11 40 GROK_DESK_LIST_DELAY=1.5 GROK_DESK_PIN_AT_START=$SCRATCH/demo/Projects/brand-new" "c12 60" \
    "c13 60 ACP_PEER_REWIND_DELAY=2 ACP_PEER_MARKER_DELAY=5" "c14 60" "c14b 60" "c15 60 ACP_PEER_NO_PROMPT_IDS=1" \
    "c1c 90" "c12b 60" "c14c 60" "c16 60" "c16b 60 GROK_DESK_STOP_GRACE=1" "c16c 60" "c16d 60" "c16e 60" "c17 60" "c18 60 ACP_PEER_LOAD_DELAY=3 ACP_PEER_REPLAY=1" \
    "c1d 60" "c14d 60" "c16f 60 ACP_PEER_OWN_TURN_AT_ONCE=1 ACP_PEER_POINTS_DELAY=1" "c16g 60" \
    "c16h 60 ACP_PEER_OWN_TURN_AT_ONCE=1 ACP_PEER_POINTS_DELAY=3" "c16i 60 ACP_PEER_OWN_TURN_AT_ONCE=1" \
    "c16j 60 ACP_PEER_OWN_TURN_AT_ONCE=1 ACP_PEER_POINTS_DELAY=3" "c7b 60 ACP_PEER_FLOOD_KEEPS_ID=1" \
    "c16m 60 ACP_PEER_OWN_TURN_AT_ONCE=1 ACP_PEER_DIE_ON_POINTS=1" "c19 60 ACP_PEER_CONFIG_DELAY=2" "c20 60" "c21 40" \
    "e2 120 GROK_DESK_SHOW_ACTIONS=1" "f2 200" "f5 120" "f7 90" "h1 90 GROK_DESK_STOP_GRACE=2" "m1 90" \
    "n1 90 ACP_PEER_REJECT_CONFIG=1" "p1 180" "p3 240" "q1 120" "q2 60 ACP_PEER_NEW_DELAY=5" "q3 60 ACP_PEER_LOAD_DELAY=6" \
    "s1 60 ACP_PEER_LOAD_DELAY=6" "s2 150" \
    "g1 90 SIGNED_OUT=1 ACP_PEER_SIGNED_OUT=1 ACP_PEER_AUTH_DELAY=2.5 GROK_HOME= GROK_DESK_GROK=$SCRATCH/absent HOME=$SCRATCH/nohome CFFIXED_USER_HOME=$SCRATCH/nohome PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    "g2 60 SIGNED_OUT=1 ACP_PEER_SIGNED_OUT=1 ACP_PEER_AUTH_NEVER=1" \
    "g3 60 SIGNED_OUT=1 ACP_PEER_SIGNED_OUT=1 ACP_PEER_AUTH_FAILS=1 ACP_PEER_AUTH_DELAY=1 ACP_PEER_KEEPS_STALE=1" \
    "g4 60 GROK_DESK_ATTACH_DELAY=4" "g4b 60" "g4c 60" "g4d 90" \
    "g5 40 SIGNED_OUT=1 GROK_HOME= GROK_DESK_GROK=$SCRATCH/absent HOME=$SCRATCH/nohome CFFIXED_USER_HOME=$SCRATCH/nohome PATH=/usr/bin:/bin:/usr/sbin:/sbin"
fi
for spec in "$@"; do one $spec; done
if [ -n "$FAILED" ]; then
  echo "FAILED:$FAILED ($COUNT run)"
  exit 1
fi
echo "all $COUNT passed"
