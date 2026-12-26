const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const fmt = std.fmt;
const linux = std.os.linux;

// ──────────────────────────────────────────────────────────────────────
// Constants
// ──────────────────────────────────────────────────────────────────────

const EPOLLIN: u32 = 0x001;
const EPOLLOUT: u32 = 0x004;
const EPOLLET: u32 = 1 << 31;
const EPOLL_CTL_ADD: u32 = 1;
const EPOLL_CTL_DEL: u32 = 2;

const AF_NETLINK: u32 = 16;
const SOCK_RAW: u32 = 3;
const NETLINK_ROUTE: u32 = 0;
const NETLINK_KOBJECT: u32 = 15;
const NETLINK_GENERIC: u32 = 16;

const WNOHANG: u32 = 1;

// ──────────────────────────────────────────────────────────────────────
// Types
// ──────────────────────────────────────────────────────────────────────

const CgroupVersion = enum { v1, v2, unknown };
const TimerMode = enum { soft, hard, unknown };
const PatchStatus = enum { applied, not_applied, not_applicable, not_observable, indeterminate };

const WorkerKind = enum(u8) {
    epoll_churn = 0,
    netlink_churn = 1,
    fork_churn = 2,
};

const Config = struct {
    cpu: u32 = 0,
    quota: u32 = 2000,
    period: u32 = 10000,
    workers: u32 = 16,
    fds: u32 = 1000,
    rounds: u32 = 10,
    run_secs: u32 = 30,
    timeout_secs: u32 = 120,
    skip_cgroup: bool = false,
    json: bool = false,
};

const KernelInfo = struct {
    version: [256]u8 = undefined,
    version_len: usize = 0,
    is_rt: bool = false,
    preempt_model: [64]u8 = undefined,
    preempt_model_len: usize = 0,
    cfs_bandwidth_enabled: bool = false,
    high_res_timers: bool = false,
    hz: u32 = 0,
    config_found: bool = false,
};

const CgroupInfo = struct {
    version: CgroupVersion = .unknown,
    cpu_cgroup_path: [512]u8 = undefined,
    cpu_cgroup_path_len: usize = 0,
};

const TimerInfo = struct {
    found: bool = false,
    mode: TimerMode = .unknown,
    count: u32 = 0,
    raw_entries: [4096]u8 = undefined,
    raw_entries_len: usize = 0,
};

// Shared memory between parent and forked children (via MAP_SHARED)
const SharedState = extern struct {
    ops: u64 = 0,
    stop: u32 = 0,
    stall: u32 = 0,
};

const RoundResult = struct {
    total_ops: u64 = 0,
    wall_time_ns: u64 = 0,
    nr_periods: u64 = 0,
    nr_throttled: u64 = 0,
    throttled_time: u64 = 0,
    stall_count: u32 = 0,
    num_workers: u32 = 0,
    started_workers: u32 = 0,
    num_epoll: u32 = 0,
    num_netlink: u32 = 0,
    num_fork: u32 = 0,
    deadlocked: bool = false,
    /// A signal ended the round before its run time was over.
    interrupted: bool = false,
    timer_mode: TimerMode = .unknown,
};

const RoundOutcome = enum { pass, stall, no_workers, interrupted };

/// How a round counts in the totals. A round that a signal cut short
/// showed neither a stall nor a full run without one, so it is neither a
/// pass nor a failure.
fn classifyRound(result: *const RoundResult) RoundOutcome {
    if (result.deadlocked) return .stall;
    // A round in which no worker could be started tested nothing.
    if (result.started_workers == 0) return .no_workers;
    if (result.interrupted) return .interrupted;
    return .pass;
}

test "classifyRound" {
    const testing = std.testing;

    try testing.expectEqual(RoundOutcome.pass, classifyRound(&.{ .started_workers = 4 }));
    try testing.expectEqual(RoundOutcome.stall, classifyRound(&.{ .started_workers = 4, .deadlocked = true }));
    try testing.expectEqual(RoundOutcome.no_workers, classifyRound(&.{ .started_workers = 0 }));

    // Cut short by a signal: not a pass, even though nothing stalled.
    try testing.expectEqual(RoundOutcome.interrupted, classifyRound(&.{ .started_workers = 4, .interrupted = true }));
    // A stall seen before the signal is still a stall, and a round without
    // workers is still an error.
    try testing.expectEqual(RoundOutcome.stall, classifyRound(&.{ .started_workers = 4, .deadlocked = true, .interrupted = true }));
    try testing.expectEqual(RoundOutcome.no_workers, classifyRound(&.{ .started_workers = 0, .interrupted = true }));
}

/// What the rounds of a run add up to.
///
/// Only rounds that ran to the end count in the sums and in the rates: a
/// round that a signal cut short is counted in `interrupted_rounds` and
/// nowhere else, so that the operations, the rates and the throttling
/// figures all describe the same rounds.
const RunTotals = struct {
    /// Rounds that were started, whatever became of them.
    started: u32 = 0,
    passed: u32 = 0,
    failed: u32 = 0,
    errors: u32 = 0,
    interrupted_rounds: u32 = 0,
    total_ops: u64 = 0,
    min_ops_s: u64 = std.math.maxInt(u64),
    max_ops_s: u64 = 0,
    sum_ops_s: u64 = 0,
    throttled_periods: u64 = 0,
    throttled_time: u64 = 0,

    const Added = struct { outcome: RoundOutcome, ops_s: u64 };

    /// Count one round. Returns how it was counted and its rate, for the
    /// table row of the round.
    fn add(self: *RunTotals, result: *const RoundResult) Added {
        // Widen before scaling: ops * 1e9 overflows u64 on long rounds.
        const ops_s: u64 = if (result.wall_time_ns > 0)
            @intCast(@min(
                @as(u128, result.total_ops) * 1_000_000_000 / result.wall_time_ns,
                std.math.maxInt(u64),
            ))
        else
            0;
        const outcome = classifyRound(result);

        self.started += 1;
        switch (outcome) {
            .stall => self.failed += 1,
            .no_workers => self.errors += 1,
            .interrupted => self.interrupted_rounds += 1,
            .pass => self.passed += 1,
        }
        if (outcome != .interrupted) {
            self.total_ops += result.total_ops;
            self.throttled_periods += result.nr_throttled;
            self.throttled_time += result.throttled_time;
            if (ops_s < self.min_ops_s) self.min_ops_s = ops_s;
            if (ops_s > self.max_ops_s) self.max_ops_s = ops_s;
            self.sum_ops_s += ops_s;
        }
        return .{ .outcome = outcome, .ops_s = ops_s };
    }

    /// Rounds that ran to the end.
    fn completed(self: *const RunTotals) u32 {
        return self.passed + self.failed + self.errors;
    }

    fn minOps(self: *const RunTotals) u64 {
        return if (self.completed() > 0) self.min_ops_s else 0;
    }

    fn avgOps(self: *const RunTotals) u64 {
        const n = self.completed();
        return if (n > 0) self.sum_ops_s / n else 0;
    }

    /// Whether a signal cut the run short: a round was interrupted, or not
    /// all of the `rounds` asked for were started. A signal that arrives
    /// when the last round has already run to the end changes nothing, and
    /// the run is then judged by its rounds alone.
    fn cutShort(self: *const RunTotals, rounds: u32) bool {
        return self.interrupted_rounds > 0 or self.started < rounds;
    }
};

test "RunTotals counts an interrupted round only as interrupted" {
    const testing = std.testing;
    const second = 1_000_000_000;

    var t = RunTotals{};
    try testing.expectEqual(@as(u64, 0), t.minOps());
    try testing.expectEqual(@as(u64, 0), t.avgOps());

    const first = t.add(&.{ .started_workers = 4, .total_ops = 3000, .wall_time_ns = 2 * second, .nr_throttled = 5, .throttled_time = 70 });
    try testing.expectEqual(RoundOutcome.pass, first.outcome);
    try testing.expectEqual(@as(u64, 1500), first.ops_s);

    // Cut short after half a second: the row shows its rate, the totals
    // leave it out.
    const cut = t.add(&.{ .started_workers = 4, .total_ops = 100, .wall_time_ns = second / 2, .nr_throttled = 1, .throttled_time = 9, .interrupted = true });
    try testing.expectEqual(RoundOutcome.interrupted, cut.outcome);
    try testing.expectEqual(@as(u64, 200), cut.ops_s);

    try testing.expectEqual(@as(u32, 2), t.started);
    try testing.expectEqual(@as(u32, 1), t.passed);
    try testing.expectEqual(@as(u32, 1), t.interrupted_rounds);
    try testing.expectEqual(@as(u32, 1), t.completed());
    try testing.expectEqual(@as(u64, 3000), t.total_ops);
    try testing.expectEqual(@as(u64, 5), t.throttled_periods);
    try testing.expectEqual(@as(u64, 70), t.throttled_time);
    try testing.expectEqual(@as(u64, 1500), t.minOps());
    try testing.expectEqual(@as(u64, 1500), t.avgOps());
    try testing.expectEqual(@as(u64, 1500), t.max_ops_s);

    // A stalled round and one without workers ran to their end: they count.
    _ = t.add(&.{ .started_workers = 4, .total_ops = 500, .wall_time_ns = second, .deadlocked = true });
    _ = t.add(&.{ .started_workers = 0, .wall_time_ns = second });
    try testing.expectEqual(@as(u32, 1), t.failed);
    try testing.expectEqual(@as(u32, 1), t.errors);
    try testing.expectEqual(@as(u32, 3), t.completed());
    try testing.expectEqual(@as(u64, 3500), t.total_ops);
    try testing.expectEqual(@as(u64, 0), t.minOps());
    try testing.expectEqual(@as(u64, 666), t.avgOps());
}

test "RunTotals.cutShort: a signal after the last round changes nothing" {
    const testing = std.testing;
    const pass = RoundResult{ .started_workers = 4, .total_ops = 10, .wall_time_ns = 1 };
    const cut = RoundResult{ .started_workers = 4, .total_ops = 10, .wall_time_ns = 1, .interrupted = true };

    // Both rounds ran to the end: whether a signal arrived afterwards does
    // not matter.
    var all = RunTotals{};
    _ = all.add(&pass);
    _ = all.add(&pass);
    try testing.expect(!all.cutShort(2));

    // Signal during the second round.
    var during = RunTotals{};
    _ = during.add(&pass);
    _ = during.add(&cut);
    try testing.expect(during.cutShort(2));

    // Signal in the pause after the first round: the second never started.
    var between = RunTotals{};
    _ = between.add(&pass);
    try testing.expect(between.cutShort(2));

    // Signal before the first round.
    const none = RunTotals{};
    try testing.expect(none.cutShort(1));
}

const SockaddrNl = extern struct {
    family: u16 = AF_NETLINK,
    pad: u16 = 0,
    pid: u32 = 0,
    groups: u32 = 0,
};

// ──────────────────────────────────────────────────────────────────────
// Signal handling globals
// ──────────────────────────────────────────────────────────────────────

var g_interrupted: u32 = 0;
var g_cgroup_active: u32 = 0;

fn stopHandler(_: linux.SIG) callconv(.c) void {
    // Only set the flag — no file I/O here (not async-signal-safe).
    // Cleanup happens in the main loop when it checks g_interrupted.
    @atomicStore(u32, &g_interrupted, 1, .release);
}

/// Route SIGINT and SIGTERM to the flag so the parent can stop its workers
/// and remove the test cgroup before exiting.
fn installSignalHandlers() void {
    const sa = linux.Sigaction{
        .handler = .{ .handler = &stopHandler },
        .mask = linux.sigemptyset(),
        .flags = linux.SA.RESTART,
    };
    _ = linux.sigaction(.INT, &sa, null);
    _ = linux.sigaction(.TERM, &sa, null);
}

/// Called in a freshly forked worker. Workers must die from the signals the
/// parent only records, and must not outlive the parent: a worker whose
/// parent is gone would otherwise spin forever waiting for the stop flag.
fn detachWorkerFromParent(parent_pid: i32) void {
    const dfl = linux.Sigaction{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.INT, &dfl, null);
    _ = linux.sigaction(.TERM, &dfl, null);
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    // The parent may have died before the prctl took effect.
    if (linux.getppid() != parent_pid) linux.exit(1);
}

