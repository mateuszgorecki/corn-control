#!/usr/bin/env bash
# Live test of the Linux window `corn-control`, headless in a throwaway container of the GTK Swift image
# (`Linux/gtk.Dockerfile`): an X server (Xvfb, 1366×768), a session bus with the AT-SPI bus, a dev daemon, and the
# real window driven over AT-SPI with real key presses and clicks (xdotool). `Linux/window-test.py` checks:
#
#   - create a block, edit it, lock it with random text, be refused, unlock it by typing, lock it again, delete it,
#     each step checked with `cornctl`, not only in the window
#   - every paste route into the challenge field is refused (Ctrl+V, Shift+Insert, middle click, the context menu,
#     drag and drop) while key presses, Polish letters included, are typed
#   - an open editor keeps its draft: typed for longer than two refreshes while `cornctl` locks the block, through
#     the banner's "Unlock…" and "Lock again", with the focus and the text cursor back where they were after each
#     lock flip; while a save is on its way the form takes no input; Cancel and Escape ask before discarding
#   - the window says when the daemon is gone and recovers by itself when it is back; it says the agent isn't
#     reporting; a second launch raises the first; Ctrl+N and Escape work; closing the window (Ctrl+W) with an
#     editor's changes unsaved asks as Cancel does, and closing it ends the process
#   - Filters: create, edit, lock, be refused, unlock, switch off and delete a filter, each step checked with `cornctl`
#   - the not-a-browser list: add a typed entry and an installed app (stored as its executable), remove both
#   - the main menu's Import Configuration…: a file from a Mac is refused over a locked block, and into an empty daemon it
#     is summed up, imported and its app rule given an app of this computer; Browsers…: the start switch of an unreadable
#     browser goes into the user's file and out again; Uninstall…: refused, waiting, cancelled, done, set up again
#   - a segment time field keeps the focus through a lock flip; Ctrl+1, Ctrl+2 and Ctrl+3 switch the sections
#   - Statistics of synthetic numbers (a seeded `stats.json`) show the expected values, as text to AT-SPI too
#   - screenshots at 1366×768, light and dark, each from a window opened anew: the lists, the editors, the unlock
#     dialog and the statistics (synthetic blocks, filters and numbers)
#   - afterwards every signal the window connected is checked against the GIR data (`Linux/check-signals.py`): each
#     helper's callback must take the signal's arguments and return its value, and every connection in the sources
#     must have been made
#
#   Linux/window-test.sh [--no-build] [--shots DIR] [--flips N]
#
# `--flips N` runs only the editor's live lock-flip step, N times on a seeded locked block, and prints each round's
# result and how often the window had to put the focus back after a rebuild (its `focus:` notes).
#
# Needs Docker and the image `corn-control-swift:6.4-gtk` (or CORN_SWIFT_IMAGE). The container is removed afterwards;
# screenshots go to DIR (default: none are kept).
set -euo pipefail

if [ "${1:-}" != "--inside" ]; then
  image=${CORN_SWIFT_IMAGE:-corn-control-swift:6.4-gtk}
  top=$(git -C "$(dirname "$(readlink -f "$0")")" rev-parse --show-toplevel)
  name=corn-control-window-$$
  build=1
  shots=
  flips=
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-build) build=0 ;;
      --shots) shots=$(readlink -f "$2"); shift ;;
      --flips) flips=$2; shift ;;
      *) echo "usage: Linux/window-test.sh [--no-build] [--shots DIR] [--flips N]" >&2; exit 2 ;;
    esac
    shift
  done
  swift() {
    docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -e CORN_GTK=1 -v "$top:$top" \
      -w "$top/CornCore" "$image" swift "$@"
  }
  if [ $build = 1 ]; then
    for product in corn-controld cornctl corn-control; do swift build --product $product; done
  fi
  bin=$(swift build --show-bin-path)
  case "$bin" in "$top"/*) ;; *) echo "window-test: unexpected build folder $bin" >&2; exit 1 ;; esac
  mounts=(-v "$top:/src:ro")
  if [ -n "$shots" ]; then mkdir -p "$shots"; mounts+=(-v "$shots:/shots"); fi
  trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
  docker run --rm --init --name "$name" "${mounts[@]}" -e "BIN=/src${bin#"$top"}" -e "HOST_UID=$(id -u)" -e "FLIPS=$flips" \
    "$image" bash /src/Linux/window-test.sh --inside
  exit
fi

# Inside the container, as root: an ordinary user runs everything (the session bus wants one in the password file).
useradd -m -u "${HOST_UID:-1000}" -o tester
chown tester /shots 2>/dev/null || true
# Programs that only wait (a shell), where Arch's packages put Chromium's and Ardia's own.
for browser in chromium ardia; do install -D "$(readlink -f /bin/sh)" "/usr/lib/$browser/$browser"; done
exec setpriv --reuid=tester --regid=tester --init-groups -- env HOME=/home/tester BIN="$BIN" FLIPS="${FLIPS:-}" bash -c '
set -euo pipefail
cd /home/tester
export DISPLAY=:9 GDK_BACKEND=x11 GSETTINGS_BACKEND=memory LANG=C.UTF-8
Xvfb :9 -screen 0 1366x768x24 -nolisten tcp >/tmp/xvfb.log 2>&1 &
for _ in $(seq 50); do [ -S /tmp/.X11-unix/X9 ] && break; sleep 0.1; done
setxkbmap pl  # the Polish keyboard map: Polish letters are typed as keys, not pasted
eval "$(dbus-launch --sh-syntax)"
export DBUS_SESSION_BUS_ADDRESS
/usr/libexec/at-spi-bus-launcher --launch-immediately >/tmp/atspi.log 2>&1 &
sleep 1
export CORN_SIGNAL_LOG=/tmp/signals.log
if [ -n "$FLIPS" ]; then exec python3 -I /src/Linux/window-test.py; fi
python3 -I /src/Linux/window-test.py
exec python3 -I /src/Linux/check-signals.py /tmp/signals.log /usr/share/gir-1.0 /src/CornCore/Sources/corn-control
'
