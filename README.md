# ionutnechita-zig-benchmark

Kernel test tools written in Zig.

## check-bw-replenish-timer

Checks how the kernel runs the CFS bandwidth replenish timer
(`sched_cfs_period_timer`) and tries to reproduce the stall that the timer
causes on PREEMPT_RT kernels when it runs in softirq context.

### Background

A cgroup with a CPU quota (`cpu.max` on cgroup v2, `cpu.cfs_quota_us` on v1) is
throttled when it uses up its quota and is released again by a per-cgroup
hrtimer, `sched_cfs_period_timer`, which refills the quota every period.

On PREEMPT_RT an hrtimer that is not started with a `HRTIMER_MODE_*_HARD` mode
expires in softirq context, in the per-CPU `ktimers`/`ksoftirqd` thread. If a
throttled task holds a lock that this thread needs (the tool goes after the
epoll `ep->lock`, the netlink table lock and `tasklist_lock`, which are
reader/writer locks without reader priority inheritance on RT), the thread
cannot run, the quota is never refilled, and the throttled task never releases
the lock. Starting the timer with `HRTIMER_MODE_ABS_PINNED_HARD` makes it
expire in hard interrupt context and breaks that cycle.

The tool does two things:

1. **Check** — reads `/proc/timer_list`, finds the `sched_cfs_period_timer`
   entries and reports whether they are queued on a hard or a soft hrtimer
   clock base (clock bases 0-3 are hard, 4-7 are the `*_SOFT` bases).
2. **Reproduce** — creates a cgroup with a small CPU quota, pins a set of
   worker processes to one CPU inside it, lets them hammer epoll, netlink and
   fork/exit, and watches the operation counter. A counter that stops moving
   for three consecutive 2-second samples is reported as a stall.

On a kernel without PREEMPT_RT the timer is on a hard clock base with or
without the fix, so the check reports `NOT OBSERVABLE` there and the reproducer
is only a load test.

### Build

Requires Zig 0.17.1 or newer in the 0.17 series, on Linux.

```sh
cd check-bw-replenish-timer
zig build            # zig-out/bin/check-bw-replenish-timer       (Debug)
                     # zig-out/bin/check-bw-replenish-timer-fast  (ReleaseFast)
zig build test       # unit tests (timer_list parser, patch status, round results, worker roles, cgroup setup and cleanup, kernel log patterns, JSON escaping)
zig build run -- --help
```

The program uses Linux system calls directly and does not link libc.

### Usage

```
check-bw-replenish-timer [OPTIONS]
```

| Option | Default | Meaning |
|---|---|---|
| `--cpu N` | 0 | CPU the workers are pinned to. Must exist. |
| `--quota N` | 2000 | CFS quota of the test cgroup, in microseconds. |
| `--period N` | 10000 | CFS period of the test cgroup, in microseconds. |
| `--workers N` | 16 | Number of worker processes, 1-128. They are split into epoll, netlink and fork workers; at least one of each is started, so the total is never below 3. |
| `--fds N` | 1000 | Pipe pairs each epoll worker creates, 1-1000. |
| `--rounds N` | 10 | Number of rounds. |
| `--run N` | 30 | Length of a round in seconds. Progress is sampled every 2 seconds, so a round lasts at least 2 seconds. |
| `--timeout N` | 120 | Upper bound for a round in seconds. Only matters when it is smaller than `--run`. |
| `--skip-cgroup` | off | Baseline mode: do not create the cgroup, run the workers unthrottled. |
| `--json` | off | Print a JSON summary on stdout; the report goes to stderr. |
| `--help`, `-h` | | Show the option list. |

Typical runs:

```sh
# Full test: needs root.
sudo ./zig-out/bin/check-bw-replenish-timer-fast --cpu 2 --rounds 5 --run 30

# Throughput baseline without throttling; works as a normal user.
./zig-out/bin/check-bw-replenish-timer-fast --skip-cgroup --rounds 2 --run 10

# For a script.
sudo ./zig-out/bin/check-bw-replenish-timer-fast --json 2>report.txt | jq .patch
```

Ctrl-C or `SIGTERM` stops the workers, removes the test cgroup and prints the
summary for the rounds that ran. Workers are also killed by the kernel if the
main process dies.

The test cgroup is removed after every round. The kernel refuses that while a
task is still exiting inside it, so the removal is retried for up to a second;
if the cgroup is still there at the end of the run, a warning names the path
that was left behind.

**This is a stress test.** With the default settings it keeps one CPU busy for
five minutes, and on an affected PREEMPT_RT kernel it is meant to hang tasks on
that CPU. Do not run it on a machine that is doing something important.