// ──────────────────────────────────────────────────────────────────────
// Helpers
// ──────────────────────────────────────────────────────────────────────

/// Io implementation for file access, set once at the start of main.
var g_io: Io = undefined;

/// Monotonic time in nanoseconds, read directly from the kernel. Used only
/// for measuring intervals, so it must not jump when the wall clock is set.
fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    if (isErr(linux.clock_gettime(.MONOTONIC, &ts))) return 0;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Scratch buffer for the large files (/proc/timer_list, the kernel config,
/// /proc/mounts). Their size grows with the machine — a current distro
/// config is over 256 KiB and timer_list scales with the CPU count — so it
/// is kept off the stack and generous. Callers copy out what they keep.
var g_file_buf: [8 * 1024 * 1024]u8 = undefined;

fn readFileIntoBuffer(path: []const u8, buf: []u8) !usize {
    const file = try Io.Dir.openFileAbsolute(g_io, path, .{});
    defer file.close(g_io);
    return try file.readPositionalAll(g_io, buf, 0);
}

fn trimWs(s: []const u8) []const u8 {
    return mem.trim(u8, s, &[_]u8{ ' ', '\n', '\r', '\t' });
}

/// The error for a failed write(2) to a cgroup or sysfs file.
fn sysfsWriteError(e: linux.E) anyerror {
    return switch (e) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .INVAL, .RANGE => error.InvalidArgument,
        .BUSY => error.DeviceBusy,
        .NOSPC => error.NoSpaceLeft,
        .NOENT, .NODEV, .SRCH => error.FileNotFound,
        .ROFS => error.ReadOnlyFileSystem,
        .OPNOTSUPP => error.OperationNotSupported,
        else => error.Unexpected,
    };
}

test "sysfsWriteError tells permission problems from rejected values" {
    const testing = std.testing;

    try testing.expectEqual(error.AccessDenied, sysfsWriteError(.ACCES));
    try testing.expectEqual(error.PermissionDenied, sysfsWriteError(.PERM));
    try testing.expectEqual(error.InvalidArgument, sysfsWriteError(.INVAL));
    try testing.expectEqual(error.InvalidArgument, sysfsWriteError(.RANGE));
    try testing.expectEqual(error.DeviceBusy, sysfsWriteError(.BUSY));
    try testing.expectEqual(error.ReadOnlyFileSystem, sysfsWriteError(.ROFS));
    try testing.expectEqual(error.Unexpected, sysfsWriteError(.IO));
}

/// Write a value to a cgroup, sysfs or procfs file. The write goes straight
/// to the system call: these files answer a value they do not accept with
/// EINVAL, which the std writers treat as a bug in the caller.
fn writeSysfs(path: []const u8, data: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(g_io, path, .{ .mode = .write_only });
    defer file.close(g_io);

    while (true) {
        const rc = linux.write(file.handle, data.ptr, data.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                // These files take a value in one write or not at all.
                if (rc != data.len) return error.Unexpected;
                return;
            },
            .INTR => continue,
            else => |e| return sysfsWriteError(e),
        }
    }
}

test "writeSysfs reports a value the kernel rejects as InvalidArgument" {
    g_io = std.testing.io;
    // Like cpu.max, this file answers a value out of range with EINVAL.
    // The valid range is -1000..1000, so nothing is changed.
    try std.testing.expectError(error.InvalidArgument, writeSysfs("/proc/self/oom_score_adj", "99999"));
    try std.testing.expectError(error.FileNotFound, writeSysfs("/proc/self/no-such-file", "1"));
}

fn buildPath(buf: []u8, parts: []const []const u8) ![]const u8 {
    var pos: usize = 0;
    for (parts, 0..) |part, i| {
        if (pos + part.len + 1 > buf.len) return error.NoSpaceLeft;
        @memcpy(buf[pos .. pos + part.len], part);
        pos += part.len;
        if (i < parts.len - 1) {
            buf[pos] = '/';
            pos += 1;
        }
    }
    return buf[0..pos];
}

fn isErr(rc: usize) bool {
    return rc > std.math.maxInt(isize);
}

// ──────────────────────────────────────────────────────────────────────
// Shared memory via mmap
// ──────────────────────────────────────────────────────────────────────

fn mmapShared() ?*SharedState {
    const rc = linux.mmap(
        null,
        4096,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED, .ANONYMOUS = true },
        -1,
        0,
    );
    if (isErr(rc)) return null;
    const ptr: [*]u8 = @ptrFromInt(rc);
    const state: *SharedState = @ptrCast(@alignCast(ptr));
    state.* = .{ .ops = 0, .stop = 0, .stall = 0 };
    return state;
}

fn munmapShared(state: *SharedState) void {
    _ = linux.munmap(@ptrCast(@alignCast(state)), 4096);
}

// ──────────────────────────────────────────────────────────────────────
// CPU affinity
// ──────────────────────────────────────────────────────────────────────

fn setCpuAffinity(cpu: u32) void {
    var mask: [@typeInfo(linux.cpu_set_t).array.len]usize = @splat(0);
    const word_idx = cpu / (@sizeOf(usize) * 8);
    const bit_idx: std.math.Log2Int(usize) = @intCast(cpu % (@sizeOf(usize) * 8));
    if (word_idx < mask.len) {
        mask[word_idx] = @as(usize, 1) << bit_idx;
    }
    linux.sched_setaffinity(0, &mask) catch {};
}

// ──────────────────────────────────────────────────────────────────────
// Kernel detection
// ──────────────────────────────────────────────────────────────────────

fn detectKernel() KernelInfo {
    var info = KernelInfo{};

    var buf: [256]u8 = undefined;
    if (readFileIntoBuffer("/proc/version", &buf)) |n| {
        @memcpy(info.version[0..n], buf[0..n]);
        info.version_len = n;
    } else |_| {}

    var config_data: []const u8 = &.{};

    var uname_buf: [128]u8 = undefined;
    if (readFileIntoBuffer("/proc/sys/kernel/osrelease", &uname_buf)) |n| {
        const release = trimWs(uname_buf[0..n]);
        // Distro kernels ship the config in /boot; image-based systems
        // (ostree and the like) keep it next to the modules instead.
        const patterns = [_][]const u8{ "/boot/config-{s}", "/lib/modules/{s}/config" };
        inline for (patterns) |pattern| {
            if (config_data.len == 0) {
                var path_buf: [256]u8 = undefined;
                if (fmt.bufPrint(&path_buf, pattern, .{release})) |config_path| {
                    if (readFileIntoBuffer(config_path, &g_file_buf)) |cn| {
                        config_data = g_file_buf[0..cn];
                    } else |_| {}
                } else |_| {}
            }
        }
    } else |_| {}

    if (config_data.len > 0) {
        info.config_found = true;
        info.is_rt = mem.indexOf(u8, config_data, "CONFIG_PREEMPT_RT=y") != null;
        info.cfs_bandwidth_enabled = mem.indexOf(u8, config_data, "CONFIG_CFS_BANDWIDTH=y") != null;
        info.high_res_timers = mem.indexOf(u8, config_data, "CONFIG_HIGH_RES_TIMERS=y") != null;

        const label = if (info.is_rt)
            "PREEMPT_RT"
        else if (mem.indexOf(u8, config_data, "CONFIG_PREEMPT_DYNAMIC=y") != null)
            "PREEMPT_DYNAMIC"
        else if (mem.indexOf(u8, config_data, "CONFIG_PREEMPT=y") != null)
            "PREEMPT"
        else
            "NONE/VOLUNTARY";

        @memcpy(info.preempt_model[0..label.len], label);
        info.preempt_model_len = label.len;

        if (mem.indexOf(u8, config_data, "CONFIG_HZ=")) |idx| {
            const start = idx + "CONFIG_HZ=".len;
            var end = start;
            while (end < config_data.len and config_data[end] != '\n') : (end += 1) {}
            info.hz = fmt.parseInt(u32, config_data[start..end], 10) catch 0;
        }
    }

    var rt_buf: [8]u8 = undefined;
    if (readFileIntoBuffer("/sys/kernel/realtime", &rt_buf)) |n| {
        if (mem.eql(u8, trimWs(rt_buf[0..n]), "1")) info.is_rt = true;
    } else |_| {}

    return info;
}

// ──────────────────────────────────────────────────────────────────────
// Cgroup detection
// ──────────────────────────────────────────────────────────────────────

fn detectCgroup() CgroupInfo {
    var info = CgroupInfo{};
    const n = readFileIntoBuffer("/proc/mounts", &g_file_buf) catch return info;
    const mounts = g_file_buf[0..n];

    const has_v1_cpu = mem.indexOf(u8, mounts, "cgroup ") != null;
    const has_v2 = mem.indexOf(u8, mounts, "cgroup2 ") != null;

    // Prefer v1 when both are present (hybrid setup) — CFS bandwidth lives on v1
    if (has_v1_cpu) {
        var lines = mem.splitScalar(u8, mounts, '\n');
        while (lines.next()) |line| {
            if (mem.indexOf(u8, line, "cgroup") != null and mem.indexOf(u8, line, "cgroup2") == null and (mem.indexOf(u8, line, "cpu,cpuacct") != null or mem.indexOf(u8, line, ",cpu ") != null or mem.indexOf(u8, line, ",cpu,") != null)) {
                info.version = .v1;
                var fields = mem.splitScalar(u8, line, ' ');
                _ = fields.next();
                if (fields.next()) |mp| {
                    const len = @min(mp.len, info.cpu_cgroup_path.len);
                    @memcpy(info.cpu_cgroup_path[0..len], mp[0..len]);
                    info.cpu_cgroup_path_len = len;
                }
                break;
            }
        }
        if (info.version == .v1 and info.cpu_cgroup_path_len == 0) {
            const p = "/sys/fs/cgroup/cpu";
            @memcpy(info.cpu_cgroup_path[0..p.len], p);
            info.cpu_cgroup_path_len = p.len;
        }
    }

    // Fall back to v2 if no v1 cpu controller found
    if (info.version == .unknown and has_v2) {
        info.version = .v2;
        var lines = mem.splitScalar(u8, mounts, '\n');
        while (lines.next()) |line| {
            if (mem.indexOf(u8, line, "cgroup2") != null) {
                var fields = mem.splitScalar(u8, line, ' ');
                _ = fields.next();
                if (fields.next()) |mp| {
                    const len = @min(mp.len, info.cpu_cgroup_path.len);
                    @memcpy(info.cpu_cgroup_path[0..len], mp[0..len]);
                    info.cpu_cgroup_path_len = len;
                }
                break;
            }
        }
        if (info.cpu_cgroup_path_len == 0) {
            const p = "/sys/fs/cgroup";
            @memcpy(info.cpu_cgroup_path[0..p.len], p);
            info.cpu_cgroup_path_len = p.len;
        }
    }
    return info;
}

// ──────────────────────────────────────────────────────────────────────
// Timer detection from /proc/timer_list
// ──────────────────────────────────────────────────────────────────────

fn detectTimerMode() TimerInfo {
    const n = readFileIntoBuffer("/proc/timer_list", &g_file_buf) catch return .{};
    return parseTimerList(g_file_buf[0..n]);
}

