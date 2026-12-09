#!/bin/bash
# Regression test: an Inhibit answer from gnome-session's session manager that
# arrives late must not leave an inhibitor registered.
#
# The session manager registers the inhibitor when it handles the call, and
# only the cookie in the answer lets the daemon release it again. A daemon that
# stops waiting for the answer leaves the inhibitor behind, and the session
# never goes idle again until logout.
#
# A private session bus runs tests/slow-session-manager.py, which answers
# Inhibit after DELAY seconds, and a private sound server has a null sink to
# play to. Scenarios:
#   prompt   answered at once: one inhibitor while audio plays, none after,
#            and the line printed when audio starts is IDLE INHIBITED
#   playing  answered after DELAY while audio still plays: the daemon holds
#            that inhibitor and releases it when audio stops
#   stopped  audio stops before the answer: the inhibitor is released as soon
#            as the answer arrives
# The daemon must not keep the CPU busy while an answer is outstanding.
#
# Needs dbus-daemon, python3 with PyGObject, pacat, pactl and PulseAudio or
# PipeWire with pipewire-pulse and WirePlumber; otherwise it is skipped
# (exit 77).
#
# Usage: late-inhibit-reply.sh /path/to/sway-audio-idle-inhibit
# Environment: DELAY (seconds, default 4; the daemon stops waiting after 3).

set -u
BIN=${1:?usage: $0 /path/to/sway-audio-idle-inhibit}
DELAY=${DELAY:-4}
MANAGER=$(dirname "$0")/slow-session-manager.py

skip() { echo "SKIP: $*"; exit 77; }
command -v dbus-daemon >/dev/null || skip "dbus-daemon not installed"
command -v pacat >/dev/null || skip "pacat not installed"
command -v pactl >/dev/null || skip "pactl not installed"
python3 -c 'from gi.repository import Gio' 2>/dev/null ||
	skip "python3 with PyGObject (Gio) not installed"
if command -v pulseaudio >/dev/null; then
	SERVER=pulseaudio
elif command -v pipewire-pulse >/dev/null && command -v wireplumber >/dev/null; then
	SERVER=pipewire
else
	skip "neither pulseaudio nor pipewire-pulse installed"
fi

DIR=$(mktemp -d "${TMPDIR:-/tmp}/saii-test.XXXXXX") || exit 1
PIDS=()
cleanup() {
	for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done
	for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null; done
	rm -rf "$DIR"
}
trap cleanup EXIT

# Private buses and sound server: own runtime and state dirs, no autospawn.
mkdir -p "$DIR/run/pulse" "$DIR/home" && chmod 700 "$DIR/run" "$DIR/run/pulse"
export XDG_RUNTIME_DIR=$DIR/run HOME=$DIR/home PULSE_RUNTIME_PATH=$DIR/run/pulse
export XDG_CONFIG_HOME=$DIR/home XDG_STATE_HOME=$DIR/home
export PULSE_STATE_PATH=$DIR/home PULSE_CONFIG_PATH=$DIR/home
printf 'autospawn = no\n' >"$DIR/client.conf"
export PULSE_CLIENTCONFIG=$DIR/client.conf
unset PULSE_SERVER PIPEWIRE_REMOTE
# No logind: the daemon's fallback fails at once and can't hide a leak.
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=$DIR/run/no-system-bus
dbus-daemon --session --address="unix:path=$DIR/run/bus" --nofork --nopidfile >"$DIR/dbus.log" 2>&1 &
PIDS+=($!)
export DBUS_SESSION_BUS_ADDRESS=unix:path=$DIR/run/bus
if [ "$SERVER" = pipewire ]; then
	pipewire >"$DIR/pipewire.log" 2>&1 &
	PIDS+=($!)
	for _ in $(seq 50); do [ -S "$DIR/run/pipewire-0" ] && break; sleep 0.1; done
	wireplumber >"$DIR/wireplumber.log" 2>&1 &
	PIDS+=($!)
	pipewire-pulse >"$DIR/pipewire-pulse.log" 2>&1 &
	PIDS+=($!)
else
	pulseaudio -n --daemonize=no --exit-idle-time=-1 --use-pid-file=no \
		--disable-shm=yes --enable-memfd=no --system=no \
		--load="module-native-protocol-unix socket=$DIR/run/pulse/native auth-anonymous=1" \
		--load="module-null-sink sink_name=nul" >"$DIR/pulseaudio.log" 2>&1 &
	PIDS+=($!)
fi
export PULSE_SERVER=unix:$DIR/run/pulse/native
for _ in $(seq 100); do
	pactl info >/dev/null 2>&1 && break
	sleep 0.1
