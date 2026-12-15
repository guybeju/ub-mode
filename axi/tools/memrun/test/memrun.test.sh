#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted scripts and literals must reach memrun unexpanded.
# memrun.test.sh - memrun behavior that needs no signals: admission arithmetic,
# waiting, --timeout, release on exit and crash, usage errors, and the real cap.
#
# Usage: bash axi/tools/memrun/test/memrun.test.sh
# Uses the two test-only seams from README.md (a fake meminfo file and a scratch
# ledger directory). Its work directory is created under ${TMPDIR:-/tmp} and is
# left in place for the caller to clean up; the path is printed at the end.
# The two cap cases each start one real `systemd-run --user --scope` capped at
# 32M whose command allocates at most about 96M.
set -euo pipefail

MEMRUN=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/memrun
WORK=$(mktemp -d "${TMPDIR:-/tmp}/memrun-test.XXXXXX")
export MEMRUN_TEST_MEMINFO=$WORK/meminfo
export MEMRUN_TEST_LEDGER_DIR=$WORK/ledger
LEDGER=$MEMRUN_TEST_LEDGER_DIR/ledger

GIB=$((1024 * 1024))
FAILURES=0
CASE=

fail() {
  printf 'FAIL [%s]: %s\n' "$CASE" "$*"
  FAILURES=$((FAILURES + 1))
}

start_case() {
  CASE=$1
  : >"$LEDGER"
}

write_meminfo() {
  printf 'MemTotal:       %s kB\nMemFree:        1024 kB\nMemAvailable:   %s kB\n' \
    "$1" "$2" >"$MEMRUN_TEST_MEMINFO.new"
  mv -f -- "$MEMRUN_TEST_MEMINFO.new" "$MEMRUN_TEST_MEMINFO"
}

# Runs memrun with the given arguments; sets RC, OUT and ERR.
run_memrun() {
  RC=0
  "$MEMRUN" "$@" >"$WORK/out" 2>"$WORK/err" || RC=$?
  OUT=$(cat "$WORK/out")
  ERR=$(cat "$WORK/err")
}

expect_rc() {
  [ "$RC" = "$1" ] || fail "exit code $RC, expected $1; stderr: $ERR"
}

expect_err() {
  case "$ERR" in
    *"$1"*) ;;
    *) fail "stderr lacks '$1'; stderr: $ERR" ;;
  esac
}

expect_ledger_empty() {
  [ ! -s "$LEDGER" ] || fail "ledger still holds: $(cat "$LEDGER")"
}

wait_for() {
  local tries=0
  until eval "$1"; do
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || { fail "timed out waiting for: $1"; return 1; }
    sleep 0.1
  done
}

mkdir -p "$MEMRUN_TEST_LEDGER_DIR"
write_meminfo $((32 * GIB)) $((8 * GIB))

start_case "fits"
run_memrun 1G -- bash -c 'grep -c "	bash$" "$1"' _ "$LEDGER"
expect_rc 0
[ "$OUT" = 1 ] || fail "label should default to the command name, saw ledger count '$OUT'"
expect_ledger_empty

start_case "fits: entry recorded while running"
run_memrun 1G --label fit-label -- bash -c 'grep -c "	fit-label$" "$1"' _ "$LEDGER"
expect_rc 0
[ "$OUT" = 1 ] || fail "expected one ledger entry for the running command, saw '$OUT'"
expect_ledger_empty

start_case "does not fit"
write_meminfo $((32 * GIB)) $((5 * GIB / 2))
run_memrun 1G --timeout 1 -- true
expect_rc 75
expect_err "timed out after 1s waiting for 1G for true"
expect_ledger_empty

start_case "live holders are counted"
write_meminfo $((32 * GIB)) $((6 * GIB))
"$MEMRUN" 3G --label holder -- \
  bash -c 'while [ ! -e "$1" ]; do sleep 0.1; done' _ "$WORK/release-holder" \
  >"$WORK/holder.out" 2>&1 &
holder=$!
wait_for 'grep -q "	holder$" "$LEDGER"' || true
run_memrun 2G --timeout 1 -- true
expect_rc 75
expect_err "reserved by 1 live run(s)"
run_memrun 1G -- true
expect_rc 0
touch "$WORK/release-holder"
holder_rc=0
wait "$holder" || holder_rc=$?
[ "$holder_rc" = 0 ] || fail "holder exited $holder_rc: $(cat "$WORK/holder.out")"
expect_ledger_empty