/// Find the sched_cfs_period_timer entries in /proc/timer_list text and tell
/// whether they are queued on a hard or a soft hrtimer clock base.
///
/// The kernel prints, per CPU, one " clock N:" section per clock base and
/// lists the active timers under it as
///   " #0: <addr>, sched_cfs_period_timer, S:01"
/// The S: field is the timer *state*, not its mode. The mode shows only in
/// which base the timer sits: the first half of the bases (0..3) expire in
/// hard interrupt context, the second half (4..7, the *_SOFT bases) in
/// softirq context. A PREEMPT_RT kernel moves every timer not started with
/// HRTIMER_MODE_*_HARD to the soft bases.
fn parseTimerList(data: []const u8) TimerInfo {
    var info = TimerInfo{};
    var soft_count: u32 = 0;
    var hard_count: u32 = 0;
    var max_bases: u32 = 8;
    var clock: ?u32 = null;

    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = trimWs(raw_line);

        if (mem.startsWith(u8, line, "HRTIMER_MAX_CLOCK_BASES:")) {
            const val = trimWs(line["HRTIMER_MAX_CLOCK_BASES:".len..]);
            max_bases = fmt.parseInt(u32, val, 10) catch max_bases;
            continue;
        }
        if (mem.startsWith(u8, line, "cpu:")) {
            clock = null;
            continue;
        }
        if (mem.startsWith(u8, line, "clock ") and mem.endsWith(u8, line, ":")) {
            clock = fmt.parseInt(u32, line["clock ".len .. line.len - 1], 10) catch null;
            continue;
        }
        if (mem.indexOf(u8, line, "sched_cfs_period_timer") == null) continue;

        info.found = true;
        info.count += 1;
        const base_kind: []const u8 = if (clock) |c| blk: {
            if (c >= max_bases / 2) {
                soft_count += 1;
                break :blk "soft";
            }
            hard_count += 1;
            break :blk "hard";
        } else "unknown";

        const room = info.raw_entries[info.raw_entries_len..];
        const entry = if (clock) |c|
            fmt.bufPrint(room, "{s}  [clock {d}: {s} base]\n", .{ line, c, base_kind })
        else
            fmt.bufPrint(room, "{s}  [clock base unknown]\n", .{line});
        if (entry) |e| info.raw_entries_len += e.len else |_| {}
    }

    if (soft_count > 0) {
        info.mode = .soft;
    } else if (hard_count > 0) {
        info.mode = .hard;
    }
    return info;
}

test "parseTimerList: timer on a hard clock base" {
    const text =
        \\Timer List Version: v0.9
        \\HRTIMER_MAX_CLOCK_BASES: 8
        \\now at 1234567890 nsecs
        \\
        \\cpu: 0
        \\ clock 0:
        \\  .base:       0000000000000000
        \\  .index:      0
        \\  .resolution: 1 nsecs
        \\  .get_time:   ktime_get
        \\  .offset:     0 nsecs
        \\active timers:
        \\ #0: <0000000000000000>, tick_nohz_handler, S:01
        \\ # expires at 1234568000-1234568000 nsecs [in 110 to 110 nsecs]
        \\ #1: <0000000000000000>, sched_cfs_period_timer, S:01
        \\ # expires at 1234569000-1234569000 nsecs [in 1110 to 1110 nsecs]
        \\ clock 4:
        \\  .base:       0000000000000000
        \\  .index:      4
        \\active timers:
        \\ #0: <0000000000000000>, hrtimer_wakeup, S:01
        \\
    ;
    const info = parseTimerList(text);
    try std.testing.expect(info.found);
    try std.testing.expectEqual(@as(u32, 1), info.count);
    try std.testing.expectEqual(TimerMode.hard, info.mode);
    try std.testing.expect(mem.indexOf(u8, info.raw_entries[0..info.raw_entries_len], "[clock 0: hard base]") != null);
}

test "parseTimerList: timer on a soft clock base" {
    // The S: state field is present here too and must not decide the mode.
    const text =
        \\HRTIMER_MAX_CLOCK_BASES: 8
        \\cpu: 0
        \\ clock 0:
        \\active timers:
        \\ #0: <0000000000000000>, tick_nohz_handler, S:01
        \\ clock 4:
        \\active timers:
        \\ #0: <0000000000000000>, sched_cfs_period_timer, S:01
        \\cpu: 1
        \\ clock 0:
        \\active timers:
        \\ clock 4:
        \\active timers:
        \\ #0: <0000000000000000>, sched_cfs_period_timer, S:01
        \\
    ;
    const info = parseTimerList(text);
    try std.testing.expect(info.found);
    try std.testing.expectEqual(@as(u32, 2), info.count);
    try std.testing.expectEqual(TimerMode.soft, info.mode);
}

test "parseTimerList: a soft entry on any CPU wins over hard ones" {
    const text =
        \\cpu: 0
        \\ clock 0:
        \\ #0: <0000000000000000>, sched_cfs_period_timer, S:01
        \\cpu: 1
        \\ clock 4:
        \\ #0: <0000000000000000>, sched_cfs_period_timer, S:01
        \\
    ;
    try std.testing.expectEqual(TimerMode.soft, parseTimerList(text).mode);
}

test "parseTimerList: no period timer, or no clock section" {
    const none = parseTimerList("cpu: 0\n clock 0:\n #0: <0>, tick_nohz_handler, S:01\n");
    try std.testing.expect(!none.found);
    try std.testing.expectEqual(TimerMode.unknown, none.mode);

    const orphan = parseTimerList(" #0: <0>, sched_cfs_period_timer, S:01\n");
    try std.testing.expect(orphan.found);
    try std.testing.expectEqual(TimerMode.unknown, orphan.mode);
}

test "parseTimerList: honours HRTIMER_MAX_CLOCK_BASES" {
    const text =
        \\HRTIMER_MAX_CLOCK_BASES: 4
        \\cpu: 0
        \\ clock 2:
        \\ #0: <0000000000000000>, sched_cfs_period_timer, S:01
        \\
    ;
    try std.testing.expectEqual(TimerMode.soft, parseTimerList(text).mode);
}

// ──────────────────────────────────────────────────────────────────────
// Cgroup management
// ──────────────────────────────────────────────────────────────────────

const TEST_CGROUP = "cfs_bw_replenish_test";

fn setupTestCgroup(base: []const u8, ver: CgroupVersion, quota: u32, period: u32) !void {
    var dir_buf: [512]u8 = undefined;
    const dir = try buildPath(&dir_buf, &.{ base, TEST_CGROUP });
    Io.Dir.createDirAbsolute(g_io, dir, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    if (ver == .v2) {
        var sub_buf: [512]u8 = undefined;
        const sub = try buildPath(&sub_buf, &.{ base, "cgroup.subtree_control" });
        writeSysfs(sub, "+cpu") catch {};

        var max_buf: [512]u8 = undefined;
        const max_path = try buildPath(&max_buf, &.{ dir, "cpu.max" });
        var val_buf: [64]u8 = undefined;
        const val = fmt.bufPrint(&val_buf, "{d} {d}", .{ quota, period }) catch return error.NoSpaceLeft;
        try writeSysfs(max_path, val);
    } else {
        var q_buf: [512]u8 = undefined;
        const q_path = try buildPath(&q_buf, &.{ dir, "cpu.cfs_quota_us" });
        var qv_buf: [32]u8 = undefined;
        try writeSysfs(q_path, fmt.bufPrint(&qv_buf, "{d}", .{quota}) catch return error.NoSpaceLeft);

        var p_buf: [512]u8 = undefined;
        const p_path = try buildPath(&p_buf, &.{ dir, "cpu.cfs_period_us" });
        var pv_buf: [32]u8 = undefined;
        try writeSysfs(p_path, fmt.bufPrint(&pv_buf, "{d}", .{period}) catch return error.NoSpaceLeft);
    }
}

/// What to tell the user when the test cgroup could not be set up.
fn setupFailureHint(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "Requires root privileges",
        error.InvalidArgument => "The kernel rejected the --quota/--period values; it takes a quota of at least 1000 us and a period of 1000 to 1000000 us",
        error.FileNotFound => "No CPU bandwidth files in the cgroup: is the cpu controller enabled there?",
        error.ReadOnlyFileSystem => "The cgroup filesystem is mounted read-only",
        else => "Unexpected error while creating the test cgroup or setting its CPU limit",
    };
}

test "setupFailureHint blames privileges only for permission errors" {
    const testing = std.testing;
    const root_hint = "Requires root privileges";

    try testing.expectEqualStrings(root_hint, setupFailureHint(error.AccessDenied));
    try testing.expectEqualStrings(root_hint, setupFailureHint(error.PermissionDenied));

    const others = [_]anyerror{
        error.InvalidArgument, error.FileNotFound, error.ReadOnlyFileSystem,
        error.DeviceBusy,      error.Unexpected,   error.NoSpaceLeft,
    };
    for (others) |err| {
        try testing.expect(mem.indexOf(u8, setupFailureHint(err), "root") == null);
    }
    try testing.expect(mem.indexOf(u8, setupFailureHint(error.InvalidArgument), "--quota/--period") != null);
}

fn addPidToCgroup(base: []const u8, pid: i32) !void {
    var pid_buf: [32]u8 = undefined;
    const pid_str = fmt.bufPrint(&pid_buf, "{d}", .{pid}) catch return error.NoSpaceLeft;
    var path_buf: [512]u8 = undefined;
    const procs = try buildPath(&path_buf, &.{ base, TEST_CGROUP, "cgroup.procs" });
    writeSysfs(procs, pid_str) catch {
        var t_buf: [512]u8 = undefined;
        const tasks = try buildPath(&t_buf, &.{ base, TEST_CGROUP, "tasks" });
        try writeSysfs(tasks, pid_str);
    };
}

fn movePidToRoot(base: []const u8, pid: i32) void {
    var pid_buf: [32]u8 = undefined;
    const pid_str = fmt.bufPrint(&pid_buf, "{d}", .{pid}) catch return;
    var path_buf: [512]u8 = undefined;
    const procs = buildPath(&path_buf, &.{ base, "cgroup.procs" }) catch return;
    writeSysfs(procs, pid_str) catch {};
}

const ThrottleStats = struct { nr_periods: u64 = 0, nr_throttled: u64 = 0, throttled_time: u64 = 0 };

fn readThrottleStats(base: []const u8, ver: CgroupVersion) ThrottleStats {
    var r = ThrottleStats{};
    var sp_buf: [512]u8 = undefined;
    const sp = buildPath(&sp_buf, &.{ base, TEST_CGROUP, "cpu.stat" }) catch return r;
    var buf: [4096]u8 = undefined;
    const n = readFileIntoBuffer(sp, &buf) catch return r;
    const tkey = if (ver == .v2) "throttled_usec " else "throttled_time ";
    var lines = mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "nr_throttled "))
            r.nr_throttled = fmt.parseInt(u64, line["nr_throttled ".len..], 10) catch 0
        else if (mem.startsWith(u8, line, tkey))
            r.throttled_time = fmt.parseInt(u64, line[tkey.len..], 10) catch 0
        else if (mem.startsWith(u8, line, "nr_periods "))
            r.nr_periods = fmt.parseInt(u64, line["nr_periods ".len..], 10) catch 0;
    }
    return r;
}

/// How long to keep trying to remove the test cgroup: the kernel refuses
/// with EBUSY while a task is still in it, and a killed worker (or the last
/// child of a fork worker) can take a moment to finish exiting.
const CLEANUP_ATTEMPTS = 20;
const CLEANUP_PAUSE_NS = 50_000_000;

/// Call `ctx.remove()` until it succeeds, at most `max_attempts` times,
/// with a `ctx.pause()` after each attempt that failed because the directory
/// is still in use. Any other failure is returned at once, as is the last
/// "in use" one. A directory that is already gone counts as removed.
fn removeWithRetry(ctx: anytype, max_attempts: u32) anyerror!void {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        if (ctx.remove()) |_| {
            return;
        } else |err| switch (err) {
            error.FileNotFound => return,
            error.FileBusy, error.DirNotEmpty => {
                if (attempt >= max_attempts) return err;
                ctx.pause();
            },
            else => return err,
        }
    }
}

test "removeWithRetry retries only while the directory is busy, and not forever" {
    const testing = std.testing;

    const Fake = struct {
        /// The first `failures` calls of remove() fail with `err`.
        failures: u32,
        err: anyerror = error.FileBusy,
        calls: u32 = 0,
        pauses: u32 = 0,

        fn remove(self: *@This()) anyerror!void {
            self.calls += 1;
            if (self.calls <= self.failures) return self.err;
        }
        fn pause(self: *@This()) void {
            self.pauses += 1;
        }
    };

    // Removed at the first attempt: no pause.
    var ok = Fake{ .failures = 0 };
    try removeWithRetry(&ok, 5);
    try testing.expectEqual(@as(u32, 1), ok.calls);
    try testing.expectEqual(@as(u32, 0), ok.pauses);

    // Busy twice (a worker still exiting), then removed.
    var busy = Fake{ .failures = 2 };
    try removeWithRetry(&busy, 5);
    try testing.expectEqual(@as(u32, 3), busy.calls);
    try testing.expectEqual(@as(u32, 2), busy.pauses);

    // Removed at the very last attempt.
    var last = Fake{ .failures = 4 };
    try removeWithRetry(&last, 5);
    try testing.expectEqual(@as(u32, 5), last.calls);

    // Still busy after the last attempt: give up and say why, without a
    // pause after the final attempt.
    var stuck = Fake{ .failures = 1000 };
    try testing.expectError(error.FileBusy, removeWithRetry(&stuck, 5));
    try testing.expectEqual(@as(u32, 5), stuck.calls);
    try testing.expectEqual(@as(u32, 4), stuck.pauses);

    var not_empty = Fake{ .failures = 1000, .err = error.DirNotEmpty };
    try testing.expectError(error.DirNotEmpty, removeWithRetry(&not_empty, 3));
    try testing.expectEqual(@as(u32, 3), not_empty.calls);

    // Waiting does not help against a permission error.
    var denied = Fake{ .failures = 1000, .err = error.AccessDenied };
    try testing.expectError(error.AccessDenied, removeWithRetry(&denied, 5));
    try testing.expectEqual(@as(u32, 1), denied.calls);
    try testing.expectEqual(@as(u32, 0), denied.pauses);

    // Already gone is as good as removed.
    var gone = Fake{ .failures = 1, .err = error.FileNotFound };
    try removeWithRetry(&gone, 5);
    try testing.expectEqual(@as(u32, 1), gone.calls);
}

