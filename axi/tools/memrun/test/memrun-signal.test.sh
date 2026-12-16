#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted scripts must reach memrun unexpanded.
# memrun-signal.test.sh - memrun's release-on-signal cases.
#
# Usage: bash axi/tools/memrun/test/memrun-signal.test.sh [--live]
#
# Start without --live and read the log before a run with --live.
# Without --live (the default) it sends no signal at all: each
# case logs the signal and pid it would send, then lets every process end on its
# own (bounded `sleep`s and a bounded --timeout), and checks the natural exit path.
# With --live it sends the signals and asserts memrun forwards them to its own
# child, releases its reservation, and exits 128+signal.
#
# Every signal goes through send_signal, which accepts only INT, TERM or HUP and
# only a pid this script recorded from $! that is still its own direct child.
# Uses the two test-only seams from README.md. The work directory is created
# under ${TMPDIR:-/tmp} and left in place for the caller to clean up.
set -euo pipefail

MEMRUN=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/memrun
WORK=$(mktemp -d "${TMPDIR:-/tmp}/memrun-signal-test.XXXXXX")
export MEMRUN_TEST_MEMINFO=$WORK/meminfo
export MEMRUN_TEST_LEDGER_DIR=$WORK/ledger
LEDGER=$MEMRUN_TEST_LEDGER_DIR/ledger
CHILD_SECONDS=10
WAIT_TIMEOUT=30

LIVE=0
case "${1:-}" in
  --live) LIVE=1 ;;
  "") ;;
  *) printf 'usage: memrun-signal.test.sh [--live]\n' >&2; exit 64 ;;
esac

GIB=$((1024 * 1024))
FAILURES=0
CASE=
RECORDED_PIDS=()

log() {
  printf '[%s] %s\n' "$CASE" "$*"
}

fail() {
  printf 'FAIL [%s]: %s\n' "$CASE" "$*"
  FAILURES=$((FAILURES + 1))
}

start_case() {
  CASE=$1
  : >"$LEDGER"
  : >"$WORK/child.pid"
  : >"$WORK/memrun.err"
}

write_meminfo() {
  printf 'MemTotal:       %s kB\nMemFree:        1024 kB\nMemAvailable:   %s kB\n' \
    "$1" "$2" >"$MEMRUN_TEST_MEMINFO.new"
  mv -f -- "$MEMRUN_TEST_MEMINFO.new" "$MEMRUN_TEST_MEMINFO"
}

wait_for() {
  local tries=0
  until eval "$1"; do
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || { fail "timed out waiting for: $1"; return 1; }
    sleep 0.1
  done
}

# Call as `record_pid "$!"` right after starting a background process.
record_pid() {
  RECORDED_PIDS+=("$1")
}

parent_of() {
  local stat fields
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
  read -ra fields <<<"${stat##*) }"
  printf '%s\n' "${fields[1]:-}"
}

# The only place this script sends a signal.
send_signal() {
  local name=$1 pid=$2 recorded=0 candidate
  case "$name" in
    INT|TERM|HUP) ;;
    *) printf 'send_signal: refusing signal %s\n' "$name" >&2; exit 70 ;;
  esac
  [[ $pid =~ ^[1-9][0-9]*$ ]] || { printf 'send_signal: refusing pid %s\n' "$pid" >&2; exit 70; }
  for candidate in "${RECORDED_PIDS[@]}"; do
    [ "$candidate" != "$pid" ] || recorded=1
  done
  [ "$recorded" = 1 ] ||
    { printf 'send_signal: refusing pid %s: not recorded from $!\n' "$pid" >&2; exit 70; }
  [ "$(parent_of "$pid")" = "$$" ] ||
    { printf 'send_signal: refusing pid %s: not a child of %s\n' "$pid" "$$" >&2; exit 70; }
  if [ "$LIVE" = 1 ]; then
    log "sending SIG$name to memrun pid $pid"
    kill -s "$name" "$pid"
  else
    log "dry run: would send SIG$name to memrun pid $pid"
  fi
}

# Starts memrun with INT at its default disposition (a plain `&` would ignore it).
start_memrun() {
  (
    trap - INT QUIT
    exec "$MEMRUN" "$@" 2>>"$WORK/memrun.err"
  ) &
  MEMRUN_PID=$!
  record_pid "$MEMRUN_PID"
}

running_case() {
  local name=$1 number=$2 rc=0 child
  start_case "SIG$name while the command runs"
  write_meminfo $((32 * GIB)) $((8 * GIB))
  start_memrun 1G --label "sig-$name" -- \
    bash -c 'echo "$$" >"$1"; exec sleep "$2"' _ "$WORK/child.pid" "$CHILD_SECONDS"
  if ! wait_for '[ -s "$WORK/child.pid" ] && grep -q "	sig-$name$" "$LEDGER"'; then
    wait "$MEMRUN_PID" || true
    return 0
  fi
  child=$(cat "$WORK/child.pid")
  send_signal "$name" "$MEMRUN_PID"
  wait "$MEMRUN_PID" || rc=$?
  if [ "$LIVE" = 1 ]; then
    [ "$rc" = $((128 + number)) ] || fail "memrun exited $rc, expected $((128 + number))"
  else
    [ "$rc" = 0 ] || fail "memrun exited $rc on the natural path; $(cat "$WORK/memrun.err")"
  fi
  [ ! -e "/proc/$child" ] || fail "command pid $child outlived memrun"
  [ ! -s "$LEDGER" ] || fail "ledger still holds: $(cat "$LEDGER")"
}

waiting_case() {
  local rc=0
  start_case "SIGTERM while waiting for admission"
  write_meminfo $((32 * GIB)) $((5 * GIB / 2))
  start_memrun 1G --label sig-wait --timeout "$WAIT_TIMEOUT" -- touch "$WORK/admitted"
  if ! wait_for 'grep -q "waiting for 1G for sig-wait" "$WORK/memrun.err"'; then
    wait "$MEMRUN_PID" || true
    return 0
  fi
  send_signal TERM "$MEMRUN_PID"
  [ "$LIVE" = 1 ] || write_meminfo $((32 * GIB)) $((8 * GIB))
  wait "$MEMRUN_PID" || rc=$?
  if [ "$LIVE" = 1 ]; then
    [ "$rc" = 143 ] || fail "memrun exited $rc, expected 143"
    [ ! -e "$WORK/admitted" ] || fail "the command ran after SIGTERM"
  else
    [ "$rc" = 0 ] || fail "memrun exited $rc on the natural path; $(cat "$WORK/memrun.err")"
  fi
  [ ! -s "$LEDGER" ] || fail "ledger still holds: $(cat "$LEDGER")"
}

mkdir -p "$MEMRUN_TEST_LEDGER_DIR"
running_case TERM 15
running_case INT 2
running_case HUP 1
waiting_case

mode=dry-run
[ "$LIVE" = 0 ] || mode=live
if [ "$FAILURES" -gt 0 ]; then
  printf '%s failure(s) (%s); work directory %s\n' "$FAILURES" "$mode" "$WORK"
  exit 1
fi
printf 'ok: memrun-signal.test.sh passed (%s); work directory %s\n' "$mode" "$WORK"