### Privileges

| What | Needs |
|---|---|
| Reading `/proc/timer_list` (the check itself) | root |
| Creating `<cgroup root>/cfs_bw_replenish_test` and moving workers into it | root, or a delegated cgroup with the `cpu` controller |
| Scanning the kernel log for stall messages | `CAP_SYSLOG`, or `kernel.dmesg_restrict=0` |
| `--skip-cgroup` baseline | nothing |

Without root the check reports `INDETERMINATE`, and unless `--skip-cgroup` is
given the run ends with `Setup failed: AccessDenied` and exit status 2.

The line after `Setup failed:` says what went wrong. Only a permission error
(`AccessDenied`, `PermissionDenied`) is reported as missing root privileges.
`InvalidArgument` means the kernel rejected the `--quota`/`--period` values: it
takes a quota of at least 1000 us and a period of 1000 to 1000000 us.
`FileNotFound` means the cgroup has no CPU bandwidth files (the `cpu`
controller is not enabled there), and `ReadOnlyFileSystem` that the cgroup
filesystem is mounted read-only, as in many containers.

The kernel configuration is read from `/boot/config-$(uname -r)` or
`/lib/modules/$(uname -r)/config`. If neither exists the tool warns and
continues.

### Example output

Baseline run as a normal user on a non-RT kernel
(`--skip-cgroup --rounds 2 --run 2 --workers 4 --fds 20`, colours removed):

```
  CFS Bandwidth Replenish Timer — Checker & Reproducer
  Detects HRTIMER_MODE_ABS_PINNED_HARD patch + epoll/rwlock deadlock test

=== Kernel ===
  Version:        Linux version 6.12.0-264.28.1.el10_3.x86_64 (...) #1 SMP PREEMPT_DYNAMIC Fri Dec 18 04:43:33 EST 2026
  PREEMPT_RT:     NO
  Preempt:        PREEMPT_DYNAMIC
  CFS_BANDWIDTH:  yes
  HiRes Timers:   yes
  CONFIG_HZ:      1000

  NOTE: Not an RT kernel. The deadlock only manifests on PREEMPT_RT.

=== Cgroup ===
  Version:        v2 (unified)
  Path:           /sys/fs/cgroup

=== Timer (pre-test) ===
  (none active — will trigger via reproducer)

=== Reproducer Config ===
  Pin CPU:        0
  Quota:          2000 us / 10000 us (20% CPU)
  Workers:        4 total (1 epoll + 1 netlink + 2 fork)
  Fds/worker:     20
  Run/round:      2s
  Rounds:         2
  Kthreads:       ksoftirqd/0 (pid 15)
  Fd limit:       524288 -> 524288 (need ~664)

=== Reproducer: 2 Rounds (fork + namespace + epoll + netlink) ===
  Deadlock chain: task(throttled)+ep->lock -> writer waits -> ktimers waits -> stuck

   Round | Workers |       Ops |   Ops/s | Throttled | Thr.Time(us) | Result
  -------+---------+-----------+---------+-----------+--------------+--------
       1 |       4 |   2127955 | 1063932 |         0 |            0 | PASS
       2 |       4 |   2236251 | 1118072 |         0 |            0 | PASS
  -------+---------+-----------+---------+-----------+--------------+--------

=== Timer (post-test) ===
  (no timer entries found — /proc/timer_list may require root)

=== Patch: HRTIMER_MODE_ABS_PINNED_HARD ===
  INDETERMINATE — could not observe sched_cfs_period_timer
  Run as root or ensure bandwidth-limited cgroups exist.

=== Summary ===
  Kernel:      Linux version 6.12.0-264.28.1.el10_3.x86_64 (...) #1 SMP PREEMPT_DYNAMIC Fri Dec 18 04:43:33 EST 2026
  RT:          no
  Cgroup:      v2 (unified)
  Timer:       unknown
  Patch:       Indeterminate
  Rounds:      2/2 passed
  Total ops:   4364206
  Ops/s:       min=1063932  avg=1091002  max=1118072
  Throttled:   0 periods, 0 us total

  All rounds completed without stalls.
```

A live progress line (`[4s] ops=… Δ=…/s timer=…`) is drawn on stderr while a
round runs.

### Results per round

| Result | Meaning |
|---|---|
| `PASS` | The operation counter kept moving until the end of the round. |
| `STALL!` | The counter did not move for three consecutive samples (6 seconds). |
| `ERROR` | No worker could be started or placed in the test cgroup; nothing was tested. |
| `INTR` | `SIGINT` or `SIGTERM` ended the round before its run time was over. It counts as neither passed nor failed, and its row is all that is reported of it: the totals of the summary (operations, rates, throttling) are those of the rounds that ran to the end. |

