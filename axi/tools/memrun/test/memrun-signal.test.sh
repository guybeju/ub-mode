#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted scripts must reach memrun unexpanded.
# memrun-signal.test.sh - the cases where memrun gets a signal or stops a live scope.
#
# Usage: bash axi/tools/memrun/test/memrun-signal.test.sh [--live]
#
# Start without --live and read the log before a run with --live.
# Without --live (the default) it sends no signal and stops no scope: each case logs
# the signal and pid it would send, the guard logs the stop it would perform, every
# process ends on its own (bounded `sleep`s and a bounded --timeout), and the case
# checks the natural exit path. This mode also feeds the guard wrong stop targets and
# expects it to refuse each one, and feeds sample texts to the check of bash's notice.
# With --live it sends the signals and asserts that memrun forwards them to its own
# child, stops its own scope, only then releases its reservation, and exits 128+signal.
#
# Every signal goes through send_signal, which accepts only INT, TERM or HUP and
# only a pid this script recorded from $! that is still its own direct child.
# Every stop goes through systemctl-guard.sh, which accepts only the scope of the
# memrun this script recorded from $!, and only when all its processes are this test's.
# Uses the two test-only seams from README.md. The work directory is created
# under ${TMPDIR:-/tmp} and left in place for the caller to clean up.
set -euo pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MEMRUN=${TEST_DIR%/*}/memrun
# shellcheck source=systemctl-guard.sh
source "$TEST_DIR/systemctl-guard.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/memrun-signal-test.XXXXXX")
export MEMRUN_TEST_MEMINFO=$WORK/meminfo
export MEMRUN_TEST_LEDGER_DIR=$WORK/ledger
LEDGER=$MEMRUN_TEST_LEDGER_DIR/ledger
CHILD_SECONDS=10
WAIT_TIMEOUT=30
# A leftover ends by itself after this long: soon in a dry run, and in a live run
# well after the LIVE_LIMIT_SECONDS in which memrun must have stopped it.
LEFTOVER_SECONDS=12
LIVE_LIMIT_SECONDS=25

LIVE=0
MODE=log
case "${1:-}" in
  --live) LIVE=1; MODE=live; LEFTOVER_SECONDS=60 ;;
  "") ;;
  *) printf 'usage: memrun-signal.test.sh [--live]\n' >&2; exit 64 ;;
esac

GIB=$((1024 * 1024))
FAILURES=0
CASE=
RECORDED_PIDS=()

# The command of the leftover cases. It starts a grandchild in a session of its own,
# which writes its pid to $1 and sleeps $2 seconds. $3 is `obey`, or `ignore` to have
# both ignore the three signals. $4 is `wait`, or `leave` to exit 5 without waiting.
# The command writes its own pid to $1.command first.
LEFTOVER_COMMAND='
  echo "$$" >"$1.command"
  [ "$3" = obey ] || trap "" INT TERM HUP
  setsid bash -c "echo \"\$\$\" >\"\$1\"; exec sleep \"\$2\"" _ "$1" "$2" &
  [ "$4" = leave ] || { wait; exit 0; }
  until [ -s "$1" ]; do sleep 0.1; done
  exit 5'

log() {
  printf '[%s] %s\n' "$CASE" "$*"
}

fail() {
  printf 'FAIL [%s]: %s\n' "$CASE" "$*"
  FAILURES=$((FAILURES + 1))
}

start_case() {
  CASE=$1
  : >"$GUARD_LOG"
  : >"$LEDGER"
  : >"$WORK/child.pid"
  : >"$WORK/child.pid.command"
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
  proc_field "$1" 1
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

start_memrun() {
  start_guarded --test-seams "$@" >"$WORK/memrun.out" 2>>"$WORK/memrun.err"
  record_pid "$MEMRUN_PID"
  CASE_START=$SECONDS
}

# Waits for memrun. While it runs, its reservation must not go before pid $1 does.
# Sets RC.
wait_memrun() {
  local pid=${1:-}
  while [ -n "$pid" ] && [ "$(parent_of "$MEMRUN_PID")" = "$$" ]; do
    if [ ! -s "$LEDGER" ] && runs "$pid"; then
      fail "the reservation was released while pid $pid still ran"
      break
    fi
    sleep 0.1
  done
  RC=0
  wait "$MEMRUN_PID" || RC=$?
}

# Shows what the guard logged and checks it: a live run must not ask for a wrong
# stop, and a dry run whose command ends without leftovers must not ask for any.
check_guard_log() {
  sed 's/^/  guard: /' "$GUARD_LOG"
  if [ "$LIVE" = 1 ]; then
    ! grep -q REFUSED "$GUARD_LOG" || fail "the guard refused a call of memrun"
  else
    [ ! -s "$GUARD_LOG" ] || fail "memrun asked for a stop on the natural path"
  fi
}

# True when file $1 holds one line and nothing else: the notice that memrun's bash prints
# in the C locale when SIGKILL has ended its child, pid $2. bash pads the pid and the
# state with spaces, and prints the command on one line as the script spells it.
only_killed_notice() {
  local lines rest pattern
  mapfile -t lines <"$1"
  [ "${#lines[@]}" = 1 ] || return 1
  rest=${lines[0]#"$MEMRUN: line "}
  [ "$rest" != "${lines[0]}" ] || return 1
  [[ $2 =~ ^[1-9][0-9]*$ ]] || return 1
  pattern="^[0-9]+: +$2 +Killed +\\( trap - INT QUIT; .* -- \"\\\$\\{CMD\\[@\\]\\}\" \\)\$"
  [[ $rest =~ $pattern && $rest != *": line "* ]]
}

# Checks the end of a run that got signal number $1. $2 is the pid of a command that
# SIGKILL had to end, if any.
check_signalled_end() {
  if [ "$LIVE" = 1 ]; then
    [ "$RC" = $((128 + $1)) ] || fail "memrun exited $RC, expected $((128 + $1))"
    check_stopped_in_time "${2:-}"
  else
    [ "$RC" = 0 ] || fail "memrun exited $RC on the natural path; $(cat "$WORK/memrun.err")"
  fi
  [ ! -s "$LEDGER" ] || fail "ledger still holds: $(cat "$LEDGER")"
  check_guard_log
}

# $1 is the pid whose `Killed` notice must be on stderr; without it stderr must be empty.
check_stopped_in_time() {
  local killed=${1:-} state
  [ $((SECONDS - CASE_START)) -lt "$LIVE_LIMIT_SECONDS" ] ||
    fail "memrun took $((SECONDS - CASE_START)) s to end"
  if [ -n "$killed" ]; then
    only_killed_notice "$WORK/memrun.err" "$killed" ||
      fail "expected only the Killed notice for pid $killed, saw: $(cat "$WORK/memrun.err")"
  else
    [ ! -s "$WORK/memrun.err" ] || fail "unexpected stderr: $(cat "$WORK/memrun.err")"
  fi
  state=$(systemctl --user show -p ActiveState --value "$EXPECTED_UNIT")
  [ "$state" = inactive ] || fail "$EXPECTED_UNIT is $state after memrun has returned"
}

running_case() {
  local name=$1 number=$2 child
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
  wait_memrun "$child"
  [ ! -e "/proc/$child" ] || fail "command pid $child outlived memrun"
  check_signalled_end "$number"
}

# $3 is `obey` or `ignore`; $4 is the number of signals to send, 2 s apart.
leftover_case() {
  local name=$1 number=$2 temper=$3 signals=$4 left killed=
  start_case "$signals x SIG$name, setsid grandchild that would $temper it"
  write_meminfo $((32 * GIB)) $((8 * GIB))
  if [ "$temper" = ignore ]; then
    # The notice about the killed command is translated otherwise.
    local -x LC_ALL=C
  fi
  start_memrun 1G --label left -- bash -c "$LEFTOVER_COMMAND" _ \
    "$WORK/child.pid" "$LEFTOVER_SECONDS" "$temper" wait
  if ! wait_for '[ -s "$WORK/child.pid" ]'; then
    wait "$MEMRUN_PID" || true
    return 0
  fi
  left=$(cat "$WORK/child.pid")
  if [ "$temper" = ignore ]; then
    # memrun's child becomes systemd-run and then the command, all with the same pid.
    killed=$(cat "$WORK/child.pid.command")
    [ "$(parent_of "$killed")" = "$MEMRUN_PID" ] ||
      fail "command pid $killed is not the child of memrun pid $MEMRUN_PID"
  fi
  send_signal "$name" "$MEMRUN_PID"
  if [ "$signals" = 2 ]; then
    sleep 2
    if [ "$(parent_of "$MEMRUN_PID")" = "$$" ]; then
      send_signal "$name" "$MEMRUN_PID"
    else
      fail "memrun ended before the second signal"
    fi
  fi
  wait_memrun "$left"
  ! runs "$left" || fail "grandchild pid $left outlived memrun"
  check_signalled_end "$number" "$killed"
}

# systemd-run is held back for 2 s and ignores the forwarded signal meanwhile, so the
# signal reaches memrun before systemd knows the scope.
early_signal_case() {
  start_case "SIGTERM before the scope exists"
  write_meminfo $((32 * GIB)) $((8 * GIB))
  mkdir -p "$WORK/slow"
  printf '#!/usr/bin/env bash\ntrap "" TERM\ntouch %q\nsleep 2\ntrap - TERM\nexec %q "$@"\n' \
    "$WORK/slow/started" "$(command -v systemd-run)" >"$WORK/slow/systemd-run"
  chmod +x "$WORK/slow/systemd-run"
  PATH=$WORK/slow:$PATH start_memrun 1G --label early -- sleep "$LEFTOVER_SECONDS"
  if ! wait_for '[ -e "$WORK/slow/started" ]'; then
    wait "$MEMRUN_PID" || true
    return 0
  fi
  send_signal TERM "$MEMRUN_PID"
  wait_memrun
  check_signalled_end 15
}

# No signal is sent here: memrun itself stops the scope, so a dry run only logs that.
normal_end_case() {
  local left
  start_case "normal end with a setsid grandchild left behind"
  write_meminfo $((32 * GIB)) $((8 * GIB))
  start_memrun 1G --label left -- bash -c "$LEFTOVER_COMMAND" _ \
    "$WORK/child.pid" "$LEFTOVER_SECONDS" obey leave
  if [ "$LIVE" = 1 ]; then
    wait_for '[ -s "$WORK/child.pid" ]' || true
    wait_memrun "$(cat "$WORK/child.pid")"
  else
    wait_memrun
  fi
  left=$(cat "$WORK/child.pid")
  [ "$RC" = 5 ] || fail "memrun exited $RC, expected the command's own 5"
  [ ! -s "$LEDGER" ] || fail "ledger still holds: $(cat "$LEDGER")"
  if [ "$LIVE" = 1 ]; then
    ! runs "$left" || fail "grandchild pid $left outlived memrun"
    grep -qxF "STOP $EXPECTED_UNIT" "$GUARD_LOG" || fail "memrun did not stop $EXPECTED_UNIT"
    check_stopped_in_time
    check_guard_log
    return 0
  fi
  sed 's/^/  guard: /' "$GUARD_LOG"
  grep -qxF "LOG ONLY, would stop $EXPECTED_UNIT" "$GUARD_LOG" ||
    fail "memrun did not ask to stop $EXPECTED_UNIT"
  [ "$(cat "$WORK/memrun.err")" = \
    "memrun: scope $EXPECTED_UNIT is still active after its stop" ] ||
    fail "expected one line naming $EXPECTED_UNIT, saw: $(cat "$WORK/memrun.err")"
  wait_for '! runs "$(cat "$WORK/child.pid")"' || true
}

# Calls the guard as memrun would, with the arguments after $2 as the units to stop.
# $1 names the file with the expected unit, $2 the reason the guard must give.
refuse_case() {
  local expected_file=$1 reason=$2 rc=0
  shift 2
  : >"$GUARD_LOG"
  GUARD_EXPECTED_FILE=$expected_file "$GUARD_BIN/systemctl" --user stop "$@" || rc=$?
  log "$(cat "$GUARD_LOG")"
  [ "$rc" = "$GUARD_RC_REFUSED" ] || fail "the guard exited $rc for: ${*@Q}"
  grep -qF "REFUSED ($reason" "$GUARD_LOG" || fail "the guard did not refuse: ${*@Q}"
}

# Dry run only. The expected unit is well formed but names this script, so no such
# scope exists.
guard_cases() {
  local start unit other
  start_case "the guard refuses wrong targets"
  start=$(proc_field "$$" 19)
  unit=memrun-$$-$start.scope
  printf '%s\n' "$unit" >"$WORK/expected"
  for other in "" '*' 'memrun-*' "memrun-$PPID-$start.scope" app.slice user@1000.service; do
    refuse_case "$WORK/expected" "expected $unit" "$other"
  done
  refuse_case "$WORK/expected" "not exactly one unit" "$unit" app.slice
  refuse_case "$WORK/missing" "no expected unit" "$unit"
}

# Prints a notice as bash formats it: line number $1, pid $2, state $3.
sample_notice() {
  printf '%s: line %s: %5d %-24s%s\n' "$MEMRUN" "$1" "$2" "$3" \
    '( trap - INT QUIT; exec {LOCK_FD}>&-; exec systemd-run --user -- "${CMD[@]}" )'
}

# Feeds text $3 to the check for the notice about pid 123; $1 is `accept` or `refuse`,
# $2 says what the text is.
notice_case() {
  local verdict=refuse
  printf '%s' "$3" >"$WORK/notice"
  ! only_killed_notice "$WORK/notice" 123 || verdict=accept
  log "$verdict: $2"
  [ "$verdict" = "$1" ] || fail "the notice check should $1: $2"
}

# Dry run only. Nothing is killed there, so this is where the check itself is tested.
notice_cases() {
  local nl=$'\n' good
  start_case "the check accepts only bash's notice about the killed command"
  good=$(sample_notice 252 123 Killed)
  notice_case accept "the notice" "$good$nl"
  notice_case accept "the notice from another line" "$(sample_notice 7 123 Killed)$nl"
  notice_case refuse "no notice" ""
  notice_case refuse "two notices" "$good$nl$good$nl"
  notice_case refuse "two notices on one line" "$good$good$nl"
  notice_case refuse "a longer pid" "$(sample_notice 252 1234 Killed)$nl"
  notice_case refuse "a pid that ends the same" "$(sample_notice 252 9123 Killed)$nl"
  notice_case refuse "state Terminated" "$(sample_notice 252 123 Terminated)$nl"
  notice_case refuse "state Hangup" "$(sample_notice 252 123 Hangup)$nl"
  notice_case refuse "a message before the notice" "memrun: other$nl$good$nl"
  notice_case refuse "a message after the notice" "$good${nl}memrun: other$nl"
  notice_case refuse "a message on the same line" "$good memrun: other$nl"
  notice_case refuse "an empty line after the notice" "$good$nl$nl"
  notice_case refuse "only another message" "memrun: other$nl"
  notice_case refuse "a notice from another program" "other${good#"$MEMRUN"}$nl"
}

waiting_case() {
  start_case "SIGTERM while waiting for admission"
  write_meminfo $((32 * GIB)) $((5 * GIB / 2))
  start_memrun 1G --label sig-wait --timeout "$WAIT_TIMEOUT" -- touch "$WORK/admitted"
  if ! wait_for 'grep -q "waiting for 1G for sig-wait" "$WORK/memrun.err"'; then
    wait "$MEMRUN_PID" || true
    return 0
  fi
  send_signal TERM "$MEMRUN_PID"
  [ "$LIVE" = 1 ] || write_meminfo $((32 * GIB)) $((8 * GIB))
  wait_memrun
  if [ "$LIVE" = 1 ]; then
    [ "$RC" = 143 ] || fail "memrun exited $RC, expected 143"
    [ ! -e "$WORK/admitted" ] || fail "the command ran after SIGTERM"
  else
    [ "$RC" = 0 ] || fail "memrun exited $RC on the natural path; $(cat "$WORK/memrun.err")"
  fi
  [ ! -s "$LEDGER" ] || fail "ledger still holds: $(cat "$LEDGER")"
  check_guard_log
}

mkdir -p "$MEMRUN_TEST_LEDGER_DIR"
setup_guard "$WORK" "$MODE"
if [ "$LIVE" = 0 ]; then
  guard_cases
  notice_cases
fi
running_case TERM 15
running_case INT 2
running_case HUP 1
waiting_case
leftover_case TERM 15 obey 1
leftover_case INT 2 obey 1
leftover_case HUP 1 obey 1
leftover_case TERM 15 ignore 1
leftover_case TERM 15 ignore 2
early_signal_case
normal_end_case

mode=dry-run
[ "$LIVE" = 0 ] || mode=live
if [ "$FAILURES" -gt 0 ]; then
  printf '%s failure(s) (%s); work directory %s\n' "$FAILURES" "$mode" "$WORK"
  exit 1
fi
printf 'ok: memrun-signal.test.sh passed (%s); work directory %s\n' "$mode" "$WORK"