done
pactl info >/dev/null 2>&1 || { cat "$DIR"/*.log; skip "$SERVER did not start"; }
if [ "$SERVER" = pipewire ]; then
	pactl load-module module-null-sink sink_name=nul >/dev/null || { echo "FAIL: no null sink"; exit 1; }
	for _ in $(seq 50); do pactl list short sinks | grep -qw nul && break; sleep 0.1; done
fi
echo "server: $(pactl info | sed -n 's/^Server Name: //p')"

FAILED=0
fail() {
	echo "FAIL [$SCENARIO]: $*"
	echo "--- daemon output:"; cat "$DIR/$SCENARIO.out"
	echo "--- daemon errors:"; cat "$DIR/$SCENARIO.err"
	FAILED=1
}

# Fields of the session manager's state: received, answered, registered.
state() { cut -d' ' -f"$1" "$DIR/$SCENARIO.state" 2>/dev/null; }
# wait_for SECONDS COMMAND...: true once COMMAND succeeds within SECONDS.
wait_for() {
	local tenths=$(($1 * 10))
	shift
	for _ in $(seq "$tenths"); do
		"$@" && return 0
		sleep 0.1
	done
	"$@"
}
is() { [ "$(state "$1")" = "$2" ]; }
last_line() { [ "$(tail -n 1 "$DIR/$SCENARIO.out")" = "$1" ]; }
cpu_ticks() { awk '{ print $14 + $15 }' "/proc/$DAEMON/stat"; }

# start SCENARIO DELAY: a session manager answering after DELAY, and a daemon.
start() {
	SCENARIO=$1
	python3 "$MANAGER" "$2" "$DIR/$SCENARIO.state" >"$DIR/$SCENARIO.manager.log" 2>&1 &
	MANAGER_PID=$!
	PIDS+=($!)
	DAEMON=
	if ! wait_for 10 test -s "$DIR/$SCENARIO.state"; then
		fail "session manager did not start"
		stop
		return 1
	fi
	"$BIN" >"$DIR/$SCENARIO.out" 2>"$DIR/$SCENARIO.err" &
	DAEMON=$!
	PIDS+=($!)
	if ! wait_for 10 last_line "NOT IDLE INHIBITED"; then
		fail "daemon did not start"
		stop
		return 1
	fi
}
stop() {
	kill ${DAEMON:+"$DAEMON"} "$MANAGER_PID" 2>/dev/null
	wait ${DAEMON:+"$DAEMON"} "$MANAGER_PID" 2>/dev/null
}
play() {
	pacat --playback --raw -d nul </dev/zero &
	PLAYER=$!
	PIDS+=($!)
}
quiet() {
	kill "$PLAYER"
	wait "$PLAYER" 2>/dev/null
}

if start prompt 0; then
	play
	wait_for 10 is 3 1 || fail "no inhibitor while audio plays"
	wait_for 5 last_line "IDLE INHIBITED" || fail "not reported as inhibited"
	line=$(sed -n 2p "$DIR/$SCENARIO.out")
	[ "$line" = "IDLE INHIBITED" ] || fail "printed '$line' when audio started"
	quiet
	wait_for 5 is 3 0 || fail "inhibitor left registered after audio stopped"
	wait_for 5 last_line "NOT IDLE INHIBITED" || fail "not reported as not inhibited"
	[ "$(state 1)" = 1 ] || fail "$(state 1) Inhibit calls for one stream"
	stop
fi

if start playing "$DELAY"; then
	ticks=$(cpu_ticks)
	play
	wait_for 10 is 1 1 || fail "Inhibit not called"
	wait_for $((DELAY + 5)) is 2 1 || fail "Inhibit not answered"
	sleep 1
	is 3 1 || fail "$(state 3) inhibitors registered while audio plays, want 1"
	used=$(($(cpu_ticks) - ticks))
	[ "$used" -lt 50 ] || fail "daemon used $used CPU ticks while waiting for the answer"
	quiet
	wait_for 5 is 3 0 || fail "inhibitor left registered after audio stopped"
	wait_for 5 last_line "NOT IDLE INHIBITED" || fail "not reported as not inhibited"
	stop
fi

if start stopped "$DELAY"; then
	play
	wait_for 10 is 1 1 || fail "Inhibit not called"
	quiet
	wait_for 5 last_line "NOT IDLE INHIBITED" || fail "not reported as not inhibited"
	wait_for $((DELAY + 5)) is 2 1 || fail "Inhibit not answered"
	wait_for 3 is 3 0 || fail "late inhibitor left registered after audio stopped"
	stop
fi

[ "$FAILED" -eq 0 ] || exit 1
echo PASS