const CgroupRemover = struct {
    path: []const u8,

    fn remove(self: *const CgroupRemover) anyerror!void {
        return Io.Dir.deleteDirAbsolute(g_io, self.path);
    }
    fn pause(_: *const CgroupRemover) void {
        var ts = linux.timespec{ .sec = 0, .nsec = CLEANUP_PAUSE_NS };
        _ = linux.nanosleep(&ts, null);
    }
};

/// Remove the test cgroup, waiting briefly for tasks that are still on
/// their way out of it. Fails if it is still there afterwards.
fn cleanupTestCgroup(base: []const u8) anyerror!void {
    var d_buf: [512]u8 = undefined;
    const d = try buildPath(&d_buf, &.{ base, TEST_CGROUP });
    const remover = CgroupRemover{ .path = d };
    return removeWithRetry(&remover, CLEANUP_ATTEMPTS);
}

test "cleanupTestCgroup removes the directory and accepts that it is gone" {
    g_io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(g_io, TEST_CGROUP, .default_dir);

    var base_buf: [512]u8 = undefined;
    const base_len = try tmp.dir.realPath(g_io, &base_buf);
    const base = base_buf[0..base_len];

    try cleanupTestCgroup(base);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(g_io, TEST_CGROUP, .{}));
    // A second removal finds nothing to do.
    try cleanupTestCgroup(base);
}

// ──────────────────────────────────────────────────────────────────────
// Child worker: epoll churn (reproduces ep->lock contention)
//
// Strategy for triggering the deadlock on PREEMPT_RT:
//
// The deadlock requires a task to be throttled by CFS bandwidth while
// holding (or waiting for) ep->lock, preventing ksoftirqd from running
// sched_cfs_period_timer to replenish the quota.
//
// We use three worker roles on the SAME CPU:
//   - Mutators: rapid epoll_ctl ADD/DEL (takes ep->lock write)
//   - Writers:  write to pipes to trigger ep_poll_callback (ep->lock read)
//   - Waiters:  epoll_wait with timeout (holds ep->lock read during check)
//
// The roles are handed out in that order by worker index (epollRole), so
// every round runs the same mix.
//
// All workers are in the throttled cgroup, so they get throttled frequently.
// When a mutator is throttled while the kernel is inside ep_insert/ep_remove
// (holding ep->lock write), other tasks waiting for ep->lock pile up,
// and ksoftirqd (which runs sched_cfs_period_timer on RT) cannot get
// scheduled on the pinned CPU -> deadlock.
// ──────────────────────────────────────────────────────────────────────

const EpollRole = enum { mutator, writer, waiter };

/// The role of the epoll worker with the given index (0 for the first one
/// started in a round). The roles rotate, so a round with n epoll workers
/// always has the same mix: the first is a mutator, the second a writer, the
/// third a waiter, and so on. A mutator comes first because it is the one
/// that takes ep->lock for writing; a writer second because it is what makes
/// the lock contended from the wake-up path.
fn epollRole(index: u32) EpollRole {
    return switch (index % 3) {
        0 => .mutator,
        1 => .writer,
        else => .waiter,
    };
}

test "epollRole gives every round the same mix of roles" {
    const testing = std.testing;

    try testing.expectEqual(EpollRole.mutator, epollRole(0));
    try testing.expectEqual(EpollRole.writer, epollRole(1));
    try testing.expectEqual(EpollRole.waiter, epollRole(2));
    try testing.expectEqual(EpollRole.mutator, epollRole(3));

    // With n workers the role counts differ by at most one, and no role is
    // missing once there are three workers.
    var n: u32 = 1;
    while (n <= MAX_WORKERS) : (n += 1) {
        var counts = [_]u32{ 0, 0, 0 };
        for (0..n) |i| counts[@backingInt(epollRole(@intCast(i)))] += 1;
        const lo = @min(counts[0], counts[1], counts[2]);
        const hi = @max(counts[0], counts[1], counts[2]);
        try testing.expect(hi - lo <= 1);
        try testing.expect(counts[0] >= 1);
        if (n >= 2) try testing.expect(counts[1] >= 1);
        if (n >= 3) try testing.expect(lo >= 1);
    }
}

fn workerEpollChurn(shared: *SharedState, shared_epfd: i32, cpu: u32, num_fds: u32, role: EpollRole) noreturn {
    setCpuAffinity(cpu);
    _ = linux.unshare(linux.CLONE.NEWCGROUP);

    // Create per-worker pipe pairs
    const max_fds = @min(num_fds, MAX_FDS_PER_WORKER);
    var pipe_r: [MAX_FDS_PER_WORKER]i32 = undefined;
    var pipe_w: [MAX_FDS_PER_WORKER]i32 = undefined;
    var actual: u32 = 0;

    // Non-blocking: the drain loops below read pipes that may be empty and
    // must not sleep there, or the worker never sees the stop flag again.
    for (0..max_fds) |i| {
        var p: [2]i32 = undefined;
        if (!isErr(linux.pipe2(&p, .{ .NONBLOCK = true }))) {
            pipe_r[i] = p[0];
            pipe_w[i] = p[1];
            actual += 1;
        } else break;
    }

    if (actual == 0) linux.exit(1);

    var ev: linux.epoll_event = .{ .events = EPOLLIN | EPOLLET, .data = .{ .fd = 0 } };
    var ev_buf: [64]linux.epoll_event = undefined;

    switch (role) {
        .mutator => {
            // MUTATOR: rapid ADD/DEL cycles — holds ep->lock WRITE briefly but often
            // Goal: be throttled while inside epoll_ctl (holding ep->lock)
            while (@atomicLoad(u32, &shared.stop, .acquire) == 0) {
                // ADD all fds in a tight loop — each takes ep->lock write
                for (0..actual) |i| {
                    ev.data.fd = pipe_r[i];
                    _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_ADD, pipe_r[i], &ev);
                    _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);
                }
                // DEL all — each takes ep->lock write
                for (0..actual) |i| {
                    _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_DEL, pipe_r[i], null);
                    _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);
                }
            }
        },
        .waiter => {
            // WAITER: blocking epoll_wait — holds ep->lock read during entry/exit
            // and keeps the task scheduled on the CPU, competing with ksoftirqd
            for (0..actual) |i| {
                ev.data.fd = pipe_r[i];
                _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_ADD, pipe_r[i], &ev);
            }
            while (@atomicLoad(u32, &shared.stop, .acquire) == 0) {
                _ = linux.epoll_wait(shared_epfd, &ev_buf, 64, 100);
                _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);
                var drain: [64]u8 = undefined;
                for (0..actual) |i| {
                    _ = linux.syscall3(.read, @as(usize, @bitCast(@as(isize, pipe_r[i]))), @intFromPtr(&drain), 64);
                }
            }
            for (0..actual) |i| {
                _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_DEL, pipe_r[i], null);
            }
        },
        .writer => {
            // WRITER: write to pipes to trigger ep_poll_callback (ep->lock read)
            for (0..actual) |i| {
                ev.data.fd = pipe_r[i];
                _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_ADD, pipe_r[i], &ev);
            }
            const byte = [1]u8{42};
            while (@atomicLoad(u32, &shared.stop, .acquire) == 0) {
                for (0..actual) |i| {
                    _ = linux.syscall3(.write, @as(usize, @bitCast(@as(isize, pipe_w[i]))), @intFromPtr(&byte), 1);
                    _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);
                }
                var drain: [64]u8 = undefined;
                for (0..actual) |i| {
                    _ = linux.syscall3(.read, @as(usize, @bitCast(@as(isize, pipe_r[i]))), @intFromPtr(&drain), 64);
                }
                for (0..5) |_| {
                    _ = linux.epoll_wait(shared_epfd, &ev_buf, 64, 0);
                    _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);
                    if (@atomicLoad(u32, &shared.stop, .acquire) != 0) break;
                }
            }
            for (0..actual) |i| {
                _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_DEL, pipe_r[i], null);
            }
        },
    }

    for (0..actual) |i| {
        _ = linux.close(pipe_r[i]);
        _ = linux.close(pipe_w[i]);
    }
    linux.exit(0);
}

// ──────────────────────────────────────────────────────────────────────

fn workerNetlinkChurn(shared: *SharedState, shared_epfd: i32, cpu: u32) noreturn {
    setCpuAffinity(cpu);
    _ = linux.unshare(linux.CLONE.NEWCGROUP);

    const protocols = [_]u32{ NETLINK_ROUTE, NETLINK_KOBJECT, NETLINK_GENERIC };

    while (@atomicLoad(u32, &shared.stop, .acquire) == 0) {
        for (protocols) |proto| {
            if (@atomicLoad(u32, &shared.stop, .acquire) != 0) break;

            const rc = linux.socket(AF_NETLINK, SOCK_RAW, proto);
            if (isErr(rc)) continue;
            const fd: i32 = @intCast(rc);

            // Bind → takes nl_table_lock
            var sa = SockaddrNl{};
            _ = linux.bind(fd, @ptrCast(&sa), @sizeOf(SockaddrNl));
            _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);

            // Brief epoll registration → cross-lock contention
            var ev: linux.epoll_event = .{ .events = EPOLLIN, .data = .{ .fd = fd } };
            _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_ADD, fd, &ev);
            _ = linux.epoll_ctl(shared_epfd, EPOLL_CTL_DEL, fd, null);
            _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);

            _ = linux.close(fd);
        }
    }
    linux.exit(0);
}

// ──────────────────────────────────────────────────────────────────────
// Child worker: fork churn (reproduces tasklist_lock contention)
//
// On PREEMPT_RT, tasklist_lock is a rwlock which becomes rwsem (no PI
// for readers). fork() takes tasklist_lock write, exit() takes it write.
// If a task is throttled while holding tasklist_lock, ksoftirqd may be
// unable to run sched_cfs_period_timer if it needs tasklist_lock.
//
// Additionally exercises mmap_lock (rwsem) and various VFS locks
// through the process creation/teardown path.
// ──────────────────────────────────────────────────────────────────────

fn workerForkChurn(shared: *SharedState, cpu: u32) noreturn {
    setCpuAffinity(cpu);
    _ = linux.unshare(linux.CLONE.NEWCGROUP);

    while (@atomicLoad(u32, &shared.stop, .acquire) == 0) {
        const pid = linux.fork();
        if (pid == 0) {
            // Child: do a tiny bit of work to exercise mmap_lock, then exit
            // mmap() + munmap() takes mmap_lock write (rwsem, no PI on RT)
            const rc = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
            if (!isErr(rc)) {
                _ = linux.munmap(@ptrFromInt(rc), 4096);
            }
            linux.exit(0);
        }
        if (!isErr(pid)) {
            // Reap child immediately — waitpid also touches tasklist_lock
            var status: i32 = 0;
            _ = linux.waitpid(@intCast(pid), &status, 0);
            _ = @atomicRmw(u64, &shared.ops, .Add, 1, .monotonic);
        }
    }
    linux.exit(0);
}

// ──────────────────────────────────────────────────────────────────────
// Round execution: fork workers, monitor for stalls, collect results
// ──────────────────────────────────────────────────────────────────────