### Exit status

| Status | Meaning |
|---|---|
| 0 | All rounds ran and none stalled. This says nothing about the patch status; read that from the report or the `patch` JSON field. |
| 1 | At least one round stalled. |
| 2 | The test could not run: invalid arguments, no such CPU, cgroup setup failed (not root, or `--quota`/`--period` values the kernel rejects), `CONFIG_CFS_BANDWIDTH` not set, or a round that could not start any worker. |
| 130 | Interrupted by `SIGINT` or `SIGTERM` with no stall seen up to then: a round was cut short, or not all rounds were started. A signal that arrives when the last round has already run to its end interrupts nothing, and the status is that of the rounds (0, 1 or 2). |

### JSON output

With `--json`, stdout holds exactly one JSON object on one line, written after
the last round. Nothing is written to stdout if the run ends early with exit
status 2.

```json
{
  "kernel": "Linux version 6.12.0-264.28.1.el10_3.x86_64 (...) #1 SMP PREEMPT_DYNAMIC Fri Dec 18 04:43:33 EST 2026",
  "rt": false,
  "cgroup": "v2 (unified)",
  "timer": "unknown",
  "patch": "indeterminate",
  "rounds": 1,
  "passed": 1,
  "failed": 0,
  "errors": 0,
  "interrupted": false,
  "interrupted_rounds": 0,
  "total_ops": 3110280,
  "ops_per_sec": { "min": 1555075, "avg": 1555075, "max": 1555075 },
  "throttled_periods": 0,
  "throttled_time": 0,
  "throttled_time_unit": "us"
}
```

| Field | Type | Values |
|---|---|---|
| `kernel` | string | First line of `/proc/version`. |
| `rt` | boolean | `CONFIG_PREEMPT_RT=y` in the kernel config, or `/sys/kernel/realtime` is `1`. |
| `cgroup` | string | `v1`, `v2 (unified)` or `unknown`. |
| `timer` | string | `HARD`, `SOFT` or `unknown` (no `sched_cfs_period_timer` seen). |
| `patch` | string | `applied` (RT kernel, hard timer), `not_applied` (soft timer), `not_observable` (non-RT kernel, hard timer), `not_applicable` (no `CONFIG_CFS_BANDWIDTH`), `indeterminate` (timer not seen). |
| `rounds` | number | Rounds requested. |
| `passed`, `failed`, `errors` | number | Rounds per result; `failed` counts stalls. A round cut short by a signal is in none of the three. |
| `interrupted` | boolean | The run was cut short by a signal; the rounds not counted above did not run, or did not run to the end. `false` if the signal came after the last round had run to its end. |
| `interrupted_rounds` | number | Rounds a signal ended before their run time was over: 0 or 1. `rounds` minus `passed`, `failed`, `errors` and this is the number of rounds that were never started. |
| `total_ops` | number | Operations summed over the rounds that ran to the end (`passed` + `failed` + `errors`), the same rounds as `ops_per_sec` and the throttling figures. A round cut short is left out. |
| `ops_per_sec` | object | `min`, `avg`, `max` over the rounds that ran to the end. |
| `throttled_periods` | number | Sum of `nr_throttled` deltas from the cgroup's `cpu.stat`, over the rounds that ran to the end. |
| `throttled_time` | number | Sum of throttled time deltas over the same rounds, in `throttled_time_unit`. |
| `throttled_time_unit` | string | `us` on cgroup v2, `ns` on v1. |

### How the reproducer loads the kernel

All workers are pinned to `--cpu` and, unless `--skip-cgroup` is given, placed
in the throttled cgroup. They start together when the parent closes a pipe.

- **epoll workers** share one epoll instance and take one of three roles in
  turn, in the order they are started: the first adds and removes its pipes
  in a tight loop, the second writes to its pipes to trigger wake-ups, the
  third sits in `epoll_wait`, the fourth adds and removes again, and so on.
  Every round therefore runs the same mix; all three roles are present from
  three epoll workers up (`--workers 6` or more).
- **netlink workers** create, bind and close netlink sockets of three
  protocols, registering each briefly with the shared epoll instance.
- **fork workers** fork a child that maps and unmaps a page and exits, and
  reap it.

Every completed operation increments a counter in memory shared with the
parent, which samples it every 2 seconds and, once work has started, also
samples `/proc/timer_list` — the period timer is only listed while a throttled
cgroup is active.