start_case "dead-pid entries are pruned"
write_meminfo $((32 * GIB)) $((8 * GIB))
true &
gone=$!
wait "$gone"
printf '%s\t1\t%s\t0\tstale\n' "$gone" $((20 * GIB)) >"$LEDGER"
run_memrun 4G --timeout 1 -- true
expect_rc 0
expect_ledger_empty

start_case "waits, then starts when memory frees"
write_meminfo $((32 * GIB)) $((5 * GIB / 2))
"$MEMRUN" 1G --label waiter -- true >"$WORK/waiter.out" 2>"$WORK/waiter.err" &
waiter=$!
wait_for 'grep -q "waiting for 1G for waiter" "$WORK/waiter.err"' || true
write_meminfo $((32 * GIB)) $((8 * GIB))
waiter_rc=0
wait "$waiter" || waiter_rc=$?
[ "$waiter_rc" = 0 ] || fail "waiter exited $waiter_rc: $(cat "$WORK/waiter.err")"
lines=$(grep -c 'waiting for' "$WORK/waiter.err" || true)
[ "$lines" = 1 ] || fail "expected one waiting line, saw $lines"
expect_ledger_empty

start_case "timeout units"
write_meminfo $((32 * GIB)) $((5 * GIB / 2))
run_memrun 1G --timeout 0s -- true
expect_rc 75
expect_err "timed out after 0s"

start_case "release after a crash, exit code passed through"
write_meminfo $((32 * GIB)) $((8 * GIB))
run_memrun 1G -- bash -c 'exit 7'
expect_rc 7
expect_ledger_empty

start_case "arguments reach the command verbatim"
run_memrun 1G -- printf '%s|' 'a b' '$HOME' '${x}'
expect_rc 0
[ "$OUT" = 'a b|$HOME|${x}|' ] || fail "command saw '$OUT'"

start_case "usage errors"
for args in "" "1G" "1G true" "4 -- true" "4X -- true" "0G -- true" "1G --bogus -- true" \
  "1G --timeout soon -- true" "1G --label" "1G 2G -- true" "64G -- true"; do
  read -ra argv <<<"$args"
  run_memrun "${argv[@]}"
  [ "$RC" = 64 ] || fail "'memrun $args' exited $RC, expected 64; stderr: $ERR"
done
run_memrun 64G -- true
expect_err "can never fit"
run_memrun --help
expect_rc 0
[ -n "$OUT" ] || fail "--help printed nothing"

start_case "unreadable meminfo"
MEMRUN_TEST_MEMINFO=$WORK/missing run_memrun 1G -- true
expect_rc 69

start_case "cap kills only its own run"
write_meminfo $((32 * GIB)) $((8 * GIB))
run_memrun 32M --label hog -- bash -c 'x=$(head -c 96M /dev/zero | tr "\0" a); echo survived'
[ "$RC" != 0 ] || fail "capped run exited 0"
[ "$OUT" != survived ] || fail "command outlived its 32M cap"
expect_err "hog was killed by its own memory cap (MemoryMax=32M)"
err_lines=$(printf '%s\n' "$ERR" | wc -l)
[ "$err_lines" = 1 ] || fail "expected only the cap line on stderr, saw: $ERR"
expect_ledger_empty

start_case "cap reported when only a forked child is killed"
run_memrun 32M --label forker -- bash -c \
  'bash -c "x=\$(head -c 96M /dev/zero | tr \"\\0\" a)" & wait "$!"; echo parent-done; exit 3'
[ "$RC" != 0 ] || fail "capped run exited 0"
expect_err "forker was killed by its own memory cap (MemoryMax=32M)"
expect_ledger_empty
failed_units=$(systemctl --user list-units --all --state=failed --no-legend 'memrun-*')
[ -z "$failed_units" ] || fail "failed memrun scopes left behind: $failed_units"

if [ "$FAILURES" -gt 0 ]; then
  printf '%s failure(s); work directory %s\n' "$FAILURES" "$WORK"
  exit 1
fi
printf 'ok: memrun.test.sh passed; work directory %s\n' "$WORK"