/// Fork one worker that waits for the go signal and then runs `kind`.
/// `index` counts the workers of that kind started so far in the round.
/// Returns the child pid, or null if the worker could not be started or
/// could not be placed in the test cgroup.
fn spawnWorker(
    kind: WorkerKind,
    index: u32,
    cfg: Config,
    cgroup_base: []const u8,
    shared: *SharedState,
    shared_epfd: i32,
    go_pipe: [2]i32,
) ?i32 {
    const parent_pid = linux.getpid();
    const pid_rc = linux.fork();
    if (pid_rc == 0) {
        detachWorkerFromParent(parent_pid);
        // Child: close write end of go pipe, wait for go signal
        _ = linux.close(go_pipe[1]);
        var go_buf: [1]u8 = undefined;
        // Blocks until the parent closes the write end (EOF).
        _ = linux.read(go_pipe[0], &go_buf, go_buf.len);
        _ = linux.close(go_pipe[0]);
        switch (kind) {
            .epoll_churn => workerEpollChurn(shared, shared_epfd, cfg.cpu, cfg.fds, epollRole(index)),
            .netlink_churn => workerNetlinkChurn(shared, shared_epfd, cfg.cpu),
            .fork_churn => workerForkChurn(shared, cfg.cpu),
        }
    }
    if (isErr(pid_rc)) return null;
    const child_pid: i32 = @intCast(pid_rc);

    // Baseline mode has no test cgroup to join.
    if (cfg.skip_cgroup) return child_pid;

    // Add child to throttled cgroup
    addPidToCgroup(cgroup_base, child_pid) catch {
        // A worker outside the cgroup would run unthrottled and skew the
        // round, so drop it (and reap it, to not leave a zombie behind).
        _ = linux.kill(child_pid, .KILL);
        var status: i32 = 0;
        _ = linux.waitpid(child_pid, &status, 0);
        return null;
    };
    return child_pid;
}

fn runRound(cfg: Config, cgroup_base: []const u8, cg_ver: CgroupVersion, shared: *SharedState) RoundResult {
    var result = RoundResult{};

    // Reset shared state
    @atomicStore(u64, &shared.ops, 0, .release);
    @atomicStore(u32, &shared.stop, 0, .release);
    @atomicStore(u32, &shared.stall, 0, .release);

    // Create shared epoll fd (inherited by all children)
    const epoll_rc = linux.epoll_create1(0);
    if (isErr(epoll_rc)) return result;
    const shared_epfd: i32 = @intCast(epoll_rc);

    // Create go-signal pipe: children block on read; parent closes write to start all
    var go_pipe: [2]i32 = undefined;
    if (isErr(linux.pipe2(&go_pipe, .{}))) {
        _ = linux.close(shared_epfd);
        return result;
    }

    // Read throttle stats before
    const before: ThrottleStats = if (cfg.skip_cgroup) .{} else readThrottleStats(cgroup_base, cg_ver);

    // Fork workers — split into epoll, netlink, and fork churn
    const fork_workers: u32 = @min(8, cfg.workers / 4 + 1);
    const netlink_workers: u32 = @min(4, cfg.workers / 8 + 1);
    const epoll_workers: u32 = if (cfg.workers > fork_workers + netlink_workers) cfg.workers - fork_workers - netlink_workers else 1;
    const total_workers = epoll_workers + netlink_workers + fork_workers;
    result.num_workers = total_workers;
    result.num_epoll = epoll_workers;
    result.num_netlink = netlink_workers;
    result.num_fork = fork_workers;

    var child_pids: [MAX_WORKERS]i32 = undefined;
    var num_children: u32 = 0;

    const plan = [_]struct { kind: WorkerKind, count: u32 }{
        .{ .kind = .epoll_churn, .count = epoll_workers },
        .{ .kind = .netlink_churn, .count = netlink_workers },
        .{ .kind = .fork_churn, .count = fork_workers },
    };
    for (plan) |entry| {
        for (0..entry.count) |index| {
            if (num_children >= child_pids.len) break;
            if (spawnWorker(entry.kind, @intCast(index), cfg, cgroup_base, shared, shared_epfd, go_pipe)) |child_pid| {
                child_pids[num_children] = child_pid;
                num_children += 1;
            }
        }
    }
    result.started_workers = num_children;

    // Start all workers: close write end of go pipe → children get EOF
    const start_time = nowNs();
    _ = linux.close(go_pipe[1]);
    _ = linux.close(go_pipe[0]);

    // Monitor loop: check ops throughput, detect stalls, sample timer_list
    var last_ops: u64 = 0;
    var stall_count: u32 = 0;
    var timer_sampled = false;
    const run_ns: u64 = @as(u64, cfg.run_secs) * 1_000_000_000;
    const timeout_ns: u64 = @as(u64, cfg.timeout_secs) * 1_000_000_000;

    // stderr for live progress (doesn't interfere with stdout table)
    var stderr_buf: [512]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(g_io, &stderr_buf);
    const sw = &stderr_writer.interface;

    while (true) {
        // Sleep 2 seconds
        var ts = linux.timespec{ .sec = 2, .nsec = 0 };
        _ = linux.nanosleep(&ts, null);

        const now = nowNs();
        const elapsed = now -| start_time;
        const elapsed_secs: u64 = elapsed / 1_000_000_000;

        const cur_ops = @atomicLoad(u64, &shared.ops, .acquire);
        const delta_ops = cur_ops -| last_ops;
        const delta_ops_s = delta_ops / 2; // 2-second interval

        // Live progress on stderr
        sw.print("\r\x1b[K  {s}[{d}s]{s} ops={d}  Δ={d}/s  timer={s}", .{
            DIM,
            elapsed_secs,
            RST,
            cur_ops,
            delta_ops_s,
            if (timer_sampled) switch (result.timer_mode) {
                .hard => GRN ++ "HARD" ++ RST,
                .soft => YEL ++ "SOFT" ++ RST,
                .unknown => DIM ++ "?" ++ RST,
            } else DIM ++ "..." ++ RST,
        }) catch {};
        sw.flush() catch {};

        // Sample /proc/timer_list while cgroup is active and workers are throttled
        // This is the only reliable window to observe sched_cfs_period_timer
        // Retry every iteration — timer may appear/disappear between samples
        if (cur_ops > 100) {
            const ti = detectTimerMode();
            if (ti.found) {
                result.timer_mode = ti.mode;
                timer_sampled = true;
            }
        }

        const stalled = cur_ops == last_ops and cur_ops > 0;
        if (stalled) {
            stall_count += 1;
            if (stall_count >= 3) {
                // No progress for 6+ seconds = deadlock/stall
                result.deadlocked = true;
                break;
            }
        } else {
            stall_count = 0;
        }
        last_ops = cur_ops;

        if (elapsed >= run_ns) break;

        // Early exit on SIGINT/SIGTERM: the round did not run its full time.
        if (@atomicLoad(u32, &g_interrupted, .acquire) != 0) {
            result.interrupted = true;
            break;
        }
        if (elapsed >= timeout_ns) {
            // Cut the round short; only a round that had stopped making
            // progress counts as a stall.
            if (stalled) result.deadlocked = true;
            break;
        }
    }
    // Clear progress line
    sw.print("\r\x1b[K", .{}) catch {};
    sw.flush() catch {};

    result.stall_count = stall_count;
    result.total_ops = @atomicLoad(u64, &shared.ops, .acquire);

    const end_time = nowNs();
    result.wall_time_ns = end_time -| start_time;

    // Stop workers
    @atomicStore(u32, &shared.stop, 1, .release);

    // Brief wait then kill stragglers
    var wait_ts = linux.timespec{ .sec = 0, .nsec = 500_000_000 };
    _ = linux.nanosleep(&wait_ts, null);

    for (0..num_children) |i| {
        var status: i32 = 0;
        const wr = linux.waitpid(child_pids[i], &status, WNOHANG);
        if (wr == 0) {
            // Still running → kill
            _ = linux.kill(child_pids[i], .TERM); // SIGTERM
        }
    }

    wait_ts = linux.timespec{ .sec = 0, .nsec = 200_000_000 };
    _ = linux.nanosleep(&wait_ts, null);

    for (0..num_children) |i| {
        var status: i32 = 0;
        const wr = linux.waitpid(child_pids[i], &status, WNOHANG);
        if (wr == 0) {
            _ = linux.kill(child_pids[i], .KILL); // SIGKILL
            _ = linux.waitpid(child_pids[i], &status, 0);
        }
    }

    // Move any leftover PIDs out of cgroup
    if (!cfg.skip_cgroup) {
        for (0..num_children) |i| {
            movePidToRoot(cgroup_base, child_pids[i]);
        }
    }

    // Read throttle stats after
    const after: ThrottleStats = if (cfg.skip_cgroup) .{} else readThrottleStats(cgroup_base, cg_ver);
    result.nr_periods = after.nr_periods -| before.nr_periods;
    result.nr_throttled = after.nr_throttled -| before.nr_throttled;
    result.throttled_time = after.throttled_time -| before.throttled_time;

    _ = linux.close(shared_epfd);
    return result;
}

// ──────────────────────────────────────────────────────────────────────
// Patch status
// ──────────────────────────────────────────────────────────────────────

fn determinePatchStatus(kernel: *const KernelInfo, timer: *const TimerInfo) PatchStatus {
    // The option counts as disabled only when a kernel config was read; main
    // carries on without one, and the timer then speaks for itself.
    if (kernel.config_found and !kernel.cfs_bandwidth_enabled) return .not_applicable;
    if (!timer.found) return .indeterminate;
    return switch (timer.mode) {
        // Without PREEMPT_RT every hrtimer not explicitly marked soft sits on
        // a hard base, so a hard timer says nothing about the patch there.
        .hard => if (kernel.is_rt) .applied else .not_observable,
        .soft => .not_applied,
        .unknown => .indeterminate,
    };
}

test "determinePatchStatus" {
    const rt = KernelInfo{ .cfs_bandwidth_enabled = true, .is_rt = true };
    const non_rt = KernelInfo{ .cfs_bandwidth_enabled = true, .is_rt = false };
    const no_bw = KernelInfo{ .cfs_bandwidth_enabled = false, .is_rt = true, .config_found = true };
    const no_config = KernelInfo{ .cfs_bandwidth_enabled = false, .is_rt = true, .config_found = false };
    const hard = TimerInfo{ .found = true, .mode = .hard };
    const soft = TimerInfo{ .found = true, .mode = .soft };
    const none = TimerInfo{};

    try std.testing.expectEqual(PatchStatus.applied, determinePatchStatus(&rt, &hard));
    try std.testing.expectEqual(PatchStatus.not_applied, determinePatchStatus(&rt, &soft));
    try std.testing.expectEqual(PatchStatus.not_observable, determinePatchStatus(&non_rt, &hard));
    try std.testing.expectEqual(PatchStatus.not_applied, determinePatchStatus(&non_rt, &soft));
    try std.testing.expectEqual(PatchStatus.indeterminate, determinePatchStatus(&rt, &none));
    try std.testing.expectEqual(PatchStatus.not_applicable, determinePatchStatus(&no_bw, &hard));
    // An unreadable kernel config says nothing about CONFIG_CFS_BANDWIDTH.
    try std.testing.expectEqual(PatchStatus.applied, determinePatchStatus(&no_config, &hard));
    try std.testing.expectEqual(PatchStatus.not_applied, determinePatchStatus(&no_config, &soft));
    try std.testing.expectEqual(PatchStatus.indeterminate, determinePatchStatus(&no_config, &none));
}

// ──────────────────────────────────────────────────────────────────────
// CLI arg parsing
// ──────────────────────────────────────────────────────────────────────

/// Upper bounds of the fixed-size tables the workers are tracked in.
const MAX_WORKERS = 128;
const MAX_FDS_PER_WORKER = 1000;

/// Exit status for anything that kept the test from running.
const EXIT_SETUP_ERROR = 2;

fn usageError(comptime format: []const u8, args: anytype) noreturn {
    var buf: [512]u8 = undefined;
    var writer = Io.File.stderr().writer(g_io, &buf);
    const w = &writer.interface;
    w.print("check-bw-replenish-timer: " ++ format ++ "\n", args) catch {};
    w.print("Try '--help' for the list of options.\n", .{}) catch {};
    w.flush() catch {};
    linux.exit(EXIT_SETUP_ERROR);
}

