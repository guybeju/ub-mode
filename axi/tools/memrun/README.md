# memrun

`memrun` runs one command only when enough memory is free, and runs it inside its own memory cap.
A test run declares the memory it needs, waits until that much is free, and a runaway run kills only itself.

```
memrun <size> [--label <text>] [--timeout <dur>] -- <cmd...>
```

- `<size>` is the memory to reserve and the cap to enforce: a whole number with a `K`, `M` or `G` suffix, such as `512M` or `8G`.
  The suffixes are binary (1G is 1024M), matching both `/proc/meminfo` and systemd's `MemoryMax`.
  A bare number is refused so that `memrun 4 -- ...` cannot mean four bytes.
- `--label` names the run in the ledger and the waiting line; it defaults to the command name.
- `--timeout` stops waiting after a number of seconds, or a number with an `s`, `m` or `h` suffix.
  Without it, `memrun` waits until the memory is free.
- Everything after `--` is the command, passed through verbatim.

Example:

```
memrun 12G --label "mutation run" --timeout 30m -- pnpm exec stryker run
```

## Install

Install `memrun` as a copy with mode 0755, after checking its sha256 against the reviewed version.
From the repository root:

```
echo "b877544ac440b3d3c48d529c9d3ee5d45fbbc44dceaae1b6bb981d11b53e1290  axi/tools/memrun/memrun" | sha256sum -c - &&
  install -m 0755 axi/tools/memrun/memrun ~/.local/bin/memrun
```

That hash is the current reviewed version.
Never link `~/.local/bin/memrun` into the checkout as the AXIs are linked: a pull would then change the running program without a review.

## Sizing a test run

A vitest run needs about `VITEST_MAX_WORKERS x 4G`, because each worker fork can grow to the V8 heap cap of about 4 GB.
For example, `VITEST_MAX_WORKERS=3` needs `memrun 12G`.
Ask for the real need: a size too small gets the run killed by its own cap, and a size too large makes other runs wait.
A size larger than MemTotal minus the safety margin can never fit, so `memrun` refuses it at once instead of waiting forever.

## Admission

1. Take an `flock` on the shared ledger.
2. Drop every entry whose process is gone.
3. Start only when `MemAvailable - (sum of live reservations) - safety margin >= <size>`.
4. Otherwise print one waiting line, release the lock, and poll again after 1, 2, 4, then every 8 seconds.

The safety margin is a constant, `SAFETY_MARGIN_KIB` in the script: 2G.
The rule counts a live run's full reservation even after that run has already used part of it, which `MemAvailable` also reflects.
That double count is deliberate: admission errs toward waiting rather than overcommitting.

A waiting line looks like this:

```
memrun: waiting for 4G for vitest: 1.5G free = 9.5G available - 6.0G reserved by 2 live run(s) - 2.0G margin; polling
```

## Ledger

The ledger lives in `$XDG_RUNTIME_DIR/memrun/`, a per-user tmpfs directory created with mode 700:

- `ledger` holds one line per admitted run: `pid<TAB>start<TAB>size_kib<TAB>since<TAB>label`.
  `pid` is the `memrun` process, `start` is that process's kernel start time (field 22 of `/proc/<pid>/stat`), `size_kib` is the reservation in KiB, `since` is the admission time in epoch seconds, and `label` has tabs and newlines replaced by spaces.
- `ledger.lock` is the `flock` file that serializes every read and rewrite of `ledger`.

An entry is live only while a process with that pid and that start time exists, so a reused pid does not keep a stale reservation alive.
A `memrun` killed with SIGKILL cannot release its entry, and the next `memrun` to take the lock prunes it.

## Cap

The command runs under:

```
systemd-run --user --scope --quiet --expand-environment=no --unit=memrun-<pid>-<start>.scope \
  -p MemoryMax=<size> -p MemorySwapMax=0 -p OOMPolicy=stop -p TimeoutStopSec=10 -- <cmd...>
```

This needs no sudo when the user manager delegates the memory controller.
With swap disabled for the scope, a run that outgrows its cap has a process killed by the kernel inside that scope, and `OOMPolicy=stop` then has systemd stop the rest of that scope; nothing outside it is touched.
The kill can land on a worker fork rather than the command itself; the scope's result still records it, so the cap line still appears.
`TimeoutStopSec=10` is how long a process in the scope may take to end after SIGTERM before systemd kills it with SIGKILL.
`--expand-environment=no` keeps systemd from expanding `$VAR` text in the command's arguments.

