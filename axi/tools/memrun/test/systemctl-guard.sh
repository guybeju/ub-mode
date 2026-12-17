# shellcheck shell=bash
# systemctl-guard.sh - sourced by both memrun test files: starts memrun behind a
# `systemctl` that stops nothing except the one scope the test expects.
#
# The test calls setup_guard once and starts every memrun with start_guarded.
# The guard lets `show` through, and `reset-failed` on the expected unit. A `stop`
# must name exactly the expected unit, and every live process in that scope must
# carry the test's marker variable. Everything else is refused. Even an accepted
# stop is only logged unless GUARD_MODE is `live`.

readonly GUARD_SOURCE=${BASH_SOURCE[0]}
readonly GUARD_RC_REFUSED=77
readonly GUARD_RC_LOG_ONLY=76
readonly GUARD_RC_NO_CGROUP=78

# Prints field $2 of /proc/$1/stat, counted from 0 at the state that follows the
# command name: 0 state, 1 parent pid, 19 start time. Prints nothing for a gone pid.
proc_field() {
  local stat fields
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
  read -ra fields <<<"${stat##*) }"
  printf '%s\n' "${fields[$2]:-}"
}

# True while the pid is a process that has not ended.
runs() {
  case "$(proc_field "$1" 0)" in
    ''|Z|X) return 1 ;;
  esac
}

# Usage: setup_guard <scratch directory> <log|live>
setup_guard() {
  GUARD_DIR=$1/guard
  GUARD_BIN=$GUARD_DIR/bin
  mkdir -p "$GUARD_BIN"
  printf '#!/usr/bin/env bash\nset -euo pipefail\nsource %q\nguard_systemctl "$@"\n' \
    "$(realpath "$GUARD_SOURCE")" >"$GUARD_BIN/systemctl"
  chmod +x "$GUARD_BIN/systemctl"
  GUARD_REAL=$(command -v systemctl)
  GUARD_LOG=$GUARD_DIR/log
  : >"$GUARD_LOG"
  export GUARD_REAL GUARD_LOG GUARD_MODE=$2 MEMRUN_TEST_MARKER=$1
}

# Starts $MEMRUN with the given arguments in the background, with GUARD_BIN first on
# PATH; sets MEMRUN_PID and EXPECTED_UNIT. memrun starts only once the guard has been
# told the unit name, which is built from $! and that pid's start time.
start_guarded() {
  local expected
  expected=$(mktemp "$GUARD_DIR/expected.XXXXXX")
  (
    # A plain `&` would leave INT ignored.
    trap - INT QUIT
    until [ -s "$expected" ]; do sleep 0.01; done
    export GUARD_EXPECTED_FILE=$expected PATH=$GUARD_BIN:$PATH
    exec "$MEMRUN" "$@"
  ) &
  MEMRUN_PID=$!
  EXPECTED_UNIT=memrun-$MEMRUN_PID-$(proc_field "$MEMRUN_PID" 19).scope
  printf '%s\n' "$EXPECTED_UNIT" >"$expected"
}

# The functions below run inside the guard program.

guard_log() {
  printf '%s\n' "$*" >>"$GUARD_LOG"
}

guard_refuse() {
  guard_log "REFUSED ($1): systemctl $2"
  exit "$GUARD_RC_REFUSED"
}

# Refuses unless the arguments after the verb are exactly the expected unit.
guard_require_expected() {
  local call=$1 expected=
  shift
  [ ! -s "${GUARD_EXPECTED_FILE:-}" ] || expected=$(cat "$GUARD_EXPECTED_FILE")
  [[ $expected =~ ^memrun-[0-9]+-[0-9]+\.scope$ ]] || guard_refuse "no expected unit" "$call"
  [ "$#" = 1 ] || guard_refuse "not exactly one unit" "$call"
  [ "$1" = "$expected" ] || guard_refuse "expected $expected" "$call"
}

# Logs every process in the scope; refuses when a live one lacks the marker.
guard_require_marked_members() {
  local call=$1 unit=$2 group pids pid marker foreign=0
  group=$("$GUARD_REAL" --user show -p ControlGroup --value "$unit")
  if [ "${group##*/}" != "$unit" ] ||
    ! pids=$(find "/sys/fs/cgroup$group" -name cgroup.procs -exec cat {} + 2>/dev/null); then
    guard_log "NO CGROUP any more, nothing to stop: $unit"
    exit "$GUARD_RC_NO_CGROUP"
  fi
  for pid in $pids; do
    marker=present
    if ! grep -zqxF -- "MEMRUN_TEST_MARKER=$MEMRUN_TEST_MARKER" "/proc/$pid/environ" 2>/dev/null
    then
      marker=absent
      if runs "$pid"; then foreign=1; else marker='absent, process has ended'; fi
    fi
    guard_log "member pid $pid, marker $marker:" \
      "$({ tr '\0\n' '  ' <"/proc/$pid/cmdline"; } 2>/dev/null || true)"
  done
  [ "$foreign" = 0 ] || guard_refuse "a live member lacks the marker" "$call"
}

guard_systemctl() {
  local call="${*@Q}"
  [ "${1:-}" = --user ] || guard_refuse "not a --user call" "$call"
  case "${2:-}" in
    show) ;;
    reset-failed) guard_require_expected "$call" "${@:3}" ;;
    stop)
      guard_require_expected "$call" "${@:3}"
      guard_require_marked_members "$call" "$3"
      if [ "$GUARD_MODE" != live ]; then
        guard_log "LOG ONLY, would stop $3"
        exit "$GUARD_RC_LOG_ONLY"
      fi
      guard_log "STOP $3" ;;
    *) guard_refuse "verb not allowed" "$call" ;;
  esac
  exec "$GUARD_REAL" "$@"
}