fn parseArgs(args: std.process.Args) Config {
    var cfg = Config{};
    const argv = args.vector;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = mem.span(argv[i]);
        if (mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h")) {
            var buf: [4096]u8 = undefined;
            var writer = Io.File.stdout().writer(g_io, &buf);
            const w = &writer.interface;
            w.print("Usage: check-bw-replenish-timer [OPTIONS]\n\n", .{}) catch {};
            w.print("Options:\n", .{}) catch {};
            w.print("  --cpu N          CPU to pin workers to (default: 0)\n", .{}) catch {};
            w.print("  --quota N        CFS bandwidth quota in us (default: 2000)\n", .{}) catch {};
            w.print("  --period N       CFS bandwidth period in us (default: 10000)\n", .{}) catch {};
            w.print("  --workers N      Number of worker processes, 1-128 (default: 16)\n", .{}) catch {};
            w.print("  --fds N          Pipe pairs per epoll worker, 1-1000 (default: 1000)\n", .{}) catch {};
            w.print("  --rounds N       Number of test rounds (default: 10)\n", .{}) catch {};
            w.print("  --run N          Seconds per round (default: 30)\n", .{}) catch {};
            w.print("  --timeout N      Timeout per round in seconds (default: 120)\n", .{}) catch {};
            w.print("  --skip-cgroup    Skip cgroup setup (baseline mode)\n", .{}) catch {};
            w.print("  --json           Print a JSON summary on stdout, the report on stderr\n", .{}) catch {};
            w.print("  --help           Show this help\n", .{}) catch {};
            w.flush() catch {};
            linux.exit(0);
        } else if (mem.eql(u8, arg, "--skip-cgroup")) {
            cfg.skip_cgroup = true;
        } else if (mem.eql(u8, arg, "--json")) {
            cfg.json = true;
        } else {
            const target: *u32 = if (mem.eql(u8, arg, "--cpu"))
                &cfg.cpu
            else if (mem.eql(u8, arg, "--quota"))
                &cfg.quota
            else if (mem.eql(u8, arg, "--period"))
                &cfg.period
            else if (mem.eql(u8, arg, "--workers"))
                &cfg.workers
            else if (mem.eql(u8, arg, "--fds"))
                &cfg.fds
            else if (mem.eql(u8, arg, "--rounds"))
                &cfg.rounds
            else if (mem.eql(u8, arg, "--run"))
                &cfg.run_secs
            else if (mem.eql(u8, arg, "--timeout"))
                &cfg.timeout_secs
            else
                usageError("unknown option '{s}'", .{arg});

            if (i + 1 >= argv.len) usageError("option '{s}' needs a value", .{arg});
            const val = mem.span(argv[i + 1]);
            target.* = fmt.parseInt(u32, val, 10) catch
                usageError("invalid value '{s}' for '{s}' (expected a non-negative integer)", .{ val, arg });
            i += 1;
        }
    }

    if (cfg.period == 0) usageError("--period must be greater than 0", .{});
    if (cfg.quota == 0) usageError("--quota must be greater than 0", .{});
    if (cfg.workers == 0 or cfg.workers > MAX_WORKERS)
        usageError("--workers must be between 1 and {d}", .{MAX_WORKERS});
    if (cfg.fds == 0 or cfg.fds > MAX_FDS_PER_WORKER)
        usageError("--fds must be between 1 and {d}", .{MAX_FDS_PER_WORKER});
    return cfg;
}

// ──────────────────────────────────────────────────────────────────────
// Raise fd limit
// ──────────────────────────────────────────────────────────────────────

fn raiseRlimitNofile() struct { old: u64, new: u64 } {
    var rlim: linux.rlimit = undefined;
    _ = linux.getrlimit(.NOFILE, &rlim);
    const old = rlim.cur;
    rlim.cur = rlim.max;
    _ = linux.setrlimit(.NOFILE, &rlim);
    _ = linux.getrlimit(.NOFILE, &rlim);
    return .{ .old = old, .new = rlim.cur };
}

// ──────────────────────────────────────────────────────────────────────
// Output helpers
// ──────────────────────────────────────────────────────────────────────

const RST = "\x1b[0m";
const B = "\x1b[1m";
const RED = "\x1b[31m";
const GRN = "\x1b[32m";
const YEL = "\x1b[33m";
const CYN = "\x1b[36m";
const DIM = "\x1b[2m";
const WHT = "\x1b[37m";

/// Write `text` as a JSON string literal, quotes included.
fn writeJsonString(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

test "writeJsonString escapes quotes, backslashes and control bytes" {
    var out: [128]u8 = undefined;
    var w = Io.Writer.fixed(&out);
    try writeJsonString(&w, "a \"b\" c\\d\n\x01e");
    try std.testing.expectEqualStrings("\"a \\\"b\\\" c\\\\d\\n\\u0001e\"", w.buffered());
}

// ──────────────────────────────────────────────────────────────────────
// Kthread detection for target CPU
// ──────────────────────────────────────────────────────────────────────

fn showKthreads(w: anytype, cpu: u32) void {
    // Scan /proc for ktimers/<cpu> and ksoftirqd/<cpu>
    var name_bufs: [2][32]u8 = undefined;
    const names = [_][]const u8{
        fmt.bufPrint(&name_bufs[0], "ktimers/{d}", .{cpu}) catch return,
        fmt.bufPrint(&name_bufs[1], "ksoftirqd/{d}", .{cpu}) catch return,
    };

    var dir = Io.Dir.openDirAbsolute(g_io, "/proc", .{ .iterate = true }) catch return;
    defer dir.close(g_io);
    var iter = dir.iterate();

    var found_any = false;
    while (iter.next(g_io) catch null) |entry| {
        // Only look at numeric dirs (PIDs)
        const pid = fmt.parseInt(u32, entry.name, 10) catch continue;

        var comm_path_buf: [64]u8 = undefined;
        const comm_path = fmt.bufPrint(&comm_path_buf, "/proc/{d}/comm", .{pid}) catch continue;
        var comm_buf: [64]u8 = undefined;
        const comm_len = readFileIntoBuffer(comm_path, &comm_buf) catch continue;
        const comm = trimWs(comm_buf[0..comm_len]);

        for (names) |name| {
            if (mem.eql(u8, comm, name)) {
                if (!found_any) {
                    w.print("  {s}Kthreads:      {s} ", .{ B, RST }) catch return;
                    found_any = true;
                } else {
                    w.print(", ", .{}) catch return;
                }
                w.print("{s} (pid {d})", .{ comm, pid }) catch return;
            }
        }
    }
    if (found_any) {
        w.print("\n", .{}) catch {};
    }
}

// ──────────────────────────────────────────────────────────────────────
// dmesg scan for stall/deadlock indicators
// ──────────────────────────────────────────────────────────────────────

/// Substrings of the kernel messages that report a stall, a hung task or a
/// lockup, as printed by v6.12 (kernel/rcu/tree_stall.h and tree_exp.h,
/// kernel/hung_task.c, kernel/watchdog.c, kernel/workqueue.c,
/// kernel/locking/lockdep.c, kernel/sched/rt.c and fair.c). Words such as
/// "RCU" or "stall" alone are not enough: they also match what every boot
/// prints ("Hierarchical RCU implementation", "Installed ...").
const stall_indicators = [_][]const u8{
    // rcu: INFO: rcu_preempt self-detected stall on CPU
    "self-detected stall on CPU",
    // rcu: INFO: rcu_preempt detected stalls on CPUs/tasks:
    "detected stalls on CPUs/tasks",
    // rcu: INFO: rcu_preempt detected expedited stalls on CPUs/tasks: {
    "detected expedited stalls",
    // INFO: task foo:123 blocked for more than 120 seconds.
    "blocked for more than",
    // "echo 0 > /proc/sys/kernel/hung_task_timeout_secs" disables this message.
    // Kernel panic - not syncing: hung_task: blocked tasks
    // (Not "hung_task" alone: the boot echoes a command line with
    // hung_task_panic= or sysctl.kernel.hung_task_timeout_secs= in it.)
    "hung_task_timeout_secs\" disables this message",
    "hung_task: blocked tasks",
    // BUG: workqueue lockup - pool cpus=2 node=0 flags=0x0 nice=0 stuck for 31s!
    "BUG: workqueue lockup",
    // watchdog: BUG: soft lockup - CPU#2 stuck for 26s! [foo:123]
    "soft lockup",
    // watchdog: Watchdog detected hard LOCKUP on cpu 2
    "hard LOCKUP",
    // WARNING: possible circular locking dependency detected
    "possible circular locking dependency",
    //  *** DEADLOCK ***
    "*** DEADLOCK ***",
    // sched: RT throttling activated
    "RT throttling activated",
    // cfs_period_timer[cpu2]: period too short, scaling up (...), and the
    // timer function or the bandwidth code in a backtrace
    "cfs_period_timer",
    "cfs_bandwidth",
};

/// How the boot echoes the kernel command line into the log (arch/x86
/// setup.c, init/main.c). Such a line names whatever parameters were given,
/// "sysctl.kernel.sched_cfs_bandwidth_slice_us=" for one, and reports
/// nothing.
const command_line_echoes = [_][]const u8{
    // Command line: BOOT_IMAGE=/vmlinuz-6.12.0 root=/dev/sda1 ro quiet
    "Command line: ",
    // Kernel command line: BOOT_IMAGE=/vmlinuz-6.12.0 root=/dev/sda1 ro quiet
    "Kernel command line: ",
    // Unknown kernel command line parameters "foo=1", will be passed to user space.
    "Unknown kernel command line parameters ",
};

/// Whether a kernel log line reports a stall, a hung task or a lockup.
fn isStallIndicator(line: []const u8) bool {
    for (command_line_echoes) |echo| {
        if (mem.indexOf(u8, line, echo) != null) return false;
    }
    for (stall_indicators) |pattern| {
        if (mem.indexOf(u8, line, pattern) != null) return true;
    }
    return false;
}

test "isStallIndicator matches the kernel's stall and hung task reports" {
    const reports = [_][]const u8{
        "[ 1234.567890] rcu: INFO: rcu_preempt self-detected stall on CPU",
        "[ 1234.567890] rcu: INFO: rcu_sched self-detected stall on CPU",
        "[ 1234.567890] rcu: INFO: rcu_preempt detected stalls on CPUs/tasks:",
        "[ 1234.567890] rcu: INFO: rcu_preempt detected expedited stalls on CPUs/tasks: { 2-...D } 21003 jiffies s: 293 root: 0x4/.",
        "[ 1234.567890] INFO: rcu_sched self-detected stall on CPU { 2}  (t=60000 jiffies g=1234 c=1233 q=56)",
        "[ 1234.567890] INFO: task epoll_churn:4242 blocked for more than 120 seconds.",
        "[ 1234.567890] \"echo 0 > /proc/sys/kernel/hung_task_timeout_secs\" disables this message.",
        "[ 1234.567890] Kernel panic - not syncing: hung_task: blocked tasks",
        "[ 1234.567890] watchdog: BUG: soft lockup - CPU#2 stuck for 26s! [ktimers/2:35]",
        "[ 1234.567890] watchdog: Watchdog detected hard LOCKUP on cpu 2",
        "[ 1234.567890] BUG: workqueue lockup - pool cpus=2 node=0 flags=0x0 nice=0 stuck for 31s!",
        "[ 1234.567890] WARNING: possible circular locking dependency detected",
        "[ 1234.567890]  *** DEADLOCK ***",
        "[ 1234.567890] sched: RT throttling activated",
        "[ 1234.567890] cfs_period_timer[cpu2]: period too short, scaling up (new cfs_period_us = 2000, cfs_quota_us = 400)",
        "[ 1234.567890]  sched_cfs_period_timer+0x8f/0x250",
        "[ 1234.567890]  ? __pfx_sched_cfs_period_timer+0x10/0x10",
    };
    for (reports) |line| {
        std.testing.expect(isStallIndicator(line)) catch |err| {
            std.debug.print("not matched: {s}\n", .{line});
            return err;
        };
    }
}

test "isStallIndicator ignores what an ordinary boot prints" {
    const noise = [_][]const u8{
        "[    0.000000] rcu: Hierarchical RCU implementation.",
        "[    0.000000] rcu: Preemptible hierarchical RCU implementation.",
        "[    0.000000] rcu: \tRCU restricting CPUs from NR_CPUS=8192 to nr_cpu_ids=6.",
        "[    0.000000] rcu: RCU calculated value of scheduler-enlistment delay is 100 jiffies.",
        "[    0.000000] \tTrampoline variant of Tasks RCU enabled.",
        "[    0.004000] rcu: Hierarchical SRCU implementation.",
        "[    0.120000] smp: Bringing up secondary CPUs ...",
        "[    0.130000] rcu: \tOffload RCU callbacks from CPUs: 2-3.",
        "[    1.500000] systemd[1]: Installed transient /etc/machine-id file.",
        "[    2.000000] dracut: Installing kernel modules",
        "[    3.000000] Kernel command line: rcu_nocbs=2-3 rcupdate.rcu_cpu_stall_timeout=60 softlockup_panic=0",
        // The hung task detector's parameters, as the boot echoes them
        "[    0.000000] Command line: BOOT_IMAGE=/vmlinuz-6.12.0 root=/dev/sda1 ro hung_task_panic=1 quiet",
        "[    0.050000] Kernel command line: BOOT_IMAGE=/vmlinuz-6.12.0 root=/dev/sda1 ro hung_task_panic=1 quiet",
        "[    0.050000] Kernel command line: ro sysctl.kernel.hung_task_timeout_secs=300 sysctl.kernel.hung_task_warnings=-1",
        "[    0.060000] Unknown kernel command line parameters \"hung_task_foo=1\", will be passed to user space.",
        // The CFS bandwidth slice set at boot, and the same as a parameter
        // the kernel does not know
        "[    0.050000] Kernel command line: ro sysctl.kernel.sched_cfs_bandwidth_slice_us=3000 quiet",
        "<6>[    0.000000] Command line: BOOT_IMAGE=/vmlinuz-6.12.0 ro sysctl.kernel.sched_cfs_bandwidth_slice_us=3000",
        "[    0.060000] Unknown kernel command line parameters \"cfs_bandwidth=1\", will be passed to user space.",
        // Without time stamps (printk.time=0)
        "<5>Kernel command line: ro sysctl.kernel.sched_cfs_bandwidth_slice_us=3000 quiet",
        "[    3.100000] NMI watchdog: Enabled. Permanently consumes one hw-PMU counter.",
        "[    4.000000] systemd[1]: Starting Install ostree deployment...",
        "",
    };
    for (noise) |line| {
        std.testing.expect(!isStallIndicator(line)) catch |err| {
            std.debug.print("matched: {s}\n", .{line});
            return err;
        };
    }
}

fn scanDmesg(w: anytype) void {
    // Use syslog(3, buf, len) syscall to read kernel ring buffer
    var dmesg_buf: [64 * 1024]u8 = undefined;
    const rc = linux.syscall3(.syslog, 3, @intFromPtr(&dmesg_buf), dmesg_buf.len);
    if (isErr(rc)) return;
    const n: usize = @intCast(rc);
    if (n == 0) return;

    const data = dmesg_buf[0..n];

    var found_any = false;
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!isStallIndicator(line)) continue;
        if (!found_any) {
            w.print("\n{s}{s}=== dmesg (stall/deadlock indicators) ==={s}\n", .{ B, CYN, RST }) catch return;
            found_any = true;
        }
        w.print("  {s}{s}{s}\n", .{ DIM, line, RST }) catch return;
    }
    if (!found_any) {
        w.print("\n  {s}dmesg: no stall/deadlock indicators found{s}\n", .{ DIM, RST }) catch {};
    }
}