When the scope ends with systemd's `oom-kill` result, `memrun` prints one line naming the cap, then exits with the command's own exit code:

```
memrun: vitest was killed by its own memory cap (MemoryMax=12G); exit code 137
```

A scope that ends in a failed state is cleared with `systemctl --user reset-failed` so it does not linger.

## Exit and signals

`memrun` releases its reservation on every exit path, including a crash of the command and a signal to `memrun` itself.
Before that it ends what it started, so the memory is free when the reservation goes.

On SIGINT, SIGTERM or SIGHUP, `memrun` forwards the same signal to the one child it started (the pid it recorded with `$!`) and at once stops its own scope with `systemctl --user stop`.
That also ends processes that moved to a session of their own, such as test workers: systemd sends them SIGTERM, and SIGKILL after 10 seconds.
When the stop has returned, `memrun` releases the reservation and exits with `128 + signal`.
A further signal during the stop is forwarded if the child still runs, and does not end `memrun` or release the reservation earlier.
A signal that arrives while `memrun` is still waiting for admission ends `memrun` at once with `128 + signal`, and the command never starts.
Ctrl-C in a terminal reaches both `memrun` and the command, so the command sees SIGINT twice.

When the command ends but leaves processes running in its scope, `memrun` gives the scope about 3 seconds to go away by itself, then stops it in the same way and exits with the command's own code.

`memrun` sends a signal to no other process and stops no other unit.
If its scope is still not down after the stop, `memrun` prints one line and exits anyway; that memory may then still be in use:

```
memrun: scope memrun-<pid>-<start>.scope is still active after its stop
```

| Exit code | Meaning |
| --- | --- |
| the command's code | the command ran; its exit code passes through unchanged |
| 64 | usage error, including a size that can never fit |
| 69 | `memrun` cannot work here: no `XDG_RUNTIME_DIR`, no `systemd-run`, an unreadable meminfo, or a ledger directory or lock file it cannot create |
| 75 | `--timeout` expired before the memory was free |
| 128 + signal | `memrun` received SIGINT (130), SIGTERM (143) or SIGHUP (129) |

A command can itself exit with 64, 69 or 75; the stderr line from `memrun` tells the cases apart.

## Dependencies

`memrun` uses bash, coreutils, `flock`, `awk`, `systemd-run`, and `systemctl` (which ships with `systemd-run`), and reads `/proc/meminfo`.

## Tests

The tests use exactly two seams, both test-only and not for any other use:

- `MEMRUN_TEST_MEMINFO` replaces `/proc/meminfo` with a fake file.
- `MEMRUN_TEST_LEDGER_DIR` replaces `$XDG_RUNTIME_DIR/memrun` with a scratch directory.

Both work only together with the option `--test-seams` before `--`; without it `memrun` ignores them, so a stray variable cannot make a run skip the shared ledger.

`test/memrun.test.sh` covers every case that sends no signal and stops no live scope: admission arithmetic, waiting then starting, `--timeout`, release after exit 0 and after a crash, usage errors, the ignored test variables, the real cap, and, with stub `systemd-run` and `systemctl` programs, when `memrun` stops its scope.
The two cap cases, one where the command itself is killed and one where only a forked child is, each run one real `systemd-run --user --scope` capped at 32M whose command allocates at most about 96M, so even a broken cap cannot hurt the machine.
Run it with `bash axi/tools/memrun/test/memrun.test.sh`.

`test/memrun-signal.test.sh` covers SIGINT, SIGTERM and SIGHUP, both while the command runs and while `memrun` waits for admission, and the real stop of a scope: a grandchild started with `setsid`, one that ignores SIGTERM, a second signal during the stop, a signal before the scope exists, and a normal end with a process left behind.
Start it without `--live`: that is a dry run, which logs each signal and each stop it would perform and performs none.
Read that log, then run it with `--live`, which performs them.
Every signal goes through one helper that accepts only INT, TERM or HUP, and only a pid the script recorded from `$!` that is still its own child.

Both files start every `memrun` behind `test/systemctl-guard.sh`, or behind the stubs.
The guard accepts a stop only for the exact scope of a `memrun` the test started, and only when every process in that scope carries the test's marker variable.
It performs an accepted stop only under `--live`; otherwise it logs it.

Both test files leave their work directory under `${TMPDIR:-/tmp}` and print its path.
