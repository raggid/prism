#!/usr/bin/env bash
# Exercise the virtual-display audio watchdog against a fake pactl:
# streams already on the session sink are left alone (pactl reports sinks by
# index), stray streams are routed once, and a stream that keeps leaving the
# session sink is given up on after PRISM_VIRTUAL_ROUTE_ATTEMPTS moves.
set -euo pipefail

SOURCE_DIR="${1:?source directory required}"
TEST_ROOT="$(mktemp -d)"
WATCHDOG_PID=""
cleanup_test_root() {
  local rc=$?

  [ -z "$WATCHDOG_PID" ] || kill "$WATCHDOG_PID" 2>/dev/null || true
  if [ "$rc" -ne 0 ] && [ -f "$TEST_ROOT/home/.local/state/prism-virtual.log" ]; then
    echo "virtual audio watchdog log:" >&2
    cat "$TEST_ROOT/home/.local/state/prism-virtual.log" >&2
  fi
  rm -rf "$TEST_ROOT"
  exit "$rc"
}
trap cleanup_test_root EXIT

export HOME="$TEST_ROOT/home"
export XDG_RUNTIME_DIR="$TEST_ROOT/runtime"
export PATH="$TEST_ROOT/bin:$PATH"
export FAKE="$TEST_ROOT/fake"
mkdir -p "$HOME/.config/prism" "$HOME/.local/state" "$XDG_RUNTIME_DIR" \
  "$TEST_ROOT/bin" "$FAKE"
echo 'audio_sink = prism-stream' >"$HOME/.config/prism/prism.conf"
touch "$XDG_RUNTIME_DIR/prism-capture-override"

# Sinks: "index name". Sink-inputs: "id sink_index has_pid sticky_index".
# A sticky input jumps back to sticky_index after every move (an app pinned
# to its own output); "-" means it stays where it is moved.
printf '%s\n' '52 alsa-physical' '60 prism-stream' >"$FAKE/sinks"
printf '%s\n' \
  '100 52 1 -' \
  '101 52 1 52' \
  '102 52 0 -' >"$FAKE/inputs"
echo alsa-physical >"$FAKE/default"
: >"$FAKE/modules"
: >"$FAKE/moves"

cat >"$TEST_ROOT/bin/pactl" <<'EOF'
#!/usr/bin/env bash
set -u
case "$*" in
  "get-default-sink") cat "$FAKE/default" ;;
  "set-default-sink "*) echo "$2" >"$FAKE/default" ;;
  "list short sinks") awk '{print $1 "\t" $2 "\tPipeWire"}' "$FAKE/sinks" ;;
  "list short modules") cat "$FAKE/modules" ;;
  "load-module module-null-sink "*)
    echo '200 prism-virtual' >>"$FAKE/sinks"
    echo '11 module-null-sink' >>"$FAKE/modules"
    echo 11 ;;
  "load-module module-loopback "*)
    echo '12 module-loopback' >>"$FAKE/modules"
    echo 12 ;;
  "unload-module "*)
    awk -v m="$2" '$1 != m' "$FAKE/modules" >"$FAKE/modules.new"
    mv "$FAKE/modules.new" "$FAKE/modules" ;;
  "suspend-sink "* | "suspend-source "*) ;;
  "list short sink-inputs") awk '{print $1}' "$FAKE/inputs" ;;
  "list sink-inputs")
    # Sticky streams return to their pinned sink before each listing.
    awk '$4 != "-" { $2 = $4 } { print }' "$FAKE/inputs" >"$FAKE/inputs.new"
    mv "$FAKE/inputs.new" "$FAKE/inputs"
    while read -r id sink pid _; do
      printf 'Sink Input #%s\n\tSink: %s\n\tProperties:\n' "$id" "$sink"
      [ "$pid" = 1 ] && printf '\t\tapplication.process.id = "4242"\n'
    done <"$FAKE/inputs" ;;
  "move-sink-input "*)
    index="$(awk -v n="$3" '$2 == n {print $1}' "$FAKE/sinks")"
    echo "$2" >>"$FAKE/moves"
    awk -v id="$2" -v s="$index" '$1 == id { $2 = s } { print }' \
      "$FAKE/inputs" >"$FAKE/inputs.new"
    mv "$FAKE/inputs.new" "$FAKE/inputs" ;;
  *) echo "unexpected pactl $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TEST_ROOT/bin/pactl"

PRISM_VIRTUAL_ROUTE_ATTEMPTS=3 PRISM_VIRTUAL_WATCHDOG_INTERVAL=0.05 \
  bash "$SOURCE_DIR/contrib/virtual-session/prism-virtual-audio.sh" alsa-physical &
WATCHDOG_PID=$!

# Let the watchdog run many cycles.
for _ in $(seq 1 100); do
  [ -f "$XDG_RUNTIME_DIR/prism-virtual-audio.state" ] && break
  sleep 0.05
done
[ -f "$XDG_RUNTIME_DIR/prism-virtual-audio.state" ]
sleep 1.5

rm -f "$XDG_RUNTIME_DIR/prism-capture-override"
wait "$WATCHDOG_PID"
WATCHDOG_PID=""

count_moves() { grep -cx "$1" "$FAKE/moves" || true; }

# Startup moves every input once; the watchdog must not re-move input 100
# after it reached the session sink, must stop fighting the sticky input 101
# after 3 attempts, and must ignore 102 (no process id).
[ "$(count_moves 100)" -eq 1 ] || { echo "stable stream re-moved: $(count_moves 100)" >&2; exit 1; }
[ "$(count_moves 101)" -eq 4 ] || { echo "sticky stream moves: $(count_moves 101), want 1+3" >&2; exit 1; }
[ "$(count_moves 102)" -eq 1 ] || { echo "pid-less stream moves: $(count_moves 102)" >&2; exit 1; }
grep -q 'sink-input 101 keeps leaving prism-virtual' "$HOME/.local/state/prism-virtual.log"
[ "$(cat "$FAKE/default")" = prism-virtual ]
[ ! -s "$FAKE/modules" ] || { echo "modules left loaded" >&2; exit 1; }
echo "virtual audio watchdog test passed"