// ──────────────────────────────────────────────────────────────────────
// Main
// ──────────────────────────────────────────────────────────────────────

pub fn main(init: std.process.Init) !void {
    g_io = init.io;
    const cfg = parseArgs(init.minimal.args);

    // With --json, stdout carries only the JSON document; the report for
    // humans moves to stderr.
    var buf: [16384]u8 = undefined;
    const report_file = if (cfg.json) Io.File.stderr() else Io.File.stdout();
    var writer = report_file.writer(g_io, &buf);
    const w = &writer.interface;

    try w.print("\n{s}{s}  CFS Bandwidth Replenish Timer — Checker & Reproducer{s}\n", .{ B, CYN, RST });
    try w.print("{s}  Detects HRTIMER_MODE_ABS_PINNED_HARD patch + epoll/rwlock deadlock test{s}\n", .{ DIM, RST });

    // ── Kernel ──
    const kernel = detectKernel();
    try w.print("\n{s}{s}=== Kernel ==={s}\n", .{ B, CYN, RST });

    var ver_line = kernel.version[0..kernel.version_len];
    if (mem.indexOf(u8, ver_line, "\n")) |nl| ver_line = ver_line[0..nl];
    try w.print("  {s}Version:       {s} {s}\n", .{ B, RST, ver_line });
    try w.print("  {s}PREEMPT_RT:    {s} {s}\n", .{ B, RST, if (kernel.is_rt) GRN ++ "YES" ++ RST else YEL ++ "NO" ++ RST });
    try w.print("  {s}Preempt:       {s} {s}\n", .{ B, RST, kernel.preempt_model[0..kernel.preempt_model_len] });
    try w.print("  {s}CFS_BANDWIDTH: {s} {s}\n", .{ B, RST, if (kernel.cfs_bandwidth_enabled) GRN ++ "yes" ++ RST else RED ++ "no" ++ RST });
    try w.print("  {s}HiRes Timers:  {s} {s}\n", .{ B, RST, if (kernel.high_res_timers) GRN ++ "yes" ++ RST else RED ++ "no" ++ RST });
    if (kernel.hz > 0) try w.print("  {s}CONFIG_HZ:     {s} {d}\n", .{ B, RST, kernel.hz });

    if (!kernel.is_rt) {
        try w.print("\n  {s}NOTE: Not an RT kernel. The deadlock only manifests on PREEMPT_RT.{s}\n", .{ YEL, RST });
    }

    // ── Cgroup ──
    const cgroup = detectCgroup();
    try w.print("\n{s}{s}=== Cgroup ==={s}\n", .{ B, CYN, RST });
    const cg_ver_str = switch (cgroup.version) {
        .v1 => "v1",
        .v2 => "v2 (unified)",
        .unknown => "unknown",
    };
    try w.print("  {s}Version:       {s} {s}\n", .{ B, RST, cg_ver_str });
    if (cgroup.cpu_cgroup_path_len > 0)
        try w.print("  {s}Path:          {s} {s}\n", .{ B, RST, cgroup.cpu_cgroup_path[0..cgroup.cpu_cgroup_path_len] });

    // ── Timer (pre-test) ──
    var timer = detectTimerMode();
    try w.print("\n{s}{s}=== Timer (pre-test) ==={s}\n", .{ B, CYN, RST });
    if (timer.found) {
        try w.print("  {s}CFS period_timer:{s} {d} active, mode: {s}\n", .{
            B, RST, timer.count,
            switch (timer.mode) {
                .hard => GRN ++ "HARD" ++ RST,
                .soft => YEL ++ "SOFT" ++ RST,
                .unknown => DIM ++ "unknown" ++ RST,
            },
        });
    } else {
        try w.print("  {s}(none active — will trigger via reproducer){s}\n", .{ DIM, RST });
    }

    // ── Config ──
    const pct = @as(u64, cfg.quota) * 100 / cfg.period;
    try w.print("\n{s}{s}=== Reproducer Config ==={s}\n", .{ B, CYN, RST });
    try w.print("  {s}Pin CPU:       {s} {d}\n", .{ B, RST, cfg.cpu });
    try w.print("  {s}Quota:         {s} {d} us / {d} us ({d}% CPU)\n", .{ B, RST, cfg.quota, cfg.period, pct });
    // Compute worker breakdown (same logic as runRound)
    const preview_fork_w: u32 = @min(8, cfg.workers / 4 + 1);
    const preview_nl_w: u32 = @min(4, cfg.workers / 8 + 1);
    const preview_ep_w: u32 = if (cfg.workers > preview_fork_w + preview_nl_w) cfg.workers - preview_fork_w - preview_nl_w else 1;
    try w.print("  {s}Workers:       {s} {d} total ({d} epoll + {d} netlink + {d} fork)\n", .{
        B, RST, preview_ep_w + preview_nl_w + preview_fork_w, preview_ep_w, preview_nl_w, preview_fork_w,
    });
    try w.print("  {s}Fds/worker:    {s} {d}\n", .{ B, RST, cfg.fds });
    try w.print("  {s}Run/round:     {s} {d}s\n", .{ B, RST, cfg.run_secs });
    try w.print("  {s}Rounds:        {s} {d}\n", .{ B, RST, cfg.rounds });

    var cpu_dir_buf: [64]u8 = undefined;
    const cpu_dir = try fmt.bufPrint(&cpu_dir_buf, "/sys/devices/system/cpu/cpu{d}", .{cfg.cpu});
    Io.Dir.accessAbsolute(g_io, cpu_dir, .{}) catch {
        try w.flush();
        usageError("CPU {d} does not exist on this machine", .{cfg.cpu});
    };

    // Show ktimers/ksoftirqd for target CPU
    showKthreads(w, cfg.cpu);

    // Raise fd limit
    const rl = raiseRlimitNofile();
    const fd_need = @as(u64, cfg.workers) * @as(u64, cfg.fds) * 2 + @as(u64, cfg.workers) + 500;
    try w.print("  {s}Fd limit:      {s} {d} -> {d} (need ~{d})\n", .{ B, RST, rl.old, rl.new, fd_need });
    if (rl.new < fd_need) {
        try w.print("  {s}WARNING: fd limit too low, raise with: ulimit -n {d}{s}\n", .{ RED, fd_need + 1000, RST });
    }

    try w.flush();

    // ── Pre-flight checks ──
    if (!kernel.cfs_bandwidth_enabled) {
        if (!kernel.config_found) {
            try w.print("\n{s}WARNING: Could not read kernel config file — CONFIG_CFS_BANDWIDTH status unknown. Continuing anyway.{s}\n", .{ YEL, RST });
        } else {
            try w.print("\n{s}ERROR: CONFIG_CFS_BANDWIDTH not enabled. Cannot test.{s}\n", .{ RED, RST });
            try w.flush();
            linux.exit(EXIT_SETUP_ERROR);
        }
    }
    if (cgroup.version == .unknown) {
        try w.print("\n{s}ERROR: Cannot detect cgroup version.{s}\n", .{ RED, RST });
        try w.flush();
        linux.exit(EXIT_SETUP_ERROR);
    }
    // ── Shared memory ──
    const shared = mmapShared() orelse {
        try w.print("\n{s}ERROR: mmap for shared state failed.{s}\n", .{ RED, RST });
        try w.flush();
        linux.exit(EXIT_SETUP_ERROR);
    };
    defer munmapShared(shared);

    const base_path = cgroup.cpu_cgroup_path[0..cgroup.cpu_cgroup_path_len];
    const time_unit = if (cgroup.version == .v2) "us" else "ns";

    // Catch SIGINT/SIGTERM so workers are stopped and the cgroup removed
    installSignalHandlers();

    // ── Run rounds ──
    try w.print("\n{s}{s}=== Reproducer: {d} Rounds (fork + namespace + epoll + netlink) ==={s}\n", .{ B, CYN, cfg.rounds, RST });
    try w.print("  Deadlock chain: task(throttled)+ep->lock -> writer waits -> ktimers waits -> stuck\n\n", .{});

    // Table header
    try w.print("  {s}{s} Round | Workers |       Ops |   Ops/s | Throttled | Thr.Time({s}) | Result{s}\n", .{ B, WHT, time_unit, RST });
    try w.print("  {s}-------+---------+-----------+---------+-----------+--------------+--------{s}\n", .{ B, RST });
    try w.flush();

    var totals = RunTotals{};
    var live_timer_mode: TimerMode = .unknown;

    for (0..cfg.rounds) |round| {
        if (@atomicLoad(u32, &g_interrupted, .acquire) != 0) break;

        // Setup cgroup for this round
        if (!cfg.skip_cgroup) {
            setupTestCgroup(base_path, cgroup.version, cfg.quota, cfg.period) catch |err| {
                try w.print("  {s}Setup failed: {s}{s}\n", .{ RED, @errorName(err), RST });
                try w.print("  {s}({s}){s}\n", .{ DIM, setupFailureHint(err), RST });
                try w.flush();
                linux.exit(EXIT_SETUP_ERROR);
            };
            @atomicStore(u32, &g_cgroup_active, 1, .release);
        }

        const result = runRound(cfg, base_path, cgroup.version, shared);

        // A round cut short by a signal gets its row in the table, but
        // stays out of the totals of the completed rounds.
        const added = totals.add(&result);
        const outcome = added.outcome;
        const ops_s = added.ops_s;
        const no_workers = outcome == .no_workers;

        const res_str = switch (outcome) {
            .stall => RED ++ B ++ "STALL!" ++ RST,
            .no_workers => RED ++ B ++ "ERROR" ++ RST,
            .interrupted => YEL ++ "INTR" ++ RST,
            .pass => GRN ++ "PASS" ++ RST,
        };

        // Capture timer mode from any round that observed it
        if (result.timer_mode != .unknown) live_timer_mode = result.timer_mode;

        try w.print("  {s}  {d:>4} {s}|{s} {d:>7} {s}|{s} {d:>9} {s}|{s} {d:>7} {s}|{s} {d:>9} {s}|{s} {d:>12} {s}| {s}\n", .{
            B,
            round + 1,
            RST,
            DIM,
            result.num_workers,
            RST,
            DIM,
            result.total_ops,
            RST,
            DIM,
            ops_s,
            RST,
            DIM,
            result.nr_throttled,
            RST,
            DIM,
            result.throttled_time,
            RST,
            res_str,
        });

        // Print live ops/s on same line for stall rounds
        if (result.deadlocked) {
            try w.print("  {s}  *** STALL: no progress for 6+ seconds (ops frozen at {d}) ***{s}\n", .{
                RED, result.total_ops, RST,
            });
        }
        if (no_workers and !result.deadlocked) {
            try w.print("  {s}  *** ERROR: no worker could be started ({d} planned) ***{s}\n", .{
                RED, result.num_workers, RST,
            });
        }

        try w.flush();

        // Cleanup cgroup between rounds. If it cannot be removed yet, the
        // next round reuses it and the removal is tried again at the end.
        if (!cfg.skip_cgroup) {
            if (cleanupTestCgroup(base_path)) |_| {
                @atomicStore(u32, &g_cgroup_active, 0, .release);
            } else |_| {}
        }

        // Brief pause between rounds
        if (round + 1 < cfg.rounds) {
            var pause_ts = linux.timespec{ .sec = 0, .nsec = 100_000_000 };
            _ = linux.nanosleep(&pause_ts, null);
        }
    }

    // A signal that arrived after the last round had run to the end did not
    // interrupt anything: the run is then reported, and exits, by its rounds.
    const interrupted = totals.cutShort(cfg.rounds);
    const pass_count = totals.passed;
    const fail_count = totals.failed;
    const error_count = totals.errors;
    if (interrupted) {
        try w.print("\n  {s}Interrupted by signal — cleaning up...{s}\n", .{ YEL, RST });
        try w.flush();
    }

    // Final cgroup cleanup, if the cleanup after the last round did not
    // manage to remove it
    if (@atomicLoad(u32, &g_cgroup_active, .acquire) != 0 and !cfg.skip_cgroup) {
        if (cleanupTestCgroup(base_path)) |_| {
            @atomicStore(u32, &g_cgroup_active, 0, .release);
        } else |err| {
            try w.print("\n  {s}WARNING: could not remove the test cgroup {s}/{s}: {s}{s}\n", .{ YEL, base_path, TEST_CGROUP, @errorName(err), RST });
            try w.print("  Remove it with rmdir once the tasks listed in its cgroup.procs are gone.\n", .{});
            try w.flush();
        }
    }

    try w.print("  {s}-------+---------+-----------+---------+-----------+--------------+--------{s}\n", .{ B, RST });

    // ── Timer (post-test) ──
    // Prefer live-captured timer mode (sampled while cgroup was active)
    if (live_timer_mode != .unknown) {
        timer.found = true;
        timer.mode = live_timer_mode;
    } else {
        // Fallback: try reading now (might work if other cgroups are active)
        const timer_after = detectTimerMode();
        if (timer_after.found) timer = timer_after;
    }

    try w.print("\n{s}{s}=== Timer (post-test) ==={s}\n", .{ B, CYN, RST });
    if (timer.found) {
        const source = if (live_timer_mode != .unknown) " (captured live during benchmark)" else " (from /proc/timer_list)";
        try w.print("  {s}CFS period_timer:{s} mode = {s} {s}{s}{s}\n", .{
            B,   RST,
            switch (timer.mode) {
                .hard => GRN ++ "HARD (hardirq)" ++ RST,
                .soft => YEL ++ "SOFT (softirq)" ++ RST,
                .unknown => DIM ++ "unknown" ++ RST,
            },
            DIM, source,
            RST,
        });
        if (timer.raw_entries_len > 0) {
            var entries = mem.splitScalar(u8, timer.raw_entries[0..timer.raw_entries_len], '\n');
            while (entries.next()) |entry| {
                if (entry.len > 0) try w.print("    {s}{s}{s}\n", .{ DIM, entry, RST });
            }
        }
    } else {
        try w.print("  {s}(no timer entries found — /proc/timer_list may require root){s}\n", .{ DIM, RST });
    }

    // ── dmesg scan ──
    scanDmesg(w);
    try w.flush();

    // ── Patch Status ──
    const status = determinePatchStatus(&kernel, &timer);
    try w.print("\n{s}{s}=== Patch: HRTIMER_MODE_ABS_PINNED_HARD ==={s}\n", .{ B, CYN, RST });

    switch (status) {
        .applied => {
            try w.print("  {s}{s}APPLIED{s} — period_timer runs in hardirq context\n", .{ B, GRN, RST });
            if (kernel.is_rt) try w.print("  Deadlock scenario is mitigated on this PREEMPT_RT kernel.\n", .{});
        },
        .not_applied => {
            try w.print("  {s}{s}NOT APPLIED{s} — period_timer runs in softirq context\n", .{ B, RED, RST });
            if (kernel.is_rt) {
                try w.print("  {s}WARNING:{s} PREEMPT_RT + softirq timer = vulnerable to circular deadlock\n", .{ RED, RST });
                try w.print("  via ep->lock / nl_table_lock when CFS-throttled tasks hold rwlocks.\n", .{});
            } else {
                try w.print("  Unexpected without PREEMPT_RT: the timer sits on a soft clock base.\n", .{});
            }
        },
        .not_applicable => {
            try w.print("  {s}N/A{s} — CONFIG_CFS_BANDWIDTH not enabled\n", .{ YEL, RST });
        },
        .not_observable => {
            try w.print("  {s}NOT OBSERVABLE{s} — period_timer runs in hardirq context\n", .{ YEL, RST });
            try w.print("  Without PREEMPT_RT it does so with or without the patch; check on an RT kernel.\n", .{});
        },
        .indeterminate => {
            try w.print("  {s}INDETERMINATE{s} — could not observe sched_cfs_period_timer\n", .{ YEL, RST });
            try w.print("  Run as root or ensure bandwidth-limited cgroups exist.\n", .{});
        },
    }

    // ── Summary ──
    try w.print("\n{s}{s}=== Summary ==={s}\n", .{ B, CYN, RST });
    try w.print("  Kernel:      {s}\n", .{ver_line});
    try w.print("  RT:          {s}\n", .{if (kernel.is_rt) "yes" else "no"});
    try w.print("  Cgroup:      {s}\n", .{cg_ver_str});
    try w.print("  Timer:       {s}\n", .{switch (timer.mode) {
        .hard => "HARD",
        .soft => "SOFT",
        .unknown => "unknown",
    }});
    try w.print("  Patch:       {s}\n", .{switch (status) {
        .applied => GRN ++ "Applied" ++ RST,
        .not_applied => RED ++ "Not Applied" ++ RST,
        .not_applicable => YEL ++ "N/A" ++ RST,
        .not_observable => YEL ++ "Not observable (non-RT)" ++ RST,
        .indeterminate => YEL ++ "Indeterminate" ++ RST,
    }});
    if (totals.interrupted_rounds > 0) {
        try w.print("  Rounds:      {d}/{d} passed, {d} interrupted\n", .{ pass_count, cfg.rounds, totals.interrupted_rounds });
    } else {
        try w.print("  Rounds:      {d}/{d} passed\n", .{ pass_count, cfg.rounds });
    }

    // The figures below are those of the rounds that ran to the end.
    const completed_rounds = totals.completed();
    if (totals.interrupted_rounds > 0) {
        try w.print("  Total ops:   {d} (completed rounds only)\n", .{totals.total_ops});
    } else {
        try w.print("  Total ops:   {d}\n", .{totals.total_ops});
    }
    if (completed_rounds > 0) {
        try w.print("  Ops/s:       min={d}  avg={d}  max={d}\n", .{ totals.minOps(), totals.avgOps(), totals.max_ops_s });
        try w.print("  Throttled:   {d} periods, {d} {s} total\n", .{ totals.throttled_periods, totals.throttled_time, time_unit });
    }

    if (fail_count > 0) {
        try w.print("\n  {s}{s}STALL DETECTED{s} — {d}/{d} rounds saw deadlock/stall\n", .{ B, RED, RST, fail_count, cfg.rounds });
        try w.print("  The CFS period_timer needs HRTIMER_MODE_ABS_PINNED_HARD.\n", .{});
        try w.print("\n  Diagnostics:\n", .{});
        try w.print("    dmesg | grep -iE 'rcu|stall|hung|blocked|deadlock'\n", .{});
        try w.print("    grep -A2 sched_cfs_period_timer /proc/timer_list | head -20\n", .{});
    } else if (interrupted) {
        try w.print("\n  {s}Interrupted{s} — {d} of {d} rounds completed, no stall seen in those.\n", .{ YEL, RST, completed_rounds, cfg.rounds });
    } else if (error_count > 0) {
        try w.print("\n  {s}{s}INCOMPLETE{s} — {d}/{d} rounds could not start any worker\n", .{ B, RED, RST, error_count, cfg.rounds });
        try w.print("  No stall was seen, but those rounds tested nothing.\n", .{});
    } else {
        try w.print("\n  {s}All rounds completed without stalls.{s}\n", .{ GRN, RST });
    }

    try w.print("\n", .{});
    try w.flush();

    // ── JSON output ──
    if (cfg.json) {
        var json_buf: [8192]u8 = undefined;
        var json_writer = Io.File.stdout().writer(g_io, &json_buf);
        const jw = &json_writer.interface;

        jw.writeAll("{\"kernel\":") catch {};
        writeJsonString(jw, ver_line) catch {};
        jw.print(",\"rt\":{s},\"cgroup\":\"{s}\",\"timer\":\"{s}\",\"patch\":\"{s}\",\"rounds\":{d},\"passed\":{d},\"failed\":{d},\"errors\":{d},\"interrupted\":{s},\"interrupted_rounds\":{d},\"total_ops\":{d},\"ops_per_sec\":{{\"min\":{d},\"avg\":{d},\"max\":{d}}},\"throttled_periods\":{d},\"throttled_time\":{d},\"throttled_time_unit\":\"{s}\"}}\n", .{
            if (kernel.is_rt) "true" else "false",
            cg_ver_str,
            switch (timer.mode) {
                .hard => "HARD",
                .soft => "SOFT",
                .unknown => "unknown",
            },
            switch (status) {
                .applied => "applied",
                .not_applied => "not_applied",
                .not_applicable => "not_applicable",
                .not_observable => "not_observable",
                .indeterminate => "indeterminate",
            },
            cfg.rounds,
            pass_count,
            fail_count,
            error_count,
            if (interrupted) "true" else "false",
            totals.interrupted_rounds,
            totals.total_ops,
            totals.minOps(),
            totals.avgOps(),
            totals.max_ops_s,
            totals.throttled_periods,
            totals.throttled_time,
            time_unit,
        }) catch {};
        jw.flush() catch {};
    }

    if (fail_count > 0) linux.exit(1);
    if (error_count > 0) linux.exit(2);
    if (interrupted) linux.exit(130);
}
