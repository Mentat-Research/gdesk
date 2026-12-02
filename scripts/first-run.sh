#!/bin/bash
# Opens build/GDesk.app the way somebody who has just downloaded it meets it,
# without touching your own Grok: on a pretend home folder that starts empty
# (~/gdesk-first-run). Your real ~/.grok, its sessions and its sign-in are
# never read or written.
#
#   scripts/first-run.sh              a Mac with no Grok Build on it
#   scripts/first-run.sh install      "install" Grok Build into the pretend home
#                                     (run it while the app is open, then switch
#                                     back to the app: it should notice by itself)
#   scripts/first-run.sh signed-out   Grok Build installed, nobody signed in
#   scripts/first-run.sh clean        sign the pretend home out and remove it
#
# Signing in from the pretend home is a real sign-in to your xAI account, kept
# in the pretend home only. `clean` signs it out again.
#
# Do NOT paste the install command the app shows into Terminal on this Mac: it
# would run against your real home and reinstall your own Grok. Use `install`.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/GDesk.app/Contents/MacOS/GDesk"
# In your home folder so that its project folder is easy to find in the
# Add Project panel. Nothing else of yours is touched.
PRETEND="$HOME/gdesk-first-run"
REAL="$HOME/.grok/bin/grok"
MODE="${1:-none}"

install_grok() {
  [ -x "$REAL" ] || { echo "this needs Grok Build installed at $REAL" >&2; exit 1; }
  mkdir -p "$PRETEND/.grok/bin"
  ln -sf "$REAL" "$PRETEND/.grok/bin/grok"
}

case "$MODE" in
  clean)
    if [ -f "$PRETEND/.grok/auth.json" ] && [ -x "$REAL" ]; then
      GROK_HOME="$PRETEND/.grok" "$REAL" logout || true
    fi
    rm -rf "$PRETEND"
    echo "Removed $PRETEND"
    exit 0
    ;;
  install)
    [ -d "$PRETEND" ] || { echo "start with: scripts/first-run.sh" >&2; exit 1; }
    install_grok
    echo "Grok Build is now in the pretend home. Switch back to GDesk."
    exit 0
    ;;
  none)
    rm -rf "$PRETEND"
    mkdir -p "$PRETEND"
    ;;
  signed-out)
    mkdir -p "$PRETEND"
    install_grok
    ;;
  *)
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac

[ -x "$APP" ] || { echo "build first: scripts/build-app.sh" >&2; exit 1; }
# A folder to add as a project, so that a first message has somewhere to run.
mkdir -p "$PRETEND/Projects/first-project"
echo "Pretend home: $PRETEND"
echo "A folder to add as a project: $PRETEND/Projects/first-project"
echo "Quit GDesk to come back here. Afterwards: scripts/first-run.sh clean"

# What Finder gives an app, and nothing of this shell's: the short PATH, and
# a home folder that is the pretend one for Foundation as well (HOME alone
# does not move it).
exec env -i HOME="$PRETEND" CFFIXED_USER_HOME="$PRETEND" USER="$USER" LOGNAME="$USER" \
  TMPDIR="${TMPDIR:-/tmp}" SHELL="${SHELL:-/bin/zsh}" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$APP"
